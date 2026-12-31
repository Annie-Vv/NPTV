import SwiftUI
import UIKit

// 2.6.3 影视首页：海报精选（大海报轮播）+ 热门电影 / 热门剧集（大海报横排）
// 2.6.6：海报精选改为全屏海报——顶满屏幕高度，顶栏盖在它上面（见 VODViews.heroTop）；
// 翻页改临界阻尼弹簧，信息块随新页淡入（减弱动态效果时都直接显示，无动画）。
// 风格：深色近黑、黑白灰 + 一个克制的暖金强调色、细线、留白；动效安静（淡入、轻微上浮、视差缩小变暗），
// 不弹跳、不发光。海报和列表不上玻璃，只有按钮用玻璃。
// 数据：豆瓣公开热门榜（VODDouban.hot，只读、无 key、失败静默）；点海报 = 在自己的影视源里搜同名。
// 豆瓣拿不到数据时整个精选区不显示，影视源浏览照常。

// MARK: - 安静的动效

enum Quiet {
    /// 系统“减弱动态效果”打开时一律不做动画
    static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
    static var fade: Animation? { reduceMotion ? nil : .easeOut(duration: 0.45) }
    static var slide: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.8) }
    /// 2.6.6：轮播翻页——临界阻尼弹簧（response 0.6、无回弹、不弹跳），比 0.8s 匀速滑动更顺；
    /// 减弱动态效果时无动画。slide 保留，供回到顶部等处继续用。
    static var heroSlide: Animation? { reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 1.0) }
    /// 克制的强调色：暖金（只用在小字、指示条、选中描边）
    static let accent = Color(red: 0.83, green: 0.71, blue: 0.50)
    static func haptic() {
        let g = UIImpactFeedbackGenerator(style: .light)
        g.impactOccurred()
    }
}

/// 第一次出现时轻轻淡入、上浮 14pt（只做一次，滑回来不再重复）
struct RevealOnAppear: ViewModifier {
    var delay: Double = 0
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 14)
            .onAppear {
                guard !shown else { return }
                if Quiet.reduceMotion { shown = true; return }
                withAnimation(.easeOut(duration: 0.5).delay(delay)) { shown = true }
            }
    }
}

extension View {
    func revealOnAppear(delay: Double = 0) -> some View { modifier(RevealOnAppear(delay: delay)) }
}

// MARK: - 数据

struct VODFeaturedItem: Identifiable, Hashable {
    let item: VODDoubanItem
    let kind: VODDouban.Kind
    var id: String { kind.rawValue + "-" + item.id + "-" + item.title }
}

@MainActor
final class VODFeaturedModel: ObservableObject {
    @Published private(set) var movies: [VODDoubanItem] = []
    @Published private(set) var shows: [VODDoubanItem] = []
    @Published private(set) var loaded = false
    /// 2.6.4：轮播 8 张海报各自的豆瓣详情（评分/类型/主演/简介），按海报 id 存；
    /// 走 VODDoubanDetail 现有 7 天缓存，不重复请求；拿不到时对应海报只显示片名和评分
    @Published private(set) var details: [String: DoubanInfo] = [:]
    private var loading = false

    var isEmpty: Bool { movies.isEmpty && shows.isEmpty }

    /// 海报精选：电影、剧集各取前 4，交替排
    var heroes: [VODFeaturedItem] {
        NPTV263Logic.interleave(Array(movies.prefix(4)).map { VODFeaturedItem(item: $0, kind: .movie) },
                                Array(shows.prefix(4)).map { VODFeaturedItem(item: $0, kind: .tv) }, max: 8)
    }

    func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        async let m = try? VODDouban.hot(.movie)
        async let t = try? VODDouban.hot(.tv)
        let mm = await m ?? []
        let tt = await t ?? []
        withAnimation(Quiet.fade) {
            movies = mm
            shows = tt
            loaded = true
        }
        // 2.6.4：轮播海报的详情在后台补（不挡海报显示，到一条显示一条）
        Task { await loadDetails() }
    }

    /// 轮播 8 张海报各查一次豆瓣详情（VODDoubanDetail 自带 7 天缓存 + 请求去重）
    func loadDetails() async {
        for f in heroes {
            guard details[f.item.id] == nil else { continue }
            if let info = await VODDoubanDetail.shared.info(title: f.item.title, year: "") {
                details[f.item.id] = info
            }
        }
    }
}

