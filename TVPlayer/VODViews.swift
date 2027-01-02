import SwiftUI
import UIKit

// 影视（点播）页面：首页（源切换 / 分类 / 海报墙）、详情、搜索、历史收藏、海报缓存。

// MARK: 海报缓存（内存 + 磁盘）

actor PosterCache {
    static let shared = PosterCache()
    private let mem = NSCache<NSString, UIImage>()
    private var failed = Set<String>()
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("posters")
    }
    static let clearedNote = Notification.Name("nptv.posters.cleared")

    init() {
        mem.countLimit = 300
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    }

    static func diskSize() -> Int64 { CacheSize.folder(folder) }

    func clear() {
        mem.removeAllObjects()
        failed.removeAll()
        CacheSize.clear(Self.folder)
        let n = Self.clearedNote
        DispatchQueue.main.async { NotificationCenter.default.post(name: n, object: nil) }
    }

    /// 文件名用地址的 FNV-1a 哈希（海报地址可能很长，不能直接当文件名）
    private static func fileName(_ url: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in url.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16) + ".img"
    }

    /// maxW：解码后的最大像素宽度。普通海报 360；2.6.3 影视首页大海报轮播用更大的（整屏宽，不糊）。
    /// 磁盘缓存按地址存原图，内存缓存按“地址 + 尺寸”分开存。
    func image(_ url: String, maxW: CGFloat = 360) async -> UIImage? {
        guard !url.isEmpty else { return nil }
        let key = maxW == 360 ? url : url + "#\(Int(maxW))"
        if let i = mem.object(forKey: key as NSString) { return i }
        if failed.contains(key) { return nil }
        if let t = inflight[key] { return await t.value }
        let t = Task<UIImage?, Never> { await Self.load(url, maxW: maxW) }
        inflight[key] = t
        let img = await t.value
        inflight[key] = nil
        if let i = img { mem.setObject(i, forKey: key as NSString) } else { failed.insert(key) }
        return img
    }

    private static func load(_ url: String, maxW: CGFloat) async -> UIImage? {
        let f = folder.appendingPathComponent(fileName(url))
        if let d = try? Data(contentsOf: f), let i = decode(d, maxW: maxW) { return i }
        let enc = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? url
        guard let u = URL(string: url) ?? URL(string: enc) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 12)
        req.setValue(VODService.userAgent, forHTTPHeaderField: "User-Agent")
        // 2.5.0：豆瓣图片没有 Referer 返回 418
        if let h = u.host?.lowercased(), h.hasSuffix("doubanio.com") || h.hasSuffix("douban.com") {
            req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        }
        guard let (d, r) = try? await VODService.session.data(for: req),
              (r as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
              let i = decode(d, maxW: maxW) else { return nil }
        try? d.write(to: f)
        return i
    }

    /// 缩小到海报大小再解码，省内存、滑动不卡（WebP / JPEG / PNG 都支持）
    private static func decode(_ d: Data, maxW: CGFloat = 360) -> UIImage? {
        guard let i = UIImage(data: d) else { return nil }
        if i.size.width > maxW {
            let s = CGSize(width: maxW, height: i.size.height * maxW / i.size.width)
            return i.preparingThumbnail(of: s) ?? i
        }
        return i.preparingForDisplay() ?? i
    }
}

struct PosterImage: View {
    let url: String
    var name = ""
    /// 2.6.3：解码宽度（像素）。大海报轮播传更大的值
    var maxWidth: CGFloat = 360
    @State private var img: UIImage?
    @State private var gen = 0

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.primary.opacity(0.10), Color.primary.opacity(0.04)], startPoint: .top, endPoint: .bottom)
            if let i = img {
                Image(uiImage: i).resizable().scaledToFill().transition(.opacity)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "film").font(.title2).foregroundColor(.secondary)
                    if !name.isEmpty { Text(name).font(.caption2).foregroundColor(.secondary).lineLimit(2).multilineTextAlignment(.center).padding(.horizontal, 6) }
                }
            }
        }
        .task(id: "\(gen)|\(url)") {
            let i = await PosterCache.shared.image(url, maxW: maxWidth)
            withAnimation(.easeInOut(duration: 0.25)) { img = i }
        }
        .onReceive(NotificationCenter.default.publisher(for: PosterCache.clearedNote)) { _ in img = nil; gen += 1 }
    }
}

