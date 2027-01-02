import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// 影视源（点播）：数据模型 + 苹果CMS v10 接口解析 + TVBox 配置解析。
// 这个文件只用 Foundation（不依赖 UIKit / SwiftUI），可以单独在 Linux 上用 swiftc 编译测试。

// MARK: 模型

/// 用户添加的影视源（苹果CMS v10 采集接口，JSON 或 XML；或 TVBox type 4 远程爬虫接口）
struct VODSource: Codable, Identifiable, Hashable {
    enum Format: String, Codable, CaseIterable { case auto, json, xml }
    /// cms = 苹果CMS v10；t4 = TVBox type 4 远程爬虫（HTTP 接口，返回和苹果CMS 一样的 JSON 字段）
    enum Kind: String, Codable { case cms, t4 }
    var id = UUID()
    var name: String
    /// 接口地址，例如 https://example.com/api.php/provide/vod/ 或 …/provide/vod/at/xml/
    var api: String
    var enabled = true
    var searchable = true
    var format: Format = .auto
    var kind: Kind = .cms
    /// type 4 站点配置里的 ext（请求时作为 extend 参数带上）
    var ext = ""
    /// 接口回复“暂不支持搜索”：自动不参与全局搜索
    var searchUnsupported = false
    /// 2.5.0（TVBox 站点 header）：这个源的所有请求（分类 / 列表 / 搜索 / 详情 / 播放）都带上，起播时也作为播放请求头
    var headers: [String: String] = [:]
    /// 2.5.0（TVBox 站点 playUrl）：剧集地址前缀。非空且剧集不是直链时，最终地址 = playUrl + 剧集地址；
    /// "json:前缀" = JSON 解析接口（返回 {url}）；"parse:名称" = 用这个名字的解析接口
    var playUrl = ""
    /// 2.5.0：来自哪个配置订阅（VODConfigSubscription.id），"" = 手动添加。同步时只增删改同一订阅的源
    var configID = ""
    /// 2.5.0（TVBox 站点 categories）：只显示这些分类，按这个顺序；空 = 全部
    var categories: [String] = []
    /// 2.5.0（TVBox changeable）：false = 不参与「换源搜索同名」
    var changeable = true
    /// 2.5.0（TVBox quickSearch）：false = 不参与快速搜索（首页热门点进去的同名搜索）
    var quickSearch = true
    /// 2.5.0（TVBox timeout，秒）：这个源每次请求的超时；0 = 默认
    var timeout: Double = 0
    /// 2.6.12（A5，TVBox 站点 filterable）：false = 不显示筛选行（只影响界面显示）
    var filterable = true
    /// 2.6.12（A5，TVBox 站点 playerType）：1=IJK、2=EXO，配置作者的内核提示；
    /// NPTV 的内核是用户全局选的，这里只记录，不改变播放内核
    var playerType = 0

    init(id: UUID = UUID(), name: String, api: String, enabled: Bool = true, searchable: Bool = true, format: Format = .auto,
         kind: Kind = .cms, ext: String = "", headers: [String: String] = [:], playUrl: String = "", configID: String = "",
         categories: [String] = [], changeable: Bool = true, quickSearch: Bool = true, timeout: Double = 0,
         filterable: Bool = true, playerType: Int = 0) {
        self.id = id
        self.name = name
        self.api = api
        self.enabled = enabled
        self.searchable = searchable
        self.format = format
        self.kind = kind
        self.ext = ext
        self.headers = headers
        self.playUrl = playUrl
        self.configID = configID
        self.categories = categories
        self.changeable = changeable
        self.quickSearch = quickSearch
        self.timeout = timeout
        self.filterable = filterable
        self.playerType = playerType
    }

    /// 请求超时：站点 timeout（秒）优先，否则用调用方给的默认值
    func requestTimeout(_ def: TimeInterval) -> TimeInterval { timeout > 0 ? min(max(timeout, 3), 60) : def }

    var isT4: Bool { kind == .t4 }

    // 以后加字段时，旧数据缺字段也能读出来
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        api = (try? c.decode(String.self, forKey: .api)) ?? ""
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        searchable = (try? c.decode(Bool.self, forKey: .searchable)) ?? true
        format = (try? c.decode(Format.self, forKey: .format)) ?? .auto
        kind = (try? c.decode(Kind.self, forKey: .kind)) ?? .cms
        ext = (try? c.decode(String.self, forKey: .ext)) ?? ""
        searchUnsupported = (try? c.decode(Bool.self, forKey: .searchUnsupported)) ?? false
        headers = (try? c.decode([String: String].self, forKey: .headers)) ?? [:]
        playUrl = (try? c.decode(String.self, forKey: .playUrl)) ?? ""
        configID = (try? c.decode(String.self, forKey: .configID)) ?? ""
        categories = (try? c.decode([String].self, forKey: .categories)) ?? []
        changeable = (try? c.decode(Bool.self, forKey: .changeable)) ?? true
        quickSearch = (try? c.decode(Bool.self, forKey: .quickSearch)) ?? true
        timeout = (try? c.decode(Double.self, forKey: .timeout)) ?? 0
        filterable = (try? c.decode(Bool.self, forKey: .filterable)) ?? true
        playerType = (try? c.decode(Int.self, forKey: .playerType)) ?? 0
    }
}

/// 解析接口：前缀 + 剧集网页地址。type 0 网页嗅探 / 1 JSON；2·3·4 是聚合/插件类型，NPTV 不用
struct VODParse: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String
    var enabled = true
    var type = 1
    var headers: [String: String] = [:]
    /// ext.flag：适用的线路名，空 = 全部线路
    var flags: [String] = []
    var click = ""
    init(id: UUID = UUID(), name: String, url: String, enabled: Bool = true, type: Int = 1,
         headers: [String: String] = [:], flags: [String] = [], click: String = "") {
        self.id = id; self.name = name; self.url = url; self.enabled = enabled
        self.type = type; self.headers = headers; self.flags = flags; self.click = click
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        type = (try? c.decode(Int.self, forKey: .type)) ?? 1
        headers = (try? c.decode([String: String].self, forKey: .headers)) ?? [:]
        flags = (try? c.decode([String].self, forKey: .flags)) ?? []
        click = (try? c.decode(String.self, forKey: .click)) ?? ""
    }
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
    /// 2.6.12（A7）：剧集地址 `|User-Agent=…` 后缀拆出的请求头，播放时带上
    var headers: [String: String] = [:]
    init(name: String, url: String, headers: [String: String] = [:]) {
        self.name = name; self.url = url; self.headers = headers
    }
    /// 旧数据没有 headers 字段也能读出来
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        headers = (try? c.decode([String: String].self, forKey: .headers)) ?? [:]
    }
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
    /// 2.5.0：type 4 首页的筛选条件（分类 id → 筛选项）
    var filters: [String: [VODFilter]] = [:]
    var hasMore: Bool { page < pageCount }
}

