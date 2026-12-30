import Foundation

// 2.6.2 纯逻辑（只用 Foundation，Linux 上有单元测试）：
// - 影视换源：片名规范化（季号写法统一）、同名同集匹配
// - 节目单：单频道时间微调、按类型上色的分类
// - 剧集记忆：每部剧的线路 / 倍速
// - 片单：想看 / 在追 / 看完 + 自建片单（序列化进备份）
// - 搜索历史
// - 直播暂停续看：直播 HLS 播放列表解析 + 本机续看列表生成

// MARK: - 影视：同名同集匹配

enum VODMatch {
    private static let cnDigits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5,
                                                     "六": 6, "七": 7, "八": 8, "九": 9]

    /// 中文数字（一 ~ 九千九百九十九）→ 整数；纯阿拉伯数字也接受
    static func number(_ s: String) -> Int? {
        if let n = Int(s) { return n }
        guard !s.isEmpty else { return nil }
        var total = 0, cur = 0
        for ch in s {
            if let d = cnDigits[ch] { cur = d; continue }
            let unit: Int
            switch ch {
            case "十": unit = 10
            case "百": unit = 100
            case "千": unit = 1000
            default: return nil
            }
            total += (cur == 0 ? 1 : cur) * unit
            cur = 0
        }
        return total + cur
    }

    /// 片名规范化：去括号标注 / 空白 / 标点，季号统一成 “s2”（第二季、第2季、Season 2、S02 都一样），第一季当作没写季号
    static func normalize(_ title: String) -> String {
        var s = title.lowercased()
        // 括号里的附加标注（国语 / 1080P / 更新至…）
        for (o, c) in [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")] {
            while let a = s.range(of: o), let b = s.range(of: c, range: a.upperBound..<s.endIndex) {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        var season = 1
        // 第X季 / 第X部
        if let r = s.range(of: "第([0-9零〇一二两三四五六七八九十]+)[季部]", options: .regularExpression) {
            let inner = String(s[r]).dropFirst().dropLast()
            season = number(String(inner)) ?? 1
            s.removeSubrange(r)
        } else if let r = s.range(of: "season ?([0-9]+)", options: .regularExpression) {
            season = Int(String(s[r]).filter(\.isNumber)) ?? 1
            s.removeSubrange(r)
        } else if let r = s.range(of: "s([0-9]{1,2})$", options: .regularExpression) {
            season = Int(String(s[r]).filter(\.isNumber)) ?? 1
            s.removeSubrange(r)
        } else if let r = s.range(of: "([^0-9])([2-9])$", options: .regularExpression) {
            // “庆余年2” 这类片名末尾的续集数字
            let t = String(s[r])
            season = Int(String(t.last!)) ?? 1
            s.removeSubrange(s.index(before: s.endIndex)..<s.endIndex)
        }
        // 常见尾巴：国语版 / 粤语版 / 普通话版 / 未删减版 / 剧场版保留（不同片）
        for tail in ["国语版", "粤语版", "普通话版", "国语", "粤语", "未删减版", "未删减", "完整版", "高清版", "tv版"] where s.hasSuffix(tail) {
            s.removeLast(tail.count)
            break
        }
        let drop = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { !drop.contains($0) }))
        return season > 1 ? s + "s\(season)" : s
    }

    /// 两个片名是不是同一部（规范化后完全相同；不做模糊包含，避免“仙剑”匹配到“仙剑三”）
    static func sameTitle(_ a: String, _ b: String) -> Bool {
        let x = normalize(a), y = normalize(b)
        return !x.isEmpty && x == y
    }

    /// 集名里的集数：第12集 / 12 / EP12 / E12 / 第十二集 / 12集 / 12话；预告、花絮、彩蛋返回 nil
    static func episodeNumber(_ name: String) -> Int? {
        let s = name.lowercased().trimmingCharacters(in: .whitespaces)
        for bad in ["预告", "花絮", "彩蛋", "特辑", "加更", "番外"] where s.contains(bad) { return nil }
        if let n = Int(s) { return n }
        if let r = s.range(of: "第([0-9零〇一二两三四五六七八九十百]+)[集话期回]", options: .regularExpression) {
            return number(String(String(s[r]).dropFirst().dropLast()))
        }
        if let r = s.range(of: "(ep|e)([0-9]+)", options: .regularExpression) {
            return Int(String(s[r]).filter(\.isNumber))
        }
        if let r = s.range(of: "^([0-9]+)[集话期]", options: .regularExpression) {
            return Int(String(s[r]).filter(\.isNumber))
        }
        return nil
    }

    /// 在另一个源的集列表里找同一集：集名完全相同 → 集数相同 → 两边都只有一集（电影）。找不到返回 nil（不按序号乱猜）
    static func matchEpisode(name: String, index: Int, sourceCount: Int, in names: [String]) -> Int? {
        if let i = names.firstIndex(of: name) { return i }
        if let n = episodeNumber(name) {
            if let i = names.firstIndex(where: { episodeNumber($0) == n }) { return i }
            return nil
        }
        if sourceCount == 1 && names.count == 1 { return 0 }
        // 集名都没有数字（如“上 / 下”），两边集数一样才按位置对
        if sourceCount == names.count, names.indices.contains(index), names.allSatisfy({ episodeNumber($0) == nil }) { return index }
        return nil
    }
}

