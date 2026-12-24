import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// 影视源（点播）：数据模型 + 苹果CMS v10 接口解析 + TVBox 配置解析。
// 这个文件只用 Foundation（不依赖 UIKit / SwiftUI），可以单独在 Linux 上用 swiftc 编译测试。

// MARK: 模型

/// 用户添加的影视源（苹果CMS v10 采集接口，JSON 或 XML）
struct VODSource: Codable, Identifiable, Hashable {
    enum Format: String, Codable, CaseIterable { case auto, json, xml }
    var id = UUID()
    var name: String
    /// 接口地址，例如 https://example.com/api.php/provide/vod/ 或 …/provide/vod/at/xml/
    var api: String
    var enabled = true
    var searchable = true
    var format: Format = .auto

    init(id: UUID = UUID(), name: String, api: String, enabled: Bool = true, searchable: Bool = true, format: Format = .auto) {
        self.id = id
        self.name = name
        self.api = api
        self.enabled = enabled
        self.searchable = searchable
        self.format = format
    }

    // 以后加字段时，旧数据缺字段也能读出来
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        api = (try? c.decode(String.self, forKey: .api)) ?? ""
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        searchable = (try? c.decode(Bool.self, forKey: .searchable)) ?? true
        format = (try? c.decode(Format.self, forKey: .format)) ?? .auto
    }
}

/// 解析接口（jx 前缀）：前缀 + 剧集网页地址，返回 {"url": "真实地址"}
struct VODParse: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String
    var enabled = true
}

struct VODCategory: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    /// 上级分类 id（"0" / "" = 顶级）
    var parent: String
}

struct VODEpisode: Codable, Hashable {
    var name: String
    var url: String
}

/// 一条播放线路（vod_play_from 里的一项）
struct VODLine: Codable, Hashable {
    var name: String
    var episodes: [VODEpisode]
    /// 这条线路的剧集地址大多是直接的媒体地址（m3u8 / mp4…），不用解析
    var direct: Bool { MediaURL.directRatio(episodes) >= 0.5 }
}

/// 一部影片。列表接口可能没有剧集（lines 为空），打开详情时再取
struct VODItem: Codable, Hashable, Identifiable {
    var sourceID: UUID
    var vodID: String
    var name: String
    var pic = ""
    var typeName = ""
    var year = ""
    var area = ""
    var lang = ""
    var remarks = ""
    var actor = ""
    var director = ""
    var content = ""
    var updated = ""
    var lines: [VODLine] = []

    var id: String { VODItem.key(sourceID, vodID) }
    static func key(_ s: UUID, _ v: String) -> String { s.uuidString + "|" + v }
    var hasDetail: Bool { !lines.isEmpty }
    /// 直接能播的线路排在前面（同类保持原顺序）
    var sortedLines: [VODLine] {
        let d = lines.filter { $0.direct }
        return d + lines.filter { !$0.direct }
    }
}

/// 一页结果
struct VODPage {
    var items: [VODItem] = []
    var page = 1
    var pageCount = 1
    var total = 0
    var categories: [VODCategory] = []
    var hasMore: Bool { page < pageCount }
}

/// 播放记录 / 收藏
struct VODRecord: Codable, Hashable, Identifiable {
    var sourceID: UUID
    var vodID: String
    var name: String
    var pic: String
    var remarks: String
    var sourceName: String
    var line = 0
    var lineName = ""
    var episode = 0
    var episodeName = ""
    var position: Double = 0
    var duration: Double = 0
    var updated = Date()
    var id: String { VODItem.key(sourceID, vodID) }
    var progress: Double { duration > 0 ? min(max(position / duration, 0), 1) : 0 }

    init(item: VODItem, sourceName: String) {
        sourceID = item.sourceID
        vodID = item.vodID
        name = item.name
        pic = item.pic
        remarks = item.remarks
        self.sourceName = sourceName
    }
}

enum VODError: Error, Equatable {
    case badURL
    case http(Int)
    case empty
    case unreadable
    case timeout
    case network(String)
}

// MARK: 工具