/// 2.5.0：TVBox 筛选（首页 filters：{"分类id":[{"key":"year","name":"年份","value":[{"n":"全部","v":""},…]}]}）
struct VODFilter: Codable, Hashable {
    struct Option: Codable, Hashable { var n: String; var v: String }
    var key: String
    var name: String
    var values: [Option]
    /// 默认值（init 字段；没有就用第一项）
    var initial: String = ""

    var defaultValue: String { initial.isEmpty ? (values.first?.v ?? "") : initial }

    /// 解析首页 JSON 里的 filters 对象
    static func parse(_ v: Any?) -> [String: [VODFilter]] {
        guard let d = v as? [String: Any] else { return [:] }
        var out: [String: [VODFilter]] = [:]
        for (tid, arr) in d {
            guard let list = arr as? [[String: Any]] else { continue }
            let fs: [VODFilter] = list.compactMap { f in
                let key = VODText.str(f["key"])
                guard !key.isEmpty else { return nil }
                var opts: [Option] = ((f["value"] as? [[String: Any]]) ?? []).compactMap { o in
                    let n = VODText.str(o["n"])
                    return n.isEmpty ? nil : Option(n: n, v: VODText.str(o["v"]))
                }
                // 2.6.12（B1）：value 也可能是字符串数组 ["2024","2023"]，n=v=该字符串
                if opts.isEmpty, let arr = f["value"] as? [Any] {
                    opts = arr.map { VODText.str($0) }.filter { !$0.isEmpty }.map { Option(n: $0, v: $0) }
                }
                guard !opts.isEmpty else { return nil }
                let name = VODText.str(f["name"])
                return VODFilter(key: key, name: name.isEmpty ? key : name, values: opts, initial: VODText.str(f["init"]))
            }
            if !fs.isEmpty { out[tid] = fs }
        }
        return out
    }

    /// 已选筛选 → 请求参数 JSON（键排序，值为空的不带）
    static func json(_ sel: [String: String]) -> String {
        let clean = sel.filter { !$0.value.isEmpty }
        guard !clean.isEmpty, let d = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "" }
        return s
    }
}

enum VODCategoryFilter {
    /// TVBox 站点 categories：只保留列出的分类，按列出的顺序；列表为空或一个都对不上时原样返回
    static func apply(_ cats: [VODCategory], names: [String]) -> [VODCategory] {
        let want = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !want.isEmpty else { return cats }
        var out: [VODCategory] = []
        for n in want {
            for c in cats where c.name == n && !out.contains(where: { $0.id == c.id }) { out.append(c) }
        }
        // 子分类（parent 是保留下来的顶级分类）跟着保留
        let kept = Set(out.map { $0.id })
        for c in cats where !kept.contains(c.id) && kept.contains(c.parent) { out.append(c) }
        return out.isEmpty ? cats : out
    }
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
    /// 接口返回的是网页（采集地址多半已失效 / 跳转到了官网）
    case html
    /// 接口回复“暂不支持搜索”
    case noSearch
    /// TLS / 证书错误（http 也连不上）
    case tls
}

/// 解析好的可播放地址：地址 + 播放时要带的请求头（Referer / User-Agent），以及是否已经预检通过
struct VODPlayable: Equatable {
    var url: String
    var headers: [String: String] = [:]
    var verified = false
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

    // MARK: 2.5.0 嗅探过滤（Bug 14）：只认 URL path 后缀；播放页地址里 ?url= 内嵌的地址取出来；去广告

    /// 能单独播放的流 / 文件（.ts / .m4s 是分片，单独拿到不算）
    static let streamExts: Set<String> = ["m3u8", "mp4", "flv", "mkv", "mpd", "m4v", "mov", "webm", "f4v"]
    /// 内嵌地址常用的参数名
    private static let innerKeys = ["url", "u", "v", "src", "play", "playurl", "video", "vurl", "link", "m3u8", "file"]
    /// 常见广告 / 统计主机（配置里的 ads 主机另外合并）
    static let builtinAdHosts = ["doubleclick.net", "googlesyndication.com", "googleadservices.com", "adservice.google.com",
                                 "pos.baidu.com", "cpro.baidu.com", "hm.baidu.com", "cnzz.com", "51.la", "umeng.com",
                                 "mmstat.com", "admaster.com.cn", "miaozhen.com"]

    private static func pathExt(_ u: URL) -> String {
        let last = u.path.split(separator: "/").last.map(String.init) ?? ""
        guard let dot = last.lastIndex(of: ".") else { return "" }
        return String(last[last.index(after: dot)...]).lowercased()
    }

    private static func isAd(_ u: URL, adHosts: [String]) -> Bool {
        guard let h = u.host?.lowercased() else { return false }
        for a in builtinAdHosts + adHosts where !a.isEmpty {
            let x = a.lowercased()
            if h == x || h.hasSuffix("." + x) { return true }
        }
        return false
    }

