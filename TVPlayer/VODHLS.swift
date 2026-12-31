import Foundation

// 影视 HLS 预解析（不做本地代理、不下载视频、不解密）。
// 播放器始终直接播远程地址，这里只取几 KB 的播放列表文字：
// - 主列表：选好画质最高（或不超过分辨率上限）的子列表，播放器直接播子列表，省掉一次主列表往返；
//   主列表带独立音轨（EXT-X-MEDIA AUDIO）时仍播主列表，免得没声音；
// - 子列表：算出插播广告的时间段（TVBox / FongMi 式 rules 规则 + 通用判断，见 VODAdRules），播放时跳过；
// - 主列表 / 子列表返回 403、网页、JSON、TLS 错误 → 判定“不可用”，交给自动换线路；超时等无法确认 → 照常播原地址。
// 结果缓存 10 分钟（打开详情页、换线路、看到 80% 时预先解析，点播放时直接用）。

/// 插播广告时间段（秒，按原播放列表的时间轴）
struct VODAdRange: Equatable, Sendable {
    var start: Double
    var end: Double
    var dur: Double { end - start }
}

/// 子列表里的一个片段（只记地址和时长，用来测速）
struct VODHLSSeg: Sendable {
    var url: URL
    var dur: Double
}

/// 预解析结果
struct VODHLSPlan: Sendable {
    /// 交给播放器的地址（选好画质的子列表，或原地址）
    var playURL: String
    /// 插播广告时间段
    var ads: [VODAdRange]
    /// 子列表的片段（拿不到时为空）
    var segs: [VODHLSSeg]
    /// 预解析用时（毫秒）
    var ms: Int
    /// 2.6.1 删掉广告片段后的播放列表（识别到广告、且播的就是这个子列表时才有；没有时按原来的方式播）
    var clean: VODCleanList? = nil

    /// 第 t 秒所在的片段地址
    func segment(at t: Double) -> URL? {
        guard !segs.isEmpty else { return nil }
        var x = 0.0
        for g in segs {
            if x + g.dur > t { return g.url }
            x += g.dur
        }
        return segs.last?.url
    }
}

enum VODHLSResult: Sendable {
    case ok(VODHLSPlan)
    /// 明确不可用（原因）
    case bad(String)
    /// 无法确认（超时等）：直接播原地址
    case passthrough(String)
}

final class VODHLS: @unchecked Sendable {
    static let shared = VODHLS()

    /// 设置：自动跳过插播广告（默认开）
    static var skipAds: Bool { UserDefaults.standard.object(forKey: "vodSkipAds") as? Bool ?? true }

    /// 和系统播放器一样的 UA
    static let ua = "AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)"

    /// http(s) 的 m3u8
    static func isHLS(_ s: String) -> Bool {
        guard let u = URL(string: s), let sc = u.scheme?.lowercased(), sc == "http" || sc == "https" else { return false }
        return s.lowercased().contains("m3u8")
    }

    /// 全局分辨率上限（设置 › 分辨率），-1 = 最高
    static func maxHeight() -> Int {
        MaxRes(rawValue: UserDefaults.standard.string(forKey: "maxRes") ?? "")?.height ?? -1
    }

    private let lock = NSLock()
    private var cache: [String: (at: Date, ttl: TimeInterval, r: VODHLSResult)] = [:]
    private var inflight: [String: Task<VODHLSResult, Never>] = [:]
    private let net: URLSession

    private init() {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        c.timeoutIntervalForResource = 12
        c.httpMaximumConnectionsPerHost = 4
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        net = URLSession(configuration: c)
    }

    private func withLock<T>(_ f: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return f()
    }

    private func key(_ src: String, _ headers: [String: String]) -> String {
        src + "|\(Self.maxHeight())|" + headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
    }

    // MARK: 对外接口

    /// 已经预解析好的结果（没有 / 过期返回 nil）
    func cached(_ src: String, headers: [String: String]) -> VODHLSResult? {
        let k = key(src, headers)
        return withLock { () -> VODHLSResult? in
            guard let c = cache[k], Date().timeIntervalSince(c.at) < c.ttl else { return nil }
            return c.r
        }
    }

