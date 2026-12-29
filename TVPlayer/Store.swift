import Foundation
import SwiftUI

@MainActor
final class Store: ObservableObject {
    /// 卫视等非央视频道的补充节目单

    @Published var subscriptions: [Subscription] = [] { didSet { save() } }
    @Published var currentSubID: UUID? { didSet { save() } }
    @Published var channels: [Channel] = []
    @Published var groups: [String] = []
    @Published var epg: [String: [Programme]] = [:]
    @Published var favorites: [String] = [] { didSet { save() } }
    @Published var recents: [String] = [] { didSet { save() } }
    @Published var loading = false
    @Published var error: String?
    /// 记住每个频道上次能播的线路序号
    @Published var lastRefresh: Date?
    @Published var preferredLine: [String: Int] = [:] { didSet { save() } }

    // 播放手势 / 画面 / 预览图设置
    @Published var leftAction: SwipeAction = .brightness { didSet { save() } }
    @Published var midAction: SwipeAction = .zap { didSet { save() } }
    @Published var rightAction: SwipeAction = .volume { didSet { save() } }
    @Published var reverseZap = false { didSet { save() } }
    @Published var fitMode: FitMode = .fit { didSet { save() } }
    @Published var previews = true { didSet { save(); Thumbs.shared.enabled = previews } }
    @Published var previewsWifiOnly = true { didSet { save(); Thumbs.shared.wifiOnly = previewsWifiOnly } }
    @Published var appearance: Appearance = .system { didSet { save() } }
    // 画面增强：总开关、功能保持
    /// 2.3.2：画面增强（超分 / 补帧）整体移除，永远关闭
    @Published var enhanceOn = false { didSet { if enhanceOn { enhanceOn = false } } }
    @Published var enhanceKeep = false { didSet { save() } }
    /// 最近播放的画面信息（设置页显示，不保存）
    @Published var nowVideo: VideoInfo?
    @Published var liveActivity = true { didSet { save(); if !liveActivity { LiveNow.end() } } }
    /// 切到后台 / 锁屏后继续播放声音
    @Published var backgroundPlay = true { didSet { save() } }
    /// 播放内核：自动（HLS 用系统内核，其他用 VLC）/ VLC / 系统
    @Published var kernel: PlayKernel = .auto { didSet { save() } }
    /// VLC 内核用硬件解码（H.264 / H.265 VideoToolbox）
    @Published var hwDecode = true { didSet { save() } }
    /// 回到桌面时自动画中画（需要 VLC 一直交出画面，稍微多耗电，默认关）
    @Published var autoPiP = false { didSet { save() } }
    /// 全局画面比例
    @Published var aspect: AspectMode = .auto { didSet { save() } }
    /// 全局分辨率上限
    @Published var maxRes: MaxRes = .auto { didSet { save() } }
    /// 自建分组：顺序 + 每组的频道名
    @Published var myGroups: [String] = [] { didSet { save() } }
    @Published var myGroupChannels: [String: [String]] = [:] { didSet { save() } }
    /// 界面语言（"" = 跟随系统）
    @Published var language = "" { didSet { L10n.apply(language); save() } }

    private let ud = UserDefaults.standard
    private var loaded = false