// MARK: - 节目单：单频道时间微调

enum EPGOffset {
    static let key = "epgOffsetMin"
    /// 允许的范围（分钟）
    static let range = -180...180

    static func apply(_ list: [Programme], minutes: Int) -> [Programme] {
        guard minutes != 0 else { return list }
        let d = Double(minutes) * 60
        return list.map { Programme(start: $0.start.addingTimeInterval(d), stop: $0.stop.addingTimeInterval(d), title: $0.title) }
    }

    static func clamp(_ m: Int) -> Int { min(max(m, range.lowerBound), range.upperBound) }

    static func text(_ m: Int) -> String {
        if m == 0 { return "0" }
        let a = abs(m)
        let body = a >= 60 && a % 60 == 0 ? "\(a / 60)h" : (a >= 60 ? "\(a / 60)h\(a % 60)m" : "\(a)m")
        return (m > 0 ? "+" : "-") + body
    }
}

// MARK: - 节目单：按类型上色

enum EPGGenre: String, CaseIterable, Codable {
    case sports, movie, news, kids, variety, drama, docu, other

    var title: String {
        switch self {
        case .sports: return "体育"
        case .movie: return "电影"
        case .news: return "新闻"
        case .kids: return "少儿"
        case .variety: return "综艺"
        case .drama: return "剧集"
        case .docu: return "纪录"
        case .other: return "其他"
        }
    }

    private static let rules: [(EPGGenre, [String])] = [
        (.news, ["新闻", "早间", "晚间", "午间", "朝闻天下", "新闻联播", "焦点访谈", "天气预报", "财经", "资讯", "直播间", "news"]),
        (.sports, ["体育", "足球", "篮球", "nba", "cba", "中超", "英超", "西甲", "德甲", "意甲", "欧冠", "世界杯", "奥运", "网球", "排球",
                   "乒乓", "羽毛球", "高尔夫", "f1", "赛车", "拳击", "ufc", "斯诺克", "台球", "冬奥", "亚运", "赛事", "比赛", "联赛", "杯赛"]),
        (.kids, ["动画", "动漫", "少儿", "卡通", "儿童", "宝宝", "熊出没", "喜羊羊", "小猪佩奇", "汪汪队", "海绵宝宝", "智慧树", "七巧板"]),
        (.movie, ["电影", "影院", "佳片", "剧场版", "大片", "首映", "movie"]),
        (.docu, ["纪录", "探索", "发现", "自然", "地理", "人文", "历史", "考古", "documentary"]),
        (.variety, ["综艺", "晚会", "春晚", "访谈", "真人秀", "选秀", "脱口秀", "相声", "小品", "戏曲", "音乐会", "演唱会", "舞台",
                    "开门大吉", "星光大道", "非常6+1", "我是歌手", "跑男", "快乐大本营"]),
        (.drama, ["电视剧", "连续剧", "剧场", "第\\d+集", "\\(\\d+\\)", "（\\d+）", "\\d+/\\d+"]),
    ]

