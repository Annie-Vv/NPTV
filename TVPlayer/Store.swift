import Foundation
import SwiftUI

@MainActor
final class Store: ObservableObject {
    /// 卫视等非央视频道的补充节目单

    @Published var subscriptions: [Subscription] = [] { didSet { save() } }
    @Published var currentSubID: UUID? { didSet { save() } }
    @Published var channels: [Channel] = []
    @Published var groups: [String] = []
    @Published var epg: [String: [Programme]] = [:] { didSet { epgCache = [:] } }
    @Published var favorites: [String] = [] { didSet { save(); publishWidgetFavorites() } }
    @Published var recents: [String] = [] { didSet { save() } }
    @Published var loading = false
    @Published var error: String?
    /// 记住每个频道上次能播的线路序号
    @Published var lastRefresh: Date?
    @Published var preferredLine: [String: Int] = [:] { didSet { syncPrefURLs(old: oldValue); save() } }
    /// 2.6.0：首选线路对应的地址（坏线沉底重排后用它把首选序号对回来；也存起来，下次启动用）
    private var prefURL: [String: String] = [:]
    /// 2.6.0：订阅里的原始线路顺序（体检结论变化时从这里重新排）
    private var rawOrder: [String: [String]] = [:]
    private var healthDeferred = false

    // 播放手势 / 画面 / 预览图设置
    @Published var leftAction: SwipeAction = .brightness { didSet { save() } }
    @Published var midAction: SwipeAction = .zap { didSet { save() } }
    @Published var rightAction: SwipeAction = .volume { didSet { save() } }
    @Published var reverseZap = false { didSet { save() } }
    @Published var fitMode: FitMode = .fit { didSet { save() } }
    @Published var previews = true { didSet { save(); Thumbs.shared.enabled = previews } }
    @Published var previewsWifiOnly = true { didSet { save(); Thumbs.shared.wifiOnly = previewsWifiOnly } }
    @Published var appearance: Appearance = .system { didSet { save() } }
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
    /// 2.5.0：隐藏的分组（首页 / 搜索 / 换台列表都不显示）
    @Published var hiddenGroups: [String] = [] { didSet { save() } }
    /// 2.5.0：家长锁：这些分组要先验证 Face ID / Touch ID / 密码
    @Published var lockedGroups: [String] = [] { didSet { save() } }
    /// 2.5.0：本次已解锁（切到后台自动重新上锁，不保存）
    @Published var parentalUnlocked = false
    /// 2.5.0：线路测速排序结果（频道名 → 线路顺序）。用户手选的首选线路永远排第一
    @Published var lineOrder: [String: [String]] = [:] { didSet { save() } }
    /// 2.6.2：单频道节目单时间微调（频道名 → 分钟，正数 = 往后推）。节目单 / 正在热播 / 搜索 / 回看 / 预约都按偏移后的时间
    @Published var epgOffsets: [String: Int] = [:] { didSet { epgCache = [:]; save() } }
    /// 2.6.2：节目单按类型上色
    @Published var epgGenreColors = true { didSet { save() } }
    /// 2.6.2：音量均衡（换台时各台响度拉平；只调响度）
    @Published var loudNorm = false { didSet { save() } }
    /// 2.5.0：深链 nptv://group 请求首页切到某个分组
    @Published var requestedGroup: String?
    /// 2.5.0：播放器正在用（含画中画）。期间测速排序先记下，关掉播放器后再改线路顺序（换台列表是打开时的快照）
    var playerBusy = false { didSet { if !playerBusy { applyDeferredOrders(); if healthDeferred { healthChanged() } } } }
    private var deferredOrders: [String: (order: [String], pref: String?)] = [:]
    /// 2.5.0：节目单的频道名映射（归一化名 / display-name → 频道 id）
    private var epgNames: [String: String] = [:]
    /// 2.5.0：每个频道找到的节目（已按 tvg-shift 平移），节目单 / 频道变了就清空
    private var epgCache: [String: [Programme]] = [:]

    private let ud = UserDefaults.standard
    private var loaded = false

    init() {
        loadSettings()
        L10n.apply(language)
        Thumbs.shared.enabled = previews
        Thumbs.shared.wifiOnly = previewsWifiOnly
        loaded = true
        LiveHealth.shared.attach(self)
        // 先用上次缓存，打开就能看；节目单比较大，放到后台解析，不卡启动
        if let id = currentSubID { loadCached(id) }
        LiveNotificationDelegate.install()
    }

