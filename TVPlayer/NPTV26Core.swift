import Foundation

// 2.6.0：只用 Foundation 的逻辑（Linux 上可单独编译测试）：
// 线路体检排序、节目单全局搜索、二维码内容识别、订阅 / 配置地址导入导出、豆瓣详情解析。

// MARK: - 线路体检

/// 一条线路的体检结果（体检测速 + 实际播放结果都会更新它）
struct LineHealthRecord: Codable, Hashable {
    var ok: Bool
    /// 响应毫秒；-1 = 失败
    var ms: Int
    var checkedAt: Date
    /// 连续失败次数（体检失败、起播连不上都算；成功一次清零）
    var fails: Int
}

enum LineHealthLogic {
    /// 连续失败几次算坏线（一次失败可能只是网络抖动，不沉底）
    static let badAfterFails = 2
    /// 好线多久复查一次 / 坏线多久复查一次
    static let recheckOK: TimeInterval = 6 * 3600
    static let recheckBad: TimeInterval = 2 * 3600
    /// 结论超过 3 天就不再用（线路可能已经恢复）
    static let expiry: TimeInterval = 3 * 86400

    static func isBad(_ r: LineHealthRecord?, now: Date = Date()) -> Bool {
        guard let r = r else { return false }
        if now.timeIntervalSince(r.checkedAt) > expiry { return false }
        return r.fails >= badAfterFails
    }

    static func needsCheck(_ r: LineHealthRecord?, now: Date = Date()) -> Bool {
        guard let r = r else { return true }
        return now.timeIntervalSince(r.checkedAt) > (isBad(r, now: now) ? recheckBad : recheckOK)
    }

    /// 记一次结果：ms > 0 成功，否则失败
    static func update(_ r: LineHealthRecord?, ms: Int, now: Date = Date()) -> LineHealthRecord {
        if ms > 0 { return LineHealthRecord(ok: true, ms: ms, checkedAt: now, fails: 0) }
        return LineHealthRecord(ok: false, ms: -1, checkedAt: now, fails: (r?.fails ?? 0) + 1)
    }

    /// 坏线沉底（其余保持原顺序）；keep 里的线路（手选首选）不动位置也不沉底
    static func order(_ urls: [String], bad: Set<String>, keep: String? = nil) -> [String] {
        guard !bad.isEmpty else { return urls }
        let isBad: (String) -> Bool = { bad.contains($0) && $0 != keep }
        let good = urls.filter { !isBad($0) }
        let b = urls.filter { isBad($0) }
        return good + b
    }

    /// 自动换线：从当前线路往后找没试过的，先跳过坏线；只剩坏线时再用坏线
    static func nextIndex(count: Int, current: Int, tried: Set<Int>, bad: Set<Int>) -> Int? {
        guard count > 0 else { return nil }
        var fallback: Int?
        for k in 1...count {
            let n = ((current + k) % count + count) % count
            if tried.contains(n) { continue }
            if !bad.contains(n) { return n }
            if fallback == nil { fallback = n }
        }
        return fallback
    }

    /// 这一轮要测哪些线路：按频道优先级（收藏、最近在前），只测 http(s)、只测到期的，最多 maxURLs 条
    static func pick(_ channels: [[String]], records: [String: LineHealthRecord], now: Date = Date(), maxURLs: Int) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for urls in channels {
            for u in urls {
                guard out.count < maxURLs else { return out }
                let l = u.lowercased()
                guard l.hasPrefix("http://") || l.hasPrefix("https://"), !seen.contains(u) else { continue }
                seen.insert(u)
                if needsCheck(records[u], now: now) { out.append(u) }
            }
        }
        return out
    }

    /// 清理：超过 7 天没更新的记录删掉，最多留 maxCount 条（最新的）
    static func prune(_ m: [String: LineHealthRecord], now: Date = Date(), maxCount: Int = 5000) -> [String: LineHealthRecord] {
        var kept = m.filter { now.timeIntervalSince($0.value.checkedAt) < 7 * 86400 }
        if kept.count > maxCount {
            let sorted = kept.sorted { $0.value.checkedAt > $1.value.checkedAt }.prefix(maxCount)
            kept = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
        return kept
    }
}

// MARK: - 节目单全局搜索

struct EPGHit: Hashable {
    enum State: Int, Hashable { case live = 0, upcoming = 1, past = 2 }
    let channel: String
    let programme: Programme
    let state: State
}

