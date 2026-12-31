import SwiftUI

@main
struct NPTVApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = Store()
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .liquidGlassVersion(.v27)
                .task { await store.autoRefreshIfDue(launch: true) }
        }
    }
}

/// 底部导航：首页（频道）/ 配置（订阅）/ 设置 / 搜索
struct RootView: View {
    @EnvironmentObject var store: Store
    @StateObject private var player = PlayerController()
    /// 影视（点播）：源 / 收藏 / 历史，和点播播放器
    @StateObject private var vod = VODStore()
    @StateObject private var vodPlayer = VODPlayer()
    /// 2.6.3：影视是首页（第一个标签、默认选中），直播第二个。标签编号沿用旧值（直播 0、影视 4），深链等跳转不变
    @State private var tab = NPTV263Logic.defaultTab.rawValue
    /// 2.6.4：导航栏样式（设置 → 外观，可切换，立即生效，重启也保持）
    @AppStorage(NPTV264Logic.navBarStyleKey) private var navStyle = NPTV264Logic.NavBarStyle.capsule.rawValue
    /// 2.6.4：自动隐藏样式下底栏当前藏没藏（影视/直播页滚动时发通知改）
    @State private var navHidden = false
    @State private var playing: Channel?
    @State private var zapList: [Channel] = []
    /// 播放页返回手势的进度（0 = 播放页盖住，1 = 滑走）
    @State private var coverDrag = CoverDrag()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSplash = true
    /// 2.5.0：深链 / 外部文件
    @State private var pendingPlay: String?
    @State private var importConfirm: String?
    @State private var restoreCandidate: LiveBackup.Parsed?
    @State private var linkMessage: String?

