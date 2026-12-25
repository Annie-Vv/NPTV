import AetherEngine
import AVFoundation
import Combine
import Foundation
import UIKit

// AetherEngine 内核（superuser404notfound/AetherEngine，LGPL-3.0 + App Store 例外；FFmpeg 来自 FFmpegBuild，
// 以 AetherLib*.framework 动态库形式嵌入，LGPL-2.1+）。
// - 放在独立的 NPTVAether 动态框架里，最低系统 iOS 17.4（AetherEngine 的要求）。App 本身仍是 iOS 15：
//   App 不 import、不链接这个框架，只在 iOS 17.4+ 运行时用 Bundle.load() 加载，再通过 Objective-C
//   运行时调用下面这个类（类名 NPTVAetherCore，方法选择子和 App 里的 NPTVAetherCoreAPI 协议一一对应）。
// - AetherEngine 的 _av* 引用在链接这个框架时就绑定到 AetherLibavcodec 等（两级命名空间），
//   和 MobileVLCKit / MPVKit 各自的 FFmpeg 互不干扰。
// - 整个 App 只有一个 AetherEngine，换台 = 再次 load(url:)：引擎先拆掉旧会话再起新会话，
//   同一时刻只有一路音频输出，结构上不会串音；所有调用都是 async，主线程不等网络。
// - 只支持 HTTP / HTTPS（AetherEngine 没有 RTMP / RTSP / UDP 网络栈），其他协议 App 直接用 VLC。

/// 和 App 端 `NPTVAetherCoreAPI` 完全相同的 Objective-C 协议（同名、同选择子）。两边各自声明一份，
/// 因为 App 不能 import 这个最低 iOS 17.4 的模块。
@objc(NPTVAetherCoreAPI)
@MainActor
public protocol NPTVAetherCoreAPI: NSObjectProtocol {
    @objc(view) var view: UIView { get }
    @objc(ready) var ready: Bool { get }
    @objc(active) var active: Bool { get }
    @objc(paused) var paused: Bool { get }
    @objc(engineVersion) var engineVersion: String { get }
    @objc(onEvent) var onEvent: ((Int, Double, Double, String) -> Void)? { get set }
    @objc(loadURL:muted:hls:userAgent:) func load(url: String, muted: Bool, hls: Bool, userAgent: String)
    @objc(stop) func stop()
    @objc(setMuted:) func setMuted(_ m: Bool)
    @objc(setPaused:) func setPaused(_ p: Bool)
    @objc(setVideoEnabled:) func setVideoEnabled(_ on: Bool)
    @objc(setFillMode:) func setFillMode(_ mode: Int)
    @objc(snapshot:) func snapshot(_ done: @escaping (UIImage?) -> Void)
    // 点播（1.8.4 起）：选择子都带 NPTV 前缀，避免和 NSObject / UIKit 的同名方法冲突
    @objc(nptvLoadVODURL:muted:headers:startAt:speed:) func loadVOD(url: String, muted: Bool, headers: [String: String], startAt: Double, speed: Double)
    @objc(nptvSeekTo:) func seekTo(_ seconds: Double)
    @objc(nptvSetSpeed:) func setSpeed(_ speed: Double)
    @objc(nptvMediaPosition) var mediaPosition: Double { get }
    @objc(nptvMediaDuration) var mediaDuration: Double { get }
    @objc(nptvMaxSpeed) var maxSpeed: Double { get }
}

/// 事件编号（App 端 AetherKernel 按同样的编号解码）：
/// 0 已打开（a = 0）· 1 第一帧画面 · 2 播放时间 a · 3 缓冲 a=1 / 恢复 a=0 · 4 编码名 s
/// 5 帧率 a · 6 结束 a=1 出错（s = 引擎的错误文字）/ a=0 流断了（点播：播完）· 7 动态范围 s（HDR10 / HLG / …，SDR 为空）· 8 画面尺寸 a×b
@objc(NPTVAetherCore)
@MainActor
public final class AetherCore: NSObject, NPTVAetherCoreAPI {
    @objc(view) public let view: UIView
    @objc(onEvent) public var onEvent: ((Int, Double, Double, String) -> Void)?
    @objc(active) public private(set) var active = false
    private var pausedState = false
    @objc(paused) public var paused: Bool { pausedState }
    @objc(ready) public var ready: Bool { engine != nil }
    @objc(engineVersion) public var engineVersion: String { AetherEngine.version }

