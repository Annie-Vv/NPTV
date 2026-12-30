import WidgetKit
import SwiftUI

// 2.5.0：桌面 / 锁屏小组件 —— 收藏频道一键开播。
// 数据来自 App 通过 App Group 写入的 WidgetBridge（收藏 + 上次观看）。
// 自签 / 侧载时签名工具常常去掉 App Group：这时读不到数据，小组件只显示“打开 NPTV”固定入口和说明。
// 点频道走 nptv://play?name=…（DeepLink.play），App 里由 DeepLinkCenter 处理。

struct FavoritesEntry: TimelineEntry {
    let date: Date
    let shared: Bool
    let favorites: [WidgetChannel]
    let last: WidgetChannel?
}

struct FavoritesProvider: TimelineProvider {
    func placeholder(in context: Context) -> FavoritesEntry {
        FavoritesEntry(date: Date(), shared: true,
                       favorites: [WidgetChannel(name: "CCTV-1", logo: "", group: ""),
                                   WidgetChannel(name: "CCTV-13", logo: "", group: ""),
                                   WidgetChannel(name: "湖南卫视", logo: "", group: ""),
                                   WidgetChannel(name: "浙江卫视", logo: "", group: "")],
                       last: WidgetChannel(name: "CCTV-1", logo: "", group: ""))
    }

    func getSnapshot(in context: Context, completion: @escaping (FavoritesEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FavoritesEntry>) -> Void) {
        // App 收藏 / 播放变化时会主动 reloadTimelines；这里再兜底每 6 小时刷新一次
        let next = Date().addingTimeInterval(6 * 3600)
        completion(Timeline(entries: [current()], policy: .after(next)))
    }

    private func current() -> FavoritesEntry {
        let shared = WidgetBridge.isShared
        return FavoritesEntry(date: Date(), shared: shared,
                              favorites: shared ? WidgetBridge.load() : [],
                              last: shared ? WidgetBridge.loadLast() : nil)
    }
}

struct FavoritesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetBridge.favoritesKind, provider: FavoritesProvider()) { entry in
            FavoritesWidgetView(entry: entry)
        }
        .configurationDisplayName("NPTV 收藏频道")
        .description("收藏的频道和上次观看，一点就开播。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

private let widgetGradient = LinearGradient(colors: [Color(red: 0.16, green: 0.1, blue: 0.22), Color(red: 0.08, green: 0.06, blue: 0.12)],
                                            startPoint: .topLeading, endPoint: .bottomTrailing)

private extension View {
    /// iOS 17+ 必须用 containerBackground，否则小组件显示“请采用 containerBackground API”
    @ViewBuilder
    func nptvWidgetBackground(accessory: Bool) -> some View {
        if #available(iOS 17.0, *) {
            if accessory {
                self.containerBackground(for: .widget) { Color.clear }
            } else {
                self.containerBackground(for: .widget) { widgetGradient }
            }
        } else {
            if accessory {
                self
            } else {
                self.padding().background(widgetGradient)
            }
        }
    }
}

struct FavoritesWidgetView: View {
    let entry: FavoritesEntry
    @Environment(\.widgetFamily) private var family

    /// 单个入口（小尺寸 / 锁屏）播放哪个台：上次观看优先，其次第一个收藏
    private var primary: WidgetChannel? { entry.last ?? entry.favorites.first }

    var body: some View {
        switch family {
        case .systemMedium:
            medium.nptvWidgetBackground(accessory: false)
        case .accessoryCircular:
            circular.nptvWidgetBackground(accessory: true)
                .widgetURL(primary.map { DeepLink.play($0.name) })
        case .accessoryRectangular:
            rectangular.nptvWidgetBackground(accessory: true)
                .widgetURL(primary.map { DeepLink.play($0.name) })
        default:
            small.nptvWidgetBackground(accessory: false)
                .widgetURL(primary.map { DeepLink.play($0.name) })
        }
    }

    // MARK: 小尺寸：上次观看（没有就第一个收藏）

    private var small: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "play.tv.fill").foregroundColor(.red)
                Text("NPTV").font(.caption.weight(.heavy)).foregroundColor(.white)
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
            if let c = primary {
                ChannelBadge(name: c.name, size: 46)
                Text(entry.last != nil ? "上次观看" : "收藏")
                    .font(.caption2).foregroundColor(.white.opacity(0.6))
                Text(c.name).font(.subheadline.weight(.semibold)).foregroundColor(.white).lineLimit(1)
            } else {
                Text("打开 NPTV").font(.headline).foregroundColor(.white)
                Text(entry.shared ? "收藏频道后显示在这里" : "需签名支持 App Group 才能显示收藏")
                    .font(.caption2).foregroundColor(.white.opacity(0.6))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: 中尺寸：最多 4 个收藏，每个都能单独点

    private var medium: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "play.tv.fill").foregroundColor(.red)
                Text("NPTV 收藏").font(.caption.weight(.heavy)).foregroundColor(.white)
                Spacer(minLength: 4)
                if let l = entry.last {
                    Link(destination: DeepLink.play(l.name)) {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.arrow.circlepath")
                            Text(l.name).lineLimit(1)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white.opacity(0.75))
                    }
                }
            }
            if entry.favorites.isEmpty {
                Spacer(minLength: 0)
                Text("打开 NPTV").font(.headline).foregroundColor(.white)
                Text(entry.shared ? "在 NPTV 里收藏频道后，这里可以一键开播" : "需签名支持 App Group 才能显示收藏（自签工具去掉 App Group 时只能显示这个入口）")
                    .font(.caption).foregroundColor(.white.opacity(0.6))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(entry.favorites.prefix(4))) { c in
                        Link(destination: DeepLink.play(c.name)) {
                            VStack(spacing: 5) {
                                ChannelBadge(name: c.name, size: 50)
                                Text(c.name).font(.caption2).foregroundColor(.white.opacity(0.85)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    // 不足 4 个时补空位，保持排版
                    ForEach(0..<max(0, 4 - entry.favorites.count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: 锁屏

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: "play.tv.fill").font(.system(size: 14, weight: .bold))
                if let c = primary {
                    Text(shortName(c.name)).font(.system(size: 10, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            .padding(4)
        }
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "play.tv.fill")
                Text("NPTV").font(.headline)
            }
            if let c = primary {
                Text(c.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(entry.last != nil ? "上次观看 · 点按开播" : "收藏 · 点按开播").font(.caption).lineLimit(1)
            } else {
                Text(entry.shared ? "打开 NPTV" : "打开 NPTV · 需 App Group").font(.caption).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shortName(_ name: String) -> String {
        let n = name.replacingOccurrences(of: "卫视", with: "")
        return String(n.prefix(n.hasPrefix("CCTV") ? 7 : 3))
    }
}