    /// 嗅探到的资源地址 → 真正的媒体地址；不是媒体（网页 / 脚本 / 分片 / 广告）返回 nil。
    /// player.html?url=https://…/index.m3u8 这种播放页地址：取出内嵌的 url
    static func sniffMedia(_ raw: String, adHosts: [String] = [], depth: Int = 0) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = t.lowercased()
        guard low.hasPrefix("http://") || low.hasPrefix("https://"), depth < 3 else { return nil }
        guard let u = URL(string: t) ?? URL(string: t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t) else { return nil }
        if isAd(u, adHosts: adHosts) { return nil }
        let ext = pathExt(u)
        if streamExts.contains(ext) { return t }
        // 内嵌地址
        if let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems {
            for k in innerKeys {
                for q in items where q.name.lowercased() == k {
                    guard var v = q.value, !v.isEmpty else { continue }
                    if v.hasPrefix("//") { v = "https:" + v }
                    if let inner = sniffMedia(v, adHosts: adHosts, depth: depth + 1) { return inner }
                }
            }
        }
        return nil
    }

    /// 挑最好的一个：m3u8 > mpd > flv > mp4/其他；路径像广告（/ad/、guanggao、preroll…）的大幅降权；
    /// 同类型取地址更长的（多为带鉴权参数的正片地址）
    static func pickSniffed(_ cands: [String], adHosts: [String] = []) -> String? {
        var best: (score: Double, url: String)?
        var seen = Set<String>()
        for c in cands {
            guard let m = sniffMedia(c, adHosts: adHosts), seen.insert(m).inserted, let u = URL(string: m) else { continue }
            let ext = pathExt(u)
            var score: Double
            switch ext {
            case "m3u8": score = 10
            case "mpd": score = 8
            case "flv": score = 6
            default: score = 4
            }
            let p = u.path.lowercased()
            let adWords = ["/ad/", "/ads/", "/adv/", "guanggao", "preroll", "pre-roll", "/gg/", "advert", "_ad.", "-ad."]
            if adWords.contains(where: { p.contains($0) }) { score -= 20 }
            if ["1080", "2000k", "hd", "master"].contains(where: { p.contains($0) }) { score += 0.5 }
            score += min(Double(m.count), 400) / 1000
            if best == nil || score > best!.score { best = (score, m) }
        }
        return best?.url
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

    /// 从网页 / 播放页里找出所有媒体地址（按在页面里出现的顺序，去重）。
    /// 有的播放页同时列出“智能线路 + 线路1…4”，第一个不一定能播，所以要全部拿出来逐个预检。
    static func sniffAll(html: String, base: URL?, limit: Int = 12) -> [String] {
        let ns = html as NSString
        let all = NSRange(location: 0, length: ns.length)
        var found: [(Int, String)] = []
        for m in varRE.matches(in: html, range: all) {
            if let u = absolute(ns.substring(with: m.range(at: 1)), base: base) { found.append((m.range.location, u)) }
        }
        for m in absRE.matches(in: html, range: all) {
            if let u = absolute(ns.substring(with: m.range), base: base) { found.append((m.range.location, u)) }
        }
        found.sort { $0.0 < $1.0 }
        var seen = Set<String>()
        var raw: [String] = []
        for (_, u) in found {
            let t = u.trimmingCharacters(in: CharacterSet(charactersIn: "\\,;"))
            guard t.lowercased().hasPrefix("http"), seen.insert(t).inserted else { continue }
            raw.append(t)
        }
        // 2.5.0：只留真正的媒体地址（内嵌 ?url= 取出来，广告主机去掉），m3u8 排前面；一个都没有时保持原结果
        var media: [String] = []
        var mseen = Set<String>()
        for t in raw {
            if let m = sniffMedia(t), mseen.insert(m).inserted { media.append(m) }
        }
        let ordered = media.isEmpty ? raw : media.filter { $0.lowercased().contains(".m3u8") } + media.filter { !$0.lowercased().contains(".m3u8") }
        return Array(ordered.prefix(limit))
    }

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
    /// 接口地址规范化：剥离零宽 / 控制字符和空格、修正 at/josn 拼写、折叠路径里的双斜杠
    /// （//api.php 这类）、非 ASCII 字符百分号编码。
    /// 注意内嵌地址（gh-proxy.com/https://raw… 这类代理地址）：路径里含 ":/" 时绝不折叠双斜杠，
    /// 以前无条件折叠会把内嵌的 https:// 改成 https:/，地址直接坏掉。
    static func normalize(_ s: String) -> String {
        var t = ""
        for sc in s.unicodeScalars {
            let v = sc.value
            // 控制字符、零宽字符、BOM、软连字符：复制粘贴时混进地址会让 URL 构造失败（-1000）
            if v < 0x20 || v == 0x7F || (0x200B...0x200F).contains(v) || v == 0xFEFF || v == 0x00AD { continue }
            t.unicodeScalars.append(sc)
        }
        // 全角标点转半角：复制来的地址常混入 http：//www。xxx。com 这类，
        // 以前被百分号编码进主机名，URLSession 直接 -1000 错误URL（ahjiuman 就是这样）
        let fullwidth: [Character: Character] = ["：": ":", "／": "/", "．": ".", "。": ".",
                                                 "？": "?", "＆": "&", "＝": "=", "＃": "#", "％": "%"]
        t = String(t.map { fullwidth[$0] ?? $0 })
        t = String(t.filter { !$0.isWhitespace })
        t = t.replacingOccurrences(of: "at/josn", with: "at/json", options: .caseInsensitive)
        if let r = t.range(of: "://") {
            let head = String(t[..<r.upperBound])
            var tail = String(t[r.upperBound...])
            if !tail.contains(":/") {
                while tail.contains("//") { tail = tail.replacingOccurrences(of: "//", with: "/") }
            }
            t = head + tail
        }
        // 非 ASCII（中文路径等）百分号编码，否则 URL(string:) 返回 nil
        var out = ""
        for sc in t.unicodeScalars {
            if sc.value > 0x7E {
                for b in String(sc).utf8 { out += String(format: "%%%02X", b) }
            } else {
                out.unicodeScalars.append(sc)
            }
        }
        return out
    }

    /// 这个源的地址其实是 TVBox 配置地址（旧版本误存进影视源列表的 easytv.jpg 等），不是影视源接口
    static func isConfigSource(_ s: VODSource) -> Bool {
        !s.isT4 && TVBoxConfig.looksLikeConfig(normalize(s.api))
    }

    /// 一键检测去重键：同一采集站的变体地址只测一次。
    /// 主机去掉 www/cj/api/collect/caiji 等常见前缀取主域；路径取规范族
    /// （去尾斜杠、/at/json|xml、/from/*，api.php/provide/vod 统一）；CMS 源忽略 ext。
    /// type 4 的 ext 会影响返回内容，保留在键里。
    static func dedupeKey(_ s: VODSource) -> String {
        let api = normalize(s.api)
        if s.isT4 { return "t4|" + api.lowercased() + "|" + s.ext }
        if isConfigSource(s) { return "config|" + api.lowercased() }
        guard let c = URLComponents(string: api), let host0 = c.host?.lowercased(), !host0.isEmpty else {
            return "raw|" + api.lowercased()
        }
        var labels = host0.split(separator: ".").map(String.init)
        let prefixes: Set<String> = ["www", "cj", "api", "collect", "caiji", "apicj", "zy", "vod", "m"]
        while labels.count > 2, let first = labels.first, prefixes.contains(first) { labels.removeFirst() }
        var host = labels.joined(separator: ".")
        if let port = c.port, port != 80, port != 443 { host += ":\(port)" }
        var path = c.path.lowercased()
        while path.hasSuffix("/") { path = String(path.dropLast()) }
        // /from/线路名 是同一接口的不同线路入口，去掉
        if let r = path.range(of: "/from/") { path = String(path[..<r.lowerBound]) }
        for suf in ["/at/json", "/at/xml"] where path.hasSuffix(suf) { path = String(path.dropLast(suf.count)) }
        let family: String
        if path.contains("api.php/provide/vod") { family = "api.php/provide/vod" }
        else if path.contains("provide/vod") { family = "provide/vod" }
        else if path.contains("api.php/app") { family = "api.php/app" }
        else { family = path }
        return "cms|" + host + "|" + family
    }

    /// 本地回环地址（TVBox 配置里的 127.0.0.1 本地代理，iOS 上没有这个服务，用不了）
    static func isLocal(_ s: String) -> Bool {
        guard let h = URL(string: s)?.host?.lowercased() else { return false }
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "0.0.0.0" || h.hasPrefix("127.")
    }

    /// 在接口地址上加参数（去掉地址里原有的同名参数）
    static func url(_ base: String, _ params: [(String, String)]) -> URL? {
        let b = normalize(base)
        guard var c = URLComponents(string: b) ?? URLComponents(string: b.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? b) else { return nil }
        // 主机名被百分号编码过（旧数据）先解回来，否则 URLSession 报 -1000
        if let h = c.host, h.contains("%"), let dec = h.removingPercentEncoding { c.host = dec }
        // 2.6.12（A9）：主机名只要非空就行——局域网主机名（如 nas）无点，IP地址也放行
        guard c.host?.isEmpty == false else { return nil }
        if c.scheme == nil { c.scheme = "http" }
        let names = Set(params.map { $0.0 })
        var q = (c.queryItems ?? []).filter { !names.contains($0.name) }
        for (k, v) in params where !v.isEmpty { q.append(URLQueryItem(name: k, value: v)) }
        c.queryItems = q.isEmpty ? nil : q
        // 搜索词里的 + 号要编码，否则服务器当成空格
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url
    }

    static func isXML(_ s: VODSource) -> Bool {
        if s.isT4 { return false }
        switch s.format {
        case .xml: return true
        case .json: return false
        case .auto: return s.api.lowercased().contains("/at/xml") || s.api.lowercased().hasSuffix(".xml")
        }
    }

    /// 2.6.12（A1）：苹果CMS App 加密接口（api.php/app/）：NPTV 没有它的请求格式与解密，
    /// 探测会静默失败；调用方遇到它要明确提示“App 加密接口暂不支持”，不要当普通 CMS 源测
    static func isAppAPI(_ s: VODSource) -> Bool { isAppAPIURL(s.api) }
    static func isAppAPIURL(_ s: String) -> Bool { normalize(s).lowercased().contains("api.php/app") }

    /// 2.6.12（A10）：地址看起来像苹果CMS 采集接口（保存时判断要不要先试 TVBox 配置识别）
    static func looksLikeCMSEndpoint(_ s: String) -> Bool {
        let l = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["/provide/vod", "api.php/provide", "inc/api", "api_mac", "/api/vod", "api.php/app",
                "ac=list", "ac=detail", "ac=videolist"].contains(where: { l.contains($0) })
    }

    /// 严格编码（只保留字母数字和 -._~）：type 4 的 id 经常本身就是带 ? & = 的网址
    private static let t4Allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// type 4 请求地址：接口地址 + 参数；站点配置里的 ext 作为 extend 参数（ext 是对象时已在导入时转成 JSON 文本）
    private static func t4(_ s: VODSource, _ params: [(String, String)]) -> URL? {
        var all = params.filter { !$0.1.isEmpty }
        if !s.ext.isEmpty { all.append(("extend", s.ext)) }
        let b = normalize(s.api)
        let q = all.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: t4Allowed) ?? $0.1)" }.joined(separator: "&")
        let sep: String
        if b.contains("?") { sep = (b.hasSuffix("?") || b.hasSuffix("&")) ? "" : "&" } else { sep = "?" }
        return URL(string: b + sep + q)
    }

    /// 分类列表（type 4：首页 ?filter=true，返回 class + 推荐 list）
    static func classURL(_ s: VODSource) -> URL? {
        if s.isT4 { return t4(s, [("filter", "true")]) }
        return url(s.api, [("ac", "list")])
    }

    /// 一键检测的轻量探测地址：JSON 用 ac=list（分类，几 KB），XML 用 ac=videolist
    /// （XML 接口不认 ac=list，以前 XML 源检测参数就是错的），type 4 用首页。
    static func probeURL(_ s: VODSource) -> URL? {
        if s.isT4 { return t4(s, [("filter", "true")]) }
        return url(s.api, [("ac", isXML(s) ? "videolist" : "list")])
    }

    /// 带海报和剧集的列表（JSON 用 ac=detail，XML 用 ac=videolist）。
    /// filters：已选筛选（type 4 照 TVBox / FongMi：ext = Base64(JSON)，同时带 f = JSON 兼容只认 f 的接口）
    static func listURL(_ s: VODSource, type: String?, page: Int, filters: [String: String] = [:]) -> URL? {
        if s.isT4 {
            // type 4 没有“全部最新”：不带 t 时取首页推荐
            guard let t = type, !t.isEmpty else { return t4(s, [("filter", "true")]) }
            var p: [(String, String)] = [("ac", "detail"), ("filter", "true"), ("t", t), ("pg", String(max(page, 1)))]
            let j = VODFilter.json(filters)
            if !j.isEmpty {
                p.append(("ext", Data(j.utf8).base64EncodedString()))
                p.append(("f", j))
            }
            return t4(s, p)
        }
        return url(s.api, [("ac", isXML(s) ? "videolist" : "detail"), ("t", type ?? ""), ("pg", page > 1 ? String(page) : "")])
    }

    static func searchURL(_ s: VODSource, keyword: String, page: Int) -> URL? {
        if s.isT4 { return t4(s, [("wd", keyword), ("quick", "false"), ("pg", page > 1 ? String(page) : "")]) }
        return url(s.api, [("ac", isXML(s) ? "videolist" : "detail"), ("wd", keyword), ("pg", page > 1 ? String(page) : "")])
    }

    static func detailURL(_ s: VODSource, ids: [String]) -> URL? {
        if s.isT4 { return t4(s, [("ac", "detail"), ("ids", ids.joined(separator: ","))]) }
        return url(s.api, [("ac", isXML(s) ? "videolist" : "detail"), ("ids", ids.joined(separator: ","))])
    }

    /// type 4 播放：?play=剧集id&flag=线路名 → {"parse":0/1, "url": "...", "header": {...}}
    static func playURL(_ s: VODSource, id: String, flag: String) -> URL? {
        t4(s, [("play", id), ("flag", flag)])
    }
}

