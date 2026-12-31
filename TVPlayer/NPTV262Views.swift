import SwiftUI
import UIKit
import GameController
import PhotosUI

// 2.6.2 共用界面 / 系统集成：
// - 播放画面锁（防误触）：直播、影视共用
// - iPad 键盘 + 手柄（GameController：MFi / Xbox / PS / 硬件键盘）
// - 节目单类型颜色、单频道时间微调
// - 自定义壁纸
// - 换 App 图标

// MARK: - 方向冻结（画面锁定时不转屏）

extension Orientation {
    private static var frozenFrom: UIInterfaceOrientationMask?

    /// 锁定画面：方向固定成现在的方向
    static func freeze() {
        guard frozenFrom == nil else { return }
        frozenFrom = AppDelegate.lock
        let o = scene?.interfaceOrientation ?? .portrait
        switch o {
        case .landscapeLeft: AppDelegate.lock = .landscapeLeft
        case .landscapeRight: AppDelegate.lock = .landscapeRight
        case .portraitUpsideDown: AppDelegate.lock = .portraitUpsideDown
        default: AppDelegate.lock = .portrait
        }
        refreshSupported()
    }

    /// 解锁：恢复锁定前的方向设置
    static func thaw() {
        guard let m = frozenFrom else { return }
        frozenFrom = nil
        AppDelegate.lock = m
        refreshSupported()
    }

    static var isFrozen: Bool { frozenFrom != nil }

    fileprivate static func refreshSupported() {
        var vc = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene?.windows.first?.rootViewController
        while let v = vc {
            if #available(iOS 16.0, *) { v.setNeedsUpdateOfSupportedInterfaceOrientations() }
            vc = v.presentedViewController
        }
        UIViewController.attemptRotationToDeviceOrientation()
    }
}

// MARK: - 播放画面锁

/// 锁定后盖在整个播放页上：吃掉所有点击 / 滑动 / 双击 / 长按 / 捏合，只留一个小锁按钮（几秒后淡出，点屏幕再出现）
/// 2.6.3 修（2.6.2 真机锁不住，锁上还能拖进度条）：
/// 1. 覆盖层改成 0.06 的黑（不再是 0.001 这种近乎全透明的层：UIKit 命中测试会跳过 alpha < 0.01 的视图，
///    触摸可能直接落到下面的进度条这类 UIKit 控件上）；0.06 只是极轻的一层，不挡画面；
/// 2. 播放页那边锁定时整个画面区、控制层、侧栏都 allowsHitTesting(false)，进度条 disabled，
///    手势入口、键盘手柄、返回手势、转屏也都判断 locked —— 就算覆盖层漏了，下面也没有东西会响应。
/// 2.6.5 修解锁点不上（根因和 2.6.4 锁按钮同一个毛病）：
///    以前这层挂的是 .highPriorityGesture(DragGesture(minimumDistance: 0))——手指一落下就认领触摸，
///    上面解锁 Button 的点按还没等到抬起就被取消，永远解不开。改成普通 .onTapGesture 显示图标，
///    点按只在抬起时认领，按钮作为更靠前的视图正常赢到点按；按钮再加 .highPriorityGesture(TapGesture())
///    自保（和 PlayerLockButton 同款）；按钮不再用 if 移除，改成常驻 + 透明度淡出，免得状态切换留缝隙。
/// 解锁按钮在覆盖层上面（ZStack 后放），是唯一能点的东西。
struct PlayerLockOverlay: View {
    @Binding var locked: Bool
    var land: Bool
    @State private var showIcon = true
    @State private var hide: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(0.06)
                .contentShape(Rectangle())
                .onTapGesture { reveal() }
                .accessibilityHidden(true)
            Button { unlock() } label: {
                VStack(spacing: 4) {
                    Image(systemName: "lock.fill").font(.system(size: 19, weight: .semibold))
                    Text(L("点按解锁")).font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(.white)
                .frame(width: 62, height: 62)
                .glassControl(.circle, opacity: 0.5)
            }
            .buttonStyle(PressStyle())
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded { unlock() })
            .padding(.leading, land ? max(PlayerBody.inset.left, 24) + 8 : 16)
            .opacity(showIcon ? 1 : 0)
            .allowsHitTesting(showIcon)
            .animation(.easeInOut(duration: 0.4), value: showIcon)
            .accessibilityLabel(L("解锁屏幕"))
        }
        .onAppear { reveal() }
        .onDisappear { hide?.cancel() }
    }

    private func unlock() {
        guard NPTV263Logic.allowed(.unlockButton, locked: locked) else { return }
        Quiet.haptic()
        withAnimation(.easeOut(duration: 0.25)) { locked = false }
    }

    private func reveal() {
        withAnimation(.easeOut(duration: 0.2)) { showIcon = true }
        hide?.cancel()
        hide = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { withAnimation(.easeInOut(duration: 0.4)) { showIcon = false } }
        }
    }
}

