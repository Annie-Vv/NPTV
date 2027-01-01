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
    /// 2.6.8：延迟有效期 1 小时（可用性仍按好结果 12h / 死站 1h 记，见 isFresh）
    static let latencyTTL: TimeInterval = 1 * 3600
    /// 2.6.8：排序用的延迟封顶（抄 tvbox-lan LATENCY_CAP_MS）
    static let latencyCap = 8000

    struct Entry: Codable, Equatable {
        var ok: Bool
        /// 历史字段：旧版流水线累计总耗时（2.6.7 的毒数据）。2.6.8 起不再写入真实延迟，
        /// 只保留作兼容；真实延迟看 ttfbMs。旧条目在 load() 时清零。
        var ms: Int
        var message: String
        var at: Date
        /// 2.6.8：赢下探测的那条路（direct / alt / doh / relay / web）
        var route: String = ""
        /// 2.6.8：暖连接等待首字节 3 次中位数（毫秒）；nil = 未测到暖样本
        var ttfbMs: Int? = nil
        /// 2.6.8：暖样本数（0–3）
        var samples: Int = 0
        /// 2.6.8：延迟测量时间（与可用性写入时间 at 分开）
        var measuredAt: Date? = nil
    }

    /// TTL 判定（纯函数，可单测）：好结果 goodTTL，失败结果 deadTTL。
    static func isFresh(_ e: Entry, now: Date = Date()) -> Bool {
        now.timeIntervalSince(e.at) < (e.ok ? goodTTL : deadTTL)
    }

    /// 2.6.8：延迟是否过期（纯函数，可单测）：无暖样本、或测量超过 1 小时都算过期。
    /// 可用性（ok）不受它影响，仍按 isFresh 的 12h/1h 走。
    static func isLatencyStale(_ e: Entry, now: Date = Date()) -> Bool {
        guard let t = e.ttfbMs else { return true }
        _ = t
        let at = e.measuredAt ?? e.at
        return now.timeIntervalSince(at) >= latencyTTL
    }

    /// 2.6.8：路标排序分档（纯函数，可单测）：不许跨路比较——直连组在前，
    /// 备用、DoH、中转、网页依次在后；未知路排最后。
    static func sortRank(route: String) -> Int {
        switch route {
        case "direct": return 0
        case "alt": return 1
        case "doh": return 2
        case "relay": return 3
        case "web": return 4
        default: return 5
        }
    }

    /// 2.6.8：路标中文（徽标用）
    static func routeLabel(_ route: String) -> String {
        switch route {
        case "direct": return "直连"
        case "alt": return "备用"
        case "doh": return "DoH"
        case "relay": return "中转"
        case "web": return "网页"
        default: return ""
        }
    }

    /// 2.6.8：按源持久化的播放健康（与探测 Entry 同款 UserDefaults 持久化，
    /// 键与现有 CMSAPI.dedupeKey 对齐；同站变体共用）。
    struct Health: Codable, Equatable {
        /// 加权播放成功（每次成功 +5）
        var success: Double = 0
        /// 加权播放失败（每次失败 +1；探测失败不计）
        var failure: Double = 0
        /// 连续播放失败次数（成功清零；≥3 判坏）
        var playFails: Int = 0
        var lastPlayOK: Date? = nil
        var lastPlayFail: Date? = nil
    }

    /// 2.6.8：健康分（纯函数，可单测；抄 tvbox-lan 公式）：
    /// 60 × (加权成功 − 加权失败) / (加权成功 + 加权失败 + 4.0)
    /// − 截断后延迟惩罚（毫秒 / 1000）+ 24 小时内播成功过 +18。
    /// 无样本时分母 +4 让一次失败只扣有限分；无延迟时按 8000ms 封顶惩罚。
    static func healthScore(success: Double, failure: Double, latencyMs: Int?, lastPlayOK: Date?, now: Date = Date()) -> Double {
        let capped = latencyMs.map { min($0, latencyCap) } ?? latencyCap
        let base = 60 * (success - failure) / (success + failure + 4)
        let penalty = Double(capped) / 1000.0
        let bonus: Double = (lastPlayOK.map { now.timeIntervalSince($0) < 24 * 3600 } ?? false) ? 18 : 0
        return base - penalty + bonus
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
        /// 2.6.8：播放健康分（播放成功/失败记账）
        private let healthKey = "vodProbeHealth"
        private var entries: [String: Entry] = [:]
        private var relayFirst: [String: Date] = [:]
        private var health: [String: Health] = [:]
        private var loaded = false

        private func load() {
            if loaded { return }
            loaded = true
            let ud = UserDefaults.standard
            if let d = ud.data(forKey: cacheKey),
               let m = try? JSONDecoder().decode([String: Entry].self, from: d) { entries = m }
            if let d = ud.data(forKey: relayKey),
               let m = try? JSONDecoder().decode([String: Date].self, from: d) { relayFirst = m }
            if let d = ud.data(forKey: healthKey),
               let m = try? JSONDecoder().decode([String: Health].self, from: d) { health = m }
            // 2.6.8 迁移：旧版 Entry 没有 measuredAt，ms 是流水线累计总耗时
            // （如 46408ms 这种毒数据），不能再当延迟用——只保留可用性，延迟清零，
            // 下次探测重新量。只迁移一次（写回后 measuredAt 非空）。
            var migrated = false
            for (k, var e) in entries where e.measuredAt == nil {
                e.ms = 0; e.ttfbMs = nil; e.samples = 0; e.route = ""
                entries[k] = e; migrated = true
            }
            if migrated { saveEntries() }
        }
        private func saveEntries() {
            if let d = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(d, forKey: cacheKey) }
        }
        private func saveRelay() {
            if let d = try? JSONEncoder().encode(relayFirst) { UserDefaults.standard.set(d, forKey: relayKey) }
        }
        private func saveHealth() {
            if let d = try? JSONEncoder().encode(health) { UserDefaults.standard.set(d, forKey: healthKey) }
        }

        /// 未过期才返回；过期条目顺手清掉。
        func cachedEntry(forKey key: String, now: Date = Date()) -> Entry? {
            lock.lock(); defer { lock.unlock() }
            load()
            guard let e = entries[key] else { return nil }
            if !VODProbeCache.isFresh(e, now: now) { entries[key] = nil; saveEntries(); return nil }
            return e
        }

        /// 2.6.8：只读不删（供刷新决策用；过期与否由调用方按 isFresh 判断）。
        func peekEntry(forKey key: String) -> Entry? {
            lock.lock(); defer { lock.unlock() }
            load()
            return entries[key]
        }

        func store(forKey key: String, ok: Bool, ms: Int, message: String, now: Date = Date(),
                   route: String = "", ttfbMs: Int? = nil, samples: Int = 0, measuredAt: Date? = nil) {
            lock.lock(); defer { lock.unlock() }
            load()
            // 2.6.8：ms 字段只作兼容保留（旧版流水线总耗时已废弃）；真实延迟是 ttfbMs。
            entries[key] = Entry(ok: ok, ms: ttfbMs ?? 0, message: message, at: now,
                                 route: route, ttfbMs: ttfbMs, samples: samples, measuredAt: measuredAt)
            saveEntries()
        }

        /// 2.6.8：播放成功记账（权重 5；调用方按每集去重后才调）。
        func recordPlaySuccess(forKey key: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            var h = health[key] ?? Health()
            h.success += 5; h.lastPlayOK = now; h.playFails = 0
            health[key] = h; saveHealth()
        }

        /// 2.6.8：播放失败记账（权重 1；调用方按每集去重后才调；探测失败不走这里）。
        func recordPlayFailure(forKey key: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            var h = health[key] ?? Health()
            h.failure += 1; h.lastPlayFail = now; h.playFails += 1
            health[key] = h; saveHealth()
        }

        /// 2.6.8：该源的健康分（延迟惩罚用缓存里的暖 TTFB；无延迟按 8000ms 封顶）。
        func score(forKey key: String, now: Date = Date()) -> Double {
            lock.lock(); defer { lock.unlock() }
            load()
            let h = health[key] ?? Health()
            let lat = entries[key]?.ttfbMs
            return VODProbeCache.healthScore(success: h.success, failure: h.failure,
                                             latencyMs: lat, lastPlayOK: h.lastPlayOK, now: now)
        }

        /// 2.6.8：连续 3 次播放失败且健康分 < 0 才判坏（单次失败不判死刑）。
        func isBad(forKey key: String, now: Date = Date()) -> Bool {
            lock.lock(); defer { lock.unlock() }
            load()
            guard let h = health[key], h.playFails >= 3 else { return false }
            let lat = entries[key]?.ttfbMs
            return VODProbeCache.healthScore(success: h.success, failure: h.failure,
                                             latencyMs: lat, lastPlayOK: h.lastPlayOK, now: now) < 0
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
            entries.removeAll(); relayFirst.removeAll(); health.removeAll()
            saveEntries(); saveRelay(); saveHealth()
        }
    }
}
