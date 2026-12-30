import SwiftUI
import UIKit

// 2.5.0：设置 › 小组件与快捷指令（说明 + 状态），以及 iPad 分栏布局辅助。

struct AppIntegrationView: View {
    @State private var copied: String?

    private var shared: Bool { WidgetBridge.isShared }

    var body: some View {
        Form {
            GlassSection {
                HStack(spacing: 10) {
                    Image(systemName: shared ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(shared ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shared ? L("App Group 可用：小组件能显示收藏和上次观看") : L("App Group 不可用：小组件只显示“打开 NPTV”入口"))
                            .fixedSize(horizontal: false, vertical: true)
                        if shared {
                            Text(WidgetBridge.groupID).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            } header: { Text(L("桌面小组件")) } footer: {
                Text(L("长按桌面空白处 → 左上角“+”/“编辑” → 搜索 NPTV，可添加小 / 中尺寸桌面小组件和锁屏小组件（需要 iOS 16.2 以上）。中尺寸可直接点收藏的频道开播。") + "\n" +
                     L("收藏要显示在小组件上，签名时需要给 App 和小组件同一个 App Group（Sideloadly / AltStore 等一般会自动处理；部分自签工具会去掉 App Group）。"))
            }

            GlassSection {
                phrase(L("用 NPTV 看直播"))
                phrase(L("用 NPTV 播放频道"))
                phrase(L("用 NPTV 搜索影视"))
            } header: { Text(L("Siri 与快捷指令")) } footer: {
                Text(versionNote)
            }

            GlassSection {
                urlRow(L("播放频道"), DeepLink.play("CCTV-1").absoluteString)
                urlRow(L("打开分组"), DeepLink.group(L("央视")).absoluteString)
                urlRow(L("影视搜索"), DeepLink.vodSearch(L("片名")).absoluteString)
            } header: { Text(L("URL Scheme")) } footer: {
                Text(L("在“快捷指令”里用“打开 URL”动作，把频道名 / 片名换成你要的即可，iOS 15 也能用。点一行复制。") + (copied == nil ? "" : "\n" + LF("已复制：%@", copied ?? "")))
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("小组件与快捷指令"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var versionNote: String {
        if #available(iOS 16.0, *) {
            return L("直接对 Siri 说上面的话，Siri 会问频道名或片名。也可以在“快捷指令” App 里找到 NPTV 的“播放直播频道”“搜索影视”动作，填好频道名后加到主屏幕。")
        }
        return L("Siri 免设置短语和快捷指令动作需要 iOS 16 以上；当前系统可以用下面的 URL Scheme。")
    }

    private func phrase(_ t: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "mic.fill").foregroundColor(.purple).frame(width: 22)
            Text("“\(t)”")
        }
    }

    private func urlRow(_ title: String, _ url: String) -> some View {
        Button {
            UIPasteboard.general.string = url
            copied = url
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundColor(.primary)
                Text(url).font(.caption.monospaced()).foregroundColor(.secondary).lineLimit(2)
            }
        }
    }
}

// MARK: - iPad 分栏（L2）

extension View {
    /// iOS 18+：TabView 在 iPad 上可切换为侧边栏（.sidebarAdaptable），iPhone 上仍是底部标签栏。
    /// iOS 15–17 保持原样（标签栏），不影响旧系统。用在 RootView 的 iOS 18 分支 TabView 上。
    @ViewBuilder
    func nptvSidebarAdaptable() -> some View {
        if #available(iOS 18.0, *) {
            self.tabViewStyle(.sidebarAdaptable)
        } else {
            self
        }
    }
}
