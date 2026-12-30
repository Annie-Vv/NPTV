import Foundation

// 2.5.0 TVBox 配置里的 "ads" 广告域名（W2 导入配置时存到 UserDefaults "vodAdHosts"）。
// TVBox / FongMi 是拦截发往这些域名的请求；NPTV 不做本地代理，改成：播放列表里来自这些域名的片段当作插播广告，播到时跳过。
enum VODAdHosts {
    static let key = "vodAdHosts"

    /// 已导入的广告域名（规范化后）
    static var configured: [String] {
        normalize(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    /// 规范化：去空白、协议、路径、端口、开头的 *. 和 .，转小写，去重（保持顺序）
    static func normalize(_ raw: [String]) -> [String] {
        var out: [String] = []
        for r in raw {
            var h = r.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let i = h.range(of: "://") { h = String(h[i.upperBound...]) }
            if let i = h.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { h = String(h[..<i]) }
            if let i = h.lastIndex(of: ":"), !h.contains("]") { h = String(h[..<i]) }
            while h.hasPrefix("*.") { h.removeFirst(2) }
            while h.hasPrefix(".") { h.removeFirst() }
            guard !h.isEmpty, h.contains("."), !out.contains(h) else { continue }
            out.append(h)
        }
        return out
    }

    /// 主机名等于某个广告域名，或是它的子域名
    static func match(_ host: String, _ list: [String]) -> Bool {
        let h = host.lowercased()
        guard !h.isEmpty else { return false }
        return list.contains { h == $0 || h.hasSuffix("." + $0) }
    }
}
