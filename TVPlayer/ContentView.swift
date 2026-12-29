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
                .task { await store.reload() }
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
    @State private var tab = 0
    @State private var playing: Channel?
    @State private var zapList: [Channel] = []
    /// 播放页返回手势的进度（0 = 播放页盖住，1 = 滑走）
    @State private var coverDrag = CoverDrag()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSplash = true

    var body: some View {
        // 播放页往右拖时，下面的频道列表从略小、略暗慢慢恢复，像系统返回一样（只有这一层跟着手势刷新）
        CoverScale(drag: coverDrag, active: playing != nil, content: tabs)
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
            .onChange(of: store.channels.count) { _ in prefetchThumbs() }
            .onChange(of: scenePhase) { ph in
                switch ph {
                case .background:
                    player.enterBackground()
                    vodPlayer.enterBackground()
                case .active:
                    player.enterForeground()
                    vodPlayer.enterForeground()
                    Updater.shared.autoCheckIfNeeded()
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

    @ViewBuilder private var tabs: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $tab) {
                Tab(L("首页"), systemImage: "play.tv.fill", value: 0) { HomeView(open: open, goConfig: goConfig) }
                Tab(L("影视"), systemImage: "film.fill", value: 4) { VODHomeView() }
                Tab(L("配置"), systemImage: "list.bullet.rectangle.portrait.fill", value: 1) { ConfigView() }
                Tab(L("设置"), systemImage: "gearshape.fill", value: 2) { SettingsView() }
                Tab(value: 3, role: .search) { SearchView(open: open) }
            }
            .tint(.red)
        } else {
            TabView(selection: $tab) {
                HomeView(open: open, goConfig: goConfig).tabItem { Label(L("首页"), systemImage: "play.tv.fill") }.tag(0)
                VODHomeView().tabItem { Label(L("影视"), systemImage: "film.fill") }.tag(4)
                SearchView(open: open).tabItem { Label(L("搜索"), systemImage: "magnifyingglass") }.tag(3)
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
        zapList = list
        player.play(c)
        playing = c
    }

    private func prefetchThumbs() {
        Thumbs.shared.prefetch(store.channels.compactMap { c in
            let i = store.preferredLine[c.name] ?? 0
            let u = c.urls.indices.contains(i) ? c.urls[i] : c.urls.first
            return u.map { (c.name, $0) }
        })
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
    @State private var group = "全部"   // 内部用中文键：全部 / 收藏 / 最近 / 订阅里的分组名

    private var groupTabs: [String] { store.groupTabs }
    private var list: [Channel] { store.list(forTab: group) }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                PageHeader(title: "NPTV") { if store.loading { ProgressView() } }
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
                    ChannelGrid(list: list, open: open)
                        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: group)
                }
            }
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
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { group = t }
                            withAnimation { proxy.scrollTo(t, anchor: .center) }
                        } label: {
                            Text(Self.groupTitle(t))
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

/// 两列频道卡片
struct ChannelGrid: View {
    @EnvironmentObject var store: Store
    let list: [Channel]
    let open: (Channel, [Channel]) -> Void

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 14) {
                ForEach(list) { c in
                    Button { open(c, list) } label: { ChannelCard(channel: c) }
                        .buttonStyle(PressStyle())
                        .contextMenu {
                            Button { store.toggleFav(c) } label: {
                                Label(store.isFav(c) ? L("取消收藏") : L("收藏"), systemImage: store.isFav(c) ? "star.slash" : "star")
                            }
                            GroupMenuItems(channel: c)
                        }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .refreshable { await store.reload() }
    }
}

/// 搜索：频道名或正在播的节目
struct SearchView: View {
    @EnvironmentObject var store: Store
    let open: (Channel, [Channel]) -> Void
    @State private var q = ""
    @FocusState private var focused: Bool

    private var results: [Channel] {
        let k = q.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return store.channels }
        return store.channels.filter { $0.name.localizedCaseInsensitiveContains(k) ||
            (store.nowNext($0).now?.title.localizedCaseInsensitiveContains(k) ?? false) }
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                PageHeader(title: L("搜索")) { EmptyView() }
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField(L("搜索频道或正在播的节目"), text: $q)
                        .focused($focused)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.search)
                    if !q.isEmpty {
                        Button { q = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .glassBG(.capsule)
                .padding(.horizontal, 14).padding(.vertical, 8)
                if store.channels.isEmpty {
                    Spacer()
                    Text(L("还没有订阅")).foregroundColor(.secondary)
                    Spacer()
                } else if results.isEmpty {
                    Spacer()
                    Text(LF("没有找到“%@”", q)).foregroundColor(.secondary)
                    Spacer()
                } else {
                    ChannelGrid(list: results, open: open)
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
                                    Text(URL(string: s.url)?.host ?? s.url).font(.caption).foregroundColor(.secondary).lineLimit(1)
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
                        Text(selecting ? L("点按勾选要删除的订阅。") : L("点一下切换，左滑删除；点“多选”可全选批量删除。"))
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
                } header: { Text(L("添加订阅")) } footer: {
                    Text(L("订阅里的线路支持 HLS、HTTP、RTMP、RTSP、UDP/RTP 组播转发等协议；同名频道会合并成一个频道的多条线路。"))
                }
            }
            .modifier(ClearList())
            .background(AppBackground())
            .navigationTitle(L("配置"))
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
                        Logo(url: channel.logo, name: channel.name)
                            .frame(width: 46, height: 28)
                            .padding(6)
                    }
                    .overlay(alignment: .bottom) {
                        if let n = nn.now {
                            GeometryReader { g in
                                Capsule().fill(LinearGradient(colors: [.red, .pink], startPoint: .leading, endPoint: .trailing))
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
                Logo(url: channel.logo, name: channel.name).frame(width: 80, height: 48).opacity(0.85)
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
        .task(id: "\(gen)|\(url)") { img = await LogoCache.shared.image(url) }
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
        CacheSize.clear(dir)
        let n = Self.clearedNote
        DispatchQueue.main.async { NotificationCenter.default.post(name: n, object: nil) }
    }

    func image(_ url: String) async -> UIImage? {
        guard !url.isEmpty else { return nil }
        if let i = mem[url] { return i }
        if failed.contains(url) { return nil }
        let f = dir.appendingPathComponent(Data(url.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".png")
        if let d = try? Data(contentsOf: f), let i = UIImage(data: d)?.preparingForDisplay() {
            mem[url] = i
            return i
        }
        var cands = [url]
        if let r = url.range(of: "live.fanmingming.cn/tv/") {
            let file = String(url[r.upperBound...])
            cands = ["https://cdn.jsdelivr.net/gh/fanmingming/live@main/tv/\(file)",
                     "https://fastly.jsdelivr.net/gh/fanmingming/live@main/tv/\(file)",
                     url,
                     "https://gcore.jsdelivr.net/gh/fanmingming/live@main/tv/\(file)"]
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
                mem[url] = i
                return i
            }
        }
        failed.insert(url)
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