enum EPGSearch {
    /// 归一化：全角转半角、小写、去掉空白和常见标点（“新闻联播”“新闻 联播”“《新闻联播》”都能搜到）
    static func normalize(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            var v = u.value
            if v == 0x3000 { continue }
            if v >= 0xFF01 && v <= 0xFF5E { v -= 0xFEE0 }
            guard let c = Unicode.Scalar(v) else { continue }
            if CharacterSet.whitespacesAndNewlines.contains(c) || CharacterSet.punctuationCharacters.contains(c) || CharacterSet.symbols.contains(c) { continue }
            out.append(c)
        }
        return String(out).lowercased()
    }

    /// 搜节目名：正在播的在前（按频道顺序），然后即将播出（按开始时间），最后已播出（新的在前，只看 pastDays 天内）
    static func search(_ q: String, in list: [(channel: String, programmes: [Programme])], now: Date = Date(),
                       pastDays: Double = 7, futureDays: Double = 7, limit: Int = 300) -> [EPGHit] {
        let key = normalize(q)
        guard !key.isEmpty else { return [] }
        let minStart = now.addingTimeInterval(-pastDays * 86400)
        let maxStart = now.addingTimeInterval(futureDays * 86400)
        var live: [EPGHit] = [], up: [EPGHit] = [], past: [EPGHit] = []
        var cache: [String: String] = [:]
        for (ch, ps) in list {
            for p in ps where p.stop > minStart && p.start < maxStart {
                let n: String
                if let c = cache[p.title] { n = c } else { n = normalize(p.title); cache[p.title] = n }
                guard n.contains(key) else { continue }
                if p.start <= now && now < p.stop { live.append(EPGHit(channel: ch, programme: p, state: .live)) }
                else if p.start > now { up.append(EPGHit(channel: ch, programme: p, state: .upcoming)) }
                else { past.append(EPGHit(channel: ch, programme: p, state: .past)) }
            }
        }
        up.sort { ($0.programme.start, $0.channel) < ($1.programme.start, $1.channel) }
        past.sort { $0.programme.start != $1.programme.start ? $0.programme.start > $1.programme.start : $0.channel < $1.channel }
        return Array((live + up + past).prefix(limit))
    }

    static func progress(_ p: Programme, now: Date = Date()) -> Double {
        let total = p.stop.timeIntervalSince(p.start)
        guard total > 0 else { return 0 }
        return min(max(now.timeIntervalSince(p.start) / total, 0), 1)
    }
}

// MARK: - 订阅 / 配置地址导入导出

/// 一条导入导出的地址（直播订阅、影视配置地址或手动影视源）
struct AddressEntry: Codable, Hashable {
    enum Kind: String, Codable { case live, config, source }
    var name: String
    var url: String
    var kind: Kind?
    // 直播订阅级设置
    var ua: String?
    var referer: String?
    var epg: String?
    var autoRefreshHours: Int?
    // 影视配置订阅设置
    var autoSync: Bool?
    var importParses: Bool?
    var importLives: Bool?

    init(name: String, url: String, kind: Kind? = nil) {
        self.name = name; self.url = url; self.kind = kind
    }
}

/// NPTV 导出的 JSON 外壳
struct AddressExport: Codable {
    var nptv: String          // "live" / "vod"
    var version: Int
    var exportedAt: Date?
    var items: [AddressEntry]
}

enum AddressIO {
    // MARK: 导出

