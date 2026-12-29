import SwiftUI

/// 返回手势的状态。普通 class、不是 ObservableObject：拖动时改它不会让播放页重新计算
final class BackDragState {
    /// nil 还没判断，true 是返回手势，false 不是
    var active: Bool?
    /// 增强 / 线路面板开着时不响应返回手势
    var panelOpen = false
}

/// 播放页往右拖时下面频道列表的缩放进度（0 = 播放页盖住，1 = 滑走）。
/// 只有 CoverScale 订阅它，拖动时首页那一大堆频道卡片不会每帧重算
final class CoverDrag: ObservableObject {
    @Published var progress: CGFloat = 0
}

/// 频道列表跟着返回手势从略小、略暗恢复，像系统返回一样
struct CoverScale<Content: View>: View {
    @ObservedObject var drag: CoverDrag
    let active: Bool
    let content: Content

    var body: some View {
        content
            .scaleEffect(active ? 0.94 + 0.06 * drag.progress : 1)
            .overlay(Color.black.opacity(active ? 0.35 * (1 - drag.progress) : 0)
                        .allowsHitTesting(false).ignoresSafeArea())
    }
}

/// 播放页外壳：只负责竖屏返回手势（位移 + 边缘阴影）。
/// 真正的播放页在 PlayerBody 里，拖动时它的输入不变，SwiftUI 不会每帧重算视频、节目单和频道列表，跟手更顺
struct PlayerScreen: View {
    let player: PlayerController
    let channels: [Channel]
    let drag: CoverDrag
    @Environment(\.dismiss) private var dismiss
    @State private var back = BackDragState()
    @State private var dragX: CGFloat = 0
    @State private var isLand = Orientation.isLandscape

    var body: some View {
        GeometryReader { geo in
            let land = geo.size.width > geo.size.height
            ZStack(alignment: .topLeading) {
                PlayerBody(player: player, channels: channels, back: back)
                    .frame(width: geo.size.width, height: geo.size.height)
                // 左边缘感应条：节目单 / 频道列表会吃掉横向滑动，贴着左边缘起手的一律当返回手势
                if !land {
                    let top = PlayerBody.inset.top + geo.size.width * 9 / 16
                    Color.clear
                        .frame(width: 22, height: max(geo.size.height - top, 0))
                        .contentShape(Rectangle())
                        .gesture(backGesture(width: geo.size.width, edge: true))
                        .offset(y: top)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // 便宜的边缘阴影：一条渐变，不对整页（含视频）做实时阴影和圆角裁切
            .background(alignment: .leading) {
                LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 18)
                    .offset(x: -18)
                    .opacity(dragX > 0 ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .offset(x: land ? 0 : dragX)
            .simultaneousGesture(backGesture(width: geo.size.width, edge: false))
        }
        .ignoresSafeArea()
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isLand = Orientation.isLandscape
                if isLand { resetBack() }
            }
        }
    }

    // MARK: 竖屏返回：手指拖着整个播放页往右走，松手超过 25% 或往右甩就返回，否则弹回

    private func backGesture(width: CGFloat, edge: Bool) -> some Gesture {
        DragGesture(minimumDistance: edge ? 4 : 10, coordinateSpace: .global)
            .onChanged { v in
                guard !isLand, !back.panelOpen else { return }
                let dx = v.translation.width
                let dy = v.translation.height
                if back.active == nil {
                    let fromEdge = edge || v.startLocation.x < 36
                    if dx > 0 && (fromEdge || abs(dx) > abs(dy) * 1.3) {
                        back.active = true
                    } else if abs(dy) > 10 || dx < -8 {
                        back.active = false
                    }
                }
                guard back.active == true else { return }
                // 往左拖有阻尼，往右跟手
                let x = dx >= 0 ? dx : -pow(-dx, 0.6)
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { dragX = x }
                drag.progress = min(max(x / max(width, 1), 0), 1)
            }
            .onEnded { v in
                let was = back.active
                back.active = nil
                guard was == true, !isLand else { return }
                let predicted = v.predictedEndTranslation.width
                let speedOK = predicted - v.translation.width > 60   // 松手时还在往右甩
                if dragX > width * 0.25 || (speedOK && predicted > width * 0.4 && dragX > 16) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        dragX = width
                        drag.progress = 1
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) { dismiss() }
                    }
                } else {
                    resetBack()
                }
            }
    }

    private func resetBack() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
            dragX = 0
            drag.progress = 0
        }
    }
}

/// 真正的播放页
struct PlayerBody: View {
    @EnvironmentObject var store: Store
    @ObservedObject var player: PlayerController
    let channels: [Channel]
    let back: BackDragState
    @Environment(\.dismiss) private var dismiss
    @State private var showControls = true
    @State private var showList = false
    @State private var hideTask: Task<Void, Never>?
    @State private var toast: String?
    @State private var tab = 1            // 竖屏下方：0 分组 1 频道 2 节目 3 线路
    @State private var panel: Panel?      // 增强 / 线路 面板
    // 滑动手势
    @State private var dragZone: SwipeAction?
    @State private var dragStartValue: CGFloat = 0
    @State private var hud: (icon: String, value: CGFloat)?
    /// 2.3.1：亮度 / 音量提示松手（或手势被系统打断）后自动消失
    @State private var hudHide: Task<Void, Never>?
    @GestureState private var dragging = false
    @State private var isLand = Orientation.isLandscape
    /// 频道列表里选中的分组（nil = 打开播放页时所在的列表）
    @State private var listTab: String?

