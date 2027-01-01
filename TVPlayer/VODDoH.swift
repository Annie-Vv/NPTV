import Foundation
import Network
import Security
#if canImport(Compression)
import Compression
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 高级绕污染通道：直连网络对采集站域名存在 DNS 污染 / SNI / IP 层干扰时，
/// 用国内 DoH（阿里 / 腾讯 / 360）竞速解析真实 IP，再直连 IP 建连：
/// https 保持 SNI = 原主机名、证书按主机名校验（不关校验、不做 SNI 伪装），
/// http 带 Host 头。多 IP 错峰竞速（Happy Eyeballs 式），连接池复用保活。
/// 用户实测：开 VPN 特别快都能测出、不开大面积超时，根因在直连解析/路由层，
/// 这条通道就是绕开被污染的那段。
enum VODDoH {
    // MARK: 解析缓存（TTL 10 分钟，过期后台刷新先用旧值）
    private static let lock = NSLock()
    private static var cache: [String: (ips: [String], at: Date)] = [:]
    private static var refreshing = Set<String>()
    private static var ipCooldown: [String: Date] = [:]   // 失败 IP 拉黑冷却
    private static let ttl: TimeInterval = 600

    /// 2.6.10 内置国内 DoH 端点（2027-01-01 逐个实测可用，真实 DoH 查询返回有效 A/AAAA）：
    /// 阿里 dns.alidns.com/resolve（JSON）、腾讯 doh.pub/dns-query（JSON）、360 doh.360.cn/resolve（JSON）。
    /// 注意 360 的 /dns-query 只认 wire 格式（JSON 参数报 400），JSON 走 /resolve；阿里同理。
    /// 以下几家没有公开可用的 DoH，不要硬编地址进来：
    /// 114DNS（dns.114dns.com / doh.114dns.com 均空回复、域名不解析；官方只提供明文 UDP/TCP 53）、
    /// 百度（doh.baidu.com / dns.baidu.com 不解析、端点超时）、CNNIC SDNS（doh.sdnic.cn 不解析、
    /// 1.2.4.8/dns-query 8 秒超时）。DoT（853）从本机无法验证——连阿里已知的 DoT 也握手失败，
    /// 故 DoT 不纳入互备；只剩明文 53 的走系统解析回落（resolveSystem）。
    private static let providers: [(String, String)] = [
        ("阿里", "https://dns.alidns.com/resolve"),
        ("腾讯", "https://doh.pub/dns-query"),
        ("360", "https://doh.360.cn/resolve"),
    ]

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 3
        c.timeoutIntervalForResource = 4
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// WebSocket 专用 session：绝不能共用上面 4 秒资源超时的 DoH session，
    /// 否则隧道还没建好就被系统掐掉（测试连接失败且无日志的根因之一）。
    private static let wsSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// 三家 DoH 并行竞速合并 IP 池（去重保序），单家 2.5 秒超时。
    /// fast：第一个返回非空 IP 的 provider 即胜出（其余取消），仍写缓存；
    /// prewarm 用它（检测只用第一个 IP，先拿到就走，不等三家合并）。默认非 fast 保持合并行为。
    /// 2.6.9：返回带定性——noSuchDomain = 各家一致回答域名不存在（NXDOMAIN/NODATA）；
    /// DoH 全灭（不可达）时回落系统解析（getaddrinfo），不再直接判域名死刑。
    static func resolve(_ host: String, force: Bool = false, fast: Bool = false) async -> (ips: [String], noSuchDomain: Bool) {
        let h = host.lowercased()
        if isIPv4(h) { return ([h], false) }
        // 2.5.0：配置 hosts 映射（a=IP 直接用；a=别的主机 → 解析那个主机）
        if let mapped = VODConfigExtras.hostMap().lookup(h), mapped != h {
            if isIPv4(mapped) { return ([mapped], false) }
            if VODConfigExtras.hostMap().lookup(mapped) == nil { return await resolve(mapped, force: force, fast: fast) }
        }
        lock.lock()
        let hit = cache[h]
        lock.unlock()
        if let hit, !force {
            if Date().timeIntervalSince(hit.at) < ttl { return (hit.ips, false) }
            // 过期：先用旧池，后台刷新
            lock.lock()
            let need = refreshing.insert(h).inserted
            lock.unlock()
            if need {
                Task {
                    _ = await resolveFresh(h)
                    lock.lock(); refreshing.remove(h); lock.unlock()
                }
            }
            return (hit.ips, false)
        }
        return await resolveFresh(h, fast: fast)
    }

