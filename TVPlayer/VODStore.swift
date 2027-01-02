import Foundation
import SwiftUI
import UIKit

/// 影视源的数据：源、解析接口、收藏、播放记录（UserDefaults），分类缓存（内存）。
/// 新装没有任何影视源，需要自己添加或导入 TVBox 配置。
@MainActor
final class VODStore: ObservableObject {
    @Published var sources: [VODSource] = [] { didSet { scheduleSave() } }
    @Published var parses: [VODParse] = [] { didSet { scheduleSave() } }
    /// 2.5.0（Bug 10）：收藏 / 播放记录不再是 @Published：播放中每 5 秒的进度只改记录本身、不发变更通知，
    /// 界面最多 60 秒刷新一次；结构变化（新增 / 删除 / 换集）立即刷新。存盘去抖 + 后台线程编码
    private var _favorites: [VODRecord] = []
    private var _history: [VODRecord] = []
    var favorites: [VODRecord] {
        get { _favorites }
        set { objectWillChange.send(); _favorites = newValue; scheduleSave() }
    }
    var history: [VODRecord] {
        get { _history }
        set { objectWillChange.send(); _history = newValue; scheduleHistorySave(delay: 0.6) }
    }
    @Published var currentSourceID: UUID? { didSet { scheduleSave() } }
    /// 播完一集自动播下一集
    @Published var autoNext = true { didSet { scheduleSave() } }
    /// 自动跳过插播广告
    @Published var skipAds = true { didSet { scheduleSave() } }
    /// 2.5.0：TVBox 配置订阅（启动时 / 每 12 小时自动同步）
    @Published var configs: [VODConfigSubscription] = [] { didSet { saveConfigs() } }
    /// 正在同步的配置订阅
    @Published var syncing = Set<UUID>()
    /// 2.5.0：追剧更新提醒
    @Published var updateAlerts = false { didSet { ud.set(updateAlerts, forKey: "vodUpdateAlerts") } }
    /// 2.6.2：片单（想看 / 在追 / 看完 + 自建）。键以 vod 开头，自动进备份
    @Published var lists = VODListsData() { didSet { if loaded, let d = lists.encoded() { ud.set(d, forKey: "vodLists") } } }
    /// 2.6.2：所有线路都失败时自动到其他源找同名同集
    @Published var autoSwitchSource = true { didSet { ud.set(autoSwitchSource, forKey: "vodAutoSwitch") } }
    /// 2.6.2：影视搜索历史
    @Published var searchHistory = SearchHistory() { didSet { if loaded { searchHistory.save("vodSearchHist") } } }
    /// 测速结果（不保存）
    @Published var status: [UUID: VODService.Ping] = [:]
    /// 实际延迟（ms）持久化，源选择按它排序；失效集合与最近使用同样持久化
    @Published var latency: [UUID: Int] = [:]
    @Published var latencyFailed = Set<UUID>()
    /// 2.6.8：可用源集合（持久化 vodLatencyOK；与 latencyFailed 分开——可用性与延迟分开存）
    @Published var latencyOK = Set<UUID>()
    /// 2.6.8：路标（源 → direct/alt/doh/relay/web），数字旁边标明走的哪条路
    @Published var latencyRoute: [UUID: String] = [:]
    /// 2.6.8：延迟已过期（>1 小时），旧值置灰 + 上次测量时间，后台静默重测
    @Published var latencyStale: [UUID: Bool] = [:]
    @Published var recentSourceIDs: [UUID] = []
    @Published var testing = Set<UUID>()
    /// 一键检测进行中
    @Published var checking = false
    /// 检测进度（阶段 + 已完成/总数），界面顶部实时显示，避免用户以为卡死
    @Published var checkPhase = ""
    @Published var checkDone = 0
    @Published var checkTotal = 0
    @Published var checkOK = 0
    private var fixObserver: NSObjectProtocol?
    private var lifeObservers: [NSObjectProtocol] = []

    /// 分类缓存（每次启动重新取）
    var categoryCache: [UUID: [VODCategory]] = [:]

    private let ud = UserDefaults.standard
    private var loaded = false
    static let historyLimit = 200

    // 存盘调度
    private static let ioQueue = DispatchQueue(label: "nptv.vodstore.save", qos: .utility)
    private var saveWork: DispatchWorkItem?
    private var historyWork: DispatchWorkItem?
    private var historyDueAt: Date?
    private var lastProgressPublish = Date.distantPast
    /// 直播 Store（同步配置订阅时导入直播用；RootView 出现时 attach）
    private weak var live: Store?
    private var syncTimer: Timer?
    /// 2.6.9 pass 级防重（持久化）：init 的 4 秒延迟任务、didBecomeActive、每小时 timer 三处都会调
    /// syncDueConfigs；2.6.7 的 60 秒内存守卫在重启后失效（2.6.8 日志里两遍同步相隔 110 秒，
    /// 各是哪个触发点日志里没有生命周期行，无法从单份日志定死——但内存守卫拦不住重启后的
    /// init 任务，也拦不住 didBecomeActive 的再次触发）。改成“上一次完整同步完成 5 分钟内
    /// 不再重跑”，完成时间持久化到 UserDefaults（vodLastSyncPassAt），重启也认；
    /// 跑一半被杀掉不算完成（时间不更新），下次还跑。
    private var syncPassRunning = false
    private var lastSyncPassCompletedAt = Date.distantPast

