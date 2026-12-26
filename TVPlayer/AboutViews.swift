import SwiftUI

/// 关于与支持：关于 NPTV / 隐私政策 / 用户协议 / 开源许可。
/// 法律文本只维护中文和英文两版：中文界面看中文，其他语言看英文。
enum LegalText {
    static var isChinese: Bool { L10n.code.hasPrefix("zh") }

    struct Block: Identifiable {
        let id = UUID()
        let title: String
        let body: String
    }

    static func blocks(zh: [(String, String)], en: [(String, String)]) -> [Block] {
        (isChinese ? zh : en).map { Block(title: $0.0, body: $0.1) }
    }
}

/// 通用法律文本页：分节标题 + 正文，可选中复制
struct LegalPageView: View {
    let title: String
    let updated: String
    let blocks: [LegalText.Block]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(updated)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                ForEach(blocks) { b in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(b.title)
                            .font(.headline)
                        Text(b.body)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppBackground())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .textSelection(.enabled)
    }
}

/// 关于 NPTV
struct AboutView: View {
    @EnvironmentObject var store: Store
    let version: String

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    AppIconImage().frame(width: 84, height: 84)
                        .shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 5)
                    Text("NPTV")
                        .font(.system(size: 30, weight: .heavy, design: .rounded))
                        .foregroundStyle(LinearGradient(colors: [Color(red: 1, green: 0.3, blue: 0.35),
                                                                Color(red: 0.62, green: 0.35, blue: 1)],
                                                        startPoint: .leading, endPoint: .trailing))
                    Text(L("直播 · 影视点播播放器"))
                        .font(.subheadline).foregroundColor(.secondary)
                    Text(LF("版本 %@", version))
                        .font(.footnote).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .listRowBackground(Color.clear)
            }

            GlassSection {
                Text(L("NPTV 是一款 iOS 直播与影视点播播放器：添加你自己的 m3u / txt 订阅和影视源，即可看直播频道（带节目单）和点播影视。五套播放内核自动选择与回退，支持画中画、后台播放、灵动岛、DLNA / AirPlay 投屏和 15 种语言。"))
                    .font(.subheadline).foregroundColor(.secondary).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            } header: { Text(L("应用说明")) } footer: {
                Text(L("NPTV 本身不提供任何频道、影视内容或订阅地址，所有内容都来自你自己添加的来源。"))
            }

            GlassSection {
                LabeledRow(L("频道数"), "\(store.channels.count)")
                LabeledRow(L("有节目单的频道"), "\(store.channels.filter { !store.programmes(for: $0).isEmpty }.count)")
                LabeledRow(L("上次刷新"), store.lastRefresh.map { Fmt.hm.string(from: $0) } ?? "—")
                LabeledRow(L("版本"), version)
                UpdateSettingsRows()
            } header: { Text(L("状态与更新")) }

            GlassSection {
                Link(destination: URL(string: "https://t.me/MeiChuan2")!) {
                    SettingRow(L("Telegram 群聊"), "paperplane.fill", .blue, value: "t.me/MeiChuan2")
                }
            } header: { Text(L("社区与反馈")) } footer: {
                Text(L("使用问题、功能建议和版本消息都可以在 Telegram 群聊里聊。"))
            }

            GlassSection {
                NavigationLink { PrivacyPolicyView() } label: {
                    SettingRow(L("隐私政策"), "hand.raised.fill", .teal)
                }
                NavigationLink { TermsView() } label: {
                    SettingRow(L("用户协议"), "doc.text.fill", .indigo)
                }
                NavigationLink { LicensesView() } label: {
                    SettingRow(L("开源许可"), "scale.3d", .orange)
                }
            } header: { Text(L("条款")) }

            Section {
                Text("© 2026 Annie-Vv · GPL-3.0")
                    .font(.footnote).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("关于 NPTV"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 隐私政策
struct PrivacyPolicyView: View {
    var body: some View {
        LegalPageView(
            title: L("隐私政策"),
            updated: LegalText.isChinese ? "最后更新：2026 年 12 月 26 日" : "Last updated: December 26, 2026",
            blocks: LegalText.blocks(zh: [
                ("一句话说明",
                 "NPTV 不注册账号、不收集、不上传你的任何个人信息。你的订阅、收藏、分组、观看记录和设置只保存在你自己的设备上。"),
                ("保存在本机的数据",
                 "订阅地址、频道与节目单缓存、台标和预览图缓存、收藏、我的分组、最近观看、线路记忆、播放进度以及全部设置，都只存放在 App 的本地存储里。删除 App 即删除这些数据；设置里的“存储与缓存”可以随时清理缓存。"),
                ("网络请求",
                 "NPTV 只会连接以下地址，目的是完成你要求的功能：\n· 你添加的订阅和影视源服务器（下载频道列表、节目单和播放流）；\n· 台标、预览图所在的服务器；\n· 更新检查时访问版本清单服务器（GitHub / jsDelivr 镜像），下载更新包时访问发布服务器。\n这些服务器会像访问任何网站一样看到你的 IP 地址和请求内容，这由对应服务器的运营者负责，不受 NPTV 控制。"),
                ("权限",
                 "NPTV 只申请“本地网络”权限，用于播放局域网内的直播源，以及搜索同一 Wi-Fi 下的电视、盒子进行 DLNA 投屏。不申请通讯录、相册、位置、麦克风等其他权限。"),
                ("第三方服务",
                 "NPTV 不接入任何广告、统计分析或追踪 SDK，不会把你的数据卖给或分享给任何第三方。"),
                ("儿童隐私",
                 "NPTV 不面向儿童收集任何信息，也不提供任何内容；能看到什么完全取决于使用者自己添加的来源。"),
                ("政策变更",
                 "本政策如有变更，会随新版本一起更新，并修改本页的“最后更新”日期。继续使用即表示接受更新后的政策。"),
                ("联系我们",
                 "对隐私有任何疑问，可以到 Telegram 群聊（t.me/MeiChuan2）反馈。"),
            ], en: [
                ("In short",
                 "NPTV has no accounts and does not collect or upload any of your personal information. Your playlists, favorites, groups, watch history and settings stay on your own device."),
                ("Data stored on your device",
                 "Playlist URLs, channel and programme-guide caches, logo and preview caches, favorites, groups, recently watched, source preferences, playback positions and all settings are stored only in the app's local storage. Deleting the app deletes this data; caches can be cleared anytime in Settings › Storage."),
                ("Network requests",
                 "NPTV connects only to the following, to do what you asked it to do:\n· The playlist and video-source servers you add (channel lists, programme guides and streams);\n· Servers hosting channel logos and preview images;\n· the version-manifest servers (GitHub / jsDelivr mirrors) when checking for updates, and the release server when downloading an update.\nAs with any website, those servers see your IP address and request; they are operated by their owners and are not controlled by NPTV."),
                ("Permissions",
                 "NPTV requests only the Local Network permission, to play streams on your LAN and to find TVs and boxes on the same Wi-Fi for DLNA casting. It does not request contacts, photos, location, microphone or any other permission."),
                ("Third-party services",
                 "NPTV includes no advertising, analytics or tracking SDKs, and never sells or shares your data with anyone."),
                ("Children's privacy",
                 "NPTV does not collect information from children and provides no content; what can be watched depends entirely on the sources the user adds."),
                ("Changes to this policy",
                 "If this policy changes, it will be updated with a new app version and the date above will change. Continuing to use the app means you accept the updated policy."),
                ("Contact",
                 "Questions about privacy? Reach us in the Telegram group (t.me/MeiChuan2)."),
            ]))
    }
}

/// 用户协议
struct TermsView: View {
    var body: some View {
        LegalPageView(
            title: L("用户协议"),
            updated: LegalText.isChinese ? "最后更新：2026 年 12 月 26 日" : "Last updated: December 26, 2026",
            blocks: LegalText.blocks(zh: [
                ("这是什么",
                 "NPTV 是一个免费、开源的播放工具。它不提供、不存储、不分发任何频道、影视或其他内容；你能播放的内容，全部来自你自己添加的订阅和影视源。"),
                ("你的责任",
                 "你添加和播放的内容是否合法、是否拥有相应权利，由你自己负责。请确保你的使用符合你所在国家或地区的法律法规，并尊重内容权利人的权益。因使用你添加的来源产生的任何纠纷或责任，与 NPTV 及其作者无关。"),
                ("禁止用途",
                 "不得利用 NPTV 从事任何违法活动，包括但不限于侵犯知识产权、传播违法内容。作者有权在后续版本中调整或移除功能。"),
                ("免责声明",
                 "NPTV 按“现状”提供，不作任何明示或默示的保证，包括但不限于可用性、稳定性、内容准确性。因使用或无法使用本 App 造成的任何损失（包括流量费用、数据丢失、设备发热耗电等），作者不承担责任。播放高清或开启画面增强会增加耗电与发热，请自行留意。"),
                ("更新",
                 "App 内更新检查只用于提示和下载新版本安装包。更新包来自官方发布渠道，安装方式（签名等）由你自行完成并负责。"),
                ("开源许可",
                 "NPTV 以 GNU 通用公共许可证 v3.0（GPL-3.0）开源。你可以自由使用、修改和分发；分发修改后的版本时，必须同样以 GPL-3.0 开源并保留版权声明。详情见“开源许可”页。"),
                ("协议变更",
                 "本协议如有变更，会随新版本一起更新，并修改本页的“最后更新”日期。继续使用即表示接受更新后的协议。"),
                ("联系我们",
                 "有问题或建议，可以到 Telegram 群聊（t.me/MeiChuan2）反馈。"),
            ], en: [
                ("What this is",
                 "NPTV is a free, open-source player tool. It does not provide, store or distribute any channels, movies or other content; everything you play comes from playlists and sources you add yourself."),
                ("Your responsibility",
                 "You are responsible for whether the content you add and play is lawful and whether you hold the rights to it. Make sure your use complies with the laws of your country or region and respects rights holders. The author of NPTV is not liable for any dispute or responsibility arising from sources you add."),
                ("Prohibited use",
                 "You may not use NPTV for any unlawful activity, including infringing intellectual property or distributing illegal content. The author may adjust or remove features in future versions."),
                ("Disclaimer",
                 "NPTV is provided “as is”, without warranties of any kind, including availability, stability or accuracy of content. The author is not liable for any loss from using or being unable to use the app (including data charges, data loss, heat or battery drain). Playing HD content or enabling picture enhancement increases power use and heat."),
                ("Updates",
                 "In-app update checks only notify you and download new version packages from the official release channel. Installing them (signing, etc.) is done by you, at your own responsibility."),
                ("Open-source license",
                 "NPTV is open source under the GNU General Public License v3.0 (GPL-3.0). You may use, modify and distribute it; distributed modifications must also be open source under GPL-3.0 with copyright notices retained. See the Open-Source Licenses page for details."),
                ("Changes to these terms",
                 "If these terms change, they will be updated with a new app version and the date above will change. Continuing to use the app means you accept the updated terms."),
                ("Contact",
                 "Questions or suggestions? Reach us in the Telegram group (t.me/MeiChuan2)."),
            ]))
    }
}

/// 开源许可
struct LicensesView: View {
    var body: some View {
        LegalPageView(
            title: L("开源许可"),
            updated: LegalText.isChinese ? "NPTV 及所用第三方组件的许可说明" : "Licenses for NPTV and its third-party components",
            blocks: LegalText.blocks(zh: [
                ("NPTV",
                 "Copyright © 2026 Annie-Vv\n以 GNU 通用公共许可证 v3.0（GPL-3.0）发布。完整许可文本见 GNU 官网 gnu.org/licenses/gpl-3.0"),
                ("VLC / MobileVLCKit",
                 "VideoLAN 团队出品，以 GNU 宽通用公共许可证（LGPL）发布。videolan.org"),
                ("MPV / FFmpeg（MPVKit）",
                 "mpv 与 FFmpeg 以 GNU 宽通用公共许可证（LGPL）发布（部分组件为 GPL）。mpv.io · ffmpeg.org"),
                ("KSPlayer",
                 "以 GNU 通用公共许可证 v3.0（GPL-3.0）发布。"),
                ("AetherEngine",
                 "以其项目仓库声明的许可发布，随 App 动态加载（iOS 17.4+）。"),
                ("其他",
                 "App 内使用的系统框架（AVFoundation、VideoToolbox、Metal 等）为 Apple 所有。频道台标、节目信息等内容的权利归各自权利人所有。"),
            ], en: [
                ("NPTV",
                 "Copyright © 2026 Annie-Vv\nReleased under the GNU General Public License v3.0 (GPL-3.0). Full text at gnu.org/licenses/gpl-3.0"),
                ("VLC / MobileVLCKit",
                 "By the VideoLAN team, released under the GNU Lesser General Public License (LGPL). videolan.org"),
                ("MPV / FFmpeg (MPVKit)",
                 "mpv and FFmpeg are released under the GNU Lesser General Public License (LGPL), with some components under the GPL. mpv.io · ffmpeg.org"),
                ("KSPlayer",
                 "Released under the GNU General Public License v3.0 (GPL-3.0). "),
                ("AetherEngine",
                 "Released under the license stated in its project repository; loaded dynamically at runtime (iOS 17.4+)."),
                ("Others",
                 "System frameworks used by the app (AVFoundation, VideoToolbox, Metal, etc.) belong to Apple. Rights to channel logos, programme information and similar content belong to their respective owners."),
            ]))
    }
}
