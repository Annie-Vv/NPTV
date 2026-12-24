import SwiftUI
import UIKit

// 点播播放页：进度条、暂停、±10 秒、倍速、上一集 / 下一集、选集、横屏全屏、续播、自动下一集。

/// 一次点播会话：当前影片、线路、集数；负责解析地址、起播、保存进度、自动下一集
@MainActor
final class VODPlayback: ObservableObject, Identifiable {
    let id = UUID()
    let item: VODItem
    let lines: [VODLine]
    @Published var line: Int
    @Published var episode: Int
    @Published var resolving = false
    /// 自动换线路的提示（“线路 X 不可用，已切换到 Y”），几秒后自动消失
    @Published var notice: String?
    private weak var vod: VODStore?
    private weak var player: VODPlayer?
    private var task: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    /// 这一集已经失败过的线路（自动换线路时跳过；用户手动选集 / 换线路时清空）
    private var failedLines = Set<Int>()
    /// 当前这次起播的开始位置（换线路时沿用）
    private var startPos: Double = 0
    private var closed = false
    /// 抢线：同一集在其他线路上预热好的加速会话（线路 → 集数、会话）
    private var raceReady: [Int: (episode: Int, sid: String)] = [:]
    private var raceTask: Task<Void, Never>?
    /// 已经为哪一集预热过下一集
    private var warmedNextFor = -1

    init(item: VODItem, lines: [VODLine], line: Int, episode: Int, vod: VODStore, player: VODPlayer) {
        self.item = item
        self.lines = lines
        self.line = line
        self.episode = episode
        self.vod = vod
        self.player = player
    }

    var episodes: [VODEpisode] { lines.indices.contains(line) ? lines[line].episodes : [] }
    var current: VODEpisode? { episodes.indices.contains(episode) ? episodes[episode] : nil }
    var hasNext: Bool { episode + 1 < episodes.count }
    var hasPrevious: Bool { episode > 0 }
    var lineName: String { lines.indices.contains(line) ? lines[line].name : "" }
    var subtitle: String {
        guard let e = current else { return "" }
        return episodes.count > 1 ? e.name : (e.name == item.name ? "" : e.name)
    }

    /// 起播：先绑定回调，再解析地址（直接地址 → 解析接口），然后从上次位置继续
    func start() {
        guard let p = player, let v = vod else { return }
        p.onProgress = { [weak self] pos, dur in self?.save(pos, dur) }
        p.onEnded = { [weak self] in self?.ended() }
        p.onNext = { [weak self] in self?.next() }
        p.onPrevious = { [weak self] in self?.previous() }
        p.onAllEnginesFailed = { [weak self] why in self?.enginesFailed(why) ?? false }
        let pic = item.pic
        Task { [weak p] in
            let img = await PosterCache.shared.image(pic)
            p?.artwork = img
        }
        _ = v
        play(episode: episode, line: line, resume: true)
    }

    /// 选集 / 换线路（用户操作）：清空失败记录后起播
    func play(episode e: Int, line l: Int? = nil, resume: Bool) {
        failedLines = []
        start(episode: e, line: l, resume: resume, at: nil)
    }

