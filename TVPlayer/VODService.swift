import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// 影视源网络请求：分类、列表、搜索、详情、测速、剧集地址解析。只用 Foundation，可以在 Linux 上编译测试。

/// 2.6.8：暖连接等待首字节采集器（复用 Latency.swift 的 MetricsCatcher 模式）：
/// URLSessionTaskMetrics 只在任务完成后经 delegate 回调拿到；每次探测传一个 collector
/// 给 bytes(for:delegate:)，取 isReusedConnection 的事务的 responseStartDate − requestEndDate。
/// 注意：fetchStartDate → responseStartDate 是冷启动 TTFB（含 DNS + TCP + TLS），不要用它当延迟；
/// resourceFetchType == .localCache 的事务延迟为 0，不可当真；自定义 URLProtocol 的任务可能拿不到指标。
final class TTFBCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var metrics: URLSessionTaskMetrics?

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock(); self.metrics = metrics; lock.unlock()
    }

    /// 是否已有指标（供调用方轮询等待）。
    var hasMetrics: Bool {
        lock.lock(); defer { lock.unlock() }
        return metrics != nil
    }

    /// 暖连接等待首字节（毫秒）；冷连接（isReusedConnection == false）或本地缓存事务返回 nil。
    var warmTTFB: Int? {
        lock.lock(); defer { lock.unlock() }
        guard let m = metrics else { return nil }
        for t in m.transactionMetrics {
            guard t.isReusedConnection, t.resourceFetchType != .localCache else { continue }
            if let s = t.requestEndDate, let e = t.responseStartDate {
                return max(0, Int(e.timeIntervalSince(s) * 1000))
            }
        }
        return nil
    }

    /// 等指标回来（跳出 bytes 循环即释放迭代器、断开连接，指标随后经 delegate 回到；
    /// 最多等 300ms，通常立即到），等不到就当本次无暖样本。
    func waitWarmTTFB() async -> Int? {
        for _ in 0..<6 {
            if hasMetrics { return warmTTFB }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return warmTTFB
    }
}