    init() {
        // 新装默认没有订阅，需要自己在「配置」里添加。
        if let d = ud.data(forKey: "subs"), let s = try? JSONDecoder().decode([Subscription].self, from: d) {
            subscriptions = s
        } else {
            subscriptions = []
        }
        if let s = ud.string(forKey: "cur"), let id = UUID(uuidString: s) { currentSubID = id }
        if currentSubID == nil || !subscriptions.contains(where: { $0.id == currentSubID }) {
            currentSubID = subscriptions.first?.id
        }
        favorites = ud.stringArray(forKey: "fav") ?? []
        recents = ud.stringArray(forKey: "recent") ?? []
        preferredLine = (ud.dictionary(forKey: "pref") as? [String: Int]) ?? [:]
        leftAction = SwipeAction(rawValue: ud.string(forKey: "gL") ?? "") ?? .brightness
        midAction = SwipeAction(rawValue: ud.string(forKey: "gM") ?? "") ?? .zap
        rightAction = SwipeAction(rawValue: ud.string(forKey: "gR") ?? "") ?? .volume
        reverseZap = ud.bool(forKey: "gRev")
        fitMode = FitMode.load(ud.string(forKey: "fit"))
        // 1.9.3：用户要求全局适配屏幕但绝不裁掉原画面（填充会切掉上下的字幕）。升级时一次性改成“适应”：
        // 画面按原比例放到最大、完整显示，只在比例和屏幕不同的方向留最小的黑边。之后仍可在设置里手动改
        if !ud.bool(forKey: "fitFit193") { ud.set(true, forKey: "fitFit193"); ud.set(true, forKey: "fitFill192"); ud.set(FitMode.fit.rawValue, forKey: "fit"); fitMode = .fit }
        previews = ud.object(forKey: "pv") as? Bool ?? true
        previewsWifiOnly = ud.object(forKey: "pvWifi") as? Bool ?? true
        appearance = Appearance(rawValue: ud.string(forKey: "look") ?? "") ?? .system
        liveActivity = ud.object(forKey: "live") as? Bool ?? true
        enhanceOn = false
        enhanceKeep = ud.bool(forKey: "enhKeep")
        backgroundPlay = ud.object(forKey: "bgPlay") as? Bool ?? true
        language = ud.string(forKey: "lang") ?? ""
        kernel = PlayKernel(rawValue: ud.string(forKey: "kernel") ?? "") ?? .auto
        hwDecode = ud.object(forKey: "hwDec") as? Bool ?? true
        autoPiP = ud.object(forKey: "autoPiP2") as? Bool ?? false
        aspect = AspectMode(rawValue: ud.string(forKey: "aspect") ?? "") ?? .auto
        maxRes = MaxRes(rawValue: ud.string(forKey: "maxRes") ?? "") ?? .auto
        myGroups = ud.stringArray(forKey: "myGroups") ?? []
        myGroupChannels = (ud.dictionary(forKey: "myGroupCh") as? [String: [String]]) ?? [:]
        L10n.apply(language)
        Thumbs.shared.enabled = previews
        Thumbs.shared.wifiOnly = previewsWifiOnly
        loaded = true
        // 先用上次缓存，打开就能看
        if currentSubID != nil, let cached = try? String(contentsOf: cacheFile("m3u"), encoding: .utf8) { apply(cached) }
        // 节目单比较大，放到后台解析，不卡启动
        if let d = try? Data(contentsOf: cacheFile("epg")) {
            Task { [weak self] in
                let e = await Task.detached(priority: .userInitiated) { EPGParser.parse(d) }.value
                if let self = self, self.epg.isEmpty { self.epg = e }
            }
        }
    }

    var currentSub: Subscription? { subscriptions.first { $0.id == currentSubID } }

    private func save() {
        guard loaded else { return }
        if let d = try? JSONEncoder().encode(subscriptions) { ud.set(d, forKey: "subs") }
        ud.set(currentSubID?.uuidString, forKey: "cur")
        ud.set(favorites, forKey: "fav")
        ud.set(recents, forKey: "recent")
        ud.set(preferredLine, forKey: "pref")
        ud.set(appearance.rawValue, forKey: "look")
        ud.set(liveActivity, forKey: "live")
        ud.set(enhanceOn, forKey: "enhOn")
        ud.set(enhanceKeep, forKey: "enhKeep")
        ud.set(backgroundPlay, forKey: "bgPlay")
        ud.set(language, forKey: "lang")
        ud.set(kernel.rawValue, forKey: "kernel")
        ud.set(hwDecode, forKey: "hwDec")
        ud.set(autoPiP, forKey: "autoPiP2")
        ud.set(aspect.rawValue, forKey: "aspect")
        ud.set(maxRes.rawValue, forKey: "maxRes")
        ud.set(myGroups, forKey: "myGroups")
        ud.set(myGroupChannels, forKey: "myGroupCh")
        ud.set(leftAction.rawValue, forKey: "gL")
        ud.set(midAction.rawValue, forKey: "gM")
        ud.set(rightAction.rawValue, forKey: "gR")
        ud.set(reverseZap, forKey: "gRev")
        ud.set(fitMode.rawValue, forKey: "fit")
        ud.set(previews, forKey: "pv")
        ud.set(previewsWifiOnly, forKey: "pvWifi")
    }

