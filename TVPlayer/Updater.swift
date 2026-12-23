import SwiftUI
import UIKit

/// 版本清单（放在 NPTV 仓库 docs/version.json）
/// {"version":"1.6.0","build":9,"minBuild":9,"force":true,"notes":"• …","url":"https://…","date":"2026-12-23"}
struct UpdateManifest: Codable, Equatable, Sendable {
    var version: String
    var build: Int
    var minBuild: Int
    var force: Bool
    var notes: String
    var url: String
    var date: String

    enum CodingKeys: String, CodingKey { case version, build, minBuild, force, notes, url, date }

    static let defaultURL = "https://github.com/Annie-Vv/tvplayer/releases/latest"

    // 字段缺失 / 类型不对都不报错，按默认值处理
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(String.self, forKey: .version)) ?? ""
        build = Self.int(c, .build)
        minBuild = Self.int(c, .minBuild)
        force = (try? c.decode(Bool.self, forKey: .force)) ?? false
        notes = (try? c.decode(String.self, forKey: .notes)) ?? ""
        url = (try? c.decode(String.self, forKey: .url)) ?? Self.defaultURL
        date = (try? c.decode(String.self, forKey: .date)) ?? ""
    }

    private static func int(_ c: KeyedDecodingContainer<CodingKeys>, _ k: CodingKeys) -> Int {
        if let i = try? c.decode(Int.self, forKey: k) { return i }
        if let s = try? c.decode(String.self, forKey: k), let i = Int(s) { return i }
        return 0
    }

    /// 这个版本对当前安装是不是强制更新
    func forced(for current: Int) -> Bool {
        guard build > current else { return false }
        return current < minBuild || force
    }

    var link: URL {
        URL(string: url) ?? URL(string: Self.defaultURL)!
    }
}

private enum UpdFetch: Sendable {
    case got(UpdateManifest?)
    case deadline
}