/// 竖版海报卡片：2:3 海报 + 右下角备注（更新至 / HD）+ 片名
struct PosterCard: View {
    let item: VODItem
    var progress: Double? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay(PosterImage(url: item.pic, name: item.name))
                .overlay(alignment: .bottomTrailing) {
                    if !item.remarks.isEmpty {
                        Text(item.remarks).font(.system(size: 10, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                            .padding(5)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let p = progress, p > 0 {
                        GeometryReader { g in
                            Capsule().fill(PlayerTheme.current.gradient)
                                .frame(width: max(g.size.width * p, 3), height: 3)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6))
            Text(item.name).font(.footnote.weight(.semibold)).foregroundColor(.primary).lineLimit(1)
            let sub = [item.year, item.typeName].filter { !$0.isEmpty }.joined(separator: " · ")
            Text(sub.isEmpty ? " " : sub).font(.caption2).foregroundColor(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
    }
}

extension VODRecord {
    /// 从记录还原一个（不带剧集的）影片，打开详情时再取完整信息
    var stubItem: VODItem {
        var i = VODItem(sourceID: sourceID, vodID: vodID, name: name)
        i.pic = pic
        i.remarks = remarks
        return i
    }
}

// MARK: 分类 / 列表加载

@MainActor
final class VODBrowseModel: ObservableObject {
    @Published var categories: [VODCategory] = []
    @Published var top = ""          // 选中的顶级分类（"" = 最新）
    @Published var sub = ""          // 选中的子分类
    @Published var items: [VODItem] = []
    @Published var loading = false
    @Published var error: String?
    @Published var page = 0
    @Published var pageCount = 1
    /// 2.5.0：type 4 筛选条件（首页 filters，按顶级分类 id）和已选值
    @Published var filters: [String: [VODFilter]] = [:]
    @Published var selected: [String: String] = [:]
    /// 2.5.0：苹果CMS 没有服务端筛选：对已加载的影片做 年份 / 地区 / 类型 筛选（当前页筛选）
    @Published var localFilter: [String: String] = [:]
    private var catNames: [String] = []
    private var isT4 = false
    private(set) var sourceID: UUID?
    private var task: Task<Void, Never>?
    private var catTask: Task<Void, Never>?
    private var seen = Set<String>()

    var tops: [VODCategory] {
        // 没有层级（全部 parent = 0）时都是顶级
        categories.filter { x in x.parent.isEmpty || x.parent == "0" || !categories.contains(where: { $0.id == x.parent }) }
    }
    func children(_ id: String) -> [VODCategory] { categories.filter { $0.parent == id && $0.id != id } }

    /// 实际请求用的分类 id：有子分类的顶级分类在多数站点下没有影片，默认用第一个子分类
    var typeID: String? {
        if top.isEmpty { return nil }
        if !sub.isEmpty { return sub }
        return top
    }

    /// 当前分类可用的筛选项（TVBox 按顶级分类 id 给）
    var currentFilters: [VODFilter] {
        guard isT4, !top.isEmpty else { return [] }
        return filters[top] ?? (sub.isEmpty ? [] : filters[sub] ?? [])
    }

    /// 实际请求带的筛选（只带和默认值不同的）
    var activeFilters: [String: String] {
        var out: [String: String] = [:]
        for f in currentFilters {
            if let v = selected[f.key], v != f.defaultValue || !f.initial.isEmpty { out[f.key] = v }
            else if !f.initial.isEmpty { out[f.key] = f.initial }
        }
        return out
    }

    func setFilter(_ key: String, _ value: String, source: VODSource) {
        guard selected[key] != value else { return }
        selected[key] = value
        reload(source)
    }

    // MARK: 当前页筛选（苹果CMS）

    struct LocalKey: Identifiable { var key: String; var name: String; var id: String { key } }
    static let localKeys: [LocalKey] = [LocalKey(key: "type", name: L("类型")), LocalKey(key: "year", name: L("年份")),
                                        LocalKey(key: "area", name: L("地区"))]

    static func localValue(_ it: VODItem, _ key: String) -> String {
        switch key {
        case "type": return it.typeName.trimmingCharacters(in: .whitespaces)
        case "year": return it.year.trimmingCharacters(in: .whitespaces)
        default: return it.area.trimmingCharacters(in: .whitespaces)
        }
    }

    /// 已加载影片里出现过的值（按出现次数排序，最多 20 个）
    func localOptions(_ key: String) -> [String] {
        var count: [String: Int] = [:]
        for it in items {
            let v = Self.localValue(it, key)
            if !v.isEmpty { count[v, default: 0] += 1 }
        }
        let sorted = count.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key > $1.key }.map { $0.key }
        return Array((key == "year" ? sorted.sorted(by: >) : sorted).prefix(20))
    }

    var shownItems: [VODItem] {
        let f = localFilter.filter { !$0.value.isEmpty }
        guard !f.isEmpty else { return items }
        return items.filter { it in f.allSatisfy { Self.localValue(it, $0.key) == $0.value } }
    }

    func setSource(_ s: VODSource?, store: VODStore) {
        guard let s = s else { sourceID = nil; categories = []; items = []; error = nil; filters = [:]; return }
        if sourceID == s.id && (!items.isEmpty || loading) { return }
        sourceID = s.id
        catNames = s.categories
        isT4 = s.isT4
        top = ""; sub = ""
        selected = [:]; localFilter = [:]
        filters = [:]
        categories = store.categoryCache[s.id] ?? []
        reload(s)
        if s.isT4 {
            Task {
                let f = await VODService.cachedFilters(s)
                guard self.sourceID == s.id, self.filters.isEmpty, !f.isEmpty else { return }
                self.filters = f
            }
        }
        if categories.isEmpty {
            catTask?.cancel()
            catTask = Task {
                // 先用磁盘缓存的分类（立刻显示），过期了再后台刷新
                if let c = await VODService.cachedCategories(s) {
                    guard !Task.isCancelled, self.sourceID == s.id else { return }
                    store.categoryCache[s.id] = c.categories
                    if self.categories.isEmpty { self.categories = c.categories }
                    if c.age < VODPageCache.ttl { return }
                }
                guard let h = try? await VODService.home(s) else { return }
                let c = h.categories
                guard !Task.isCancelled, self.sourceID == s.id else { return }
                if !h.filters.isEmpty { self.filters = h.filters }
                guard !c.isEmpty else { return }
                store.categoryCache[s.id] = c
                self.categories = c
            }
        }
    }

    func selectTop(_ id: String, source: VODSource) {
        top = id
        selected = [:]; localFilter = [:]
        sub = children(id).first?.id ?? ""
        reload(source)
    }

    func selectSub(_ id: String, source: VODSource) {
        sub = id
        localFilter = [:]
        reload(source)
    }

    /// 重新加载第一页：有缓存先立刻显示缓存（不转圈），缓存超过 30 分钟就在后台刷新
    func reload(_ s: VODSource) {
        task?.cancel()
        loading = false      // 被取消的请求不会再改 loading
        items = []
        seen = []
        page = 0
        pageCount = 1
        error = nil
        let t = typeID
        let f = activeFilters
        task = Task {
            if let c = await VODService.cachedList(s, type: t, page: 1, filters: f) {
                guard !Task.isCancelled, self.sourceID == s.id, self.typeID == t, self.activeFilters == f else { return }
                self.apply(c.page, replace: true)
                if c.age < VODPageCache.ttl { return }
                VODLog.i("缓存", "\(s.name)：先显示 \(Int(c.age / 60)) 分钟前的缓存，后台刷新")
                await self.revalidate(s, type: t)
                return
            }
            guard !Task.isCancelled, self.sourceID == s.id, self.typeID == t, self.activeFilters == f else { return }
            self.loadMore(s)
        }
    }

    /// 后台刷新第一页（不显示转圈；失败保留缓存内容）
    private func revalidate(_ s: VODSource, type t: String?, force: Bool = false) async {
        let f = activeFilters
        do {
            let p = try await VODService.list(s, type: t, page: 1, filters: f)
            guard !Task.isCancelled, self.sourceID == s.id, self.typeID == t, self.activeFilters == f, force || self.page <= 1 else { return }
            self.apply(p, replace: true)
            self.error = nil
        } catch {
            VODLog.w("缓存", "\(s.name)：后台刷新失败，继续显示缓存（\(VODService.describe(error))）")
        }
    }

    /// 下拉刷新：保留当前内容，直接请求接口（不读缓存）
    func refresh(_ s: VODSource) async {
        guard s.id == sourceID else { return }
        if items.isEmpty {
            task?.cancel()
            loading = false
            page = 0
            pageCount = 1
            error = nil
            loadMore(s)
            await task?.value
            return
        }
        task?.cancel()
        loading = false
        let t = typeID
        let job = Task { await self.revalidate(s, type: t, force: true) }
        task = job
        await job.value
    }

    private func apply(_ p: VODPage, replace: Bool) {
        if replace { seen = [] }
        let fresh = p.items.filter { self.seen.insert($0.vodID).inserted }
        if replace { items = fresh } else { items += fresh }
        page = p.page
        pageCount = max(p.pageCount, p.page)
        if p.items.isEmpty { pageCount = page }
        // 这一页全是已有的影片（接口不认页码）：不再往下翻
        if !replace && fresh.isEmpty { pageCount = page }
        if categories.isEmpty, !p.categories.isEmpty { categories = VODCategoryFilter.apply(p.categories, names: catNames) }
        if isT4, filters.isEmpty, !p.filters.isEmpty { filters = p.filters }
    }

    /// 快到底部时预取下一页（最后 12 个之内出现就开始加载）
    func prefetch(_ it: VODItem, _ s: VODSource) {
        guard hasMore, !loading, items.suffix(12).contains(where: { $0.id == it.id }) else { return }
        loadMore(s)
    }

    func loadMore(_ s: VODSource) {
        guard s.id == sourceID, !loading, page < pageCount || page == 0 else { return }
        loading = true
        let next = page + 1
        let t = typeID
        let f = activeFilters
        task = Task {
            defer { if !Task.isCancelled { self.loading = false } }
            do {
                let p = try await VODService.list(s, type: t, page: next, filters: f)
                guard !Task.isCancelled, self.sourceID == s.id, self.typeID == t, self.activeFilters == f else { return }
                self.apply(p, replace: next == 1)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = VODErrorText.text(error)
            }
        }
    }

    var hasMore: Bool { page < pageCount }
}

enum VODErrorText {
    static func text(_ e: Error) -> String {
        switch e {
        case VODError.timeout: return L("连接超时")
        case VODError.http(let c): return LF("服务器错误（HTTP %@）", "\(c)")
        case VODError.unreadable: return L("接口返回的内容无法识别")
        case VODError.empty: return L("接口没有返回内容")
        case VODError.badURL: return L("地址无效")
        case VODError.html: return L("接口返回网页（地址可能已失效）")
        case VODError.noSearch: return L("接口不支持搜索")
        case VODError.tls: return L("安全连接失败（TLS）")
        default: return L("网络不稳定")
        }
    }

    static func ping(_ p: VODService.Ping) -> String {
        if p.ok {
            // 2.6.8：显示暖连接等待首字节中位数（不是旧版流水线总耗时），带路标；
            // 样本 <3 标“~”（样本不足），过期标“旧”
            var t = p.ttfbMs.map { "\($0) ms" } ?? "—"
            let label = VODProbeCache.routeLabel(p.route)
            if !label.isEmpty { t += " · " + label }
            if p.samples > 0 && p.samples < 3 { t += " ~" }
            if p.stale { t += " · " + L("旧") }
            if p.noSearch { t += " · " + L("不支持搜索") }
            return t
        }
        switch p.message {
        case "timeout": return L("超时")
        case "config": return L("配置地址，非影视源")
        case "empty": return L("没有影片")
        case "unreadable": return L("格式不支持")
        case "html": return L("返回网页")
        case "tls": return L("TLS 失败")
        case "cert": return L("证书问题")
        case "nosearch": return L("不支持搜索")
        // 2.6.12（A1）：App 加密接口暂不支持（B4：DNS / 连接失败单独立类）
        case "appapi": return L("App 加密接口暂不支持")
        case "dns": return L("DNS 解析失败")
        case "conn": return L("无法连接")
        // 2.6.12（A10）：多仓列表，请去“导入 TVBox 配置”页选仓库
        case "repolist": return L("这是多仓配置，请去“导入 TVBox 配置”页选择一个仓库")
        default: return p.message.hasPrefix("HTTP") ? p.message : L("失败")
        }
    }
}

// MARK: 影视首页

/// 2.6.3：影视页滚动偏移（内容顶部 minY 的相反数，往上滑为正），驱动顶部区收起
private struct VODScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct VODHomeView: View {
    @EnvironmentObject var vod: VODStore
    @EnvironmentObject var store: Store
    @EnvironmentObject var player: VODPlayer
    @StateObject private var model = VODBrowseModel()
    /// 2.6.3：海报精选 / 热门电影 / 热门剧集（豆瓣）
    @StateObject private var featured = VODFeaturedModel()
    @State private var showManage = false
    @State private var showImport = false
    @State private var showAdd = false
    @State private var showSourcePicker = false
    /// 2.5.0：豆瓣热门 / 外部（Siri、链接）打开的搜索
    @State private var searchQuery: VODSearchQuery?
    @State private var needSourceNote = false
    /// 2.6.3：影视页滚动偏移（往上滑为正）：顶部区 0→120pt 内淡出收起，海报顶满
    @State private var scrollOffset: CGFloat = 0

    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 160), spacing: 12, alignment: .top)]