    /// 预解析（同一个地址同时只取一次；可用结果缓存 10 分钟，不可用 1 分钟）
    func resolve(_ src: String, headers: [String: String], label: String) async -> VODHLSResult {
        if let r = cached(src, headers: headers) { return r }
        let k = key(src, headers)
        let t: Task<VODHLSResult, Never> = withLock { () -> Task<VODHLSResult, Never> in
            if let old = inflight[k] { return old }
            let nt = Task { await self.load(src, headers: headers, label: label) }
            inflight[k] = nt
            return nt
        }
        let r = await t.value
        withLock { () -> Void in
            inflight[k] = nil
            switch r {
            case .ok: cache[k] = (at: Date(), ttl: 600, r: r)
            case .bad: cache[k] = (at: Date(), ttl: 60, r: r)
            case .passthrough: break
            }
            if cache.count > 200 {
                let now = Date()
                cache = cache.filter { now.timeIntervalSince($0.value.at) < $0.value.ttl }
            }
        }
        return r
    }

    /// 详情页 / 预热已经在取这个播放列表：最多等 timeout 秒拿它的结果（等不到返回 nil，那次预解析照常继续，不会被取消）。
    /// 起播时用：剩下几百毫秒就能拿到选好画质的子列表和广告时间段，比让内核自己再取一遍主列表更快
    func awaitInflight(_ src: String, headers: [String: String], timeout: Double) async -> VODHLSResult? {
        if let r = cached(src, headers: headers) { return r }
        let k = key(src, headers)
        guard let t = withLock({ inflight[k] }) else { return nil }
        let gate = VODOnce()
        return await withCheckedContinuation { (c: CheckedContinuation<VODHLSResult?, Never>) in
            Task {
                let r = await t.value
                if gate.fire() { c.resume(returning: r) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                if gate.fire() { c.resume(returning: nil) }
            }
        }
    }

    /// 地址不可用了：清掉缓存
    func forget(_ src: String, headers: [String: String]) {
        let k = key(src, headers)
        withLock { cache[k] = nil }
    }

    /// 测速：读片段开头 64 KB 的用时（毫秒）。失败返回 nil。只读这一点，不整片下载
    func probe(_ u: URL, headers: [String: String]) async -> Int? {
        var req = URLRequest(url: u, timeoutInterval: 4)
        for (k, v) in headers where !v.isEmpty { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(Self.ua, forHTTPHeaderField: "User-Agent") }
        req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        let t0 = Date()
        do {
            let (bytes, resp) = try await net.bytes(for: req)
            guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else { return nil }
            var n = 0
            for try await _ in bytes {
                n += 1
                if n >= 65_536 { break }
            }
            guard n > 0 else { return nil }
            return Int(Date().timeIntervalSince(t0) * 1000)
        } catch {
            return nil
        }
    }

    // MARK: 取播放列表

    private enum Fetched {
        case text(String, URL)
        case bad(String)
        case soft(String)
    }

    private func fetch(_ u: URL, headers: [String: String]) async -> (Fetched, Int) {
        var req = URLRequest(url: u, timeoutInterval: 6)
        for (k, v) in headers where !v.isEmpty { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(Self.ua, forHTTPHeaderField: "User-Agent") }
        let t0 = Date()
        do {
            let (d, r) = try await net.data(for: req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            return (Self.judge(d, r as? HTTPURLResponse, u), ms)
        } catch {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            if let e = error as? URLError {
                if VODService.isTLS(e.code) { return (.bad("TLS 错误 \(e.code.rawValue)"), ms) }
                switch e.code {
                case .cannotFindHost, .dnsLookupFailed: return (.bad("域名无法解析"), ms)
                case .cannotConnectToHost: return (.bad("连不上服务器"), ms)
                case .timedOut: return (.soft("超时"), ms)
                default: return (.soft("网络错误 \(e.code.rawValue)"), ms)
                }
            }
            return (.soft("网络错误"), ms)
        }
    }

    private static func judge(_ d: Data, _ r: HTTPURLResponse?, _ u: URL) -> Fetched {
        guard let r = r else { return .soft("没有响应") }
        guard (200..<300).contains(r.statusCode) else { return .bad("HTTP \(r.statusCode)") }
        guard !d.isEmpty else { return .bad("空内容") }
        let raw = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) ?? ""
        let t = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if t.hasPrefix("#EXTM3U") { return .text(t, r.url ?? u) }
        if t.hasPrefix("{") || t.hasPrefix("[") { return .bad("返回 JSON") }
        if t.hasPrefix("<") { return .bad("返回网页") }
        return .soft("不是 m3u8 播放列表")
    }

    private func load(_ src: String, headers: [String: String], label: String) async -> VODHLSResult {
        guard let u = URL(string: src) else { return .passthrough("地址无效") }
        let t0 = Date()
        let (f1, ms1) = await fetch(u, headers: headers)
        let text: String, base: URL
        switch f1 {
        case .bad(let why):
            VODLog.w("预解析", "\(label) 播放列表不可用（\(why)）· \(ms1) ms · \(VODLog.short(src))")
            return .bad(why)
        case .soft(let why):
            VODLog.i("预解析", "\(label) 播放列表暂时无法确认（\(why)）· \(ms1) ms，直接播原地址")
            return .passthrough(why)
        case .text(let t, let b):
            text = t
            base = b
        }
        // 媒体列表：直接播（跟随跳转后的地址，省一次跳转）
        guard text.contains("#EXT-X-STREAM-INF") else {
            let pm = Self.parseSegments(text, base: base)
            let ads = Self.findAds(text, pm, src: src, list: base, label: label)
            let cl = Self.makeClean(text, base: base, ads: ads, label: label)
            let total = Int(Date().timeIntervalSince(t0) * 1000)
            VODLog.i("预解析", "\(label) 子列表 \(ms1) ms · \(pm.segs.count) 片 · 共 \(Self.clock(pm.total))" + Self.adText(ads))
            return .ok(VODHLSPlan(playURL: base.absoluteString, ads: ads, segs: pm.segs.map { VODHLSSeg(url: $0.url, dur: $0.dur) }, ms: total, clean: cl))
        }
        // 主列表：选画质
        let m = Self.parseMaster(text, base: base)
        guard let v = Self.pick(m.variants, maxH: Self.maxHeight()) else {
            VODLog.i("预解析", "\(label) 主列表没有可选的画质 · \(ms1) ms，直接播原地址")
            return .ok(VODHLSPlan(playURL: src, ads: [], segs: [], ms: ms1))
        }
        // 有独立音轨：播主列表（播放器自己配音轨），子列表只用来算广告
        let separateAudio = !m.audioGroups.isEmpty
        let desc = (v.h > 0 ? "\(v.h)p" : "默认画质") + (v.bw > 0 ? " · \(v.bw / 1000) kbps" : "")
        let (f2, ms2) = await fetch(v.url, headers: headers)
        switch f2 {
        case .bad(let why):
            VODLog.w("预解析", "\(label) 主列表 \(ms1) ms · 选 \(desc)，子列表不可用（\(why)）· \(ms2) ms")
            return .bad(why)
        case .soft(let why):
            VODLog.i("预解析", "\(label) 主列表 \(ms1) ms · 选 \(desc)，子列表暂时无法确认（\(why)）")
            return .ok(VODHLSPlan(playURL: separateAudio ? src : v.url.absoluteString, ads: [], segs: [], ms: ms1 + ms2))
        case .text(let t2, let b2):
            if t2.contains("#EXT-X-STREAM-INF") {
                // 多层主列表：直接播选中的那一层
                return .ok(VODHLSPlan(playURL: b2.absoluteString, ads: [], segs: [], ms: ms1 + ms2))
            }
            let pm = Self.parseSegments(t2, base: b2)
            let ads = Self.findAds(t2, pm, src: src, list: b2, label: label)
            // 独立音轨时播的是主列表，改写不了子列表：仍按时间段跳过
            let cl = separateAudio ? nil : Self.makeClean(t2, base: b2, ads: ads, label: label)
            let total = Int(Date().timeIntervalSince(t0) * 1000)
            VODLog.i("预解析", "\(label) 主列表 \(ms1) ms · 选 \(desc)（共 \(m.variants.count) 档）· 子列表 \(ms2) ms · \(pm.segs.count) 片 · 共 \(Self.clock(pm.total))"
                     + (separateAudio ? " · 独立音轨，播主列表" : "") + Self.adText(ads))
            return .ok(VODHLSPlan(playURL: separateAudio ? src : b2.absoluteString, ads: ads, segs: pm.segs.map { VODHLSSeg(url: $0.url, dur: $0.dur) }, ms: total, clean: cl))
        }
    }

    /// 2.6.1 离线下载：媒体列表识别到插播广告时，返回删掉广告片段后的列表文字（片段为绝对地址），否则 nil（照原列表下载）
    static func cleanedForDownload(_ text: String, base: URL, src: String) -> (text: String, removed: Int, secs: Double)? {
        guard skipAds, !text.contains("#EXT-X-STREAM-INF") else { return nil }
        let pm = parseSegments(text, base: base)
        let ads = findAds(text, pm, src: src, list: base, label: "离线下载")
        guard let o = VODAdClean.rewrite(text, base: base, ads: ads) else { return nil }
        return (o.text, o.removed, o.removedSecs)
    }

    /// 2.6.1 无缝去广告：把广告片段从列表里删掉，写到临时目录（失败就返回 nil，照旧按时间段跳过）
    private static func makeClean(_ text: String, base: URL, ads: [VODAdRange], label: String) -> VODCleanList? {
        guard !ads.isEmpty else { return nil }
        guard let c = VODAdClean.make(text, base: base, ads: ads) else {
            VODLog.w("去广告", "\(label) 改写播放列表失败，改为播到时跳过")
            return nil
        }
        VODLog.i("去广告", "\(label) 已从列表删除 \(c.removed) 段广告共 \(Int(c.removedSecs.rounded())) 秒（无缝）· 剩 \(clock(c.total))")
        // 2.6.4：记下这次剥离（设置页“去广告”行展示数字，用户自己验证有没有效果）
        VODAdStripLast.record(removed: c.removed, secs: c.removedSecs, source: label)
        return c
    }

    private static func adText(_ ads: [VODAdRange]) -> String {
        guard !ads.isEmpty else { return "" }
        let d = ads.reduce(0.0) { $0 + $1.dur }
        return " · 插播广告 \(ads.count) 段共 \(Int(d.rounded())) 秒"
    }

    // MARK: 播放列表解析（纯函数）

    struct Variant {
        var url: URL
        var bw: Int
        var h: Int
    }

    struct MediaSeg {
        var url: URL
        var dur: Double
        var disc: Bool
    }

    /// 属性列表：KEY=VALUE,KEY="VALUE,带逗号"
    static func attrs(_ line: String) -> [String: String] {
        guard let c = line.firstIndex(of: ":") else { return [:] }
        var out: [String: String] = [:]
        var key = "", val = "", inKey = true, inQuote = false
        for ch in line[line.index(after: c)...] {
            if inKey {
                if ch == "=" { inKey = false } else if ch != "," { key.append(ch) }
            } else if ch == "\"" {
                inQuote.toggle()
            } else if ch == "," && !inQuote {
                out[key.trimmingCharacters(in: .whitespaces).uppercased()] = val
                key = ""; val = ""; inKey = true
            } else {
                val.append(ch)
            }
        }
        if !key.isEmpty { out[key.trimmingCharacters(in: .whitespaces).uppercased()] = val }
        return out
    }

    private static func resolveURL(_ s: String, base: URL) -> URL? {
        if let u = URL(string: s, relativeTo: base) { return u.absoluteURL }
        let esc = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        return URL(string: esc, relativeTo: base)?.absoluteURL
    }

    static func parseMaster(_ t: String, base: URL) -> (variants: [Variant], audioGroups: Set<String>) {
        var vs: [Variant] = []
        var groups = Set<String>()
        var pending: [String: String]?
        for raw in t.components(separatedBy: .newlines) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            if l.hasPrefix("#EXT-X-STREAM-INF") { pending = attrs(l); continue }
            if l.hasPrefix("#EXT-X-MEDIA:") {
                let a = attrs(l)
                if a["TYPE"]?.uppercased() == "AUDIO", a["URI"] != nil, let g = a["GROUP-ID"] { groups.insert(g) }
                continue
            }
            if l.hasPrefix("#") { continue }
            if let a = pending, let u = resolveURL(l, base: base) {
                let res = (a["RESOLUTION"] ?? "").lowercased()
                let h = Int(res.split(separator: "x").last ?? "") ?? 0
                vs.append(Variant(url: u, bw: Int(a["BANDWIDTH"] ?? "") ?? 0, h: h))
            }
            pending = nil
        }
        return (vs, groups)
    }

