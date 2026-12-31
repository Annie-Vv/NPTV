import Foundation
import UIKit
import QuartzCore

/// MPV 内核（libmpv，来自 MPVKit，LGPL-3.0）。
/// - 整个 App 只有一个 mpv 核心，从不销毁：换台 = `loadfile <url> replace`，mpv 在同一个核心里先停掉旧台再起新台，
///   同一时刻只有一路音频输出，结构上不会串音；也不存在“主线程 stop/释放播放器”卡死的问题。
/// - 画面：gpu-next（libplacebo）+ Vulkan（MoltenVK）画到 CAMetalLayer；解码 VideoToolbox 硬解（H.264 / H.265 / 10bit）。
/// - 所有命令都用 mpv_command_async 发出，主线程从不等待 mpv。
/// - 事件循环在自己的线程上，事件按顺序回到主线程。
/// - NPTVMPV 框架（包着 MPVKit）不可用时编译成空实现，App 照常只用 VLC / 系统内核。
enum MPVEvent {
    case started                 // 新线路开始加载
    case time(Double)            // 播放时间在走（最多每 0.25 秒一次）
    case buffering(Bool)         // 因缓冲暂停 / 恢复
    case size(Int, Int)          // 画面尺寸（0 = 还不知道）
    case codec(String)           // 编码名（mpv 的 video-format：h264 / hevc / mpeg2video…）
    case video(Bool)             // 视频输出已建立（false = 没画面）
    case fps(Double)
    case ended(error: Bool)      // 当前线路结束：error = 打不开 / 出错；false = 流断了（EOF）
}

#if canImport(NPTVMPV)
import NPTVMPV

/// CAMetalLayer：忽略 ≤1×1 的 drawableSize（MoltenVK 起播时会设成 1×1 导致闪一下，mpv issue #13651）
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set { if newValue.width > 1 && newValue.height > 1 { super.drawableSize = newValue } }
    }
}

/// mpv 真正画画面的 Metal 视图。尺寸固定 1280×720pt（2x = 2560×1440 像素），不跟着横竖屏变：
/// mpv 的 MoltenVK 交换链只在换节目时才按图层大小重建，旋转屏幕后图层变了它不知道，
/// 画面会按旧尺寸缩在左上角。尺寸不变就没有这个问题，缩放交给外层视图的 transform。
final class MPVRenderView: UIView {
    static let size = CGSize(width: 1280, height: 720)
    override class var layerClass: AnyClass { MPVMetalLayer.self }
    var metalLayer: MPVMetalLayer { layer as! MPVMetalLayer }

