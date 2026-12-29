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
    @Published private(set) var status = ""
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var videoSize: CGSize = .zero

    // 画面增强：用户在播放页打开的开关
    @Published private(set) var wantSR = false
    @Published private(set) var wantFI = false
    /// 增强实际状态，例如“超分 576p→1152p”“补帧 25→50fps”“当前频道不支持”
    @Published private(set) var enhanceStatus = ""
    /// 增强是否真的在跑
    @Published private(set) var enhanceActive = false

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
    var screenVisible = false
    let pip = PiPHub()

    /// 换台用的频道列表（播放页设置；锁屏 / 耳机 / 控制中心的上一首、下一首也用它）
    var zapList: [Channel] = []

    /// 视频容器：里面放 VLC 的画面和增强后的画面，两者二选一显示
    let videoView = UIView()
    private let vlcView = UIView()
    private let enhancedView = EnhancedVideoView(frame: .zero)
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

    // 增强管线
    private var tapMode = false
    private var tap: VLCFrameTap?
    private var engine: AnyObject?          // EnhanceEngine（iOS 26）
    private var unsupportedHere = false     // 这个频道已判定不支持，换台前不再尝试
    private var thermalObserver: NSObjectProtocol?

    // 暂停 / 后台
    private var userPaused = false          // 用户手动暂停：看门狗不换线
    private var inBackground = false        // 在后台：不做画面增强（不占 GPU）
    private var resumeOnForeground = false  // 关闭后台播放时，回前台继续播
    private var remoteReady = false
    private var lastNowPlaying = ""

    override init() {
        super.init()
        videoView.backgroundColor = .black
        videoView.isUserInteractionEnabled = false
        for v in [vlcView, enhancedView, sysView] as [UIView] {
            v.frame = videoView.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.isUserInteractionEnabled = false
            videoView.addSubview(v)
        }
        vlcView.backgroundColor = .black
        enhancedView.isHidden = true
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
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                                                 object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkThermal() }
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

    /// 换下当前播放器：主线程不等待，stop/销毁都在后台
    private func retirePlayer() {
        var keep: [AnyObject] = []
        if let t = tap { t.onFrame = nil; keep.append(t) }
        if let e = engine { keep.append(e) }
        let old = player, oldHolder = holder
        oldHolder.isHidden = true
        player = VLCMediaPlayer()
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
        pip.setPaused(!v && userPaused)
    }
    private func setFormat(_ f: StreamFormat) { if format != f { format = f } }
    private func setExternal(_ v: Bool) { if externalActive != v { externalActive = v } }
    private func setBuffering(_ v: Bool) { if isBuffering != v { isBuffering = v } }
    private func setVideoSize(_ v: CGSize) { if videoSize != v { videoSize = v } }
    private func setLine(_ i: Int) { if lineIndex != i { lineIndex = i } }
    private func setEnhanceStatus(_ s: String) { if enhanceStatus != s { enhanceStatus = s } }
    private func setEnhanceActive(_ v: Bool) { if enhanceActive != v { enhanceActive = v } }
    private func setWant(_ srIn: Bool, _ fi: Bool) {
        // 2.3.1：画质增强（超分）已整体移除，永远不开
        _ = srIn
        let sr = false
        if wantSR != sr { wantSR = sr }
        if wantFI != fi { wantFI = fi }
    }

    /// 后台播放需要 .playback 音频会话（Info.plist 里已声明 audio 后台模式）
    private func activateAudio() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback)
        try? s.setActive(true)
    }

    // MARK: 画面增强

    /// 播放页菜单：打开 / 关闭画质增强、帧率增强
    func setEnhance(superRes: Bool, frameInterp: Bool) {
        let enabled = store?.enhanceOn ?? false
        setWant(enabled && superRes, enabled && frameInterp)
        unsupportedHere = false
        if !wantSR && !wantFI { setEnhanceStatus("") }
        applyEnhance()
    }

    /// 开了“回到桌面自动画中画”：VLC 一直把画面交给小窗准备（4K 台数据量太大，不做）
    private var autoTap: Bool {
        guard store?.autoPiP == true, PiPHub.supported, !pipTapFailed, Enhance.tapAvailable else { return false }
        guard #available(iOS 17.0, *) else { return false }
        let n = (channel?.name ?? "").uppercased()
        return !(n.contains("4K") || n.contains("8K"))
    }

    private var shouldTap: Bool {
        // VLC 画中画：后台也要继续把画面交出来
        if pipTap, !pipTapFailed, Enhance.tapAvailable, #available(iOS 17.0, *) { return true }
        if autoTap && !(wantSR || wantFI) { return true }
        guard !inBackground, store?.enhanceOn == true, wantSR || wantFI, !unsupportedHere else { return false }
        guard #available(iOS 26.0, *) else { return false }
        return (wantSR && Enhance.superResDevice) || (wantFI && Enhance.frameInterpDevice)
    }

    /// 根据开关决定要不要切换渲染方式（切换会重连当前线路，约 1 秒）
    private func applyEnhance() {
        if wantSR || wantFI {
            if !Enhance.tapAvailable || !(Enhance.superResDevice || Enhance.frameInterpDevice) {
                setEnhanceStatus(L("当前设备不支持（需要 iOS 26）"))
                setWant(false, false)
            } else if videoSize.height > 1080 {
                setEnhanceStatus(L("当前频道不支持（4K）"))
                unsupportedHere = true
            } else if wantSR && !wantFI && videoSize.height >= 1080 {
                setEnhanceStatus(L("已是 1080p，不需要超分"))
                unsupportedHere = true
            }
        }
        if shouldTap == tapMode {
            if #available(iOS 26.0, *), let e = engine as? EnhanceEngine { e.want(superRes: wantSR, frameInterp: wantFI) }
            return
        }
        if let c = channel, c.urls.indices.contains(lineIndex), player.media != nil || core == .system || core == .mpv || core == .ks || core == .aether {
            start(c.urls[lineIndex])
        } else {
            rebuildPlayer(tap: shouldTap)
        }
    }

    /// 重建 VLC 播放器：普通渲染 或 帧回调模式
    private func rebuildPlayer(tap useTap: Bool) {
        if #available(iOS 26.0, *), let e = engine as? EnhanceEngine { e.stop(); e.renderer.clear() }
        retirePlayer()
        tap = nil; engine = nil
        setEnhanceActive(false)
        if #available(iOS 17.0, *) { enhancedView.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil) }

        player.delegate = self
        tapMode = false
        let enhanceWanted = (wantSR || wantFI) && store?.enhanceOn == true && !unsupportedHere && !inBackground
        if useTap, !enhanceWanted, #available(iOS 17.0, *) {
            // 只为画中画：画面原样送进显示层
            let t = VLCFrameTap()
            let renderer = FrameRenderer(renderer: enhancedView.displayLayer.sampleBufferRenderer)
            t.onFrame = { pb in renderer.show(pb) }
            if t.attach(to: player) {
                tap = t; tapMode = true
            } else {
                pipTap = false; pipTapFailed = true
            }
        } else if useTap, #available(iOS 26.0, *) {
            let t = VLCFrameTap()
            let renderer = FrameRenderer(renderer: enhancedView.displayLayer.sampleBufferRenderer)
            let e = EnhanceEngine(renderer: renderer)
            e.want(superRes: wantSR, frameInterp: wantFI)
            e.onMode = { [weak self] mode, w, h, fps in
                Task { @MainActor in self?.modeChanged(mode, w: w, h: h, fps: fps) }
            }
            e.onDegrade = { [weak self] msg in
                Task { @MainActor in self?.degrade(msg) }
            }
            t.onFrame = { [weak t, weak e] pb in
                guard let t = t, let e = e else { return }
                e.submit(pb, fps: t.fps)
            }
            if t.attach(to: player) {
                tap = t; engine = e; tapMode = true
                setEnhanceStatus(L("画面增强准备中…"))
            } else {
                setEnhanceStatus(L("当前设备不支持"))
                setWant(false, false)
            }
        }
        if !tapMode { player.drawable = holder }
        vlcView.isHidden = tapMode
        enhancedView.isHidden = !tapMode
    }

    @available(iOS 26.0, *)
    private func modeChanged(_ mode: EnhanceEngine.Mode, w: Int, h: Int, fps: Double) {
        guard tapMode else { return }
        if let c = channel {
            let info = VideoInfo(channel: c.name, width: w, height: h, fps: fps)
            if store?.nowVideo != info { store?.nowVideo = info }
        }
        let f = fps > 0 ? Enhance.fpsText(fps) : "?"
        let f2 = fps > 0 ? String(Int((fps * 2).rounded())) : "?"
        var audioDelay = 0
        var text = ""
        switch mode {
        case .off:
            setEnhanceActive(false)
            setEnhanceStatus(h > 1080 ? L("当前频道不支持（4K）") : LF("当前频道不支持（%@）", "\(h)p · \(f)fps"))
            unsupportedHere = true
            // 不支持就切回普通渲染，省电
            if let c = channel, c.urls.indices.contains(lineIndex) { start(c.urls[lineIndex]) }
            return
        case .superRes(let s):
            text = LF("超分 %@→%@", "\(h)p", "\(Int((Float(h) * s).rounded()))p")
            if wantFI { text += " · " + L("补帧不支持") }
        case .interp:
            text = LF("补帧 %@→%@", f, f2 + "fps")
            if wantSR { text += " · " + (h >= 1080 ? L("已是 1080p") : L("超分不支持")) }
            audioDelay = Int((0.5 / max(fps, 1) + 0.012) * 1_000_000)
        case .interpAndScale2x:
            text = LF("超分 %@→%@", "\(h)p", "\(h * 2)p") + " · " + LF("补帧 %@→%@", f, f2 + "fps")
            audioDelay = Int((0.5 / max(fps, 1) + 0.015) * 1_000_000)
        }
        setEnhanceActive(true)
        setEnhanceStatus(text)
        // 补帧让画面晚了约半帧 + 处理时间，声音同步往后挪
        player.currentAudioPlaybackDelay = audioDelay
    }

    private func degrade(_ msg: String) {
        setWant(false, false)
        setEnhanceStatus(L(msg))
        applyEnhance()
    }

    private func checkThermal() {
        guard tapMode else { return }
        let t = ProcessInfo.processInfo.thermalState
        if t == .serious || t == .critical { degrade("手机温度较高，已关闭画面增强") }
    }

    // MARK: 播放

    func play(_ c: Channel, line: Int? = nil) {
        let isNewChannel = channel?.name != c.name
        // 换台时如果不在画中画，回到普通渲染（省电）
        if isNewChannel && !pipActive { pipTap = false }
        if channel != c { channel = c }
        userPaused = false
        resumeOnForeground = false
        if isNewChannel {
            triedLines = []
            unsupportedHere = false
            // 功能保持关闭：换台后增强回到关闭
            if !(store?.enhanceKeep ?? false) || !(store?.enhanceOn ?? false) {
                setWant(false, false)
            }
            setEnhanceStatus("")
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
        guard c.urls.indices.contains(idx) else { return }
        // 系统内核的小窗里换到系统播不了的线路：改用 VLC 交出画面，小窗换到 VLC 画面上
        let sysPiP = pipActive && core == .system
        if sysPiP && !(StreamProto.isHTTP(c.urls[idx]) && wantsSystemIgnoringPiP(c.urls[idx])) {
            pipTap = true
        }
        start(c.urls[idx])
        if sysPiP && core == .vlc { swapPiPToVLC() }
        store?.markRecent(c)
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
        if wantSR || wantFI || pipTap { return false }   // 画面增强、VLC 画中画都需要 VLC 交出画面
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
        routeObs = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.store?.kernel == .auto, !self.pipActive, let u = self.currentURL,
                      StreamProto.isHLS(u), let c = self.channel else { return }
                let want = self.wantsSystem(u)
                if want != (self.core == .system) { self.play(c, line: self.lineIndex) }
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
            enhancedView.isHidden = true
        }
        pip.use(system: e == .system, playerLayer: sysView.playerLayer, sampleLayer: enhancedView.displayLayer,
                sampleReady: tapMode, auto: (store?.autoPiP ?? false) && (e == .system || tapMode))
    }

    private func start(_ s: String) {
        linePlayed = false
        retireSystem()
        setFormat(StreamFormat())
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
        guard let url = URL(string: s) else { nextLine(reason: L("地址无效")); return }
        activateAudio()
        setupRemote()
        let m = VLCMedia(url: url)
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
        // 兼容性：用和系统播放器一样的 UA，部分 CDN 会拦 VLC 默认 UA
        opts["http-user-agent"] = "AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)"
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
        // 分辨率上限：自适应（多档）线路按这个选档
        let mh = store?.maxRes.height ?? -1
        opts["preferred-resolution"] = mh
        if mh > 0 { opts["adaptive-maxheight"] = mh }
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
        e.load(raw, muted: !audioGateOpen, hwDecode: store?.hwDecode ?? true,
               maxHeight: store?.maxRes.height ?? -1, aspect: store?.aspect.vlc)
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
        guard core == .mpv, currentURL == raw else { return }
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
            if !inBackground, mpvVideoOK, Date().timeIntervalSince(lastSnap) > 30, let c = channel {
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
            else { recover(reason: err ? L("线路出错") : L("线路中断")) }
        }
    }

    /// MPV 播不了 / 没画面：同一条线路换 VLC 再试，不算换线
    private func mpvFailed(raw: String) {
        guard core == .mpv, currentURL == raw else { return }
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
        e.load(raw, muted: !audioGateOpen, hwDecode: store?.hwDecode ?? true,
               maxHeight: store?.maxRes.height ?? -1, aspect: store?.aspect)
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
        guard core == .ks, currentURL == raw else { return }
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
            if !inBackground, ksVideoOK, Date().timeIntervalSince(lastSnap) > 30, let c = channel {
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
            else { recover(reason: err ? L("线路出错") : L("线路中断")) }
        }
    }

    /// KSPlayer 播不了 / 没画面：同一条线路换 VLC 再试，不算换线
    private func ksFailed(raw: String) {
        guard core == .ks, currentURL == raw else { return }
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
        e.load(raw, muted: !audioGateOpen, hls: StreamProto.isHLS(raw), userAgent: Self.appleUA, aspect: store?.aspect)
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
        guard core == .aether, currentURL == raw else { return }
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
            if !inBackground, aetherVideoOK, Date().timeIntervalSince(lastSnap) > 30, let c = channel {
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
            else { recover(reason: err ? L("线路出错") : L("线路中断")) }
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
        guard core == .aether, currentURL == raw else { return }
        aetherBad.insert(raw)
        start(raw)
    }

    // MARK: 系统内核（AVPlayer）

    private func startSystem(_ url: URL, raw: String) {
        activateAudio()
        setupRemote()
        let item = AVPlayerItem(url: url)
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
                    guard let self = self, self.core == .system, self.currentURL == raw else { return }
                    self.recover(reason: L("线路中断"))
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
        guard core == .system, currentURL == raw else { return }
        if st == .failed { sysFailed(raw: raw) }
        else if st == .readyToPlay { readSysFormat() }
    }

    /// 系统内核播不了（比如 TS 里的 H.265、奇怪的封装），同一条线路换 VLC 再试，不算换线
    private func sysFailed(raw: String) {
        guard core == .system, currentURL == raw else { return }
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
            if tapMode { pipTap = true }   // 画面增强中开画中画：到后台也保持交出画面
            pip.start()
            if !pip.possible { pendingPiP = 10; tryPendingPiP() }
            return nil
        }
        // VLC 线路：切到“把画面交出来”的模式（重连一下当前线路），画面出来后自动进入画中画
        guard #available(iOS 17.0, *), Enhance.tapAvailable, !pipTapFailed else { return L("这条线路暂时不支持画中画") }
        pipTap = true
        if let c = channel, c.urls.indices.contains(lineIndex) { start(c.urls[lineIndex]) }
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
        return c.urls.count > 1 ? LF("线路 %@", "\(lineIndex + 1)/\(c.urls.count)") : LF("线路 %@", "1")
    }

    /// 当前线路地址（测延迟用）
    var currentURL: String? {
        guard let c = channel, c.urls.indices.contains(lineIndex) else { return nil }
        return c.urls[lineIndex]
    }

    func switchLine() {
        guard let c = channel, c.urls.count > 1 else { return }
        play(c, line: (lineIndex + 1) % c.urls.count)
    }

    /// 换台：d = +1 下一台，-1 上一台。返回换到的频道
    @discardableResult
    func zap(_ d: Int) -> Channel? {
        let list = zapList.isEmpty ? (store?.channels ?? []) : zapList
        guard !list.isEmpty else { return nil }
        let i = list.firstIndex { $0.name == channel?.name } ?? 0
        let c = list[(i + d + list.count * 2) % list.count]
        play(c)
        return c
    }

    /// 线路出问题：这条线路刚才能播，先原地重连一次（网络抖一下最常见，主线路画质最好）；
    /// 重连后还不行，再换下一条线路
    private func recover(reason: String) {
        if linePlayed, Date().timeIntervalSince(lastReconnect) > 45, let u = currentURL {
            lastReconnect = Date()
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
                setStatus(LF("%@，正在重试", reason))
                setBuffering(true)
                let name = c.name
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard let self = self, let cur = self.channel, cur.name == name, !self.userPaused else { return }
                    self.autoSwitch = true
                    self.play(cur, line: self.store?.preferredLine[name] ?? 0)
                }
                return
            }
            setStatus(LF("所有线路都无法播放（%@）", reason))
            setBuffering(false)
            watchdog?.invalidate()
            return
        }
        var n = (lineIndex + 1) % c.urls.count
        while triedLines.contains(n) { n = (n + 1) % c.urls.count }
        setStatus(LF("%@，切换到线路 %@", reason, "\(n + 1)"))
        autoSwitch = true
        play(c, line: n)
    }

    func stop() {
        watchdog?.invalidate()
        pendingPiP = 0
        pipTap = false
        if pipActive { pip.stop() }
        retireSystem()
        stopMPV()
        stopKS()
        stopAether()
        setFormat(StreamFormat())
        setCore(.vlc)
        if player.media != nil || tapMode {
            if #available(iOS 26.0, *), let e = engine as? EnhanceEngine { e.stop(); e.renderer.clear() }
            retirePlayer()
            tap = nil; engine = nil; tapMode = false
            setEnhanceActive(false)
            player.delegate = self
            player.drawable = holder
            vlcView.isHidden = false
            enhancedView.isHidden = true
        }
        setPlaying(false)
        setBuffering(false)
        userPaused = false
        resumeOnForeground = false
        LiveNow.end()
        clearNowPlaying()
        // 功能保持关闭：退出播放后增强回到关闭
        if !(store?.enhanceKeep ?? false) {
            setWant(false, false)
        }
        setEnhanceStatus("")
        if tapMode { rebuildPlayer(tap: false) }
        channel = nil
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
            pauseEngine()
            setPlaying(false)
        } else {
            resume()
        }
        pushLive()
    }

    private func resume() {
        guard hasMedia else { return }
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
        // 继续播声音；画面增强先停掉（后台不能用 GPU），回到前台再恢复
        if tapMode, !pipTap, !autoTap, let c = channel, c.urls.indices.contains(lineIndex) {
            start(c.urls[lineIndex])
        }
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
        if shouldTap != tapMode { applyEnhance() }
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
        let title = now?.title ?? L("直播中")
        let key = "\(c.name)|\(title)|\(isPlaying)"
        if key == lastNowPlaying { return }
        lastNowPlaying = key
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: c.name,
            MPMediaItemPropertyAlbumTitle: "NPTV",
            MPNowPlayingInfoPropertyIsLiveStream: true,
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
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    private func check() {
        guard channel != nil, hasMedia else { return }
        pushLive()
        if userPaused { return }
        let idle = Date().timeIntervalSince(lastProgress)
        // 起播 15 秒内没画面，或播放中卡住 10 秒，换线
        // 系统内核 10 秒没起来：同一条线路换 VLC 再试一次
        if core == .system && !isPlaying && Date().timeIntervalSince(startedAt) > 4, let u = currentURL { sysFailed(raw: u); return }
        // MPV 有声音没画面超过 4 秒：同一条线路换 VLC 再试一次（完全连不上的线路照常 8 秒换下一条，不多等）
        if core == .mpv, isPlaying, !mpvVideoOK, !inBackground, Date().timeIntervalSince(startedAt) > 4, let u = currentURL {
            mpvFailed(raw: u); return
        }
        // KSPlayer 4 秒还没出第一帧画面（不管有没有声音）：同一条线路换 VLC 再试一次
        if core == .ks, !ksVideoOK, !inBackground, Date().timeIntervalSince(startedAt) > 4, let u = currentURL {
            ksFailed(raw: u); return
        }
        // AetherEngine 4 秒还没出第一帧画面（不管有没有声音）：同一条线路换 VLC 再试一次
        if core == .aether, !aetherVideoOK, !inBackground, Date().timeIntervalSince(startedAt) > 4, let u = currentURL {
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
            setPlaying(true)
            setBuffering(false)
            userPaused = false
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
        // 在后台不截图
        if !inBackground {
            // 增强模式下 VLC 截图可能失效：直接用最近一帧做预览图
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
        case .ended: recover(reason: L("线路中断"))
        case .buffering: setBuffering(!isPlaying)
        case .paused: setPlaying(false)
        case .stopped: break
        default: break
        }
    }
}

/// 视频容器：视频层按 16:9 摆放。
/// 适应 = 完整显示（可能有黑边）；填充 = 等比放大铺满、裁掉边缘；拉伸 = 拉满整个区域、不裁切。
/// 用容器的大小 + 缩放实现，VLC 画面和增强画面（AVSampleBufferDisplayLayer）都一样生效。
final class VideoHost: UIView {
    var mode: FitMode = .fill { didSet { if mode != oldValue { setNeedsLayout() } } }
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
