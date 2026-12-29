import Foundation
import SwiftUI

/// 影视源的数据：源、解析接口、收藏、播放记录（UserDefaults），分类缓存（内存）。
/// 新装没有任何影视源，需要自己添加或导入 TVBox 配置。
@MainActor
final class VODStore: ObservableObject {
    @Published var sources: [VODSource] = [] { didSet { save() } }
    @Published var parses: [VODParse] = [] { didSet { save() } }
    @Published var favorites: [VODRecord] = [] { didSet { save() } }
    @Published var history: [VODRecord] = [] { didSet { saveHistory() } }
    @Published var currentSourceID: UUID? { didSet { save() } }
    /// 播完一集自动播下一集
    @Published var autoNext = true { didSet { save() } }
    /// 自动跳过插播广告
    @Published var skipAds = true { didSet { save() } }
    /// 测速结果（不保存）
    @Published var status: [UUID: VODService.Ping] = [:]
    /// 实际延迟（ms）持久化，源选择按它排序；失效集合与最近使用同样持久化
    @Published var latency: [UUID: Int] = [:]
    @Published var latencyFailed = Set<UUID>()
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

    /// 分类缓存（每次启动重新取）
    var categoryCache: [UUID: [VODCategory]] = [:]

    private let ud = UserDefaults.standard
    private var loaded = false
    static let historyLimit = 200

