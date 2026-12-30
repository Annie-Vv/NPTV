import SwiftUI
import UIKit
import UniformTypeIdentifiers

// 2.6.2 影视界面：片单（想看 / 在追 / 看完 + 自建）、收藏 / 历史海报墙、搜索历史和豆瓣热搜

extension VODListEntry {
    init(item: VODItem) {
        self.init(sourceID: item.sourceID, vodID: item.vodID, name: item.name, pic: item.pic, remarks: item.remarks)
    }
    init(record r: VODRecord) {
        self.init(sourceID: r.sourceID, vodID: r.vodID, name: r.name, pic: r.pic, remarks: r.remarks)
    }
    var stubItem: VODItem {
        var i = VODItem(sourceID: sourceID, vodID: vodID, name: name)
        i.pic = pic
        i.remarks = remarks
        return i
    }
}

extension VODList {
    var icon: String {
        switch kind {
        case .want: return "bookmark"
        case .watching: return "play.tv"
        case .done: return "checkmark.circle"
        case .custom: return "list.bullet.rectangle"
        }
    }
    var displayName: String { builtin ? L(name) : name }
}

// MARK: 详情页：加入片单

struct VODListMenu: View {
    @EnvironmentObject var vod: VODStore
    let item: VODItem

    private var entry: VODListEntry { VODListEntry(item: item) }

    var body: some View {
        let inLists = vod.lists.lists(containing: entry.id)
        Menu {
            ForEach(vod.lists.lists) { l in
                Button { vod.lists.toggle(l.id, entry) } label: {
                    Label(l.displayName, systemImage: inLists.contains { $0.id == l.id } ? "checkmark" : l.icon)
                }
            }
            Divider()
            Button { NamePrompt.ask(title: L("新建片单")) { n in if let id = vod.lists.create(n) { vod.lists.toggle(id, entry) } } } label: { Label(L("新建片单…"), systemImage: "plus") }
        } label: {
            Image(systemName: inLists.isEmpty ? "text.badge.plus" : "text.badge.checkmark")
                .foregroundColor(inLists.isEmpty ? .primary : PlayerTheme.current.color)
        }
    }
}

// MARK: 海报墙（收藏 / 历史 / 片单共用）

struct VODPosterWallItem: Identifiable {
    var id: String
    var item: VODItem
    var progress: Double?
    var caption: String
}