    var body: some View {
        // 播放页往右拖时，下面的频道列表从略小、略暗慢慢恢复，像系统返回一样（只有这一层跟着手势刷新）
        withLinks(CoverScale(drag: coverDrag, active: playing != nil, content: tabs))
            .background(AppBackground())
            .overlay(UpdateLayer())
            .overlay { if showSplash { SplashView(showing: $showSplash) } }
            .id(store.language)   // 换语言：整个界面重建，所有文字立即更新
            .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
            .environment(\.locale, L10n.locale)
            .preferredColorScheme(store.appearance.scheme)
            .environmentObject(vod)
            .environmentObject(vodPlayer)
            .onChange(of: playing?.name) { n in
                if n != nil { player.screenVisible = true }
                Thumbs.shared.paused = n != nil || player.pipActive
                if n == nil && !player.pipActive { prefetchThumbs() }
            }
            .onChange(of: store.channels.count) { _ in
                prefetchThumbs()
                if let n = pendingPlay { pendingPlay = nil; playByName(n) }
                // 2.6.0：频道列表加载好后低频体检线路（条件不满足直接跳过）
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { LiveHealth.shared.runIfDue() }
            }
            .onChange(of: scenePhase) { ph in
                switch ph {
                case .background:
                    player.enterBackground()
                    vodPlayer.enterBackground()
                    // 家长锁：切到后台重新上锁
                    store.parentalUnlocked = false
                case .active:
                    player.enterForeground()
                    vodPlayer.enterForeground()
                    Updater.shared.autoCheckIfNeeded()
                    ReminderCenter.shared.prune()
                    Task { await store.autoRefreshIfDue(launch: false) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { LiveHealth.shared.runIfDue() }
                default: break
                }
            }
            // 点了画中画：播放页收起，小窗继续播；从小窗点“还原”再打开播放页
            .onChange(of: player.pipActive) { on in
                if on, scenePhase == .active, playing != nil { playing = nil }
                if !on && playing == nil { Thumbs.shared.paused = false; prefetchThumbs() }
            }
            .onAppear {
                player.store = store
                vodPlayer.store = store
                // 开始点播前停掉直播（含画中画小窗），两边不会同时出声
                vodPlayer.stopLive = { [weak p = player] in
                    guard let p = p, p.channel != nil || p.pipActive else { return }
                    p.stop()
                }
                player.restoreUI = {
                    if playing == nil, let c = player.channel { playing = c }
                }
                LiveNow.endAll()
                prefetchThumbs()
                Updater.shared.autoCheckIfNeeded()
            }
            // 强制更新：停掉播放，关掉播放页，只留更新页面
            .onReceive(Updater.shared.$blocking) { m in
                guard m != nil else { return }
                if playing != nil { playing = nil }
                player.stop()
                vodPlayer.stop()
            }
            .fullScreenCover(item: $playing, onDismiss: {
                player.screenVisible = false
                // 画中画中关掉播放页：小窗继续播
                if !player.pipActive { player.stop() }
                coverDrag.progress = 0
            }) { _ in
                PlayerScreen(player: player, channels: zapList.isEmpty ? store.channels : zapList, drag: coverDrag)
                    .environmentObject(store)
                    .liquidGlassVersion(.v27)
                    .modifier(ClearCover())
            }
    }

    /// 2.5.0：深链、外部文件、自动刷新、测速排序时机
    private func withLinks<V: View>(_ content: V) -> some View {
        content
            // 播放器在用（含画中画）时，线路测速排序先不改顺序
            .onReceive(player.$channel.map { $0 != nil }.removeDuplicates()) { busy in
                store.playerBusy = busy
            }
            // 2.5.0：深链 nptv://…（URL Scheme / 小组件 / 通知 / 快捷指令）和从别的 App 打开的文件
            .onOpenURL { url in handleLink(url) }
            .onReceive(DeepLinkCenter.shared.$pending) { u in
                guard let u = u else { return }
                DispatchQueue.main.async {
                    DeepLinkCenter.shared.pending = nil
                    handleLink(u)
                }
            }
            // 订阅定时自动刷新：前台每 30 分钟看一次是否到时间
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_800_000_000_000)
                    if scenePhase == .active { await store.autoRefreshIfDue(launch: false) }
                }
            }
            .alert(L("添加直播订阅？"), isPresented: Binding(get: { importConfirm != nil }, set: { if !$0 { importConfirm = nil } })) {
                Button(L("取消"), role: .cancel) { importConfirm = nil }
                Button(L("添加")) {
                    if let u = importConfirm { store.addSubscription(name: "", url: u); withAnimation { tab = 1 } }
                    importConfirm = nil
                }
            } message: {
                Text(importConfirm ?? "")
            }
            .background(
                Color.clear.frame(width: 0, height: 0)
                    .alert(L("恢复这个备份？"), isPresented: Binding(get: { restoreCandidate != nil }, set: { if !$0 { restoreCandidate = nil } })) {
                        Button(L("取消"), role: .cancel) { restoreCandidate = nil }
                        Button(L("恢复"), role: .destructive) {
                            if let p = restoreCandidate {
                                LiveBackup.apply(p, store: store)
                                linkMessage = p.hasVOD ? L("已恢复。影视源等影视数据需要重新打开 App 后生效。") : L("已恢复")
                            }
                            restoreCandidate = nil
                        }
                    } message: {
                        Text(L("当前的订阅、收藏和设置会被备份里的内容覆盖。"))
                    }
            )
            .overlay(
                Color.clear.frame(width: 0, height: 0)
                    .alert(linkMessage ?? "", isPresented: Binding(get: { linkMessage != nil }, set: { if !$0 { linkMessage = nil } })) {
                        Button(L("好"), role: .cancel) {}
                    }
            )
    }

    @ViewBuilder private var tabs: some View {
        let style = NPTV264Logic.NavBarStyle(rawValue: navStyle) ?? .capsule
        if style == .standard {
            standardTabs
        } else if #available(iOS 16.0, *) {
            // 2.6.4：悬浮样式需要 iOS 16+ 才能藏起系统标签栏；iOS 15 回退到标准标签栏
            floatingTabs(style: style)
        } else {
            standardTabs
        }
    }

    /// 2.6.4：悬浮导航栏（悬浮胶囊 / 自动隐藏 / 迷你悬浮球）：系统标签栏藏起来，
    /// 底部叠自己的悬浮条；内容底部留出 100pt，免得悬浮条盖住内容。
    /// 藏标签栏用的 .toolbar(.hidden, for: .tabBar) 是 iOS 16+ 的 API，必须放在
    /// @available(iOS 16.0, *) 的单独 View 里（直接写在 #available 分支里编译器仍报错）；
    /// 调用方 tabs 已在 iOS 16+ 分支才进这里，iOS 15 走 standardTabs 不变。
    @ViewBuilder private func floatingTabs(style: NPTV264Logic.NavBarStyle) -> some View {
        if #available(iOS 16.0, *) {
            FloatingTabsView(tab: $tab, navHidden: $navHidden, style: style) { tabPages }
        } else {
            standardTabs
        }
    }

    @ViewBuilder private var standardTabs: some View {
        tabPages
    }

    @ViewBuilder private var tabPages: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $tab) {
                Tab(L("影视"), systemImage: "film.fill", value: 4) { VODHomeView() }
                Tab(L("直播"), systemImage: "play.tv.fill", value: 0) { HomeView(open: open, goConfig: goConfig, catchup: openCatchup) }
                Tab(L("配置"), systemImage: "list.bullet.rectangle.portrait.fill", value: 1) { ConfigView() }
                Tab(L("设置"), systemImage: "gearshape.fill", value: 2) { SettingsView() }
                Tab(value: 3, role: .search) { SearchView(open: open, catchup: openCatchup) }
            }
            .tint(.red)
            .nptvSidebarAdaptable()
        } else {
            TabView(selection: $tab) {
                VODHomeView().tabItem { Label(L("影视"), systemImage: "film.fill") }.tag(4)
                HomeView(open: open, goConfig: goConfig, catchup: openCatchup).tabItem { Label(L("直播"), systemImage: "play.tv.fill") }.tag(0)
                SearchView(open: open, catchup: openCatchup).tabItem { Label(L("搜索"), systemImage: "magnifyingglass") }.tag(3)
                ConfigView().tabItem { Label(L("配置"), systemImage: "list.bullet.rectangle.portrait.fill") }.tag(1)
                SettingsView().tabItem { Label(L("设置"), systemImage: "gearshape.fill") }.tag(2)
            }
            .accentColor(.red)
        }
    }

    private func goConfig() {
        withAnimation { tab = 1 }
    }

    private func open(_ c: Channel, _ list: [Channel]) {
        // 看直播时停掉点播（播放器在后台回收）
        if vodPlayer.active { vodPlayer.stop() }
        player.store = store
        var l = list.isEmpty ? store.visibleChannels : list
        if !l.contains(where: { $0.name == c.name }) { l.insert(c, at: 0) }
        zapList = l
        player.play(c)
        playing = c
    }

    /// 节目单里点“回看”：打开频道，再让播放器从节目开头回看
    private func openCatchup(_ c: Channel, _ p: Programme) {
        open(c, store.visibleChannels)
        if let msg = player.playCatchup(p) { linkMessage = msg }
    }

    // MARK: 深链

    private func handleLink(_ url: URL) {
        if url.isFileURL { handleFile(url); return }
        guard url.scheme?.lowercased() == DeepLink.scheme else { return }
        if Updater.shared.blocking != nil { return }
        switch url.host?.lowercased() ?? "" {
        case "play":
            guard let n = DeepLink.param(url, "name"), !n.isEmpty else { return }
            if let t = NPTV263Logic.tab(forLink: "play") { withAnimation { tab = t.rawValue } }
            if store.channels.isEmpty { pendingPlay = n } else { playByName(n) }
        case "group":
            guard let g = DeepLink.param(url, "name"), !g.isEmpty else { return }
            if playing != nil { playing = nil }
            if let t = NPTV263Logic.tab(forLink: "group") { withAnimation { tab = t.rawValue } }
            store.requestedGroup = g
        case "import":
            guard let u = DeepLink.param(url, "url")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  u.lowercased().hasPrefix("http") else { return }
            importConfirm = u
        case "vod":
            let wd = DeepLink.param(url, "wd") ?? DeepLink.param(url, "q") ?? ""
            if playing != nil { playing = nil }
            if let t = NPTV263Logic.tab(forLink: "vod") { withAnimation { tab = t.rawValue } }
            guard !wd.isEmpty else { return }
            // 等影视页出现后再发
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(name: .nptvVODSearch, object: wd)
            }
        default:
            break
        }
    }

    /// 从“文件”/隔空投送/其他 App 打开的文件：.json 当备份恢复（先确认），m3u / txt 当直播源导入
    private func handleFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "json" {
            guard let d = LiveBackup.read(url), let p = LiveBackup.parse(d) else {
                linkMessage = L("这不是 NPTV 备份文件。TVBox 配置请在“影视 › 影视源”里用地址导入。")
                return
            }
            restoreCandidate = p
        } else {
            if let err = store.importLocalSource(url) { linkMessage = err } else { withAnimation { tab = 1 } }
        }
    }

    private func playByName(_ n: String) {
        guard let c = store.findChannel(n) else {
            linkMessage = LF("没有找到频道“%@”", n)
            return
        }
        if store.hiddenGroups.contains(c.group) || store.isLockedGroup(c.group) {
            Task {
                guard await store.unlockParental() else { return }
                open(c, store.visibleChannels)
            }
        } else {
            open(c, store.visibleChannels)
        }
    }

    private func prefetchThumbs() {
        Thumbs.shared.prefetch(store.visibleChannels.compactMap { c in
            let i = store.preferredLine[c.name] ?? 0
            let u = c.urls.indices.contains(i) ? c.urls[i] : c.urls.first
            return u.map { (c.name, $0) }
        })
    }
}

