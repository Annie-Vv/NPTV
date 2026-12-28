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
    @Published var testing = Set<UUID>()
    /// 一键检测进行中
    @Published var checking = false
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
            s.api = api
            categoryCache[id] = nil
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
                let p = await VODService.ping(s)
                self.status[s.id] = p
                self.testing.remove(s.id)
            }
        }
    }

    /// 一键检测：并发（最多 8 个）检测所有源的列表和搜索，结果写进 status。
    /// 相同接口地址的重复源只测一次，结果复用（以前重复源各测一遍，白占并发）。
    func checkAll() {
        guard !checking, !sources.isEmpty else { return }
        checking = true
        let targets = sources
        for s in targets { testing.insert(s.id) }
        var groups: [String: [VODSource]] = [:]
        var reps: [VODSource] = []
        for s in targets {
            let k = CMSAPI.normalize(s.api).lowercased() + "|" + s.ext + "|" + s.kind.rawValue
            if groups[k] == nil { reps.append(s) }
            groups[k, default: []].append(s)
        }
        let dupCount = targets.count - reps.count
        VODLog.i("检测", "一键检测 \(targets.count) 个影视源" + (dupCount > 0 ? "（\(dupCount) 个重复接口复用结果）" : ""))
        let t0 = Date()
        Task {
            await withTaskGroup(of: (VODSource, VODService.Ping).self) { g in
                var it = reps.makeIterator()
                func add(_ s: VODSource) {
                    g.addTask { (s, await VODService.ping(s, checkSearch: true)) }
                }
                for _ in 0..<8 { if let s = it.next() { add(s) } }
                for await r in g {
                    let (s, p) = r
                    await MainActor.run {
                        self.checked(s, p)
                        let k = CMSAPI.normalize(s.api).lowercased() + "|" + s.ext + "|" + s.kind.rawValue
                        for d in groups[k] ?? [] where d.id != s.id {
                            self.status[d.id] = p
                            self.testing.remove(d.id)
                            VODLog.i("检测", "\(d.name)：与「\(s.name)」相同接口，复用检测结果")
                        }
                    }
                    if let n = it.next() { add(n) }
                }
            }
            let bad = self.deadSources.count
            VODLog.i("检测", "完成：\(targets.count - bad) 个可用，\(bad) 个失效 · \(VODLog.ms(t0)) ms")
            self.checking = false
        }
    }

    private func checked(_ s: VODSource, _ p: VODService.Ping) {
        status[s.id] = p
        testing.remove(s.id)
        if p.ok {
            VODLog.i("检测", "\(s.name)：可用 · \(p.ms) ms" + (p.noSearch ? " · 不支持搜索" : ""))
        } else {
            VODLog.w("检测", "\(s.name)：\(VODErrorText.ping(p))（\(p.message)）")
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
