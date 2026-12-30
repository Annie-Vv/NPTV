import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif

// 2.5.0：影视首页「热门」——豆瓣热门电影 / 电视剧（公开接口 j/search_subjects，需要 Referer + 浏览器 UA）。
// 点一部 = 用片名在影视源里搜索同名（快速搜索：参与快速搜索的源）。

struct VODDoubanItem: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var rate: String
    var cover: String
    var episodes: String

    /// 解析 {"subjects":[{id,title,rate,cover,episodes_info}]}
    static func parse(_ d: Data) -> [VODDoubanItem] {
        guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let list = o["subjects"] as? [[String: Any]] else { return [] }
        return list.compactMap { x in
            let t = VODText.str(x["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            return VODDoubanItem(id: VODText.str(x["id"]), title: t, rate: VODText.str(x["rate"]),
                                 cover: VODText.str(x["cover"]), episodes: VODText.str(x["episodes_info"]))
        }
    }
}

enum VODDouban {
    enum Kind: String, CaseIterable { case movie, tv
        var title: String { self == .movie ? L("热门电影") : L("热门剧集") }
    }

    static let referer = "https://movie.douban.com/"
    static let browserUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static func url(_ k: Kind, start: Int = 0, count: Int = 30) -> URL? {
        var c = URLComponents(string: "https://movie.douban.com/j/search_subjects")
        c?.queryItems = [URLQueryItem(name: "type", value: k.rawValue), URLQueryItem(name: "tag", value: "热门"),
                         URLQueryItem(name: "page_limit", value: String(count)), URLQueryItem(name: "page_start", value: String(start))]
        return c?.url
    }

    private static var mem: [Kind: (Date, [VODDoubanItem])] = [:]
    private static let lock = NSLock()
    private static func memGet(_ k: Kind) -> (Date, [VODDoubanItem])? { lock.lock(); defer { lock.unlock() }; return mem[k] }
    private static func memSet(_ k: Kind, _ v: [VODDoubanItem]) { lock.lock(); mem[k] = (Date(), v); lock.unlock() }

    /// 取热门榜；30 分钟内存缓存，失败时用磁盘里上一次的结果
    static func hot(_ k: Kind) async throws -> [VODDoubanItem] {
        let hit = memGet(k)
        if let hit, Date().timeIntervalSince(hit.0) < 1800 { return hit.1 }
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("douban-\(k.rawValue).json")
        do {
            guard let u = url(k) else { throw VODError.badURL }
            var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            req.setValue(referer, forHTTPHeaderField: "Referer")
            req.setValue(browserUA, forHTTPHeaderField: "User-Agent")
            let (d, r) = try await URLSession.shared.data(for: req)
            if let h = r as? HTTPURLResponse, h.statusCode != 200 { throw VODError.http(h.statusCode) }
            let items = VODDoubanItem.parse(d)
            guard !items.isEmpty else { throw VODError.empty }
            memSet(k, items)
            try? d.write(to: file, options: .atomic)
            return items
        } catch {
            if let d = try? Data(contentsOf: file) {
                let items = VODDoubanItem.parse(d)
                if !items.isEmpty { return items }
            }
            VODLog.w("热门", "豆瓣\(k.title)获取失败：\(VODService.describe(error))")
            throw error
        }
    }
}

#if canImport(SwiftUI)
/// 首页「热门」：豆瓣热门电影 / 剧集横排海报，点一部 → 快速搜索同名
struct VODDoubanSection: View {
    var onPick: (String) -> Void
    @State private var kind: VODDouban.Kind = .tv
    @State private var items: [VODDoubanItem] = []
    @State private var failed = false
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text(L("豆瓣热门")).font(.headline)
                Spacer()
                Picker("", selection: $kind) {
                    ForEach(VODDouban.Kind.allCases, id: \.self) { k in Text(k.title).tag(k) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
            }
            .padding(.horizontal, 16)
            if items.isEmpty {
                HStack {
                    if loading { ProgressView() }
                    else if failed {
                        Button(L("热门榜加载失败，点此重试")) { Task { await load() } }.font(.footnote)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(items) { it in
                            Button { onPick(it.title) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    ZStack(alignment: .topTrailing) {
                                        PosterImage(url: it.cover)
                                            .frame(width: 96, height: 136)
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        if !it.rate.isEmpty {
                                            Text(it.rate)
                                                .font(.caption2.weight(.bold)).foregroundColor(.white)
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(Color.orange.opacity(0.9), in: Capsule())
                                                .padding(4)
                                        }
                                    }
                                    Text(it.title).font(.caption).foregroundColor(.primary).lineLimit(1)
                                        .frame(width: 96, alignment: .leading)
                                    if !it.episodes.isEmpty {
                                        Text(it.episodes).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                            .frame(width: 96, alignment: .leading)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .task(id: kind) { await load() }
    }

    private func load() async {
        loading = true
        failed = false
        defer { loading = false }
        do { items = try await VODDouban.hot(kind) }
        catch { items = []; failed = true }
    }
}
#endif