    override init(frame: CGRect) {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        backgroundColor = .black
        isUserInteractionEnabled = false
        contentScaleFactor = 2
        metalLayer.contentsScale = 2
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        metalLayer.drawableSize = CGSize(width: Self.size.width * 2, height: Self.size.height * 2)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 外层容器：跟随播放区域大小，把固定尺寸的 MPVRenderView 拉伸铺满。
/// mpv 设了 keepaspect=no，画面铺满 16:9 画布；外层画框已经是画面的真实比例，拉伸后比例正好还原
final class MPVView: UIView {
    let render = MPVRenderView(frame: .zero)
    var metalLayer: MPVMetalLayer { render.metalLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        addSubview(render)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = MPVRenderView.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        render.transform = .identity
        render.bounds = CGRect(origin: .zero, size: s)
        render.center = CGPoint(x: bounds.midX, y: bounds.midY)
        render.transform = CGAffineTransform(scaleX: bounds.width / s.width, y: bounds.height / s.height)
    }
}

@MainActor
final class MPVEngine {
    /// 自动模式是否优先用 MPV（失败自动退回 VLC）。真机验证通过前保持 false：
    /// 强制更新的 App 如果 MPV 在某些机型上崩溃，所有人都会受影响。
    nonisolated static let autoPreferred = false
    /// 默认 UA（和系统播放器一样；部分 CDN 拦截 FFmpeg / mpv 默认 UA）
    nonisolated static let defaultUA = "AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)"

    private static var instance: MPVEngine?
    private static var initFailed = false
    /// 第一次用到时才创建 mpv 核心（不用 MPV 的人不占内存）；创建失败返回 nil，调用方退回 VLC
    static var shared: MPVEngine? {
        if let e = instance { return e }
        if initFailed { return nil }
        let e = MPVEngine()
        instance = e
        initFailed = e == nil
        return e
    }
    /// 已经创建过的核心（不会触发创建）
    static var existing: MPVEngine? { instance }
    /// 这个版本编译进了 MPV 内核（运行时创建失败时 shared 返回 nil，调用方退回 VLC）
    nonisolated static var available: Bool { true }

    let view: MPVView
    private let core: MPVCore
    var onEvent: ((MPVEvent) -> Void)?

    /// 正在播 / 正在加载某条线路
    private(set) var active = false
    private(set) var paused = false
    private var muted: Bool?
    private var videoOn = true
    /// 发出 loadfile 后、新线路 START_FILE 之前：旧线路的残余事件一律忽略
    private var pendingLoad = true
    /// 点播：总时长 / 当前位置（秒，直播为 0）
    private(set) var duration: Double = 0
    private(set) var position: Double = 0
    /// 最近一次出错结束时 mpv 给的错误文字（点播日志用）
    private(set) var lastErrorText = ""
    /// 2.6.2 音量均衡（直播用；点播 load 前设回 false），下次 load 生效
    var normalizeAudio = false
    /// 当前线路的轨道（mpv track-list 的 JSON）

    private init?() {
        let v = MPVView(frame: .zero)
        let opts: [(String, String)] = [
            ("config", "no"),
            ("terminal", "no"),
            ("idle", "yes"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("ytdl", "no"),
            ("load-scripts", "no"),
            ("osc", "no"),
            // 画面：gpu-next + Vulkan(MoltenVK) + VideoToolbox 硬解
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("hwdec", "videotoolbox"),
            ("hwdec-codecs", "all"),
            // 直播：起播快、抗抖动、断线自动重连
            ("keep-open", "no"),
            ("cache", "yes"),
            ("cache-pause-initial", "no"),
            ("cache-pause-wait", "1"),
            ("demuxer-readahead-secs", "5"),
            ("demuxer-max-bytes", "32MiB"),
            ("demuxer-max-back-bytes", "4MiB"),
            ("demuxer-lavf-analyzeduration", "1"),
            // 探测最多读 1 MB 就开播（FFmpeg 默认 5 MB）：和 KSPlayer 内核、IJK 系播放器的快速起播设置一样
            ("demuxer-lavf-probesize", "1000000"),
            ("network-timeout", "8"),
            ("stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=2"),
            ("user-agent", MPVEngine.defaultUA),
            ("hls-bitrate", "max"),
            // 隔行信号（1080i）自动去隔行；逐行不处理
            ("deinterlace", "auto"),
            ("video-sync", "audio"),
            // 2.3.1：画面比例交给外层画框（VideoHost 已按画面 / 强制比例摆好），mpv 把画面铺满自己固定 16:9 的画布。
            // 以前 mpv 自己保持比例，在 16:9 画布里给 2.39:1 的电影加上下黑边，外层再把画布拉成 2.39:1，
            // 画面被压扁（人脸变宽）。现在：mpv 铺满画布 → 外层按真实比例拉回来，比例正确、不裁画面
            ("keepaspect", "no"),
        ]
        guard let c = MPVCore(layer: v.metalLayer, options: opts) else { return nil }
        view = v
        core = c
        c.observe(1, "time-pos", .double)
        c.observe(2, "paused-for-cache", .flag)
        // 显示尺寸（已按像素宽高比换算）：变形片源（SAR ≠ 1）也能拿到正确的画面比例
        c.observe(3, "video-params/dw", .int64)
        c.observe(4, "video-params/dh", .int64)
        c.observe(5, "video-format", .string)
        c.observe(6, "vo-configured", .flag)
        c.observe(7, "estimated-vf-fps", .double)
        c.observe(8, "duration", .double)
        c.startEvents(MPVEngine.makeEventHandler())
    }

    // MARK: 事件（mpv 事件线程 → 主线程）

    private enum Raw {
        case start
        case end(error: Bool)
        case ev(MPVEvent)
        case duration(Double)
    }

    /// 在事件线程上把 mpv 事件翻译好，按顺序送回主线程（播放时间最多每 0.25 秒送一次）
    nonisolated private static func makeEventHandler() -> (MPVCore.Event) -> Void {
        var lastTime = 0.0
        var w = 0, h = 0
        func post(_ r: Raw) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { MPVEngine.existing?.handle(r) }
            }
        }
        return { e in
            switch e {
            case .startFile:
                w = 0; h = 0
                post(.start)
            case .endFile(let reason):
                // STOP（换台 / 停止）、QUIT、REDIRECT：不是线路故障
                if reason == .eof { post(.end(error: false)) }
                else if reason == .error { post(.end(error: true)) }
            case .property(let id, let v):
                switch (id, v) {
                case (1, .double(let t)):
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastTime >= 0.25 { lastTime = now; post(.ev(.time(t))) }
                case (2, _):
                    if case .flag(let b) = v { post(.ev(.buffering(b))) } else { post(.ev(.buffering(false))) }
                case (3, _), (4, _):
                    var n = 0
                    if case .int(let x) = v { n = Int(x) }
                    if id == 3 { w = n } else { h = n }
                    post(.ev(.size(w, h)))
                case (5, _):
                    if case .string(let s) = v { post(.ev(.codec(s))) } else { post(.ev(.codec(""))) }
                case (6, _):
                    if case .flag(let b) = v { post(.ev(.video(b))) } else { post(.ev(.video(false))) }
                case (7, .double(let f)):
                    post(.ev(.fps(f)))
                case (8, _):
                    if case .double(let d) = v { post(.duration(d)) } else { post(.duration(0)) }
                default:
                    break
                }
            case .shutdown:
                break
            }
        }
    }

    private func handle(_ r: Raw) {
        switch r {
        case .start:
            guard active else { return }
            pendingLoad = false
            onEvent?(.started)
        case .end(let err):
            guard active, !pendingLoad else { return }
            lastErrorText = err ? MPVCore.lastEndError : ""
            onEvent?(.ended(error: err))
        case .ev(let e):
            guard active, !pendingLoad else { return }
            if case .time(let t) = e { position = t }
            onEvent?(e)
        case .duration(let d):
            guard active, !pendingLoad else { return }
            duration = d.isFinite ? max(d, 0) : 0
        }
    }

    // MARK: 控制（主线程，全部异步，不等待）

    private func command(_ args: [String]) { core.command(args) }
    private func set(_ name: String, _ value: String) { command(["set", name, value]) }

    /// 起播一条线路（换台直接替换，旧线路在 mpv 内部先停掉）
    /// start：点播从第几秒开始；vod：点播用大缓冲（直播保持小缓冲、起播快）；speed：播放速度
    func load(_ url: String, muted m: Bool, hwDecode: Bool, maxHeight: Int, aspect: String?,
              start: Double = 0, vod: Bool = false, speed: Double = 1, headers: [String: String] = [:]) {
        active = true
        lastErrorText = ""
        applyHeaders(headers)
        pendingLoad = true
        paused = false
        duration = 0
        position = start
        set("start", start > 1 ? String(format: "%.1f", start) : "none")
        set("speed", String(format: "%.2f", speed))
        // 点播：预读 20 秒、最多 50 MiB（够流畅，又不过度占内存、流量和电量）；
        // 直播保持小缓冲、起播快
        set("demuxer-readahead-secs", vod ? "20" : "5")
        set("demuxer-max-bytes", vod ? "50MiB" : "32MiB")
        set("demuxer-max-back-bytes", vod ? "16MiB" : "4MiB")
        // 点播：FFmpeg 自动重连（和 TVBox 系 IJK / FFmpeg 播放器一样），断流最多等 5 秒再重连；直播保持 2 秒
        set("stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=" + (vod ? "5" : "2"))
        setMuted(m)
        set("volume", "100")
        // 2.6.2 音量均衡：走 FFmpeg dynaudnorm
        set("af", normalizeAudio ? "lavfi=[dynaudnorm=f=250:g=15:m=8]" : "")
        set("hwdec", hwDecode ? "videotoolbox" : "no")
        // 分辨率上限：mpv 只能按码率选 HLS 档位，这里按常见码率近似
        let br: String
        switch maxHeight {
        case 1...480: br = "1500000"
        case 481...720: br = "4000000"
        case 721...1080: br = "8000000"
        default: br = "max"
        }
        set("hls-bitrate", br)
        setAspect(aspect)
        set("vid", videoOn ? "auto" : "no")
        set("pause", "no")
        // 2.6.0：不提供音轨 / 字幕功能。音频始终走默认轨，内嵌字幕明确关掉、不自动加载外挂字幕
        set("aid", "auto")
        set("sid", "no")
        set("sub-auto", "no")
        // 2.6.1 去广告后的本机播放列表（file:// 的 m3u8，片段是网络地址）：放开 FFmpeg 的协议白名单，片段才能直连原地址
        set("demuxer-lavf-o", url.lowercased().hasPrefix("file://") ? "protocol_whitelist=[file,http,https,tcp,tls,crypto,data,httpproxy]" : "")
        // 2.6.6 超分（FSR 1.0 / Anime4K，MPV 专用）：下次起播生效，播放中不热切换
        applyUpscaler()
        command(["loadfile", url, "replace"])
    }

    /// 2.6.6 超分（设置 → 播放内核与解码 → 超分）：
    /// 先设内置缩放梯子（没选超分时也生效）；再按设置挂一份 glsl-shaders，FSR 和 Anime4K 互斥。
    /// 着色器文件先拷到可写目录再给 mpv 绝对路径（Yoru / mpv_kit_video 的做法）；
    /// FSR 的锐化值还要写进可写副本（见 writableShaderPath）。找不到文件就清空，不影响播放。
    private func applyUpscaler() {
        for (k, v) in NPTV264Logic.scalerLadderOptions() { set(k, v) }
        guard let spec = NPTV264Logic.shaderFiles(for: NPTV264Logic.upscaler()) else {
            set("glsl-shaders", "")
            return
        }
        let sharpness = NPTV264Logic.upscaler() == .fsr ? NPTV264Logic.fsrSharpness() : nil
        let paths = spec.files.compactMap {
            MPVEngine.writableShaderPath($0, directory: spec.directory, sharpness: sharpness)
        }
        if paths.count == spec.files.count {
            set("glsl-shaders", paths.joined(separator: ":"))
        } else {
            set("glsl-shaders", "")
            VODLog.w("画质", "超分着色器文件缺失（找到 \(paths.count)/\(spec.files.count)），超分未生效")
        }
    }

    /// 着色器在包里的位置 → 可写副本的绝对路径。
    /// XcodeGen 把 TVPlayer/Resources 下的文件打进包根目录，也可能保留 FSR / Anime4K 子目录，两个位置都找。
    /// 找到就拷到 Caches/NPTVShaders/<子目录>/ 下（副本和包内文件大小一致就直接复用）；
    /// FSR 还要把 RCAS 段 `#define SHARPNESS 0.2` 换成用户选的锐化值（sharpness != nil 时，
    /// 因为 vendored 的 FSR.glsl 没有 //!OPTION 声明，glsl-shader-opts 设了也不生效；
    /// 包里的原文件不动，仍是 pinned 的版本）。找不到返回 nil，调用方清空 glsl-shaders、不影响播放。
    nonisolated static func writableShaderPath(_ name: String, directory: String,
                                               sharpness: Double? = nil) -> String? {
        let bundlePath: String?
        if let p = Bundle.main.path(forResource: name, ofType: nil, inDirectory: directory) {
            bundlePath = p
        } else {
            bundlePath = Bundle.main.path(forResource: name, ofType: nil)
        }
        guard let src = bundlePath else { return nil }
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return src }
        let dir = caches.appendingPathComponent("NPTVShaders").appendingPathComponent(directory)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent(name)
        if let sharp = sharpness {
            // FSR：读包内原文件，把锐化那一行换掉，写到可写副本
            guard let text = try? String(contentsOfFile: src, encoding: .utf8) else { return nil }
            var lines = text.components(separatedBy: "\n")
            var replaced = false
            for i in lines.indices where NPTV264Logic.isFSRSharpnessLine(lines[i]) {
                lines[i] = NPTV264Logic.fsrSharpnessLine(sharp)
                replaced = true
            }
            guard replaced else { return nil }
            let out = lines.joined(separator: "\n")
            if (try? String(contentsOfFile: dst.path, encoding: .utf8)) != out {
                try? out.write(to: dst, atomically: true, encoding: .utf8)
            }
            return dst.path
        }
        // Anime4K：原样拷一份；副本和包内文件大小一致就直接复用
        let srcSize = (try? fm.attributesOfItem(atPath: src)[.size] as? NSNumber)?.intValue
        let dstSize = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.intValue
        if srcSize == nil || srcSize != dstSize {
            try? fm.removeItem(at: dst)
            do { try fm.copyItem(atPath: src, toPath: dst.path) } catch { return nil }
        }
        return dst.path
    }

