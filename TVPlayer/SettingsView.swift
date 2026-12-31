import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var vod262: VODStore
    @State private var confirmClearRecents = false
    @State private var confirmResetLines = false
    @AppStorage("hotNow") private var hotNow = true
    /// 2.6.4：导航栏样式（设置 → 外观），和 RootView 共用同一个 UserDefaults 键
    @AppStorage(NPTV264Logic.navBarStyleKey) private var navBarStyle = NPTV264Logic.NavBarStyle.capsule.rawValue

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty ? v : "\(v) (\(b))"
    }

    var body: some View {
        NavigationView {
            Form {
                // 顶部：App 卡片 + 本机播放能力一览
                Section {
                    SettingsHeader(version: version)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                // 2.6.3：设置重新归类——常用在上，诊断 / 关于在最下；功能一个没删，开关的存储 key 不变

                GlassSection {
                    NavigationLink { PlaybackSettingsView().environmentObject(store) } label: {
                        SettingRow(L("播放内核与解码"), "cpu", .red, value: store.kernel.title)
                    }
                    NavigationLink { PictureSettingsView().environmentObject(store) } label: {
                        SettingRow(L("画面比例与分辨率"), "aspectratio.fill", .blue,
                                   value: store.aspect.title + " · " + (store.maxRes == .auto ? L("最高") : store.maxRes.title))
                    }
                    // 暂停续看、音量均衡、锁屏按钮、键盘与手柄
                    NavigationLink { NPTV262SettingsView(part: .player).environmentObject(store).environmentObject(vod262) } label: {
                        SettingRow(L("播放控制"), "slider.horizontal.below.rectangle", .orange)
                    }
                    NavigationLink { GestureSettingsView().environmentObject(store) } label: {
                        SettingRow(L("手势与主题色"), "hand.draw.fill", .orange)
                    }
                    Toggle(isOn: $store.backgroundPlay) {
                        SettingRow(L("后台播放"), "speaker.wave.2.fill", .green)
                    }
                    Toggle(isOn: $store.autoPiP) {
                        SettingRow(L("回到桌面自动画中画"), "pip.fill", .teal)
                    }
                } header: { Text(L("播放")) } footer: {
                    Text(L("播放控制：暂停续看、音量均衡、锁屏按钮、键盘与手柄。后台播放：回到桌面或锁屏继续播声音。自动画中画：播放中回到桌面时自动变成小窗，会稍微多耗一点电（4K 台不支持）。"))
                }

                GlassSection {
                    NavigationLink { GroupSettingsView().environmentObject(store) } label: {
                        SettingRow(L("我的分组"), "folder.fill", .yellow, value: store.myGroups.isEmpty ? L("未创建") : "\(store.myGroups.count)")
                    }
                    NavigationLink { ParentalSettingsView().environmentObject(store) } label: {
                        SettingRow(L("分组隐藏与家长锁"), "lock.shield.fill", .purple)
                    }
                    NavigationLink { NPTV262SettingsView(part: .epg).environmentObject(store).environmentObject(vod262) } label: {
                        SettingRow(L("节目单"), "list.bullet.rectangle", .pink, value: store.epgOffsets.isEmpty ? nil : "\(store.epgOffsets.count)")
                    }
                    NavigationLink { ReminderListView().environmentObject(store) } label: {
                        SettingRow(L("节目预约"), "bell.badge.fill", .red)
                    }
                    NavigationLink { LiveHealthSettingsView().environmentObject(store) } label: {
                        SettingRow(L("线路自动体检"), "stethoscope", .mint, value: LiveHealth.shared.enabled ? L("开") : L("关"))
                    }
                } header: { Text(L("直播")) } footer: {
                    Text(L("在直播页长按频道选“加入分组”，或在这里新建。节目单：类型上色和单个频道的时间微调。"))
                }

                GlassSection {
                    Toggle(isOn: $hotNow) {
                        SettingRow(L("直播页“正在热播”"), "flame.fill", .orange)
                    }
                    Toggle(isOn: $store.previews) {
                        SettingRow(L("频道预览图"), "photo.on.rectangle.angled", .cyan)
                    }
                    if store.previews {
                        Toggle(isOn: $store.previewsWifiOnly) {
                            SettingRow(L("仅在 Wi-Fi 下更新预览图"), "wifi", .blue)
                        }
                    }
                } header: { Text(L("直播列表")) } footer: {
                    Text(L("预览图：屏幕上看得到的台每 5 分钟截一次图，其他台 30 分钟一次，每张约 2–4 MB 流量。"))
                }

                GlassSection {
                    NavigationLink { VODSourcesView() } label: {
                        SettingRow(L("影视源与解析"), "film.stack", .red, value: "\(vod262.sources.count)")
                    }
                    Toggle(isOn: $vod262.autoSwitchSource) {
                        SettingRow(L("播放失败自动换源"), "arrow.triangle.2.circlepath", .blue)
                    }
                    // 2.6.4：HLS 切片去广告的最近一次剥离结果（段数/秒数/来源站），点进去看说明
                    AdStripRow()
                } header: { Text(L("影视")) } footer: {
                    Text(L("自动换源：当前源所有线路都播不了时，到其他能搜索的源里找同名同一集接着播并提示；片名要完全一致，集数对不上就不换。"))
                }

                GlassSection {
                    Picker(selection: $store.appearance) {
                        ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                    } label: {
                        SettingRow(L("外观"), "circle.lefthalf.filled", .indigo)
                    }
                    NavigationLink { NPTV262SettingsView(part: .wallpaper).environmentObject(store).environmentObject(vod262) } label: {
                        SettingRow(L("壁纸"), "photo.fill", .teal, value: Wallpaper.shared.image == nil ? L("默认") : L("自定义"))
                    }
                    NavigationLink { NPTV262SettingsView(part: .icon).environmentObject(store).environmentObject(vod262) } label: {
                        SettingRow(L("App 图标"), "app.badge", .gray, value: AppIconChoice.current.title)
                    }
                    NavigationLink { LanguageSettingsView().environmentObject(store) } label: {
                        SettingRow(L("语言"), "globe", .blue, value: (AppLanguage(rawValue: store.language) ?? .system).nativeName)
                    }
                    // 2.6.4：导航栏 4 种样式（悬浮胶囊 / 标准标签栏 / 悬浮胶囊·自动隐藏 / 迷你悬浮球），
                    // 切换立即生效，存在 UserDefaults；悬浮样式要 iOS 16+，iOS 15 上自动用标准标签栏
                    Picker(selection: $navBarStyle) {
                        ForEach(NPTV264Logic.NavBarStyle.allCases) { s in
                            Text(s.title).tag(s.rawValue)
                        }
                    } label: {
                        SettingRow(L("导航栏样式"), "rectangle.bottomthird.inset.filled", .orange,
                                   value: (NPTV264Logic.NavBarStyle(rawValue: navBarStyle) ?? .capsule).title)
                    }
                    Toggle(isOn: $store.liveActivity) {
                        SettingRow(L("灵动岛与锁屏实时显示"), "capsule.inset.filled", .pink)
                    }
                } header: { Text(L("外观")) } footer: {
                    Text(L("实时活动需要 iOS 16.2 以上，并在系统设置里允许 NPTV 的“实时活动”。播放页始终是深色。"))
                }

                GlassSection {
                    NavigationLink { BackupRestoreView().environmentObject(store) } label: {
                        SettingRow(L("备份与恢复"), "tray.and.arrow.down.fill", .green)
                    }
                    NavigationLink { StorageSettingsView() } label: {
                        SettingRow(L("存储与缓存"), "internaldrive.fill", .gray)
                    }
                    Button { confirmClearRecents = true } label: {
                        SettingRow(L("清除最近观看"), "clock.arrow.circlepath", .orange,
                                   value: store.recents.isEmpty ? nil : "\(store.recents.count)")
                    }
                    .disabled(store.recents.isEmpty)
                    Button { confirmResetLines = true } label: {
                        SettingRow(L("重置线路记忆"), "arrow.triangle.branch", .orange)
                    }
                    .disabled(store.preferredLine.isEmpty)
                } header: { Text(L("数据")) } footer: {
                    Text(L("订阅、收藏和设置不会被清理。线路记忆是每个频道上次能播的那条线路，重置后下次从第一条开始试。"))
                }

                GlassSection {
                    NavigationLink { AppIntegrationView() } label: {
                        SettingRow(L("小组件与快捷指令"), "square.grid.2x2.fill", .indigo)
                    }
                    NavigationLink { LiveLogView().environmentObject(store) } label: {
                        SettingRow(L("直播运行日志"), "doc.text.magnifyingglass", .gray)
                    }
                    NavigationLink { VODLogView() } label: {
                        SettingRow(L("影视运行日志"), "doc.text.magnifyingglass", .gray)
                    }
                } header: { Text(L("扩展与诊断")) } footer: {
                    Text(L("运行日志记录换线、内核回退和起播耗时，反馈问题时可以直接分享。"))
                }

                GlassSection {
                    NavigationLink { AboutView(version: version).environmentObject(store) } label: {
                        SettingRow(L("关于 NPTV"), "info.circle.fill", .blue, value: "v\(version)")
                    }
                    UpdateSettingsRows()
                    Link(destination: URL(string: "https://t.me/MeiChuan2")!) {
                        SettingRow(L("Telegram 群聊"), "paperplane.fill", .blue, value: "t.me/MeiChuan2")
                    }
                    NavigationLink { PrivacyPolicyView() } label: {
                        SettingRow(L("隐私政策"), "hand.raised.fill", .teal)
                    }
                    NavigationLink { TermsView() } label: {
                        SettingRow(L("用户协议"), "doc.text.fill", .indigo)
                    }
                } header: { Text(L("关于与支持")) } footer: {
                    Text(L("NPTV 不提供任何频道或影视内容，所有内容都来自你自己添加的订阅和影视源。"))
                }
            }
            .modifier(ClearList())
            .background(AppBackground())
            .navigationTitle(L("设置"))
            .alert(L("清除最近观看？"), isPresented: $confirmClearRecents) {
                Button(L("取消"), role: .cancel) {}
                Button(L("清除"), role: .destructive) { store.recents = [] }
            } message: {
                Text(L("首页的最近观看记录会被清空，收藏和分组不受影响。"))
            }
            .alert(L("重置线路记忆？"), isPresented: $confirmResetLines) {
                Button(L("取消"), role: .cancel) {}
                Button(L("重置"), role: .destructive) { store.preferredLine = [:] }
            } message: {
                Text(L("每个频道记住的可用线路会被清空，下次播放从第一条线路开始试。"))
            }
        }
        .navigationViewStyle(.stack)
    }
}

