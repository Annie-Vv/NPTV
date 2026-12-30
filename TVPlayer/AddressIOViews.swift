import SwiftUI
import UIKit
import UniformTypeIdentifiers

// 2.6.0：直播订阅 / 影视配置地址的导入导出（和 2.5.0 的整体备份恢复分开，互不影响）。
// 导出：全部或多选，纯文本（名称,地址）或 JSON（带订阅级设置），复制 / 分享 / 存成文件。
// 导入：剪贴板粘贴、「文件」App 选 .txt / .json、扫码；按地址去重，导入后不切换当前订阅。

enum AddressScope: String {
    case live, vod
    var title: String { self == .live ? L("直播订阅") : L("影视配置地址") }
}

// MARK: - 数据

extension Store {
    /// 可导出的直播订阅（本地文件订阅只在这台设备上有效，不导出）
    func liveAddressEntries() -> [AddressEntry] {
        subscriptions.filter { !$0.isLocalFile }.map { s in
            var e = AddressEntry(name: s.name, url: s.url, kind: .live)
            if !s.ua.isEmpty { e.ua = s.ua }
            if !s.referer.isEmpty { e.referer = s.referer }
            if !s.epgURL.isEmpty { e.epg = s.epgURL }
            e.autoRefreshHours = s.autoRefreshHours
            return e
        }
    }

    /// 导入直播订阅：已有的地址跳过；不切换当前订阅
    func importLiveAddresses(_ items: [AddressEntry]) -> (added: Int, skipped: Int) {
        let list = items.filter { $0.kind == nil || $0.kind == .live }
            .map { e -> AddressEntry in
                var e = e
                if !e.url.lowercased().hasPrefix("file://") { e.url = CMSAPI.normalize(e.url) }
                return e
            }
            .filter { $0.url.lowercased().hasPrefix("http") }
        let m = AddressIO.merge(list, existing: subscriptions.map { $0.url })
        var subs = subscriptions
        for e in m.added {
            var n = e.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if n.isEmpty { n = URL(string: e.url)?.host ?? LF("订阅 %@", "\(subs.count + 1)") }
            var s = Subscription(name: n, url: e.url)
            s.ua = e.ua ?? ""
            s.referer = e.referer ?? ""
            s.epgURL = e.epg ?? ""
            if let h = e.autoRefreshHours, [-1, 0, 6, 12, 24].contains(h) { s.autoRefreshHours = h }
            subs.append(s)
        }
        if subs != subscriptions { subscriptions = subs }
        return (m.added.count, items.count - m.added.count)
    }
}

extension VODStore {
    /// 可导出的影视地址：配置订阅（带同步设置）+ 手动添加的苹果CMS 源
    func vodAddressEntries() -> [AddressEntry] {
        var out: [AddressEntry] = []
        for c in configs where c.canSync {
            var e = AddressEntry(name: c.name, url: c.url, kind: .config)
            e.autoSync = c.autoSync
            e.importParses = c.importParses
            e.importLives = c.importLives
            out.append(e)
        }
        for s in sources where s.configID.isEmpty {
            out.append(AddressEntry(name: s.name, url: s.api, kind: .source))
        }
        return out
    }

    /// 导入影视地址：TVBox 配置地址记成配置订阅并在后台同步一次，苹果CMS 接口加成影视源；已有的跳过；不切换当前源
    func importVODAddresses(_ items: [AddressEntry]) -> (added: Int, skipped: Int) {
        let list = items.filter { $0.kind != .live && $0.url.lowercased().hasPrefix("http") }
        let existing = configs.map { $0.url } + sources.map { $0.api }
        let m = AddressIO.merge(list, existing: existing)
        var newConfigs: [UUID] = []
        var added = 0
        for e in m.added {
            switch AddressIO.vodKind(e) {
            case .source:
                if addSource(name: e.name, api: e.url) { added += 1 }
            default:
                var n = e.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if n.isEmpty { n = URL(string: TVBoxConfig.splitKey(e.url).url)?.host ?? L("配置") }
                var c = VODConfigSubscription(url: e.url, name: n)
                c.autoSync = e.autoSync ?? true
                c.importParses = e.importParses ?? true
                c.importLives = e.importLives ?? false
                configs.append(c)
                newConfigs.append(c.id)
                added += 1
            }
        }
        if !newConfigs.isEmpty {
            Task { for id in newConfigs { await self.syncConfig(id) } }
        }
        return (added, items.count - added)
    }
}

// MARK: - 系统分享 / 存成文件

