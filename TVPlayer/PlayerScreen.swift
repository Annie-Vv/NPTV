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
    /// iPad：不转屏，“全屏”只是把视频铺满当前窗口（分屏 / 侧拉也一样）
    @State private var padFull = false

    private var landNow: Bool { Orientation.isPad ? padFull : isLand }

    var body: some View {
        GeometryReader { geo in
            let land = Orientation.isPad ? padFull : geo.size.width > geo.size.height
            ZStack(alignment: .topLeading) {
                PlayerBody(player: player, channels: channels, back: back, padFull: $padFull)
                    .frame(width: geo.size.width, height: geo.size.height)
                // 左边缘感应条：节目单 / 频道列表会吃掉横向滑动，贴着左边缘起手的一律当返回手势
                if !land {
                    let top = PlayerBody.inset.top + PlayerBody.videoHeight(geo.size)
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
                guard !landNow, !back.panelOpen else { return }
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
                guard was == true, !landNow else { return }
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
    /// iPad 全屏（不转屏）
    @Binding var padFull: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var showControls = true
    @State private var showList = false
    @State private var hideTask: Task<Void, Never>?
    @State private var toast: String?
    @State private var tab = 1            // 竖屏下方：0 分组 1 频道 2 节目 3 线路
    @State private var panel: Panel?      // 线路 / 投屏 / 数字 / 更多 面板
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
    /// 亮度：第一次在播放页调亮度前记下系统亮度，关播放页 / 回后台 / 下拉控制中心时还回去（和影视播放页一样）
    @State private var origBrightness: CGFloat?
    @State private var userBrightness: CGFloat?
    @State private var showMulti = false
    @State private var showLog = false
    /// 多画面关闭后要接着播的频道（多画面里没选“单独看”时回到原来的台）
    @State private var multiBack: Channel?
    // 2.6.0：手势自定义 + 截图 / GIF
    @AppStorage("gLiveH") private var gLiveH = LiveHSwipe.list.rawValue
    @AppStorage("gLiveDouble") private var gLiveDouble = LiveDoubleTap.off.rawValue
    @AppStorage("gLiveLong") private var gLiveLong = LiveLongPress.off.rawValue
    @StateObject private var capture = CaptureSession()
    @State private var longAt = Date.distantPast
    // 2.6.2：画面锁（防误触）+ 键盘 / 手柄数字选台
    @State private var locked = false
    @AppStorage("playerLockBtn") private var lockBtn = true
    // 2.6.6：锁定时解锁按钮的显隐（覆盖层点按重显、3 秒后淡出），由 PlayerLockOverlay 和
    // lockButtonOverlay 共用；锁 / 解锁是同一个按钮，只换图标和动作
    @State private var lockIconShown = true
    // 2.6.6：锁按钮 leading 用的安全区左 inset，页面出现和转屏时各抓一次（不每次渲染都读，
    // 否则锁上 / 解开两次渲染读到的值可能不一样，按钮会移位）
    @State private var lockInsetLeft: CGFloat = 0
    @StateObject private var digits = DigitEntry()

    enum Panel { case lines, cast, numpad, more }

    /// 横屏布局（iPad 不转屏：按“全屏”开关）
    private var landNow: Bool { Orientation.isPad ? padFull : isLand }

    /// 竖屏视频高度：16:9，但最多占 62% 高度（iPad 分屏 / 侧拉、横着的 iPad 窗口都放得下下面的列表）
    static func videoHeight(_ size: CGSize) -> CGFloat {
        min(size.width * 9 / 16, size.height * 0.62)
    }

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
                                .background(Capsule().fill(on ? PlayerTheme.current.color : Color.white.opacity(0.1)))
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
            let land = Orientation.isPad ? padFull : geo.size.width > geo.size.height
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
                        .frame(width: geo.size.width, height: land ? geo.size.height : Self.videoHeight(geo.size))
                        .clipped()
                    if !land {
                        infoPanel
                            .padding(.bottom, Self.inset.bottom)
                    }
                }
                // 2.6.3 画面锁：锁定时下面整页都不接触摸（覆盖层之外的第二道保险）
                .allowsHitTesting(!locked)
                if let p = panel { panelView(p, land: land).transition(.opacity).allowsHitTesting(!locked) }
                // 2.6.2 画面锁：只盖住视频框（2.6.3 画面锁：锁定时下面整页都不接触摸（覆盖层之外的第二道保险）
                // 2.6.6：竖屏视频框从 inset.top 开始，覆盖层也要下移同样的量，
                // 否则盖不到视频底部约 47pt 的条带，按钮也会比视频中心高 47pt；
                // 横屏视频就是整屏，不偏移。锁按钮同款偏移（见 lockButtonOverlay），两者始终对齐。
                if locked {
                    PlayerLockOverlay(showIcon: $lockIconShown)
                        .frame(width: geo.size.width, height: land ? geo.size.height : Self.videoHeight(geo.size))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .offset(y: land ? 0 : Self.inset.top)
                        .transition(.opacity)
                }
                // 2.6.4 画面锁按钮：最外层最上层（和影视播放页同一处毛病：以前在 playerArea 里，
                // 底下手势层的 DragGesture 先认领点按并取消 Button 触摸，锁点不上）
                // 2.6.6：锁上后这个按钮不消失，换成解锁图标 + 解锁动作（同一个按钮，框和边距不变，
                // 锁定时按 lockIconShown 淡出，点屏幕由覆盖层重新显示）
                if NPTV264Logic.lockButtonVisible(controls: showControls, lockBtn: lockBtn, locked: locked,
                                                  panelOpen: panel != nil, showEpisodes: land && showList)
                    || locked {
                    lockButtonOverlay(land: land, boxH: land ? geo.size.height : Self.videoHeight(geo.size))
                        .transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .statusBarHidden(landNow)
        .playerInput { handleKey($0) }
        .onChange(of: locked) { l in
            back.panelOpen = l || panel != nil   // 锁定时不响应返回手势
            if l {
                Quiet.haptic()   // 2.6.3 上锁轻震一下
                hideTask?.cancel()
                withAnimation(.easeOut(duration: 0.2)) { showControls = false; showList = false; panel = nil }
                Orientation.freeze()             // 锁定时不转屏
                LiveLog.i("画面锁", "锁定")
            } else {
                Orientation.thaw()
                withAnimation { showControls = true }
                scheduleHide()
                LiveLog.i("画面锁", "解锁")
            }
        }
        // 横屏：底部 / 边缘的系统手势让位给控制栏（点按钮不会被系统先拦一下），并隐藏底部横条
        .modifier(LandscapeSystemGestures(on: landNow))
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isLand = Orientation.isLandscape
                lockInsetLeft = Self.inset.left   // 2.6.6：转屏后 inset 可能变，重新抓一次
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            lockInsetLeft = Self.inset.left   // 2.6.6：锁按钮 leading 用的 inset，出现时抓一次
            player.zapList = channels
            scheduleHide()
        }
        .onChange(of: panel) { p in back.panelOpen = p != nil || locked }
        .onChange(of: store.aspect) { _ in player.applyAspect() }
        // 2.6.0：自动换线提示条
        .onChange(of: player.lineNoticeSeq) { _ in flash(player.lineNotice, seconds: 3) }
        .onChange(of: dragging) { d in
            // 手势被系统打断时 onEnded 不会来：在这里复位，提示条不会停在画面上
            //（稍等一下再复位：正常松手时 onEnded 还要用 dragZone 判断换台）
            if !d { hideHUD(after: 0.25) }
        }
        .onDisappear {
            Orientation.thaw()
            restoreBrightness()
            Orientation.set(landscape: false)
            Orientation.unlock()
        }
        // 回到后台 / 下拉控制中心 / 切 App：系统亮度还给用户；回来再用播放页里调过的亮度（和影视播放页一样）
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if let o = origBrightness, userBrightness != nil { UIScreen.main.brightness = o }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if let b = userBrightness { UIScreen.main.brightness = b }
        }
        // 睡眠定时到点：播放器自己停（VLC 后台回收、小窗和灵动岛收掉），这里关掉播放页
        .onReceive(NotificationCenter.default.publisher(for: .nptvSleepTimerFired)) { _ in
            if showMulti { return }   // 多画面自己关
            dismiss()
        }
        .fullScreenCover(isPresented: $showMulti) {
            MultiViewScreen(initial: multiInitial, all: store.channels, store: store) { c in
                let next = c ?? multiBack
                multiBack = nil
                // 关掉多画面后接着用直播播放器播（单独看的台，或原来的台）
                DispatchQueue.main.async {
                    if let ch = next { player.play(ch) }
                }
            }
            .environmentObject(store)
        }
        .sheet(isPresented: $showLog) { LiveLogSheet() }
        .sheet(item: $capture.result) { r in CaptureResultSheet(result: r) }
        .onChange(of: capture.message) { m in
            guard let m else { return }
            capture.message = nil
            flash(m, seconds: 2.5)
        }
    }

    /// 2.6.4 画面锁按钮（放在播放页最外层 ZStack 的最上层，和 PlayerLockOverlay 同级）：
    /// 位置按播放区坐标：竖屏贴着 16:9 框的左中，横屏贴着整屏左中，不超出播放框。
    /// 2.6.6：锁 / 解锁共用这一个按钮（PlayerLockButton）：锁定时只换图标（lock.fill +“点按解锁”）
    /// 和动作（解锁），框 62×62 和 leading 边距两种状态同一份，按钮不移位；锁定时按
    /// lockIconShown 淡出（覆盖层点按重显），不显示时不吃触摸，点按落到覆盖层上。
    private func lockButtonOverlay(land: Bool, boxH: CGFloat) -> some View {
        VStack {
            Spacer()
            PlayerLockButton(locked: locked, leading: land ? max(lockInsetLeft, 24) + 8 : 16) {
                if locked { unlockScreen() } else { locked = true }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: boxH)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // 2.6.6：竖屏和覆盖层同款下移 inset.top（视频框从 inset.top 开始），
        // 锁 / 解锁按钮始终对齐，且落在视频框正中；横屏不偏移
        .offset(y: land ? 0 : Self.inset.top)
        .opacity(locked && !lockIconShown ? 0 : 1)
        .allowsHitTesting(!locked || lockIconShown)
        .animation(.easeInOut(duration: 0.4), value: lockIconShown)
    }

    /// 2.6.6：单锁按钮的解锁动作（和 2.6.5 删掉的覆盖层内解锁按钮同一份逻辑：只放行解锁，轻震，淡出解开）
    private func unlockScreen() {
        guard NPTV263Logic.allowed(.unlockButton, locked: locked) else { return }
        Quiet.haptic()
        withAnimation(.easeOut(duration: 0.25)) { locked = false }
    }

    // MARK: 视频区域（竖屏在上方 16:9，横屏铺满整个屏幕）

    private func playerArea(land: Bool) -> some View {
        GeometryReader { g in
            ZStack {
                VideoSurface(controller: player, mode: surfaceMode(land), aspect: surfaceAspect)
                    .allowsHitTesting(false)

                Color.clear
                    .contentShape(Rectangle())
                    .modifier(TapGestures(doubleOn: (LiveDoubleTap(rawValue: gLiveDouble) ?? .off) != .off, single: {
                        if locked { return }   // 2.6.3 锁定时所有手势无效（覆盖层是第一道，入口判断是第二道）
                        if Date().timeIntervalSince(longAt) < 0.8 { return }   // 长按松手不算单击
                        if showList { withAnimation { showList = false } }
                        else { withAnimation { showControls.toggle() }; if showControls { scheduleHide() } }
                    }, double: { liveDoubleTap() }))
                    .gesture(swipe(size: g.size, land: land))
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.5, maximumDistance: 10).onEnded { _ in if !locked { liveLongPress() } })

                if player.isBuffering {
                    VStack(spacing: 10) {
                        ProgressView().scaleEffect(1.3).tint(.white)
                        Text(player.status).font(.footnote).foregroundColor(.white.opacity(0.8))
                    }.allowsHitTesting(false)
                } else if !player.isPlaying && !player.status.isEmpty {
                    Text(player.status).foregroundColor(.white.opacity(0.85)).padding().allowsHitTesting(false)
                }

                if showControls { (land ? AnyView(landControls) : AnyView(portraitControls)).transition(.opacity) }
                if !showControls, let cu = player.catchup {
                    // 控制栏收起时也看得出在回看 / 时移
                    VStack {
                        HStack {
                            Text(cu.timeshift ? L("时移中") : L("回看中"))
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Capsule().fill(Color.orange.opacity(0.9)))
                                .foregroundColor(.black)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(land ? 24 : 10)
                    .allowsHitTesting(false)
                }
                if land && showList { channelPanel.transition(.move(edge: .leading)) }
                if let h = hud { hudView(h.icon, h.value) }
                VStack { CaptureRecordingBadge(session: capture).padding(.top, land ? 18 : 10); Spacer() }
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
                if locked { return }   // 2.6.3 锁定时滑动无效
                if back.active == true { return }
                if dragZone == nil {
                    guard abs(v.translation.height) > abs(v.translation.width) else { return }
                    let x = v.startLocation.x / max(size.width, 1)
                    let z = x < 1.0 / 3 ? store.leftAction : (x > 2.0 / 3 ? store.rightAction : store.midAction)
                    dragZone = z
                    switch z {
                    case .brightness:
                        if origBrightness == nil { origBrightness = UIScreen.main.brightness }
                        dragStartValue = UIScreen.main.brightness
                    case .volume: dragStartValue = CGFloat(SystemVolume.value)
                    default: break
                    }
                }
                let delta = -v.translation.height / max(size.height * 0.8, 1)
                switch dragZone ?? .off {
                case .brightness:
                    let b = min(max(dragStartValue + delta, 0), 1)
                    UIScreen.main.brightness = b
                    userBrightness = b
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
                    switch LiveHSwipe(rawValue: gLiveH) ?? .list {
                    case .list: withAnimation { showList = v.translation.width > 0 }   // 横屏右滑打开频道列表（从左边滑出），左滑收起
                    case .zap: if !showList { zap(v.translation.width < 0 ? 1 : -1) }
                    case .off: break
                    }
                }
            }
    }

    // MARK: 2.6.0 双击 / 长按 / 截图

    private func liveDoubleTap() {
        guard let c = player.channel else { return }
        switch LiveDoubleTap(rawValue: gLiveDouble) ?? .off {
        case .off: break
        case .pause: player.togglePause()
        case .fav:
            store.toggleFav(c)
            flash(store.isFav(c) ? L("已收藏") : L("已取消收藏"))
        case .line:
            if c.urls.count > 1 { player.switchLine(); flash(player.lineLabel) } else { flash(L("只有一条线路")) }
        case .list:
            if landNow { withAnimation { showList.toggle() } } else { openPanel(.lines) }
        }
    }

    private func liveLongPress() {
        guard dragZone == nil, panel == nil else { return }
        switch LiveLongPress(rawValue: gLiveLong) ?? .off {
        case .off: return
        case .lines: openPanel(.lines)
        case .more: openPanel(.more)
        case .snapshot: snapshot()
        }
        longAt = Date()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func snapshot() {
        capture.snapshot(grab: { w, done in player.grabFrame(maxWidth: w, done) }, unsupported: player.captureUnsupported)
    }

    private func recordGIF() {
        capture.recordGIF(seconds: 5, grab: { w, done in player.grabFrame(maxWidth: w, done) }, unsupported: player.captureUnsupported)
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
                    LiveSleepBadge()
                }
                .padding(.top, 4)
                topIcons.padding(.leading, 6)
            }
            .padding(.horizontal, 40).padding(.top, 16)
            .background(LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom))
            Spacer()
            if player.catchup != nil {
                LiveCatchupBar(player: player, clock: player.catchupClock, locked: locked, onInteract: { scheduleHide() })
                    .frame(maxWidth: 640)
                    .padding(.horizontal, 40)
                    .padding(.bottom, 6)
            }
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
                if let c = player.channel {
                    ctl(store.isFav(c) ? "star.fill" : "star", L("收藏")) { store.toggleFav(c) }
                }
                ctl("list.bullet", L("频道")) { withAnimation { showList = true } }
                ctl("number", L("数字")) { openPanel(.numpad) }
                ctl("ellipsis.circle", L("更多")) { openPanel(.more) }
                ctl("rectangle.portrait", L("竖屏")) { exitFull() }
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
                    LiveSleepBadge()
                }
            }
            .padding(.horizontal, 8)
            .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom))
            Spacer()
            if player.catchup != nil {
                LiveCatchupBar(player: player, clock: player.catchupClock, compact: true, locked: locked, onInteract: { scheduleHide() })
                    .padding(.horizontal, 10)
            }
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
                Button { enterFull(); scheduleHide() } label: {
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
            if player.previousChannel != nil {
                // 回上一台：在当前台和上一个看的台之间来回切
                Button { backToPrevious(); scheduleHide() } label: {
                    Image(systemName: "arrow.uturn.backward").font(.title3)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
            }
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
                        if let cu = player.catchup {
                            Text((cu.timeshift ? L("时移中") : L("回看中")) + " · " + (cu.timeshift ? (store.nowNext(c).now?.title ?? "") : cu.title))
                                .font(.subheadline).foregroundColor(.orange).lineLimit(1)
                        } else if let n = store.nowNext(c).now {
                            Text(n.title).font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                            HStack(spacing: 6) {
                                ProgressView(value: progress(n)).tint(PlayerTheme.current.color)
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
                    pctl("number", L("数字")) { openPanel(.numpad) }
                    pctl("ellipsis.circle", L("更多")) { openPanel(.more) }
                    pctl("arrow.up.left.and.arrow.down.right", L("全屏")) { enterFull() }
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
        LiveSchedule(player: player, land: false, onCatchup: { p in replay(p) }, onRemind: { p, on in remindFlash(p, on) })
    }

    /// 回看一个节目
    private func replay(_ p: Programme) {
        if let msg = player.playCatchup(p) { flash(msg) }
        else { flash(L("回看：") + p.title) }
    }

    private func remindFlash(_ p: Programme, _ on: Bool) {
        flash(on ? LF("已预约：%@", p.title) : L("已取消预约"))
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
                            Text(c.lineName(at: item.offset) ?? LF("线路 %@", "\(item.offset + 1)")).font(.subheadline.weight(.semibold))
                                .foregroundColor(on ? .red : .primary).lineLimit(1)
                            Text(StreamProto.label(item.element) + "  " + (URL(string: item.element)?.host ?? ""))
                                .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        LatencyBadge(url: item.element)
                                LineHealthMark(url: item.element)
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { if !on { player.pickLine(item.offset) } }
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
                    ForEach(Array(shownChannels.enumerated()), id: \.element.id) { idx, c in
                        let on = c.name == player.channel?.name
                        Button {
                            pick(c)      // 面板里已经高亮当前台，不再在画面中间弹台名（会压在列表上）
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(idx + 1)").font(.caption.monospacedDigit()).foregroundColor(.white.opacity(0.55))
                                    .frame(minWidth: 22, alignment: .trailing)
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
        .frame(width: 250)
    }

    private var landSchedule: some View {
        LiveSchedule(player: player, land: true, onCatchup: { p in replay(p) }, onRemind: { p, on in remindFlash(p, on) })
            .frame(width: 230)
    }

    private var portraitChannels: some View {
        VStack(spacing: 0) {
        ScrollViewReader { proxy in
            List(Array(shownChannels.enumerated()), id: \.element.id) { idx, c in
                HStack(spacing: 10) {
                    Text("\(idx + 1)").font(.caption.monospacedDigit()).foregroundColor(.secondary)
                        .frame(minWidth: 24, alignment: .trailing)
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

    // MARK: 面板（自己画的面板，不用系统菜单：播放时不会闪）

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
                case .cast:
                    CastPanel(player: player, onClose: { closePanel() }, flash: { flash($0) })
                case .lines:
                    if let c = player.channel {
                        LinesPanel(channel: c, current: player.lineIndex,
                                   onPick: { i in
                                       player.pickLine(i)
                                       flash(player.lineLabel)
                                       closePanel()
                                   },
                                   onClose: { closePanel() })
                    }
                case .numpad:
                    let list = shownChannels
                    LiveNumberPad(channels: list,
                                  onPick: { i in
                                      guard list.indices.contains(i) else { return }
                                      let c = list[i]
                                      pick(c)
                                      flash("\(i + 1)  " + c.name)
                                      closePanel()
                                  },
                                  onClose: { closePanel() })
                case .more:
                    LiveMorePanel(player: player,
                                  onPrevious: { closePanel(); backToPrevious() },
                                  onMultiView: { openMulti() },
                                  onLog: { closePanel(); showLog = true },
                                  onClose: { closePanel() },
                                  onSnapshot: { closePanel(); snapshot() },
                                  onGIF: { closePanel(); recordGIF() })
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

    private func exitFull() {
        if Orientation.isPad { withAnimation(.easeOut(duration: 0.2)) { padFull = false } }
        else { Orientation.set(landscape: false) }
    }

    private func enterFull() {
        if Orientation.isPad { withAnimation(.easeOut(duration: 0.2)) { padFull = true } }
        else { Orientation.set(landscape: true) }
    }

    private func restoreBrightness() {
        if let o = origBrightness, userBrightness != nil { UIScreen.main.brightness = o }
        origBrightness = nil
        userBrightness = nil
    }

    private func backToPrevious() {
        if let c = player.backToPrevious() { flash(c.name) }
    }

    /// 多画面：先停掉直播播放器（同一时间只有多画面的格子在解码），关掉多画面后再接着播
    private var multiInitial: [Channel] {
        guard let c = multiBack else { return [] }
        let list = shownChannels
        var out = [c]
        if let i = list.firstIndex(where: { $0.name == c.name }), list.count > 1 {
            out.append(list[(i + 1) % list.count])
        }
        return out
    }

    private func openMulti() {
        closePanel()
        multiBack = player.channel
        LiveLog.i("多画面", "打开多画面，先停掉直播播放")
        player.stop()
        showMulti = true
    }

    private func zap(_ d: Int) {
        if let c = player.zap(d) { flash(c.name) }
    }

    /// 2.6.2 键盘 / 手柄：↑↓ 换台，←→ 回看 / 时移里快退快进 10 秒，空格暂停，回车显示 / 隐藏控制栏，
    /// 数字键选台（当前列表第 n 个），Esc / B 返回，肩键 / PageUp / PageDown 换台。画面锁定时全部忽略
    private func handleKey(_ e: PlayerInputEvent) {
        guard !locked, !showMulti else { return }
        switch e {
        case .up, .previousItem: zap(-1)
        case .down, .nextItem: zap(1)
        case .left, .right:
            if player.catchup != nil {
                let t = player.catchupPos + (e == .left ? -10 : 10)
                player.seekCatchup(to: t)
                flash(e == .left ? L("后退 10 秒") : L("前进 10 秒"))
            } else if landNow {
                withAnimation { showList = e == .left }
            }
        case .playPause:
            player.togglePause()
            withAnimation { showControls = true }
            scheduleHide()
        case .select:
            withAnimation { showControls.toggle() }
            if showControls { scheduleHide() }
        case .back:
            if panel != nil { closePanel() }
            else if showList { withAnimation { showList = false } }
            else if landNow { exitFull() }
            else { dismiss() }
        case .digit(let d):
            digits.add(d) { n in
                let list = shownChannels
                guard list.indices.contains(n - 1) else { flash(LF("没有第 %@ 个频道", "\(n)")); return }
                let c = list[n - 1]
                pick(c)
                flash("\(n)  " + c.name)
            }
            flash(digits.text, seconds: 1.6)
        }
    }

    private func flash(_ s: String, seconds: Double = 1.5) {
        withAnimation { toast = s }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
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
                                    Text(channel.lineName(at: item.offset) ?? LF("线路 %@", "\(item.offset + 1)")).font(.subheadline.weight(.semibold)).lineLimit(1)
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
                                LineHealthMark(url: item.element)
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