/// 设置行：彩色图标块 + 标题 + 当前值
struct SettingRow: View {
    let title: String
    let icon: String
    let color: Color
    var value: String?

    init(_ title: String, _ icon: String, _ color: Color, value: String? = nil) {
        self.title = title; self.icon = icon; self.color = color; self.value = value
    }

    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 32, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(LinearGradient(colors: [color.opacity(0.85), color],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(Color.white.opacity(0.25), lineWidth: 0.6))
                )
                .shadow(color: color.opacity(0.35), radius: 4, x: 0, y: 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundColor(.primary).lineLimit(1)
                if let v = value, !v.isEmpty {
                    Text(v).font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }
}

/// 设置页顶部卡片
struct SettingsHeader: View {
    let version: String
    @State private var v6 = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                AppIconImage().frame(width: 64, height: 64)
                    .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
                VStack(alignment: .leading, spacing: 3) {
                    Text("NPTV")
                        .font(.system(size: 26, weight: .heavy, design: .rounded))
                        .foregroundStyle(LinearGradient(colors: [Color(red: 1, green: 0.3, blue: 0.35), Color(red: 0.62, green: 0.35, blue: 1)],
                                                        startPoint: .leading, endPoint: .trailing))
                    Text(L("直播 · 影视点播播放器")).font(.subheadline).foregroundColor(.secondary)
                    Text("v\(version)").font(.footnote).foregroundColor(.secondary)
                }
                Spacer()
            }
            // 本机能力
            FlowChips(items: chips)
        }
        .padding(18)
        .glassCard(cornerRadius: 26)
        .padding(.vertical, 4)
        .onAppear { v6 = Capability.hasGlobalIPv6() }
    }

    private var chips: [(String, Bool)] {
        [
            ("HLS · HTTP · RTMP · RTSP", true),
            ("H.264 " + L("硬解"), Capability.h264Hardware),
            ("H.265 " + L("硬解"), Capability.hevcHardware),
            ("HDR · HLG", Capability.hdrDisplay),
            (L("画中画"), Capability.pip),
            ("AirPlay · DLNA", true),
            ("IPv6", v6),
        ]
    }
}