/// 2.6.4：悬浮导航栏的壳（iOS 16+ 才有 .toolbar(.hidden, for: .tabBar)，
/// 必须整个 View 标 @available，否则目标 iOS 15 的项目编译报错；
/// iOS 15 不进这里，RootView.tabs 在 iOS 15 上直接走 standardTabs）。
@available(iOS 16.0, *)
struct FloatingTabsView<Pages: View>: View {
    @Binding var tab: Int
    @Binding var navHidden: Bool
    var style: NPTV264Logic.NavBarStyle
    @ViewBuilder var pages: () -> Pages

    var body: some View {
        ZStack(alignment: .bottom) {
            pages()
                .toolbar(.hidden, for: .tabBar)
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: style == .miniBall ? 84 : 100) }
            if style == .miniBall {
                HStack {
                    Spacer()
                    MiniBallNav(tab: $tab) { withAnimation { tab = 3 } }
                }
                .padding(.trailing, 18)
                .padding(.bottom, 10)
            } else {
                CapsuleTabBar(tab: $tab, hidden: style == .autoHide && navHidden,
                              onSearch: { withAnimation { tab = 3 } },
                              onReselect: { t in
                                  NotificationCenter.default.post(name: .nptvScrollToTop, object: t)
                              })
                    .padding(.bottom, 10)
            }
        }
        .onChange(of: tab) { _ in navHidden = false }
        .onReceive(NotificationCenter.default.publisher(for: .nptvNavBarAutoHide)) { n in
            guard style == .autoHide, let h = n.object as? Bool else { return }
            withAnimation(Quiet.slide) { navHidden = h }
        }
    }
}

/// 页面顶部：左上角大字标题
struct PageHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 32, weight: .heavy, design: .rounded))
                .foregroundStyle(LinearGradient(colors: [Color(red: 1, green: 0.25, blue: 0.35), Color(red: 0.55, green: 0.35, blue: 1)],
                                                startPoint: .leading, endPoint: .trailing))
            Spacer()
            trailing()
        }
        .padding(.horizontal, 18).padding(.top, 6).padding(.bottom, 2)
    }
}

/// 首页：频道
struct HomeView: View {
    @EnvironmentObject var store: Store
    let open: (Channel, [Channel]) -> Void
    var goConfig: () -> Void = {}
    var catchup: ((Channel, Programme) -> Void)? = nil
    @State private var group = "全部"   // 内部用中文键：全部 / 收藏 / 最近 / 订阅里的分组名
    /// 2.6.0：首页「正在热播」
    @AppStorage("hotNow") private var hotNow = true

