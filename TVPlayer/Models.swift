import Foundation

/// 2.5.0：直播回看 / 时移信息（来自 m3u 的 catchup / catchup-source / catchup-days，或 #EXTM3U 上的默认值）
struct CatchupInfo: Hashable, Codable {
    /// append / default / shift / flussonic / flussonic-hls / flussonic-ts / xc
    var mode: String
    /// 模板，例如 `?playseek=${(b)yyyyMMddHHmmss}-${(e)yyyyMMddHHmmss}`
    var source: String
    /// 可回看的天数（默认 7）
    var days: Int
}

struct Channel: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let tvgID: String
    let logo: String
    let group: String
    /// 主线在前，备用线路在后
    var urls: [String]
    /// 2.5.0：回看（频道级默认；某条线路自己的设置在 catchupByURL 里）
    var catchup: CatchupInfo? = nil
    /// 2.5.0：每条线路的 HTTP 请求头（地址 → ["User-Agent": …, "Referer": …]），已合并订阅级 UA / Referer
    var headers: [String: [String: String]] = [:]
    /// 2.5.0：线路名（地址 → `$` 后面的名字，例如 “IPV6”“线路1”）
    var lineNames: [String: String] = [:]
    /// 2.5.0：节目单时间偏移（小时，tvg-shift）
    var tvgShift: Double = 0
    /// 2.5.0：某条线路自己的回看设置（同名频道合并后，每条线路可能来自不同的 #EXTINF）
    var catchupByURL: [String: CatchupInfo] = [:]

    /// 有没有任何一条线路能回看
    var supportsCatchup: Bool {
        if let c = catchup, Catchup.usable(c) { return true }
        return catchupByURL.values.contains { Catchup.usable($0) }
    }

    /// 这条线路要带的请求头（没有就是空）
    func headers(for url: String) -> [String: String] { headers[url] ?? [:] }

    /// 第 i 条线路的名字（`$名字`），没有返回 nil（界面上显示 “线路 n”）
    func lineName(at i: Int) -> String? {
        guard urls.indices.contains(i) else { return nil }
        if let n = lineNames[urls[i]], !n.isEmpty { return n }
        return nil
    }
}

struct Subscription: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String
    /// 2.5.0：请求订阅和播放线路时用的 User-Agent（空 = 默认）
    var ua: String = ""
    /// 2.5.0：Referer（空 = 不带）
    var referer: String = ""
    /// 2.5.0：手动填写的节目单地址（可多个，用逗号分隔），和订阅里的 x-tvg-url 合并，优先用这里的
    var epgURL: String = ""
    /// 2.5.0：自动刷新：-1 = 每次启动时，0 = 只手动，6 / 12 / 24 = 每隔几小时
    var autoRefreshHours: Int = -1
    /// 2.5.0：上次成功拉到订阅的时间
    var lastFetched: Date? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, url, ua, referer, epgURL, autoRefreshHours, lastFetched
    }
}

extension Subscription {
    /// 兼容旧版本保存的数据（只有 id / name / url）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try c.decode(String.self, forKey: .url)
        ua = try c.decodeIfPresent(String.self, forKey: .ua) ?? ""
        referer = try c.decodeIfPresent(String.self, forKey: .referer) ?? ""
        epgURL = try c.decodeIfPresent(String.self, forKey: .epgURL) ?? ""
        autoRefreshHours = try c.decodeIfPresent(Int.self, forKey: .autoRefreshHours) ?? -1
        lastFetched = try c.decodeIfPresent(Date.self, forKey: .lastFetched)
    }

    /// 本地导入的文件订阅（file://）
    var isLocalFile: Bool { url.lowercased().hasPrefix("file://") }

    /// 手动节目单地址拆成列表
    var manualEPGs: [String] {
        epgURL.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.lowercased().hasPrefix("http") }
    }
}

/// 解析结果（完整版）
struct LiveParseResult {
    var channels: [Channel]
    /// 所有节目单地址（x-tvg-url / url-tvg，逗号分隔的会拆开）
    var epgURLs: [String]
    var epgURL: String? { epgURLs.first }
}

enum M3UParser {
    static let backupGroup = "备用线路"
    static let backupSuffix = " 备用"

    /// 旧接口：保留给其他调用方
    static func parse(_ text: String) -> (channels: [Channel], epgURL: String?) {
        let r = parseFull(text)
        return (r.channels, r.epgURL)
    }

