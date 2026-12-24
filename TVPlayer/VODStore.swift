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
    /// 测速结果（不保存）
    @Published var status: [UUID: VODService.Ping] = [:]
    @Published var testing = Set<UUID>()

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
        if currentSourceID == nil || !sources.contains(where: { $0.id == currentSourceID && $0.enabled }) {
            currentSourceID = enabledSources.first?.id
        }
        loaded = true
    }

    private func save() {
        guard loaded else { return }
        let enc = JSONEncoder()
        if let d = try? enc.encode(sources) { ud.set(d, forKey: "vodSources") }
        if let d = try? enc.encode(parses) { ud.set(d, forKey: "vodParses") }
        if let d = try? enc.encode(favorites) { ud.set(d, forKey: "vodFav") }
        ud.set(currentSourceID?.uuidString, forKey: "vodCur")
        ud.set(autoNext, forKey: "vodAutoNext")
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
        let u = api.trimmingCharacters(in: .whitespacesAndNewlines)
        guard u.lowercased().hasPrefix("http"), !sources.contains(where: { $0.api == u }) else { return false }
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
        for i in idx { categoryCache[sources[i].id] = nil }
        sources.remove(atOffsets: idx)
        if currentSource?.id != currentSourceID || !sources.contains(where: { $0.id == currentSourceID }) {
            currentSourceID = enabledSources.first?.id
        }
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

    // MARK: 解析接口

    func addParse(name: String, url: String) {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard u.lowercased().hasPrefix("http"), !parses.contains(where: { $0.url == u }) else { return }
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
            if list.contains(where: { $0.api == s.api }) { sum.duplicate += 1; continue }
            list.append(s)
            sum.added += 1
        }
        sources = list
        if includeParses {
            for p in r.parses where !parses.contains(where: { $0.url == p.url }) {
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
