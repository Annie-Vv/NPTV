import Foundation
import SwiftUI
import UserNotifications
import LocalAuthentication

// MARK: - 节目预约提醒（H5）

/// 一条预约
struct LiveReminder: Codable, Identifiable, Hashable {
    var id: String
    var channel: String
    var title: String
    var start: Date
    var stop: Date
}

/// 2.5.0：节目预约：开播前 2 分钟本地通知，点通知直接打开这个频道（nptv://play?name=）
@MainActor
final class ReminderCenter: ObservableObject {
    static let shared = ReminderCenter()
    static let key = "liveReminders"
    /// 提前多久提醒
    static let lead: TimeInterval = 120

    @Published private(set) var items: [LiveReminder] = []
    /// 用户没给通知权限（界面弹提示）
    @Published var permissionDenied = false

    private init() {
        load()
    }

    private func load() {
        if let d = UserDefaults.standard.data(forKey: Self.key),
           let v = try? JSONDecoder().decode([LiveReminder].self, from: d) {
            items = v
        } else {
            items = []
        }
        prune()
    }

    private func save() {
        if let d = try? JSONEncoder().encode(items) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    /// 去掉已经开播的
    func prune() {
        let now = Date()
        let old = items.filter { $0.start < now }
        guard !old.isEmpty else { return }
        items.removeAll { $0.start < now }
        save()
    }

    static func makeID(channel: String, start: Date) -> String {
        "nptv.rem.\(Int(start.timeIntervalSince1970)).\(channel)"
    }

    func isScheduled(channel: String, programme: Programme) -> Bool {
        let id = Self.makeID(channel: channel, start: programme.start)
        return items.contains { $0.id == id }
    }

    /// 还没开播的节目才能预约
    func canSchedule(_ p: Programme) -> Bool { p.start > Date() }

    /// 预约 / 取消预约
    func toggle(channel: String, programme: Programme) {
        let id = Self.makeID(channel: channel, start: programme.start)
        if items.contains(where: { $0.id == id }) {
            remove(id: id)
            return
        }
        guard canSchedule(programme) else { return }
        let r = LiveReminder(id: id, channel: channel, title: programme.title, start: programme.start, stop: programme.stop)
        items.append(r)
        items.sort { $0.start < $1.start }
        save()
        Self.requestPermission { [weak self] ok in
            guard let self = self else { return }
            if ok {
                Self.schedule(r)
            } else {
                self.permissionDenied = true
                self.remove(id: id)
            }
        }
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        save()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    }

    func removeAll() {
        let ids = items.map { $0.id }
        items = []
        save()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    /// 2.6.2：某个频道的节目单偏移改了（delta 分钟）：已预约的节目跟着平移、重新排通知
    func shift(channel: String, minutes delta: Int) {
        guard delta != 0 else { return }
        let d = Double(delta) * 60
        var moved: [LiveReminder] = []
        var oldIDs: [String] = []
        for i in items.indices where items[i].channel == channel {
            oldIDs.append(items[i].id)
            items[i].start = items[i].start.addingTimeInterval(d)
            items[i].stop = items[i].stop.addingTimeInterval(d)
            items[i].id = Self.makeID(channel: channel, start: items[i].start)
            moved.append(items[i])
        }
        guard !moved.isEmpty else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: oldIDs)
        items.sort { $0.start < $1.start }
        save()
        prune()
        let now = Date()
        Self.requestPermission { ok in
            guard ok else { return }
            for r in moved where r.start > now { Self.schedule(r) }
        }
    }

    /// 恢复备份后：重新读取并重新排通知
    func reloadFromDefaults() {
        let old = items.map { $0.id }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: old)
        load()
        let list = items
        guard !list.isEmpty else { return }
        Self.requestPermission { ok in
            guard ok else { return }
            for r in list { Self.schedule(r) }
        }
    }