enum VODText {
    /// 任意 JSON 值转字符串（数字、字符串都可能出现）
    static func str(_ v: Any?) -> String {
        switch v {
        case let s as String: return s.trimmingCharacters(in: .whitespacesAndNewlines)
        case let n as NSNumber:
            // 整数不带小数点
            let d = n.doubleValue
            if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
            return n.stringValue
        case let i as Int: return String(i)
        case let d as Double: return String(d)
        default: return ""
        }
    }

    static func int(_ v: Any?, _ def: Int = 0) -> Int {
        switch v {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces)) ?? Int(Double(s) ?? Double(def))
        case let i as Int: return i
        default: return def
        }
    }

    private static let tagRE = try! NSRegularExpression(pattern: "<[^>]+>", options: [])
    private static let brRE = try! NSRegularExpression(pattern: "<\\s*(br|/p|/div|/li)\\s*/?>", options: [.caseInsensitive])
    private static let numRE = try! NSRegularExpression(pattern: "&#(x?[0-9a-fA-F]+);", options: [])

    /// 简介里的 HTML 去掉标签、解码实体、合并空白
    static func stripHTML(_ s: String) -> String {
        if s.isEmpty { return s }
        var t = s
        t = brRE.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "\n")
        t = tagRE.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        t = decodeEntities(t)
        let lines = t.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var t = s
        let named = ["&nbsp;": " ", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'",
                     "&ldquo;": "“", "&rdquo;": "”", "&lsquo;": "‘", "&rsquo;": "’", "&hellip;": "…", "&mdash;": "—",
                     "&middot;": "·", "&amp;": "&"]
        for (k, v) in named { t = t.replacingOccurrences(of: k, with: v) }
        let ns = t as NSString
        var out = ""
        var last = 0
        for m in numRE.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let code = ns.substring(with: m.range(at: 1))
            let v = code.hasPrefix("x") || code.hasPrefix("X") ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)
            if let v = v, let u = Unicode.Scalar(v) { out.unicodeScalars.append(u) } else { out += ns.substring(with: m.range) }
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// 接口返回的文字：UTF-8 优先，不行再试 GB18030（老资源站），去掉 BOM
    static func decode(_ d: Data) -> String? {
        var data = d
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
        if let s = String(data: data, encoding: .utf8) { return s }
        #if canImport(Darwin)
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        #endif
        return String(decoding: data, as: UTF8.self)
    }
}

/// 媒体地址判断
enum MediaURL {
    static let exts = ["m3u8", "mp4", "flv", "mkv", "ts", "mov", "m4v", "avi", "webm", "mpd", "f4v", "wmv", "rmvb", "mp3", "m4a", "aac"]

    /// 看地址像不像能直接播放的媒体文件
    static func looksLikeMedia(_ s: String) -> Bool {
        let l = s.lowercased().trimmingCharacters(in: .whitespaces)
        for p in ["rtmp://", "rtmps://", "rtsp://", "rtp://", "udp://", "mms://", "srt://"] where l.hasPrefix(p) { return true }
        guard l.hasPrefix("http://") || l.hasPrefix("https://") else { return false }
        let path: String
        if let u = URL(string: s) { path = u.path.lowercased() } else { path = l.components(separatedBy: "?").first ?? l }
        if let ext = path.split(separator: ".").last, exts.contains(String(ext)), path.contains(".") { return true }
        // 地址参数里带 .m3u8 / .mp4（转发、鉴权链接）
        return l.contains(".m3u8") || l.contains(".mp4?") || l.contains("type=m3u8") || l.contains("/m3u8/") || l.hasSuffix("/m3u8")
    }

    static func directRatio(_ eps: [VODEpisode]) -> Double {
        guard !eps.isEmpty else { return 0 }
        let sample = eps.prefix(20)
        return Double(sample.filter { looksLikeMedia($0.url) }.count) / Double(sample.count)
    }

    /// 内容是不是媒体（m3u8 文本、视频类型）
    static func isMediaResponse(contentType: String, head: Data) -> Bool {
        let ct = contentType.lowercased()
        if ct.contains("mpegurl") || ct.hasPrefix("video/") || ct.hasPrefix("audio/") || ct.contains("dash+xml") { return true }
        if let s = String(data: head.prefix(64), encoding: .utf8), s.hasPrefix("#EXTM3U") { return true }
        if ct.contains("octet-stream") || ct.contains("mp2t") {
            // 二进制：TS 同步字节 0x47 / MP4 的 ftyp / FLV
            if head.first == 0x47 { return true }
            if head.count > 8, String(data: head[4..<8], encoding: .ascii) == "ftyp" { return true }
            if head.starts(with: [0x46, 0x4C, 0x56]) { return true }
        }
        return false
    }

