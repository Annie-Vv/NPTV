import Foundation
import UIKit
import SwiftUI
import AVFoundation
import MediaPlayer
import AVKit
import CoreMedia
import MobileVLCKit

/// 播放引擎：三个内核。
/// MPV 内核（libmpv）：一个常驻核心，换台用 loadfile replace，结构上不串音；VideoToolbox 硬解 + gpu-next 渲染。
///   打不开 / 没画面的线路自动退回 VLC 再试，不算换线。
/// 系统内核（AVPlayer）：HLS 线路默认用它，硬件解码，HDR10 / HLG / 杜比视界原生显示，画中画、AirPlay 投画面。
/// VLC 内核：HTTP-TS（udpxy）、RTMP、RTSP、UDP/RTP 组播转发、TS 里的 H.265 等系统播不了的都交给它（VideoToolbox 硬解）。
/// 系统内核播不了的线路自动退回 VLC 再试，不算换线。
/// 线路出错或卡住超过 10 秒自动切下一条线路。
/// 所有 @Published 只在值真的变化时才赋值：播放中每秒好几次的时间回调不会让界面（菜单、面板）反复重绘闪烁。
@MainActor
final class PlayerController: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published private(set) var channel: Channel?
    @Published private(set) var lineIndex = 0
    /// 2.6.0：自动换线提示（PlayerScreen 看 seq 变化弹提示条）
    @Published private(set) var lineNotice = ""
    @Published private(set) var lineNoticeSeq = 0
    @Published private(set) var status = ""
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var videoSize: CGSize = .zero

    /// 2.5.0 回看 / 时移：正在看的回看节目（nil = 直播）
    struct CatchupPlay: Equatable {
        var title: String
        var start: Date
        /// 节目结束时间；时移是 distantFuture（一直追到直播）
        var end: Date
        var timeshift: Bool
    }
    @Published private(set) var catchup: CatchupPlay?
    /// 回看进度（单独的对象：每秒走一次，只有进度条订阅，播放页其他部分不跟着重绘）
    let catchupClock = CatchupClock()
    /// 上一个看的频道（“回上一台”）
    @Published private(set) var previousChannel: Channel?

    enum Core { case vlc, system, mpv, ks, aether }
    /// 当前用的内核
    @Published private(set) var core: Core = .vlc
    /// 当前线路的编码和动态范围（H.265 · HLG 之类）
    @Published private(set) var format = StreamFormat()
    /// 画中画进行中
    @Published private(set) var pipActive = false
    /// AirPlay 投画面中
    @Published private(set) var externalActive = false
    /// 画中画里点“还原”：重新打开播放页
    var restoreUI: (() -> Void)?
    /// 播放页是否在屏幕上（关掉播放页但画中画还在时继续播）
    var screenVisible = false { didSet { if oldValue != screenVisible { refreshAutoPiP() } } }
    let pip = PiPHub()

    /// 换台用的频道列表（播放页设置；锁屏 / 耳机 / 控制中心的上一首、下一首也用它）
    var zapList: [Channel] = []

    /// 视频容器：里面放 VLC 的画面和交给画中画的画面（AVSampleBufferDisplayLayer），两者二选一显示
    let videoView = UIView()
    private let vlcView = UIView()
    private let tapView = EnhancedVideoView(frame: .zero)
    private let sysView = PlayerLayerView(frame: .zero)
    // 系统内核
    private var sys: AVPlayer?
    private var sysObs: [NSKeyValueObservation] = []
    private var sysTimeObs: Any?
    private var sysNotes: [NSObjectProtocol] = []
    private var lastSysTime = CMTime.invalid
    private var vlcOnly = Set<String>()     // 系统内核播不了的线路，之后直接用 VLC
    // MPV 内核
    private var mpvBad = Set<String>()      // MPV 播不了 / 没画面的线路，之后直接用 VLC
    private var mpvVideoOK = false          // 当前 MPV 线路已经出画面
    private var mpvLastTime = -1.0
    // KSPlayer 内核
    private var ksBad = Set<String>()       // KSPlayer 播不了 / 没画面的线路，之后直接用 VLC
    private var ksVideoOK = false           // 当前 KSPlayer 线路已经出画面
    private var ksLastTime = -1.0
    // AetherEngine 内核（iOS 17.4+，NPTVAether 框架运行时加载）
    private var aetherBad = Set<String>()   // AetherEngine 播不了 / 没画面的线路，之后直接用 VLC
    private var aetherVideoOK = false       // 当前 AetherEngine 线路已经出画面
    private var aetherLastTime = -1.0
    private var aetherCodec = ""
    // VLC 画中画：把 VLC 画面交给 AVSampleBufferDisplayLayer
    private var pipTap = false
    private var pipTapFailed = false
    private var pendingPiP = 0              // 等画面出来后自动开画中画（剩余尝试次数）
    private var restoring = false
    private var player = VLCMediaPlayer()
    private var holder = UIView()            // 当前播放器的画面容器；旧播放器带着旧容器在后台回收
    private var lastProgress = Date()
    private var startedAt = Date()
    private var watchdog: Timer?
    private var triedLines = Set<Int>()
    // 稳定性：卡住先原线路重连一次；自动换到备用线路不覆盖记住的主线路；所有线路都失败再整轮重试
    private var lastReconnect = Date.distantPast
    private var linePlayed = false          // 当前线路这次连接出过画面
    private var everPlayed = false          // 这个频道这次出过画面
    private var autoSwitch = false          // 下一次 play 是自动换线
    private var keepPref = false            // 自动换线后，不把备用线路记成首选
    private var retryRounds = 0
    // 防串音闸门：旧播放器彻底停掉之前，新频道保持静音（最多等 2 秒，避免旧播放器卡在网络上时新台一直没声）
    private var retiring = 0
    private var retireStarted = Date.distantPast
    private var audioGateOpen: Bool { retiring == 0 || Date().timeIntervalSince(retireStarted) > 2 }
    private func syncAudioGate() {
        if core == .mpv {
            if let e = MPVEngine.existing, e.active { e.setMuted(!audioGateOpen) }
            return
        }
        if core == .ks {
            if let e = KSEngine.existing, e.active { e.setMuted(!audioGateOpen) }
            return
        }
        if core == .aether {
            if let e = AetherKernel.existing, e.active { e.setMuted(!audioGateOpen) }
            return
        }
        guard core == .vlc, player.media != nil else { return }
        let mute = !audioGateOpen
        if player.audio?.isMuted != mute { player.audio?.isMuted = mute }
        if !mute, (player.audio?.volume ?? 100) != 100 { player.audio?.volume = 100 }
    }
    private var lastSnap = Date.distantPast
    weak var store: Store?

    // VLC 把画面交给画中画（帧回调模式）
    private var tapMode = false
    private var tap: VLCFrameTap?

    // 暂停 / 后台
    private var userPaused = false { didSet { if oldValue != userPaused { refreshAutoPiP() } } }   // 用户手动暂停：看门狗不换线
    private var pausedAt: Date?             // 什么时候暂停的（能回看的频道：继续播放时从暂停的位置时移播放）
    private var inBackground = false        // 在后台：不截预览图
    private var resumeOnForeground = false  // 关闭后台播放时，回前台继续播
    private var remoteReady = false
    private var lastNowPlaying = ""

    // 2.5.0 音频打断（来电 / 语音消息 / Siri / 别的 App 出声）
    private var interruptObs: NSObjectProtocol?
    private var interrupted = false { didSet { if oldValue != interrupted { refreshAutoPiP() } } }   // 打断中：看门狗不计时、不换线
    private var wasPlayingBeforeInterrupt = false
    private var sleepObs: NSObjectProtocol?

    /// 内核正在播的地址（直播 = 线路地址；回看 = 按模板拼出来的回看地址）。内核事件按它对号
    private var playingURL: String?
    /// 这次起播的时间（日志里的第一帧耗时）
    private var lineStartAt = Date()
    // 回看内部状态
    private var catchupBase: Double = 0     // 当前这段从节目开头第几秒开始
    private var catchupPlayed: Double = 0   // 这段已经播了多少秒（墙钟，暂停 / 缓冲不算）
    private var catchupSegEnd = Date()      // 这段请求到哪个时间点为止
    private var catchupTried = Set<Int>()   // 回看失败过的线路
    private var lastTick = Date()
    // 2.6.2 本机时移（暂停续看）：暂停时才开始缓存
    private var tsRec: LiveTimeshiftRecorder?
    private var tsSnapEnd: Double = 0

    override init() {
        super.init()
        videoView.backgroundColor = .black
        videoView.isUserInteractionEnabled = false
        for v in [vlcView, tapView, sysView] as [UIView] {
            v.frame = videoView.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.isUserInteractionEnabled = false
            videoView.addSubview(v)
        }
        vlcView.backgroundColor = .black
        tapView.isHidden = true
        sysView.isHidden = true
        holder = makeHolder()
        player.drawable = holder
        player.delegate = self
        activateAudio()
        watchRoute()
        pip.onActive = { [weak self] on in self?.pipChanged(on) }
        pip.onRestore = { [weak self] in
            self?.restoring = true
            self?.restoreUI?()
        }
        pip.onSetPlaying = { [weak self] play in
            guard let self = self else { return }
            if play != self.engineIsPlaying { self.togglePause() }
        }
        observeInterruptions()
        // 睡眠定时到点：停止播放（VLC 照常后台回收）、关掉小窗和灵动岛；播放页自己收到通知后关闭
        sleepObs = NotificationCenter.default.addObserver(forName: .nptvSleepTimerFired, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self, self.channel != nil || self.pipActive else { return }
                LiveLog.i("睡眠定时", "到点，停止播放")
                self.stop()
            }
        }
    }

    private func makeHolder() -> UIView {
        let h = UIView(frame: vlcView.bounds)
        h.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        h.isUserInteractionEnabled = false
        h.backgroundColor = .clear
        vlcView.addSubview(h)
        return h
    }

    /// 2.6.2 音量均衡（VLC）：VLC 的音频滤镜是播放器实例级的，不能按单个媒体设置。
    /// 开关打开时，新播放器挂在一个带 normvol（音量归一）滤镜的 VLCLibrary 上；这个库只建一次、一直保留，
    /// 播放器照常每次起播新建、在后台回收（VLCReaper），库本身不随播放器释放。只调响度，不选音轨。
    private static var loudLibrary: VLCLibrary?
    private static func makeVLCPlayer(loudNorm: Bool) -> VLCMediaPlayer {
        guard loudNorm else { return VLCMediaPlayer() }
        if loudLibrary == nil {
            loudLibrary = VLCLibrary(options: ["--audio-filter=normvol", "--norm-buff-size=20", "--norm-max-level=2.0"])
        }
        guard let lib = loudLibrary else { return VLCMediaPlayer() }
        return VLCMediaPlayer(library: lib)
    }

    /// 换下当前播放器：主线程不等待，stop/销毁都在后台
    private func retirePlayer() {
        var keep: [AnyObject] = []
        if let t = tap { t.onFrame = nil; keep.append(t) }
        let old = player, oldHolder = holder
        oldHolder.isHidden = true
        player = Self.makeVLCPlayer(loudNorm: store?.loudNorm ?? false)
        holder = makeHolder()
        retiring += 1
        retireStarted = Date()
        VLCReaper.retire(old, keep: keep) { [weak self] in
            oldHolder.removeFromSuperview()
            guard let self = self else { return }
            self.retiring = max(0, self.retiring - 1)
            self.syncAudioGate()
        }
    }

    // MARK: 只在变化时发布

    private func setStatus(_ s: String) { if status != s { status = s } }
    private func setPlaying(_ v: Bool) {
        if isPlaying != v { isPlaying = v }
        // 2.6.1 没在播（停止 / 出错 / 换线中）也告诉画中画“已暂停”；小窗开着时换线的短暂停顿不翻成暂停键
        pip.setPaused(userPaused || channel == nil || (!v && !pipActive))
        refreshAutoPiP()
    }

    // MARK: 2.6.1 回桌面自动画中画的条件（任何一项变了都重新算）

    /// 只有“开关开 + 播放页在屏幕上 + 真在出画面播放（非暂停 / 出错 / 停止 / 被打断）”才允许回桌面自动开小窗
    private var autoPiPEligible: Bool {
        guard store?.autoPiP == true, PiPHub.supported else { return false }
        guard screenVisible, channel != nil, isPlaying, !userPaused, !interrupted else { return false }
        return core == .system || tapMode
    }

    private func refreshAutoPiP() { pip.setAuto(autoPiPEligible) }
    private func setFormat(_ f: StreamFormat) { if format != f { format = f } }
    private func setExternal(_ v: Bool) { if externalActive != v { externalActive = v } }
    private func setBuffering(_ v: Bool) { if isBuffering != v { isBuffering = v } }
    private func setVideoSize(_ v: CGSize) { if videoSize != v { videoSize = v } }
    private func setLine(_ i: Int) { if lineIndex != i { lineIndex = i } }

    /// 后台播放需要 .playback 音频会话（Info.plist 里已声明 audio 后台模式）
    private func activateAudio() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback)
        try? s.setActive(true)
    }

    // MARK: VLC 画中画（帧回调模式）

    /// 开了“回到桌面自动画中画”：VLC 一直把画面交给小窗准备（4K 台数据量太大，不做）
    private var autoTap: Bool {
        guard store?.autoPiP == true, PiPHub.supported, !pipTapFailed, VLCFrameTap.isAvailable else { return false }
        guard #available(iOS 17.0, *) else { return false }
        let n = (channel?.name ?? "").uppercased()
        return !(n.contains("4K") || n.contains("8K"))
    }

    /// VLC 要不要把画面交出来（画中画进行中 / 自动画中画准备）
    private var shouldTap: Bool {
        if pipTap, !pipTapFailed, VLCFrameTap.isAvailable, #available(iOS 17.0, *) { return true }
        return autoTap
    }

    /// 交画面的需要变了（回到前台、开关自动画中画）：重连当前线路切换渲染方式（约 1 秒）
    private func applyTap() {
        if shouldTap == tapMode { return }
        if channel != nil, player.media != nil || core == .system || core == .mpv || core == .ks || core == .aether {
            restartCurrent()
        } else {
            rebuildPlayer(tap: shouldTap)
        }
    }

    /// 原地重连当前在播的内容（直播线路，或回看的当前位置）
    private func restartCurrent() {
        if catchup != nil { _ = startCatchup(offset: catchupPos); return }
        if let u = currentURL { start(u) }
    }

    /// 重建 VLC 播放器：普通渲染 或 帧回调模式（只为画中画：画面原样送进显示层）
    private func rebuildPlayer(tap useTap: Bool) {
        retirePlayer()
        tap = nil
        if #available(iOS 17.0, *) { tapView.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil) }

        player.delegate = self
        tapMode = false
        if useTap, #available(iOS 17.0, *) {
            let t = VLCFrameTap()
            let renderer = FrameRenderer(renderer: tapView.displayLayer.sampleBufferRenderer)
            t.onFrame = { pb in renderer.show(pb) }
            if t.attach(to: player) {
                tap = t; tapMode = true
            } else {
                pipTap = false; pipTapFailed = true
                LiveLog.w("画中画", "VLC 交出画面失败，这次运行不再尝试 VLC 画中画")
            }
        }
        if !tapMode { player.drawable = holder }
        vlcView.isHidden = tapMode
        tapView.isHidden = !tapMode
    }

    // MARK: 播放

    func play(_ c: Channel, line: Int? = nil) {
        let isNewChannel = channel?.name != c.name
        // 换台时如果不在画中画，回到普通渲染（省电）
        if isNewChannel && !pipActive { pipTap = false }
        // 记住上一个台（“回上一台”来回切）
        if isNewChannel, let old = channel { previousChannel = old }
        if channel != c { channel = c }
        // play 一律是看直播：退出回看 / 时移（2.6.2 本机时移缓存一起删掉）
        endLocalTimeshift()
        if catchup != nil {
            catchup = nil
            catchupClock.reset()
        }
        userPaused = false
        pausedAt = nil
        resumeOnForeground = false
        if isNewChannel {
            triedLines = []
        }
        let auto = autoSwitch
        autoSwitch = false
        if isNewChannel {
            everPlayed = false
            retryRounds = 0
            lastReconnect = .distantPast
        }
        keepPref = auto && everPlayed
        let pref = store?.preferredLine[c.name] ?? 0
        let idx = min(max(line ?? (isNewChannel ? pref : lineIndex), 0), max(c.urls.count - 1, 0))
        setLine(idx)
        triedLines.insert(idx)
        if isNewChannel { lastSnap = Date().addingTimeInterval(-25) }
        guard c.urls.indices.contains(idx) else {
            // 频道没有任何地址：给出提示，不再静默
            stopEngines()
            setStatus(L("这个频道没有可用的线路"))
            setPlaying(false)
            setBuffering(false)
            LiveLog.e("起播", "\(c.name)：没有任何线路地址")
            return
        }
        if isNewChannel { LiveLog.i("换台", "\(c.name)（\(c.urls.count) 条线路，从线路 \(idx + 1) 开始）") }
        startPlayable(c.urls[idx])
        store?.markRecent(c)
    }

    /// 起播一个地址；系统内核的小窗里换到系统播不了的地址：改用 VLC 交出画面，小窗换到 VLC 画面上
    private func startPlayable(_ u: String) {
        let sysPiP = pipActive && core == .system
        if sysPiP && !(StreamProto.isHTTP(u) && wantsSystemIgnoringPiP(u)) {
            pipTap = true
        }
        start(u)
        if sysPiP && core == .vlc { swapPiPToVLC() }
    }

    /// 回上一台：在当前台和上一个台之间来回切。返回换到的频道
    @discardableResult
    func backToPrevious() -> Channel? {
        guard let p = previousChannel else { return nil }
        if !zapList.isEmpty, !zapList.contains(where: { $0.name == p.name }), let all = store?.channels,
           all.contains(where: { $0.name == p.name }) {
            // 上一个台不在当前换台列表里：换台列表回到全部频道，上下换台不会跳乱
            zapList = all
        }
        play(p)
        return p
    }

    private func wantsSystemIgnoringPiP(_ s: String) -> Bool {
        if vlcOnly.contains(s) { return false }
        switch store?.kernel ?? .auto {
        case .vlc, .mpv, .ks, .aether: return false
        case .auto: return StreamProto.isHLS(s) && airPlayOn   // 平时全用 VLC：换台最快；AirPlay 时 HLS 换系统内核投画面
        case .system: return StreamProto.isHTTP(s)
        }
    }

    /// 小窗从系统画面换到 VLC 画面：关掉旧小窗（不当作用户关闭），画面出来后在 VLC 画面上重开
    private var swappingPiP = false
    private func swapPiPToVLC() {
        guard tapMode else { pip.stop(); return }
        swappingPiP = true
        pip.stop()
        pendingPiP = 25
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.tryPendingPiP()
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            self?.swappingPiP = false
        }
    }

    /// 这条线路用不用系统内核
    /// 正在 AirPlay 到电视（系统内核才能投画面）
    private var airPlayOn: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    private func wantsSystem(_ s: String) -> Bool {
        if pipTap { return false }
        if s.lowercased().hasPrefix("file://") { return false }   // 2.6.2 本机时移列表：系统播放器不播本机 m3u8   // VLC 画中画需要 VLC 交出画面
        // 画中画进行中：小窗是哪个内核的就尽量留在哪个内核，避免小窗画面和声音对不上
        if pipActive && core == .vlc { return false }
        if vlcOnly.contains(s) { return false }
        switch store?.kernel ?? .auto {
        case .vlc, .mpv, .ks, .aether: return false
        case .auto: return StreamProto.isHLS(s) && airPlayOn   // 平时全用 VLC：换台最快；AirPlay 时 HLS 换系统内核投画面
        case .system: return StreamProto.isHTTP(s)
        }
    }

    /// 这条线路用不用 MPV 内核（在 wantsSystem 之后判断）
    private func wantsMPV(_ s: String) -> Bool {
        // 画面增强、画中画、自动画中画都要 VLC 交出画面（MPV 内核没有画中画）
        if shouldTap || pipTap || pipActive { return false }
        if mpvBad.contains(s) || !MPVEngine.available { return false }
        switch store?.kernel ?? .auto {
        case .mpv: return true
        case .auto: return MPVEngine.autoPreferred
        case .vlc, .system, .ks, .aether: return false
        }
    }

    /// 这条线路用不用 KSPlayer 内核（在 wantsSystem 之后判断）
    private func wantsKS(_ s: String) -> Bool {
        // 画面增强、VLC 画中画、自动画中画都要 VLC 交出画面（KSPlayer 内核暂不接画中画）
        if shouldTap || pipTap || pipActive { return false }
        if ksBad.contains(s) || !KSEngine.available { return false }
        switch store?.kernel ?? .auto {
        case .ks: return true
        case .auto: return KSEngine.autoPreferred && !MPVEngine.autoPreferred
        case .vlc, .system, .mpv, .aether: return false
        }
    }

    /// 这条线路用不用 AetherEngine 内核（在 wantsSystem 之后判断；只接 HTTP / HTTPS，其他协议引擎没有网络栈）
    private func wantsAether(_ s: String) -> Bool {
        // 画面增强、VLC 画中画、自动画中画都要 VLC 交出画面（AetherEngine 内核暂不接画中画）
        if shouldTap || pipTap || pipActive { return false }
        if !StreamProto.isHTTP(s) || aetherBad.contains(s) || !AetherKernel.available { return false }
        // AetherEngine 的直播接口只能带 User-Agent：要 Referer / Cookie 等请求头的线路交给 VLC（日志里写明原因）
        if needsExtraHeaders(s) { return false }
        switch store?.kernel ?? .auto {
        case .aether: return true
        case .auto: return AetherKernel.autoPreferred && !MPVEngine.autoPreferred && !KSEngine.autoPreferred
        case .vlc, .system, .mpv, .ks: return false
        }
    }

    /// 全局画面比例交给 VLC（16:9 / 4:3 / 21:9 强制比例；其他按原始比例）
    private static var aspectC: [String: UnsafeMutablePointer<CChar>] = [:]
    func applyAspect() {
        if core == .mpv { MPVEngine.existing?.setAspect(store?.aspect.vlc) }
        if core == .ks { KSEngine.existing?.setAspect(store?.aspect) }
        if core == .aether { AetherKernel.existing?.setAspect(store?.aspect) }
        guard let a = store?.aspect.vlc else { player.videoAspectRatio = nil; return }
        if Self.aspectC[a] == nil { Self.aspectC[a] = strdup(a) }
        player.videoAspectRatio = Self.aspectC[a]
    }

    /// AirPlay 连上 / 断开：自动模式下 HLS 线路切换内核（投画面 / 回到 VLC）
    private var routeObs: NSObjectProtocol?
    private func watchRoute() {
        guard routeObs == nil else { return }
        routeObs = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown
            Task { @MainActor in
                guard let self = self else { return }
                // 耳机拔掉 / 蓝牙耳机断开：和系统播放器一样暂停，不从手机外放出声
                if reason == .oldDeviceUnavailable, self.channel != nil, self.engineIsPlaying {
                    LiveLog.i("音频", "耳机断开，暂停")
                    self.userPaused = true
                    self.pausedAt = Date()
                    self.pauseEngine()
                    self.setPlaying(false)
                    self.pushLive()
                    return
                }
                guard self.store?.kernel == .auto, !self.pipActive, self.catchup == nil, let u = self.currentURL,
                      StreamProto.isHLS(u), let c = self.channel else { return }
                let want = self.wantsSystem(u)
                if want != (self.core == .system) {
                    LiveLog.i("内核", want ? "AirPlay 已连接：HLS 线路换系统内核投画面" : "AirPlay 已断开：回到 VLC")
                    self.play(c, line: self.lineIndex)
                }
            }
        }
    }

    private func setCore(_ e: Core) {
        if core != e { core = e }
        sysView.isHidden = e != .system
        // 点播正在用 MPV / KSPlayer 单例：不要隐藏它们的画面
        if !VODPlayer.ownsEngines {
            if let mv = MPVEngine.existing?.view { mv.isHidden = e != .mpv }
            if let kv = KSEngine.existing?.view { kv.isHidden = e != .ks }
        }
        if !VODPlayer.ownsEngines, let av = AetherKernel.existing?.view { av.isHidden = e != .aether }
        if e == .system || e == .mpv || e == .ks || e == .aether {
            vlcView.isHidden = true
            tapView.isHidden = true
        }
        pip.use(system: e == .system, playerLayer: sysView.playerLayer, sampleLayer: tapView.displayLayer,
                sampleReady: tapMode, auto: autoPiPEligible)
    }

    // MARK: 请求头（2.5.0：订阅里的 #EXTVLCOPT / |User-Agent= / http-header 等，按线路地址存在 Channel.headers）

    /// 当前线路的请求头（回看地址用它所属线路的请求头）
    private func lineHeaders(_ s: String) -> [String: String] {
        guard let c = channel else { return [:] }
        if let h = c.headers[s] { return h }
        if let u = currentURL, let h = c.headers[u] { return h }
        return [:]
    }

    private static func header(_ h: [String: String], _ name: String) -> String? {
        let l = name.lowercased()
        return h.first { $0.key.lowercased() == l }?.value
    }

    /// 除了 User-Agent 还要别的请求头（Referer / Cookie…）
    private func needsExtraHeaders(_ s: String) -> Bool {
        lineHeaders(s).keys.contains { $0.lowercased() != "user-agent" }
    }

    private static func coreName(_ c: Core) -> String {
        switch c {
        case .vlc: return "VLC"
        case .system: return "系统"
        case .mpv: return "MPV"
        case .ks: return "KSPlayer"
        case .aether: return "AetherEngine"
        }
    }

    /// 停掉所有内核（不清频道）
    private func stopEngines() {
        watchdog?.invalidate()
        retireSystem()
        stopMPV()
        stopKS()
        stopAether()
        if player.media != nil || tapMode { rebuildPlayer(tap: false) }
        playingURL = nil
    }

    private func start(_ s: String) {
        linePlayed = false
        playingURL = s
        lineStartAt = Date()
        catchupPlayed = 0
        retireSystem()
        setFormat(StreamFormat())
        defer {
            let hdr = lineHeaders(s)
            let hk = hdr.isEmpty ? "" : " · 请求头 " + hdr.keys.sorted().joined(separator: "/")
            let kind = catchup.map { $0.timeshift ? "时移" : "回看" } ?? "直播"
            LiveLog.i("起播", "\(channel?.name ?? "") · \(kind) · \(lineLabel) · 内核 \(Self.coreName(core))\(hk) · \(LiveLog.short(s))")
            if store?.kernel == .aether, core != .aether, StreamProto.isHTTP(s), needsExtraHeaders(s), AetherKernel.available {
                LiveLog.w("内核", "AetherEngine 的直播接口只能带 User-Agent，这条线路需要 Referer 等请求头，这次用 \(Self.coreName(core)) 播放")
            }
        }
        if wantsSystem(s), let url = URL(string: s) {
            stopMPV()
            stopKS()
            stopAether()
            if player.media != nil || tapMode { rebuildPlayer(tap: false) }   // 停掉 VLC
            startSystem(url, raw: s)
            return
        }
        if wantsMPV(s), URL(string: s) != nil, let e = MPVEngine.shared {
            stopKS()
            stopAether()
            if player.media != nil || tapMode { rebuildPlayer(tap: false) }   // 停掉 VLC（后台回收，防串音闸门照常生效）
            startMPV(e, raw: s)
            return
        }
        if wantsKS(s), URL(string: s) != nil, let e = KSEngine.shared {
            stopMPV()
            stopAether()
            if player.media != nil || tapMode { rebuildPlayer(tap: false) }   // 停掉 VLC（后台回收，防串音闸门照常生效）
            startKS(e, raw: s)
            return
        }
        if wantsAether(s), URL(string: s) != nil, let e = AetherKernel.shared {
            stopMPV()
            stopKS()
            if player.media != nil || tapMode { rebuildPlayer(tap: false) }   // 停掉 VLC（后台回收，防串音闸门照常生效）
            startAether(e, raw: s)
            return
        }
        stopMPV()
        stopKS()
        stopAether()
        let useTap = shouldTap
        rebuildPlayer(tap: useTap)   // 每次起播都换新播放器，旧的在后台回收，换台/换线不再卡主线程
        setCore(.vlc)
        guard let url = URL(string: s) else { recover(reason: L("地址无效")); return }
        activateAudio()
        setupRemote()
        let m = VLCMedia(url: url)
        let hdr = lineHeaders(s)
        // 网络缓冲 1.5 秒：起播快，同时能扛住小抖动
        var opts: [String: Any] = [
            "network-caching": 1500,
            "live-caching": 1500,
            "clock-jitter": 0,
            "clock-synchro": 0,
            "http-reconnect": true,
        ]
        // 硬件解码：H.264 / H.265 走 VideoToolbox，不支持的编码再用软解
        opts["codec"] = (store?.hwDecode ?? true) ? "videotoolbox,avcodec,all" : "avcodec,all"
        switch StreamProto.scheme(s) {
        case "rtsp": opts["rtsp-tcp"] = true
        case "rtmp", "rtmps": opts["rtmp-caching"] = 1500   // 旧版 VLC 选项，不认识会忽略
        default: break
        }
        // 兼容性：用和系统播放器一样的 UA，部分 CDN 会拦 VLC 默认 UA；订阅给了 UA / Referer 就用订阅的
        opts["http-user-agent"] = Self.header(hdr, "User-Agent") ?? Self.appleUA
        if let ref = Self.header(hdr, "Referer") ?? Self.header(hdr, "Referrer") { opts["http-referrer"] = ref }
        // 清晰度：自适应（多档）线路直接选最高一档（有分辨率上限时在上限内选最高），不从低清慢慢爬
        opts["adaptive-logic"] = "highest"
        // 换台从 GOP 中间接入时，软解会先吐出灰色花屏帧：不显示损坏帧，等到关键帧再出画面
        opts["avcodec-corrupted"] = false
        opts["avcodec-skip-frame"] = 0
        // 隔行信号（不少 IPTV 是 1080i）：自动识别后用 yadif2x 去隔行，50 帧流畅、无梳齿；逐行信号不处理
        // （硬解时 VideoToolbox 自己做时域去隔行，这里只在软解兜底时生效）
        opts["deinterlace"] = -1
        opts["deinterlace-mode"] = "yadif2x"
        opts["videotoolbox-temporal-deinterlacing"] = true
        // 2.6.0：不提供字幕功能——不渲染任何字幕（内嵌 / 闭路字幕 / 同名外挂文件都不显示），音频走默认轨
        opts["spu"] = false
        opts["sub-autodetect-file"] = false
        // 分辨率上限：自适应（多档）线路按这个选档
        let mh = store?.maxRes.height ?? -1
        opts["preferred-resolution"] = mh
        if mh > 0 { opts["adaptive-maxheight"] = mh }
        // 2.6.2 暂停续看：非 HLS 的直播流（HTTP-TS / RTSP / RTMP / UDP…）用 VLC 自带的 timeshift——
        // 暂停时 VLC 把收到的数据写进临时目录，继续时从暂停处接着播（只在暂停时写盘）。HLS 线路由 LiveTimeshiftRecorder 缓存
        if UserDefaults.standard.object(forKey: "timeshiftLocal") as? Bool ?? true, !StreamProto.isHLS(s) {
            opts["input-timeshift-path"] = NSTemporaryDirectory()
            opts["input-timeshift-granularity"] = 50 * 1024 * 1024
        }
        m.addOptions(opts)
        player.audio?.isMuted = !audioGateOpen
        player.audio?.volume = 100
        player.media = m
        applyAspect()
        setStatus(lineLabel + " " + L("连接中…"))
        setPlaying(false)
        setBuffering(true)
        setVideoSize(.zero)
        startedAt = Date()
        lastProgress = Date()
        player.play()
        startWatchdog()
    }

    // MARK: MPV 内核

    private func startMPV(_ e: MPVEngine, raw: String) {
        activateAudio()
        setupRemote()
        if e.view.superview !== videoView {
            e.view.frame = videoView.bounds
            e.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            videoView.addSubview(e.view)
        }
        e.onEvent = { [weak self] ev in self?.mpvEvent(ev, raw: raw) }
        setCore(.mpv)
        mpvVideoOK = false
        mpvLastTime = -1
        e.setVideoEnabled(!inBackground)
        e.normalizeAudio = store?.loudNorm ?? false   // 2.6.2 音量均衡
        e.load(raw, muted: !audioGateOpen, hwDecode: store?.hwDecode ?? true,
               maxHeight: store?.maxRes.height ?? -1, aspect: store?.aspect.vlc, headers: lineHeaders(raw))
        setStatus(lineLabel + " " + L("连接中…"))
        setPlaying(false)
        setBuffering(true)
        setVideoSize(.zero)
        startedAt = Date()
        lastProgress = Date()
        startWatchdog()
    }

    /// 换到别的内核 / 退出播放：停掉 MPV（核心保留）
    private func stopMPV() {
        // 点播正在用 MPV 单例：直播这边停止时不要把它停掉
        guard let e = MPVEngine.existing, !VODPlayer.ownsEngines else { return }
        e.onEvent = nil
        e.stop()
        e.view.isHidden = true
    }

    private func mpvEvent(_ ev: MPVEvent, raw: String) {
        guard core == .mpv, playingURL == raw else { return }
        switch ev {
        case .started:
            mpvVideoOK = false
            mpvLastTime = -1
        case .time(let t):
            if t == mpvLastTime { return }
            mpvLastTime = t
            if MPVEngine.existing?.paused == true { return }
            progressed()
            // 正在看的频道每 30 秒截一张，当作列表里的预览图（后台不截）
            if !inBackground, catchup == nil, mpvVideoOK, Date().timeIntervalSince(lastSnap) > 30, let c = channel {
                lastSnap = Date()
                let path = NSTemporaryDirectory() + "cur-\(UUID().uuidString).jpg"
                MPVEngine.existing?.screenshot(to: path)
                let name = c.name
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if let img = UIImage(contentsOfFile: path) { Thumbs.shared.put(name, img) }
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
            let res = videoSize.height > 0 ? " · \(Int(videoSize.height))p" : ""
            setStatus(lineLabel + res)
        case .buffering(let b):
            setBuffering(b)
        case .size(let w, let h):
            let sz = CGSize(width: w, height: h)
            guard h > 0, sz != videoSize else { return }
            mpvVideoOK = true
            setVideoSize(sz)
            if let c = channel {
                let old = store?.nowVideo
                let info = VideoInfo(channel: c.name, width: w, height: h, fps: old?.channel == c.name ? (old?.fps ?? 0) : 0)
                if store?.nowVideo != info { store?.nowVideo = info }
            }
        case .codec(let c):
            setFormat(StreamFormat(codec: Self.mpvCodec(c), range: ""))
        case .video(let on):
            if on { mpvVideoOK = true }
        case .fps(let f):
            guard f > 0, let c = channel, var info = store?.nowVideo, info.channel == c.name, abs(info.fps - f) > 0.5 else { return }
            info.fps = (f * 100).rounded() / 100
            store?.nowVideo = info
        case .ended(let err):
            if !linePlayed { mpvFailed(raw: raw) }   // 一次画面都没出过：可能是 MPV 不支持，同一条线路换 VLC
            else { recover(reason: err ? L("线路出错") : L("线路中断"), eof: !err) }
        }
    }

    /// MPV 播不了 / 没画面：同一条线路换 VLC 再试，不算换线
    private func mpvFailed(raw: String) {
        guard core == .mpv, playingURL == raw else { return }
        LiveLog.w("内核", "MPV 打不开 / 没出画面（\(MPVEngine.existing?.lastErrorText ?? "")），同一条线路改用 VLC")
        mpvBad.insert(raw)
        start(raw)
    }

    private static func mpvCodec(_ s: String) -> String {
        switch s.lowercased() {
        case "mpeg2video": return "MPEG-2"
        case "mpeg4": return "MPEG-4"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        default: return StreamFormat.codecName(s)
        }
    }

    // MARK: KSPlayer 内核

    private func startKS(_ e: KSEngine, raw: String) {
        activateAudio()
        setupRemote()
        if e.view.superview !== videoView {
            e.view.frame = videoView.bounds
            e.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            videoView.addSubview(e.view)
        }
        e.onEvent = { [weak self] ev in self?.ksEvent(ev, raw: raw) }
        setCore(.ks)
        ksVideoOK = false
        ksLastTime = -1
        e.setVideoEnabled(!inBackground)
        e.normalizeAudio = store?.loudNorm ?? false   // 2.6.2 音量均衡
        e.load(raw, muted: !audioGateOpen, hwDecode: store?.hwDecode ?? true,
               maxHeight: store?.maxRes.height ?? -1, aspect: store?.aspect, headers: lineHeaders(raw))
        setStatus(lineLabel + " " + L("连接中…"))
        setPlaying(false)
        setBuffering(true)
        setVideoSize(.zero)
        startedAt = Date()
        lastProgress = Date()
        startWatchdog()
    }

    /// 换到别的内核 / 退出播放：停掉 KSPlayer（播放器对象保留；关闭在 KSPlayer 后台队列里做，主线程不等）
    private func stopKS() {
        guard let e = KSEngine.existing, !VODPlayer.ownsEngines else { return }
        e.onEvent = nil
        e.stop()
        e.view.isHidden = true
    }

    private func ksEvent(_ ev: KSEvent, raw: String) {
        guard core == .ks, playingURL == raw else { return }
        switch ev {
        case .opened:
            break
        case .time(let t):
            if t == ksLastTime { return }
            ksLastTime = t
            if KSEngine.existing?.paused == true { return }
            // 有画面才算播起来（只有声音没画面时交给看门狗 4 秒后换 VLC）
            if ksVideoOK || inBackground { progressed() } else { lastProgress = Date() }
            // 正在看的频道每 30 秒截一张，当作列表里的预览图（后台不截）
            if !inBackground, catchup == nil, ksVideoOK, Date().timeIntervalSince(lastSnap) > 30, let c = channel {
                lastSnap = Date()
                let name = c.name
                KSEngine.existing?.snapshot { img in
                    if let img = img { Thumbs.shared.put(name, img) }
                }
            }
            let res = videoSize.height > 0 ? " · \(Int(videoSize.height))p" : ""
            setStatus(lineLabel + res)
        case .buffering(let b):
            setBuffering(b)
        case .firstFrame(let w, let h):
            ksVideoOK = true
            progressed()
            let sz = CGSize(width: w, height: h)
            guard h > 0, sz != videoSize else { return }
            setVideoSize(sz)
            if let c = channel {
                let old = store?.nowVideo
                let info = VideoInfo(channel: c.name, width: w, height: h, fps: old?.channel == c.name ? (old?.fps ?? 0) : 0)
                if store?.nowVideo != info { store?.nowVideo = info }
            }
        case .codec(let c):
            setFormat(StreamFormat(codec: Self.mpvCodec(c), range: ""))
        case .fps(let f):
            guard f > 0, let c = channel, var info = store?.nowVideo, info.channel == c.name, abs(info.fps - f) > 0.5 else { return }
            info.fps = (f * 100).rounded() / 100
            store?.nowVideo = info
        case .ended(let err):
            if !linePlayed { ksFailed(raw: raw) }   // 一次画面都没出过：可能是 KSPlayer 不支持，同一条线路换 VLC
            else { recover(reason: err ? L("线路出错") : L("线路中断"), eof: !err) }
        }
    }

    /// KSPlayer 播不了 / 没画面：同一条线路换 VLC 再试，不算换线
    private func ksFailed(raw: String) {
        guard core == .ks, playingURL == raw else { return }
        LiveLog.w("内核", "KSPlayer 打不开 / 4 秒没出画面（\(KSEngine.existing?.lastErrorText ?? "")），同一条线路改用 VLC")
        ksBad.insert(raw)
        start(raw)
    }

    // MARK: AetherEngine 内核

    /// 和 VLC 一样的 UA：部分 CDN 会拦不认识的 UA
    private static let appleUA = "AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)"

    private func startAether(_ e: AetherKernel, raw: String) {
        activateAudio()
        setupRemote()
        if e.view.superview !== videoView {
            e.view.frame = videoView.bounds
            e.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            videoView.addSubview(e.view)
        }
        e.onEvent = { [weak self] ev in self?.aetherEvent(ev, raw: raw) }
        setCore(.aether)
        aetherVideoOK = false
        aetherLastTime = -1
        aetherCodec = ""
        e.load(raw, muted: !audioGateOpen, hls: StreamProto.isHLS(raw),
               userAgent: Self.header(lineHeaders(raw), "User-Agent") ?? Self.appleUA, aspect: store?.aspect)
        setStatus(lineLabel + " " + L("连接中…"))
        setPlaying(false)
        setBuffering(true)
        setVideoSize(.zero)
        startedAt = Date()
        lastProgress = Date()
        startWatchdog()
    }

    /// 换到别的内核 / 退出播放：停掉 AetherEngine（引擎保留，下次直接 load）
    private func stopAether() {
        // 点播正在用这个单例：直播不去停它
        guard let e = AetherKernel.existing, !VODPlayer.ownsEngines else { return }
        e.onEvent = nil
        if e.active { e.stop() }
        e.view.isHidden = true
    }

    private func aetherEvent(_ ev: AetherEvent, raw: String) {
        guard core == .aether, playingURL == raw else { return }
        switch ev {
        case .opened:
            break
        case .time(let t):
            if t == aetherLastTime { return }
            aetherLastTime = t
            if AetherKernel.existing?.paused == true { return }
            // 有画面才算播起来（只有声音没画面时交给看门狗 4 秒后换 VLC）
            if aetherVideoOK || inBackground { progressed() } else { lastProgress = Date() }
            // 正在看的频道每 30 秒截一张，当作列表里的预览图（后台不截）
            if !inBackground, catchup == nil, aetherVideoOK, Date().timeIntervalSince(lastSnap) > 30, let c = channel {
                lastSnap = Date()
                let name = c.name
                AetherKernel.existing?.snapshot { img in
                    if let img = img { Thumbs.shared.put(name, img) }
                }
            }
            let res = videoSize.height > 0 ? " · \(Int(videoSize.height))p" : ""
            setStatus(lineLabel + res)
        case .buffering(let b):
            setBuffering(b)
        case .firstFrame(let w, let h):
            aetherVideoOK = true
            progressed()
            aetherSize(w, h)
        case .size(let w, let h):
            aetherSize(w, h)
        case .codec(let c):
            aetherCodec = Self.mpvCodec(c)
            setFormat(StreamFormat(codec: aetherCodec, range: format.range))
        case .range(let r):
            let name: String
            switch r {
            case "DV": name = "Dolby Vision"
            case "HDR10+": name = "HDR10"
            default: name = r
            }
            setFormat(StreamFormat(codec: aetherCodec, range: name))
        case .fps(let f):
            guard f > 0, let c = channel, var info = store?.nowVideo, info.channel == c.name, abs(info.fps - f) > 0.5 else { return }
            info.fps = (f * 100).rounded() / 100
            store?.nowVideo = info
        case .ended(let err):
            if !linePlayed { aetherFailed(raw: raw) }   // 一次画面都没出过：可能是引擎不支持，同一条线路换 VLC
            else { recover(reason: err ? L("线路出错") : L("线路中断"), eof: !err) }
        }
    }

    private func aetherSize(_ w: Int, _ h: Int) {
        let sz = CGSize(width: w, height: h)
        guard h > 0, sz != videoSize else { return }
        setVideoSize(sz)
        if let c = channel {
            let old = store?.nowVideo
            let info = VideoInfo(channel: c.name, width: w, height: h, fps: old?.channel == c.name ? (old?.fps ?? 0) : 0)
            if store?.nowVideo != info { store?.nowVideo = info }
        }
    }

    /// AetherEngine 播不了 / 没画面：同一条线路换 VLC 再试，不算换线
    private func aetherFailed(raw: String) {
        guard core == .aether, playingURL == raw else { return }
        LiveLog.w("内核", "AetherEngine 打不开 / 4 秒没出画面（\(AetherKernel.existing?.lastErrorText ?? "")），同一条线路改用 VLC")
        aetherBad.insert(raw)
        start(raw)
    }

    // MARK: 系统内核（AVPlayer）

    private func startSystem(_ url: URL, raw: String) {
        activateAudio()
        setupRemote()
        let hdr = lineHeaders(raw)
        let item = hdr.isEmpty ? AVPlayerItem(url: url)
            : AVPlayerItem(asset: AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": hdr]))
        item.preferredForwardBufferDuration = 2   // 直播：少缓冲一点，起播快、延迟低
        item.preferredPeakBitRate = 0             // 不限码率：4K / 高码率档位也能选
        if let r = store?.maxRes, r != .auto { item.preferredMaximumResolution = r.size }
        let p = AVPlayer(playerItem: item)
        p.allowsExternalPlayback = true            // AirPlay 投画面
        p.usesExternalPlaybackWhileExternalScreenIsActive = true
        p.automaticallyWaitsToMinimizeStalling = true
        sys = p
        sysView.playerLayer.player = p
        setCore(.system)
        sysObs = [
            item.observe(\.status, options: [.new]) { [weak self] it, _ in
                let st = it.status
                Task { @MainActor in self?.sysStatus(st, raw: raw) }
            },
            item.observe(\.presentationSize, options: [.new]) { [weak self] it, _ in
                let sz = it.presentationSize
                Task { @MainActor in self?.sysSize(sz) }
            },
            p.observe(\.timeControlStatus, options: [.new]) { [weak self] pl, _ in
                let st = pl.timeControlStatus
                Task { @MainActor in self?.sysTCS(st) }
            },
            p.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] pl, _ in
                let on = pl.isExternalPlaybackActive
                Task { @MainActor in self?.setExternal(on) }
            },
        ]
        sysTimeObs = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.sysTick() }
        }
        let nc = NotificationCenter.default
        sysNotes = [
            nc.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.sysFailed(raw: raw) }
            },
            nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self, self.core == .system, self.playingURL == raw else { return }
                    self.recover(reason: L("线路中断"), eof: true)
                }
            },
        ]
        setStatus(lineLabel + " " + L("连接中…"))
        setPlaying(false)
        setBuffering(true)
        setVideoSize(.zero)
        startedAt = Date()
        lastProgress = Date()
        p.play()
        startWatchdog()
    }

    private func retireSystem() {
        guard let p = sys else { return }
        sysObs.forEach { $0.invalidate() }
        sysObs = []
        if let o = sysTimeObs { p.removeTimeObserver(o) }
        sysTimeObs = nil
        sysNotes.forEach { NotificationCenter.default.removeObserver($0) }
        sysNotes = []
        p.pause()
        p.replaceCurrentItem(with: nil)
        sysView.playerLayer.player = nil
        sys = nil
        lastSysTime = .invalid
        setExternal(false)
    }

    private func sysStatus(_ st: AVPlayerItem.Status, raw: String) {
        guard core == .system, playingURL == raw else { return }
        if st == .failed { sysFailed(raw: raw) }
        else if st == .readyToPlay { SubtitlesOff.system(sys?.currentItem); readSysFormat() }
    }

    /// 系统内核播不了（比如 TS 里的 H.265、奇怪的封装），同一条线路换 VLC 再试，不算换线
    private func sysFailed(raw: String) {
        guard core == .system, playingURL == raw else { return }
        let err = sys?.currentItem?.error?.localizedDescription ?? "4 秒没播起来"
        LiveLog.w("内核", "系统内核播不了（\(err)），同一条线路改用 VLC")
        vlcOnly.insert(raw)
        start(raw)
    }

    private func sysTCS(_ st: AVPlayer.TimeControlStatus) {
        guard core == .system else { return }
        switch st {
        case .playing: setBuffering(false)
        case .waitingToPlayAtSpecifiedRate: if !isPlaying { setBuffering(true) }
        case .paused: setPlaying(false)
        @unknown default: break
        }
    }

    private func sysTick() {
        guard core == .system, let p = sys, p.timeControlStatus == .playing else { return }
        let t = p.currentTime()
        if t == lastSysTime { return }
        lastSysTime = t
        progressed()
        if videoSize.height <= 0, let sz = p.currentItem?.presentationSize, sz.height > 0 { sysSize(sz) }
        let res = videoSize.height > 0 ? " · \(Int(videoSize.height))p" : ""
        setStatus(lineLabel + res)
    }

    private func sysSize(_ s: CGSize) {
        guard core == .system, s.height > 0, s != videoSize else { return }
        setVideoSize(s)
        if let c = channel {
            let info = VideoInfo(channel: c.name, width: Int(s.width), height: Int(s.height), fps: sysFPS())
            if store?.nowVideo != info { store?.nowVideo = info }
        }
        readSysFormat()
    }

    private func sysFPS() -> Double {
        guard let tracks = sys?.currentItem?.tracks else { return 0 }
        for t in tracks {
            if let a = t.assetTrack, a.mediaType == .video, a.nominalFrameRate > 0 { return Double(a.nominalFrameRate) }
        }
        return 0
    }

    /// 编码和动态范围：先看视频轨的格式描述，HLS 拿不到时看当前档位的属性
    private func readSysFormat() {
        guard let item = sys?.currentItem else { return }
        for t in item.tracks {
            guard let a = t.assetTrack, a.mediaType == .video, !a.formatDescriptions.isEmpty else { continue }
            let fds = a.formatDescriptions as! [CMFormatDescription]
            if let fd = fds.first { setFormat(StreamFormat.from(fd)); return }
        }
        guard let asset = item.asset as? AVURLAsset else { return }
        let vs = asset.variants
        guard !vs.isEmpty else { return }
        let h = videoSize.height
        let v = vs.first(where: { ($0.videoAttributes?.presentationSize.height ?? 0) == h && h > 0 })
            ?? vs.max(by: { ($0.peakBitRate ?? 0) < ($1.peakBitRate ?? 0) })
        guard let attrs = v?.videoAttributes else { return }
        var f = StreamFormat()
        if let cc = attrs.codecTypes.first { f.codec = StreamFormat.codecName(StreamFormat.fourCC(UInt32(cc))) }
        switch attrs.videoRange {
        case .pq: f.range = "HDR10"
        case .hlg: f.range = "HLG"
        default: f.range = "SDR"
        }
        setFormat(f)
    }

    // MARK: 画中画

    var pipSupported: Bool { PiPHub.supported }

    /// 播放页的画中画按钮。返回要提示给用户的文字（nil = 不用提示）
    @discardableResult
    func togglePiP() -> String? {
        if pipActive { pip.stop(); return nil }
        guard channel != nil else { return nil }
        guard PiPHub.supported else { return L("这台设备不支持画中画") }
        if core == .system || tapMode {
            if tapMode { pipTap = true }   // 已在交画面（自动画中画准备）：到后台也保持交出画面
            pip.start()
            if !pip.possible { pendingPiP = 10; tryPendingPiP() }
            return nil
        }
        // VLC 线路：切到“把画面交出来”的模式（重连一下当前线路），画面出来后自动进入画中画
        guard #available(iOS 17.0, *), VLCFrameTap.isAvailable, !pipTapFailed else { return L("这条线路暂时不支持画中画") }
        pipTap = true
        restartCurrent()
        guard tapMode else { pipTap = false; return L("这条线路暂时不支持画中画") }
        pendingPiP = 25
        tryPendingPiP()
        return L("正在准备画中画…")
    }

    private func tryPendingPiP() {
        guard pendingPiP > 0, !pipActive, channel != nil else { pendingPiP = 0; if !pipActive && swappingPiP && !screenVisible { swappingPiP = false; stop() }; return }
        if pip.possible {
            pendingPiP = 0
            swappingPiP = false
            pip.start()
            return
        }
        pendingPiP -= 1
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self?.tryPendingPiP()
        }
    }

    private func pipChanged(_ on: Bool) {
        if pipActive != on { pipActive = on }
        if on {
            Thumbs.shared.paused = true
            return
        }
        // 内核切换时换小窗：不是用户关的，别停
        if swappingPiP { return }
        // 画中画关掉了：如果播放页也不在（之前关掉了播放页），就停止播放；点“还原”回来的不停
        if !screenVisible && !restoring { stop() }
        restoring = false
    }

    var lineLabel: String {
        guard let c = channel else { return "" }
        // 订阅里给了线路名（$名字）就显示线路名
        if c.urls.indices.contains(lineIndex), let n = c.lineNames[c.urls[lineIndex]], !n.isEmpty {
            return c.urls.count > 1 ? "\(n) \(lineIndex + 1)/\(c.urls.count)" : n
        }
        return c.urls.count > 1 ? LF("线路 %@", "\(lineIndex + 1)/\(c.urls.count)") : LF("线路 %@", "1")
    }

    // MARK: 2.6.0 截图 / GIF 取帧

    /// 当前内核取不到帧时的说明（nil = 可以取）
    var captureUnsupported: String? {
        if channel == nil || (!isPlaying && videoSize.height <= 0) { return L("还没有画面，出画面后再截图") }
        switch core {
        case .mpv: return MPVEngine.existing == nil ? L("MPV 内核不可用，无法截图") : nil
        case .ks: return KSEngine.existing == nil ? L("KSPlayer 内核不可用，无法截图") : nil
        case .aether: return AetherKernel.existing == nil ? L("AetherEngine 内核不可用，无法截图") : nil
        default: return nil
        }
    }

    /// 按当前内核取一帧。maxWidth 0 = 原尺寸
    func grabFrame(maxWidth: CGFloat, _ done: @escaping (UIImage?) -> Void) {
        switch core {
        case .vlc:
            if tapMode, #available(iOS 17.0, *), let pb = tap?.latest {
                // 2.6.6：CI 解码在后台队列，主线程只收回调
                FrameGrabber.imageAsync(pb, maxWidth: maxWidth, done); return
            }
            guard player.hasVideoOut else { done(nil); return }
            let path = FrameGrabber.tempPath("png")
            let w = Int32(maxWidth > 0 ? maxWidth : 0)
            player.saveVideoSnapshot(at: path, withWidth: w, andHeight: 0)
            FrameGrabber.waitFile(path, maxWidth: maxWidth, done)
        case .mpv:
            guard let m = MPVEngine.existing else { done(nil); return }
            // 2.6.6：GIF 帧一律 PNG（截图仍走老规则）；截图传 maxWidth 0、GIF 传 720，maxWidth > 0 即 GIF
            let path = FrameGrabber.tempPath(CaptureGIFLogic.frameFileExtension(isGIF: maxWidth > 0, maxWidth: Double(maxWidth)))
            m.screenshot(to: path)
            FrameGrabber.waitFile(path, timeout: 2, maxWidth: maxWidth, done)
        case .ks:
            guard let k = KSEngine.existing else { done(nil); return }
            k.snapshot { img in
                // 2.6.6：缩放在后台队列，只回主线程交付成帧
                DispatchQueue.global(qos: .userInitiated).async {
                    let scaled = img.map { FrameGrabber.scaled($0, maxWidth: maxWidth) }
                    DispatchQueue.main.async { done(scaled) }
                }
            }
        case .aether:
            guard let a = AetherKernel.existing else { done(nil); return }
            a.snapshot { img in
                // 2.6.6：缩放在后台队列，只回主线程交付成帧
                DispatchQueue.global(qos: .userInitiated).async {
                    let scaled = img.map { FrameGrabber.scaled($0, maxWidth: maxWidth) }
                    DispatchQueue.main.async { done(scaled) }
                }
            }
        case .system:
            FrameGrabber.grabAV(sys, maxWidth: maxWidth, done)
        }
    }

    /// 当前线路地址（测延迟用）
    var currentURL: String? {
        guard let c = channel, c.urls.indices.contains(lineIndex) else { return nil }
        return c.urls[lineIndex]
    }

    func switchLine() {
        guard let c = channel, c.urls.count > 1 else { return }
        pickLine((lineIndex + 1) % c.urls.count)
    }

    /// 手动选线路：直播换线；回看中就在新线路上接着回看（新线路不支持回看时回到直播）
    func pickLine(_ i: Int) {
        guard let c = channel, c.urls.indices.contains(i) else { return }
        LiveLog.i("换线", "手动切到线路 \(i + 1)")
        if catchup != nil, Catchup.url(channel: c, lineURL: c.urls[i], start: Date().addingTimeInterval(-60), end: Date()) != nil {
            setLine(i)
            catchupTried = []
            _ = startCatchup(offset: catchupPos)
            return
        }
        play(c, line: i)
    }

    /// 换台：d = +1 下一台，-1 上一台。返回换到的频道
    @discardableResult
    func zap(_ d: Int) -> Channel? {
        let list = zapList.isEmpty ? (store?.channels ?? []) : zapList
        guard !list.isEmpty else { return nil }
        let c: Channel
        if let i = list.firstIndex(where: { $0.name == channel?.name }) {
            c = list[(i + d + list.count * 2) % list.count]
        } else {
            // 当前台不在列表里：下一台从第一个开始，上一台从最后一个开始
            c = d > 0 ? list[0] : list[list.count - 1]
        }
        play(c)
        return c
    }

    /// 线路出问题：这条线路刚才能播，先原地重连一次（网络抖一下最常见，主线路画质最好）；
    /// 重连后还不行，再换下一条线路。eof = 流正常结束（回看播到段尾）
    private func recover(reason: String, eof: Bool = false) {
        if catchup != nil { catchupRecover(reason, eof: eof); return }
        if linePlayed, Date().timeIntervalSince(lastReconnect) > 45, let u = currentURL {
            lastReconnect = Date()
            LiveLog.w("看门狗", "\(reason)：原线路重连一次（\(lineLabel)）")
            setStatus(reason + "，" + L("重新连接…"))
            start(u)
            return
        }
        nextLine(reason: reason)
    }

    private func nextLine(reason: String) {
        guard let c = channel else { return }
        if triedLines.count >= c.urls.count {
            // 看过的频道：隔 2 秒从首选线路整轮再试，最多 3 轮（只有一条线路的频道也不会一卡就彻底停掉）
            if everPlayed && retryRounds < 3 {
                retryRounds += 1
                triedLines = []
                LiveLog.w("换线", "\(c.name)：\(reason)，所有线路都试过，2 秒后整轮重试（第 \(retryRounds) 轮）")
                setStatus(LF("%@，正在重试", reason))
                setBuffering(true)
                let name = c.name
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard let self = self, let cur = self.channel, cur.name == name, !self.userPaused, self.catchup == nil else { return }
                    self.autoSwitch = true
                    self.play(cur, line: self.store?.preferredLine[name] ?? 0)
                }
                return
            }
            LiveLog.e("换线", "\(c.name)：所有线路都无法播放（\(reason)）")
            setStatus(LF("所有线路都无法播放（%@）", reason))
            setBuffering(false)
            watchdog?.invalidate()
            return
        }
        // 2.6.0：这条线路这次没出过画面就失败 → 记进体检结果；换线时先跳过体检判定的坏线
        if !linePlayed, let u = currentURL { LiveHealth.shared.noteFailed(u) }
        let badIdx = LiveHealth.shared.badIndices(c.urls)
        var n = (lineIndex + 1) % c.urls.count
        if let k = LineHealthLogic.nextIndex(count: c.urls.count, current: lineIndex, tried: triedLines, bad: badIdx) {
            n = k
        } else {
            while triedLines.contains(n) { n = (n + 1) % c.urls.count }
        }
        LiveLog.w("换线", "\(c.name)：\(reason)，自动切到线路 \(n + 1)")
        setStatus(LF("%@，切换到线路 %@", reason, "\(n + 1)"))
        let ln = c.lineNames[c.urls[n]].map { "\(n + 1) · \($0)" } ?? "\(n + 1)"
        lineNotice = LF("%@，已自动切换到线路 %@", reason, ln)
        lineNoticeSeq += 1
        autoSwitch = true
        play(c, line: n)
    }

    func stop() {
        if let c = channel { LiveLog.i("停止", c.name) }
        watchdog?.invalidate()
        pendingPiP = 0
        pipTap = false
        if pipActive { pip.stop() }
        // 2.6.1 停止：立即不许回桌面自动开小窗（之前这里 setCore 时 tapMode 还没清，自动画中画会一直开着，没在播也弹小窗）
        pip.disarm()
        retireSystem()
        stopMPV()
        stopKS()
        stopAether()
        setFormat(StreamFormat())
        setCore(.vlc)
        if player.media != nil || tapMode {
            retirePlayer()   // VLC 在后台 stop / 销毁
            tap = nil; tapMode = false
            player.delegate = self
            player.drawable = holder
            vlcView.isHidden = false
            tapView.isHidden = true
        }
        setPlaying(false)
        setBuffering(false)
        userPaused = false
        pausedAt = nil
        interrupted = false
        wasPlayingBeforeInterrupt = false
        resumeOnForeground = false
        playingURL = nil
        endLocalTimeshift()
        if catchup != nil { catchup = nil }
        catchupClock.reset()
        LiveNow.end()
        clearNowPlaying()
        channel = nil
        pip.disarm()
    }

    /// 内核是不是正在播
    var engineIsPlaying: Bool {
        switch core {
        case .system: return (sys?.rate ?? 0) > 0
        case .mpv: return (MPVEngine.existing?.active ?? false) && !(MPVEngine.existing?.paused ?? true)
        case .ks: return (KSEngine.existing?.active ?? false) && !(KSEngine.existing?.paused ?? true)
        case .aether: return (AetherKernel.existing?.active ?? false) && !(AetherKernel.existing?.paused ?? true)
        case .vlc: return player.isPlaying
        }
    }

    private func pauseEngine() {
        switch core {
        case .system: sys?.pause()
        case .mpv: MPVEngine.existing?.setPaused(true)
        case .ks: KSEngine.existing?.setPaused(true)
        case .aether: AetherKernel.existing?.setPaused(true)
        case .vlc: player.pause()
        }
    }

    private var hasMedia: Bool {
        switch core {
        case .system: return sys != nil
        case .mpv: return MPVEngine.existing?.active ?? false
        case .ks: return KSEngine.existing?.active ?? false
        case .aether: return AetherKernel.existing?.active ?? false
        case .vlc: return player.media != nil
        }
    }

    func togglePause() {
        if engineIsPlaying {
            userPaused = true
            pausedAt = Date()
            pauseEngine()
            setPlaying(false)
            beginLocalTimeshiftIfNeeded()
        } else {
            resume()
        }
        pushLive()
    }

    private func resume() {
        guard hasMedia else { return }
        let pausedFor = pausedAt.map { Date().timeIntervalSince($0) } ?? 0
        let from = pausedAt
        pausedAt = nil
        // 2.6.2 本机时移：暂停时开始缓存的，继续播放时从暂停处播本机缓存
        if catchup == nil, pausedFor > 3, let t = from, let r = tsRec {
            if r.hasContent {
                catchup = CatchupPlay(title: L("时移"), start: t, end: .distantFuture, timeshift: true)
                catchupTried = []
                LiveLog.i("时移", "\(channel?.name ?? "")：从暂停处接着播（本机缓存 \(Int(r.endOffset)) 秒）")
                if startLocalTimeshift(offset: 0) { return }
                catchup = nil
            }
            endLocalTimeshift()
        } else if catchup == nil, tsRec != nil {
            endLocalTimeshift()   // 只暂停了一下：直接接着播，不用缓存
        }
        // 2.6.2：VLC 播非 HLS 直播流时暂停期间由 VLC 自带 timeshift 缓存，直接接着播（不再走服务器回看）
        let vlcNativeTS = core == .vlc && !(playingURL.map(StreamProto.isHLS) ?? true)
            && (UserDefaults.standard.object(forKey: "timeshiftLocal") as? Bool ?? true)
        // 时移：能回看的频道在直播里暂停超过 10 秒，继续播放时从暂停的那一刻接着看（APTV 同款）
        if catchup == nil, !vlcNativeTS, pausedFor > 10, let t = from, channel?.supportsCatchup == true {
            startTimeshift(from: t)
            return
        }
        // 回看 / 时移里暂停太久（连接多半已被服务器断开）：在原来的位置重新请求
        if catchup != nil, pausedFor > 30 {
            userPaused = false
            catchupTried = []
            if startCatchup(offset: catchupPos) { return }
        }
        userPaused = false
        lastProgress = Date()
        startedAt = Date()
        activateAudio()
        switch core {
        case .system: sys?.play()
        case .mpv: MPVEngine.existing?.setPaused(false)
        case .ks: KSEngine.existing?.setPaused(false)
        case .aether: AetherKernel.existing?.setPaused(false)
        case .vlc: player.play()
        }
        pip.setPaused(false)
    }

    // MARK: 后台播放

    /// App 进入后台
    func enterBackground() {
        guard channel != nil, !inBackground else { return }
        inBackground = true
        // 画中画中：什么都不动，继续播
        if pipActive || pip.isActive { return }
        let allow = store?.backgroundPlay ?? true
        if !allow {
            if engineIsPlaying {
                userPaused = true
                pausedAt = Date()
                pauseEngine()
                setPlaying(false)
                resumeOnForeground = true
            }
            // 后台不播放时 App 很快会被系统挂起，挂起后再被划掉系统不会通知我们，
            // 所以这时就把灵动岛收掉，回到前台继续播放时再显示
            LiveNow.end()
            return
        }
        // 系统内核：画面层和播放器断开，系统才会让声音在后台继续播
        // （等一下再断开：自动画中画是在这之后才报告开始的）
        if core == .system {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self = self, self.inBackground, !self.pipActive, !self.pip.isActive, self.core == .system else { return }
                self.sysView.playerLayer.player = nil
            }
        }
        // MPV：后台关掉视频输出（iOS 不允许后台用 GPU，继续渲染可能被系统杀掉），声音继续
        if core == .mpv { MPVEngine.existing?.setVideoEnabled(false) }
        // KSPlayer：后台同样不显示画面，声音继续
        if core == .ks { KSEngine.existing?.setVideoEnabled(false) }
        // AetherEngine：后台由引擎自己处理（原生路径继续出声，软件路径转纯音频）
        if core == .aether { AetherKernel.existing?.setVideoEnabled(false) }
    }

    /// App 回到前台
    func enterForeground() {
        guard inBackground else { return }
        inBackground = false
        if core == .system, let p = sys, sysView.playerLayer.player !== p { sysView.playerLayer.player = p }
        MPVEngine.existing?.setVideoEnabled(true)
        if core == .mpv && !mpvVideoOK { startedAt = Date() }   // 后台起播的线路：给视频输出重新建立留时间
        KSEngine.existing?.setVideoEnabled(true)
        if core == .ks && !ksVideoOK { startedAt = Date() }
        if core == .aether { AetherKernel.existing?.setVideoEnabled(true) }
        if core == .aether && !aetherVideoOK { startedAt = Date() }
        guard channel != nil else { return }
        if resumeOnForeground {
            resumeOnForeground = false
            resume()
        }
        pushLive()
        if shouldTap != tapMode { applyTap() }
    }

    // MARK: 锁屏 / 控制中心 / 耳机

    private enum Remote { case play, pause, toggle, next, previous }

    private func remote(_ r: Remote) -> MPRemoteCommandHandlerStatus {
        guard channel != nil else { return .noActionableNowPlayingItem }
        switch r {
        case .play: if !engineIsPlaying { togglePause() }
        case .pause: if engineIsPlaying { togglePause() }
        case .toggle: togglePause()
        case .next: zap(1)
        case .previous: zap(-1)
        }
        return .success
    }

    private func setupRemote() {
        guard !remoteReady else { return }
        remoteReady = true
        let rc = MPRemoteCommandCenter.shared()
        let pairs: [(MPRemoteCommand, Remote)] = [
            (rc.playCommand, .play), (rc.pauseCommand, .pause), (rc.togglePlayPauseCommand, .toggle),
            (rc.nextTrackCommand, .next), (rc.previousTrackCommand, .previous),
        ]
        for (cmd, r) in pairs {
            cmd.isEnabled = true
            cmd.addTarget { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.remote(r) ?? .noActionableNowPlayingItem
                }
            }
        }
    }

    private func updateNowPlaying() {
        guard let c = channel else { return }
        let now = store?.nowNext(c).now
        var title = now?.title ?? L("直播中")
        if let cu = catchup { title = cu.timeshift ? L("时移") + " · " + title : L("回看") + " · " + cu.title }
        let key = "\(c.name)|\(title)|\(isPlaying)"
        if key == lastNowPlaying { return }
        lastNowPlaying = key
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: c.name,
            MPMediaItemPropertyAlbumTitle: "NPTV",
            MPNowPlayingInfoPropertyIsLiveStream: catchup == nil,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let img = Thumbs.shared.cached(c.name) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func clearNowPlaying() {
        lastNowPlaying = ""
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// 灵动岛 / 锁屏：内容没变就不会重复更新
    private func pushLive() {
        updateNowPlaying()
        guard let c = channel, let st = store, st.liveActivity else { return }
        // 在后台暂停了：App 随时会被挂起，挂起后被划掉不会有通知，先收掉灵动岛
        if inBackground && !isPlaying && userPaused { LiveNow.end(); return }
        let nn = st.nowNext(c)
        let q = videoSize.height > 0 ? "\(Int(videoSize.height))p" : ""
        LiveNow.show(channel: c.name, now: nn.now, next: nn.next, playing: isPlaying, quality: q)
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        // .common 模式：横屏滑动频道面板时看门狗、灵动岛照常走（默认模式在滑动时会停）
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
        lastTick = Date()
    }

    private func check() {
        guard channel != nil, hasMedia else { return }
        // 回看进度：真的在播才走（暂停 / 缓冲 / 打断不算）
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        lastTick = now
        if catchup != nil {
            if isPlaying, !userPaused, !interrupted, !isBuffering, dt > 0, dt < 3 { catchupPlayed += dt }
            updateCatchupClock()
        }
        pushLive()
        if userPaused || interrupted { return }
        let idle = Date().timeIntervalSince(lastProgress)
        // 起播 15 秒内没画面，或播放中卡住 10 秒，换线
        // 系统内核 10 秒没起来：同一条线路换 VLC 再试一次
        if core == .system && !isPlaying && Date().timeIntervalSince(startedAt) > 4, let u = playingURL { sysFailed(raw: u); return }
        // MPV 有声音没画面超过 4 秒：同一条线路换 VLC 再试一次（完全连不上的线路照常 8 秒换下一条，不多等）
        if core == .mpv, isPlaying, !mpvVideoOK, !inBackground, Date().timeIntervalSince(startedAt) > 4, let u = playingURL {
            mpvFailed(raw: u); return
        }
        // KSPlayer 4 秒还没出第一帧画面（不管有没有声音）：同一条线路换 VLC 再试一次
        if core == .ks, !ksVideoOK, !inBackground, Date().timeIntervalSince(startedAt) > 4, let u = playingURL {
            ksFailed(raw: u); return
        }
        // AetherEngine 4 秒还没出第一帧画面（不管有没有声音）：同一条线路换 VLC 再试一次
        if core == .aether, !aetherVideoOK, !inBackground, Date().timeIntervalSince(startedAt) > 4, let u = playingURL {
            aetherFailed(raw: u); return
        }
        // VLC 显示在播但 8 秒还没解出一帧画面（黑屏没声音，录屏里 4K 台出现过）：当作没连上，重连 / 换线
        if core == .vlc, isPlaying, videoSize.height <= 0, !inBackground, Date().timeIntervalSince(startedAt) > 8 {
            startedAt = Date()
            recover(reason: L("没有画面"))
            return
        }
        // 起播 8 秒没画面、或播放中卡住 8 秒：马上换下一条线路
        if !isPlaying && Date().timeIntervalSince(startedAt) > 8 { recover(reason: L("连接超时")) }
        else if isPlaying && idle > 5 && linePlayed && Date().timeIntervalSince(lastReconnect) > 45 { recover(reason: L("画面卡住")) }
        else if isPlaying && idle > 8 { recover(reason: L("画面卡住")) }
    }

    // MARK: 2.5.0 音频打断（来电 / 语音消息 / Siri / 别的 App 出声），四个内核都一样处理

    private func observeInterruptions() {
        guard interruptObs == nil else { return }
        interruptObs = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self = self, self.channel != nil,
                      let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    // 系统已经把声音停了：内核也暂停，播放键显示“播放”，看门狗不把它当卡住去换线
                    self.interrupted = true
                    if !self.userPaused, self.isPlaying || self.engineIsPlaying { self.wasPlayingBeforeInterrupt = true }
                    if self.hasMedia { self.pauseEngine() }
                    if self.pausedAt == nil { self.pausedAt = Date() }
                    self.setPlaying(false)
                    LiveLog.i("音频", "声音被打断（来电 / 消息 / 别的 App），暂停")
                    self.pushLive()
                } else {
                    self.interrupted = false
                    let o = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let should = AVAudioSession.InterruptionOptions(rawValue: o).contains(.shouldResume)
                    let bgOK = !self.inBackground || (self.store?.backgroundPlay ?? true)
                    if self.wasPlayingBeforeInterrupt, !self.userPaused, should, bgOK {
                        self.wasPlayingBeforeInterrupt = false
                        LiveLog.i("音频", "打断结束，继续播放")
                        self.resume()
                    } else if self.wasPlayingBeforeInterrupt {
                        // 系统没说可以恢复：保持暂停，等用户点播放（看门狗不换线）
                        self.wasPlayingBeforeInterrupt = false
                        self.userPaused = true
                        LiveLog.i("音频", "打断结束，系统未允许自动恢复，保持暂停")
                    }
                    self.lastProgress = Date()
                    self.startedAt = Date()
                    self.pushLive()
                }
            }
        }
    }

    // MARK: 2.5.0 回看 / 时移

    /// 回看进度（秒，从节目 / 时移起点算）
    var catchupPos: Double { catchupBase + catchupPlayed }

    /// 回看的总长：节目 = 节目时长；时移 = 起点到现在
    var catchupDuration: Double {
        guard let cu = catchup else { return 0 }
        if cu.timeshift, let r = tsRec { return r.endOffset }
        return cu.timeshift ? max(Date().timeIntervalSince(cu.start), 0) : max(cu.end.timeIntervalSince(cu.start), 0)
    }

    private func updateCatchupClock() {
        guard catchup != nil else { catchupClock.reset(); return }
        let d = catchupDuration
        catchupClock.set(position: min(catchupPos, d), duration: d, paused: userPaused || !isPlaying)
    }

    /// 能回看的线路地址：优先当前线路，再试其他没失败过的线路
    private func catchupTarget(start: Date, end: Date) -> (line: Int, url: String)? {
        guard let c = channel else { return nil }
        let order = [lineIndex] + c.urls.indices.filter { $0 != lineIndex }
        for i in order where c.urls.indices.contains(i) && !catchupTried.contains(i) {
            if let u = Catchup.url(channel: c, lineURL: c.urls[i], start: start, end: end) { return (i, u) }
        }
        return nil
    }

    /// 回看一个已经开始的节目（从节目开头播）。返回要提示的文字（nil = 已开始播放）
    @discardableResult
    func playCatchup(_ p: Programme) -> String? {
        guard let c = channel else { return nil }
        guard c.supportsCatchup else { return L("这个频道不支持回看") }
        guard p.start < Date().addingTimeInterval(-5) else { return L("节目还没开始") }
        let old = catchup
        catchupTried = []
        catchup = CatchupPlay(title: p.title, start: p.start, end: p.stop, timeshift: false)
        LiveLog.i("回看", "\(c.name) · \(p.title) · \(Fmt.hm.string(from: p.start))–\(Fmt.hm.string(from: p.stop))")
        if startCatchup(offset: 0) { return nil }
        catchup = old
        LiveLog.e("回看", "\(c.name)：没有支持回看的线路")
        return L("这个频道的线路都不支持回看")
    }

    /// 时移：从某个时间点接着看（直播里暂停后继续播放时用）
    private func startTimeshift(from t: Date) {
        guard let c = channel else { return }
        catchupTried = []
        catchup = CatchupPlay(title: L("时移"), start: t, end: .distantFuture, timeshift: true)
        LiveLog.i("时移", "\(c.name)：从 \(Fmt.hm.string(from: t)) 接着播")
        if !startCatchup(offset: 0) {
            // 线路都拼不出回看地址：回到直播
            LiveLog.w("时移", "\(c.name)：没有支持回看的线路，回到直播")
            play(c, line: lineIndex)
        }
    }

    /// 回看里拖进度条：在新位置重新请求（主流 IPTV 回看都是按时间重新拼地址，不依赖服务器支持拖动）
    func seekCatchup(to seconds: Double) {
        guard catchup != nil else { return }
        let t = min(max(seconds, 0), max(catchupDuration - 3, 0))
        LiveLog.i("回看", "跳到 \(Int(t)) 秒")
        catchupTried = []
        _ = startCatchup(offset: t)
    }

    /// 回到直播（回看 / 时移里点“返回直播”）
    func backToLive() {
        guard let c = channel else { return }
        LiveLog.i("回看", "\(c.name)：返回直播")
        triedLines = []
        play(c, line: store?.preferredLine[c.name] ?? lineIndex)
    }

    /// 从节目开头第 offset 秒起播一段回看；结束时间 = 节目结束和现在里早的那个（服务器一般不接受未来的结束时间）
    private func startCatchup(offset: Double) -> Bool {
        guard let cu = catchup else { return false }
        if cu.timeshift, tsRec != nil { return startLocalTimeshift(offset: offset) }
        let now = Date()
        let segStart = cu.start.addingTimeInterval(max(0, offset))
        let segEnd = min(cu.end, now)
        if segEnd.timeIntervalSince(segStart) < 3 {
            // 已经追到直播
            backToLive()
            return true
        }
        guard let t = catchupTarget(start: segStart, end: segEnd) else { return false }
        setLine(t.line)
        catchupBase = max(0, offset)
        catchupSegEnd = segEnd
        keepPref = true          // 回看用的线路不记成直播首选
        userPaused = false
        pausedAt = nil
        startPlayable(t.url)
        catchupPlayed = 0
        updateCatchupClock()
        return true
    }

    /// 回看出问题 / 播到段尾
    private func catchupRecover(_ reason: String, eof: Bool) {
        guard let cu = catchup else { return }
        if cu.timeshift, tsRec != nil { localTimeshiftRecover(reason, eof: eof); return }
        if eof && linePlayed {
            if catchupSegEnd < cu.end.addingTimeInterval(-5) {
                // 这段请求只到“当时的现在”（正在播的节目 / 时移）：还落后直播 10 秒以上就接着请求下一段，否则回直播
                if Date().timeIntervalSince(catchupSegEnd) > 10 {
                    catchupTried = []
                    _ = startCatchup(offset: catchupSegEnd.timeIntervalSince(cu.start))
                } else {
                    backToLive()
                }
                return
            }
            // 节目播完：下一个节目也已经播完就接着回看它，否则回直播（APTV 同款）
            if !cu.timeshift, let c = channel,
               let next = store?.programmes(for: c).first(where: { $0.start >= cu.end.addingTimeInterval(-30) && $0.start > cu.start }),
               next.stop <= Date() {
                LiveLog.i("回看", "节目播完，接着回看下一个：\(next.title)")
                playCatchup(next)
            } else {
                LiveLog.i("回看", "节目播完，回到直播")
                backToLive()
            }
            return
        }
        LiveLog.w("回看", "\(reason)（\(lineLabel)）")
        // 播过画面：先原地重连一次
        if linePlayed, Date().timeIntervalSince(lastReconnect) > 45 {
            lastReconnect = Date()
            setStatus(reason + "，" + L("重新连接…"))
            _ = startCatchup(offset: catchupPos)
            return
        }
        // 换一条支持回看的线路
        catchupTried.insert(lineIndex)
        if startCatchup(offset: catchupPos) {
            LiveLog.w("回看", "改用线路 \(lineIndex + 1)")
            return
        }
        LiveLog.e("回看", "\(channel?.name ?? "")：回看失败（\(reason)）")
        setStatus(LF("回看失败（%@）", reason))
        setPlaying(false)
        setBuffering(false)
        watchdog?.invalidate()
    }

    // MARK: VLCMediaPlayerDelegate

    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        Task { @MainActor in self.handleState() }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in self.handleTime() }
    }

    /// 画面在走：第一次走起来时记住这条能播的线路
    private func progressed() {
        lastProgress = Date()
        syncAudioGate()
        if !isPlaying {
            if !linePlayed {
                LiveLog.i("出画面", "\(channel?.name ?? "") · \(lineLabel) · \(Self.coreName(core)) · \(LiveLog.ms(lineStartAt)) ms")
            }
            setPlaying(true)
            setBuffering(false)
            userPaused = false
            if !linePlayed, let u = currentURL { LiveHealth.shared.notePlayed(u) }
            linePlayed = true
            everPlayed = true
            retryRounds = 0
            if let c = channel {
                if !keepPref, store?.preferredLine[c.name] != lineIndex { store?.preferredLine[c.name] = lineIndex }
                triedLines = [lineIndex]
            }
            pushLive()
        }
    }

    private func handleTime() {
        guard core == .vlc else { return }
        progressed()
        let s = player.videoSize
        if s != videoSize {
            setVideoSize(s)
            setFormat(vlcFormat())
            if let c = channel, s.height > 0 {
                let info = VideoInfo(channel: c.name, width: Int(s.width), height: Int(s.height),
                                     fps: tap?.fps ?? mediaFPS())
                if store?.nowVideo != info { store?.nowVideo = info }
            }
        }
        // 在后台 / 回看时不截图（预览图是直播画面）
        if !inBackground && catchup == nil {
            // 交画面（画中画）模式下 VLC 截图可能失效：直接用最近一帧做预览图
            if tapMode, Date().timeIntervalSince(lastSnap) > 30, let pb = tap?.latest, let c = channel {
                lastSnap = Date()
                let name = c.name
                Task.detached(priority: .utility) {
                    let img = FrameSnapshot.image(pb)
                    await MainActor.run { if let img = img { Thumbs.shared.put(name, img) } }
                }
            }
            // 正在看的频道每 30 秒顺手截一张，当作列表里的预览图
            if !tapMode, Date().timeIntervalSince(lastSnap) > 30, player.hasVideoOut, let c = channel {
                lastSnap = Date()
                let path = NSTemporaryDirectory() + "cur-\(UUID().uuidString).png"
                player.saveVideoSnapshot(at: path, withWidth: 480, andHeight: 0)
                let name = c.name
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if let img = UIImage(contentsOfFile: path) { Thumbs.shared.put(name, img) }
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }
        let res = videoSize.height > 0 ? " · \(Int(videoSize.height))p" : ""
        setStatus(lineLabel + res)
    }

    /// 从媒体信息里读帧率（读不到返回 0）
    private func mediaFPS() -> Double {
        guard let tracks = player.media?.tracksInformation else { return 0 }
        for t in tracks {
            guard let d = t as? [AnyHashable: Any] else { continue }
            let num = (d["frame_rate"] as? NSNumber)?.doubleValue ?? 0
            let den = (d["frame_rate_den"] as? NSNumber)?.doubleValue ?? 0
            if num > 0 && den > 0 { return num / den }
        }
        return 0
    }

    /// VLC 线路的编码（VLC 会把 HDR 转成普通画面显示，所以不标 HDR）
    private func vlcFormat() -> StreamFormat {
        guard let tracks = player.media?.tracksInformation else { return StreamFormat() }
        for t in tracks {
            guard let d = t as? [AnyHashable: Any], (d["type"] as? String) == "video" else { continue }
            let cc = (d["codec"] as? NSNumber)?.uint32Value ?? 0
            return StreamFormat(codec: StreamFormat.codecName(StreamFormat.vlcFourCC(cc)), range: "")
        }
        return StreamFormat()
    }

    private func handleState() {
        guard core == .vlc else { return }
        switch player.state {
        case .error: recover(reason: L("线路出错"))
        case .ended: recover(reason: L("线路中断"), eof: true)
        case .buffering: setBuffering(!isPlaying)
        case .paused: setPlaying(false)
        case .stopped: break
        default: break
        }
    }

    // MARK: 2.6.2 本机时移（暂停续看）

    /// 用户在直播里按暂停：HLS 线路 + VLC / MPV / KSPlayer 内核开始把直播片段缓存到临时目录。
    /// 平时不缓存（不耗电不耗流量）；系统内核用 AVPlayer 自己的暂停缓冲；AetherEngine 不支持，继续时回到直播。
    private func beginLocalTimeshiftIfNeeded() {
        guard catchup == nil, tsRec == nil, let c = channel, let u = playingURL else { return }
        guard UserDefaults.standard.object(forKey: "timeshiftLocal") as? Bool ?? true else { return }
        guard [.vlc, .mpv, .ks].contains(core), StreamProto.isHLS(u) else {
            if core == .aether { LiveLog.i("时移", "AetherEngine 内核不支持本机暂停续看，继续播放时回到直播") }
            return
        }
        let r = LiveTimeshiftRecorder(source: u, headers: lineHeaders(u), maxHeight: store?.maxRes.height ?? -1)
        tsRec = r
        LiveLog.i("时移", "\(c.name)：暂停，开始本机缓存")
        r.start()
    }

    /// 结束本机时移：停止下载、删除缓存
    private func endLocalTimeshift() {
        guard let r = tsRec else { return }
        tsRec = nil
        tsSnapEnd = 0
        r.stop()
        LiveLog.i("时移", "删除本机缓存")
    }

    /// 从时间轴第 offset 秒播本机缓存（写一份到当前缓存末尾的列表）；已追到缓存末尾就回直播
    private func startLocalTimeshift(offset: Double) -> Bool {
        guard let r = tsRec else { return false }
        if r.failed && !r.hasContent { return false }
        let o = min(max(offset, r.startOffset), r.endOffset)
        if r.endOffset - o < 2 {
            backToLive()
            return true
        }
        guard let snap = r.snapshot(from: o) else { return false }
        catchupBase = snap.base
        tsSnapEnd = snap.end
        keepPref = true
        userPaused = false
        pausedAt = nil
        startPlayable(snap.url.absoluteString)
        catchupPlayed = 0
        updateCatchupClock()
        return true
    }

    /// 本机时移播到这份列表末尾 / 出错
    private func localTimeshiftRecover(_ reason: String, eof: Bool) {
        guard let r = tsRec else { backToLive(); return }
        if eof && linePlayed {
            // 缓存在继续：后面还有新片段就接着播，否则已追上直播
            if r.endOffset - tsSnapEnd > 2 {
                _ = startLocalTimeshift(offset: tsSnapEnd)
            } else {
                LiveLog.i("时移", "已追上直播")
                backToLive()
            }
            return
        }
        LiveLog.w("时移", "本机缓存播放出错（\(reason)）")
        if linePlayed, Date().timeIntervalSince(lastReconnect) > 45 {
            lastReconnect = Date()
            if startLocalTimeshift(offset: catchupPos) { return }
        }
        setStatus(L("暂停续看失败，回到直播"))
        backToLive()
    }
}