    private func cacheFile(_ kind: String) -> URL {
        cacheFile(id: currentSubID, kind: kind)
    }

    private func cacheFile(id: UUID?, kind: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("\(id?.uuidString ?? "x").\(kind)")
    }

    /// GitHub 上的文件在国内经常连不上：同一个文件同时走多个镜像，谁先拿到用谁
    static func mirrors(_ s: String) -> [String] {
        var o = "", r = "", b = "", path = ""
        if let m = s.range(of: #"^https?://raw\.githubusercontent\.com/([^/]+)/([^/]+)/(?:refs/heads/)?([^/]+)/(.+)$"#, options: .regularExpression) {
            let parts = s[m].replacingOccurrences(of: "refs/heads/", with: "").components(separatedBy: "/")
            o = parts[3]; r = parts[4]; b = parts[5]; path = parts[6...].joined(separator: "/")
        } else if let m = s.range(of: #"^https?://[a-z]+\.jsdelivr\.net/gh/([^/]+)/([^@/]+)@([^/]+)/(.+)$"#, options: .regularExpression) {
            let parts = s[m].components(separatedBy: "/")
            o = parts[4]
            let rb = parts[5].components(separatedBy: "@")
            r = rb[0]; b = rb.count > 1 ? rb[1] : "main"
            path = parts[6...].joined(separator: "/")
        } else {
            return [s]
        }
        let raw = "https://raw.githubusercontent.com/\(o)/\(r)/\(b)/\(path)"
        var list = ["cdn", "fastly", "gcore", "testingcf"].map { "https://\($0).jsdelivr.net/gh/\(o)/\(r)@\(b)/\(path)" }
        list.append("https://gh-proxy.com/" + raw)
        list.append(raw)
        if !list.contains(s) { list.insert(s, at: 0) }
        return list
    }

    private nonisolated static func fetchOne(_ s: String, timeout: TimeInterval) async throws -> Data {
        guard let u = URL(string: s) else { throw URLError(.badURL) }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("Mozilla/5.0 (iPhone) TVPlayer", forHTTPHeaderField: "User-Agent")
        let (d, r) = try await URLSession.shared.data(for: req)
        if let h = r as? HTTPURLResponse, h.statusCode != 200 { throw URLError(.badServerResponse) }
        return d
    }

    /// 多个地址一起请求，第一个合格的结果胜出，其他的取消
    private nonisolated static func race(_ urls: [String], timeout: TimeInterval, valid: @escaping @Sendable (Data) -> Bool) async -> (Data?, URLError.Code?) {
        await withTaskGroup(of: (Data?, URLError.Code?).self) { g in
            for (i, u) in urls.enumerated() {
                g.addTask {
                    if i > 0 { try? await Task.sleep(nanoseconds: UInt64(i) * 150_000_000) }   // 稍微错开，首选地址优先
                    do {
                        let d = try await fetchOne(u, timeout: timeout)
                        return valid(d) ? (d, nil) : (nil, .cannotParseResponse)
                    } catch let e as URLError {
                        return (nil, e.code)
                    } catch {
                        return (nil, .unknown)
                    }
                }
            }
            var last: URLError.Code?
            for await (d, e) in g {
                if let d = d { g.cancelAll(); return (d, nil) }
                if e != .cancelled { last = e }
            }
            return (nil, last)
        }
    }

    private var reloadTask: Task<Void, Never>?

    /// 刷新频道和节目单。放在独立任务里跑：下拉刷新的手势结束、界面重绘都不会把请求取消掉
    func reload() async {
        if let t = reloadTask { await t.value; return }
        let t = Task { await self.doReload() }
        reloadTask = t
        await t.value
        reloadTask = nil
    }

