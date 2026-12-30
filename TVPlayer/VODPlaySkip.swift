import Foundation

// 2.5.0 跳过片头片尾（按剧记忆，和影视仓 / TVBox / 腾讯视频一样）。纯 Foundation。
// - 每部剧单独记：片头 N 秒（起播时直接从第 N 秒开始），片尾 M 秒（播到“总长 − M”时当作这一集播完：自动下一集）。
// - 键：源 + 影片 ID；同时按规范化片名再记一份，换个源看同一部剧也能沿用。
// - 总开关在播放页菜单里；设置存 UserDefaults。

struct VODSkipSetting: Codable, Equatable {
    /// 片头（秒）：起播时跳到这里；0 = 不跳
    var intro: Double = 0
    /// 片尾（秒，从结尾往前算）：播到 总长 − outro 时结束这一集；0 = 不跳
    var outro: Double = 0
    var isEmpty: Bool { intro <= 0 && outro <= 0 }
}

enum VODSkip {
    static let enabledKey = "vodSkipIntroOutro"
    static let storeKey = "vodSkipSettings"
    /// 最多记多少部剧（超过删最早的）
    static let maxEntries = 600

    /// 总开关（默认开：没设过片头片尾的剧什么都不会发生）
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static func idKey(source: String, vodID: String) -> String { "id|" + source + "|" + vodID }
    static func titleKey(_ title: String) -> String { "t|" + normalizedTitle(title) }

    /// 片名规范化：去空白、标点、全半角括号里的“国语 / 粤语 / 1080P”等标注，转小写
    static func normalizedTitle(_ t: String) -> String {
        var s = t.lowercased()
        // 去掉括号里的附加标注
        for (o, c) in [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")] {
            while let a = s.range(of: o), let b = s.range(of: c, range: a.upperBound..<s.endIndex) {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        let drop = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { !drop.contains($0) }))
        return s
    }

    // MARK: 存取

    private static func all(_ d: UserDefaults = .standard) -> [String: [Double]] {
        d.dictionary(forKey: storeKey) as? [String: [Double]] ?? [:]
    }

    /// 读取：先按 源+ID，其次按片名
    static func load(source: String, vodID: String, title: String, defaults d: UserDefaults = .standard) -> VODSkipSetting {
        let m = all(d)
        for k in [idKey(source: source, vodID: vodID), titleKey(title)] {
            if let v = m[k], v.count >= 2 { return VODSkipSetting(intro: v[0], outro: v[1]) }
        }
        return VODSkipSetting()
    }

    /// 保存（两个键都写；全为 0 时删除）
    static func save(_ s: VODSkipSetting, source: String, vodID: String, title: String, defaults d: UserDefaults = .standard) {
        var m = all(d)
        let keys = [idKey(source: source, vodID: vodID), titleKey(title)]
        var order = d.stringArray(forKey: storeKey + ".order") ?? []
        for k in keys {
            order.removeAll { $0 == k }
            if s.isEmpty { m[k] = nil } else { m[k] = [max(0, s.intro), max(0, s.outro)]; order.append(k) }
        }
        while order.count > maxEntries * 2 {
            let k = order.removeFirst()
            m[k] = nil
        }
        d.set(m, forKey: storeKey)
        d.set(order, forKey: storeKey + ".order")
    }

    // MARK: 判断（纯函数，单元测试覆盖）

    /// 起播位置要不要跳过片头：返回新的起播位置（nil = 不跳）。
    /// 续播位置已经过了片头就不跳；片头设得比片长还长（设错了）也不跳
    static func introTarget(_ s: VODSkipSetting, start: Double, duration: Double = 0, enabled on: Bool = true) -> Double? {
        guard on, s.intro > 0 else { return nil }
        guard start < s.intro - 1 else { return nil }
        if duration > 0, s.intro >= duration - 30 { return nil }
        return s.intro
    }

    /// 播到片尾了没有（片长要比片尾 + 60 秒长，太短的片子不判断）
    static func outroReached(_ s: VODSkipSetting, position: Double, duration: Double, enabled on: Bool = true) -> Bool {
        guard on, s.outro > 0, duration > 0, duration > s.outro + 60, position > 0 else { return false }
        return position >= duration - s.outro
    }

    /// “设为片尾开始点”：当前位置 → 片尾秒数（离结尾多少秒）
    static func outroFrom(position: Double, duration: Double) -> Double? {
        guard duration > 0, position > 0, position < duration else { return nil }
        let o = (duration - position).rounded()
        return o >= 1 ? o : nil
    }

    /// 秒数显示：1:30 / 45 秒
    static func text(_ s: Double) -> String {
        let v = Int(s.rounded())
        return v >= 60 ? String(format: "%d:%02d", v / 60, v % 60) : "\(v)s"
    }
}
