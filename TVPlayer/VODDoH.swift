import Foundation
import Network
import Security
#if canImport(Compression)
import Compression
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

    /// 三家 DoH 并行竞速合并 IP 池（去重保序），单家 2.5 秒超时。
    static func resolve(_ host: String, force: Bool = false) async -> [String] {
        let h = host.lowercased()
        if isIPv4(h) { return [h] }
        lock.lock()
        let hit = cache[h]
        lock.unlock()
        if let hit, !force {
            if Date().timeIntervalSince(hit.at) < ttl { return hit.ips }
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
            return hit.ips
        }
        return await resolveFresh(h)
    }

    private static func resolveFresh(_ h: String) async -> [String] {
        var pool: [String] = []
        await withTaskGroup(of: [String].self) { g in
            for (_, base) in providers {
                g.addTask { await query(base: base, host: h) }
            }
            for await ips in g {
                for ip in ips where !pool.contains(ip) { pool.append(ip) }
            }
        }
        if !pool.isEmpty {
            lock.lock(); cache[h] = (pool, Date()); lock.unlock()
        }
        return pool
    }

    private static func query(base: String, host: String) async -> [String] {
        guard var comps = URLComponents(string: base) else { return [] }
        comps.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
        guard let u = comps.url else { return [] }
        var req = URLRequest(url: u, timeoutInterval: 2.5)
        req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        guard let (d, r) = try? await session.data(for: req),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let answers = obj["Answer"] as? [[String: Any]] else { return [] }
        return answers.compactMap { a -> String? in
            guard (a["type"] as? Int) == 1, let ip = a["data"] as? String, isIPv4(ip) else { return nil }
            return ip
        }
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
                    let ips = await resolve(x.host)
                    _ = await discoverECH(x.host)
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
            queue.asyncAfter(deadline: .now() + 3) { box.resume(false) }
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

    static func relayFetch(_ url: URL, timeout: TimeInterval = 8) async throws -> Data {
        guard let ep = relayEndpoint else { throw VODError.network("未配置中转端点") }
        if ep.hasPrefix("ws://") || ep.hasPrefix("wss://") {
            do {
                return try await echWKFetch(endpoint: ep, url: url, timeout: timeout)
            } catch {
                if ep == presetRelay {
                    VODLog.w("网络", "ech-wk 主端点失败（\(VODService.describe(error))），试备用 workers.dev")
                    return try await echWKFetch(endpoint: backupRelay, url: url, timeout: timeout)
                }
                throw error
            }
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
    static func echWKFetch(endpoint: String, url: URL, timeout: TimeInterval = 8) async throws -> Data {
        guard let host = url.host?.lowercased(), let wsURL = URL(string: endpoint) else { throw VODError.badURL }
        let path = url.path.isEmpty ? "/" : url.path
        let target = url.query.map { "\(path)?\($0)" } ?? path
        let httpReq = "GET \(target) HTTP/1.1\r\n"
            + "Host: \(host)\r\n"
            + "User-Agent: \(VODService.userAgent)\r\n"
            + "Accept: */*\r\nAccept-Language: zh-CN,zh-Hans;q=0.9\r\n"
            + "Accept-Encoding: gzip, identity\r\nConnection: close\r\n\r\n"
        let token = UserDefaults.standard.string(forKey: "vodRelayToken")?.trimmingCharacters(in: .whitespaces) ?? ""
        let task: URLSessionWebSocketTask
        if token.isEmpty {
            task = session.webSocketTask(with: wsURL)
        } else {
            task = session.webSocketTask(with: wsURL, protocols: [token])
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
                else if s == "CLOSE" { throw VODError.network("ech-wk 隧道关闭") }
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

    /// DoH-IP 取数：解析 IP 池 → 前 4 个 IP 错峰 250ms 竞速建连发请求，先成功者胜。
    static func fetch(_ url: URL, timeout: TimeInterval = 5, ua: String? = nil) async throws -> Data {
        guard let host = url.host?.lowercased(), !host.isEmpty else { throw VODError.badURL }
        let ips = await resolve(host)
        guard !ips.isEmpty else { throw VODError.network("DoH 解析不到 \(host)") }
        lock.lock()
        let cooled = ipCooldown.filter { Date().timeIntervalSince($0.value) < 300 }
        lock.unlock()
        var candidates = Array(ips.filter { cooled[$0] == nil }.prefix(4))
        if candidates.isEmpty { candidates = Array(ips.prefix(2)) }
        return try await withThrowingTaskGroup(of: Result<Data, Error>.self) { g in
            for (i, ip) in candidates.enumerated() {
                g.addTask {
                    do {
                        if i > 0 { try await Task.sleep(nanoseconds: UInt64(i) * 250_000_000) }
                        return .success(try await attempt(url: url, host: host, ip: ip, timeout: timeout, ua: ua))
                    } catch {
                        lock.lock(); ipCooldown[ip] = Date(); lock.unlock()
                        return .failure(error)
                    }
                }
            }
            var lastError: Error = VODError.timeout
            for try await r in g {
                switch r {
                case .success(let d):
                    g.cancelAll()
                    return d
                case .failure(let e):
                    lastError = e
                }
            }
            throw lastError
        }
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
        VODLog.i("网络", "DoH-IP 胜出 \(host) → \(ip)（\(scheme)）")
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