    /// 纯文本：每行一条，“名称,地址”；没名称只写地址
    static func exportText(_ items: [AddressEntry]) -> String {
        items.map { e in
            let n = e.name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "，")
            return n.isEmpty ? e.url : n + "," + e.url
        }.joined(separator: "\n") + (items.isEmpty ? "" : "\n")
    }

    static func exportJSON(_ items: [AddressEntry], scope: String, now: Date = Date()) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        let d = (try? e.encode(AddressExport(nptv: scope, version: 1, exportedAt: now, items: items))) ?? Data()
        return String(data: d, encoding: .utf8) ?? "{}"
    }

    // MARK: 导入

    /// 识别：NPTV 导出的 JSON / TVBox 多仓 JSON（urls、storeHouse）/ 地址数组 / 多行文本（纯地址、名称,地址、空格或逗号分隔）
    static func parse(_ raw: String) -> [AddressEntry] {
        var text = raw
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("{") || t.hasPrefix("["), let j = parseJSON(t) { return dedupe(j) }
        return dedupe(parseText(t))
    }

    static func parseJSON(_ t: String) -> [AddressEntry]? {
        guard let d = t.data(using: .utf8) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let ex = try? dec.decode(AddressExport.self, from: d) {
            return ex.items.compactMap { e in
                var e = e
                e.url = cleanURL(e.url)
                e.name = e.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return isAddress(e.url) ? e : nil
            }
        }
        guard let o = try? JSONSerialization.jsonObject(with: d) else { return nil }
        var out: [AddressEntry] = []
        func take(_ any: Any?) {
            if let arr = any as? [Any] {
                for x in arr {
                    if let s = x as? String { let u = cleanURL(s); if isAddress(u) { out.append(AddressEntry(name: "", url: u)) } }
                    else if let m = x as? [String: Any] {
                        let u = cleanURL(str(m["url"]) .isEmpty ? (str(m["sourceUrl"]).isEmpty ? str(m["api"]) : str(m["sourceUrl"])) : str(m["url"]))
                        let n = str(m["name"]).isEmpty ? str(m["sourceName"]) : str(m["name"])
                        if isAddress(u) { out.append(AddressEntry(name: n.trimmingCharacters(in: .whitespacesAndNewlines), url: u)) }
                    }
                }
            }
        }
        if let m = o as? [String: Any] {
            take(m["urls"])
            take(m["storeHouse"])
            take(m["items"])
            if out.isEmpty, let u = m["url"] as? String, isAddress(cleanURL(u)) {
                out.append(AddressEntry(name: str(m["name"]), url: cleanURL(u)))
            }
        } else {
            take(o)
        }
        return out
    }

    static func parseText(_ t: String) -> [AddressEntry] {
        var out: [AddressEntry] = []
        for rawLine in t.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            let found = urls(in: line)
            guard !found.isEmpty else { continue }
            if found.count == 1 {
                let r = found[0]
                let before = String(line[line.startIndex..<r.range.lowerBound])
                let name = before.trimmingCharacters(in: CharacterSet(charactersIn: " \t,，|:：=-—")).trimmingCharacters(in: .whitespaces)
                out.append(AddressEntry(name: name, url: r.url))
            } else {
                for r in found { out.append(AddressEntry(name: "", url: r.url)) }
            }
        }
        return out
    }

    /// 一行里的地址（以空白、逗号结尾）
    static func urls(in line: String) -> [(url: String, range: Range<String.Index>)] {
        var out: [(String, Range<String.Index>)] = []
        let lower = line.lowercased()
        var i = lower.startIndex
        let stops: Set<Character> = [" ", "\t", ",", "，", "\"", "'", "<", ">", "|"]
        while i < lower.endIndex {
            let rest = lower[i...]
            var schemeLen = 0
            for s in ["https://", "http://", "file://"] where rest.hasPrefix(s) { schemeLen = s.count; break }
            // 只在词首识别（避免把 “xhttp://” 拆出来）
            let atWordStart = i == lower.startIndex || stops.contains(lower[lower.index(before: i)]) || lower[lower.index(before: i)] == "=" || lower[lower.index(before: i)] == ":" || lower[lower.index(before: i)] == "："
            if schemeLen > 0 && atWordStart {
                var j = lower.index(i, offsetBy: schemeLen)
                while j < lower.endIndex, !stops.contains(lower[j]) { j = lower.index(after: j) }
                let u = cleanURL(String(line[i..<j]))
                if isAddress(u) { out.append((u, i..<j)) }
                i = j
            } else {
                i = lower.index(after: i)
            }
        }
        return out
    }

    static func cleanURL(_ s: String) -> String {
        var u = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let l = u.last {
            if ")]}）】。，\"'".contains(l) { u.removeLast(); continue }
            // “地址;pk;密钥” 里的分号是配置的一部分，不能去
            if (l == ";" || l == "；"), !u.contains(";pk;") { u.removeLast(); continue }
            break
        }
        return u
    }

    static func isAddress(_ u: String) -> Bool {
        let l = u.lowercased()
        guard l.hasPrefix("http://") || l.hasPrefix("https://") || l.hasPrefix("file://") else { return false }
        return u.count > (l.hasPrefix("https") ? 9 : 8)
    }

    /// 去重用的键：去掉首尾空白和结尾的 “/”，协议和域名不分大小写
    static func key(_ u: String) -> String {
        var s = u.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if let r = s.range(of: "://") {
            let afterScheme = s[r.upperBound...]
            let hostEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
            let head = s[s.startIndex..<hostEnd].lowercased()
            return head + s[hostEnd...]
        }
        return s.lowercased()
    }

    /// 同一批里重复的地址只留第一条（名称为空时用后面带名称的补上）
    static func dedupe(_ items: [AddressEntry]) -> [AddressEntry] {
        var out: [AddressEntry] = []
        var idx: [String: Int] = [:]
        for e in items {
            let k = key(e.url)
            if let i = idx[k] {
                if out[i].name.isEmpty && !e.name.isEmpty { out[i].name = e.name }
                continue
            }
            idx[k] = out.count
            out.append(e)
        }
        return out
    }

    /// 和已有地址比：返回要新增的和跳过的条数
    static func merge(_ incoming: [AddressEntry], existing: [String]) -> (added: [AddressEntry], skipped: Int) {
        let have = Set(existing.map { key($0) })
        let list = dedupe(incoming)
        let added = list.filter { !have.contains(key($0.url)) }
        return (added, incoming.count - added.count)
    }

    /// 影视：这条地址是苹果CMS 接口（当影视源）还是 TVBox 配置地址（当配置订阅）
    static func vodKind(_ e: AddressEntry) -> AddressEntry.Kind {
        if let k = e.kind, k != .live { return k }
        let l = e.url.lowercased()
        if l.contains("/provide/vod") || l.contains("api.php/provide") || l.contains("/api.php/app/") { return .source }
        return .config
    }

    private static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
}