    /// 从 UserDefaults 读设置（启动、恢复备份时用）
    private func loadSettings() {
        // 新装默认没有订阅，需要自己在「配置」里添加。
        if let d = ud.data(forKey: "subs"), let s = try? JSONDecoder().decode([Subscription].self, from: d) {
            subscriptions = s
        } else {
            subscriptions = []
        }
        currentSubID = nil
        if let s = ud.string(forKey: "cur"), let id = UUID(uuidString: s) { currentSubID = id }
        if currentSubID == nil || !subscriptions.contains(where: { $0.id == currentSubID }) {
            currentSubID = subscriptions.first?.id
        }
        favorites = ud.stringArray(forKey: "fav") ?? []
        recents = ud.stringArray(forKey: "recent") ?? []
        prefURL = (ud.dictionary(forKey: "prefURL26") as? [String: String]) ?? [:]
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
        backgroundPlay = ud.object(forKey: "bgPlay") as? Bool ?? true
        language = ud.string(forKey: "lang") ?? ""
        kernel = PlayKernel(rawValue: ud.string(forKey: "kernel") ?? "") ?? .auto
        hwDecode = ud.object(forKey: "hwDec") as? Bool ?? true
        autoPiP = ud.object(forKey: "autoPiP2") as? Bool ?? false
        aspect = AspectMode(rawValue: ud.string(forKey: "aspect") ?? "") ?? .auto
        maxRes = MaxRes(rawValue: ud.string(forKey: "maxRes") ?? "") ?? .auto
        myGroups = ud.stringArray(forKey: "myGroups") ?? []
        myGroupChannels = (ud.dictionary(forKey: "myGroupCh") as? [String: [String]]) ?? [:]
        hiddenGroups = ud.stringArray(forKey: "hiddenGroups") ?? []
        lockedGroups = ud.stringArray(forKey: "lockedGroups") ?? []
        lineOrder = (ud.dictionary(forKey: "lineOrder") as? [String: [String]]) ?? [:]
        epgOffsets = (ud.dictionary(forKey: EPGOffset.key) as? [String: Int]) ?? [:]
        epgGenreColors = ud.object(forKey: "epgGenre") as? Bool ?? true
        loudNorm = ud.bool(forKey: "loudNorm")
    }

    /// 读某个订阅缓存的频道列表和节目单
    private func loadCached(_ id: UUID) {
        if let d = try? Data(contentsOf: cacheFile(id: id, kind: "m3u")), let t = LiveText.decode(d) {
            apply(t, sub: subscriptions.first { $0.id == id })
        }
        let datas = Self.epgKinds.compactMap { try? Data(contentsOf: cacheFile(id: id, kind: $0)) }
        guard !datas.isEmpty else { return }
        Task { [weak self] in
            let e = await Task.detached(priority: .userInitiated) { Store.parseEPGs(datas) }.value
            guard let self = self, self.currentSubID == id, self.epg.isEmpty, !e.isEmpty else { return }
            self.setEPG(e)
        }
    }

    /// 2.5.0：恢复备份后重新读取全部设置并刷新
    func reloadFromDefaults() {
        reloadTask?.cancel()
        reloadTask = nil
        reloadSubID = nil
        loaded = false
        loadSettings()
        loaded = true
        L10n.apply(language)
        Thumbs.shared.enabled = previews
        Thumbs.shared.wifiOnly = previewsWifiOnly
        channels = []
        groups = []
        epg = [:]
        error = nil
        if let id = currentSubID { loadCached(id) }
        publishWidgetFavorites()
        Task { await self.reload() }
    }

    var currentSub: Subscription? { subscriptions.first { $0.id == currentSubID } }

    private func save() {
        guard loaded else { return }
        if let d = try? JSONEncoder().encode(subscriptions) { ud.set(d, forKey: "subs") }
        ud.set(currentSubID?.uuidString, forKey: "cur")
        ud.set(favorites, forKey: "fav")
        ud.set(recents, forKey: "recent")
        ud.set(preferredLine, forKey: "pref")
        ud.set(prefURL, forKey: "prefURL26")
        ud.set(appearance.rawValue, forKey: "look")
        ud.set(liveActivity, forKey: "live")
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
        ud.set(hiddenGroups, forKey: "hiddenGroups")
        ud.set(lockedGroups, forKey: "lockedGroups")
        ud.set(lineOrder, forKey: "lineOrder")
        ud.set(epgOffsets, forKey: EPGOffset.key)
        ud.set(epgGenreColors, forKey: "epgGenre")
        ud.set(loudNorm, forKey: "loudNorm")
    }

