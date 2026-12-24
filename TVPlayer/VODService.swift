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

    static func get(_ url: URL, timeout: TimeInterval = 12, range: Bool = false) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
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
            if e.code == .cancelled {
                VODLog.w("网络", "已取消 · \(VODLog.short(url))")
            } else {
                VODLog.e("网络", "\(e.code == .timedOut ? "超时" : e.localizedDescription)（\(e.code.rawValue)）· \(VODLog.ms(t0)) ms · \(VODLog.short(url))")
            }
            if e.code == .timedOut { throw VODError.timeout }
            throw VODError.network(e.localizedDescription)
        } catch {
            VODLog.e("网络", "\(error) · \(VODLog.short(url))")
            throw error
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

    private static func page(_ s: VODSource, _ url: URL?, timeout: TimeInterval = 12) async throws -> VODPage {
        guard let u = url else { throw VODError.badURL }
        let (d, _) = try await get(u, timeout: timeout)
        do {
            let p = try CMSParser.parse(d, sourceID: s.id)
            VODLog.i("接口", "\(s.name)：\(p.items.count) 部 · 分类 \(p.categories.count) 个 · 第 \(p.page)/\(p.pageCount) 页 · 共 \(p.total)")
            return p
        } catch {
            VODLog.e("接口", "\(s.name)：返回内容解析失败（\(describe(error))）· 内容开头：\(VODLog.preview(d))")
            throw error
        }
    }

    /// 分类（ac=list）。有的接口分类列表很慢，失败时返回空数组，界面照样能看“最新”
    static func categories(_ s: VODSource) async throws -> [VODCategory] {
        try await page(s, CMSAPI.classURL(s)).categories
    }

    /// 某个分类的某一页（type = nil：全部最新）
    static func list(_ s: VODSource, type: String?, page pg: Int) async throws -> VODPage {
        try await page(s, CMSAPI.listURL(s, type: type, page: pg))
    }

    static func search(_ s: VODSource, keyword: String, page pg: Int = 1, timeout: TimeInterval = 10) async throws -> VODPage {
        try await page(s, CMSAPI.searchURL(s, keyword: keyword, page: pg), timeout: timeout)
    }

    static func detail(_ s: VODSource, id: String) async throws -> VODItem? {
        let p = try await page(s, CMSAPI.detailURL(s, ids: [id]))
        return p.items.first { $0.vodID == id } ?? p.items.first
    }

    struct Ping: Equatable {
        var ok: Bool
        var ms: Int
        var total: Int
        var message: String
    }

    /// 测试影视源：能不能连上、多快、有多少影片
    static func ping(_ s: VODSource, timeout: TimeInterval = 10) async -> Ping {
        let t0 = Date()
        do {
            let p = try await withTimeout(timeout + 1) { try await list(s, type: nil, page: 1) }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            if p.items.isEmpty { return Ping(ok: false, ms: ms, total: 0, message: "empty") }
            return Ping(ok: true, ms: ms, total: max(p.total, p.items.count), message: "")
        } catch {
            return Ping(ok: false, ms: Int(Date().timeIntervalSince(t0) * 1000), total: 0, message: describe(error))
        }
    }

    static func describe(_ e: Error) -> String {
        switch e {
        case VODError.timeout: return "timeout"
        case VODError.http(let c): return "HTTP \(c)"
        case VODError.badURL: return "bad url"
        case VODError.empty: return "empty"
        case VODError.unreadable: return "unreadable"
        case VODError.network(let m): return m
        default: return "\(e)"
        }
    }

    // MARK: 全局搜索

    struct SearchHit {
        var source: VODSource
        var items: [VODItem]
        var error: String?
        var ms: Int
    }

    /// 并发搜索所有源：每个源单独超时，谁先回来先显示
    static func searchAll(_ sources: [VODSource], keyword: String, timeout: TimeInterval = 12, maxConcurrent: Int = 8) -> AsyncStream<SearchHit> {
        AsyncStream { cont in
            let task = Task {
                await withTaskGroup(of: SearchHit.self) { g in
                    var it = sources.makeIterator()
                    func add(_ s: VODSource) {
                        g.addTask {
                            let t0 = Date()
                            do {
                                let p = try await withTimeout(timeout) { try await search(s, keyword: keyword, timeout: timeout) }
                                return SearchHit(source: s, items: p.items, error: nil, ms: Int(Date().timeIntervalSince(t0) * 1000))
                            } catch {
                                return SearchHit(source: s, items: [], error: describe(error), ms: Int(Date().timeIntervalSince(t0) * 1000))
                            }
                        }
                    }
                    for _ in 0..<maxConcurrent { if let s = it.next() { add(s) } }
                    for await hit in g {
                        if Task.isCancelled { break }
                        if let err = hit.error {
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
        case media(String)
        case failed
    }

    /// 1. 像媒体地址（.m3u8 / .mp4 …）：直接播
    /// 2. 否则先请求一下：返回的是媒体就直接播；是网页就在页面里找媒体地址
    /// 3. 再按顺序试用户配置的解析接口（前缀 + 地址），从 {"url": …} 里取真实地址
    /// 4. 都不行：.failed（界面提示“此集需要解析，无法直接播放”）
    static func resolve(_ raw: String, parses: [VODParse], timeout: TimeInterval = 8) async -> Resolved {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if MediaURL.looksLikeMedia(url) {
            VODLog.i("地址", "直链，直接播放：\(VODLog.short(url))")
            return .media(url)
        }
        VODLog.i("地址", "不是直链，先探测：\(VODLog.short(url))")
        if let u = URL(string: url), url.lowercased().hasPrefix("http") {
            do {
                if let r = try await probe(u, timeout: timeout) {
                    VODLog.i("地址", "探测得到视频地址：\(VODLog.short(r))")
                    return .media(r)
                }
                VODLog.w("地址", "探测：返回的不是视频，页面里也没找到视频地址")
            } catch {
                VODLog.w("地址", "探测失败：\(describe(error))")
            }
        } else {
            VODLog.w("地址", "地址不是 http(s)，无法探测")
        }
        let enabled = parses.filter { $0.enabled }
        if enabled.isEmpty { VODLog.w("地址", "没有可用的解析接口") }
        for p in enabled {
            let full = p.url + url
            guard let pu = URL(string: full) ?? URL(string: full.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? full) else {
                VODLog.w("地址", "解析接口地址无效：\(VODLog.short(full))")
                continue
            }
            do {
                if let r = try await viaParse(pu, timeout: timeout) {
                    VODLog.i("地址", "解析接口成功：\(VODLog.short(r))")
                    return .media(r)
                }
                VODLog.w("地址", "解析接口没返回视频地址：\(VODLog.short(p.url))")
            } catch {
                VODLog.w("地址", "解析接口失败（\(describe(error))）：\(VODLog.short(p.url))")
            }
        }
        VODLog.e("地址", "无法取得可播放地址：\(VODLog.short(url))")
        return .failed
    }

    /// 请求一下地址，看是不是媒体 / 网页里有没有媒体地址
    private static func probe(_ u: URL, timeout: TimeInterval) async throws -> String? {
        let (d, h) = try await get(u, timeout: timeout, range: true)
        let ct = (h.allHeaderFields["Content-Type"] as? String) ?? (h.allHeaderFields["content-type"] as? String) ?? ""
        let final = h.url ?? u
        if MediaURL.isMediaResponse(contentType: ct, head: d) { return final.absoluteString }
        if let s = VODText.decode(d), let m = MediaURL.sniff(html: s, base: final) { return m }
        // Range 只拿了前 4 KB，播放页可能更长：再完整取一次
        if d.count >= 4000, ct.lowercased().contains("html") {
            let (full, h2) = try await get(u, timeout: timeout)
            if let s = VODText.decode(full), let m = MediaURL.sniff(html: s, base: h2.url ?? u) { return m }
        }
        return nil
    }

    /// 解析接口：返回 JSON（url / data.url / data 字符串）、直接返回 m3u8、或返回带地址的网页
    private static func viaParse(_ u: URL, timeout: TimeInterval) async throws -> String? {
        let (d, h) = try await get(u, timeout: timeout)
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