    enum Panel { case enhance, lines, cast }

    /// 频道列表当前显示的频道
    private var shownChannels: [Channel] {
        guard let t = listTab else { return channels }
        return store.list(forTab: t)
    }

    /// 频道列表上方的分组标签
    private var groupChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(store.groupTabs, id: \.self) { t in
                        let on = (listTab ?? currentTab) == t
                        Button {
                            withAnimation(.easeOut(duration: 0.2)) { listTab = t }
                            withAnimation { proxy.scrollTo(t, anchor: .center) }
                        } label: {
                            Text(HomeView.groupTitle(t))
                                .font(.caption.weight(on ? .bold : .medium))
                                .foregroundColor(on ? .white : .white.opacity(0.75))
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Capsule().fill(on ? Color(red: 0.95, green: 0.25, blue: 0.4) : Color.white.opacity(0.1)))
                        }
                        .buttonStyle(.plain)
                        .id(t)
                    }
                }
                .padding(.horizontal, 12)
            }
            .onAppear { proxy.scrollTo(listTab ?? currentTab, anchor: .center) }
        }
        .frame(height: 34)
    }

    /// 打开播放页时的列表对应哪个分组（找不到就当“全部”）
    private var currentTab: String {
        if channels.count == store.channels.count { return "全部" }
        if let g = channels.first?.group, channels.allSatisfy({ $0.group == g }) { return g }
        return store.groupTabs.first { store.list(forTab: $0).map(\.name) == channels.map(\.name) } ?? "全部"
    }

    /// 从分组列表里点台：换台顺序也跟着这个分组
    private func pick(_ c: Channel) {
        player.zapList = shownChannels
        player.play(c)
    }

    /// 窗口真实安全区（整个页面忽略了安全区，GeometryReader 量出来是 0）
    static var inset: UIEdgeInsets {
        let w = Orientation.scene?.windows.first(where: { $0.isKeyWindow }) ?? Orientation.scene?.windows.first
        return w?.safeAreaInsets ?? UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
    }

    var body: some View {
        GeometryReader { geo in
            let land = geo.size.width > geo.size.height
            ZStack {
                // 竖屏：状态栏和下方都用 App 背景，不留黑边；横屏：黑底全屏视频
                Group {
                    if land { Color.black } else { AppBackground() }
                }
                .ignoresSafeArea()
                VStack(spacing: 0) {
                    // 竖屏时视频放在状态栏 / 灵动岛下面，避免被遮住
                    if !land { Color.clear.frame(height: Self.inset.top) }
                    playerArea(land: land)
                        .frame(width: geo.size.width, height: land ? geo.size.height : geo.size.width * 9 / 16)
                        .clipped()
                    if !land {
                        infoPanel
                            .padding(.bottom, Self.inset.bottom)
                    }
                }
                if let p = panel { panelView(p, land: land).transition(.opacity) }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .statusBarHidden(isLand)
        // 横屏：底部 / 边缘的系统手势让位给控制栏（点按钮不会被系统先拦一下），并隐藏底部横条
        .modifier(LandscapeSystemGestures(on: isLand))
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isLand = Orientation.isLandscape
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            player.zapList = channels
            scheduleHide()
        }
        .onChange(of: panel) { p in back.panelOpen = p != nil }
        // 总开关关掉：立即停止增强
        .onChange(of: store.aspect) { _ in player.applyAspect() }
        .onChange(of: dragging) { d in
            // 手势被系统打断时 onEnded 不会来：在这里复位，提示条不会停在画面上
            //（稍等一下再复位：正常松手时 onEnded 还要用 dragZone 判断换台）
            if !d { hideHUD(after: 0.25) }
        }
        .onChange(of: store.enhanceOn) { on in
            if !on {
                player.setEnhance(superRes: false, frameInterp: false)
                if panel == .enhance { panel = nil }
            }
        }
        // 增强状态变化（不支持 / 自动关闭 / 开始生效）弹提示
        .onChange(of: player.enhanceStatus) { st in
            if !st.isEmpty && st != L("画面增强准备中…") { flash(st) }
        }
        .onDisappear { Orientation.set(landscape: false); Orientation.unlock() }
    }

    // MARK: 视频区域（竖屏在上方 16:9，横屏铺满整个屏幕）

    private func playerArea(land: Bool) -> some View {
        GeometryReader { g in
            ZStack {
                VideoSurface(controller: player, mode: surfaceMode(land), aspect: surfaceAspect)
                    .allowsHitTesting(false)

                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if showList { withAnimation { showList = false } }
                        else { withAnimation { showControls.toggle() }; if showControls { scheduleHide() } }
                    }
                    .gesture(swipe(size: g.size, land: land))

                if player.isBuffering {
                    VStack(spacing: 10) {
                        ProgressView().scaleEffect(1.3).tint(.white)
                        Text(player.status).font(.footnote).foregroundColor(.white.opacity(0.8))
                    }.allowsHitTesting(false)
                } else if !player.isPlaying && !player.status.isEmpty {
                    Text(player.status).foregroundColor(.white.opacity(0.85)).padding().allowsHitTesting(false)
                }

                if showControls { (land ? AnyView(landControls) : AnyView(portraitControls)).transition(.opacity) }
                if land && showList { channelPanel.transition(.move(edge: .leading)) }
                if let h = hud { hudView(h.icon, h.value) }
                if let t = toast {
                    Text(t).font(.headline).padding(.horizontal, 18).padding(.vertical, 10)
                        .glassBG(.capsule).allowsHitTesting(false)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            // 左 / 中 / 右手势区域按物理位置算，阿拉伯语界面也不翻转
            .environment(\.layoutDirection, .leftToRight)
        }
    }

    // MARK: 滑动：左 / 中 / 右三块各管一个功能（只认竖着滑；横着滑是返回 / 打开频道列表）

    private func swipe(size: CGSize, land: Bool) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($dragging) { _, st, _ in st = true }
            .onChanged { v in
                if back.active == true { return }
                if dragZone == nil {
                    guard abs(v.translation.height) > abs(v.translation.width) else { return }
                    let x = v.startLocation.x / max(size.width, 1)
                    let z = x < 1.0 / 3 ? store.leftAction : (x > 2.0 / 3 ? store.rightAction : store.midAction)
                    dragZone = z
                    switch z {
                    case .brightness: dragStartValue = UIScreen.main.brightness
                    case .volume: dragStartValue = CGFloat(SystemVolume.value)
                    default: break
                    }
                }
                let delta = -v.translation.height / max(size.height * 0.8, 1)
                switch dragZone ?? .off {
                case .brightness:
                    let b = min(max(dragStartValue + delta, 0), 1)
                    UIScreen.main.brightness = b
                    showHUD(("sun.max.fill", b))
                case .volume:
                    let vol = min(max(dragStartValue + delta, 0), 1)
                    SystemVolume.set(Float(vol))
                    showHUD(("speaker.wave.2.fill", vol))
                default: break
                }
            }
            .onEnded { v in
                let zone = dragZone
                dragZone = nil
                hideHUD(after: 0)
                if zone == .zap, abs(v.translation.height) > 50 {
                    var d = v.translation.height < 0 ? 1 : -1      // 上滑下一台
                    if store.reverseZap { d = -d }
                    zap(d)
                } else if zone == nil, land, abs(v.translation.width) > 60, abs(v.translation.width) > abs(v.translation.height) {
                    withAnimation { showList = v.translation.width > 0 }   // 横屏右滑打开频道列表（从左边滑出），左滑收起
                }
            }
    }

    private func showHUD(_ h: (icon: String, value: CGFloat)) {
        hud = h
        hideHUD(after: 1.5)
    }

    private func hideHUD(after secs: Double) {
        hudHide?.cancel()
        if secs <= 0 {
            if hud != nil { withAnimation(.easeOut(duration: 0.3)) { hud = nil } }
            return
        }
        hudHide = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if dragZone != nil && dragging { hideHUD(after: 1.5); return }
            dragZone = nil
            withAnimation(.easeOut(duration: 0.3)) { hud = nil }
        }
    }

    private func hudView(_ icon: String, _ value: CGFloat) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.title3)
            ProgressView(value: Double(value)).tint(.white).frame(width: 120)
            Text("\(Int(value * 100))").font(.footnote.monospacedDigit()).frame(width: 30)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassBG(.capsule)
        .allowsHitTesting(false)
    }

    // MARK: 横屏控制栏

    private var landControls: some View {
        VStack {
            HStack(alignment: .top) {
                Button { exitFull() } label: {
                    Image(systemName: "chevron.left").font(.title3.weight(.semibold)).padding(10)
                }
                titleBlock
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    statusLine(font: .caption)
                    FormatBadges(player: player)
                    if store.enhanceOn && !player.enhanceStatus.isEmpty { enhanceBadge }
                }
                .padding(.top, 4)
                topIcons.padding(.leading, 6)
            }
            .padding(.horizontal, 40).padding(.top, 16)
            .background(LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom))
            Spacer()
            HStack(spacing: 6) {
                ctl("chevron.up", L("上一台")) { zap(-1) }
                ctl(player.isPlaying ? "pause.fill" : "play.fill", player.isPlaying ? L("暂停") : L("播放")) { player.togglePause() }
                ctl("chevron.down", L("下一台")) { zap(1) }
                if (player.channel?.urls.count ?? 0) > 0 {
                    ctl("point.3.connected.trianglepath.dotted", L("线路")) { openPanel(.lines) }
                }
                ctl(store.aspect.icon, store.aspect.title) {
                    let all = AspectMode.allCases
                    store.aspect = all[((all.firstIndex(of: store.aspect) ?? 0) + 1) % all.count]
                    flash(L("画面：") + store.aspect.title)
                }
                if store.enhanceOn {
                    ctl(enhanceIcon, L("增强"), tint: enhanceOnNow ? Color(red: 1, green: 0.85, blue: 0.4) : nil) { openPanel(.enhance) }
                }
                if let c = player.channel {
                    ctl(store.isFav(c) ? "star.fill" : "star", L("收藏")) { store.toggleFav(c) }
                }
                ctl("list.bullet", L("频道")) { withAnimation { showList = true } }
                ctl("rectangle.portrait", L("竖屏")) { Orientation.set(landscape: false) }
            }
            .padding(.horizontal, 20).padding(.vertical, 6)
            .glassBG(.capsule)
            // 按钮之间的空隙也算控制栏：点到空隙不会穿透到视频把控制栏关掉，只重新计时
            .contentShape(Capsule())
            .onTapGesture { scheduleHide() }
            // 抬到底部横条（系统手势区）上面，避免点按钮先被系统拦住
            .padding(.bottom, max(Self.inset.bottom, 12) + 8)
            .frame(maxWidth: .infinity)
        }
        .foregroundColor(.white)
    }

    // MARK: 竖屏：视频上的小控制条

    private var portraitControls: some View {
        VStack {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down").font(.title3.weight(.semibold)).padding(8)
                }
                Text(player.channel?.name ?? "").font(.subheadline.weight(.semibold))
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    statusLine(font: .caption2)
                    if store.enhanceOn && !player.enhanceStatus.isEmpty { enhanceBadge }
                }
            }
            .padding(.horizontal, 8)
            .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom))
            Spacer()
            GlassGroup(spacing: 12) {
            HStack(spacing: 18) {
                Button { player.togglePause(); scheduleHide() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.body.weight(.semibold))
                        .frame(width: 40, height: 40).glassControl(.circle, opacity: 0.45)
                }
                FormatBadges(player: player)
                Spacer()
                if player.pipSupported {
                    Button { pipTapped() } label: {
                        Image(systemName: player.pipActive ? "pip.exit" : "pip.enter").font(.body.weight(.semibold))
                            .frame(width: 40, height: 40).glassControl(.circle, opacity: 0.45)
                    }
                }
                Button { openPanel(.cast) } label: {
                    Image(systemName: castIcon).font(.body.weight(.semibold))
                        .foregroundColor(casting ? Self.castTint : .white)
                        .frame(width: 40, height: 40).glassControl(.circle, opacity: 0.45)
                }
                Button { Orientation.set(landscape: true); scheduleHide() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.body.weight(.semibold))
                        .frame(width: 40, height: 40).glassControl(.circle, opacity: 0.45)
                }
            }
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
        .foregroundColor(.white)
    }

    // MARK: 画中画 / 投屏

    static let castTint = Color(red: 1, green: 0.38, blue: 0.48)
    @ObservedObject var dlna = DLNA.shared
    private var casting: Bool { player.externalActive || dlna.current != nil }
    private var castIcon: String { casting ? "tv.inset.filled" : "airplayvideo" }

    private func pipTapped() {
        if let msg = player.togglePiP() { flash(msg) }
        scheduleHide()
    }

    /// 横屏右上角：画中画、投屏
    private var topIcons: some View {
        HStack(spacing: 4) {
            if player.pipSupported {
                Button { pipTapped() } label: {
                    Image(systemName: player.pipActive ? "pip.exit" : "pip.enter").font(.title3)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
            }
            Button { openPanel(.cast) } label: {
                Image(systemName: castIcon).font(.title3)
                    .foregroundColor(casting ? Self.castTint : .white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
        }
        .buttonStyle(PressStyle())
    }

    /// 状态（线路 · 分辨率）+ 当前线路延迟
    private func statusLine(font: Font) -> some View {
        HStack(spacing: 6) {
            Text(player.status).font(font.monospacedDigit()).opacity(0.85).lineLimit(1)
            if let u = player.currentURL { LatencyBadge(url: u, compact: true) }
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(player.channel?.name ?? "").font(.headline)
            if let c = player.channel {
                let nn = store.nowNext(c)
                if let n = nn.now { Text(L("正在播放：") + n.title).font(.caption) }
                if let x = nn.next { Text("\(time(x.start)) \(x.title)").font(.caption).opacity(0.7) }
            }
        }
    }

    // MARK: 竖屏下方：频道信息 + 按钮 + 节目单 / 频道列表

    private var infoPanel: some View {
        VStack(spacing: 0) {
            if let c = player.channel {
                HStack(spacing: 12) {
                    Logo(url: c.logo, name: c.name).frame(width: 56, height: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(c.name).font(.headline)
                            if let u = player.currentURL { LatencyBadge(url: u, compact: true) }
                        }
                        if let n = store.nowNext(c).now {
                            Text(n.title).font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                            HStack(spacing: 6) {
                                ProgressView(value: progress(n)).tint(.red)
                                Text("\(time(n.start))–\(time(n.stop))").font(.caption2.monospacedDigit()).foregroundColor(.secondary)
                            }
                        } else {
                            Text(player.status).font(.caption).foregroundColor(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal).padding(.top, 12)

                HStack {
                    pctl("chevron.up", L("上一台")) { zap(-1) }
                    pctl("chevron.down", L("下一台")) { zap(1) }
                    pctl("point.3.connected.trianglepath.dotted", L("线路")) { openPanel(.lines) }
                    pctl(store.isFav(c) ? "star.fill" : "star", L("收藏")) { store.toggleFav(c) }
                    if store.enhanceOn {
                        pctl(enhanceIcon, L("增强"), tint: enhanceOnNow ? Color(red: 1, green: 0.85, blue: 0.4) : nil) { openPanel(.enhance) }
                    }
                    pctl("arrow.up.left.and.arrow.down.right", L("全屏")) { Orientation.set(landscape: true) }
                }
                .padding(.vertical, 12)
            }

            infoTabs
                .padding(.horizontal, 12)
                .padding(.bottom, 6)

            switch tab {
            case 0: portraitGroups
            case 2: schedule
            case 3: portraitLines
            default: portraitChannels
            }
        }
    }

    private var schedule: some View {
        let list = player.channel.map { store.upcoming($0) } ?? []
        return Group {
            if list.isEmpty {
                VStack { Spacer(); Text(L("这个频道暂时没有节目单")).foregroundColor(.secondary); Spacer() }
            } else {
                List(Array(list.prefix(40).enumerated()), id: \.offset) { item in
                    let i = item.offset
                    let p = item.element
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(time(p.start)).font(.subheadline.monospacedDigit())
                            .foregroundColor(i == 0 ? .red : .secondary)
                        Text(p.title).font(.subheadline.weight(i == 0 ? .semibold : .regular)).lineLimit(2)
                        Spacer()
                        if i == 0 { Text(L("直播中")).font(.caption2.weight(.semibold)).foregroundColor(.red) }
                    }
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain).modifier(ClearList())
            }
        }
    }

    // MARK: 竖屏下方四个标签：分组 / 频道 / 节目 / 线路

    private var lineTabTitle: String {
        let n = player.channel?.urls.count ?? 0
        return n > 0 ? "\(player.lineIndex + 1)/\(n) " + L("线路") : L("线路")
    }

    private var infoTabs: some View {
        let titles = [L("分组"), L("频道"), L("节目"), lineTabTitle]
        return HStack(spacing: 4) {
            ForEach(0..<4, id: \.self) { i in
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { tab = i }
                } label: {
                    Text(titles[i])
                        .font(.subheadline.weight(tab == i ? .semibold : .regular))
                        .foregroundColor(tab == i ? .white : .white.opacity(0.7))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Group {
                            if tab == i { Capsule().fill(Color.white.opacity(0.2)) }
                        })
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Capsule().fill(Color.white.opacity(0.08)))
    }

    /// 当前选中的分组（没选过就是打开播放页时的列表）
    private var activeTab: String { listTab ?? currentTab }

    private var portraitGroups: some View {
        List(store.groupTabs, id: \.self) { g in
            let on = g == activeTab
            HStack {
                Text(HomeView.groupTitle(g)).font(.body.weight(on ? .bold : .medium))
                Spacer()
                Text(LF("%@ 个频道", "\(store.list(forTab: g).count)")).font(.subheadline.weight(on ? .bold : .regular))
            }
            .foregroundColor(on ? Color(red: 1, green: 0.3, blue: 0.4) : .primary)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
            .contentShape(Rectangle())
            .onTapGesture {
                listTab = g
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { tab = 1 }
            }
        }
        .listStyle(.plain).modifier(ClearList())
    }

    private var portraitLines: some View {
        Group {
            if let c = player.channel {
                List(Array(c.urls.enumerated()), id: \.offset) { item in
                    let on = item.offset == player.lineIndex
                    HStack(spacing: 10) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(on ? .red : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LF("线路 %@", "\(item.offset + 1)")).font(.subheadline.weight(.semibold))
                                .foregroundColor(on ? .red : .primary)
                            Text(StreamProto.label(item.element) + "  " + (URL(string: item.element)?.host ?? ""))
                                .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        LatencyBadge(url: item.element)
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { if !on { player.play(c, line: item.offset) } }
                }
                .listStyle(.plain).modifier(ClearList())
            } else {
                Spacer()
            }
        }
    }

    // MARK: 横屏：分组 | 频道 | 节目 三栏

    private func landGroups(_ proxy: ScrollViewProxy?) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                Text(L("频道分组")).font(.headline).foregroundColor(.white.opacity(0.6))
                    .padding(.horizontal, 12).padding(.vertical, 12)
                ForEach(store.groupTabs, id: \.self) { g in
                    let on = g == activeTab
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { listTab = g }
                    } label: {
                        HStack {
                            Text(HomeView.groupTitle(g)).font(.subheadline.weight(on ? .semibold : .regular)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(LF("%@ 个频道", "\(store.list(forTab: g).count)")).font(.caption2)
                                .foregroundColor(.white.opacity(0.6)).lineLimit(1)
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12).padding(.vertical, 14)
                        .background(on ? Color(red: 0.75, green: 0.22, blue: 0.3).opacity(0.75) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().background(Color.white.opacity(0.08))
                }
            }
        }
        .frame(width: 170)
    }

    private var landChannels: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    ForEach(shownChannels) { c in
                        let on = c.name == player.channel?.name
                        Button {
                            pick(c)      // 面板里已经高亮当前台，不再在画面中间弹台名（会压在列表上）
                        } label: {
                            HStack(spacing: 10) {
                                Logo(url: c.logo, name: c.name).frame(width: 46, height: 28)
                                Text(c.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer(minLength: 4)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 16)
                            .overlay(alignment: .bottomTrailing) {
                                if let u = c.urls.first { LatencyBadge(url: u, compact: true).padding(.trailing, 10).padding(.bottom, 4) }
                            }
                            .background(on ? Color(red: 0.75, green: 0.22, blue: 0.3).opacity(0.75) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(c.name)
                        Divider().background(Color.white.opacity(0.08)).padding(.leading, 12)
                    }
                }
            }
            .onAppear { if let n = player.channel?.name { proxy.scrollTo(n, anchor: .center) } }
            .onChange(of: listTab) { _ in
                if let n = player.channel?.name, shownChannels.contains(where: { $0.name == n }) { proxy.scrollTo(n, anchor: .center) }
                else if let f = shownChannels.first { proxy.scrollTo(f.name, anchor: .top) }
            }
        }
        .frame(width: 230)
    }

    private var landSchedule: some View {
        let list = player.channel.map { store.upcoming($0) } ?? []
        return ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                if list.isEmpty {
                    Text(L("这个频道暂时没有节目单")).font(.subheadline).foregroundColor(.white.opacity(0.6)).padding(14)
                }
                ForEach(Array(list.prefix(30).enumerated()), id: \.offset) { item in
                    let p = item.element
                    let live = item.offset == 0
                    VStack(alignment: .leading, spacing: 4) {
                        Text(p.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            .foregroundColor(live ? Color(red: 1, green: 0.35, blue: 0.45) : .white)
                        Text(time(p.start) + "  " + LF("%@分钟", "\(max(1, Int(p.stop.timeIntervalSince(p.start) / 60)))"))
                            .font(.caption.monospacedDigit()).foregroundColor(.white.opacity(0.6))
                    }
                    .padding(.horizontal, 12).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider().background(Color.white.opacity(0.08)).padding(.leading, 12)
                }
            }
        }
        .frame(width: 210)
    }

    private var portraitChannels: some View {
        VStack(spacing: 0) {
        ScrollViewReader { proxy in
            List(shownChannels) { c in
                HStack(spacing: 10) {
                    Logo(url: c.logo, name: c.name).frame(width: 48, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.name).foregroundColor(c.name == player.channel?.name ? .red : .primary)
                        if let n = store.nowNext(c).now { Text(n.title).font(.caption).foregroundColor(.secondary).lineLimit(1) }
                    }
                    Spacer()
                    if let u = c.urls.first { LatencyBadge(url: u, compact: true) }
                }
                .id(c.name)
                .listRowBackground(Color.clear)
                .contentShape(Rectangle())
                .onTapGesture { pick(c); flash(c.name) }
            }
            .listStyle(.plain).modifier(ClearList())
            .onAppear { if let n = player.channel?.name { proxy.scrollTo(n, anchor: .center) } }
        }
        }
    }

    private func pctl(_ icon: String, _ label: String, tint: Color? = nil, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.body.weight(.semibold))
                    .frame(width: 46, height: 46)
                    .glassBG(.circle)
                Text(label).font(.caption2).foregroundColor(.white.opacity(0.8)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PressStyle())
        .foregroundColor(tint ?? .white)
    }

    private func ctl(_ icon: String, _ label: String, tint: Color? = nil, _ action: @escaping () -> Void) -> some View {
        Button { action(); scheduleHide() } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3)
                    .frame(height: 24)
                Text(label).font(.caption2).lineLimit(1)
            }
            .foregroundColor(tint ?? .white)
            // 整块都能点（以前只有图标和文字的笔画能点到，点偏一点就没反应）
            .frame(minWidth: 56, minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }

    // MARK: 画面增强 / 线路面板（自己画的面板，不用系统菜单：播放时不会闪）

    private var enhanceOnNow: Bool { player.wantSR || player.wantFI }
    private var enhanceIcon: String { enhanceOnNow ? "wand.and.stars.inverse" : "wand.and.stars" }

    private var enhanceBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "wand.and.stars").font(.caption2)
            Text(player.enhanceStatus).font(.caption2.weight(.semibold)).lineLimit(1)
        }
        .foregroundColor(player.enhanceActive ? Color(red: 1, green: 0.85, blue: 0.4) : .white.opacity(0.75))
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(Color.black.opacity(0.45)))
    }

    private func openPanel(_ p: Panel) {
        hideTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { panel = p }
    }

    private func closePanel() {
        withAnimation(.easeOut(duration: 0.2)) { panel = nil }
        scheduleHide()
    }

    @ViewBuilder private func panelView(_ p: Panel, land: Bool) -> some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { closePanel() }
            Group {
                switch p {
                case .enhance:
                    EnhancePanel(sr: player.wantSR, fi: player.wantFI, status: player.enhanceStatus,
                                 onSR: {
                                     let v = !player.wantSR
                                     player.setEnhance(superRes: v, frameInterp: player.wantFI)
                                     flash(L("画质增强：") + (v ? L("开") : L("关")))
                                 },
                                 onFI: {
                                     let v = !player.wantFI
                                     player.setEnhance(superRes: player.wantSR, frameInterp: v)
                                     flash(L("帧率增强：") + (v ? L("开") : L("关")))
                                 },
                                 onOff: {
                                     player.setEnhance(superRes: false, frameInterp: false)
                                     flash(L("画面增强：") + L("关"))
                                 },
                                 onClose: { closePanel() })
                case .cast:
                    CastPanel(player: player, onClose: { closePanel() }, flash: { flash($0) })
                case .lines:
                    if let c = player.channel {
                        LinesPanel(channel: c, current: player.lineIndex,
                                   onPick: { i in
                                       player.play(c, line: i)
                                       flash(player.lineLabel)
                                       closePanel()
                                   },
                                   onClose: { closePanel() })
                    }
                }
            }
            .frame(maxWidth: land ? 420 : 360)
            .padding(.horizontal, 20)
            .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
        .environment(\.layoutDirection, L10n.isRTL ? .rightToLeft : .leftToRight)
    }

    // MARK: 横屏右侧频道面板

    private var channelPanel: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                landGroups(nil)
                Rectangle().fill(Color.white.opacity(0.1)).frame(width: 0.5)
                landChannels
                Rectangle().fill(Color.white.opacity(0.1)).frame(width: 0.5)
                landSchedule
            }
            .padding(.leading, max(Self.inset.left, 0))
            .glassPanel()
            Spacer(minLength: 0)
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: 画面比例

    /// 全局比例选了铺满 / 拉伸时竖屏横屏都用它；否则横屏用横屏按钮的模式，竖屏完整显示
    private func surfaceMode(_ land: Bool) -> FitMode {
        switch store.aspect {
        case .fill: return .fill
        case .stretch: return .stretch
        case .auto: return land ? store.fitMode : .fit
        default: return .fit      // 指定了 16:9 / 4:3 / 21:9：按这个比例完整显示
        }
    }
    private var surfaceAspect: CGFloat {
        if let r = store.aspect.ratio { return r }
        let s = player.videoSize
        if s.width > 0, s.height > 0 { return s.width / s.height }
        return 16.0 / 9.0
    }

    // MARK: 工具

    private func exitFull() { Orientation.set(landscape: false) }

    private func zap(_ d: Int) {
        if let c = player.zap(d) { flash(c.name) }
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run { withAnimation { if toast == s { toast = nil } } }
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { await MainActor.run { if panel == nil { withAnimation { showControls = false } } } }
        }
    }

    private func progress(_ p: Programme) -> Double {
        let total = p.stop.timeIntervalSince(p.start)
        return total > 0 ? min(max(Date().timeIntervalSince(p.start) / total, 0), 1) : 0
    }

    private func time(_ d: Date) -> String { Fmt.hm.string(from: d) }
}

