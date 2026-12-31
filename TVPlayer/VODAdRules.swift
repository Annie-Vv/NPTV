import Foundation

// 影视插播广告识别（只读播放列表文字，不下载视频、不做本地代理）。
// 和 TVBox / FongMi 影视（OK影视）一样分两层：
// 1. 规则：配置里的 "rules" 字段格式 {"name","hosts":[…],"regex":[…]}。地址的主机名包含 hosts 里任意一项时，
//    用 regex 在 m3u8 原文里匹配，匹配到的片段就是广告（FongMi 是把匹配到的文字从 m3u8 里删掉再交给播放器；
//    NPTV 不做本地代理，所以把这些片段换算成时间段，播放到时跳过去）。内置一份常见资源站规则，
//    导入 TVBox 配置时会把配置里的 rules 也存下来（优先用）。
// 2. 规则没覆盖到时的通用判断（OneFilm 等 FongMi 分支的做法：看片段地址规律）：
//    DISCONTINUITY 隔开的短段（≤ 60 秒），满足其一就算广告——
//    来自不同主机 / 目录、片段文件名格式和正片不同、正片编号在它前后是连着的（说明它是插进来的）、
//    同一部片里出现多次一模一样的时长序列。
// 2.6.1：同一组片段地址在列表里重复出现（同一条赞助广告插了几次）也算广告；识别结果不再播到时 seek，
// 而是把这些片段从列表里删掉再交给播放器（VODAdClean，无缝）。
// 安全线：单段最长 120 秒（规则）/ 90 秒（不同主机、目录）/ 60 秒（其他通用判断），合计不超过全片 20%，超过就不跳，免得误跳正片。

/// 一条广告规则（和 TVBox 配置 rules 同格式）
struct VODAdRule: Codable, Equatable, Sendable {
    var name: String
    var hosts: [String]
    var regex: [String]
}

/// 播放列表里的一个片段（带它在原文里的位置，用来对应正则匹配结果）
struct VODPlaylistSeg: Sendable {
    var url: URL
    var dur: Double
    /// EXTINF 的原始时长文字（规则里写的是原文，例如 6.666667）
    var durText: String
    /// 前面有 #EXT-X-DISCONTINUITY
    var disc: Bool
    /// 片段地址这一行在原文里的位置（UTF-16）
    var uri: NSRange
}

enum VODAdRules {
    // MARK: 内置规则（各家 TVBox 配置里常年在用的资源站规则汇总；时长会随资源站调整，通用判断兜底）

    static let builtIn: [VODAdRule] = [
        VODAdRule(name: "非凡", hosts: ["ffzy", "vip.ffzy", "hd.ffzy"], regex: [
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:6.666667,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:6.433333,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:7.400000,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXTINF.*?\s+.*?1171(057).*?\.ts\s+"#,
            #"#EXTINF.*?\s+.*?1170(20|32).*?\.ts\s+"#,
            #"#EXTINF.*?\s+.*?116977.*?\.ts\s+"#,
            #"#EXTINF.*?\s+.*?1o.*?\.ts\s+"#,
            "25.0666", "20.52",
        ]),
        VODAdRule(name: "量子", hosts: ["lz", "vip.lz", "hd.lz", "cdnlz"], regex: [
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:7.166667,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:6.433333,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXTINF:18.5333,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            "18.5333",
            #"#EXTINF.*?\s+.*?1o.*?\.ts\s+"#,
        ]),
        VODAdRule(name: "暴风", hosts: ["bfzy", "bfzycdn"], regex: [
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:3,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXTINF.*?\s+.*?1o.*?\.ts\s+"#,
        ]),
        VODAdRule(name: "索尼", hosts: ["suonizy", "snzycdn"], regex: [
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:8.333333,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:7.680000,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXTINF.*?\s+.*?1o.*?\.ts\s+"#,
        ]),
        VODAdRule(name: "极速", hosts: ["vip.js", "hd.js"], regex: [
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:15,[\s\S]*?#EXT-X-DISCONTINUITY"#,
        ]),
        VODAdRule(name: "蜗牛", hosts: ["vip.123pan.cn", "rescdn.wuxivlog.cn"], regex: [
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:20.840000,[\s\S]*?#EXT-X-DISCONTINUITY"#,
            #"#EXT-X-DISCONTINUITY\r*\n*#EXTINF:10.120000,[\s\S]*?#EXT-X-DISCONTINUITY"#,
        ]),
    ]

