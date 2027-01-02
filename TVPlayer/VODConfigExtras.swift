import Foundation

// 2.5.0：TVBox 配置订阅（V6）+ 配置根级 flags / ads / hosts / doh（V5）。
// 只用 Foundation（Linux 上可单独编译测试）。

// MARK: 配置订阅

/// 导入过的 TVBox 配置地址：启动时 / 每 12 小时自动重新下载解析，增删改来自这个配置的影视源
struct VODConfigSubscription: Codable, Identifiable, Hashable {
    var id = UUID()
    /// 配置地址（可带 ;pk;密钥）；粘贴内容导入的为空（不能同步，只记录它带来的 flags/ads/hosts/doh）
    var url: String
    var name: String
    var lastSync: Date?
    var autoSync = true
    var importParses = true
    var importLives = false
    var lastError = ""
    var sourceCount = 0
    // 这个配置带来的根级设置（所有订阅取并集后生效）
    var flags: [String] = []
    var adHosts: [String] = []
    var hosts: [String] = []
    var doh: [VODDoHServer] = []

    init(id: UUID = UUID(), url: String, name: String) {
        self.id = id; self.url = url; self.name = name
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        lastSync = try? c.decode(Date.self, forKey: .lastSync)
        autoSync = (try? c.decode(Bool.self, forKey: .autoSync)) ?? true
        importParses = (try? c.decode(Bool.self, forKey: .importParses)) ?? true
        importLives = (try? c.decode(Bool.self, forKey: .importLives)) ?? false
        lastError = (try? c.decode(String.self, forKey: .lastError)) ?? ""
        sourceCount = (try? c.decode(Int.self, forKey: .sourceCount)) ?? 0
        flags = (try? c.decode([String].self, forKey: .flags)) ?? []
        adHosts = (try? c.decode([String].self, forKey: .adHosts)) ?? []
        hosts = (try? c.decode([String].self, forKey: .hosts)) ?? []
        doh = (try? c.decode([VODDoHServer].self, forKey: .doh)) ?? []
    }

    var canSync: Bool { url.lowercased().hasPrefix("http") }
    /// 12 小时自动同步一次
    static let interval: TimeInterval = 12 * 3600
    func due(now: Date = Date()) -> Bool {
        guard autoSync, canSync else { return false }
        guard let t = lastSync else { return true }
        return now.timeIntervalSince(t) >= Self.interval
    }

    mutating func absorb(_ r: TVBoxImport) {
        flags = r.flags; adHosts = r.adHosts; hosts = r.hosts; doh = r.doh
    }
}

/// 配置里的加密 DNS（{name, url, ips}）
struct VODDoHServer: Codable, Hashable {
    var name: String
    var url: String
    /// DoH 服务器自己的 IP（防它的域名也被污染；目前只记录）
    var ips: [String] = []
}

enum VODConfigMerge {
    struct Result: Equatable {
        var sources: [VODSource]
        var added = 0
        var updated = 0
        var removed = 0
    }

    static func key(_ s: VODSource) -> String { CMSAPI.normalize(s.api).lowercased() + "|" + s.ext }

    /// 同步：只动 configID 相同的源。
    /// - 配置里还有的：更新名称 / 格式 / 请求头 / playUrl / 分类 / changeable / quickSearch / timeout，
    ///   保留本机的 id、启用状态、搜索开关与「不支持搜索」标记、顺序
    /// - 配置里没有了的：删除
    /// - 新出现的：追加（手动添加过同一地址的不重复添加）
    static func merge(existing: [VODSource], incoming: [VODSource], configID: String) -> Result {
        var inc: [String: VODSource] = [:]
        var incOrder: [String] = []
        for s in incoming {
            let k = key(s)
            if inc[k] == nil { incOrder.append(k) }
            inc[k] = s
        }
        var out: [VODSource] = []
        var seen = Set<String>()
        var r = Result(sources: [])
        for e in existing {
            guard e.configID == configID else { out.append(e); continue }
            let k = key(e)
            guard let n = inc[k], !seen.contains(k) else { r.removed += 1; continue }
            seen.insert(k)
            var u = e
            u.name = n.name
            u.api = n.api
            u.format = n.format
            u.kind = n.kind
            u.ext = n.ext
            u.headers = n.headers
            u.playUrl = n.playUrl
            u.categories = n.categories
            u.changeable = n.changeable
            u.quickSearch = n.quickSearch
            u.timeout = n.timeout
            // 2.6.12（A5）：同步时也更新 filterable / playerType
            u.filterable = n.filterable
            u.playerType = n.playerType
            // 配置把站点改成不可搜索时跟着关；配置可搜索时保留用户 / 自动判断的结果
            if !n.searchable { u.searchable = false }
            if u != e { r.updated += 1 }
            out.append(u)
        }
        let manual = Set(existing.filter { $0.configID != configID }.map { key($0) })
        for k in incOrder where !seen.contains(k) && !manual.contains(k) {
            var n = inc[k]!
            n.configID = configID
            out.append(n)
            r.added += 1
        }
        r.sources = out
        return r
    }
}