    /// 选子列表：画质优先（最高分辨率，同分辨率取最高码率）；有分辨率上限时取不超过上限的最高一档
    static func pick(_ vs: [Variant], maxH: Int) -> Variant? {
        let sorted = vs.sorted { ($0.h, $0.bw) < ($1.h, $1.bw) }
        if maxH > 0 {
            if let v = sorted.last(where: { $0.h > 0 && $0.h <= maxH }) { return v }
            if sorted.allSatisfy({ $0.h == 0 }) { return sorted.last }
            return sorted.first
        }
        return sorted.last
    }

    /// 子列表解析（片段地址、时长、DISCONTINUITY，以及每个片段地址在原文里的位置，给广告规则的正则用）
    static func parseSegments(_ t: String, base: URL) -> (segs: [VODPlaylistSeg], total: Double, endlist: Bool) {
        var segs: [VODPlaylistSeg] = []
        var dur = 0.0
        var durText = ""
        var disc = false
        var endlist = false
        var total = 0.0
        let ns = t as NSString
        let len = ns.length
        var loc = 0
        while loc < len {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: loc, length: len - loc))
            let lineEnd = nl.location == NSNotFound ? len : nl.location
            let lineRange = NSRange(location: loc, length: lineEnd - loc)
            loc = lineEnd + 1
            let l = ns.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)
            if l.isEmpty { continue }
            if l.hasPrefix("#") {
                if l.hasPrefix("#EXTINF:") {
                    let v = l.dropFirst(8).split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map { String($0) } ?? ""
                    durText = v.trimmingCharacters(in: .whitespaces)
                    dur = Double(durText) ?? 0
                } else if l.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                    // 忽略
                } else if l.hasPrefix("#EXT-X-DISCONTINUITY") {
                    disc = true
                } else if l.hasPrefix("#EXT-X-ENDLIST") {
                    endlist = true
                }
                continue
            }
            guard let u = resolveURL(l, base: base) else { dur = 0; durText = ""; disc = false; continue }
            segs.append(VODPlaylistSeg(url: u, dur: dur, durText: durText, disc: disc, uri: lineRange))
            total += dur
            dur = 0
            durText = ""
            disc = false
        }
        return (segs, total, endlist)
    }

    static func parseMedia(_ t: String, base: URL) -> (segs: [VODHLSSeg], discs: [Bool], total: Double, endlist: Bool) {
        let p = parseSegments(t, base: base)
        return (p.segs.map { VODHLSSeg(url: $0.url, dur: $0.dur) }, p.segs.map { $0.disc }, p.total, p.endlist)
    }

    /// 插播广告：规则（TVBox / FongMi 的 rules）+ 通用判断，见 VODAdRules。每次预解析都把分段和判断结果写进日志
    private static func findAds(_ text: String, _ p: (segs: [VODPlaylistSeg], total: Double, endlist: Bool),
                            src: String, list: URL, label: String) -> [VODAdRange] {
        guard p.endlist else {
            VODLog.i("去广告", "\(label) 不是完整的点播列表（没有 ENDLIST），不识别广告")
            return []
        }
        var hosts = [URL(string: src)?.host ?? "", list.host ?? ""]
        if let f = p.segs.first?.url.host { hosts.append(f) }
        let t0 = Date()
        let r = VODAdRules.detect(text, segs: p.segs, hosts: Array(Set(hosts)))
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        for l in r.lines { VODLog.i("去广告", "\(label) " + l) }
        if ms > 50 { VODLog.i("去广告", "\(label) 识别用时 \(ms) ms") }
        return r.ads
    }

    /// 时长文字（日志用）
    static func clock(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "--:--" }
        let x = Int(t)
        return x >= 3600 ? String(format: "%d:%02d:%02d", x / 3600, (x % 3600) / 60, x % 60) : String(format: "%02d:%02d", x / 60, x % 60)
    }
}

