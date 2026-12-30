import AVFoundation
import Foundation
import UIKit

// KSPlayer 内核（KSPlayer 2.3.4 源码，GPL-3.0，kingslay；vendored 在 KSCore/KSPlayer，只取播放核心 KSMEPlayer）。
// - 和 MPV 一起放在 NPTVMPV 动态框架里，直接用 MPVKit 自带的 FFmpeg（n9.1）静态库：两个内核共用一份 FFmpeg，
//   和 MobileVLCKit 的旧版 FFmpeg 隔离方式与 MPV 完全一样（App 只看得到下面这个 Swift 接口）。
// - 整个 App 只有一个 KSMEPlayer，换台 = replace(url:)：旧台在 KSPlayer 自己的后台队列里关闭，
//   音频输出始终只有一个，结构上不会串音；主线程从不等待网络 / 解码线程。
// - 画面：VideoToolbox 硬解 → AVSampleBufferDisplayLayer（MetalPlayView），横竖屏跟随视图大小自动缩放。

public final class KSCore: NSObject {
    public enum Event {
        case opened                      // 线路已打开（找到音视频流）
        case firstFrame(Int, Int)        // 第一帧画面已经显示（宽、高）
        case time(Double)                // 播放时间在走（最多每 0.25 秒一次）
        case buffering(Bool)             // 因缓冲暂停 / 恢复
        case codec(String)               // 视频编码名（FFmpeg 的 codec 名：h264 / hevc / mpeg2video…）
        case fps(Double)
        case ended(error: Bool)          // 当前线路结束：error = 打不开 / 出错；false = 流断了（EOF）
    }

    /// 放进播放区域的容器视图（KSPlayer 的画面视图挂在里面，铺满）
    public let view: UIView
    public var onEvent: ((Event) -> Void)?
    public private(set) var active = false
    public private(set) var paused = false
    /// 最近一次出错结束时 KSPlayer 给的错误文字（点播日志用）
    public private(set) var lastErrorText = ""
    /// 本次起播的请求头（点播：Referer / User-Agent 等；直播为空）
    private var headers: [String: String] = [:]

    private var player: KSMEPlayer?
    private var muted = false
    private var videoOn = true
    private var hwDecode = true
    private var maxHeight = -1
    private var aspect: CGFloat?
    /// 点播：大缓冲、精确跳转、从上次位置开始
    private var vod = false
    private var startAt: Double = 0
    private var rate: Float = 1
    private var gotFrame = false
    private var opened = false
    private var lastTime = -1.0
    private var poll: Timer?
    /// 每次 load +1：旧线路晚到的回调一律忽略
    private var generation = 0

    public override init() {
        let v = KSContainerView(frame: .zero)
        v.backgroundColor = .black
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        view = v
        super.init()
        v.core = self
        KSCore.configureGlobals()
    }

    private static var configured = false
    private static func configureGlobals() {
        guard !configured else { return }
        configured = true
        KSOptions.logLevel = .error
        KSOptions.isClearVideoWhereReplace = true      // 换台先清掉旧台最后一帧，不闪旧画面
        KSOptions.canStartPictureInPictureAutomaticallyFromInline = false
        KSOptions.isPipPopViewController = false
        KSOptions.preferredFrame = true
        KSOptions.useSystemHTTPProxy = true
        // 直播：起播快、延迟低（默认 3 秒起播缓冲 / 30 秒最大缓冲是给点播用的）
        KSOptions.preferredForwardBufferDuration = 1.0
        KSOptions.maxBufferDuration = 12
        KSOptions.isSecondOpen = true
        KSOptions.hardwareDecode = true
    }

    // MARK: 控制（主线程调用；全部不等待网络 / 解码线程）