    // MARK: 导入的规则（TVBox 配置里的 rules，存在本机）

    private static let key = "vodAdRules"

    static var imported: [VODAdRule] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let r = try? JSONDecoder().decode([VODAdRule].self, from: d) else { return [] }
        return r
    }

    /// 从 TVBox 配置的 rules 数组里取出去广告规则（有 hosts/host 和 regex 的；只有 rule 字段的是嗅探规则，不是去广告，跳过）
    static func fromConfig(_ arr: [[String: Any]]) -> [VODAdRule] {
        var out: [VODAdRule] = []
        for o in arr {
            var hosts = (o["hosts"] as? [Any])?.compactMap { $0 as? String } ?? []
            if let h = o["host"] as? String { hosts.append(h) }
            hosts = hosts.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
            let regex = ((o["regex"] as? [Any])?.compactMap { $0 as? String } ?? []).filter { valid($0) }
            guard !hosts.isEmpty, !regex.isEmpty else { continue }
            // 磁力 / 代理一类规则不是 m3u8 广告规则
            if hosts.contains("magnet") { continue }
            let name = (o["name"] as? String).map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            out.append(VODAdRule(name: name.isEmpty ? hosts[0] : name, hosts: hosts, regex: regex))
        }
        return out
    }

    /// 存下导入的规则（同名同主机的替换成新的）。返回存下的条数
    @discardableResult
    static func store(_ rs: [VODAdRule]) -> Int {
        guard !rs.isEmpty else { return 0 }
        var all = imported
        for r in rs {
            all.removeAll { $0.name == r.name && Set($0.hosts) == Set(r.hosts) }
            all.append(r)
        }
        if all.count > 200 { all = Array(all.suffix(200)) }
        if let d = try? JSONEncoder().encode(all) { UserDefaults.standard.set(d, forKey: key) }
        VODLog.i("去广告", "从配置导入 \(rs.count) 条去广告规则（共 \(all.count) 条）")
        return rs.count
    }

    /// 适用于这些主机名的规则（导入的优先，其次内置）
    static func rules(for hosts: [String]) -> [VODAdRule] {
        let hs = hosts.map { $0.lowercased() }.filter { !$0.isEmpty }
        guard !hs.isEmpty else { return [] }
        return (imported + builtIn).filter { r in r.hosts.contains { h in hs.contains { $0.contains(h) } } }
    }

    // MARK: 正则

    private static let lock = NSLock()
    private static var compiled: [String: NSRegularExpression] = [:]
    private static var broken = Set<String>()

    /// 纯数字规则（例如 "18.5333"）：老配置的写法，指“EXTINF 时长是这个数的那一段”
    static func isPlainNumber(_ p: String) -> Bool {
        !p.isEmpty && p.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") } && p.first != "."
    }

    static func valid(_ p: String) -> Bool { isPlainNumber(p) || regex(p) != nil }

    static func regex(_ p: String) -> NSRegularExpression? {
        lock.lock()
        defer { lock.unlock() }
        if let r = compiled[p] { return r }
        if broken.contains(p) { return nil }
        guard let r = try? NSRegularExpression(pattern: p, options: []) else { broken.insert(p); return nil }
        compiled[p] = r
        return r
    }

    // MARK: 识别

    struct Result {
        var ads: [VODAdRange]
        var lines: [String]
    }

    /// 片段文件名（不含扩展名）
    static func stem(_ u: URL) -> String {
        let n = u.lastPathComponent
        let s = (n as NSString).deletingPathExtension
        return s.isEmpty ? n : s
    }

    /// 文件名拆成（前缀，末尾编号）
    static func splitNumber(_ s: String) -> (prefix: String, num: Int?) {
        var digits = ""
        for ch in s.reversed() {
            if ch.isASCII && ch.isNumber { digits.insert(ch, at: digits.startIndex) } else { break }
        }
        guard !digits.isEmpty, digits.count <= 18 else { return (s, nil) }
        return (String(s.dropLast(digits.count)), Int(digits))
    }

    /// 文件名格式：长哈希 → H长度；末尾带编号 → N:前缀（前缀里的数字统一成 0）；其他 → S长度
    static func shape(_ s: String) -> String {
        let hex = s.count >= 16 && s.allSatisfy { $0.isHexDigit } && s.contains { $0.isLetter }
        if hex { return "H\(s.count)" }
        let (p, n) = splitNumber(s)
        if n != nil { return "N:" + String(p.map { $0.isNumber ? "0" : $0 }) }
        return "S\(s.count)"
    }

    /// 测试用：指定广告域名（nil = 读 UserDefaults "vodAdHosts"）
    static var configAdHosts: [String]?

    private static func host(_ u: URL) -> String { (u.host ?? "").lowercased() }
    private static func dir(_ u: URL) -> String { host(u) + u.deletingLastPathComponent().path }

    /// 识别插播广告。text：子列表原文；hosts：播放地址 / 子列表 / 片段的主机名（用来选规则）
    static func detect(_ text: String, segs: [VODPlaylistSeg], hosts: [String]) -> Result {
        var lines: [String] = []
        guard segs.count > 2 else { return Result(ads: [], lines: []) }
        let total = segs.reduce(0.0) { $0 + $1.dur }
        guard total > 0 else { return Result(ads: [], lines: []) }
        var starts: [Double] = []
        var x = 0.0
        for g in segs { starts.append(x); x += g.dur }
        func span(_ r: Range<Int>) -> Double { segs[r].reduce(0.0) { $0 + $1.dur } }

        // DISCONTINUITY 分段
        var blocks: [Range<Int>] = []
        var s0 = 0
        for i in segs.indices where i > 0 && segs[i].disc {
            blocks.append(s0..<i)
            s0 = i
        }
        blocks.append(s0..<segs.count)
        if blocks.count > 1 {
            let shown = blocks.prefix(12).enumerated().map { (k, r) -> String in
                "#\(k + 1) \(VODHLS.clock(starts[r.lowerBound])) +\(Int(span(r).rounded()))s \(r.count)片 \(String(stem(segs[r.lowerBound].url).prefix(24)))"
            }
            lines.append("分段 \(blocks.count) 段（DISCONTINUITY）：" + shown.joined(separator: "；") + (blocks.count > 12 ? "；…" : ""))
        } else {
            lines.append("没有 DISCONTINUITY 分段")
        }

        var marked = [String?](repeating: nil, count: segs.count)

        // 0. 2.5.0：导入配置里的 "ads" 广告域名（TVBox 是拦截这些域名的请求；这里把来自这些域名的片段当插播广告跳过）
        let adHosts = configAdHosts ?? VODAdHosts.configured
        if !adHosts.isEmpty {
            var hit = Set<Int>()
            for i in segs.indices where VODAdHosts.match(host(segs[i].url), adHosts) { hit.insert(i) }
            // 整片都来自这些域名（配置写了正片的 CDN）：不当广告
            if !hit.isEmpty, hit.reduce(0.0, { $0 + segs[$1].dur }) < total * 0.5 {
                for run in runs(hit) {
                    let d = span(run)
                    if d > 120 { lines.append("广告域名匹配到 \(Int(d.rounded())) 秒（\(VODHLS.clock(starts[run.lowerBound]))），太长，不当广告"); continue }
                    for i in run where marked[i] == nil { marked[i] = "配置广告域名" }
                }
            } else if !hit.isEmpty {
                lines.append("配置的广告域名覆盖了大半个片子，不当广告")
            }
        }

        // 1. 规则
        let rs = rules(for: hosts)
        if !rs.isEmpty {
            let ns = text as NSString
            let full = NSRange(location: 0, length: ns.length)
            for r in rs {
                for p in r.regex {
                    var hit: [Int] = []
                    if isPlainNumber(p) {
                        for b in blocks where segs[b].contains(where: { $0.durText.hasPrefix(p) }) { hit += Array(b) }
                    } else if let re = regex(p) {
                        let ms = re.matches(in: text, options: [], range: full)
                        guard !ms.isEmpty else { continue }
                        var k = 0
                        for m in ms {
                            let lo = m.range.location, hi = m.range.location + m.range.length
                            while k < segs.count, segs[k].uri.location < lo { k += 1 }
                            var j = k
                            while j < segs.count, segs[j].uri.location < hi { hit.append(j); j += 1 }
                        }
                    }
                    guard !hit.isEmpty else { continue }
                    // 匹配到的连续片段：太长的不算（规则过期、误中正片）
                    for run in runs(Set(hit)) {
                        let d = span(run)
                        if d > 120 || d >= total * 0.2 {
                            lines.append("规则「\(r.name)」匹配到 \(Int(d.rounded())) 秒（\(VODHLS.clock(starts[run.lowerBound]))），太长，不当广告")
                            continue
                        }
                        for i in run where marked[i] == nil { marked[i] = "规则「\(r.name)」" }
                    }
                }
            }
        }

        // 2. 通用判断（只看 DISCONTINUITY 隔开的短段）
        if blocks.count > 1 {
            let longest = blocks.max { span($0) < span($1) }
            var hostDur: [String: Double] = [:], dirDur: [String: Double] = [:], shapeDur: [String: Double] = [:]
            var durCount: [String: Int] = [:]
            for g in segs {
                hostDur[host(g.url), default: 0] += g.dur
                dirDur[dir(g.url), default: 0] += g.dur
                shapeDur[shape(stem(g.url)), default: 0] += g.dur
                durCount[String(format: "%.2f", g.dur), default: 0] += 1
            }
            let mh = hostDur.max { $0.value < $1.value }
            let md = dirDur.max { $0.value < $1.value }
            let ms = shapeDur.max { $0.value < $1.value }
            let modeDur = durCount.max { $0.value < $1.value }?.key
            // 2.6.1：同一个片段地址在列表里出现不止一次（正片片段不会重复）。2026-12 取样：ikun / 魔都等资源站
            // 把同一条 6 片 17.6 秒的棋牌赞助广告（另一台主机、另一个日期目录、KEY 改 NONE、DISCONTINUITY 包夹）
            // 插在片头、片中、片尾好几次，每次都是同一组地址
            var urlCount: [String: Int] = [:]
            for g in segs { urlCount[g.url.absoluteString, default: 0] += 1 }
            func repeatedBlock(_ b: Range<Int>) -> Bool {
                segs[b].allSatisfy { (urlCount[$0.url.absoluteString] ?? 0) >= 2 }
            }
            let hostRule = (mh?.value ?? 0) >= total * 0.8
            let dirRule = (md?.value ?? 0) >= total * 0.8
            let shapeRule = (ms?.value ?? 0) >= total * 0.7
            // 2.6.4：紧跟第一段之后的正片是不是“从头开始编号”（片头赞助段的判断用）：
            // 后一段前两个片段同前缀且编号连续（比如 0001、0002），说明赞助段后面就是正片开头。
            func nextBlockNumbered(_ b: Range<Int>) -> Bool {
                guard b.count >= 2 else { return false }
                let a = splitNumber(stem(segs[b.lowerBound].url))
                let c = splitNumber(stem(segs[b.lowerBound + 1].url))
                guard let na = a.num, let nc = c.num, a.prefix == c.prefix, nc - na == 1 else { return false }
                return true
            }
            var cands: [Range<Int>] = []
            for b in blocks where b != longest {
                let d = span(b)
                // 不同主机 / 目录：和 1.8.x 一样最长 90 秒；其他特征更弱，最长 60 秒
                guard d > 0, d < 90, d < total * 0.2 else { continue }
                if b.allSatisfy({ marked[$0] != nil }) { continue }
                let k = blocks.firstIndex(of: b) ?? -1
                var why: String?
                if repeatedBlock(b) { why = "同一组片段重复插入" }
                else if hostRule, let h = mh?.key, segs[b].allSatisfy({ host($0.url) != h }) { why = "不同主机" }
                else if dirRule, let dk = md?.key, segs[b].allSatisfy({ dir($0.url) != dk }) { why = "不同目录" }
                else if d > 60 { continue }
                // 2.6.4：片头赞助段（通用判断，不只针对一家源）——列表开头第一段、≤30 秒、
                // 后面紧跟一段 120 秒以上的正片且正片从头连续编号（比如 0001、0002），
                // 而赞助段里没有任何一片是“紧挨着正片开头的前一片”（同前缀且编号小 1）。
                // 也就是说：赞助段的编号接不上正片开头，证明它不是正片自己的开头。
                // 不同主机/目录的已经在上面被“不同主机/不同目录”认走了，这里补的是同主机同目录、
                // 只靠编号断档才能认出来的情况。烧在正片画面里的赞助字（比如压在片头画面上的
                // “某某.com 赞助发布”）不是独立片段，走不到这里，删片段去不掉（设置页里写明了）。
                else if k == 0, d <= 30, b.count <= 12, blocks.count > 1, span(blocks[1]) >= 120,
                        nextBlockNumbered(blocks[1]) {
                    let m0 = splitNumber(stem(segs[blocks[1].lowerBound].url))
                    let continues = m0.num != nil && segs[b].contains {
                        let q = splitNumber(stem($0.url))
                        return q.prefix == m0.prefix && q.num != nil && q.num! < m0.num!
                    }
                    if !continues { why = "片头赞助段" }
                }
                else if d <= 45, b.count <= 12, k > 0, k < blocks.count - 1,
                        span(blocks[k - 1]) >= 120, span(blocks[k + 1]) >= 120 {
                    // 夹在两段长正片中间的短段（非凡 / 量子等资源站插播广告的结构；各家文件名都是随机哈希、
                    // 时长也常换，按结构认最稳）。片头（第一段）和片尾（最后一段）不算，避免跳掉片头片尾
                    why = "夹在正片中间的短段"
                }
                else if shapeRule, let sk = ms?.key, segs[b].allSatisfy({ shape(stem($0.url)) != sk }) { why = "文件名格式和正片不同" }
                else if b.lowerBound > 0, b.upperBound < segs.count {
                    let before = splitNumber(stem(segs[b.lowerBound - 1].url))
                    let after = splitNumber(stem(segs[b.upperBound].url))
                    if let nb = before.num, let na = after.num, before.prefix == after.prefix, (1...2).contains(na - nb),
                       !segs[b].contains(where: { let q = splitNumber(stem($0.url)); return q.prefix == before.prefix && (q.num ?? -1) > nb && (q.num ?? -1) <= na }) {
                        why = "正片编号前后连续"
                    }
                }
                if let w = why {
                    for i in b where marked[i] == nil { marked[i] = w }
                } else {
                    cands.append(b)
                }
            }
            // 同一部片里多次出现一模一样的时长序列（同一条广告插了几次），而且不是正片常见的片段时长
            var sigs: [String: [Range<Int>]] = [:]
            for b in cands {
                let sig = segs[b].map { String(format: "%.2f", $0.dur) }.joined(separator: ",")
                sigs[sig, default: []].append(b)
            }
            for (sig, bs) in sigs where bs.count >= 2 {
                if let m = modeDur, sig.split(separator: ",").allSatisfy({ String($0) == m }) { continue }
                for b in bs { for i in b where marked[i] == nil { marked[i] = "重复出现的同一段" } }
            }
        }

        // 合并成时间段
        var ads: [VODAdRange] = []
        var whys: [String] = []
        var i = 0
        while i < segs.count {
            guard let w = marked[i] else { i += 1; continue }
            var j = i
            while j + 1 < segs.count, marked[j + 1] != nil { j += 1 }
            ads.append(VODAdRange(start: starts[i], end: starts[j] + segs[j].dur))
            whys.append("\(VODHLS.clock(starts[i])) +\(Int(span(i..<(j + 1)).rounded()))s \(j - i + 1)片 \(String(stem(segs[i].url).prefix(24))) · \(w)")
            i = j + 1
        }
        let sum = ads.reduce(0.0) { $0 + $1.dur }
        if sum > total * 0.2 {
            lines.append("识别出的广告合计 \(Int(sum.rounded())) 秒，超过全片 20%，可能误判，不跳过")
            return Result(ads: [], lines: lines)
        }
        if ads.isEmpty {
            lines.append("没有识别出插播广告" + (rs.isEmpty ? "（没有适用的规则，按通用判断）" : "（规则：" + rs.map { $0.name }.joined(separator: "、") + "）"))
        } else {
            lines.append("插播广告 \(ads.count) 段：" + whys.joined(separator: "；"))
        }
        return Result(ads: ads, lines: lines)
    }

    /// 下标集合 → 连续区间
    static func runs(_ s: Set<Int>) -> [Range<Int>] {
        let a = s.sorted()
        var out: [Range<Int>] = []
        var lo = -1, prev = -2
        for v in a {
            if v == prev + 1 { prev = v; continue }
            if lo >= 0 { out.append(lo..<(prev + 1)) }
            lo = v; prev = v
        }
        if lo >= 0 { out.append(lo..<(prev + 1)) }
        return out
    }
}