/// 画面增强面板：只依赖传进来的几个值，播放中的状态刷新不会让它闪
struct EnhancePanel: View {
    let sr: Bool
    let fi: Bool
    let status: String
    let onSR: () -> Void
    let onFI: () -> Void
    let onOff: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(L("画面增强"), systemImage: "wand.and.stars").font(.headline)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(8)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
            }
            .padding(.bottom, 6)
            row(L("帧率增强（补帧）"), L("25 / 30 帧补到 50 / 60 帧"), on: fi, action: onFI)
            if !status.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").font(.caption)
                    Text(status).font(.caption).lineLimit(2)
                }
                .foregroundColor(.white.opacity(0.7))
                .padding(.top, 8)
            }
            if sr || fi {
                Button(action: onOff) {
                    Text(L("全部关闭")).font(.subheadline.weight(.semibold)).foregroundColor(.red)
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.08)))
                }
                .padding(.top, 10)
            }
        }
        .foregroundColor(.white)
        .padding(18)
        .glassBG(.roundedRect(cornerRadius: 26))
    }

    private func row(_ title: String, _ sub: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(on ? Color(red: 1, green: 0.85, blue: 0.4) : .white.opacity(0.8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    Text(sub).font(.caption).foregroundColor(.white.opacity(0.6))
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }
}

/// 线路面板：每条线路的延迟，点一下切换
struct LinesPanel: View {
    let channel: Channel
    let current: Int
    let onPick: (Int) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("选择线路")).font(.headline)
                Spacer()
                Button {
                    for u in channel.urls { Latency.shared.request(u, force: true) }
                } label: {
                    Label(L("测速"), systemImage: "speedometer").font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(8)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(channel.urls.enumerated()), id: \.offset) { item in
                        Button { onPick(item.offset) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.offset == current ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(item.offset == current ? .red : .white.opacity(0.6))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LF("线路 %@", "\(item.offset + 1)")).font(.subheadline.weight(.semibold))
                                    HStack(spacing: 4) {
                                        let proto = StreamProto.label(item.element)
                                        if !proto.isEmpty {
                                            Text(proto).font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 4).padding(.vertical, 1)
                                                .background(RoundedRectangle(cornerRadius: 3).stroke(Color.white.opacity(0.4), lineWidth: 0.8))
                                        }
                                        Text(host(item.element)).font(.caption2).lineLimit(1)
                                    }
                                    .foregroundColor(.white.opacity(0.55))
                                }
                                Spacer(minLength: 6)
                                LatencyBadge(url: item.element)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.white.opacity(item.offset == current ? 0.14 : 0.06)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressStyle())
                    }
                }
            }
            .frame(maxHeight: 320)
            Text(L("延迟是手机连到线路服务器的响应时间，越小起播越快。测速后走 IPv6 连接的线路会标 IPv6。")).font(.caption2).foregroundColor(.white.opacity(0.55))
        }
        .foregroundColor(.white)
        .padding(18)
        .glassBG(.roundedRect(cornerRadius: 26))
    }

    private func host(_ u: String) -> String {
        guard let url = URL(string: u), let h = url.host else { return "" }
        if let p = url.port { return "\(h):\(p)" }
        return h
    }
}