    private static let absRE = try! NSRegularExpression(
        pattern: "(https?:)?(\\\\?/\\\\?/)[^\"'\\s<>()]+?\\.(m3u8|mp4|flv)([^\"'\\s<>()]*)?", options: [.caseInsensitive])
    private static let varRE = try! NSRegularExpression(
        pattern: "(?:\"url\"|'url'|\\burl|\\bmain|\\bvideoUrl|\\bvideo_url|\\bsrc|\\bplayUrl)\\s*[:=]\\s*[\"']([^\"']+\\.(?:m3u8|mp4|flv)[^\"']*)[\"']",
        options: [.caseInsensitive])

    /// 从网页 / 播放页里找出媒体地址（常见的 var main = "/xxx/index.m3u8"、"url":"…m3u8"、直接写在页面里的地址）
    static func sniff(html: String, base: URL?) -> String? {
        let ns = html as NSString
        let all = NSRange(location: 0, length: ns.length)
        if let m = varRE.firstMatch(in: html, range: all) {
            let raw = ns.substring(with: m.range(at: 1))
            if let u = absolute(raw, base: base) { return u }
        }
        if let m = absRE.firstMatch(in: html, range: all) {
            let raw = ns.substring(with: m.range)
            if let u = absolute(raw, base: base) { return u }
        }
        return nil
    }

    static func absolute(_ raw: String, base: URL?) -> String? {
        var s = raw.replacingOccurrences(of: "\\/", with: "/").trimmingCharacters(in: .whitespaces)
        s = VODText.decodeEntities(s)
        if s.hasPrefix("//") { return "https:" + s }
        if s.lowercased().hasPrefix("http") { return s }
        guard let b = base, let u = URL(string: s, relativeTo: b) else { return nil }
        return u.absoluteString
    }
}

// MARK: 苹果CMS v10 接口

enum CMSAPI {
    /// 在接口地址上加参数（去掉地址里原有的同名参数）
    static func url(_ base: String, _ params: [(String, String)]) -> URL? {
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: b) ?? URLComponents(string: b.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? b) else { return nil }
        let names = Set(params.map { $0.0 })
        var q = (c.queryItems ?? []).filter { !names.contains($0.name) }
        for (k, v) in params where !v.isEmpty { q.append(URLQueryItem(name: k, value: v)) }
        c.queryItems = q.isEmpty ? nil : q
        // 搜索词里的 + 号要编码，否则服务器当成空格
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url
    }

    static func isXML(_ s: VODSource) -> Bool {
        switch s.format {
        case .xml: return true
        case .json: return false
        case .auto: return s.api.lowercased().contains("/at/xml") || s.api.lowercased().hasSuffix(".xml")
        }
    }

    /// 分类列表
    static func classURL(_ s: VODSource) -> URL? { url(s.api, [("ac", "list")]) }

    /// 带海报和剧集的列表（JSON 用 ac=detail，XML 用 ac=videolist）
    static func listURL(_ s: VODSource, type: String?, page: Int) -> URL? {
        url(s.api, [("ac", isXML(s) ? "videolist" : "detail"), ("t", type ?? ""), ("pg", page > 1 ? String(page) : "")])
    }

    static func searchURL(_ s: VODSource, keyword: String, page: Int) -> URL? {
        url(s.api, [("ac", isXML(s) ? "videolist" : "detail"), ("wd", keyword), ("pg", page > 1 ? String(page) : "")])
    }

    static func detailURL(_ s: VODSource, ids: [String]) -> URL? {
        url(s.api, [("ac", isXML(s) ? "videolist" : "detail"), ("ids", ids.joined(separator: ","))])
    }
}

