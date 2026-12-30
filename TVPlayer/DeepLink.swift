import Foundation
import Combine

/// 2.5.0：App 内统一的深链入口（nptv://…）。URL Scheme、桌面小组件、快捷指令 / Siri 都走这里，
/// RootView 观察 `pending` 并处理：
///   nptv://play?name=<频道名>        打开直播频道
///   nptv://group?name=<分组名>       首页切到这个分组
///   nptv://import?url=<订阅地址>     添加直播订阅
///   nptv://vod/search?wd=<片名>      影视里全源搜索
@MainActor
final class DeepLinkCenter: ObservableObject {
    static let shared = DeepLinkCenter()
    @Published var pending: URL?
    func open(_ url: URL) { pending = url }
}

// `enum DeepLink`（URL 生成 / 取参数）在 Shared/DeepLinkURL.swift：App 和桌面小组件共用，API 不变。
