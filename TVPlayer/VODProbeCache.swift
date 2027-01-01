import Foundation

/// 2.6.7 检测优化：探测结果缓存 + 死站负缓存 + 中转优先标记 + 轻探测嗅探 + 中转 IP 排序。
/// 全部纯 Foundation，可在 Linux 上编译测试；持久化到 UserDefaults（与 VODHostMemo 同款做法）。
/// 键：调用方传 CMSAPI.dedupeKey（同站变体共用一条记录，与一键检测去重口径一致）；
/// 中转优先标记按主机名（小写）记，因为它是整条主机的网络属性，不是某一条接口地址的属性。
enum VODProbeCache {
    /// 好结果有效期：12 小时
    static let goodTTL: TimeInterval = 12 * 3600
    /// 死站负缓存：1 小时内跳过探测（太长会让刚开 VPN 的用户等不到刷新）
    static let deadTTL: TimeInterval = 1 * 3600
    /// 中转优先标记有效期：24 小时（过期后重新试一次直连）
    static let relayFirstTTL: TimeInterval = 24 * 3600

    struct Entry: Codable, Equatable {
        var ok: Bool
        var ms: Int
        var message: String
        var at: Date
    }

    /// TTL 判定（纯函数，可单测）：好结果 goodTTL，失败结果 deadTTL。
    static func isFresh(_ e: Entry, now: Date = Date()) -> Bool {
        now.timeIntervalSince(e.at) < (e.ok ? goodTTL : deadTTL)
    }

    /// 轻探测嗅探：前 4KB 是不是采集站接口该回的样子。
    /// 通过：含 CMS 标记（"class" / "list" / "code":1 / "total" / <rss / <?xml）；
    /// 拒绝：HTML（挑战页/错误页都长这样）、空、其他未知内容。
    /// 注意：这只是存活嗅探，不是完整校验——`{"code":404}` 这种 JSON 错误体也可能含 "code"，
    /// 所以要求至少含 "class" / "list" / "total" / <rss / <?xml 其中之一，光有 "code" 不算。
    static func looksLikeCMS(_ prefix: Data) -> Bool {
        guard !prefix.isEmpty else { return false }
        guard let s = String(data: prefix.prefix(4096), encoding: .utf8) else { return false }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        let low = t.lowercased()
        if low.hasPrefix("<html") || low.hasPrefix("<!doctype html") || low.hasPrefix("<head") { return false }
        if low.contains("<rss") || low.contains("<?xml") { return true }
        if low.contains("\"class\"") || low.contains("\"list\"") || low.contains("\"total\"") { return true }
        return false
    }

    /// 中转 IP 排序（纯函数，可单测）：最近失败过的 IP 沉底，原顺序保持稳定；
    /// 不硬编码删任何 IP——边缘 IP 会变，只调优先级。
    static func orderIPs(_ ips: [String], penalized: Set<String>) -> [String] {
        let good = ips.filter { !penalized.contains($0) }
        let bad = ips.filter { penalized.contains($0) }
        return good + bad
    }

    /// 持久化存取（线程安全；UserDefaults 键与 VODHostMemo 同款做法）。
    final class Store: @unchecked Sendable {
        static let shared = Store()
        private let lock = NSLock()
        private let cacheKey = "vodProbeCache"
        private let relayKey = "vodRelayFirst"
        private var entries: [String: Entry] = [:]
        private var relayFirst: [String: Date] = [:]
        private var loaded = false

        private func load() {
            if loaded { return }
            loaded = true
            let ud = UserDefaults.standard
            if let d = ud.data(forKey: cacheKey),
               let m = try? JSONDecoder().decode([String: Entry].self, from: d) { entries = m }
            if let d = ud.data(forKey: relayKey),
               let m = try? JSONDecoder().decode([String: Date].self, from: d) { relayFirst = m }
        }
        private func saveEntries() {
            if let d = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(d, forKey: cacheKey) }
        }
        private func saveRelay() {
            if let d = try? JSONEncoder().encode(relayFirst) { UserDefaults.standard.set(d, forKey: relayKey) }
        }

        /// 未过期才返回；过期条目顺手清掉。
        func cachedEntry(forKey key: String, now: Date = Date()) -> Entry? {
            lock.lock(); defer { lock.unlock() }
            load()
            guard let e = entries[key] else { return nil }
            if !VODProbeCache.isFresh(e, now: now) { entries[key] = nil; saveEntries(); return nil }
            return e
        }

        func store(forKey key: String, ok: Bool, ms: Int, message: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            entries[key] = Entry(ok: ok, ms: ms, message: message, at: now)
            saveEntries()
        }

        /// 该主机是否标记为“直连失败过，下次直接走中转”（未过期才算）。
        func isRelayFirst(_ host: String, now: Date = Date()) -> Bool {
            lock.lock(); defer { lock.unlock() }
            load()
            guard let t = relayFirst[host.lowercased()] else { return false }
            if now.timeIntervalSince(t) >= VODProbeCache.relayFirstTTL {
                relayFirst[host.lowercased()] = nil; saveRelay(); return false
            }
            return true
        }

        func markRelayFirst(_ host: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            relayFirst[host.lowercased()] = now
            saveRelay()
        }

        func clearRelayFirst(_ host: String) {
            lock.lock(); defer { lock.unlock() }
            load()
            if relayFirst.removeValue(forKey: host.lowercased()) != nil { saveRelay() }
        }

        /// 测试 / 设置里清空用。
        func clearAll() {
            lock.lock(); defer { lock.unlock() }
            load()
            entries.removeAll(); relayFirst.removeAll()
            saveEntries(); saveRelay()
        }
    }
}
