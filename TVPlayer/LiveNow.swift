import Foundation
import ActivityKit

/// 管理灵动岛 / 锁屏上的“正在播放”实时活动
@MainActor
enum LiveNow {
    private static var current: Any?
    private static var last: Any?

    static func show(channel: String, now: Programme?, next: Programme?, playing: Bool, quality: String) {
        guard #available(iOS 16.2, *) else { return }
        let st = NowPlayingAttributes.ContentState(
            channel: channel,
            title: now?.title ?? L("直播中"),
            start: now?.start ?? Date(),
            stop: now?.stop ?? Date(),
            next: next.map { Fmt.hm.string(from: $0.start) + " " + $0.title } ?? "",
            playing: playing,
            quality: quality)
        if let l = last as? NowPlayingAttributes.ContentState, l == st, current != nil { return }
        last = st
        let content = ActivityContent(state: st, staleDate: nil)
        if let a = current as? Activity<NowPlayingAttributes>, a.activityState == .active {
            Task { await a.update(content) }
        } else {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            current = try? Activity.request(attributes: NowPlayingAttributes(), content: content, pushType: nil)
        }
    }

    static func end() {
        guard #available(iOS 16.2, *) else { return }
        if let a = current as? Activity<NowPlayingAttributes> {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
        current = nil
        last = nil
    }

    /// 从后台划掉 App 时调用：系统只给很短时间，这里同步等最多 1.5 秒把灵动岛 / 锁屏实时活动关掉
    nonisolated static func endAllBlocking() {
        guard #available(iOS 16.2, *) else { return }
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            for a in Activity<NowPlayingAttributes>.activities {
                await a.end(nil, dismissalPolicy: .immediate)
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1.5)
    }

    /// 启动时清掉上次异常退出留下的
    static func endAll() {
        guard #available(iOS 16.2, *) else { return }
        current = nil
        last = nil
        Task {
            for a in Activity<NowPlayingAttributes>.activities {
                await a.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
