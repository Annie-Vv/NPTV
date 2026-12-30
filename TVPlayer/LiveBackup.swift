import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 2.5.0：备份 / 恢复（H6）。备份 = 订阅（含 UA / Referer / 节目单 / 自动刷新）、收藏、最近、首选线路、自建分组、
/// 隐藏分组 / 家长锁、线路排序、节目预约、通用设置，以及影视的源 / 解析 / 收藏 / 历史等（所有 vod 开头的设置）。
/// 不包含：更新器缓存、中转 token（安全起见不写进备份文件）、缓存文件。
enum LiveBackup {
    static let format = "nptv-backup"
    static let version = 1

    /// 要备份的 UserDefaults 键
    static func keys() -> [String] {
        let ud = UserDefaults.standard
        var k = Store.backupKeys
        for key in ud.dictionaryRepresentation().keys.sorted() where key.hasPrefix("vod") {
            let l = key.lowercased()
            if l.contains("token") || l.contains("secret") || l.contains("password") { continue }
            if !k.contains(key) { k.append(key) }
        }
        return k
    }

    /// 生成备份 JSON
    static func make() -> Data? {
        let ud = UserDefaults.standard
        var defs: [String: String] = [:]
        for key in keys() {
            guard let v = ud.object(forKey: key) else { continue }
            if let d = try? PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) {
                defs[key] = d.base64EncodedString()
            }
        }
        var root: [String: Any] = [
            "format": format,
            "version": version,
            "created": ISO8601DateFormatter().string(from: Date()),
            "app": (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "",
            "defaults": defs,
        ]
        // 方便人看的订阅列表（恢复时不用它）
        if let d = ud.data(forKey: "subs"), let subs = try? JSONDecoder().decode([Subscription].self, from: d) {
            root["subscriptions"] = subs.map { ["name": $0.name, "url": $0.isLocalFile ? "(本地文件) " + (URL(string: $0.url)?.lastPathComponent ?? "") : $0.url] }
        }
        root["favorites"] = ud.stringArray(forKey: "fav") ?? []
        return try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    struct Parsed {
        var defaults: [String: Any]
        var created: String
        var subscriptions: Int
        var favorites: Int
        var hasVOD: Bool
    }

    /// 读取并校验备份文件
    static func parse(_ data: Data) -> Parsed? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["format"] as? String) == format,
              let defs = root["defaults"] as? [String: String] else { return nil }
        var out: [String: Any] = [:]
        for (k, b64) in defs {
            guard let d = Data(base64Encoded: b64),
                  let v = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) else { continue }
            out[k] = v
        }
        var subs = 0
        if let d = out["subs"] as? Data, let s = try? JSONDecoder().decode([Subscription].self, from: d) { subs = s.count }
        let favs = (out["fav"] as? [String])?.count ?? 0
        return Parsed(defaults: out, created: root["created"] as? String ?? "", subscriptions: subs, favorites: favs,
                      hasVOD: out.keys.contains { $0.hasPrefix("vod") })
    }

    /// 写回 UserDefaults 并让直播立即生效（影视的数据重新打开 App 后生效）
    @MainActor static func apply(_ p: Parsed, store: Store) {
        let ud = UserDefaults.standard
        for (k, v) in p.defaults { ud.set(v, forKey: k) }
        store.reloadFromDefaults()
        ReminderCenter.shared.reloadFromDefaults()
    }

    /// 读文件（Files 里选的 / 别的 App 分享进来的）
    static func read(_ url: URL) -> Data? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try? Data(contentsOf: url)
    }

    static var defaultFilename: String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        return "NPTV-备份-\(f.string(from: Date()))"
    }
}

/// fileExporter 用的 JSON 文档
struct NPTVBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// 直播源文件类型（m3u / m3u8 / txt）
enum LiveFileTypes {
    static var sources: [UTType] {
        var t: [UTType] = [.plainText, .text]
        for ext in ["m3u", "m3u8", "txt"] { if let u = UTType(filenameExtension: ext) { t.append(u) } }
        t.append(.data)
        return t
    }
}