    private struct Pending {
        var name: String
        var tvgID: String
        var logo: String
        var group: String?
        var catchup: CatchupInfo?
        var shift: Double
        var headers: [String: String]
    }

    /// 解析 m3u / txt。同名频道合并成一个频道的多条线路；「备用线路」分组里的「XXX 备用」并入 XXX。
    /// TXT：`名称,地址$线路名`、`名称,地址1#地址2`、`分组,#genre#`。
    /// M3U：属性支持双引号 / 单引号 / 不带引号；#EXTGRP；#EXTVLCOPT / #KODIPROP / #EXTHTTP 请求头；
    /// 地址后面的 `|User-Agent=…&Referer=…`；catchup / catchup-source / catchup-days / tvg-shift（#EXTM3U 上的作为默认值）。
    static func parseFull(_ input: String) -> LiveParseResult {
        var text = input
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }

        var epgs: [String] = []
        var order: [String] = []
        var map: [String: Channel] = [:]

        // #EXTM3U 上的默认值
        var defCatchup: CatchupInfo?
        var defShift: Double = 0
        var defHeaders: [String: String] = [:]

        var pending: Pending?
        var extGroup: String?
        var optHeaders: [String: String] = [:]
        var txtGroup = "其他"

        func addEPGs(_ v: String?) {
            guard let v = v else { return }
            for e in v.components(separatedBy: ",") {
                let t = e.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, !epgs.contains(t) { epgs.append(t) }
            }
        }

