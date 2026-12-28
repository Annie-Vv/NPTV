import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// 影视源网络请求：分类、列表、搜索、详情、测速、剧集地址解析。只用 Foundation，可以在 Linux 上编译测试。

enum VODService {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// 独立的会话：不用系统缓存（接口内容经常变），每个主机并发不超过 6
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 30
        c.httpMaximumConnectionsPerHost = 6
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

    static func get(_ url: URL, timeout: TimeInterval = 12, range: Bool = false, headers: [String: String] = [:],
                    ua: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(ua ?? userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if range { req.setValue("bytes=0-4095", forHTTPHeaderField: "Range") }
        let t0 = Date()
        do {
            let (d, r) = try await session.data(for: req)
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
                VODLog.e("网络", "\(e.localizedDescription)（\(e.code.rawValue)）· \(VODLog.ms(t0)) ms · \(VODLog.short(url))")
            }
            if e.code == .timedOut { throw VODError.timeout }
            if isTLS(e.code) { throw VODError.tls }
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

    /// alt = 备用通道：okhttp UA（很多采集站 WAF 认这个、拦 Safari UA）+ Connection: close + http/https 翻转。
    /// 外部抽测多台采集服务器本身活着、手机上却整段超时，多半是路由 / WAF / TLS 指纹问题，换通道能救回一部分。
    private static func page(_ s: VODSource, _ url: URL?, timeout: TimeInterval = 12,
                             headers: [String: String] = [:], alt: Bool = false) async throws -> VODPage {
        guard var u = url else { throw VODError.badURL }
        if alt {
            if let fu = flippedSchemeURL(u) { u = fu }
        } else if await VODHostMemo.shared.prefersHTTP(u.host), let hu = httpURL(u) {
            // 这次运行里已经确认 https 不行、http 可以的主机：直接用 http
            u = hu
        }
        var d = Data()
        do {
            d = try await get(u, timeout: timeout, headers: headers).0
        } catch VODError.tls {
            // 备用通道已经翻过 scheme，TLS 还失败就别再翻回去
            if alt { throw VODError.tls }
            // 证书 / TLS 失败（-1200 等）：同一地址改用 http 再试一次
            guard let hu = httpURL(u) else { throw VODError.tls }
            VODLog.w("接口", "\(s.name)：HTTPS 连接失败（TLS），改用 http 重试")
            do {
                // http 重试用更短超时，避免一个坏源吃掉双倍等待
                d = try await get(hu, timeout: min(timeout, 6), headers: headers).0
            } catch {
                VODLog.e("接口", "\(s.name)：http 也连不上（\(describe(error))）")
                throw VODError.tls
            }
            await VODHostMemo.shared.markHTTP(u.host)
            if s.api.lowercased().hasPrefix("https://") {
                let fixed = "http://" + String(s.api.dropFirst("https://".count))
                VODLog.i("接口", "\(s.name)：http 可用，已把接口地址改成 http")
                postFix(s, api: fixed)
            }
        }
        // 有的接口先返回 JS / meta 跳转页（Redirecting…）：跟随一次到真正的接口地址
        if let target = htmlRedirect(d, base: u), target.absoluteString != u.absoluteString {
            VODLog.i("接口", "\(s.name)：接口返回跳转页，跟随到 \(VODLog.short(target))")
            if let d2 = try? await get(target, timeout: min(timeout, 6), headers: headers).0 { d = d2 }
        }
        do {
            var p = try CMSParser.parse(d, sourceID: s.id)
            if s.isT4 { p = t4Fix(p) }
            VODLog.i("接口", "\(s.name)：\(p.items.count) 部 · 分类 \(p.categories.count) 个 · 第 \(p.page)/\(p.pageCount) 页 · 共 \(p.total)")
            return p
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
        let p = try await page(s, CMSAPI.classURL(s))
        if !p.categories.isEmpty {
            var c = VODPage()
            c.categories = p.categories
            await VODPageCache.shared.put(VODPageCache.classKey(s), c)
        }
        return p.categories
    }

    /// 某个分类的某一页（type = nil：全部最新）。成功的结果写进缓存
    static func list(_ s: VODSource, type: String?, page pg: Int, timeout: TimeInterval = 12) async throws -> VODPage {
        let p = try await page(s, CMSAPI.listURL(s, type: type, page: pg), timeout: timeout)
        if !p.items.isEmpty { await VODPageCache.shared.put(VODPageCache.listKey(s, type: type, page: pg), p) }
        return p
    }

    // MARK: 缓存（不请求网络）

    static func cachedList(_ s: VODSource, type: String?, page pg: Int) async -> (page: VODPage, age: TimeInterval)? {
        await VODPageCache.shared.get(VODPageCache.listKey(s, type: type, page: pg))
    }

    static func cachedCategories(_ s: VODSource) async -> (categories: [VODCategory], age: TimeInterval)? {
        guard let c = await VODPageCache.shared.get(VODPageCache.classKey(s)), !c.page.categories.isEmpty else { return nil }
        return (c.page.categories, c.age)
    }

    static func cachedDetail(_ s: VODSource, id: String) async -> (item: VODItem, age: TimeInterval)? {
        guard let c = await VODPageCache.shared.get(VODPageCache.detailKey(s, id: id)), let it = c.page.items.first, it.hasDetail else { return nil }
        return (it, c.age)
    }

    static func search(_ s: VODSource, keyword: String, page pg: Int = 1, timeout: TimeInterval = 8) async throws -> VODPage {
        do {
            return try await page(s, CMSAPI.searchURL(s, keyword: keyword, page: pg), timeout: timeout)
        } catch VODError.noSearch {
            if !s.searchUnsupported {
                VODLog.w("搜索", "\(s.name)：接口不支持搜索，已自动设为不参与全局搜索")
                postFix(s, noSearch: true)
            }
            throw VODError.noSearch
        }
    }

    static func detail(_ s: VODSource, id: String) async throws -> VODItem? {
        let p = try await page(s, CMSAPI.detailURL(s, ids: [id]))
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
        /// 总耗时（含备用通道重试 / 搜索检测），不是只算第一段
        var ms: Int
        var total: Int
        var message: String
        /// 列表可用，但接口回复“暂不支持搜索”
        var noSearch = false
        /// 第一轮失败、备用通道（okhttp UA + scheme 翻转）救回来的
        var rescued = false
    }

    /// 备用通道 UA：TVBox / 安卓采集客户端就是这个，很多采集站 WAF 放行它、拦 Safari UA
    static let altUserAgent = "okhttp/4.12.0"

    /// 这种失败值得用备用通道再试一次（超时 / 返回网页挑战页 / HTTP 403·409 / TLS）。
    /// DNS 找不到主机、地址无效、空数据这类换通道也没用，不重试。
    static func altEligible(_ message: String) -> Bool {
        message == "timeout" || message == "html" || message == "tls"
            || message == "HTTP 403" || message == "HTTP 409" || message == "HTTP 429"
    }

    /// 单次探测：一个请求判可用（JSON ac=list / XML ac=videolist / type4 首页）。
    /// 只有返回了但完全没数据时才用 ac=detail 兜底一次；超时 / 网页 / TLS / HTTP 错误不兜底
    /// （以前每源还要再做 ac=detail 搜索检测，70–146 KB，一键检测大半时间耗在这上面）。
    private static func probeOnce(_ s: VODSource, timeout: TimeInterval, alt: Bool) async throws -> VODPage {
        let headers = alt ? ["User-Agent": altUserAgent, "Connection": "close"] : [:]
        var p = try await withTimeout(timeout + 0.5) {
            try await page(s, CMSAPI.probeURL(s), timeout: timeout, headers: headers, alt: alt)
        }
        if p.categories.isEmpty && p.items.isEmpty && p.total <= 0, !s.isT4, !CMSAPI.isXML(s) {
            p = try await withTimeout(timeout + 0.5) {
                try await page(s, CMSAPI.listURL(s, type: nil, page: 1), timeout: timeout, headers: headers, alt: alt)
            }
        }
        if p.categories.isEmpty && p.items.isEmpty && p.total <= 0 { throw VODError.empty }
        return p
    }

    /// 第一轮检测（不含备用通道）：一键检测第一轮并发 12 个用这个，失败的再统一进备用通道
    static func pingFirst(_ s: VODSource, timeout: TimeInterval = 6) async -> Ping {
        let t0 = Date()
        if CMSAPI.isConfigSource(s) {
            VODLog.w("检测", "\(s.name)：这是 TVBox 配置地址，不是影视源接口，不发请求（可多选删除后重新导入配置）· \(VODLog.short(s.api))")
            return Ping(ok: false, ms: 0, total: 0, message: "config")
        }
        do {
            let p = try await probeOnce(s, timeout: timeout, alt: false)
            return Ping(ok: true, ms: VODLog.ms(t0), total: max(p.total, p.items.count), message: "",
                        noSearch: s.searchUnsupported)
        } catch {
            return Ping(ok: false, ms: VODLog.ms(t0), total: 0, message: describe(error))
        }
    }

    /// 备用通道重试一次（okhttp UA + Connection: close + http/https 翻转），一键检测第二轮并发 6 个用这个
    static func pingAlt(_ s: VODSource, timeout: TimeInterval = 6, first: Ping) async -> Ping {
        let t0 = Date()
        do {
            let p = try await probeOnce(s, timeout: timeout, alt: true)
            VODLog.i("检测", "\(s.name)：备用通道救回（第一轮 \(first.message)，备用 \(VODLog.ms(t0)) ms）")
            // 第一轮是 TLS 失败、备用 http 通了：证书确实坏了，把接口地址改成 http 以后直接能用
            if first.message == "tls", s.api.lowercased().hasPrefix("https://") {
                postFix(s, api: "http://" + String(s.api.dropFirst("https://".count)))
            }
            return Ping(ok: true, ms: first.ms + VODLog.ms(t0), total: max(p.total, p.items.count), message: "",
                        noSearch: s.searchUnsupported, rescued: true)
        } catch {
            let m = describe(error)
            VODLog.w("检测", "\(s.name)：备用通道也失败（第一轮 \(first.message)，备用 \(m)）")
            return Ping(ok: false, ms: first.ms + VODLog.ms(t0), total: 0, message: m)
        }
    }

    /// 测试单个影视源（手动测速）：第一轮 6 秒，超时 / 网页 / 403·409 / TLS 自动走备用通道再试一次。
    /// checkSearch 只给单源手动测速用；一键检测不做搜索检测（搜索支持靠实际搜索时标记）。
    static func ping(_ s: VODSource, timeout: TimeInterval = 6, checkSearch: Bool = false) async -> Ping {
        let t0 = Date()
        var r = await pingFirst(s, timeout: timeout)
        if !r.ok, altEligible(r.message) {
            r = await pingAlt(s, timeout: timeout, first: r)
        }
        if r.ok, checkSearch, !s.searchUnsupported, s.searchable {
            do {
                _ = try await withTimeout(6) { try await search(s, keyword: "爱", timeout: 5) }
            } catch VODError.noSearch {
                r.noSearch = true
            } catch {
                // 搜索慢 / 出错不算源失效，也不刷警告
            }
            r.ms = VODLog.ms(t0)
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
                                let p = try await withTimeout(timeout + 0.5) { try await search(s, keyword: keyword, timeout: timeout) }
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
                        timeout: TimeInterval = 8) async -> Resolved {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var extra: [String: String] = [:]
        if let s = source, s.isT4 {
            guard let r = await t4Play(s, id: url, flag: flag, timeout: timeout) else {
                VODLog.e("地址", "远程爬虫没有返回播放地址：\(s.name) · \(flag) · \(VODLog.short(url))")
                return .failed(L("远程爬虫没有返回播放地址"))
            }
            url = r.url
            extra = r.header
            if !r.parse {
                // parse = 0：直接播放（不管扩展名）。不在这里等预检：m3u8 由预解析取播放列表时判断，其他格式边播边预检
                return .media(VODPlayable(url: url, headers: VODPreflight.headers(referer: nil, extra: extra), verified: false))
            }
            VODLog.i("地址", "远程爬虫要求解析：\(VODLog.short(url))")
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
    static func resolveCached(_ raw: String, parses: [VODParse], source: VODSource?, flag: String) async -> Resolved {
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
            Task { await VODService.resolve(raw, parses: parses, source: source, flag: flag) }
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
            let (d, _) = try await get(u, timeout: timeout)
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

    /// 下载 TVBox 配置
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