/// 设置 › 备份与恢复
struct BackupRestoreView: View {
    @EnvironmentObject var store: Store
    private enum ImportMode { case backup, source }
    @State private var exporting = false
    @State private var doc = NPTVBackupDocument(data: Data())
    @State private var importing = false
    @State private var mode: ImportMode = .backup
    @State private var pending: LiveBackup.Parsed?
    @State private var confirmRestore = false
    @State private var message: String?

    var body: some View {
        Form {
            GlassSection {
                Button {
                    if let d = LiveBackup.make() {
                        doc = NPTVBackupDocument(data: d)
                        exporting = true
                    } else {
                        message = L("生成备份失败")
                    }
                } label: {
                    Label(L("导出备份文件"), systemImage: "square.and.arrow.up")
                }
                Button {
                    mode = .backup
                    importing = true
                } label: {
                    Label(L("从备份文件恢复"), systemImage: "arrow.counterclockwise.circle")
                }
            } header: {
                Text(L("备份与恢复"))
            } footer: {
                Text(L("备份包含直播订阅（含 UA / Referer / 节目单 / 自动刷新设置）、收藏、最近观看、首选线路、自建分组、隐藏分组与家长锁、节目预约、播放设置，以及影视源、解析接口、影视收藏和播放记录。备份文件可以存到“文件”里的 iCloud 云盘，换机或重装后从那里恢复。本地导入的直播源文件不在备份里，需要重新导入。"))
            }
            GlassSection {
                Button {
                    mode = .source
                    importing = true
                } label: {
                    Label(L("从文件导入直播源（m3u / txt）"), systemImage: "doc.badge.plus")
                }
            } footer: {
                Text(L("从“文件”（含 iCloud 云盘、隔空投送收到的文件）选择 m3u / txt，会复制到 App 里并添加为一个订阅。"))
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("备份与恢复"))
        .background(
            Color.clear.frame(width: 0, height: 0)
                .fileExporter(isPresented: $exporting, document: doc, contentType: .json,
                              defaultFilename: LiveBackup.defaultFilename) { r in
                    switch r {
                    case .success: message = L("备份已导出")
                    case .failure(let e): message = LF("导出失败：%@", e.localizedDescription)
                    }
                }
                .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                    Button(L("好"), role: .cancel) {}
                }
        )
        .overlay(
            Color.clear.frame(width: 0, height: 0)
                .fileImporter(isPresented: $importing,
                              allowedContentTypes: mode == .backup ? [.json, .data] : LiveFileTypes.sources,
                              allowsMultipleSelection: false) { r in
                    guard case .success(let urls) = r, let u = urls.first else { return }
                    switch mode {
                    case .backup:
                        guard let d = LiveBackup.read(u), let p = LiveBackup.parse(d) else {
                            message = L("不是有效的 NPTV 备份文件")
                            return
                        }
                        pending = p
                        confirmRestore = true
                    case .source:
                        if let err = store.importLocalSource(u) { message = err } else { message = L("已导入并切换到这个直播源") }
                    }
                }
                .alert(L("恢复这个备份？"), isPresented: $confirmRestore) {
                    Button(L("取消"), role: .cancel) { pending = nil }
                    Button(L("恢复"), role: .destructive) {
                        if let p = pending {
                            LiveBackup.apply(p, store: store)
                            message = p.hasVOD ? L("已恢复。影视源等影视数据需要重新打开 App 后生效。") : L("已恢复")
                        }
                        pending = nil
                    }
                } message: {
                    if let p = pending {
                        Text(LF("备份时间：%@\n订阅 %@ 个，收藏 %@ 个。当前的订阅、收藏和设置会被备份里的内容覆盖。",
                                p.created.isEmpty ? "—" : p.created, "\(p.subscriptions)", "\(p.favorites)"))
                    }
                }
        )
    }
}