        func add(name: String, tvgID: String, logo: String, group: String, line: ParsedURL,
                 catchup: CatchupInfo?, shift: Double, headers: [String: String]) {
            var h = defHeaders
            for (k, v) in headers { h[k] = v }
            for (k, v) in line.headers { h[k] = v }
            let url = line.url
            if var c = map[name] {
                if !c.urls.contains(url) { c.urls.append(url) }
                if !h.isEmpty, c.headers[url] == nil { c.headers[url] = h }
                if let n = line.name, c.lineNames[url] == nil { c.lineNames[url] = n }
                if let cu = catchup {
                    if c.catchupByURL[url] == nil { c.catchupByURL[url] = cu }
                    if c.catchup == nil { c.catchup = cu }
                }
                map[name] = c
            } else {
                var c = Channel(name: name, tvgID: tvgID, logo: logo, group: group, urls: [url])
                if !h.isEmpty { c.headers[url] = h }
                if let n = line.name { c.lineNames[url] = n }
                if let cu = catchup { c.catchup = cu; c.catchupByURL[url] = cu }
                c.tvgShift = shift
                map[name] = c
                order.append(name)
            }
        }

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let upper = line.uppercased()
            if upper.hasPrefix("#EXTM3U") {
                let a = attributes(String(line.dropFirst(7)))
                addEPGs(a["x-tvg-url"])
                addEPGs(a["url-tvg"])
                addEPGs(a["tvg-url"])
                if let s = a["tvg-shift"], let d = Double(s) { defShift = d }
                defCatchup = catchupInfo(a, fallback: nil) ?? defCatchup
                if let ua = a["http-user-agent"] ?? a["user-agent"], !ua.isEmpty { defHeaders["User-Agent"] = ua }
                if let r = a["http-referrer"] ?? a["http-referer"] ?? a["referer"], !r.isEmpty { defHeaders["Referer"] = r }
            } else if upper.hasPrefix("#EXTINF") {
                let (head, title) = splitTitle(line)
                let a = attributes(head)
                var name = title.trimmingCharacters(in: .whitespaces)
                let groupAttr = a["group-title"].flatMap { $0.isEmpty ? nil : $0 }
                var tvgName = a["tvg-name"].flatMap { $0.isEmpty ? nil : $0 } ?? name
                if groupAttr == backupGroup, name.hasSuffix(backupSuffix) {
                    name = String(name.dropLast(backupSuffix.count))
                    tvgName = name
                }
                if name.isEmpty { name = tvgName }
                var h: [String: String] = [:]
                if let ua = a["http-user-agent"] ?? a["user-agent"], !ua.isEmpty { h["User-Agent"] = ua }
                if let r = a["http-referrer"] ?? a["http-referer"] ?? a["referer"], !r.isEmpty { h["Referer"] = r }
                let tid = a["tvg-id"].flatMap { $0.isEmpty ? nil : $0 } ?? tvgName
                let shift = a["tvg-shift"].flatMap { Double($0) } ?? defShift
                pending = Pending(name: name, tvgID: tid, logo: a["tvg-logo"] ?? "", group: groupAttr,
                                  catchup: catchupInfo(a, fallback: defCatchup), shift: shift, headers: h)
            } else if upper.hasPrefix("#EXTGRP:") {
                let g = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                if !g.isEmpty { extGroup = g }
            } else if upper.hasPrefix("#EXTVLCOPT:") {
                let opt = String(line.dropFirst(11))
                if let eq = opt.firstIndex(of: "=") {
                    let k = opt[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = String(opt[opt.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    switch k {
                    case "http-user-agent": optHeaders["User-Agent"] = v
                    case "http-referrer", "http-referer": optHeaders["Referer"] = v
                    case "http-origin": optHeaders["Origin"] = v
                    case "http-cookie": optHeaders["Cookie"] = v
                    default: break
                    }
                }
            } else if upper.hasPrefix("#KODIPROP:") {
                let opt = String(line.dropFirst(10))
                if let eq = opt.firstIndex(of: "=") {
                    let k = opt[..<eq].lowercased()
                    let v = String(opt[opt.index(after: eq)...])
                    if k.hasSuffix("stream_headers") || k.hasSuffix("common_headers") || k.hasSuffix("manifest_headers") {
                        for (hk, hv) in pipeHeaders(v) { optHeaders[hk] = hv }
                    }
                }
            } else if upper.hasPrefix("#EXTHTTP:") {
                let json = String(line.dropFirst(9))
                if let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    for (k, v) in o { if let s = v as? String { optHeaders[canonicalHeader(k)] = s } }
                }
            } else if line.hasPrefix("#") {
                continue
            } else if let p = pending {
                if let pu = parseURL(line) {
                    let grp0 = p.group ?? extGroup ?? "其他"
                    let grp = grp0 == backupGroup ? "其他" : grp0
                    add(name: p.name, tvgID: p.tvgID, logo: p.logo, group: grp, line: pu,
                        catchup: p.catchup, shift: p.shift, headers: p.headers.merging(optHeaders) { _, b in b })
                }
                pending = nil
                extGroup = nil
                optHeaders = [:]
            } else if let comma = line.firstIndex(of: ",") {
                // txt 格式：名称,地址 / 分组,#genre#
                let name = line[..<comma].trimmingCharacters(in: .whitespaces)
                let rest = line[line.index(after: comma)...].trimmingCharacters(in: .whitespaces)
                if rest.lowercased().hasPrefix("#genre#") {
                    txtGroup = name.isEmpty ? "其他" : name
                    continue
                }
                guard !name.isEmpty else { continue }
                for part in rest.components(separatedBy: "#") {
                    let u = part.trimmingCharacters(in: .whitespaces)
                    guard !u.isEmpty, let pu = parseURL(u) else { continue }
                    add(name: name, tvgID: name, logo: "", group: txtGroup, line: pu, catchup: nil, shift: 0, headers: [:])
                }
            }
        }
        return LiveParseResult(channels: order.compactMap { map[$0] }, epgURLs: epgs)
    }

    // MARK: 地址

    struct ParsedURL: Equatable {
        var url: String
        var name: String?
        var headers: [String: String]
    }