/// 自动换行的能力标签
struct FlowChips: View {
    let items: [(String, Bool)]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(row, id: \.self) { i in chip(items[i].0, items[i].1) }
                }
            }
        }
    }
    // 简单按字数分行，避免引入 iOS 16 的 Layout
    private var rows: [[Int]] {
        var out: [[Int]] = [[]]
        var w = 0
        for (i, it) in items.enumerated() {
            let len = it.0.count + 4
            if w + len > 34 && !out[out.count - 1].isEmpty { out.append([]); w = 0 }
            out[out.count - 1].append(i); w += len
        }
        return out
    }
    private func chip(_ t: String, _ ok: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: ok ? "checkmark" : "minus").font(.system(size: 8, weight: .heavy))
            Text(t).font(.system(size: 11, weight: .semibold)).lineLimit(1)
        }
        .foregroundColor(ok ? Color(red: 0.95, green: 0.3, blue: 0.4) : .secondary)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Capsule().fill(ok ? Color.red.opacity(0.10) : Color.secondary.opacity(0.08)))
        .glassBG(.capsule)
    }
}

/// 读 App 图标
struct AppIconImage: View {
    var body: some View {
        Group {
            if let img = Self.icon {
                Image(uiImage: img).resizable()
            } else {
                LinearGradient(colors: [.red, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }
    static let icon: UIImage? = {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last else { return UIImage(named: "AppIcon") }
        return UIImage(named: name)
    }()
}

/// 播放内核与解码
struct PlaybackSettingsView: View {
    @EnvironmentObject var store: Store
    @State private var v6 = false

    /// 内核列表下面的说明（拆开拼，避免一长串三目运算拖慢类型检查）
    private var kernelFooter: String {
        var t = L("切换后从下一次起播开始生效。VLC 线路的画中画需要 VLC 内核，开启时会自动使用 VLC。")
        if MPVEngine.available { t += "\n" + L("MPV 内核没有画中画；打开“回到桌面自动画中画”时会使用 VLC。") }
        if KSEngine.available { t += "\n" + L("KSPlayer 内核同样没有画中画；打开“回到桌面自动画中画”时会使用 VLC。") }
        if AetherKernel.available { t += "\n" + L("AetherEngine 内核同样没有画中画，RTMP / RTSP / 组播线路仍用 VLC。") }
        return t
    }

    var body: some View {
        Form {
            GlassSection {
                ForEach(PlayKernel.allCases) { k in
                    Button { store.kernel = k } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: store.kernel == k ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundColor(store.kernel == k ? .red : .secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(k.title).foregroundColor(.primary).font(.body.weight(.medium))
                                Text(k.detail).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    // AetherEngine 需要 iOS 17.4+ 且包里有 NPTVAether 框架：不满足时灰掉（说明文字里写原因）
                    .disabled(k == .aether && !AetherKernel.available)
                    .opacity(k == .aether && !AetherKernel.available ? 0.5 : 1)
                }
            } header: { Text(L("播放内核")) } footer: {
                Text(kernelFooter)
            }

            GlassSection {
                Toggle(isOn: $store.hwDecode) {
                    SettingRow(L("硬件解码"), "cpu.fill", .red)
                }
            } header: { Text(L("解码")) } footer: {
                Text(L("H.264 / H.265（HEVC）用手机的视频解码芯片解码，省电、不发热，4K 也流畅。系统内核始终硬解；关闭后 VLC 改用软件解码，只在个别线路花屏时再试。"))
            }

            // 2.6.4：画质增强（MPV 内核专用，卡片式，带开启/关闭角标）
            PictureQualitySection()

            GlassSection {
                CapRow(L("流媒体协议"), "HLS · HTTP(S) · RTMP · RTSP · UDP/RTP · MMS · SRT", true)
                CapRow(L("H.264 硬件解码"), Capability.h264Hardware ? L("支持") : L("不支持"), Capability.h264Hardware)
                CapRow(L("H.265 硬件解码"), Capability.hevcHardware ? L("支持") : L("不支持"), Capability.hevcHardware)
                CapRow("4K", L("支持（3840×2160）"), true)
                CapRow(L("HDR10 / HLG 显示"), Capability.hdrDisplay ? L("支持（系统内核的 HLS 线路）") : L("这台设备不支持"), Capability.hdrDisplay)
                CapRow(L("画中画"), Capability.pip ? L("支持") : L("不支持"), Capability.pip)
                CapRow("AirPlay", L("系统内核投画面，VLC 投声音"), true)
                CapRow("DLNA", L("投到同一 Wi-Fi 的电视、盒子"), true)
                CapRow(L("IPv6 网络"), v6 ? L("当前网络有 IPv6") : L("当前网络没有 IPv6"), v6)
            } header: { Text(L("本机播放能力")) } footer: {
                Text(L("HDR / HLG 只有系统内核能按原样显示；VLC 播放的 HDR 线路会转成普通画面。播放时视频右上角会标出分辨率、编码、HDR 和当前内核。"))
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("播放内核与解码"))
        .onAppear { v6 = Capability.hasGlobalIPv6() }
    }
}

struct CapRow: View {
    let title: String
    let value: String
    let ok: Bool
    init(_ t: String, _ v: String, _ ok: Bool) { title = t; value = v; self.ok = ok }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundColor(ok ? .green : .secondary)
            Text(title)
            Spacer(minLength: 8)
            Text(value).font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

struct LabeledRow: View {
    let k: String, v: String
    init(_ k: String, _ v: String) { self.k = k; self.v = v }
    var body: some View { HStack { Text(k); Spacer(); Text(v).foregroundColor(.secondary) } }
}

/// 语言：跟随系统 + 15 种
struct LanguageSettingsView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Form {
            GlassSection {
                ForEach(AppLanguage.allCases) { lang in
                    Button {
                        store.language = lang.rawValue
                    } label: {
                        HStack {
                            Text(lang.nativeName).foregroundColor(.primary)
                            Spacer()
                            if store.language == lang.rawValue {
                                Image(systemName: "checkmark").foregroundColor(.red)
                            }
                        }
                    }
                }
            } footer: {
                Text(L("频道名、节目名和订阅里的分组名保持原样，不会翻译。"))
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("语言"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 存储：预览图 / 台标 / 频道列表与节目单缓存的大小和清理。不会删除订阅和设置。
struct StorageSettingsView: View {
    @State private var thumbs: Int64 = -1
    @State private var logos: Int64 = -1
    @State private var lists: Int64 = -1
    @State private var confirmAll = false
    @State private var done: String?

    private var total: Int64 { max(thumbs, 0) + max(logos, 0) + max(lists, 0) }

    var body: some View {
        Form {
            GlassSection {
                row(L("预览图缓存"), "photo.on.rectangle", thumbs) {
                    Thumbs.shared.clearAll()
                    finished(L("预览图缓存"))
                }
                row(L("台标缓存"), "tv", logos) {
                    Task {
                        await LogoCache.shared.clear()
                        finished(L("台标缓存"))
                    }
                }
                row(L("频道列表与节目单缓存"), "list.bullet.rectangle", lists) {
                    Task.detached(priority: .utility) {
                        Store.clearListCache()
                        await MainActor.run { finished(L("频道列表与节目单缓存")) }
                    }
                }
            } header: { Text(L("缓存")) } footer: {
                Text(L("清理后预览图和台标会重新下载；频道列表和节目单下次刷新时重新下载，当前已加载的频道不受影响。订阅和设置不会被删除。"))
            }
            GlassSection {
                HStack {
                    Text(L("合计")).font(.body.weight(.semibold))
                    Spacer()
                    Text(sizeText(total)).foregroundColor(.secondary)
                }
                Button(role: .destructive) { confirmAll = true } label: {
                    HStack {
                        Spacer()
                        Text(L("清理全部缓存")).font(.body.weight(.semibold))
                        Spacer()
                    }
                }
            } footer: {
                if let d = done { Text(d) }
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("存储与缓存"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { measure() }
        .alert(L("清理全部缓存？"), isPresented: $confirmAll) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清理"), role: .destructive) { clearAll() }
        } message: {
            Text(L("预览图、台标、频道列表与节目单缓存都会被删除，订阅和设置会保留。"))
        }
    }

    private func row(_ title: String, _ icon: String, _ size: Int64, clear: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Text(sizeText(size)).foregroundColor(.secondary).font(.subheadline.monospacedDigit())
            Button(L("清理")) { clear() }
                .buttonStyle(.borderless)
                .foregroundColor(.red)
                .disabled(size == 0)
                .padding(.leading, 8)
        }
    }

    private func sizeText(_ v: Int64) -> String { v < 0 ? "…" : CacheSize.text(v) }

    private func measure() {
        Task.detached(priority: .utility) {
            let t = Thumbs.diskSize()
            let l = LogoCache.shared.diskSize()
            let m = Store.listCacheSize()
            await MainActor.run {
                thumbs = t
                logos = l
                lists = m
            }
        }
    }

    private func finished(_ what: String) {
        done = LF("已清理：%@", what)
        // 删除是在后台做的，稍等一下再量
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { measure() }
    }

    private func clearAll() {
        Thumbs.shared.clearAll()
        URLCache.shared.removeAllCachedResponses()
        Task {
            await LogoCache.shared.clear()
            await Task.detached(priority: .utility) { Store.clearListCache() }.value
            finished(L("全部缓存"))
        }
    }
}

/// 换台设置：屏幕分左 / 中 / 右三块，每块选一个滑动功能
struct GestureSettingsView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Form {
            GlassSection {
                HStack(spacing: 0) {
                    zone(L("左侧区域"), store.leftAction)
                    Divider().background(Color.white.opacity(0.6))
                    zone(L("中间区域"), store.midAction)
                    Divider().background(Color.white.opacity(0.6))
                    zone(L("右侧区域"), store.rightAction)
                }
                .environment(\.layoutDirection, .leftToRight)
                .frame(height: 190)
                .background(LinearGradient(colors: [Color(red: 0.2, green: 0.45, blue: 0.7), Color(red: 0.75, green: 0.45, blue: 0.6)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .listRowInsets(EdgeInsets())
            }
            GlassSection {
                picker(L("左侧区域"), "arrow.left.to.line", $store.leftAction)
                picker(L("中间区域"), "arrow.up.and.down.and.arrow.left.and.right", $store.midAction)
                picker(L("右侧区域"), "arrow.right.to.line", $store.rightAction)
                Toggle(isOn: $store.reverseZap) {
                    Label(L("反转换台方向"), systemImage: "switch.2")
                }
            } header: { Text(L("全屏滑动")) } footer: {
                Text(L("屏幕分为左、中、右三个区域，以手指开始滑动的位置为准。各区域可以选择相同的操作。默认上滑下一台，打开“反转”后上滑上一台。"))
            }
            // 2.6.0：横滑 / 双击 / 长按、影视手势、播放器主题色
            PlayerGestureThemeSection()
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("手势与主题"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func zone(_ title: String, _ a: SwipeAction) -> some View {
        VStack(spacing: 12) {
            Text(title).font(.subheadline.weight(.medium)).foregroundColor(.white)
            Spacer()
            ZStack {
                Circle().fill(a.color).frame(width: 58, height: 58)
                Image(systemName: a.icon).font(.title2.weight(.semibold)).foregroundColor(.white)
            }
            Text(a.title).font(.subheadline.weight(.semibold)).foregroundColor(.white)
            Spacer()
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
    }

    private func picker(_ title: String, _ icon: String, _ sel: Binding<SwipeAction>) -> some View {
        Picker(selection: sel) {
            ForEach(SwipeAction.allCases) { a in
                Label(a.title, systemImage: a.icon).tag(a)
            }
        } label: {
            Label(title, systemImage: icon)
        }
        .pickerStyle(.menu)
    }
}


// MARK: - 画面比例与分辨率

struct PictureSettingsView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        List {
            GlassSection {
                ForEach(AspectMode.allCases) { m in
                    Button { store.aspect = m } label: {
                        HStack(spacing: 12) {
                            Image(systemName: m.icon).frame(width: 26).foregroundColor(.blue)
                            Text(m.title).foregroundColor(.primary)
                            Spacer()
                            if store.aspect == m { Image(systemName: "checkmark").foregroundColor(.red).font(.body.weight(.semibold)) }
                        }
                    }
                }
            } header: { Text(L("画面比例")) } footer: {
                Text(L("竖屏和横屏都用这个比例。原始比例：按画面本来的比例完整显示；16:9 / 4:3 / 21:9：强制按这个比例显示；铺满屏幕：放大填满、裁掉多出的边；拉伸铺满：拉伸到填满、不裁边。横屏播放时点画面按钮也能快速切换。") + "\n" + L("直播和影视共用这个设置。"))
            }
            GlassSection {
                ForEach(MaxRes.allCases) { r in
                    Button { store.maxRes = r } label: {
                        HStack {
                            Text(r.title).foregroundColor(.primary)
                            Spacer()
                            if store.maxRes == r { Image(systemName: "checkmark").foregroundColor(.red).font(.body.weight(.semibold)) }
                        }
                    }
                }
            } header: { Text(L("分辨率上限")) } footer: {
                Text(L("对有多档清晰度的线路生效（自动选不超过这个分辨率的最高一档），调低可以省流量、弱网更不卡。只有一档清晰度的线路不受影响。从下一次起播开始生效。"))
            }
            GlassSection {
                Picker(selection: $store.fitMode) {
                    ForEach(FitMode.allCases) { Text($0.title).tag($0) }
                } label: { Text(L("横屏（原始比例时）")) }
            } footer: {
                Text(L("画面比例选“原始比例”时，横屏全屏用这个方式显示。适应：完整显示原画面，不裁切（推荐）；填充：铺满屏幕，会裁掉画面边缘（字幕可能被切）。"))
            }
        }
        .modifier(GlassForm())
        .navigationTitle(L("画面比例与分辨率"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 我的分组

struct GroupSettingsView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        List {
            GlassSection {
                ForEach(store.myGroups, id: \.self) { g in
                    NavigationLink { GroupEditView(group: g).environmentObject(store) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill").foregroundColor(.yellow)
                            Text(g)
                            Spacer()
                            Text("\(store.channels(inMyGroup: g).count)").foregroundColor(.secondary)
                        }
                    }
                }
                .onDelete { idx in idx.map { store.myGroups[$0] }.forEach { store.deleteGroup($0) } }
                .onMove { store.moveGroups(from: $0, to: $1) }
                Button {
                    NewGroupPrompt.ask { _ = store.createGroup($0) }
                } label: {
                    Label(L("新建分组…"), systemImage: "plus.circle.fill")
                }
            } footer: {
                Text(L("左滑删除分组，右上角“编辑”可以调整顺序。删除分组不会影响订阅里的频道。"))
            }
        }
        .modifier(GlassForm())
        .navigationTitle(L("我的分组"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if !store.myGroups.isEmpty { EditButton() } }
    }
}

struct GroupEditView: View {
    @EnvironmentObject var store: Store
    @State var group: String
    @State private var search = ""
    var body: some View {
        List {
            GlassSection {
                Button {
                    NewGroupPrompt.ask(title: L("重命名分组"), initial: group) { n in
                        let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.renameGroup(group, to: t)
                        if store.myGroups.contains(t) { group = t }
                    }
                } label: { Label(L("重命名"), systemImage: "pencil") }
            }
            GlassSection {
                ForEach(store.channels.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { c in
                    Button { store.toggle(c, inGroup: group) } label: {
                        HStack(spacing: 10) {
                            Logo(url: c.logo, name: c.name).frame(width: 44, height: 28)
                            Text(c.name).foregroundColor(.primary)
                            Spacer()
                            Image(systemName: store.inGroup(c, group) ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(store.inGroup(c, group) ? .red : .secondary)
                        }
                    }
                }
            } header: { Text(LF("已选 %@ 个频道", "\(store.channels(inMyGroup: group).count)")) }
        }
        .searchable(text: $search)
        .modifier(GlassForm())
        .navigationTitle(group)
        .navigationBarTitleDisplayMode(.inline)
    }
}
