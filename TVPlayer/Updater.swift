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
    /// 1.8.5 起：安装包直链（App 内下载用），可选
    var ipa: String?
    /// 安装包字节数，可选
    var size: Int64?
    /// 安装包 sha256（小写十六进制），可选
    var sha256: String?
    /// 额外的下载加速前缀，可选
    var mirrors: [String]?
    /// 2.5.0 起：发布序号（CI 写发布时的 Unix 秒数），单调递增；回滚到低 build 时 seq 照样变大。
    /// 多个通道比新旧时先比 seq，旧清单没有这个字段时为 0，再按 build 比。
    var seq: Int
    /// 2.5.0 起：回滚清单。为 true 且 force 时，装着比它更高 build（被撤回版本）的设备也会被挡住，
    /// 要求装回这个版本；不写或 false 时行为和以前一样（只挡比它低的 build）。
    var rollback: Bool

    enum CodingKeys: String, CodingKey { case version, build, minBuild, force, notes, url, date, ipa, size, sha256, mirrors, seq, rollback }

    static let defaultURL = "https://github.com/Annie-Vv/NPTV/releases/latest"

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
        ipa = (try? c.decodeIfPresent(String.self, forKey: .ipa)) ?? nil
        if let n = try? c.decode(Int64.self, forKey: .size) {
            size = n
        } else if let t = try? c.decode(String.self, forKey: .size), let n = Int64(t) {
            size = n
        } else {
            size = nil
        }
        sha256 = (try? c.decodeIfPresent(String.self, forKey: .sha256)) ?? nil
        mirrors = (try? c.decodeIfPresent([String].self, forKey: .mirrors)) ?? nil
        seq = Self.int(c, .seq)
        rollback = (try? c.decode(Bool.self, forKey: .rollback)) ?? false
    }

    private static func int(_ c: KeyedDecodingContainer<CodingKeys>, _ k: CodingKeys) -> Int {
        if let i = try? c.decode(Int.self, forKey: k) { return i }
        if let s = try? c.decode(String.self, forKey: k), let i = Int(s) { return i }
        return 0
    }

    /// 这个版本对当前安装是不是强制更新
    func forced(for current: Int) -> Bool {
        if isRollback(for: current) { return force }
        guard build > current else { return false }
        return current < minBuild || force
    }

    /// 回滚清单且当前装的是被撤回的更高 build
    func isRollback(for current: Int) -> Bool {
        rollback && build > 0 && current > build
    }

    /// 对当前安装来说这份清单是不是“有可装的版本”（更高 build，或回滚目标）
    func offersUpdate(for current: Int) -> Bool {
        build > current || isRollback(for: current)
    }

    /// 两份清单谁更新：先比发布序号 seq，seq 相同（都是旧清单 = 0）再比 build
    func isNewer(than o: UpdateManifest) -> Bool {
        if seq != o.seq { return seq > o.seq }
        return build > o.build
    }

    var link: URL {
        URL(string: url) ?? URL(string: Self.defaultURL)!
    }

    /// App 内下载用的安装包地址（清单里没有就是 nil，走老办法打开网页）
    var ipaURL: URL? {
        guard let s = ipa?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty,
              let u = URL(string: s), let sc = u.scheme?.lowercased(), sc == "https" || sc == "http" else { return nil }
        return u
    }
}