    init() {
        let dec = JSONDecoder()
        if let d = ud.data(forKey: "vodSources"), let s = try? dec.decode([VODSource].self, from: d) { sources = s }
        if let d = ud.data(forKey: "vodParses"), let s = try? dec.decode([VODParse].self, from: d) { parses = s }
        if let d = ud.data(forKey: "vodFav"), let s = try? dec.decode([VODRecord].self, from: d) { favorites = s }
        if let d = ud.data(forKey: "vodHist"), let s = try? dec.decode([VODRecord].self, from: d) { history = s }
        if let s = ud.string(forKey: "vodCur"), let id = UUID(uuidString: s) { currentSourceID = id }
        if let d = ud.data(forKey: "vodLatency"), let m = try? dec.decode([String: Int].self, from: d) {
            latency = Dictionary(uniqueKeysWithValues: m.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
        }
        latencyFailed = Set((ud.stringArray(forKey: "vodLatencyFail") ?? []).compactMap(UUID.init(uuidString:)))
        recentSourceIDs = (ud.stringArray(forKey: "vodRecent") ?? []).compactMap(UUID.init(uuidString:))
        autoNext = ud.object(forKey: "vodAutoNext") as? Bool ?? true
        skipAds = ud.object(forKey: "vodSkipAds") as? Bool ?? true
        if currentSourceID == nil || !sources.contains(where: { $0.id == currentSourceID && $0.enabled }) {
            currentSourceID = enabledSources.first?.id
        }
        loaded = true
        // 网络层自动修正的源（https → http、接口不支持搜索）：改好并保存
        fixObserver = NotificationCenter.default.addObserver(forName: VODService.sourceFixed, object: nil, queue: .main) { [weak self] n in
            let info = n.userInfo ?? [:]
            MainActor.assumeIsolated { self?.applyFix(info) }
        }
    }

    private func applyFix(_ info: [AnyHashable: Any]) {
        guard let id = info["id"] as? UUID, let i = sources.firstIndex(where: { $0.id == id }) else { return }
        var s = sources[i]
        if let api = info["api"] as? String, !api.isEmpty, s.api != api {
            VODLog.i("影视源", "\(s.name)：接口地址自动改为 \(VODLog.short(api))")
            // 同站变体源一并改 scheme（豪华/火狐这类同主机），不然变体还走不通的那条
            let key = CMSAPI.dedupeKey(s)
            let toHTTP = api.lowercased().hasPrefix("http://")
            s.api = api
            categoryCache[id] = nil
            for i in sources.indices where sources[i].id != id && CMSAPI.dedupeKey(sources[i]) == key {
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

    private func save() {
        guard loaded else { return }
        let enc = JSONEncoder()
        if let d = try? enc.encode(sources) { ud.set(d, forKey: "vodSources") }
        if let d = try? enc.encode(parses) { ud.set(d, forKey: "vodParses") }
        if let d = try? enc.encode(favorites) { ud.set(d, forKey: "vodFav") }
        ud.set(currentSourceID?.uuidString, forKey: "vodCur")
        ud.set(autoNext, forKey: "vodAutoNext")
        ud.removeObject(forKey: "vodAccel")   // 1.8.2 的“秒播加速”开关已取消
        ud.set(skipAds, forKey: "vodSkipAds")
    }

    /// 播放进度每 5 秒写一次，单独存（不必每次把源列表也编码一遍）
    private func saveHistory() {
        guard loaded else { return }
        if let d = try? JSONEncoder().encode(history) { ud.set(d, forKey: "vodHist") }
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

    func recordLatency(_ id: UUID, _ p: VODService.Ping) {
        if p.ok { latency[id] = p.ms; latencyFailed.remove(id) }
        else { latencyFailed.insert(id) }
        if let d = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: latency.map { ($0.key.uuidString, $0.value) })) {
            ud.set(d, forKey: "vodLatency")
        }
        ud.set(Array(latencyFailed).map(\.uuidString), forKey: "vodLatencyFail")
    }

    /// 打开源选择时后台刷新没测过的源延迟（并发上限 6，不阻塞界面）
    func refreshLatencies() {
        let targets = enabledSources.filter { status[$0.id] == nil && !testing.contains($0.id) }
        guard !targets.isEmpty, !checking else { return }
        for s in targets { testing.insert(s.id) }
        Task {
            var idx = 0
            while idx < targets.count {
                let batch = Array(targets[idx..<min(idx + 6, targets.count)])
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

    /// 添加源；同一地址不重复添加。返回是否新加
    @discardableResult
    func addSource(name: String, api: String, format: VODSource.Format = .auto, searchable: Bool = true) -> Bool {
        let u = CMSAPI.normalize(api)
        guard u.lowercased().hasPrefix("http"), !sources.contains(where: { CMSAPI.normalize($0.api) == u }) else { return false }
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { n = URL(string: u)?.host ?? LF("影视源 %@", "\(sources.count + 1)") }
        let s = VODSource(name: n, api: u, searchable: searchable, format: format)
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
        VODService.cancelBackground()
        VODLog.i("检测", "一键检测 \(targets.count) 个影视源，去重后实际请求 \(reps.count) 个"
                 + (dupCount > 0 ? "（\(dupCount) 个同站变体复用结果）" : "")
                 + " · 直连∥DoH-IP 竞速，备用/网页兜底")
        let t0 = Date()
        checkTotal = targets.count
        checkDone = 0
        checkPhase = L("第一轮")
        checkOK = 0
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)   // 等后台请求取消干净
            // DoH 预解析：三家国内 DoH 竞速批量解析全部主机，IP 池进缓存
            self.checkPhase = L("DoH 解析")
            let preTargets: [(host: String, scheme: String, port: Int)] = reps.compactMap {
                guard let u = URL(string: CMSAPI.normalize($0.api)), let h = u.host else { return nil }
                let scheme = u.scheme?.lowercased() ?? "https"
                return (h, scheme, u.port ?? (scheme == "https" ? 443 : 80))
            }
            VODDoH.warmRelay()
            let pre = await VODDoH.prewarm(preTargets)
            VODLog.i("检测", "DoH 预解析 \(pre.ok)/\(pre.total) 个主机成功 · \(pre.ms) ms（阿里/腾讯/360 竞速）")
            // 流水线：并发 6 条单源链（第一轮5s→备用5s→网页6s，HTML 直达网页），
            // 失败源立即进兜底与第一轮并行，不再三轮串行等全部完成。错峰 75ms。
            self.checkPhase = L("检测中")
            var final: [UUID: VODService.Ping] = [:]
            await withTaskGroup(of: (VODSource, VODService.Ping).self) { g in
                var it = reps.makeIterator()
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
                        VODLog.i("检测", "\(s.name)：可用 · \(p.ms) ms" + (p.dohRescued ? " · DoH-IP 通道" : p.webRescued ? " · 网页通道" : p.rescued ? " · 备用通道" : "") + (p.noSearch ? " · 不支持搜索" : ""))
                    } else {
                        VODLog.w("检测", "\(s.name)：\(VODErrorText.ping(p))（\(p.message)）")
                    }
                    if let n = it.next() { add(n) }
                }
            }
            let firstOK = final.values.filter { $0.ok && !$0.rescued }.count
            let dohRescued = final.values.filter { $0.dohRescued }.count
            let altRescued = final.values.filter { $0.rescued && !$0.webRescued && !$0.dohRescued }.count
            let webRescued = final.values.filter { $0.webRescued }.count
            VODLog.i("检测", "流水线完成：直连直通 \(firstOK)，DoH-IP 救回 \(dohRescued)，备用救回 \(altRescued)，网页救回 \(webRescued)，耗时 \(VODLog.ms(t0)) ms")
            // DoH 诊断：仍超时的主机区分 DNS 与路由问题
            let stillTimeout = reps.filter { final[$0.id]?.ok == false && final[$0.id]?.message == "timeout" }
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
            for s in reps {
                guard let p = final[s.id] else { continue }
                self.status[s.id] = p
                self.testing.remove(s.id)
                for d in groups[CMSAPI.dedupeKey(s)] ?? [] where d.id != s.id {
                    self.status[d.id] = p
                    self.testing.remove(d.id)
                    VODLog.i("检测", "\(d.name)：与「\(s.name)」同站接口，复用检测结果")
                }
            }
            var okCount = 0
            var reasons: [String: Int] = [:]
            for s in targets {
                guard let p = self.status[s.id] else { continue }
                if p.ok { okCount += 1 } else { reasons[Self.reasonKey(p.message), default: 0] += 1 }
            }
            let reasonText = ["双超时(网络不通)", "HTML挑战", "HTTP错误", "TLS失败", "配置地址", "没有影片", "其他"]
                .compactMap { k in reasons[k].map { "\(k) \($0)" } }
                .joined(separator: "、")
            VODLog.i("检测", "完成：\(okCount) 个可用，\(targets.count - okCount) 个失效"
                     + (reasonText.isEmpty ? "" : "（\(reasonText)）")
                     + " · 直连直通 \(firstOK)/\(reps.count)，DoH-IP 救回 \(dohRescued)，备用救回 \(altRescued)，网页通道救回 \(webRescued)"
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
        case "config": return "配置地址"
        case "empty": return "没有影片"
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
        let ids = Set(deadSources.map { $0.id })
        guard !ids.isEmpty else { return }
        VODLog.i("影视源", "删除 \(ids.count) 个失效源")
        removeSources(ids: ids)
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

    /// 保存进度（换集、每 5 秒、退出时）
    func saveProgress(item: VODItem, line: Int, lineName: String, episode: Int, episodeName: String, position: Double, duration: Double) {
        var r = record(for: item) ?? VODRecord(item: item, sourceName: source(item.sourceID)?.name ?? "")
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
        var h = history
        h.removeAll { $0.id == r.id }
        h.insert(r, at: 0)
        if h.count > Self.historyLimit { h.removeLast(h.count - Self.historyLimit) }
        history = h
        // 收藏里的进度也跟着更新
        if let i = favorites.firstIndex(where: { $0.id == r.id }) {
            var f = r
            f.updated = favorites[i].updated
            if favorites[i] != f { favorites[i] = f }
        }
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
