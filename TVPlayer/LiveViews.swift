import SwiftUI

// MARK: - 订阅编辑（L7）

/// 配置 › 订阅 › 编辑：名称 / 地址 / UA / Referer / 节目单地址 / 自动刷新
struct SubscriptionEditView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var sub: Subscription

    init(sub: Subscription) { _sub = State(initialValue: sub) }

    static let refreshOptions: [(Int, String)] = [(-1, "每次启动时"), (6, "每 6 小时"), (12, "每 12 小时"), (24, "每 24 小时"), (0, "只手动刷新")]
    static let uaPresets: [(String, String)] = [
        ("默认", ""),
        ("okhttp（TVBox）", "okhttp/3.15"),
        ("Chrome（电脑）", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"),
        ("Safari（iPhone）", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"),
        ("VLC", "VLC/3.0.20 LibVLC/3.0.20"),
    ]

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    var body: some View {
        NavigationView {
            Form {
                GlassSection {
                    field("tag", L("名称"), $sub.name)
                    if sub.isLocalFile {
                        HStack(spacing: 10) {
                            Image(systemName: "doc").foregroundColor(.secondary).frame(width: 20)
                            Text(URL(string: sub.url)?.lastPathComponent ?? sub.url).foregroundColor(.secondary).lineLimit(1)
                            Spacer()
                            Text(L("本地文件")).font(.caption).foregroundColor(.secondary)
                        }
                    } else {
                        field("link", L("订阅地址"), $sub.url, url: true)
                    }
                } header: { Text(L("订阅")) }

                GlassSection {
                    HStack(spacing: 10) {
                        Image(systemName: "globe").foregroundColor(.secondary).frame(width: 20)
                        TextField(L("User-Agent（留空用默认）"), text: $sub.ua)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Menu {
                            ForEach(0..<Self.uaPresets.count, id: \.self) { i in
                                Button(L(Self.uaPresets[i].0)) { sub.ua = Self.uaPresets[i].1 }
                            }
                        } label: {
                            Image(systemName: "chevron.down.circle").foregroundColor(.red)
                        }
                    }
                    field("arrowshape.turn.up.left", L("Referer（可不填）"), $sub.referer, url: true)
                } header: {
                    Text(L("请求头"))
                } footer: {
                    Text(L("拉取订阅时使用；也会加到每条没有自带请求头的线路上（播放、测速都带）。订阅里线路自带的 UA / Referer 优先。"))
                }

                GlassSection {
                    field("calendar", L("节目单地址（多个用逗号分隔）"), $sub.epgURL, url: true)
                } header: {
                    Text(L("节目单（EPG）"))
                } footer: {
                    Text(L("支持 .xml 和 .xml.gz。这里填的优先，订阅里自带的 x-tvg-url 也会一起合并。TXT 订阅可以在这里补节目单。"))
                }

                GlassSection {
                    Picker(L("自动刷新"), selection: $sub.autoRefreshHours) {
                        ForEach(0..<Self.refreshOptions.count, id: \.self) { i in
                            Text(L(Self.refreshOptions[i].1)).tag(Self.refreshOptions[i].0)
                        }
                    }
                    if let t = sub.lastFetched {
                        HStack { Text(L("上次成功刷新")); Spacer(); Text(Self.timeFmt.string(from: t)).foregroundColor(.secondary) }
                    }
                } header: { Text(L("刷新")) }
            }
            .modifier(ClearList())
            .background(AppBackground())
            .navigationTitle(L("编辑订阅"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("保存")) {
                        store.updateSubscription(sub)
                        dismiss()
                    }
                    .disabled(!urlValid)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var urlValid: Bool {
        let u = sub.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return u.hasPrefix("http://") || u.hasPrefix("https://") || u.hasPrefix("file://")
    }

    private func field(_ icon: String, _ ph: String, _ text: Binding<String>, url: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundColor(.secondary).frame(width: 20)
            TextField(ph, text: text)
                .keyboardType(url ? .URL : .default)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
    }
}

// MARK: - 线路与测速（M7）

/// 频道长按 › 线路与测速：线路名、协议、延迟；点一条设为首选；一键测速排序
struct LiveLinesSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let name: String
    @State private var sorting = false

    private var channel: Channel? { store.channel(named: name) }

    var body: some View {
        NavigationView {
            Form {
                if let c = channel {
                    GlassSection {
                        ForEach(Array(c.urls.enumerated()), id: \.element) { i, u in
                            Button {
                                store.preferredLine[c.name] = i
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: (store.preferredLine[c.name] ?? 0) == i ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor((store.preferredLine[c.name] ?? 0) == i ? .red : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(c.lineName(at: i) ?? LF("线路 %@", "\(i + 1)")).foregroundColor(.primary).font(.body.weight(.medium))
                                            if !c.headers(for: u).isEmpty {
                                                Text("UA").font(.system(size: 9, weight: .bold)).foregroundColor(.secondary)
                                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                                    .background(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5)))
                                            }
                                            if Catchup.info(channel: c, lineURL: u) != nil {
                                                Text(L("回看")).font(.system(size: 9, weight: .bold)).foregroundColor(.orange)
                                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                                    .background(RoundedRectangle(cornerRadius: 3).stroke(Color.orange.opacity(0.6)))
                                            }
                                        }
                                        Text(URL(string: u)?.host ?? u).font(.caption).foregroundColor(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    LatencyBadge(url: u)
                                LineHealthMark(url: u)
                                }
                            }
                        }
                    } header: {
                        Text(LF("%@ · %@ 条线路", c.name, "\(c.urls.count)"))
                    } footer: {
                        Text(L("点一条线路设为首选。“测速排序”会把延迟低的线路排到前面，首选线路始终排第一；换线失败时按这个顺序往下试。"))
                    }
                    GlassSection {
                        Button {
                            sorting = true
                            Task {
                                await store.sortLinesBySpeed(c)
                                sorting = false
                            }
                        } label: {
                            HStack {
                                Label(L("测速排序"), systemImage: "speedometer")
                                Spacer()
                                if sorting { ProgressView() }
                            }
                        }
                        .disabled(sorting || c.urls.count < 2)
                        if store.isSpeedSorted(c) {
                            Button(role: .destructive) { store.resetLineOrder(c) } label: {
                                Label(L("恢复订阅里的原始顺序"), systemImage: "arrow.uturn.backward")
                            }
                        }
                    } footer: {
                        if store.playerBusy {
                            Text(L("正在播放时测速结果会在关闭播放页后生效。"))
                        }
                    }
                } else {
                    Text(L("频道不存在")).foregroundColor(.secondary)
                }
            }
            .modifier(ClearList())
            .background(AppBackground())
            .navigationTitle(L("线路与测速"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(L("完成")) { dismiss() } }
            }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - 节目单 + 预约（H5）

/// 频道长按 › 节目单：今天及之后的节目，正在播的带进度；未开播的可以预约提醒；过去的节目标出能否回看
struct LiveEPGSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var reminders = ReminderCenter.shared
    let channel: Channel
    /// 点“回看”时调用（由 RootView 接到播放器；为 nil 时不显示回看按钮）
    var onCatchup: ((Channel, Programme) -> Void)? = nil

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 EEEE"
        return f
    }()

    private var days: [(Date, [Programme])] {
        let cal = Calendar.current
        let now = Date()
        let lineURL = channel.urls.first ?? ""
        let minStart: Date
        if channel.supportsCatchup, let ci = Catchup.info(channel: channel, lineURL: lineURL) {
            minStart = cal.startOfDay(for: now.addingTimeInterval(-Double(max(ci.days, 1)) * 86400))
        } else {
            minStart = cal.startOfDay(for: now)
        }
        let list = store.programmes(for: channel).filter { $0.stop > minStart }
        var out: [(Date, [Programme])] = []
        for p in list {
            let d = cal.startOfDay(for: p.start)
            if let i = out.firstIndex(where: { $0.0 == d }) { out[i].1.append(p) } else { out.append((d, [p])) }
        }
        return out
    }

    var body: some View {
        NavigationView {
            TimelineView(.periodic(from: .now, by: 60)) { ctx in
                ScrollViewReader { proxy in
                    List {
                        if days.isEmpty {
                            Text(L("没有这个频道的节目单。可以在“配置 › 编辑订阅”里填写节目单地址。")).foregroundColor(.secondary)
                        }
                        // 2.6.2：单频道节目单时间微调
                        if !store.programmes(for: channel).isEmpty || store.epgOffsets[channel.name] != nil {
                            EPGOffsetBar(channel: channel)
                        }
                        let ds = days
                        ForEach(0..<ds.count, id: \.self) { di in
                            let day = ds[di]
                            Section(header: Text(Self.dayFmt.string(from: day.0))) {
                                ForEach(day.1, id: \.self) { p in
                                    row(p, now: ctx.date).id(p.start)
                                }
                            }
                        }
                    }
                    .onAppear {
                        if let cur = store.nowNext(channel).now { proxy.scrollTo(cur.start, anchor: .center) }
                    }
                }
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(L("完成")) { dismiss() } }
            }
            .alert(L("没有通知权限"), isPresented: $reminders.permissionDenied) {
                Button(L("去设置")) {
                    if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                }
                Button(L("好"), role: .cancel) {}
            } message: {
                Text(L("请在系统设置里允许 NPTV 发送通知，预约才会提醒。"))
            }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder private func row(_ p: Programme, now: Date) -> some View {
        let live = p.start <= now && now < p.stop
        let past = p.stop <= now
        HStack(spacing: 10) {
            Text(Fmt.hm.string(from: p.start))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(live ? .red : .secondary)
                .frame(width: 48, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(p.title).font(.body.weight(live ? .semibold : .regular))
                        .foregroundColor(past ? .secondary : .primary).lineLimit(2)
                    EPGGenreTag(title: p.title, channel: channel.name)
                }
                if live {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.2))
                            Capsule().fill(Color.red).frame(width: g.size.width * progress(p, now))
                        }
                    }
                    .frame(height: 3)
                }
            }
            Spacer(minLength: 6)
            if live {
                Text(L("直播中")).font(.caption2.weight(.bold)).foregroundColor(.red)
            } else if past {
                if let cb = onCatchup, canCatchup(p) {
                    Button {
                        let ch = channel
                        dismiss()
                        // 等面板收起再打开播放页（同时弹两个会失败）
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { cb(ch, p) }
                    } label: {
                        Label(L("回看"), systemImage: "gobackward").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                } else if canCatchup(p) {
                    Text(L("可回看")).font(.caption2).foregroundColor(.orange)
                }
            } else {
                let on = reminders.isScheduled(channel: channel.name, programme: p)
                Button { reminders.toggle(channel: channel.name, programme: p) } label: {
                    Image(systemName: on ? "bell.fill" : "bell").foregroundColor(on ? .red : .secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }

    private func progress(_ p: Programme, _ d: Date) -> CGFloat {
        let total = p.stop.timeIntervalSince(p.start)
        return total > 0 ? CGFloat(min(max(d.timeIntervalSince(p.start) / total, 0), 1)) : 0
    }

    /// 任意一条线路能回看这个节目
    private func canCatchup(_ p: Programme) -> Bool {
        channel.urls.contains { Catchup.canPlay(channel: channel, lineURL: $0, start: p.start) }
    }
}