private enum UpdFetch: Sendable {
    case got(UpdateManifest?, raw: Bool)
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
        if m.offersUpdate(for: cur) {
            if manual || (autoCheck && m.build != skippedBuild && m.build != laterBuild) {
                available = m
            }
        } else {
            available = nil
            UpdateDownloader.purgeStale()
            if manual { showToast(LF("已是最新版本 (v%@)", Self.currentVersion)) }
        }
    }

    /// 稍后：这次打开不再提醒，下次启动再说
    func later() {
        UpdateDownloader.shared.cancel()
        if let m = available { laterBuild = m.build }
        available = nil
    }

    /// 跳过此版本
    func skip() {
        UpdateDownloader.shared.cancel()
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

    // MARK: 下载清单（2.5.0 规则，修 Bug 12）
    //
    // 三个通道同时请求：raw.githubusercontent（带时间戳、不走缓存，是仓库里的真实清单）、
    // jsDelivr cdn / fastly（国内快，但 @main 缓存可能落后几个小时）。
    // 1. raw 是权威：raw 只要成功返回，就直接用 raw，不管 CDN 上是不是 build 更高
    //    （CDN 残留的更高 build 可能是已经撤回的版本，不能让它“取最高”胜出）。
    // 2. raw 失败 / 超时（国内常见）才用 CDN：在 CDN 返回的清单里取“最新”的一份 ——
    //    先比 seq（CI 写入的发布时间，回滚也会递增），seq 相同再比 build。
    // 3. 等待：一直等 raw，直到它返回或者从开始算满 6 秒；6 秒时 raw 还没回来就用当时最好的 CDN 结果。
    //    6 秒时一个通道都还没回来，就继续等第一个成功的（每个请求自身 8 秒超时）。
    //    所有通道都结束了（成功或失败）就立即返回，不再空等。
    nonisolated static let rawWait: UInt64 = 6_000_000_000

    nonisolated static func fetch() async -> UpdateManifest? {
        let t = Int(Date().timeIntervalSince1970)
        // 顺序即优先级：raw 第一个发出（不延迟），CDN 稍后
        let urls: [(String, Bool)] = [
            ("https://raw.githubusercontent.com/Annie-Vv/NPTV/main/docs/version.json?t=\(t)", true),
            ("https://cdn.jsdelivr.net/gh/Annie-Vv/NPTV@main/docs/version.json", false),
            ("https://fastly.jsdelivr.net/gh/Annie-Vv/NPTV@main/docs/version.json", false)
        ]
        return await withTaskGroup(of: UpdFetch.self) { g in
            for (i, u) in urls.enumerated() {
                g.addTask {
                    let m = await Self.one(u.0, delay: i)
                    return UpdFetch.got(m, raw: u.1)
                }
            }
            g.addTask {
                try? await Task.sleep(nanoseconds: Self.rawWait)
                return UpdFetch.deadline
            }
            var pending = urls.count
            var best: UpdateManifest?
            var pastDeadline = false
            while let r = await g.next() {
                switch r {
                case .got(let m, let raw):
                    pending -= 1
                    if let m = m, m.build > 0 {
                        if raw {
                            g.cancelAll()
                            return m
                        }
                        if best == nil || m.isNewer(than: best!) { best = m }
                        if pastDeadline {
                            g.cancelAll()
                            return best
                        }
                    }
                    if pending == 0 {
                        g.cancelAll()
                        return best
                    }
                case .deadline:
                    pastDeadline = true
                    if best != nil {
                        g.cancelAll()
                        return best
                    }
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
                        .glassBG(.capsule)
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

/// 立即更新：App 内下载安装包 → 系统分享给签名工具（LCSign：更新工作区 → 签名安装）
/// 清单里没有 ipa 字段时退回老办法（打开发布页）
struct UpdateDownloadPanel: View {
    let manifest: UpdateManifest
    let openLink: () -> Void
    @ObservedObject private var dl = UpdateDownloader.shared

    init(manifest: UpdateManifest, openLink: @escaping () -> Void) {
        self.manifest = manifest
        self.openLink = openLink
    }

    private var mine: Bool { dl.build == manifest.build }

    var body: some View {
        VStack(spacing: 10) {
            if manifest.ipaURL == nil {
                PrimaryButton(title: L("立即更新")) { openLink() }
            } else {
                stateView
                Text(L("下载完成 → 选择 LCSign → 更新工作区 → 签名安装"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L("复制下载链接")) { UpdateDownloader.shared.copyLink(manifest) }
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder private var stateView: some View {
        if !mine {
            PrimaryButton(title: L("立即更新")) { UpdateDownloader.shared.start(manifest) }
        } else {
            switch dl.phase {
            case .idle:
                PrimaryButton(title: L("立即更新")) { UpdateDownloader.shared.start(manifest) }
            case .probing:
                busyRow(L("正在选择最快的下载线路…"))
            case .downloading:
                progressView
            case .verifying:
                busyRow(L("正在校验安装包…"))
            case .done:
                PrimaryButton(title: L("打开分享，选择 LCSign")) { UpdateDownloader.shared.reshare() }
            case .failed:
                failedView
            }
        }
    }

    private func busyRow(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(text)
                .font(.subheadline)
                .foregroundColor(.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 13)
    }

    private var progressView: some View {
        VStack(spacing: 8) {
            ProgressView(value: dl.fraction)
                .tint(Color(red: 1, green: 0.27, blue: 0.38))
            HStack {
                Text(sizeText)
                Spacer()
                Text(speedText)
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.secondary)
            HStack {
                Text(LF("线路：%@", dl.sourceName))
                    .lineLimit(1)
                Spacer()
                Button(L("取消")) { UpdateDownloader.shared.cancel() }
                    .foregroundColor(.secondary)
            }
            .font(.caption)
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var failedView: some View {
        VStack(spacing: 8) {
            Text(dl.message.isEmpty ? L("下载失败，请检查网络后重试") : L(dl.message))
                .font(.footnote)
                .foregroundColor(.red)
                .multilineTextAlignment(.center)
            PrimaryButton(title: L("重试")) { UpdateDownloader.shared.start(manifest) }
            Button(L("在浏览器中下载")) { openLink() }
                .font(.footnote.weight(.medium))
                .foregroundColor(.secondary)
        }
    }

    private var sizeText: String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        let t = dl.total > 0 ? dl.total : (manifest.size ?? 0)
        let pct = Int((dl.fraction * 100).rounded())
        if t > 0 {
            return "\(pct)% · " + f.string(fromByteCount: dl.received) + " / " + f.string(fromByteCount: t)
        }
        return f.string(fromByteCount: dl.received)
    }

    private var speedText: String {
        guard dl.speed > 0 else { return "" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: Int64(dl.speed)) + "/s"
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
            UpdateDownloadPanel(manifest: manifest) {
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
        .background(RoundedRectangle(cornerRadius: 26, style: .continuous).fill(Color(UIColor.systemBackground).opacity(0.4)))
        .glassBG(.roundedRect(cornerRadius: 26))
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
                        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(UIColor.systemBackground).opacity(0.25)))
                        .glassBG(.roundedRect(cornerRadius: 18))
                }
                Spacer(minLength: 20)
                UpdateDownloadPanel(manifest: manifest) { openURL(manifest.link) }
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