/// 苹果CMS 接口返回内容解析：自动识别 JSON / XML
enum CMSParser {
    static func parse(_ data: Data, sourceID: UUID) throws -> VODPage {
        guard let text = VODText.decode(data) else { throw VODError.unreadable }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { throw VODError.empty }
        if t.hasPrefix("<") {
            // 有的接口出错时返回 HTML 页面
            if t.range(of: "<rss", options: .caseInsensitive) != nil || t.range(of: "<list", options: .caseInsensitive) != nil
                || t.hasPrefix("<?xml") {
                return try parseXML(Data(t.utf8), sourceID: sourceID)
            }
            throw VODError.unreadable
        }
        // JSONP / 前面有杂字符：从第一个 { 开始
        var body = t
        if !body.hasPrefix("{"), let i = body.firstIndex(of: "{") { body = String(body[i...]) }
        if body.hasSuffix(");"), let j = body.lastIndex(of: "}") { body = String(body[...j]) }
        return try parseJSON(Data(body.utf8), sourceID: sourceID)
    }

    // MARK: JSON

    static func parseJSON(_ data: Data, sourceID: UUID) throws -> VODPage {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let root = obj as? [String: Any] else { throw VODError.unreadable }
        var p = VODPage()
        p.page = max(VODText.int(root["page"], 1), 1)
        p.pageCount = max(VODText.int(root["pagecount"], 1), 0)
        p.total = VODText.int(root["total"], 0)
        if let cls = root["class"] as? [[String: Any]] {
            p.categories = cls.compactMap { c in
                let id = VODText.str(c["type_id"])
                let name = VODText.str(c["type_name"])
                guard !id.isEmpty, !name.isEmpty else { return nil }
                return VODCategory(id: id, name: name, parent: VODText.str(c["type_pid"]))
            }
        }
        let list = (root["list"] as? [[String: Any]]) ?? (root["data"] as? [[String: Any]]) ?? []
        p.items = list.compactMap { item(json: $0, sourceID: sourceID) }
        return p
    }

    static func item(json v: [String: Any], sourceID: UUID) -> VODItem? {
        let id = VODText.str(v["vod_id"])
        let name = VODText.str(v["vod_name"])
        guard !id.isEmpty, !name.isEmpty else { return nil }
        var it = VODItem(sourceID: sourceID, vodID: id, name: VODText.decodeEntities(name))
        it.pic = fixPic(VODText.str(v["vod_pic"]))
        it.typeName = VODText.str(v["type_name"])
        it.year = cleanYear(VODText.str(v["vod_year"]))
        it.area = VODText.str(v["vod_area"])
        it.lang = VODText.str(v["vod_lang"])
        it.remarks = VODText.str(v["vod_remarks"])
        it.actor = VODText.stripHTML(VODText.str(v["vod_actor"]))
        it.director = VODText.stripHTML(VODText.str(v["vod_director"]))
        let content = VODText.str(v["vod_content"])
        it.content = VODText.stripHTML(content.isEmpty ? VODText.str(v["vod_blurb"]) : content)
        it.updated = VODText.str(v["vod_time"])
        let urls = VODText.str(v["vod_play_url"])
        if !urls.isEmpty {
            it.lines = lines(from: VODText.str(v["vod_play_from"]), urls: urls)
        }
        return it
    }

    /// vod_play_from = "线路A$$$线路B"；vod_play_url = "第1集$地址#第2集$地址$$$…"（也可能只有地址）
    static func lines(from: String, urls: String) -> [VODLine] {
        let froms = from.components(separatedBy: "$$$")
        let groups = urls.components(separatedBy: "$$$")
        var out: [VODLine] = []
        for (i, g) in groups.enumerated() {
            let eps = episodes(g)
            guard !eps.isEmpty else { continue }
            var name = i < froms.count ? froms[i].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            if name.isEmpty { name = "线路\(i + 1)" }
            out.append(VODLine(name: name, episodes: eps))
        }
        return out
    }

    static func episodes(_ group: String) -> [VODEpisode] {
        var eps: [VODEpisode] = []
        // 有的接口用换行代替 #
        let parts = group.replacingOccurrences(of: "\r\n", with: "#").replacingOccurrences(of: "\n", with: "#").components(separatedBy: "#")
        for raw in parts {
            let e = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if e.isEmpty { continue }
            let segs = e.components(separatedBy: "$").map { $0.trimmingCharacters(in: .whitespaces) }
            var url = ""
            var name = ""
            if segs.count == 1 {
                url = segs[0]
            } else {
                // 地址是带 :// 的那一段；名字是第一段
                if let u = segs.first(where: { $0.contains("://") }) { url = u } else { url = segs[1] }
                name = segs[0] == url ? "" : segs[0]
            }
            if url.isEmpty { continue }
            if url.hasPrefix("//") { url = "https:" + url }
            if name.isEmpty { name = "第\(eps.count + 1)集" }
            eps.append(VODEpisode(name: VODText.decodeEntities(name), url: url))
        }
        return eps
    }