    /// 按节目名（和频道名）关键词归类；认不出来是 other（不上色）
    static func classify(_ title: String, channel: String = "") -> EPGGenre {
        let t = title.lowercased()
        for (g, keys) in rules {
            for k in keys {
                if k.contains("\\") {
                    if t.range(of: k, options: .regularExpression) != nil { return g }
                } else if t.contains(k) { return g }
            }
        }
        // 节目名认不出来时看频道：体育台 / 少儿台 / 电影台 / 新闻台
        let c = channel.lowercased()
        if c.contains("体育") || c.contains("cctv5") || c.contains("cctv-5") || c.contains("sport") { return .sports }
        if c.contains("少儿") || c.contains("卡通") || c.contains("动漫") || c.contains("cctv14") || c.contains("cctv-14") { return .kids }
        if c.contains("电影") || c.contains("cctv6") || c.contains("cctv-6") || c.contains("movie") { return .movie }
        if c.contains("新闻") || c.contains("cctv13") || c.contains("cctv-13") || c.contains("news") { return .news }
        if c.contains("纪录") || c.contains("cctv9") || c.contains("cctv-9") { return .docu }
        return .other
    }
}

// MARK: - 剧集记忆：每部剧的线路 / 倍速（片头片尾在 VODSkip 里按剧记）

struct VODMemory: Codable, Equatable {
    var lineName: String = ""
    var rate: Double = 1
    var isEmpty: Bool { lineName.isEmpty && rate == 1 }
}

enum VODMemoryStore {
    static let storeKey = "vodShowMemory"
    static let maxEntries = 600

    static func idKey(source: String, vodID: String) -> String { "id|" + source + "|" + vodID }
    static func titleKey(_ title: String) -> String { "t|" + VODMatch.normalize(title) }

    private static func all(_ d: UserDefaults) -> [String: Data] { d.dictionary(forKey: storeKey) as? [String: Data] ?? [:] }

    /// 读取：先按 源+ID，其次按片名（换个源看同一部也沿用倍速；线路名只在同源时有意义，换源时由调用方判断有没有这条线路）
    static func load(source: String, vodID: String, title: String, defaults d: UserDefaults = .standard) -> VODMemory {
        let m = all(d)
        for k in [idKey(source: source, vodID: vodID), titleKey(title)] {
            if let data = m[k], let v = try? JSONDecoder().decode(VODMemory.self, from: data) { return v }
        }
        return VODMemory()
    }

    static func update(source: String, vodID: String, title: String, defaults d: UserDefaults = .standard, _ change: (inout VODMemory) -> Void) {
        var v = load(source: source, vodID: vodID, title: title, defaults: d)
        change(&v)
        var m = all(d)
        var order = d.stringArray(forKey: storeKey + ".order") ?? []
        let data = try? JSONEncoder().encode(v)
        for k in [idKey(source: source, vodID: vodID), titleKey(title)] {
            order.removeAll { $0 == k }
            if v.isEmpty { m[k] = nil } else { m[k] = data; order.append(k) }
        }
        while order.count > maxEntries * 2 { m[order.removeFirst()] = nil }
        d.set(m, forKey: storeKey)
        d.set(order, forKey: storeKey + ".order")
    }

    /// 按记住的线路名挑线路序号（没有这条线路返回 nil）
    static func lineIndex(_ mem: VODMemory, lineNames: [String]) -> Int? {
        guard !mem.lineName.isEmpty else { return nil }
        return lineNames.firstIndex(of: mem.lineName)
    }
}