    /// 处理一条地址：去掉 `$线路名`（`${…}` 模板不算），拆出 `|User-Agent=…&Referer=…` 请求头。不是流地址返回 nil
    static func parseURL(_ raw: String) -> ParsedURL? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        var name: String?
        var idx = s.startIndex
        while let r = s.range(of: "$", range: idx..<s.endIndex) {
            let next = r.upperBound
            if next < s.endIndex, s[next] == "{" { idx = next; continue }
            let n = s[next...].trimmingCharacters(in: .whitespaces)
            name = n.isEmpty ? nil : n
            s = String(s[..<r.lowerBound])
            break
        }
        var headers: [String: String] = [:]
        if let bar = s.firstIndex(of: "|") {
            headers = pipeHeaders(String(s[s.index(after: bar)...]))
            s = String(s[..<bar])
        }
        s = s.trimmingCharacters(in: .whitespaces)
        guard StreamProto.isStream(s) else { return nil }
        return ParsedURL(url: s, name: name, headers: headers)
    }

    /// `User-Agent=xxx&Referer=yyy` → 请求头
    static func pipeHeaders(_ s: String) -> [String: String] {
        var h: [String: String] = [:]
        for kv in s.components(separatedBy: "&") {
            guard let eq = kv.firstIndex(of: "=") else { continue }
            let k = kv[..<eq].trimmingCharacters(in: .whitespaces)
            var v = String(kv[kv.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
            v = v.removingPercentEncoding ?? v
            guard !k.isEmpty, !v.isEmpty else { continue }
            h[canonicalHeader(k)] = v
        }
        return h
    }

    static func canonicalHeader(_ k: String) -> String {
        switch k.lowercased() {
        case "user-agent", "useragent", "ua", "http-user-agent": return "User-Agent"
        case "referer", "referrer", "http-referrer", "http-referer": return "Referer"
        case "origin", "http-origin": return "Origin"
        case "cookie": return "Cookie"
        default: return k
        }
    }

    // MARK: 属性

    /// `#EXTINF:-1 a="b" c='d',名称` → (属性部分, 名称)。名称 = 引号外第一个逗号后面的文字
    static func splitTitle(_ line: String) -> (String, String) {
        var quote: Character?
        for i in line.indices {
            let ch = line[i]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                // 只有紧跟在 = 后面的引号才算属性值的引号（避免名称里的撇号）
                if i > line.startIndex, line[line.index(before: i)] == "=" { quote = ch }
            } else if ch == "," {
                return (String(line[..<i]), String(line[line.index(after: i)...]))
            }
        }
        return (line, "")
    }

    /// 解析 key=value 属性（值可以是双引号 / 单引号 / 不带引号），key 统一小写
    static func attributes(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        let chars = Array(s)
        var i = 0
        let n = chars.count
        while i < n {
            while i < n, chars[i] == " " || chars[i] == "\t" { i += 1 }
            let keyStart = i
            while i < n, chars[i] != "=", chars[i] != " ", chars[i] != "\t" { i += 1 }
            guard i < n, chars[i] == "=" else { continue }   // 没有 = 的词（比如时长 -1），跳过
            let key = String(chars[keyStart..<i]).lowercased()
            i += 1
            var value = ""
            if i < n, chars[i] == "\"" || chars[i] == "'" {
                let q = chars[i]
                i += 1
                let vs = i
                while i < n, chars[i] != q { i += 1 }
                value = String(chars[vs..<min(i, n)])
                if i < n { i += 1 }
            } else {
                let vs = i
                while i < n, chars[i] != " ", chars[i] != "\t" { i += 1 }
                value = String(chars[vs..<i])
            }
            if !key.isEmpty, out[key] == nil { out[key] = value }
        }
        return out
    }

    /// 从属性里取回看信息
    static func catchupInfo(_ a: [String: String], fallback: CatchupInfo?) -> CatchupInfo? {
        var mode = (a["catchup"] ?? a["catchup-type"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let source = a["catchup-source"] ?? a["catchup-template"] ?? ""
        let daysAttr = a["catchup-days"] ?? a["timeshift"]
        if mode.isEmpty && source.isEmpty && daysAttr == nil { return fallback }
        if mode.isEmpty {
            if !source.isEmpty {
                mode = (source.hasPrefix("?") || source.hasPrefix("&")) ? "append" : "default"
            } else if let fb = fallback {
                mode = fb.mode
            } else {
                mode = "shift"
            }
        }
        let days = daysAttr.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? fallback?.days ?? 7
        let src = source.isEmpty ? (fallback?.mode == mode ? (fallback?.source ?? "") : "") : source
        return CatchupInfo(mode: mode, source: src, days: days > 0 ? days : 7)
    }
}

/// 支持的流媒体协议
enum StreamProto {
    static let schemes = ["http", "https", "rtmp", "rtmps", "rtsp", "rtp", "udp", "mms", "mmsh", "srt"]
    static func isStream(_ s: String) -> Bool {
        let l = s.lowercased()
        return schemes.contains { l.hasPrefix($0 + "://") }
    }
    static func scheme(_ s: String) -> String { URL(string: s)?.scheme?.lowercased() ?? "" }
    static func isHTTP(_ s: String) -> Bool { let x = scheme(s); return x == "http" || x == "https" }
    /// HLS：地址里带 .m3u8
    static func isHLS(_ s: String) -> Bool { isHTTP(s) && s.lowercased().contains(".m3u8") }
    /// 显示用的协议名
    static func label(_ s: String) -> String {
        let x = scheme(s)
        if isHLS(s) { return "HLS" }
        switch x {
        case "http", "https": return "HTTP"
        case "": return ""
        default: return x.uppercased()
        }
    }
}