/// 控制栏显示时左侧中间的“锁”按钮
/// 2.6.4：按钮自己再挂一个高优先级点按 + 明确的点按区域——就算底下手势层抢触摸，锁也一定能点上；
/// 和 Button 动作一样都是 action，幂等。真正的结构修复在播放页：按钮已经挪到最外层 ZStack，
/// 不在手势层的子树里（见 VODPlayerScreen / PlayerScreen 的 lockButtonOverlay）。
struct PlayerLockButton: View {
    var land: Bool
    let action: () -> Void
    var body: some View {
        HStack {
            Button(action: action) {
                Image(systemName: "lock.open.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .glassControl(.circle, opacity: 0.45)
            }
            .buttonStyle(PressStyle())
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded { action() })
            .accessibilityLabel(L("锁定屏幕"))
            .padding(.leading, land ? max(PlayerBody.inset.left, 24) + 8 : 12)
            Spacer()
        }
    }
}

// MARK: - 键盘 / 手柄

enum PlayerInputEvent: Equatable {
    case up, down, left, right, select, playPause, back, digit(Int), nextItem, previousItem
}

/// 硬件键盘（GCKeyboard，iOS 14+）+ 手柄（GCController）。播放页出现时把自己压到栈顶，只有最上面的播放页收事件
@MainActor
final class PlayerInput {
    static let shared = PlayerInput()
    private var handlers: [(id: UUID, fn: (PlayerInputEvent) -> Void)] = []
    private var observers: [NSObjectProtocol] = []
    private var started = false
    /// 按住方向键时的连发
    private var repeatTask: Task<Void, Never>?

    var enabled: Bool { UserDefaults.standard.object(forKey: "kbdEnabled") as? Bool ?? true }

    func push(_ fn: @escaping (PlayerInputEvent) -> Void) -> UUID {
        start()
        let id = UUID()
        handlers.append((id, fn))
        return id
    }

    func pop(_ id: UUID) {
        handlers.removeAll { $0.id == id }
        if handlers.isEmpty { repeatTask?.cancel() }
    }

    private func send(_ e: PlayerInputEvent) {
        guard enabled, let h = handlers.last else { return }
        h.fn(e)
    }