// MARK: - 片单

struct VODListEntry: Codable, Hashable, Identifiable {
    var sourceID: UUID
    var vodID: String
    var name: String
    var pic: String = ""
    var remarks: String = ""
    var added = Date()
    var id: String { sourceID.uuidString + "|" + vodID }
}

struct VODList: Codable, Hashable, Identifiable {
    /// 内置三个：想看 / 在追 / 看完；其余是自建
    enum Kind: String, Codable { case want, watching, done, custom }
    var id = UUID()
    var name: String
    var kind: Kind = .custom
    var items: [VODListEntry] = []
    var builtin: Bool { kind != .custom }
}

struct VODListsData: Codable, Equatable {
    var lists: [VODList]

    static let builtins: [(VODList.Kind, String)] = [(.want, "想看"), (.watching, "在追"), (.done, "看完")]

    init(lists: [VODList] = []) {
        self.lists = lists
        ensureBuiltins()
    }

    /// 内置三个片单一定在最前面（旧数据 / 导入的数据缺了就补上）
    mutating func ensureBuiltins() {
        for (i, b) in Self.builtins.enumerated() {
            if let j = lists.firstIndex(where: { $0.kind == b.0 }) {
                if j != i { let l = lists.remove(at: j); lists.insert(l, at: min(i, lists.count)) }
            } else {
                lists.insert(VODList(name: b.1, kind: b.0), at: min(i, lists.count))
            }
        }
    }

    func contains(_ listID: UUID, _ e: VODListEntry) -> Bool {
        lists.first { $0.id == listID }?.items.contains { $0.id == e.id } ?? false
    }

    /// 同一部影片在哪些片单里
    func lists(containing entryID: String) -> [VODList] { lists.filter { $0.items.contains { $0.id == entryID } } }

    /// 加入 / 移出。内置的想看 / 在追 / 看完三选一（加进一个就从另外两个里拿掉），自建片单不受影响
    mutating func toggle(_ listID: UUID, _ e: VODListEntry) {
        guard let i = lists.firstIndex(where: { $0.id == listID }) else { return }
        if let k = lists[i].items.firstIndex(where: { $0.id == e.id }) {
            lists[i].items.remove(at: k)
            return
        }
        if lists[i].builtin {
            for j in lists.indices where j != i && lists[j].builtin { lists[j].items.removeAll { $0.id == e.id } }
        }
        var x = e
        x.added = Date()
        lists[i].items.insert(x, at: 0)
    }

    mutating func remove(_ entryID: String, from listID: UUID) {
        guard let i = lists.firstIndex(where: { $0.id == listID }) else { return }
        lists[i].items.removeAll { $0.id == entryID }
    }

    @discardableResult
    mutating func create(_ name: String) -> UUID? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !lists.contains(where: { $0.name == n }) else { return nil }
        let l = VODList(name: n)
        lists.append(l)
        return l.id
    }

    mutating func rename(_ id: UUID, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = lists.firstIndex(where: { $0.id == id }), !lists[i].builtin,
              !lists.contains(where: { $0.name == n && $0.id != id }) else { return }
        lists[i].name = n
    }

    mutating func delete(_ id: UUID) { lists.removeAll { $0.id == id && !$0.builtin } }

    /// 合并导入的片单（恢复备份）：同名片单合并条目，按影片去重
    mutating func merge(_ other: VODListsData) {
        for l in other.lists {
            if let i = lists.firstIndex(where: { ($0.builtin && $0.kind == l.kind) || (!$0.builtin && !l.builtin && $0.name == l.name) }) {
                for e in l.items where !lists[i].items.contains(where: { $0.id == e.id }) { lists[i].items.append(e) }
            } else {
                lists.append(l)
            }
        }
        ensureBuiltins()
    }

    func encoded() -> Data? { try? JSONEncoder().encode(self) }
    static func decode(_ d: Data) -> VODListsData? {
        guard var v = try? JSONDecoder().decode(VODListsData.self, from: d) else { return nil }
        v.ensureBuiltins()
        return v
    }
}