/// 当前线路的格式标签：4K / 1080p · H.265 · HDR10 / HLG · 内核
struct FormatBadges: View {
    @ObservedObject var player: PlayerController

    var body: some View {
        HStack(spacing: 4) {
            let h = Int(player.videoSize.height)
            if h >= 2000 { tag("4K", gold: true) }
            else if h >= 1400 { tag("2K") }
            else if h > 0 { tag("\(h)p") }
            if !player.format.codec.isEmpty { tag(player.format.codec) }
            if player.format.isHDR { tag(player.format.range, gold: true) }
            if player.channel != nil { tag(player.core == .system ? L("系统") : (player.core == .mpv ? "MPV" : (player.core == .ks ? "KSPlayer" : (player.core == .aether ? "Aether" : "VLC"))), dim: true) }
        }
        .allowsHitTesting(false)
    }

    private func tag(_ t: String, gold: Bool = false, dim: Bool = false) -> some View {
        Text(t)
            .font(.system(size: 9, weight: .heavy))
            .foregroundColor(gold ? .black : .white.opacity(dim ? 0.7 : 0.95))
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(gold ? Color(red: 1, green: 0.82, blue: 0.35) : Color.black.opacity(0.45))
            )
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(Color.white.opacity(gold ? 0 : 0.25), lineWidth: 0.6))
            .lineLimit(1)
    }
}

