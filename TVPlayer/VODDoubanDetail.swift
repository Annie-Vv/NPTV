import Foundation
import SwiftUI

// 2.6.0：影视详情补全（豆瓣评分 / 简介 / 导演演员 / 类型）。
// 只读豆瓣公开页面：j/subject_suggest 找片 → movie.douban.com/subject/<id>/ 解析，不需要任何密钥；
// 找不到 / 失败都静默（不显示卡片），结果缓存 7 天（没找到的缓存 1 天），不重复请求。

actor VODDoubanDetail {
    static let shared = VODDoubanDetail()

    private struct Entry: Codable { var at: Date; var info: DoubanInfo? }
    private var mem: [String: Entry] = [:]
    private var loaded = false
    private var inflight: [String: Task<DoubanInfo?, Never>] = [:]
    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    private static var file: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("douban-detail.json")
    }

    func info(title: String, year: String) async -> DoubanInfo? {
        let key = DoubanParse.cleanTitle(title) + "|" + year
        guard !DoubanParse.cleanTitle(title).isEmpty else { return nil }
        if !loaded { load() }
        if let e = mem[key] {
            let ttl: TimeInterval = e.info == nil ? 86400 : 7 * 86400
            if Date().timeIntervalSince(e.at) < ttl { return e.info }
        }
        if let t = inflight[key] { return await t.value }
        let t = Task { await Self.fetch(title: title, year: year) }
        inflight[key] = t
        let r = await t.value
        inflight[key] = nil
        mem[key] = Entry(at: Date(), info: r)
        save()
        return r
    }

    private static func fetch(title: String, year: String) async -> DoubanInfo? {
        do {
            var c = URLComponents(string: "https://movie.douban.com/j/subject_suggest")
            c?.queryItems = [URLQueryItem(name: "q", value: title)]
            guard let su = c?.url else { return nil }
            let d = try await get(su, ua: VODDouban.browserUA)
            guard let best = DoubanParse.best(DoubanParse.suggestions(d), title: title, year: year),
                  let pu = URL(string: "https://movie.douban.com/subject/\(best.id)/") else { return nil }
            let html = try await get(pu, ua: desktopUA)
            guard let s = String(data: html, encoding: .utf8) else { return nil }
            var info = DoubanParse.subject(s, id: best.id)
            if info.title.isEmpty { info.title = best.title }
            if info.year.isEmpty { info.year = best.year }
            return info.isEmpty ? nil : info
        } catch {
            return nil
        }
    }

    private static func get(_ u: URL, ua: String) async throws -> Data {
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue(VODDouban.referer, forHTTPHeaderField: "Referer")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (d, r) = try await URLSession.shared.data(for: req)
        if let h = r as? HTTPURLResponse, h.statusCode != 200 { throw VODError.http(h.statusCode) }
        return d
    }

    private func load() {
        loaded = true
        guard let d = try? Data(contentsOf: Self.file),
              let m = try? JSONDecoder().decode([String: Entry].self, from: d) else { return }
        mem = m.filter { Date().timeIntervalSince($0.value.at) < 7 * 86400 }
    }

    private func save() {
        if mem.count > 400 {
            let keep = mem.sorted { $0.value.at > $1.value.at }.prefix(300)
            mem = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if let d = try? JSONEncoder().encode(mem) { try? d.write(to: Self.file, options: .atomic) }
    }
}

/// 详情页 / 播放页里的豆瓣卡片：评分、类型、导演演员；影视源没给简介 / 演员时用豆瓣的补上
struct VODDoubanCard: View {
    let item: VODItem
    @AppStorage("vodDoubanDetail") private var enabled = true
    @State private var info: DoubanInfo?
    @State private var expanded = false

    init(item: VODItem) { self.item = item }

    var body: some View {
        Group {
            if enabled, let i = info {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(L("豆瓣")).font(.caption.weight(.bold)).foregroundColor(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color(red: 0.2, green: 0.6, blue: 0.3)))
                        if !i.rating.isEmpty {
                            Image(systemName: "star.fill").font(.caption).foregroundColor(.orange)
                            Text(i.rating).font(.headline.monospacedDigit())
                            if !i.votes.isEmpty { Text(LF("%@ 人评价", i.votes)).font(.caption).foregroundColor(.secondary) }
                        } else {
                            Text(L("暂无评分")).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    if !i.genres.isEmpty {
                        Text(([i.year].filter { !$0.isEmpty } + i.genres).joined(separator: " · ")).font(.caption).foregroundColor(.secondary)
                    }
                    if !i.directors.isEmpty, item.director.isEmpty { line(L("导演"), i.directors.joined(separator: " / ")) }
                    if !i.actors.isEmpty, item.actor.isEmpty { line(L("主演"), i.actors.joined(separator: " / ")) }
                    if !i.summary.isEmpty, item.content.trimmingCharacters(in: .whitespacesAndNewlines).count < 20 {
                        Text(i.summary).font(.subheadline).foregroundColor(.primary.opacity(0.8))
                            .lineLimit(expanded ? nil : 4)
                            .fixedSize(horizontal: false, vertical: true)
                        if i.summary.count > 80 {
                            Button(expanded ? L("收起") : L("展开")) { withAnimation { expanded.toggle() } }
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)))
                .transition(.opacity)
            }
        }
        .task(id: item.name + "|" + item.year) {
            guard enabled else { return }
            let r = await VODDoubanDetail.shared.info(title: item.name, year: item.year)
            withAnimation { info = r }
        }
    }

    private func line(_ k: String, _ v: String) -> some View {
        (Text(k + "：").foregroundColor(.secondary) + Text(v).foregroundColor(.primary.opacity(0.85)))
            .font(.caption).lineLimit(2)
    }
}