    private func start() {
        guard !started else { return }
        started = true
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PlayerInput.shared.attachKeyboard() }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { n in
            guard let c = n.object as? GCController else { return }
            MainActor.assumeIsolated { PlayerInput.shared.attach(c) }
        })
        attachKeyboard()
        GCController.controllers().forEach { attach($0) }
    }

    private func attachKeyboard() {
        guard let kb = GCKeyboard.coalesced?.keyboardInput else { return }
        kb.keyChangedHandler = { _, _, code, pressed in
            MainActor.assumeIsolated { PlayerInput.shared.key(code, pressed: pressed) }
        }
    }

    private func key(_ code: GCKeyCode, pressed: Bool) {
        if !pressed {
            if [GCKeyCode.upArrow, .downArrow, .leftArrow, .rightArrow].contains(code) { repeatTask?.cancel() }
            return
        }
        switch code {
        case .upArrow: repeating(.up)
        case .downArrow: repeating(.down)
        case .leftArrow: repeating(.left)
        case .rightArrow: repeating(.right)
        case .spacebar: send(.playPause)
        case .returnOrEnter, .keypadEnter: send(.select)
        case .escape: send(.back)
        case .pageUp: send(.previousItem)
        case .pageDown: send(.nextItem)
        default:
            let digits: [GCKeyCode: Int] = [.zero: 0, .one: 1, .two: 2, .three: 3, .four: 4, .five: 5, .six: 6, .seven: 7, .eight: 8, .nine: 9,
                                            .keypad0: 0, .keypad1: 1, .keypad2: 2, .keypad3: 3, .keypad4: 4, .keypad5: 5, .keypad6: 6,
                                            .keypad7: 7, .keypad8: 8, .keypad9: 9]
            if let d = digits[code] { send(.digit(d)) }
        }
    }

    /// 方向键：按下立刻一次，按住 0.5 秒后每 0.25 秒连发
    private func repeating(_ e: PlayerInputEvent) {
        send(e)
        repeatTask?.cancel()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            while !Task.isCancelled {
                send(e)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func attach(_ c: GCController) {
        if let pad = c.extendedGamepad {
            bindDpad(pad.dpad)
            bindDpad(pad.leftThumbstick)
            pad.buttonA.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.playPause) } } }
            pad.buttonB.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.back) } } }
            pad.buttonX.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.select) } } }
            pad.leftShoulder.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.previousItem) } } }
            pad.rightShoulder.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.nextItem) } } }
            pad.buttonMenu.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.select) } } }
        } else if let m = c.microGamepad {
            // 只有 micro gamepad（遥控器类）：方向 + A / X
            m.reportsAbsoluteDpadValues = false
            bindDpad(m.dpad)
            m.buttonA.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.playPause) } } }
            m.buttonX.pressedChangedHandler = { _, _, p in if p { MainActor.assumeIsolated { PlayerInput.shared.send(.back) } } }
        }
    }

    /// 方向键 / 摇杆：推过一半算一次，回中再推才算下一次
    private func bindDpad(_ d: GCControllerDirectionPad) {
        var last: PlayerInputEvent?
        d.valueChangedHandler = { _, x, y in
            let e: PlayerInputEvent?
            if abs(x) < 0.5 && abs(y) < 0.5 { e = nil }
            else if abs(y) >= abs(x) { e = y > 0 ? .up : .down }
            else { e = x > 0 ? .right : .left }
            guard e != last else { return }
            last = e
            MainActor.assumeIsolated {
                if let e { PlayerInput.shared.repeating(e) } else { PlayerInput.shared.repeatTask?.cancel() }
            }
        }
    }
}

/// 播放页挂上键盘 / 手柄：出现时入栈，消失时出栈
struct PlayerInputReceiver: ViewModifier {
    let handle: (PlayerInputEvent) -> Void
    @State private var id: UUID?
    func body(content: Content) -> some View {
        content
            .onAppear { if id == nil { id = PlayerInput.shared.push(handle) } }
            .onDisappear { if let i = id { PlayerInput.shared.pop(i); id = nil } }
    }
}

extension View {
    func playerInput(_ handle: @escaping (PlayerInputEvent) -> Void) -> some View { modifier(PlayerInputReceiver(handle: handle)) }
}

/// 数字键选台：连续输入的数字攒 1.5 秒再换台
@MainActor
final class DigitEntry: ObservableObject {
    @Published var text = ""
    private var task: Task<Void, Never>?