    var body: some View {
        NavigationView {
            ZStack {
                AppBackground()
                if vod.enabledSources.isEmpty {
                    // 2.6.3：没加源时也能看豆瓣海报精选（点一部 → 提示先加源）；
                    // 豆瓣拿不到数据时精选区隐藏，只剩“添加影视源”
                    GeometryReader { geo in
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(spacing: 0) {
                                    scrollOffsetReader
                                    heroBlock(width: geo.size.width, height: geo.size.height)
                                    featuredBelow(width: geo.size.width, sourceTitle: nil)
                                    emptyState
                                        .padding(.top, featured.loaded && !featured.isEmpty ? 6 : 0)
                                        .padding(.bottom, 32)
                                }
                            }
                            .coordinateSpace(name: VODHeroCarousel.space)
                            .onPreferenceChange(VODScrollOffsetKey.self) { onScroll($0) }
                            .onReceive(NotificationCenter.default.publisher(for: .nptvScrollToTop)) { n in
                                if (n.object as? Int) == 4 {
                                    withAnimation(Quiet.slide) { proxy.scrollTo("vodTop", anchor: .top) }
                                }
                            }
                        }
                    }
                    .task { await featured.load() }
                } else if let s = vod.currentSource {
                    // 2.6.8：整个影视页一个 ScrollView：全屏海报在最上面（顶满屏幕高度），
                    // 控制条（源条 / 分类 / 筛选 / 图标按钮）移到海报下面、随内容滚动，
                    // 不再浮在海报上挡住海报自带标题；再往下是热门电影 / 剧集 → 继续观看 → 源内容网格。下拉刷新保留。
                    GeometryReader { geo in
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(spacing: 0) {
                                    scrollOffsetReader
                                    heroBlock(width: geo.size.width, height: geo.size.height)
                                    controlsBelowHero(s)
                                    gridContent(s, width: geo.size.width)
                                }
                            }
                            .coordinateSpace(name: VODHeroCarousel.space)
                            .refreshable { await model.refresh(s) }
                            .onPreferenceChange(VODScrollOffsetKey.self) { onScroll($0) }
                            .onReceive(NotificationCenter.default.publisher(for: .nptvScrollToTop)) { n in
                                if (n.object as? Int) == 4 {
                                    withAnimation(Quiet.slide) { proxy.scrollTo("vodTop", anchor: .top) }
                                }
                            }
                        }
                    }
                    .task { await featured.load() }
                }
            }
            .navigationBarHidden(true)
            .alert(L("先添加影视源"), isPresented: $needSourceNote) {
                Button(L("添加影视源")) { showAdd = true }
                Button(L("取消"), role: .cancel) {}
            } message: {
                Text(L("点了豆瓣热门，但还没加影视源。加一个苹果CMS / TVBox 配置里的 CMS 站点，就能直接搜同名片子看。"))
            }
            .sheet(isPresented: $showImport) { VODImportView().environmentObject(vod).environmentObject(store) }
            .sheet(isPresented: $showAdd) { VODSourceEditView(source: nil).environmentObject(vod).environmentObject(store) }
            .sheet(item: $searchQuery) { q in
                NavigationView {
                    VODSearchView(initialQuery: q.text, scope: q.scope)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button(L("关闭")) { searchQuery = nil }
                            }
                        }
                }
                .navigationViewStyle(StackNavigationViewStyle())
                .environmentObject(vod)
                .environmentObject(player)
                .environmentObject(store)
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            model.setSource(vod.currentSource, store: vod)
            // 兜底：RootView 没有 attach 时，配置订阅同步也能把直播源加进直播订阅
            vod.attach(live: store)
        }
        // 2.5.0：外部发来的影视搜索（object = 关键词）
        .onReceive(NotificationCenter.default.publisher(for: .nptvVODSearch)) { n in
            guard let k = (n.object as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else { return }
            searchQuery = VODSearchQuery(text: k)
        }
        .onChange(of: vod.currentSource?.id) { _ in model.setSource(vod.currentSource, store: vod) }
        .onChange(of: vod.currentSource?.api) { _ in
            if let s = vod.currentSource { model.setSource(nil, store: vod); model.setSource(s, store: vod) }
        }
    }

    private func headerIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 16, weight: .semibold)).foregroundColor(.primary)
            .frame(width: 36, height: 36).glassControl(.circle, opacity: 0.45)
    }

    /// 2.6.3：量滚动偏移（内容顶部的 minY，往上滑为正），供顶部区收起用；
    /// 放在 ScrollView 内容最前面、零高度，不占地方、不参与布局
    private var scrollOffsetReader: some View {
        GeometryReader { g in
            Color.clear.preference(key: VODScrollOffsetKey.self,
                                   value: -g.frame(in: .named(VODHeroCarousel.space)).minY)
        }
        .frame(height: 0)
        .id("vodTop")
    }

    /// 滚动偏移进来后记下来给顶栏收起用。2.6.8：控制条已移到海报下方不再收起，
    /// 偏移仍由 scrollOffsetReader 采集（回顶部 / 视差共用坐标空间 "vodHomeScroll"）。
    private func onScroll(_ v: CGFloat) {
        scrollOffset = v
    }

    /// 2.6.8：4 个图标按钮（搜索/历史/源管理/日志）随控制条移到海报下方，不再浮在海报上
    private var iconButtons: some View {
        HStack(spacing: 10) {
            if model.loading && model.items.isEmpty { ProgressView() }
            NavigationLink { VODSearchView() } label: { headerIcon("magnifyingglass") }
            NavigationLink { VODLibraryView() } label: { headerIcon("clock.arrow.circlepath") }
            NavigationLink { VODSourcesView() } label: { headerIcon("slider.horizontal.3") }
            NavigationLink { VODLogView() } label: { headerIcon("doc.text.magnifyingglass") }
        }
    }

    /// 2.6.8：海报下面的控制区（市面主流做法）：源条 → 分类 chips → 筛选行 → 图标按钮行；
    /// 随内容滚动，不再浮在海报上、不套 collapsing、不需要罩子。
    /// 图标按钮放三行下方一排（源条同一行放不下：源胶囊 + 延迟 + 4 图标 + 刷新在 iPhone 上超宽）。
    private func controlsBelowHero(_ s: VODSource) -> some View {
        VStack(spacing: 0) {
            sourceBar(s)
            categoryBar(s)
            HStack {
                Spacer()
                iconButtons
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "film.stack")
                .font(.system(size: 42, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 96, height: 96)
                .background(Circle().fill(Color.primary.opacity(0.06)))
                .overlay(Circle().stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
            Text(vod.sources.isEmpty ? L("还没有影视源") : L("影视源都已停用")).font(.title3.weight(.bold))
            Text(L("添加苹果CMS（v10）JSON / XML 采集接口，或导入 TVBox 配置里的 CMS 站点。"))
                .font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button { showAdd = true } label: { pill(L("添加影视源"), "plus.circle.fill", filled: true) }
                Button { showImport = true } label: { pill(L("导入 TVBox 配置"), "square.and.arrow.down", filled: false) }
            }
            .buttonStyle(PressStyle())
        }
        .padding(.horizontal, 28)
    }

    private func pill(_ t: String, _ icon: String, filled: Bool) -> some View {
        Label(t, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .foregroundColor(filled ? Color(uiColor: .systemBackground) : .primary)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(Group {
                if filled {
                    Capsule().fill(Color.primary.opacity(0.85))
                } else {
                    Color.clear.glassBG(.capsule)
                }
            })
    }

    // 源切换：点一下弹出菜单
    private func sourceBar(_ s: VODSource) -> some View {
        HStack(spacing: 8) {
            Button { showSourcePicker = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "server.rack").font(.caption.weight(.bold)).foregroundColor(.red)
                    Text(s.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(1)
                    SourceLatencyBadge(ms: vod.latency[s.id], failed: vod.latencyFailed.contains(s.id), testing: vod.testing.contains(s.id),
                                       route: vod.latencyRoute[s.id] ?? "", stale: vod.latencyStale[s.id] ?? false,
                                       samples: vod.status[s.id]?.samples ?? 0)
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundColor(.secondary)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .glassBG(.capsule)
            }
            .sheet(isPresented: $showSourcePicker) {
                SourcePickerSheet(showAdd: $showAdd, showImport: $showImport).environmentObject(vod)
            }
            if let p = vod.status[s.id] {
                // 2.6.8：颜色分档与徽标统一（绿 <800 / 橙 <2000 / 红 ≥2000），用暖 TTFB 不用流水线总耗时
                let ms = p.ttfbMs ?? Int.max
                Text(VODErrorText.ping(p)).font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundColor(p.ok ? (ms < 800 ? .green : (ms < 2000 ? .orange : .red)) : .red)
            }
            Spacer()
            Button { model.reload(s) } label: {
                Image(systemName: "arrow.clockwise").font(.subheadline.weight(.semibold)).foregroundColor(.primary)
                    .frame(width: 34, height: 34).glassControl(.circle, opacity: 0.45)
            }
            .disabled(model.loading)
        }
        .padding(.horizontal, 14).padding(.top, 4)
    }

    private func categoryBar(_ s: VODSource) -> some View {
        VStack(spacing: 4) {
            chips([VODCategory(id: "", name: L("最新"), parent: "")] + model.tops, selected: model.top) { model.selectTop($0, source: s) }
            let kids = model.top.isEmpty ? [] : model.children(model.top)
            if !kids.isEmpty {
                chips(kids, selected: model.sub, small: true) { model.selectSub($0, source: s) }
            }
            // 2.5.0：type 4 筛选（首页 filters，每个筛选项一行）
            // 2.6.12（A5）：站点 filterable=false 时不显示筛选行（配置作者的意思：这个站没有筛选）
            if s.filterable {
                ForEach(model.currentFilters, id: \.key) { f in
                    chips(f.values.map { VODCategory(id: $0.v, name: $0.n, parent: "") },
                          selected: model.selected[f.key] ?? f.defaultValue, small: true) { model.setFilter(f.key, $0, source: s) }
                }
            }
            // 苹果CMS：当前页筛选（只筛已加载的影片）
            if s.filterable, !s.isT4, !model.items.isEmpty { localFilterBar }
        }
        .padding(.vertical, 6)
    }

    private var localFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text(L("当前页筛选")).font(.caption2.weight(.semibold)).foregroundColor(.secondary)
                ForEach(VODBrowseModel.localKeys) { k in
                    let opts = model.localOptions(k.key)
                    let cur = model.localFilter[k.key] ?? ""
                    if opts.count > 1 || !cur.isEmpty {
                        Menu {
                            Button(L("全部")) { model.localFilter[k.key] = "" }
                            ForEach(opts, id: \.self) { o in
                                Button { model.localFilter[k.key] = o } label: {
                                    if o == cur { Label(o, systemImage: "checkmark") } else { Text(o) }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(cur.isEmpty ? k.name : cur)
                                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                            }
                            .font(.caption.weight(cur.isEmpty ? .medium : .bold))
                            .foregroundColor(cur.isEmpty ? .primary.opacity(0.85) : Quiet.accent)
                            .padding(.horizontal, 11).padding(.vertical, 5)
                            .glassBG(.capsule)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func chips(_ list: [VODCategory], selected: String, small: Bool = false, pick: @escaping (String) -> Void) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: small ? 6 : 8) {
                    ForEach(list, id: \.id) { c in
                        let on = c.id == selected
                        Button {
                            pick(c.id)
                            withAnimation { proxy.scrollTo(c.id, anchor: .center) }
                        } label: {
                            Text(c.name)
                                .font(small ? Font.caption.weight(on ? .bold : .medium) : Font.subheadline.weight(on ? .semibold : .medium))
                                .foregroundColor(on ? .black : .primary.opacity(0.85))
                                .padding(.horizontal, small ? 11 : 15).padding(.vertical, small ? 5 : 7)
                                .background(Group {
                                    if on {
                                        // 2.6.8：选中态红粉渐变改成克制强调色 Quiet.accent（成熟克制设计）
                                        Capsule().fill(Quiet.accent)
                                    } else {
                                        Color.clear.glassBG(.capsule)
                                    }
                                })
                        }
                        .buttonStyle(PressStyle())
                        .id(c.id)
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    /// 2.6.3：源内容区（热门电影 / 剧集 → 继续观看 → 源内容网格 → 底栏），放在同一个 ScrollView 里，
    /// 不再自己套 ScrollView；全屏海报与控制条在它上面（2.6.8：海报在上、控制条在下）
    private func gridContent(_ s: VODSource, width: CGFloat) -> some View {
        Group {
            if model.top.isEmpty {
                featuredBelow(width: width, sourceTitle: s.name)
                    .padding(.bottom, 4)
            }
            if model.top.isEmpty, !continueList.isEmpty { continueRow.revealOnAppear() }
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(model.shownItems) { it in
                    NavigationLink { VODDetailView(item: it) } label: { PosterCard(item: it) }
                        .buttonStyle(PressStyle())
                        .onAppear { model.prefetch(it, s) }
                        .contextMenu {
                            Button { vod.toggleFav(it) } label: {
                                Label(vod.isFav(it.sourceID, it.vodID) ? L("取消收藏") : L("收藏"),
                                      systemImage: vod.isFav(it.sourceID, it.vodID) ? "star.slash" : "star")
                            }
                        }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            footer(s)
                .padding(.bottom, 24)
        }
    }

    /// 2.6.6：全屏海报（只含轮播本身；2.6.8 起顶栏不再盖在它上面，见 controlsBelowHero）。
    /// 只在“最新”分类显示；切了分类就收起，海报区回到顶栏高度。豆瓣拿不到数据时整块不显示。
    private func heroBlock(width: CGFloat, height: CGFloat) -> some View {
        Group {
            if model.top.isEmpty, featured.loaded && !featured.isEmpty, !featured.heroes.isEmpty {
                VODHeroCarousel(model: featured, onPick: pickDouban, width: width, screenHeight: height)
            }
        }
    }

    /// 2.6.6：海报精选下面的部分：热门电影 / 剧集 + 源标题（海报本身已移到 heroTop 里）；
    /// 豆瓣拿不到数据时整块不显示。grid 里和“没加源”的空状态共用这一块
    private func featuredBelow(width: CGFloat, sourceTitle: String?) -> some View {
        Group {
            if featured.loaded && !featured.isEmpty, !featured.heroes.isEmpty {
                VODHotRows(model: featured, onPick: pickDouban)
                    .padding(.top, 18)
                    .padding(.bottom, 22)
                if let t = sourceTitle {
                    HStack {
                        Text(t).font(.title3.weight(.semibold)).lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func pickDouban(_ title: String) {
        if vod.enabledSources.isEmpty { needSourceNote = true; return }
        searchQuery = VODSearchQuery(text: title, scope: .quick)
    }

    private var continueList: [VODRecord] {
        Array(vod.history.filter { r in vod.enabledSources.contains { $0.id == r.sourceID } }.prefix(12))
    }

    private var continueRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("继续观看")).font(.headline).padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(continueList) { r in
                        NavigationLink { VODDetailView(item: r.stubItem) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                PosterCard(item: r.stubItem, progress: r.progress).frame(width: 96)
                                Text(r.episodeName.isEmpty ? " " : r.episodeName).font(.caption2).foregroundColor(.red).lineLimit(1)
                                    .frame(width: 96, alignment: .leading)
                            }
                        }
                        .buttonStyle(PressStyle())
                    }
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder private func footer(_ s: VODSource) -> some View {
        if let e = model.error {
            VStack(spacing: 8) {
                Text(e).font(.footnote).foregroundColor(.orange).multilineTextAlignment(.center)
                Button(L("重试")) { model.items.isEmpty ? model.reload(s) : model.loadMore(s) }.font(.footnote.weight(.semibold))
            }
            .padding(.top, 20)
        } else if model.loading {
            // 只在翻页时出现在列表底部（第一页有缓存时不会转圈）
            ProgressView().padding(.vertical, 18)
        } else if model.hasMore, model.shownItems.count < model.items.count {
            // 当前页筛选时滚不到底：手动加载下一页
            Button(L("加载更多")) { model.loadMore(s) }.font(.footnote.weight(.semibold)).padding(.vertical, 14)
        } else if model.items.isEmpty && model.page > 0 {
            Text(L("这个分类没有影片")).font(.footnote).foregroundColor(.secondary).padding(.top, 40)
        } else if !model.hasMore && !model.items.isEmpty {
            Text(L("没有更多了")).font(.caption).foregroundColor(.secondary).padding(.vertical, 14)
        }
    }
}

// MARK: 详情

struct VODDetailView: View {
    @EnvironmentObject var vod: VODStore
    @EnvironmentObject var player: VODPlayer
    @EnvironmentObject var store: Store
    @State var item: VODItem
    @State private var loading = false
    @State private var error: String?
    @State private var line = 0
    @State private var expanded = false
    @State private var reversed = false
    @State private var session: VODPlayback?
    /// 播放页点了「换源搜索同名」：关闭播放页后打开搜索
    @State private var pendingSearch: String?
    @State private var searchQuery: VODSearchQuery?
    /// 失效剧集记录变化时刷新“失效”标记
    @ObservedObject private var dead = VODDead.shared
    /// 2.5.0：离线下载状态
    @ObservedObject private var dl = VODDownloads.shared

    init(item: VODItem) { _item = State(initialValue: item) }

    private var lines: [VODLine] { item.sortedLines }
    private var record: VODRecord? { vod.record(for: item) }
    private var sourceName: String { vod.source(item.sourceID)?.name ?? L("源已删除") }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    VODDoubanCard(item: item)
                    playButton
                    if !item.content.isEmpty { description }
                    if loading && lines.isEmpty {
                        HStack { Spacer(); ProgressView(L("正在加载剧集…")); Spacer() }.padding(.vertical, 20)
                    } else if let e = error, lines.isEmpty {
                        VStack(spacing: 8) {
                            Text(e).font(.footnote).foregroundColor(.orange)
                            Button(L("重试")) { Task { await load() } }.font(.footnote.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                    } else if lines.isEmpty && !loading {
                        Text(L("这部影片没有可播放的剧集")).font(.footnote).foregroundColor(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                    } else {
                        lineTabs
                        episodeGrid
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 30)
            }
            .sheet(item: $searchQuery) { q in
                NavigationView {
                    VODSearchView(initialQuery: q.text, scope: q.scope)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button(L("关闭")) { searchQuery = nil }
                            }
                        }
                }
                .navigationViewStyle(StackNavigationViewStyle())
                .environmentObject(vod)
                .environmentObject(player)
                .environmentObject(store)
            }
        }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { vod.toggleFav(item) } label: {
                    Image(systemName: vod.isFav(item.sourceID, item.vodID) ? "star.fill" : "star")
                        .foregroundColor(vod.isFav(item.sourceID, item.vodID) ? .yellow : .primary)
                }
            }
            // 2.6.2 片单：想看 / 在追 / 看完 / 自建
            ToolbarItem(placement: .navigationBarTrailing) { VODListMenu(item: item) }
        }
        .task {
            await load()
            warmCurrent()
        }
        .onChange(of: line) { _ in warmCurrent() }
        .fullScreenCover(item: $session, onDismiss: {
            session = nil
            // 2.5.0（Bug 10）：播放中进度只做静默更新，关掉播放页时落盘并刷新界面
            vod.flushProgress()
            if let q = pendingSearch {
                pendingSearch = nil
                // 换源搜索同名：只搜 changeable 的源
                searchQuery = VODSearchQuery(text: q, scope: .change)
            }
        }) { s in
            VODPlayerScreen(session: s)
                .environmentObject(vod)
                .environmentObject(player)
                .environmentObject(store)
        }
    }

    private func load() async {
        guard let s = vod.source(item.sourceID) else {
            error = L("这个影视源已被删除")
            return
        }
        // 先用缓存的详情立刻显示剧集；30 分钟内的缓存不再请求
        if let c = await VODService.cachedDetail(s, id: item.vodID) {
            if !item.hasDetail || c.item.lines.count >= item.lines.count {
                item = c.item
                pickRememberedLine()
            }
            if c.age < VODPageCache.ttl { return }
        }
        loading = true
        error = nil
        defer { loading = false }
        do {
            if let d = try await VODService.detail(s, id: item.vodID) {
                item = d
                // 默认选上次看的线路
                pickRememberedLine()
            } else if !item.hasDetail {
                error = L("没有找到这部影片")
            }
        } catch {
            if !item.hasDetail { self.error = VODErrorText.text(error) }
        }
    }

    /// 默认线路：上次看的线路 → 2.6.2 剧集记忆里这部剧用的线路（换了源也按线路名找）→ 第一条
    private func pickRememberedLine() {
        if let r = record, let i = lines.firstIndex(where: { $0.name == r.lineName }) { line = i; return }
        let mem = VODMemoryStore.load(source: item.sourceID.uuidString, vodID: item.vodID, title: item.name)
        if let i = VODMemoryStore.lineIndex(mem, lineNames: lines.map(\.name)) { line = i; return }
        if line >= lines.count { line = 0 }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Color.clear.frame(width: 118, height: 177)
                .overlay(PosterImage(url: item.pic, name: item.name))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.name).font(.title3.weight(.bold)).lineLimit(3)
                let meta = [item.year, item.area, item.typeName, item.lang].filter { !$0.isEmpty }.joined(separator: " · ")
                if !meta.isEmpty { Text(meta).font(.caption).foregroundColor(.secondary) }
                if !item.remarks.isEmpty {
                    Text(item.remarks).font(.caption.weight(.semibold)).foregroundColor(.red)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.12)))
                }
                if !item.director.isEmpty { infoLine(L("导演"), item.director) }
                if !item.actor.isEmpty { infoLine(L("主演"), item.actor) }
                infoLine(L("来源"), sourceName)
            }
        }
        .padding(.top, 8)
    }

    private func infoLine(_ k: String, _ v: String) -> some View {
        (Text(k + "：").foregroundColor(.secondary) + Text(v).foregroundColor(.primary.opacity(0.85)))
            .font(.caption).lineLimit(2)
    }

    @ViewBuilder private var playButton: some View {
        if !lines.isEmpty {
            let r = record
            let resumeEp = r.flatMap { rec in lines.indices.contains(line) && lines[line].episodes.indices.contains(rec.episode) ? rec.episode : nil }
            Button {
                play(line: line, episode: resumeEp ?? 0)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                    if let rec = r, resumeEp != nil {
                        Text(LF("继续播放 %@", rec.episodeName) + (rec.position > 5 ? " · " + VODPlayer.timeText(rec.position) : ""))
                            .lineLimit(1)
                    } else {
                        Text(L("立即播放"))
                    }
                }
                .font(.headline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 13)
                .background(Capsule().fill(LinearGradient(colors: [Color(red: 1, green: 0.27, blue: 0.38), Color(red: 0.85, green: 0.15, blue: 0.45)],
                                                          startPoint: .leading, endPoint: .trailing)))
            }
            .buttonStyle(PressStyle())
        }
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("简介")).font(.headline)
            Text(item.content).font(.subheadline).foregroundColor(.primary.opacity(0.8))
                .lineLimit(expanded ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
            if item.content.count > 80 {
                Button(expanded ? L("收起") : L("展开")) { withAnimation { expanded.toggle() } }
                    .font(.caption.weight(.semibold))
            }
        }
    }

    private var lineTabs: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("播放线路")).font(.headline)
                Spacer()
                // 2.5.0：离线下载（当前线路）
                if lines.indices.contains(line) {
                    Menu {
                        Button { dl.enqueueAll(item: item, line: lines[line], source: vod.source(item.sourceID)) } label: {
                            Label(LF("下载全部 %@ 集", "\(lines[line].episodes.count)"), systemImage: "square.and.arrow.down.on.square")
                        }
                        Button { dl.enqueue(item: item, line: lines[line], episodeIndex: targetEpisode(line), source: vod.source(item.sourceID)) } label: {
                            Label(L("下载当前集"), systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Label(L("下载"), systemImage: "arrow.down.circle").font(.caption.weight(.semibold))
                    }
                }
                Button { withAnimation { reversed.toggle() } } label: {
                    Label(reversed ? L("倒序") : L("正序"), systemImage: "arrow.up.arrow.down").font(.caption.weight(.semibold))
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(lines.indices, id: \.self) { i in
                        let on = i == line
                        Button { withAnimation(.easeOut(duration: 0.2)) { line = i } } label: {
                            HStack(spacing: 4) {
                                Text(lines[i].name).lineLimit(1)
                                Text("\(lines[i].episodes.count)").font(.caption2.monospacedDigit()).opacity(0.7)
                                if lineDead(i) {
                                    Text(L("失效")).font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.gray.opacity(on ? 0.5 : 0.3)))
                                } else if !lines[i].direct && vod.source(item.sourceID)?.isT4 != true {
                                    Text(L("需解析")).font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.orange.opacity(on ? 0.4 : 0.2)))
                                }
                            }
                            .font(.caption.weight(on ? .bold : .medium))
                            .foregroundColor(on ? .white : .primary)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Group {
                                if on { Capsule().fill(PlayerTheme.current.color) }
                                else { Color.clear.glassBG(.capsule) }
                            })
                        }
                        .buttonStyle(PressStyle())
                    }
                }
            }
        }
    }

    private var episodeGrid: some View {
        let eps = lines.indices.contains(line) ? lines[line].episodes : []
        let order: [Int] = reversed ? Array(eps.indices.reversed()) : Array(eps.indices)
        let watched = record.flatMap { $0.lineName == (lines.indices.contains(line) ? lines[line].name : "") ? $0.episode : nil }
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 8) {
            ForEach(order, id: \.self) { i in
                let on = watched == i
                let gone = episodeDead(line: line, episode: i)
                Button { play(line: line, episode: i) } label: {
                    Text(eps[i].name).strikethrough(gone).font(.caption.weight(on ? .bold : .medium)).lineLimit(1).minimumScaleFactor(0.7)
                        .foregroundColor(on ? .white : .primary)
                        .opacity(gone ? 0.4 : 1)
                        .frame(maxWidth: .infinity).padding(.vertical, 10).padding(.horizontal, 4)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(on ? PlayerTheme.current.color : Color.primary.opacity(0.07)))
                }
                // 按下（还没松手）就预解析这一集：松手时地址多半已经准备好
                .buttonStyle(WarmPressStyle { warm(line: line, episode: i) })
                .overlay(alignment: .topTrailing) {
                    VODDownloadBadge(task: dl.task(forEpisodeURL: eps[i].url, sourceID: item.sourceID)).padding(3)
                }
                .contextMenu {
                    if let t = dl.task(forEpisodeURL: eps[i].url, sourceID: item.sourceID) {
                        Button(role: .destructive) { dl.delete(t.id) } label: { Label(L("删除下载"), systemImage: "trash") }
                    } else {
                        Button { dl.enqueue(item: item, line: lines[line], episodeIndex: i, source: vod.source(item.sourceID)) } label: {
                            Label(L("下载这一集"), systemImage: "arrow.down.circle")
                        }
                    }
                }
            }
        }
    }

    /// 线路 l 上最可能要播的一集：上次看的那集（同一线路按序号，换了线路按集名），否则第 1 集
    private func targetEpisode(_ l: Int) -> Int {
        guard lines.indices.contains(l) else { return 0 }
        let eps = lines[l].episodes
        if let r = record {
            if r.lineName == lines[l].name, eps.indices.contains(r.episode) { return r.episode }
            if let i = eps.firstIndex(where: { $0.name == r.episodeName }) { return i }
            if eps.indices.contains(r.episode) { return r.episode }
        }
        return 0
    }

    /// 预热当前线路要播的那一集（上次看的那集，否则第 1 集）：点播放时秒开
    private func warmCurrent() {
        warm(line: line, episode: targetEpisode(line))
    }

    /// 预解析一集（只取 m3u8 文本，10 分钟缓存，同一集同时只解析一次）
    private func warm(line l: Int, episode e: Int) {
        guard lines.indices.contains(l), lines[l].episodes.indices.contains(e) else { return }
        let ln = lines[l]
        VODPreload.warmInBackground(ln.episodes[e].url, parses: vod.parses.filter { $0.enabled }, source: vod.source(item.sourceID),
                                    flag: ln.name, start: vod.resumePosition(item: item, episode: e, lineName: ln.name))
    }

    /// 线路 l 的第 e 集已知失效（源站 404 / 410）
    private func episodeDead(line l: Int, episode e: Int) -> Bool {
        _ = dead.rev
        guard lines.indices.contains(l), lines[l].episodes.indices.contains(e) else { return false }
        return VODDead.shared.isDead(lines[l].episodes[e].url, source: vod.source(item.sourceID), flag: lines[l].name)
    }

    /// 线路 l 上要播的那一集已知失效：线路标签显示“失效”
    private func lineDead(_ l: Int) -> Bool {
        episodeDead(line: l, episode: targetEpisode(l))
    }

    private func play(line l: Int, episode e: Int) {
        guard lines.indices.contains(l), lines[l].episodes.indices.contains(e) else { return }
        player.store = store
        let s = VODPlayback(item: item, lines: lines, line: l, episode: e, vod: vod, player: player)
        s.onSearch = { q in pendingSearch = q }
        session = s
    }
}

