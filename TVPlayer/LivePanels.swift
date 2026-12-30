import SwiftUI

// 2.5.0 直播播放页的小面板：数字选台、更多、睡眠定时剩余时间。
// 和线路面板一样是自己画的面板（不用系统菜单），播放中的状态刷新不会让它闪。

/// 面板外框：标题 + 关闭
private struct PanelHeader: View {
    let title: String
    let onClose: () -> Void
    var body: some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(8)
                    .background(Circle().fill(Color.white.opacity(0.12)))
            }
        }
    }
}

// MARK: 数字选台

/// 输入频道号（当前列表里的序号，从 1 开始），停手 1.5 秒自动换台
struct LiveNumberPad: View {
    let channels: [Channel]
    let onPick: (Int) -> Void
    let onClose: () -> Void
    @State private var digits = ""
    @State private var jumpTask: Task<Void, Never>?

    private var target: Channel? {
        guard let n = Int(digits), n >= 1, n <= channels.count else { return nil }
        return channels[n - 1]
    }

    var body: some View {
        VStack(spacing: 12) {
            PanelHeader(title: L("数字选台"), onClose: { jumpTask?.cancel(); onClose() })
            VStack(spacing: 4) {
                Text(digits.isEmpty ? "--" : digits)
                    .font(.system(size: 38, weight: .bold, design: .rounded).monospacedDigit())
                Text(target?.name ?? (digits.isEmpty ? LF("共 %@ 个频道", "\(channels.count)") : L("没有这个频道号")))
                    .font(.subheadline)
                    .foregroundColor(target == nil && !digits.isEmpty ? .orange : .white.opacity(0.75))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "⌫", "0", "↵"]
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(keys, id: \.self) { k in
                    Button { press(k) } label: {
                        Group {
                            if k == "⌫" { Image(systemName: "delete.left") }
                            else if k == "↵" { Image(systemName: "checkmark") }
                            else { Text(k) }
                        }
                        .font(.title3.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(k == "↵" ? 0.2 : 0.1)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                }
            }
            Text(L("输入频道号，停手 1.5 秒自动换台")).font(.caption2).foregroundColor(.white.opacity(0.55))
        }
        .foregroundColor(.white)
        .padding(18)
        .glassBG(.roundedRect(cornerRadius: 26))
        .onDisappear { jumpTask?.cancel() }
    }

    private func press(_ k: String) {
        switch k {
        case "⌫":
            if !digits.isEmpty { digits.removeLast() }
            scheduleJump()
        case "↵":
            jump()
        default:
            guard digits.count < 4 else { return }
            digits += k
            // 再多输一位就超出频道数：直接换
            if let n = Int(digits), n * 10 > channels.count, target != nil { jump(); return }
            scheduleJump()
        }
    }

    private func scheduleJump() {
        jumpTask?.cancel()
        guard !digits.isEmpty else { return }
        jumpTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            jump()
        }
    }

    private func jump() {
        jumpTask?.cancel()
        guard let n = Int(digits), n >= 1, n <= channels.count else { return }
        digits = ""
        onPick(n - 1)
    }
}

// MARK: 更多

struct LiveMorePanel: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var sleep = SleepTimer.shared
    let onPrevious: () -> Void
    let onMultiView: () -> Void
    let onLog: () -> Void
    let onClose: () -> Void
    /// 2.6.0：截图 / GIF 片段
    var onSnapshot: (() -> Void)? = nil
    var onGIF: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelHeader(title: L("更多"), onClose: onClose).padding(.bottom, 4)
            if let s = onSnapshot { row("camera.viewfinder", L("截图"), L("存相册或分享"), action: s) }
            if let g = onGIF { row("film.stack", L("录 GIF 片段"), L("往后录 5 秒"), action: g) }
            if let p = player.previousChannel {
                row("arrow.uturn.backward", L("回上一台"), p.name, action: onPrevious)
            }
            SleepTimerMenu {
                rowLabel("moon.zzz", L("睡眠定时"), sleep.isOn ? sleepText : L("关"), tint: sleep.isOn ? .orange : nil)
            }
            row("square.grid.2x2", L("多画面同看"), L("2 或 4 个频道同时看"), action: onMultiView)
            row("doc.text.magnifyingglass", L("查看日志"), L("直播运行日志"), action: onLog)
        }
        .foregroundColor(.white)
        .padding(18)
        .glassBG(.roundedRect(cornerRadius: 26))
    }

    private var sleepText: String {
        LF("%@ 后停止", sleep.remainingText())
    }

    private func row(_ icon: String, _ title: String, _ sub: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { rowLabel(icon, title, sub) }
            .buttonStyle(PressStyle())
    }

    private func rowLabel(_ icon: String, _ title: String, _ sub: String, tint: Color? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.body.weight(.semibold)).frame(width: 26)
                .foregroundColor(tint ?? .white)
            Text(title).font(.body.weight(.medium))
            Spacer(minLength: 6)
            Text(sub).font(.caption).foregroundColor(tint ?? .white.opacity(0.6)).lineLimit(1)
            Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundColor(.white.opacity(0.4))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 12).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
        .contentShape(Rectangle())
    }
}

// MARK: 睡眠定时剩余时间（控制栏上的小标）

struct LiveSleepBadge: View {
    @ObservedObject private var sleep = SleepTimer.shared
    var body: some View {
        if sleep.isOn {
            TimelineView(.periodic(from: Date(), by: 1)) { ctx in
                HStack(spacing: 3) {
                    Image(systemName: "moon.zzz.fill").font(.caption2)
                    Text(sleep.remainingText(now: ctx.date)).font(.caption2.monospacedDigit())
                }
                .foregroundColor(.orange)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.45)))
            }
        }
    }
}