    private func doReload() async {
        guard let sub = currentSub else {
            // 还没有订阅：清空，不提示错误
            error = nil
            channels = []
            groups = []
            epg = [:]
            return
        }
        loading = true
        error = nil
        defer { loading = false }
        var urls = Self.mirrors(sub.url)
        let (data, err) = await Self.race(urls, timeout: 12) { d in
            String(data: d.prefix(4096), encoding: .utf8)?.contains("#EXTM3U") == true
                || (String(data: d, encoding: .utf8)?.contains("http") ?? false)
        }
        guard let d = data, let t = String(data: d, encoding: .utf8) else {
            let why: String
            switch err {
            case .notConnectedToInternet: why = L("手机没有网络")
            case .networkConnectionLost: why = L("网络连接中断")
            case .timedOut: why = L("连接超时")
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed: why = L("订阅服务器连不上")
            default: why = L("网络不稳定")
            }
            error = channels.isEmpty ? LF("订阅加载失败（%@），下拉重试", why) : LF("刷新失败（%@），正在使用上次的频道列表", why)
            return
        }
        lastRefresh = Date()
        try? t.write(to: cacheFile("m3u"), atomically: true, encoding: .utf8)
        guard let epgURL = apply(t), !epgURL.isEmpty else { return }
        let (ed, _) = await Self.race(Self.mirrors(epgURL), timeout: 30) { d in
            String(data: d.prefix(2048), encoding: .utf8)?.contains("<tv") == true
        }
        if let ed = ed {
            try? ed.write(to: cacheFile("epg"))
            let parsed = await Task.detached(priority: .utility) { EPGParser.parse(ed) }.value
            if !parsed.isEmpty { epg = parsed }
        }
    }

    @discardableResult
    private func apply(_ text: String) -> String? {
        let r = M3UParser.parse(text)
        channels = r.channels
        var g: [String] = []
        for c in r.channels where !g.contains(c.group) { g.append(c.group) }
        groups = g
        return r.epgURL
    }

    // MARK: 缓存（频道列表 / 节目单）