    func add(_ d: Int, commit: @escaping (Int) -> Void) {
        if text.count >= 4 { text = "" }
        text += String(d)
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self = self, !Task.isCancelled else { return }
            if let n = Int(self.text), n > 0 { commit(n) }
            self.text = ""
        }
    }
}

// MARK: - 节目类型颜色

extension EPGGenre {
    var color: Color {
        switch self {
        case .sports: return Color(red: 0.20, green: 0.75, blue: 0.35)
        case .movie: return Color(red: 0.85, green: 0.30, blue: 0.85)
        case .news: return Color(red: 0.25, green: 0.55, blue: 1.0)
        case .kids: return Color(red: 1.0, green: 0.62, blue: 0.10)
        case .variety: return Color(red: 1.0, green: 0.35, blue: 0.50)
        case .drama: return Color(red: 0.55, green: 0.45, blue: 1.0)
        case .docu: return Color(red: 0.10, green: 0.70, blue: 0.75)
        case .other: return .clear
        }
    }
}

/// 节目名后面的类型小标签（设置里可关；认不出来不显示）
struct EPGGenreTag: View {
    @EnvironmentObject var store: Store
    let title: String
    var channel = ""
    var dark = false
    var body: some View {
        if store.epgGenreColors {
            let g = EPGGenre.classify(title, channel: channel)
            if g != .other {
                Text(L(g.title))
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(g.color)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(Capsule().fill(g.color.opacity(dark ? 0.22 : 0.15)))
                    .fixedSize()
            }
        }
    }
}

// MARK: - 单频道节目单时间微调

struct EPGOffsetBar: View {
    @EnvironmentObject var store: Store
    let channel: Channel
    var dark = false

    private var minutes: Int { store.epgOffsets[channel.name] ?? 0 }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.2.circlepath").font(.caption)
            Text(L("节目单时间微调")).font(.caption)
            Spacer(minLength: 4)
            step(-5, "minus")
            Menu {
                ForEach([-60, -30, -15, -10, -5, -2, -1, 0, 1, 2, 5, 10, 15, 30, 60], id: \.self) { m in
                    Button { store.setEPGOffset(channel, minutes: m) } label: {
                        if m == minutes { Label(label(m), systemImage: "checkmark") } else { Text(label(m)) }
                    }
                }
            } label: {
                Text(minutes == 0 ? L("未调整") : LF("%@ 分钟", (minutes > 0 ? "+" : "") + "\(minutes)"))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundColor(minutes == 0 ? (dark ? .white.opacity(0.7) : .secondary) : .orange)
                    .frame(minWidth: 64)
            }
            step(5, "plus")
        }
        .foregroundColor(dark ? .white.opacity(0.75) : .secondary)
        .padding(.vertical, 2)
    }

    private func label(_ m: Int) -> String { m == 0 ? L("不调整") : LF("%@ 分钟", (m > 0 ? "+" : "") + "\(m)") }

    private func step(_ d: Int, _ icon: String) -> some View {
        Button { store.setEPGOffset(channel, minutes: minutes + d) } label: {
            Image(systemName: icon).font(.caption.weight(.bold))
                .frame(width: 28, height: 24)
                .background(Capsule().fill(Color.primary.opacity(dark ? 0 : 0.06)))
                .background(Capsule().fill(Color.white.opacity(dark ? 0.1 : 0)))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(d > 0 ? L("往后 5 分钟") : L("往前 5 分钟"))
    }
}

// MARK: - 自定义壁纸

