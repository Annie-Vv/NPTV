import Foundation

// 2.5.0 外挂字幕解析（SRT / WebVTT / ASS·SSA），纯 Foundation，不依赖播放内核。
// - VLC / MPV 用内核自己渲染外挂字幕（addPlaybackSlave / sub-add），这里的解析结果给系统 / KSPlayer / AetherEngine 内核
//   画在画面上方（按播放时间同步，支持延迟和字号）。
// - ASS 只取文字（去掉 {\...} 样式标签），不做特效排版。

/// 一条字幕
struct VODSubCue: Equatable {
    var start: Double
    var end: Double
    var text: String
}

enum VODSubtitleParser {
    /// 识别格式并解析（ext：文件扩展名，可为空，按内容判断）
    static func parse(_ text: String, ext: String = "") -> [VODSubCue] {
        var t = text
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
        t = t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let e = ext.lowercased()
        let head = t.prefix(400).lowercased()
        let cues: [VODSubCue]
        if e == "ass" || e == "ssa" || head.contains("[script info]") || head.contains("[events]") {
            cues = parseASS(t)
        } else {
            cues = parseTimed(t)
        }
        return cues.filter { $0.end > $0.start && !$0.text.isEmpty }.sorted { $0.start < $1.start }
    }

    /// SRT / WebVTT：按空行分块，含 “-->” 的行是时间行，后面的行是文字
    static func parseTimed(_ t: String) -> [VODSubCue] {
        var out: [VODSubCue] = []
        let lines = t.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            guard line.contains("-->") else { i += 1; continue }
            let parts = line.components(separatedBy: "-->")
            guard parts.count >= 2 else { i += 1; continue }
            let left = parts[0].trimmingCharacters(in: .whitespaces)
            // VTT 时间后面可能跟着位置设置（align:start position:10%），只取第一个词
            let right = parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: " ").first ?? ""
            i += 1
            var textLines: [String] = []
            while i < lines.count {
                let l = lines[i]
                if l.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if l.contains("-->") { break }
                textLines.append(l)
                i += 1
            }
            guard let s = time(left), let e = time(right) else { continue }
            let txt = stripTags(textLines.joined(separator: "\n"))
            if !txt.isEmpty { out.append(VODSubCue(start: s, end: e, text: txt)) }
        }
        return out
    }

    /// ASS / SSA：[Events] 里按 Format 行的字段顺序取 Start / End / Text
    static func parseASS(_ t: String) -> [VODSubCue] {
        var out: [VODSubCue] = []
        var inEvents = false
        var fields: [String] = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        for raw in t.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.lowercased() == "[events]"
                continue
            }
            guard inEvents else { continue }
            let low = line.lowercased()
            if low.hasPrefix("format:") {
                fields = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                continue
            }
            guard low.hasPrefix("dialogue:") else { continue }
            let body = String(line.dropFirst(9))
            // 最后一个字段（Text）里可能有逗号：最多切 fields.count - 1 刀
            let cols = body.split(separator: ",", maxSplits: max(fields.count - 1, 1), omittingEmptySubsequences: false).map(String.init)
            guard let si = fields.firstIndex(of: "start"), let ei = fields.firstIndex(of: "end"), let ti = fields.firstIndex(of: "text"),
                  cols.indices.contains(si), cols.indices.contains(ei), cols.indices.contains(ti),
                  let s = time(cols[si].trimmingCharacters(in: .whitespaces)), let e = time(cols[ei].trimmingCharacters(in: .whitespaces)) else { continue }
            var txt = cols[ti]
            txt = removeBraces(txt)
            txt = txt.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
            txt = txt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !txt.isEmpty { out.append(VODSubCue(start: s, end: e, text: txt)) }
        }
        return out
    }

    /// 时间：00:01:02,345 / 00:01:02.345 / 01:02.345 / 1:02:03.45（ASS 是百分之一秒）
    static func time(_ s: String) -> Double? {
        let x = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !x.isEmpty else { return nil }
        let parts = x.split(separator: ":").map(String.init)
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for p in parts {
            guard let v = Double(p), v >= 0 else { return nil }
            total = total * 60 + v
        }
        return total
    }

    /// 去掉 HTML 样式标签（<i> <b> <font …>）和 ASS 风格的 {\an8} 标签
    static func stripTags(_ s: String) -> String {
        var out = ""
        var inTag = false
        for ch in s {
            if ch == "<" { inTag = true; continue }
            if ch == ">" && inTag { inTag = false; continue }
            if !inTag { out.append(ch) }
        }
        out = removeBraces(out)
        out = out.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&nbsp;", with: " ")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func removeBraces(_ s: String) -> String {
        guard s.contains("{") else { return s }
        var out = ""
        var depth = 0
        for ch in s {
            if ch == "{" { depth += 1; continue }
            if ch == "}" && depth > 0 { depth -= 1; continue }
            if depth == 0 { out.append(ch) }
        }
        return out
    }

    /// 第 t 秒应显示的文字（同时显示的多条按开始时间排，换行连接）；没有返回 nil。cues 需按 start 排好序
    static func text(at t: Double, in cues: [VODSubCue]) -> String? {
        guard !cues.isEmpty, t.isFinite else { return nil }
        // 二分：最后一个 start <= t 的下标
        var lo = 0, hi = cues.count - 1, idx = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= t { idx = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard idx >= 0 else { return nil }
        var hits: [String] = []
        var k = idx
        // 往前看最多 20 条（长字幕可能和后面的重叠）
        while k >= 0 && idx - k < 20 {
            let c = cues[k]
            if c.end > t { hits.append(c.text) }
            k -= 1
        }
        guard !hits.isEmpty else { return nil }
        return hits.reversed().joined(separator: "\n")
    }

    /// 字幕文件解码：UTF-8（含 BOM）、UTF-16，其次 GB18030（国内字幕组常用），最后 Latin-1
    static func decode(_ d: Data) -> String? {
        if d.count >= 2 {
            let b0 = d[d.startIndex], b1 = d[d.startIndex + 1]
            if b0 == 0xFF && b1 == 0xFE { return String(data: d.dropFirst(2), encoding: .utf16LittleEndian) }
            if b0 == 0xFE && b1 == 0xFF { return String(data: d.dropFirst(2), encoding: .utf16BigEndian) }
        }
        if let s = String(data: d, encoding: .utf8) { return s }
        #if canImport(Darwin)
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: d, encoding: gb) { return s }
        #endif
        return String(data: d, encoding: .isoLatin1)
    }

    /// 支持的扩展名
    static let exts: Set<String> = ["srt", "vtt", "webvtt", "ass", "ssa"]
}