// MARK: 全局搜索

@MainActor
final class VODSearchModel: ObservableObject {
    struct SourceResult: Identifiable {
        var source: VODSource
        var items: [VODItem]
        var ms: Int
        var id: UUID { source.id }
    }
    @Published var groups: [SourceResult] = []
    @Published var failed: [(String, String)] = []
    @Published var searching = false
    @Published var done = 0
    @Published var total = 0
    private var task: Task<Void, Never>?

    func search(_ q: String, sources: [VODSource]) {
        task?.cancel()
        let k = q.trimmingCharacters(in: .whitespacesAndNewlines)
        groups = []; failed = []; done = 0
        guard !k.isEmpty, !sources.isEmpty else { searching = false; total = 0; return }
        total = sources.count
        searching = true
        task = Task {
            // 每个源 8 秒超时、最多 16 个同时搜，谁先回来先显示
            for await hit in VODService.searchAll(sources, keyword: k) {
                if Task.isCancelled { return }
                self.done += 1
                if !hit.items.isEmpty {
                    // 名字完全一样的排前面
                    let sorted = hit.items.sorted { ($0.name == k ? 0 : 1) < ($1.name == k ? 0 : 1) }
                    self.groups.append(SourceResult(source: hit.source, items: sorted, ms: hit.ms))
                } else if hit.unsupported {
                    self.failed.append((hit.source.name, L("接口不支持搜索，已自动关闭它的搜索")))
                } else if let e = hit.error {
                    self.failed.append((hit.source.name, Self.reason(e)))
                }
            }
            if !Task.isCancelled { self.searching = false }
        }
    }