    private var groupTabs: [String] { store.groupTabs }
    private var list: [Channel] { store.list(forTab: group) }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                PageHeader(title: L("直播")) { if store.loading { ProgressView() } }
                tabBar
                if let e = store.error, !store.subscriptions.isEmpty { banner(e) }
                if store.subscriptions.isEmpty {
                    Spacer()
                    EmptySubsView(goConfig: goConfig)
                    Spacer()
                    Spacer()
                } else if store.channels.isEmpty {
                    Spacer()
                    if store.loading { ProgressView(L("正在加载频道…")) }
                    else { Text(L("没有频道，去“配置”里添加订阅")).foregroundColor(.secondary) }
                    Spacer()
                } else {
                    if store.isLockedGroup(group) {
                        Spacer()
                        lockedPrompt
                        Spacer()
                    } else {
                        ChannelGrid(list: list, open: open, catchup: catchup,
                                    header: hotNow && (group == "全部" || group == "收藏") && !store.epg.isEmpty
                                        ? AnyView(HotNowRow(open: open)) : nil)
                            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: group)
                    }
                }
            }
        }
        // 深链 nptv://group?name=
        .onReceive(store.$requestedGroup) { g in
            guard let g = g else { return }
            DispatchQueue.main.async {
                store.requestedGroup = nil
                if let t = groupTabs.first(where: { $0 == g || $0 == "my:" + g }) { select(t) }
            }
        }
        // 2.6.0：回到频道列表时看一下要不要体检线路（30 分钟内体检过 / 不在 Wi-Fi / 低电量直接跳过）
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { LiveHealth.shared.runIfDue() } }
        // 分组被隐藏 / 订阅换了：回到“全部”
        .onChange(of: groupTabs) { tabs in
            if !tabs.contains(group) { group = "全部" }
        }
    }

    private var lockedPrompt: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill").font(.system(size: 38, weight: .semibold)).foregroundColor(.red)
            Text(L("这个分组已上锁")).font(.headline)
            Button {
                Task { _ = await store.unlockParental() }
            } label: {
                Label(L("验证并解锁"), systemImage: "faceid")
                    .font(.subheadline.weight(.semibold)).foregroundColor(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
            }
            .glassStyleButton(shape: .capsule, prominent: true, tint: .red)
        }
    }

    private func select(_ t: String) {
        if store.isLockedGroup(t) {
            Task {
                if await store.unlockParental() {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { group = t }
                }
            }
        } else {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { group = t }
        }
    }

    /// 内置分组名（全部 / 收藏 / 最近 / 其他）翻译；订阅里来的分组名原样显示
    static func groupTitle(_ g: String) -> String {
        if g.hasPrefix("my:") { return String(g.dropFirst(3)) }
        return ["全部", "收藏", "最近", "其他"].contains(g) ? L(g) : g
    }

    // 分组：没选中的是液态玻璃胶囊；选中的是实心红色渐变 + 白字，浅色 / 深色模式都看得清
    private var tabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(groupTabs, id: \.self) { t in
                        let on = group == t
                        Button {
                            select(t)
                            withAnimation { proxy.scrollTo(t, anchor: .center) }
                        } label: {
                            (store.lockedGroups.contains(t) ? Text(Image(systemName: "lock.fill")) + Text(" ") + Text(Self.groupTitle(t)) : Text(Self.groupTitle(t)))
                                .font(.subheadline.weight(on ? .semibold : .medium))
                                .foregroundColor(on ? .white : .primary.opacity(0.85))
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .background(chipBackground(on))
                                .scaleEffect(on ? 1.0 : 0.96)
                        }
                        .buttonStyle(PressStyle())
                        .id(t)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }

    @ViewBuilder private func chipBackground(_ on: Bool) -> some View {
        if on {
            Capsule()
                .fill(LinearGradient(colors: [Color(red: 1, green: 0.27, blue: 0.38), Color(red: 0.85, green: 0.15, blue: 0.45)],
                                     startPoint: .leading, endPoint: .trailing))
                .shadow(color: Color(red: 0.95, green: 0.2, blue: 0.35).opacity(0.35), radius: 6, y: 2)
        } else {
            Color.clear.glassBG(.capsule)
        }
    }

    private func banner(_ e: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark").foregroundColor(.orange)
            Text(e).font(.footnote).lineLimit(2)
            Spacer(minLength: 4)
            Button(L("重试")) { Task { await store.reload() } }
                .font(.footnote.weight(.semibold))
                .disabled(store.loading)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .glassBG(.roundedRect(cornerRadius: 14))
        .padding(.horizontal, 14).padding(.bottom, 6)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// 频道长按菜单打开的面板
enum ChannelSheet: Identifiable {
    case epg(Channel)
    case lines(Channel)
    var id: String {
        switch self {
        case .epg(let c): return "epg|" + c.name
        case .lines(let c): return "lines|" + c.name
        }
    }
}

/// 两列频道卡片
struct ChannelGrid: View {
    @EnvironmentObject var store: Store
    let list: [Channel]
    let open: (Channel, [Channel]) -> Void
    /// 节目单里点“回看”：打开频道并从节目开头回看（RootView 接到播放器）
    var catchup: ((Channel, Programme) -> Void)? = nil
    /// 2.6.0：网格上方的内容（首页「正在热播」）
    var header: AnyView? = nil
    @State private var sheet: ChannelSheet?
    /// 2.6.4：导航栏自动隐藏用的上一次滚动值 + 当前隐藏状态（只在状态变了才发通知）
    @State private var lastOffset: CGFloat = 0
    @State private var navHidden = false

    var body: some View {
        // 2.6.4：回顶部——胶囊底栏点当前直播项时发 .nptvScrollToTop(object=0)，这里接住滚回顶；
        // 滚动偏移顺便推导航栏自动隐藏（自动隐藏样式时 RootView 接）
        ScrollViewReader { proxy in
            ScrollView {
                GeometryReader { g in
                    Color.clear.preference(key: NPTV264NavScrollKey.self,
                                           value: -g.frame(in: .named("channelGridScroll")).minY)
                }
                .frame(height: 0)
                .id("liveTop")
                if let h = header { h.padding(.horizontal, 14).padding(.top, 4) }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 14) {
                    ForEach(list) { c in
                        Button { open(c, list) } label: { ChannelCard(channel: c) }
                            .buttonStyle(PressStyle())
                            .contextMenu {
                                Button { store.toggleFav(c) } label: {
                                    Label(store.isFav(c) ? L("取消收藏") : L("收藏"), systemImage: store.isFav(c) ? "star.slash" : "star")
                                }
                                GroupMenuItems(channel: c)
                                Button { sheet = .epg(c) } label: {
                                    Label(L("节目单与预约"), systemImage: "calendar")
                                }
                                if c.urls.count > 1 {
                                    Button { sheet = .lines(c) } label: {
                                        Label(LF("线路与测速（%@）", "\(c.urls.count)"), systemImage: "speedometer")
                                    }
                                }
                            }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .coordinateSpace(name: "channelGridScroll")
            .onPreferenceChange(NPTV264NavScrollKey.self) { v in
                // 往下滚过 140pt 藏底栏，往上滚回来或回到顶部现；只在状态变了才发通知
                let down = v > lastOffset + 8
                let up = v < lastOffset - 8
                lastOffset = v
                if v > 140, down, !navHidden {
                    navHidden = true
                    NotificationCenter.default.post(name: .nptvNavBarAutoHide, object: true)
                } else if (v < 40 || up), navHidden {
                    navHidden = false
                    NotificationCenter.default.post(name: .nptvNavBarAutoHide, object: false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .nptvScrollToTop)) { n in
                if (n.object as? Int) == 0 {
                    withAnimation(Quiet.slide) { proxy.scrollTo("liveTop", anchor: .top) }
                }
            }
        }
        .refreshable { await store.reload() }
        .sheet(item: $sheet) { s in
            switch s {
            case .epg(let c): LiveEPGSheet(channel: c, onCatchup: catchup).environmentObject(store)
            case .lines(let c): LiveLinesSheet(name: c.name).environmentObject(store)
            }
        }
    }
}

/// 搜索：频道名或正在播的节目
struct SearchView: View {
    @EnvironmentObject var store: Store
    let open: (Channel, [Channel]) -> Void
    var catchup: ((Channel, Programme) -> Void)? = nil
    @State private var q = ""
    @FocusState private var focused: Bool
    /// 2.6.0：0 = 频道，1 = 节目单（全局搜节目）
    @State private var mode = 0
    /// 2.6.2：直播搜索历史
    @State private var history = SearchHistory.load("liveSearchHist")

    private func addHistory() {
        history.add(q)
        history.save("liveSearchHist")
    }
    private func openAndRemember(_ c: Channel, _ l: [Channel]) {
        if !q.trimmingCharacters(in: .whitespaces).isEmpty { addHistory() }
        open(c, l)
    }

    private var results: [Channel] {
        let k = q.trimmingCharacters(in: .whitespaces)
        let all = store.visibleChannels
        guard !k.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(k) ||
            (store.nowNext($0).now?.title.localizedCaseInsensitiveContains(k) ?? false) }
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                PageHeader(title: L("搜索")) { EmptyView() }
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField(mode == 1 ? L("搜索节目（哪个台在播、几点播）") : L("搜索频道或正在播的节目"), text: $q)
                        .focused($focused)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { addHistory() }
                    if !q.isEmpty {
                        Button { q = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .glassBG(.capsule)
                .padding(.horizontal, 14).padding(.vertical, 8)
                Picker("", selection: $mode) {
                    Text(L("频道")).tag(0)
                    Text(L("节目单")).tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14).padding(.bottom, 6)
                // 2.6.2：搜索历史（点一下就搜，可单删 / 清空）
                if q.isEmpty && !history.items.isEmpty && !store.channels.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(L("搜索历史")).font(.subheadline.weight(.semibold))
                            Spacer()
                            Button(L("清空")) { history.clear(); history.save("liveSearchHist") }.font(.footnote)
                        }
                        SearchChips(items: Array(history.items.prefix(12)), onPick: { q = $0; focused = false },
                                    onRemove: { history.remove($0); history.save("liveSearchHist") })
                    }
                    .padding(.horizontal, 16).padding(.bottom, 6)
                }
                if store.channels.isEmpty {
                    Spacer()
                    Text(L("还没有订阅")).foregroundColor(.secondary)
                    Spacer()
                } else if mode == 1 {
                    EPGSearchList(query: q, open: openAndRemember, catchup: catchup.map { cb in { c, p in addHistory(); cb(c, p) } })
                } else if results.isEmpty {
                    Spacer()
                    Text(LF("没有找到“%@”", q)).foregroundColor(.secondary)
                    Spacer()
                } else {
                    ChannelGrid(list: results, open: openAndRemember, catchup: catchup)
                }
            }
        }
        .onAppear { focused = q.isEmpty }
    }
}