/// 检查新版本：启动和每次回到前台检查（10 分钟最多一次；被强制更新挡住时每次都查）
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    /// 普通更新弹窗
    @Published var available: UpdateManifest?
    /// 强制更新：全屏挡住，不能关
    @Published var blocking: UpdateManifest?
    @Published var checking = false
    @Published var toast: String?
    @Published var autoCheck: Bool { didSet { UserDefaults.standard.set(autoCheck, forKey: "updAuto") } }

    private var lastCheck: Date?
    private var laterBuild = 0
    private var toastID = UUID()

    private init() {
        autoCheck = UserDefaults.standard.object(forKey: "updAuto") as? Bool ?? true
        // 上次拿到的清单如果已经要求强制更新，没网也继续挡住
        if let d = UserDefaults.standard.data(forKey: "updCache"),
           let m = try? JSONDecoder().decode(UpdateManifest.self, from: d),
           m.forced(for: Self.currentBuild) {
            blocking = m
        }
    }

    nonisolated static var currentBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    private var skippedBuild: Int { UserDefaults.standard.integer(forKey: "updSkip") }

    func autoCheckIfNeeded() {
        if blocking == nil, let l = lastCheck, Date().timeIntervalSince(l) < 600 { return }
        lastCheck = Date()
        Task { await self.check(manual: false) }
    }

    /// 立即检查（设置里的“检查更新”用 manual = true，会提示结果）
    func check(manual: Bool) async {
        if checking { return }
        checking = true
        let m = await Self.fetch()
        checking = false
        guard let m = m else {
            // 没网 / 地址都连不上：不挡用户（缓存里已要求强制更新的除外，见 init）
            if manual { showToast(L("检查失败，请稍后再试")) }
            return
        }
        if let d = try? JSONEncoder().encode(m) { UserDefaults.standard.set(d, forKey: "updCache") }
        apply(m, manual: manual)
    }

    private func apply(_ m: UpdateManifest, manual: Bool) {
        let cur = Self.currentBuild
        if m.forced(for: cur) {
            available = nil
            blocking = m
            return
        }
        blocking = nil
        if m.build > cur {
            if manual || (autoCheck && m.build != skippedBuild && m.build != laterBuild) {
                available = m
            }
        } else {
            available = nil
            if manual { showToast(LF("已是最新版本 (v%@)", Self.currentVersion)) }
        }
    }

    /// 稍后：这次打开不再提醒，下次启动再说
    func later() {
        if let m = available { laterBuild = m.build }
        available = nil
    }

    /// 跳过此版本
    func skip() {
        if let m = available { UserDefaults.standard.set(m.build, forKey: "updSkip") }
        available = nil
    }

    func showToast(_ t: String) {
        let id = UUID()
        toastID = id
        toast = t
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self = self, self.toastID == id else { return }
            self.toast = nil
        }
    }

    // MARK: 下载清单：几个地址一起请求，第一个成功后再等最多 3 秒，取版本号最高的那份
    // （jsDelivr 可能缓存旧版，raw 带时间戳不走缓存，但国内不一定连得上）

    nonisolated static func fetch() async -> UpdateManifest? {
        let t = Int(Date().timeIntervalSince1970)
        let urls = [
            "https://cdn.jsdelivr.net/gh/Annie-Vv/NPTV@main/docs/version.json",
            "https://fastly.jsdelivr.net/gh/Annie-Vv/NPTV@main/docs/version.json",
            "https://raw.githubusercontent.com/Annie-Vv/NPTV/main/docs/version.json?t=\(t)"
        ]
        return await withTaskGroup(of: UpdFetch.self) { g in
            for (i, s) in urls.enumerated() {
                g.addTask {
                    let m = await Self.one(s, delay: i)
                    return UpdFetch.got(m)
                }
            }
            var pending = urls.count
            var best: UpdateManifest?
            var timerStarted = false
            while let r = await g.next() {
                switch r {
                case .got(let m):
                    pending -= 1
                    if let m = m, m.build > 0 {
                        if best == nil || m.build > (best?.build ?? 0) { best = m }
                        if !timerStarted {
                            timerStarted = true
                            g.addTask {
                                try? await Task.sleep(nanoseconds: 3_000_000_000)
                                return UpdFetch.deadline
                            }
                        }
                    }
                    if pending == 0 {
                        g.cancelAll()
                        return best
                    }
                case .deadline:
                    g.cancelAll()
                    return best
                }
            }
            return best
        }
    }

    private nonisolated static func one(_ s: String, delay: Int) async -> UpdateManifest? {
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 150_000_000) }
        guard let u = URL(string: s) else { return nil }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue("NPTV", forHTTPHeaderField: "User-Agent")
        guard let res = try? await URLSession.shared.data(for: req) else { return nil }
        if let h = res.1 as? HTTPURLResponse, h.statusCode != 200 { return nil }
        return try? JSONDecoder().decode(UpdateManifest.self, from: res.0)
    }
}

// MARK: - 界面

/// 放在根视图上：强制更新全屏页 / 普通更新弹窗 / 提示条
struct UpdateLayer: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        ZStack {
            if let m = updater.blocking {
                ForceUpdateView(manifest: m)
                    .transition(.opacity)
                    .zIndex(3)
            } else if let m = updater.available {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .onTapGesture { }
                    .transition(.opacity)
                    .zIndex(1)
                UpdatePopup(manifest: m)
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
                    .zIndex(2)
            }
            if let t = updater.toast {
                VStack {
                    Spacer()
                    Text(t)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .liquidGlass(shape: .capsule, opacity: 0.6)
                        .padding(.bottom, 110)
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(4)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: updater.available)
        .animation(.easeInOut(duration: 0.3), value: updater.blocking)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: updater.toast)
    }
}

private let nptvGradient = LinearGradient(colors: [Color(red: 1, green: 0.27, blue: 0.38), Color(red: 0.55, green: 0.35, blue: 1)],
                                          startPoint: .leading, endPoint: .trailing)

/// 主屏图标（拿不到就用系统图标代替）
struct AppIconView: View {
    var size: CGFloat = 84

