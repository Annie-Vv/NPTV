import Foundation

// 2.6.3 纯逻辑（只用 Foundation，Linux 上有单元测试）：
// - App 图标预览：imageset 名字映射（不再依赖 actool 改名后的 CFBundleIconFiles）
// - 影视首页海报精选：轮播索引循环、电影 / 剧集交替取数、豆瓣海报尺寸
// - 标签页：影视是首页（第一个、默认选中），直播第二个；深链跳转对应的标签
// - 画面锁：锁定时哪些操作放行

enum NPTV263Logic {
    /// 设置页图标预览图在 Assets.xcassets 里的 imageset 名。
    /// 默认图标没有预览 imageset（走 Info.plist 的 CFBundlePrimaryIcon），返回 nil。
    static func previewAssetName(for rawValue: String) -> String? {
        guard !rawValue.isEmpty else { return nil }
        return rawValue + "Preview"
    }

    /// 轮播下一张：越界 / 空列表都回到 0
    static func nextHeroIndex(current: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        guard current >= 0, current < count else { return 0 }
        return (current + 1) % count
    }

    /// 列表变短后（比如重新加载），当前索引越界就回到 0
    static func clampHeroIndex(_ i: Int, count: Int) -> Int {
        (count > 0 && i >= 0 && i < count) ? i : 0
    }

    /// 两个榜单交替取数（电影、剧集交替），最多 max 个
    static func interleave<T>(_ a: [T], _ b: [T], max: Int) -> [T] {
        guard max > 0 else { return [] }
        var out: [T] = []
        out.reserveCapacity(min(max, a.count + b.count))
        for i in 0..<Swift.max(a.count, b.count) {
            if out.count >= max { break }
            if a.indices.contains(i) { out.append(a[i]) }
            if out.count >= max { break }
            if b.indices.contains(i) { out.append(b[i]) }
        }
        return out
    }

    enum PosterSize: String { case small = "s", medium = "m", large = "l" }

    /// 豆瓣海报地址换尺寸：s_ratio_poster（270 宽）→ m（540 宽）/ l（1080 宽）。
    /// 不是这种格式的地址原样返回。
    static func doubanPoster(_ cover: String, _ size: PosterSize) -> String {
        for s in ["s", "m", "l"] {
            let seg = "/\(s)_ratio_poster/"
            if cover.contains(seg) { return cover.replacingOccurrences(of: seg, with: "/\(size.rawValue)_ratio_poster/") }
        }
        return cover
    }

    /// 豆瓣评分显示：空 / 0 / 解析不了都不显示
    static func rateText(_ rate: String) -> String? {
        let t = rate.trimmingCharacters(in: .whitespaces)
        guard let v = Double(t), v > 0 else { return nil }
        return String(format: "%.1f", v)
    }

    // MARK: 标签页

    /// 标签值保持 2.6.2 的编号不变（深链、导入、回看等处都按这些编号跳转）；
    /// 2.6.3 只改顺序和默认选中：影视（4）第一个、默认；直播（0）第二个。
    enum TabID: Int, CaseIterable {
        case live = 0, config = 1, settings = 2, search = 3, vod = 4
    }
    static let defaultTab = TabID.vod
    static let tabOrder: [TabID] = [.vod, .live, .config, .settings, .search]

    /// 深链 nptv://<host> 应该切到哪个标签（nil = 不切；import 用弹窗不切）
    static func tab(forLink host: String) -> TabID? {
        switch host.lowercased() {
        case "play", "group": return .live
        case "vod": return .vod
        case "import": return .config
        default: return nil
        }
    }

    // MARK: 影视首页顶部区随滚动收起

    /// 顶部区收起进度：往上滑 0→120pt 映射到 0→1；下拉回弹（负值）不收起，滑过 120pt 保持收起
    static func headerCollapse(_ offset: Double) -> Double {
        min(max(offset / 120, 0), 1)
    }
    /// 收起时顶部区透明度 1→0
    static func headerOpacity(_ offset: Double) -> Double { 1 - headerCollapse(offset) }
    /// 收起时顶部区轻微上移，最多 -20pt
    static func headerOffsetY(_ offset: Double) -> Double { -20 * headerCollapse(offset) }
    /// 收起时顶部区轻微缩小，最多 0.98
    static func headerScale(_ offset: Double) -> Double { 1 - 0.02 * headerCollapse(offset) }

    // MARK: 画面锁

    enum PlayerAction: CaseIterable {
        case tap, doubleTap, longPress, swipe, seekBar, controlButton, keyboard, backGesture, rotate, unlockButton
    }

    /// 锁定时只放行解锁按钮，其他一律拦下
    static func allowed(_ a: PlayerAction, locked: Bool) -> Bool {
        guard locked else { return true }
        return a == .unlockButton
    }
}