// MARK: - 2.6.6 全屏海报：纯布局逻辑
// TESTABLE-START（本段只用 Foundation，不依赖 SwiftUI；v266hero 测试用脚本提取本段编译，
// 测全屏高度 / 顶栏覆盖淡出 / 翻页与信息块动效选择；改动本段后同步改测试）
enum VODHeroLayout {
    /// 旧版固定高度（2.6.3–2.6.5）：手机宽 × 1.2（上限 560），宽屏 460
    static func legacyHeight(for width: Double) -> Double {
        width > 600 ? 460 : min(width * 1.2, 560)
    }
    /// 2.6.6 全屏高度：海报顶满屏幕高度；拿不到屏幕高度时回退到旧版固定高度
    static func heroHeight(screenHeight: Double, width: Double) -> Double {
        screenHeight > 0 ? screenHeight : legacyHeight(for: width)
    }
    /// 顶栏以覆盖层盖在海报上，不再占一行的 in-flow 位置
    static let headerOverlaysHero = true
    /// 顶栏从海报顶部开始覆盖（不下移、不留顶边距）
    static let headerOverlayTopInset: Double = 0
    /// 顶栏后方罩在顶部的透明度：未滚动时最深（0.5），随顶栏一起在 0→120pt 内淡出；
    /// 与 VODViews 里顶栏罩的 0.5 底色 × collapsing 透明度是同一笔账
    static func headerScrimOpacity(offset: Double) -> Double {
        0.5 * NPTV263Logic.headerOpacity(offset)
    }
    /// 动效选择：减弱动态效果 → 无动画；否则翻页用临界阻尼弹簧、信息块用淡入
    /// （只有这三种：无弹跳、无霓虹、无卡通动效）
    enum Motion: String, CaseIterable { case none, spring, crossfade }
    static func advanceMotion(reduceMotion: Bool) -> Motion { reduceMotion ? .none : .spring }
    static func infoMotion(reduceMotion: Bool) -> Motion { reduceMotion ? .none : .crossfade }
}
// TESTABLE-END

// MARK: - 海报精选（大海报轮播）

/// 2.6.6：全屏海报——海报顶满屏幕高度（width × 屏幕高），顶栏盖在它上面（见 VODViews.heroTop），
/// 不再是顶栏下面一行固定高度的横条。视差（慢跟、轻微缩小变暗）保留。
struct VODHeroCarousel: View {
    @ObservedObject var model: VODFeaturedModel
    var onPick: (String) -> Void
    /// 影视首页 ScrollView 的坐标空间名（量滚动距离做视差）
    static let space = "vodHomeScroll"
    @State private var index = 0

    /// 页面宽度（由影视首页量好传进来）
    var width: CGFloat
    /// 屏幕高度（由影视首页的 GeometryReader 量好传进来）：海报顶满这个高度
    var screenHeight: CGFloat

    var body: some View {
        let list = model.heroes
        let w = max(width, 1)
        let h = Self.height(for: w, screenHeight: screenHeight)
        GeometryReader { g in
            let minY = g.frame(in: .named(Self.space)).minY
            let up = max(0, -minY)
            let p = min(up / max(h, 1), 1)
            pager(list, w: w, h: h)
                // 往上滑：大海报慢一点跟着走（视差），轻微缩小、慢慢变暗
                .scaleEffect(Quiet.reduceMotion ? 1 : 1 - p * 0.06, anchor: .bottom)
                .offset(y: Quiet.reduceMotion ? 0 : up * 0.35)
                .overlay(Color.black.opacity(Double(p) * 0.6).allowsHitTesting(false))
        }
        .frame(width: w, height: h)
        .clipped()
        // 低频自动翻页：6 秒一张；页面不在屏幕上（切走标签 / 进详情）时 task 自动取消
        // 手动滑一张后重新计时（id 里带 index）
        .task(id: "\(list.count)-\(index)") {
            let c = NPTV263Logic.clampHeroIndex(index, count: list.count)
            if c != index { index = c; return }
            guard list.count > 1 else { return }
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if Task.isCancelled { return }
            withAnimation(Quiet.heroSlide) { index = NPTV263Logic.nextHeroIndex(current: index, count: list.count) }
        }
    }

    /// 2.6.6 全屏高度：顶满屏幕高度（见 VODHeroLayout.heroHeight）；拿不到屏幕高度时回退旧版固定高度
    static func height(for w: CGFloat, screenHeight: CGFloat) -> CGFloat {
        CGFloat(VODHeroLayout.heroHeight(screenHeight: Double(screenHeight), width: Double(w)))
    }

    private func pager(_ list: [VODFeaturedItem], w: CGFloat, h: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            TabView(selection: $index) {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, f in
                    page(f, w: w, h: h).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(width: w, height: h)
            // 细线页码
            HStack(spacing: 5) {
                ForEach(0..<list.count, id: \.self) { i in
                    Capsule()
                        .fill(i == index ? Quiet.accent : Color.white.opacity(0.28))
                        .frame(width: i == index ? 18 : 8, height: 2)
                }
            }
            .animation(Quiet.fade, value: index)
            .padding(.trailing, 20).padding(.bottom, 26)
        }
    }