    /// 每次起播都重设请求头（直播不带头 = 恢复默认 UA、清空 Referer）
    private func applyHeaders(_ headers: [String: String]) {
        var ua = MPVEngine.defaultUA
        var ref = ""
        var extra: [String] = []
        for (k, v) in headers {
            switch k.lowercased() {
            case "user-agent": ua = v
            case "referer": ref = v
            default:
                // http-header-fields 是逗号分隔的列表：值里有逗号的头跳过
                if !v.contains(","), !k.contains(",") { extra.append("\(k): \(v)") }
            }
        }
        set("user-agent", ua)
        set("referrer", ref)
        set("http-header-fields", extra.sorted().joined(separator: ","))
    }

    /// 停止（核心保留，下次起播直接复用）
    func stop() {
        guard active else { return }
        active = false
        pendingLoad = true
        paused = false
        setMuted(true)
        command(["stop"])
    }

    func setMuted(_ m: Bool) {
        if muted == m { return }
        muted = m
        set("mute", m ? "yes" : "no")
    }

    func setPaused(_ p: Bool) {
        paused = p
        set("pause", p ? "yes" : "no")
    }

    /// 后台：关掉视频输出（iOS 不允许后台用 GPU），声音继续；回前台恢复
    func setVideoEnabled(_ on: Bool) {
        if videoOn == on { return }
        videoOn = on
        if active { set("vid", on ? "auto" : "no") }
    }