    /// 2.6.9：系统解析回落（DoH 全灭时）：getaddrinfo 走系统 DNS，不经过 DoH 端点。
    /// 只在 DoH 判为不可达（不是 NXDOMAIN）时用；NXDOMAIN 不回落（域名本身不存在，
    /// 系统解析也一样）。同步调用（系统解析器自带缓存，通常很快）。
    /// 2.6.10：A + AAAA 全量返回（AF_UNSPEC），v6 在前交错——多 IP 直连的弹药，
    /// 系统解析也不能只给第一条。
    static func resolveSystem(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let rc = host.withCString { getaddrinfo($0, nil, &hints, &result) }
        guard rc == 0, let head = result else { return [] }
        defer { freeaddrinfo(result) }
        var v6: [String] = []
        var v4: [String] = []
        var node: UnsafeMutablePointer<addrinfo>? = head
        while let n = node {
            let ai = n.pointee
            if let sa = ai.ai_addr {
                if ai.ai_family == AF_INET6 {
                    var sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        v6.append(String(cString: buf))
                    }
                } else if ai.ai_family == AF_INET {
                    var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        v4.append(String(cString: buf))
                    }
                }
            }
            node = ai.ai_next
        }
        return VODProbeCache.interleaveIPs(v6: v6, v4: v4)
    }

    /// 2.6.10：上次通的 IP 提到队首（持久化记忆；不在名单里不动）。
    private static func orderPool(_ ips: [String], host: String) -> [String] {
        VODProbeCache.orderWithGoodIP(ips, goodIP: VODProbeCache.Store.shared.goodIP(forHost: host))
    }

    private static func resolveFresh(_ h: String, fast: Bool = false) async -> (ips: [String], noSuchDomain: Bool) {
        // fast：第一个返回非空 IP 的 provider 即胜出，其余取消；胜出的 IP 仍写缓存。
        // fast 不判定 NXDOMAIN（要等全部端点回答才定得了，违背 fast 的初衷）——返回 noSuchDomain=false。
        if fast {
            let custom = VODConfigExtras.dohServers()
            let found: (name: String, ips: [String])? = await withTaskGroup(of: (String, [String]).self) { g in
                for c in custom.prefix(4) { g.addTask { (c.name, await queryWire(base: c.url, host: h)) } }
                for (name, base) in providers {
                    g.addTask { (name, await query(base: base, host: h)) }
                }
                for await (name, ips) in g {
                    if !ips.isEmpty { g.cancelAll(); return (name, ips) }
                }
                return nil
            }
            if let (name, ips) = found {
                let ordered = orderPool(ips, host: h)
                lock.lock(); cache[h] = (ordered, Date()); lock.unlock()
                VODLog.i("网络", "DoH 快速解析 \(h)：\(name) 胜出（\(ips.count) IP）")
                return (ordered, false)
            }
            return ([], false)
        }
        // 非 fast：内置三家 + 订阅自带 DoH 服务器同一组并行查 A + AAAA，答案先进池；
        // 池非空后只等 0.4 秒补答案（grace 定时任务），不等死端点拖满单次 2.5 秒；
        // 全部失败才回落系统解析。只修 DNS：返回全部 A/AAAA 记录（v6 在前交错），
        // IP 被封、SNI 被拦、服务器拒绝它都救不了。
        var pool: [String] = []
        var answered = 0
        var noSuchCount = 0
        var unreachableCount = 0
        var graceAdded = false
        let custom = VODConfigExtras.dohServers()
        // DoH 查询任务数（grace 定时任务不计）：全答完就收口，不等 grace 定时器。
        let totalTasks = custom.prefix(4).count + providers.count
        // 2.6.11：每家结果都记名（提供商归属），汇总成一行：谁超时、谁答了、谁首答、
        // 切换决定（回落系统解析还是判定域名不存在），“一起超时”和“一家坏另一家顶上”能区分。
        var providerResults: [String: String] = [:]
        var firstAnswerName: String?
        let providerOrder = providers.map(\.0) + custom.prefix(4).map(\.name)
        await withTaskGroup(of: FreshOutcome.self) { g in
            for c in custom.prefix(4) {
                g.addTask {
                    let t0 = Date()
                    let ips = await queryWire(base: c.url, host: h)
                    // wire 格式没有 Status，只能分有 IP / 无 IP：无 IP 算 1 次 unreachable（不参与 NXDOMAIN 判定）。
                    return ips.isEmpty ? .doh(name: c.name, ms: VODLog.ms(t0), .unreachable) : .doh(name: c.name, ms: VODLog.ms(t0), .ips(ips))
                }
            }
            for (name, base) in providers {
                g.addTask {
                    let t0 = Date()
                    return .doh(name: name, ms: VODLog.ms(t0), await queryOutcome(base: base, host: h))
                }
            }
            for await o in g {
                switch o {
                case .doh(let name, let ms, let outcome):
                    answered += 1
                    providerResults[name] = Self.dohProviderText(outcome, ms: ms)
                    switch outcome {
                    case .ips(let ips):
                        if firstAnswerName == nil { firstAnswerName = name }
                        for ip in ips where !pool.contains(ip) { pool.append(ip) }
                        if !graceAdded {
                            graceAdded = true
                            g.addTask {
                                try? await Task.sleep(nanoseconds: 400_000_000)
                                return .graceExpired
                            }
                        }
                    case .noSuchDomain: noSuchCount += 1
                    case .unreachable: unreachableCount += 1
                    }
                    if answered == totalTasks { g.cancelAll(); break }
                case .graceExpired:
                    g.cancelAll()
                    break
                }
            }
        }
        let parts = providerOrder.compactMap { n -> String? in
            guard let t = providerResults[n] else { return nil }
            return "\(n) \(t)" + (n == firstAnswerName ? "（首答）" : "")
        }
        if !pool.isEmpty {
            let ordered = orderPool(pool, host: h)
            lock.lock(); cache[h] = (ordered, Date()); lock.unlock()
            VODLog.i("网络", VODLog.dohSummary(host: h, parts: parts, tail: "共 \(pool.count) IP"))
            return (ordered, false)
        }
        // 无 IP：端点一致回答域名不存在（且没有任何一家不可达）→ 死域名，不回落系统解析。
        // 只要有一家不可达，就不能断定域名不存在——回落系统解析（2.6.7 的 8.5 秒 DoH 预解析
        // 就是 DoH 全灭后直接判死，没给系统解析机会）。
        if answered > 0, noSuchCount == answered, unreachableCount == 0 {
            VODLog.i("网络", VODLog.dohSummary(host: h, parts: parts, tail: "域名不存在，不回落系统解析"))
            return ([], true)
        }
        let sys = resolveSystem(h)
        if !sys.isEmpty {
            let ordered = orderPool(sys, host: h)
            lock.lock(); cache[h] = (ordered, Date()); lock.unlock()
            VODLog.i("网络", VODLog.dohSummary(host: h, parts: parts, tail: "回落系统解析 \(sys.count) 个 IP"))
            return (ordered, false)
        }
        VODLog.i("网络", VODLog.dohSummary(host: h, parts: parts, tail: "回落系统解析无结果"))
        return ([], false)
    }

    /// DoH 单家结果文案（2.6.11：分提供商归属）："120ms·3 IP" / "域名不存在（80ms）" / "超时/不可达（2500ms）"
    private static func dohProviderText(_ o: VODProbeCache.DoHOutcome, ms: Int) -> String {
        switch o {
        case .ips(let ips): return "\(ms)ms·\(ips.count) IP"
        case .noSuchDomain: return "域名不存在（\(ms)ms）"
        case .unreachable: return "超时/不可达（\(ms)ms）"
        }
    }

    /// resolveFresh 并行组内的结果：DoH 端点回答，或 grace 到时收口。
    private enum FreshOutcome {
        case doh(name: String, ms: Int, VODProbeCache.DoHOutcome)
        case graceExpired
    }

    /// 2.6.9：DoH JSON 查询——返回分类结果（Status 3/NODATA 与不可达分开；
    /// 见 VODProbeCache.classifyDoH）。失败（超时/非 200/解析失败）一律是 .unreachable，
    /// 不判域名死刑。
    /// 2.6.10：A + AAAA 各查一次（并行），返回 v6 在前交错的全部记录；
    /// 任一有记录即赢；都没记录才按 Status 判定（两边都明确 NXDOMAIN 才判死域名，
    /// 否则不可达——回落系统解析）。
    private static func queryOutcome(base: String, host: String) async -> VODProbeCache.DoHOutcome {
        async let a = queryOutcomeType(base: base, host: host, type: "A", code: 1)
        async let aaaa = queryOutcomeType(base: base, host: host, type: "AAAA", code: 28)
        let (ra, rb) = await (a, aaaa)
        var v6: [String] = []
        var v4: [String] = []
        if case .ips(let ips) = rb { v6 = ips }
        if case .ips(let ips) = ra { v4 = ips }
        if !v6.isEmpty || !v4.isEmpty { return .ips(VODProbeCache.interleaveIPs(v6: v6, v4: v4)) }
        if ra == .noSuchDomain && rb == .noSuchDomain { return .noSuchDomain }
        return .unreachable
    }

    /// 2.6.10：单种记录类型的 DoH JSON 查询（A=1，AAAA=28）。
    private static func queryOutcomeType(base: String, host: String, type: String, code: Int) async -> VODProbeCache.DoHOutcome {
        guard var comps = URLComponents(string: base) else { return .unreachable }
        comps.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: type)]
        guard let u = comps.url else { return .unreachable }
        var req = URLRequest(url: u, timeoutInterval: 2.5)
        req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        guard let (d, r) = try? await session.data(for: req),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return .unreachable }
        let status = obj["Status"] as? Int
        let answers = obj["Answer"] as? [[String: Any]] ?? []
        return VODProbeCache.classifyDoH(status: status, answers: answers, type: code)
    }

    private static func query(base: String, host: String) async -> [String] {
        if case .ips(let ips) = await queryOutcome(base: base, host: host) { return ips }
        return []
    }

    /// 2.5.0：RFC 8484 GET（?dns=base64url 报文，application/dns-message）；有的服务器也认 JSON，失败再试 JSON
    /// 2.6.10：A + AAAA 各发一次 wire 查询（并行），返回 v6 在前交错的全部记录。
    private static func queryWire(base: String, host: String) async -> [String] {
        async let a = queryWireType(base: base, host: host, type: 1)
        async let aaaa = queryWireType(base: base, host: host, type: 28)
        let (v4, v6) = await (a, aaaa)
        if !v4.isEmpty || !v6.isEmpty { return VODProbeCache.interleaveIPs(v6: v6, v4: v4) }
        return await query(base: base, host: host)
    }

    /// 2.6.10：单种记录类型的 RFC 8484 wire 查询。
    private static func queryWireType(base: String, host: String, type: UInt16) async -> [String] {
        guard var comps = URLComponents(string: base) else { return [] }
        var items = comps.queryItems ?? []
        items.append(URLQueryItem(name: "dns", value: VODDNSWire.base64url(VODDNSWire.query(host, type: type))))
        comps.queryItems = items
        guard let u = comps.url else { return [] }
        var req = URLRequest(url: u, timeoutInterval: 2.5)
        req.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        guard let (d, r) = try? await session.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        if type == 28 { return VODDNSWire.parseAAAA(d) }
        return VODDNSWire.parseA(d).filter { isIPv4($0) }
    }

    static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { Int($0) != nil && (0...255).contains(Int($0)!) }
    }

    /// 检测开始前并行预解析+预连接：三家 DoH 竞速解析全部主机，
    /// 解析成功的顺手预建一条 IP 通道连接入池，检测时直接复用。
    static func prewarm(_ targets: [(host: String, scheme: String, port: Int)]) async -> (ok: Int, total: Int, ms: Int) {
        var seen = Set<String>()
        let uniq = targets.filter { seen.insert($0.host.lowercased() + $0.scheme).inserted && !$0.host.isEmpty && !isIPv4($0.host) }
        let t0 = Date()
        var ok = 0
        await withTaskGroup(of: Bool.self) { g in
            var it = uniq.makeIterator()
            func add(_ x: (host: String, scheme: String, port: Int)) {
                g.addTask {
                    // fast：第一个返回 IP 的 provider 即胜出，不等三家合并；
                    // ECH 发现不在这里做（每主机多一次 DoH 查询，检测根本不用它的结果）
                    let ips = await resolve(x.host, fast: true).ips
                    guard let ip = ips.first else { return false }
                    await warmConnect(host: x.host.lowercased(), ip: ip, port: x.port, scheme: x.scheme)
                    return true
                }
            }
            for _ in 0..<12 { if let x = it.next() { add(x) } }
            for await r in g {
                if r { ok += 1 }
                if let x = it.next() { add(x) }
            }
        }
        return (ok, uniq.count, Int(Date().timeIntervalSince(t0) * 1000))
    }

    private static func warmConnect(host: String, ip: String, port: Int, scheme: String) async {
        let key = "\(host)|\(scheme)|\(ip)|\(port)"
        lock.lock()
        let has = !(pool[key]?.isEmpty ?? true)
        lock.unlock()
        if has { return }
        let conn = makeConnection(host: host, ip: ip, port: port, scheme: scheme)
        let ready: Bool = await withCheckedContinuation { cont in
            let box = ResumeBoxBool(cont)
            let queue = DispatchQueue(label: "nptv.doh.warm")
            queue.asyncAfter(deadline: .now() + 2) { box.resume(false) }
            conn.stateUpdateHandler = { state in
                if state == .ready { box.resume(true) }
                else if case .failed = state { box.resume(false) }
                else if case .cancelled = state { box.resume(false) }
            }
            conn.start(queue: queue)
        }
        conn.stateUpdateHandler = nil
        if ready { checkin(key, conn) } else { conn.cancel() }
    }

    private final class ResumeBoxBool {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Bool, Never>?
        init(_ c: CheckedContinuation<Bool, Never>) { cont = c }
        func resume(_ v: Bool) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            c?.resume(returning: v)
        }
    }

    // MARK: ECH 发现层（纯 Swift 原生）
    // iOS 公开 TLS API 不暴露 ECH 配置注入，完整 ECH 握手需自研 TLS 栈（Anywhere 的做法，工程量大）。
    // 本版先做：DoH 查 HTTPS/SVCB 记录发现 ech 配置并缓存+日志，为自研 TLS 预留接口；
    // URLSession 对支持 ECH 的站点由系统自动协商（直连/网页通道已受益）。不伪造 ECH、不关证书校验。
    private static var echCache: [String: Bool] = [:]

    static func discoverECH(_ host: String) async -> Bool {
        let h = host.lowercased()
        lock.lock(); let hit = echCache[h]; lock.unlock()
        if let hit { return hit }
        var found = false
        for (_, base) in providers {
            guard var comps = URLComponents(string: base) else { continue }
            comps.queryItems = [URLQueryItem(name: "name", value: h), URLQueryItem(name: "type", value: "HTTPS")]
            guard let u = comps.url else { continue }
            var req = URLRequest(url: u, timeoutInterval: 2.5)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            if let (d, r) = try? await session.data(for: req),
               (r as? HTTPURLResponse)?.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let answers = obj["Answer"] as? [[String: Any]] {
                found = answers.contains { (($0["data"] as? String) ?? "").contains("ech=") }
                break
            }
        }
        lock.lock(); echCache[h] = found; lock.unlock()
        if found { VODLog.i("ECH", "\(h)：支持 ECH（HTTPS 记录含 ech 配置，已缓存）") }
        return found
    }

    // MARK: echproxy 中转（可选最后一层）
    // 用户填自己的 Cloudflare Worker 中转地址（UserDefaults 键 vodRelayEndpoint）才启用，
    // 未配置不启用、不硬编码公共代理。协议：GET <endpoint>?url=<编码后的目标地址>，返回目标响应体。
    /// 预置用户 ech-wk Worker（token 空），可配置覆盖（绑子域名后改 UserDefaults vodRelayEndpoint）
    static let presetRelay = "wss://proxy.yalolo.dpdns.org"
    static let backupRelay = "wss://nptv-echproxy.meichuan748.workers.dev"
    static var relayEndpoint: String? {
        let v = UserDefaults.standard.string(forKey: "vodRelayEndpoint")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if v == "off" { return nil }
        return v.isEmpty ? presetRelay : v
    }

    /// 隧道已连上（CONNECTED）却一个字节没收到就被关：Worker 连不上目标。
    /// 典型是目标站托管在 Cloudflare（Worker 出站 TCP 不能连回 Cloudflare 自家 IP），换端点也一样，直接放弃。
    static let relayRefused = "目标站拒绝中转（多为 Cloudflare 托管站，Worker 无法转发）"
    private static var relayRefusedHosts: [String: Date] = [:]   // 30 分钟内不再走中转
    // 2.6.9：中转 IP 熔断状态已移到 VODProbeCache.Store（relayBreakers，持久化）；
    // 这里不再另存一份内存版失败时间（两处记账会打架）。
    private static var backupDeadUntil = Date.distantPast        // 备用端点不可达时 10 分钟内跳过

    static func isRelayRefused(_ e: Error) -> Bool {
        if case VODError.network(let m) = e { return m == relayRefused }
        return false
    }

    private static func relayRefusedRecently(_ host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = relayRefusedHosts[host] else { return false }
        if Date().timeIntervalSince(t) < 1800 { return true }
        relayRefusedHosts[host] = nil
        return false
    }

    /// 中转端点域名提前 DoH 解析进缓存（首次中转省掉 2 秒左右的解析）
    static func warmRelay() {
        guard let ep = relayEndpoint else { return }
        var hosts: [String] = []
        if let h = URL(string: ep.contains("://") ? ep : "wss://" + ep)?.host { hosts.append(h) }
        if ep == presetRelay, Date() >= backupDeadUntil, let b = URL(string: backupRelay)?.host { hosts.append(b) }
        for h in hosts { Task.detached(priority: .utility) { _ = await resolve(h) } }
    }

    /// 能确定换一路也没用的失败：不再等另一路
    private static func isDefinitive(_ e: Error) -> Bool {
        if isRelayRefused(e) { return true }
        if case VODError.http(_) = e { return true }
        return false
    }

    // MARK: 网络变化监听（2.6.8）
    /// NWPathMonitor（iOS 12+）：只做“网络变了”的触发器——Wi-Fi/蜂窝切换、断网恢复时
    /// 通知调用方后台静默重测过期延迟。绝不直接测速、不碰探测 session。
    /// 放在 VODDoH.swift（已 import Network）；不进 VODService.swift / VODProbeCache.swift
    ///（那两个文件只用 Foundation、Linux 可编译测试）。
    private static var pathMonitor: NWPathMonitor?
    private static var pathMonitorStarted = false
    private static var lastPathSignature: String?

    static func startPathMonitor(onChange: @escaping () -> Void) {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        let m = NWPathMonitor()
        pathMonitor = m
        m.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            // 签名 = 状态 + 接口类型 + 是否计费网络：Wi-Fi 切蜂窝时状态仍是 satisfied，
            // 只看状态发现不了变化；首次回调只记签名不触发
            let sig = "\(path.status)-\(path.availableInterfaces.map { "\($0.type)" }.sorted().joined(separator: ","))-\(path.isExpensive)"
            if let last = lastPathSignature, last != sig {
                VODLog.i("网络", "网络变化（\(last) → \(sig)），后台静默重测过期延迟")
                onChange()
            }
            lastPathSignature = sig
        }
        m.start(queue: DispatchQueue(label: "nptv.pathmonitor", qos: .utility))
    }

    private final class Flag: @unchecked Sendable {
        private let l = NSLock()
        private var v = false
        func set() { l.lock(); v = true; l.unlock() }
        var isSet: Bool { l.lock(); defer { l.unlock() }; return v }
    }

    /// 竞速：a 先跑，delay 秒没成功 b 并行加入，先成功者胜（失败快速切换，不串行等满）
    private static func hedged(delay: TimeInterval, label: String = "竞速",
                               _ a: @escaping () async throws -> Data,
                               _ b: @escaping () async throws -> Data) async throws -> Data {
        let aFailed = Flag()
        return try await withThrowingTaskGroup(of: Result<Data, Error>.self) { g in
            g.addTask {
                do { return .success(try await a()) } catch { aFailed.set(); return .failure(error) }
            }
            g.addTask {
                do {
                    // 第一路一失败就立刻起第二路，不再傻等满 delay
                    var waited: TimeInterval = 0
                    while waited < delay, !aFailed.isSet {
                        try await Task.sleep(nanoseconds: 50_000_000)
                        waited += 0.05
                    }
                    return .success(try await b())
                } catch { return .failure(error) }
            }
            var last: Error = VODError.timeout
            for try await r in g {
                switch r {
                case .success(let d): g.cancelAll(); return d
                case .failure(let e):
                    if !(e is CancellationError) {
                        last = e
                        if isDefinitive(e) {
                            g.cancelAll()
                            VODLog.w("网络", "\(label)：\(VODService.describe(e))，换一路结果相同，不再等")
                            throw e
                        }
                        VODLog.w("网络", "\(label)：一路失败（\(VODService.describe(e))），等另一路")
                    }
                }
            }
            VODLog.w("网络", "\(label)：全部失败（\(VODService.describe(last))）")
            throw last
        }
    }

    static func relayFetch(_ url: URL, timeout: TimeInterval = 8,
                           onStage: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        guard let ep = relayEndpoint else { throw VODError.network("未配置中转端点") }
        let host = url.host?.lowercased() ?? ""
        if !host.isEmpty, relayRefusedRecently(host) {
            VODLog.w("网络", "中转跳过 \(host)：30 分钟内已确认 Worker 无法转发该站")
            throw VODError.network(relayRefused)
        }
        do {
            return try await relayFetchInner(ep: ep, url: url, timeout: timeout, onStage: onStage)
        } catch {
            if isRelayRefused(error), !host.isEmpty {
                lock.lock(); relayRefusedHosts[host] = Date(); lock.unlock()
                VODLog.w("网络", "\(host)：\(relayRefused)，30 分钟内不再走中转")
            }
            throw error
        }
    }

    private static func relayFetchInner(ep: String, url: URL, timeout: TimeInterval,
                                        onStage: (@Sendable (String) -> Void)?) async throws -> Data {
        let t0 = Date()
        if ep.hasPrefix("ws://") || ep.hasPrefix("wss://") {
            let d: Data
            if ep == presetRelay, Date() >= backupDeadUntil {
                // 主端点先跑，2 秒没成（或主端点先失败）备用 workers.dev 并行竞速。
                // workers.dev 在国内常被 DNS 污染 / 阻断：备用最多等 4 秒，不可达就 10 分钟内跳过
                d = try await hedged(delay: 2, label: "中转主备端点",
                    { try await echWKFetch(endpoint: ep, url: url, timeout: timeout, onStage: onStage) },
                    { VODLog.w("网络", "ech-wk 备用 workers.dev 并行竞速（最多 4 秒）")
                      do {
                          return try await echWKFetch(endpoint: backupRelay, url: url, timeout: min(timeout, 4), onStage: onStage)
                      } catch {
                          if !(error is CancellationError), !isDefinitive(error) {
                              lock.lock(); backupDeadUntil = Date().addingTimeInterval(600); lock.unlock()
                              VODLog.w("网络", "备用 workers.dev 不可达（\(VODService.describe(error))），10 分钟内只用主端点")
                          }
                          throw error
                      } })
            } else {
                d = try await echWKFetch(endpoint: ep, url: url, timeout: timeout, onStage: onStage)
            }
            VODLog.i("网络", "中转总耗时 \(Int(Date().timeIntervalSince(t0) * 1000)) ms · \(url.host ?? "") · \(d.count) 字节")
            return d
        }
        // 裸域名（用户 Worker 地址）默认走 ech-wk WebSocket 协议
        if !ep.contains("?") && !ep.hasSuffix(".php") {
            return try await echWKFetch(endpoint: "wss://" + ep, url: url, timeout: timeout)
        }
        guard var comps = URLComponents(string: ep) else { throw VODError.badURL }
        var q = comps.queryItems ?? []
        q.append(URLQueryItem(name: "url", value: url.absoluteString))
        comps.queryItems = q
        guard let u = comps.url else { throw VODError.badURL }
        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.setValue(VODService.userAgent, forHTTPHeaderField: "User-Agent")
        let (d, r) = try await session.data(for: req)
        guard let h = r as? HTTPURLResponse, (200..<400).contains(h.statusCode) else {
            throw VODError.http((r as? HTTPURLResponse)?.statusCode ?? 0)
        }
        VODLog.i("网络", "echproxy 中转救回 \(url.host ?? "") · \(d.count) 字节")
        return d
    }

    /// ech-wk 纯 Swift 客户端（999985/ech-wk 协议）：
    /// WebSocket 连用户 Cloudflare Worker（系统 TLS 对 Cloudflare 自动协商 ECH，抗 SNI 阻断），
    /// 文本帧发 CONNECT:host:port|首帧，Worker 回 CONNECTED 后二进制帧双向转发原始 TCP。
    /// 隧道内发 HTTP/1.1 请求（目标走 80 端口，采集站普遍支持 http；
    /// https 目标需隧道内再套 TLS，iOS 公开 API 不支持分层，留待自研 TLS 栈）。
    /// token 走 Sec-WebSocket-Protocol（UserDefaults vodRelayToken，未设不发）。
    static func echWKFetch(endpoint: String, url: URL, timeout: TimeInterval = 8,
                           onStage: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        guard let host = url.host?.lowercased(), URL(string: endpoint) != nil else { throw VODError.badURL }
        let path = url.path.isEmpty ? "/" : url.path
        let target = url.query.map { "\(path)?\($0)" } ?? path
        let httpReq = "GET \(target) HTTP/1.1\r\n"
            + "Host: \(host)\r\n"
            + "User-Agent: \(VODService.userAgent)\r\n"
            + "Accept: */*\r\nAccept-Language: zh-CN,zh-Hans;q=0.9\r\n"
            + "Accept-Encoding: gzip, identity\r\nConnection: close\r\n\r\n"
        // DoH-IP 直连先跑，2.5 秒没成 URLSession 并行竞速（不再串行等满超时）
        return try await hedged(delay: 2.5, label: "中转直连/URLSession \(endpoint)",
            { try await echWKRaw(endpoint: endpoint, host: host, httpReq: httpReq, timeout: timeout, onStage: onStage) },
            { try await echWKURLSession(endpoint: endpoint, host: host, httpReq: httpReq, timeout: timeout, onStage: onStage) })
    }

    private static func echWKURLSession(endpoint: String, host: String, httpReq: String, timeout: TimeInterval,
                                        onStage: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        guard let wsURL = URL(string: endpoint) else { throw VODError.badURL }
        onStage?("连接 Cloudflare（URLSession）")
        let token = UserDefaults.standard.string(forKey: "vodRelayToken")?.trimmingCharacters(in: .whitespaces) ?? ""
        let task: URLSessionWebSocketTask
        if token.isEmpty {
            task = wsSession.webSocketTask(with: wsURL)
        } else {
            task = wsSession.webSocketTask(with: wsURL, protocols: [token])
        }
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        // CONNECT 帧：目标 host:80 + HTTP 请求作为首帧
        try await task.send(.string("CONNECT:\(host):80|\(httpReq)"))
        let deadline = Date().addingTimeInterval(timeout)
        var buf = Data()
        var connected = false
        while Date() < deadline {
            let remain = max(0.5, deadline.timeIntervalSinceNow)
            let msg = try await withTimeout(remain) { try await task.receive() }
            switch msg {
            case .string(let s):
                if s == "CONNECTED" { connected = true }
                else if s == "CLOSE" { throw VODError.network(connected && buf.isEmpty ? relayRefused : "ech-wk 隧道关闭") }
                else if s.hasPrefix("ERROR:") { throw VODError.network("ech-wk \(s)") }
                else { buf.append(Data(s.utf8)) }
            case .data(let d):
                buf.append(d)
            @unknown default:
                break
            }
            if connected, let parsed = tryParse(buf), parsed.complete {
                guard (200..<400).contains(parsed.status) else { throw VODError.http(parsed.status) }
                var body = parsed.body
                if (parsed.headers["content-encoding"] ?? "").lowercased().contains("gzip"),
                   let inflated = gunzip(body) { body = inflated }
                VODLog.i("网络", "ech-wk 隧道救回 \(host) · \(body.count) 字节")
                return body
            }
        }
        throw VODError.timeout
    }

    /// 测试中转端点：15 秒硬超时、阶段回调、可取消，绝不无限转圈。
    static func testRelay(onStage: @escaping @Sendable (String) -> Void) async -> String {
        guard let ep = relayEndpoint else { VODLog.w("网络", "中转测试：已关闭"); return "中转已关闭" }
        // 测试目标不能放在 Cloudflare 上（example.com 就在 Cloudflare，Worker 连不回去，永远显示失败）
        VODLog.i("网络", "中转测试开始：端点 \(ep)，目标 www.baidu.com:80")
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        do {
            onStage("解析中转地址")
            _ = try await withTimeout(15) {
                try await relayFetch(URL(string: "http://www.baidu.com/")!, timeout: 12, onStage: onStage)
            }
            VODLog.i("网络", "中转测试成功 · \(ms()) ms")
            return "连接成功 · \(ms()) ms"
        } catch is CancellationError {
            VODLog.w("网络", "中转测试已取消 · \(ms()) ms")
            return "已取消 · \(ms()) ms"
        } catch {
            if Task.isCancelled { VODLog.w("网络", "中转测试已取消 · \(ms()) ms"); return "已取消 · \(ms()) ms" }
            VODLog.w("网络", "中转测试失败：\(VODService.describe(error)) · \(ms()) ms")
            return "连接失败：\(VODService.describe(error)) · \(ms()) ms"
        }
    }

    /// 端点域名直连被干扰时：DoH 解析 Cloudflare IP，NWConnection TLS（SNI=端点域名）
    /// 手写 WebSocket 握手/帧（client mask），协议与 URLSession 版一致。
    private static func echWKRaw(endpoint: String, host: String, httpReq: String, timeout: TimeInterval,
                                 onStage: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        guard let epURL = URL(string: endpoint), let epHost = epURL.host?.lowercased() else { throw VODError.badURL }
        let secure = (epURL.scheme?.lowercased() ?? "wss") != "ws"
        let port = epURL.port ?? (secure ? 443 : 80)
        let path = epURL.path.isEmpty ? "/" : epURL.path
        onStage?("解析中转地址")
        let t0 = Date()
        let r = await resolve(epHost)
        let ips = r.ips
        guard !ips.isEmpty else {
            throw VODError.network(r.noSuchDomain ? "DoH 解析不到中转端点 \(epHost)（域名不存在）" : "DoH 解析不到中转端点 \(epHost)")
        }
        VODLog.i("网络", "ech-wk 解析 \(epHost) → \(ips.count) 个 IP · \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        // 2.6.9：熔断器——连续失败 3 次跳闸的 IP 1 小时内一次也不拨（到期只放 1 个半开试探），
        // 不再只是排序沉底（2.6.7 的做法仍会每次都拨死 IP，死 IP 就是这么每次都超时）。
        // 状态持久化在 VODProbeCache.Store（重启不失忆）；全在熔断中时直接失败，交给 URLSession 通道。
        let ordered = VODProbeCache.Store.shared.relayIPsAllowed(ips)
        guard !ordered.isEmpty else {
            VODLog.w("网络", "ech-wk 全部 \(ips.count) 个 IP 都在熔断中，跳过直连，交给 URLSession 通道")
            throw VODError.timeout
        }
        if ordered.count != ips.count {
            VODLog.i("网络", "ech-wk 熔断跳过 \(ips.count - ordered.count) 个 IP → \(ordered.joined(separator: ","))")
        }
        onStage?("连接 Cloudflare（\(min(ordered.count, 4)) 个 IP 竞速）")
        // 多 IP 错峰 300ms 并行竞速，先成功者胜，不再逐个等满超时
        return try await withThrowingTaskGroup(of: Result<Data, Error>.self) { g in
            for (i, ip) in ordered.prefix(4).enumerated() {
                g.addTask {
                    do {
                        if i > 0 { try await Task.sleep(nanoseconds: UInt64(i) * 300_000_000) }
                        let d = try await wsExchange(ip: ip, epHost: epHost, port: port, secure: secure,
                                                     path: path, connectFrame: "CONNECT:\(host):80|\(httpReq)",
                                                     timeout: timeout, onStage: onStage)
                        VODProbeCache.Store.shared.recordRelayIPSuccess(ip)
                        VODLog.i("网络", "ech-wk DoH-IP 直连救回 \(host)（端点 \(epHost) → \(ip)）· \(d.count) 字节 · \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                        return .success(d)
                    } catch {
                        if !(error is CancellationError) {
                            VODProbeCache.Store.shared.recordRelayIPFailure(ip)
                            VODLog.w("网络", "ech-wk IP \(ip) 失败（\(VODService.describe(error))）· \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                        }
                        return .failure(error)
                    }
                }
            }
            var last: Error = VODError.timeout
            for try await r in g {
                switch r {
                case .success(let d): g.cancelAll(); return d
                case .failure(let e): if !(e is CancellationError) { last = e }
                }
            }
            VODLog.w("网络", "ech-wk 全部 IP 失败（端点 \(epHost)：\(VODService.describe(last))）")
            throw last
        }
    }

    private static func wsFrame(opcode: UInt8, payload: Data) -> Data {
        var out = Data([0x80 | opcode])
        let mask: [UInt8] = (0..<4).map { _ in UInt8.random(in: 0...255) }
        let n = payload.count
        if n < 126 { out.append(0x80 | UInt8(n)) }
        else if n <= 65535 { out.append(0x80 | 126); out.append(UInt8(n >> 8)); out.append(UInt8(n & 0xff)) }
        else {
            out.append(0x80 | 127)
            var v = UInt64(n)
            for _ in 0..<8 { out.append(UInt8(v >> 56)); v <<= 8 }
        }
        out.append(contentsOf: mask)
        out.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        return out
    }

    private static func wsExchange(ip: String, epHost: String, port: Int, secure: Bool, path: String,
                                   connectFrame: String, timeout: TimeInterval,
                                   onStage: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        let token = UserDefaults.standard.string(forKey: "vodRelayToken")?.trimmingCharacters(in: .whitespaces) ?? ""
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        var handshake = "GET \(path) HTTP/1.1\r\nHost: \(epHost)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n"
        if !token.isEmpty { handshake += "Sec-WebSocket-Protocol: \(token)\r\n" }
        handshake += "\r\n"
        let conn = makeConnection(host: epHost, ip: ip, port: port, scheme: secure ? "https" : "http")
        defer { conn.cancel() }
        return try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { cont in
            let box = ResumeBox(cont)
            let queue = DispatchQueue(label: "nptv.ws")
            let timer = DispatchWorkItem { conn.cancel(); box.resume(throwing: VODError.timeout) }
            queue.asyncAfter(deadline: .now() + timeout, execute: timer)
            var buf = Data()
            var upgraded = false
            var connected = false
            var body = Data()
            var fragOpcode: UInt8 = 0
            var frag = Data()
            func fail(_ e: Error) { timer.cancel(); box.resume(throwing: e) }
            func handleMessage(opcode: UInt8, payload: Data) {
                if opcode == 1 {
                    let s = String(data: payload, encoding: .utf8) ?? ""
                    if s == "CONNECTED" { connected = true; VODLog.i("网络", "ech-wk 隧道已连接 \(epHost) → \(ip)") }
                    else if s == "CLOSE" { fail(VODError.network(connected && body.isEmpty ? relayRefused : "ech-wk 隧道关闭")) }
                    else if s.hasPrefix("ERROR:") { fail(VODError.network("ech-wk \(s)")) }
                    else { body.append(payload) }
                } else if opcode == 2 {
                    body.append(payload)
                }
                if connected, let parsed = tryParse(body), parsed.complete {
                    timer.cancel()
                    guard (200..<400).contains(parsed.status) else {
                        box.resume(throwing: VODError.http(parsed.status)); return
                    }
                    var b = parsed.body
                    if (parsed.headers["content-encoding"] ?? "").lowercased().contains("gzip"),
                       let inflated = gunzip(b) { b = inflated }
                    box.resume(returning: b)
                }
            }
            func drainFrames() {
                while buf.count >= 2 {
                    let b = [UInt8](buf.prefix(10))
                    let fin = b[0] & 0x80 != 0
                    let opcode = b[0] & 0x0f
                    var len = Int(b[1] & 0x7f)
                    var head = 2
                    if len == 126 {
                        guard buf.count >= 4 else { return }
                        len = Int(b[2]) << 8 | Int(b[3]); head = 4
                    } else if len == 127 {
                        guard buf.count >= 10 else { return }
                        len = 0
                        for i in 2..<10 { len = len << 8 | Int(b[i]) }
                        head = 10
                    }
                    let masked = b[1] & 0x80 != 0
                    if masked { head += 4 }
                    guard buf.count >= head + len else { return }
                    var payload = Data(buf[head..<(head + len)])
                    if masked {
                        let m = [UInt8](buf[(head - 4)..<head])
                        payload = Data(payload.enumerated().map { $0.element ^ m[$0.offset % 4] })
                    }
                    buf = Data(buf.dropFirst(head + len))
                    switch opcode {
                    case 0:
                        frag.append(payload)
                        if fin { handleMessage(opcode: fragOpcode, payload: frag); frag = Data() }
                    case 1, 2:
                        if fin { handleMessage(opcode: opcode, payload: payload) }
                        else { fragOpcode = opcode; frag = payload }
                    case 8:
                        fail(VODError.network(connected && body.isEmpty ? relayRefused : "ech-wk 隧道关闭")); return
                    case 9:
                        conn.send(content: wsFrame(opcode: 10, payload: payload), completion: .contentProcessed { _ in })
                    default:
                        break
                    }
                }
            }
            func receive() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let data, !data.isEmpty { buf.append(data) }
                    if !upgraded {
                        if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                            let head = String(data: buf[..<r.lowerBound], encoding: .utf8) ?? ""
                            guard head.contains(" 101") else {
                                fail(VODError.network("ech-wk 握手失败 \(head.components(separatedBy: "\r\n").first ?? "")")); return
                            }
                            upgraded = true
                            VODLog.i("网络", "ech-wk 握手成功 \(epHost) → \(ip)")
                            onStage?("发送测试请求")
                            buf = Data(buf[r.upperBound...])
                            conn.send(content: wsFrame(opcode: 1, payload: Data(connectFrame.utf8)),
                                      completion: .contentProcessed { _ in })
                            drainFrames()
                        }
                    } else {
                        drainFrames()
                    }
                    if isComplete || error != nil {
                        fail(error != nil ? VODError.network("ech-wk 连接失败") : VODError.timeout); return
                    }
                    receive()
                }
            }
            var sent = false
            let sentLock = NSLock()
            func sendHandshake() {
                sentLock.lock()
                if sent { sentLock.unlock(); return }
                sent = true; sentLock.unlock()
                conn.send(content: Data(handshake.utf8), completion: .contentProcessed { err in
                    if err != nil { fail(VODError.network("ech-wk 发送失败")) } else { receive() }
                })
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: onStage?("WebSocket 握手"); sendHandshake()
                case .failed, .cancelled: fail(VODError.network("ech-wk 连接失败"))
                default: break
                }
            }
            conn.start(queue: queue)
            if conn.state == .ready { sendHandshake() }
          }
        } onCancel: { conn.cancel() }
    }

    private static func withTimeout<T>(_ seconds: Double, _ op: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask { try await op() }
            g.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw VODError.timeout
            }
            defer { g.cancelAll() }
            guard let r = try await g.next() else { throw VODError.timeout }
            return r
        }
    }

    // MARK: 连接池（同主机复用保活，检测与浏览共用）
    private static var pool: [String: [NWConnection]] = [:]

    private static func checkout(_ key: String) -> NWConnection? {
        lock.lock(); defer { lock.unlock() }
        guard var list = pool[key], !list.isEmpty else { return nil }
        let c = list.removeLast()
        pool[key] = list
        return c
    }
    private static func checkin(_ key: String, _ c: NWConnection) {
        lock.lock()
        var list = pool[key] ?? []
        if list.count < 2 { list.append(c); pool[key] = list } else { c.cancel() }
        lock.unlock()
    }
    static func invalidate(host: String) {
        lock.lock()
        let keys = pool.keys.filter { $0.hasPrefix(host.lowercased() + "|") }
        for k in keys { pool[k]?.forEach { $0.cancel() }; pool[k] = nil }
        cache[host.lowercased()] = nil
        lock.unlock()
    }

    /// 按域名取数（2.6.7）：专用 PrivacyContext 强制加密 DNS 解析（阿里 DoH），
    /// 按域名直连、不经过被污染的系统解析；TLS 的 SNI 由系统按域名自动设置。
    /// PrivacyContext 这一路抛错时（DoH 不可达等），回落一次到系统解析的 VODService.get。
    /// 注意：不用 NWParameters.PrivacyContext.default，那是进程级，会影响全部 URLSession。
    static func fetchByName(_ url: URL, timeout: TimeInterval = 3) async throws -> Data {
        guard let host = url.host?.lowercased(), !host.isEmpty else { throw VODError.badURL }
        do {
            return try await fetchByNameInner(url, host: host, timeout: timeout)
        } catch let e as CancellationError {
            throw e
        } catch {
            // 2.6.11：失败原因已由 fetchByNameInner 按提供商记过，这里只记回落决定
            VODLog.i("网络", "回落系统解析 \(host)")
            return try await VODService.get(url, timeout: timeout).0
        }
    }

    private static func fetchByNameInner(_ url: URL, host: String, timeout: TimeInterval) async throws -> Data {
        let scheme = url.scheme?.lowercased() ?? "https"
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let key = "\(host)|\(scheme)|name|\(port)"
        // 先试池中保活连接，失败再新建（与 attempt() 同款模式）
        if let pooled = checkout(key), pooled.state == .ready {
            do {
                return try await exchange(conn: pooled, url: url, host: host, port: port, timeout: timeout, ua: nil, poolKey: key)
            } catch {
                pooled.cancel()
            }
        }
        let privacyContext = NWParameters.PrivacyContext(description: "NPTVDoH")
        // 2.6.10：DoH 解析器三家轮换（16:29 日志里单阿里端点成批超时）。
        // 只用实测可用的国内 DoH 端点（wire 格式 /dns-query；bootstrap IP 是各端点域名的实测 A 记录）。
        let resolver = nextPrivacyResolver()
        let resolverName = privacyName(for: resolver.url)
        privacyContext.requireEncryptedNameResolution(true, fallbackResolver: .https(
            URL(string: resolver.url)!,
            serverAddresses: resolver.ips.map { NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: 443) }))
        let conn = makeConnectionByName(host: host, port: port, scheme: scheme, privacyContext: privacyContext)
        do {
            let d = try await exchange(conn: conn, url: url, host: host, port: port, timeout: timeout, ua: nil, poolKey: key)
            VODLog.i("网络", "DoH 加密解析胜出 \(host)（\(scheme)，按域名直连 · \(resolverName)）")
            return d
        } catch {
            // 2.6.11：失败按提供商记（哪家解析器取数失败），取消不记；回落决定由 fetchByName 记
            if error is CancellationError { throw error }
            VODLog.w("网络", "DoH 加密解析取数失败（\(resolverName)：\(VODService.describe(error))）")
            throw error
        }
    }

    /// PrivacyContext 轮换解析器 URL → 提供商名（2.6.11：分提供商归属）
    private static func privacyName(for urlString: String) -> String {
        if urlString.contains("alidns") { return "阿里" }
        if urlString.contains("doh.pub") { return "腾讯" }
        if urlString.contains("360.cn") { return "360" }
        return "订阅"
    }

    /// 2.6.10：PrivacyContext 的 DoH 解析器轮换表（wire 格式 /dns-query）：
    /// 阿里 dns.alidns.com（223.5.5.5/223.6.6.6）、腾讯 doh.pub（1.12.12.12/120.53.53.53）、
    /// 360 doh.360.cn（101.198.192.33/101.198.193.29）。bootstrap IP 均由阿里 DoH 实测解析得到。
    /// 114DNS / 百度 / CNNIC 无公开可用的 DoH（见 providers 注释），不在此表。
    private static let privacyResolvers: [(url: String, ips: [String])] = [
        ("https://dns.alidns.com/dns-query", ["223.5.5.5", "223.6.6.6"]),
        ("https://doh.pub/dns-query", ["1.12.12.12", "120.53.53.53"]),
        ("https://doh.360.cn/dns-query", ["101.198.192.33", "101.198.193.29"]),
    ]
    private static var privacyRoundRobin = 0

    /// 2.6.10：轮换取下一个解析器（调用间均分三家；单家超时不影响下一跳）。
    private static func nextPrivacyResolver() -> (url: String, ips: [String]) {
        lock.lock(); defer { lock.unlock() }
        let r = privacyResolvers[privacyRoundRobin % privacyResolvers.count]
        privacyRoundRobin += 1
        return r
    }

    /// DoH-IP 取数：解析 IP 池（A + AAAA 全量，v6 在前交错，上次通的 IP 队首）→
    /// 前 6 个 IP 错峰 250ms 竞速建连发请求，先成功者胜，赢家记下来下次优先用。
    static func fetch(_ url: URL, timeout: TimeInterval = 5, ua: String? = nil) async throws -> Data {
        guard let host = url.host?.lowercased(), !host.isEmpty else { throw VODError.badURL }
        // 2.6.9：域名不存在（各家 DoH 一致回答 NXDOMAIN/NODATA）直接报死域名，不再反复解析重试；
        // 只是 DoH 不可达时 resolve() 内部已回落过系统解析，这里拿到的空就是系统解析也失败。
        let r = await resolve(host)
        if r.noSuchDomain {
            VODLog.w("网络", "DoH：\(host) 域名不存在（NXDOMAIN），不再重试解析")
            throw VODError.network("域名不存在")
        }
        let ips = r.ips
        guard !ips.isEmpty else { throw VODError.network("DoH 解析不到 \(host)") }
        lock.lock()
        let cooled = ipCooldown.filter { Date().timeIntervalSince($0.value) < 300 }
        lock.unlock()
        let remembered = VODProbeCache.Store.shared.goodIP(forHost: host)
        var candidates = Array(ips.filter { cooled[$0] == nil }.prefix(6))
        if candidates.isEmpty { candidates = Array(ips.prefix(3)) }
        // 2.6.11：竞速明细——每个 IP 的尝试结果都记下来，胜出/全部失败时记一行汇总
        // （一行一个 host：IP、v4/v6、结果、延迟、胜出者、是否用了记住的好 IP），
        // 不刷屏；失败被吞掉的腿不再无声。
        struct IPRaceResult { let ip: String; let ms: Int; let data: Data?; let error: Error? }
        var lastError: Error = VODError.timeout
        var outcomes: [IPRaceResult] = []
        let winner: (data: Data, ip: String)? = await withTaskGroup(of: IPRaceResult.self) { g in
            for (i, ip) in candidates.enumerated() {
                g.addTask {
                    let t0 = Date()
                    do {
                        if i > 0 { try await Task.sleep(nanoseconds: UInt64(i) * 250_000_000) }
                        let d = try await attempt(url: url, host: host, ip: ip, timeout: timeout, ua: ua)
                        return IPRaceResult(ip: ip, ms: VODLog.ms(t0), data: d, error: nil)
                    } catch {
                        lock.lock(); ipCooldown[ip] = Date(); lock.unlock()
                        // 记下的 IP 又不通了就清掉（下次重新按解析顺序试，不钉死 IP）
                        if ip == remembered { VODProbeCache.Store.shared.clearGoodIP(host: host) }
                        return IPRaceResult(ip: ip, ms: VODLog.ms(t0), data: nil, error: error)
                    }
                }
            }
            for await r in g {
                outcomes.append(r)
                if let d = r.data {
                    // 赢家记下来：下次解析排序时提到队首（持久化 24 小时）
                    VODProbeCache.Store.shared.recordGoodIP(host: host, ip: r.ip)
                    g.cancelAll()
                    return (d, r.ip)
                }
                lastError = r.error ?? VODError.timeout
            }
            return nil
        }
        // 汇总行：已出结果的腿按候选顺序排，没跑完的腿记“未试”
        let results: [(ip: String, v6: Bool, result: String, ms: Int?)] = candidates.map { ip in
            if let o = outcomes.first(where: { $0.ip == ip }) {
                return (ip: ip, v6: ip.contains(":"), result: o.data != nil ? "通" : ipFailureText(o.error), ms: o.ms)
            }
            return (ip: ip, v6: ip.contains(":"), result: "未试", ms: nil)
        }
        if let w = winner {
            VODLog.i("网络", VODLog.multiIPLine(host: host, results: results, winner: w.ip, remembered: remembered))
            return w.data
        }
        VODLog.w("网络", VODLog.multiIPLine(host: host, results: results, winner: nil, remembered: remembered))
        throw lastError
    }

    /// 多 IP 竞速里单个 IP 的失败文案（2.6.11：逐 IP 结果）：超时 / 拒绝 / TLS 失败 / 取消 / 失败
    private static func ipFailureText(_ e: Error?) -> String {
        guard let e else { return "失败" }
        if e is CancellationError { return "取消" }
        if let v = e as? VODError {
            switch v {
            case .timeout: return "超时"
            case .tls: return "TLS 失败"
            case .network(let m):
                return (m.contains("拒绝") || m.contains("refused")) ? "拒绝" : "失败"
            default: return "失败"
            }
        }
        if let u = e as? URLError {
            switch u.code {
            case .timedOut: return "超时"
            case .cannotConnectToHost: return "拒绝"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: return "TLS 失败"
            case .cancelled: return "取消"
            default: return "失败"
            }
        }
        let d = String(describing: e)
        if d.contains("timed out") || d.contains("Timeout") { return "超时" }
        if d.contains("refused") { return "拒绝" }
        if d.contains("TLS") || d.contains("certificate") { return "TLS 失败" }
        return "失败"
    }

    private static func attempt(url: URL, host: String, ip: String, timeout: TimeInterval, ua: String?) async throws -> Data {
        let scheme = url.scheme?.lowercased() ?? "https"
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let key = "\(host)|\(scheme)|\(ip)|\(port)"
        // 先试池中保活连接，失败再新建
        if let pooled = checkout(key), pooled.state == .ready {
            do {
                return try await exchange(conn: pooled, url: url, host: host, port: port, timeout: timeout, ua: ua, poolKey: key)
            } catch {
                pooled.cancel()
            }
        }
        let conn = makeConnection(host: host, ip: ip, port: port, scheme: scheme)
        let d = try await exchange(conn: conn, url: url, host: host, port: port, timeout: timeout, ua: ua, poolKey: key)
        // 2.6.11：胜出由 fetch() 的竞速汇总行记（带逐 IP 结果），这里不再单记
        return d
    }

    private static func makeConnection(host: String, ip: String, port: Int, scheme: String) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 4
        tcp.enableKeepalive = true
        let params: NWParameters
        if scheme == "https" {
            let tls = NWProtocolTLS.Options()
            // SNI 与证书校验都按原主机名：直连 IP 只是绕开污染 DNS，不伪装、不关校验
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }
        params.allowLocalEndpointReuse = true
        return NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: params)
    }

    /// 按域名建连（2.6.7，fetchByName 用）：域名直连，TLS 的 SNI 由系统按域名自动设置，
    /// 不要手动 set_tls_server_name（那是给 IP 直连用的）；解析走所给 PrivacyContext 的加密 DNS。
    private static func makeConnectionByName(host: String, port: Int, scheme: String, privacyContext: NWParameters.PrivacyContext) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 4
        tcp.enableKeepalive = true
        let params: NWParameters
        if scheme == "https" {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }
        params.allowLocalEndpointReuse = true
        params.setPrivacyContext(privacyContext)
        return NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: params)
    }

    /// 在一条连接上发 GET 并读完整响应；可复用则回池。
    private static func exchange(conn: NWConnection, url: URL, host: String, port: Int,
                                 timeout: TimeInterval, ua: String?, poolKey: String) async throws -> Data {
        let path = url.path.isEmpty ? "/" : url.path
        let target = url.query.map { "\(path)?\($0)" } ?? path
        let hostHeader = (port == 80 || port == 443) ? host : "\(host):\(port)"
        let req = "GET \(target) HTTP/1.1\r\n"
            + "Host: \(hostHeader)\r\n"
            + "User-Agent: \(ua ?? VODService.userAgent)\r\n"
            + "Accept: */*\r\n"
            + "Accept-Language: zh-CN,zh-Hans;q=0.9\r\n"
            + "Accept-Encoding: gzip, identity\r\n"
            + "Connection: keep-alive\r\n\r\n"
        let raw: Data = try await withCheckedThrowingContinuation { cont in
            let box = ResumeBox(cont)
            let queue = DispatchQueue(label: "nptv.doh")
            let timer = DispatchWorkItem {
                conn.cancel()
                box.resume(throwing: VODError.timeout)
            }
            queue.asyncAfter(deadline: .now() + timeout, execute: timer)
            var buf = Data()
            var sent = false
            let sentLock = NSLock()
            func sendOnce() {
                sentLock.lock()
                if sent { sentLock.unlock(); return }
                sent = true
                sentLock.unlock()
                conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                    if err != nil {
                        timer.cancel()
                        box.resume(throwing: VODError.network("DoH-IP 发送失败"))
                    } else {
                        receive()
                    }
                })
            }
            func receive() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let data, !data.isEmpty { buf.append(data) }
                    if let parsed = tryParse(buf), parsed.complete {
                        timer.cancel()
                        box.resume(returning: buf)
                        return
                    }
                    if isComplete || error != nil {
                        timer.cancel()
                        if buf.isEmpty {
                            box.resume(throwing: error != nil ? VODError.network("DoH-IP 连接失败") : VODError.timeout)
                        } else {
                            box.resume(returning: buf)
                        }
                        return
                    }
                    receive()
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    sendOnce()
                case .failed, .cancelled:
                    timer.cancel()
                    box.resume(throwing: VODError.network("DoH-IP 连接失败"))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            // 池中已 ready 的连接 stateUpdateHandler 不会再触发 ready，主动发一次
            if conn.state == .ready { sendOnce() }
        }
        conn.stateUpdateHandler = nil
        guard let parsed = tryParse(raw) else { conn.cancel(); throw VODError.unreadable }
        // 重定向：同主机跟随一次，跨主机拒绝乱跟随（百度那类）
        if [301, 302, 303, 307, 308].contains(parsed.status), let loc = parsed.headers["location"] {
            conn.cancel()
            guard let next = URL(string: loc, relativeTo: url)?.absoluteURL,
                  next.host?.lowercased() == host else { throw VODError.html }
            return try await fetch(next, timeout: timeout, ua: ua)
        }
        guard (200..<400).contains(parsed.status) else {
            conn.cancel()
            throw VODError.http(parsed.status)
        }
        var body = parsed.body
        if (parsed.headers["content-encoding"] ?? "").lowercased().contains("gzip") {
            guard let inflated = gunzip(body) else { conn.cancel(); throw VODError.unreadable }
            body = inflated
        }
        if parsed.reusable { checkin(poolKey, conn) } else { conn.cancel() }
        return body
    }

    struct Parsed {
        var status: Int
        var headers: [String: String]
        var body: Data
        var complete: Bool
        var reusable: Bool
    }

    static func tryParse(_ buf: Data) -> Parsed? {
        let sep = Data("\r\n\r\n".utf8)
        guard let r = buf.range(of: sep) else { return nil }
        let headData = buf[..<r.lowerBound]
        guard let head = String(data: headData, encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let i = line.firstIndex(of: ":") else { continue }
            let k = line[..<i].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
        var body = Data(buf[r.upperBound...])
        var complete = false
        var reusable = !(headers["connection"] ?? "").lowercased().contains("close")
        if (headers["transfer-encoding"] ?? "").lowercased().contains("chunked") {
            if let decoded = decodeChunked(body) {
                body = decoded
                complete = true
            }
        } else if let len = headers["content-length"].flatMap(Int.init) {
            if body.count >= len {
                body = Data(body.prefix(len))
                complete = true
            }
        } else {
            reusable = false   // 无长度只能读到关闭，不可复用
        }
        return Parsed(status: status, headers: headers, body: body, complete: complete, reusable: reusable && complete)
    }

    private static func decodeChunked(_ data: Data) -> Data? {
        var out = Data()
        var idx = data.startIndex
        while true {
            guard let lineEnd = data.range(of: Data("\r\n".utf8), in: idx..<data.endIndex) else { return nil }
            let sizeText = String(data: data[idx..<lineEnd.lowerBound], encoding: .utf8) ?? ""
            let size = Int(sizeText.split(separator: ";").first ?? "", radix: 16) ?? -1
            if size < 0 { return nil }
            let start = lineEnd.upperBound
            if size == 0 { return out }
            guard data.distance(from: start, to: data.endIndex) >= size + 2 else { return nil }
            out.append(data[start..<data.index(start, offsetBy: size)])
            idx = data.index(start, offsetBy: size + 2)
        }
    }

    /// gzip 解压：剥 gzip 头尾后用 Compression 的 raw deflate。
    private static func gunzip(_ data: Data) -> Data? {
        #if canImport(Compression)
        let b = [UInt8](data)
        guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let flg = b[3]
        var i = 10
        if flg & 0x04 != 0 {   // FEXTRA
            guard i + 2 <= b.count else { return nil }
            i += 2 + Int(b[i]) + Int(b[i + 1]) * 256
        }
        if flg & 0x08 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 }   // FNAME
        if flg & 0x10 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 }   // FCOMMENT
        if flg & 0x02 != 0 { i += 2 }   // FHCRC
        guard i < b.count - 8 else { return nil }
        let payload = Data(b[i..<(b.count - 8)])
        let isize = Int(b[b.count - 4]) | Int(b[b.count - 3]) << 8 | Int(b[b.count - 2]) << 16 | Int(b[b.count - 1]) << 24
        let cap = max(isize, payload.count * 4, 65536)
        var dst = [UInt8](repeating: 0, count: cap)
        let n = payload.withUnsafeBytes { src -> Int in
            guard let base = src.baseAddress else { return 0 }
            return compression_decode_buffer(&dst, cap, base.assumingMemoryBound(to: UInt8.self), payload.count, nil, COMPRESSION_ZLIB)
        }
        guard n > 0 else { return nil }
        return Data(dst.prefix(n))
        #else
        return nil
        #endif
    }

    /// continuation 只 resume 一次（超时/失败/成功竞速防崩）
    private final class ResumeBox {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Data, Error>?
        init(_ c: CheckedContinuation<Data, Error>) { cont = c }
        func resume(returning d: Data) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            c?.resume(returning: d)
        }
        func resume(throwing e: Error) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            c?.resume(throwing: e)
        }
    }
}