    static func fixPic(_ s: String) -> String {
        var p = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("//") { p = "https:" + p }
        // mac://xxx 这类苹果CMS 内部协议的图片地址不能用
        if !p.lowercased().hasPrefix("http") { return "" }
        return p
    }

    static func cleanYear(_ s: String) -> String { s == "0" ? "" : s }

    // MARK: XML

    static func parseXML(_ data: Data, sourceID: UUID) throws -> VODPage {
        let d = CMSXMLDelegate(sourceID: sourceID)
        let parser = XMLParser(data: data)
        parser.delegate = d
        let ok = parser.parse()
        if !ok && d.page.items.isEmpty && d.page.categories.isEmpty { throw VODError.unreadable }
        return d.page
    }
}

/// 苹果CMS XML：<rss><list page pagecount recordcount><video>…<dl><dd flag="">ep$url#…</dd></dl></video></list><class><ty id="1">电影</ty></class></rss>
final class CMSXMLDelegate: NSObject, XMLParserDelegate {
    let sourceID: UUID
    var page = VODPage()
    private var text = ""
    private var video: [String: String]?
    private var ddFlag = ""
    private var dds: [(String, String)] = []
    private var tyID = ""
    private var tyPID = ""

    init(sourceID: UUID) { self.sourceID = sourceID }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        text = ""
        switch name.lowercased() {
        case "list":
            page.page = max(Int(a["page"] ?? "") ?? 1, 1)
            page.pageCount = Int(a["pagecount"] ?? "") ?? 1
            page.total = Int(a["recordcount"] ?? "") ?? 0
        case "video":
            video = [:]
            dds = []
        case "dd":
            ddFlag = a["flag"] ?? ""
        case "ty":
            tyID = a["id"] ?? ""
            tyPID = a["pid"] ?? "0"
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(data: CDATABlock, encoding: .utf8) ?? ""
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let n = name.lowercased()
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { text = "" }
        switch n {
        case "video":
            if let v = video { finishVideo(v) }
            video = nil
        case "dd":
            dds.append((ddFlag, t))
        case "ty":
            if !tyID.isEmpty, !t.isEmpty { page.categories.append(VODCategory(id: tyID, name: t, parent: tyPID)) }
        case "dl", "list", "rss", "class":
            break
        default:
            if video != nil { video?[n] = t }
        }
    }

    private func finishVideo(_ v: [String: String]) {
        let id = v["id"] ?? ""
        let name = v["name"] ?? ""
        guard !id.isEmpty, !name.isEmpty else { return }
        var it = VODItem(sourceID: sourceID, vodID: id, name: VODText.decodeEntities(name))
        it.pic = CMSParser.fixPic(v["pic"] ?? "")
        it.typeName = v["type"] ?? ""
        it.year = CMSParser.cleanYear(v["year"] ?? "")
        it.area = v["area"] ?? ""
        it.lang = v["lang"] ?? ""
        it.remarks = v["note"] ?? ""
        it.actor = VODText.stripHTML(v["actor"] ?? "")
        it.director = VODText.stripHTML(v["director"] ?? "")
        it.content = VODText.stripHTML(v["des"] ?? "")
        it.updated = v["last"] ?? ""
        var lines: [VODLine] = []
        for (i, (flag, body)) in dds.enumerated() {
            let eps = CMSParser.episodes(body)
            if eps.isEmpty { continue }
            lines.append(VODLine(name: flag.isEmpty ? "线路\(i + 1)" : flag, episodes: eps))
        }
        it.lines = lines
        page.items.append(it)
    }
}

// MARK: TVBox 配置导入