    /// 起播一条线路。已有播放器时直接 replace（旧线路在 KSPlayer 的后台队列里关闭）。
    public func load(_ urlString: String, muted m: Bool, hwDecode hw: Bool, maxHeight mh: Int, aspect a: CGFloat?,
                     startAt st: Double = 0, vod v: Bool = false, rate r: Float = 1, headers h: [String: String] = [:]) {
        vod = v
        headers = h
        lastErrorText = ""
        startAt = st
        rate = r
        guard let url = URL(string: urlString) else {
            lastErrorText = "地址无效"
            onEvent?(.ended(error: true))
            return
        }
        generation += 1
        hwDecode = hw
        maxHeight = mh
        aspect = a
        muted = m
        gotFrame = false
        opened = false
        lastTime = -1
        paused = false
        active = true
        let o = makeOptions()
        if let p = player {
            p.replace(url: url, options: o)
        } else {
            let p = KSMEPlayer(url: url, options: o)
            p.delegate = self
            player = p
        }
        guard let p = player else { return }
        p.isMuted = m
        p.playbackVolume = 1
        p.playbackRate = rate
        attachView()
        p.prepareToPlay()
        startPoll()
    }

    /// 停止当前线路（播放器对象保留，下次 load 直接 replace）。shutdown 的关闭工作在 KSPlayer 后台队列里做。
    public func stop() {
        generation += 1
        active = false
        paused = false
        poll?.invalidate()
        poll = nil
        guard let p = player else { return }
        p.isMuted = true
        p.pause()
        p.shutdown()
    }

    public func setMuted(_ m: Bool) {
        guard muted != m || player?.isMuted != m else { return }
        muted = m
        player?.isMuted = m
    }

    public func setPaused(_ pz: Bool) {
        guard active, let p = player else { return }
        paused = pz
        if pz { p.pause() } else { p.play() }
    }

    /// 后台：不显示画面（iOS 不允许后台用 GPU），声音继续。
    /// KSPlayer 的 AVSampleBufferDisplayLayer 在后台不画也不会被杀；这里把视图移出窗口并隐藏，回前台再放回来。
    public func setVideoEnabled(_ on: Bool) {
        guard videoOn != on else { return }
        videoOn = on
        player?.view?.isHidden = !on
        if on { attachView() }
    }

    /// 画面比例：nil = 原始比例；其他值 = 强制比例（16:9、4:3…）；fill = 铺满裁切；stretch = 拉伸
    public func setAspect(_ a: CGFloat?) {
        aspect = a
        layoutVideo()
    }

    /// 点播：总时长 / 当前位置（秒；直播为 0）
    public var duration: Double {
        guard active, let p = player else { return 0 }
        let d = p.duration
        return d.isFinite ? max(d, 0) : 0
    }

    public var currentTime: Double {
        guard active, let p = player else { return 0 }
        let t = p.currentPlaybackTime
        return t.isFinite ? max(t, 0) : 0
    }

    /// 点播：跳到第几秒（KSPlayer 在自己的队列里 seek，主线程不等）
    public func seek(to t: Double) {
        guard active, let p = player else { return }
        p.seek(time: max(t, 0)) { _ in }
    }

    public func setRate(_ r: Float) {
        rate = r
        player?.playbackRate = r
    }

    public enum Fill { case fit, fill, stretch }
    public var fill: Fill = .fit { didSet { layoutVideo() } }

    /// 2.5.0 音轨列表（id = trackID）。只在主线程读
    public var audioTracks: [(id: Int, name: String, language: String?, selected: Bool)] {
        guard let p = player else { return [] }
        return p.tracks(mediaType: .audio).map { t in
            (id: Int(t.trackID), name: t.name, language: t.languageCode, selected: t.isEnabled)
        }
    }

    /// 2.5.0 切换音轨
    public func selectAudioTrack(_ id: Int) {
        guard let p = player,
              let t = p.tracks(mediaType: .audio).first(where: { Int($0.trackID) == id }) else { return }
        p.select(track: t)
    }

    /// 当前画面截图（列表预览图用）
    public func snapshot(_ done: @escaping (UIImage?) -> Void) {
        // 当前显示的那一帧（主线程取帧，转图片在后台做）
        guard let mv = player?.view as? MetalPlayView, let pb = mv.pixelBuffer else { done(nil); return }
        DispatchQueue.global(qos: .utility).async {
            let img = pb.cgImage().map { UIImage(cgImage: $0) }
            DispatchQueue.main.async { done(img) }
        }
    }

