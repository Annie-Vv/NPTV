import SwiftUI
import UIKit

// 点播播放页：进度条、暂停、±10 秒、倍速、上一集 / 下一集、选集、横屏全屏、续播、自动下一集。

/// 一次点播会话：当前影片、线路、集数；负责解析地址、起播、保存进度、自动下一集
@MainActor
final class VODPlayback: ObservableObject, Identifiable {
    let id = UUID()
    /// 2.6.2：自动换源后会换成另一个源的同一部影片
    @Published private(set) var item: VODItem
    @Published private(set) var lines: [VODLine]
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
    /// 2.6.8：播放健康记账去重（每集只记一次成功、一次失败；用户手动选集/换线时清掉本集的键）
    private var healthLoggedSuccess = Set<String>()
    private var healthLoggedFailure = Set<String>()
    private func healthKey(episode e: Int) -> String { "\(item.sourceID.uuidString)-\(item.vodID)-\(e)" }
    /// 2.6.8：起播成功记账（权重 5；logStartIfReady 每 start() 只触发一次，这里再按集去重一次，
    /// applyClean 换列表重启也不会重复记）
    private func recordPlaySuccess() {
        let key = healthKey(episode: episode)
        guard !healthLoggedSuccess.contains(key) else { return }
        healthLoggedSuccess.insert(key)
        guard let src = vod?.source(item.sourceID) else { return }
        VODProbeCache.Store.shared.recordPlaySuccess(forKey: CMSAPI.dedupeKey(src))
    }
    /// 2.6.8：播放失败记账（权重 1；每集只记一次——同一集多条线路连着失败不重复扣分，
    /// 3 次不同集失败才判坏；探测失败不走这里）
    private func recordPlayFailure() {
        let key = healthKey(episode: episode)
        guard !healthLoggedFailure.contains(key) else { return }
        healthLoggedFailure.insert(key)
        guard let src = vod?.source(item.sourceID) else { return }
        VODProbeCache.Store.shared.recordPlayFailure(forKey: CMSAPI.dedupeKey(src))
    }
    /// 当前这次起播的开始位置（换线路时沿用）
    private var startPos: Double = 0
    private var closed = false
    /// 测速：同一集在其他线路上第一片开头 64 KB 的用时（线路 → 集数、毫秒）
    private var raceReady: [Int: (episode: Int, ms: Int)] = [:]
    /// 测速：当前线路第一片的结果（nil = 还没测完；ms 为 nil = 失败）
    private var raceOwn: (done: Bool, ms: Int?) = (done: false, ms: nil)
    /// 测速代号（换集 / 换线后旧的测速结果作废）
    private var raceGen = 0
    private var raceTask: Task<Void, Never>?
    /// 已经为哪一集预热过下一集
    private var warmedNextFor = -1
    /// 这一集在所有线路上都已知失效（源站 404）：错误面板显示「换源搜索同名」
    @Published var allDead = false
    /// 「换源搜索同名」：关闭播放页后由详情页打开搜索（参数是片名）
    var onSearch: ((String) -> Void)?
    /// 2.5.0 正在播离线下载的文件（播放页标“离线”）
    @Published var offline = false
    /// 2.5.0 离线文件是 HLS（index.m3u8）而用户选的是系统 / AetherEngine 内核：播不了，问用户要不要用 VLC 播（不偷偷换）
    @Published var offlineVLCOffer: URL?
    /// 2.5.0 跳过片头片尾（这部剧的设置）
    @Published var skip = VODSkipSetting()
    /// 2.5.0 已经起播过（画中画里关掉播放页后再还原：重新挂上，不重新起播）
    private(set) var hasStarted = false
    /// 2.5.0 画中画中关掉了播放页、还在小窗里播的会话（整个 App 只有一个）
    static var detached: VODPlayback?
    /// 2.5.0 下一集提前解析好的结果（换集时立刻用；没好就照常解析，不等它）
    private var nextReady: (episode: Int, line: Int, media: VODPlayable, plan: VODHLSPlan?, at: Date)?
    private var prefetchFor = -1
    private var prefetchTask: Task<Void, Never>?
    /// 2.6.2 自动换源：进行中的搜索、这一集已经试过的源（不来回换）
    fileprivate var autoTask: Task<Void, Never>?
    fileprivate var autoTried = Set<UUID>()
    fileprivate var autoEpisodeKey = ""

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
        // 2.5.0 另一个影视还在小窗里播（播放页已关）：先存它的进度、关掉小窗，再播这个
        if let d = Self.detached, d !== self { d.finishDetached(endPiP: true) }
        hasStarted = true
        closed = false
        skip = VODSkip.load(source: item.sourceID.uuidString, vodID: item.vodID, title: item.name)
        // 2.6.2 剧集记忆：这部剧上次用的倍速（没记过就是 1 倍）
        let mem = VODMemoryStore.load(source: item.sourceID.uuidString, vodID: item.vodID, title: item.name)
        if abs(p.rate - mem.rate) > 0.01 { p.setRate(mem.rate) }
        bind(p)
        let pic = item.pic
        Task { [weak p] in
            let img = await PosterCache.shared.image(pic)
            p?.artwork = img
        }
        _ = v
        play(episode: episode, line: line, resume: true)
    }

    /// 把播放器回调接到这个会话（起播、从小窗还原时）
    private func bind(_ p: VODPlayer) {
        p.onProgress = { [weak self] pos, dur in self?.save(pos, dur) }
        p.onEnded = { [weak self] in self?.ended() }
        p.onNext = { [weak self] in self?.next() }
        p.onPrevious = { [weak self] in self?.previous() }
        p.onAllEnginesFailed = { [weak self] why in self?.enginesFailed(why) ?? false }
        p.onPlayStarted = { [weak self] in self?.recordPlaySuccess() }
        p.onAdSkipped = { [weak self] secs in self?.showNotice(LF("已跳过广告 %@ 秒", String(secs))) }
        p.onOutro = { [weak self] in self?.outroReached() }
        p.onPiPRestore = { [weak self] in self?.pipRestore() }
        p.onPiPClosed = { [weak self] in self?.pipClosed() }
        p.outroSeconds = VODSkip.enabled ? skip.outro : 0
        // 2.6.11：分片测速供播放失败原因链用（首片读到没有/几毫秒）
        p.segmentProbe = { [weak self] in self?.segmentProbeText() ?? "未测速" }
    }

    /// 2.6.11：原因链里的分片状态——本线路首片读到没有（race() 的测速结果）
    private func segmentProbeText() -> String {
        guard lines.count > 1 else { return "未测速（单线路）" }
        if raceOwn.done { return raceOwn.ms.map { "首片 \($0)ms" } ?? "首片失败" }
        if !raceReady.isEmpty { return "首片未读到（别线已读到）" }
        return "首片未读到"
    }

    /// 选集 / 换线路（用户操作）：清空失败记录后起播
    func play(episode e: Int, line l: Int? = nil, resume: Bool) {
        failedLines = []
        // 2.6.8：手动重试本集时清掉本集的健康记账去重键，新的起播重新记
        healthLoggedSuccess.remove(healthKey(episode: e))
        healthLoggedFailure.remove(healthKey(episode: e))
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
        let start0 = at ?? (resume ? v.resumePosition(item: item, episode: e, lineName: lineName) : 0)
        // 2.5.0 跳过片头：从头 / 片头里开始播时直接从片头结束点起播（续播、换线路沿用位置时不跳）
        let introTo = at == nil ? VODSkip.introTarget(skip, start: start0, enabled: VODSkip.enabled) : nil
        let start = introTo ?? start0
        startPos = start
        let parses = v.parses.filter { $0.enabled }
        let src = v.source(item.sourceID)
        let flag = lineName
        let curLine = line
        rememberLine()
        VODLog.i("选集", "\(item.name) · \(lineName) · \(ep.name)" + (start > 1 ? " · 上次看到 \(VODPlayer.timeText(start))" : ""))
        // 2.6.11：选集时若已有一次起播在途，记清上一次是被取消还是被取代
        // （18:08:22 那次重复起播：上一条线 MPV 等了 17 秒没出画面就被这次选集取代）
        if resolving || p.active {
            if let prev = p.inFlightSummary() {
                VODLog.i("选集", "取代上一次起播：\(prev)，已取消")
            } else if resolving {
                VODLog.i("选集", "取代上一次起播：正在解析地址，已取消")
            }
        }
        task?.cancel()
        raceTask?.cancel()
        raceGen += 1
        raceReady = [:]
        resolving = true
        p.tapAt = Date()
        p.preparing(title: title, subtitle: sub)
        p.outroSeconds = VODSkip.enabled ? skip.outro : 0
        allDead = false
        offline = false
        offlineVLCOffer = nil
        if let t = introTo {
            VODLog.i("片头", "跳过片头：从 \(VODPlayer.timeText(t)) 起播")
            showNotice(L("已跳过片头"))
        }
        // 2.5.0 离线下载过这一集：直接播本机文件（不解析、不预检、不中转）
        if let f = VODDownloads.shared.localFile(forEpisodeURL: ep.url) {
            resolving = false
            nextReady = nil
            v.saveProgress(item: item, line: line, lineName: lineName, episode: e, episodeName: ep.name, position: start, duration: 0)
            playOffline(f, title: title, sub: sub, start: start)
            return
        }
        // 这一集在所有线路上都已知失效（30 分钟内查到过源站 404）：立刻提示，不再请求、不再重试
        if allLinesDead(name: ep.name, index: e) {
            resolving = false
            VODLog.e("换线", "\(item.name) · \(ep.name)：所有线路都已知失效（源站 404），不再请求")
            giveUp("HTTP 404", title: title, sub: sub)
            return
        }
        // 先记一条历史（还没开始播也能在“继续观看”里找到）
        v.saveProgress(item: item, line: line, lineName: lineName, episode: e, episodeName: ep.name, position: start, duration: 0)
        // 2.5.0 下一集已经提前解析好了（10 分钟内）：立刻起播，不再解析
        if let r = nextReady, r.episode == e, r.line == curLine, Date().timeIntervalSince(r.at) < 600 {
            nextReady = nil
            resolving = false
            VODLog.i("预解析", "\(ep.name) 用提前解析好的地址起播（\(Int(Date().timeIntervalSince(r.at))) 秒前解析）")
            if let plan = r.plan {
                playHLS(.ok(plan), r.media, episode: e, line: curLine, start: start, title: title, sub: sub, ep: ep, flag: flag)
            } else {
                p.play(r.media.url, title: title, subtitle: sub, start: start, headers: r.media.headers, verified: r.media.verified)
                if StreamProto.isHTTP(r.media.url), !r.media.verified { checkWhilePlaying(r.media, episode: e, line: curLine) }
            }
            return
        }
        if let r = nextReady, r.episode != e || r.line != curLine || Date().timeIntervalSince(r.at) >= 600 { nextReady = nil }
        task = Task { [weak self] in
            let r = await VODService.resolveCached(ep.url, parses: parses, source: src, flag: flag, extraHeaders: ep.headers)
            guard let self = self, !Task.isCancelled, self.episode == e, self.line == curLine else { return }
            switch r {
            case .media(let m):
                if VODHLS.isHLS(m.url) {
                    // m3u8：播放器直接播远程地址（不经过本地代理）。
                    // 预解析好了（打开详情页时已取过播放列表）：直接播选好画质的子列表，按广告时间段跳过插播广告
                    // 1.9.1：不再等正在进行的预解析（1.9.0 最多等 0.8 秒，实测白白多花 0.8 秒）。已缓存就直接用；
                    // 没缓存就马上用原地址起播，广告时间段稍后到也照样能跳（跳广告靠 seek）
                    let pre = VODHLS.shared.cached(m.url, headers: m.headers)
                    if let c = pre {
                        self.resolving = false
                        self.playHLS(c, m, episode: e, line: curLine, start: start, title: title, sub: sub, ep: ep, flag: flag)
                        return
                    }
                    // 没预解析过：马上用原地址起播，同时取播放列表（只为判断能不能用、算广告时间段，不等它）
                    self.resolving = false
                    p.play(m.url, title: title, subtitle: sub, start: start, headers: m.headers, verified: m.verified)
                    let hr = await VODHLS.shared.resolve(m.url, headers: m.headers, label: flag)
                    guard !Task.isCancelled, !self.closed, self.episode == e, self.line == curLine else { return }
                    switch hr {
                    case .ok(let plan):
                        p.adSource = flag
                        if let cl = plan.clean { p.applyClean(cl, for: m.url) } else { p.updateAds(plan.ads, for: m.url) }
                        self.race(episode: e, line: curLine, own: plan.segment(at: start), headers: m.headers, start: start)
                    case .bad(let why):
                        VODService.forgetResolved(ep.url, source: src, flag: flag)
                        if VODDead.isGone(why) { VODDead.shared.mark(ep.url, source: src, flag: flag, why: Self.goneCode(why)) }
                        if !p.started {
                            p.abandon(why)
                        }
                    case .passthrough:
                        break
                    }
                } else {
                    self.resolving = false
                    p.play(m.url, title: title, subtitle: sub, start: start, headers: m.headers, verified: m.verified)
                    // 其他格式：边播边预检，明确不可用时马上换线路（不等内核超时）
                    if StreamProto.isHTTP(m.url), !m.verified { self.checkWhilePlaying(m, episode: e, line: curLine) }
                }
            case .failed(let why):
                self.resolving = false
                if !self.switchLine(why) { self.giveUp(why, title: title, sub: sub) }
            }
        }
    }

    /// 2.5.0 播离线文件。系统内核 / AetherEngine 播不了本机的 HLS（AVPlayer 不支持 file:// 的 m3u8），
    /// AetherEngine 也不播本机文件：如实告诉用户，给一个“用 VLC 播放”按钮（不偷偷换内核）
    private func playOffline(_ f: URL, title: String, sub: String, start: Double) {
        guard let p = player else { return }
        offline = true
        let s = f.absoluteString
        let k = p.store?.kernel ?? .auto
        let hls = VODPlayer.isLocalHLS(s)
        if (k == .system && hls) || k == .aether {
            offlineVLCOffer = f
            let why = k == .aether ? L("AetherEngine 不能播放本机离线文件") : L("系统内核不能播放离线下载的 HLS（m3u8）文件")
            VODLog.w("离线", "\(title) \(sub)：\(why)，等用户选择用 VLC 播放")
            showNotice(why)
            p.showError(why + L("，可以用 VLC 播放这个离线文件"), title: title, subtitle: sub)
            return
        }
        VODLog.i("离线", "\(title) \(sub)：播放离线文件 \(f.lastPathComponent)")
        p.play(s, title: title, subtitle: sub, start: start, headers: [:], verified: true)
    }

    /// “用 VLC 播放此文件”（用户点了才换，只这一集用 VLC，不改设置里的内核）
    func playOfflineWithVLC() {
        guard let p = player, let f = offlineVLCOffer else { return }
        offlineVLCOffer = nil
        VODLog.i("离线", "用户选择用 VLC 播放离线文件 \(f.lastPathComponent)")
        let pos = p.position > 1 ? p.position : startPos
        p.play(f.absoluteString, title: item.name, subtitle: subtitle, start: pos, headers: [:], verified: true, only: .vlc)
    }

    /// 用预解析结果起播（地址仍是远程地址）
    private func playHLS(_ r: VODHLSResult, _ m: VODPlayable, episode e: Int, line l: Int, start: Double,
                         title: String, sub: String, ep: VODEpisode, flag: String) {
        guard let p = player else { return }
        switch r {
        case .ok(let plan):
            p.adSource = flag
            p.play(plan.playURL, title: title, subtitle: sub, start: start, headers: m.headers, verified: true,
                   fallback: plan.playURL != m.url ? m : nil, ads: plan.ads, clean: plan.clean,
                   preparse: "预解析 \(plan.segs.count) 片 · \(plan.ms)ms")
            // 续播位置是去广告后的时间轴：找片段时换回原列表的时间
            race(episode: e, line: l, own: plan.segment(at: plan.clean?.originalTime(start) ?? start), headers: m.headers, start: start)
        case .bad(let why):
            VODService.forgetResolved(ep.url, source: vod?.source(item.sourceID), flag: flag)
            if VODDead.isGone(why) { VODDead.shared.mark(ep.url, source: vod?.source(item.sourceID), flag: flag, why: Self.goneCode(why)) }
            if !switchLine(why) { giveUp(why, title: title, sub: sub) }
        case .passthrough:
            p.play(m.url, title: title, subtitle: sub, start: start, headers: m.headers, verified: m.verified)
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

    /// 测速抢线（轻量）：当前线路和其他线路（最多 2 条）各读第一片开头 64 KB 计时，不整片下载；
    /// 2.5 秒后播放器还没出画面，而当前线路第一片没读到（慢或失败）、别的线路已经读到了，就换到更快的那条
    private func race(episode e: Int, line l: Int, own: URL?, headers: [String: String], start: Double) {
        raceTask?.cancel()
        raceGen += 1
        let gen = raceGen
        raceReady = [:]
        raceOwn = (done: false, ms: nil)
        // 当前线路拿不到片段地址（播放列表没解析出来）就不抢线：没法比较快慢
        guard lines.count > 1, let ownURL = own, let v = vod else { return }
        let ls = lines
        let name = ls[l].episodes.indices.contains(e) ? ls[l].episodes[e].name : nil
        var others: [(Int, Int)] = []
        for li in ls.indices where li != l && !failedLines.contains(li) {
            let eps = ls[li].episodes
            if let n = name, let i = eps.firstIndex(where: { $0.name == n }) { others.append((li, i)) }
            else if eps.indices.contains(e) { others.append((li, e)) }
            if others.count >= 2 { break }
        }
        guard !others.isEmpty else { return }
        let parses = v.parses.filter { $0.enabled }
        let src = v.source(item.sourceID)
        Task { [weak self] in
            let ms = await VODHLS.shared.probe(ownURL, headers: headers)
            guard let self = self, self.raceGen == gen else { return }
            self.raceOwn = (done: true, ms: ms)
        }
        for (li, ei) in others {
            let url = ls[li].episodes[ei].url
            let flag = ls[li].name
            Task { [weak self] in
                guard let w = await VODPreload.warm(url, parses: parses, source: src, flag: flag) else { return }
                let target: URL?
                if let plan = w.plan { target = plan.segment(at: plan.clean?.originalTime(start) ?? start) }
                else if VODHLS.isHLS(w.media.url) { target = nil }
                else { target = URL(string: w.media.url) }
                guard let t = target, let ms = await VODHLS.shared.probe(t, headers: w.media.headers) else { return }
                guard let self = self, self.raceGen == gen else { return }
                self.raceReady[li] = (episode: ei, ms: ms)
                VODLog.i("测速", "线路 \(flag) 第一片 \(ms) ms")
            }
        }
        raceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            var waited = 2.5
            while waited <= 10 {
                guard let self = self, !Task.isCancelled, !self.closed, self.raceGen == gen, self.episode == e, self.line == l,
                      let p = self.player, !p.started else { return }
                // 当前线路第一片已读到：线路没问题，只是内核在起播，不换
                if self.raceOwn.done, let ms = self.raceOwn.ms {
                    VODLog.i("测速", "线路 \(self.lineName) 第一片 \(ms) ms")
                    return
                }
                if let li = self.raceReady.keys.sorted(by: { (self.raceReady[$0]?.ms ?? 0) < (self.raceReady[$1]?.ms ?? 0) }).first,
                   let r = self.raceReady[li] {
                    let from = self.lineName
                    let to = ls[li].name
                    VODLog.w("测速", "线路 \(from) \(String(format: "%.1f", waited)) 秒还没读到第一片" + (self.raceOwn.done ? "（失败）" : "") + "，线路 \(to) 第一片 \(r.ms) ms，切换")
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
        if let ep = current, allLinesDead(name: ep.name, index: episode) {
            allDead = true
            return L("这一集在源站已失效（所有线路 404），请换其他源搜索")
        }
        return lines.count > 1 ? LF("所有线路都无法播放这一集（%@）", why) : why
    }

    /// 「换源搜索同名」：交给详情页（关闭播放页后打开搜索）
    func requestSearch() {
        onSearch?(item.name)
    }

    /// 失败原因里的 404 / 410 → 记录用的简短原因
    static func goneCode(_ why: String) -> String {
        why.contains("HTTP 410") ? "HTTP 410" : "HTTP 404"
    }

    /// 线路 l 上和这一集对应的集序号（按集名匹配，其次按序号）
    private func matchEpisode(line l: Int, name: String?, index: Int) -> Int? {
        guard lines.indices.contains(l) else { return nil }
        let eps = lines[l].episodes
        if let n = name, let i = eps.firstIndex(where: { $0.name == n }) { return i }
        return eps.indices.contains(index) ? index : nil
    }

    /// 线路 l 的第 i 集已知失效（源站 404 / 410，30 分钟内）
    private func isDead(line l: Int, episode i: Int) -> Bool {
        guard let v = vod, lines.indices.contains(l), lines[l].episodes.indices.contains(i) else { return false }
        return VODDead.shared.isDead(lines[l].episodes[i].url, source: v.source(item.sourceID), flag: lines[l].name)
    }

    /// 这一集在所有有它的线路上都已知失效
    private func allLinesDead(name: String?, index: Int) -> Bool {
        var any = false
        for l in lines.indices {
            guard let i = matchEpisode(line: l, name: name, index: index) else { continue }
            any = true
            if !isDead(line: l, episode: i) { return false }
        }
        return any
    }

    /// 同一集在其他线路上的位置（按集名匹配，其次按序号）。返回 nil = 没有可换的线路
    private func nextFallback(excluding bad: Set<Int>) -> (line: Int, episode: Int)? {
        let name = current?.name
        let idx = episode
        let order = Array(lines.indices.dropFirst(line + 1)) + Array(lines.indices.prefix(line))
        for l in order where !bad.contains(l) {
            // 已知失效的线路（这一集源站 404）不再去试
            guard let i = matchEpisode(line: l, name: name, index: idx), !isDead(line: l, episode: i) else { continue }
            return (l, i)
        }
        return nil
    }

    /// 当前线路这一集不可用：自动换到下一条线路。返回 false = 所有线路都试过了
    private func switchLine(_ why: String) -> Bool {
        guard !closed else { return true }
        failedLines.insert(line)
        recordPlayFailure()
        if let ep = current {
            VODService.forgetResolved(ep.url, source: vod?.source(item.sourceID), flag: lineName)
            if VODDead.isGone(why) { VODDead.shared.mark(ep.url, source: vod?.source(item.sourceID), flag: lineName, why: Self.goneCode(why)) }
        }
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
        if VODDead.isGone(why), let ep = current {
            VODDead.shared.mark(ep.url, source: vod?.source(item.sourceID), flag: lineName, why: Self.goneCode(why))
            // 所有线路都已知失效：显示“换源搜索”的提示（不用播放器默认的错误面板）
            if nextFallback(excluding: failedLines.union([line])) == nil, allLinesDead(name: ep.name, index: episode) {
                let t = item.name, sub = subtitle
                recordPlayFailure()
                Task { [weak self] in
                    guard let self = self, !self.closed else { return }
                    VODLog.e("换线", "\(self.item.name) · \(ep.name)：所有线路都已知失效（源站 404）")
                    self.giveUp(why, title: t, sub: sub)
                }
                return true
            }
        }
        guard nextFallback(excluding: failedLines.union([line])) != nil else {
            // 所有线路都试过了（和 TVBox / 影视仓一样）：显示错误，带「重试」「换源搜索同名」，不再自动循环重试
            let t = item.name, sub = subtitle
            recordPlayFailure()
            Task { [weak self] in
                guard let self = self, !self.closed else { return }
                VODLog.e("换线", "\(self.item.name) · \(self.current?.name ?? "")：所有线路都无法播放（\(why)）")
                self.giveUp(why, title: t, sub: sub)
            }
            return true
        }
        // 不在播放器的回调里直接重新起播：回调返回后再换线
        Task { [weak self] in
            _ = self?.switchLine(why)
        }
        return true
    }

    /// 播放页的短提示（画面比例切换等）
    func flash(_ t: String) { showNotice(t) }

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
        // 2.5.0 下一集提前解析：剩 3 分钟以内（设了片尾就再提前片尾那么多）或看到 85%，后台解析好下一集备用
        if dur > 60, hasNext, prefetchFor != episode {
            let outro = VODSkip.enabled ? skip.outro : 0
            if dur - pos <= 180 + outro || pos / dur >= 0.85 { prefetchNext(remaining: dur - pos) }
        }
    }

    /// 后台解析下一集（地址 + 播放列表），结果留给换集时用；换集从不等它
    private func prefetchNext(remaining: Double) {
        guard let v = vod, lines.indices.contains(line) else { return }
        prefetchFor = episode
        warmedNextFor = episode
        let e = episode + 1, l = line
        guard lines[l].episodes.indices.contains(e) else { return }
        let ep = lines[l].episodes[e]
        if VODDownloads.shared.localFile(forEpisodeURL: ep.url) != nil {
            VODLog.i("预解析", "下一集 \(ep.name) 已离线下载，不用提前解析")
            return
        }
        let parses = v.parses.filter { $0.enabled }
        let src = v.source(item.sourceID)
        let flag = lines[l].name
        let t0 = Date()
        VODLog.i("预解析", "还剩 \(VODPlayer.timeText(max(remaining, 0)))，提前解析下一集 \(ep.name)")
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            let w = await VODPreload.warm(ep.url, parses: parses, source: src, flag: flag)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            guard let self = self, !Task.isCancelled, !self.closed else { return }
            if let w = w {
                self.nextReady = (episode: e, line: l, media: w.media, plan: w.plan, at: Date())
                VODLog.i("预解析", "下一集 \(ep.name) 已解析好（\(ms) ms" + (w.plan != nil ? "，含播放列表" : "") + "）")
            } else {
                VODLog.w("预解析", "下一集 \(ep.name) 提前解析失败（\(ms) ms），换集时照常解析")
            }
        }
    }

    private func ended() {
        // 2.5.0 睡眠定时“本集结束后停止”：不进下一集
        if SleepTimer.shared.stopAtEpisodeEnd {
            VODLog.i("睡眠定时", "本集播完，停止播放")
            SleepTimer.shared.episodeEnded()
            return
        }
        guard let v = vod else { return }
        if v.autoNext && hasNext { play(episode: episode + 1, resume: false) }
    }

    /// 2.5.0 播到片尾（跳过片尾）：开了“本集结束后停止”就停；否则自动下一集
    private func outroReached() {
        if SleepTimer.shared.stopAtEpisodeEnd {
            VODLog.i("睡眠定时", "到片尾，本集结束，停止播放")
            SleepTimer.shared.episodeEnded()
            return
        }
        guard let v = vod, v.autoNext, hasNext else { return }
        showNotice(L("已跳过片尾"))
        play(episode: episode + 1, resume: false)
    }

    // MARK: 2.5.0 跳过片头片尾设置

    func updateSkip(_ s: VODSkipSetting) {
        skip = s
        VODSkip.save(s, source: item.sourceID.uuidString, vodID: item.vodID, title: item.name)
        player?.outroSeconds = VODSkip.enabled ? s.outro : 0
        VODLog.i("片头片尾", "\(item.name)：片头 \(VODSkip.text(s.intro)) · 片尾 \(VODSkip.text(s.outro))")
    }

    func setSkipEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: VODSkip.enabledKey)
        player?.outroSeconds = on ? skip.outro : 0
    }

    // MARK: 2.5.0 画中画中关闭 / 还原播放页（和直播一样）

    var vodStore: VODStore? { vod }
    var vodPlayer: VODPlayer? { player }

    /// 画中画中关掉了播放页：会话留着（小窗继续播、进度照存、自动下一集照常）
    func detach() {
        guard let p = player else { return }
        Self.detached = self
        p.screenVisible = false
        // 开直播 / 强制更新等从外面停掉点播：先存进度、放掉会话（不再回头调 stop，避免递归）
        p.onStop = { [weak self] in self?.close(stopPlayer: false) }
        VODLog.i("画中画", "关闭播放页，小窗继续播放")
    }

    /// 播放页重新显示（从小窗还原）
    func reattach() {
        if Self.detached === self { Self.detached = nil }
        closed = false
        guard let p = player else { return }
        p.onStop = nil
        p.screenVisible = true
        bind(p)
        VODLog.i("画中画", "从小窗还原，播放页重新打开")
    }

    private func pipRestore() {
        guard Self.detached === self else { return }
        VODPlayPiP.present(self)
    }

    private func pipClosed() {
        guard Self.detached === self else { return }
        VODLog.i("画中画", "小窗已关闭（播放页已关），停止播放")
        finishDetached(endPiP: false)
    }

    /// 结束小窗里的会话：存进度、停止播放
    func finishDetached(endPiP: Bool) {
        if Self.detached === self { Self.detached = nil }
        if endPiP { player?.endPiP() }
        close()
    }

    func next() { if hasNext { play(episode: episode + 1, resume: false) } }
    func previous() { if hasPrevious { play(episode: episode - 1, resume: false) } }

    /// 关闭：保存进度，停止播放（播放器在后台回收）。stopPlayer = false：播放器正在被外面停掉，只放掉会话
    func close(stopPlayer: Bool = true) {
        closed = true
        if Self.detached === self { Self.detached = nil }
        task?.cancel()
        autoTask?.cancel()
        raceTask?.cancel()
        noticeTask?.cancel()
        prefetchTask?.cancel()
        nextReady = nil
        guard let p = player else { return }
        p.onAllEnginesFailed = nil
        p.onPlayStarted = nil
        if p.active, p.position > 0 { save(p.position, p.duration) }
        p.onProgress = nil
        p.onEnded = nil
        p.onNext = nil
        p.onPrevious = nil
        p.onOutro = nil
        p.onPiPRestore = nil
        p.onPiPClosed = nil
        p.onStop = nil
        p.screenVisible = false
        p.artwork = nil
        if stopPlayer { p.stop() }
    }
}