// MARK: - 搜索历史

struct SearchHistory: Equatable {
    var items: [String] = []
    static let limit = 20

    mutating func add(_ q: String) {
        let k = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        items.removeAll { $0.caseInsensitiveCompare(k) == .orderedSame }
        items.insert(k, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
    }
    mutating func remove(_ q: String) { items.removeAll { $0 == q } }
    mutating func clear() { items = [] }

    static func load(_ key: String, defaults d: UserDefaults = .standard) -> SearchHistory {
        SearchHistory(items: d.stringArray(forKey: key) ?? [])
    }
    func save(_ key: String, defaults d: UserDefaults = .standard) { d.set(items, forKey: key) }
}

// MARK: - 直播暂停续看（本机缓存 HLS 片段）

/// 直播 HLS 播放列表（媒体列表）的解析结果
struct LiveHLSPlaylist: Equatable {
    struct Segment: Equatable {
        var seq: Int
        var url: String
        var duration: Double
        var discontinuity = false
        /// 这一段适用的 #EXT-X-KEY（地址已改成绝对地址）
        var keyLine: String?
        /// 这一段适用的 #EXT-X-MAP（fMP4 初始化段，绝对地址）
        var mapURL: String?
    }
    var target: Double = 6
    var mediaSequence = 0
    var segments: [Segment] = []
    var ended = false
    /// 这是主列表（多码率），variants 是子列表（带宽，地址）
    var variants: [(bandwidth: Int, height: Int, url: String)] = []

    static func == (a: LiveHLSPlaylist, b: LiveHLSPlaylist) -> Bool {
        a.target == b.target && a.mediaSequence == b.mediaSequence && a.segments == b.segments && a.ended == b.ended && a.variants.count == b.variants.count
    }

    static func resolve(_ s: String, base: URL) -> String {
        if s.lowercased().hasPrefix("http://") || s.lowercased().hasPrefix("https://") { return s }
        return URL(string: s, relativeTo: base)?.absoluteURL.absoluteString ?? s
    }

    /// 属性：KEY=VALUE,KEY="VALUE"
    static func attr(_ line: String, _ name: String) -> String? {
        guard let r = line.range(of: name + "=") else { return nil }
        var rest = line[r.upperBound...]
        if rest.first == "\"" {
            rest = rest.dropFirst()
            guard let e = rest.firstIndex(of: "\"") else { return String(rest) }
            return String(rest[..<e])
        }
        if let e = rest.firstIndex(of: ",") { return String(rest[..<e]) }
        return String(rest)
    }