    func cancel() { task?.cancel(); searching = false }

    /// 搜索失败原因（VODService.describe 的结果）→ 界面文字
    static func reason(_ e: String) -> String {
        switch e {
        case "timeout": return L("超时")
        case "html": return L("接口返回网页（地址可能已失效）")
        case "tls": return L("安全连接失败（TLS）")
        case "unreadable": return L("格式不支持")
        case "empty": return L("接口没有返回内容")
        default: return e.hasPrefix("HTTP") ? e : L("失败")
        }
    }
}

/// 详情页打开搜索用（sheet 需要 Identifiable）
struct VODSearchQuery: Identifiable {
    let id = UUID()
    let text: String
    var scope: VODSearchScope = .all
}

/// 2.5.0：搜索范围（照 TVBox：全局搜索看 searchable；换源搜索同名还要 changeable；首页热门点进去是快速搜索，还要 quickSearch）
enum VODSearchScope {
    case all, change, quick

    func filter(_ list: [VODSource]) -> [VODSource] {
        switch self {
        case .all: return list.filter { $0.searchable }
        case .change: return list.filter { $0.searchable && $0.changeable }
        case .quick:
            let q = list.filter { $0.searchable && $0.quickSearch }
            return q.isEmpty ? list.filter { $0.searchable } : q
        }
    }
}

