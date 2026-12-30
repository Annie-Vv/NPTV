import SwiftUI

// 2.5.0 直播播放页的节目单（竖屏“节目”标签 + 横屏频道面板右栏共用）：
// - 能回看的频道：显示回看天数内的历史节目（默认 7 天），每个已开始的节目有“回看”
// - 不能回看的频道：显示今天已播的节目（灰色）+ 之后的节目
// - 正在播的节目标“直播中”；正在回看的节目标“回看中”；未开始的节目有预约铃铛
// - 打开时自动滚到正在播（或正在回看）的节目

struct LiveSchedule: View {
    @EnvironmentObject var store: Store
    @ObservedObject var player: PlayerController
    @ObservedObject private var reminders = ReminderCenter.shared
    /// 横屏面板样式（深色窄栏）；竖屏是整宽列表
    var land = false
    /// 点了回看（提示文字由调用方根据 playCatchup 的返回值显示）
    var onCatchup: (Programme) -> Void
    var onRemind: (Programme, Bool) -> Void = { _, _ in }

    private struct Row: Identifiable {
        let id: String
        let p: Programme
        let dayHeader: String?
    }

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd EEE"
        return f
    }()

    private func dayTitle(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return L("今天") }
        if cal.isDateInYesterday(d) { return L("昨天") }
        if cal.isDateInTomorrow(d) { return L("明天") }
        return Self.dayFmt.string(from: d)
    }

    /// 回看用哪条线路判断：当前线路
    private var lineURL: String? { player.currentURL ?? player.channel?.urls.first }

    private func rows(_ c: Channel, now: Date) -> [Row] {
        let all = store.programmes(for: c)
        let from: Date
        if c.supportsCatchup {
            let days = (lineURL.flatMap { Catchup.info(channel: c, lineURL: $0) }?.days).flatMap { $0 > 0 ? $0 : nil } ?? Catchup.defaultDays
            from = now.addingTimeInterval(-Double(days) * 86400)
        } else {
            from = Calendar.current.startOfDay(for: now)
        }
        var out: [Row] = []
        var lastDay: Date?
        let cal = Calendar.current
        for p in all where p.stop > from {
            let day = cal.startOfDay(for: p.start)
            let header: String? = (lastDay == nil || lastDay != day) ? dayTitle(p.start) : nil
            lastDay = day
            out.append(Row(id: "\(p.start.timeIntervalSince1970)|\(p.title)", p: p, dayHeader: header))
            if out.count > 1500 { break }
        }
        return out
    }

    private func isLive(_ p: Programme, _ now: Date) -> Bool { p.start <= now && now < p.stop }

    private func isReplaying(_ p: Programme) -> Bool {
        guard let cu = player.catchup, !cu.timeshift else { return false }
        return abs(cu.start.timeIntervalSince(p.start)) < 1 && cu.title == p.title
    }

    private func canReplay(_ c: Channel, _ p: Programme, _ now: Date) -> Bool {
        guard c.supportsCatchup, p.start < now, let u = lineURL else { return false }
        // 当前线路不行时看看别的线路能不能回看
        if Catchup.canPlay(channel: c, lineURL: u, start: p.start, now: now) { return true }
        return c.urls.contains { Catchup.canPlay(channel: c, lineURL: $0, start: p.start, now: now) }
    }

    var body: some View {
        let now = Date()
        Group {
            if let c = player.channel {
                let list = rows(c, now: now)
                if list.isEmpty {
                    VStack {
                        Spacer()
                        Text(L("这个频道暂时没有节目单"))
                            .font(land ? .subheadline : .body)
                            .foregroundColor(land ? .white.opacity(0.6) : .secondary)
                            .padding(14)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                if c.supportsCatchup && !land {
                                    Text(L("这个频道支持回看：点已播节目右边的“回看”"))
                                        .font(.caption2).foregroundColor(.secondary)
                                        .padding(.horizontal, 16).padding(.vertical, 6)
                                }
                                // 2.6.2：单频道节目单时间微调
                                EPGOffsetBar(channel: c, dark: land)
                                    .padding(.horizontal, land ? 12 : 16).padding(.vertical, 4)
                                ForEach(list) { r in
                                    if let h = r.dayHeader {
                                        Text(h)
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(land ? .white.opacity(0.5) : .secondary)
                                            .padding(.horizontal, land ? 12 : 16)
                                            .padding(.top, 12).padding(.bottom, 4)
                                    }
                                    row(c, r.p, now: now).id(r.id)
                                }
                            }
                            .padding(.bottom, 12)
                        }
                        .onAppear { scrollToCurrent(proxy, list, now: now) }
                        .onChange(of: c.name) { _ in scrollToCurrent(proxy, rows(c, now: Date()), now: Date()) }
                    }
                }
            } else {
                Spacer()
            }
        }
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy, _ list: [Row], now: Date) {
        let target = list.first(where: { isReplaying($0.p) }) ?? list.first(where: { isLive($0.p, now) })
            ?? list.first(where: { $0.p.start > now })
        guard let t = target else { return }
        DispatchQueue.main.async { proxy.scrollTo(t.id, anchor: .center) }
    }

    private static let hot = Color(red: 1, green: 0.35, blue: 0.45)

    private func timeColor(live: Bool, past: Bool) -> Color {
        if live { return Self.hot }
        if land { return Color.white.opacity(past ? 0.45 : 0.7) }
        return past ? Color.secondary.opacity(0.7) : Color.secondary
    }

    private func titleColor(live: Bool, replaying: Bool, past: Bool) -> Color {
        if live { return Self.hot }
        if replaying { return Color.orange }
        if land { return Color.white.opacity(past ? 0.6 : 1) }
        return past ? Color.secondary : Color.primary
    }

    @ViewBuilder
    private func row(_ c: Channel, _ p: Programme, now: Date) -> some View {
        let live = isLive(p, now)
        let replaying = isReplaying(p)
        let past = p.stop <= now
        let future = p.start > now
        let replayable = canReplay(c, p, now)
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(Fmt.hm.string(from: p.start))
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(timeColor(live: live, past: past))
                    if live {
                        Text(L("直播中")).font(.caption2.weight(.bold)).foregroundColor(Self.hot)
                    }
                    // 2.6.2：节目类型颜色标签
                    EPGGenreTag(title: p.title, channel: c.name, dark: land)
                    if replaying {
                        Text(L("回看中")).font(.caption2.weight(.bold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.9)))
                            .foregroundColor(.black)
                    }
                }
                Text(p.title)
                    .font(.subheadline.weight(live || replaying ? .semibold : .regular))
                    .foregroundColor(titleColor(live: live, replaying: replaying, past: past))
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            if replayable && !replaying {
                Button { onCatchup(p) } label: {
                    Text(L("回看")).font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().stroke(Color.orange.opacity(0.9), lineWidth: 1))
                        .foregroundColor(.orange)
                        .contentShape(Capsule())
                }
                .buttonStyle(PressStyle())
            } else if future {
                let on = reminders.isScheduled(channel: c.name, programme: p)
                Button {
                    reminders.toggle(channel: c.name, programme: p)
                    onRemind(p, !on)
                } label: {
                    Image(systemName: on ? "bell.fill" : "bell")
                        .font(.subheadline)
                        .foregroundColor(on ? .orange : (land ? .white.opacity(0.7) : .secondary))
                        .frame(width: 36, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(.horizontal, land ? 12 : 16)
        .padding(.vertical, land ? 10 : 9)
        .background(live || replaying ? Color.white.opacity(land ? 0.08 : 0.06) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { if replayable && !replaying { onCatchup(p) } }
        .overlay(alignment: .bottom) {
            Divider().background(Color.white.opacity(0.08)).padding(.leading, land ? 12 : 16)
        }
    }
}