// MARK: - 2.6.2 剧集记忆 + 自动换源

extension VODPlayback {
    /// 记住这部剧用的线路（自动换线后也记成能播的那条）
    fileprivate func rememberLine() {
        let n = lineName
        guard !n.isEmpty else { return }
        VODMemoryStore.update(source: item.sourceID.uuidString, vodID: item.vodID, title: item.name) { $0.lineName = n }
    }

    /// 记住这部剧的倍速（播放页选倍速时调用）
    func rememberRate(_ r: Double) {
        VODMemoryStore.update(source: item.sourceID.uuidString, vodID: item.vodID, title: item.name) { $0.rate = r }
    }

    /// 当前线路和本源其他线路都失败：开了“自动换源”就到其他可搜索的源找同名同集，找不到再显示错误
    fileprivate func giveUp(_ why: String, title: String, sub: String) {
        guard !closed else { return }
        let text = allFailedText(why)
        guard let v = vod, v.autoSwitchSource, !offline, let ep = current else {
            player?.showError(text, title: title, subtitle: sub)
            return
        }
        // 换了一集就重新计算已试过的源
        let key = VODMatch.normalize(item.name) + "|" + ep.name
        if key != autoEpisodeKey { autoEpisodeKey = key; autoTried = [] }
        autoTried.insert(item.sourceID)
        let candidates = VODSearchScope.change.filter(v.enabledSources).filter { !autoTried.contains($0.id) }
        guard !candidates.isEmpty else {
            player?.showError(text, title: title, subtitle: sub)
            return
        }
        let name = item.name, epName = ep.name, epIndex = episode, epCount = episodes.count
        let pos: Double = { if let p = player, p.active, p.position > 1 { return p.position } else { return startPos } }()
        VODLog.w("换源", "\(name) · \(epName)：本源所有线路都失败（\(why)），到其他 \(candidates.count) 个源找同名同集")
        resolving = true
        player?.preparing(title: title, subtitle: sub)
        showNotice(L("本源无法播放，正在其他源找同一集…"))
        autoTask?.cancel()
        autoTask = Task { [weak self] in
            let found = await VODAutoSource.find(title: name, episodeName: epName, episodeIndex: epIndex, episodeCount: epCount,
                                                 in: candidates) { id in
                await MainActor.run { _ = self?.autoTried.insert(id) }
            }
            guard let self = self, !Task.isCancelled, !self.closed else { return }
            self.resolving = false
            guard let f = found else {
                VODLog.e("换源", "\(name) · \(epName)：其他源也没有找到能播的同一集")
                self.player?.showError(text + L("（其他源也没有找到同一集）"), title: title, subtitle: sub)
                return
            }
            let srcName = v.source(f.item.sourceID)?.name ?? ""
            VODLog.i("换源", "已自动切换到 \(srcName)：\(f.item.name) · \(f.lines[f.line].name) · \(f.lines[f.line].episodes[f.episode].name)")
            self.adopt(f.item, lines: f.lines, line: f.line, episode: f.episode, at: pos)
            self.showNotice(LF("已自动切换到 %@ 源", srcName))
        }
    }