struct VODSearchView: View {
    @EnvironmentObject var vod: VODStore
    @StateObject private var model = VODSearchModel()
    @State private var q = ""
    @FocusState private var focused: Bool
    /// 打开时就搜索这个词（「换源搜索同名」）
    private let initialQuery: String

    private let scope: VODSearchScope

    init(initialQuery: String = "", scope: VODSearchScope = .all) { self.initialQuery = initialQuery; self.scope = scope }

    private var sources: [VODSource] { scope.filter(vod.enabledSources) }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField(L("搜索片名、演员"), text: $q)
                        .focused($focused)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { run(q) }
                    if !q.isEmpty {
                        Button { q = ""; model.cancel(); model.groups = []; model.total = 0 } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .glassBG(.capsule)
                .padding(.horizontal, 14).padding(.vertical, 8)
                if model.total > 0 {
                    HStack(spacing: 6) {
                        if model.searching { ProgressView().scaleEffect(0.7) }
                        Text(LF("已搜索 %@ / %@ 个源", "\(model.done)", "\(model.total)") + " · " + LF("%@ 个结果", "\(model.groups.reduce(0) { $0 + $1.items.count })"))
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                }
                results
            }
        }
        .navigationTitle(L("搜索影视"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if q.isEmpty, !initialQuery.isEmpty {
                run(initialQuery)
            }
            focused = q.isEmpty
        }
        .onDisappear { model.cancel() }
    }