/// 从 TVBox 配置里能用的部分：type 0（XML）/ type 1（JSON）苹果CMS 站点、JSON 解析接口、直播源
struct TVBoxImport {
    struct Live: Hashable { var name: String; var url: String }
    struct Repo: Hashable { var name: String; var url: String }
    var sources: [VODSource] = []
    var parses: [VODParse] = []
    var lives: [Live] = []
    /// 多仓配置（urls / storeHouse）：需要再选一个仓库
    var repos: [Repo] = []
    /// 跳过的安卓插件站点（type 3 jar/js 爬虫、type 4 远程爬虫）
    var skippedSites = 0
    var skippedParses = 0
    var isRepoList: Bool { !repos.isEmpty && sources.isEmpty }
}

enum TVBoxConfig {
    enum Failure: Error { case notConfig }

    /// 把下载到的数据还原成 JSON 文本：纯 JSON、带注释 JSON、base64、图片里藏数据（"**" 后面是 base64 / 图片后面接文字）
    static func decodeText(_ data: Data) -> String? {
        var d = data
        if d.starts(with: [0xEF, 0xBB, 0xBF]) { d = d.dropFirst(3) }
        let isJPEG = d.starts(with: [0xFF, 0xD8])
        let isPNG = d.starts(with: [0x89, 0x50, 0x4E, 0x47])
        // 1. "**" 标记：后面是 base64
        if let r = lastRange(of: Data("**".utf8), in: d) {
            let tail = d[r.upperBound...]
            if let s = String(data: tail, encoding: .utf8), let dec = base64Text(s), looksJSON(dec) { return dec }
        }
        // 2. 图片后面直接接 JSON 文本
        if isJPEG || isPNG {
            var start: Data.Index?
            if isPNG, let r = lastRange(of: Data("IEND".utf8), in: d) { start = min(r.upperBound + 4, d.endIndex) }
            if isJPEG, let r = lastRange(of: Data([0xFF, 0xD9]), in: d) { start = r.upperBound }
            if let s = start {
                let tail = d[s...]
                if let t = String(data: tail, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    if looksJSON(t) { return t }
                    if let dec = base64Text(t), looksJSON(dec) { return dec }
                }
            }
            // 图片里任意位置的第一个 {（容错）
            if let i = d.firstIndex(of: UInt8(ascii: "{")), let t = String(data: d[i...], encoding: .utf8) { return t }
            return nil
        }
        guard let text = VODText.decode(d) else { return nil }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if looksJSON(t) { return t }
        if let dec = base64Text(t), looksJSON(dec) { return dec }
        // 前面有说明文字
        if let i = t.firstIndex(of: "{") { return String(t[i...]) }
        return nil
    }

    private static func looksJSON(_ s: String) -> Bool {
        // 开头可能是 // 注释
        let t = stripComments(String(s.prefix(4096))).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }

    private static func base64Text(_ s: String) -> String? {
        var b = s.components(separatedBy: .whitespacesAndNewlines).joined()
        b = b.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let d = Data(base64Encoded: b), let t = String(data: d, encoding: .utf8) else { return nil }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lastRange(of needle: Data, in hay: Data) -> Range<Data.Index>? {
        hay.range(of: needle, options: .backwards)
    }

    /// 去掉 // 和 /* */ 注释、行尾 #注释不处理；字符串里的 // （网址）保留；顺便去掉 } ] 前多余的逗号
    static func stripComments(_ s: String) -> String {
        var out = [Character]()
        out.reserveCapacity(s.count)
        let c = Array(s)
        var i = 0
        var inStr = false
        var quote: Character = "\""
        while i < c.count {
            let ch = c[i]
            if inStr {
                out.append(ch)
                if ch == "\\", i + 1 < c.count { out.append(c[i + 1]); i += 2; continue }
                if ch == quote { inStr = false }
                i += 1
                continue
            }
            if ch == "\"" || ch == "'" {
                inStr = true; quote = ch
                out.append(ch); i += 1; continue
            }
            if ch == "/", i + 1 < c.count, c[i + 1] == "/" {
                while i < c.count, c[i] != "\n" { i += 1 }
                continue
            }
            if ch == "/", i + 1 < c.count, c[i + 1] == "*" {
                i += 2
                while i + 1 < c.count, !(c[i] == "*" && c[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            if ch == "}" || ch == "]" {
                // 回退掉前面的空白和多余逗号
                var j = out.count - 1
                while j >= 0, out[j].isWhitespace { j -= 1 }
                if j >= 0, out[j] == "," { out.remove(at: j) }
            }
            out.append(ch)
            i += 1
        }
        return String(out)
    }

    /// 解析配置。base：配置文件自己的地址（站点里的相对地址按它补全）
    static func parse(_ data: Data, base: URL?) throws -> TVBoxImport {
        guard let text = decodeText(data) else { throw Failure.notConfig }
        let clean = stripComments(text)
        guard let obj = try? JSONSerialization.jsonObject(with: Data(clean.utf8), options: [.fragmentsAllowed]) else { throw Failure.notConfig }
        var r = TVBoxImport()
        // 多仓：[{name,url}] / {"urls":[…]} / {"storeHouse":[{sourceName,sourceUrl}]}
        if let arr = obj as? [[String: Any]] {
            r.repos = repos(arr, base: base)
            if r.repos.isEmpty { throw Failure.notConfig }
            return r
        }
        guard let root = obj as? [String: Any] else { throw Failure.notConfig }
        if let urls = root["urls"] as? [[String: Any]] { r.repos += repos(urls, base: base) }
        if let sh = root["storeHouse"] as? [[String: Any]] { r.repos += repos(sh, base: base) }
        for s in (root["sites"] as? [[String: Any]]) ?? [] {
            let type = VODText.int(s["type"], -1)
            let api = VODText.str(s["api"])
            let name = VODText.stripHTML(VODText.str(s["name"]))
            guard type == 0 || type == 1, let full = resolve(api, base: base), full.lowercased().hasPrefix("http") else {
                r.skippedSites += 1
                continue
            }
            let searchable = VODText.int(s["searchable"], 1) != 0
            let src = VODSource(name: name.isEmpty ? (URL(string: full)?.host ?? full) : name, api: full,
                                enabled: true, searchable: searchable, format: type == 0 ? .xml : .json)
            if !r.sources.contains(where: { $0.api == src.api }) { r.sources.append(src) }
        }
        for p in (root["parses"] as? [[String: Any]]) ?? [] {
            let type = VODText.int(p["type"], -1)
            let url = VODText.str(p["url"])
            // type 1 = 返回 JSON 的解析接口；type 0 网页嗅探 / type 2、3 聚合需要安卓端，跳过
            guard type == 1, let full = resolve(url, base: base), full.lowercased().hasPrefix("http") else {
                r.skippedParses += 1
                continue
            }
            let name = VODText.str(p["name"])
            r.parses.append(VODParse(name: name.isEmpty ? (URL(string: full)?.host ?? full) : name, url: full))
        }
        for l in (root["lives"] as? [[String: Any]]) ?? [] {
            let url = VODText.str(l["url"])
            guard let full = resolve(url, base: base), full.lowercased().hasPrefix("http") else { continue }
            let name = VODText.str(l["name"])
            r.lives.append(TVBoxImport.Live(name: name.isEmpty ? (URL(string: full)?.host ?? "Live") : name, url: full))
        }
        if r.sources.isEmpty && r.repos.isEmpty && r.skippedSites == 0 && r.parses.isEmpty && r.lives.isEmpty && root["sites"] == nil {
            throw Failure.notConfig
        }
        return r
    }

    private static func repos(_ arr: [[String: Any]], base: URL?) -> [TVBoxImport.Repo] {
        arr.compactMap { d in
            let u = VODText.str(d["url"] ?? d["sourceUrl"])
            guard let full = resolve(u, base: base) else { return nil }
            let n = VODText.str(d["name"] ?? d["sourceName"])
            return TVBoxImport.Repo(name: n.isEmpty ? (URL(string: full)?.host ?? full) : n, url: full)
        }
    }

    /// 相对地址（./xxx、/xxx）按配置地址补全；clan:// 等安卓专用协议不要
    static func resolve(_ s: String, base: URL?) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        let l = t.lowercased()
        if l.hasPrefix("http://") || l.hasPrefix("https://") { return t }
        if l.hasPrefix("//") { return "https:" + t }
        if l.contains("://") { return nil }
        guard let b = base, t.hasPrefix("./") || t.hasPrefix("/") || t.hasPrefix("../") else { return nil }
        return URL(string: t, relativeTo: b)?.absoluteURL.absoluteString
    }
}
