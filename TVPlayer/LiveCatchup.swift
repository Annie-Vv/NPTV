import Foundation

/// 2.5.0：直播回看地址拼接（和 Kodi pvr.iptvsimple / APTV / TiviMate / DIYP 的规则一致）。
///
/// 模式：
/// - `default`：catchup-source 就是完整地址模板
/// - `append`：线路地址 + catchup-source（例如 `?playseek=${(b)yyyyMMddHHmmss}-${(e)yyyyMMddHHmmss}`）
/// - `shift` / `timeshift`：线路地址 + `?utc={start}&lutc={now}`
/// - `flussonic` / `flussonic-hls` / `flussonic-ts` / `fs`：按 Flussonic 规则改写路径
/// - `xc`：Xtream Codes 的 /timeshift/ 地址
///
/// 占位符：`${(b)FORMAT}` / `${(e)FORMAT}`（FORMAT 用 yyyyMMddHHmmss 这种写法，可带 `|UTC` / `:UTC`），
/// `{utc}` `{start}` `{utcend}` `{end}` `{timestamp}` `{lutc}` `{now}` `{duration}` `{duration:N}` `{offset:N}`，
/// `{utc:YmdHMS}` `{utcend:…}` `{lutc:…}` 这种 Kodi 格式，`{Y}{m}{d}{H}{M}{S}`（开始时间，本地时区）。
enum Catchup {
    static let defaultDays = 7

    /// 这套回看设置能不能用（append / default 需要模板）
    static func usable(_ c: CatchupInfo) -> Bool {
        switch normalizedMode(c.mode) {
        case "default", "append": return !c.source.isEmpty
        case "shift", "flussonic", "flussonic-ts", "xc": return true
        default: return false
        }
    }

    static func normalizedMode(_ m: String) -> String {
        switch m.lowercased() {
        case "default": return "default"
        case "append": return "append"
        case "shift", "timeshift": return "shift"
        case "flussonic", "flussonic-hls", "fs": return "flussonic"
        case "flussonic-ts": return "flussonic-ts"
        case "xc": return "xc"
        default: return m.lowercased()
        }
    }

    /// 某条线路的回看设置
    static func info(channel: Channel, lineURL: String) -> CatchupInfo? {
        if let c = channel.catchupByURL[lineURL], usable(c) { return c }
        if let c = channel.catchup, usable(c) { return c }
        return nil
    }

    /// 这个时间段能不能回看（开始时间在“现在 - catchup-days”之后、在现在之前）
    static func canPlay(channel: Channel, lineURL: String, start: Date, now: Date = Date()) -> Bool {
        guard let c = info(channel: channel, lineURL: lineURL) else { return false }
        let days = c.days > 0 ? c.days : defaultDays
        return start < now && start > now.addingTimeInterval(-Double(days) * 86400)
    }

    /// 拼回看地址；nil = 这个频道 / 线路不能回看，或时间超出回看范围
    static func url(channel: Channel, lineURL: String, start: Date, end: Date, now: Date = Date()) -> String? {
        guard let c = info(channel: channel, lineURL: lineURL) else { return nil }
        guard canPlay(channel: channel, lineURL: lineURL, start: start, now: now) else { return nil }
        return build(mode: c.mode, source: c.source, lineURL: lineURL, start: start, end: end, now: now)
    }

    /// 不检查时间范围的纯拼接（单元测试 / 内部用）
    static func build(mode: String, source: String, lineURL: String, start: Date, end: Date, now: Date = Date()) -> String? {
        switch normalizedMode(mode) {
        case "default":
            guard !source.isEmpty else { return nil }
            if source.lowercased().hasPrefix("http") || source.contains("://") {
                return fill(source, start: start, end: end, now: now)
            }
            // 有些源把 default 写成相对模板，按 append 处理
            return append(lineURL, fill(source, start: start, end: end, now: now))
        case "append":
            guard !source.isEmpty else { return nil }
            let s = fill(source, start: start, end: end, now: now)
            if s.lowercased().hasPrefix("http") { return s }
            return append(lineURL, s)
        case "shift":
            return append(lineURL, fill("?utc={utc}&lutc={lutc}", start: start, end: end, now: now))
        case "flussonic", "flussonic-ts":
            return flussonic(lineURL, ts: normalizedMode(mode) == "flussonic-ts", start: start, end: end, now: now)
        case "xc":
            return xtream(lineURL, start: start, end: end, now: now)
        default:
            return nil
        }
    }

    /// 线路地址后面接模板：模板以 ? 开头而地址已经有 ? 时换成 &
    static func append(_ base: String, _ tail: String) -> String {
        guard !tail.isEmpty else { return base }
        let hasQuery = base.contains("?")
        if tail.hasPrefix("?") {
            return base + (hasQuery ? "&" + tail.dropFirst() : tail)
        }
        if tail.hasPrefix("&") {
            return base + (hasQuery ? tail : "?" + tail.dropFirst())
        }
        if tail.hasPrefix("/") { return base + tail }
        // 例如 "playseek=..."：补 ? 或 &
        if tail.contains("=") { return base + (hasQuery ? "&" : "?") + tail }
        return base + tail
    }

    // MARK: Flussonic / Xtream