struct VODPosterWall: View {
    let items: [VODPosterWallItem]
    var onRemove: ((VODPosterWallItem) -> Void)? = nil
    var removeTitle = L("删除")

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Orientation.isPad ? 130 : 102), spacing: 12)], spacing: 14) {
                ForEach(items) { w in
                    NavigationLink { VODDetailView(item: w.item) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            PosterCard(item: w.item, progress: w.progress)
                            if !w.caption.isEmpty {
                                Text(w.caption).font(.caption2).foregroundColor(.red).lineLimit(1)
                            }
                        }
                    }
                    .buttonStyle(PressStyle())
                    .contextMenu {
                        if let r = onRemove {
                            Button(role: .destructive) { r(w) } label: { Label(removeTitle, systemImage: "trash") }
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }

    /// 同一部剧只显示一张：按规范化片名去重（保留最近的一条）
    static func dedupe(_ records: [VODRecord]) -> [VODRecord] {
        var seen = Set<String>()
        var out: [VODRecord] = []
        for r in records.sorted(by: { $0.updated > $1.updated }) {
            let k = VODMatch.normalize(r.name)
            if seen.insert(k.isEmpty ? r.id : k).inserted { out.append(r) }
        }
        return out
    }

    static func from(_ records: [VODRecord], history: Bool) -> [VODPosterWallItem] {
        dedupe(records).map { r in
            VODPosterWallItem(id: r.id, item: r.stubItem, progress: history && r.duration > 0 ? r.progress : nil,
                              caption: history && !r.episodeName.isEmpty ? LF("看到 %@", r.episodeName) : "")
        }
    }
}

// MARK: 片单列表

struct VODListsView: View {
    @EnvironmentObject var vod: VODStore
    @State private var importing = false
    @State private var note: String?

    var body: some View {
        List {
            GlassSection {
                ForEach(vod.lists.lists) { l in
                    NavigationLink { VODListDetailView(listID: l.id) } label: {
                        HStack {
                            Label(l.displayName, systemImage: l.icon)
                            Spacer()
                            Text("\(l.items.count)").foregroundColor(.secondary).font(.subheadline.monospacedDigit())
                        }
                    }
                    .deleteDisabled(l.builtin)
                }
                .onDelete { idx in
                    for i in idx where vod.lists.lists.indices.contains(i) { vod.lists.delete(vod.lists.lists[i].id) }
                }
                Button { NamePrompt.ask(title: L("新建片单")) { n in if vod.lists.create(n) == nil { note = L("名称为空或已存在") } } } label: { Label(L("新建片单"), systemImage: "plus") }
            } header: { Text(L("片单")) } footer: {
                Text(L("想看 / 在追 / 看完三选一，自建片单不受影响。在影片详情页右上角加入。片单会随“备份与恢复”一起备份。"))
            }
            GlassSection {
                Button { export() } label: { Label(L("导出片单"), systemImage: "square.and.arrow.up") }
                Button { importing = true } label: { Label(L("导入片单"), systemImage: "square.and.arrow.down") }
            } header: { Text(L("导出 / 导入")) } footer: {
                if let n = note { Text(n) } else { Text(L("导出为 JSON 文件；导入时和现有片单合并，同名片单合并条目、同一部影片不重复。")) }
            }
        }
        .listStyle(.insetGrouped)
        .modifier(ClearList())
        .background(
            Color.clear.frame(width: 0, height: 0)
                .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .plainText, .data], allowsMultipleSelection: false) { r in
                    guard case .success(let urls) = r, let u = urls.first else { return }
                    let ok = u.startAccessingSecurityScopedResource()
                    defer { if ok { u.stopAccessingSecurityScopedResource() } }
                    guard let d = try? Data(contentsOf: u), d.count < 8_000_000, let l = VODListsData.decode(d) else {
                        note = L("不是 NPTV 导出的片单文件"); return
                    }
                    let before = vod.lists.lists.reduce(0) { $0 + $1.items.count }
                    var m = vod.lists
                    m.merge(l)
                    vod.lists = m
                    let after = m.lists.reduce(0) { $0 + $1.items.count }
                    note = LF("已导入，新增 %@ 部", "\(after - before)")
                }
        )
    }

    private func export() {
        guard let d = vod.lists.encoded(), let s = String(data: d, encoding: .utf8),
              let u = SharePresenter.tempFile("NPTV-片单.json", s) else { return }
        SharePresenter.share([u])
    }
}

struct VODListDetailView: View {
    @EnvironmentObject var vod: VODStore
    let listID: UUID
    @AppStorage("vodLibGrid") private var grid = true

    private var list: VODList? { vod.lists.lists.first { $0.id == listID } }

