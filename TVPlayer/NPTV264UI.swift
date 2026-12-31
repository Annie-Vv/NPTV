import SwiftUI

// 2.6.4 UI：画质增强（MPV）和去广告设置行已在 2.6.5 全部移除。
// 影视首页顶部保持 2.6.3 原样（“影视”大标题 + 4 个圆形按钮 + 源条 + 分类 chips + 筛选条，
// 滚动收起照旧），不做“发现 / 直播 / 我的”三字切换。

extension Notification.Name {
    /// 回顶部：object = Int（当前标签值）；影视页和直播页各自接
    static let nptvScrollToTop = Notification.Name("nptvScrollToTop")
}