    private static func flussonic(_ url: String, ts: Bool, start: Date, end: Date, now: Date) -> String? {
        let pattern = #"^(https?://[^/]+)/(.*)/([^/]*)(mpegts|\.m3u8)(\?.+=.+)?$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) else { return nil }
        func g(_ i: Int) -> String {
            guard let r = Range(m.range(at: i), in: url) else { return "" }
            return String(url[r])
        }
        let host = g(1), path = g(2), file = g(3), kind = g(4), query = g(5)
        let st = Int(start.timeIntervalSince1970)
        let dur = max(Int(end.timeIntervalSince(start)), 0)
        if kind == "mpegts" || ts {
            return "\(host)/\(path)/timeshift_abs-\(st).ts\(query)"
        }
        let base = file.isEmpty ? "index" : file
        return "\(host)/\(path)/\(base)-\(st)-\(dur).m3u8\(query)"
    }

    private static func xtream(_ url: String, start: Date, end: Date, now: Date) -> String? {
        let pattern = #"^(https?://[^/]+)/(?:live/)?([^/]+)/([^/]+)/([^/.]+)(\.m3u8?|\.ts)?$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) else { return nil }
        func g(_ i: Int) -> String {
            guard let r = Range(m.range(at: i), in: url) else { return "" }
            return String(url[r])
        }
        let ext = g(5).isEmpty ? ".ts" : g(5)
        let minutes = max(Int(end.timeIntervalSince(start) / 60), 1)
        let f = formatter("yyyy-MM-dd:HH-mm", utc: false)
        return "\(g(1))/timeshift/\(g(2))/\(g(3))/\(minutes)/\(f.string(from: start))/\(g(4))\(ext)"
    }

    // MARK: 占位符

    /// 替换模板里的所有占位符
    static func fill(_ template: String, start: Date, end: Date, now: Date = Date()) -> String {
        var s = template
        // ${(b)FORMAT} / ${(e)FORMAT}
        if let re = try? NSRegularExpression(pattern: #"\$\{\((b|e)\)([^}]*)\}"#) {
            s = replace(re, in: s) { groups in
                let which = groups[1]
                var fmt = groups[2]
                var utc = false
                for suf in ["|UTC", ":UTC", "|utc", ":utc"] where fmt.hasSuffix(suf) {
                    fmt = String(fmt.dropLast(suf.count)); utc = true
                }
                if fmt.isEmpty { fmt = "yyyyMMddHHmmss" }
                let d = which == "b" ? start : end
                if fmt == "timestamp" { return "\(Int(d.timeIntervalSince1970))" }
                return formatter(fmt, utc: utc).string(from: d)
            }
        }
        // {name} / ${name} / {name:arg}
        if let re = try? NSRegularExpression(pattern: #"\$?\{([A-Za-z]+)(?::([^}]*))?\}"#) {
            s = replace(re, in: s) { groups in
                let name = groups[1]
                let arg = groups[2]
                let st = Int(start.timeIntervalSince1970)
                let en = Int(end.timeIntervalSince1970)
                let nw = Int(now.timeIntervalSince1970)
                let dur = max(en - st, 0)
                switch name {
                case "utc", "start":
                    return arg.isEmpty ? "\(st)" : formatter(kodiFormat(arg), utc: true).string(from: start)
                case "utcend", "end":
                    return arg.isEmpty ? "\(en)" : formatter(kodiFormat(arg), utc: true).string(from: end)
                case "lutc", "now", "timestamp":
                    return arg.isEmpty ? "\(nw)" : formatter(kodiFormat(arg), utc: true).string(from: now)
                case "duration":
                    if let div = Int(arg), div > 0 { return "\(dur / div)" }
                    return "\(dur)"
                case "offset":
                    let off = max(nw - st, 0)
                    if let div = Int(arg), div > 0 { return "\(off / div)" }
                    return "\(off)"
                case "Y": return formatter("yyyy", utc: false).string(from: start)
                case "m": return formatter("MM", utc: false).string(from: start)
                case "d": return formatter("dd", utc: false).string(from: start)
                case "H": return formatter("HH", utc: false).string(from: start)
                case "M": return formatter("mm", utc: false).string(from: start)
                case "S": return formatter("ss", utc: false).string(from: start)
                default: return nil
                }
            }
        }
        return s
    }

    /// Kodi 的 `YmdHMS` 格式字母 → DateFormatter 格式
    static func kodiFormat(_ f: String) -> String {
        var out = ""
        for ch in f {
            switch ch {
            case "Y": out += "yyyy"
            case "m": out += "MM"
            case "d": out += "dd"
            case "H": out += "HH"
            case "M": out += "mm"
            case "S": out += "ss"
            case "a", "A", "b", "B", "p", "y":
                out += "'\(ch)'"
            default:
                if ch.isLetter { out += "'\(ch)'" } else { out.append(ch) }
            }
        }
        return out
    }

    private static let fmtLock = NSLock()
    private static var fmtCache: [String: DateFormatter] = [:]

    static func formatter(_ format: String, utc: Bool) -> DateFormatter {
        let key = (utc ? "U|" : "L|") + format
        fmtLock.lock(); defer { fmtLock.unlock() }
        if let f = fmtCache[key] { return f }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = utc ? TimeZone(identifier: "UTC") : TimeZone.current
        f.dateFormat = format
        fmtCache[key] = f
        return f
    }

    /// 正则替换：closure 返回 nil 表示保留原文
    private static func replace(_ re: NSRegularExpression, in s: String, _ f: ([String]) -> String?) -> String {
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            var groups: [String] = []
            for i in 0..<m.numberOfRanges {
                let r = m.range(at: i)
                groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            out += f(groups) ?? groups[0]
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }
}
