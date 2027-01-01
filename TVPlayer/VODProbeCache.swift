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
    /// 2.6.10：上次通的 IP 记忆有效期 24 小时（过期后重新按解析顺序试；IP 会变，不钉死）。
    static let goodIPTTL: TimeInterval = 24 * 3600

    /// 2.6.10：某 host 上次直连通的 IP（hosts 映射形态，见 GitHub 借鉴报告 §二-15）：
    /// 钉 IP 但保 SNI/Host 用原域名，证书按域名校验（§一-4 doh_pin）。
    struct GoodIPEntry: Codable, Equatable {
        var ip: String
        var at: Date
    }
    /// 2.6.9：浏览取数总预算（秒）：直连 + 备用 + DoH + 网页 + 中转五腿合计上限。
    /// 每腿另有自己的短时限；总预算是防止某腿无视时限的安全网（WKWebView 这类）。
    static let browseBudget: TimeInterval = 20
    /// 2.6.9：浏览写回的证据维度（tvbox-lan dims 模型：search 权重 1、detail 权重 2、play 权重 5）。
    enum BrowseKind { case search, detail }

    /// 2.6.9：直连腿时限（秒）按健康分分档（分档点抄 tvbox-lan 阈值 ±20）：
    /// 分高（≥20，有播放成功或延迟很低）给足 5 秒；分中给 3.5 秒；
    /// 分低（≤ -20，多次失败）只给 2.5 秒就走下一腿——直连已死时不浪费等待。
    /// 无样本时健康分 -8（平滑 +4、无延迟按 8000 惩罚），落中档 3.5 秒。
    static func directLegTimeout(score: Double) -> TimeInterval {
        if score >= 20 { return 5 }
        if score > -20 { return 3.5 }
        return 2.5
    }

    /// 2.6.9：网络类失败（熔断器/直连失败记账只认这些；服务器有回包的
    /// HTTP/HTML/空内容不算——那是内容问题，不是连不上）。
    /// 2.6.10：“无法发起请求”是 URLSession -1000 的新文案（见 VODService.getUnshared）：
    /// 请求在联网前就被系统拒绝（本机解析/发起环节出问题），URL 本身经实测是干净的，
    /// 不是“错误的URL”——同一个 host 连着 -1000 就是直连走不通，熔断器要记账。
    static func isNetworkFailureMessage(_ msg: String) -> Bool {
        msg == "timeout" || msg == "tls"
            || msg.contains("未能连接") || msg.contains("无法连接")
            || msg.contains("中断") || msg.contains("未能找到")
            || msg.contains("无法发起请求")
    }

    /// 2.6.9 Single-Flight key：完整归一化 URL（含 query——go-chi/stampede 只哈希 path
    /// 会串结果，是反面教训）+ Range 标记 + UA + 请求头指纹（头不同 = 不同请求，不共享）。
    /// 归一化只靠 URL 自身的 scheme/host 小写——绝不先 parse 再 encode（query 原样进 key）。
    static func flightKey(url: URL, range: Bool, ua: String, headers: [String: String]) -> String {
        var k = url.absoluteString
        if range { k += "|range" }
        k += "|ua=" + ua
        if !headers.isEmpty {
            k += "|h=" + headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        }
        return k
    }

    /// DoH 单端点查询结果（供 VODDoH.query() 用；Status 语义见 RFC 8484 JSON API）：
    /// .ips = 拿到记录（type 1 = A，type 28 = AAAA）；.noSuchDomain = 端点明确回答域名不存在
    /// （Status 3 NXDOMAIN，或 Status 0 但无记录 = NODATA，对直连等于死域名）；.unreachable =
    /// 请求失败/超时/非 200 或其他 Status（端点本身不可达，不是域名问题——这时要回落系统解析，不能判域名死刑）。
    enum DoHOutcome: Equatable {
        case ips([String])
        case noSuchDomain
        case unreachable
    }

    /// 2.6.10：type 缺省 1（A 记录，老调用不动）；28 = AAAA 记录。
    /// 有记录永远赢；Status 3 或 Status 0 且无记录 = 死域名；其他 = 端点不可达。
    static func classifyDoH(status: Int?, answers: [[String: Any]], type: Int = 1) -> DoHOutcome {
        guard let status else { return .unreachable }
        let ips = answers.compactMap { a -> String? in
            guard (a["type"] as? Int) == type, let ip = a["data"] as? String else { return nil }
            if type == 28 { return isIPv6(ip) ? ip : nil }
            return isIPv4(ip) ? ip : nil
        }
        if !ips.isEmpty { return .ips(ips) }
        if status == 3 || status == 0 { return .noSuchDomain }
        return .unreachable
    }

    private static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { p in Int(p).map { (0...255).contains($0) } ?? false }
    }

    /// 2.6.10：纯 Swift 的 IPv6 文本校验（不用 inet_pton，保持 Linux 可测）：
    /// 允许 "::" 压缩与内嵌 IPv4（如 ::ffff:1.2.3.4）；每段 1–4 位十六进制。
    static func isIPv6(_ s: String) -> Bool {
        if s.isEmpty || s.contains(" ") { return false }
        let hasDoubleColon = s.contains("::")
        // "::" 只能出现一次；":::" 非法
        if hasDoubleColon {
            if s.components(separatedBy: "::").count != 2 || s.contains(":::") { return false }
        }
        var groups = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        // 内嵌 IPv4 占两段
        var embeddedV4 = false
        if let last = groups.last, last.contains("."), isIPv4(last) {
            embeddedV4 = true
            groups.removeLast()
        } else if groups.contains(where: { $0.contains(".") }) {
            return false
        }
        if hasDoubleColon {
            // 压缩后显式段数 < 8（"::" 本身 = 全零地址，段数为 0 也合法）
            let explicit = groups.filter { !$0.isEmpty }.count + (embeddedV4 ? 2 : 0)
            if explicit >= 8 { return false }
        } else {
            let total = groups.count + (embeddedV4 ? 2 : 0)
            if total != 8 { return false }
        }
        return groups.allSatisfy { g in
            g.isEmpty || (g.count <= 4 && g.allSatisfy { $0.isHexDigit })
        }
    }

    /// 2.6.10：Happy Eyeballs 交错（RFC 8305 形状）：v6 在前、v6/v4 轮流，
    /// 先通者胜——同一域名不同 IP 通断不同（用户已验证：104.21.37.94 通、
    /// 172.67.206.218 不通），v6 封锁又常只针对 v4。
    static func interleaveIPs(v6: [String], v4: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < v6.count || i < v4.count {
            if i < v6.count { out.append(v6[i]) }
            if i < v4.count { out.append(v4[i]) }
            i += 1
        }
        return out
    }

    /// 2.6.10：上次通的 IP 提到队首（下次优先用；不在名单里不动）。
    static func orderWithGoodIP(_ ips: [String], goodIP: String?) -> [String] {
        guard let good = goodIP, let idx = ips.firstIndex(of: good), idx != 0 else { return ips }
        var out = ips
        out.remove(at: idx)
        out.insert(good, at: 0)
        return out
    }

    /// 2.6.9 熔断器状态（sony gobreaker 三态，纯数据，可单测；持久化到 UserDefaults，
    /// App 重启也不失忆——否则每重启一次死 IP 又要重新拨 3 次才跳闸）。
    struct BreakerState: Codable, Equatable {
        /// 连续失败次数（成功清零）
        var consecutiveFailures: Int = 0
        /// 跳闸时间（nil = 闭合）；跳闸后 openSeconds 内一次也不拨
        var openedAt: Date? = nil
        /// 半开试探进行中（到期后只放 1 个试探，其他调用直接拒绝）
        var probeInFlight: Bool = false
    }

    enum CircuitBreaker {
        /// 连续失败满这个次数跳闸（gobreaker 默认 6；NPTV 按现有节奏取 3，
        /// 与 isBad 的“连续 3 次播放失败判坏”同档）
        static let tripFailures = 3
        /// 直连熔断打开时长：10 分钟（现有 relayIPFailures / backupDeadUntil 的量级）
        static let hostOpenSeconds: TimeInterval = 600
        /// 中转 IP 熔断打开时长：1 小时（现有“3 次超时退避 1 小时”的量级）
        static let relayOpenSeconds: TimeInterval = 3600

        /// 纯函数：当前状态能不能拨？返回 (allow, probe)。
        /// 闭合 → 能拨；打开未到期 → 不能拨；打开已到期且无试探在途 → 能拨（这次就是唯一的半开试探）。
        static func allows(_ s: BreakerState, openSeconds: TimeInterval, now: Date = Date()) -> (allow: Bool, probe: Bool) {
            guard let opened = s.openedAt else { return (true, false) }
            if now.timeIntervalSince(opened) < openSeconds { return (false, false) }
            if s.probeInFlight { return (false, false) }
            return (true, true)
        }

        /// 纯函数：成功 → 闭合（失败计数、跳闸时间、试探标记全清）。
        static func onSuccess(_ s: BreakerState) -> BreakerState { BreakerState() }

        /// 纯函数：失败 → 连续失败 +1；满阈值跳闸（记跳闸时间）；试探标记清除（这次试探已出结果）。
        static func onFailure(_ s: BreakerState, tripFailures: Int = tripFailures, now: Date = Date()) -> BreakerState {
            var x = s
            x.consecutiveFailures += 1
            x.probeInFlight = false
            if x.consecutiveFailures >= tripFailures { x.openedAt = now }
            return x
        }
    }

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
        /// 2.6.9：浏览/搜索证据原始计数（tvbox-lan dims 模型；权重在 totals() 里乘：
        /// search 权重 1、detail 权重 2；play 仍记在 success/failure 里，每次成功 +5、失败 +1）。
        var searchOK: Double = 0
        var searchFail: Double = 0
        var detailOK: Double = 0
        var detailFail: Double = 0
    }

    /// 2.6.9：健康分用的加权合计（纯函数，可单测；tvbox-lan WEIGHTS search 1 / detail 2 / play 5）。
    static func totals(_ h: Health) -> (success: Double, failure: Double) {
        (h.success + h.searchOK * 1 + h.detailOK * 2,
         h.failure + h.searchFail * 1 + h.detailFail * 2)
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
        /// 2.6.9：熔断器状态（每 host 直连一个，每 relay IP 一个；持久化，重启不失忆）
        private let hostBreakerKey = "vodBreakerHosts"
        private let relayBreakerKey = "vodBreakerRelayIPs"
        /// 2.6.10：上次通的 IP（每 host 一个；持久化，重启不失忆）
        private let goodIPKey = "vodGoodIP"
        private var entries: [String: Entry] = [:]
        private var relayFirst: [String: Date] = [:]
        private var health: [String: Health] = [:]
        private var hostBreakers: [String: BreakerState] = [:]
        private var relayBreakers: [String: BreakerState] = [:]
        private var goodIPs: [String: GoodIPEntry] = [:]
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
            if let d = ud.data(forKey: hostBreakerKey),
               let m = try? JSONDecoder().decode([String: BreakerState].self, from: d) { hostBreakers = m }
            if let d = ud.data(forKey: relayBreakerKey),
               let m = try? JSONDecoder().decode([String: BreakerState].self, from: d) { relayBreakers = m }
            if let d = ud.data(forKey: goodIPKey),
               let m = try? JSONDecoder().decode([String: GoodIPEntry].self, from: d) { goodIPs = m }
            // 2.6.8 迁移：旧版 Entry 没有 measuredAt，ms 是流水线累计总耗时
            // （如 46408ms 这种毒数据），不能再当延迟用——只保留可用性，延迟清零，
            // 下次探测重新量。只迁移一次（写回后 measuredAt 非空）。
            // 2.6.9：只迁 ms != 0 的（毒数据一定非零）；recordBrowse 新建的无延迟条目
            // （ms == 0、measuredAt == nil、route 是刚写回的赢家路）不能被清掉 route。
            var migrated = false
            for (k, var e) in entries where e.measuredAt == nil && e.ms != 0 {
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
        private func saveHostBreakers() {
            if let d = try? JSONEncoder().encode(hostBreakers) { UserDefaults.standard.set(d, forKey: hostBreakerKey) }
        }
        private func saveRelayBreakers() {
            if let d = try? JSONEncoder().encode(relayBreakers) { UserDefaults.standard.set(d, forKey: relayBreakerKey) }
        }
        private func saveGoodIPs() {
            if let d = try? JSONEncoder().encode(goodIPs) { UserDefaults.standard.set(d, forKey: goodIPKey) }
        }

        /// 2.6.10：上次通的 IP（未过期才返回；过期顺手清掉）。host 小写归一。
        func goodIP(forHost host: String, now: Date = Date()) -> String? {
            lock.lock(); defer { lock.unlock() }
            load()
            guard let e = goodIPs[host.lowercased()] else { return nil }
            if now.timeIntervalSince(e.at) > VODProbeCache.goodIPTTL { goodIPs[host.lowercased()] = nil; saveGoodIPs(); return nil }
            return e.ip
        }

        /// 2.6.10：记下这次通的 IP（下次优先拨它；只记直连赢家，不记中转 IP）。
        func recordGoodIP(host: String, ip: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            goodIPs[host.lowercased()] = GoodIPEntry(ip: ip, at: now)
            saveGoodIPs()
        }

        /// 2.6.10：记下的 IP 又不通了就清掉（下次重新按解析顺序试，不钉死 IP）。
        func clearGoodIP(host: String) {
            lock.lock(); defer { lock.unlock() }
            load()
            goodIPs[host.lowercased()] = nil
            saveGoodIPs()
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

        /// 2.6.9：浏览/搜索/详情写回（tvbox-lan dims 模型 + FongMi NetCache 失败保旧值）：
        /// 成功 → 合并进同一条 Entry（ok=true、at=now、route=赢下的路；已有的暖 TTFB/样本/
        /// 测量时间原样保留——浏览没有暖样本，绝不能用 nil 覆盖检测量到的延迟；更绝不写
        /// 浏览墙钟总耗时）+ 按 kind 记一维成功证据；失败 → 只记一维失败证据，Entry 一个字
        /// 不动（旧值由 latencyTTL 与 stale 展示处理，失败不污染缓存）。检测面板读同一份，
        /// 不再出现“浏览刚救回、检测还显示超时”。
        func recordBrowse(forKey key: String, ok: Bool, route: String, kind: BrowseKind, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            var h = health[key] ?? Health()
            if ok {
                var e = entries[key] ?? Entry(ok: true, ms: 0, message: "", at: now)
                e.ok = true; e.at = now
                if !route.isEmpty { e.route = route }
                entries[key] = e
                saveEntries()
                switch kind {
                case .search: h.searchOK += 1
                case .detail: h.detailOK += 1
                }
            } else {
                switch kind {
                case .search: h.searchFail += 1
                case .detail: h.detailFail += 1
                }
            }
            health[key] = h; saveHealth()
        }

        /// 2.6.9：该源的健康分（延迟惩罚用缓存里的暖 TTFB；无延迟按 8000ms 封顶；
        /// 成功/失败合计含三维证据：播放权重 5、搜索 1、详情 2）。
        func score(forKey key: String, now: Date = Date()) -> Double {
            lock.lock(); defer { lock.unlock() }
            load()
            let h = health[key] ?? Health()
            let lat = entries[key]?.ttfbMs
            let t = VODProbeCache.totals(h)
            return VODProbeCache.healthScore(success: t.success, failure: t.failure,
                                             latencyMs: lat, lastPlayOK: h.lastPlayOK, now: now)
        }

        /// 2.6.8：连续 3 次播放失败且健康分 < 0 才判坏（单次失败不判死刑）。
        func isBad(forKey key: String, now: Date = Date()) -> Bool {
            lock.lock(); defer { lock.unlock() }
            load()
            guard let h = health[key], h.playFails >= 3 else { return false }
            let lat = entries[key]?.ttfbMs
            let t = VODProbeCache.totals(h)
            return VODProbeCache.healthScore(success: t.success, failure: t.failure,
                                             latencyMs: lat, lastPlayOK: h.lastPlayOK, now: now) < 0
        }

        // MARK: 2.6.9 熔断器（每 host 直连一个，每 relay IP 一个；状态持久化）

        /// 直连腿能不能拨？闭合 → 能；打开未到期 → 不能；打开已到期 → 只放 1 个半开试探
        /// （本次调用拿到试探权并记下，其他调用直接拒绝——原子操作，锁内完成）。
        /// 注意：跳过不计失败（腿没跑，不延长跳闸）；半开试探的结果由 recordDirectSuccess/Failure 结算。
        func directAllowed(host: String, now: Date = Date()) -> Bool {
            lock.lock(); defer { lock.unlock() }
            load()
            let k = host.lowercased()
            var s = hostBreakers[k] ?? BreakerState()
            let r = CircuitBreaker.allows(s, openSeconds: CircuitBreaker.hostOpenSeconds, now: now)
            if r.probe {
                s.probeInFlight = true
                hostBreakers[k] = s; saveHostBreakers()
            }
            return r.allow
        }

        /// 直连腿成功 → 熔断器闭合（失败计数、跳闸时间、试探标记全清）。
        func recordDirectSuccess(host: String) {
            lock.lock(); defer { lock.unlock() }
            load()
            if hostBreakers.removeValue(forKey: host.lowercased()) != nil { saveHostBreakers() }
        }

        /// 直连腿网络类失败 → 连续失败 +1；满 3 次跳闸（10 分钟内一次也不拨）。
        /// 只认网络类失败（调用方先过 isNetworkFailureMessage）；HTTP/HTML/空内容不记。
        func recordDirectFailure(host: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            let k = host.lowercased()
            hostBreakers[k] = CircuitBreaker.onFailure(hostBreakers[k] ?? BreakerState(), now: now)
            saveHostBreakers()
        }

        /// 中转 IP 列表里现在能拨的（闭合的 + 至多 1 个半开试探），保持原顺序；
        /// 全在熔断中时返回空——调用方不要拨任何 IP，改走 URLSession 通道。
        func relayIPsAllowed(_ ips: [String], now: Date = Date()) -> [String] {
            lock.lock(); defer { lock.unlock() }
            load()
            var out: [String] = []
            var changed = false
            for ip in ips {
                var s = relayBreakers[ip] ?? BreakerState()
                let r = CircuitBreaker.allows(s, openSeconds: CircuitBreaker.relayOpenSeconds, now: now)
                if r.allow {
                    if r.probe { s.probeInFlight = true; relayBreakers[ip] = s; changed = true }
                    out.append(ip)
                }
            }
            if changed { saveRelayBreakers() }
            return out
        }

        /// 中转 IP 成功 → 熔断器闭合。
        func recordRelayIPSuccess(_ ip: String) {
            lock.lock(); defer { lock.unlock() }
            load()
            if relayBreakers.removeValue(forKey: ip) != nil { saveRelayBreakers() }
        }

        /// 中转 IP 失败 → 连续失败 +1；满 3 次跳闸（1 小时内一次也不拨）。
        func recordRelayIPFailure(_ ip: String, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            load()
            relayBreakers[ip] = CircuitBreaker.onFailure(relayBreakers[ip] ?? BreakerState(), now: now)
            saveRelayBreakers()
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
            hostBreakers.removeAll(); relayBreakers.removeAll()
            saveEntries(); saveRelay(); saveHealth(); saveHostBreakers(); saveRelayBreakers()
        }
    }
}