    private nonisolated static var cacheDir: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0] }

    /// 所有订阅缓存的频道列表和节目单文件
    nonisolated static func listCacheFiles() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return items.filter { ["m3u", "epg"].contains($0.pathExtension) }
    }

    nonisolated static func listCacheSize() -> Int64 { CacheSize.of(listCacheFiles()) }

    /// 删掉缓存的频道列表和节目单（当前已加载的频道不受影响，下次刷新会重新下载）
    nonisolated static func clearListCache() {
        for f in listCacheFiles() { try? FileManager.default.removeItem(at: f) }
    }

    /// 添加订阅：名称留空时用网址的域名；如果还没有正在用的订阅，直接切过去并加载
    func addSubscription(name: String, url: String) {
        let u = CMSAPI.normalize(url)
        guard u.hasPrefix("http") else { return }
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { n = URL(string: u)?.host ?? LF("订阅 %@", "\(subscriptions.count + 1)") }
        let sub = Subscription(name: n, url: u)
        subscriptions.append(sub)
        if currentSub == nil { Task { await self.select(sub) } }
    }

    /// 删除订阅；删掉正在用的就切到下一个，全删了就清空频道
    func removeSubscriptions(at idx: IndexSet) {
        removeSubscriptions(ids: Set(idx.map { subscriptions[$0].id }))
    }

    /// 多选删除订阅：清掉被删订阅的频道 / 节目单缓存
    func removeSubscriptions(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            for kind in ["m3u", "epg"] {
                try? FileManager.default.removeItem(at: cacheFile(id: id, kind: kind))
            }
        }
        subscriptions.removeAll { ids.contains($0.id) }
        if !subscriptions.contains(where: { $0.id == currentSubID }) {
            currentSubID = subscriptions.first?.id
            channels = []
            groups = []
            epg = [:]
            error = nil
            if let s = currentSub { Task { await self.select(s) } }
        }
    }

    func select(_ sub: Subscription) async {
        currentSubID = sub.id
        channels = []
        groups = []
        epg = [:]
        if let cached = try? String(contentsOf: cacheFile("m3u"), encoding: .utf8) { apply(cached) }
        await reload()
    }

    // MARK: 收藏 / 最近

    func isFav(_ c: Channel) -> Bool { favorites.contains(c.name) }
    func toggleFav(_ c: Channel) {
        if let i = favorites.firstIndex(of: c.name) { favorites.remove(at: i) } else { favorites.append(c.name) }
    }
    func markRecent(_ c: Channel) {
        recents.removeAll { $0 == c.name }
        recents.insert(c.name, at: 0)
        if recents.count > 20 { recents.removeLast(recents.count - 20) }
    }
    func channel(named n: String) -> Channel? { channels.first { $0.name == n } }

    // MARK: 自建分组

    func createGroup(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        if !myGroups.contains(n) { myGroups.append(n); myGroupChannels[n] = myGroupChannels[n] ?? [] }
        return n
    }
    func deleteGroup(_ name: String) {
        myGroups.removeAll { $0 == name }
        myGroupChannels[name] = nil
    }
    func renameGroup(_ old: String, to new: String) {
        let n = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != old, !myGroups.contains(n), let i = myGroups.firstIndex(of: old) else { return }
        myGroupChannels[n] = myGroupChannels[old] ?? []
        myGroupChannels[old] = nil
        myGroups[i] = n
    }
    func moveGroups(from: IndexSet, to: Int) { myGroups.move(fromOffsets: from, toOffset: to) }
    func inGroup(_ c: Channel, _ g: String) -> Bool { myGroupChannels[g]?.contains(c.name) ?? false }
    func toggle(_ c: Channel, inGroup g: String) {
        var list = myGroupChannels[g] ?? []
        if let i = list.firstIndex(of: c.name) { list.remove(at: i) } else { list.append(c.name) }
        myGroupChannels[g] = list
    }
    func channels(inMyGroup g: String) -> [Channel] { (myGroupChannels[g] ?? []).compactMap { channel(named: $0) } }

    /// 分组标签：全部 / 收藏 / 最近 / 自建分组（"my:" 前缀）/ 订阅里的分组
    var groupTabs: [String] {
        var t = ["全部"]
        if !favorites.isEmpty { t.append("收藏") }
        if !recents.isEmpty { t.append("最近") }
        return t + myGroups.map { "my:" + $0 } + groups
    }
    func list(forTab g: String) -> [Channel] {
        switch g {
        case "全部": return channels
        case "收藏": return favorites.compactMap { channel(named: $0) }
        case "最近": return recents.compactMap { channel(named: $0) }
        default:
            if g.hasPrefix("my:") { return channels(inMyGroup: String(g.dropFirst(3))) }
            return channels.filter { $0.group == g }
        }
    }

    // MARK: 节目单

    func programmes(for c: Channel) -> [Programme] {
        epg[c.tvgID] ?? epg[c.name] ?? epg[c.name.replacingOccurrences(of: "-", with: "")] ?? []
    }

    /// 从正在播的节目开始，往后的节目
    func upcoming(_ c: Channel, at d: Date = Date()) -> [Programme] {
        programmes(for: c).filter { $0.stop > d }
    }

    func nowNext(_ c: Channel, at d: Date = Date()) -> (now: Programme?, next: Programme?) {
        let list = programmes(for: c)
        guard let i = list.firstIndex(where: { $0.start <= d && d < $0.stop }) else { return (nil, list.first { $0.start > d }) }
        return (list[i], i + 1 < list.count ? list[i + 1] : nil)
    }
}

/// 计算文件 / 文件夹大小
enum CacheSize {
    static func of(_ files: [URL]) -> Int64 {
        var total: Int64 = 0
        for f in files {
            if let n = try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize { total += Int64(n) }
        }
        return total
    }

    static func folder(_ dir: URL) -> Int64 {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return of(items)
    }

    static func clear(_ dir: URL) {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in items { try? FileManager.default.removeItem(at: f) }
    }

    static func text(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return bytes <= 0 ? "0 KB" : f.string(fromByteCount: bytes)
    }
}