/// 只放行第一次（两个任务抢着返回结果时用）
final class VODOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func fire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

// MARK: 预热（只解析地址和播放列表文字，不下载视频）

enum VODPreload {
    /// 预先解析一集：剧集地址 → 视频地址（缓存 10 分钟）→ HLS 播放列表（选画质、算广告，缓存 10 分钟）
    @discardableResult
    static func warm(_ raw: String, parses: [VODParse], source: VODSource?, flag: String) async -> (media: VODPlayable, plan: VODHLSPlan?)? {
        let r = await VODService.resolveCached(raw, parses: parses, source: source, flag: flag)
        guard case .media(let m) = r else { return nil }
        guard VODHLS.isHLS(m.url) else { return (media: m, plan: nil) }
        switch await VODHLS.shared.resolve(m.url, headers: m.headers, label: flag) {
        case .ok(let plan):
            return (media: m, plan: plan)
        case .bad(let why):
            // 播放列表在源站 404 / 410：记下这一集在这条线路上失效（换线路时跳过，详情页标“失效”）
            if VODDead.isGone(why) {
                VODDead.shared.mark(raw, source: source, flag: flag, why: why)
                VODService.forgetResolved(raw, source: source, flag: flag)
            }
            return nil
        case .passthrough:
            return (media: m, plan: nil)
        }
    }

    /// 后台预解析（不等结果）
    static func warmInBackground(_ raw: String, parses: [VODParse], source: VODSource?, flag: String, start: Double) {
        Task.detached(priority: .utility) {
            _ = await VODPreload.warm(raw, parses: parses, source: source, flag: flag)
        }
    }
}