@MainActor
final class Wallpaper: ObservableObject {
    static let shared = Wallpaper()
    @Published private(set) var image: UIImage?
    /// 模糊（0…30）
    @Published var blur: Double { didSet { UserDefaults.standard.set(blur, forKey: "wpBlur") } }
    /// 暗度 / 遮罩（0…0.8）：深色模式压黑，浅色模式压白，保证文字清楚
    @Published var dim: Double { didSet { UserDefaults.standard.set(dim, forKey: "wpDim") } }

    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wallpaper.jpg")
    }

    private init() {
        let ud = UserDefaults.standard
        blur = ud.object(forKey: "wpBlur") as? Double ?? 12
        dim = ud.object(forKey: "wpDim") as? Double ?? 0.45
        if ud.bool(forKey: "wpOn"), let d = try? Data(contentsOf: Self.file) { image = UIImage(data: d) }
    }

    /// 设为壁纸：缩到屏幕大小以内再存（不存原图，省空间和内存）
    func set(_ img: UIImage) {
        let maxSide: CGFloat = 1800
        let s = img.size
        let scale = min(1, maxSide / max(s.width, s.height, 1))
        let size = CGSize(width: s.width * scale, height: s.height * scale)
        let r = UIGraphicsImageRenderer(size: size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let small = r.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        guard let d = small.jpegData(compressionQuality: 0.85) else { return }
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.file, options: .atomic)
        image = small
        UserDefaults.standard.set(true, forKey: "wpOn")
    }

    func reset() {
        try? FileManager.default.removeItem(at: Self.file)
        image = nil
        UserDefaults.standard.set(false, forKey: "wpOn")
    }
}

/// App 背景上的壁纸层（AppBackground 里用）
struct WallpaperLayer: View {
    @ObservedObject private var wp = Wallpaper.shared
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        if let img = wp.image {
            GeometryReader { g in
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: g.size.width, height: g.size.height)
                    .blur(radius: wp.blur, opaque: true)
                    .clipped()
                    .overlay((scheme == .dark ? Color.black : Color.white).opacity(wp.dim))
            }
        }
    }
}

/// 相册选图（PHPicker，iOS 14+，不用相册权限）
struct WallpaperPicker: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var c = PHPickerConfiguration()
        c.filter = .images
        c.selectionLimit = 1
        let vc = PHPickerViewController(configuration: c)
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(done) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let done: (UIImage?) -> Void
        init(_ d: @escaping (UIImage?) -> Void) { done = d }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let p = results.first?.itemProvider, p.canLoadObject(ofClass: UIImage.self) else { done(nil); return }
            p.loadObject(ofClass: UIImage.self) { obj, _ in
                let img = obj as? UIImage
                DispatchQueue.main.async { self.done(img) }
            }
        }
    }
}

// MARK: - 换 App 图标

enum AppIconChoice: String, CaseIterable, Identifiable {
    case primary = ""
    case dark = "AppIconDark"
    case light = "AppIconLight"
    case mono = "AppIconMono"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .primary: return L("默认")
        case .dark: return L("深色")
        case .light: return L("浅色")
        case .mono: return L("单色")
        }
    }

    /// 设置页里的预览图：先读 Assets.xcassets 里的预览 imageset（AppIconDarkPreview 等，
    /// 编译器不会改名，一定找得到）；找不到再走 Info.plist 的 CFBundleIconFiles 老路。
    /// 老路在 2.6.2 上是灰框：actool 会把图标文件改名加后缀，UIImage(named:) 按原名找不到。
    var preview: UIImage? {
        if let name = NPTV263Logic.previewAssetName(for: rawValue), let i = UIImage(named: name) { return i }
        let keys = Orientation.isPad ? ["CFBundleIcons~ipad", "CFBundleIcons"] : ["CFBundleIcons"]
        for k in keys {
            guard let icons = Bundle.main.infoDictionary?[k] as? [String: Any] else { continue }
            let entry: [String: Any]?
            if self == .primary { entry = icons["CFBundlePrimaryIcon"] as? [String: Any] }
            else { entry = (icons["CFBundleAlternateIcons"] as? [String: Any])?[rawValue] as? [String: Any] }
            if let files = entry?["CFBundleIconFiles"] as? [String] {
                for f in files.reversed() { if let i = UIImage(named: f) { return i } }
            }
        }
        return nil
    }

    @MainActor static var current: AppIconChoice {
        AppIconChoice(rawValue: UIApplication.shared.alternateIconName ?? "") ?? .primary
    }

    @MainActor static func apply(_ c: AppIconChoice, done: @escaping (String?) -> Void) {
        guard UIApplication.shared.supportsAlternateIcons else { done(L("这台设备不支持更换图标")); return }
        UIApplication.shared.setAlternateIconName(c == .primary ? nil : c.rawValue) { err in
            DispatchQueue.main.async { done(err?.localizedDescription) }
        }
    }
}