    /// 换成另一个源的同一部影片（自动换源），从原来的位置接着播
    fileprivate func adopt(_ newItem: VODItem, lines newLines: [VODLine], line l: Int, episode e: Int, at pos: Double) {
        item = newItem
        lines = newLines
        failedLines = []
        nextReady = nil
        warmedNextFor = -1
        prefetchFor = -1
        skip = VODSkip.load(source: item.sourceID.uuidString, vodID: item.vodID, title: item.name)
        player?.outroSeconds = VODSkip.enabled ? skip.outro : 0
        start(episode: e, line: l, resume: false, at: pos > 1 ? pos : nil)
    }
}

/// 2.6.2：在其他源里找同名同集（只用能搜索、允许换源的苹果CMS 等源；插件不做）
enum VODAutoSource {
    struct Found {
        var item: VODItem
        var lines: [VODLine]
        var line: Int
        var episode: Int
    }

    /// 按源的延迟顺序搜；片名规范化后完全一致才算同一部，集按集名 / 集数匹配。找到第一个就停
    static func find(title: String, episodeName: String, episodeIndex: Int, episodeCount: Int,
                     in sources: [VODSource], tried: @escaping (UUID) async -> Void) async -> Found? {
        let keyword = searchKeyword(title)
        for await hit in VODService.searchAll(sources, keyword: keyword, timeout: 8, maxConcurrent: 8) {
            if Task.isCancelled { return nil }
            await tried(hit.source.id)
            let same = hit.items.filter { VODMatch.sameTitle($0.name, title) }
            for cand in same.prefix(3) {
                guard let full = await detail(hit.source, cand) else { continue }
                let ls = full.sortedLines
                for (li, ln) in ls.enumerated() {
                    let names = ln.episodes.map(\.name)
                    if let ei = VODMatch.matchEpisode(name: episodeName, index: episodeIndex, sourceCount: episodeCount, in: names) {
                        return Found(item: full, lines: ls, line: li, episode: ei)
                    }
                }
            }
        }
        return nil
    }

