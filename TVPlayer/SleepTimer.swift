import Foundation
import SwiftUI
import Combine

extension Notification.Name {
    /// 睡眠定时到点：直播 / 影视播放器收到后暂停并停止播放
    static let nptvSleepTimerFired = Notification.Name("nptvSleepTimerFired")
}

/// 2.5.0 睡眠定时（直播和影视共用一个，App 内只有一个定时）。
/// 到点只发通知，由各播放器自己停（VLC 停止仍走后台回收，不在这里碰播放器）。
@MainActor
final class SleepTimer: ObservableObject {
    static let shared = SleepTimer()
    /// 到点时间；nil = 没开
    @Published private(set) var endAt: Date?
    /// 本集 / 本节目结束后停（影视用：播完当前集就停）
    @Published var stopAtEpisodeEnd = false
    private var timer: Timer?

    static let presets = [15, 30, 45, 60, 90, 120]

    var isOn: Bool { endAt != nil || stopAtEpisodeEnd }

    func start(minutes: Int) {
        cancel()
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        endAt = end
        let t = Timer(timeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.fire() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func startAtEpisodeEnd() {
        cancel()
        stopAtEpisodeEnd = true
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        endAt = nil
        stopAtEpisodeEnd = false
    }

    /// 影视播放器在一集播完时调用：开了“本集结束后停”就触发
    func episodeEnded() {
        if stopAtEpisodeEnd { fire() }
    }

    func fire() {
        cancel()
        NotificationCenter.default.post(name: .nptvSleepTimerFired, object: nil)
    }

    /// 剩余时间文字，例如 “29:41”
    func remainingText(now: Date = Date()) -> String {
        if stopAtEpisodeEnd { return L("本集结束") }
        guard let e = endAt else { return "" }
        let s = max(0, Int(e.timeIntervalSince(now)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// 睡眠定时菜单（直播和影视播放页都用这一个）
struct SleepTimerMenu<MenuLabel: View>: View {
    @ObservedObject private var timer = SleepTimer.shared
    var showEpisodeEnd = false
    @ViewBuilder var label: () -> MenuLabel

    var body: some View {
        Menu {
            if timer.isOn {
                Button(role: .destructive) { timer.cancel() } label: { Label(L("关闭定时"), systemImage: "xmark") }
            }
            if showEpisodeEnd {
                Button { timer.startAtEpisodeEnd() } label: { Label(L("本集结束后停止"), systemImage: "film") }
            }
            ForEach(SleepTimer.presets, id: \.self) { m in
                Button { timer.start(minutes: m) } label: { Text(LF("%@ 分钟后停止", "\(m)")) }
            }
        } label: { label() }
    }
}