/// 视频容器：视频层按 16:9 摆放。
/// 适应 = 完整显示（可能有黑边）；填充 = 等比放大铺满、裁掉边缘；拉伸 = 拉满整个区域、不裁切。
/// 用容器的大小 + 缩放实现，VLC 画面和增强画面（AVSampleBufferDisplayLayer）都一样生效。
final class VideoHost: UIView {
    var mode: FitMode = .fit { didSet { if mode != oldValue { setNeedsLayout() } } }
    var aspect: CGFloat = 16.0 / 9.0
    weak var video: UIView?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let v = video, bounds.width > 0, bounds.height > 0 else { return }
        let b = bounds
        let wider = b.width / b.height > aspect
        var w: CGFloat
        var h: CGFloat
        var sx: CGFloat = 1
        var sy: CGFloat = 1
        switch mode {
        case .fit:
            if wider { h = b.height; w = h * aspect } else { w = b.width; h = w / aspect }
        case .fill:
            if wider { w = b.width; h = w / aspect } else { h = b.height; w = h * aspect }
        case .stretch:
            // 先按“适应”摆好 16:9 画面，再把短的一边拉满
            if wider { h = b.height; w = h * aspect } else { w = b.width; h = w / aspect }
            sx = b.width / w
            sy = b.height / h
        }
        v.transform = .identity
        v.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        v.center = CGPoint(x: b.midX, y: b.midY)
        if abs(sx - 1) > 0.001 || abs(sy - 1) > 0.001 { v.transform = CGAffineTransform(scaleX: sx, y: sy) }
    }
}

struct VideoSurface: UIViewRepresentable {
    let controller: PlayerController
    var mode: FitMode
    var aspect: CGFloat = 16.0 / 9.0
    func makeUIView(context: Context) -> VideoHost {
        let host = VideoHost()
        host.backgroundColor = .black
        host.clipsToBounds = true
        host.isUserInteractionEnabled = false
        let v = controller.videoView
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = true
        v.autoresizingMask = []
        host.addSubview(v)
        host.video = v
        host.mode = mode
        host.aspect = aspect
        return host
    }
    func updateUIView(_ uiView: VideoHost, context: Context) {
        if uiView.video?.superview !== uiView {
            let v = controller.videoView
            v.removeFromSuperview()
            v.autoresizingMask = []
            uiView.addSubview(v)
            uiView.video = v
            uiView.setNeedsLayout()
        }
        uiView.mode = mode
        if abs(uiView.aspect - aspect) > 0.001 { uiView.aspect = aspect; uiView.setNeedsLayout() }
    }
}