    private static let icon: UIImage? = {
        if let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let name = files.last,
           let img = UIImage(named: name) {
            return img
        }
        return UIImage(named: "AppIcon")
    }()

    var body: some View {
        Group {
            if let i = Self.icon {
                Image(uiImage: i).resizable().scaledToFill()
            } else {
                ZStack {
                    nptvGradient
                    Image(systemName: "play.tv.fill").font(.system(size: size * 0.42, weight: .bold)).foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
    }
}

/// 更新说明：短的直接显示，长的可以滚动
private struct NotesView: View {
    let text: String
    var maxHeight: CGFloat

    var body: some View {
        let t = Text(text)
            .font(.subheadline)
            .foregroundColor(.primary.opacity(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        if text.components(separatedBy: "\n").count > 7 || text.count > 260 {
            ScrollView { t }.frame(maxHeight: maxHeight)
        } else {
            t
        }
    }
}

private struct PrimaryButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(Capsule().fill(nptvGradient))
        }
        .buttonStyle(PressStyle())
    }
}

/// 普通更新弹窗：立即更新 / 稍后 / 跳过此版本
struct UpdatePopup: View {
    let manifest: UpdateManifest
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 14) {
            AppIconView(size: 64)
            Text(LF("发现新版本 v%@", manifest.version))
                .font(.title3.weight(.bold))
                .foregroundColor(.primary)
                .multilineTextAlignment(.center)
            Text(LF("当前版本 v%@", Updater.currentVersion) + (manifest.date.isEmpty ? "" : " · " + manifest.date))
                .font(.caption)
                .foregroundColor(.secondary)
            if !manifest.notes.isEmpty {
                NotesView(text: manifest.notes, maxHeight: 220)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)))
            }
            PrimaryButton(title: L("立即更新")) {
                openURL(manifest.link)
                Updater.shared.later()
            }
            HStack(spacing: 10) {
                Button(L("稍后")) { Updater.shared.later() }
                    .frame(maxWidth: .infinity)
                if !manifest.force {
                    Button(L("跳过此版本")) { Updater.shared.skip() }
                        .frame(maxWidth: .infinity)
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundColor(.secondary)
            .padding(.top, 2)
        }
        .padding(22)
        .frame(maxWidth: 360)
        .background(RoundedRectangle(cornerRadius: 26, style: .continuous).fill(Color(UIColor.systemBackground).opacity(0.72)))
        .liquidGlass(shape: .roundedRect(cornerRadius: 26), opacity: 0.6)
        .padding(.horizontal, 26)
    }
}

/// 强制更新：盖住整个 App，只有“立即更新”
struct ForceUpdateView: View {
    let manifest: UpdateManifest
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground).ignoresSafeArea()
            AppBackground()
            VStack(spacing: 18) {
                Spacer(minLength: 40)
                AppIconView(size: 96)
                Text(LF("需要更新到 v%@ 才能继续使用", manifest.version))
                    .font(.title2.weight(.bold))
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.center)
                Text(LF("当前版本 v%@", Updater.currentVersion))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                if !manifest.notes.isEmpty {
                    NotesView(text: manifest.notes, maxHeight: 260)
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(UIColor.systemBackground).opacity(0.5)))
                        .liquidGlass(shape: .roundedRect(cornerRadius: 18), opacity: 0.55)
                }
                Spacer(minLength: 20)
                PrimaryButton(title: L("立即更新")) { openURL(manifest.link) }
                Text(L("安装新版本后重新打开 NPTV 即可继续使用"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 24)
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: 520)
        }
        .contentShape(Rectangle())
    }
}

/// 设置 › 关于：检查更新 + 自动检查开关
struct UpdateSettingsRows: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Button {
            Task { await Updater.shared.check(manual: true) }
        } label: {
            HStack {
                Label(L("检查更新"), systemImage: "arrow.down.circle")
                Spacer()
                if updater.checking { ProgressView() }
            }
        }
        .disabled(updater.checking)
        Toggle(L("自动检查更新"), isOn: $updater.autoCheck)
    }
}