    /// 起播一集：解析地址（远程爬虫 → 直链预检 → 页面嗅探 → 解析接口），失败自动换线路
    private func start(episode e: Int, line l: Int?, resume: Bool, at: Double?) {
        guard let p = player, let v = vod else { return }
        if let l = l, lines.indices.contains(l) { line = l }
        guard episodes.indices.contains(e) else { return }
        // 换集前先存一下上一集的进度
        if p.active, p.position > 0 { save(p.position, p.duration) }
        episode = e
        let ep = episodes[e]
        let title = item.name
        let sub = subtitle
        let start = at ?? (resume ? v.resumePosition(item: item, episode: e, lineName: lineName) : 0)
        startPos = start
        let parses = v.parses.filter { $0.enabled }
        let src = v.source(item.sourceID)
        let flag = lineName
        let curLine = line
        VODLog.i("选集", "\(item.name) · \(lineName) · \(ep.name)" + (start > 1 ? " · 上次看到 \(VODPlayer.timeText(start))" : ""))
        task?.cancel()
        raceTask?.cancel()
        raceReady = [:]
        resolving = true
        p.tapAt = Date()
        p.preparing(title: title, subtitle: sub)
        // 先记一条历史（还没开始播也能在“继续观看”里找到）
        v.saveProgress(item: item, line: line, lineName: lineName, episode: e, episodeName: ep.name, position: start, duration: 0)
        task = Task { [weak self] in
            let r = await VODService.resolveCached(ep.url, parses: parses, source: src, flag: flag)
            guard let self = self, !Task.isCancelled, self.episode == e, self.line == curLine else { return }
            switch r {
            case .media(let m):
                if VODAccel.canAccelerate(m.url) {
                    // m3u8：走本地加速（取列表顺便判断能不能用，预取前几片，AES 本地解密，去广告）
                    let a = await VODAccel.shared.prepare(m.url, headers: m.headers, start: start, warm: false, label: flag)
                    guard !Task.isCancelled, self.episode == e, self.line == curLine else { return }
                    self.resolving = false
                    switch a {
                    case .local(let lu, let sid):
                        p.play(lu, title: title, subtitle: sub, start: start, headers: [:], verified: true, fallback: m, accelSID: sid)
                        self.race(episode: e, line: curLine, sid: sid, start: start)
                    case .bad(let why):
                        VODService.forgetResolved(ep.url, source: src, flag: flag)
                        if !self.switchLine(why) { p.showError(self.allFailedText(why), title: title, subtitle: sub) }
                    case .passthrough:
                        p.play(m.url, title: title, subtitle: sub, start: start, headers: m.headers, verified: m.verified)
                    }
                } else {
                    self.resolving = false
                    p.play(m.url, title: title, subtitle: sub, start: start, headers: m.headers, verified: m.verified)
                    // 其他格式：边播边预检，明确不可用时马上换线路（不等内核超时）
                    if StreamProto.isHTTP(m.url), !m.verified { self.checkWhilePlaying(m, episode: e, line: curLine) }
                }
            case .failed(let why):
                self.resolving = false
                if !self.switchLine(why) { p.showError(self.allFailedText(why), title: title, subtitle: sub) }
            }
        }
    }

    private func checkWhilePlaying(_ m: VODPlayable, episode e: Int, line l: Int) {
        let url = m.url, h = m.headers
        Task { [weak self] in
            let v = await VODPreflight.check(url, headers: h)
            guard let self = self, !self.closed, self.episode == e, self.line == l, v.isBad else { return }
            self.player?.abandon(LF("预检不通过：%@", v.reason))
        }
    }