// MARK: hosts 映射（"a=b"）

/// TVBox / FongMi hosts：["cache.xxx.com=1.2.3.4", "*.yyy.com=zzz.com"]
/// 等号右边是 IP：直接用这个 IP；是主机名：按它的 IP 连。连接时 SNI / Host 仍是原主机名（DoH-IP 通道实现）。
struct VODHostMap: Equatable {
    private(set) var exact: [String: String] = [:]
    private(set) var wild: [(String, String)] = []

    static func == (a: VODHostMap, b: VODHostMap) -> Bool {
        a.exact == b.exact && a.wild.map { $0.0 + "=" + $0.1 } == b.wild.map { $0.0 + "=" + $0.1 }
    }

    init(_ lines: [String] = []) {
        for l in lines {
            let t = l.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = t.firstIndex(of: "=") else { continue }
            let k = t[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let v = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces).lowercased()
            guard !k.isEmpty, !v.isEmpty, k != v else { continue }
            if k.hasPrefix("*.") { wild.append((String(k.dropFirst(2)), v)) }
            else if k == "*" { continue }
            else { exact[k] = v }
        }
    }

    var isEmpty: Bool { exact.isEmpty && wild.isEmpty }

    /// 主机名 → 映射目标（IP 或主机名）
    func lookup(_ host: String?) -> String? {
        guard let h = host?.lowercased(), !h.isEmpty else { return nil }
        if let v = exact[h] { return v }
        for (suffix, v) in wild where h == suffix || h.hasSuffix("." + suffix) { return v }
        return nil
    }

    static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { p in Int(p).map { (0...255).contains($0) && String($0) == p } ?? false }
    }
}

/// 运行时生效的配置根级设置（所有配置订阅取并集，存 UserDefaults，任意线程可读）
enum VODConfigExtras {
    static let flagsKey = "vodConfigFlags"
    /// W4 的 VODAdRules 读取（广告主机，命中即视为广告分片 / 广告地址）
    static let adHostsKey = "vodAdHosts"
    static let hostsKey = "vodHosts"
    static let dohKey = "vodDoHServers"

    private static let lock = NSLock()
    private static var cachedFlags: Set<String>?
    private static var cachedHosts: VODHostMap?
    private static var cachedDoH: [VODDoHServer]?
    private static var cachedAds: [String]?

    /// 写入（VODStore 在配置订阅变化时调用）
    static func store(_ subs: [VODConfigSubscription], defaults ud: UserDefaults = .standard) {
        func uniq(_ a: [String]) -> [String] { var s = Set<String>(); return a.filter { s.insert($0).inserted } }
        let flags = uniq(subs.flatMap { $0.flags }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        let ads = uniq(subs.flatMap { $0.adHosts }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        let hosts = uniq(subs.flatMap { $0.hosts })
        var dohSeen = Set<String>()
        let doh = subs.flatMap { $0.doh }.filter { dohSeen.insert($0.url).inserted }
        ud.set(flags, forKey: flagsKey)
        ud.set(ads, forKey: adHostsKey)
        ud.set(hosts, forKey: hostsKey)
        ud.set(try? JSONEncoder().encode(doh), forKey: dohKey)
        lock.lock()
        cachedFlags = Set(flags); cachedHosts = VODHostMap(hosts); cachedDoH = doh; cachedAds = ads
        lock.unlock()
    }

    static func flags(_ ud: UserDefaults = .standard) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        if let f = cachedFlags { return f }
        let f = Set((ud.stringArray(forKey: flagsKey) ?? []).map { $0.lowercased() })
        cachedFlags = f
        return f
    }

    static func hostMap(_ ud: UserDefaults = .standard) -> VODHostMap {
        lock.lock(); defer { lock.unlock() }
        if let h = cachedHosts { return h }
        let h = VODHostMap(ud.stringArray(forKey: hostsKey) ?? [])
        cachedHosts = h
        return h
    }

    static func dohServers(_ ud: UserDefaults = .standard) -> [VODDoHServer] {
        lock.lock(); defer { lock.unlock() }
        if let d = cachedDoH { return d }
        let d = ud.data(forKey: dohKey).flatMap { try? JSONDecoder().decode([VODDoHServer].self, from: $0) } ?? []
        cachedDoH = d
        return d
    }

    static func adHosts(_ ud: UserDefaults = .standard) -> [String] {
        lock.lock(); defer { lock.unlock() }
        if let a = cachedAds { return a }
        let a = ud.stringArray(forKey: adHostsKey) ?? []
        cachedAds = a
        return a
    }

    /// 地址的主机是否命中广告主机（精确或子域名）
    static func isAdHost(_ url: String, extra: [String] = []) -> Bool {
        guard let h = URL(string: url)?.host?.lowercased() else { return false }
        for a in adHosts() + extra where !a.isEmpty {
            if h == a || h.hasSuffix("." + a) { return true }
        }
        return false
    }
}

// MARK: DNS 报文（RFC 8484 DoH GET：?dns=base64url(查询报文)）

enum VODDNSWire {
    /// A 记录查询报文
    static func query(_ host: String, id: UInt16 = 0) -> Data {
        query(host, type: 1, id: id)
    }