    /// 第一次用时申请通知权限；回调在主线程
    nonisolated static func requestPermission(_ done: @escaping @MainActor (Bool) -> Void) {
        let c = UNUserNotificationCenter.current()
        c.getNotificationSettings { s in
            let status = s.authorizationStatus
            if status == .authorized || status == .provisional || status == .ephemeral {
                Task { @MainActor in done(true) }
            } else if status == .denied {
                Task { @MainActor in done(false) }
            } else {
                c.requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
                    Task { @MainActor in done(ok) }
                }
            }
        }
    }

    private static func schedule(_ r: LiveReminder) {
        let content = UNMutableNotificationContent()
        content.title = LF("即将开始：%@", r.title)
        content.body = LF("%@ %@ 开播，点按直接观看", r.channel, Fmt.hm.string(from: r.start))
        content.sound = .default
        content.userInfo = ["url": DeepLink.play(r.channel).absoluteString]
        let fire = r.start.addingTimeInterval(-lead).timeIntervalSinceNow
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(fire, 3), repeats: false)
        let req = UNNotificationRequest(identifier: r.id, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

/// 通知代理：App 在前台也显示横幅；点通知 → 深链打开频道
final class LiveNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = LiveNotificationDelegate()

    /// App 启动时装上（Store.init 里调用）
    static func install() {
        UNUserNotificationCenter.current().delegate = shared
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let s = response.notification.request.content.userInfo["url"] as? String, let u = URL(string: s) {
            Task { @MainActor in DeepLinkCenter.shared.open(u) }
        }
        completionHandler()
    }
}

/// 设置 › 节目预约：列表 + 删除
struct ReminderListView: View {
    @EnvironmentObject var store: Store
    @ObservedObject private var center = ReminderCenter.shared
    @State private var confirmClear = false

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    var body: some View {
        Form {
            GlassSection {
                if center.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bell.badge").font(.system(size: 30, weight: .semibold)).foregroundColor(.red.opacity(0.8))
                        Text(L("还没有预约")).font(.headline)
                        Text(L("在频道的节目单里点未开播节目旁的铃铛即可预约，开播前 2 分钟提醒。"))
                            .font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                } else {
                    ForEach(center.items) { r in
                        HStack(spacing: 12) {
                            if let c = store.channel(named: r.channel) {
                                Logo(url: store.logoURL(for: c), name: c.name).frame(width: 46, height: 28)
                            } else {
                                Image(systemName: "tv").frame(width: 46, height: 28)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.title).font(.body.weight(.medium)).lineLimit(1)
                                Text("\(r.channel) · \(Self.dayFmt.string(from: r.start))").font(.caption).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button { center.remove(id: r.id) } label: {
                                Image(systemName: "bell.slash").foregroundColor(.red)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .onDelete { idx in
                        let ids = idx.map { center.items[$0].id }
                        for id in ids { center.remove(id: id) }
                    }
                }
            } header: {
                Text(L("已预约的节目"))
            } footer: {
                Text(L("开播前 2 分钟通知，点通知直接打开这个频道。需要允许 NPTV 发送通知。"))
            }
            if !center.items.isEmpty {
                GlassSection {
                    Button(role: .destructive) { confirmClear = true } label: {
                        Label(L("清空全部预约"), systemImage: "trash")
                    }
                }
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("节目预约"))
        .onAppear { center.prune() }
        .alert(L("清空全部预约？"), isPresented: $confirmClear) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) { center.removeAll() }
        }
        .alert(L("没有通知权限"), isPresented: $center.permissionDenied) {
            Button(L("去设置")) {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
            Button(L("好"), role: .cancel) {}
        } message: {
            Text(L("请在系统设置里允许 NPTV 发送通知，预约才会提醒。"))
        }
    }
}

// MARK: - 家长锁（M5）

enum Parental {
    /// 设备有没有设置锁屏密码 / Face ID（没有就没法上锁）
    static var available: Bool {
        var err: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &err)
    }

    /// Face ID / Touch ID / 锁屏密码验证。设备没设密码时直接通过（设置页会提示）
    static func authenticate(reason: String) async -> Bool {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return true }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
                c.resume(returning: ok)
            }
        }
    }
}