    // MARK: 内部

    private func makeOptions() -> KSOptions {
        let o = NPTVKSOptions()
        o.maxHeight = maxHeight
        o.hardwareDecode = hwDecode
        o.asynchronousDecompression = false
        o.videoDisable = false
        o.isSecondOpen = true
        // 点播：缓冲 2 秒就开播；最多缓冲 30 秒（内存、流量、耗电都更省）
        o.preferredForwardBufferDuration = vod ? 2.0 : 1.0
        o.maxBufferDuration = vod ? 30 : 12
        o.isAccurateSeek = vod
        o.startPlayTime = vod ? startAt : 0
        o.autoSelectEmbedSubtitle = false
        o.registerRemoteControll = false         // 锁屏 / 控制中心由 NPTV 自己管
        o.canStartPictureInPictureAutomaticallyFromInline = false
        o.videoAdaptable = maxHeight <= 0        // 有分辨率上限时不自动升档
        // 探测：最多读 1 MB / 1 秒就开始播（默认 5 MB / 5 秒），起播更快（点播、直播都一样）
        o.probesize = 1_000_000
        o.maxAnalyzeDuration = 1_000_000
        // 和系统播放器一样的 UA（部分 CDN 拦截 FFmpeg / KSPlayer 默认 UA）
        o.userAgent = "AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)"
        // 网络：读超时 8 秒报错（交给 NPTV 换线），断流自动重连，重连最多等 2 秒
        o.formatContextOptions["rw_timeout"] = 8_000_000
        // 点播重连最多等 5 秒（TVBox 系 IJK / FFmpeg 播放器常用设置），直播 2 秒
        o.formatContextOptions["reconnect_delay_max"] = vod ? 5 : 2
        o.formatContextOptions["reconnect"] = 1
        o.formatContextOptions["reconnect_streamed"] = 1
        o.formatContextOptions["fflags"] = "+discardcorrupt"
        // RTSP 走 TCP（UDP 在移动网络 / NAT 后面常常收不到）
        o.formatContextOptions["rtsp_transport"] = "tcp"
        if vod {
            // 点播 HLS：新版 FFmpeg 只接受扩展名“像视频”的片段（extension_picky），
            // 很多资源站的片段没有扩展名或伪装成图片，会报 can't open input；放开限制（旧版 FFmpeg 不认识这两个选项会忽略）
            o.formatContextOptions["allowed_extensions"] = "ALL"
            o.formatContextOptions["extension_picky"] = 0
            // 片段连接复用：FFmpeg 的 HLS 默认已开（http_persistent），不另设 multiple_requests（KSPlayer 注明它会让部分网盘链接放不了）
        }
        // 点播请求头：User-Agent 替换默认值；Referer 和其他头走 FFmpeg 的 headers 选项
        // （KSOptions.referer 会写成 "Referer: xxx" 的 referer 值，FFmpeg 会再加一次前缀，所以不用它）
        for (k, v) in headers where !v.isEmpty {
            if k.lowercased() == "user-agent" { o.userAgent = v } else { o.appendHeader([k: v]) }
        }
        return o
    }

    private func attachView() {
        guard let pv = player?.view else { return }
        if pv.superview !== view {
            pv.removeFromSuperview()
            view.addSubview(pv)
        }
        pv.isHidden = !videoOn
        layoutVideo()
    }

    fileprivate func layoutVideo() {
        guard let pv = player?.view else { return }
        let b = view.bounds
        pv.transform = .identity
        switch fill {
        case .stretch:
            pv.contentMode = .scaleToFill
            pv.frame = b
        case .fill:
            pv.contentMode = .scaleAspectFill
            pv.frame = b
        case .fit:
            if let r = aspect, r > 0, b.width > 0, b.height > 0 {
                // 强制比例：先把视图本身做成这个比例（居中、不超出播放区域），里面按拉伸填满
                var w = b.width, h = b.width / r
                if h > b.height { h = b.height; w = h * r }
                pv.contentMode = .scaleToFill
                pv.frame = CGRect(x: b.midX - w / 2, y: b.midY - h / 2, width: w, height: h)
            } else {
                pv.contentMode = .scaleAspectFit
                pv.frame = b
            }
        }
    }