/// 苹果CMS 接口返回内容解析：自动识别 JSON / XML
enum CMSParser {
    static func parse(_ data: Data, sourceID: UUID, base: String? = nil) throws -> VODPage {
        guard let text = VODText.decode(data) else { throw VODError.unreadable }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { throw VODError.empty }
        // “暂不支持搜索” / “不支持搜索”：很短的纯文字回复
        if t.count < 60, !t.hasPrefix("{"), !t.hasPrefix("<"), t.contains("不支持搜索") || t.contains("搜索功能") || t.contains("禁止搜索") {
            throw VODError.noSearch
        }
        if t.hasPrefix("<") {
            if t.range(of: "<rss", options: .caseInsensitive) != nil || t.range(of: "<list", options: .caseInsensitive) != nil
                || t.hasPrefix("<?xml") {
                return try parseXML(Data(t.utf8), sourceID: sourceID, base: base)
            }
            // 有的接口出错 / 失效时返回 HTML 页面（官网、跳转页）
            if isHTML(t) { throw VODError.html }
            throw VODError.unreadable
        }
        if isHTML(t) { throw VODError.html }
        // JSONP / 前面有杂字符：从第一个 { 开始
        var body = t
        if !body.hasPrefix("{"), let i = body.firstIndex(of: "{") { body = String(body[i...]) }
        // 2.6.12（B5）：始终截到最后一个 }——尾部带注释/统计代码等垃圾时，旧的 hasSuffix(");") 认不出，整包解析失败
        if let j = body.lastIndex(of: "}") { body = String(body[...j]) }
        return try parseJSON(Data(body.utf8), sourceID: sourceID, base: base)
    }

    /// 内容是不是网页（开头可能有 <!-- 注释 -->）
    static func isHTML(_ t: String) -> Bool {
        let head = t.prefix(600).lowercased()
        return head.contains("<!doctype html") || head.contains("<html") || head.contains("<head") || head.contains("<body")
    }

    // MARK: JSON