    /// 抢线：同一集在其他线路（最多 3 条）后台预热；当前线路 2.5 秒还没拿到第一片（或失败），
    /// 而别的线路已经拿到了，就换到更快的那条
    private func race(episode e: Int, line l: Int, sid: String, start: Double) {
        raceTask?.cancel()
        raceReady = [:]
        guard lines.count > 1, let v = vod else { return }
        let ls = lines
        let name = ls[l].episodes.indices.contains(e) ? ls[l].episodes[e].name : nil
        var others: [(Int, Int)] = []
        for li in ls.indices where li != l && !failedLines.contains(li) {
            let eps = ls[li].episodes
            if let n = name, let i = eps.firstIndex(where: { $0.name == n }) { others.append((li, i)) }
            else if eps.indices.contains(e) { others.append((li, e)) }
            if others.count >= 3 { break }
        }
        guard !others.isEmpty else { return }
        let parses = v.parses.filter { $0.enabled }
        let src = v.source(item.sourceID)
        raceTask = Task { [weak self] in
            for (li, ei) in others {
                let url = ls[li].episodes[ei].url
                let flag = ls[li].name
                Task { [weak self] in
                    let osid = await VODPreload.warm(url, parses: parses, source: src, flag: flag, start: start)
                    guard let self = self, let osid = osid, self.episode == e, self.line == l else { return }
                    self.raceReady[li] = (episode: ei, sid: osid)
                }
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            var waited = 2.5
            while waited <= 10 {
                guard let self = self, !Task.isCancelled, !self.closed, self.episode == e, self.line == l,
                      let p = self.player, !p.started else { return }
                let cur = VODAccel.shared.status(sid)
                if cur?.firstReady == true { return }   // 第一片已到，只是内核在起播：不换
                for li in self.raceReady.keys.sorted() {
                    guard let r = self.raceReady[li], let st = VODAccel.shared.status(r.sid), st.firstReady else { continue }
                    let from = self.lineName
                    let to = ls[li].name
                    VODLog.w("测速", "线路 \(from) \(String(format: "%.1f", waited)) 秒还没拿到第一片" + (cur?.firstFailed == true ? "（失败）" : "") + "，线路 \(to) 第一片 \(st.firstMs ?? 0) ms 已就绪，切换")
                    self.failedLines.insert(l)
                    self.showNotice(LF("线路 %@ 较慢，已切换到更快的 %@", from, to))
                    self.start(episode: r.episode, line: li, resume: false, at: start)
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                waited += 0.5
            }
        }
    }

    /// 预热一集（后台，不等结果）
    private func warm(episode e: Int, line l: Int) {
        guard let v = vod, lines.indices.contains(l), lines[l].episodes.indices.contains(e) else { return }
        let ep = lines[l].episodes[e]
        VODPreload.warmInBackground(ep.url, parses: v.parses.filter { $0.enabled }, source: v.source(item.sourceID),
                                    flag: lines[l].name, start: v.resumePosition(item: item, episode: e, lineName: lines[l].name))
    }

    /// 所有线路都失败时的提示
    private func allFailedText(_ why: String) -> String {
        lines.count > 1 ? LF("所有线路都无法播放这一集（%@）", why) : why
    }

    /// 同一集在其他线路上的位置（按集名匹配，其次按序号）。返回 nil = 没有可换的线路
    private func nextFallback(excluding bad: Set<Int>) -> (line: Int, episode: Int)? {
        let name = current?.name
        let idx = episode
        let order = Array(lines.indices.dropFirst(line + 1)) + Array(lines.indices.prefix(line))
        for l in order where !bad.contains(l) {
            let eps = lines[l].episodes
            if let n = name, let i = eps.firstIndex(where: { $0.name == n }) { return (l, i) }
            if eps.indices.contains(idx) { return (l, idx) }
        }
        return nil
    }

    /// 当前线路这一集不可用：自动换到下一条线路。返回 false = 所有线路都试过了
    private func switchLine(_ why: String) -> Bool {
        guard !closed else { return true }
        failedLines.insert(line)
        if let ep = current { VODService.forgetResolved(ep.url, source: vod?.source(item.sourceID), flag: lineName) }
        guard let next = nextFallback(excluding: failedLines) else {
            VODLog.e("换线", "\(item.name) · \(current?.name ?? "")：所有线路都无法播放")
            return false
        }
        let from = lineName
        let to = lines[next.line].name
        // 已经播了一段再断：从当前位置继续
        let pos: Double
        if let p = player, p.active, p.position > 1 { pos = p.position } else { pos = startPos }
        VODLog.w("换线", "线路 \(from) 不可用（\(why)），自动切换到 \(to)")
        showNotice(LF("线路 %@ 不可用，已切换到 %@", from, to))
        start(episode: next.episode, line: next.line, resume: false, at: pos)
        return true
    }

    /// 播放器所有内核都失败：有别的线路就接手（返回 true，播放器不显示错误面板）
    private func enginesFailed(_ why: String) -> Bool {
        guard nextFallback(excluding: failedLines.union([line])) != nil else { return false }
        // 不在播放器的回调里直接重新起播：回调返回后再换线
        Task { [weak self] in
            _ = self?.switchLine(why)
        }
        return true
    }

    private func showNotice(_ t: String) {
        noticeTask?.cancel()
        notice = t
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    func save(_ pos: Double, _ dur: Double) {
        guard let v = vod, let ep = current, pos >= 0 else { return }
        v.saveProgress(item: item, line: line, lineName: lineName, episode: episode, episodeName: ep.name, position: pos, duration: dur)
        // 看到 80%：预热下一集（点下一集 / 自动下一集时秒开）
        if dur > 60, pos / dur > 0.8, hasNext, warmedNextFor != episode {
            warmedNextFor = episode
            VODLog.i("加速", "已看到 80%，预热下一集")
            warm(episode: episode + 1, line: line)
        }
    }

    private func ended() {
        guard let v = vod else { return }
        if v.autoNext && hasNext { play(episode: episode + 1, resume: false) }
    }

    func next() { if hasNext { play(episode: episode + 1, resume: false) } }
    func previous() { if hasPrevious { play(episode: episode - 1, resume: false) } }

    /// 关闭：保存进度，停止播放（播放器在后台回收）
    func close() {
        closed = true
        task?.cancel()
        raceTask?.cancel()
        noticeTask?.cancel()
        guard let p = player else { return }
        p.onAllEnginesFailed = nil
        if p.active, p.position > 0 { save(p.position, p.duration) }
        p.onProgress = nil
        p.onEnded = nil
        p.onNext = nil
        p.onPrevious = nil
        p.artwork = nil
        p.stop()
    }
}

/// 点播画面
struct VODVideoSurface: UIViewRepresentable {
    let player: VODPlayer
    var mode: FitMode
    func makeUIView(context: Context) -> VideoHost {
        let host = VideoHost()
        host.backgroundColor = .black
        host.clipsToBounds = true
        host.isUserInteractionEnabled = false
        attach(host)
        host.mode = mode
        return host
    }
    func updateUIView(_ uiView: VideoHost, context: Context) {
        if uiView.video?.superview !== uiView { attach(uiView) }
        uiView.mode = mode
    }
    private func attach(_ host: VideoHost) {
        let v = player.videoView
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = true
        v.autoresizingMask = []
        host.addSubview(v)
        host.video = v
        host.setNeedsLayout()
    }
}

struct VODPlayerScreen: View {
    @EnvironmentObject var vod: VODStore
    @EnvironmentObject var player: VODPlayer
    @EnvironmentObject var store: Store
    @ObservedObject var session: VODPlayback
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var vSize

    @State private var controls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrub: Double = 0
    @State private var scrubbing = false
    @State private var showEpisodes = false
    @State private var fit: FitMode = .fit
    @State private var started = false
    @State private var showLog = false

    private var land: Bool { vSize == .compact }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                VODVideoSurface(player: player, mode: fit)
                    .ignoresSafeArea()
                    .frame(width: geo.size.width, height: land ? geo.size.height : min(geo.size.width * 9 / 16, geo.size.height))
                    .frame(maxHeight: .infinity)
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleControls() }
                    .onTapGesture(count: 2) { player.togglePause(); bump() }
                if player.isBuffering || session.resolving {
                    VStack(spacing: 8) {
                        ProgressView().progressViewStyle(.circular).tint(.white).scaleEffect(1.3)
                        if session.resolving { Text(L("正在获取播放地址…")).font(.caption).foregroundColor(.white.opacity(0.8)) }
                    }
                    .allowsHitTesting(false)
                }
                if let e = player.errorText { errorView(e) }
                if let n = session.notice {
                    VStack {
                        Text(n).font(.footnote.weight(.semibold)).foregroundColor(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Capsule().fill(Color.black.opacity(0.7)))
                            .padding(.top, land ? 16 : 60)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                if controls { overlay.transition(.opacity) }
                if showEpisodes { episodePanel(geo) }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(land || !controls)
        .modifier(LandscapeSystemGestures(on: land))
        .onAppear {
            guard !started else { return }
            started = true
            session.start()
            bump()
        }
        .onDisappear {
            hideTask?.cancel()
            session.close()
            Orientation.unlock()
        }
    }

    // MARK: 控制层

    private var overlay: some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            centerButtons
            Spacer()
            bottomBar
        }
        .background(
            LinearGradient(colors: [.black.opacity(0.65), .clear, .clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            circleButton("chevron.down") { close() }
            VStack(alignment: .leading, spacing: 2) {
                Text(session.item.name).font(.headline).foregroundColor(.white).lineLimit(1)
                let sub = [session.subtitle, session.lineName].filter { !$0.isEmpty }.joined(separator: " · ")
                if !sub.isEmpty { Text(sub).font(.caption).foregroundColor(.white.opacity(0.75)).lineLimit(1) }
            }
            Spacer()
            engineMenu
            Button { fit = fit.next; bump() } label: {
                Text(fit.title).font(.caption.weight(.semibold)).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
            }
        }
        .padding(.horizontal, 14).padding(.top, 8)
    }

    private var engineMenu: some View {
        Menu {
            ForEach(player.engines, id: \.self) { c in
                Button { player.use(c); bump() } label: {
                    if c == player.core { Label(Self.coreName(c), systemImage: "checkmark") } else { Text(Self.coreName(c)) }
                }
            }
        } label: {
            Text(Self.coreName(player.core)).font(.caption.weight(.semibold)).foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.18)))
        }
        .disabled(player.engines.count < 2)
    }