/// 配置：订阅管理
struct ConfigView: View {
    @EnvironmentObject var store: Store
    @State private var newName = ""
    @State private var newURL = ""
    @State private var selecting = false
    @State private var selected = Set<UUID>()
    @State private var confirmDelete = false
    /// 2.5.0：编辑订阅 / 从文件导入 / 测速
    @State private var editing: Subscription?
    @State private var importingFile = false
    @State private var importError: String?
    @State private var sortingAll = false
    /// 2.6.0：扫码导入 / 地址批量导入导出
    @EnvironmentObject var vod: VODStore
    @State private var scanning = false
    @State private var addrImport: AddrImportReq?
    @State private var addrExport = false
    @State private var scanNote: String?
    @State private var scannedVOD: String?

    private var urlOK: Bool {
        let u = newURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return u.hasPrefix("http://") || u.hasPrefix("https://")
    }
    private var current: Subscription? { store.subscriptions.first { $0.id == store.currentSubID } }

    var body: some View {
        NavigationView {
            Form {
                // 当前订阅状态
                if !store.subscriptions.isEmpty {
                    Section {
                        statusCard
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                GlassSection {
                    ForEach(store.subscriptions) { s in
                        Button {
                            if selecting {
                                if selected.contains(s.id) { selected.remove(s.id) } else { selected.insert(s.id) }
                            } else {
                                Task { await store.select(s) }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                if selecting { SelectCircle(on: selected.contains(s.id)) }
                                Image(systemName: s.id == store.currentSubID ? "dot.radiowaves.left.and.right" : "list.bullet.rectangle")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 34, height: 34)
                                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(LinearGradient(colors: s.id == store.currentSubID
                                                             ? [Color(red: 1, green: 0.35, blue: 0.4), Color.red]
                                                             : [Color.gray.opacity(0.8), Color.gray],
                                                             startPoint: .top, endPoint: .bottom)))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name).foregroundColor(.primary).font(.body.weight(.medium)).lineLimit(1)
                                    Text(s.isLocalFile ? LF("本地文件 · %@", URL(string: s.url)?.lastPathComponent ?? "") : (URL(string: s.url)?.host ?? s.url))
                                        .font(.caption).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if s.id == store.currentSubID {
                                    Text(L("使用中")).font(.caption2.weight(.bold)).foregroundColor(.red)
                                        .padding(.horizontal, 7).padding(.vertical, 3)
                                        .background(Capsule().fill(Color.red.opacity(0.12)))
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .contextMenu {
                            Button { editing = s } label: { Label(L("编辑"), systemImage: "pencil") }
                            if s.id != store.currentSubID {
                                Button { Task { await store.select(s) } } label: { Label(L("切换到这个订阅"), systemImage: "arrow.right.circle") }
                            } else {
                                Button { Task { await store.reload() } } label: { Label(L("刷新"), systemImage: "arrow.clockwise") }
                            }
                            if !s.isLocalFile {
                                Button { UIPasteboard.general.string = s.url } label: { Label(L("复制订阅地址"), systemImage: "doc.on.doc") }
                            }
                            Button(role: .destructive) { store.removeSubscriptions(ids: [s.id]) } label: { Label(L("删除"), systemImage: "trash") }
                        }
                        .swipeActions(edge: .leading) {
                            Button { editing = s } label: { Label(L("编辑"), systemImage: "pencil") }.tint(.orange)
                        }
                    }
                    .onDelete { idx in store.removeSubscriptions(at: idx) }
                    if selecting && !store.subscriptions.isEmpty {
                        MultiSelectBar(total: store.subscriptions.count, selected: selected.count,
                                       onToggleAll: {
                                           selected = selected.count >= store.subscriptions.count
                                               ? [] : Set(store.subscriptions.map { $0.id })
                                       },
                                       onDelete: { confirmDelete = true })
                    }
                    if store.subscriptions.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 30, weight: .semibold))
                                .foregroundColor(.red.opacity(0.8))
                            Text(L("还没有订阅")).font(.headline)
                            Text(L("在下面填入 m3u / txt 订阅地址，名称可以不填。")).font(.caption).foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                } header: {
                    HStack {
                        Text(L("订阅"))
                        Spacer()
                        if !store.subscriptions.isEmpty {
                            Button(selecting ? L("完成") : L("多选")) {
                                selecting.toggle()
                                if !selecting { selected = [] }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                        }
                    }
                } footer: {
                    if !store.subscriptions.isEmpty {
                        Text(selecting ? L("点按勾选要删除的订阅。") : L("点一下切换，左滑删除，右滑或长按编辑（UA / Referer / 节目单 / 自动刷新）；点“多选”可全选批量删除。"))
                    }
                }

                GlassSection {
                    HStack(spacing: 10) {
                        Image(systemName: "tag").foregroundColor(.secondary).frame(width: 20)
                        TextField(L("名称（可不填）"), text: $newName)
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "link").foregroundColor(.secondary).frame(width: 20)
                        TextField(L("m3u / txt 订阅地址"), text: $newURL)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button {
                            if let t = UIPasteboard.general.string { newURL = t.trimmingCharacters(in: .whitespacesAndNewlines) }
                        } label: {
                            Image(systemName: "doc.on.clipboard").foregroundColor(.red)
                        }
                        .buttonStyle(.borderless)
                    }
                    Button {
                        store.addSubscription(name: newName, url: newURL)
                        newName = ""; newURL = ""
                    } label: {
                        Label(L("添加"), systemImage: "plus.circle.fill")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .glassStyleButton(shape: .roundedRect(cornerRadius: 14), prominent: true,
                                      tint: urlOK ? .red : .gray)
                    .disabled(!urlOK)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    Button { importingFile = true } label: {
                        Label(L("从文件导入 m3u / txt"), systemImage: "doc.badge.plus")
                    }
                    Button { scanning = true } label: {
                        Label(L("扫码导入"), systemImage: "qrcode.viewfinder")
                    }
                    Button { addrImport = AddrImportReq(text: "") } label: {
                        Label(L("批量导入订阅地址"), systemImage: "square.and.arrow.down.on.square")
                    }
                    Button { addrExport = true } label: {
                        Label(L("导出订阅地址"), systemImage: "square.and.arrow.up.on.square")
                    }
                    .disabled(store.subscriptions.allSatisfy { $0.isLocalFile })
                } header: { Text(L("添加订阅")) } footer: {
                    Text(L("订阅里的线路支持 HLS、HTTP、RTMP、RTSP、UDP/RTP 组播转发等协议；同名频道会合并成一个频道的多条线路。支持 m3u（含 #EXTVLCOPT / |User-Agent= 请求头、回看 catchup）和 TXT（#genre# 分组、$线路名），GBK 编码也能识别。"))
                }

                if !store.channels.isEmpty {
                    GlassSection {
                        Button {
                            sortingAll = true
                            Task {
                                await store.sortFavoritesAndRecentsBySpeed()
                                sortingAll = false
                            }
                        } label: {
                            HStack {
                                Label(L("收藏和最近频道：线路测速排序"), systemImage: "speedometer")
                                Spacer()
                                if sortingAll { ProgressView() }
                            }
                        }
                        .disabled(sortingAll || (store.favorites.isEmpty && store.recents.isEmpty))
                    } header: { Text(L("线路")) } footer: {
                        Text(L("给有多条线路的频道测速，延迟低的排前面，手选的首选线路保持第一。单个频道可以在首页长按 › 线路与测速。"))
                    }
                }
            }
            .modifier(ClearList())
            .background(AppBackground())
            .navigationTitle(L("配置"))
            .sheet(item: $editing) { s in
                SubscriptionEditView(sub: s).environmentObject(store)
            }
            .sheet(isPresented: $scanning) {
                QRScanSheet(title: L("扫码导入订阅")) { handleScan($0) }
            }
            .sheet(item: $addrImport) { r in
                AddressImportSheet(scope: .live, initialText: r.text) { store.importLiveAddresses($0) }
            }
            .sheet(isPresented: $addrExport) {
                AddressExportSheet(scope: .live, items: store.liveAddressEntries())
            }
            .alert(scanNote ?? "", isPresented: Binding(get: { scanNote != nil }, set: { if !$0 { scanNote = nil } })) {
                Button(L("好"), role: .cancel) {}
            }
            .confirmationDialog(L("这是影视配置地址"), isPresented: Binding(get: { scannedVOD != nil }, set: { if !$0 { scannedVOD = nil } }),
                                titleVisibility: .visible, presenting: scannedVOD) { u in
                Button(L("加到影视配置订阅")) {
                    let r = vod.importVODAddresses([AddressEntry(name: "", url: u, kind: .config)])
                    scanNote = LF("新增 %@ 条、跳过 %@ 条", "\(r.added)", "\(r.skipped)")
                }
                Button(L("当作直播订阅填入")) { newURL = u }
                Button(L("取消"), role: .cancel) {}
            } message: { u in Text(u) }
            .background(
                Color.clear.frame(width: 0, height: 0)
                    .fileImporter(isPresented: $importingFile, allowedContentTypes: LiveFileTypes.sources, allowsMultipleSelection: false) { r in
                        guard case .success(let urls) = r, let u = urls.first else { return }
                        importError = store.importLocalSource(u)
                    }
                    .alert(importError ?? "", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
                        Button(L("好"), role: .cancel) {}
                    }
            )
            .alert(LF("删除所选 %@ 个订阅？", "\(selected.count)"), isPresented: $confirmDelete) {
                Button(L("取消"), role: .cancel) {}
                Button(L("删除"), role: .destructive) {
                    store.removeSubscriptions(ids: selected)
                    selected = []
                    selecting = false
                }
            } message: {
                Text(L("删掉正在使用的订阅会自动切到下一个。"))
            }
        }
        .navigationViewStyle(.stack)
    }

    /// 2.6.0：扫码结果：单个直播地址填进输入框（可改名后点添加），多条进批量导入，nptv:// 深链直接打开
    private func handleScan(_ raw: String) {
        switch QRPayload.classify(raw) {
        case .deepLink(let u):
            if let url = URL(string: u) { UIApplication.shared.open(url) }
        case .live(let u), .url(let u):
            if let e = AddressIO.parse(raw).first, !e.name.isEmpty { newName = e.name }
            newURL = u
            scanNote = L("已填入订阅地址，确认后点“添加”。")
        case .vod(let u):
            scannedVOD = u
        case .list(let items):
            addrImport = AddrImportReq(text: AddressIO.exportText(items))
        case .liveText(let t):
            // 二维码里直接是频道列表：存成本地文件订阅
            if let f = SharePresenter.tempFile("scan-\(Int(Date().timeIntervalSince1970)).m3u", t) {
                scanNote = store.importLocalSource(f) ?? L("已导入为本地文件订阅")
            }
        case .vodText:
            scanNote = L("这是 TVBox 配置内容，请到「影视 › 影视源 › 导入 TVBox 配置」粘贴导入。")
        case .unknown(let t):
            scanNote = LF("没有识别出订阅地址：%@", String(t.prefix(80)))
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("当前订阅")).font(.caption).foregroundColor(.secondary)
                    Text(current?.name ?? "—").font(.title3.weight(.bold)).lineLimit(1)
                }
                Spacer()
                Button { Task { await store.reload() } } label: {
                    HStack(spacing: 6) {
                        if store.loading { ProgressView().scaleEffect(0.8).tint(.white) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(store.loading ? L("刷新中") : L("刷新"))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                }
                .glassStyleButton(shape: .capsule, prominent: true, tint: .red)
                .disabled(store.loading)
            }
            HStack(spacing: 0) {
                stat("\(store.channels.count)", L("频道"))
                Divider().frame(height: 28)
                stat("\(store.channels.filter { !store.programmes(for: $0).isEmpty }.count)", L("有节目单"))
                Divider().frame(height: 28)
                stat(store.lastRefresh.map { Fmt.hm.string(from: $0) } ?? "—", L("上次刷新"))
            }
            if let e = store.error {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(e).fixedSize(horizontal: false, vertical: true)
                }
                .font(.footnote).foregroundColor(.orange)
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 26)
        .padding(.vertical, 4)
    }