enum VODService {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// 独立的会话：不用系统缓存（接口内容经常变），每个主机并发不超过 6
    /// ephemeral：无 cookie/缓存残留（WAF 挑战 cookie 污染会让后续请求一直被拦）；
    /// waitsForConnectivity 必须关（开着会在无网/弱网时挂起等连接，看起来就是整段超时）；
    /// 允许昂贵/受限网络（蜂窝/低数据模式下影视源也要能测）；multipath handover 让 Wi-Fi/蜂窝切换不断连。
    /// 注：Safari 能打开而 URLSession 超时的主机（量子 cj.lziapi.com 实测），差异在 WebKit 通道
    /// （Private Relay 只走 Safari、Happy Eyeballs IPv6 回退、HTTP3/TLS 指纹），这类靠网页通道兜底。
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 30
        c.httpMaximumConnectionsPerHost = 6
        c.waitsForConnectivity = false
        c.allowsExpensiveNetworkAccess = true
        c.allowsConstrainedNetworkAccess = true
        // 2.5.0：不设 multipathServiceType——自签 / 侧载证书没有 Multipath 授权
        return URLSession(configuration: c)
    }()

    /// 2.6.7 轻探测专用会话：只读前 4KB 就断开，不等整包、不占长超时。
    /// 与播放 session 分开（播放仍用 15/30 秒长超时）；并发放宽到 16（每源
    /// 两条竞速腿、检测并发 6 时也不互相挤占），其余与 session 同款写法。
    static let probeSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForRequest = 3
        c.timeoutIntervalForResource = 8
        c.httpMaximumConnectionsPerHost = 16
        c.waitsForConnectivity = false
        c.allowsExpensiveNetworkAccess = true
        c.allowsConstrainedNetworkAccess = true
        return URLSession(configuration: c)
    }()

    /// 超时日志去重：同一主机一轮检测只记一行（以前要么刷屏、要么被取消静默吞掉完全没行）
    private static let timeoutLogLock = NSLock()
    private static var timeoutLoggedHosts = Set<String>()

    static func resetTimeoutLog() {
        timeoutLogLock.lock(); timeoutLoggedHosts.removeAll(); timeoutLogLock.unlock()
    }

    private static func logTimeoutOnce(_ url: URL, _ text: String) {
        let host = url.host?.lowercased() ?? url.absoluteString
        timeoutLogLock.lock()
        let first = timeoutLoggedHosts.insert(host).inserted
        timeoutLogLock.unlock()
        if first { VODLog.e("网络", text) }
    }

    /// 2.6.9 Single-Flight：同一 URL 在途只发一份（ysc-helper sf_map / purefence actor 形态）。
    /// 共享任务是非结构化 Task：等待者取消不取消它（取消只断开等待者）；失败不缓存，
    /// 错误原样抛给每个等待者（不归 nil，退避才能区分超时/DNS/证书）；只去重“同时在途”的，
    /// 顺序发出的两次请求各跑各的（采样那种就靠这个）。
    private actor FlightBoard {
        static let shared = FlightBoard()
        private var inflight: [String: Task<(Data, HTTPURLResponse), Error>] = [:]
        func flight(for key: String, make: @Sendable @escaping () async throws -> (Data, HTTPURLResponse)) async throws -> (Data, HTTPURLResponse) {
            if let t = inflight[key] { return try await t.value }
            let t = Task { try await make() }
            inflight[key] = t
            do {
                let r = try await t.value
                inflight[key] = nil
                return r
            } catch {
                inflight[key] = nil
                throw error
            }
        }
    }

    /// 2.6.9：默认超时 12 秒 → 8 秒；同一 URL 并发只发一份（见 FlightBoard）。
    static func get(_ url: URL, timeout: TimeInterval = 8, range: Bool = false, headers: [String: String] = [:],
                    ua: String? = nil) async throws -> (Data, HTTPURLResponse) {
        let key = VODProbeCache.flightKey(url: url, range: range, ua: ua ?? userAgent, headers: headers)
        return try await FlightBoard.shared.flight(for: key) {
            try await getUnshared(url, timeout: timeout, range: range, headers: headers, ua: ua)
        }
    }

    private static func getUnshared(_ url: URL, timeout: TimeInterval, range: Bool, headers: [String: String],
                                    ua: String?) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(ua ?? userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if range { req.setValue("bytes=0-4095", forHTTPHeaderField: "Range") }
        let t0 = Date()
        do {
            // 2.6.9：总 deadline 硬上限——URLSession 自己的超时是“包间 idle”，DNS 卡住或
            // 服务器一字节一字节喂时它不管用；withTimeout 到时真取消（FongMi bindDeadline 形态）。
            let (d, r) = try await withTimeout(timeout) { try await session.data(for: req) }
            guard let h = r as? HTTPURLResponse else { throw VODError.network("no response") }
            guard (200..<400).contains(h.statusCode) else { throw VODError.http(h.statusCode) }
            VODLog.i("网络", "\(h.statusCode) · \(VODLog.ms(t0)) ms · \(d.count) 字节 · \(VODLog.short(url))")
            return (d, h)
        } catch let e as VODError {
            VODLog.e("网络", "\(describe(e)) · \(VODLog.ms(t0)) ms · \(VODLog.short(url))")
            throw e
        } catch let e as URLError {
            let elapsed = Date().timeIntervalSince(t0)
            if e.code == .cancelled {
                // 竞速主动取消不记；但已经等满超时才被外层取消的，其实是超时，必须留一行（每主机一行）
                if elapsed >= timeout * 0.9 {
                    logTimeoutOnce(url, "超时（等满 \(Int(elapsed * 1000)) ms 无响应，被外层取消）· \(VODLog.short(url))")
                }
            } else if e.code == .timedOut {
                logTimeoutOnce(url, "超时（等满 \(Int(elapsed * 1000)) ms 无响应）· \(VODLog.short(url))")
            } else {
                // 2.6.11：-1000 改全——原始网络错误行也打重写后的文案（2.6.10 只改了抛出，
                // 这行还打系统原话“错误的URL”）；其他错误码保持系统原话。
                VODLog.e("网络", "\(VODLog.networkErrorText(code: e.code.rawValue, localized: e.localizedDescription)) · \(VODLog.ms(t0)) ms · \(VODLog.short(url))")
                if e.code == .badURL {
                    // 2.6.10：-1000 不是 URL 本身坏——ahjiuman 一案已用真实拼装代码复现：
                    // normalize/url/flipped 全链路拼出的 URL 字节干净、Linux 上同 URL 能拿到 200，
                    // 只是公开 DNS 解析到的 IP（154.194.148.181）对所有路径都回 openresty 404。
                    // -1000 是请求在联网前就被系统拒绝（本机解析/发起环节），码点照打、供定位。
                    let codes = url.absoluteString.unicodeScalars.prefix(90).map { String(format: "%04X", $0.value) }.joined(separator: " ")
                    VODLog.e("网络", "-1000 原始码点：\(codes)")
                }
            }
            if e.code == .timedOut { throw VODError.timeout }
            if isTLS(e.code) { throw VODError.tls }
            // 2.6.10：-1000 不叫“错误的URL”（URL 已证干净）；叫“无法发起请求”，
            // 进 isNetworkFailureMessage，熔断器按 host 记账——同一 host 连着 -1000 就是直连走不通。
            if e.code == .badURL { throw VODError.network("无法发起请求") }
            throw VODError.network(e.localizedDescription)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            VODLog.e("网络", "\(error) · \(VODLog.short(url))")
            throw error
        }
    }

    /// TLS / 证书错误（-1200 / -1201 / -1202 / -1203 / -1204 / -1205 / -1206）
    static func isTLS(_ c: URLError.Code) -> Bool {
        switch c {
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            return true
        default:
            return false
        }
    }

    /// 2.6.8：证书失败（isTLS 的子集，不含通用 TLS 失败）：单独归类为“证书问题”，
    /// 不记成“慢”；URLSession 保持默认证书校验，不学 TVBox 信任一切。
    static func isCert(_ c: URLError.Code) -> Bool {
        switch c {
        case .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired:
            return true
        default:
            return false
        }
    }

    /// https 地址换成 http（同一主机、路径、参数）
    static func httpURL(_ u: URL) -> URL? {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false), c.scheme?.lowercased() == "https" else { return nil }
        c.scheme = "http"
        if c.port == 443 { c.port = nil }
        return c.url
    }

    /// http ↔ https 翻转（备用通道重试用：有的主机只通其中一种）
    static func flippedSchemeURL(_ u: URL) -> URL? {
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false), let scheme = c.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = c.host, !host.isEmpty else { return nil }
        if scheme == "https" {
            c.scheme = "http"
            if c.port == 443 { c.port = nil }
        } else {
            c.scheme = "https"
            if c.port == 80 { c.port = nil }
        }
        return c.url
    }

    /// 影视源被自动修正（https 证书坏了改用 http、接口不支持搜索）：VODStore 收到后改源并保存
    static let sourceFixed = Notification.Name("NPTVVODSourceFixed")

    static func postFix(_ s: VODSource, api: String? = nil, noSearch: Bool = false) {
        var info: [String: Any] = ["id": s.id]
        if let a = api { info["api"] = a }
        if noSearch { info["noSearch"] = true }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: sourceFixed, object: nil, userInfo: info)
        }
    }

    /// 带超时的整体限制（DNS 卡住等 URLSession 自己的超时不管用的情况）
    static func withTimeout<T>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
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

    /// 通道模式：检测三轮分开走（第一轮只用记忆通道、第二轮备用、第三轮网页），
    /// 浏览路径一口气走完记忆→备用→网页，检测与浏览行为一致（2.0.9 检测可用点进去超时就是因为不一致）。
    enum PageMode { case first, alt, web, doh, browse, browseAlt }

    /// 2.6.9：浏览取数总入口——总预算 + 每腿短时限 + 直连熔断 + 三路写回。
    /// 总预算 = 站点显式 timeout（有则 min(·, 20)）否则 20 秒（browseBudget）；
    /// 成功/失败都写回同一份健康记录（recordBrowse：成功合并路标、不碰暖 TTFB；
    /// 失败只记证据、不覆盖旧值）；“不支持搜索”与取消不记失败。
    private static func page(_ s: VODSource, _ url: URL?, timeout: TimeInterval = 8,
                             headers: [String: String] = [:], mode: PageMode = .browse,
                             dim: VODProbeCache.BrowseKind = .search) async throws -> VODPage {
        let key = CMSAPI.dedupeKey(s)
        let budget = s.timeout > 0 ? min(s.requestTimeout(timeout), VODProbeCache.browseBudget) : VODProbeCache.browseBudget
        do {
            let (pg, route) = try await withTimeout(budget) {
                try await pageChain(s, url, timeout: timeout, headers: headers, mode: mode, budget: budget)
            }
            VODProbeCache.Store.shared.recordBrowse(forKey: key, ok: true, route: route, kind: dim)
            return pg
        } catch {
            if !(error is CancellationError), !isNoSearchError(error) {
                VODProbeCache.Store.shared.recordBrowse(forKey: key, ok: false, route: "", kind: dim)
            }
            throw error
        }
    }

    private static func isNoSearchError(_ e: Error) -> Bool {
        if case VODError.noSearch = e { return true }
        return false
    }

    /// 2.6.9：取数链（page 的本体，返回页面 + 赢下的路）。
    /// 每腿时限 = min(腿上限, 剩余预算)：直连按健康分 2.5/3.5/5 秒、备用 4 秒、
    /// DoH 4 秒、网页 6 秒、中转 5 秒；顺序仍是直连 → 备用 → DoH → 网页 → 中转，
    /// 中转只在最后（走直连、中转只备选）；直连熔断中时跳过直连腿（不拨、不记失败），
    /// 半开试探由 directAllowed 原子发放 1 个。
    private static func pageChain(_ s: VODSource, _ url: URL?, timeout: TimeInterval,
                                  headers: [String: String], mode: PageMode, budget: TimeInterval) async throws -> (VODPage, String) {
        guard let base = url else { throw VODError.badURL }
        // 2.5.0：站点 header 每次请求都带上（调用方显式给的优先）；站点 timeout 覆盖默认超时
        let headers = s.headers.merging(headers) { _, b in b }
        let timeout = s.requestTimeout(timeout)
        let deadline = Date().addingTimeInterval(budget)
        func remaining() -> TimeInterval { max(0, deadline.timeIntervalSinceNow) }
        /// 腿时限：不超过腿上限，也不超过剩余预算；剩余不足 0.5 秒时直接报超时，不再开新腿。
        func leg(_ cap: TimeInterval) throws -> TimeInterval {
            guard remaining() > 0.5 else { throw VODError.timeout }
            return min(cap, remaining())
        }
        let host = base.host?.lowercased()
        // 直连熔断只拦“主直连腿”（browse/browseAlt/first）；alt 轮本身就是备用腿，不拦；
        // doh/web 分支在下面直接返回，也不走这条判断。
        let checkBreaker = (mode == .browse || mode == .browseAlt || mode == .first)
        let directAllowed = !checkBreaker || host.map { VODProbeCache.Store.shared.directAllowed(host: $0) } ?? true
        // 2.5.0：配置 hosts 映射到的主机：直接走 DoH-IP 通道（按映射 IP 连，SNI / Host 仍是原主机名）
        if mode != .doh, VODConfigExtras.hostMap().lookup(base.host) != nil {
            do { return (try await dohPage(s, base, timeout: leg(min(4, timeout))), "doh") }
            catch { VODLog.w("接口", "\(s.name)：hosts 映射通道失败（\(describe(error))），按常规通道") }
        }
        // 起始通道：alt/web 轮直接翻转；其余先用持久化记忆（重启后 http 主机直通，不再先超时）
        var start = base
        var startUA: String? = nil
        var startKind = "safari"
        switch mode {
        case .alt, .web:
            if let fu = flippedSchemeURL(base) { start = fu }
            startUA = altUserAgent; startKind = "okhttp"
        case .doh:
            break
        case .first, .browse, .browseAlt:
            if let ch = await VODHostMemo.shared.channel(base.host) {
                if ch.scheme == "http", let hu = httpURL(base) { start = hu }
                else if ch.scheme == "https", base.scheme?.lowercased() == "http", let fu = flippedSchemeURL(base) { start = fu }
                if ch.ua == "okhttp" { startUA = altUserAgent; startKind = "okhttp" }
            }
        }
        if mode == .doh {
            let pg = try await dohPage(s, base, timeout: leg(min(4, timeout)))
            await VODHostMemo.shared.mark(base.host, scheme: base.scheme?.lowercased() ?? "https", ua: "doh")
            return (pg, "doh")
        }
        if (mode == .browse || mode == .first),
           let ch = await VODHostMemo.shared.channel(base.host), ch.ua == "doh" {
            do {
                return (try await dohPage(s, base, timeout: leg(min(4, timeout))), "doh")
            } catch {
                if let h = base.host { VODDoH.invalidate(host: h) }
                VODLog.w("接口", "\(s.name)：DoH-IP 记忆通道失效（\(describe(error))），回退直连")
            }
        }
        if mode == .web {
            // 第三轮：网页通道加载翻转后的地址（双超时多半 https 不通，http 在浏览器里再验一次）
            let pg = try await webPage(s, start, timeout: leg(min(6, timeout)))
            await VODHostMemo.shared.mark(base.host, scheme: start.scheme?.lowercased() ?? "https", ua: "web")
            postSchemeFix(s, scheme: start.scheme?.lowercased() ?? "https")
            return (pg, "web")
        }
        // 直连腿时限按健康分分档（分低给更短 deadline，失败即走下一腿）
        let directCap = VODProbeCache.directLegTimeout(score: VODProbeCache.Store.shared.score(forKey: CMSAPI.dedupeKey(s)))
        do {
            if !directAllowed {
                VODLog.w("接口", "\(s.name)：直连熔断中（连续失败已跳闸），跳过直连腿")
                throw VODError.timeout
            }
            let pg = try await fetchPage(s, start, timeout: leg(min(directCap, timeout)), headers: headers, ua: startUA)
            if startKind == "okhttp" || start.scheme?.lowercased() != base.scheme?.lowercased() {
                await VODHostMemo.shared.mark(base.host, scheme: start.scheme?.lowercased() ?? "https", ua: startKind)
            }
            if mode == .alt { postSchemeFix(s, scheme: start.scheme?.lowercased() ?? "http") }
            if checkBreaker, let h = host { VODProbeCache.Store.shared.recordDirectSuccess(host: h) }
            return (pg, startUA != nil || start.scheme?.lowercased() != base.scheme?.lowercased() ? "alt" : "direct")
        } catch {
            let msg = describe(error)
            // 只记真实跑过的直连腿的网络类失败；熔断跳过（directAllowed == false）不记，
            // HTTP/HTML/空内容这些有回包的也不记。
            if checkBreaker, directAllowed, let h = host, VODProbeCache.isNetworkFailureMessage(msg) {
                VODProbeCache.Store.shared.recordDirectFailure(host: h)
            }
            guard mode == .browse || mode == .browseAlt, altEligible(msg) else { throw error }
            // 备用通道：翻转 scheme + okhttp UA（与检测第二轮完全一致）
            if let fu = flippedSchemeURL(start) {
                VODLog.w("接口", "\(s.name)：\(msg)，备用通道重试（\(fu.scheme ?? "") + okhttp）")
                do {
                    let pg = try await fetchPage(s, fu, timeout: leg(min(4, timeout)), headers: headers, ua: altUserAgent)
                    await VODHostMemo.shared.mark(base.host, scheme: fu.scheme?.lowercased() ?? "http", ua: "okhttp")
                    postSchemeFix(s, scheme: fu.scheme?.lowercased() ?? "http")
                    VODLog.i("接口", "\(s.name)：备用通道救回，已记住该主机通道")
                    return (pg, "alt")
                } catch {
                    if mode == .browseAlt { throw error }
                    VODLog.w("接口", "\(s.name)：备用通道也失败（\(describe(error))），试网页通道")
                }
            } else if mode == .browseAlt { throw error }
            // DoH-IP 通道：绕开污染 DNS 直连真实 IP（SNI/证书按原主机名）
            do {
                let pg = try await dohPage(s, base, timeout: leg(min(4, timeout)))
                await VODHostMemo.shared.mark(base.host, scheme: base.scheme?.lowercased() ?? "https", ua: "doh")
                VODLog.i("接口", "\(s.name)：DoH-IP 通道救回，已记住该主机通道")
                return (pg, "doh")
            } catch {
                VODLog.w("接口", "\(s.name)：DoH-IP 通道也失败（\(describe(error))），试网页通道")
            }
            // 网页通道：WKWebView 加载原地址过 JS 挑战
            do {
                let pg = try await webPage(s, base, timeout: leg(min(6, timeout)))
                await VODHostMemo.shared.mark(base.host, scheme: base.scheme?.lowercased() ?? "https", ua: "web")
                VODLog.i("接口", "\(s.name)：网页通道救回")
                return (pg, "web")
            } catch {
                // echproxy 中转最后一层（用户自填 Worker 地址才启用）
                guard VODDoH.relayEndpoint != nil else { throw error }
                let d = try await VODDoH.relayFetch(base, timeout: leg(min(5, timeout)))
                var pg = try CMSParser.parse(d, sourceID: s.id, base: s.api)
                if s.isT4 { pg = t4Fix(pg) }
                VODLog.i("接口", "\(s.name)：echproxy 中转救回")
                return (pg, "relay")
            }
        }
    }

    /// 救回后把源地址 scheme 同步改掉（同站变体由 VODStore 一并改），以后直通
    private static func postSchemeFix(_ s: VODSource, scheme: String) {
        let low = s.api.lowercased()
        if scheme == "http", low.hasPrefix("https://") {
            postFix(s, api: "http://" + String(s.api.dropFirst("https://".count)))
        } else if scheme == "https", low.hasPrefix("http://") {
            postFix(s, api: "https://" + String(s.api.dropFirst("http://".count)))
        }
    }

    /// DoH-IP 通道取数并解析（跳转同主机跟随在 VODDoH 内处理，跨主机拒绝）
    private static func dohPage(_ s: VODSource, _ u: URL, timeout: TimeInterval) async throws -> VODPage {
        let d = try await VODDoH.fetch(u, timeout: timeout)
        if let target = htmlRedirect(d, base: u), target.absoluteString != u.absoluteString,
           target.host?.lowercased() == u.host?.lowercased(),
           let d2 = try? await VODDoH.fetch(target, timeout: min(timeout, 5)), d2.count < 524288 {
            var pg = try CMSParser.parse(d2, sourceID: s.id, base: s.api)
            if s.isT4 { pg = t4Fix(pg) }
            return pg
        }
        var pg = try CMSParser.parse(d, sourceID: s.id, base: s.api)
        if s.isT4 { pg = t4Fix(pg) }
        VODLog.i("接口", "\(s.name)：DoH-IP 通道 \(pg.items.count) 部 · 分类 \(pg.categories.count) 个 · 共 \(pg.total)")
        return pg
    }

    /// 网页通道取数并解析
    private static func webPage(_ s: VODSource, _ u: URL, timeout: TimeInterval) async throws -> VODPage {
        guard let d = await VODWebFetch.fetch(u, timeout: timeout), !d.isEmpty else { throw VODError.timeout }
        var pg = try CMSParser.parse(d, sourceID: s.id, base: s.api)
        if s.isT4 { pg = t4Fix(pg) }
        VODLog.i("接口", "\(s.name)：网页通道 \(pg.items.count) 部 · 分类 \(pg.categories.count) 个 · 共 \(pg.total)")
        return pg
    }

    /// 单次取数+解析（跳转跟随一次）
    private static func fetchPage(_ s: VODSource, _ u: URL, timeout: TimeInterval,
                                  headers: [String: String], ua: String?) async throws -> VODPage {
        var h = headers
        if ua != nil { h["Connection"] = "close" }
        var d = try await get(u, timeout: timeout, headers: h, ua: ua).0
        if let target = htmlRedirect(d, base: u), target.absoluteString != u.absoluteString {
            VODLog.i("接口", "\(s.name)：接口返回跳转页，跟随到 \(VODLog.short(target))")
            if let d2 = try? await get(target, timeout: min(timeout, 6), headers: h, ua: ua).0, d2.count < 524288 { d = d2 }
        }
        do {
            var pg = try CMSParser.parse(d, sourceID: s.id, base: s.api)
            if s.isT4 { pg = t4Fix(pg) }
            VODLog.i("接口", "\(s.name)：\(pg.items.count) 部 · 分类 \(pg.categories.count) 个 · 第 \(pg.page)/\(pg.pageCount) 页 · 共 \(pg.total)")
            return pg
        } catch VODError.noSearch {
            VODLog.w("接口", "\(s.name)：接口回复不支持搜索")
            throw VODError.noSearch
        } catch VODError.html {
            VODLog.e("接口", "\(s.name)：接口返回网页（地址可能已失效）· 内容开头：\(VODLog.preview(d))")
            throw VODError.html
        } catch {
            VODLog.e("接口", "\(s.name)：返回内容解析失败（\(describe(error))）· 内容开头：\(VODLog.preview(d))")
            throw error
        }
    }

    /// HTML 跳转页的目标地址：window.location.replace / location.href / meta refresh
    static func htmlRedirect(_ d: Data, base: URL) -> URL? {
        guard d.count < 65536, let s = VODText.decode(d) else { return nil }
        let head = String(s.prefix(8192))
        guard CMSParser.isHTML(head) || head.lowercased().contains("location") else { return nil }
        let patterns = [
            #"(?:window\.)?location(?:\.href)?\s*=\s*["']([^"']+)["']"#,
            #"location\.replace\(\s*["']([^"']+)["']\s*\)"#,
            #"<meta[^>]+http-equiv\s*=\s*["']?refresh["']?[^>]+content\s*=\s*["'][^"']*?url=([^"'>]+)["']"#,
        ]
        for pat in patterns {
            guard let re = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let ns = head as NSString
            guard let m = re.firstMatch(in: head, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > 1 else { continue }
            // 反转义 \/（JSON 风格写法），再校验：必须有非空主机。
            // 以前 location.href = "https://" + host 这种拼接会抓到半截 "https://"，还真去请求空主机。
            let raw = VODText.decodeEntities(ns.substring(with: m.range(at: 1)))
                .replacingOccurrences(of: "\\/", with: "/")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, !raw.contains(" "),
                  let u = URL(string: raw, relativeTo: base)?.absoluteURL,
                  ["http", "https"].contains(u.scheme?.lowercased() ?? ""),
                  let host = u.host, !host.isEmpty,
                  u.absoluteString != base.absoluteString else { continue }
            // 只跟随同站/同主域跳转：天翼/789 的跳转页指向 baidu.com，曾白下载 1.8MB 首页两次
            let baseHost = base.host?.lowercased() ?? ""
            func root(_ h: String) -> String { h.split(separator: ".").suffix(2).joined(separator: ".") }
            guard host.lowercased() == baseHost || root(host.lowercased()) == root(baseHost) else {
                VODLog.w("接口", "跳转目标是无关第三方主机 \(host)，不跟随")
                continue
            }
            return u
        }
        return nil
    }

    /// type 4 接口经常不给 pagecount：有结果就假定还有下一页（拿到空页时界面会停）
    private static func t4Fix(_ p: VODPage) -> VODPage {
        var x = p
        if x.pageCount <= x.page, !x.items.isEmpty, x.items.count >= 10 { x.pageCount = x.page + 1 }
        return x
    }

    /// 分类（ac=list）。有的接口分类列表很慢，失败时返回空数组，界面照样能看“最新”
    static func categories(_ s: VODSource) async throws -> [VODCategory] {
        try await home(s).categories
    }

    /// 2.5.0：分类 + type 4 筛选条件（首页 filters）。站点 categories 只保留列出的分类、按列出顺序
    static func home(_ s: VODSource) async throws -> (categories: [VODCategory], filters: [String: [VODFilter]]) {
        let p = try await page(s, CMSAPI.classURL(s))
        let cats = VODCategoryFilter.apply(p.categories, names: s.categories)
        if !cats.isEmpty {
            var c = VODPage()
            c.categories = cats
            c.filters = p.filters
            await VODPageCache.shared.put(VODPageCache.classKey(s), c)
        }
        return (cats, p.filters)
    }

    /// 缓存里的筛选条件（不请求网络）
    static func cachedFilters(_ s: VODSource) async -> [String: [VODFilter]] {
        await VODPageCache.shared.get(VODPageCache.classKey(s))?.page.filters ?? [:]
    }

    /// 某个分类的某一页（type = nil：全部最新）。成功的结果写进缓存
    static func list(_ s: VODSource, type: String?, page pg: Int, timeout: TimeInterval = 8,
                     filters: [String: String] = [:]) async throws -> VODPage {
        let p = try await page(s, CMSAPI.listURL(s, type: type, page: pg, filters: filters), timeout: timeout)
        if !p.items.isEmpty || !p.filters.isEmpty {
            await VODPageCache.shared.put(VODPageCache.listKey(s, type: type, page: pg, filters: filters), p)
        }
        return p
    }

    // MARK: 缓存（不请求网络）

    static func cachedList(_ s: VODSource, type: String?, page pg: Int,
                           filters: [String: String] = [:]) async -> (page: VODPage, age: TimeInterval)? {
        await VODPageCache.shared.get(VODPageCache.listKey(s, type: type, page: pg, filters: filters))
    }

    static func cachedCategories(_ s: VODSource) async -> (categories: [VODCategory], age: TimeInterval)? {
        guard let c = await VODPageCache.shared.get(VODPageCache.classKey(s)), !c.page.categories.isEmpty else { return nil }
        return (VODCategoryFilter.apply(c.page.categories, names: s.categories), c.age)
    }

    static func cachedDetail(_ s: VODSource, id: String) async -> (item: VODItem, age: TimeInterval)? {
        guard let c = await VODPageCache.shared.get(VODPageCache.detailKey(s, id: id)), let it = c.page.items.first, it.hasDetail else { return nil }
        return (it, c.age)
    }

    static func search(_ s: VODSource, keyword: String, page pg: Int = 1, timeout: TimeInterval = 8,
                       mode: PageMode = .browse) async throws -> VODPage {
        do {
            return try await page(s, CMSAPI.searchURL(s, keyword: keyword, page: pg), timeout: timeout, mode: mode)
        } catch VODError.noSearch {
            if !s.searchUnsupported {
                VODLog.w("搜索", "\(s.name)：接口不支持搜索，已自动设为不参与全局搜索")
                postFix(s, noSearch: true)
            }
            throw VODError.noSearch
        }
    }

    static func detail(_ s: VODSource, id: String) async throws -> VODItem? {
        // 2.6.9：详情取数记 detail 维证据（权重 2），与列表/搜索（权重 1）分开
        let p = try await page(s, CMSAPI.detailURL(s, ids: [id]), dim: .detail)
        let it = p.items.first { $0.vodID == id } ?? p.items.first
        if let x = it, x.hasDetail {
            var c = VODPage()
            c.items = [x]
            await VODPageCache.shared.put(VODPageCache.detailKey(s, id: id), c)
        }
        return it
    }

    struct Ping: Equatable {
        var ok: Bool
        /// 单腿耗时（毫秒）：赢下探测的那一腿自己的墙钟时间。
        /// 2.6.8 起不再是流水线累计总耗时；显示用的延迟是 ttfbMs，不是这个值。
        var ms: Int
        var total: Int
        var message: String
        /// 列表可用，但接口回复“暂不支持搜索”
        var noSearch = false
        /// 第一轮失败、备用通道（okhttp UA + scheme 翻转）救回来的
        var rescued = false
        /// 第三轮网页通道（WKWebView）救回来的
        var webRescued = false
        /// DoH 加密解析通道（PrivacyContext DoH 按域名直连）救回来的
        var dohRescued = false
        /// 2.6.8：ech-wk 中转救回（与 rescued 区分开——rescued 泛指任一备用腿救回）
        var relayRescued = false
        /// 2.6.8：赢下探测的那条路（direct / alt / doh / relay / web）
        var route = ""
        /// 2.6.8：暖连接等待首字节 3 次中位数（毫秒）；nil = 未测到暖样本，显示“—”
        var ttfbMs: Int? = nil
        /// 2.6.8：暖样本数（0–3；<3 标记“样本不足”）
        var samples = 0
        /// 2.6.8：延迟已过期（>1 小时），显示旧值置灰 + 上次测量时间，后台静默重测
        var stale = false
    }

    /// 备用通道 UA：TVBox / 安卓采集客户端就是这个，很多采集站 WAF 放行它、拦 Safari UA
    static let altUserAgent = "okhttp/4.12.0"

    /// 这种失败值得用备用通道再试一次（超时 / 返回网页挑战页 / HTTP 403·409 / TLS）。
    /// DNS 找不到主机、地址无效、空数据这类换通道也没用，不重试。
    static func altEligible(_ message: String) -> Bool {
        message == "timeout" || message == "html" || message == "tls"
            || ["HTTP 403", "HTTP 409", "HTTP 429", "HTTP 500", "HTTP 502", "HTTP 503"].contains(message)
            || message.contains("中断") || message.contains("无法连接")   // -1005/-1004 换通道可能通
    }

    /// 2.6.8：轻探测（URL 版，供采样复用）：只读前 4KB，返回可用性 + 暖 TTFB
    /// （本次复用了连接才有；首测多为冷连接，ttfbMs 为 nil 是正常的）+ 失败归类
    /// （cert = 证书问题，单独一类，不记成“慢”）。
    static func probeLightURL(_ url: URL, timeout: TimeInterval = 3) async throws -> (ok: Bool, ttfbMs: Int?, failKind: String?) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=0-4095", forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let collector = TTFBCollector()
        do {
            let (bytes, resp) = try await probeSession.bytes(for: req, delegate: collector)
            guard let h = resp as? HTTPURLResponse else {
                return (false, nil, "html")
            }
            guard h.statusCode == 200 || h.statusCode == 206 else {
                return (false, nil, "HTTP \(h.statusCode)")
            }
            var prefix = Data()
            prefix.reserveCapacity(4096)
            for try await b in bytes {
                prefix.append(b)
                if prefix.count >= 4096 { break }
            }
            // 跳出循环即释放迭代器、断开连接，不等整包下完
            guard VODProbeCache.looksLikeCMS(prefix) else { return (false, nil, "html") }
            // 成功才等指标（失败的探测不需要 TTFB）
            let ttfb = await collector.waitWarmTTFB()
            return (true, ttfb, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError {
            if e.code == .timedOut {
                return (false, nil, "timeout")
            }
            if isCert(e.code) {
                return (false, nil, "cert")
            }
            if isTLS(e.code) {
                return (false, nil, "tls")
            }
            // 2.6.12（B4）：DNS / 连接失败单独立类，不归进“超时”桶
            switch e.code {
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost:
                return (false, nil, "dns")
            case .notConnectedToInternet, .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                return (false, nil, "conn")
            default:
                return (false, nil, "conn")
            }
        } catch {
            return (false, nil, "timeout")
        }
    }

    /// 2.6.8：采样——赢下的那条路再补最多 2 个暖样本，显示延迟 = 暖连接等待首字节
    /// 3 次中位数（最多 3 个；不足 3 个取现有暖样本中位数并标记样本不足；
    /// 冷样本永不计入；无暖样本则 ttfbMs = nil，显示“—”）。
    /// 直连/备用腿用 URLSessionTaskMetrics 验暖（isReusedConnection）；DoH/中转腿
    /// 没有 TaskMetrics，走“同一连接池顺序复用的墙钟时间”作暖样本（第 2、3 次即暖样本）。
    private static func sampleLatency(_ s: VODSource, base: Ping) async -> Ping {
        guard base.ok else { return base }
        var warm: [Int] = []
        if let t = base.ttfbMs { warm.append(t) }
        var r = base
        switch base.route {
        case "direct", "alt":
            // 同一 session 顺序再测 2 次：复用连接 → 暖样本
            let probeURL = CMSAPI.probeURL(s)
            let url: URL? = base.route == "alt"
                ? (probeURL.flatMap { flippedSchemeURL($0) } ?? probeURL)
                : probeURL
            for _ in 0..<2 where warm.count < 3 {
                if Task.isCancelled { break }
                guard let u = url else { break }
                guard let p = try? await probeLightURL(u, timeout: 3), p.ok, let t = p.ttfbMs else { continue }
                warm.append(t)
            }
        case "doh":
            guard let url = CMSAPI.probeURL(s) else { break }
            for _ in 0..<2 where warm.count < 3 {
                if Task.isCancelled { break }
                let t0 = Date()
                if (try? await VODDoH.fetchByName(url, timeout: 3)) != nil { warm.append(VODLog.ms(t0)) }
            }
        case "relay":
            guard let url = CMSAPI.probeURL(s) ?? URL(string: CMSAPI.normalize(s.api)) else { break }
            for _ in 0..<2 where warm.count < 3 {
                if Task.isCancelled { break }
                let t0 = Date()
                if (try? await VODDoH.relayFetch(url, timeout: 6)) != nil { warm.append(VODLog.ms(t0)) }
            }
        default:
            break
        }
        if !warm.isEmpty {
            warm.sort()
            r.ttfbMs = warm[warm.count / 2]
            r.samples = warm.count
        } else {
            r.ttfbMs = nil; r.samples = 0
        }
        return r
    }

    /// 2.6.7 轻探测：只读前 4KB 就断开，3 秒判存活（完整 probeOnce 要下整包，
    /// 直连不通时每源等满 5 秒超时，一键检测 42 秒就是这么来的）。
    /// Range + Accept-Encoding: identity：要的是原始字节，不要 gzip（gzip 前 4KB
    /// 看不出是不是 CMS JSON）；HTTP 200/206 且前缀像 CMS 才算通。
    /// message 只用 reasonKey 认的 token：timeout / HTTP n / html / tls / cert / bad url。
    /// 取消重抛 CancellationError（非 throwing 签名写不出这句，所以这里必须是 throws）。
    static func probeLight(_ s: VODSource, timeout: TimeInterval = 3) async throws -> Ping {
        let t0 = Date()
        guard let url = CMSAPI.probeURL(s) else {
            return Ping(ok: false, ms: 0, total: 0, message: "bad url")
        }
        let r = try await probeLightURL(url, timeout: timeout)
        if r.ok {
            return Ping(ok: true, ms: r.ttfbMs ?? VODLog.ms(t0), total: 0, message: "",
                        route: "direct", ttfbMs: r.ttfbMs, samples: r.ttfbMs == nil ? 0 : 1)
        }
        return Ping(ok: false, ms: VODLog.ms(t0), total: 0, message: r.failKind ?? "timeout")
    }

    /// 单次探测：一个请求判可用（JSON ac=list / XML ac=videolist / type4 首页）。
    /// 只有返回了但完全没数据时才用 ac=detail 兜底一次；超时 / 网页 / TLS / HTTP 错误不兜底
    /// （以前每源还要再做 ac=detail 搜索检测，70–146 KB，一键检测大半时间耗在这上面）。
    private static func probeOnce(_ s: VODSource, timeout: TimeInterval, mode: PageMode) async throws -> VODPage {
        var p = try await withTimeout(timeout + 0.5) {
            try await page(s, CMSAPI.probeURL(s), timeout: timeout, mode: mode)
        }
        if p.categories.isEmpty && p.items.isEmpty && p.total <= 0, !s.isT4, !CMSAPI.isXML(s) {
            p = try await withTimeout(timeout + 0.5) {
                try await page(s, CMSAPI.listURL(s, type: nil, page: 1), timeout: timeout, mode: mode)
            }
        }
        if p.categories.isEmpty && p.items.isEmpty && p.total <= 0 { throw VODError.empty }
        return p
    }

    /// 第一轮检测：并发 6、每源 8 秒（2.0.9 并发 12 把手机 DNS/网络打爆，第一轮可用率反而暴跌）
    static func pingFirst(_ s: VODSource, timeout: TimeInterval = 8) async -> Ping {
        let t0 = Date()
        if CMSAPI.isConfigSource(s) {
            VODLog.w("检测", "\(s.name)：这是 TVBox 配置地址，不是影视源接口，不发请求（可多选删除后重新导入配置）· \(VODLog.short(s.api))")
            return Ping(ok: false, ms: 0, total: 0, message: "config")
        }
        do {
            let p = try await probeOnce(s, timeout: timeout, mode: .first)
            return Ping(ok: true, ms: VODLog.ms(t0), total: max(p.total, p.items.count), message: "",
                        noSearch: s.searchUnsupported, route: "direct")
        } catch {
            return Ping(ok: false, ms: VODLog.ms(t0), total: 0, message: describe(error))
        }
    }

    /// 第二轮备用通道（okhttp UA + scheme 翻转），救回即持久化通道记忆 + 同步改源 scheme
    static func pingAlt(_ s: VODSource, timeout: TimeInterval = 8, first: Ping) async -> Ping {
        let t0 = Date()
        do {
            let p = try await probeOnce(s, timeout: timeout, mode: .alt)
            VODLog.i("检测", "\(s.name)：备用通道救回（第一轮 \(first.message)，备用 \(VODLog.ms(t0)) ms），已记住通道")
            return Ping(ok: true, ms: VODLog.ms(t0), total: max(p.total, p.items.count), message: "",
                        noSearch: s.searchUnsupported, rescued: true, route: "alt")
        } catch {
            let m = describe(error)
            VODLog.w("检测", "\(s.name)：备用通道也失败（第一轮 \(first.message)，备用 \(m)）")
            return Ping(ok: false, ms: VODLog.ms(t0), total: 0, message: m)
        }
    }

    /// 第三轮网页通道（WKWebView 过 JS 挑战 / WebKit 网络栈），并发 2、10 秒
    static func pingWeb(_ s: VODSource, timeout: TimeInterval = 8, prev: Ping) async -> Ping {
        let t0 = Date()
        do {
            let p = try await probeOnce(s, timeout: timeout, mode: .web)
            VODLog.i("检测", "\(s.name)：网页通道救回（前两轮 \(prev.message)，网页 \(VODLog.ms(t0)) ms）")
            return Ping(ok: true, ms: VODLog.ms(t0), total: max(p.total, p.items.count), message: "",
                        noSearch: s.searchUnsupported, rescued: true, webRescued: true, route: "web")
        } catch {
            let m = describe(error)
            VODLog.w("检测", "\(s.name)：网页通道也失败（\(m)）")
            return Ping(ok: false, ms: VODLog.ms(t0), total: 0, message: m)
        }
    }

    /// DoH 诊断：用国内 DoH（阿里/腾讯/360 竞速）查 A 记录，区分 DNS 与路由问题。
    /// dns.google 直连超时已弃用。
    static func dohDiagnose(_ s: VODSource) async {
        guard let host = URL(string: CMSAPI.normalize(s.api))?.host?.lowercased() else { return }
        let r = await VODDoH.resolve(host, force: true)
        let ips = r.ips
        if ips.isEmpty {
            if r.noSuchDomain {
                VODLog.w("诊断", "\(s.name) \(host)：DoH 明确回答域名不存在（NXDOMAIN）→ 死域名，不再重试")
            } else {
                VODLog.w("诊断", "\(s.name) \(host)：DoH 不可达且系统解析也失败 → 可能是网络问题，不是域名本身问题")
            }
        } else {
            VODLog.w("诊断", "\(s.name) \(host)：DoH 解析到 \(ips.count) 个 IP（首个 \(ips[0])）但直连/IP 都连不上 → IP 层也被封，只能靠 VPN/服务器中转")
        }
    }

    /// 网页通道并发闸门（最多 3 个 WKWebView 同时跑）
    actor WebGate {
        static let shared = WebGate()
        private var running = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func acquire() async {
            if running < 3 { running += 1; return }
            await withCheckedContinuation { waiters.append($0) }
            running += 1
        }
        func release() {
            running -= 1
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
    }

    /// ech-wk 中转（用户 Worker，WebSocket+ECH 抗 SNI 阻断）：直连失败过的主机
    /// 下次直接走中转（relay-first 入口），或作为链路最后一层。成功返回 rescued
    /// 的 Ping；失败返回带 describe 原因的失败 Ping，调用方决定要不要继续。
    private static func pingRelay(_ s: VODSource, timeout: TimeInterval) async -> Ping {
        guard VODDoH.relayEndpoint != nil else {
            return Ping(ok: false, ms: 0, total: 0, message: "timeout")
        }
        let t0 = Date()
        do {
            let d = try await VODDoH.relayFetch(CMSAPI.probeURL(s) ?? URL(string: CMSAPI.normalize(s.api))!, timeout: timeout)
            let pg = try CMSParser.parse(d, sourceID: s.id, base: s.api)
            if !pg.items.isEmpty || !pg.categories.isEmpty || pg.total > 0 {
                VODLog.i("检测", "\(s.name)：ech-wk 中转救回（\(VODLog.ms(t0)) ms）")
                return Ping(ok: true, ms: VODLog.ms(t0), total: max(pg.total, pg.items.count),
                            message: "", noSearch: s.searchUnsupported, rescued: true, relayRescued: true, route: "relay")
            }
            return Ping(ok: false, ms: VODLog.ms(t0), total: 0, message: "empty")
        } catch {
            VODLog.w("检测", "\(s.name)：ech-wk 中转也失败（\(describe(error))）")
            return Ping(ok: false, ms: VODLog.ms(t0), total: 0, message: describe(error))
        }
    }

    /// 单源流水线（分层并行兜底）：轻探测与 DoH 加密解析并行竞速——直连 1.5 秒未回
    /// 即启动 DoH，不串行干等；都失败再备用（翻转+okhttp）→网页→中转。
    /// 直连失败过的主机（中转救回过）下次直接走中转，不再先等直连超时。
    /// 2.6.7：第一腿改成只读前 4KB 的轻探测（3 秒），第二腿改成按域名连的
    /// PrivacyContext DoH（fetchByName，失败时它内部回落系统解析），不再按 IP
    /// 直连（pingDoH 已删）；每轮结果写进探测缓存。
    static func pingChain(_ s: VODSource) async -> Ping {
        let host = URL(string: CMSAPI.normalize(s.api))?.host
        // 链路结束统一写缓存（成功失败都写）；直连第一腿直接成功（无救回）清掉中转优先标记
        func finish(_ r: Ping) async -> Ping {
            let sampled = await sampleLatency(s, base: r)
            VODProbeCache.Store.shared.store(forKey: CMSAPI.dedupeKey(s), ok: sampled.ok, ms: sampled.ms, message: sampled.message,
                                             route: sampled.route, ttfbMs: sampled.ttfbMs, samples: sampled.samples, measuredAt: Date())
            if sampled.ok, !sampled.rescued, let h = host, !h.isEmpty {
                VODProbeCache.Store.shared.clearRelayFirst(h)
            }
            return sampled
        }
        // 2.6.12（A1）：App 加密接口（api.php/app/）NPTV 没有它的请求格式与解密，
        // 不走整条流水线：直接失败并提示“App 加密接口暂不支持”
        if CMSAPI.isAppAPI(s) {
            return await finish(Ping(ok: false, ms: 0, total: 0, message: "appapi"))
        }
        // 中转优先：这台主机直连失败过（中转救回过），跳过直连/备用/网页直接走中转；
        // 中转失败直接返回，不再回头试直连
        if let h = host, !h.isEmpty, VODDoH.relayEndpoint != nil,
           VODProbeCache.Store.shared.isRelayFirst(h) {
            let r = await pingRelay(s, timeout: 6)
            if r.ok { VODProbeCache.Store.shared.markRelayFirst(h) }
            return await finish(r)
        }
        if let ch = await VODHostMemo.shared.channel(host), ch.ua == "web" {
            await WebGate.shared.acquire()
            let r = await pingWeb(s, timeout: 5, prev: Ping(ok: false, ms: 0, total: 0, message: "timeout"))
            await WebGate.shared.release()
            if r.ok { return await finish(r) }
        }
        if CMSAPI.isConfigSource(s) { return await finish(await pingFirst(s, timeout: 5)) }
        // 2.6.9：直连熔断中时不拨直连腿（半开试探由 directAllowed 原子发放 1 个），
        // 轻探测直接记一次“跳过”，流水线继续走备用/网页/中转；跳过不计失败（腿没跑，
        // 不延长跳闸），也不影响 DoH 腿。直连证据（成功/真实失败）记在竞速结束后。
        let directHost = host?.lowercased()
        let directAllowed = directHost.map { VODProbeCache.Store.shared.directAllowed(host: $0) } ?? true
        let directSkipped = !directAllowed
        if directSkipped {
            VODLog.w("检测", "\(s.name)：直连熔断中，跳过轻探测直连腿")
        }
        // 轻探测 ∥ 延迟启动 DoH 加密解析竞速
        var firstFail: Ping? = nil
        var dohFail: Ping? = nil
        let raced: Ping? = await withTaskGroup(of: (Int, Ping).self) { g in
            g.addTask {
                if !directAllowed {
                    return (0, Ping(ok: false, ms: 0, total: 0, message: "timeout"))
                }
                return (0, (try? await probeLight(s, timeout: 3)) ?? Ping(ok: false, ms: 0, total: 0, message: "cancelled"))
            }
            g.addTask {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if Task.isCancelled { return (1, Ping(ok: false, ms: 0, total: 0, message: "cancelled")) }
                guard let url = CMSAPI.probeURL(s) else {
                    return (1, Ping(ok: false, ms: 0, total: 0, message: "bad url"))
                }
                let legT0 = Date()
                do {
                    let d = try await VODDoH.fetchByName(url, timeout: 3)
                    var pg = try CMSParser.parse(d, sourceID: s.id, base: s.api)
                    if s.isT4 { pg = t4Fix(pg) }
                    guard !pg.items.isEmpty || !pg.categories.isEmpty || pg.total > 0 else {
                        return (1, Ping(ok: false, ms: VODLog.ms(legT0), total: 0, message: "empty"))
                    }
                    VODLog.i("检测", "\(s.name)：DoH 加密解析救回（\(VODLog.ms(legT0)) ms）")
                    return (1, Ping(ok: true, ms: VODLog.ms(legT0), total: max(pg.total, pg.items.count),
                                    message: "", noSearch: s.searchUnsupported, rescued: true, dohRescued: true, route: "doh"))
                } catch is CancellationError {
                    return (1, Ping(ok: false, ms: 0, total: 0, message: "cancelled"))
                } catch {
                    return (1, Ping(ok: false, ms: VODLog.ms(legT0), total: 0, message: describe(error)))
                }
            }
            var winner: Ping? = nil
            for await (idx, r) in g {
                if r.ok { winner = r; g.cancelAll(); break }
                if r.message == "cancelled" { continue }
                if idx == 0 { firstFail = r } else { dohFail = r }
            }
            return winner
        }
        // 2.6.9：直连证据记账（只记真实跑过的腿）：直连赢了 → 熔断器闭合；
        // 直连腿网络类失败 → 连续失败 +1（满 3 次跳闸）；熔断跳过不记。
        // 注意：DoH 赢了也不影响这条——直连腿确实失败了，照记。
        if !directSkipped, let h = directHost {
            if let w = raced, w.route == "direct" {
                VODProbeCache.Store.shared.recordDirectSuccess(host: h)
            } else if let f = firstFail, VODProbeCache.isNetworkFailureMessage(f.message) {
                VODProbeCache.Store.shared.recordDirectFailure(host: h)
            }
        }
        if let raced { return await finish(raced) }
        var r = firstFail ?? dohFail ?? Ping(ok: false, ms: 0, total: 0, message: "timeout")
        if !altEligible(r.message) { return await finish(r) }
        if r.message != "html" {
            r = await pingAlt(s, timeout: 3, first: r)
            if r.ok { return await finish(r) }
        }
        if r.message == "timeout" || r.message == "html" {
            await WebGate.shared.acquire()
            r = await pingWeb(s, timeout: 5, prev: r)
            await WebGate.shared.release()
        }
        if !r.ok, VODDoH.relayEndpoint != nil {
            // ech-wk 中转最后一层（用户 Worker，WebSocket+ECH 抗 SNI 阻断）
            let rr = await pingRelay(s, timeout: 6)
            if rr.ok {
                if let h = host, !h.isEmpty { VODProbeCache.Store.shared.markRelayFirst(h) }
                return await finish(rr)
            }
        }
        return await finish(r)
    }

    /// 测试单个影视源（手动测速）：与一键检测同一条流水线
    static func ping(_ s: VODSource, timeout: TimeInterval = 8, checkSearch: Bool = false) async -> Ping {
        var r = await pingChain(s)
        if r.ok, checkSearch, !s.searchUnsupported, s.searchable {
            do {
                _ = try await withTimeout(6) { try await search(s, keyword: "爱", timeout: 5, mode: .browseAlt) }
            } catch VODError.noSearch {
                r.noSearch = true
            } catch {}
            // 2.6.8：搜索检测不再覆写 r.ms——那是流水线累计总耗时，不是延迟
        }
        return r
    }

    static func describe(_ e: Error) -> String {
        switch e {
        case VODError.timeout: return "timeout"
        case VODError.http(let c): return "HTTP \(c)"
        case VODError.badURL: return "bad url"
        case VODError.empty: return "empty"
        case VODError.unreadable: return "unreadable"
        case VODError.network(let m): return m
        case VODError.html: return "html"
        case VODError.noSearch: return "nosearch"
        case VODError.tls: return "tls"
        default: return "\(e)"
        }
    }

    // MARK: 全局搜索

    struct SearchHit {
        var source: VODSource
        var items: [VODItem]
        var error: String?
        var ms: Int
        /// 接口不支持搜索（不算失败）
        var unsupported = false
    }

    /// 并发搜索所有源：每个源单独超时，谁先回来先显示
    static func searchAll(_ sources: [VODSource], keyword: String, timeout: TimeInterval = 8, maxConcurrent: Int = 10) -> AsyncStream<SearchHit> {
        AsyncStream { cont in
            let task = Task {
                await withTaskGroup(of: SearchHit.self) { g in
                    var it = sources.makeIterator()
                    func add(_ s: VODSource) {
                        g.addTask {
                            let t0 = Date()
                            do {
                                // 2.5.0：站点 timeout 优先
                                let to = s.requestTimeout(timeout)
                                let p = try await withTimeout(to + 0.5) { try await search(s, keyword: keyword, timeout: to, mode: .browseAlt) }
                                return SearchHit(source: s, items: p.items, error: nil, ms: Int(Date().timeIntervalSince(t0) * 1000))
                            } catch VODError.noSearch {
                                return SearchHit(source: s, items: [], error: nil, ms: Int(Date().timeIntervalSince(t0) * 1000), unsupported: true)
                            } catch {
                                return SearchHit(source: s, items: [], error: describe(error), ms: Int(Date().timeIntervalSince(t0) * 1000))
                            }
                        }
                    }
                    for _ in 0..<maxConcurrent { if let s = it.next() { add(s) } }
                    for await hit in g {
                        if Task.isCancelled { break }
                        if hit.unsupported {
                            VODLog.i("搜索", "「\(keyword)」\(hit.source.name)：接口不支持搜索 · \(hit.ms) ms")
                        } else if let err = hit.error {
                            VODLog.w("搜索", "「\(keyword)」\(hit.source.name)：失败（\(err)）· \(hit.ms) ms")
                        } else {
                            VODLog.i("搜索", "「\(keyword)」\(hit.source.name)：\(hit.items.count) 个结果 · \(hit.ms) ms")
                        }
                        cont.yield(hit)
                        if let s = it.next() { add(s) }
                    }
                }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: 剧集地址 → 可播放地址

    enum Resolved: Equatable {
        case media(VODPlayable)
        /// 失败原因（写进日志 / 换线路提示）
        case failed(String)
    }

    /// 0. type 4 远程爬虫：先请求 ?play=id&flag=线路，拿到 {parse, url, header}
    /// 1. 像媒体地址（.m3u8 / .mp4 …）：预检通过（或无法确认）就播；明确不可用直接失败（交给换线路）
    /// 2. 否则先请求一下：返回的是媒体就直接播；是网页就把页面里所有媒体地址找出来并发预检，取第一个能用的
    /// 3. 再按顺序试用户配置的解析接口（前缀 + 地址），从 {"url": …} 里取真实地址，同样预检
    /// 4. 都不行：.failed
    static func resolve(_ raw: String, parses: [VODParse], source: VODSource? = nil, flag: String = "",
                        timeout: TimeInterval = 8, extraHeaders: [String: String] = [:]) async -> Resolved {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 2.5.0：站点 header 同时作为播放请求头（爬虫 play 返回的 header 优先）
        var extra: [String: String] = source?.headers ?? [:]
        // 2.6.12（A7）：剧集地址 |User-Agent=… 后缀拆出的请求头，优先于站点 header
        extra.merge(extraHeaders) { _, b in b }
        let timeout = source?.requestTimeout(timeout) ?? timeout
        if let s = source, s.isT4 {
            guard let r = await t4Play(s, id: url, flag: flag, timeout: timeout) else {
                VODLog.e("地址", "远程爬虫没有返回播放地址：\(s.name) · \(flag) · \(VODLog.short(url))")
                return .failed(L("远程爬虫没有返回播放地址"))
            }
            url = r.url
            extra = s.headers.merging(r.header) { _, b in b }
            if !r.parse {
                // parse = 0：直接播放（不管扩展名）。不在这里等预检：m3u8 由预解析取播放列表时判断，其他格式边播边预检
                return .media(VODPlayable(url: url, headers: VODPreflight.headers(referer: nil, extra: extra), verified: false))
            }
            VODLog.i("地址", "远程爬虫要求解析：\(VODLog.short(url))")
        }
        // 2.5.0：站点 playUrl（TVBox 语义：有 playUrl 时一律交给它，不先判断直链）
        if let s = source, !s.isT4, !s.playUrl.trimmingCharacters(in: .whitespaces).isEmpty {
            return await viaPlayUrl(url, source: s, parses: parses, extra: extra, timeout: timeout)
        }
        if MediaURL.looksLikeMedia(url) {
            guard StreamProto.isHTTP(url) else {
                VODLog.i("地址", "直链（非 HTTP），直接播放：\(VODLog.short(url))")
                return .media(VODPlayable(url: url))
            }
            // 不再先等预检（以前要多等 1～4 秒）：m3u8 由预解析取播放列表时顺便判断，其他格式边播边预检
            VODLog.i("地址", "直链，直接起播：\(VODLog.short(url))")
            return .media(VODPlayable(url: url, headers: VODPreflight.headers(referer: nil, extra: extra), verified: false))
        }
        // 官方视频站的网页（爱奇艺、腾讯、优酷……）：网页里不会有能直接播的地址，直接交给解析接口（省掉一次探测）
        let official = OfficialSite.matches(url)
        // 远程爬虫明确要求解析（parse = 1）
        let t4Parse = source?.isT4 == true
        // 和 TVBox 一样：只有 VIP 线路（flag 在 qq / iqiyi / mgtv / youku … 列表里）、官方站网页、远程爬虫 parse=1 才用解析接口；
        // 采集站自己 CDN 的分享页（share/… / index.html）不管探测是 404、超时还是连接中断，都不交给解析接口
        let mayParse = official || t4Parse || OfficialSite.isVIPFlag(flag)
        if !official {
            VODLog.i("地址", "不是直链，先探测：\(VODLog.short(url))")
            if let u = URL(string: url), url.lowercased().hasPrefix("http") {
                do {
                    if let r = try await probe(u, extra: extra, timeout: min(timeout, 6)) {
                        VODLog.i("地址", "探测得到视频地址：\(VODLog.short(r.url))")
                        return .media(r)
                    }
                    VODLog.w("地址", "探测：返回的不是视频，页面里也没找到能用的视频地址")
                    if !mayParse {
                        VODLog.e("地址", "无法取得可播放地址：\(VODLog.short(url))")
                        return .failed(L("页面里没找到能播放的视频地址"))
                    }
                } catch {
                    VODLog.w("地址", "探测失败：\(describe(error))")
                    // 采集站的分享页本身 404 / 410：源站文件已删除，解析接口也救不回来（它们是给官方视频站用的），这条线路直接判失效
                    if VODDead.isGone(error), !t4Parse {
                        let why = describe(error)
                        VODDead.shared.mark(raw, source: source, flag: flag, why: why)
                        VODLog.w("地址", "分享页在源站已失效（\(why)），不再尝试解析接口")
                        return .failed(LF("源站文件已失效（%@）", why))
                    }
                    if !mayParse {
                        // 采集站分享页打不开（超时 / 连接中断 / TLS / 5xx）：这条线路失败，交给换线路，不试解析接口
                        VODLog.w("地址", "采集站分享页打不开，不交给解析接口（只有 VIP 线路才用解析）")
                        return .failed(describe(error) == "timeout" ? L("超时") : describe(error))
                    }
                }
            } else {
                VODLog.w("地址", "地址不是 http(s)，无法探测")
            }
        } else {
            VODLog.i("地址", "官方视频站网页，交给解析接口：\(VODLog.short(url))")
        }
        if !mayParse {
            VODLog.e("地址", "无法取得可播放地址：\(VODLog.short(url))")
            return .failed(L("此集需要解析，无法直接播放"))
        }
        let enabled = parses.filter { $0.enabled }
        if enabled.isEmpty {
            VODLog.w("地址", "没有可用的解析接口")
            VODLog.e("地址", "无法取得可播放地址：\(VODLog.short(url))")
            return .failed(L("此集需要解析，无法直接播放"))
        }
        if let r = await viaParses(url, parses: enabled, extra: extra, flag: flag) { return .media(r) }
        VODLog.e("地址", "无法取得可播放地址：\(VODLog.short(url))")
        return .failed(L("此集需要解析，已尝试的解析接口都没能取到播放地址"))
    }

    /// 2.5.0：站点 playUrl（照 TVBox）：
    /// - "json:前缀"：JSON 解析接口，请求 前缀+地址，取返回的 url
    /// - "parse:名称"：用这个名字的解析接口
    /// - 其他：前缀+地址 当播放页（是媒体就直接播；否则探测页面里的视频地址，再不行网页嗅探）
    private static func viaPlayUrl(_ url: String, source s: VODSource, parses: [VODParse], extra: [String: String],
                                   timeout: TimeInterval) async -> Resolved {
        let pu = s.playUrl.trimmingCharacters(in: .whitespaces)
        let h = VODPreflight.headers(referer: nil, extra: extra)
        if pu.lowercased().hasPrefix("json:") {
            let full = String(pu.dropFirst(5)) + url
            VODLog.i("地址", "站点 playUrl（JSON 解析）：\(VODLog.short(full))")
            guard let u = URL(string: full) ?? URL(string: full.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? full),
                  let r = try? await viaParse(u, timeout: min(max(timeout, 6), 15), headers: s.headers) else {
                return .failed(L("站点 playUrl 解析没有返回播放地址"))
            }
            return .media(VODPlayable(url: r, headers: h, verified: false))
        }
        if pu.lowercased().hasPrefix("parse:") {
            let name = String(pu.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            let named = parses.filter { $0.name == name }
            VODLog.i("地址", "站点 playUrl 指定解析接口「\(name)」\(named.isEmpty ? "（没有这个解析接口，改用全部）" : "")")
            let pool = (named.isEmpty ? parses : named).filter { $0.enabled || !named.isEmpty }
            if let r = await viaParses(url, parses: pool, extra: extra, flag: "") { return .media(r) }
            return .failed(L("此集需要解析，已尝试的解析接口都没能取到播放地址"))
        }
        let full = pu + url
        VODLog.i("地址", "站点 playUrl：\(VODLog.short(full))")
        if MediaURL.looksLikeMedia(full) { return .media(VODPlayable(url: full, headers: h, verified: false)) }
        if let u = URL(string: full) ?? URL(string: full.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? full) {
            if let r = try? await probe(u, extra: extra, timeout: min(max(timeout, 5), 10)) { return .media(r) }
        }
        if let r = await VODSniff.sniff(page: full, headers: h, click: "") {
            return .media(VODPlayable(url: r, headers: h, verified: false))
        }
        return .failed(L("页面里没找到能播放的视频地址"))
    }

    /// 解析接口竞速（照 TVBox/映匣逻辑）：flag 写了本线路的独占，否则全部上；
    /// type 1 JSON 与 type 0 网页嗅探一起竞速（聚合 type 2·3·4 本身不发请求，就是这个竞速），先出可用地址者胜
    private static func viaParses(_ url: String, parses: [VODParse], extra: [String: String], flag: String) async -> VODPlayable? {
        let services = parses.filter { $0.type == 0 || $0.type == 1 }
        let flagged = services.filter { $0.flags.contains(flag) }
        let pool = flagged.isEmpty ? services : flagged
        let sp = VODParseHealth.shared.split(pool)
        if !sp.newlySkipped.isEmpty {
            VODLog.w("地址", "跳过最近失败的解析接口（10 分钟内不再请求）：" + sp.newlySkipped.map { $0.name }.joined(separator: "、"))
        }
        let usable = Array(sp.usable.prefix(24))
        guard !usable.isEmpty else {
            VODLog.w("地址", "没有可用的解析接口（或最近都失败过）")
            return nil
        }
        let h = VODPreflight.headers(referer: nil, extra: extra)
        let hasWeb = usable.contains { $0.type == 0 }
        let total: TimeInterval = hasWeb ? 15 : 8
        let t0 = Date()
        let found: VODPlayable? = await withTaskGroup(of: VODPlayable?.self) { g in
            for p in usable {
                g.addTask {
                    let full = p.url + url
                    var r: String?
                    if p.type == 0 {
                        r = await VODSniff.sniff(page: full, headers: p.headers.isEmpty ? h : p.headers, click: p.click)
                    } else if let pu = URL(string: full) ?? URL(string: full.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? full) {
                        r = try? await VODService.viaParse(pu, timeout: 6, headers: p.headers)
                    }
                    guard let r, !Task.isCancelled else {
                        if !Task.isCancelled { VODParseHealth.shared.markBad(p.url) }
                        return nil
                    }
                    let v = await VODPreflight.check(r, headers: h, timeout: 2)
                    if Task.isCancelled { return nil }
                    if v.isBad {
                        VODLog.w("地址", "解析接口给的地址不可用（\(v.reason)）：\(p.name)")
                        return nil
                    }
                    VODParseHealth.shared.markGood(p.url)
                    VODLog.i("地址", "解析接口成功：\(p.name) · \(VODLog.short(r))")
                    return VODPlayable(url: r, headers: h, verified: v.isOK)
                }
            }
            g.addTask {
                try? await Task.sleep(nanoseconds: UInt64(total * 1_000_000_000))
                return nil
            }
            var pending = usable.count + 1
            while let r = await g.next() {
                pending -= 1
                if let r = r { g.cancelAll(); return r }
                if pending <= 1 { g.cancelAll(); return nil }
            }
            return nil
        }
        if found == nil { VODLog.w("地址", "解析接口 \(usable.count) 个都没取到地址 · \(VODLog.ms(t0)) ms") }
        return found
    }

    /// 请求一下地址，看是不是媒体；是网页就找出页面里所有媒体地址，并发预检，取第一个能用的
    private static func probe(_ u: URL, extra: [String: String], timeout: TimeInterval) async throws -> VODPlayable? {
        let (d, h) = try await get(u, timeout: timeout, range: true, headers: extra)
        let ct = (h.allHeaderFields["Content-Type"] as? String) ?? (h.allHeaderFields["content-type"] as? String) ?? ""
        let final = h.url ?? u
        if MediaURL.isMediaResponse(contentType: ct, head: d) {
            // 本身就是视频 / 播放列表：这次请求已经等于预检通过
            return VODPlayable(url: final.absoluteString, headers: VODPreflight.headers(referer: nil, extra: extra), verified: true)
        }
        var body = d
        var base = final
        // Range 只拿了前 4 KB，播放页可能更长：完整取一次（所有线路都要找出来）
        if d.count >= 4000 {
            let (full, h2) = try await get(u, timeout: timeout, headers: extra)
            body = full
            base = h2.url ?? u
        }
        guard let s = VODText.decode(body) else { return nil }
        let cands = MediaURL.sniffAll(html: s, base: base)
        guard !cands.isEmpty else { return nil }
        VODLog.i("地址", "页面里找到 \(cands.count) 个视频地址：" + cands.map { VODLog.short($0) }.joined(separator: " | "))
        let hdr = VODPreflight.headers(referer: VODPreflight.origin(base.absoluteString), extra: extra)
        // 只有一个地址：不用挑，直接交给播放（m3u8 由预解析判断能不能用）
        if cands.count == 1 { return VODPlayable(url: cands[0], headers: hdr, verified: false) }
        guard let best = await VODPreflight.firstWorking(cands, headers: hdr) else {
            VODLog.w("地址", "页面里的 \(cands.count) 个视频地址预检都不可用")
            return nil
        }
        return VODPlayable(url: best.url, headers: hdr, verified: best.verdict.isOK)
    }

    // MARK: 地址解析缓存（预热和点击共用，10 分钟；同一集同时只解析一次）

    private final class ResolveMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var done: [String: (VODPlayable, Date)] = [:]
        private var running: [String: Task<Resolved, Never>] = [:]

        func hit(_ k: String) -> VODPlayable? {
            lock.lock(); defer { lock.unlock() }
            guard let h = done[k], Date().timeIntervalSince(h.1) < 600 else { return nil }
            return h.0
        }

        func task(_ k: String, make: () -> Task<Resolved, Never>) -> Task<Resolved, Never> {
            lock.lock(); defer { lock.unlock() }
            if let t = running[k] { return t }
            let t = make()
            running[k] = t
            return t
        }

        func finish(_ k: String, _ r: Resolved) {
            lock.lock(); defer { lock.unlock() }
            running[k] = nil
            if case .media(let p) = r { done[k] = (p, Date()) }
        }

        func forget(_ k: String) {
            lock.lock(); defer { lock.unlock() }
            done[k] = nil
        }
    }

    private static let memo = ResolveMemo()

    private static func memoKey(_ raw: String, source: VODSource?, flag: String) -> String {
        (source?.id.uuidString ?? "") + "|" + flag + "|" + raw
    }

    /// resolve 的缓存版：打开详情时预热解析过的，点击时直接用
    static func resolveCached(_ raw: String, parses: [VODParse], source: VODSource?, flag: String, extraHeaders: [String: String] = [:]) async -> Resolved {
        // 这一集在这条线路上已知失效（源站 404 / 410，30 分钟内）：不再请求
        if let why = VODDead.shared.reason(raw, source: source, flag: flag) {
            VODLog.w("地址", "线路 \(flag) 这一集已知失效（\(why)），跳过")
            return .failed(LF("源站文件已失效（%@）", why))
        }
        let k = memoKey(raw, source: source, flag: flag)
        if let p = memo.hit(k) {
            VODLog.i("地址", "使用预先解析好的地址：\(VODLog.short(p.url))")
            return .media(p)
        }
        let t = memo.task(k) {
            Task { await VODService.resolve(raw, parses: parses, source: source, flag: flag, extraHeaders: extraHeaders) }
        }
        let r = await t.value
        memo.finish(k, r)
        return r
    }

    /// 这一集在这条线路上播放失败：丢掉缓存的地址，下次重新解析
    static func forgetResolved(_ raw: String, source: VODSource?, flag: String) {
        memo.forget(memoKey(raw, source: source, flag: flag))
    }

    // MARK: TVBox type 4 远程爬虫

    struct T4Play {
        var url: String
        /// true = 需要解析（url 是网页）
        var parse: Bool
        var header: [String: String]
    }

    /// ?play=剧集id&flag=线路名 → {"parse": 0/1, "url": "...", "header": {...} 或 JSON 字符串}
    static func t4Play(_ s: VODSource, id: String, flag: String, timeout: TimeInterval) async -> T4Play? {
        guard let u = CMSAPI.playURL(s, id: id, flag: flag) else { return nil }
        do {
            let (d, _) = try await get(u, timeout: s.requestTimeout(timeout), headers: s.headers)
            guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                VODLog.e("地址", "远程爬虫播放接口返回的不是 JSON：\(VODLog.preview(d))")
                return nil
            }
            var url = VODText.str(o["url"])
            if url.isEmpty, let arr = o["url"] as? [Any] {
                // 有的爬虫返回 ["名称", "地址", …]：取第一个地址
                url = arr.map { VODText.str($0) }.first { $0.lowercased().hasPrefix("http") } ?? ""
            }
            if url.hasPrefix("//") { url = "https:" + url }
            guard !url.isEmpty else {
                VODLog.e("地址", "远程爬虫播放接口没有 url：\(VODLog.preview(d))")
                return nil
            }
            let parse = VODText.int(o["parse"], 0) == 1 || VODText.int(o["jx"], 0) == 1
            var header: [String: String] = [:]
            if let hd = o["header"] as? [String: Any] {
                for (k, v) in hd { header[k] = VODText.str(v) }
            } else if let hs = o["header"] as? String, let hd = try? JSONSerialization.jsonObject(with: Data(hs.utf8)) as? [String: Any] {
                for (k, v) in hd { header[k] = VODText.str(v) }
            }
            VODLog.i("地址", "远程爬虫：parse=\(parse ? 1 : 0) · 请求头 \(header.count) 个 · \(VODLog.short(url))")
            return T4Play(url: url, parse: parse, header: header)
        } catch {
            VODLog.e("地址", "远程爬虫播放接口失败（\(describe(error))）")
            return nil
        }
    }

    /// 解析接口：返回 JSON（url / data.url / data 字符串）、直接返回 m3u8、或返回带地址的网页
    private static func viaParse(_ u: URL, timeout: TimeInterval, headers: [String: String] = [:]) async throws -> String? {
        let (d, h) = try await get(u, timeout: timeout, headers: headers)
        let ct = (h.allHeaderFields["Content-Type"] as? String) ?? ""
        if MediaURL.isMediaResponse(contentType: ct, head: d) { return (h.url ?? u).absoluteString }
        guard let s = VODText.decode(d)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let j = jsonURL(s) { return j }
        return MediaURL.sniff(html: s, base: h.url ?? u)
    }

    static func jsonURL(_ s: String) -> String? {
        var body = s
        if !body.hasPrefix("{"), let i = body.firstIndex(of: "{") { body = String(body[i...]) }
        guard let o = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
        func pick(_ d: [String: Any]) -> String? {
            for k in ["url", "playUrl", "play_url", "m3u8", "video"] {
                let v = VODText.str(d[k])
                if v.lowercased().hasPrefix("http") || v.hasPrefix("//") { return MediaURL.absolute(v, base: nil) }
            }
            return nil
        }
        if let u = pick(o) { return u }
        if let d = o["data"] as? [String: Any], let u = pick(d) { return u }
        let ds = VODText.str(o["data"])
        if ds.lowercased().hasPrefix("http") { return ds }
        return nil
    }

    /// TVBox 导入：插件站点转换来的CMS接口逐个实际请求一次（并发），不返回CMS数据的不导入
    static func verifySalvaged(_ r: TVBoxImport) async -> TVBoxImport {
        let cands = r.sources.filter { r.salvagedIDs.contains($0.id) }
        guard !cands.isEmpty else { return r }
        VODLog.i("配置", "检查 \(cands.count) 个由插件站点转换来的苹果CMS接口")
        let bad: Set<UUID> = await withTaskGroup(of: (UUID, Bool).self) { g -> Set<UUID> in
            for s in cands {
                g.addTask {
                    let p = await ping(s, timeout: 6)
                    return (s.id, p.ok)
                }
            }
            var out = Set<UUID>()
            for await x in g where !x.1 { out.insert(x.0) }
            return out
        }
        var x = r
        x.sources.removeAll { bad.contains($0.id) }
        x.salvagedIDs.subtract(bad)
        x.salvaged = max(x.salvaged - bad.count, 0)
        x.skippedSites += bad.count
        VODLog.i("配置", "转换的接口：\(cands.count - bad.count) 个可用，\(bad.count) 个不可用（已跳过）")
        return x
    }

    /// 2.6.12（A2）：导入屏“可用影视源”改按实际验证数——把全部非 t4 源并发 ping 一次（6 秒超时），
    /// 通过的记进 verifiedIDs；未通过的不计入可用、也不删（type 0/1 死站只是“未验证”，仍可手动留着）
    static func verifyImportSources(_ r: TVBoxImport) async -> TVBoxImport {
        let cands = r.sources.filter { !$0.isT4 }
        guard !cands.isEmpty else { return r }
        let good: Set<UUID> = await withTaskGroup(of: (UUID, Bool).self) { g -> Set<UUID> in
            for s in cands {
                g.addTask {
                    let p = await ping(s, timeout: 6)
                    return (s.id, p.ok)
                }
            }
            var out = Set<UUID>()
            for await x in g where x.1 { out.insert(x.0) }
            return out
        }
        var x = r
        x.verifiedIDs = good
        VODLog.i("配置", "导入源验证：\(good.count)/\(cands.count) 个可用")
        return x
    }

    /// 下载 TVBox 配置
    /// 2.5.0：下载并解析配置（支持「地址;pk;密钥」），供导入页和配置订阅同步共用
    static func loadConfig(_ raw: String) async throws -> TVBoxImport {
        let (u, key) = TVBoxConfig.splitKey(raw)
        guard let url = URL(string: u), u.lowercased().hasPrefix("http") else { throw VODError.badURL }
        let d = try await fetchConfig(url)
        let r = try TVBoxConfig.parse(d, base: url, key: key)
        return await verifySalvaged(r)
    }

    static func fetchConfig(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        // 很多配置站只认 TVBox 的 okhttp UA
        req.setValue("okhttp/3.12.13", forHTTPHeaderField: "User-Agent")
        let t0 = Date()
        do {
            let (d, r) = try await session.data(for: req)
            if let h = r as? HTTPURLResponse, !(200..<400).contains(h.statusCode) {
                VODLog.e("配置", "HTTP \(h.statusCode) · \(VODLog.short(url))")
                throw VODError.http(h.statusCode)
            }
            VODLog.i("配置", "下载 \(d.count) 字节 · \(VODLog.ms(t0)) ms · \(VODLog.short(url))")
            return d
        } catch let e as VODError {
            throw e
        } catch {
            VODLog.e("配置", "下载失败（\(error.localizedDescription)）· \(VODLog.short(url))")
            throw error
        }
    }
}
