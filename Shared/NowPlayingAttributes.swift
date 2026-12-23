import Foundation
#if canImport(ActivityKit)
import ActivityKit

/// 灵动岛 / 锁屏“正在播放”的数据（App 和小组件共用）
@available(iOS 16.1, *)
struct NowPlayingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var channel: String
        var title: String
        var start: Date
        var stop: Date
        var next: String
        var playing: Bool
        var quality: String
    }
    var app: String = "NPTV"
}
#endif