    /// 强制画面比例（"16:9" 之类），nil = 原始比例
    func setAspect(_ a: String?) { set("video-aspect-override", a ?? "no") }

    /// 点播：跳到第几秒
    func seek(to t: Double) {
        guard active else { return }
        position = max(t, 0)
        command(["seek", String(format: "%.2f", max(t, 0)), "absolute"])
    }

    /// 点播：播放速度
    func setSpeed(_ r: Double) { set("speed", String(format: "%.2f", r)) }

    /// 截一张当前画面（不含字幕/OSD），格式按扩展名
    func screenshot(to path: String) {
        guard active, videoOn else { return }
        command(["screenshot-to-file", path, "video"])
    }
}

#else

/// NPTVMPV 不可用时的空实现：shared 永远是 nil，所有调用方会退回 VLC
final class MPVView: UIView {}

@MainActor
final class MPVEngine {
    nonisolated static let autoPreferred = false
    static var shared: MPVEngine? { nil }
    static var existing: MPVEngine? { nil }
    nonisolated static var available: Bool { false }
    let view = MPVView(frame: .zero)
    var onEvent: ((MPVEvent) -> Void)?
    private(set) var active = false
    private(set) var paused = false
    private(set) var duration: Double = 0
    private(set) var position: Double = 0
    var lastErrorText: String { "" }
    var normalizeAudio = false
    private init() {}
    func load(_ url: String, muted m: Bool, hwDecode: Bool, maxHeight: Int, aspect: String?,
              start: Double = 0, vod: Bool = false, speed: Double = 1, headers: [String: String] = [:]) {}
    func seek(to t: Double) {}
    func setSpeed(_ r: Double) {}
    func stop() {}
    func setMuted(_ m: Bool) {}
    func setPaused(_ p: Bool) {}
    func setVideoEnabled(_ on: Bool) {}
    func setAspect(_ a: String?) {}
    func screenshot(to path: String) {}
}

#endif