    private static func detail(_ s: VODSource, _ it: VODItem) async -> VODItem? {
        if it.hasDetail && !it.lines.isEmpty { return it }
        if let c = await VODService.cachedDetail(s, id: it.vodID), !c.item.lines.isEmpty { return c.item }
        return (try? await VODService.detail(s, id: it.vodID)) ?? nil
    }

    /// 搜索词：去掉括号里的标注（国语 / 1080P），保留季号（第二季）让源站自己匹配
    static func searchKeyword(_ title: String) -> String {
        var s = title
        for (o, c) in [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")] {
            while let a = s.range(of: o), let b = s.range(of: c, range: a.upperBound..<s.endIndex) { s.removeSubrange(a.lowerBound..<b.upperBound) }
        }
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? title : t
    }
}

/// 点播画面
struct VODVideoSurface: UIViewRepresentable {
    let player: VODPlayer
    var mode: FitMode
    /// 画框比例：强制比例或画面本身的比例（以前固定 16:9，2:1 的画面被放进 16:9 画框再缩一圈，四边都有黑边）
    var aspect: CGFloat = 16.0 / 9.0
    func makeUIView(context: Context) -> VideoHost {
        let host = VideoHost()
        host.backgroundColor = .black
        host.clipsToBounds = true
        host.isUserInteractionEnabled = false
        attach(host)
        host.mode = mode
        host.aspect = aspect
        return host
    }
    func updateUIView(_ uiView: VideoHost, context: Context) {
        if uiView.video?.superview !== uiView { attach(uiView) }
        uiView.mode = mode
        if abs(uiView.aspect - aspect) > 0.001 { uiView.aspect = aspect; uiView.setNeedsLayout() }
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
    /// 2.5.0 从画中画还原时由 UIKit 弹出的播放页：关闭时调用它（不是 SwiftUI 的 dismiss）
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var vSize

    @State private var controls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrub: Double = 0
    @State private var scrubbing = false
    @State private var showEpisodes = false
    @State private var started = false
    @State private var showLog = false
    // 1.9.6 手势（和主流播放器一样）：左半边上下滑调亮度，右半边上下滑调音量，左右滑拖进度
    @State private var dragKind: DragKind?
    @State private var dragStartValue: CGFloat = 0
    @State private var dragSeekFrom: Double = 0
    @State private var hud: (icon: String, value: CGFloat, text: String?)?
    /// 2.3.1：亮度 / 音量 / 进度提示松手（或手势被系统打断）后自动消失，不会一直停在画面上
    @State private var hudHide: Task<Void, Never>?
    /// 手势被系统打断（来电、控制中心、边缘手势抢走）时 onEnded 不会被调用，靠它复位
    @GestureState private var dragging = false
    /// 进播放页前的屏幕亮度：退出播放页 / 回到后台时恢复，回到前台再用播放页里调过的亮度
    @State private var origBrightness: CGFloat?
    @State private var userBrightness: CGFloat?

    enum DragKind { case brightness, volume, seek }

    // 2.5.0 长按倍速（按住画面临时 2× / 3×，松手恢复）
    @AppStorage("vodHoldRate") private var holdRateSetting: Double = 2
    // 2.6.0：手势自定义 + 截图 / GIF
    @AppStorage("gVodL") private var gVodL = VODVertical.brightness.rawValue
    @AppStorage("gVodR") private var gVodR = VODVertical.volume.rawValue
    @AppStorage("gVodH") private var gVodH = VODHSwipe.seek.rawValue
    @AppStorage("gVodDouble") private var gVodDouble = VODDoubleTap.pause.rawValue
    @AppStorage("gVodSeekStep") private var gVodSeekStep = 10
    @State private var touchX: CGFloat = 0
    @StateObject private var capture = CaptureSession()
    @GestureState private var touching = false
    @State private var holding = false
    @State private var holdEndedAt = Date.distantPast
    // 2.5.0 面板：跳过片头片尾 / 投屏
    enum Panel { case skip, cast }
    @State private var panel: Panel?
    // 2.5.0 iPad：不强制转屏（分屏 / 侧拉也能用），“全屏”只是把播放区铺满窗口
    @State private var padFull = false
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    // 2.6.2 画面锁（防误触）
    @State private var locked = false
    @AppStorage("playerLockBtn") private var lockBtn = true
    // 2.6.6：锁定时解锁按钮的显隐（覆盖层点按重显、3 秒后淡出），由 PlayerLockOverlay 和
    // lockButtonOverlay 共用；锁 / 解锁是同一个按钮，只换图标和动作
    @State private var lockIconShown = true
    // 2.6.6：锁按钮 leading 用的安全区左 inset，页面出现和转屏时各抓一次（不每次渲染都读，
    // 否则锁上 / 解开两次渲染读到的值可能不一样，按钮会移位）
    @State private var lockInsetLeft: CGFloat = 0

    private var land: Bool { vSize == .compact || padFull }

    var body: some View {
        GeometryReader { geo in
            // 2.3.2 竖屏和腾讯视频 / 爱奇艺一样：播放画面在最上方（16:9），下面是详情、线路和选集，边看边选；
            // 横屏照旧全屏。播放区在两种方向下都是同一个视图（只改大小），转屏不会重建播放画面
            // iPad 分屏 / 侧拉时窗口可能很窄很高或很宽很矮：竖排时播放框最多占 62% 高度
            let boxH = land ? geo.size.height : min((geo.size.width * 9 / 16).rounded(), (geo.size.height * 0.62).rounded())
            ZStack(alignment: .top) {
                if land { Color.black.ignoresSafeArea() } else {
                    AppBackground().ignoresSafeArea()
                    Color.black.frame(height: geo.safeAreaInsets.top).ignoresSafeArea(edges: .top)
                }
                VStack(spacing: 0) {
                    playerArea(CGSize(width: geo.size.width, height: boxH))
                        .frame(width: geo.size.width, height: boxH)
                        // 竖屏裁在 16:9 框里；横屏画面要铺进安全区（灵动岛 / 横条那几条），不能裁
                        .clipShape(Rectangle().inset(by: land ? -600 : 0))
                    if !land {
                        VODPlayingInfo(session: session)
                    }
                }
                // 2.6.3 画面锁：锁定时下面整页都不接触摸（覆盖层之外的第二道保险）
                .allowsHitTesting(!locked)
                if land && showEpisodes { episodePanel(geo).allowsHitTesting(!locked) }
                if let pn = panel { sidePanel(pn, geo).allowsHitTesting(!locked) }
                // 2.6.2 画面锁：只盖住视频框（2.6.6：以前没框尺寸盖住整个播放页，
                // 竖屏解锁按钮会浮在视频下面的详情文字上；横屏视频就是整屏，框住等于整屏）
                if locked {
                    PlayerLockOverlay(showIcon: $lockIconShown)
                        .frame(width: geo.size.width, height: boxH)
                        .transition(.opacity)
                }
                // 2.6.4 画面锁按钮：最外层最上层（见 lockButtonOverlay 的注释：以前在 playerArea 里点不上）
                // 2.6.6：锁上后这个按钮不消失，换成解锁图标 + 解锁动作（同一个按钮，框和边距不变，
                // 锁定时按 lockIconShown 淡出，点屏幕由覆盖层重新显示）
                if NPTV264Logic.lockButtonVisible(controls: controls, lockBtn: lockBtn, locked: locked,
                                                  panelOpen: panel != nil, showEpisodes: showEpisodes)
                    || locked {
                    lockButtonOverlay(land: land, boxH: boxH)
                        .transition(.opacity)
                }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(locked)
        .playerInput { handleKey($0) }
        .onChange(of: locked) { l in
            if l {
                Quiet.haptic()   // 2.6.3 上锁轻震一下
                hideTask?.cancel()
                endHold()
                withAnimation(.easeOut(duration: 0.2)) { controls = false; showEpisodes = false; panel = nil }
                Orientation.freeze()   // 锁定时不转屏
            } else {
                Orientation.thaw()
                bump()
            }
        }
        .statusBarHidden(land)
        .sheet(item: $capture.result) { r in CaptureResultSheet(result: r) }
        .onChange(of: capture.message) { m in
            guard let m else { return }
            capture.message = nil
            session.flash(m)
        }
        .modifier(LandscapeSystemGestures(on: land))
        .onAppear {
            lockInsetLeft = PlayerBody.inset.left   // 2.6.6：锁按钮 leading 用的 inset，出现时抓一次
            player.screenVisible = true
            guard !started else { return }
            started = true
            // 2.5.0 从画中画还原：会话还在播，重新挂上即可（不重新起播）
            if session.hasStarted { session.reattach() } else { session.start() }
            bump()
        }
        // 2.5.0 点了画中画（App 在前台）：和直播一样收起播放页，小窗继续播
        .onChange(of: player.pipActive) { on in
            if on, UIApplication.shared.applicationState == .active { close() }
        }
        .onChange(of: store.aspect) { _ in player.applyAspect() }
        .onChange(of: dragging) { d in if !d { endDrag() } }
        .onChange(of: land) { l in
            lockInsetLeft = PlayerBody.inset.left   // 2.6.6：转屏后 inset 可能变，重新抓一次
            if !l { showEpisodes = false }
        }
        .onDisappear {
            hideTask?.cancel()
            hudHide?.cancel()
            endHold()
            Orientation.thaw()
            restoreBrightness()
            // 2.5.0（bug 11）画中画中关掉播放页：小窗继续播，会话留着；否则照旧停止
            if player.pipActive || player.pip.isActive { session.detach() } else { session.close() }
            Orientation.unlock()
        }
        // 回到后台 / 下拉控制中心：系统亮度还给用户；回来再用播放页里调过的亮度（主流播放器都这样）
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if let o = origBrightness, userBrightness != nil { UIScreen.main.brightness = o }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if let b = userBrightness { UIScreen.main.brightness = b }
        }
    }

    /// 播放区：画面 + 手势 + 控制层（横屏是整块屏幕，竖屏是顶部 16:9 的框）
    private func playerArea(_ size: CGSize) -> some View {
            ZStack {
                Color.black
                // 1.9.2：横屏视频画框用整块屏幕（不避让灵动岛 / 底部横条）；竖屏在顶部框里完整显示
                GeometryReader { full in
                    let fw = full.size.width, fh = full.size.height
                    VODVideoSurface(player: player, mode: surfaceMode, aspect: surfaceAspect)
                        .frame(width: fw, height: land ? fh : min(fw / max(surfaceAspect, 1.0), fh))
                        .frame(width: fw, height: fh)
                }
                .ignoresSafeArea(.container, edges: land ? .all : [])
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .modifier(TapGestures(doubleOn: (VODDoubleTap(rawValue: gVodDouble) ?? .pause) != .off,
                                          single: { if !tapSuppressed { toggleControls() } },
                                          double: { if !tapSuppressed { vodDoubleTap(size) } }))
                    .gesture(swipe(size))
                    // 2.5.0 长按倍速：按住 0.45 秒（手指不动）开始，松手恢复；和单击 / 双击 / 滑动互不冲突
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.45, maximumDistance: 10).onEnded { _ in beginHold() })
                    .simultaneousGesture(DragGesture(minimumDistance: 0).updating($touching) { _, st, _ in st = true }
                        .onChanged { v in if touchX != v.startLocation.x { touchX = v.startLocation.x } })
                    .onChange(of: touching) { t in if !t { endHold() } }
                    // 左 / 右按物理位置算，阿拉伯语界面也不翻转
                    .environment(\.layoutDirection, .leftToRight)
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
                            .background(Capsule().fill(Color.black.opacity(0.35)))
                            .glassBG(.capsule)
                            .padding(.top, land ? 16 : 52)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                if controls { overlay.transition(.opacity) }
                if let h = hud { hudView(h.icon, h.value, h.text) }
                if let r = player.holdRate { holdHUD(r) }
                VStack { CaptureRecordingBadge(session: capture).padding(.top, land ? 54 : 46); Spacer() }
            }
    }

