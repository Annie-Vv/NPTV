import Foundation

struct Programme: Hashable {
    let start: Date
    let stop: Date
    let title: String
}

/// 简单的 XMLTV 节目单解析（支持 .xml 和 .xml.gz 由服务器解压的情况）
final class EPGParser: NSObject, XMLParserDelegate {
    private var result: [String: [Programme]] = [:]
    private var curChannel = ""
    private var curStart: Date?
    private var curStop: Date?
    private var inTitle = false
    private var title = ""

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMddHHmmss Z"
        return f
    }()

    static func parse(_ data: Data) -> [String: [Programme]] {
        let p = EPGParser()
        let x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        for k in p.result.keys { p.result[k]?.sort { $0.start < $1.start } }
        return p.result
    }

    private static func date(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        if let d = fmt.date(from: s) { return d }
        // 没有时区的情况按北京时间
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyyMMddHHmmss"
        return f.date(from: String(s.prefix(14)))
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        if name == "programme" {
            curChannel = a["channel"] ?? ""
            curStart = Self.date(a["start"])
            curStop = Self.date(a["stop"])
            title = ""
        } else if name == "title" {
            inTitle = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTitle { title += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "title" { inTitle = false }
        if name == "programme", let s = curStart, let e = curStop, !curChannel.isEmpty {
            result[curChannel, default: []].append(Programme(start: s, stop: e, title: title.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
    }
}
