import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Picker(L("外观"), selection: $store.appearance) {
                        ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    NavigationLink { LanguageSettingsView().environmentObject(store) } label: {
                        HStack {
                            Label(L("语言"), systemImage: "globe")
                            Spacer()
                            Text((AppLanguage(rawValue: store.language) ?? .system).nativeName).foregroundColor(.secondary)
                        }
                    }
                } header: { Text(L("外观与语言")) } footer: { Text(L("默认跟随系统的深色 / 浅色模式和系统语言。播放页始终是深色。")) }
                Section {
                    Toggle(isOn: $store.liveActivity) {
                        Label(L("灵动岛与锁屏实时显示"), systemImage: "capsule.inset.filled")
                    }
                } header: { Text(L("实时活动")) } footer: {
                    Text(L("播放时在灵动岛和锁屏显示频道、正在播的节目和进度，换台、换节目自动更新，退出播放就消失。需要 iOS 16.2 以上，并在系统设置里允许 NPTV 的“实时活动”。"))
                }
                Section {
                    NavigationLink { GestureSettingsView().environmentObject(store) } label: {
                        Label(L("换台与滑动手势"), systemImage: "hand.draw")
                    }
                    NavigationLink { EnhanceSettingsView().environmentObject(store) } label: {
                        HStack {
                            Label(L("画面增强"), systemImage: "wand.and.stars")
                            Spacer()
                            Text(store.enhanceOn ? L("已启用") : L("已关闭")).foregroundColor(.secondary)
                        }
                    }
                    Picker(selection: $store.fitMode) {
                        ForEach(FitMode.allCases) { Text($0.title).tag($0) }
                    } label: {
                        Label(L("横屏画面"), systemImage: "aspectratio")
                    }
                    Toggle(isOn: $store.backgroundPlay) {
                        Label(L("后台播放"), systemImage: "speaker.wave.2.circle")
                    }
                } header: { Text(L("播放")) } footer: {
                    Text(L("横屏画面：适应＝完整显示，可能有黑边；填充＝等比放大铺满屏幕，裁掉一点边缘；拉伸＝拉满屏幕，不裁切。后台播放：回到桌面或锁屏后继续播放声音，可在锁屏和控制中心暂停、换台。"))
                }
                Section {
                    Toggle(L("频道预览图"), isOn: $store.previews)
                    Toggle(L("仅在 Wi-Fi 下更新预览图"), isOn: $store.previewsWifiOnly).disabled(!store.previews)
                } header: { Text(L("频道列表")) } footer: {
                    Text(L("预览图是后台连一下线路截的画面：屏幕上看得到的台每 5 分钟更新，其他台 30 分钟更新一次。每张大约用 2–4 MB 流量，建议只在 Wi-Fi 下更新。频道卡片右上角是线路延迟，10 分钟测一次。"))
                }
                Section {
                    NavigationLink { StorageSettingsView() } label: {
                        Label(L("存储与缓存"), systemImage: "internaldrive")
                    }
                    Button(L("清除最近观看")) { store.recents = [] }
                    Button(L("重置线路记忆")) { store.preferredLine = [:] }
                } header: { Text(L("存储")) }
                Section(L("关于")) {
                    LabeledRow(L("频道数"), "\(store.channels.count)")
                    LabeledRow(L("有节目单的频道"), "\(store.channels.filter { !store.programmes(for: $0).isEmpty }.count)")
                    LabeledRow(L("上次刷新"), store.lastRefresh.map { Fmt.hm.string(from: $0) } ?? "—")
                    LabeledRow(L("版本"), Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                    UpdateSettingsRows()
                    Text(L("线路出错或卡住会自动换下一条线路；播放时屏幕左/中/右三块可以分别滑动调亮度、换台、音量（可在“换台与滑动手势”里改），横屏左滑打开频道列表，竖屏向右滑返回。"))
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .modifier(ClearList())
            .background(AppBackground())
            .navigationTitle(L("设置"))
        }
        .navigationViewStyle(.stack)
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
            Section {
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
            Section {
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
            Section {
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
            Section {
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
            Section {
                picker(L("左侧区域"), "arrow.left.to.line", $store.leftAction)
                picker(L("中间区域"), "arrow.up.and.down.and.arrow.left.and.right", $store.midAction)
                picker(L("右侧区域"), "arrow.right.to.line", $store.rightAction)
                Toggle(isOn: $store.reverseZap) {
                    Label(L("反转换台方向"), systemImage: "switch.2")
                }
            } header: { Text(L("全屏滑动")) } footer: {
                Text(L("屏幕分为左、中、右三个区域，以手指开始滑动的位置为准。各区域可以选择相同的操作。默认上滑下一台，打开“反转”后上滑上一台。"))
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("换台"))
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


/// 画面增强设置：总开关、功能保持、可用功能
struct EnhanceSettingsView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $store.enhanceOn) {
                    Label(L("启用画面增强"), systemImage: "wand.and.stars")
                }
            } footer: {
                Text(L("关闭后，播放页不再显示画面增强菜单，正在使用的画面增强也会立即停止。"))
            }
            Section {
                Toggle(isOn: $store.enhanceKeep) {
                    Label(L("功能保持"), systemImage: "pin")
                }
                .disabled(!store.enhanceOn)
            } footer: {
                Text(L("打开后，换台后继续使用当前频道选择的画面增强状态。关闭后，退出播放或换台都需要重新开启。"))
            }
            Section {
                row(L("画质增强"), L("将较低分辨率的画面放大到更高分辨率后再显示（Apple 机器学习实时超分）。"),
                    icon: "sparkles.tv", ok: srOK, note: srNote)
                row(L("帧率增强"), L("为 25 / 29.97 / 30 FPS 视频提供低延迟补帧，画面更流畅（Apple 机器学习实时补帧）。"),
                    icon: "film.stack", ok: fiOK, note: fiNote)
            } header: { Text(L("可用功能")) } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let v = store.nowVideo {
                        Text(LF("最近播放：%@", "\(v.channel) · \(v.width)×\(v.height)" + (v.fps > 0 ? " · \(Enhance.fpsText(v.fps)) FPS" : "")))
                    }
                    Text(L("画面增强实际是否生效，取决于当前频道的分辨率、帧率和设备能力。开启后手机会更耗电、更热；温度过高或处理不过来时会自动关闭。切到后台时会暂停画面增强，回来后自动恢复。"))
                }
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("画面增强"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var srOK: Bool {
        guard Enhance.superResDevice else { return false }
        if let v = store.nowVideo { return Enhance.superResScale(width: v.width, height: v.height) != nil }
        return true
    }
    private var srNote: String {
        if !Enhance.superResDevice { return L("需要 iOS 26 和支持的设备") }
        if let v = store.nowVideo {
            if v.height >= 1080 { return LF("最近播放的频道已是 %@", "\(v.height)p") }
            if let s = Enhance.superResScale(width: v.width, height: v.height) {
                return LF("最近播放的频道：%@", "\(v.height)p → \(Int((Float(v.height) * s).rounded()))p")
            }
            return L("最近播放的频道分辨率不支持")
        }
        return ""
    }
    private var fiOK: Bool {
        guard Enhance.frameInterpDevice else { return false }
        if let v = store.nowVideo, v.fps > 0 { return Enhance.frameInterpOK(width: v.width, height: v.height, fps: v.fps) }
        return true
    }
    private var fiNote: String {
        if !Enhance.frameInterpDevice { return L("需要 iOS 26 和支持的设备") }
        if let v = store.nowVideo, v.fps > 0 {
            if v.fps >= 31 { return LF("最近播放的频道已是 %@", "\(Enhance.fpsText(v.fps)) FPS") }
            if Enhance.frameInterpOK(width: v.width, height: v.height, fps: v.fps) {
                return LF("最近播放的频道：%@", "\(Enhance.fpsText(v.fps)) → \(Int((v.fps * 2).rounded())) FPS")
            }
            return LF("最近播放的频道（%@）不支持", "\(v.height)p")
        }
        return ""
    }

    private func row(_ title: String, _ desc: String, icon: String, ok: Bool, note: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundColor(.red).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.body.weight(.semibold))
                    Spacer()
                    Text(ok ? L("可用") : L("不可用"))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(ok ? .green : .secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill((ok ? Color.green : Color.gray).opacity(0.15)))
                }
                Text(desc).font(.footnote).foregroundColor(.secondary)
                if !note.isEmpty { Text(note).font(.caption).foregroundColor(.secondary) }
            }
        }
        .padding(.vertical, 4)
        .opacity(store.enhanceOn ? 1 : 0.5)
    }
}