    private let surface = AetherPlayerView()
    private var engine: AetherEngine?
    private var subs = Set<AnyCancellable>()
    private var url: URL?
    private var hls = false
    private var ua = ""
    // 点播会话：isLive = false、带起播位置、请求头（Referer / UA）、倍速
    private var vod = false
    private var vodHeaders: [String: String] = [:]
    private var vodStart: Double = 0
    private var vodSpeed: Double = 1
    private var muted = false
    private var gotFrame = false
    private var lastTimeSent = Date.distantPast
    private var lastTime = -1.0
    private var lastW: Int32 = 0
    private var lastH: Int32 = 0
    /// 每次 load / stop +1：旧线路晚到的回调一律忽略
    private var generation = 0
    // 引擎自己的直播重连请求（liveSourceReset）：同一条线路最多重连一次，之后交给 App 的换线逻辑
    private var retunes = 0
    private var retuning = false

    public override init() {
        let v = UIView(frame: .zero)
        v.backgroundColor = .black
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        view = v
        super.init()
        surface.frame = v.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.backgroundColor = .black
        surface.isUserInteractionEnabled = false
        v.addSubview(surface)
        do {
            let e = try AetherEngine()
            // 没有 AVPlayerViewController：让引擎在起播前自己激活音频会话
            e.nativeAudioSessionActivationEnabled = true
            // 锁屏 / 控制中心信息由 App 自己管理（和其他内核一致）
            e.ownsVideoNowPlayingSession = false
            e.ownsSoftwareNowPlaying = false
            e.backgroundPlaybackEnabled = true
            e.videoGravity = .resizeAspect
            e.bind(view: surface)
            engine = e
            wire(e)
        } catch {
            engine = nil
        }
    }

    // MARK: 事件

    private func emit(_ code: Int, _ a: Double = 0, _ b: Double = 0, _ s: String = "") {
        onEvent?(code, a, b, s)
    }

    private func wire(_ e: AetherEngine) {
        e.$hasFirstFrameReadyForDisplay
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ready in
                guard let self = self, self.active, ready, !self.gotFrame else { return }
                self.gotFrame = true
                self.emit(1, Double(e.sourceVideoWidth), Double(e.sourceVideoHeight))
                self.sendSize(e)
            }
            .store(in: &subs)