    /// 2.6.10：指定记录类型的查询报文（1 = A，28 = AAAA）
    static func query(_ host: String, type: UInt16, id: UInt16 = 0) -> Data {
        var d = Data([UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        for label in host.split(separator: ".") {
            let b = Array(label.utf8.prefix(63))
            d.append(UInt8(b.count)); d.append(contentsOf: b)
        }
        d.append(contentsOf: [0x00, UInt8(type >> 8), UInt8(type & 0xFF), 0x00, 0x01])
        return d
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 解析应答里的 A 记录 IP
    static func parseA(_ data: Data) -> [String] {
        let b = [UInt8](data)
        guard b.count >= 12 else { return [] }
        let qd = Int(b[4]) << 8 | Int(b[5])
        let an = Int(b[6]) << 8 | Int(b[7])
        var i = 12
        func skipName() -> Bool {
            while i < b.count {
                let l = Int(b[i])
                if l == 0 { i += 1; return true }
                if l & 0xC0 == 0xC0 { i += 2; return i <= b.count }
                i += l + 1
            }
            return false
        }
        for _ in 0..<qd { guard skipName() else { return [] }; i += 4 }
        var out: [String] = []
        for _ in 0..<an {
            guard skipName(), i + 10 <= b.count else { break }
            let type = Int(b[i]) << 8 | Int(b[i + 1])
            let rdlen = Int(b[i + 8]) << 8 | Int(b[i + 9])
            i += 10
            guard i + rdlen <= b.count else { break }
            if type == 1, rdlen == 4 { out.append("\(b[i]).\(b[i + 1]).\(b[i + 2]).\(b[i + 3])") }
            i += rdlen
        }
        return out
    }

    /// 2.6.10：解析应答里的 AAAA 记录 IP（与 parseA 同款走位，只认 type 28、rdlen 16）
    static func parseAAAA(_ data: Data) -> [String] {
        let b = [UInt8](data)
        guard b.count >= 12 else { return [] }
        let qd = Int(b[4]) << 8 | Int(b[5])
        let an = Int(b[6]) << 8 | Int(b[7])
        var i = 12
        func skipName() -> Bool {
            while i < b.count {
                let l = Int(b[i])
                if l == 0 { i += 1; return true }
                if l & 0xC0 == 0xC0 { i += 2; return i <= b.count }
                i += l + 1
            }
            return false
        }
        for _ in 0..<qd { guard skipName() else { return [] }; i += 4 }
        var out: [String] = []
        for _ in 0..<an {
            guard skipName(), i + 10 <= b.count else { break }
            let type = Int(b[i]) << 8 | Int(b[i + 1])
            let rdlen = Int(b[i + 8]) << 8 | Int(b[i + 9])
            i += 10
            guard i + rdlen <= b.count else { break }
            if type == 28, rdlen == 16 { out.append(formatIPv6(Array(b[i..<(i + 16)]))) }
            i += rdlen
        }
        return out
    }

    /// 2.6.10：16 字节 → IPv6 文本（RFC 5952 形状：最长连续零段压成 "::"，只压一处；
    /// 纯 Swift，不用 inet_ntop，保持 Linux 可测）。
    static func formatIPv6(_ bytes: [UInt8]) -> String {
        guard bytes.count == 16 else { return "" }
        var groups: [UInt16] = []
        for k in stride(from: 0, to: 16, by: 2) { groups.append(UInt16(bytes[k]) << 8 | UInt16(bytes[k + 1])) }
        // 找最长连续零段（长度 ≥ 2 才压；并列取最前一段）
        var bestStart = -1, bestLen = 0, curStart = -1, curLen = 0
        for (idx, g) in groups.enumerated() {
            if g == 0 {
                if curStart < 0 { curStart = idx; curLen = 1 } else { curLen += 1 }
                if curLen > bestLen { bestStart = curStart; bestLen = curLen }
            } else { curStart = -1; curLen = 0 }
        }
        if bestLen < 2 { return groups.map { String($0, radix: 16) }.joined(separator: ":") }
        var parts: [String] = []
        var i = 0
        while i < 8 {
            if i == bestStart {
                parts.append("")
                if bestStart == 0 { parts.append("") }
                if bestStart + bestLen == 8 { parts.append("") }
                i += bestLen
            } else {
                parts.append(String(groups[i], radix: 16))
                i += 1
            }
        }
        return parts.joined(separator: ":")
    }
}
