import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct Programme: Hashable, Codable {
    let start: Date
    let stop: Date
    let title: String
}

/// 2.5.0：解析好的节目单
struct EPGData {
    /// 频道 id → 节目（按开始时间排序）
    var programmes: [String: [Programme]] = [:]
    /// 归一化的频道名（display-name / id）→ 频道 id
    var names: [String: String] = [:]
    /// 频道 id → 台标地址（<icon src>）
    var icons: [String: String] = [:]

    var isEmpty: Bool { programmes.isEmpty }

    /// 合并另一份节目单：已有的频道不覆盖（前面的地址优先）
    mutating func merge(_ o: EPGData) {
        for (k, v) in o.programmes where programmes[k] == nil { programmes[k] = v }
        for (k, v) in o.names where names[k] == nil { names[k] = v }
        for (k, v) in o.icons where icons[k] == nil { icons[k] = v }
    }

    /// 找频道的节目：tvg-id → 名称 → 归一化名称（display-name 映射）
    func lookup(tvgID: String, name: String) -> [Programme]? {
        if !tvgID.isEmpty, let p = programmes[tvgID] { return p }
        if let p = programmes[name] { return p }
        for k in [tvgID, name] where !k.isEmpty {
            if let id = names[k], let p = programmes[id] { return p }
            let n = LiveText.normalize(k)
            if let id = names[n], let p = programmes[id] { return p }
            if let p = programmes[n] { return p }
        }
        return nil
    }
}

/// XMLTV 节目单解析：.xml 和 .xml.gz（自己解压），<channel><display-name> 映射，多语言标题优先中文
final class EPGParser: NSObject, XMLParserDelegate {
    private var data = EPGData()
    private var curChannel = ""
    private var curStart: Date?
    private var curStop: Date?
    private var inTitle = false
    private var title = ""
    private var titleLang = ""
    private var titles: [(lang: String, text: String)] = []

    // <channel>
    private var inChannelDef = false
    private var defID = ""
    private var inDisplayName = false
    private var displayName = ""
    private var displayNames: [String] = []
    private var icon = ""

    /// 旧接口：只要节目
    static func parse(_ data: Data) -> [String: [Programme]] { parseFull(data).programmes }

    static func parseFull(_ raw: Data) -> EPGData {
        guard let d = Gzip.gunzipIfNeeded(raw) else { return EPGData() }
        let p = EPGParser()
        let x = XMLParser(data: d)
        x.delegate = p
        _ = x.parse()
        for k in p.data.programmes.keys { p.data.programmes[k]?.sort { $0.start < $1.start } }
        // 频道 id 自己也能按归一化名找到
        for k in p.data.programmes.keys {
            let n = LiveText.normalize(k)
            if p.data.names[n] == nil { p.data.names[n] = k }
        }
        return p.data
    }

    /// XMLTV 时间："20241230123000 +0800" / "20241230123000+0800" / "20241230123000"（无时区按北京时间）
    static func date(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        let u = Array(s.utf8)
        func num(_ from: Int, _ len: Int) -> Int? {
            guard from + len <= u.count else { return nil }
            var v = 0
            for i in from..<(from + len) {
                let c = u[i]
                guard c >= 48 && c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            return v
        }
        guard let y = num(0, 4), let mo = num(4, 2), let d = num(6, 2), let h = num(8, 2), let mi = num(10, 2) else { return nil }
        let sec = num(12, 2) ?? 0
        // 时区
        var offset = 8 * 3600
        var i = 14
        while i < u.count, u[i] == 32 { i += 1 }
        if i < u.count, u[i] == 43 || u[i] == 45 {   // + / -
            let sign = u[i] == 45 ? -1 : 1
            if let oh = num(i + 1, 2) {
                var om = 0
                if let m = num(i + 3, 2) { om = m } else if i + 3 < u.count, u[i + 3] == 58, let m = num(i + 4, 2) { om = m }
                offset = sign * (oh * 3600 + om * 60)
            }
        } else if i < u.count, u[i] == 90 {          // Z
            offset = 0
        }
        // 公历日期 → 天数（Howard Hinnant days_from_civil）
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let mp = (mo + 9) % 12
        let doy = (153 * mp + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        let t = days * 86400 + h * 3600 + mi * 60 + sec - offset
        return Date(timeIntervalSince1970: TimeInterval(t))
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        switch name {
        case "programme":
            curChannel = a["channel"] ?? ""
            curStart = Self.date(a["start"])
            curStop = Self.date(a["stop"])
            titles = []
        case "title":
            inTitle = true
            title = ""
            titleLang = (a["lang"] ?? "").lowercased()
        case "channel":
            inChannelDef = true
            defID = a["id"] ?? ""
            displayNames = []
            icon = ""
        case "display-name":
            if inChannelDef { inDisplayName = true; displayName = "" }
        case "icon":
            if inChannelDef, icon.isEmpty { icon = a["src"] ?? "" }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTitle { title += string } else if inDisplayName { displayName += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "title":
            if inTitle {
                let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { titles.append((titleLang, t)) }
            }
            inTitle = false
        case "programme":
            if let s = curStart, let e = curStop, !curChannel.isEmpty {
                let best = titles.first { $0.lang.hasPrefix("zh") || $0.lang == "chi" || $0.lang == "zho" || $0.lang == "cn" }?.text
                    ?? titles.first?.text ?? ""
                data.programmes[curChannel, default: []].append(Programme(start: s, stop: e, title: best))
            }
        case "display-name":
            if inDisplayName {
                let t = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { displayNames.append(t) }
            }
            inDisplayName = false
        case "channel":
            if inChannelDef, !defID.isEmpty {
                for n in displayNames {
                    if data.names[n] == nil { data.names[n] = defID }
                    let k = LiveText.normalize(n)
                    if data.names[k] == nil { data.names[k] = defID }
                }
                if !icon.isEmpty { data.icons[defID] = icon }
            }
            inChannelDef = false
        default:
            break
        }
    }
}

/// 2.5.0：tvg-shift（小时）平移节目时间
enum LiveEPGShift {
    static func apply(_ list: [Programme], hours: Double) -> [Programme] {
        guard hours != 0 else { return list }
        let d = hours * 3600
        return list.map { Programme(start: $0.start.addingTimeInterval(d), stop: $0.stop.addingTimeInterval(d), title: $0.title) }
    }
}