    private func stat(_ v: String, _ t: String) -> some View {
        VStack(spacing: 2) {
            Text(v).font(.headline.monospacedDigit()).lineLimit(1)
            Text(t).font(.caption2).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

/// 首页空状态：还没有订阅
struct EmptySubsView: View {
    let goConfig: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [Color(red: 1, green: 0.25, blue: 0.35), Color(red: 0.55, green: 0.35, blue: 1)],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 96, height: 96)
                .glassBG(.circle)
            Text(L("还没有订阅")).font(.title3.weight(.bold)).foregroundColor(.primary)
            Text(L("在「配置」里添加 m3u / txt 订阅地址"))
                .font(.subheadline).foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button(action: goConfig) {
                Label(L("去添加订阅"), systemImage: "plus.circle.fill")
                    .font(.headline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 22).padding(.vertical, 12)
                    .background(Capsule().fill(LinearGradient(colors: [Color(red: 1, green: 0.27, blue: 0.38), Color(red: 0.85, green: 0.15, blue: 0.45)],
                                                              startPoint: .leading, endPoint: .trailing)))
            }
            .buttonStyle(PressStyle())
            .padding(.top, 4)
        }
        .padding(.horizontal, 32)
    }
}

/// 按下时轻轻缩小再弹回
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.65), value: configuration.isPressed)
    }
}

