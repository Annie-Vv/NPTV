import Foundation

// 影视列表 / 分类 / 详情缓存：内存 + 磁盘（Caches/vod-pages）。
// - 打开过的页面再次进入时立刻显示缓存（不转圈），同时在后台刷新（stale-while-revalidate）。
// - 30 分钟内的缓存视为新鲜：不再请求接口。超过 3 天的缓存不再使用。
// 只用 Foundation。

/// 可以存盘的一页结果（VODPage 本身不是 Codable）
struct VODCachedPage: Codable {
    var items: [VODItem]
    var page: Int
    var pageCount: Int
    var total: Int
    var categories: [VODCategory]
    /// 2.5.0：type 4 筛选（旧缓存没有这个字段）
    var filters: [String: [VODFilter]]?

    init(_ p: VODPage) {
        items = p.items
        page = p.page
        pageCount = p.pageCount
        total = p.total
        categories = p.categories
        filters = p.filters.isEmpty ? nil : p.filters
    }

    var vodPage: VODPage {
        var p = VODPage()
        p.items = items
        p.page = page
        p.pageCount = pageCount
        p.total = total
        p.categories = categories
        p.filters = filters ?? [:]
        return p
    }
}

actor VODPageCache {
    static let shared = VODPageCache()
    /// 新鲜期：这段时间内直接用缓存，不请求
    static let ttl: TimeInterval = 30 * 60
    /// 最长保留：超过就当没有
    static let maxAge: TimeInterval = 3 * 24 * 3600

    private struct Entry {
        var saved: Date
        var page: VODCachedPage
    }

    private var mem: [String: Entry] = [:]
    private var order: [String] = []
    private let memLimit = 80

    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("vod-pages")
    }

    init() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    }

    static func diskSize() -> Int64 { CacheSize.folder(folder) }

    /// 文件名：键的 FNV-1a 哈希
    private static func fileName(_ key: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16) + ".json"
    }

    private struct Disk: Codable {
        var saved: Date
        var key: String
        var page: VODCachedPage
    }

    /// 取缓存：页面 + 已经存了多少秒。没有或太旧返回 nil
    func get(_ key: String) -> (page: VODPage, age: TimeInterval)? {
        if let e = mem[key] {
            let age = Date().timeIntervalSince(e.saved)
            if age < Self.maxAge { return (e.page.vodPage, age) }
        }
        let f = Self.folder.appendingPathComponent(Self.fileName(key))
        guard let d = try? Data(contentsOf: f), let x = try? JSONDecoder().decode(Disk.self, from: d), x.key == key else { return nil }
        let age = Date().timeIntervalSince(x.saved)
        guard age < Self.maxAge else { return nil }
        remember(key, Entry(saved: x.saved, page: x.page))
        return (x.page.vodPage, age)
    }

    func put(_ key: String, _ p: VODPage) {
        let e = Entry(saved: Date(), page: VODCachedPage(p))
        remember(key, e)
        let f = Self.folder.appendingPathComponent(Self.fileName(key))
        if let d = try? JSONEncoder().encode(Disk(saved: e.saved, key: key, page: e.page)) {
            try? d.write(to: f, options: .atomic)
        }
    }

    func clear() {
        mem.removeAll()
        order.removeAll()
        CacheSize.clear(Self.folder)
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    }

    private func remember(_ key: String, _ e: Entry) {
        if mem[key] == nil { order.append(key) }
        mem[key] = e
        while order.count > memLimit {
            let k = order.removeFirst()
            mem[k] = nil
        }
    }

    // MARK: 键

    static func listKey(_ s: VODSource, type: String?, page: Int, filters: [String: String] = [:]) -> String {
        let f = VODFilter.json(filters)
        return "L|\(s.id.uuidString)|\(s.api)|\(s.ext)|\(type ?? "")|\(page)" + (f.isEmpty ? "" : "|" + f)
    }
    static func classKey(_ s: VODSource) -> String { "C|\(s.id.uuidString)|\(s.api)|\(s.ext)" }
    static func detailKey(_ s: VODSource, id: String) -> String { "D|\(s.id.uuidString)|\(s.api)|\(s.ext)|\(id)" }
}
