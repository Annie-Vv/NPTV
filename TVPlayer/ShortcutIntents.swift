import Foundation
#if canImport(AppIntents)
import AppIntents

// 2.5.0（M6）：快捷指令 / Siri。
// iOS 16+ 用 App Intents：“用 NPTV 看直播”→ Siri 问频道名 → 打开 App 播放；也可以在“快捷指令”App 里直接填频道名。
// iOS 15 没有 App Intents：用 URL Scheme（nptv://play?name=CCTV-1），快捷指令里“打开 URL”即可。
// 两条路都汇到 DeepLinkCenter（RootView 处理）。
// 注：AppIntents / ActivityKit 在 project.yml 里是弱链接（-weak_framework），iOS 15 启动不受影响。

@available(iOS 16.0, *)
struct PlayChannelIntent: AppIntent {
    static let title: LocalizedStringResource = "播放直播频道"
    static let description = IntentDescription("打开 NPTV 并播放指定的直播频道（按频道名匹配）。")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "频道名称", requestValueDialog: IntentDialog("要看哪个频道？"))
    var channel: String

    static var parameterSummary: some ParameterSummary {
        Summary("用 NPTV 播放 \(\.$channel)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let name = channel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            DeepLinkCenter.shared.open(DeepLink.play(name))
        }
        return .result()
    }
}

@available(iOS 16.0, *)
struct SearchVODIntent: AppIntent {
    static let title: LocalizedStringResource = "搜索影视"
    static let description = IntentDescription("打开 NPTV，在全部影视源里搜索片名。")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "片名", requestValueDialog: IntentDialog("要搜什么片？"))
    var keyword: String

    static var parameterSummary: some ParameterSummary {
        Summary("在 NPTV 里搜索 \(\.$keyword)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !k.isEmpty {
            DeepLinkCenter.shared.open(DeepLink.vodSearch(k))
        }
        return .result()
    }
}

/// Siri 免设置短语。每条短语都必须带 \(.applicationName)，否则构建失败 / 被系统丢弃。
/// String 参数不能写进短语里，所以 Siri 会接着问“要看哪个频道？”。
@available(iOS 16.0, *)
struct NPTVShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayChannelIntent(), phrases: [
            "用\(.applicationName)看直播",
            "用\(.applicationName)播放频道",
            "在\(.applicationName)里看电视"
        ])
        AppShortcut(intent: SearchVODIntent(), phrases: [
            "用\(.applicationName)搜索影视",
            "在\(.applicationName)里搜片"
        ])
    }
}
#endif