    /// 2.6.4 画面锁按钮（放在播放页最外层 ZStack 的最上层，和 PlayerLockOverlay 同级）：
    /// 2.6.3 真机锁不上：按钮以前放在 playerArea 的 ZStack 里，底下那层 Color.black.opacity(0.001)
    /// 挂着 minimumDistance: 0 的 DragGesture，点按一落下它就先认出来并取消了 Button 的触摸，
    /// 锁永远点不上（用户录屏：点了锁，控制层只是淡出又出来，锁还是开着）。
    /// 现在按钮不在手势层的子树里，手势认领不到它的点按；位置按播放区坐标算，
    /// 竖屏贴着 16:9 框左中，横屏贴着整屏左中，不超出播放框。
    /// 只在控制层出现时显示，3.5 秒后随控制层一起消失（和以前一致）。
    /// 2.6.6：锁 / 解锁共用这一个按钮（PlayerLockButton）：锁定时只换图标（lock.fill +“点按解锁”）
    /// 和动作（解锁），框 62×62 和 leading 边距两种状态同一份，按钮不移位；锁定时按
    /// lockIconShown 淡出（覆盖层点按重显），不显示时不吃触摸，点按落到覆盖层上。
    private func lockButtonOverlay(land: Bool, boxH: CGFloat) -> some View {
        VStack {
            Spacer()
            PlayerLockButton(locked: locked, leading: land ? max(lockInsetLeft, 24) + 8 : 16) {
                if locked { unlockScreen() } else { locked = true }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: boxH)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .opacity(locked && !lockIconShown ? 0 : 1)
        .allowsHitTesting(!locked || lockIconShown)
        .animation(.easeInOut(duration: 0.4), value: lockIconShown)
    }

    /// 2.6.6：单锁按钮的解锁动作（和 2.6.5 删掉的覆盖层内解锁按钮同一份逻辑：只放行解锁，轻震，淡出解开）
    private func unlockScreen() {
        guard NPTV263Logic.allowed(.unlockButton, locked: locked) else { return }
        Quiet.haptic()
        withAnimation(.easeOut(duration: 0.25)) { locked = false }
    }

    // MARK: 画面比例（和直播 PlayerScreen 完全同一套规则）

    /// 全局比例选了铺满 / 拉伸时竖屏横屏都用它；原始比例时横屏用“横屏（原始比例时）”设置，竖屏完整显示；强制比例按比例完整显示
    private var surfaceMode: FitMode {
        switch store.aspect {
        case .fill: return .fill
        case .stretch: return .stretch
        case .auto: return land ? store.fitMode : .fit
        default: return .fit
        }
    }
    /// 画框比例：强制比例优先，其次画面本身的比例，还不知道时 16:9
    private var surfaceAspect: CGFloat {
        if let r = store.aspect.ratio { return r }
        let s = player.videoSize
        if s.width > 0, s.height > 0 { return s.width / s.height }
        return 16.0 / 9.0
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
            // 1.9.6 横屏左上角：和直播、主流播放器一样先退出全屏回到竖屏（播放不停）；竖屏时才是关闭播放页。
            // 以前横屏点它会同时“转回竖屏 + 关闭全屏页”，关闭动画和转屏动画叠在一起，页面跳一下、详情页还可能被转成横屏
            circleButton("chevron.left") {
                if isPad && padFull { withAnimation(.easeOut(duration: 0.22)) { padFull = false }; bump() }
                else if land && !isPad { Orientation.set(landscape: false); bump() }
                else { close() }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(session.item.name).font(.headline).foregroundColor(.white).lineLimit(1)
                    // 2.5.0 播的是离线下载的文件
                    if session.offline {
                        Text(L("离线")).font(.caption2.weight(.bold)).foregroundColor(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.green.opacity(0.75)))
                    }
                }
                let sub = [session.subtitle, session.lineName].filter { !$0.isEmpty }.joined(separator: " · ")
                if !sub.isEmpty { Text(sub).font(.caption).foregroundColor(.white.opacity(0.75)).lineLimit(1) }
            }
            Spacer()
            // 画中画（和直播一样）：系统内核 / VLC 直接进小窗；MPV / KSPlayer / AetherEngine 没有画中画，会换成 VLC 从当前位置继续
            if player.pipSupported {
                Button {
                    if let m = player.togglePiP() { session.flash(m) }
                    bump()
                } label: {
                    Image(systemName: player.pipActive ? "pip.exit" : "pip.enter")
                        .font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
            }
            // 2.6.0 截图 / GIF 片段
            StableMenu(key: "capture|\(capture.recording)",
                       items: [(L("截图"), false, { vodSnapshot(); bump() }),
                               (L("录 GIF（3 秒）"), false, { vodGIF(3); bump() }),
                               (L("录 GIF（5 秒）"), false, { vodGIF(5); bump() }),
                               (L("录 GIF（8 秒）"), false, { vodGIF(8); bump() })],
                       onOpen: { menuOpened() }) {
                Image(systemName: "camera.viewfinder").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
            }
            // 2.5.0 投屏（AirPlay / DLNA）
            Button { openPanel(.cast) } label: {
                Image(systemName: "tv").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
            }
            engineMenu
            // 画面比例：和直播同一个全局设置（设置 › 画面比例与分辨率），切一次直播、影视都生效
            Button {
                let all = AspectMode.allCases
                store.aspect = all[((all.firstIndex(of: store.aspect) ?? 0) + 1) % all.count]
                session.flash(L("画面：") + store.aspect.title)
                bump()
            } label: {
                Text(store.aspect.title).font(.caption.weight(.semibold)).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
            }
        }
        .padding(.horizontal, land ? 14 : 10).padding(.top, land ? 8 : 6)
    }

    private var engineMenu: some View {
        StableMenu(key: "\(player.core)|\(player.engines.map { "\($0)" }.joined(separator: ","))",
                   items: player.engines.map { c -> (String, Bool, () -> Void) in (Self.coreName(c), c == player.core, { player.use(c); bump() }) },
                   onOpen: { menuOpened() }) {
            Text(Self.coreName(player.core)).font(.caption.weight(.semibold)).foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.18)))
        }
        .equatable()
        .disabled(player.engines.count < 2)
    }

    static func coreName(_ c: PlayerController.Core) -> String {
        switch c {
        case .vlc: return "VLC"
        case .system: return L("系统")
        case .mpv: return "MPV"
        case .aether: return "AetherEngine"
        case .ks: return "KSPlayer"
        }
    }

    private var centerButtons: some View {
        HStack(spacing: land ? 56 : 30) {
            Button { session.previous(); bump() } label: { icon("backward.end.fill", 22) }
                .disabled(!session.hasPrevious).opacity(session.hasPrevious ? 1 : 0.35)
            Button { player.skip(-10); bump() } label: { icon("gobackward.10", 26) }
            Button { player.togglePause(); bump() } label: {
                icon(player.isPlaying ? "pause.fill" : "play.fill", land ? 34 : 26)
                    .frame(width: land ? 66 : 50, height: land ? 66 : 50)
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
                .tint(PlayerTheme.current.color)
                .disabled(locked || player.duration <= 0)   // 2.6.3 锁定时进度条拖不动
                Text(player.duration > 0 ? VODPlayer.timeText(player.duration) : "--:--")
                    .font(.caption.monospacedDigit()).foregroundColor(.white.opacity(0.8))
            }
            HStack(spacing: 10) {
                StableMenu(key: "\(player.rate)|\(holdRateSetting)",
                           items: VODPlayer.rates.map { r -> (String, Bool, () -> Void) in (Self.rateText(r), abs(r - player.rate) < 0.01, { player.setRate(r); session.rememberRate(r); bump() }) }
                            // 2.5.0 长按画面时的临时倍速
                            + [2.0, 3.0].map { r -> (String, Bool, () -> Void) in (LF("长按倍速 %@", Self.rateText(r)), abs(r - holdRateSetting) < 0.01, { holdRateSetting = r; bump() }) },
                           onOpen: { menuOpened() }) {
                    pill(abs(player.rate - 1) < 0.01 ? L("倍速") : Self.rateText(player.rate), "speedometer")
                }
                .equatable()
                // 竖屏选集就在画面下方，不用再弹面板；横屏保留
                if land && session.episodes.count > 1 {
                    Button { withAnimation(.easeOut(duration: 0.22)) { showEpisodes = true; controls = false } } label: {
                        pill(L("选集"), "list.number")
                    }
                }
                Button { vod.autoNext.toggle(); bump() } label: {
                    pill(L("自动下一集"), vod.autoNext ? "checkmark.circle.fill" : "circle")
                }
                Spacer(minLength: 0)
                // 2.5.0 睡眠定时 / 跳过片头片尾
                VODSleepButton().equatable()
                Button { openPanel(.skip) } label: { icon(session.skip.isEmpty ? "forward.end.alt" : "forward.end.alt.fill", 17) }
                Button {
                    if isPad { withAnimation(.easeOut(duration: 0.22)) { padFull.toggle() } }   // iPad 不转屏，只铺满窗口
                    else { Orientation.set(landscape: !land) }
                    bump()
                } label: { icon(land ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", 18) }
            }
        }
        .padding(.horizontal, land ? 16 : 12).padding(.bottom, land ? 10 : 6)
    }

    static func rateText(_ r: Double) -> String {
        r == r.rounded() ? String(format: "%.0f×", r) : (r * 100).truncatingRemainder(dividingBy: 10) == 0 ? String(format: "%.1f×", r) : String(format: "%.2f×", r)
    }

    private func errorView(_ e: String) -> some View {
        VStack(spacing: land ? 12 : 6) {
            // 竖屏顶部框只有 16:9 那么高：去掉大图标、文字最多三行，按钮排两行
            if land { Image(systemName: "exclamationmark.triangle.fill").font(.title).foregroundColor(.orange) }
            Text(e).font(land ? .subheadline : .caption).foregroundColor(.white).multilineTextAlignment(.center)
                .lineLimit(land ? nil : 3).padding(.horizontal, land ? 30 : 8)
            if player.sleptStop {
                // 2.5.0 睡眠定时停下的：只给“继续播放”
                Button { player.retry() } label: { pill(L("继续播放"), "play.fill") }
            } else {
            if session.offlineVLCOffer != nil {
                Button { session.playOfflineWithVLC() } label: { pill(L("用 VLC 播放此文件"), "play.rectangle") }
            }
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
            // 换源（和 TVBox / 影视仓一样，出错时总能换源搜索同名）
            HStack(spacing: 10) {
                Button {
                    session.requestSearch()
                    close()
                } label: { pill(L("换源搜索同名"), "magnifyingglass") }
                Button { showLog = true } label: { pill(L("查看日志"), "doc.text.magnifyingglass") }
            }
            }
        }
        .padding(land ? 20 : 10)
        .sheet(isPresented: $showLog) { VODLogSheet() }
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.black.opacity(0.35)))
        .glassBG(.roundedRect(cornerRadius: 22))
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
                        StableMenu(key: "\(session.line)|\(session.lines.map(\.name).joined(separator: ","))",
                                   items: session.lines.indices.map { i -> (String, Bool, () -> Void) in (session.lines[i].name, i == session.line, {
                                       let eps = session.lines[i].episodes
                                       let e = eps.firstIndex { $0.name == session.current?.name } ?? min(session.episode, max(eps.count - 1, 0))
                                       session.play(episode: e, line: i, resume: true)
                                   }) },
                                   onOpen: {}) {
                            HStack(spacing: 3) {
                                Text(session.lineName).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption2)
                            }
                            .font(.caption.weight(.semibold)).foregroundColor(.white.opacity(0.85))
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.15)))
                        }
                        .equatable()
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
                                            .fill(on ? PlayerTheme.current.color : Color.white.opacity(0.12)))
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
            .glassPanel()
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
                .frame(width: 36, height: 36).glassControl(.circle, opacity: 0.4)
        }
    }

    private func pill(_ t: String, _ icon: String) -> some View {
        Label(t, systemImage: icon).font(.caption.weight(.semibold)).foregroundColor(.white)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .glassControl(.capsule, opacity: 0.4)
    }

    /// 2.6.2 键盘 / 手柄：←→ 快退快进（步长同双击设置，默认 10 秒），空格 / A 暂停，回车显示控制栏，
    /// PageUp / PageDown / 肩键 上一集 / 下一集，↑↓ 不用，Esc / B 关闭播放页。画面锁定时全部忽略
    private func handleKey(_ e: PlayerInputEvent) {
        guard !locked else { return }
        switch e {
        case .left, .right:
            guard player.duration > 0 else { return }
            let step = Double(max(gVodSeekStep, 1))
            player.skip(e == .left ? -step : step)
            session.flash((e == .left ? "-" : "+") + LF("%@ 秒", "\(Int(step))"))
            bump()
        case .playPause:
            player.togglePause()
            bump()
        case .select: toggleControls()
        case .previousItem: session.previous(); bump()
        case .nextItem: session.next(); bump()
        case .back:
            if panel != nil { closePanel() }
            else if showEpisodes { withAnimation { showEpisodes = false } }
            else { close() }
        case .up, .down, .digit: break
        }
    }

    private func toggleControls() {
        guard !locked else { return }   // 2.6.3 锁定时控制层不出来
        withAnimation(.easeOut(duration: 0.2)) { controls.toggle() }
        if controls { bump() }
    }

    /// 菜单（内核 / 倍速）打开时：控制层先不自动隐藏（以前 3.5 秒一到控制层连同打开的菜单一起消失），15 秒没选再收起
    private func menuOpened() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, player.isPlaying, !scrubbing, player.errorText == nil else { return }
            withAnimation(.easeOut(duration: 0.3)) { controls = false }
        }
    }

    /// 显示控制层，3.5 秒没操作自动隐藏（暂停 / 出错 / 拖动时不隐藏）
    private func bump() {
        if locked { return }   // 2.6.2 锁定时控制层不出来
        if !controls { withAnimation(.easeOut(duration: 0.2)) { controls = true } }
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, player.isPlaying, !scrubbing, player.errorText == nil else { return }
            withAnimation(.easeOut(duration: 0.3)) { controls = false }
        }
    }

    /// 关闭播放页。横屏时（出错页“换源搜索同名”之类）先转回竖屏，等转完再关，两段动画不叠在一起
    private func close() {
        let finish = { if let c = onClose { c() } else { dismiss() } }
        if land && !isPad {
            Orientation.set(landscape: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { finish() }
        } else {
            finish()
        }
    }

    // MARK: 2.5.0 面板（跳过片头片尾 / 投屏）

    private func openPanel(_ p: Panel) {
        withAnimation(.easeOut(duration: 0.22)) {
            showEpisodes = false
            panel = p
            controls = false
        }
    }

    private func closePanel() {
        withAnimation(.easeOut(duration: 0.22)) { panel = nil }
    }

    private func sidePanel(_ p: Panel, _ geo: GeometryProxy) -> some View {
        let w = land ? min(geo.size.width * 0.46, 420) : geo.size.width
        return ZStack(alignment: land ? .trailing : .bottom) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { closePanel() }
            Group {
                switch p {
                case .skip: VODSkipPanel(session: session, player: player, onClose: closePanel)
                case .cast: VODCastPanel(session: session, player: player, onClose: closePanel)
                }
            }
            .frame(width: w)
            .frame(maxHeight: land ? .infinity : geo.size.height * 0.62)
            .glassPanel()
            .transition(.move(edge: land ? .trailing : .bottom))
        }
    }

    // MARK: 2.5.0 长按倍速

    /// 长按刚松手的一小会儿不响应单击 / 双击（不然松手会顺带弹出 / 收起控制层）
    private var tapSuppressed: Bool { holding || Date().timeIntervalSince(holdEndedAt) < 0.35 }

    // MARK: 2.6.0 双击 / 截图

    private func vodDoubleTap(_ size: CGSize) {
        guard !locked else { return }   // 2.6.3 锁定时双击无效
        switch VODDoubleTap(rawValue: gVodDouble) ?? .pause {
        case .off: return
        case .pause: player.togglePause()
        case .seek:
            guard player.duration > 0 else { player.togglePause(); bump(); return }
            let step = Double(max(gVodSeekStep, 1))
            let back = touchX < size.width / 2
            player.skip(back ? -step : step)
            session.flash((back ? "-" : "+") + LF("%@ 秒", "\(Int(step))"))
        }
        bump()
    }

    private func vodSnapshot() {
        capture.snapshot(grab: { w, done in player.grabFrame(maxWidth: w, done) }, unsupported: player.captureUnsupported)
    }

    private func vodGIF(_ secs: Double) {
        capture.recordGIF(seconds: secs, grab: { w, done in player.grabFrame(maxWidth: w, done) }, unsupported: player.captureUnsupported)
    }

    private func beginHold() {
        guard !locked, holdRateSetting > 0 else { return }   // 2.6.3 锁定时长按倍速无效
        guard !holding, dragKind == nil, !scrubbing, panel == nil else { return }
        guard player.beginHoldRate(holdRateSetting) != nil else { return }
        holding = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if controls { withAnimation(.easeOut(duration: 0.2)) { controls = false } }
    }

    private func endHold() {
        guard holding else { return }
        holding = false
        holdEndedAt = Date()
        player.endHoldRate()
    }

    private func holdHUD(_ r: Double) -> some View {
        VStack {
            HStack(spacing: 6) {
                Image(systemName: "forward.fill").font(.footnote)
                Text(LF("%@ 快进中", Self.rateText(r))).font(.footnote.weight(.semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Capsule().fill(Color.black.opacity(0.35)))
            .glassBG(.capsule)
            .padding(.top, land ? 18 : 10)
            Spacer()
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    // MARK: 手势：左半边亮度、右半边音量（上下滑），左右滑拖进度

    private func swipe(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($dragging) { _, st, _ in st = true }
            .onChanged { v in
                if locked { return }   // 2.6.3 锁定时滑动无效
                if holding { return }   // 长按倍速中：滑动不调亮度 / 音量 / 进度
                if dragKind == nil {
                    // 离屏幕左右边缘 20pt 以内起手不算（留给系统边缘手势）
                    let x = v.startLocation.x
                    guard x > 20, x < size.width - 20 else { return }
                    let dx = abs(v.translation.width), dy = abs(v.translation.height)
                    if dy > dx {
                        // 2.6.0：左右半边上下滑的功能可在设置里换（亮度 / 音量 / 关闭）
                        let act = VODVertical(rawValue: x < size.width / 2 ? gVodL : gVodR) ?? .off
                        if act == .brightness {
                            dragKind = .brightness
                            if origBrightness == nil { origBrightness = UIScreen.main.brightness }
                            dragStartValue = UIScreen.main.brightness
                        } else if act == .volume {
                            dragKind = .volume
                            SystemVolume.attach()
                            dragStartValue = CGFloat(SystemVolume.value)
                        } else { return }
                    } else {
                        guard (VODHSwipe(rawValue: gVodH) ?? .seek) == .seek else { return }
                        guard player.duration > 0, player.errorText == nil else { return }
                        dragKind = .seek
                        dragSeekFrom = player.position
                        scrub = player.position
                        scrubbing = true
                        player.scrubbing = true
                        hideTask?.cancel()
                    }
                }
                switch dragKind {
                case .brightness:
                    let b = min(max(dragStartValue - v.translation.height / max(size.height * 0.7, 1), 0), 1)
                    UIScreen.main.brightness = b
                    userBrightness = b
                    showHUD(("sun.max.fill", b, nil))
                case .volume:
                    let vol = min(max(dragStartValue - v.translation.height / max(size.height * 0.7, 1), 0), 1)
                    SystemVolume.set(Float(vol))
                    showHUD((vol <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill", vol, nil))
                case .seek:
                    // 整屏宽度 = 3 分钟（短片按片长），只改预览，松手才跳一次
                    let span = min(180, player.duration)
                    let t = min(max(dragSeekFrom + Double(v.translation.width / max(size.width, 1)) * span, 0), player.duration)
                    scrub = t
                    let d = Int((t - dragSeekFrom).rounded())
                    var text: String = VODPlayer.timeText(t) + " / " + VODPlayer.timeText(player.duration)
                    if d != 0 {
                        let sign: String = d > 0 ? "+" : ""
                        text += "  " + sign + String(d) + L("秒")
                    }
                    let icon: String = d < 0 ? "gobackward" : "goforward"
                    let frac: CGFloat = CGFloat(t / max(player.duration, 1))
                    showHUD((icon, frac, text))
                case nil: break
                }
            }
            .onEnded { _ in endDrag() }
    }

    /// 松手或手势被打断：进度拖动照样跳过去，提示条马上淡出（可以重复调用）
    private func endDrag() {
        let k = dragKind
        dragKind = nil
        if k == .seek {
            player.seek(to: scrub)
            scrubbing = false
            player.scrubbing = false
            bump()
        }
        hideHUD(after: 0)
    }

    private func showHUD(_ h: (icon: String, value: CGFloat, text: String?)) {
        hud = h
        // 兜底：1.5 秒没有新变化就自动消失（不管手势有没有正常结束）
        hideHUD(after: 1.5)
    }

    private func hideHUD(after secs: Double) {
        hudHide?.cancel()
        if secs <= 0 {
            if hud != nil { withAnimation(.easeOut(duration: 0.3)) { hud = nil } }
            return
        }
        hudHide = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if dragKind != nil {
                // 手指还按在屏幕上：继续显示，过一会再看；手势其实已经没了（被系统吞掉）就直接收尾
                if dragging { hideHUD(after: 1.5) } else { endDrag() }
                return
            }
            withAnimation(.easeOut(duration: 0.3)) { hud = nil }
        }
    }

    private func hudView(_ icon: String, _ value: CGFloat, _ text: String?) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title3)
                ProgressView(value: Double(min(max(value, 0), 1))).tint(.white).frame(width: 120)
                if text == nil { Text("\(Int((value * 100).rounded()))").font(.footnote.monospacedDigit()).frame(width: 32) }
            }
            if let t = text { Text(t).font(.footnote.monospacedDigit().weight(.semibold)) }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Capsule().fill(Color.black.opacity(0.35)))
        .glassBG(.capsule)
        .allowsHitTesting(false)
    }

    private func restoreBrightness() {
        if let o = origBrightness, userBrightness != nil { UIScreen.main.brightness = o }
        origBrightness = nil
        userBrightness = nil
    }
}