// MARK: - 二维码内容

enum QRPayload: Equatable {
    /// nptv:// 深链
    case deepLink(String)
    /// 直播订阅地址
    case live(String)
    /// TVBox / 影视配置地址
    case vod(String)
    /// 一个地址，看不出是直播还是影视（让用户选）
    case url(String)
    /// 多条地址（地址清单 / NPTV 导出）
    case list([AddressEntry])
    /// m3u / txt 频道列表正文
    case liveText(String)
    /// TVBox 配置 JSON 正文
    case vodText(String)
    case unknown(String)

    static func classify(_ raw: String) -> QRPayload {
        var s = raw
        if s.hasPrefix("\u{FEFF}") { s.removeFirst() }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .unknown(raw) }
        let l = t.lowercased()
        if l.hasPrefix("nptv://") { return .deepLink(t) }
        if l.hasPrefix("#extm3u") || l.contains(",#genre#") || l.contains("#extinf") { return .liveText(t) }
        if t.hasPrefix("{") || t.hasPrefix("[") {
            if let d = t.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                if o["nptv"] != nil, let items = AddressIO.parseJSON(t), !items.isEmpty { return .list(items) }
                if o["sites"] != nil || o["lives"] != nil || o["spider"] != nil || o["parses"] != nil { return .vodText(t) }
                if o["urls"] != nil || o["storeHouse"] != nil { return .vodText(t) }
            }
            let items = AddressIO.parse(t)
            return items.isEmpty ? .unknown(t) : .list(items)
        }
        let items = AddressIO.parse(t)
        if items.count > 1 { return .list(items) }
        if items.count == 1, let u = items.first?.url {
            // 只有一个地址、而且整段内容基本就是这个地址（可带名称）
            switch guessKind(u) {
            case .live?: return .live(u)
            case .config?, .source?: return .vod(u)
            case nil: return .url(u)
            }
        }
        // 没有协议头的配置（例如 “pk 地址;pk;密钥” 之外的纯文本）
        return .unknown(t)
    }

    /// 按地址特征猜类型；猜不出返回 nil
    static func guessKind(_ u: String) -> AddressEntry.Kind? {
        let l = u.lowercased()
        let path = l.components(separatedBy: "?")[0]
        if l.contains(";pk;") || path.hasSuffix(".json") || l.contains("tvbox") || path.hasSuffix(".jar") || l.contains("/provide/vod") { return .config }
        if path.hasSuffix(".m3u") || path.hasSuffix(".m3u8") || path.hasSuffix(".txt") || l.contains("m3u") || l.contains("iptv") { return .live }
        return nil
    }
}

// MARK: - 豆瓣详情（公开页面，不需要密钥）

struct DoubanSuggest: Hashable {
    var id: String
    var title: String
    var subTitle: String
    var year: String
    var type: String
}

