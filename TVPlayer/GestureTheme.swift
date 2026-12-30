import SwiftUI
import UIKit

// 2.6.0：播放手势自定义 + 播放器主题色。
// 主题色只改播放器的强调色（进度条、选中状态、按钮着色），液态玻璃规则不变：只用在导航 / 按钮 / 控件上，不上列表行。

enum PlayerTheme: String, CaseIterable, Identifiable {
    case red, pink, orange, gold, green, teal, blue, purple
    var id: String { rawValue }

    static var current: PlayerTheme {
        PlayerTheme(rawValue: UserDefaults.standard.string(forKey: "playerTheme") ?? "") ?? .red
    }

    var title: String {
        switch self {
        case .red: return L("胭脂红")
        case .pink: return L("樱花粉")
        case .orange: return L("落日橙")
        case .gold: return L("琥珀金")
        case .green: return L("薄荷绿")
        case .teal: return L("湖水青")
        case .blue: return L("天空蓝")
        case .purple: return L("葡萄紫")
        }
    }

    var color: Color {
        switch self {
        case .red: return Color(red: 0.95, green: 0.25, blue: 0.4)
        case .pink: return Color(red: 1.0, green: 0.42, blue: 0.68)
        case .orange: return Color(red: 1.0, green: 0.5, blue: 0.18)
        case .gold: return Color(red: 0.95, green: 0.72, blue: 0.2)
        case .green: return Color(red: 0.2, green: 0.8, blue: 0.55)
        case .teal: return Color(red: 0.15, green: 0.72, blue: 0.82)
        case .blue: return Color(red: 0.25, green: 0.55, blue: 1.0)
        case .purple: return Color(red: 0.62, green: 0.4, blue: 1.0)
        }
    }

    var secondary: Color {
        switch self {
        case .red: return .pink
        case .pink: return Color(red: 1, green: 0.62, blue: 0.75)
        case .orange: return .yellow
        case .gold: return .orange
        case .green: return .teal
        case .teal: return .blue
        case .blue: return .cyan
        case .purple: return .pink
        }
    }

    var gradient: LinearGradient {
        LinearGradient(colors: [color, secondary], startPoint: .leading, endPoint: .trailing)
    }
}

// MARK: 直播手势

/// 横屏左右滑
enum LiveHSwipe: String, CaseIterable, Identifiable {
    case list, zap, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .list: return L("打开 / 收起频道列表")
        case .zap: return L("换台（左滑下一台）")
        case .off: return L("关闭")
        }
    }
}

enum LiveDoubleTap: String, CaseIterable, Identifiable {
    case off, pause, fav, line, list
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return L("关闭")
        case .pause: return L("暂停 / 继续")
        case .fav: return L("收藏 / 取消收藏")
        case .line: return L("切换线路")
        case .list: return L("打开频道列表")
        }
    }
}

enum LiveLongPress: String, CaseIterable, Identifiable {
    case off, lines, more, snapshot
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return L("关闭")
        case .lines: return L("打开线路面板")
        case .more: return L("打开“更多”面板")
        case .snapshot: return L("截图")
        }
    }
}

// MARK: 影视手势

enum VODVertical: String, CaseIterable, Identifiable {
    case brightness, volume, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .brightness: return L("亮度")
        case .volume: return L("音量")
        case .off: return L("关闭")
        }
    }
}

enum VODHSwipe: String, CaseIterable, Identifiable {
    case seek, off
    var id: String { rawValue }
    var title: String { self == .seek ? L("拖动进度") : L("关闭") }
}

enum VODDoubleTap: String, CaseIterable, Identifiable {
    case pause, seek, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .pause: return L("暂停 / 继续")
        case .seek: return L("左侧快退、右侧快进")
        case .off: return L("关闭")
        }
    }
}

/// 单击 / 双击：双击关闭时只挂单击（单击不用等双击判定，立即响应）
struct TapGestures: ViewModifier {
    let doubleOn: Bool
    let single: () -> Void
    let double: () -> Void