/// 不闪的菜单（1.9.5 改成 UIKit）：SwiftUI 的 Menu 在播放页每 0.5 秒刷新进度时会被重建，打开着的菜单一闪一闪
///（1.9.4 用 .equatable() 挡也挡不干净）。现在菜单交给 UIKit：一个透明的 UIButton（showsMenuAsPrimaryAction，iOS 14+）
/// 盖在 SwiftUI 画的按钮外观上，button.menu 只在 key（选中项 + 选项列表）变了才重新赋值，
/// SwiftUI 怎么刷新都碰不到已经弹出来的菜单。
struct StableMenu<MenuLabel: View>: View, Equatable {
    let key: String
    let items: [(String, Bool, () -> Void)]
    let onOpen: () -> Void
    let label: MenuLabel

    init(key: String, items: [(String, Bool, () -> Void)], onOpen: @escaping () -> Void, @ViewBuilder label: () -> MenuLabel) {
        self.key = key
        self.items = items
        self.onOpen = onOpen
        self.label = label()
    }

    static func == (a: StableMenu, b: StableMenu) -> Bool { a.key == b.key }

    var body: some View {
        label
            .overlay(UIKitMenuButton(key: key, items: items, onOpen: onOpen))
    }
}

/// 透明的 UIKit 菜单按钮：点一下弹出 UIMenu
struct UIKitMenuButton: UIViewRepresentable {
    let key: String
    let items: [(String, Bool, () -> Void)]
    let onOpen: () -> Void

