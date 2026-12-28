import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// 起播前预检：先用一个很小的 Range 请求确认地址真的能拿到播放列表 / 视频数据，再交给播放内核。
// - 403 / 404 / 返回网页 / 返回 JSON 错误：直接判定不可用（不再让内核白等 12 秒），交给换线路。
// - 超时 / 网络错误：判定“不确定”，仍然交给内核试（手机网络慢时不误杀）。
// - m3u8 主列表：顺带检查第一个子列表。
// 只用 Foundation。

enum VODPreflight {
    enum Verdict: Equatable {
        /// 可用（最终地址，跟随跳转后）
        case ok(String)
        /// 明确不可用（原因）
        case bad(String)
        /// 没法判断（超时 / 网络错误 / 非 HTTP）
        case unknown(String)

        var isOK: Bool { if case .ok = self { return true } else { return false } }
        var isBad: Bool { if case .bad = self { return true } else { return false } }
        var reason: String {
            switch self {
            case .ok: return "OK"
            case .bad(let r): return r
            case .unknown(let r): return r
            }
        }
    }

    /// 地址的来源站点（作为 Referer）：https://host/
    static func origin(_ s: String) -> String? {
        guard let u = URL(string: s), let sc = u.scheme, let h = u.host else { return nil }
        let port = u.port.map { ":\($0)" } ?? ""
        return "\(sc)://\(h)\(port)/"
    }

    /// 预检和播放用的请求头：浏览器 UA + Referer（知道来源页时）+ 接口给的头（优先）
    static func headers(referer: String?, extra: [String: String] = [:]) -> [String: String] {
        var h: [String: String] = ["User-Agent": VODService.userAgent]
        if let r = referer, !r.isEmpty { h["Referer"] = r }
        for (k, v) in extra {
            let key = k.trimmingCharacters(in: .whitespaces)
            let val = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !val.isEmpty else { continue }
            // 同名头（不分大小写）用接口给的值替换
            for old in h.keys where old.lowercased() == key.lowercased() { h[old] = nil }
            h[key] = val
        }
        return h
    }

    /// 预检一个地址。timeout：单次请求（秒）；variant：m3u8 主列表时是否检查第一个子列表
    static func check(_ url: String, headers: [String: String], timeout: TimeInterval = 4, variant: Bool = true) async -> Verdict {
        let t0 = Date()
        let v = await run(url, headers: headers, timeout: timeout, variant: variant)
        let ms = VODLog.ms(t0)
        switch v {
        case .ok(let f):
            VODLog.i("预检", "可用 · \(ms) ms · \(VODLog.short(url))" + (f != url ? " → \(VODLog.short(f))" : ""))
        case .bad(let r):
            VODLog.w("预检", "不可用（\(r)）· \(ms) ms · \(VODLog.short(url))")
        case .unknown(let r):
            VODLog.w("预检", "无法确认（\(r)）· \(ms) ms · \(VODLog.short(url))，仍交给播放内核尝试")
        }
        return v
    }