    /// 2.6.2：搜索并记入历史
    private func run(_ text: String) {
        let k = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        q = k
        focused = false
        vod.searchHistory.add(k)
        model.search(k, sources: sources)
    }

    @ViewBuilder private var results: some View {
        if sources.isEmpty {
            Spacer()
            Text(L("没有可搜索的影视源")).foregroundColor(.secondary)
            Spacer()
        } else if model.groups.isEmpty && !model.searching && model.total == 0 {
            // 2.6.2：还没搜：显示搜索历史和豆瓣热搜，点一下就搜
            VODSearchSuggestions { run($0) }
        } else if model.groups.isEmpty {
            Spacer()
            if !model.searching && model.total > 0 { Text(LF("没有找到“%@”", q)).foregroundColor(.secondary) }
            Spacer()
        } else {
            List {
                ForEach(model.groups) { g in
                    Section {
                        ForEach(g.items) { it in
                            NavigationLink { VODDetailView(item: it) } label: { row(it) }
                        }
                    } header: {
                        HStack {
                            Text(g.source.name)
                            Spacer()
                            Text("\(g.items.count) · \(g.ms) ms").font(.caption2.monospacedDigit())
                        }
                    }
                }
                if !model.failed.isEmpty {
                    Section {
                        ForEach(model.failed.indices, id: \.self) { i in
                            HStack { Text(model.failed[i].0); Spacer(); Text(model.failed[i].1).foregroundColor(.secondary) }.font(.caption)
                        }
                    } header: { Text(L("没有结果或失败的源")) }
                }
            }
            .listStyle(.insetGrouped)
            .modifier(ClearList())
        }
    }