// MARK: - 2.6.2 设置页

/// 2.6.3：2.6.2 的“暂停续看、壁纸与图标”大杂烩页拆成四个子页，分别挂到设置里对应的分组下
/// （播放控制 → 播放；节目单 → 直播；壁纸、App 图标 → 外观）。开关的存储 key 都不变。
enum NPTV262SettingsPart: String, CaseIterable {
    case player, epg, wallpaper, icon
    var title: String {
        switch self {
        case .player: return L("播放控制")
        case .epg: return L("节目单")
        case .wallpaper: return L("壁纸")
        case .icon: return L("App 图标")
        }
    }
}

struct NPTV262SettingsView: View {
    var part: NPTV262SettingsPart = .player
    @EnvironmentObject var store: Store
    @EnvironmentObject var vod: VODStore
    @ObservedObject private var wp = Wallpaper.shared
    @AppStorage("timeshiftLocal") private var timeshiftLocal = true
    @AppStorage("kbdEnabled") private var kbdEnabled = true
    @AppStorage("playerLockBtn") private var lockBtn = true
    @State private var picking = false
    @State private var icon = AppIconChoice.primary
    @State private var iconError: String?

    var body: some View {
        Form {
            if part == .player { playerSection }
            if part == .epg { epgSection }
            if part == .wallpaper { wallpaperSection }
            if part == .icon { iconSection }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(part.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { icon = AppIconChoice.current }
        .sheet(isPresented: $picking) {
            WallpaperPicker { img in if let i = img { wp.set(i) } }.ignoresSafeArea()
        }
    }

    private var playerSection: some View {
            GlassSection {
                Toggle(isOn: $timeshiftLocal) { SettingRow(L("直播暂停续看（时移）"), "pause.circle.fill", .orange) }
                Toggle(isOn: $store.loudNorm) { SettingRow(L("音量均衡"), "speaker.wave.3.fill", .green) }
                Toggle(isOn: $lockBtn) { SettingRow(L("播放页显示锁屏按钮"), "lock.fill", .gray) }
                Toggle(isOn: $kbdEnabled) { SettingRow(L("键盘与手柄控制"), "gamecontroller.fill", .purple) }
            } header: { Text(L("播放")) } footer: {
                Text(L("暂停续看：按暂停后才开始在本机临时缓存（最多约 30 分钟 / 600 MB），继续播放时从暂停处接着看，可往回拖；回到直播、换台或关闭播放页就删掉。不按暂停不缓存、不耗电。VLC / MPV / KSPlayer 内核支持 HLS（m3u8）直播线路；VLC 播其他直播流用它自带的时移；系统内核用系统自带的暂停；AetherEngine 暂停后继续会回到直播。\n音量均衡：换台时自动把各台响度拉平（只调响度）。VLC、MPV、KSPlayer 内核有效，下一次起播生效；系统内核和 AetherEngine 不支持。\n键盘：↑↓ 换台、空格暂停、数字键选台、Esc 返回；影视里 ←→ 快退快进 10 秒、空格暂停。手柄：方向键同键盘、A 暂停、B 返回、肩键上一集 / 下一集。"))
            }
    }

    private var epgSection: some View {
            GlassSection {
                Toggle(isOn: $store.epgGenreColors) { SettingRow(L("节目单按类型上色"), "paintpalette.fill", .pink) }
                if !store.epgOffsets.isEmpty {
                    ForEach(store.epgOffsets.keys.sorted(), id: \.self) { name in
                        HStack {
                            Text(name).lineLimit(1)
                            Spacer()
                            Text(LF("%@ 分钟", ((store.epgOffsets[name] ?? 0) > 0 ? "+" : "") + "\(store.epgOffsets[name] ?? 0)"))
                                .foregroundColor(.orange).font(.subheadline.monospacedDigit())
                        }
                    }
                    .onDelete { idx in
                        let keys = store.epgOffsets.keys.sorted()
                        for i in idx where keys.indices.contains(i) {
                            if let c = store.channel(named: keys[i]) { store.setEPGOffset(c, minutes: 0) } else { store.epgOffsets[keys[i]] = nil }
                        }
                    }
                }
            } header: { Text(L("节目单")) } footer: {
                Text(L("体育、电影、新闻、少儿、综艺、剧集、纪录按节目名关键词识别，在节目单里用颜色标出。单个频道的节目单和实际播出对不上时，在播放页“节目”或频道节目单顶部微调分钟；这里列出调过的频道，左滑恢复。"))
            }
    }

    private var wallpaperSection: some View {
            GlassSection {
                Button { picking = true } label: { SettingRow(wp.image == nil ? L("从相册选择壁纸") : L("更换壁纸"), "photo.fill", .teal) }
                if let wimg = wp.image {
                    // 2.6.3 实时预览：模糊和遮罩滑多少，这里就显示多少
                    ZStack(alignment: .bottomLeading) {
                        Image(uiImage: wimg).resizable().scaledToFill()
                            .frame(height: 120).clipped()
                            .blur(radius: wp.blur)
                        Color.black.opacity(wp.dim * 0.6)
                        Text(L("壁纸实时预览")).font(.caption.weight(.semibold)).foregroundColor(.white)
                            .padding(10)
                    }
                    .frame(height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading) {
                        Text(LF("模糊 %@", "\(Int(wp.blur))")).font(.subheadline)
                        Slider(value: $wp.blur, in: 0...30)
                    }
                    VStack(alignment: .leading) {
                        Text(LF("遮罩 %@%%", "\(Int(wp.dim * 100))")).font(.subheadline)
                        Slider(value: $wp.dim, in: 0...0.8)
                    }
                    Button(role: .destructive) { wp.reset() } label: { SettingRow(L("恢复默认背景"), "arrow.uturn.backward", .red) }
                }
            } header: { Text(L("壁纸")) } footer: {
                Text(L("壁纸只做 App 背景；深色模式加黑色遮罩、浅色模式加白色遮罩，保证文字清楚。播放页仍是黑底。"))
            }
    }

    private var iconSection: some View {
            GlassSection {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 12)], spacing: 12) {
                    ForEach(AppIconChoice.allCases) { c in
                        Button {
                            AppIconChoice.apply(c) { err in
                                iconError = err
                                withAnimation(Quiet.fade) { icon = AppIconChoice.current }
                            }
                        } label: {
                            VStack(spacing: 8) {
                                Group {
                                    if let img = c.preview { Image(uiImage: img).resizable().scaledToFill() }
                                    else { Color.primary.opacity(0.08).overlay(Image(systemName: "app").foregroundColor(.secondary)) }
                                }
                                .frame(width: 60, height: 60)
                                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                                // 选中：外面一圈细的暖金描边（不放大、不发光）
                                .padding(3)
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(icon == c ? Quiet.accent : Color.clear, lineWidth: 1.5))
                                Text(c.title).font(.caption)
                                    .foregroundColor(icon == c ? .primary : .secondary)
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.vertical, 6)
            } header: { Text(L("App 图标")) } footer: {
                if let e = iconError { Text(e).foregroundColor(.orange) } else { Text(L("换图标时系统会弹出一个提示，这是 iOS 的规定。")) }
            }
    }
}
