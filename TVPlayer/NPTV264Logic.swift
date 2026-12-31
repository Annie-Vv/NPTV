import Foundation

// 2.6.4 纯逻辑（只用 Foundation，Linux 上有单元测试）：
// - 画面锁按钮的可达性状态机（2.6.3 真机：锁按钮点按被播放区手势层吞掉，锁不上）
// - 海报精选详情排版格式化（豆瓣详情字段 → 显示行）
// - 去广告最近一次剥离结果（设置页“去广告”行展示，用户自己验证有没有效果）

enum NPTV264Logic {

    // MARK: 画面锁

    /// 锁按钮什么时候显示：控制层出现、设置里开了锁按钮、没锁上、没有侧栏/选集面板。
    /// 和 PlayerLockButton 的显示条件同一份逻辑，改一处两边一起变。
    static func lockButtonVisible(controls: Bool, lockBtn: Bool, locked: Bool,
                                  panelOpen: Bool, showEpisodes: Bool) -> Bool {
        controls && lockBtn && !locked && !panelOpen && !showEpisodes
    }

    /// 点锁按钮 → 锁上（幂等：已经锁了再点还是锁着，不会误解锁）
    static func lockTap(locked: Bool) -> Bool { true }

    /// 锁住后，播放区的手势/按钮哪些放行：只有解锁按钮（复用 2.6.3 的规则）
    static func lockedActionAllowed(_ a: NPTV263Logic.PlayerAction, locked: Bool) -> Bool {
        NPTV263Logic.allowed(a, locked: locked)
    }

    // MARK: 海报精选详情排版（图 1 全屏大海报的信息行）

    /// 类型 / 地区 / 年份行：图里是“电影 · 西班牙 · 剧情·悬疑·惊悚 · 2026”带小图标。
    /// 豆瓣详情里没有地区字段：用类型（genres）+ 年份；kind 是电影/剧集。
    /// 拿不到详情时返回 nil，该行隐藏，不留空位。
    static func metaLine(kind: String, genres: [String], year: String) -> String? {
        var parts: [String] = [kind]
        if !genres.isEmpty { parts.append(genres.joined(separator: "·")) }
        if !year.isEmpty { parts.append(year) }
        guard parts.count > 1 else { return nil }
        return parts.joined(separator: " · ")
    }

    /// 主演行：DoubanInfo.actors 前 5 个，图里是“主演：A · B · C”。
    static func castLine(actors: [String], max: Int = 5) -> String? {
        let a = Array(actors.prefix(max)).filter { !$0.isEmpty }
        guard !a.isEmpty else { return nil }
        return a.joined(separator: " · ")
    }

    /// 评分：绿豆标 + 大数字，沿用 2.6.3 的 rateText（空/0 不显示）
    static func rateText(_ rate: String) -> String? {
        NPTV263Logic.rateText(rate)
    }
}

/// 去广告最近一次剥离结果（UserDefaults 持久化，设置页“去广告”行展示）。
/// 只记数字（段数/秒数/来源站/时间），不记片名和地址。
struct VODAdStripLast: Codable, Equatable {
    var removed: Int
    var secs: Double
    var source: String
    var at: Date

    static let key = "vodAdStripLast"

    var summary: String {
        let s = Int(secs.rounded())
        if removed <= 0 { return "" }
        return "\(removed) 段共 \(s) 秒"
    }

    static func load(_ defaults: UserDefaults = .standard) -> VODAdStripLast? {
        guard let d = defaults.data(forKey: key),
              let v = try? JSONDecoder().decode(VODAdStripLast.self, from: d) else { return nil }
        return v
    }

    /// 记录一次剥离（无缝删列表 / 播到时跳过都记；烧在画面里的角标不算，记了就是骗人）
    static func record(removed: Int, secs: Double, source: String, at: Date = Date(),
                       _ defaults: UserDefaults = .standard) {
        guard removed > 0, secs > 0 else { return }
        let v = VODAdStripLast(removed: removed, secs: secs, source: source, at: at)
        if let d = try? JSONEncoder().encode(v) { defaults.set(d, forKey: key) }
    }
}
