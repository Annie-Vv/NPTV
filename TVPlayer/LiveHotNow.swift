import SwiftUI
import UIKit

// 2.6.0：首页「正在热播」+ 节目单全局搜索。都只用已经下载好的节目单（不额外请求网络）。

// MARK: - 正在热播

struct HotNowRow: View {
    @EnvironmentObject var store: Store
    let open: (Channel, [Channel]) -> Void

    init(open: @escaping (Channel, [Channel]) -> Void) { self.open = open }

    /// 收藏在前、再最近；都没有就取列表前面有节目单的频道。最多 16 个
    private func items(at d: Date) -> [(Channel, Programme)] {
        let chans = store.visibleChannels
        let byName = Dictionary(chans.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var picked: [Channel] = []
        var seen = Set<String>()
        for n in store.favorites + store.recents {
            if let c = byName[n], !seen.contains(n) { picked.append(c); seen.insert(n) }
        }
        var out: [(Channel, Programme)] = []
        for c in picked {
            if let p = store.nowNext(c, at: d).now { out.append((c, p)) }
            if out.count >= 16 { return out }
        }
        if out.count < 4 {
            for c in chans.prefix(80) where !seen.contains(c.name) {
                if let p = store.nowNext(c, at: d).now { out.append((c, p)) }
                if out.count >= 12 { break }
            }
        }
        return out
    }

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 60)) { ctx in
            let list = items(at: ctx.date)
            if !list.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "flame.fill").foregroundColor(.orange)
                        Text(L("正在热播")).font(.headline)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(list.indices, id: \.self) { i in
                                Button { open(list[i].0, list.map { $0.0 }) } label: { card(list[i].0, list[i].1, ctx.date) }
                                    .buttonStyle(PressStyle())
                            }
                        }
                        .padding(.horizontal, 2).padding(.vertical, 2)
                    }
                }
                .padding(.bottom, 6)
            }
        }
    }

    private func card(_ c: Channel, _ p: Programme, _ now: Date) -> some View {
        let prog = EPGSearch.progress(p, now: now)
        let left = max(Int(p.stop.timeIntervalSince(now) / 60), 0)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Logo(url: store.logoURL(for: c), name: c.name)
                    .frame(width: 36, height: 22)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.25)))
                Text(c.name).font(.caption.weight(.semibold)).foregroundColor(.secondary).lineLimit(1)
            }
            Text(p.title).font(.subheadline.weight(.semibold)).foregroundColor(.primary)
                .lineLimit(2).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            Spacer(minLength: 0)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    Capsule().fill(PlayerTheme.current.gradient)
                        .frame(width: max(g.size.width * prog, 3))
                }
            }
            .frame(height: 3)
            Text(LF("%@ 结束 · 还剩 %@ 分钟", EPGFormat.time(p.stop), "\(left)"))
                .font(.caption2).foregroundColor(.secondary).lineLimit(1)
        }
        .padding(10)
        .frame(width: 168, height: 112)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.secondary.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.secondary.opacity(0.15), lineWidth: 0.5))
    }
}

enum EPGFormat {
    static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    static func day(_ d: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return L("今天") }
        if let t = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(d, inSameDayAs: t) { return L("明天") }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return L("昨天") }
        let f = DateFormatter()
        f.dateFormat = "M/d"
        return f.string(from: d)
    }
}

// MARK: - 节目单全局搜索

struct EPGSearchList: View {
    @EnvironmentObject var store: Store
    @ObservedObject private var reminders = ReminderCenter.shared
    let query: String
    let open: (Channel, [Channel]) -> Void
    let catchup: ((Channel, Programme) -> Void)?
    @State private var hits: [EPGHit] = []
    @State private var searching = false
    @State private var note: String?

    init(query: String, open: @escaping (Channel, [Channel]) -> Void, catchup: ((Channel, Programme) -> Void)?) {
        self.query = query; self.open = open; self.catchup = catchup
    }