    static func parseJSON(_ data: Data, sourceID: UUID, base: String? = nil) throws -> VODPage {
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
        } else if let clsDict = root["class"] as? [String: Any] {
            // 2.6.12（A13）：class 也可能是字典 {"1": "电影"} / {"1": {"type_name": "电影"}}
            p.categories = clsDict.compactMap { (k, v) -> VODCategory? in
                let name: String
                if let s = v as? String { name = s }
                else if let d = v as? [String: Any] { name = VODText.str(d["type_name"]) }
                else { return nil }
                guard !name.isEmpty else { return nil }
                return VODCategory(id: k, name: name, parent: "")
            }.sorted { VODText.int($0.id, Int.max) < VODText.int($1.id, Int.max) }
        }
        // 2.6.12（A13）：data 也可能是嵌套字典 {"data": {"list": [...]}}
        let list = (root["list"] as? [[String: Any]])
            ?? (root["data"] as? [[String: Any]])
            ?? ((root["data"] as? [String: Any])?["list"] as? [[String: Any]])
            ?? []
        p.items = list.compactMap { item(json: $0, sourceID: sourceID, base: base) }
        p.filters = VODFilter.parse(root["filters"])
        return p
    }

    static func item(json v: [String: Any], sourceID: UUID, base: String? = nil) -> VODItem? {
        let id = VODText.str(v["vod_id"])
        let name = VODText.str(v["vod_name"])
        guard !id.isEmpty, !name.isEmpty else { return nil }
        var it = VODItem(sourceID: sourceID, vodID: id, name: VODText.decodeEntities(name))
        it.pic = fixPic(VODText.str(v["vod_pic"]), base: base)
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
            // 2.6.12（A7）：剧集地址可能带 |User-Agent=…|Referer=… 后缀，先拆出来当请求头
            let pipe = e.components(separatedBy: "|")
            let head = pipe[0].trimmingCharacters(in: .whitespaces)
            var headers: [String: String] = [:]
            for h in pipe.dropFirst() {
                let kv = h.trimmingCharacters(in: .whitespaces)
                if let i = kv.firstIndex(of: "=") ?? kv.firstIndex(of: ":") {
                    let k = kv[..<i].trimmingCharacters(in: .whitespaces)
                    let v = kv[kv.index(after: i)...].trimmingCharacters(in: .whitespaces)
                    if !k.isEmpty, !v.isEmpty { headers[k] = v }
                }
            }
            let segs = head.components(separatedBy: "$").map { $0.trimmingCharacters(in: .whitespaces) }
            var url = ""
            var name = ""
            if segs.count == 1 {
                url = segs[0]
            } else if let i = segs.firstIndex(where: { $0.contains("://") }) {
                // 2.6.12（A8）：地址里可能含 $（签名 token）：从第一个带 :// 的段起，把剩余段用 $ 拼回
                url = segs[i...].joined(separator: "$")
                name = i == 0 ? "" : segs[0]
            } else {
                url = segs[1]
                name = segs[0]
            }
            if url.isEmpty { continue }
            if url.hasPrefix("//") { url = "https:" + url }
            if name.isEmpty { name = "第\(eps.count + 1)集" }
            eps.append(VODEpisode(name: VODText.decodeEntities(name), url: url, headers: headers))
        }
        return eps
    }

    /// 2.6.12（A6）：相对地址按源主机补全（base = 源的 api 地址，如 https://站/api.php/provide/vod/）
    static func fixPic(_ s: String, base: String? = nil) -> String {
        var p = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("//") { p = "https:" + p }
        if !p.lowercased().hasPrefix("http"), let b = base,
           let bc = URLComponents(string: CMSAPI.normalize(b)), let host = bc.host, !host.isEmpty,
           // 带 scheme 的值（mac://、data:、ftp://…）不是相对路径，不补全
           !p.contains(":"), (p.hasPrefix("/") || p.contains("/")) {
            let scheme = (bc.scheme ?? "https").lowercased()
            p = scheme + "://" + host + (p.hasPrefix("/") ? p : "/" + p)
        }
        // mac://xxx 这类苹果CMS 内部协议的图片地址不能用
        if !p.lowercased().hasPrefix("http") { return "" }
        return p
    }

    static func cleanYear(_ s: String) -> String { s == "0" ? "" : s }

    // MARK: XML

    static func parseXML(_ data: Data, sourceID: UUID, base: String? = nil) throws -> VODPage {
        let d = CMSXMLDelegate(sourceID: sourceID, base: base)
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
    /// 2.6.12（A6）：源的 api 地址，海报相对路径按它补全
    let base: String?
    var page = VODPage()
    private var text = ""
    private var video: [String: String]?
    private var ddFlag = ""
    private var dds: [(String, String)] = []
    private var tyID = ""
    private var tyPID = ""

    init(sourceID: UUID, base: String? = nil) { self.sourceID = sourceID; self.base = base }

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
        it.pic = CMSParser.fixPic(v["pic"] ?? "", base: base)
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
    /// 直播源。url 为空、content 非空 = 旧版 {group, channels} 结构转换出的 M3U 文本（导入时存成本地文件再订阅）
    struct Live: Hashable {
        var name: String
        var url: String
        var ua = ""
        var referer = ""
        /// 纯 XMLTV 地址才有（{name}/{date} 模板接口不是 XMLTV，不存）
        var epg = ""
        var logo = ""
        var content: String? = nil
        /// 2.6.12（A4）：原始 type（0 = 直链；非 0 = 需先请求接口再解析列表，NPTV 暂不导入）
        var type = 0
    }
    struct Repo: Hashable { var name: String; var url: String }
    /// 2.5.0：配置根级 flags（VIP 线路名）、ads（广告主机）、hosts（a=b 主机映射）、doh（加密 DNS 服务器）
    var flags: [String] = []
    var adHosts: [String] = []
    var hosts: [String] = []
    var doh: [VODDoHServer] = []
    var sources: [VODSource] = []
    var parses: [VODParse] = []
    var lives: [Live] = []
    /// 多仓配置（urls / storeHouse）：需要再选一个仓库
    var repos: [Repo] = []
    /// 跳过的安卓插件站点（type 3 jar / js 爬虫等）
    var skippedSites = 0
    var skippedJar = 0
    var skippedJS = 0
    var skippedOther: Int { max(skippedSites - skippedJar - skippedJS, 0) }
    /// type 3 站点里实际是苹果CMS 接口、已转换成普通影视源的数量
    var salvaged = 0
    /// 转换来的源（导入前要先实际请求一次，确认真的返回CMS数据）
    var salvagedIDs: Set<UUID> = []
    /// type 4 远程爬虫站点数量（已导入）
    var remote = 0
    var skippedParses = 0
    /// 2.6.12（A4）：type 非 0 的直播项数量（需先请求接口再解析出列表，NPTV 没有这套逻辑，已跳过）
    var skippedLives = 0
    /// 2.6.12（A2）：导入时实际请求验证通过的源 id（“可用”按这个数，不按解析数）
    var verifiedIDs: Set<UUID> = []
    /// 配置里的去广告规则（rules 字段里带 hosts + regex 的），导入时存到本机，识别插播广告时优先用
    var adRules: [VODAdRule] = []
    var isRepoList: Bool { !repos.isEmpty && sources.isEmpty }
}