/// 深色背景加几团柔和的彩色光，让玻璃有东西可以折射
struct AppBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            if scheme == .dark {
                LinearGradient(colors: [Color(red: 0.05, green: 0.06, blue: 0.12), Color(red: 0.02, green: 0.02, blue: 0.05)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                LinearGradient(colors: [Color(red: 0.97, green: 0.96, blue: 0.99), Color(red: 0.93, green: 0.94, blue: 0.98)],
                               startPoint: .top, endPoint: .bottom)
            }
            RadialGradient(colors: [Color(red: 0.9, green: 0.2, blue: 0.35).opacity(0.35), .clear],
                           center: .topLeading, startRadius: 10, endRadius: 380)
            RadialGradient(colors: [Color(red: 0.25, green: 0.35, blue: 0.95).opacity(0.30), .clear],
                           center: .topTrailing, startRadius: 10, endRadius: 420)
            RadialGradient(colors: [Color(red: 0.5, green: 0.2, blue: 0.8).opacity(0.22), .clear],
                           center: .bottom, startRadius: 10, endRadius: 500)
            // 2.6.2：自定义壁纸（有就盖在默认渐变上面，带模糊和遮罩）
            WallpaperLayer()
        }
        // 背景铺满整个屏幕（状态栏、灵动岛、底部横条下面都有），不留黑边 / 白边。
        // 不能用 drawingGroup：它会把画面裁到安全区里面，顶部露出一条黑边。
        .ignoresSafeArea(.all, edges: .all)
        .allowsHitTesting(false)
    }
}

enum Fmt {
    static let hm: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}

