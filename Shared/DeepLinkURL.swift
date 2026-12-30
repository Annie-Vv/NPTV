import Foundation

/// 2.5.0：nptv:// 深链地址的生成与解析（App 和桌面小组件共用，所以放在 Shared/）。
/// 处理入口 `DeepLinkCenter` 在 TVPlayer/DeepLink.swift（只在 App 里）。
enum DeepLink {
    static let scheme = "nptv"

    static func make(_ host: String, path: String = "", _ items: [String: String]) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.path = path
        c.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return c.url ?? URL(string: "\(scheme)://\(host)")!
    }

    static func play(_ channel: String) -> URL { make("play", ["name": channel]) }
    static func group(_ name: String) -> URL { make("group", ["name": name]) }
    static func importSub(_ url: String) -> URL { make("import", ["url": url]) }
    static func vodSearch(_ keyword: String) -> URL { make("vod", path: "/search", ["wd": keyword]) }

    /// 取查询参数
    static func param(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }
}