    final class Coordinator {
        var items: [(String, Bool, () -> Void)] = []
        var onOpen: () -> Void = {}
        var key: String?
    }

    /// 菜单弹出时通知外面（控制层暂停自动隐藏）
    final class MenuButton: UIButton {
        var onOpen: (() -> Void)?
        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: UIContextMenuInteractionAnimating?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            onOpen?()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MenuButton {
        let b = MenuButton(type: .custom)
        b.backgroundColor = .clear
        b.showsMenuAsPrimaryAction = true
        let c = context.coordinator
        b.onOpen = { [weak c] in c?.onOpen() }
        return b
    }

    func updateUIView(_ b: MenuButton, context: Context) {
        let c = context.coordinator
        // 动作用最新的闭包（按序号取），菜单本身只在 key 变了才换
        c.items = items
        c.onOpen = onOpen
        let enabled = context.environment.isEnabled
        if b.isEnabled != enabled { b.isEnabled = enabled }
        guard c.key != key else { return }
        c.key = key
        let actions: [UIMenuElement] = items.indices.map { i in
            UIAction(title: items[i].0, state: items[i].1 ? .on : .off) { [weak c] _ in
                guard let c = c, c.items.indices.contains(i) else { return }
                c.items[i].2()
            }
        }
        b.menu = UIMenu(title: "", children: actions)
    }
}


// MARK: - 2.3.2 竖屏播放页下方的详情（和腾讯视频 / 爱奇艺一样：上面看，下面选线路、选集、看简介）

struct VODPlayingInfo: View {
    @EnvironmentObject var vod: VODStore
    @ObservedObject var session: VODPlayback
    @State private var expanded = false
    @State private var reversed = false