    @ViewBuilder
    private func page(_ f: VODFeaturedItem, w: CGFloat, h: CGFloat) -> some View {
        let wide = w > 600
        ZStack(alignment: .bottomLeading) {
            Color.black
            if wide {
                // 宽屏：背景用同一张海报放大虚化，左边放完整海报，右边文字
                PosterImage(url: NPTV263Logic.doubanPoster(f.item.cover, .medium), name: "")
                    .frame(width: w, height: h).clipped()
                    .blur(radius: 28).opacity(0.55)
            } else {
                PosterImage(url: NPTV263Logic.doubanPoster(f.item.cover, .large), name: f.item.title, maxWidth: 1200)
                    .frame(width: w, height: h).clipped()
            }
            // 2.6.6：全屏海报底部罩加深、暗区拉长——画布变高后亮海报更多，
            // 片名 / 评分 / 类型 / 主演 / 简介 / 播放按钮都要压得住
            LinearGradient(stops: [.init(color: .black.opacity(0.0), location: 0.30),
                                   .init(color: .black.opacity(0.30), location: 0.55),
                                   .init(color: .black.opacity(0.65), location: 0.75),
                                   .init(color: .black.opacity(0.95), location: 1.0)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            HStack(alignment: .bottom, spacing: 22) {
                if wide {
                    PosterImage(url: NPTV263Logic.doubanPoster(f.item.cover, .large), name: f.item.title, maxWidth: 700)
                        .frame(width: 240, height: 360)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
                }
                // 2.6.6：信息块随新页淡入（减弱动态效果时直接显示，见 RevealOnAppear / Quiet.reduceMotion）
                info(f).revealOnAppear()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 22)
        }
        .frame(width: w, height: h)
        .contentShape(Rectangle())
        .onTapGesture { onPick(f.item.title) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    /// 2.6.4：图 1 全屏大海报的信息排版——大片名（36 粗体）、绿豆标 + 大号评分数字、
    /// 类型/年份行、主演一行、简介两行省略；详情拿不到时只显示片名和评分，不留空位。
    /// 点海报 / 点播放按钮 = 在自己的影视源里搜同名（保留）。
    private func info(_ f: VODFeaturedItem) -> some View {
        let detail = model.details[f.item.id]
        return VStack(alignment: .leading, spacing: 9) {
            Text(f.item.title)
                .font(.system(size: 36, weight: .bold))
                .foregroundColor(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            HStack(spacing: 8) {
                if let r = NPTV264Logic.rateText(f.item.rate) {
                    Text(L("豆"))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 22, height: 22)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color(red: 0.0, green: 0.62, blue: 0.25)))
                    Text(r)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundColor(.white)
                }
                Text(f.kind == .movie ? L("电影") : L("剧集"))
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.leading, 2)
                if !f.item.episodes.isEmpty {
                    Text(f.item.episodes)
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
            // 类型 / 年份行（图 1）：豆瓣详情的 genres + year；拿不到该行隐藏，不留空位
            if let d = detail,
               let meta = NPTV264Logic.metaLine(kind: f.kind == .movie ? L("电影") : L("剧集"),
                                                genres: d.genres, year: d.year) {
                HStack(spacing: 6) {
                    Image(systemName: "tag.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(meta)
                }
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.75))
                .lineLimit(1)
            }
            // 主演一行：前 5 个
            if let d = detail, let cast = NPTV264Logic.castLine(actors: d.actors) {
                Text(L("主演：") + cast)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1)
            }
            // 简介：两行省略
            if let s = detail?.summary, !s.isEmpty {
                Text(s)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.65))
                    .lineLimit(2)
            }
            Button { onPick(f.item.title) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill").font(.system(size: 12, weight: .semibold))
                    Text(L("找片源播放")).font(.subheadline.weight(.medium))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .glassBG(.capsule)
            }
            .buttonStyle(PressStyle())
            .padding(.top, 4)
            Text(L("来源：豆瓣"))
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.4))
        }
        .frame(maxWidth: 460, alignment: .leading)
    }
}

// MARK: - 热门电影 / 热门剧集（大海报横排）

struct VODHotRows: View {
    @ObservedObject var model: VODFeaturedModel
    var onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            if !model.movies.isEmpty { row(L("热门电影"), model.movies) }
            if !model.shows.isEmpty { row(L("热门剧集"), model.shows) }
        }
    }

    private func row(_ title: String, _ items: [VODDoubanItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title3.weight(.semibold))
                Spacer()
                Text(L("来源：豆瓣")).font(.caption2).foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                        Button { onPick(it.title) } label: { poster(it) }
                            .buttonStyle(PressStyle())
                            .revealOnAppear(delay: Double(min(i, 5)) * 0.05)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .revealOnAppear()
    }

    private func poster(_ it: VODDoubanItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(url: NPTV263Logic.doubanPoster(it.cover, .medium), name: it.title)
                .frame(width: 132, height: 198)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            Text(it.title)
                .font(.footnote.weight(.medium))
                .foregroundColor(.primary)
                .lineLimit(1)
                .frame(width: 132, alignment: .leading)
            HStack(spacing: 4) {
                Text(L("豆瓣")).foregroundColor(.secondary)
                if let r = NPTV263Logic.rateText(it.rate) {
                    Text(r).foregroundColor(Quiet.accent).fontWeight(.semibold)
                }
                if !it.episodes.isEmpty {
                    Text(it.episodes).foregroundColor(.secondary).lineLimit(1)
                }
            }
            .font(.caption2)
            .frame(width: 132, alignment: .leading)
        }
    }
}