    static func parse(_ text: String, base: URL) -> LiveHLSPlaylist {
        var p = LiveHLSPlaylist()
        var dur: Double?
        var disc = false
        var key: String?
        var map: String?
        var seq = 0
        var seqSet = false
        var pendingVariant: (Int, Int)?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let bw = Int(attr(line, "BANDWIDTH") ?? "") ?? 0
                let res = attr(line, "RESOLUTION") ?? ""
                let h = Int(res.split(separator: "x").last.map(String.init) ?? "") ?? 0
                pendingVariant = (bw, h)
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                p.target = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 6
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                p.mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
                seq = p.mediaSequence
                seqSet = true
            } else if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? ""
                dur = Double(v.trimmingCharacters(in: .whitespaces))
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                disc = true
            } else if line.hasPrefix("#EXT-X-KEY:") {
                if attr(line, "METHOD") == "NONE" { key = nil } else if let u = attr(line, "URI") {
                    key = line.replacingOccurrences(of: "URI=\"" + u + "\"", with: "URI=\"" + resolve(u, base: base) + "\"")
                } else { key = line }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                map = attr(line, "URI").map { resolve($0, base: base) }
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                p.ended = true
            } else if !line.hasPrefix("#") {
                if let v = pendingVariant {
                    p.variants.append((v.0, v.1, resolve(line, base: base)))
                    pendingVariant = nil
                } else {
                    _ = seqSet
                    p.segments.append(Segment(seq: seq, url: resolve(line, base: base), duration: dur ?? p.target,
                                              discontinuity: disc, keyLine: key, mapURL: map))
                    seq += 1
                    dur = nil
                    disc = false
                }
            }
        }
        return p
    }

    /// 多码率：按分辨率上限选最高一档（没有上限 = 最高；都超上限 = 最低）
    func pickVariant(maxHeight: Int) -> String? {
        guard !variants.isEmpty else { return nil }
        let sorted = variants.sorted { $0.bandwidth < $1.bandwidth }
        if maxHeight > 0 {
            let ok = sorted.filter { $0.height == 0 || $0.height <= maxHeight }
            return (ok.last ?? sorted.first)?.url
        }
        return sorted.last?.url
    }
}

/// 本机续看列表：已下载的片段（本机文件），按顺序写成 EVENT 列表（没有 ENDLIST：播放器播到尾会继续刷新等新片段）
enum LiveTimeshiftPlaylist {
    struct Local: Equatable {
        var seq: Int
        var file: String        // 文件名（和列表在同一个目录）
        var duration: Double
        var discontinuity: Bool
        var keyLine: String?
        var mapFile: String?
    }

    static func build(_ segs: [Local], target: Double, ended: Bool = false) -> String {
        var out = ["#EXTM3U", "#EXT-X-VERSION:6", "#EXT-X-PLAYLIST-TYPE:EVENT",
                   "#EXT-X-TARGETDURATION:\(Int(max(target, segs.map(\.duration).max() ?? 0).rounded(.up)))",
                   "#EXT-X-MEDIA-SEQUENCE:\(segs.first?.seq ?? 0)"]
        var lastKey: String?
        var lastMap: String?
        for s in segs {
            if s.discontinuity { out.append("#EXT-X-DISCONTINUITY") }
            if s.keyLine != lastKey {
                out.append(s.keyLine ?? "#EXT-X-KEY:METHOD=NONE")
                lastKey = s.keyLine
            }
            if let m = s.mapFile, m != lastMap {
                out.append("#EXT-X-MAP:URI=\"\(m)\"")
                lastMap = m
            }
            out.append("#EXTINF:" + String(format: "%.3f", s.duration) + ",")
            out.append(s.file)
        }
        if ended { out.append("#EXT-X-ENDLIST") }
        return out.joined(separator: "\n") + "\n"
    }

    /// 超过上限（总字节 / 总时长）时从最早的片段开始丢；返回要删的片段
    static func trim(_ segs: [Local], sizes: [Int: Int], maxBytes: Int, maxSeconds: Double, keepFrom: Int? = nil) -> (keep: [Local], drop: [Local]) {
        var keep = segs
        var drop: [Local] = []
        func bytes() -> Int { keep.reduce(0) { $0 + (sizes[$1.seq] ?? 0) } }
        func secs() -> Double { keep.reduce(0) { $0 + $1.duration } }
        while keep.count > 2, bytes() > maxBytes || secs() > maxSeconds {
            if let k = keepFrom, keep[0].seq >= k { break }   // 正在播的位置之前的才删
            drop.append(keep.removeFirst())
        }
        return (keep, drop)
    }

    /// 从本机列表的第几秒开始播：返回从哪个片段开始（往回拖 / 往前拖时重写列表用）
    static func index(at seconds: Double, in segs: [Local]) -> Int {
        var t = 0.0
        for (i, s) in segs.enumerated() {
            if t + s.duration > seconds { return i }
            t += s.duration
        }
        return max(segs.count - 1, 0)
    }
}