enum TVBoxConfig {
    enum Failure: Error { case notConfig }

    /// 地址看起来像 TVBox 配置（伪装成 .jpg 的 JSON 等），而不是苹果CMS接口：
    /// 添加影视源时先识别它，引导导入可用部分，不要存成一个 0 部的影视源
    static func looksLikeConfig(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard t.hasPrefix("http"), !t.contains("provide/vod"), !t.contains("api.php") else { return false }
        let path = t.components(separatedBy: "?").first ?? t
        if [".jpg", ".jpeg", ".png", ".json", ".txt"].contains(where: { path.hasSuffix($0) }) { return true }
        return ["tvbox", "easytv", "gh-proxy", "fongmi", "catvod"].contains(where: { t.contains($0) })
    }

    /// 2.5.0：FongMi 的「配置地址;pk;密钥」写法 → (真实地址, ECB 密钥)
    static func splitKey(_ s: String) -> (url: String, key: String) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.contains(";") else { return (t, "") }
        let parts = t.components(separatedBy: ";")
        return (parts[0], parts.count > 2 ? parts[2] : "")
    }

    /// 2.5.0：解开一层层包装直到是 JSON（FongMi Decoder.getJson 顺序）：
    /// JSON → "**" 后 base64 → 2423 开头的 AES/CBC → ;pk; 密钥的 AES/ECB → 纯 base64
    static func unwrap(_ text: String, key: String = "", depth: Int = 0) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || depth > 4 { return nil }
        if looksJSON(t) { return t }
        if let r = t.range(of: "**"), let dec = base64Text(String(t[r.upperBound...])),
           let u = unwrap(dec, key: key, depth: depth + 1) { return u }
        if t.hasPrefix("2423"), VODCrypto.isHex(t), let dec = VODCrypto.decrypt2423(t),
           let u = unwrap(dec, key: key, depth: depth + 1) { return u }
        if !key.isEmpty, VODCrypto.isHex(t), let dec = VODCrypto.decryptECBHex(t, key: key),
           let u = unwrap(dec, key: "", depth: depth + 1) { return u }
        if let dec = base64Text(t), dec != t, let u = unwrap(dec, key: key, depth: depth + 1) { return u }
        return nil
    }

    /// 把下载到的数据还原成 JSON 文本：纯 JSON、带注释 JSON、base64、2423 加密、;pk; ECB 加密、
    /// 图片里藏数据（"**" 后面是 base64 / 图片后面接文字）
    static func decodeText(_ data: Data, key: String = "") -> String? {
        if let s = decodeTextInner(data, key: key) { return s }
        return nil
    }

    private static func decodeTextInner(_ data: Data, key: String) -> String? {
        var d = data
        if d.starts(with: [0xEF, 0xBB, 0xBF]) { d = d.dropFirst(3) }
        let isJPEG = d.starts(with: [0xFF, 0xD8])
        let isPNG = d.starts(with: [0x89, 0x50, 0x4E, 0x47])
        // 1. "**" 标记：后面是 base64（解出来可能还是 2423 加密）
        if let r = lastRange(of: Data("**".utf8), in: d) {
            let tail = d[r.upperBound...]
            if let s = String(data: tail, encoding: .utf8), let dec = base64Text(s) {
                if looksJSON(dec) { return dec }
                if let u = unwrap(dec, key: key) { return u }
            }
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
                    if let u = unwrap(t, key: key) { return u }
                }
            }
            // 图片里任意位置的第一个 {（容错）
            if let i = d.firstIndex(of: UInt8(ascii: "{")), let t = String(data: d[i...], encoding: .utf8) { return t }
            return nil
        }
        guard let text = VODText.decode(d) else { return nil }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if looksJSON(t) { return t }
        if let u = unwrap(t, key: key) { return u }
        // 前面有说明文字
        if let i = t.firstIndex(of: "{") { return String(t[i...]) }
        return nil
    }

    static func looksJSON(_ s: String) -> Bool {
        // 开头可能是 // 注释
        let t = stripComments(String(s.prefix(4096))).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }

    static func base64Text(_ s: String) -> String? {
        var b = s.components(separatedBy: .whitespacesAndNewlines).joined()
        b = b.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let d = Data(base64Encoded: b), let t = String(data: d, encoding: .utf8) else { return nil }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lastRange(of needle: Data, in hay: Data) -> Range<Data.Index>? {
        hay.range(of: needle, options: .backwards)
    }

    /// 去掉 // 和 /* */ 注释、行首 # 注释；字符串里的 // （网址）保留；顺便去掉 } ] 前多余的逗号
    static func stripComments(_ s: String) -> String {
        var out = [Character]()
        out.reserveCapacity(s.count)
        let c = Array(s)
        var i = 0
        var inStr = false
        var quote: Character = "\""
        // 2.6.12（B2）：行首 # 是行注释（只认行首，URL 里的 #fragment 在字符串里，不动）
        var atLineStart = true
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
                out.append(ch); i += 1; atLineStart = false; continue
            }
            if atLineStart, ch == "#" {
                while i < c.count, c[i] != "\n" { i += 1 }
                continue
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
            if ch == "\n" { atLineStart = true } else if !ch.isWhitespace { atLineStart = false }
            i += 1
        }
        return String(out)
    }

    /// 解析配置。base：配置文件自己的地址（站点里的相对地址按它补全）
    static func parse(_ data: Data, base: URL?, key: String = "") throws -> TVBoxImport {
        guard let text = decodeText(data, key: key) else { throw Failure.notConfig }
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
            let searchable = VODText.int(s["searchable"], 1) != 0
            // 2.5.0：站点 header / playUrl / categories / changeable / quickSearch / timeout
            let hdr = headerDict(s["header"])
            let playUrl = VODText.str(s["playUrl"])
            let cats = ((s["categories"] as? [Any]) ?? []).map { VODText.str($0) }.filter { !$0.isEmpty }
            let changeable = VODText.int(s["changeable"], 1) != 0
            let quick = VODText.int(s["quickSearch"], 1) != 0
            let timeout = Double(VODText.int(s["timeout"], 0))
            // 2.6.12（A5）：站点 filterable / playerType 只影响界面与记录，不改变播放内核
            let filterable = VODText.int(s["filterable"], 1) != 0
            let playerType = VODText.int(s["playerType"], 0)
            func decorate(_ x: VODSource) -> VODSource {
                var y = x
                y.headers = hdr; y.playUrl = playUrl; y.categories = cats
                y.changeable = changeable; y.quickSearch = quick; y.timeout = timeout > 0 ? timeout : 0
                y.filterable = filterable; y.playerType = playerType
                return y
            }
            func add(_ src0: VODSource) {
                let src = decorate(src0)
                if !r.sources.contains(where: { $0.api == src.api && $0.ext == src.ext }) { r.sources.append(src) }
            }
            func title(_ full: String) -> String { name.isEmpty ? (URL(string: full)?.host ?? full) : name }
            if type == 0 || type == 1, let full = resolve(api, base: base), full.lowercased().hasPrefix("http"), !CMSAPI.isLocal(full) {
                add(VODSource(name: title(full), api: full, enabled: true, searchable: searchable, format: type == 0 ? .xml : .json))
                continue
            }
            if type == 4, let full = resolve(api, base: base), full.lowercased().hasPrefix("http"), !CMSAPI.isLocal(full) {
                add(VODSource(name: title(full), api: full, enabled: true, searchable: searchable, format: .json, kind: .t4, ext: extText(s["ext"])))
                r.remote += 1
                continue
            }
            // type 3：有的站点名义上是插件，实际 api / ext 里写的就是苹果CMS 采集地址（csp_XBPQ / csp_AppYs 一类），
            // 递归从 ext 的 site / url 等字段里找；找到的先当候选，导入前实际请求验证（verifySalvaged）
            var cands: [String] = []
            if let c = cmsEndpoint(api, base: base) { cands.append(c) }
            for c in cmsCandidates(s["ext"], base: base) where !cands.contains(c) { cands.append(c) }
            if !cands.isEmpty {
                for cms in cands.prefix(2) {
                    let src = decorate(VODSource(name: title(cms), api: cms, enabled: true, searchable: searchable,
                                                 format: cms.lowercased().contains("/at/xml") ? .xml : .auto))
                    if !r.sources.contains(where: { $0.api == src.api && $0.ext == src.ext }) {
                        r.sources.append(src)
                        r.salvaged += 1
                        r.salvagedIDs.insert(src.id)
                    }
                }
                continue
            }
            r.skippedSites += 1
            let l = api.lowercased()
            if l.hasPrefix("csp_") || l.contains(".jar") { r.skippedJar += 1 }
            else if l.contains(".js") || l.contains("drpy") || l.contains(".py") { r.skippedJS += 1 }
        }
        for p in (root["parses"] as? [[String: Any]]) ?? [] {
            let type = VODText.int(p["type"], -1)
            let url = VODText.str(p["url"])
            // 2.6.12（A3）：只有 type 0 网页嗅探 / 1 JSON 播放时真会用；type 2/3/4 是聚合/插件类型，
            // 本身不发请求（竞速就是聚合），导入后也不计入可用解析数，免得计数虚高
            guard (0...1).contains(type), url.lowercased() != "web",
                  let full = resolve(url, base: base), full.lowercased().hasPrefix("http"), !CMSAPI.isLocal(full) else {
                r.skippedParses += 1
                continue
            }
            let name = VODText.str(p["name"])
            let ext = p["ext"] as? [String: Any] ?? [:]
            var headers: [String: String] = [:]
            for (k, v) in (ext["header"] as? [String: Any]) ?? [:] { headers[k] = VODText.str(v) }
            var flags: [String] = []
            if let f = ext["flag"] as? [Any] { flags = f.map { VODText.str($0) }.filter { !$0.isEmpty } }
            else if !VODText.str(ext["flag"]).isEmpty { flags = [VODText.str(ext["flag"])] }
            r.parses.append(VODParse(name: name.isEmpty ? (URL(string: full)?.host ?? full) : name, url: full,
                                     type: type, headers: headers, flags: flags, click: VODText.str(p["click"])))
        }
        let lv = lives(root["lives"], base: base)
        r.lives = lv.lives
        r.skippedLives = lv.skipped
        if let rules = root["rules"] as? [[String: Any]] { r.adRules = VODAdRules.fromConfig(rules) }
        // 2.5.0：根级 flags / ads / hosts / doh
        r.flags = strings(root["flags"])
        r.adHosts = strings(root["ads"])
        r.hosts = strings(root["hosts"]).filter { $0.contains("=") }
        r.doh = ((root["doh"] as? [[String: Any]]) ?? []).compactMap { d in
            let u = VODText.str(d["url"])
            guard u.lowercased().hasPrefix("https://") else { return nil }
            let ips = strings(d["ips"]).filter { VODHostMap.isIPv4($0) }
            let n = VODText.str(d["name"])
            return VODDoHServer(name: n.isEmpty ? (URL(string: u)?.host ?? u) : n, url: u, ips: ips)
        }
        if r.sources.isEmpty && r.repos.isEmpty && r.skippedSites == 0 && r.parses.isEmpty && r.lives.isEmpty && root["sites"] == nil {
            throw Failure.notConfig
        }
        return r
    }

    /// 字符串数组（元素可能是数字 / 字符串）；也接受逗号分隔的字符串
    static func strings(_ v: Any?) -> [String] {
        if let a = v as? [Any] { return a.map { VODText.str($0) }.filter { !$0.isEmpty } }
        let s = VODText.str(v)
        return s.isEmpty ? [] : s.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// 站点 / 直播的 header：对象，或 JSON 文本
    static func headerDict(_ v: Any?) -> [String: String] {
        var out: [String: String] = [:]
        var obj = v
        if let s = v as? String, let d = try? JSONSerialization.jsonObject(with: Data(s.utf8)) { obj = d }
        for (k, x) in (obj as? [String: Any]) ?? [:] {
            let key = k.trimmingCharacters(in: .whitespaces)
            let val = VODText.str(x)
            if !key.isEmpty, !val.isEmpty { out[key] = val }
        }
        return out
    }

    // MARK: lives

    /// 配置里的 lives：返回直链直播项 + 跳过的非 0 type 项数
    /// - 新版 [{name, url, ua, referer/header, epg, logo}]，url 可能是 proxy://do=live&type=txt&ext=<base64 或地址>
    /// - 旧版 [{group, channels:[{name, urls:[…]}]}]：全部合成一个 M3U 文本（content），导入时存本地文件再订阅
    static func lives(_ v: Any?, base: URL?) -> (lives: [TVBoxImport.Live], skipped: Int) {
        var out: [TVBoxImport.Live] = []
        var skipped = 0
        var m3u: [String] = []
        for l in (v as? [[String: Any]]) ?? [] {
            if let chans = l["channels"] as? [[String: Any]] {
                let group = VODText.str(l["group"])
                for c in chans {
                    let name = VODText.str(c["name"])
                    guard !name.isEmpty else { continue }
                    let urls = strings(c["urls"]).compactMap { live(url: $0) }.filter { $0.lowercased().hasPrefix("http") || $0.contains("://") && !$0.hasPrefix("proxy://") }
                    for u in urls {
                        let g = group.replacingOccurrences(of: "\"", with: "'")
                        m3u.append("#EXTINF:-1 group-title=\"\(g.isEmpty ? "直播" : g)\",\(name)\n\(u)")
                    }
                }
                continue
            }
            let raw = VODText.str(l["url"])
            let name0 = VODText.str(l["name"])
            // 2.6.12（A4）：type 非 0 的直播项要先请求接口再解析出列表，NPTV 没有这套逻辑；
            // 当直链导入会静默失败（订阅加了但没频道），这里直接跳过并计数
            let liveType = VODText.int(l["type"], 0)
            if liveType != 0 { skipped += 1; continue }
            var ua = VODText.str(l["ua"])
            let hdr = headerDict(l["header"])
            if ua.isEmpty { ua = hdr.first { $0.key.lowercased() == "user-agent" }?.value ?? "" }
            var referer = VODText.str(l["referer"])
            if referer.isEmpty { referer = hdr.first { $0.key.lowercased() == "referer" }?.value ?? "" }
            let epgRaw = VODText.str(l["epg"])
            let epg = (epgRaw.lowercased().hasPrefix("http") && !epgRaw.contains("{")) ? epgRaw : ""
            let logo = VODText.str(l["logo"])
            if raw.lowercased().hasPrefix("proxy://") {
                switch proxyLive(raw, base: base) {
                case .url(let u):
                    out.append(.init(name: name0.isEmpty ? (URL(string: u)?.host ?? "Live") : name0, url: u, ua: ua, referer: referer, epg: epg, logo: logo))
                case .content(let c):
                    out.append(.init(name: name0.isEmpty ? "Live" : name0, url: "", ua: ua, referer: referer, epg: epg, logo: logo, content: c))
                case .none:
                    break
                }
                continue
            }
            guard let full = resolve(raw, base: base), full.lowercased().hasPrefix("http"), !CMSAPI.isLocal(full) else { continue }
            let name = name0.isEmpty ? (URL(string: full)?.host ?? "Live") : name0
            out.append(.init(name: name, url: full, ua: ua, referer: referer, epg: epg, logo: logo))
        }
        if !m3u.isEmpty {
            out.append(.init(name: "TVBox 直播", url: "", content: "#EXTM3U\n" + m3u.joined(separator: "\n") + "\n"))
        }
        return (out, skipped)
    }

    enum ProxyLive: Equatable { case url(String), content(String), none }

    /// proxy://do=live&type=txt&ext=<base64(地址或内容)> / ext=<地址>
    static func proxyLive(_ s: String, base: URL?) -> ProxyLive {
        let body = String(s.dropFirst("proxy://".count))
        // 2.6.12（B3）：ext 经常是未编码的原始 URL 且自带查询参数（…?type=m3u&token=abc），
        // 先按 & 切会把 ext 截断；先取 ext= 后的整段，其他参数只从 ext 之前那段里取
        var params: [String: String] = [:]
        var extRaw: String?
        if let r = body.range(of: "ext=", options: [.caseInsensitive]) {
            extRaw = String(body[r.upperBound...])
            let head = String(body[..<r.lowerBound])
            for pair in head.components(separatedBy: "&") {
                guard let eq = pair.firstIndex(of: "=") else { continue }
                let k = String(pair[..<eq]).lowercased()
                let v = String(pair[pair.index(after: eq)...])
                params[k] = v.removingPercentEncoding ?? v
            }
        } else {
            for pair in body.components(separatedBy: "&") {
                guard let eq = pair.firstIndex(of: "=") else { continue }
                let k = String(pair[..<eq]).lowercased()
                let v = String(pair[pair.index(after: eq)...])
                params[k] = v.removingPercentEncoding ?? v
            }
        }
        let ext = (extRaw?.removingPercentEncoding ?? extRaw) ?? params["ext"] ?? ""
        guard params["do"]?.lowercased() == "live" || params["do"] == nil, !ext.isEmpty else { return .none }
        if let u = resolve(ext, base: base), u.lowercased().hasPrefix("http") { return CMSAPI.isLocal(u) ? .none : .url(u) }
        guard let dec = base64Text(ext), !dec.isEmpty else { return .none }
        let t = dec.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("\n"), let u = resolve(t, base: base), u.lowercased().hasPrefix("http") { return CMSAPI.isLocal(u) ? .none : .url(u) }
        // 解出来直接是频道列表（m3u / txt 文本）
        if t.contains("#EXTM3U") || t.contains("#genre#") || t.contains(",http") { return .content(t + "\n") }
        return .none
    }

    /// 旧版 channels 里的地址：去掉 $线路名 后缀；proxy:// 等不支持
    private static func live(url s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = t.firstIndex(of: "$"), t[..<i].contains("://") { t = String(t[..<i]) }
        guard !t.isEmpty, !t.lowercased().hasPrefix("proxy://") else { return nil }
        return t
    }

    /// 站点 ext 可能是字符串、对象或数组：统一成文本
    static func extText(_ v: Any?) -> String {
        if let s = v as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let v = v, JSONSerialization.isValidJSONObject(v),
           let d = try? JSONSerialization.data(withJSONObject: v), let s = String(data: d, encoding: .utf8) { return s }
        return VODText.str(v)
    }

    /// 文本是不是一个苹果CMS 采集地址（…/api.php/provide/vod/、…/provide/vod、…/inc/api_mac10.php 等）
    static func cmsEndpoint(_ s: String, base: URL?) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("{"), !t.hasPrefix("[") else { return nil }
        guard let full = resolve(t, base: base), full.lowercased().hasPrefix("http"), !CMSAPI.isLocal(full) else { return nil }
        let l = full.lowercased()
        // 2.6.12（A1）：api.php/app 不再当 CMS 采集地址（App 加密接口，NPTV 没有请求格式与解密）
        let hints = ["/provide/vod", "api.php/provide", "inc/api", "api_mac", "/api/vod", "ac=list", "ac=detail", "ac=videolist"]
        guard hints.contains(where: { l.contains($0) }) else { return nil }
        // .js / .py / .jar 是脚本或插件，不是接口
        if l.hasSuffix(".js") || l.hasSuffix(".py") || l.hasSuffix(".jar") { return nil }
        return full
    }

    /// 从 ext（字符串 / 对象 / 数组，site、url 等字段）里递归找像苹果CMS接口的地址
    static func cmsCandidates(_ v: Any?, base: URL?) -> [String] {
        var out: [String] = []
        func walk(_ x: Any?) {
            switch x {
            case let s as String:
                // 字符串本身或里面嵌的网址（ext 是 JSON 文本时）
                var cands = [s]
                if let re = try? NSRegularExpression(pattern: "https?://[^\\s\"'\\\\]+") {
                    let ns = s as NSString
                    for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                        cands.append(ns.substring(with: m.range))
                    }
                }
                for c in cands {
                    if let e = cmsEndpoint(c, base: base), !out.contains(e) { out.append(e) }
                }
            case let d as [String: Any]:
                for k in d.keys.sorted() { walk(d[k]) }
            case let a as [Any]:
                for e in a { walk(e) }
            default:
                break
            }
        }
        walk(v)
        return out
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
        if l.hasPrefix("http://") || l.hasPrefix("https://") { return CMSAPI.normalize(t) }
        if l.hasPrefix("//") { return CMSAPI.normalize("https:" + t) }
        if l.contains("://") { return nil }
        guard let b = base, t.hasPrefix("./") || t.hasPrefix("/") || t.hasPrefix("../") else { return nil }
        guard let u = URL(string: t, relativeTo: b)?.absoluteURL.absoluteString else { return nil }
        return CMSAPI.normalize(u)
    }
}