/// 投屏面板：AirPlay（系统）+ DLNA（电视 / 盒子）
struct CastPanel: View {
    @ObservedObject var player: PlayerController
    @ObservedObject var dlna = DLNA.shared
    let onClose: () -> Void
    let flash: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L("投屏"), systemImage: "airplayvideo").font(.headline)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(8)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
            }

            // AirPlay
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.1))
                    RoutePicker().frame(width: 30, height: 30)
                }
                .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AirPlay").font(.body.weight(.semibold))
                    Text(airplayHint).font(.caption).foregroundColor(.white.opacity(0.6)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if player.externalActive {
                    Text(L("投屏中")).font(.caption.weight(.bold)).foregroundColor(PlayerBody.castTint)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))

            // DLNA
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("DLNA").font(.body.weight(.semibold))
                    Text(L("电视 / 盒子")).font(.caption).foregroundColor(.white.opacity(0.6))
                    Spacer()
                    Button { dlna.search() } label: {
                        HStack(spacing: 5) {
                            if dlna.searching { ProgressView().scaleEffect(0.7).tint(.white) }
                            else { Image(systemName: "arrow.clockwise") }
                            Text(dlna.searching ? L("搜索中") : L("搜索设备"))
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                    .disabled(dlna.searching)
                }
                if let cur = dlna.current {
                    HStack {
                        Image(systemName: "tv.inset.filled").foregroundColor(PlayerBody.castTint)
                        Text(LF("正在投到 %@", cur.name)).font(.subheadline).lineLimit(1)
                        Spacer()
                        Button { dlna.stop() } label: {
                            Text(L("停止投屏")).font(.caption.weight(.bold)).foregroundColor(.red)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Capsule().fill(Color.white.opacity(0.1)))
                        }
                    }
                }
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(dlna.devices) { d in
                            Button { cast(d) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "tv").frame(width: 22)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(d.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                        if !d.model.isEmpty {
                                            Text(d.model).font(.caption2).foregroundColor(.white.opacity(0.55)).lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if dlna.current == d { Image(systemName: "checkmark").foregroundColor(PlayerBody.castTint) }
                                    else if dlna.busy { ProgressView().scaleEffect(0.7).tint(.white) }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(PressStyle())
                            .disabled(dlna.busy)
                        }
                    }
                }
                .frame(maxHeight: 200)
                if let m = dlna.message {
                    Text(m).font(.caption).foregroundColor(.white.opacity(0.7)).fixedSize(horizontal: false, vertical: true)
                } else if dlna.devices.isEmpty && !dlna.searching {
                    Text(L("点“搜索设备”查找同一 Wi-Fi 下支持 DLNA 的电视、盒子。投过去后由电视自己拉流播放。"))
                        .font(.caption).foregroundColor(.white.opacity(0.55)).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
        }
        .foregroundColor(.white)
        .padding(18)
        .glassBG(.roundedRect(cornerRadius: 26))
        .onAppear { if dlna.devices.isEmpty { dlna.search() } }
    }

    private var airplayHint: String {
        switch player.core {
        case .system: return L("当前线路用系统内核，投到 Apple TV / 支持 AirPlay 的电视会投画面")
        case .mpv: return L("当前线路用 MPV 播放，AirPlay 只能投声音；投画面请用屏幕镜像或 DLNA")
        case .ks: return L("当前线路用 KSPlayer 播放，AirPlay 只能投声音；投画面请用屏幕镜像或 DLNA")
        case .aether: return L("当前线路用 AetherEngine 播放，AirPlay 只能投声音；投画面请用屏幕镜像或 DLNA")
        case .vlc: return L("当前线路用 VLC 播放，AirPlay 只能投声音；投画面请用屏幕镜像或 DLNA")
        }
    }

    private func cast(_ d: DLNADevice) {
        guard let u = player.currentURL else { return }
        dlna.cast(u, title: player.channel?.name ?? "NPTV", to: d)
    }
}

/// 让列表背景透明，露出下面的玻璃 / 背景
struct ClearList: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.scrollContentBackground(.hidden).listRowBackground(Color.clear)
        } else {
            content.onAppear { UITableView.appearance().backgroundColor = .clear }
        }
    }
}

/// 播放页盖在频道列表上面时背景透明：返回手势拖动时能看到下面的频道列表
struct ClearCover: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackground(.clear)
        } else {
            content.background(ClearCoverBackground())
        }
    }
}

struct ClearCoverBackground: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        DispatchQueue.main.async {
            v.superview?.superview?.backgroundColor = .clear
        }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// 横屏播放时：屏幕边缘（尤其底部横条附近）的系统手势要滑两次才触发，点控制栏立刻响应；同时隐藏底部横条
struct LandscapeSystemGestures: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .defersSystemGestures(on: on ? .all : [])
                .persistentSystemOverlays(on ? .hidden : .automatic)
        } else {
            content
        }
    }
}