    private func row(_ it: VODItem) -> some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 54, height: 80)
                .overlay(PosterImage(url: it.pic))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(it.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                let meta = [it.year, it.area, it.typeName].filter { !$0.isEmpty }.joined(separator: " · ")
                if !meta.isEmpty { Text(meta).font(.caption).foregroundColor(.secondary).lineLimit(1) }
                if !it.remarks.isEmpty { Text(it.remarks).font(.caption2.weight(.semibold)).foregroundColor(.red).lineLimit(1) }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: 历史 / 收藏

struct VODLibraryView: View {
    @EnvironmentObject var vod: VODStore
    @ObservedObject private var dl = VODDownloads.shared
    @State private var tab = 0
    @State private var confirmClear = false
    /// 2.6.2：海报墙 / 列表（默认海报墙）
    @AppStorage("vodLibGrid") private var grid = true

    private var list: [VODRecord] { tab == 0 ? vod.history : vod.favorites }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text(L("播放记录")).tag(0)
                    Text(L("收藏")).tag(1)
                    Text(L("片单")).tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16).padding(.vertical, 8)
                if tab == 2 {
                    VODListsView()
                } else {
                // 2.5.0：离线下载入口 + 追剧更新提醒
                HStack(spacing: 10) {
                    NavigationLink { VODDownloadsView() } label: {
                        Label(dl.activeCount > 0 ? LF("下载（%@ 个进行中）", "\(dl.activeCount)") : L("下载"), systemImage: "arrow.down.circle")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .glassControl(.capsule, opacity: 0.45)
                    }
                    Spacer()
                    if tab == 1 {
                        Toggle(isOn: Binding(get: { vod.updateAlerts }, set: { v in
                            vod.updateAlerts = v
                            if v { VODRefresh.enable() }
                        })) { Text(L("追剧更新提醒")).font(.footnote) }
                        .fixedSize()
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 4)
                if list.isEmpty {
                    Spacer()
                    Text(tab == 0 ? L("还没有播放记录") : L("还没有收藏")).foregroundColor(.secondary)
                    Spacer()
                } else if grid {
                    // 2.6.2 海报墙：同一部剧只显示一张（不同源的同名影片合并成最近的一条）
                    VODPosterWall(items: VODPosterWall.from(list, history: tab == 0), onRemove: { w in
                        let name = VODMatch.normalize(w.item.name)
                        for r in list where r.id == w.id || (!name.isEmpty && VODMatch.normalize(r.name) == name) {
                            if tab == 0 { vod.removeHistory(r) } else { vod.removeFav(r) }
                        }
                    }, removeTitle: tab == 0 ? L("删除记录") : L("取消收藏"))
                } else {
                    List {
                        ForEach(list) { r in
                            NavigationLink { VODDetailView(item: r.stubItem) } label: { row(r) }
                        }
                        .onDelete { idx in
                            let rs = idx.map { list[$0] }
                            for r in rs { if tab == 0 { vod.removeHistory(r) } else { vod.removeFav(r) } }
                        }
                    }
                    .listStyle(.plain)
                    .modifier(ClearList())
                }
                }
            }
        }
        .navigationTitle(L("历史与收藏"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if tab != 2 {
                    Button { grid.toggle() } label: { Image(systemName: grid ? "list.bullet" : "square.grid.2x2") }
                        .accessibilityLabel(grid ? L("列表") : L("海报墙"))
                }
                if tab == 0 && !vod.history.isEmpty {
                    Button(L("清空")) { confirmClear = true }
                }
            }
        }
        .alert(L("清空播放记录？"), isPresented: $confirmClear) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) { vod.clearHistory() }
        }
    }

    private func row(_ r: VODRecord) -> some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 54, height: 80)
                .overlay(PosterImage(url: r.pic))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(r.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                if !r.episodeName.isEmpty {
                    Text(LF("看到 %@", r.episodeName) + (r.position > 0 ? " · " + VODPlayer.timeText(r.position) : ""))
                        .font(.caption).foregroundColor(.red).lineLimit(1)
                }
                Text([r.sourceName, Self.date(r.updated)].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                if r.duration > 0 {
                    ProgressView(value: r.progress).tint(.red).frame(maxWidth: 160)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    static func date(_ d: Date) -> String { fmt.string(from: d) }
}

/// 和 PressStyle 一样的按下效果，另外在手指按下时回调一次（用来提前预解析）
struct WarmPressStyle: ButtonStyle {
    let onPress: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.65), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed { onPress() }
            }
    }
}


// MARK: 源选择（底部 sheet：搜索 + 实际延迟排序 + 分组，不再长菜单滑动）
struct SourcePickerSheet: View {
    @EnvironmentObject var vod: VODStore
    @Environment(\.dismiss) private var dismiss
    @Binding var showAdd: Bool
    @Binding var showImport: Bool
    @State private var expanded: Set<String> = ["recent", "available"]

    private var recent: [VODSource] {
        vod.recentSourceIDs.compactMap { id in vod.enabledSources.first { $0.id == id } }
    }
    private var available: [VODSource] {
        // 2.6.8：可用 = 探测 ok 且未被播放判坏；排序按路分组 + 健康分（组内延迟截断 8000ms）
        vod.sortedByLatency(vod.enabledSources.filter { vod.isAvailable($0) && !vod.isBad($0) })
    }
    private var untested: [VODSource] {
        vod.enabledSources.filter { !vod.isAvailable($0) && !vod.latencyFailed.contains($0.id) && !vod.isBad($0) }
    }
    private var failedList: [VODSource] {
        vod.enabledSources.filter { vod.latencyFailed.contains($0.id) || vod.isBad($0) }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                List {
                    section("recent", L("最近使用"), recent)
                    section("available", L("可用 · 按延迟排序"), available)
                    section("untested", L("未测"), untested)
                    section("failed", L("失效"), failedList)
                    GlassSection {
                        Button { dismiss(); showAdd = true } label: { SettingRow(L("添加影视源"), "plus", .green) }
                        Button { dismiss(); showImport = true } label: { SettingRow(L("导入 TVBox 配置"), "square.and.arrow.down.fill", .indigo) }
                    }
                }
                .listStyle(.insetGrouped)
                .modifier(ClearList())
            }
            .background(AppBackground())
            .navigationTitle(L("选择影视源"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(L("完成")) { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .modifier(PickerDetents())
        // 2.6.10：选择界面不探测——这里是用户选择的地方，只显示已缓存的延迟/路标
        // （过期标旧值，不重新测）；自动检测与刷新只留在源管理/一键检测入口。
        // 此前出现时触发整单探测重排，已删。
        // 2.6.11：记一行打开事件，让零探测可验证（只显示缓存延迟条数，不触发任何探测）。
        .onAppear { VODLog.i("影视源", "选择影视源 打开（零探测）· 显示缓存延迟 \(vod.latency.count) 条") }
    }

    @ViewBuilder
    private func section(_ key: String, _ title: String, _ list: [VODSource]) -> some View {
        if !list.isEmpty {
            GlassSection {
                if expanded.contains(key) {
                ForEach(list) { s in
                    Button {
                        vod.selectSource(s.id)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.bold)).foregroundColor(.red)
                                .opacity(s.id == vod.currentSource?.id ? 1 : 0)
                                .frame(width: 18)
                            Text(s.name).font(.subheadline.weight(s.id == vod.currentSource?.id ? .bold : .medium))
                                .foregroundColor(.primary).lineLimit(1)
                            Spacer()
                            SourceLatencyBadge(ms: vod.latency[s.id],
                                         failed: vod.latencyFailed.contains(s.id) || vod.isBad(s),
                                         // 2.6.10：本界面永不探测，徽标永不转圈（只读缓存）
                                         testing: false,
                                         route: vod.latencyRoute[s.id] ?? "",
                                         stale: vod.latencyStale[s.id] ?? false,
                                         samples: vod.status[s.id]?.samples ?? 0)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                }
            } header: {
                Button {
                    if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
                } label: {
                    HStack {
                        Text(title)
                        Text("\(list.count)").foregroundColor(.secondary)
                        Spacer()
                        Image(systemName: expanded.contains(key) ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.bold)).foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// presentationDetents 是 iOS 16+，App 部署目标 iOS 15，低版本全屏 sheet
struct PickerDetents: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.presentationDetents([.medium, .large])
        } else {
            content
        }
    }
}