    static func coreName(_ c: PlayerController.Core) -> String {
        switch c {
        case .vlc: return "VLC"
        case .system: return L("系统")
        case .mpv: return "MPV"
        case .aether: return "Aether"
        case .ks: return "KSPlayer"
        }
    }

    private var centerButtons: some View {
        HStack(spacing: land ? 56 : 40) {
            Button { session.previous(); bump() } label: { icon("backward.end.fill", 22) }
                .disabled(!session.hasPrevious).opacity(session.hasPrevious ? 1 : 0.35)
            Button { player.skip(-10); bump() } label: { icon("gobackward.10", 26) }
            Button { player.togglePause(); bump() } label: {
                icon(player.isPlaying ? "pause.fill" : "play.fill", 34)
                    .frame(width: 66, height: 66)
                    .background(Circle().fill(Color.white.opacity(0.16)))
            }
            Button { player.skip(10); bump() } label: { icon("goforward.10", 26) }
            Button { session.next(); bump() } label: { icon("forward.end.fill", 22) }
                .disabled(!session.hasNext).opacity(session.hasNext ? 1 : 0.35)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text(VODPlayer.timeText(scrubbing ? scrub : player.position))
                    .font(.caption.monospacedDigit()).foregroundColor(.white)
                Slider(value: Binding(get: { scrubbing ? scrub : min(player.position, max(player.duration, 1)) },
                                      set: { scrub = $0 }),
                       in: 0...max(player.duration, 1), onEditingChanged: { editing in
                    if editing {
                        scrub = player.position
                        scrubbing = true
                        player.scrubbing = true
                        hideTask?.cancel()
                    } else {
                        player.seek(to: scrub)
                        scrubbing = false
                        player.scrubbing = false
                        bump()
                    }
                })
                .tint(Color(red: 1, green: 0.3, blue: 0.42))
                .disabled(player.duration <= 0)
                Text(player.duration > 0 ? VODPlayer.timeText(player.duration) : "--:--")
                    .font(.caption.monospacedDigit()).foregroundColor(.white.opacity(0.8))
            }
            HStack(spacing: 10) {
                Menu {
                    ForEach(VODPlayer.rates, id: \.self) { r in
                        Button { player.setRate(r); bump() } label: {
                            if abs(r - player.rate) < 0.01 { Label(Self.rateText(r), systemImage: "checkmark") } else { Text(Self.rateText(r)) }
                        }
                    }
                } label: { pill(abs(player.rate - 1) < 0.01 ? L("倍速") : Self.rateText(player.rate), "speedometer") }
                if session.episodes.count > 1 {
                    Button { withAnimation(.easeOut(duration: 0.22)) { showEpisodes = true; controls = false } } label: {
                        pill(L("选集"), "list.number")
                    }
                }
                Button { vod.autoNext.toggle(); bump() } label: {
                    pill(L("自动下一集"), vod.autoNext ? "checkmark.circle.fill" : "circle")
                }
                Spacer()
                Button {
                    Orientation.set(landscape: !land)
                    bump()
                } label: { icon(land ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", 18) }
            }
        }
        .padding(.horizontal, 16).padding(.bottom, land ? 10 : 18)
    }

    static func rateText(_ r: Double) -> String {
        r == r.rounded() ? String(format: "%.0f×", r) : (r * 100).truncatingRemainder(dividingBy: 10) == 0 ? String(format: "%.1f×", r) : String(format: "%.2f×", r)
    }

    private func errorView(_ e: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").font(.title).foregroundColor(.orange)
            Text(e).font(.subheadline).foregroundColor(.white).multilineTextAlignment(.center).padding(.horizontal, 30)
            HStack(spacing: 10) {
                Button {
                    if player.active { player.retry() } else { session.play(episode: session.episode, resume: true) }
                } label: { pill(L("重试"), "arrow.clockwise") }
                if lineCount > 1 {
                    Button { nextLine() } label: { pill(L("换线路"), "arrow.triangle.branch") }
                }
                if session.hasNext {
                    Button { session.next() } label: { pill(L("下一集"), "forward.end") }
                }
            }
            Button { showLog = true } label: { pill(L("查看日志"), "doc.text.magnifyingglass") }
        }
        .padding(20)
        .sheet(isPresented: $showLog) { VODLogSheet() }
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.6)))
    }

    private var lineCount: Int { session.lines.count }

    /// 当前线路播不了：换下一条有同一集的线路
    private func nextLine() {
        let name = session.current?.name
        for k in 1..<max(lineCount, 1) {
            let l = (session.line + k) % lineCount
            let eps = session.lines[l].episodes
            let e = eps.firstIndex { $0.name == name } ?? (eps.indices.contains(session.episode) ? session.episode : nil)
            if let e = e { session.play(episode: e, line: l, resume: true); return }
        }
    }

    private func episodePanel(_ geo: GeometryProxy) -> some View {
        let w = land ? min(geo.size.width * 0.42, 380) : geo.size.width
        return ZStack(alignment: land ? .trailing : .bottom) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { withAnimation { showEpisodes = false } }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L("选集")).font(.headline).foregroundColor(.white)
                    if lineCount > 1 {
                        Menu {
                            ForEach(session.lines.indices, id: \.self) { i in
                                Button {
                                    let eps = session.lines[i].episodes
                                    let e = eps.firstIndex { $0.name == session.current?.name } ?? min(session.episode, max(eps.count - 1, 0))
                                    session.play(episode: e, line: i, resume: true)
                                } label: {
                                    if i == session.line { Label(session.lines[i].name, systemImage: "checkmark") } else { Text(session.lines[i].name) }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(session.lineName).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption2)
                            }
                            .font(.caption.weight(.semibold)).foregroundColor(.white.opacity(0.85))
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.15)))
                        }
                    }
                    Spacer()
                    Button { withAnimation { showEpisodes = false } } label: { icon("xmark", 15) }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], spacing: 8) {
                            ForEach(session.episodes.indices, id: \.self) { i in
                                let on = i == session.episode
                                Button {
                                    session.play(episode: i, resume: true)
                                    withAnimation { showEpisodes = false }
                                } label: {
                                    Text(session.episodes[i].name).font(.caption.weight(on ? .bold : .regular))
                                        .lineLimit(1).minimumScaleFactor(0.7)
                                        .foregroundColor(.white)
                                        .frame(maxWidth: .infinity).padding(.vertical, 9).padding(.horizontal, 4)
                                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(on ? Color(red: 0.95, green: 0.25, blue: 0.4) : Color.white.opacity(0.12)))
                                }
                                .id(i)
                            }
                        }
                    }
                    .onAppear { proxy.scrollTo(session.episode, anchor: .center) }
                }
            }
            .padding(16)
            .frame(width: w)
            .frame(maxHeight: land ? .infinity : geo.size.height * 0.55)
            .background(Rectangle().fill(.ultraThinMaterial).environment(\.colorScheme, .dark).ignoresSafeArea())
            .transition(.move(edge: land ? .trailing : .bottom))
        }
    }

    // MARK: 小部件

    private func icon(_ name: String, _ size: CGFloat) -> some View {
        Image(systemName: name).font(.system(size: size, weight: .semibold)).foregroundColor(.white)
            .frame(minWidth: 36, minHeight: 36)
            .contentShape(Rectangle())
    }

    private func circleButton(_ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 16, weight: .bold)).foregroundColor(.white)
                .frame(width: 36, height: 36).background(Circle().fill(Color.white.opacity(0.18)))
        }
    }

    private func pill(_ t: String, _ icon: String) -> some View {
        Label(t, systemImage: icon).font(.caption.weight(.semibold)).foregroundColor(.white)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(Capsule().fill(Color.white.opacity(0.18)))
    }

    private func toggleControls() {
        withAnimation(.easeOut(duration: 0.2)) { controls.toggle() }
        if controls { bump() }
    }

    /// 显示控制层，3.5 秒没操作自动隐藏（暂停 / 出错 / 拖动时不隐藏）
    private func bump() {
        if !controls { withAnimation(.easeOut(duration: 0.2)) { controls = true } }
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, player.isPlaying, !scrubbing, player.errorText == nil else { return }
            withAnimation(.easeOut(duration: 0.3)) { controls = false }
        }
    }

    private func close() {
        if land { Orientation.set(landscape: false) }
        dismiss()
    }
}