    func body(content: Content) -> some View {
        if doubleOn {
            content.onTapGesture(count: 2, perform: double).onTapGesture(perform: single)
        } else {
            content.onTapGesture(perform: single)
        }
    }
}

// MARK: 设置页

struct PlayerGestureThemeSection: View {
    @AppStorage("playerTheme") private var theme = PlayerTheme.red.rawValue
    @AppStorage("gLiveH") private var liveH = LiveHSwipe.list.rawValue
    @AppStorage("gLiveDouble") private var liveDouble = LiveDoubleTap.off.rawValue
    @AppStorage("gLiveLong") private var liveLong = LiveLongPress.off.rawValue
    @AppStorage("gVodL") private var vodL = VODVertical.brightness.rawValue
    @AppStorage("gVodR") private var vodR = VODVertical.volume.rawValue
    @AppStorage("gVodH") private var vodH = VODHSwipe.seek.rawValue
    @AppStorage("gVodDouble") private var vodDouble = VODDoubleTap.pause.rawValue
    @AppStorage("gVodSeekStep") private var seekStep = 10
    @AppStorage("vodHoldRate") private var holdRate: Double = 2

    init() {}

    var body: some View {
        Group {
            GlassSection {
                menu(L("横屏左右滑"), "arrow.left.and.right", $liveH, LiveHSwipe.allCases.map { ($0.rawValue, $0.title) })
                menu(L("双击画面"), "hand.tap", $liveDouble, LiveDoubleTap.allCases.map { ($0.rawValue, $0.title) })
                menu(L("长按画面"), "hand.point.up.left", $liveLong, LiveLongPress.allCases.map { ($0.rawValue, $0.title) })
            } header: { Text(L("直播：点按与横滑")) } footer: {
                Text(L("双击关闭时单击立即响应；打开双击后单击会稍等一下以区分双击。"))
            }
            GlassSection {
                menu(L("左半边上下滑"), "sun.max", $vodL, VODVertical.allCases.map { ($0.rawValue, $0.title) })
                menu(L("右半边上下滑"), "speaker.wave.2", $vodR, VODVertical.allCases.map { ($0.rawValue, $0.title) })
                menu(L("左右滑"), "arrow.left.and.right", $vodH, VODHSwipe.allCases.map { ($0.rawValue, $0.title) })
                menu(L("双击画面"), "hand.tap", $vodDouble, VODDoubleTap.allCases.map { ($0.rawValue, $0.title) })
                if vodDouble == VODDoubleTap.seek.rawValue {
                    Picker(selection: $seekStep) {
                        ForEach([5, 10, 15, 30], id: \.self) { s in Text(LF("%@ 秒", "\(s)")).tag(s) }
                    } label: { Label(L("快进快退步长"), systemImage: "goforward") }
                    .pickerStyle(.menu)
                }
                Picker(selection: $holdRate) {
                    Text(L("关闭")).tag(0.0)
                    Text("1.5×").tag(1.5)
                    Text("2×").tag(2.0)
                    Text("3×").tag(3.0)
                } label: { Label(L("长按倍速"), systemImage: "hare") }
                .pickerStyle(.menu)
            } header: { Text(L("影视")) }
            GlassSection {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
                    ForEach(PlayerTheme.allCases) { t in
                        Button { theme = t.rawValue } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    Circle().fill(t.gradient).frame(width: 34, height: 34)
                                    if theme == t.rawValue {
                                        Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundColor(.white)
                                    }
                                }
                                Text(t.title).font(.caption2).foregroundColor(.primary).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)
            } header: { Text(L("播放器主题色")) } footer: {
                Text(L("用在进度条、选中的分组 / 线路、播放按钮等强调色上，直播和影视共用。"))
            }
        }
    }

    private func menu(_ title: String, _ icon: String, _ sel: Binding<String>, _ opts: [(String, String)]) -> some View {
        Picker(selection: sel) {
            ForEach(opts.indices, id: \.self) { i in Text(opts[i].1).tag(opts[i].0) }
        } label: { Label(title, systemImage: icon) }
        .pickerStyle(.menu)
    }
}