/// 两列卡片：预览图 + 台标 + 正在播 / 下一个节目。
/// 只在自己的预览图更新时才重绘，滑动不卡。
struct ChannelCard: View {
    @EnvironmentObject var store: Store
    let channel: Channel
    @State private var img: UIImage?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            let nn = store.nowNext(channel, at: ctx.date)
            VStack(alignment: .leading, spacing: 6) {
                Color.black
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay(preview)
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 4) {
                            Circle().fill(Color.red).frame(width: 6, height: 6)
                            Text(L("直播")).font(.system(size: 10, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .glassBG(.capsule)
                        .padding(6)
                    }
                    .overlay(alignment: .topTrailing) {
                        HStack(spacing: 4) {
                            if !lineURL.isEmpty { LatencyBadge(url: lineURL, compact: true) }
                            if store.isFav(channel) {
                                Image(systemName: "star.fill").font(.caption2).foregroundColor(.yellow)
                                    .padding(5).glassBG(.circle)
                            }
                        }
                        .padding(6)
                    }
                    .overlay(alignment: .bottomLeading) {
                        Logo(url: store.logoURL(for: channel), name: channel.name)
                            .frame(width: 46, height: 28)
                            .padding(6)
                    }
                    .overlay(alignment: .bottom) {
                        if let n = nn.now {
                            GeometryReader { g in
                                Capsule().fill(PlayerTheme.current.gradient)
                                    .frame(width: max(g.size.width * progress(n, ctx.date), 4), height: 3)
                                    .frame(maxHeight: .infinity, alignment: .bottom)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(1)
                    if let n = nn.now {
                        Text(n.title).font(.caption).foregroundColor(.primary.opacity(0.75)).lineLimit(1)
                        if let x = nn.next {
                            Text("\(Fmt.hm.string(from: x.start)) \(x.title)").font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        } else {
                            Text("\(Fmt.hm.string(from: n.start))–\(Fmt.hm.string(from: n.stop))").font(.caption2).foregroundColor(.secondary)
                        }
                    } else {
                        Text(HomeView.groupTitle(channel.group)).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        Text(channel.urls.count > 1 ? LF("%@ 条线路", "\(channel.urls.count)") : " ").font(.caption2).foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 4)
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [.primary.opacity(0.22), .primary.opacity(0.04)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8))
            )
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .onAppear {
            img = Thumbs.shared.cached(channel.name)
            Thumbs.shared.appear(channel.name, url: lineURL)
        }
        .onDisappear { Thumbs.shared.disappear(channel.name) }
        .onReceive(Thumbs.shared.changed.filter { n in n == channel.name }.receive(on: RunLoop.main)) { _ in
            withAnimation(.easeInOut(duration: 0.35)) { img = Thumbs.shared.cached(channel.name) }
        }
    }

    private var lineURL: String {
        let i = store.preferredLine[channel.name] ?? 0
        return channel.urls.indices.contains(i) ? channel.urls[i] : (channel.urls.first ?? "")
    }

    @ViewBuilder private var preview: some View {
        if let img = img {
            Image(uiImage: img).resizable().scaledToFill().transition(.opacity)
        } else {
            ZStack {
                LinearGradient(colors: [Color.white.opacity(0.08), Color.white.opacity(0.02)], startPoint: .top, endPoint: .bottom)
                Logo(url: store.logoURL(for: channel), name: channel.name).frame(width: 80, height: 48).opacity(0.85)
            }
        }
    }

    private func progress(_ p: Programme, _ d: Date) -> CGFloat {
        let total = p.stop.timeIntervalSince(p.start)
        return total > 0 ? CGFloat(min(max(d.timeIntervalSince(p.start) / total, 0), 1)) : 0
    }
}

/// 台标：带缓存，台标站连不上时自动走 GitHub 镜像
struct Logo: View {
    let url: String
    let name: String
    init(url: String, name: String) { self.url = url; self.name = name }
    @State private var img: UIImage?
    @State private var gen = 0

    var body: some View {
        ZStack {
            if let i = img {
                Image(uiImage: i).resizable().scaledToFit().padding(3)
            } else {
                Text(String(name.prefix(4))).font(.caption2.weight(.semibold)).foregroundColor(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.black.opacity(0.35)))
        .task(id: "\(gen)|\(url)|\(name)") { img = await LogoCache.shared.image(url, name: name) }
        .onReceive(NotificationCenter.default.publisher(for: LogoCache.clearedNote)) { _ in
            img = nil
            gen += 1
        }
    }
}

actor LogoCache {
    static let shared = LogoCache()
    private var mem: [String: UIImage] = [:]
    private var failed = Set<String>()
    /// 2.5.0：失败记录存盘（3 天内不再请求同一个台标，频道多时不反复打网络）
    private var failedLoaded = false
    private var failedAt: [String: Double] = [:]
    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("logos")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static let clearedNote = Notification.Name("nptv.logos.cleared")

    nonisolated var folder: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("logos") }

    nonisolated func diskSize() -> Int64 { CacheSize.folder(folder) }

    /// 删掉台标缓存，界面上的台标重新下载
    func clear() {
        mem.removeAll()
        failed.removeAll()
        failedAt.removeAll()
        failedLoaded = true
        CacheSize.clear(dir)
        let n = Self.clearedNote
        DispatchQueue.main.async { NotificationCenter.default.post(name: n, object: nil) }
    }

    func image(_ url: String) async -> UIImage? { await image(url, name: "") }

    /// 2.5.0：订阅里的台标 → 节目单里的 <icon> → 按频道名到台标库（fanmingming/live）找。失败的记下来不再请求
    private var failedFile: URL { dir.appendingPathComponent("failed.plist") }

    private func loadFailed() {
        guard !failedLoaded else { return }
        failedLoaded = true
        if let d = try? Data(contentsOf: failedFile),
           let m = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Double] {
            let now = Date().timeIntervalSince1970
            failedAt = m.filter { now - $0.value < 3 * 86400 }
            failed.formUnion(failedAt.keys)
        }
    }

    private func markFailed(_ key: String) {
        failed.insert(key)
        failedAt[key] = Date().timeIntervalSince1970
        if let d = try? PropertyListSerialization.data(fromPropertyList: failedAt, format: .binary, options: 0) {
            try? d.write(to: failedFile)
        }
    }

    func image(_ url: String, name: String) async -> UIImage? {
        let key = url.isEmpty ? "name:" + LiveText.normalize(name) : url
        guard !url.isEmpty || !name.isEmpty else { return nil }
        loadFailed()
        if let i = mem[key] { return i }
        if failed.contains(key) { return nil }
        let f = dir.appendingPathComponent(Data(key.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".png")
        if let d = try? Data(contentsOf: f), let i = UIImage(data: d)?.preparingForDisplay() {
            mem[key] = i
            return i
        }
        var cands: [String] = []
        if !url.isEmpty {
            cands = [url]
            if let r = url.range(of: "live.fanmingming.cn/tv/") {
                let file = String(url[r.upperBound...])
                cands = ["https://cdn.jsdelivr.net/gh/fanmingming/live@main/tv/\(file)",
                         "https://fastly.jsdelivr.net/gh/fanmingming/live@main/tv/\(file)",
                         url,
                         "https://gcore.jsdelivr.net/gh/fanmingming/live@main/tv/\(file)"]
            }
        }
        if !name.isEmpty {
            if let icon = LiveLogoIndex.shared.icon(for: name), !cands.contains(icon) { cands.append(icon) }
            for n in LiveText.logoNames(name).prefix(2) {
                let file = n.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? n
                cands.append("https://cdn.jsdelivr.net/gh/fanmingming/live@main/tv/\(file).png")
            }
        }
        for c in cands {
            let enc = c.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? c
            guard let u = URL(string: c) ?? URL(string: enc) else { continue }
            var req = URLRequest(url: u, timeoutInterval: 8)
            req.setValue("Mozilla/5.0 (iPhone) TVPlayer", forHTTPHeaderField: "User-Agent")
            if let res = try? await URLSession.shared.data(for: req),
               (res.1 as? HTTPURLResponse)?.statusCode == 200,
               let i = UIImage(data: res.0)?.preparingForDisplay() {
                let d = res.0
                try? d.write(to: f)
                mem[key] = i
                return i
            }
        }
        markFailed(key)
        return nil
    }
}

/// 频道长按菜单里的“加入分组”
struct GroupMenuItems: View {
    @EnvironmentObject var store: Store
    let channel: Channel
    var body: some View {
        Menu {
            ForEach(store.myGroups, id: \.self) { g in
                Button { store.toggle(channel, inGroup: g) } label: {
                    if store.inGroup(channel, g) { Label(g, systemImage: "checkmark") } else { Text(g) }
                }
            }
            Button { NewGroupPrompt.ask { n in if let g = store.createGroup(n), !store.inGroup(channel, g) { store.toggle(channel, inGroup: g) } } } label: {
                Label(L("新建分组…"), systemImage: "plus")
            }
        } label: {
            Label(L("加入分组"), systemImage: "folder.badge.plus")
        }
    }
}

/// 输入分组名的弹窗（iOS 15 也能用的 UIAlertController）
enum NewGroupPrompt {
    @MainActor static func ask(title: String = L("新建分组"), initial: String = "", done: @escaping (String) -> Void) {
        let a = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = L("分组名称"); $0.text = initial; $0.clearButtonMode = .whileEditing }
        a.addAction(UIAlertAction(title: L("取消"), style: .cancel))
        a.addAction(UIAlertAction(title: L("好"), style: .default) { _ in
            let t = a.textFields?.first?.text ?? ""
            if !t.trimmingCharacters(in: .whitespaces).isEmpty { done(t) }
        })
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController else { return }
        while let p = top.presentedViewController { top = p }
        top.present(a, animated: true)
    }
}

/// 2.6.0：打开批量导入页（可带扫码得到的内容）
struct AddrImportReq: Identifiable {
    let id = UUID()
    let text: String
}