    private static func run(_ url: String, headers: [String: String], timeout: TimeInterval, variant: Bool) async -> Verdict {
        guard let u = URL(string: url), let sc = u.scheme?.lowercased(), sc == "http" || sc == "https" else {
            return .unknown("不是 HTTP 地址")
        }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(VODService.userAgent, forHTTPHeaderField: "User-Agent") }
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        let request = req
        do {
            let (d, r) = try await VODService.withTimeout(timeout + 0.5) { try await VODService.session.data(for: request) }
            guard let h = r as? HTTPURLResponse else { return .unknown("没有响应") }
            let code = h.statusCode
            let final = h.url ?? u
            if code == 416 { return .unknown("HTTP 416") }
            guard (200..<300).contains(code) else { return .bad("HTTP \(code)") }
            let ct = ((h.allHeaderFields["Content-Type"] as? String) ?? (h.allHeaderFields["content-type"] as? String) ?? "").lowercased()
            if d.isEmpty { return .bad("空内容") }
            let text = String(data: d, encoding: .utf8) ?? String(data: d.prefix(4096), encoding: .isoLatin1) ?? ""
            let t = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            if t.hasPrefix("#EXTM3U") {
                if variant, t.contains("#EXT-X-STREAM-INF"), let sub = firstVariant(t, base: final) {
                    let sv = await run(sub, headers: headers, timeout: max(timeout - 1, 2.5), variant: false)
                    if case .bad(let why) = sv { return .bad("子列表 \(why)") }
                }
                return .ok(final.absoluteString)
            }
            if t.hasPrefix("{") || t.hasPrefix("[") {
                return .bad("返回 JSON：" + String(t.prefix(60)).replacingOccurrences(of: "\n", with: " "))
            }
            if ct.contains("text/html") || CMSParser.isHTML(t) { return .bad("返回网页") }
            if MediaURL.isMediaResponse(contentType: ct, head: d) { return .ok(final.absoluteString) }
            if ct.hasPrefix("text/") { return .bad("返回文字：" + String(t.prefix(40)).replacingOccurrences(of: "\n", with: " ")) }
            return .unknown("类型 \(ct.isEmpty ? "未知" : ct)")
        } catch VODError.timeout {
            return .unknown("超时")
        } catch let e as URLError {
            if VODService.isTLS(e.code) { return .bad("TLS 错误 \(e.code.rawValue)") }
            switch e.code {
            case .timedOut: return .unknown("超时")
            case .cannotFindHost, .dnsLookupFailed: return .bad("域名无法解析")
            case .cannotConnectToHost: return .bad("连不上服务器")
            case .badServerResponse, .zeroByteResource: return .bad("服务器响应异常")
            case .cancelled: return .unknown("已取消")
            default: return .unknown("网络错误 \(e.code.rawValue)")
            }
        } catch {
            return .unknown("\(error)")
        }
    }

    /// m3u8 主列表里的第一个子列表地址
    static func firstVariant(_ m3u: String, base: URL) -> String? {
        var next = false
        for raw in m3u.components(separatedBy: .newlines) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("#EXT-X-STREAM-INF") { next = true; continue }
            if next, !l.isEmpty, !l.hasPrefix("#") {
                return URL(string: l, relativeTo: base)?.absoluteString
            }
        }
        return nil
    }

    /// 并发预检多个候选地址：按页面顺序返回第一个可用的；都不可用时返回第一个“无法确认”的；全部明确不可用返回 nil
    static func firstWorking(_ candidates: [String], headers: [String: String], timeout: TimeInterval = 4) async -> (url: String, verdict: Verdict)? {
        guard !candidates.isEmpty else { return nil }
        if candidates.count > 1 { VODLog.i("预检", "并发预检 \(candidates.count) 个候选地址") }
        let picked: (Int, Verdict)? = await withTaskGroup(of: (Int, Verdict).self) { g -> (Int, Verdict)? in
            for (i, c) in candidates.enumerated() {
                g.addTask { (i, await check(c, headers: headers, timeout: timeout)) }
            }
            var res = [Verdict?](repeating: nil, count: candidates.count)
            var graceStarted = false
            var graceOver = false
            for await r in g {
                if r.0 < 0 {
                    graceOver = true
                } else {
                    res[r.0] = r.1
                }
                // 按页面顺序：前面的都已有结果且不可用、当前这个可用 → 不用再等后面的
                var decided: (Int, Verdict)?
                var waiting = false
                for i in res.indices {
                    guard let v = res[i] else { waiting = true; break }
                    if v.isOK { decided = (i, v); break }
                }
                // 后面已有可用的、前面还在等：最多再等 1.2 秒，过了就用已可用的那个（不让慢地址拖住起播）
                if decided == nil, waiting, let later = res.firstIndex(where: { $0?.isOK == true }), let v = res[later] {
                    if graceOver {
                        decided = (later, v)
                    } else if !graceStarted {
                        graceStarted = true
                        g.addTask {
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            return (-1, .unknown(""))
                        }
                    }
                }
                if let d = decided {
                    g.cancelAll()
                    return d
                }
                if !waiting {
                    // 全部有结果了：取消还在等的计时任务，不让任务组多等
                    g.cancelAll()
                    break
                }
            }
            // 没有可用的：取第一个无法确认的
            for i in res.indices {
                if let v = res[i], !v.isBad { return (i, v) }
            }
            return nil
        }
        guard let p = picked else { return nil }
        return (candidates[p.0], p.1)
    }
}

/// 每主机可用通道记忆（持久化到 UserDefaults）：scheme（http/https）+ UA 类型（safari/okhttp/web）。
/// 2.0.9 教训：备用通道救回的 http 主机只记在内存、重启就忘，浏览路径还不走备用通道，
/// 检测说可用、点进去照样先超时。救回一次就落盘，重启后直接走对的通道。
actor VODHostMemo {
    static let shared = VODHostMemo()
    private var channels: [String: String] = [:]   // host -> "http|okhttp"
    private let key = "vodHostChannels"
    private var loaded = false

    private func load() {
        if loaded { return }
        loaded = true
        if let d = UserDefaults.standard.data(forKey: key),
           let m = try? JSONDecoder().decode([String: String].self, from: d) { channels = m }
    }
    private func save() {
        if let d = try? JSONEncoder().encode(channels) { UserDefaults.standard.set(d, forKey: key) }
    }
    /// 返回 (scheme, uaKind)，没记过返回 nil
    func channel(_ host: String?) -> (scheme: String, ua: String)? {
        load()
        guard let h = host?.lowercased(), let v = channels[h] else { return nil }
        let parts = v.split(separator: "|").map(String.init)
        guard parts.count == 2 else { return nil }
        return (parts[0], parts[1])
    }
    func mark(_ host: String?, scheme: String, ua: String) {
        load()
        guard let h = host?.lowercased(), !h.isEmpty else { return }
        let v = scheme + "|" + ua
        if channels[h] != v { channels[h] = v; save() }
    }
    func prefersHTTP(_ host: String?) -> Bool { channel(host)?.scheme == "http" }
    func markHTTP(_ host: String?) { mark(host, scheme: "http", ua: "safari") }
}
