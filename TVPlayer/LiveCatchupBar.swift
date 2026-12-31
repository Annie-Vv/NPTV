import SwiftUI

// 2.5.0 直播回看 / 时移的播放条（地址拼接在 LiveCatchup.swift 的 Catchup 里）。

/// 回看进度：每秒走一次，只有进度条订阅它，播放页其他部分不跟着每秒重绘
@MainActor
final class CatchupClock: ObservableObject {
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var paused = false

    func set(position p: Double, duration d: Double, paused pa: Bool = false) {
        let p2 = p.rounded(), d2 = d.rounded()
        if position != p2 { position = p2 }
        if duration != d2 { duration = d2 }
        if paused != pa { paused = pa }
    }

    func reset() { set(position: 0, duration: 0, paused: false) }

    /// 1:02:03 / 12:34
    static func text(_ s: Double) -> String {
        let t = max(0, Int(s))
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

/// 回看 / 时移播放条：标记 + 节目名 + 进度条（拖动时只预览，松手才跳）+ 暂停 + 返回直播
struct LiveCatchupBar: View {
    @ObservedObject var player: PlayerController
    @ObservedObject var clock: CatchupClock
    var compact = false
    var locked = false   // 2.6.3 锁定时进度条和按钮全部失效
    var onInteract: () -> Void = {}
    @State private var dragValue: Double?

    var body: some View {
        if let cu = player.catchup {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Text(cu.timeshift ? L("时移中") : L("回看中"))
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.orange.opacity(0.9)))
                        .foregroundColor(.black)
                    Text(cu.timeshift ? behindText : cu.title + "  " + Fmt.hm.string(from: cu.start) + "–" + Fmt.hm.string(from: cu.end))
                        .font(.caption.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        onInteract()
                        player.backToLive()
                    } label: {
                        Label(L("返回直播"), systemImage: "dot.radiowaves.left.and.right")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .glassControl(.capsule, opacity: 0.5)
                    }
                    .buttonStyle(PressStyle())
                }
                HStack(spacing: 10) {
                    Button {
                        onInteract()
                        player.togglePause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.body.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .glassControl(.circle, opacity: 0.45)
                    }
                    .buttonStyle(PressStyle())
                    Text(CatchupClock.text(dragValue ?? clock.position))
                        .font(.caption2.monospacedDigit())
                    Slider(value: Binding(get: { dragValue ?? clock.position },
                                          set: { dragValue = $0 }),
                           in: 0...max(clock.duration, 1),
                           onEditingChanged: { editing in
                               onInteract()
                               if !editing, let v = dragValue {
                                   player.seekCatchup(to: v)
                                   // 等新位置的进度回来再放开，避免进度条先跳回旧位置
                                   DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { dragValue = nil }
                               }
                           })
                        .tint(.orange)
                    Text(CatchupClock.text(clock.duration))
                        .font(.caption2.monospacedDigit())
                        .opacity(0.75)
                }
            }
            .foregroundColor(.white)
            .padding(.horizontal, compact ? 10 : 16).padding(.vertical, compact ? 6 : 10)
            .glassBG(.roundedRect(cornerRadius: 18))
            .disabled(locked)
        }
    }

    /// 时移：落后直播多久
    private var behindText: String {
        let behind = max(0, clock.duration - clock.position)
        return LF("比直播晚 %@", CatchupClock.text(behind))
    }
}
