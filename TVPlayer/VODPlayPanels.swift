import SwiftUI
import UIKit
import Combine

// 2.5.0 影视播放页的小面板：跳过片头片尾（H3）、睡眠定时按钮（M3）。

/// 跳过片头片尾：按剧记（源 + 影片 ID，换源后按片名），和腾讯视频 / 爱奇艺 / TVBox 一样
struct VODSkipPanel: View {
    @ObservedObject var session: VODPlayback
    @ObservedObject var player: VODPlayer
    let onClose: () -> Void
    @AppStorage(VODSkip.enabledKey) private var enabled = true
    @EnvironmentObject private var vod: VODStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("跳过片头片尾"), systemImage: "forward.end.alt").font(.headline)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(8)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    card {
                        Toggle(isOn: Binding(get: { enabled }, set: { enabled = $0; session.setSkipEnabled($0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("自动跳过片头片尾")).font(.subheadline.weight(.semibold))
                                Text(L("对所有剧生效；每部剧的时间单独记")).font(.caption).foregroundColor(.white.opacity(0.55))
                            }
                        }
                        .tint(Color(red: 1, green: 0.32, blue: 0.42))
                        Toggle(isOn: $vod.autoNext) {
                            Text(L("自动下一集")).font(.subheadline.weight(.semibold))
                        }
                        .tint(Color(red: 1, green: 0.32, blue: 0.42))
                    }
                    card {
                        Text(session.item.name).font(.subheadline.weight(.bold)).lineLimit(1)
                        row(L("片头"), session.skip.intro, hint: L("从这里开始播")) { d in
                            var s = session.skip; s.intro = max(0, s.intro + d); session.updateSkip(s)
                        }
                        Button {
                            var s = session.skip
                            s.intro = player.position.rounded()
                            session.updateSkip(s)
                            session.flash(LF("片头结束点：%@", VODSkip.text(s.intro)))
                        } label: { chipLabel(LF("设为片头结束点（%@）", VODPlayer.timeText(player.position)), "flag") }
                        .buttonStyle(PressStyle())
                        .disabled(player.position <= 0)
                        Divider().background(Color.white.opacity(0.15))
                        row(L("片尾"), session.skip.outro, hint: L("离结尾这么多时进入下一集")) { d in
                            var s = session.skip; s.outro = max(0, s.outro + d); session.updateSkip(s)
                        }
                        Button {
                            guard let o = VODSkip.outroFrom(position: player.position, duration: player.duration) else { return }
                            var s = session.skip
                            s.outro = o
                            session.updateSkip(s)
                            session.flash(LF("片尾开始点：结尾前 %@", VODSkip.text(o)))
                        } label: { chipLabel(LF("设为片尾开始点（%@）", VODPlayer.timeText(player.position)), "flag.checkered") }
                        .buttonStyle(PressStyle())
                        .disabled(player.duration <= 0 || player.position <= 0)
                        if !session.skip.isEmpty {
                            Button {
                                session.updateSkip(VODSkipSetting())
                                session.flash(L("已清除这部剧的片头片尾"))
                            } label: {
                                Text(L("清除这部剧的设置")).font(.caption.weight(.bold)).foregroundColor(.red)
                            }
                            .padding(.top, 2)
                        }
                    }
                    if SleepTimer.shared.stopAtEpisodeEnd {
                        Text(L("睡眠定时选了“本集结束后停止”时，到片尾会停止播放，不进下一集"))
                            .font(.caption).foregroundColor(.white.opacity(0.55))
                    }
                }
            }
        }
        .foregroundColor(.white)
        .padding(18)
    }

    private func row(_ title: String, _ v: Double, hint: String, _ change: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(hint).font(.caption2).foregroundColor(.white.opacity(0.5))
            }
            Spacer()
            step("minus") { change(-5) }
            Text(v > 0 ? VODSkip.text(v) : L("不跳")).font(.subheadline.monospacedDigit()).frame(minWidth: 52)
            step("plus") { change(5) }
        }
    }

    private func step(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.footnote.weight(.bold))
                .frame(width: 32, height: 28)
                .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(PressStyle())
    }

    private func chipLabel(_ t: String, _ icon: String) -> some View {
        Label(t, systemImage: icon).font(.caption.weight(.semibold))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Capsule().fill(Color.white.opacity(0.12)))
    }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) { c() }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}

/// 睡眠定时按钮（底栏）。用共享的 SleepTimerMenu；剩余时间按分钟显示、文字变了才刷新，
/// 播放进度每 0.5 秒刷新也不会重建这个按钮（.equatable()），打开着的菜单不闪
struct VODSleepButton: View, Equatable {
    @ObservedObject private var timer = SleepTimer.shared
    @State private var text = ""

    static func == (a: VODSleepButton, b: VODSleepButton) -> Bool { true }

    var body: some View {
        SleepTimerMenu(showEpisodeEnd: true) {
            HStack(spacing: 3) {
                Image(systemName: timer.isOn ? "moon.zzz.fill" : "moon.zzz")
                    .font(.system(size: 16, weight: .semibold))
                if timer.isOn && !text.isEmpty {
                    Text(text).font(.caption2.monospacedDigit().weight(.semibold))
                }
            }
            .foregroundColor(timer.isOn ? Color(red: 1, green: 0.8, blue: 0.4) : .white)
            .frame(minWidth: 36, minHeight: 36)
            .contentShape(Rectangle())
        }
        .onAppear { refresh() }
        .onReceive(timer.$endAt) { _ in DispatchQueue.main.async { refresh() } }
        .onReceive(timer.$stopAtEpisodeEnd) { _ in DispatchQueue.main.async { refresh() } }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { _ in refresh() }
    }

    private func refresh() {
        let t = Self.label(timer)
        if t != text { text = t }
    }

    /// “本集” / “29分”（不足 1 分钟显示“<1分”）
    @MainActor
    static func label(_ t: SleepTimer) -> String {
        if t.stopAtEpisodeEnd { return L("本集") }
        guard let e = t.endAt else { return "" }
        let s = e.timeIntervalSinceNow
        if s <= 0 { return "" }
        let m = Int((s / 60).rounded(.up))
        return s < 60 ? L("<1分") : LF("%@分", String(m))
    }
}