    /// 0.25 秒一次在主线程看一下播放时间、第一帧、帧率（KSPlayer 没有“第一帧已显示”回调）
    private func startPoll() {
        poll?.invalidate()
        let g = generation
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, self.generation == g else { return }
            self.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        poll = t
    }

    private func tick() {
        guard active, let p = player else { return }
        if !gotFrame, let mv = p.view as? MetalPlayView, let pb = mv.pixelBuffer {
            gotFrame = true
            let sz = MainActor.assumeIsolated { p.naturalSize }
            let w = sz.width > 0 ? Int(sz.width) : pb.width
            let h = sz.height > 0 ? Int(sz.height) : pb.height
            onEvent?(.firstFrame(w, h))
            if let v = p.tracks(mediaType: .video).first(where: { $0.isEnabled }) {
                if let ff = v as? FFmpegAssetTrack { onEvent?(.codec(ff.codecName)) }
                if v.nominalFrameRate > 0 { onEvent?(.fps(Double(v.nominalFrameRate))) }
            }
        }
        if paused { return }
        let ct = p.currentPlaybackTime
        if p.isPlaying, ct.isFinite, ct != lastTime {
            lastTime = ct
            onEvent?(.time(ct))
        }
    }

    deinit {
        poll?.invalidate()
    }
}

// MARK: KSPlayer 回调（KSMEPlayer 已经切到主线程）

extension KSCore: MediaPlayerDelegate {
    func readyToPlay(player: some MediaPlayerProtocol) {
        guard active, (player as AnyObject) === self.player else { return }
        opened = true
        attachView()
        if !paused { self.player?.play() }
        self.player?.isMuted = muted
        onEvent?(.opened)
    }

    func changeLoadState(player: some MediaPlayerProtocol) {
        guard active, opened, (player as AnyObject) === self.player else { return }
        onEvent?(.buffering(player.loadState == .loading))
    }

    func changeBuffering(player _: some MediaPlayerProtocol, progress _: Int) {}

    func playBack(player _: some MediaPlayerProtocol, loopCount _: Int) {}

    func finish(player: some MediaPlayerProtocol, error: Error?) {
        guard active, (player as AnyObject) === self.player else { return }
        // replace() 之后、新线路打开之前：旧线路关闭时的“结束”回调不算
        if !opened && error == nil { return }
        if let e = error {
            let ns = e as NSError
            var t = ns.localizedDescription
            // 2.3.1：FFmpeg 的真实原因（例如 Invalid data found / Server returned 403 / Connection refused），
            // 以前这里只显示“AVError 错误 1”，看不出为什么打不开
            if let av = ns.userInfo[NSUnderlyingErrorKey] as? AVError {
                t += " / " + (av.message.isEmpty ? "FFmpeg \(av.code)" : av.message + "（FFmpeg \(av.code)）")
            } else if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError { t += " / " + u.localizedDescription }
            lastErrorText = t + "（\(ns.domain) \(ns.code)）"
        } else {
            lastErrorText = ""
        }
        onEvent?(.ended(error: error != nil))
    }
}

/// 直播用的 KSOptions：分辨率上限内选最高一档
final class NPTVKSOptions: KSOptions {
    var maxHeight = -1

    override func wantedVideo(tracks: [MediaPlayerTrack]) -> Int? {
        guard maxHeight > 0 else { return nil }
        var best: (Int, CGFloat)?
        for (i, t) in tracks.enumerated() {
            guard let fd = t.formatDescription else { continue }
            let h = fd.naturalSize.height
            if h > 0, h <= CGFloat(maxHeight), best == nil || h > best!.1 { best = (i, h) }
        }
        return best?.0
    }
}

/// 容器：大小变了重新排 KSPlayer 的画面视图（强制比例需要按新大小重算）
final class KSContainerView: UIView {
    weak var core: KSCore?
    override func layoutSubviews() {
        super.layoutSubviews()
        if let c = core { c.layoutVideo() } else { subviews.forEach { $0.frame = bounds } }
    }
}