    private var item: VODItem { session.item }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    VODDoubanCard(item: item)
                    if !item.content.isEmpty { description }
                    if !session.lines.isEmpty { lineTabs }
                    episodeGrid
                }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 30)
            }
            .onAppear { proxy.scrollTo(session.episode, anchor: .center) }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.name).font(.title3.weight(.bold)).lineLimit(2)
                let meta = [item.year, item.area, item.typeName, item.lang].filter { !$0.isEmpty }.joined(separator: " · ")
                if !meta.isEmpty { Text(meta).font(.caption).foregroundColor(.secondary) }
                if !item.remarks.isEmpty {
                    Text(item.remarks).font(.caption.weight(.semibold)).foregroundColor(.red)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.12)))
                }
                if !item.actor.isEmpty { info(L("主演"), item.actor) }
                if let n = vod.source(item.sourceID)?.name, !n.isEmpty { info(L("来源"), n) }
            }
            Spacer(minLength: 0)
            Button { vod.toggleFav(item) } label: {
                let fav = vod.isFav(item.sourceID, item.vodID)
                Image(systemName: fav ? "star.fill" : "star").font(.system(size: 18, weight: .semibold))
                    .foregroundColor(fav ? .yellow : .white)
                    .frame(width: 38, height: 38).glassControl(.circle, opacity: 0.3)
            }
        }
    }

    private func info(_ k: String, _ v: String) -> some View {
        (Text(k + "：").foregroundColor(.secondary) + Text(v).foregroundColor(.primary.opacity(0.85)))
            .font(.caption).lineLimit(2)
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("简介")).font(.headline)
            Text(item.content).font(.subheadline).foregroundColor(.primary.opacity(0.8))
                .lineLimit(expanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
            if item.content.count > 60 {
                Button(expanded ? L("收起") : L("展开")) { withAnimation { expanded.toggle() } }
                    .font(.caption.weight(.semibold))
            }
        }
    }

    private var lineTabs: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("播放线路")).font(.headline)
                Spacer()
                Button { withAnimation { reversed.toggle() } } label: {
                    Label(reversed ? L("倒序") : L("正序"), systemImage: "arrow.up.arrow.down").font(.caption.weight(.semibold))
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(session.lines.indices, id: \.self) { i in
                        let on = i == session.line
                        Button {
                            guard i != session.line else { return }
                            // 换线路：同名的那一集接着看
                            let eps = session.lines[i].episodes
                            let e = eps.firstIndex { $0.name == session.current?.name } ?? min(session.episode, max(eps.count - 1, 0))
                            session.play(episode: e, line: i, resume: true)
                        } label: {
                            HStack(spacing: 4) {
                                Text(session.lines[i].name).lineLimit(1)
                                Text("\(session.lines[i].episodes.count)").font(.caption2.monospacedDigit()).opacity(0.7)
                            }
                            .font(.caption.weight(on ? .bold : .medium))
                            .foregroundColor(on ? .white : .primary)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Group {
                                if on { Capsule().fill(PlayerTheme.current.color) }
                                else { Color.clear.glassBG(.capsule) }
                            })
                        }
                        .buttonStyle(PressStyle())
                    }
                }
            }
        }
    }

    private var episodeGrid: some View {
        let eps = session.episodes
        let order: [Int] = reversed ? Array(eps.indices.reversed()) : Array(eps.indices)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 8) {
            ForEach(order, id: \.self) { i in
                let on = i == session.episode
                Button {
                    guard i != session.episode else { return }
                    session.play(episode: i, resume: true)
                } label: {
                    HStack(spacing: 4) {
                        if on { Image(systemName: "chart.bar.fill").font(.system(size: 9)) }
                        Text(eps[i].name).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .font(.caption.weight(on ? .bold : .medium))
                    .foregroundColor(on ? .white : .primary)
                    .frame(maxWidth: .infinity).padding(.vertical, 10).padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(on ? PlayerTheme.current.color : Color.primary.opacity(0.07)))
                }
                .buttonStyle(PressStyle())
                .id(i)
            }
        }
    }
}