/// 设置 › 分组隐藏与家长锁
struct ParentalSettingsView: View {
    @EnvironmentObject var store: Store
    @State private var authorized = false
    @State private var checking = false

    private var needsAuth: Bool { !store.lockedGroups.isEmpty && !store.parentalUnlocked }

    var body: some View {
        Group {
            if needsAuth && !authorized {
                VStack(spacing: 16) {
                    Image(systemName: "lock.fill").font(.system(size: 44, weight: .semibold)).foregroundColor(.red)
                    Text(L("已开启家长锁")).font(.title3.weight(.bold))
                    Text(L("修改隐藏分组和家长锁之前需要先验证。")).font(.subheadline).foregroundColor(.secondary)
                    Button {
                        Task { await unlock() }
                    } label: {
                        Label(L("验证并解锁"), systemImage: "faceid")
                            .font(.headline).foregroundColor(.white)
                            .padding(.horizontal, 22).padding(.vertical, 12)
                    }
                    .glassStyleButton(shape: .capsule, prominent: true, tint: .red)
                    .disabled(checking)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppBackground())
            } else {
                form
            }
        }
        .navigationTitle(L("隐藏分组与家长锁"))
        .task { if needsAuth { await unlock() } else { authorized = true } }
    }

    private func unlock() async {
        checking = true
        let ok = await store.unlockParental()
        checking = false
        if ok { authorized = true }
    }

    private var form: some View {
        Form {
            GlassSection {
                if store.groups.isEmpty {
                    Text(L("当前订阅还没有分组")).foregroundColor(.secondary)
                }
                ForEach(store.groups, id: \.self) { g in
                    HStack(spacing: 10) {
                        Text(HomeView.groupTitle(g)).lineLimit(1)
                        Spacer()
                        toggleChip(L("隐藏"), on: store.hiddenGroups.contains(g), icon: "eye.slash") {
                            if let i = store.hiddenGroups.firstIndex(of: g) { store.hiddenGroups.remove(at: i) } else { store.hiddenGroups.append(g) }
                        }
                        toggleChip(L("上锁"), on: store.lockedGroups.contains(g), icon: "lock.fill") {
                            if let i = store.lockedGroups.firstIndex(of: g) { store.lockedGroups.remove(at: i) } else { store.lockedGroups.append(g) }
                        }
                    }
                }
            } header: {
                Text(L("分组"))
            } footer: {
                Text(L("隐藏：首页、搜索和播放页的换台列表都不显示这个分组。上锁：要先用 Face ID / Touch ID / 锁屏密码解锁才显示和播放，切到后台会自动重新上锁。"))
            }
            if !store.lockedGroups.isEmpty {
                GlassSection {
                    Button {
                        store.parentalUnlocked = false
                        authorized = false
                    } label: {
                        Label(L("立即上锁"), systemImage: "lock")
                    }
                } footer: {
                    if !Parental.available {
                        Text(L("这台设备没有设置锁屏密码，家长锁无法生效。请先在系统设置里设置密码。")).foregroundColor(.orange)
                    }
                }
            }
            if !store.hiddenGroups.isEmpty || !store.lockedGroups.isEmpty {
                GlassSection {
                    Button(role: .destructive) {
                        store.hiddenGroups = []
                        store.lockedGroups = []
                    } label: {
                        Label(L("全部取消"), systemImage: "arrow.uturn.backward")
                    }
                }
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
    }

    private func toggleChip(_ t: String, on: Bool, icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(t, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundColor(on ? .white : .secondary)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Capsule().fill(on ? Color.red : Color.secondary.opacity(0.15)))
        }
        .buttonStyle(.borderless)
    }
}
