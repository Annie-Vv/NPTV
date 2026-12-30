import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// 2.5.0：App 和桌面小组件之间交换“收藏频道”。
/// 用 App Group（group.com.anniev.tvplayer）的共享 UserDefaults；自签 / 侧载时签名工具可能不给 App Group，
/// 这时 `isShared` 为 false，小组件只能显示固定入口（打开 App / 上次观看由 App 写入的本地副本不可见）。
struct WidgetChannel: Codable, Hashable, Identifiable {
    var id: String { name }
    var name: String
    var logo: String
    var group: String
}

enum WidgetBridge {
    /// 工程里声明的 App Group
    static let declaredGroupID = "group.com.anniev.tvplayer"

    /// 实际使用的 App Group。免费 / 个人证书重签（Sideloadly、AltStore 等）常把 group 改名
    /// （例如加上 Team ID 后缀），写死的名字就打不开容器。所以按顺序找第一个真能打开容器的：
    /// 1) 本 bundle 的 embedded.mobileprovision 里授权的 application-groups（App 和小组件各读各的描述文件，签名工具给两者同一个 group 时就能对上）；
    /// 2) Info.plist 里 AltStore 写入的 ALTAppGroups；3) 工程声明的 group。都打不开时返回声明的 group（isShared 为 false）。
    static let groupID: String = resolveGroupID()

    private static func resolveGroupID() -> String {
        var cands: [String] = []
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url) {
            cands += appGroups(fromProvision: data)
        }
        if let alt = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            cands += alt
        }
        cands.append(declaredGroupID)
        var seen = Set<String>()
        for g in cands where g.hasPrefix("group.") && seen.insert(g).inserted {
            if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: g) != nil { return g }
        }
        return declaredGroupID
    }

    /// 从描述文件（CMS 签名包着的 XML plist）里取 Entitlements › com.apple.security.application-groups。
    /// 声明 group 排在前面，其余按原顺序。
    static func appGroups(fromProvision data: Data) -> [String] {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return [] }
        let xml = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, options: [], format: nil) as? [String: Any],
              let ent = plist["Entitlements"] as? [String: Any],
              let groups = ent["com.apple.security.application-groups"] as? [String] else { return [] }
        return groups.sorted { a, b in (a == declaredGroupID ? 0 : 1) < (b == declaredGroupID ? 0 : 1) }
    }
    private static let key = "widgetFavorites"
    private static let lastKey = "widgetLast"

    /// App Group 容器是否真的可用（签名里带了 App Group 授权）
    static var isShared: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil
    }

    private static var defaults: UserDefaults? {
        guard isShared else { return nil }
        return UserDefaults(suiteName: groupID)
    }

    /// App 调用：收藏变化时写入（最多 8 个）
    static func publish(_ channels: [WidgetChannel]) {
        guard let d = defaults, let data = try? JSONEncoder().encode(Array(channels.prefix(8))) else { return }
        d.set(data, forKey: key)
        reload()
    }

    /// App 调用：记录上次观看的频道
    static func publishLast(_ channel: WidgetChannel) {
        guard let d = defaults, let data = try? JSONEncoder().encode(channel) else { return }
        d.set(data, forKey: lastKey)
        reload()
    }

    static func load() -> [WidgetChannel] {
        guard let d = defaults?.data(forKey: key), let v = try? JSONDecoder().decode([WidgetChannel].self, from: d) else { return [] }
        return v
    }

    static func loadLast() -> WidgetChannel? {
        guard let d = defaults?.data(forKey: lastKey) else { return nil }
        return try? JSONDecoder().decode(WidgetChannel.self, from: d)
    }

    /// 刷新桌面小组件时间线（WidgetKit iOS 14+；App 部署目标 15.0，不需要再判断版本）
    static func reload() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: favoritesKind)
        #endif
    }

    /// 桌面小组件的 kind（NPTVWidget 里的 FavoritesWidget 用同一个值）
    static let favoritesKind = "NPTVFavorites"
}