        e.$sourceVideoWidth.combineLatest(e.$sourceVideoHeight)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, self.active else { return }
                self.sendSize(e)
            }
            .store(in: &subs)

        e.clock.$currentTime
            .receive(on: DispatchQueue.main)
            .sink { [weak self] t in
                guard let self = self, self.active, t != self.lastTime else { return }
                self.lastTime = t
                // 最多每 0.25 秒报一次
                guard Date().timeIntervalSince(self.lastTimeSent) >= 0.25 else { return }
                self.lastTimeSent = Date()
                self.emit(2, t)
            }
            .store(in: &subs)

        e.$playbackPhase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self = self, self.active else { return }
                switch phase {
                case .rebuffering, .stalled: self.emit(3, 1)
                case .playing: self.emit(3, 0)
                default: break
                }
            }
            .store(in: &subs)

        e.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] st in
                guard let self = self, self.active, !self.retuning else { return }
                switch st {
                case .error(let msg): self.emit(6, 1, 0, msg)
                case .ended: self.emit(6, 0)
                default: break
                }
            }
            .store(in: &subs)

        e.$videoFormat
            .receive(on: DispatchQueue.main)
            .sink { [weak self] f in
                guard let self = self, self.active else { return }
                self.emit(7, 0, 0, Self.rangeName(f))
            }
            .store(in: &subs)

        // 直播源坏了、引擎自己救不回来时请求重新加载：同一条线路重连一次，再坏就报“流断了”交给 App 换线
        e.liveSourceReset
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.handleLiveReset() }
            .store(in: &subs)
    }

    private func sendSize(_ e: AetherEngine) {
        let w = e.sourceVideoWidth, h = e.sourceVideoHeight
        guard gotFrame, w > 0, h > 0, w != lastW || h != lastH else { return }
        lastW = w
        lastH = h
        emit(8, Double(w), Double(h))
    }

    private static func rangeName(_ f: VideoFormat) -> String {
        switch f {
        case .sdr: return ""
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .dolbyVision: return "DV"
        case .hlg: return "HLG"
        }
    }

    private func handleLiveReset() {
        guard active, !vod, let u = url, !retuning else { return }
        guard retunes < 1 else {
            emit(6, 0)
            return
        }
        retunes += 1
        retuning = true
        let gen = generation
        Task { @MainActor [weak self] in
            await self?.start(u, gen: gen)
            self?.retuning = false
        }
    }

    // MARK: 控制（主线程调用；不等待网络）

    @objc(loadURL:muted:hls:userAgent:) public func load(url s: String, muted m: Bool, hls h: Bool, userAgent: String) {
        guard let e = engine, let u = URL(string: s) else {
            emit(6, 1)
            return
        }
        generation += 1
        url = u
        hls = h
        ua = userAgent
        vod = false
        vodHeaders = [:]
        vodStart = 0
        vodSpeed = 1
        muted = m
        gotFrame = false
        lastTime = -1
        lastW = 0
        lastH = 0
        retunes = 0
        retuning = false
        pausedState = false
        active = true
        view.isHidden = false
        e.volume = m ? 0 : 1
        let gen = generation
        Task { @MainActor [weak self] in await self?.start(u, gen: gen) }
    }

    private func start(_ u: URL, gen: Int) async {
        guard let e = engine, gen == generation else { return }
        var o = LoadOptions()
        o.autoplay = true
        o.deinterlaceMode = .auto               // 1080i：Metal bwdif 去隔行
        var startAt: Double? = nil
        if vod {
            // 点播：isLive = false，seek / 总长 / 倍速都可用
            o.isLive = false
            // 地址本身就是 .m3u8：直接交给原生 AVPlayer 路线（nativeRemoteHLS）。不设的话引擎要先用 FFmpeg 探测一遍、
            // 再查一遍是不是 HEVC-TS，最后还是改走这条路线（AE#154），白白多花起播时间；续播位置在这条路线上照样生效（AE#246），
            // 播不了的编码引擎自己会退回读取路线（nativeRemoteHLSIngestFallback 默认开）
            o.nativeRemoteHLS = hls
            if !hls {
                // MP4 / MKV 等走引擎的本机读取路线：缓冲够 1.5 秒、而且下载比播放快就开播，不等 AVPlayer 自己的保守估计（7.83+）
                o.vodStartsPromptly = true
                // 续播：开头只取 4 MB（默认 32 MB），跳到续播位置时不用重新握手
                if vodStart > 1 { o.boundsResumedHeadFetch = true }
            }
            if !vodHeaders.isEmpty { o.httpHeaders = vodHeaders }
            if vodStart > 1 { startAt = vodStart }
        } else {
            o.isLive = true
            o.liveJoinProfile = .fastZap        // 换台速度优先
            o.nativeRemoteHLS = hls             // HLS 交给 AVPlayer（HDR / PiP 级别的系统画质），TS 走引擎自己的读取
            if !ua.isEmpty { o.httpHeaders = ["User-Agent": ua] }
        }
        do {
            let probe = try await e.load(url: u, startPosition: startAt, options: o)
            guard gen == generation, active else { return }
            emit(0)
            if let c = probe?.videoCodecName, !c.isEmpty { emit(4, 0, 0, c) }
            if let f = probe?.videoFrameRate, f > 0 { emit(5, f) }
            e.volume = muted ? 0 : 1
            if vod, vodSpeed != 1 { e.setRate(Float(vodSpeed)) }
        } catch is CancellationError {
            // 新的 load / stop 取代了这一次：不是失败
            return
        } catch {
            guard gen == generation, active else { return }
            emit(6, 1, 0, String(describing: error))
        }
    }

    // MARK: 点播

    @objc(nptvLoadVODURL:muted:headers:startAt:speed:)
    public func loadVOD(url s: String, muted m: Bool, headers h: [String: String], startAt st: Double, speed sp: Double) {
        guard let e = engine, let u = URL(string: s) else {
            emit(6, 1, 0, "invalid url")
            return
        }
        generation += 1
        url = u
        // 路径以 .m3u8 结尾的才算 HLS（AVFoundation 按扩展名识别类型；只有参数里带 m3u8 的交给引擎自己判断）
        hls = u.path.lowercased().hasSuffix(".m3u8")
        ua = ""
        vod = true
        vodHeaders = h
        vodStart = st.isFinite ? max(0, st) : 0
        vodSpeed = sp > 0 ? sp : 1
        muted = m
        gotFrame = false
        lastTime = -1
        lastW = 0
        lastH = 0
        retunes = 0
        retuning = false
        pausedState = false
        active = true
        view.isHidden = false
        e.volume = m ? 0 : 1
        let gen = generation
        Task { @MainActor [weak self] in await self?.start(u, gen: gen) }
    }

    @objc(nptvSeekTo:) public func seekTo(_ seconds: Double) {
        guard active, vod, let e = engine, seconds.isFinite else { return }
        let gen = generation
        Task { @MainActor [weak self] in
            guard let self = self, gen == self.generation else { return }
            await e.seek(to: max(0, seconds))
        }
    }

    @objc(nptvSetSpeed:) public func setSpeed(_ speed: Double) {
        vodSpeed = speed > 0 ? speed : 1
        guard active, vod, let e = engine else { return }
        e.setRate(Float(vodSpeed))
        // setRate 在暂停时只记下速度，不会恢复播放；用户暂停着就保持暂停
        if pausedState { e.pause() }
    }

    @objc(nptvMediaPosition) public var mediaPosition: Double {
        guard active, let e = engine else { return 0 }
        let t = e.currentTime
        return t.isFinite ? max(0, t) : 0
    }

    @objc(nptvMediaDuration) public var mediaDuration: Double {
        guard active, let e = engine else { return 0 }
        let d = e.duration
        return d.isFinite && d > 0 ? d : 0
    }

    @objc(nptvMaxSpeed) public var maxSpeed: Double {
        guard let e = engine else { return 2 }
        return Double(e.maxSupportedRate)
    }

    @objc(stop) public func stop() {
        generation += 1
        active = false
        vod = false
        pausedState = false
        retuning = false
        guard let e = engine else { return }
        e.volume = 0
        e.stop(resetDisplayCriteria: false, finalTeardown: false)
    }

    @objc(setMuted:) public func setMuted(_ m: Bool) {
        muted = m
        engine?.volume = m ? 0 : 1
    }

    @objc(setPaused:) public func setPaused(_ p: Bool) {
        guard active, let e = engine else { return }
        pausedState = p
        if p { e.pause() } else { e.play() }
    }

    /// 后台：引擎自己处理（原生路径继续出声，软件路径转纯音频）。回到前台时，被系统拆掉的画面管线重建一次。
    @objc(setVideoEnabled:) public func setVideoEnabled(_ on: Bool) {
        guard on, active, let e = engine, e.needsForegroundVideoRestore else { return }
        Task { @MainActor in try? await e.reloadAtCurrentPosition() }
    }

    /// 0 原始比例（适应）· 1 铺满（裁切）· 2 拉伸
    @objc(setFillMode:) public func setFillMode(_ mode: Int) {
        switch mode {
        case 1: engine?.videoGravity = .resizeAspectFill
        case 2: engine?.videoGravity = .resize
        default: engine?.videoGravity = .resizeAspect
        }
    }

    @objc(snapshot:) public func snapshot(_ done: @escaping (UIImage?) -> Void) {
        guard active, let e = engine else { done(nil); return }
        Task { @MainActor in
            if let f = await e.captureDisplayedFrame() { done(UIImage(cgImage: f.image)) } else { done(nil) }
        }
    }
}
