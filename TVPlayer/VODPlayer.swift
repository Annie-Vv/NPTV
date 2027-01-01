import Foundation
import UIKit
import SwiftUI
import AVFoundation
import MediaPlayer
import CoreMedia
import MobileVLCKit

/// 点播播放器：和直播共用内核（VLC / 系统 AVPlayer / MPV / KSPlayer / AetherEngine），但没有直播那一套换线、换台、节目单。
/// - 内核顺序：设置里选的内核优先；“自动”时 HTTP 的 m3u8 / mp4 用系统内核（跳转顺滑、倍速保持音调、AirPlay 投画面），其他用 VLC。
///   和 TVBox / 影视仓一样每次只用一个内核：不自动轮换内核（菜单里可以手动换）。网络抖动靠内核自己的重连
///   （VLC http-reconnect、MPV / KSPlayer 的 FFmpeg reconnect）。打不开 / 15 秒没起播：交给 onAllEnginesFailed（VODPlayback 换下一条线路）。
/// - 播放中断 / 卡顿：同一线路原位置重试 1 次，还不行换下一条线路。
/// - 主线程安全：VLC 播放器 stop / 释放都交给 VLCReaper 在后台做；新播放器在旧的彻底停掉前保持静音（最多 2 秒），不串音。
/// - MPV / KSPlayer / AetherEngine 是全 App 共用的单例：点播开始时先停掉直播，点播期间 VODPlayer.ownsEngines = true，直播那边不会去动它们。
@MainActor
final class VODPlayer: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    /// 点播正在使用 MPV / KSPlayer / AetherEngine 单例（直播的 PlayerController 这时不要停它们、不要隐藏它们的画面）
    static var ownsEngines = false

    typealias Core = PlayerController.Core

    @Published private(set) var core: Core = .vlc
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rate: Double = 1
    @Published private(set) var errorText: String? { didSet { if oldValue != errorText { refreshAutoPiP() } } }
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var title = ""
    @Published private(set) var subtitle = ""
    /// 画中画小窗开着
    @Published private(set) var pipActive = false
    /// 画中画：系统内核用 AVPlayerLayer；VLC 把解码后的画面交给 AVSampleBufferDisplayLayer（和直播同一套 PiPHub）
    let pip = PiPHub(vod: true)
    /// 播放页点了画中画按钮后，VLC 这次播放一直交出画面（关掉小窗也保持，下次起播重置）
    private var pipTapWanted = false
    /// VLC 正在用“交出画面”模式（vmem 回调 → pipView）
    private var vlcTap = false
    private var tap: AnyObject?
    private let pipView = EnhancedVideoView(frame: .zero)
    /// 等小窗可以开（画面出来后）再开，0.3 秒一次
    private var pendingPiP = 0
    /// 正在拖进度条：不要用播放器的时间覆盖界面
    var scrubbing = false

    var active: Bool { url != nil }
    weak var store: Store?
    /// 开始点播前停掉直播（RootView 设置）
    var stopLive: (() -> Void)?
    /// 播完一集
    var onEnded: (() -> Void)?
    /// 每 5 秒、暂停、换集时保存进度（位置，总长）
    var onProgress: ((Double, Double) -> Void)?
    /// 锁屏 / 耳机的下一集、上一集
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    /// 所有内核都放不了这个地址：返回 true 表示外面接手（自动换线路），不显示错误面板
    var onAllEnginesFailed: ((String) -> Bool)?
    /// 2.6.8：起播成功（出第一帧画面，见 logStartIfReady）：外面按源记账（播放成功权重 5）
    var onPlayStarted: (() -> Void)?
    /// 跳过了一段插播广告（秒数）：播放页弹提示
    var onAdSkipped: ((Int) -> Void)?
    /// 锁屏封面
    var artwork: UIImage? { didSet { lastNowPlaying = "" } }
    /// 2.5.0 播到片尾（跳过片尾设置）：VODPlayback 决定下一集 / 睡眠定时“本集结束后停”
    var onOutro: (() -> Void)?
    /// 2.5.0 跳过片尾：离结尾多少秒算这一集结束（0 = 不跳）。每次起播由 VODPlayback 设置
    var outroSeconds: Double = 0
    private var outroFired = false
    /// 2.5.0 从画中画小窗点“还原”（播放页已关掉时由 VODPlayback 重新打开播放页）
    var onPiPRestore: (() -> Void)?
    /// 2.5.0 小窗关掉了（不是点“还原”）：播放页已关掉时由 VODPlayback 停止播放
    var onPiPClosed: (() -> Void)?
    /// 从小窗点了“还原”（紧接着的“小窗已关闭”不算用户关小窗）
    private var restoringFromPiP = false
    /// 2.5.0 播放页正在显示（画中画中关掉播放页后为 false）
    var screenVisible = false { didSet { if oldValue != screenVisible { refreshAutoPiP() } } }
    /// 2.5.0 睡眠定时到点停下了（错误面板只显示“继续播放”）
    @Published private(set) var sleptStop = false { didSet { if oldValue != sleptStop { refreshAutoPiP() } } }
    /// 2.5.0 长按倍速：按住期间的临时倍速（nil = 没按）。不改 rate（菜单里的倍速、下次起播的倍速不变）
    @Published private(set) var holdRate: Double?
    /// 实际给内核的倍速
    var effectiveRate: Double { holdRate ?? rate }
    private var sleepObs: NSObjectProtocol?

    let videoView = UIView()
    private let vlcView = UIView()
    private let sysView = PlayerLayerView(frame: .zero)
    private var vlc = VLCMediaPlayer()
    private var holder = UIView()
    private var sys: AVPlayer?
    private var sysObs: [NSKeyValueObservation] = []
    /// 系统内核：起播时 AVPlayer 的“防卡顿等待”已经提前结束过一次（每次起播最多一次）
    private var sysHoldCut = false
    private var sysNotes: [NSObjectProtocol] = []

    private var url: String?
    /// 播放请求头（Referer / User-Agent，来自预检或远程爬虫）
    private var headers: [String: String] = [:]
    /// 地址已通过预检（日志用）
    private var verified = false
    /// 2.6.11：这次起播的预解析摘要（“预解析 N 片 · Xms”，playHLS 传；原因链里记“列表拉到了吗”）
    private var playPreparse: String?
    /// 2.6.11：分片测速由界面层注入（首片读到没有/几毫秒）；没注入就是“未测速”
    var segmentProbe: (() -> String)?
    /// 播的是预解析选好画质的子列表时，原始地址（所有内核都失败时改播原地址再试一遍）
    private var fallback: VODPlayable?
    /// 插播广告时间段（预解析得到）和已经跳过的
    private var ads: [VODAdRange] = []
    private var skippedAds = Set<Int>()
    /// 2.6.4：这次在播的线路名（hhm3u8 之类，播放页起播时填），去广告记录和日志里写“来源站”用；
    /// 没填时用播放地址的 host 兜底
    var adSource = ""
    private var adSourceLabel: String {
        if !adSource.isEmpty { return adSource }
        guard let u = url, let host = URL(string: u)?.host else { return "" }
        return host
    }
    /// 2.6.1 无缝去广告：删掉广告片段后的播放列表（只对 cleanFor 这个地址有效）。
    /// VLC / MPV / KSPlayer 播本机列表、系统内核经 resourceLoader 取改写后的列表；AetherEngine 仍按时间段跳过
    private var clean: VODCleanList?
    private var cleanFor: String?
    /// 当前位置 / 起播位置用的是改写后的时间轴（没有广告）还是原时间轴
    private var posClean = false
    private let cleanLoader = VODCleanLoader()
    /// 卡顿重连：本线路最近的卡顿次数（120 秒内没再卡就清零）
    private var stalls = 0
    private var lastStallAt = Date.distantPast
    /// 用户点选集的时间（日志里算“从选集到出画面”）
    var tapAt: Date?
    /// 当前内核已经起播（有进度）
    var started: Bool { played }
    private var chain: [Core] = []
    private var tried: [Core] = []
    private var played = false          // 当前内核这次起播出过进度
    private var videoOK = false         // 当前内核出过画面
    private var endedFired = false
    private var startedAt = Date()
    /// 当前内核开始出进度的时间（“有声音没画面”从这里算，不从起播算）
    private var playedAt = Date()
    /// 这次起播已经记过“起播成功”（以出第一帧画面为准）
    private var startLogged = false
    private var lastProgress = Date()
    private var lastPos: Double = -1
    /// 1.9.6 拖进度不回退：跳转后内核还会报几次跳转前的旧位置（VLC / MPV / KSPlayer / AetherEngine 都是异步跳转），
    /// 以前 tick 直接拿旧位置写回进度条，进度条先弹回原处再跳到目标（看着卡顿回退）。
    /// 现在跳转后进度条停在目标位置，内核报的位置到了目标附近（或更靠近目标而不是原处）才继续跟随，最多等 8 秒
    private var seekHold: (target: Double, from: Double, until: Date)?
    private var engineLastPos: Double = 0
    private var pendingStart: Double = 0
    private var reconnects = 0
    private var userPaused = false { didSet { if oldValue != userPaused { refreshAutoPiP() } } }
    private var inBackground = false
    private var resumeOnForeground = false
    /// 进后台 / 被打断（来消息、来电、别的 App 放声音）前是不是在播：回来后没被用户暂停就接着播
    private var wasPlayingBeforeHold = false
    private var interruptObs: NSObjectProtocol?
    /// 交出画面模式的显示器（后台没开小窗时先不送画面，回前台接上）
    private var tapRenderer: AnyObject?
    private var timer: Timer?
    private var lastSave = Date()
    private var lastNowPlaying = ""
    private var remoteReady = false
    // 防串音闸门：旧 VLC 彻底停掉前新播放器静音（最多 2 秒）
    private var retiring = 0
    private var retireStarted = Date.distantPast
    private var audioGateOpen: Bool { retiring == 0 || Date().timeIntervalSince(retireStarted) > 2 }

    static let rates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    override init() {
        super.init()
        videoView.backgroundColor = .black
        videoView.isUserInteractionEnabled = false
        for v in [vlcView, pipView, sysView] as [UIView] {
            v.frame = videoView.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.isUserInteractionEnabled = false
            videoView.addSubview(v)
        }
        vlcView.backgroundColor = .black
        sysView.isHidden = true
        pipView.isHidden = true
        pipView.displayLayer.videoGravity = .resizeAspect
        pip.onActive = { [weak self] on in self?.pipChanged(on) }
        pip.onRestore = { [weak self] in
            VODLog.i("画中画", "从小窗还原到播放页")
            guard let self = self else { return }
            self.restoringFromPiP = true
            self.onPiPRestore?()
        }
        pip.onSetPlaying = { [weak self] play in
            guard let self = self, self.active else { return }
            if play { self.resume() } else { self.pause() }
        }
        pip.onSkip = { [weak self] d in self?.skip(d) }
        // 电影常是 2.35:1 等比例：系统内核按原比例放进 16:9 画框，不拉伸
        sysView.playerLayer.videoGravity = .resizeAspect
        holder = makeHolder()
        vlc.drawable = holder
        vlc.delegate = self
        // 2.5.0 睡眠定时到点：暂停并停下内核（VLC 照旧后台回收），关掉小窗
        sleepObs = NotificationCenter.default.addObserver(forName: .nptvSleepTimerFired, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleepTimerFired() }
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

    // MARK: 发布（只在变化时赋值）

    private func setPlaying(_ v: Bool) {
        if isPlaying != v { isPlaying = v }
        pip.setPaused(!v)
        refreshAutoPiP()
    }
    private func setBuffering(_ v: Bool) { if isBuffering != v { isBuffering = v } }
    private func setVideoSize(_ v: CGSize) {
        if videoSize != v { noteSize(v); videoSize = v }
    }
    private func setPosition(_ p: Double) {
        guard !scrubbing, p.isFinite else { return }
        // 只在显示的秒数变了（或跳了 1 秒以上）才发布：播放页每秒最多重画一次，不再每 0.5 秒
        if Int(position) != Int(p) || abs(position - p) >= 1 { position = p }
    }
    private func setDuration(_ d: Double) {
        guard d.isFinite, d >= 0 else { return }
        if abs(duration - d) >= 1 { duration = d }
    }

    // MARK: 播放

    /// 播放一个地址。start：从第几秒开始（续播）
    func play(_ s: String, title t: String, subtitle sub: String, start: Double,
              headers h: [String: String] = [:], verified v: Bool = false,
              fallback fb: VODPlayable? = nil, ads a: [VODAdRange] = [], clean cl: VODCleanList? = nil, only: Core? = nil,
              preparse pp: String? = nil) {
        stopLive?()
        outroFired = false
        sleptStop = false
        if holdRate != nil { holdRate = nil }
        headers = h
        verified = v
        fallback = fb
        playPreparse = pp
        // 2.6.1：有删掉广告的列表时，续播位置按改写后的时间轴（进度条 / 时长 / 续播都不含广告）
        clean = VODHLS.skipAds ? cl : nil
        cleanFor = clean != nil ? s : nil
        posClean = clean != nil
        ads = clean != nil ? [] : a
        skippedAds = []
        stalls = 0
        lastStallAt = .distantPast
        VODPlayer.ownsEngines = true
        Thumbs.shared.paused = true
        url = s
        if title != t { title = t }
        if subtitle != sub { subtitle = sub }
        errorText = nil
        position = max(start, 0)
        duration = 0
        pendingStart = max(start, 0)
        // 续播位置正好在插播广告里：从广告结束处开始
        if VODHLS.skipAds, let i = ads.firstIndex(where: { pendingStart >= $0.start && pendingStart < $0.end }) {
            skippedAds.insert(i)
            VODAdStripLast.record(removed: 1, secs: ads[i].dur, source: adSourceLabel)
            VODLog.i("去广告", "起播位置在插播广告里，从 \(Self.timeText(ads[i].end)) 开始")
            pendingStart = ads[i].end
            position = pendingStart
            onAdSkipped?(max(1, Int((ads[i].end - start).rounded())))
        }
        reconnects = 0
        endedFired = false
        userPaused = false
        resumeOnForeground = false
        // 小窗里播下一集 / 换线路：继续交出画面，小窗不断
        if !pipActive { pipTapWanted = false }
        tried = []
        chain = only.map { [$0] } ?? makeChain(s)
        // 小窗里换集 / 换线路：MPV / KSPlayer / AetherEngine 没有画中画，这一集用 VLC（和直播画中画时一样）
        if pipActive, let f = chain.first, f == .mpv || f == .ks || f == .aether {
            VODLog.i("画中画", "小窗中：\(Self.coreName(f)) 没有画中画，这一集用 VLC")
            chain = [.vlc]
        }
        VODLog.i("播放", "开始：\(t) \(sub)" + (start > 1 ? " · 从 \(Self.timeText(start)) 续播" : "") + " · 内核顺序 " + chain.map { Self.coreName($0) }.joined(separator: " → "))
        if let fb = fb {
            VODLog.i("播放", "地址：\(VODLog.short(s))（预解析选好的画质；原地址 \(VODLog.short(fb.url))）" + (a.isEmpty ? "" : " · 插播广告 \(a.count) 段"))
        } else if clean != nil {
            VODLog.i("播放", "地址：\(VODLog.short(s))" + (h["Referer"].map { " · Referer \($0)" } ?? ""))
        } else {
            VODLog.i("播放", "地址：\(VODLog.short(s))" + (v ? " · 已预检" : "") + (h["Referer"].map { " · Referer \($0)" } ?? ""))
        }
        if let t = tapAt { VODLog.i("起播", "从选集到交给内核 \(Int(Date().timeIntervalSince(t) * 1000)) ms") }
        startNext()
    }

    nonisolated static func coreName(_ c: Core) -> String {
        switch c {
        case .vlc: return "VLC"
        case .system: return "系统"
        case .mpv: return "MPV"
        case .aether: return "AetherEngine"
        case .ks: return "KSPlayer"
        }
    }

    /// 内核顺序：首选 → VLC → 系统（HTTP）→ MPV → KSPlayer
    private func makeChain(_ s: String) -> [Core] {
        let http = StreamProto.isHTTP(s)
        // 2.5.0 离线下载的本地文件：系统内核能直接播本地 MP4 / MOV（本地 m3u8 不行，VODPlayback 会先问用户换 VLC）
        let localSys = Self.isLocalFile(s) && !Self.isLocalHLS(s) && Self.systemFriendly(s)
        let first: Core
        switch store?.kernel ?? .auto {
        case .auto: first = (http || localSys) && Self.systemFriendly(s) ? .system : .vlc
        case .vlc: first = .vlc
        case .system: first = http || localSys ? .system : .vlc
        case .mpv: first = MPVEngine.available ? .mpv : .vlc
        case .aether: first = http && AetherKernel.vodAvailable ? .aether : .vlc
        case .ks: first = KSEngine.available ? .ks : .vlc
        }
        return [first]
    }

    /// 菜单里可以手动选的全部内核：首选 → VLC → 系统（HTTP）→ MPV → KSPlayer → AetherEngine
    private func allCores(_ s: String) -> [Core] {
        let http = StreamProto.isHTTP(s)
        var c: [Core] = makeChain(s)
        var rest: [Core] = [.vlc]
        if http || (Self.isLocalFile(s) && !Self.isLocalHLS(s) && Self.systemFriendly(s)) { rest.append(.system) }
        if MPVEngine.available { rest.append(.mpv) }
        if KSEngine.available { rest.append(.ks) }
        // AetherEngine（iOS 17.4+，只支持 HTTP / HTTPS）：没选它时排在最后，菜单里也能手动选
        if http, AetherKernel.vodAvailable { rest.append(.aether) }
        for x in rest where !c.contains(x) { c.append(x) }
        return c
    }

    /// 本地文件（离线下载）
    static func isLocalFile(_ s: String) -> Bool { s.lowercased().hasPrefix("file://") }
    /// 本地 m3u8（离线下载的 HLS）：系统内核 / AetherEngine 播不了本地 HLS
    static func isLocalHLS(_ s: String) -> Bool {
        isLocalFile(s) && ((URL(string: s)?.path ?? s).lowercased().hasSuffix(".m3u8"))
    }

    /// 系统内核能直接播的：HLS、MP4 / MOV / M4V
    static func systemFriendly(_ s: String) -> Bool {
        let l = s.lowercased()
        if l.contains(".m3u8") { return true }
        let path = (URL(string: s)?.path ?? l).lowercased()
        return path.hasSuffix(".mp4") || path.hasSuffix(".m4v") || path.hasSuffix(".mov")
    }

    private func startNext(reason: String? = nil) {
        guard let s = url else { return }
        guard let c = chain.first(where: { !tried.contains($0) }) else {
            let why = reason ?? L("播放失败")
            if let h = onAllEnginesFailed, h(why) {
                // 外面自动换线路：先停掉内核，不显示错误面板
                VODLog.w("播放", "\(why)，自动换线路")
                teardown()
                timer?.invalidate()
                return
            }
            fail(why)
            return
        }
        tried.append(c)
        VODLog.i("播放", "使用 \(Self.coreName(c)) 内核起播")
        start(c, s)
    }

    private func start(_ c: Core, _ s: String) {
        teardown()
        played = false
        videoOK = false
        startLogged = false
        lastPos = -1
        seekHold = nil
        engineLastPos = 0
        startedAt = Date()
        lastProgress = Date()
        setPlaying(false)
        setBuffering(true)
        setVideoSize(.zero)
        activateAudio()
        setupRemote()
        setCore(c)
        guard let u = URL(string: s) else { fail(L("地址无效")); return }
        // 2.6.1 无缝去广告：VLC / MPV / KSPlayer 播本机的改写列表，系统内核经 resourceLoader 取改写列表；
        // AetherEngine 只收网络地址、喂不了改写后的列表，仍播原地址、按时间段 seek 跳过（时间轴用原列表的）
        let cl = (cleanFor == s) ? clean : nil
        let useClean = cl != nil && c != .aether
        if let cl = cl, useClean != posClean {
            pendingStart = useClean ? cl.cleanTime(pendingStart) : cl.originalTime(pendingStart)
            posClean = useClean
        }
        if let cl = cl {
            ads = useClean ? [] : cl.cuts
            skippedAds = []
            if useClean {
                VODLog.i("去广告", "已从列表删除 \(cl.removed) 段广告共 \(Int(cl.removedSecs.rounded())) 秒（无缝）· \(Self.coreName(c))")
            } else {
                VODLog.i("去广告", "AetherEngine 不能播改写后的列表，插播广告 \(cl.cuts.count) 段按时间段跳过")
            }
        }
        switch c {
        case .vlc: startVLC(useClean ? cl!.file : u)
        case .system:
            if useClean, let cl = cl { startSystem(cl.loaderURL, raw: s, loader: true) } else { startSystem(u, raw: s) }
        case .mpv:
            if let e = MPVEngine.shared { startMPV(e, raw: s, load: useClean ? cl!.file.absoluteString : s) } else { fallbackToVLC(); return }
        case .aether:
            if let e = AetherKernel.shared, AetherKernel.vodAvailable { startAether(e, raw: s) } else {
                VODLog.w("播放", "AetherEngine 不可用（需要 iOS \(AetherKernel.minOSText)+，或框架加载失败），改用 VLC")
                fallbackToVLC(); return
            }
        case .ks:
            if let e = KSEngine.shared { startKS(e, raw: s, load: useClean ? cl!.file.absoluteString : s) } else { fallbackToVLC(); return }
        }
        applyAspect()
        refreshPiP()
        startTimer()
        pushNowPlaying(force: true)
    }

    // MARK: 画面比例（和直播共用全局设置 store.aspect）

    private static var aspectC: [String: UnsafeMutablePointer<CChar>] = [:]

    /// 画框（VideoHost）已经按画面比例 / 强制比例摆好，铺满（裁边）和拉伸也由画框做；
    /// 这里只管强制比例（16:9 / 4:3 / 21:9）：让内核把画面拉满按这个比例摆好的画框。其他模式内核按原比例显示。
    /// 每次起播都设一遍（MPV / KSPlayer / AetherEngine 是和直播共用的单例，不能沿用直播留下的设置）
    func applyAspect() {
        let a = store?.aspect ?? .auto
        let forced = a.ratio != nil
        switch core {
        case .vlc:
            // 交出画面模式（画中画）：画面在 pipView 里，强制比例由显示层拉伸
            pipView.displayLayer.videoGravity = forced ? .resize : .resizeAspect
            guard vlc.media != nil, !vlcTap else { return }
            if let r = a.vlc {
                if Self.aspectC[r] == nil { Self.aspectC[r] = strdup(r) }
                vlc.videoAspectRatio = Self.aspectC[r]
            } else {
                vlc.videoAspectRatio = nil
            }
        case .system:
            sysView.playerLayer.videoGravity = forced ? .resize : .resizeAspect
        case .mpv:
            MPVEngine.existing?.setAspect(a.vlc)
        case .ks:
            KSEngine.existing?.setAspect(forced ? a : nil)
        case .aether:
            AetherKernel.existing?.setAspect(forced ? AspectMode.stretch : nil)
        }
    }

    /// 选的内核在这台设备上用不了（框架没加载）：这一次改用 VLC（不算播放失败、不换线路）
    private func fallbackToVLC() {
        if !chain.contains(.vlc) { chain.append(.vlc) }
        startNext()
    }

    private func setCore(_ c: Core) {
        if core != c { core = c }
        vlcView.isHidden = c != .vlc
        pipView.isHidden = true
        sysView.isHidden = c != .system
        if let mv = MPVEngine.existing?.view { mv.isHidden = c != .mpv }
        if let kv = KSEngine.existing?.view { kv.isHidden = c != .ks }
        if let av = AetherKernel.existing?.view, av.superview === videoView { av.isHidden = c != .aether }
    }

    /// 停掉当前所有内核（VLC 在后台回收，主线程不等）
    private func teardown() {
        retireSystem()
        if let e = MPVEngine.existing, e.active || core == .mpv {
            e.onEvent = nil
            e.stop()
            e.view.isHidden = true
        }
        if let e = KSEngine.existing, e.active || core == .ks {
            e.onEvent = nil
            e.stop()
            e.view.isHidden = true
        }
        if let e = AetherKernel.existing, core == .aether || (e.active && e.view.superview === videoView) {
            e.onEvent = nil
            if e.active { e.stop() }
            e.view.isHidden = true
        }
        if vlc.media != nil { retireVLC() }
    }

    private func activateAudio() {
        observeInterruptions()
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback)
        try? s.setActive(true)
    }

    private func syncAudioGate() {
        let mute = !audioGateOpen
        switch core {
        case .vlc:
            guard vlc.media != nil else { return }
            if vlc.audio?.isMuted != mute { vlc.audio?.isMuted = mute }
            if !mute, (vlc.audio?.volume ?? 100) != 100 { vlc.audio?.volume = 100 }
        case .mpv: if let e = MPVEngine.existing, e.active { e.setMuted(mute) }
        case .aether: if let e = AetherKernel.existing, e.active { e.setMuted(mute) }
        case .ks: if let e = KSEngine.existing, e.active { e.setMuted(mute) }
        case .system: break
        }
    }

    // MARK: VLC

    private func retireVLC() {
        let old = vlc, oldHolder = holder
        oldHolder.isHidden = true
        // 交出画面模式的帧回调对象要活到旧播放器彻底停掉（回调里用的是它的指针）
        var keep: [AnyObject] = []
        if let t = tap { keep.append(t) }
        if #available(iOS 17.0, *), let t = tap as? VLCFrameTap { t.onFrame = nil }
        tap = nil
        vlcTap = false
        vlc = VLCMediaPlayer()
        holder = makeHolder()
        vlc.drawable = holder
        vlc.delegate = self
        retiring += 1
        retireStarted = Date()
        VLCReaper.retire(old, keep: keep) { [weak self] in
            oldHolder.removeFromSuperview()
            guard let self = self else { return }
            self.retiring = max(0, self.retiring - 1)
            self.syncAudioGate()
        }
    }

    private func startVLC(_ u: URL) {
        // 每次起播都用新播放器（旧的在后台回收）
        if vlc.media != nil { retireVLC() }
        let m = VLCMedia(url: u)
        var opts: [String: Any] = [
            // 网络缓冲 1 秒（VLC 自己的默认值）：比 1.5 秒早半秒出画面；之后的抖动靠 http-reconnect 和源站缓冲扛
            "network-caching": 1000,
            "http-reconnect": true,
            "codec": (store?.hwDecode ?? true) ? "videotoolbox,avcodec,all" : "avcodec,all",
            "http-user-agent": "AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)",
            "adaptive-logic": "highest",
            "avcodec-corrupted": false,
            "deinterlace": -1,
            "deinterlace-mode": "yadif2x",
        ]
        if pendingStart > 1 { opts["start-time"] = pendingStart }
        // 预检 / 远程爬虫给的请求头：VLC 只支持 Referer 和 User-Agent
        if let ua = header("User-Agent") { opts["http-user-agent"] = ua }
        if let ref = header("Referer") { opts["http-referrer"] = ref }
        // 2.6.0：不提供字幕功能——不渲染任何字幕（内嵌 / 闭路字幕 / 同名外挂文件都不显示），音频走默认轨
        opts["spu"] = false
        opts["sub-autodetect-file"] = false
        let mh = store?.maxRes.height ?? -1
        opts["preferred-resolution"] = mh
        if mh > 0 { opts["adaptive-maxheight"] = mh }
        m.addOptions(opts)
        vlc.audio?.isMuted = !audioGateOpen
        vlc.audio?.volume = 100
        vlc.media = m
        attachTapIfNeeded()
        vlcView.isHidden = vlcTap
        pipView.isHidden = !vlcTap
        vlc.play()
    }

    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        Task { @MainActor in self.vlcState() }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor in self.vlcTime() }
    }

    private func vlcState() {
        guard core == .vlc, active else { return }
        switch vlc.state {
        case .error: played ? interrupted("VLC 报错") : engineFailed("VLC 报错")
        case .ended:
            if !played { engineFailed("VLC 没开始播放就结束了") }
            else if duration <= 0 || nearEnd { finished() }
            else { interrupted("VLC 提前结束") }
        case .buffering: setBuffering(!isPlaying)
        case .paused: setPlaying(false)
        default: break
        }
    }

    // MARK: 2.6.0 截图 / GIF 取帧

    /// 当前内核取不到帧时的说明（nil = 可以取）
    var captureUnsupported: String? {
        if !active || videoSize.height <= 0 { return L("还没有画面，出画面后再截图") }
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
            if vlcTap, #available(iOS 17.0, *), let pb = (tap as? VLCFrameTap)?.latest {
                // 2.6.6：CI 解码在后台队列，主线程只收回调
                FrameGrabber.imageAsync(pb, maxWidth: maxWidth, done); return
            }
            guard vlc.hasVideoOut else { done(nil); return }
            let path = FrameGrabber.tempPath("png")
            vlc.saveVideoSnapshot(at: path, withWidth: Int32(maxWidth > 0 ? maxWidth : 0), andHeight: 0)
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

    private func vlcTime() {
        guard core == .vlc, active else { return }
        let s = vlc.videoSize
        if s.height > 0 { videoOK = true; setVideoSize(s) }
        else if vlcTap, #available(iOS 17.0, *), let pb = (tap as? VLCFrameTap)?.latest {
            // 交出画面模式：VLC 可能不报尺寸，用交出来的画面算
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            if h > 0 { videoOK = true; setVideoSize(CGSize(width: w, height: h)) }
        }
    }

    private func noteSize(_ s: CGSize) {
        guard s.height > 0, videoSize.height <= 0 else { return }
        VODLog.i("播放", "画面 \(Int(s.width))×\(Int(s.height))（\(Self.coreName(core))）")
        if let t = tapAt {
            tapAt = nil
            VODLog.i("起播", "从选集到出画面 \(String(format: "%.1f", Date().timeIntervalSince(t))) 秒（\(Self.coreName(core))" + (fallback != nil ? " · 预解析" : "") + "）")
        }
        logStartIfReady()
    }

    /// “起播成功”以出第一帧画面为准（各内核一致）：有进度、也有画面时才记，用时从这个内核开始起播算
    private func logStartIfReady() {
        guard played, videoOK, !startLogged else { return }
        startLogged = true
        VODLog.i("播放", "起播成功：\(Self.coreName(core))，出画面用时 \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) 秒")
        onPlayStarted?()
    }

    // MARK: 系统内核

    /// 取请求头（不分大小写）
    private func header(_ name: String) -> String? {
        let l = name.lowercased()
        return headers.first { $0.key.lowercased() == l }?.value
    }

    private func startSystem(_ u: URL, raw: String, loader: Bool = false) {
        let item: AVPlayerItem
        if loader {
            // 2.6.1 去广告后的列表：自定义 scheme，播放列表文字由 VODCleanLoader 返回；片段是原站绝对地址，AVPlayer 直接去取，
            // 请求头（Referer / User-Agent）照样带到片段请求
            let a = AVURLAsset(url: u, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
            a.resourceLoader.setDelegate(cleanLoader, queue: VODCleanLoader.queue)
            item = AVPlayerItem(asset: a)
        } else if headers.isEmpty {
            item = AVPlayerItem(url: u)
        } else {
            // 带请求头（Referer / User-Agent）
            item = AVPlayerItem(asset: AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]))
        }
        // 缓冲时长交给系统决定（0 = 自动），保持系统默认的防卡顿策略：起播快也不会饿死
        item.preferredForwardBufferDuration = 0
        if let r = store?.maxRes, r != .auto { item.preferredMaximumResolution = r.size }
        let p = AVPlayer(playerItem: item)
        p.allowsExternalPlayback = true
        p.usesExternalPlaybackWhileExternalScreenIsActive = true
        p.automaticallyWaitsToMinimizeStalling = true
        if #available(iOS 16.0, *) { p.defaultRate = Float(effectiveRate) }
        sys = p
        sysHoldCut = false
        sysView.playerLayer.player = p
        let start = pendingStart
        sysObs = [
            item.observe(\.status, options: [.new]) { [weak self] it, _ in
                let st = it.status
                Task { @MainActor in self?.sysStatus(st, raw: raw, start: start) }
            },
            item.observe(\.presentationSize, options: [.new]) { [weak self] it, _ in
                let sz = it.presentationSize
                Task { @MainActor in
                    guard let self = self, self.core == .system, sz.height > 0 else { return }
                    self.videoOK = true
                    self.setVideoSize(sz)
                }
            },
            item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.sysCutStartHold(raw: raw) }
            },
            p.observe(\.timeControlStatus, options: [.new]) { [weak self] pl, _ in
                let st = pl.timeControlStatus
                Task { @MainActor in
                    guard let self = self, self.core == .system else { return }
                    switch st {
                    case .playing: self.setBuffering(false)
                    case .waitingToPlayAtSpecifiedRate: self.setBuffering(true)
                    case .paused: if self.userPaused { self.setPlaying(false) }
                    @unknown default: break
                    }
                }
            },
        ]
        let nc = NotificationCenter.default
        sysNotes = [
            nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self, self.core == .system, self.url == raw else { return }
                    self.finished()
                }
            },
            nc.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] n in
                let why = (n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "未知原因"
                Task { @MainActor in
                    guard let self = self, self.core == .system, self.url == raw else { return }
                    self.played ? self.interrupted("系统内核中断：" + why) : self.engineFailed("系统内核失败：" + why)
                }
            },
        ]
        p.play()
        if effectiveRate != 1 { p.rate = Float(effectiveRate) }
    }

    /// 起播时 AVPlayer 已经缓冲了画面，却还在“防卡顿等待”（toMinimizeStalls）里按住不放：缓冲够 2 秒就用
    /// playImmediately 开播（ExoPlayer 默认 bufferForPlaybackMs = 2500 ms 的同类做法；AetherEngine 直播 AE#440 也是这么做）。
    /// 只在起播时做一次；播放中途的卡顿仍交给系统自己的防卡顿策略
    private func sysCutStartHold(raw: String) {
        guard core == .system, url == raw, !played, !sysHoldCut, !userPaused, let p = sys, let it = p.currentItem,
              it.status == .readyToPlay, p.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              p.reasonForWaitingToPlay == .toMinimizeStalls else { return }
        let now = it.currentTime().seconds
        guard now.isFinite else { return }
        var ahead = 0.0
        for v in it.loadedTimeRanges {
            let r = v.timeRangeValue
            let lo = r.start.seconds, hi = (r.start + r.duration).seconds
            if lo.isFinite, hi.isFinite, lo <= now + 0.5, hi > now { ahead = max(ahead, hi - now) }
        }
        guard ahead >= 2 else { return }
        sysHoldCut = true
        VODLog.i("起播", "系统内核已缓冲 \(String(format: "%.1f", ahead)) 秒，不再等系统的防卡顿估算，直接开播")
        p.playImmediately(atRate: Float(effectiveRate))
    }

    private func sysStatus(_ st: AVPlayerItem.Status, raw: String, start: Double) {
        guard core == .system, url == raw, let p = sys else { return }
        if st == .failed {
            engineFailed("系统内核无法打开：" + (p.currentItem?.error?.localizedDescription ?? "未知原因"))
            return
        }
        if st == .readyToPlay { SubtitlesOff.system(p.currentItem) }
        if st == .readyToPlay, start > 1, !played {
            p.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        }
    }

    private func retireSystem() {
        guard let p = sys else { return }
        sysObs.forEach { $0.invalidate() }
        sysObs = []
        sysNotes.forEach { NotificationCenter.default.removeObserver($0) }
        sysNotes = []
        p.pause()
        p.replaceCurrentItem(with: nil)
        sysView.playerLayer.player = nil
        sys = nil
    }

    // MARK: MPV / KSPlayer

    private func attach(_ v: UIView) {
        if v.superview !== videoView {
            v.removeFromSuperview()
            v.frame = videoView.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            videoView.addSubview(v)
        }
        v.isHidden = false
    }

    private func startMPV(_ e: MPVEngine, raw: String, load: String) {
        attach(e.view)
        e.onEvent = { [weak self] ev in self?.mpvEvent(ev, raw: raw) }
        e.setVideoEnabled(!inBackground)
        e.normalizeAudio = false   // 2.6.2 音量均衡只用于直播（单例和直播共用，点播关掉）
        e.load(load, muted: !audioGateOpen, hwDecode: store?.hwDecode ?? true, maxHeight: store?.maxRes.height ?? -1,
               aspect: nil, start: pendingStart, vod: true, speed: effectiveRate, headers: headers)
    }

    private func mpvEvent(_ ev: MPVEvent, raw: String) {
        guard core == .mpv, url == raw else { return }
        switch ev {
        case .buffering(let b): setBuffering(b)
        case .size(let w, let h):
            if h > 0 { videoOK = true; setVideoSize(CGSize(width: w, height: h)) }
        case .video(let on): if on { videoOK = true }
        case .ended(let err):
            let detail = err ? Self.errorDetail(MPVEngine.existing?.lastErrorText ?? "") : ""
            if !played { engineFailed("\(Self.coreName(core)) " + (err ? "报错" + detail : "没开始播放就结束了")) }
            else if !err && (duration <= 0 || nearEnd) { finished() }
            else { interrupted("\(Self.coreName(core)) " + (err ? "报错" + detail : "提前结束")) }
        default: break
        }
    }

    private func startKS(_ e: KSEngine, raw: String, load: String) {
        attach(e.view)
        e.onEvent = { [weak self] ev in self?.ksEvent(ev, raw: raw) }
        e.setVideoEnabled(!inBackground)
        e.normalizeAudio = false   // 2.6.2 音量均衡只用于直播（单例和直播共用，点播关掉）
        e.load(load, muted: !audioGateOpen, hwDecode: store?.hwDecode ?? true, maxHeight: store?.maxRes.height ?? -1,
               aspect: nil, start: pendingStart, vod: true, speed: effectiveRate, headers: headers)
    }

    /// 内核给的错误文字 → 日志里的“：xxx”
    private static func errorDetail(_ t: String) -> String {
        let x = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return x.isEmpty ? "" : "：" + String(x.prefix(200))
    }

    private func ksEvent(_ ev: KSEvent, raw: String) {
        guard core == .ks, url == raw else { return }
        switch ev {
        case .opened:
            VODLog.i("起播", "KSPlayer 已打开线路 \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) 秒")
        case .buffering(let b): setBuffering(b)
        case .firstFrame(let w, let h):
            videoOK = true
            if h > 0 { setVideoSize(CGSize(width: w, height: h)) }
        case .ended(let err):
            let detail = err ? Self.errorDetail(KSEngine.existing?.lastErrorText ?? "") : ""
            if !played { engineFailed("\(Self.coreName(core)) " + (err ? "报错" + detail : "没开始播放就结束了")) }
            else if !err && (duration <= 0 || nearEnd) { finished() }
            else { interrupted("\(Self.coreName(core)) " + (err ? "报错" + detail : "提前结束")) }
        default: break
        }
    }

    // MARK: AetherEngine

    private func startAether(_ e: AetherKernel, raw: String) {
        attach(e.view)
        e.onEvent = { [weak self] ev in self?.aetherEvent(ev, raw: raw) }
        e.setVideoEnabled(!inBackground)
        e.loadVOD(raw, muted: !audioGateOpen, headers: headers, start: pendingStart, speed: min(effectiveRate, e.maxSpeed))
        if effectiveRate > e.maxSpeed { VODLog.w("播放", "AetherEngine 当前最高 \(e.maxSpeed)×，倍速按最高处理") }
    }

    private func aetherEvent(_ ev: AetherEvent, raw: String) {
        guard core == .aether, url == raw else { return }
        switch ev {
        case .opened:
            VODLog.i("起播", "AetherEngine 已打开线路 \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) 秒")
        case .buffering(let b): setBuffering(b)
        case .firstFrame(let w, let h):
            videoOK = true
            if h > 0 { setVideoSize(CGSize(width: w, height: h)) }
        case .size(let w, let h):
            if h > 0 { videoOK = true; setVideoSize(CGSize(width: w, height: h)) }
        case .ended(let err):
            let detail = err ? Self.errorDetail(AetherKernel.existing?.lastErrorText ?? "") : ""
            if !played { engineFailed("\(Self.coreName(core)) " + (err ? "报错" + detail : "没开始播放就结束了")) }
            else if !err && (duration <= 0 || nearEnd) { finished() }
            else { interrupted("\(Self.coreName(core)) " + (err ? "报错" + detail : "提前结束")) }
        default: break
        }
    }

    // MARK: 进度 / 看门狗

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 当前内核报告的（位置，总长）
    private func engineTime() -> (Double, Double) {
        switch core {
        case .vlc:
            guard vlc.media != nil else { return (0, 0) }
            let pos = Double(vlc.time.intValue) / 1000
            var dur = Double(vlc.media?.length.intValue ?? 0) / 1000
            // 长度还没读出来时用播放比例估算
            if dur <= 0, vlc.position > 0.01, pos > 0 { dur = pos / Double(vlc.position) }
            return (pos, dur)
        case .system:
            guard let p = sys else { return (0, 0) }
            let pos = p.currentTime().seconds
            let d = p.currentItem?.duration ?? .invalid
            return (pos.isFinite ? pos : 0, d.isNumeric && d.seconds.isFinite ? d.seconds : 0)
        case .mpv:
            guard let e = MPVEngine.existing, e.active else { return (0, 0) }
            return (e.position, e.duration)
        case .aether:
            guard let e = AetherKernel.existing, e.active else { return (0, 0) }
            return (e.position, e.duration)
        case .ks:
            guard let e = KSEngine.existing, e.active else { return (0, 0) }
            return (e.position, e.duration)
        }
    }

    private var enginePlaying: Bool {
        switch core {
        case .vlc: return vlc.isPlaying
        case .system: return (sys?.rate ?? 0) > 0
        case .mpv: return (MPVEngine.existing?.active ?? false) && !(MPVEngine.existing?.paused ?? true)
        case .aether: return (AetherKernel.existing?.active ?? false) && !(AetherKernel.existing?.paused ?? true)
        case .ks: return (KSEngine.existing?.active ?? false) && !(KSEngine.existing?.paused ?? true)
        }
    }

    private var nearEnd: Bool { duration > 0 && position > duration - 8 }

    private func tick() {
        guard active, errorText == nil else { return }
        let (rawPos, dur) = engineTime()
        if dur > 0 { setDuration(dur) }
        var pos = rawPos
        if let h = seekHold {
            let reached = rawPos > 0 && (abs(rawPos - h.target) <= 1.5 || abs(rawPos - h.target) < abs(rawPos - h.from) - 1)
            if reached || Date() > h.until {
                seekHold = nil
                if !reached {
                    // 暂停着跳转时有的内核不更新位置：位置不动就继续显示目标，内核走起来再跟
                    lastPos = rawPos
                    VODLog.w("跳转", "8 秒没跳到 \(Self.timeText(h.target))，内核报 \(Self.timeText(rawPos))，之后按内核位置显示")
                }
            } else {
                // 还是跳转前的旧位置：不写进度条、不算进度、不判断广告（转圈由“1.5 秒没进度”照常显示）
                pos = 0
            }
        }
        if rawPos > 0, seekHold == nil { engineLastPos = rawPos }
        if pos > 0, abs(pos - lastPos) > 0.05 {
            lastPos = pos
            if !userPaused { progressed() }
            setPosition(pos)
        }
        // 有的内核只报“出画面”不报尺寸：每次 tick 都补一下“起播成功”的记录（已记过就什么都不做）
        logStartIfReady()
        if pipActive {
            pip.setProgress(position: seekHold != nil ? position : (pos > 0 ? pos : position), duration: dur > 0 ? dur : duration, paused: !isPlaying)
            // 系统内核的小窗自己控制 AVPlayer：小窗里点了播放 / 暂停，按用户操作同步
            if core == .system, played {
                if userPaused, enginePlaying {
                    userPaused = false
                    lastProgress = Date()
                    setPlaying(true)
                } else if !userPaused, engineHeld {
                    userPaused = true
                    wasPlayingBeforeHold = false
                    setPlaying(false)
                    if duration > 0 { onProgress?(position, duration) }
                }
            }
        }
        if userPaused { pushNowPlaying(); return }
        let since = Date().timeIntervalSince(startedAt)
        let idle = Date().timeIntervalSince(lastProgress)
        if !played {
            // 没起播：15 秒（和 ExoPlayer / IJK 加载重试的总时长相当，内核自己的重连在这期间进行）后换下一条线路
            let limit: Double = 15
            if since > limit {
                // 2.6.11：失败行后面跟一行原因链（列表/分片/内核错误/各阶段耗时/已试内核），
                // 15 秒没起播到底卡在哪一步能从日志定
                logStartFailureChain()
                engineFailed("\(Int(limit)) 秒没起播")
                return
            }
        } else {
            // 有声音没画面：换内核（后台不判断；纯音频文件不会走到这里，因为别的内核也没画面时最后会停在最后一个内核）
            // 从开始出进度算 8 秒（续播时有的内核先出声音、跳转后几秒才出画面，不从起播算，免得误判）
            if !videoOK, !inBackground, Date().timeIntervalSince(playedAt) > 8, since > 8,
               chain.contains(where: { !tried.contains($0) }), duration > 0 {
                pendingStart = position
                engineFailed("有声音但 8 秒没有画面")
                return
            }
            // 跳过插播广告：播到广告时间段就跳到广告结束处（每段只跳一次，往回拖进广告不再跳）
            if !ads.isEmpty, VODHLS.skipAds, pos > 0,
               let i = ads.indices.first(where: { !skippedAds.contains($0) && pos >= ads[$0].start - 0.3 && pos < ads[$0].end - 0.5 }) {
                skippedAds.insert(i)
                let a = ads[i]
                VODAdStripLast.record(removed: 1, secs: a.dur, source: adSourceLabel)
                VODLog.i("去广告", "跳过 \(Int(a.dur.rounded())) 秒插播广告（\(Self.timeText(a.start))–\(Self.timeText(a.end))）· \(Self.coreName(core))")
                seek(to: a.end + 0.05)
                onAdSkipped?(max(1, Int((a.end - pos).rounded())))
                return
            }
            // 2.5.0 跳过片尾：播到“总长 − 片尾秒数”就当这一集结束（往回拖到片尾之前会重新生效）
            if outroSeconds > 0, duration > outroSeconds + 60, pos > 0, seekHold == nil {
                let at = duration - outroSeconds
                if !outroFired, pos >= at {
                    outroFired = true
                    VODLog.i("片尾", "到片尾 \(Self.timeText(at))（片尾 \(Int(outroSeconds)) 秒），结束这一集")
                    if duration > 0 { onProgress?(duration, duration) }
                    onOutro?()
                    return
                }
                if outroFired, pos < at - 5 { outroFired = false }
            }
            // 内核自己停着（来电等打断、外部暂停）：不算卡顿；播放键跟着真实状态显示“播放”
            if engineHeld {
                lastProgress = Date()
                if isPlaying { wasPlayingBeforeHold = true; setPlaying(false); setBuffering(false) }
                pushNowPlaying()
                return
            } else if !isPlaying, enginePlaying {
                // 内核自己又播起来了（打断结束、控制中心点了播放）
                setPlaying(true)
            }
            if idle > 15 {
                stalled("缓冲超过 15 秒")
                return
            }
            setBuffering(idle > 1.5)
        }
        if Date().timeIntervalSince(lastSave) >= 5, played, duration > 0 {
            lastSave = Date()
            onProgress?(position, duration)
        }
        pushNowPlaying()
    }

    private func progressed() {
        lastProgress = Date()
        syncAudioGate()
        if !played {
            played = true
            playedAt = Date()
            VODLog.i("起播", "\(Self.coreName(core)) 开始出进度 \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) 秒")
            logStartIfReady()
            reconnects = 0
            setPlaying(true)
            setBuffering(false)
            applyRate()
            pushNowPlaying(force: true)
        } else if !isPlaying {
            setPlaying(true)
        }
    }

    /// 2.6.11：15 秒没起播时的原因链——列表拉到了吗、分片拉到没有、内核最后一条错误原文、
    /// 各阶段耗时、已试内核。分片测速由界面层注入（segmentProbe），没注入就是“未测速”。
    private func logStartFailureChain() {
        let list: String
        if let pp = playPreparse { list = "已预解析（\(pp)）" }
        else if verified { list = "已预检，未预解析" }
        else { list = "未预解析/未预检，内核现拉" }
        let seg = segmentProbe?() ?? "未测速"
        let tapMs = tapAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
        let triedNames = tried.map { Self.coreName($0) }.joined(separator: "→")
        VODLog.w("起播", VODLog.startFailureChain(
            title: title, line: subtitle, core: Self.coreName(core), list: list, segment: seg,
            engineError: engineLastErrorText(), tapToKernelMs: tapMs,
            waitSecs: Date().timeIntervalSince(startedAt), tried: triedNames))
    }

    /// 当前内核最后一条错误原文（MPV 有，系统内核取 AVPlayerItem 的错误，其余内核不暴露，记“无”）
    private func engineLastErrorText() -> String {
        switch core {
        case .mpv:
            let t = MPVEngine.existing?.lastErrorText ?? ""
            return t.isEmpty ? "无" : t
        case .system:
            return sys?.currentItem?.error?.localizedDescription ?? "无"
        default:
            return "无"
        }
    }

    /// 2.6.11：选集时若已有一次起播在途，界面层用它记上一次是被取消还是被取代
    func inFlightSummary() -> String? {
        guard active else { return nil }
        if played { return "已出画面，位置 \(Self.timeText(position))" }
        return "已交给 \(Self.coreName(core)) \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) 秒，未出进度"
    }

    /// 起播失败 / 播放出错：不换内核（和 TVBox 一样），交给换线路
    private func engineFailed(_ why: String = "") {
        guard active else { return }
        let next = chain.first(where: { !tried.contains($0) })
        VODLog.w("播放", "\(Self.coreName(core)) 失败" + (why.isEmpty ? "" : "（\(why)）") + (next.map { "，换 \(Self.coreName($0))" } ?? "，换下一条线路"))
        if played { pendingStart = position }
        startNext()
    }

    /// 播放中断（内核自己的重连也没救回来）：同一线路原位置重试 1 次，还不行换下一条线路
    private func interrupted(_ why: String = "") {
        guard active, let s = url else { return }
        pendingStart = position
        VODLog.w("播放", "播放中断" + (why.isEmpty ? "" : "（\(why)）") + " · 位置 \(Self.timeText(position))" + (reconnects < 1 ? " · 原位置重试 1 次" : " · 已重试过，换下一条线路"))
        if reconnects < 1 {
            reconnects += 1
            start(core, s)
        } else {
            reconnects = 0
            tried = chain
            startNext(reason: L("播放中断") + (why.isEmpty ? "" : "（\(why)）"))
        }
    }

    /// 内核自己处于暂停状态（不是在缓冲）
    private var engineHeld: Bool {
        switch core {
        case .vlc: return vlc.media != nil && vlc.state == .paused
        case .system: return sys?.timeControlStatus == .paused
        case .mpv: return MPVEngine.existing?.paused ?? false
        case .aether: return AetherKernel.existing?.paused ?? false
        case .ks: return KSEngine.existing?.paused ?? false
        }
    }

    /// 卡顿（缓冲超过 15 秒，内核自己的重连没救回来）：同一线路原位置重试 1 次，再卡就换线路（没有别的线路就显示错误）
    private func stalled(_ why: String) {
        guard active, let s = url else { return }
        if Date().timeIntervalSince(lastStallAt) > 120 { stalls = 0 }
        lastStallAt = Date()
        stalls += 1
        pendingStart = position
        if stalls <= 1 {
            VODLog.w("播放", "卡顿（\(why)）· 位置 \(Self.timeText(position)) · 原位置重试 1 次")
            start(core, s)
            return
        }
        stalls = 0
        if let h = onAllEnginesFailed, h("反复卡顿") {
            VODLog.w("播放", "卡顿（\(why)）· 位置 \(Self.timeText(position)) · 本线路已重试过，换线路")
            teardown()
            timer?.invalidate()
            return
        }
        VODLog.w("播放", "卡顿（\(why)）· 位置 \(Self.timeText(position)) · 已重试过，没有别的线路")
        fail(L("播放反复卡顿，源站可能暂时连不上"))
    }

    /// 没预解析过时起播后才拿到广告时间段：补上（地址没变才用）
    /// （这条路径已经用原地址起播了，只能播到时 seek 跳过，做不到无缝；下一次打开同一集会用预解析缓存走无缝）
    func updateAds(_ a: [VODAdRange], for original: String) {
        guard active, url == original, fallback == nil, clean == nil else { return }
        ads = a
        skippedAds = []
        if !a.isEmpty {
            VODLog.i("去广告", "找到插播广告 \(a.count) 段，播到时自动跳过")
            // 2.6.4：解析回来的晚了、当前已经播进广告里（常见是片头赞助段）：不等轮询，立刻跳到广告结束
            if played, position > 0, let i = a.indices.first(where: { position >= a[$0].start && position < a[$0].end }) {
                skippedAds.insert(i)
                VODAdStripLast.record(removed: 1, secs: a[i].dur, source: adSourceLabel)
                VODLog.i("去广告", "已在插播广告里，立刻跳过 \(Int(a[i].dur.rounded())) 秒（\(Self.timeText(a[i].start))–\(Self.timeText(a[i].end))）")
                let from = position
                seek(to: a[i].end + 0.05)
                onAdSkipped?(max(1, Int((a[i].end - from).rounded())))
            }
        }
    }

    /// 快路径先播了原地址、后台预解析回来才拿到改写后的列表：补上 clean（地址没变才用）。
    /// 守卫和 updateAds 一致（fallback 那条线已经是子列表地址，clean 不适用）。
    /// - 还没出进度，或当前位置正落在广告段里：立刻换到改写后的列表重新起播（无缝，不等播到时 seek）。
    ///   换列表前把 pendingStart 设成当前原始时间轴位置（已出进度用 position，还没出进度沿用 pendingStart）；
    ///   注意不要动 posClean：start() 里 useClean != posClean 时才按 cleanTime 换算 pendingStart，
    ///   动了它换算就不走了。AetherEngine 吃不了改写后的列表（start() 里 useClean 恒为 false），
    ///   换它等于白白重缓冲一次，所以它不走重启分支，走下面那条按时间段 seek 跳过的路。
    /// - 已过全部广告段（或当前是 AetherEngine）：不重启，只留着 clean 供以后重试 / 换内核用；同时把 ads = cl.cuts，
    ///   已播过的段记进 skippedAds（每段只跳一次，往回拖进广告不再跳，和 tick() 的规则一致），
    ///   用户往回拖进广告段时 seek 跳过还能工作。
    func applyClean(_ cl: VODCleanList, for original: String) {
        guard active, url == original, fallback == nil, clean == nil else { return }
        clean = cl
        cleanFor = original
        if core != .aether, VODAdClean.shouldSwapToClean(played: played, position: position, cuts: cl.cuts) {
            if played { pendingStart = position }
            VODLog.i("去广告", "预解析回来：换到改写后的列表重新起播（无缝），已删 \(cl.removed) 段广告共 \(Int(cl.removedSecs.rounded())) 秒")
            reconnects = 0
            errorText = nil
            tried = [core]
            chain = [core]
            start(core, url!)
        } else {
            ads = cl.cuts
            for (i, c) in cl.cuts.enumerated() where position >= c.end { skippedAds.insert(i) }
            VODLog.i("去广告", "预解析回来：已过全部广告段，不重启，改写后的列表留给以后重试 / 换内核用")
        }
    }

    private func finished() {
        guard active, !endedFired else { return }
        endedFired = true
        VODLog.i("播放", "播放完毕")
        setPlaying(false)
        setBuffering(false)
        if duration > 0 { onProgress?(duration, duration) }
        onEnded?()
    }

    private func fail(_ msg: String) {
        VODLog.e("播放", msg)
        teardown()
        timer?.invalidate()
        errorText = msg
        pip.disarm()   // 2.6.1 出错：不再允许回桌面自动开小窗
        setPlaying(false)
        setBuffering(false)
    }

    /// 边播边预检发现地址明确不可用：不再等内核超时，直接交给换线路（已经起播的不管）
    func abandon(_ why: String) {
        guard active, !played, errorText == nil else { return }
        VODLog.w("播放", "地址不可用（\(why)），不再等待播放内核")
        fallback = nil
        tried = chain
        startNext(reason: why)
    }

    /// 地址解析失败等：显示提示（不起播）
    func showError(_ msg: String, title t: String, subtitle sub: String) {
        VODLog.e("播放", "\(t) \(sub)：\(msg)")
        headers = [:]
        verified = false
        ads = []
        clean = nil
        cleanFor = nil
        fallback = nil
        stopLive?()
        teardown()
        timer?.invalidate()
        url = nil
        title = t
        subtitle = sub
        errorText = msg
        setPlaying(false)
        setBuffering(false)
    }

    /// 准备中（正在解析地址）
    func preparing(title t: String, subtitle sub: String) {
        sleptStop = false
        stopLive?()
        VODPlayer.ownsEngines = true
        teardown()
        timer?.invalidate()
        url = nil
        title = t
        subtitle = sub
        errorText = nil
        position = 0
        duration = 0
        setPlaying(false)
        setBuffering(true)
    }

    // MARK: 控制

    func togglePause() {
        guard active else { return }
        if isPlaying || enginePlaying { pause() } else { resume() }
    }

    func pause() {
        guard active else { return }
        userPaused = true
        wasPlayingBeforeHold = false
        switch core {
        case .vlc: if vlc.isPlaying { vlc.pause() }
        case .system: sys?.pause()
        case .mpv: MPVEngine.existing?.setPaused(true)
        case .aether: AetherKernel.existing?.setPaused(true)
        case .ks: KSEngine.existing?.setPaused(true)
        }
        setPlaying(false)
        if duration > 0 { onProgress?(position, duration) }
        pushNowPlaying(force: true)
    }

    func resume() {
        guard active else { return }
        if endedFired, let s = url {
            // 播完了再点播放：从头开始
            endedFired = false
            pendingStart = 0
            start(core, s)
            return
        }
        userPaused = false
        lastProgress = Date()
        activateAudio()
        switch core {
        case .vlc: vlc.play()
        case .system:
            sys?.play()
            if rate != 1 { sys?.rate = Float(rate) }
        case .mpv: MPVEngine.existing?.setPaused(false)
        case .aether: AetherKernel.existing?.setPaused(false)
        case .ks: KSEngine.existing?.setPaused(false)
        }
        setPlaying(true)
        pushNowPlaying(force: true)
    }

    func seek(to t: Double) {
        guard active else { return }
        let target = max(0, duration > 0 ? min(t, duration - 1) : t)
        // 起播后的跳转：进度条停在目标，等内核真的跳到了再跟（见 seekHold）
        if played { seekHold = (target, seekHold?.from ?? engineLastPos, Date().addingTimeInterval(8)) }
        position = target
        lastPos = target
        lastProgress = Date()
        endedFired = false
        if !played { pendingStart = target }
        switch core {
        case .vlc:
            if vlc.isSeekable || played { vlc.time = VLCTime(int: Int32(min(target * 1000, Double(Int32.max)))) }
        case .system:
            sys?.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        case .mpv: MPVEngine.existing?.seek(to: target)
        case .aether: AetherKernel.existing?.seek(to: target)
        case .ks: KSEngine.existing?.seek(to: target)
        }
        pushNowPlaying(force: true)
    }

    func skip(_ d: Double) { seek(to: position + d) }

    /// 可换用的内核（当前地址）
    var engines: [Core] { url.map { allCores($0) } ?? [] }

    /// 手动换内核：从当前位置用指定内核重新播放
    func use(_ c: Core) {
        guard let s = url else { return }
        VODLog.i("播放", "手动切换到 \(Self.coreName(c))")
        if played || position > 0 { pendingStart = position }
        reconnects = 0
        errorText = nil
        sleptStop = false
        tried = [c]
        chain = [c]
        start(c, s)
    }

    /// 出错后重试：所有内核从头再试一遍（从出错位置继续）
    func retry() {
        guard let s = url else { return }
        VODLog.i("播放", sleptStop ? "睡眠定时后继续播放" : "手动重试")
        pendingStart = position
        sleptStop = false
        errorText = nil
        reconnects = 0
        tried = []
        chain = makeChain(s)
        startNext()
    }

    func setRate(_ r: Double) {
        rate = r
        applyRate()
        pushNowPlaying(force: true)
    }

    private func applyRate() {
        let r = Float(effectiveRate)
        switch core {
        case .vlc: if vlc.media != nil, vlc.rate != r { vlc.rate = r }
        case .system:
            if let p = sys {
                if #available(iOS 16.0, *) { p.defaultRate = r }
                if p.rate > 0, p.rate != r { p.rate = r }
            }
        case .mpv: MPVEngine.existing?.setSpeed(effectiveRate)
        case .aether:
            if let e = AetherKernel.existing { e.setSpeed(min(effectiveRate, e.maxSpeed)) }
        case .ks: KSEngine.existing?.setSpeed(effectiveRate)
        }
    }

    // MARK: 2.5.0 长按倍速（按住临时加速，松手恢复；和 B 站 / 腾讯视频一样）

    /// 长按倍速能不能用（起播后、没出错、没暂停）
    var canHoldRate: Bool { active && played && errorText == nil && !userPaused }

    /// 开始长按倍速。返回实际倍速（AetherEngine 有上限）；nil = 现在不能用
    @discardableResult
    func beginHoldRate(_ r: Double) -> Double? {
        guard canHoldRate else { return nil }
        var x = r
        if core == .aether, let e = AetherKernel.existing { x = min(x, e.maxSpeed) }
        guard x > rate + 0.01 else { return nil }
        holdRate = x
        applyRate()
        VODLog.i("倍速", "长按 \(Self.rateLabel(x)) 快进（\(Self.coreName(core))）")
        return x
    }

    /// 松手：恢复原来的倍速
    func endHoldRate() {
        guard holdRate != nil else { return }
        holdRate = nil
        applyRate()
        pushNowPlaying(force: true)
    }

    static func rateLabel(_ r: Double) -> String {
        r == r.rounded() ? String(format: "%.0f×", r) : String(format: "%.2g×", r)
    }

    /// 2.5.0 外部停止点播（开直播、强制更新等）前：画中画中收起的影视会话先存进度
    var onStop: (() -> Void)?

    /// 退出点播：停掉内核，交还 MPV / KSPlayer 给直播
    func stop() {
        if let h = onStop { onStop = nil; h() }
        timer?.invalidate()
        timer = nil
        // 关掉点播：小窗一起关，也不再允许回桌面自动开小窗
        pendingPiP = 0
        pipTapWanted = false
        if pipActive || pip.isActive { pip.stop() }
        pip.use(system: false, playerLayer: sysView.playerLayer, sampleLayer: pipView.displayLayer, sampleReady: false, auto: false)
        pip.disarm()
        teardown()
        url = nil
        setPlaying(false)
        setBuffering(false)
        errorText = nil
        artwork = nil
        ads = []
        clean = nil
        cleanFor = nil
        fallback = nil
        tapAt = nil
        holdRate = nil
        sleptStop = false
        outroSeconds = 0
        onOutro = nil
        VODPlayer.ownsEngines = false
        Thumbs.shared.paused = false
        clearNowPlaying()
    }

    // MARK: 2.5.0 睡眠定时

    private func sleepTimerFired() {
        guard active, errorText == nil else { return }
        VODLog.i("睡眠定时", "到点，停止播放（位置 \(Self.timeText(position))）")
        sleepStop()
    }

    /// 停下内核（VLC 后台回收）、关小窗，保留地址和位置：播放页显示“继续播放”
    func sleepStop() {
        if played || position > 0 { pendingStart = position }
        if duration > 0 { onProgress?(position, duration) }
        holdRate = nil
        pendingPiP = 0
        pipTapWanted = false
        if pipActive || pip.isActive { pip.stop() }
        pip.disarm()
        teardown()
        timer?.invalidate()
        sleptStop = true
        errorText = L("睡眠定时已到，已停止播放")
        setPlaying(false)
        setBuffering(false)
        pushNowPlaying(force: true)
    }

    /// 2.5.0 投屏用：当前播放地址和请求头（DLNA 发不了请求头，需要时界面提醒）
    var currentURL: String? { url }
    var currentHeaders: [String: String] { headers }
    /// 用户手动暂停中
    var pausedByUser: Bool { userPaused }

    /// 2.5.0 结束画中画（换到别的影视 / 收起的会话被替换时）
    func endPiP() {
        pendingPiP = 0
        pipTapWanted = false
        if pipActive || pip.isActive { pip.stop() }
    }

    // MARK: 后台

    func enterBackground() {
        guard active, !inBackground else { return }
        inBackground = true
        wasPlayingBeforeHold = isPlaying && !userPaused
        // 画中画中：什么都不动，继续播（和直播一样）
        if pipActive || pip.isActive { return }
        // 开了“回到桌面自动画中画”且当前内核有画中画：系统会在进后台之后才报告小窗开始，先等一下再决定
        let autoPiP = (store?.autoPiP ?? false) && PiPHub.supported && (core == .system || (core == .vlc && vlcTap))
        if !(store?.backgroundPlay ?? true) {
            if autoPiP {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard let self = self, self.inBackground, !self.pipActive, !self.pip.isActive else { return }
                    if self.isPlaying { self.pause(); self.resumeOnForeground = true }
                }
            } else if isPlaying { pause(); resumeOnForeground = true }
            return
        }
        // 系统内核：画面层断开，声音才会在后台继续（等自动画中画先开起来）
        if core == .system {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self = self, self.inBackground, !self.pipActive, !self.pip.isActive, self.core == .system else { return }
                self.sysView.playerLayer.player = nil
            }
        }
        // VLC 交出画面模式但没开小窗：后台不再往显示层送画面（省电），声音照常
        if core == .vlc && vlcTap {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self = self, self.inBackground, !self.pipActive, !self.pip.isActive, self.vlcTap else { return }
                if #available(iOS 17.0, *), let t = self.tap as? VLCFrameTap { t.onFrame = nil }
            }
        }
        if core == .mpv { MPVEngine.existing?.setVideoEnabled(false) }
        if core == .ks { KSEngine.existing?.setVideoEnabled(false) }
        if core == .aether { AetherKernel.existing?.setVideoEnabled(false) }
    }

    func enterForeground() {
        guard inBackground else { return }
        inBackground = false
        lastProgress = Date()   // 后台挂起的那段不算卡顿
        if let p = sys, sysView.playerLayer.player !== p { sysView.playerLayer.player = p }
        if vlcTap, #available(iOS 17.0, *), let t = tap as? VLCFrameTap, t.onFrame == nil, let r = tapRenderer as? FrameRenderer {
            t.onFrame = { pb in r.show(pb) }
        }
        if core == .mpv { MPVEngine.existing?.setVideoEnabled(true) }
        if core == .ks { KSEngine.existing?.setVideoEnabled(true) }
        if core == .aether { AetherKernel.existing?.setVideoEnabled(true) }
        startedAt = Date()   // 后台没画面的那段不算“没画面”
        playedAt = Date()
        if resumeOnForeground {
            resumeOnForeground = false
            resume()
        } else if wasPlayingBeforeHold, !userPaused {
            // 在后台被系统 / 别的 App 停了（点开消息、来电等）：回来接着播，播放键同步
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self = self, self.active, !self.inBackground, !self.userPaused else { return }
                if !self.enginePlaying || self.engineHeld {
                    VODLog.i("播放", "回到前台：后台时被暂停了，自动继续播放")
                    self.resume()
                } else {
                    self.setPlaying(true)
                }
                self.wasPlayingBeforeHold = false
            }
        }
    }

    /// 音频被打断（来电、语音消息、别的 App 放声音）：打断时播放键变“播放”，结束后系统说可以恢复就接着播
    private func observeInterruptions() {
        guard interruptObs == nil else { return }
        interruptObs = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self = self, self.active,
                      let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    if self.isPlaying, !self.userPaused { self.wasPlayingBeforeHold = true }
                    self.setPlaying(false)
                    VODLog.i("播放", "声音被打断（来电 / 消息 / 别的 App），暂停")
                } else {
                    let o = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let should = AVAudioSession.InterruptionOptions(rawValue: o).contains(.shouldResume)
                    if self.wasPlayingBeforeHold, !self.userPaused, should, !self.inBackground || (self.store?.backgroundPlay ?? true) {
                        self.wasPlayingBeforeHold = false
                        VODLog.i("播放", "打断结束，继续播放")
                        self.resume()
                    }
                }
            }
        }
    }

    // MARK: 画中画（和直播同一套：系统内核 AVPlayerLayer，VLC 交出画面到 AVSampleBufferDisplayLayer，需要 iOS 17）

    var pipSupported: Bool { PiPHub.supported }

    /// 开了“回到桌面自动画中画”：VLC 一直交出画面，回桌面时小窗能直接开（和直播的自动画中画一样）
    private var autoTap: Bool {
        guard store?.autoPiP == true, PiPHub.supported, Enhance.tapAvailable else { return false }
        guard #available(iOS 17.0, *) else { return false }
        return true
    }

    /// VLC 起播前（play() 之前）：需要画中画时让 VLC 把画面交出来
    private func attachTapIfNeeded() {
        guard pipTapWanted || autoTap, PiPHub.supported, Enhance.tapAvailable else { return }
        guard #available(iOS 17.0, *) else { return }
        pipView.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        let t = VLCFrameTap()
        let r = FrameRenderer(renderer: pipView.displayLayer.sampleBufferRenderer)
        t.onFrame = { pb in r.show(pb) }
        if t.attach(to: vlc) {
            tap = t
            tapRenderer = r
            vlcTap = true
            VODLog.i("画中画", "VLC 交出画面（画中画用）" + (pipTapWanted ? "" : " · 回到桌面自动画中画已开"))
        } else {
            pipTapWanted = false
            VODLog.w("画中画", "VLC 交出画面失败，这条线路暂时不能画中画")
        }
    }

    /// 告诉 PiPHub 现在用哪种小窗、回桌面能不能自动开
    private func refreshPiP() {
        let sysCore = core == .system
        let buf = core == .vlc && vlcTap
        pip.use(system: sysCore, playerLayer: sysView.playerLayer, sampleLayer: pipView.displayLayer,
                sampleReady: buf, auto: autoPiPEligible)
    }

    /// 2.6.1 只有“开关开 + 播放页在屏幕上 + 真在出画面播放（非用户暂停 / 出错 / 停止 / 睡眠停止）”才允许回桌面自动开小窗
    private var autoPiPEligible: Bool {
        guard store?.autoPiP == true, PiPHub.supported else { return false }
        guard screenVisible, active, isPlaying, !userPaused, errorText == nil, !sleptStop else { return false }
        return core == .system || (core == .vlc && vlcTap)
    }

    /// 2.6.1 播放状态 / 播放页显示 / 出错任何一项变了都重新算
    private func refreshAutoPiP() { pip.setAuto(autoPiPEligible) }

    /// 播放页的画中画按钮。返回要提示给用户的文字（nil = 不用提示）
    @discardableResult
    func togglePiP() -> String? {
        if pipActive || pip.isActive { pip.stop(); return nil }
        guard let s = url else { return nil }
        guard PiPHub.supported else { return L("这台设备不支持画中画") }
        if core == .system || (core == .vlc && vlcTap) {
            if core == .vlc { pipTapWanted = true }   // 关掉小窗后也保持交出画面，再点马上能开
            pip.start()
            if !pip.possible { pendingPiP = 10; tryPendingPiP() }
            return nil
        }
        // VLC 普通画面 / MPV / KSPlayer / AetherEngine：换成 VLC 交出画面模式，从当前位置继续，画面出来后自动进小窗
        // （和直播一样：画中画要 VLC 交出画面；iOS 17 以下没有这条路时，HTTP 地址改用系统内核）
        let from = core
        let canTap: Bool
        if #available(iOS 17.0, *) { canTap = Enhance.tapAvailable } else { canTap = false }
        let target: Core
        if canTap { target = .vlc }
        else if StreamProto.isHTTP(s) { target = .system }
        else { return L("这条线路暂时不支持画中画") }
        if target == .vlc { pipTapWanted = true }
        if played || position > 0 { pendingStart = position }
        VODLog.i("画中画", from == target ? "\(Self.coreName(from)) 切到交出画面模式，从 \(Self.timeText(pendingStart)) 继续"
                                          : "\(Self.coreName(from)) 没有画中画，改用 \(Self.coreName(target)) 从 \(Self.timeText(pendingStart)) 继续（菜单里可以换回）")
        reconnects = 0
        errorText = nil
        tried = [target]
        chain = [target]
        start(target, s)
        if target == .vlc && !vlcTap { pipTapWanted = false; return L("这条线路暂时不支持画中画") }
        pendingPiP = 25
        tryPendingPiP()
        return from == target || from == .vlc ? L("正在准备画中画…") : LF("%@ 没有画中画，已换成 %@", Self.coreName(from), Self.coreName(target))
    }

    private func tryPendingPiP() {
        guard pendingPiP > 0, !pipActive, active else { pendingPiP = 0; return }
        if pip.possible {
            pendingPiP = 0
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
        VODLog.i("画中画", on ? "小窗已打开（\(Self.coreName(core))）" : "小窗已关闭")
        if on {
            restoringFromPiP = false
            pip.setPaused(!isPlaying)
            pip.setProgress(position: position, duration: duration, paused: !isPlaying)
            return
        }
        // 2.5.0（和直播一样）：播放页已经关掉、小窗也被关了（不是点“还原”）→ 停止播放
        let restoring = restoringFromPiP
        restoringFromPiP = false
        if !restoring, !screenVisible, active || errorText != nil { onPiPClosed?() }
    }

    // MARK: 锁屏 / 控制中心 / 耳机

    private func setupRemote() {
        let rc = MPRemoteCommandCenter.shared()
        rc.skipForwardCommand.preferredIntervals = [10]
        rc.skipBackwardCommand.preferredIntervals = [10]
        for c in [rc.skipForwardCommand, rc.skipBackwardCommand, rc.changePlaybackPositionCommand, rc.changePlaybackRateCommand] as [MPRemoteCommand] {
            c.isEnabled = true
        }
        rc.changePlaybackRateCommand.supportedPlaybackRates = Self.rates.map { NSNumber(value: $0) }
        guard !remoteReady else { return }
        remoteReady = true
        func add(_ c: MPRemoteCommand, _ f: @escaping @MainActor (VODPlayer, MPRemoteCommandEvent) -> Void) {
            c.isEnabled = true
            c.addTarget { [weak self] ev in
                MainActor.assumeIsolated {
                    guard let self = self, self.active else { return MPRemoteCommandHandlerStatus.noActionableNowPlayingItem }
                    f(self, ev)
                    return MPRemoteCommandHandlerStatus.success
                }
            }
        }
        add(rc.playCommand) { p, _ in p.resume() }
        add(rc.pauseCommand) { p, _ in p.pause() }
        add(rc.togglePlayPauseCommand) { p, _ in p.togglePause() }
        add(rc.skipForwardCommand) { p, _ in p.skip(10) }
        add(rc.skipBackwardCommand) { p, _ in p.skip(-10) }
        add(rc.nextTrackCommand) { p, _ in p.onNext?() }
        add(rc.previousTrackCommand) { p, _ in p.onPrevious?() }
        add(rc.changePlaybackPositionCommand) { p, ev in
            if let e = ev as? MPChangePlaybackPositionCommandEvent { p.seek(to: e.positionTime) }
        }
        add(rc.changePlaybackRateCommand) { p, ev in
            if let e = ev as? MPChangePlaybackRateCommandEvent { p.setRate(Double(e.playbackRate)) }
        }
    }

    private func pushNowPlaying(force: Bool = false) {
        guard active else { return }
        let key = "\(title)|\(subtitle)|\(isPlaying)|\(Int(position))|\(Int(duration))|\(rate)"
        if !force && key == lastNowPlaying { return }
        lastNowPlaying = key
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: subtitle.isEmpty ? title : "\(title) · \(subtitle)",
            MPMediaItemPropertyArtist: title,
            MPMediaItemPropertyAlbumTitle: "NPTV",
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let img = artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func clearNowPlaying() {
        lastNowPlaying = ""
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        // 恢复直播的锁屏按钮（上一台 / 下一台）
        let rc = MPRemoteCommandCenter.shared()
        for c in [rc.skipForwardCommand, rc.skipBackwardCommand, rc.changePlaybackPositionCommand, rc.changePlaybackRateCommand] as [MPRemoteCommand] {
            c.isEnabled = false
        }
    }

    /// 时间显示：1:02:03 / 12:34
    static func timeText(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "--:--" }
        let s = Int(t)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}