    var body: some View {
        ZStack {
            AppBackground()
            if let l = list {
                if l.items.isEmpty {
                    Text(L("片单是空的。在影片详情页右上角可以加入。")).foregroundColor(.secondary).padding()
                } else if grid {
                    VODPosterWall(items: l.items.map { VODPosterWallItem(id: $0.id, item: $0.stubItem, progress: progress($0), caption: "") },
                                  onRemove: { w in vod.lists.remove(w.id, from: listID) }, removeTitle: L("移出片单"))
                } else {
                    List {
                        ForEach(l.items) { e in
                            NavigationLink { VODDetailView(item: e.stubItem) } label: {
                                HStack(spacing: 12) {
                                    Color.clear.frame(width: 54, height: 80)
                                        .overlay(PosterImage(url: e.pic))
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(e.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                        Text([vod.source(e.sourceID)?.name ?? "", VODLibraryView.date(e.added)].filter { !$0.isEmpty }.joined(separator: " · "))
                                            .font(.caption2).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                        .onDelete { idx in for i in idx where l.items.indices.contains(i) { vod.lists.remove(l.items[i].id, from: listID) } }
                    }
                    .listStyle(.plain)
                    .modifier(ClearList())
                }
            }
        }
        .navigationTitle(list?.displayName ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button { grid.toggle() } label: { Image(systemName: grid ? "list.bullet" : "square.grid.2x2") }
                if let l = list, !l.builtin {
                    Button { NamePrompt.ask(title: L("重命名片单"), initial: l.name) { n in vod.lists.rename(listID, to: n) } } label: { Image(systemName: "pencil") }
                }
            }
        }
    }

    private func progress(_ e: VODListEntry) -> Double? {
        guard let r = vod.record(e.sourceID, e.vodID), r.duration > 0 else { return nil }
        return r.progress
    }
}

// MARK: 搜索历史 + 热搜（影视）

struct VODSearchSuggestions: View {
    @EnvironmentObject var vod: VODStore
    let onPick: (String) -> Void
    @State private var hot: [String] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !vod.searchHistory.items.isEmpty {
                    HStack {
                        Text(L("搜索历史")).font(.headline)
                        Spacer()
                        Button(L("清空")) { vod.searchHistory.clear() }.font(.footnote)
                    }
                    SearchChips(items: vod.searchHistory.items, onPick: onPick, onRemove: { vod.searchHistory.remove($0) })
                }
                if !hot.isEmpty {
                    Text(L("豆瓣热搜")).font(.headline)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], alignment: .leading, spacing: 10) {
                        ForEach(hot.indices, id: \.self) { i in
                            Button { onPick(hot[i]) } label: {
                                HStack(spacing: 8) {
                                    Text("\(i + 1)").font(.subheadline.weight(.bold).monospacedDigit())
                                        .foregroundColor(i < 3 ? .red : .secondary).frame(width: 22, alignment: .leading)
                                    Text(hot[i]).font(.subheadline).foregroundColor(.primary).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
        }
        .task {
            guard hot.isEmpty else { return }
            async let tv = try? VODDouban.hot(.tv)
            async let mv = try? VODDouban.hot(.movie)
            let (a0, b0) = await (tv, mv)
            let a = a0 ?? [], b = b0 ?? []
            var out: [String] = []
            var seen = Set<String>()
            // 剧集、电影交替，各取前 10
            for i in 0..<10 {
                for list in [a, b] where list.indices.contains(i) {
                    let t = list[i].title
                    if seen.insert(t).inserted { out.append(t) }
                }
            }
            hot = out
        }
    }
}

/// 历史记录胶囊：点一下搜索，长按 / 点叉删除
struct SearchChips: View {
    let items: [String]
    let onPick: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(items, id: \.self) { q in
                HStack(spacing: 4) {
                    Button { onPick(q) } label: {
                        Text(q).font(.footnote).foregroundColor(.primary).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button { onRemove(q) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundColor(.secondary)
                    }
                    .accessibilityLabel(L("删除"))
                }
                .padding(.horizontal, 11).padding(.vertical, 7)
                .glassControl(.capsule, opacity: 0.4)
            }
        }
    }
}

/// 输入名称的弹窗（iOS 15 也能用的 UIAlertController；SwiftUI alert 里的输入框要 iOS 16）
enum NamePrompt {
    @MainActor static func ask(title: String, initial: String = "", placeholder: String = L("片单名称"), done: @escaping (String) -> Void) {
        let a = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = placeholder; $0.text = initial; $0.clearButtonMode = .whileEditing }
        a.addAction(UIAlertAction(title: L("取消"), style: .cancel))
        a.addAction(UIAlertAction(title: L("好"), style: .default) { _ in
            let t = a.textFields?.first?.text ?? ""
            if !t.trimmingCharacters(in: .whitespaces).isEmpty { done(t) }
        })
        guard let (top, _) = SharePresenter.topController() else { return }
        top.present(a, animated: true)
    }
}