@MainActor
enum SharePresenter {
    static func topController() -> (UIViewController, UIWindow)? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
              var top = win.rootViewController else { return nil }
        while let p = top.presentedViewController, !p.isBeingDismissed { top = p }
        return (top, win)
    }

    static func share(_ items: [Any]) {
        guard let (top, win) = topController(), !(top is UIActivityViewController) else { return }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = win
            pop.sourceRect = CGRect(x: win.bounds.midX, y: win.bounds.maxY - 140, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }

    /// 存到「文件」App（系统文件选择器，选保存位置）
    static func saveToFiles(_ url: URL) {
        guard let (top, _) = topController() else { return }
        let vc = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        top.present(vc, animated: true)
    }

    /// 写一个临时文件（分享 / 存文件用）
    static func tempFile(_ name: String, _ text: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent(name)
        do { try text.data(using: .utf8)?.write(to: u, options: .atomic); return u } catch { return nil }
    }
}

// MARK: - 导出

struct AddressExportSheet: View {
    let scope: AddressScope
    let items: [AddressEntry]
    init(scope: AddressScope, items: [AddressEntry]) { self.scope = scope; self.items = items }
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<Int> = []
    @State private var json = false
    @State private var toast: String?

    private var chosen: [AddressEntry] { items.indices.filter { selected.contains($0) }.map { items[$0] } }
    private var output: String {
        json ? AddressIO.exportJSON(chosen, scope: scope.rawValue) : AddressIO.exportText(chosen)
    }
    private var fileName: String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let base = scope == .live ? "NPTV-live" : "NPTV-vod"
        return "\(base)-\(f.string(from: Date())).\(json ? "json" : "txt")"
    }

    var body: some View {
        NavigationView {
            Form {
                GlassSection {
                    Picker("", selection: $json) {
                        Text(L("纯文本")).tag(false)
                        Text("JSON").tag(true)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(json ? L("JSON 带名称、地址和订阅设置（UA / Referer / 节目单 / 自动刷新、配置同步选项），不含缓存，可在另一台设备的 NPTV 导入。")
                              : L("每行一条：名称,地址（没有名称只写地址），其他播放器也能直接粘贴。"))
                }
                GlassSection {
                    if items.isEmpty {
                        Text(L("没有可导出的地址")).font(.footnote).foregroundColor(.secondary)
                    }
                    ForEach(items.indices, id: \.self) { i in
                        Button {
                            if selected.contains(i) { selected.remove(i) } else { selected.insert(i) }
                        } label: {
                            HStack(spacing: 10) {
                                SelectCircle(on: selected.contains(i))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(items[i].name.isEmpty ? (URL(string: items[i].url)?.host ?? items[i].url) : items[i].name)
                                        .foregroundColor(.primary).lineLimit(1)
                                    Text(items[i].url).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if items[i].kind == .source {
                                    Text(L("影视源")).font(.caption2).foregroundColor(.secondary)
                                } else if items[i].kind == .config {
                                    Text(L("配置")).font(.caption2).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(LF("已选 %@ / %@", "\(selected.count)", "\(items.count)"))
                        Spacer()
                        if !items.isEmpty {
                            Button(selected.count == items.count ? L("全不选") : L("全选")) {
                                selected = selected.count == items.count ? [] : Set(items.indices)
                            }
                            .font(.caption.weight(.semibold)).buttonStyle(.borderless)
                        }
                    }
                }
                GlassSection {
                    Button { UIPasteboard.general.string = output; flash(LF("已复制 %@ 条", "\(chosen.count)")) } label: {
                        Label(L("复制到剪贴板"), systemImage: "doc.on.doc")
                    }
                    Button {
                        if let u = SharePresenter.tempFile(fileName, output) { SharePresenter.share([u]) }
                    } label: { Label(L("分享"), systemImage: "square.and.arrow.up") }
                    Button {
                        if let u = SharePresenter.tempFile(fileName, output) { SharePresenter.saveToFiles(u) }
                    } label: { Label(json ? L("存成 .json 文件") : L("存成 .txt 文件"), systemImage: "folder") }
                }
                .disabled(chosen.isEmpty)
                if scope == .live {
                    GlassSection {} footer: { Text(L("本地文件订阅只在这台设备上有效，不导出。")) }
                }
            }
            .modifier(GlassForm())
            .navigationTitle(LF("导出%@", scope.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("完成")) { dismiss() } }
            }
            .overlay(alignment: .bottom) {
                if let t = toast {
                    Text(t).font(.footnote.weight(.semibold)).foregroundColor(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.75)))
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            .onAppear { if selected.isEmpty { selected = Set(items.indices) } }
        }
        .navigationViewStyle(.stack)
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation { if toast == s { toast = nil } } }
    }
}

// MARK: - 导入

struct AddressImportSheet: View {
    let scope: AddressScope
    /// 初始内容（扫码得到的多条地址等）
    var initialText: String = ""
    let onImport: ([AddressEntry]) -> (added: Int, skipped: Int)
    init(scope: AddressScope, initialText: String = "", onImport: @escaping ([AddressEntry]) -> (added: Int, skipped: Int)) {
        self.scope = scope; self.initialText = initialText; self.onImport = onImport
    }
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var pickingFile = false
    @State private var scanning = false
    @State private var error: String?
    @State private var result: (added: Int, skipped: Int)?

    private var parsed: [AddressEntry] {
        AddressIO.parse(text).filter { e in
            scope == .live ? (e.kind == nil || e.kind == .live) : e.kind != .live
        }
    }
    private var looksLikePlaylist: Bool {
        if case .liveText = QRPayload.classify(text) { return true }
        return false
    }
    private var looksLikeConfig: Bool {
        if case .vodText = QRPayload.classify(text) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // 多仓 JSON（urls / storeHouse）可以直接导入地址；单个配置 JSON 走「导入 TVBox 配置」
            return !(t.contains("\"urls\"") || t.contains("\"storeHouse\""))
        }
        return false
    }

    var body: some View {
        NavigationView {
            Form {
                if let r = result {
                    GlassSection {
                        VStack(spacing: 8) {
                            Image(systemName: r.added > 0 ? "checkmark.circle.fill" : "info.circle.fill")
                                .font(.system(size: 34)).foregroundColor(r.added > 0 ? .green : .orange)
                            Text(LF("新增 %@ 条、跳过 %@ 条", "\(r.added)", "\(r.skipped)")).font(.headline)
                            Text(scope == .live ? L("没有切换当前订阅，到订阅列表点一下即可使用。")
                                                : L("配置地址已加入配置订阅，正在后台同步；当前影视源没有切换。"))
                                .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                    }
                } else {
                    GlassSection {
                        TextEditor(text: $text)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 170)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        HStack(spacing: 10) {
                            Button {
                                if let s = UIPasteboard.general.string { text = text.isEmpty ? s : text + "\n" + s }
                            } label: { Label(L("粘贴"), systemImage: "doc.on.clipboard") }
                            Spacer()
                            Button { pickingFile = true } label: { Label(L("文件"), systemImage: "folder") }
                            Spacer()
                            Button { scanning = true } label: { Label(L("扫码"), systemImage: "qrcode.viewfinder") }
                        }
                        .buttonStyle(.borderless)
                        .font(.subheadline.weight(.medium))
                    } footer: {
                        Text(L("每行一条地址，支持「名称,地址」「名称 地址」、一行多个地址（空格或逗号隔开）、NPTV 导出的 JSON、TVBox 多仓 JSON（urls）。已存在的地址会跳过。"))
                    }
                    GlassSection {
                        if looksLikePlaylist {
                            Text(L("这是频道列表内容，不是订阅地址。请在「配置」里用「从文件导入 m3u / txt」。"))
                                .font(.footnote).foregroundColor(.orange)
                        } else if looksLikeConfig {
                            Text(L("这是一份 TVBox 配置内容，请用「导入 TVBox 配置 › 粘贴内容」。"))
                                .font(.footnote).foregroundColor(.orange)
                        } else {
                            Text(LF("识别到 %@ 条地址", "\(parsed.count)")).font(.footnote).foregroundColor(.secondary)
                            ForEach(Array(parsed.prefix(30).enumerated()), id: \.offset) { _, e in
                                VStack(alignment: .leading, spacing: 1) {
                                    if !e.name.isEmpty { Text(e.name).font(.caption.weight(.medium)) }
                                    Text(e.url).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                }
                            }
                            if parsed.count > 30 { Text("…").foregroundColor(.secondary) }
                        }
                        if let e = error { Text(e).font(.footnote).foregroundColor(.orange) }
                    }
                }
            }
            .modifier(GlassForm())
            .navigationTitle(LF("导入%@", scope.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? L("取消") : L("完成")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if result == nil {
                        Button(L("导入")) { result = onImport(parsed) }
                            .disabled(parsed.isEmpty || looksLikePlaylist || looksLikeConfig)
                    }
                }
            }
            .sheet(isPresented: $scanning) {
                QRScanSheet(title: L("扫码导入")) { s in text = text.isEmpty ? s : text + "\n" + s }
            }
            .background(
                Color.clear.frame(width: 0, height: 0)
                    .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.plainText, .json, .text, .data], allowsMultipleSelection: false) { r in
                        guard case .success(let urls) = r, let u = urls.first else { return }
                        let ok = u.startAccessingSecurityScopedResource()
                        defer { if ok { u.stopAccessingSecurityScopedResource() } }
                        guard let d = try? Data(contentsOf: u), d.count < 4_000_000,
                              let s = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) else {
                            error = L("读取文件失败"); return
                        }
                        error = nil
                        text = s
                    }
            )
            .onAppear { if text.isEmpty && !initialText.isEmpty { text = initialText } }
        }
        .navigationViewStyle(.stack)
    }
}