    init() {
        let dec = JSONDecoder()
        if let d = ud.data(forKey: "vodSources"), let s = try? dec.decode([VODSource].self, from: d) { sources = s }
        if let d = ud.data(forKey: "vodParses"), let s = try? dec.decode([VODParse].self, from: d) { parses = s }
        if let d = ud.data(forKey: "vodFav"), let s = try? dec.decode([VODRecord].self, from: d) { _favorites = s }
        if let d = ud.data(forKey: "vodHist"), let s = try? dec.decode([VODRecord].self, from: d) { _history = s }
        if let d = ud.data(forKey: "vodConfigs"), let s = try? dec.decode([VODConfigSubscription].self, from: d) { configs = s }
        if let s = ud.string(forKey: "vodCur"), let id = UUID(uuidString: s) { currentSourceID = id }
        if let d = ud.data(forKey: "vodLatency"), let m = try? dec.decode([String: Int].self, from: d) {
            latency = Dictionary(uniqueKeysWithValues: m.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
        }
        latencyFailed = Set((ud.stringArray(forKey: "vodLatencyFail") ?? []).compactMap(UUID.init(uuidString:)))
        latencyOK = Set((ud.stringArray(forKey: "vodLatencyOK") ?? []).compactMap(UUID.init(uuidString:)))
        // 2.6.8：从缓存恢复路标与过期态（旧缓存的流水线总耗时已在 VODProbeCache.load() 迁移时清零）
        for s in sources {
            if let e = VODProbeCache.Store.shared.cachedEntry(forKey: CMSAPI.dedupeKey(s)) {
                latencyRoute[s.id] = e.route
                latencyStale[s.id] = VODProbeCache.isLatencyStale(e)
            }
        }
        recentSourceIDs = (ud.stringArray(forKey: "vodRecent") ?? []).compactMap(UUID.init(uuidString:))
        autoNext = ud.object(forKey: "vodAutoNext") as? Bool ?? true
        skipAds = ud.object(forKey: "vodSkipAds") as? Bool ?? true
        updateAlerts = ud.object(forKey: "vodUpdateAlerts") as? Bool ?? false
        if let d = ud.data(forKey: "vodLists"), let l = VODListsData.decode(d) { lists = l }
        autoSwitchSource = ud.object(forKey: "vodAutoSwitch") as? Bool ?? true
        searchHistory = SearchHistory.load("vodSearchHist")
        if currentSourceID == nil || !sources.contains(where: { $0.id == currentSourceID && $0.enabled }) {
            currentSourceID = enabledSources.first?.id
        }
        // 2.6.9：上一次完整同步的完成时间（持久化，见 syncDueConfigs）
        if let t = ud.object(forKey: "vodLastSyncPassAt") as? Date { lastSyncPassCompletedAt = t }
        VODConfigExtras.store(configs)
        loaded = true
        VODStoreBridge.current = self
        // 网络层自动修正的源（https → http、接口不支持搜索）：改好并保存
        fixObserver = NotificationCenter.default.addObserver(forName: VODService.sourceFixed, object: nil, queue: .main) { [weak self] n in
            let info = n.userInfo ?? [:]
            MainActor.assumeIsolated { self?.applyFix(info) }
        }
        // 进后台 / 退出：把去抖中的数据立刻写盘，并记会话标记（2.6.11：下次启动可判断上次是否正常结束）
        lifeObservers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushNow(); VODLog.markBackgrounded() }
        })
        lifeObservers.append(NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushNow(); VODLog.markCleanExit() }
        })
        lifeObservers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDueConfigs() }
        })
        // 配置订阅：启动后稍等再同步（不和首页首屏抢网络），之后每小时看一次是否到 12 小时
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            self?.syncDueConfigs()
            self?.backgroundRefreshLatencies()
        }
        // 2.6.8：网络变化（Wi-Fi/蜂窝切换）时后台静默重测过期延迟，不阻塞界面
        VODDoH.startPathMonitor { [weak self] in
            Task { @MainActor in self?.backgroundRefreshLatencies() }
        }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncDueConfigs() }
        }
    }

    private func applyFix(_ info: [AnyHashable: Any]) {
        guard let id = info["id"] as? UUID, let i = sources.firstIndex(where: { $0.id == id }) else { return }
        var s = sources[i]
        if let api = info["api"] as? String, !api.isEmpty, s.api != api {
            VODLog.i("影视源", "\(s.name)：接口地址自动改为 \(VODLog.short(api))")
            // 同站变体源一并改 scheme（豪华/火狐这类同主机），不然变体还走不通的那条
            // 2.6.12（A11）：按主机同步（dedupeKey 含路径族，/provide/vod 与 /api.php/provide 的变体会被漏掉）
            let host = URL(string: CMSAPI.normalize(s.api))?.host?.lowercased() ?? ""
            let toHTTP = api.lowercased().hasPrefix("http://")
            s.api = api
            categoryCache[id] = nil
            for i in sources.indices where sources[i].id != id
                && (URL(string: CMSAPI.normalize(sources[i].api))?.host?.lowercased() ?? "") == host && !host.isEmpty {
                let a = sources[i].api
                if toHTTP, a.lowercased().hasPrefix("https://") {
                    sources[i].api = "http://" + String(a.dropFirst("https://".count))
                    VODLog.i("影视源", "\(sources[i].name)：同站接口，scheme 同步改为 http")
                } else if !toHTTP, a.lowercased().hasPrefix("http://") {
                    sources[i].api = "https://" + String(a.dropFirst("http://".count))
                    VODLog.i("影视源", "\(sources[i].name)：同站接口，scheme 同步改为 https")
                }
            }
        }
        if info["noSearch"] as? Bool == true, !s.searchUnsupported {
            VODLog.i("影视源", "\(s.name)：接口不支持搜索，已关闭它的全局搜索")
            s.searchUnsupported = true
            s.searchable = false
        }
        if s != sources[i] { sources[i] = s }
    }

    /// 去抖存盘（0.6 秒内的多次修改合成一次），编码和写入都在后台队列
    private func scheduleSave() {
        guard loaded else { return }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.writeMain() }
        }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    private func writeMain(sync: Bool = false) {
        saveWork = nil
        let srcs = sources, ps = parses, favs = _favorites
        let cur = currentSourceID?.uuidString, an = autoNext, sa = skipAds
        let ud = self.ud
        let job = {
            let enc = JSONEncoder()
            if let d = try? enc.encode(srcs) { ud.set(d, forKey: "vodSources") }
            if let d = try? enc.encode(ps) { ud.set(d, forKey: "vodParses") }
            if let d = try? enc.encode(favs) { ud.set(d, forKey: "vodFav") }
            ud.set(cur, forKey: "vodCur")
            ud.set(an, forKey: "vodAutoNext")
            ud.removeObject(forKey: "vodAccel")   // 1.8.2 的“秒播加速”开关已取消
            ud.set(sa, forKey: "vodSkipAds")
        }
        if sync { Self.ioQueue.sync(execute: job) } else { Self.ioQueue.async(execute: job) }
    }

    /// 播放记录单独存；delay 内再次修改不推迟已排定的写入（播放进度最迟 delay 秒落盘）
    private func scheduleHistorySave(delay: TimeInterval) {
        guard loaded else { return }
        let due = Date().addingTimeInterval(delay)
        if let d = historyDueAt, d <= due, historyWork != nil { return }
        historyWork?.cancel()
        historyDueAt = due
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.writeHistory() }
        }
        historyWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private func writeHistory(sync: Bool = false) {
        historyWork = nil
        historyDueAt = nil
        let h = _history, favs = _favorites
        let ud = self.ud
        let job = {
            let enc = JSONEncoder()
            if let d = try? enc.encode(h) { ud.set(d, forKey: "vodHist") }
            if let d = try? enc.encode(favs) { ud.set(d, forKey: "vodFav") }
        }
        if sync { Self.ioQueue.sync(execute: job) } else { Self.ioQueue.async(execute: job) }
    }

    /// 立即写盘（进后台 / 退出时）
    func flushNow() {
        guard loaded else { return }
        saveWork?.cancel(); historyWork?.cancel()
        writeMain(sync: true)
        writeHistory(sync: true)
    }

    /// 播放器关闭时调用：落盘进度并刷新界面（继续观看 / 记录里的进度）
    func flushProgress() {
        guard loaded else { return }
        if historyWork != nil { historyWork?.cancel(); writeHistory() }
        objectWillChange.send()
        lastProgressPublish = Date()
    }

    private func saveConfigs() {
        guard loaded else { return }
        let c = configs
        let ud = self.ud
        Self.ioQueue.async { if let d = try? JSONEncoder().encode(c) { ud.set(d, forKey: "vodConfigs") } }
        VODConfigExtras.store(c)
    }

    // MARK: 源

    var enabledSources: [VODSource] { sources.filter { $0.enabled } }
    var currentSource: VODSource? { sources.first { $0.id == currentSourceID && $0.enabled } ?? enabledSources.first }
    func source(_ id: UUID) -> VODSource? { sources.first { $0.id == id } }

    func selectSource(_ id: UUID) {
        currentSourceID = id
        recentSourceIDs = [id] + recentSourceIDs.filter { $0 != id }
        recentSourceIDs = Array(recentSourceIDs.prefix(8))
        ud.set(recentSourceIDs.map(\.uuidString), forKey: "vodRecent")
    }

    /// 2.6.8：可用性与延迟分开存——延迟只存暖连接等待首字节中位数（ttfbMs），
    /// 无暖样本时不存数字（显示“—”）；路标与过期态随之存。
    func recordLatency(_ id: UUID, _ p: VODService.Ping) {
        if p.ok {
            latencyOK.insert(id)
            latencyFailed.remove(id)
            if let t = p.ttfbMs { latency[id] = t } else { latency.removeValue(forKey: id) }
            if p.route.isEmpty { latencyRoute.removeValue(forKey: id) } else { latencyRoute[id] = p.route }
            latencyStale[id] = p.stale
        } else {
            latencyFailed.insert(id)
            latencyOK.remove(id)
            latency.removeValue(forKey: id)
            latencyRoute.removeValue(forKey: id)
            latencyStale.removeValue(forKey: id)
        }
        if let d = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: latency.map { ($0.key.uuidString, $0.value) })) {
            ud.set(d, forKey: "vodLatency")
        }
        ud.set(Array(latencyFailed).map(\.uuidString), forKey: "vodLatencyFail")
        ud.set(Array(latencyOK).map(\.uuidString), forKey: "vodLatencyOK")
    }

    /// 2.6.8：该源是否可用（探测口径 ok；播放判坏的源不算可用）
    func isAvailable(_ s: VODSource) -> Bool {
        latencyOK.contains(s.id) || status[s.id]?.ok == true
    }

    /// 2.6.8：该源是否播放判坏（连续 3 次播放失败且健康分 < 0）
    func isBad(_ s: VODSource) -> Bool {
        VODProbeCache.Store.shared.isBad(forKey: CMSAPI.dedupeKey(s))
    }

    /// 2.6.8：该源的健康分（播放证据 + 截断延迟惩罚 + 平滑）
    func healthScore(_ s: VODSource) -> Double {
        VODProbeCache.Store.shared.score(forKey: CMSAPI.dedupeKey(s))
    }

    /// 2.6.8：排序——先按路分组（直连 < 备用 < DoH < 中转 < 网页），组内按健康分降序，
    /// 分相同按截断后延迟升序；无延迟排组末。健康分已含截断延迟惩罚与播放证据，
    /// 无播放数据时退化为按延迟排序。
    func sortedByLatency(_ list: [VODSource]) -> [VODSource] {
        list.sorted {
            let ra = VODProbeCache.sortRank(route: latencyRoute[$0.id] ?? "")
            let rb = VODProbeCache.sortRank(route: latencyRoute[$1.id] ?? "")
            if ra != rb { return ra < rb }
            let sa = healthScore($0), sb = healthScore($1)
            if sa != sb { return sa > sb }
            let ma = latency[$0.id].map { min($0, VODProbeCache.latencyCap) } ?? .max
            let mb = latency[$1.id].map { min($0, VODProbeCache.latencyCap) } ?? .max
            return ma < mb
        }
    }

    /// 2.6.8：缓存条目重建 Ping——保留路标（旧代码把 rescued/dohRescued/webRescued 全置 false，
    /// 导致重进页面后路标丢失），延迟用暖 TTFB（不是旧版流水线总耗时）。
    private func pingFromCache(_ e: VODProbeCache.Entry) -> VODService.Ping {
        VODService.Ping(ok: e.ok, ms: e.ttfbMs ?? e.ms, total: 0, message: e.message,
                        rescued: ["alt", "doh", "relay", "web"].contains(e.route),
                        webRescued: e.route == "web",
                        dohRescued: e.route == "doh",
                        relayRescued: e.route == "relay",
                        route: e.route, ttfbMs: e.ttfbMs, samples: e.samples,
                        stale: VODProbeCache.isLatencyStale(e))
    }

    /// 打开源选择时后台刷新没测过的源延迟（并发上限 6，不阻塞界面）
    /// 2.6.7 缓存：未过期缓存直接复用（不发请求），只有未命中的才进批量 ping
    /// 2.6.8：延迟已过期的源也进重测（stale-while-revalidate：旧值先置灰显示，后台重测完再换新值）
    func refreshLatencies() {
        let targets = enabledSources.filter { s in
            if testing.contains(s.id) { return false }
            if status[s.id] == nil { return true }
            if let e = VODProbeCache.Store.shared.cachedEntry(forKey: CMSAPI.dedupeKey(s)) {
                return VODProbeCache.isLatencyStale(e)
            }
            return true
        }
        guard !targets.isEmpty, !checking else { return }
        var toPing: [VODSource] = []
        for s in targets {
            if let e = VODProbeCache.Store.shared.cachedEntry(forKey: CMSAPI.dedupeKey(s)) {
                let p = pingFromCache(e)
                status[s.id] = p
                recordLatency(s.id, p)
                if VODProbeCache.isLatencyStale(e) { toPing.append(s) }
            } else {
                toPing.append(s)
            }
        }
        guard !toPing.isEmpty else { return }
        // 2.6.11：检测运行记触发来源（自动后台）与结果数；手动一键检测在 checkAll 里记
        VODLog.i("检测", "后台刷新延迟：\(toPing.count) 个源过期/未测（自动，不阻塞界面）")
        for s in toPing { testing.insert(s.id) }
        Task {
            var idx = 0
            while idx < toPing.count {
                let batch = Array(toPing[idx..<min(idx + 6, toPing.count)])
                idx += batch.count
                await withTaskGroup(of: (UUID, VODService.Ping).self) { g in
                    for s in batch {
                        g.addTask { (s.id, await VODService.ping(s, checkSearch: false)) }
                    }
                    for await (id, p) in g {
                        self.status[id] = p
                        self.recordLatency(id, p)
                        self.testing.remove(id)
                    }
                }
            }
        }
    }

    /// 2.6.8：后台静默重测（App 启动 / 网络变化时）：只重测延迟过期或未测的源，
    /// 不阻塞界面；10 分钟内只跑一次（网络抖动时不反复触发）。
    private var lastBackgroundRefreshAt = Date.distantPast
    func backgroundRefreshLatencies() {
        guard Date().timeIntervalSince(lastBackgroundRefreshAt) >= 600 else { return }
        lastBackgroundRefreshAt = Date()
        refreshLatencies()
    }

    /// 2.6.12（B6）：手动加源去重按“归一化地址 + ext”（同 api 不同 ext 的 type 4 源是两个源）
    static func sameSource(_ s: VODSource, api: String, ext: String) -> Bool {
        CMSAPI.normalize(s.api) == CMSAPI.normalize(api) && s.ext == ext
    }

    /// 添加源；同一地址不重复添加。返回是否新加
    @discardableResult
    func addSource(name: String, api: String, format: VODSource.Format = .auto, searchable: Bool = true, ext: String = "") -> Bool {
        let u = CMSAPI.normalize(api)
        guard u.lowercased().hasPrefix("http"), !sources.contains(where: { Self.sameSource($0, api: u, ext: ext) }) else { return false }
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { n = URL(string: u)?.host ?? LF("影视源 %@", "\(sources.count + 1)") }
        let s = VODSource(name: n, api: u, searchable: searchable, format: format, ext: ext)
        sources.append(s)
        if currentSource == nil || currentSourceID == nil { currentSourceID = s.id }
        return true
    }

    func update(_ s: VODSource) {
        guard let i = sources.firstIndex(where: { $0.id == s.id }) else { return }
        if sources[i].api != s.api { categoryCache[s.id] = nil; status[s.id] = nil }
        sources[i] = s
        if currentSource == nil { currentSourceID = enabledSources.first?.id }
    }

    func removeSources(at idx: IndexSet) {
        removeSources(ids: Set(idx.map { sources[$0].id }))
    }

    /// 多选删除影视源：清分类缓存 / 检测状态，当前源被删就切到下一个可用源
    func removeSources(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids { categoryCache[id] = nil; status[id] = nil; testing.remove(id) }
        sources.removeAll { ids.contains($0.id) }
        if !sources.contains(where: { $0.id == currentSourceID && $0.enabled }) {
            currentSourceID = enabledSources.first?.id
        }
    }

    /// 多选删除解析接口
    func removeParses(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        parses.removeAll { ids.contains($0.id) }
    }

    func moveSources(from: IndexSet, to: Int) { sources.move(fromOffsets: from, toOffset: to) }

    func toggle(_ s: VODSource) {
        var x = s
        x.enabled.toggle()
        update(x)
        if !x.enabled && currentSourceID == x.id { currentSourceID = enabledSources.first?.id }
        if x.enabled && currentSource == nil { currentSourceID = x.id }
    }

    /// 测速：并发测所有源（或指定的源）
    func test(_ list: [VODSource]? = nil) {
        let targets = list ?? sources
        for s in targets where !testing.contains(s.id) {
            testing.insert(s.id)
            Task {
                let p = await VODService.ping(s, checkSearch: true)
                self.status[s.id] = p
                self.recordLatency(s.id, p)
                self.testing.remove(s.id)
            }
        }
    }

    /// 一键检测：单请求探测（不做搜索检测），两轮。
    /// 去重：同一采集站变体地址（www/cj/api 前缀、尾斜杠、/at/json、/from/*、ext 差异）只测一次复用。
    /// 第一轮并发 6、每源 8 秒错峰；失败进第二轮备用通道（okhttp+翻转），再进第三轮网页通道
    /// （WKWebView），仍超时的做 DoH 诊断。配置型旧源不发请求直接标记。
    /// 渐进显示：每源一有结果立刻写状态（重复源同步），界面马上去掉转圈显示结果
    private func publish(_ s: VODSource, _ p: VODService.Ping, groups: [String: [VODSource]], final: Bool) {
        status[s.id] = p
        recordLatency(s.id, p)
        if final { testing.remove(s.id) }
        for d in groups[CMSAPI.dedupeKey(s)] ?? [] where d.id != s.id {
            status[d.id] = p
            recordLatency(d.id, p)
            if final { testing.remove(d.id) }
        }
    }

    func checkAll() {
        guard !checking, !sources.isEmpty else { return }
        checking = true
        let targets = sources
        for s in targets { testing.insert(s.id) }
        var groups: [String: [VODSource]] = [:]
        var reps: [VODSource] = []
        for s in targets {
            let k = CMSAPI.dedupeKey(s)
            if groups[k] == nil { reps.append(s) }
            groups[k, default: []].append(s)
        }
        let dupCount = targets.count - reps.count
        VODService.resetTimeoutLog()
        VODLog.i("检测", "一键检测 \(targets.count) 个影视源，去重后实际请求 \(reps.count) 个"
                 + (dupCount > 0 ? "（\(dupCount) 个同站变体复用结果）" : "")
                 + " · 直连∥DoH 加密解析竞速，备用/网页兜底")
        let t0 = Date()
        checkTotal = targets.count
        checkDone = 0
        checkPhase = L("第一轮")
        checkOK = 0
        Task {
            // 2.6.8：不再取消后台请求——检测跑在独立 probeSession + DoH/中转 NWConnection 上，
            // 不需要独占网络；取消共享 session 会误杀用户正在进行的详情/搜索/列表请求。
            // 2.6.7 缓存：先查未过期缓存，命中直接复用（不发请求），同站变体经 publish 同步；
            // 只有未命中的代表源才进 DoH 预热与探测流水线
            var toProbe: [VODSource] = []
            var firstOK = 0
            var dohRescued = 0
            var altRescued = 0
            var webRescued = 0
            for s in reps {
                if let e = VODProbeCache.Store.shared.cachedEntry(forKey: CMSAPI.dedupeKey(s)) {
                    let p = pingFromCache(e)
                    if e.ok, VODProbeCache.isLatencyStale(e) {
                        // 2.6.8：延迟过期——旧值置灰显示（final: false，不计入进度），
                        // 同时进探测流水线后台重测；绝不在点开时同步重测
                        self.publish(s, p, groups: groups, final: false)
                        toProbe.append(s)
                        VODLog.i("检测", "\(s.name)：缓存命中（延迟已过期，后台重测）· \(VODErrorText.ping(p))")
                    } else {
                        self.publish(s, p, groups: groups, final: true)
                        self.checkDone += 1
                        if p.ok { self.checkOK += 1; firstOK += 1 }
                        VODLog.i("检测", "\(s.name)：缓存命中 · \(VODErrorText.ping(p))")
                    }
                } else {
                    toProbe.append(s)
                }
            }
            if toProbe.isEmpty {
                VODLog.i("检测", "全部 \(reps.count) 个代表源命中缓存，跳过 DoH 预热与探测流水线")
            } else {
            // DoH 预解析：三家国内 DoH 竞速批量解析全部主机，IP 池进缓存
            self.checkPhase = L("DoH 解析")
            let preTargets: [(host: String, scheme: String, port: Int)] = toProbe.compactMap {
                guard let u = URL(string: CMSAPI.normalize($0.api)), let h = u.host else { return nil }
                let scheme = u.scheme?.lowercased() ?? "https"
                return (h, scheme, u.port ?? (scheme == "https" ? 443 : 80))
            }
            VODDoH.warmRelay()
            let pre = await VODDoH.prewarm(preTargets)
            VODLog.i("检测", "DoH 预解析 \(pre.ok)/\(pre.total) 个主机成功 · \(pre.ms) ms（阿里/腾讯/360 竞速）")
            // 流水线：并发 10 条单源链（轻探测3s→备用3s→网页5s→中转6s，HTML 直达网页），
            // 失败源立即进兜底与第一轮并行，不再三轮串行等全部完成。错峰 75ms。
            self.checkPhase = L("检测中")
            var final: [UUID: VODService.Ping] = [:]
            await withTaskGroup(of: (VODSource, VODService.Ping).self) { g in
                var it = toProbe.makeIterator()
                var seq = 0
                func add(_ s: VODSource) {
                    let delay = UInt64(seq % 10) * 50_000_000
                    seq += 1
                    g.addTask {
                        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                        return (s, await VODService.pingChain(s))
                    }
                }
                for _ in 0..<10 { if let s = it.next() { add(s) } }
                for await (s, p) in g {
                    final[s.id] = p
                    self.publish(s, p, groups: groups, final: true)
                    self.checkDone += 1
                    if p.ok { self.checkOK += 1 }
                    if p.ok {
                        VODLog.i("检测", "\(s.name)：可用 · \(p.ttfbMs.map { "\($0) ms" } ?? "—")" + (p.route.isEmpty ? "" : " · \(VODProbeCache.routeLabel(p.route))") + (p.samples < 3 ? " · 样本不足" : "") + (p.relayRescued ? " · 中转" : p.dohRescued ? " · DoH 加密解析" : p.webRescued ? " · 网页通道" : p.rescued ? " · 备用通道" : "") + (p.noSearch ? " · 不支持搜索" : ""))
                    } else {
                        VODLog.w("检测", "\(s.name)：\(VODErrorText.ping(p))（\(p.message)）")
                    }
                    if let n = it.next() { add(n) }
                }
            }
            firstOK += final.values.filter { $0.ok && !$0.rescued }.count
            dohRescued = final.values.filter { $0.dohRescued }.count
            altRescued = final.values.filter { $0.rescued && !$0.webRescued && !$0.dohRescued }.count
            webRescued = final.values.filter { $0.webRescued }.count
            VODLog.i("检测", "流水线完成：直连直通 \(firstOK)，DoH 加密解析救回 \(dohRescued)，备用救回 \(altRescued)，网页救回 \(webRescued)，耗时 \(VODLog.ms(t0)) ms")
            // DoH 诊断：仍超时的主机区分 DNS 与路由问题
            let stillTimeout = toProbe.filter { final[$0.id]?.ok == false && final[$0.id]?.message == "timeout" }
            if !stillTimeout.isEmpty {
                VODLog.i("诊断", "对 \(stillTimeout.count) 个仍超时主机做 DoH 解析诊断")
                await withTaskGroup(of: Void.self) { g in
                    var it = stillTimeout.makeIterator()
                    func add(_ s: VODSource) { g.addTask { await VODService.dohDiagnose(s) } }
                    for _ in 0..<4 { if let s = it.next() { add(s) } }
                    for await _ in g { if let n = it.next() { add(n) } }
                }
            }
            // 写状态：重复源复用代表源结果
            for s in toProbe {
                guard let p = final[s.id] else { continue }
                self.status[s.id] = p
                self.testing.remove(s.id)
                for d in groups[CMSAPI.dedupeKey(s)] ?? [] where d.id != s.id {
                    self.status[d.id] = p
                    self.testing.remove(d.id)
                    VODLog.i("检测", "\(d.name)：与「\(s.name)」同站接口，复用检测结果")
                }
            }
            }
            var okCount = 0
            var reasons: [String: Int] = [:]
            for s in targets {
                guard let p = self.status[s.id] else { continue }
                if p.ok { okCount += 1 } else { reasons[Self.reasonKey(p.message), default: 0] += 1 }
            }
            let reasonText = ["双超时(网络不通)", "HTML挑战", "HTTP错误", "TLS失败", "证书问题", "配置地址", "没有影片",
                              // 2.6.12（B4）：DNS / 连接失败单独立类；A1：App 加密接口暂不支持
                              "DNS解析失败", "无法连接", "App加密接口暂不支持", "其他"]
                .compactMap { k in reasons[k].map { "\(k) \($0)" } }
                .joined(separator: "、")
            VODLog.i("检测", "完成：\(okCount) 个可用，\(targets.count - okCount) 个失效"
                     + (reasonText.isEmpty ? "" : "（\(reasonText)）")
                     + " · 直连直通 \(firstOK)/\(reps.count)，DoH 加密解析救回 \(dohRescued)，备用救回 \(altRescued)，网页通道救回 \(webRescued)"
                     + " · \(VODLog.ms(t0)) ms")
            self.checkPhase = ""
            self.checking = false
        }
    }

    private static func reasonKey(_ message: String) -> String {
        switch message {
        case "timeout": return "双超时(网络不通)"
        case "html": return "HTML挑战"
        case "tls": return "TLS失败"
        case "cert": return "证书问题"
        case "config": return "配置地址"
        case "empty": return "没有影片"
        // 2.6.12（B4）：DNS / 连接失败单独立类，不归进“超时”桶
        case "dns": return "DNS解析失败"
        case "conn": return "无法连接"
        // 2.6.12（A1）：App 加密接口暂不支持
        case "appapi": return "App加密接口暂不支持"
        default: return message.hasPrefix("HTTP") ? "HTTP错误" : "其他"
        }
    }

    /// 检测过且失败的源（超时 / HTTP 错误 / 返回网页 / TLS / 没有影片）
    var deadSources: [VODSource] {
        sources.filter { s in
            guard let p = status[s.id] else { return false }
            return !p.ok
        }
    }

    /// 删除检测失败的源（界面先弹确认框）
    func removeDeadSources() {
        let dead = deadSources
        guard !dead.isEmpty else { return }
        // 2.6.11：不只记总数，每个被删的源记一行名字 + 失败证据
        for s in dead {
            let msg = status[s.id]?.message ?? ""
            VODLog.i("影视源", "删除失效源：\(s.name)（\(msg.isEmpty ? "检测失败" : Self.reasonKey(msg))）")
        }
        VODLog.i("影视源", "删除 \(dead.count) 个失效源")
        removeSources(ids: Set(dead.map { $0.id }))
    }

    // MARK: 解析接口

    func addParse(name: String, url: String) {
        let u = CMSAPI.normalize(url)
        guard u.lowercased().hasPrefix("http"), !CMSAPI.isLocal(u),
              !parses.contains(where: { CMSAPI.normalize($0.url) == u }) else { return }
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { n = URL(string: u)?.host ?? LF("解析 %@", "\(parses.count + 1)") }
        parses.append(VODParse(name: n, url: u))
    }

    // MARK: TVBox 导入

    struct ImportSummary {
        var added = 0
        var duplicate = 0
        var parses = 0
        var skipped = 0
        var lives = 0
        /// 2.5.0：同步配置订阅时更新 / 移除的源
        var updated = 0
        var removed = 0
    }

    /// 把解析好的 TVBox 配置写进来
    func apply(_ r: TVBoxImport, includeParses: Bool = true) -> ImportSummary {
        var sum = ImportSummary()
        sum.skipped = r.skippedSites
        var list = sources
        for s in r.sources {
            if list.contains(where: { CMSAPI.normalize($0.api) == CMSAPI.normalize(s.api) && $0.ext == s.ext }) { sum.duplicate += 1; continue }
            list.append(s)
            sum.added += 1
        }
        sources = list
        if includeParses {
            for p in r.parses where !parses.contains(where: { CMSAPI.normalize($0.url) == CMSAPI.normalize(p.url) }) {
                parses.append(p)
                sum.parses += 1
            }
        }
        if currentSource == nil { currentSourceID = enabledSources.first?.id }
        return sum
    }

    // MARK: 配置订阅（2.5.0 V6）

    /// 导入一个 TVBox 配置并记成配置订阅（同一地址再导入 = 同步一次）。url 为空 = 粘贴内容导入（不能自动同步）
    @discardableResult
    func importConfig(url: String, name: String, result r: TVBoxImport, includeParses: Bool, importLives: Bool) -> ImportSummary {
        let key = url.trimmingCharacters(in: .whitespacesAndNewlines)
        var sub: VODConfigSubscription
        if !key.isEmpty, let i = configs.firstIndex(where: { $0.url == key }) {
            sub = configs[i]
        } else {
            let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
            sub = VODConfigSubscription(url: key, name: n.isEmpty ? (URL(string: TVBoxConfig.splitKey(key).url)?.host ?? L("粘贴的配置")) : n)
            sub.autoSync = !key.isEmpty
        }
        sub.importParses = includeParses
        sub.importLives = importLives
        let sum = applyConfig(r, to: &sub)
        if let i = configs.firstIndex(where: { $0.id == sub.id }) { configs[i] = sub } else { configs.append(sub) }
        return sum
    }

    /// 把一次解析结果按订阅合并进来（增 / 改 / 删只动这个订阅的源），返回摘要
    private func applyConfig(_ r: TVBoxImport, to sub: inout VODConfigSubscription) -> ImportSummary {
        var sum = ImportSummary()
        sum.skipped = r.skippedSites
        let cid = sub.id.uuidString
        let m = VODConfigMerge.merge(existing: sources, incoming: r.sources, configID: cid)
        sum.added = m.added
        // 已属于这个订阅的（更新或没变）不算重复；和手动源同地址而没加进来的才算
        let kept = m.sources.filter { $0.configID == cid }.count - m.added
        sum.duplicate = max(r.sources.count - m.added - kept, 0)
        sum.updated = m.updated
        sum.removed = m.removed
        let removedIDs = Set(sources.map { $0.id }).subtracting(m.sources.map { $0.id })
        for id in removedIDs { categoryCache[id] = nil; status[id] = nil }
        for s in m.sources where s.configID == cid {
            if let old = sources.first(where: { $0.id == s.id }), old.api != s.api || old.ext != s.ext || old.categories != s.categories {
                categoryCache[s.id] = nil
            }
        }
        if m.sources != sources { sources = m.sources }
        if sub.importParses {
            for p in r.parses where !parses.contains(where: { CMSAPI.normalize($0.url) == CMSAPI.normalize(p.url) }) {
                parses.append(p)
                sum.parses += 1
            }
        }
        if sub.importLives, let live { sum.lives = importLives(r.lives, into: live) }
        VODAdRules.store(r.adRules)
        sub.absorb(r)
        sub.sourceCount = sources.filter { $0.configID == cid }.count
        sub.lastSync = Date()
        sub.lastError = ""
        if !sources.contains(where: { $0.id == currentSourceID && $0.enabled }) { currentSourceID = enabledSources.first?.id }
        VODLog.i("配置订阅", "\(sub.name)：新增 \(sum.added) · 更新 \(sum.updated) · 移除 \(sum.removed) · 解析 +\(sum.parses) · 直播 +\(sum.lives)")
        return sum
    }

    /// 立即同步一个配置订阅。force = 手动“立即同步”按钮（用户明确要就现在跑，不受 5 分钟守卫拦）；
    /// 自动 pass 与导入后同步走默认 force=false：5 分钟内刚同步成功过（lastSync 就是成功时间，
    /// 失败/多仓列表时会被回拨 11 小时，不会误拦）的订阅直接跳过——同一订阅短时间内
    /// 重复下载是 2.6.8 日志里两遍同步的根因之一。
    func syncConfig(_ id: UUID, force: Bool = false) async {
        guard let sub0 = configs.first(where: { $0.id == id }), sub0.canSync, !syncing.contains(id) else { return }
        if !force, let t = sub0.lastSync, Date().timeIntervalSince(t) < 300 {
            VODLog.i("配置订阅", "\(sub0.name)：5 分钟内刚同步成功过，跳过")
            return
        }
        syncing.insert(id)
        defer { syncing.remove(id) }
        do {
            let r = try await VODService.loadConfig(sub0.url)
            guard var sub = configs.first(where: { $0.id == id }) else { return }
            if r.isRepoList {
                sub.lastError = L("这是多仓库列表，请导入其中一个仓库")
                // 2.6.7：和失败分支一样记时间（1 小时后再试），不然 lastSync 永远为空、每次回前台都重新下载
                sub.lastSync = Date().addingTimeInterval(-VODConfigSubscription.interval + 3600)
            } else {
                _ = applyConfig(r, to: &sub)
            }
            if let i = configs.firstIndex(where: { $0.id == id }) { configs[i] = sub }
        } catch {
            VODLog.w("配置订阅", "\(sub0.name)：同步失败（\(VODErrorText.text(error))）")
            if let i = configs.firstIndex(where: { $0.id == id }) {
                configs[i].lastError = VODErrorText.text(error)
                // 失败也记时间（1 小时后再试，不是每次回前台都请求）
                configs[i].lastSync = Date().addingTimeInterval(-VODConfigSubscription.interval + 3600)
            }
        }
    }

    /// 到时间的配置订阅（自动同步开着、超过 12 小时）逐个同步
    /// 2.6.9 pass 级防重（持久化）：同一 pass 正在跑、或距上一次完整同步完成不到 5 分钟，直接跳过。
    /// 手动“立即同步”不走这里（syncConfig force:true），不受拦。
    func syncDueConfigs() {
        guard !syncPassRunning, Date().timeIntervalSince(lastSyncPassCompletedAt) >= 300 else { return }
        syncPassRunning = true
        let due = configs.filter { $0.due() && !syncing.contains($0.id) }
        guard !due.isEmpty else { syncPassRunning = false; return }
        Task {
            defer { self.syncPassRunning = false }
            for c in due { await self.syncConfig(c.id) }
            // 完整一轮跑完才记时间（持久化，重启也认）
            self.lastSyncPassCompletedAt = Date()
            self.ud.set(Date(), forKey: "vodLastSyncPassAt")
        }
    }

    func setAutoSync(_ id: UUID, _ on: Bool) {
        guard let i = configs.firstIndex(where: { $0.id == id }) else { return }
        configs[i].autoSync = on
    }

    /// 删除配置订阅：removeSources = true 一并删它带来的影视源，否则这些源变成手动源保留
    func removeConfig(_ id: UUID, removeSources del: Bool) {
        let cid = id.uuidString
        if del {
            removeSources(ids: Set(sources.filter { $0.configID == cid }.map { $0.id }))
        } else {
            var list = sources
            for i in list.indices where list[i].configID == cid { list[i].configID = "" }
            if list != sources { sources = list }
        }
        configs.removeAll { $0.id == id }
    }

    // MARK: 直播（配置 lives → 直播订阅）

    /// RootView 出现时调用：同步配置订阅时可以把直播源加进直播订阅；顺便修正本地直播文件路径（App 更新后沙盒路径会变）
    func attach(live store: Store) {
        live = store
        Self.rerootLiveFiles(store)
    }

    /// 本地直播文件目录（旧版 channels 结构转换出的 M3U）
    static var livesFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("lives", isDirectory: true)
    }

    private static func rerootLiveFiles(_ store: Store) {
        let folder = livesFolder
        for i in store.subscriptions.indices {
            let u = store.subscriptions[i].url
            guard u.lowercased().hasPrefix("file://"), let r = u.range(of: "/Documents/lives/") else { continue }
            let name = String(u[r.upperBound...])
            let now = folder.appendingPathComponent(name).absoluteString
            if now != u, FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
                store.subscriptions[i].url = now
            }
        }
    }

    /// 把配置里的直播源加到直播订阅（已有同地址的只补 UA / Referer / 节目单），返回新增数
    @discardableResult
    func importLives(_ lives: [TVBoxImport.Live], into store: Store) -> Int {
        var added = 0
        for l in lives {
            var url = l.url
            if url.isEmpty, let content = l.content {
                guard let f = Self.saveLiveFile(content) else { continue }
                url = f.absoluteString
            }
            guard !url.isEmpty else { continue }
            if !store.subscriptions.contains(where: { $0.url == url || $0.url == CMSAPI.normalize(url) }) {
                if url.lowercased().hasPrefix("http") {
                    store.addSubscription(name: l.name, url: url)
                } else {
                    // 本地文件：addSubscription 只收 http(s)，直接加
                    store.subscriptions.append(Subscription(name: l.name, url: url))
                }
                added += 1
            }
            if let i = store.subscriptions.firstIndex(where: { $0.url == url || $0.url == CMSAPI.normalize(url) }) {
                if !l.ua.isEmpty, store.subscriptions[i].ua.isEmpty { store.subscriptions[i].ua = l.ua }
                if !l.referer.isEmpty, store.subscriptions[i].referer.isEmpty { store.subscriptions[i].referer = l.referer }
                if !l.epg.isEmpty, store.subscriptions[i].epgURL.isEmpty { store.subscriptions[i].epgURL = l.epg }
            }
        }
        return added
    }

    /// 写到 Documents/lives/<内容哈希>.m3u；同内容同文件名
    static func saveLiveFile(_ content: String) -> URL? {
        var h: UInt64 = 0xcbf29ce484222325
        for b in content.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        let folder = livesFolder
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let f = folder.appendingPathComponent(String(h, radix: 16) + ".m3u")
            try Data(content.utf8).write(to: f, options: .atomic)
            return f
        } catch {
            VODLog.w("配置", "直播列表写入本地文件失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: 收藏

    func isFav(_ sourceID: UUID, _ vodID: String) -> Bool { favorites.contains { $0.sourceID == sourceID && $0.vodID == vodID } }

    func toggleFav(_ item: VODItem) {
        if let i = favorites.firstIndex(where: { $0.id == item.id }) {
            favorites.remove(at: i)
        } else {
            var r = VODRecord(item: item, sourceName: source(item.sourceID)?.name ?? "")
            if let h = history.first(where: { $0.id == item.id }) { r = h }
            r.updated = Date()
            favorites.insert(r, at: 0)
        }
    }

    func removeFav(_ r: VODRecord) { favorites.removeAll { $0.id == r.id } }

    // MARK: 播放记录

    func record(for item: VODItem) -> VODRecord? { history.first { $0.id == item.id } }
    func record(_ sourceID: UUID, _ vodID: String) -> VODRecord? { history.first { $0.sourceID == sourceID && $0.vodID == vodID } }

    /// 保存进度（换集、每 5 秒、退出时）。
    /// 2.5.0（Bug 10）：只改这一条记录；同一集的位置更新不发界面变更（最多 60 秒刷新一次），15 秒内落盘一次
    func saveProgress(item: VODItem, line: Int, lineName: String, episode: Int, episodeName: String, position: Double, duration: Double) {
        let idx = _history.firstIndex { $0.id == item.id }
        var r = idx.map { _history[$0] } ?? VODRecord(item: item, sourceName: source(item.sourceID)?.name ?? "")
        let structural = idx != 0 || r.episode != episode || r.line != line || r.lineName != lineName
        r.name = item.name
        if !item.pic.isEmpty { r.pic = item.pic }
        r.remarks = item.remarks
        r.line = line
        r.lineName = lineName
        r.episode = episode
        r.episodeName = episodeName
        r.position = position
        r.duration = duration
        r.updated = Date()
        if idx == 0 {
            _history[0] = r
        } else {
            if let i = idx { _history.remove(at: i) }
            _history.insert(r, at: 0)
            if _history.count > Self.historyLimit { _history.removeLast(_history.count - Self.historyLimit) }
        }
        // 收藏里的进度也跟着更新（不单独发通知）
        if let i = _favorites.firstIndex(where: { $0.id == r.id }) {
            var f = r
            f.updated = _favorites[i].updated
            _favorites[i] = f
        }
        if structural || Date().timeIntervalSince(lastProgressPublish) >= 60 {
            lastProgressPublish = Date()
            objectWillChange.send()
        }
        scheduleHistorySave(delay: structural ? 2 : 15)
    }

    /// 某一集上次看到的位置（看完 / 快看完的从头开始）
    func resumePosition(item: VODItem, episode: Int, lineName: String) -> Double {
        guard let r = record(for: item), r.episode == episode else { return 0 }
        if r.duration > 0 && r.position > r.duration - 15 { return 0 }
        return r.position > 5 ? r.position : 0
    }

    func removeHistory(_ r: VODRecord) { history.removeAll { $0.id == r.id } }
    func clearHistory() { history = [] }
}