    var body: some View {
        Group {
            if store.epg.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(L("还没有节目单")).foregroundColor(.secondary)
                    Text(L("订阅里带 x-tvg-url，或在订阅设置里填节目单地址后就能搜节目。")).font(.caption).foregroundColor(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal, 30)
                    Spacer()
                }
            } else if query.trimmingCharacters(in: .whitespaces).isEmpty {
                VStack { Spacer(); Text(L("输入节目名，例如“新闻联播”")).foregroundColor(.secondary); Spacer() }
            } else if hits.isEmpty {
                VStack { Spacer(); if searching { ProgressView() } else { Text(LF("节目单里没有“%@”", query)).foregroundColor(.secondary) }; Spacer() }
            } else {
                List {
                    ForEach(hits, id: \.self) { h in row(h) }
                }
                .listStyle(.plain)
                .modifier(ClearList())
            }
        }
        .task(id: query + "|\(store.epg.count)") { await run() }
        .overlay(alignment: .bottom) {
            if let n = note {
                Text(n).font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassBG(.capsule)
                    .padding(.bottom, 20)
            }
        }
    }

    private func run() async {
        let q = query
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else { hits = []; return }
        searching = true
        // 输入停顿 0.3 秒再搜
        try? await Task.sleep(nanoseconds: 300_000_000)
        if Task.isCancelled { return }
        let chans = store.visibleChannels
        let data = chans.map { (channel: $0.name, programmes: store.programmes(for: $0)) }
        let r = await Task.detached(priority: .userInitiated) { EPGSearch.search(q, in: data) }.value
        if Task.isCancelled { return }
        hits = r
        searching = false
    }

    private func canCatchup(_ c: Channel, _ p: Programme) -> Bool {
        catchup != nil && c.urls.contains { Catchup.canPlay(channel: c, lineURL: $0, start: p.start) }
    }

    @ViewBuilder private func row(_ h: EPGHit) -> some View {
        let c = store.channel(named: h.channel)
        let p = h.programme
        HStack(spacing: 10) {
            if let c { Logo(url: store.logoURL(for: c), name: c.name).frame(width: 44, height: 28) }
            VStack(alignment: .leading, spacing: 3) {
                Text(p.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                HStack(spacing: 6) {
                    Text(h.channel)
                    Text(EPGFormat.day(p.start) + " " + EPGFormat.time(p.start) + "–" + EPGFormat.time(p.stop))
                }
                .font(.caption).foregroundColor(.secondary).lineLimit(1)
                if h.state == .live {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.25))
                            Capsule().fill(PlayerTheme.current.gradient).frame(width: max(g.size.width * EPGSearch.progress(p), 3))
                        }
                    }
                    .frame(height: 3)
                }
            }
            Spacer()
            if let c {
                switch h.state {
                case .live:
                    Button(L("播放")) { open(c, [c]) }
                        .font(.caption.weight(.bold)).buttonStyle(.borderedProminent).tint(PlayerTheme.current.color)
                case .upcoming:
                    let on = reminders.isScheduled(channel: c.name, programme: p)
                    Button(on ? L("已预约") : L("预约")) {
                        reminders.toggle(channel: c.name, programme: p)
                        flash(on ? L("已取消预约") : L("已预约，开播前提醒"))
                    }
                    .font(.caption.weight(.bold)).buttonStyle(.bordered).tint(on ? .gray : .orange)
                case .past:
                    if canCatchup(c, p), let cb = catchup {
                        Button(L("回看")) { cb(c, p) }
                            .font(.caption.weight(.bold)).buttonStyle(.bordered).tint(.blue)
                    } else {
                        Text(L("已播出")).font(.caption2).foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 3)
        .listRowBackground(Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            guard let c else { return }
            if h.state == .past, canCatchup(c, p), let cb = catchup { cb(c, p) } else { open(c, [c]) }
        }
    }

    private func flash(_ s: String) {
        withAnimation { note = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { if note == s { note = nil } } }
    }
}