    /// 2.5.0：备份时要带上的 UserDefaults 键（直播 + 影视 + 通用设置；不含更新缓存和中转 token）
    nonisolated static let backupKeys = ["subs", "cur", "fav", "recent", "pref", "look", "live", "enhKeep", "bgPlay", "lang", "kernel",
                             "hwDec", "autoPiP2", "aspect", "maxRes", "myGroups", "myGroupCh", "gL", "gM", "gR", "gRev",
                             "fit", "fitFit193", "fitFill192", "pv", "pvWifi", "hiddenGroups", "lockedGroups", "lineOrder",
                             "liveReminders", "orientation", "updAuto",
                             "epgOffsetMin", "epgGenre", "loudNorm", "liveSearchHist", "timeshiftLocal", "playerLockBtn",
                             "kbdEnabled", "wpBlur", "wpDim", "wpOn"]

    private func cacheFile(id: UUID?, kind: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("\(id?.uuidString ?? "x").\(kind)")
    }

    /// 节目单缓存文件（最多 5 个地址：uuid.epg、uuid.1.epg …）
    nonisolated static let epgKinds = ["epg", "1.epg", "2.epg", "3.epg", "4.epg"]

    /// GitHub 上的文件在国内经常连不上：同一个文件同时走多个镜像，谁先拿到用谁
    nonisolated static func mirrors(_ s: String) -> [String] {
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

    /// 2.5.0：从“文件”导入的直播源放在这里（Documents/LiveImports）
    nonisolated static var importsDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("LiveImports")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// file:// 订阅对应的本地文件。重装 / 更新后 App 容器路径会变，按文件名到 LiveImports 里再找一次
    nonisolated static func localFile(_ s: String) -> URL? {
        guard let u = URL(string: s), u.isFileURL else { return nil }
        if FileManager.default.fileExists(atPath: u.path) { return u }
        let alt = importsDir.appendingPathComponent(u.lastPathComponent)
        return FileManager.default.fileExists(atPath: alt.path) ? alt : nil
    }

    private nonisolated static func fetchOne(_ s: String, timeout: TimeInterval, headers: [String: String] = [:]) async throws -> Data {
        if s.lowercased().hasPrefix("file://") {
            guard let f = localFile(s) else { throw URLError(.fileDoesNotExist) }
            return try Data(contentsOf: f)
        }
        guard let u = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s) else { throw URLError(.badURL) }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("Mozilla/5.0 (iPhone) TVPlayer", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers where !v.isEmpty { req.setValue(v, forHTTPHeaderField: k) }
        let (d, r) = try await URLSession.shared.data(for: req)
        if let h = r as? HTTPURLResponse, h.statusCode != 200 { throw URLError(.badServerResponse) }
        return d
    }

    /// 多个地址一起请求，第一个合格的结果胜出，其他的取消
    private nonisolated static func race(_ urls: [String], timeout: TimeInterval, headers: [String: String] = [:],
                                         valid: @escaping @Sendable (Data) -> Bool) async -> (Data?, URLError.Code?) {
        await withTaskGroup(of: (Data?, URLError.Code?).self) { g in
            for (i, u) in urls.enumerated() {
                g.addTask {
                    if i > 0 { try? await Task.sleep(nanoseconds: UInt64(i) * 150_000_000) }   // 稍微错开，首选地址优先
                    do {
                        let d = try await fetchOne(u, timeout: timeout, headers: headers)
                        return valid(d) ? (d, nil) : (nil, .cannotParseResponse)
                    } catch let e as URLError {
                        return (nil, e.code)
                    } catch {
                        return (nil, .unknown)
                    }
                }
            }
            var last: URLError.Code?
            var invalid = false
            for await (d, e) in g {
                if let d = d { g.cancelAll(); return (d, nil) }
                if e == .cannotParseResponse { invalid = true }
                if e != .cancelled { last = e }
            }
            // 有地址拿到了内容但不是频道列表 / 节目单：优先报这个
            return (nil, invalid ? .cannotParseResponse : last)
        }
    }

    /// 订阅请求头：订阅里设置的 UA / Referer
    private nonisolated static func subHeaders(_ sub: Subscription) -> [String: String] {
        var h: [String: String] = [:]
        let ua = sub.ua.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = sub.referer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ua.isEmpty { h["User-Agent"] = ua }
        if !ref.isEmpty { h["Referer"] = ref }
        return h
    }

    private var reloadTask: Task<Void, Never>?
    /// 在途刷新属于哪个订阅：切换订阅时取消旧任务，旧数据不会再写进新订阅
    private var reloadSubID: UUID?
    private var reloadGen = 0

    /// 刷新频道和节目单。放在独立任务里跑：下拉刷新的手势结束、界面重绘都不会把请求取消掉。
    /// 同一个订阅正在刷新就等它；换了订阅就取消旧的、重新拉新订阅
    func reload() async {
        let sid = currentSubID
        if let t = reloadTask, reloadSubID == sid { await t.value; return }
        reloadTask?.cancel()
        let t = Task { await self.doReload() }
        reloadTask = t
        reloadSubID = sid
        await t.value
        if reloadTask == t { reloadTask = nil; reloadSubID = nil }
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
        let sid = sub.id
        reloadGen += 1
        let gen = reloadGen
        loading = true
        error = nil
        defer { if reloadGen == gen { loading = false } }
        let urls = Self.mirrors(sub.url)
        let (data, err) = await Self.race(urls, timeout: 12, headers: Self.subHeaders(sub)) { d in
            guard let t = LiveText.decode(d) else { return false }
            return LiveText.isChannelList(t)
        }
        // 等待期间切换了订阅 / 被取消：丢掉结果，不动当前频道和缓存
        guard !Task.isCancelled, currentSubID == sid else { return }
        guard let d = data, let t = LiveText.decode(d), LiveText.isChannelList(t) else {
            let why: String
            switch err {
            case .cannotParseResponse:
                error = channels.isEmpty ? L("订阅内容不是频道列表（可能是网页或错误页），请检查订阅地址")
                                         : L("订阅内容不是频道列表，正在使用上次的频道列表")
                return
            case .fileDoesNotExist: why = L("本地文件不存在")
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
        if let i = subscriptions.firstIndex(where: { $0.id == sid }) { subscriptions[i].lastFetched = Date() }
        try? t.write(to: cacheFile(id: sid, kind: "m3u"), atomically: true, encoding: .utf8)
        let epgURLs = apply(t, sub: currentSub)
        await loadEPG(epgURLs, sid: sid)
    }

    /// 下载所有节目单地址（并行），合并后使用；全部失败时保留旧缓存
    private func loadEPG(_ urls: [String], sid: UUID) async {
        let list = Array(urls.prefix(Self.epgKinds.count))
        guard !list.isEmpty else { return }
        let mirrorLists = list.map { Self.mirrors($0) }
        let got: [(Int, Data)] = await withTaskGroup(of: (Int, Data?).self) { g in
            for (i, m) in mirrorLists.enumerated() {
                g.addTask {
                    let (d, _) = await Store.race(m, timeout: 30) { LiveText.looksLikeEPG($0) }
                    return (i, d)
                }
            }
            var out: [(Int, Data)] = []
            for await (i, d) in g { if let d = d { out.append((i, d)) } }
            return out.sorted { $0.0 < $1.0 }
        }
        guard !Task.isCancelled, currentSubID == sid, !got.isEmpty else { return }
        for k in Self.epgKinds { try? FileManager.default.removeItem(at: cacheFile(id: sid, kind: k)) }
        for (n, item) in got.enumerated() { try? item.1.write(to: cacheFile(id: sid, kind: Self.epgKinds[n])) }
        let datas = got.map { $0.1 }
        let parsed = await Task.detached(priority: .utility) { Store.parseEPGs(datas) }.value
        guard currentSubID == sid, !parsed.isEmpty else { return }
        setEPG(parsed)
    }

    /// 解析并合并多份节目单（后台线程）
    nonisolated static func parseEPGs(_ datas: [Data]) -> EPGData {
        var m = EPGData()
        for d in datas { m.merge(EPGParser.parseFull(d)) }
        return m
    }

    private func setEPG(_ d: EPGData) {
        epgNames = d.names
        var logos: [String: String] = [:]
        for (k, id) in d.names { if let icon = d.icons[id] { logos[k] = icon } }
        for (id, icon) in d.icons where logos[id] == nil { logos[id] = icon }
        LiveLogoIndex.shared.set(logos)
        epg = d.programmes
    }

    /// 解析频道列表并应用；返回要下载的节目单地址（订阅里手动填的在前）
    @discardableResult
    private func apply(_ text: String, sub: Subscription?) -> [String] {
        let r = M3UParser.parseFull(text)
        var list = r.channels
        let sh = sub.map { Self.subHeaders($0) } ?? [:]
        if !sh.isEmpty {
            for i in list.indices {
                for u in list[i].urls where StreamProto.isHTTP(u) {
                    var h = list[i].headers[u] ?? [:]
                    for (k, v) in sh where h[k] == nil { h[k] = v }
                    list[i].headers[u] = h
                }
            }
        }
        rawOrder = Dictionary(list.map { ($0.name, $0.urls) }, uniquingKeysWith: { a, _ in a })
        for i in list.indices { list[i].urls = ordered(list[i].name, list[i].urls, keep: prefURL[list[i].name]) }
        channels = list
        fixPrefIndices()
        epgCache = [:]
        var g: [String] = []
        for c in list where !g.contains(c.group) { g.append(c.group) }
        groups = g
        var hm: [String: [String: String]] = [:]
        for c in list { for (u, h) in c.headers { hm[u] = h } }
        Latency.shared.setHeaders(hm)
        publishWidgetFavorites()
        var epgs = sub?.manualEPGs ?? []
        for e in r.epgURLs where !epgs.contains(e) { epgs.append(e) }
        return epgs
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

    // MARK: 订阅

    /// 添加订阅：名称留空时用网址的域名；如果还没有正在用的订阅，直接切过去并加载
    func addSubscription(name: String, url: String) {
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = raw.lowercased().hasPrefix("file://") ? raw : CMSAPI.normalize(raw)
        guard u.lowercased().hasPrefix("http") || u.lowercased().hasPrefix("file://") else { return }
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty {
            if let f = URL(string: u), f.isFileURL { n = f.deletingPathExtension().lastPathComponent }
            else { n = URL(string: u)?.host ?? LF("订阅 %@", "\(subscriptions.count + 1)") }
        }
        if let existing = subscriptions.first(where: { $0.url == u }) {
            // 同一个地址已经有了：直接切过去
            if existing.id != currentSubID { Task { await self.select(existing) } }
            return
        }
        let sub = Subscription(name: n, url: u)
        subscriptions.append(sub)
        if currentSub == nil { Task { await self.select(sub) } }
    }

    /// 2.5.0：修改订阅（名称 / 地址 / UA / Referer / 节目单 / 自动刷新）。改的是正在用的订阅就重新加载
    func updateSubscription(_ s: Subscription) {
        guard let i = subscriptions.firstIndex(where: { $0.id == s.id }) else { return }
        let old = subscriptions[i]
        var n = s
        n.name = n.name.trimmingCharacters(in: .whitespacesAndNewlines)
        n.url = n.url.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.name.isEmpty { n.name = old.name }
        if n.url.isEmpty { n.url = old.url }
        subscriptions[i] = n
        let changed = old.url != n.url || old.ua != n.ua || old.referer != n.referer || old.epgURL != n.epgURL
        if changed, n.id == currentSubID {
            reloadTask?.cancel()
            reloadTask = nil
            reloadSubID = nil
            Task { await self.reload() }
        }
    }

    /// 2.5.0：从“文件”导入 m3u / txt：复制到 App 的 Documents/LiveImports，再作为 file:// 订阅添加
    @discardableResult
    func importLocalSource(_ src: URL) -> String? {
        let access = src.startAccessingSecurityScopedResource()
        defer { if access { src.stopAccessingSecurityScopedResource() } }
        guard let d = try? Data(contentsOf: src) else { return L("读取文件失败") }
        guard let t = LiveText.decode(d), LiveText.isChannelList(t) else { return L("订阅内容不是频道列表") }
        var name = src.lastPathComponent
        if name.isEmpty { name = "import.m3u" }
        var dst = Self.importsDir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dst.path) {
            // 同名文件：内容一样直接用，否则换个名字
            if (try? Data(contentsOf: dst)) != d {
                let base = src.deletingPathExtension().lastPathComponent
                let ext = src.pathExtension.isEmpty ? "m3u" : src.pathExtension
                dst = Self.importsDir.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).\(ext)")
            }
        }
        do { try d.write(to: dst, options: .atomic) } catch { return L("保存文件失败") }
        let url = dst.absoluteString
        if let existing = subscriptions.first(where: { $0.url == url }) {
            Task { await self.select(existing) }
        } else {
            let sub = Subscription(name: src.deletingPathExtension().lastPathComponent, url: url, autoRefreshHours: 0)
            subscriptions.append(sub)
            Task { await self.select(sub) }
        }
        return nil
    }

    /// 2.5.0：启动 / 回到前台时按订阅的“自动刷新”设置刷新
    func autoRefreshIfDue(launch: Bool) async {
        guard let s = currentSub else {
            if launch { await reload() }
            return
        }
        let due: Bool
        if channels.isEmpty {
            due = launch || s.autoRefreshHours != 0
        } else {
            switch s.autoRefreshHours {
            case -1: due = launch
            case 0: due = false
            default: due = s.lastFetched.map { Date().timeIntervalSince($0) >= Double(s.autoRefreshHours) * 3600 } ?? true
            }
        }
        if due { await reload() }
    }

    /// 删除订阅；删掉正在用的就切到下一个，全删了就清空频道
    func removeSubscriptions(at idx: IndexSet) {
        removeSubscriptions(ids: Set(idx.map { subscriptions[$0].id }))
    }

    /// 多选删除订阅：清掉被删订阅的频道 / 节目单缓存（本地导入的文件也删掉）
    func removeSubscriptions(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            for kind in ["m3u"] + Self.epgKinds {
                try? FileManager.default.removeItem(at: cacheFile(id: id, kind: kind))
            }
            if let s = subscriptions.first(where: { $0.id == id }), s.isLocalFile, let f = Self.localFile(s.url),
               !subscriptions.contains(where: { $0.id != id && $0.url == s.url }) {
                try? FileManager.default.removeItem(at: f)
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
            else { reloadTask?.cancel(); reloadTask = nil; reloadSubID = nil; loading = false }
        }
    }

    func select(_ sub: Subscription) async {
        // 切换订阅：旧订阅的刷新在 reload() 里被取消，结果也会因为订阅 ID 不同被丢弃
        currentSubID = sub.id
        channels = []
        groups = []
        epg = [:]
        error = nil
        LiveLogoIndex.shared.set([:])
        loadCached(sub.id)
        await reload()
    }

    // MARK: 线路测速排序（M7）

    /// 按测速结果排列线路（不改变解析结果，只改顺序）
    private func ordered(_ name: String, _ urls: [String], keep: String? = nil) -> [String] {
        var out = urls
        if let ord = lineOrder[name], !ord.isEmpty {
            let known = ord.filter { urls.contains($0) }
            out = known + urls.filter { !known.contains($0) }
        }
        // 2.6.0：体检判定的坏线沉到最后（首选线路不动）
        let bad = LiveHealth.shared.bad
        if !bad.isEmpty, out.count > 1 { out = LineHealthLogic.order(out, bad: bad, keep: keep ?? prefURL[name]) }
        return out
    }

    /// 2.6.0：首选序号跟着地址走
    private func syncPrefURLs(old: [String: Int]) {
        if preferredLine.isEmpty { prefURL = [:]; return }
        guard !channels.isEmpty else { return }
        let changed = preferredLine.filter { old[$0.key] != $0.value || prefURL[$0.key] == nil }
        guard !changed.isEmpty || old.count != preferredLine.count else { return }
        if !changed.isEmpty {
            let byName = Dictionary(channels.map { ($0.name, $0.urls) }, uniquingKeysWith: { a, _ in a })
            for (k, v) in changed {
                if let urls = byName[k], urls.indices.contains(v) { prefURL[k] = urls[v] }
            }
        }
        for k in old.keys where preferredLine[k] == nil { prefURL[k] = nil }
    }

    /// 重排后把首选序号对到首选地址的新位置
    private func fixPrefIndices() {
        guard !prefURL.isEmpty else { return }
        var p = preferredLine
        for c in channels {
            guard let u = prefURL[c.name], let ni = c.urls.firstIndex(of: u) else { continue }
            if p[c.name] != ni { p[c.name] = ni }
        }
        if p != preferredLine { preferredLine = p }
    }

    /// 2.6.0：体检结论变了：按原始顺序重新排（播放器打开期间先记着，关掉后再排，换台列表序号要一致）
    func healthChanged() {
        if playerBusy { healthDeferred = true; return }
        healthDeferred = false
        guard !channels.isEmpty else { return }
        var list = channels
        var changed = false
        for i in list.indices {
            let base = rawOrder[list[i].name] ?? list[i].urls
            guard base.count > 1 else { continue }
            let n = ordered(list[i].name, base, keep: prefURL[list[i].name])
            if n != list[i].urls { list[i].urls = n; changed = true }
        }
        guard changed else { return }
        channels = list
        fixPrefIndices()
    }

    /// 这个频道的线路有没有被测速排过序
    func isSpeedSorted(_ c: Channel) -> Bool { lineOrder[c.name] != nil }

    /// 测速并把快的线路排前面；用户手选（记住）的首选线路永远保持第一。
    /// 播放器打开期间只记下结果，关掉播放器后再生效（换台列表是打开时的快照，序号要一致）
    func sortLinesBySpeed(_ c: Channel) async {
        guard let cur = channel(named: c.name), cur.urls.count > 1 else { return }
        let res = await Latency.shared.measureAll(cur.urls, headers: cur.headers)
        guard let now = channel(named: c.name) else { return }
        let prefIdx = preferredLine[c.name]
        let prefURL = prefIdx.flatMap { now.urls.indices.contains($0) ? now.urls[$0] : nil }
        let idx = Dictionary(now.urls.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let ok = now.urls.filter { (res[$0] ?? -1) > 0 }
            .sorted { (res[$0] ?? 0, idx[$0] ?? 0) < (res[$1] ?? 0, idx[$1] ?? 0) }
        let other = now.urls.filter { !StreamProto.isHTTP($0) }
        let failed = now.urls.filter { StreamProto.isHTTP($0) && (res[$0] ?? -1) <= 0 }
        var order = ok + other + failed
        if let p = prefURL { order.removeAll { $0 == p }; order.insert(p, at: 0) }
        setOrder(c.name, order, pref: prefURL)
    }

    /// 收藏 + 最近的频道一起测速排序
    func sortFavoritesAndRecentsBySpeed() async {
        var names: [String] = []
        for n in favorites + recents where !names.contains(n) { names.append(n) }
        for n in names.prefix(40) {
            if let c = channel(named: n), c.urls.count > 1 { await sortLinesBySpeed(c) }
        }
    }

    /// 恢复订阅里的原始线路顺序
    func resetLineOrder(_ c: Channel) {
        deferredOrders[c.name] = nil
        guard lineOrder[c.name] != nil else { return }
        let prefURL = preferredLine[c.name].flatMap { i in channel(named: c.name).flatMap { $0.urls.indices.contains(i) ? $0.urls[i] : nil } }
        lineOrder[c.name] = nil
        reapplyOrder(c.name, pref: prefURL)
    }

    private func setOrder(_ name: String, _ order: [String], pref: String?) {
        if playerBusy { deferredOrders[name] = (order, pref); return }
        lineOrder[name] = order
        reapplyOrder(name, pref: pref)
    }

    private func reapplyOrder(_ name: String, pref: String?) {
        guard let i = channels.firstIndex(where: { $0.name == name }) else { return }
        var c = channels[i]
        c.urls = ordered(name, rawOrder[name] ?? c.urls, keep: pref)
        channels[i] = c
        if let p = pref, let ni = c.urls.firstIndex(of: p) { preferredLine[name] = ni }
    }

    private func applyDeferredOrders() {
        let d = deferredOrders
        deferredOrders = [:]
        for (name, v) in d { setOrder(name, v.order, pref: v.pref) }
    }

    // MARK: 家长锁 / 隐藏分组（M5）

    func isVisible(_ c: Channel) -> Bool {
        if hiddenGroups.isEmpty && lockedGroups.isEmpty { return true }
        if hiddenGroups.contains(c.group) { return false }
        if !parentalUnlocked && lockedGroups.contains(c.group) { return false }
        return true
    }

    /// 首页 / 搜索 / 换台用的频道（去掉隐藏分组和没解锁的上锁分组）
    var visibleChannels: [Channel] {
        if hiddenGroups.isEmpty && lockedGroups.isEmpty { return channels }
        return channels.filter { isVisible($0) }
    }

    func isLockedGroup(_ g: String) -> Bool { lockedGroups.contains(g) && !parentalUnlocked }

    /// 需要时验证（Face ID / Touch ID / 密码），成功后本次都解锁
    func unlockParental() async -> Bool {
        if parentalUnlocked { return true }
        let ok = await Parental.authenticate(reason: L("解锁上锁的分组"))
        if ok { parentalUnlocked = true }
        return ok
    }

    // MARK: 深链

    /// 按名字找频道：完全一致 → 归一化后一致
    func findChannel(_ name: String) -> Channel? {
        if let c = channel(named: name) { return c }
        let n = LiveText.normalize(name)
        return channels.first { LiveText.normalize($0.name) == n } ?? channels.first { LiveText.normalize($0.tvgID) == n }
    }

    // MARK: 小组件

    private func publishWidgetFavorites() {
        guard loaded else { return }
        let list = favorites.compactMap { channel(named: $0) }
            .filter { isVisible($0) }
            .map { WidgetChannel(name: $0.name, logo: logoURL(for: $0), group: $0.group) }
        // 频道还没加载时不要用空列表覆盖小组件
        if list.isEmpty && !favorites.isEmpty && channels.isEmpty { return }
        WidgetBridge.publish(list)
    }

    /// 台标：订阅里的 tvg-logo，没有就用节目单里的 <icon>
    func logoURL(for c: Channel) -> String {
        if !c.logo.isEmpty { return c.logo }
        return LiveLogoIndex.shared.icon(for: c.tvgID.isEmpty ? c.name : c.tvgID) ?? LiveLogoIndex.shared.icon(for: c.name) ?? ""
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
        WidgetBridge.publishLast(WidgetChannel(name: c.name, logo: logoURL(for: c), group: c.group))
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
        return t + myGroups.map { "my:" + $0 } + groups.filter { !hiddenGroups.contains($0) }
    }
    func list(forTab g: String) -> [Channel] {
        switch g {
        case "全部": return visibleChannels
        case "收藏": return favorites.compactMap { channel(named: $0) }.filter { isVisible($0) }
        case "最近": return recents.compactMap { channel(named: $0) }.filter { isVisible($0) }
        default:
            if g.hasPrefix("my:") { return channels(inMyGroup: String(g.dropFirst(3))).filter { isVisible($0) } }
            if hiddenGroups.contains(g) || isLockedGroup(g) { return [] }
            return channels.filter { $0.group == g }
        }
    }

    // MARK: 节目单

    /// 找频道的节目：tvg-id → 名称 → display-name / 归一化名称（“CCTV-1 综合”“CCTV1”“cctv1”都能对上），再按 tvg-shift 平移。结果缓存
    func programmes(for c: Channel) -> [Programme] {
        if let p = epgCache[c.name] { return p }
        guard !epg.isEmpty else { return [] }
        let d = EPGData(programmes: epg, names: epgNames, icons: [:])
        let shifted = LiveEPGShift.apply(d.lookup(tvgID: c.tvgID, name: c.name) ?? [], hours: c.tvgShift)
        // 2.6.2：再按这个频道的微调分钟平移
        let list = EPGOffset.apply(shifted, minutes: epgOffsets[c.name] ?? 0)
        epgCache[c.name] = list
        return list
    }

    /// 2.6.2：设置某个频道的节目单偏移（分钟）
    func setEPGOffset(_ c: Channel, minutes: Int) {
        let m = EPGOffset.clamp(minutes)
        let old = epgOffsets[c.name] ?? 0
        if m != old { ReminderCenter.shared.shift(channel: c.name, minutes: m - old) }
        if m == 0 { epgOffsets[c.name] = nil } else { epgOffsets[c.name] = m }
        NotificationCenter.default.post(name: Self.epgOffsetChanged, object: c.name)
    }
    nonisolated static let epgOffsetChanged = Notification.Name("nptv.epgOffsetChanged")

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
