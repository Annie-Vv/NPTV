import Foundation

struct Channel: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let tvgID: String
    let logo: String
    let group: String
    /// 主线在前，备用线路在后
    var urls: [String]
}

struct Subscription: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String
}

enum M3UParser {
    static let backupGroup = "备用线路"
    static let backupSuffix = " 备用"

    /// 解析 m3u。同名频道合并成一个频道的多条线路；「备用线路」分组里的「XXX 备用」并入 XXX。
    static func parse(_ text: String) -> (channels: [Channel], epgURL: String?) {
        var epg: String?
        var order: [String] = []
        var map: [String: Channel] = [:]
        var pending: (name: String, id: String, logo: String, group: String)?

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTM3U") {
                epg = attr(line, "x-tvg-url") ?? attr(line, "url-tvg")
            } else if line.hasPrefix("#EXTINF") {
                var name = line.components(separatedBy: ",").last?.trimmingCharacters(in: .whitespaces) ?? ""
                let group = attr(line, "group-title") ?? "其他"
                var tvgName = attr(line, "tvg-name") ?? name
                if group == backupGroup, name.hasSuffix(backupSuffix) {
                    name = String(name.dropLast(backupSuffix.count))
                    tvgName = name
                }
                pending = (name.isEmpty ? tvgName : name, attr(line, "tvg-id") ?? tvgName, attr(line, "tvg-logo") ?? "", group)
            } else if line.hasPrefix("#") {
                continue
            } else if let p = pending {
                let url = line.components(separatedBy: "$").first ?? line
                if var c = map[p.name] {
                    if !c.urls.contains(url) { c.urls.append(url) }
                    map[p.name] = c
                } else {
                    let grp = p.group == backupGroup ? "其他" : p.group
                    map[p.name] = Channel(name: p.name, tvgID: p.id, logo: p.logo, group: grp, urls: [url])
                    order.append(p.name)
                }
                pending = nil
            } else if line.contains(","), !line.contains("#genre#") {
                // txt 格式：名称,地址
                let parts = line.split(separator: ",", maxSplits: 1).map(String.init)
                guard parts.count == 2, StreamProto.isStream(parts[1]) else { continue }
                let name = parts[0]
                for u in parts[1].components(separatedBy: "#") where !u.isEmpty {
                    if var c = map[name] { c.urls.append(u); map[name] = c }
                    else { map[name] = Channel(name: name, tvgID: name, logo: "", group: "其他", urls: [u]); order.append(name) }
                }
            }
        }
        return (order.compactMap { map[$0] }, epg)
    }

    private static func attr(_ line: String, _ key: String) -> String? {
        guard let r = line.range(of: key + "=\"") else { return nil }
        let rest = line[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let v = String(rest[..<end])
        return v.isEmpty ? nil : v
    }
}

/// 支持的流媒体协议
enum StreamProto {
    static let schemes = ["http", "https", "rtmp", "rtmps", "rtsp", "rtp", "udp", "mms", "mmsh", "srt"]
    static func isStream(_ s: String) -> Bool {
        let l = s.lowercased()
        return schemes.contains { l.hasPrefix($0 + "://") }
    }
    static func scheme(_ s: String) -> String { URL(string: s)?.scheme?.lowercased() ?? "" }
    static func isHTTP(_ s: String) -> Bool { let x = scheme(s); return x == "http" || x == "https" }
    /// HLS：地址里带 .m3u8
    static func isHLS(_ s: String) -> Bool { isHTTP(s) && s.lowercased().contains(".m3u8") }
    /// 显示用的协议名
    static func label(_ s: String) -> String {
        let x = scheme(s)
        if isHLS(s) { return "HLS" }
        switch x {
        case "http", "https": return "HTTP"
        case "": return ""
        default: return x.uppercased()
        }
    }
}