struct DoubanInfo: Codable, Hashable {
    var id: String
    var title = ""
    var rating = ""
    var votes = ""
    var year = ""
    var summary = ""
    var directors: [String] = []
    var actors: [String] = []
    var genres: [String] = []
    var isEmpty: Bool { rating.isEmpty && summary.isEmpty && actors.isEmpty }
}

enum DoubanParse {
    /// j/subject_suggest 返回的 JSON 数组
    static func suggestions(_ d: Data) -> [DoubanSuggest] {
        guard let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
        return arr.compactMap { m in
            let id = (m["id"] as? String) ?? (m["id"] as? NSNumber)?.stringValue ?? ""
            let t = (m["title"] as? String) ?? ""
            guard !id.isEmpty, !t.isEmpty else { return nil }
            return DoubanSuggest(id: id, title: t, subTitle: (m["sub_title"] as? String) ?? "",
                                 year: (m["year"] as? String) ?? "", type: (m["type"] as? String) ?? "")
        }
    }

    /// 挑最像的一条：片名归一化后完全一致优先，年份一致加分；都不像返回 nil（宁可不显示也不显示错的）
    static func best(_ list: [DoubanSuggest], title: String, year: String) -> DoubanSuggest? {
        let key = cleanTitle(title)
        guard !key.isEmpty else { return nil }
        var bestScore = 0
        var bestItem: DoubanSuggest?
        for s in list where s.type.isEmpty || s.type == "movie" || s.type == "tv" {
            let n = cleanTitle(s.title)
            var score = 0
            if n == key { score = 10 } else if n.hasPrefix(key) || key.hasPrefix(n) { score = 5 } else { continue }
            if !year.isEmpty, !s.year.isEmpty { score += (s.year == year ? 4 : -3) }
            if score > bestScore { bestScore = score; bestItem = s }
        }
        return bestScore >= 5 ? bestItem : nil
    }

    /// 片名归一化：去掉 “第二季”“国语”“高清” 之类后缀和标点
    static func cleanTitle(_ t: String) -> String {
        var s = t
        for suf in ["国语版", "粤语版", "国语", "粤语", "高清", "蓝光", "完整版", "未删减版", "未删减", "TC", "HD"] {
            s = s.replacingOccurrences(of: suf, with: "")
        }
        return EPGSearch.normalize(s)
    }

    /// 解析电影详情页 HTML（movie.douban.com/subject/<id>/）
    static func subject(_ html: String, id: String) -> DoubanInfo {
        var info = DoubanInfo(id: id)
        info.title = first(html, #"<span property="v:itemreviewed">([^<]+)</span>"#) ?? ""
        info.rating = first(html, #"property="v:average"[^>]*>\s*([0-9.]+)\s*<"#) ?? ""
        info.votes = first(html, #"property="v:votes"[^>]*>\s*([0-9]+)\s*<"#) ?? ""
        info.year = first(html, #"<span class="year">\(([0-9]{4})\)</span>"#) ?? ""
        // 有“展开全部”时完整简介在 class="all hidden" 里
        let sum = first(html, #"<span class="all hidden"[^>]*>([\s\S]*?)</span>"#)
            ?? first(html, #"<span property="v:summary"[^>]*>([\s\S]*?)</span>"#) ?? ""
        info.summary = clean(sum)
        info.directors = all(html, #"rel="v:directedBy"[^>]*>([^<]+)</a>"#)
        info.actors = Array(all(html, #"rel="v:starring"[^>]*>([^<]+)</a>"#).prefix(12))
        info.genres = all(html, #"property="v:genre"[^>]*>([^<]+)</span>"#)
        return info
    }

    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "<br />", with: "\n").replacingOccurrences(of: "<br/>", with: "\n").replacingOccurrences(of: "<br>", with: "\n")
        if let re = try? NSRegularExpression(pattern: "<[^>]+>") {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        }
        t = t.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "\u{3000}", with: "")
        let lines = t.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    private static func first(_ s: String, _ p: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: p),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        let v = String(s[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    private static func all(_ s: String, _ p: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: p) else { return [] }
        var out: [String] = []
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) where m.numberOfRanges > 1 {
            if let r = Range(m.range(at: 1), in: s) {
                let v = String(s[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty, !out.contains(v) { out.append(v) }
            }
        }
        return out
    }
}
