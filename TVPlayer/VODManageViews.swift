import SwiftUI
import UIKit

// 影视源管理：添加 / 编辑 / 删除 / 启用 / 排序 / 测速；TVBox 配置导入；解析接口管理；点播设置。

struct VODSourcesView: View {
    @EnvironmentObject var vod: VODStore
    @EnvironmentObject var store: Store
    @State private var editing: VODSource?
    @State private var showAdd = false
    @State private var showImport = false
    @State private var showParseAdd = false
    @State private var confirmHistory = false
    @State private var posterSize: Int64 = -1
    @State private var confirmDead = false

    var body: some View {
        ZStack {
            AppBackground()
            List {
                GlassSection {
                    if vod.sources.isEmpty {
                        Text(L("还没有影视源。点右上角“+”添加苹果CMS接口，或导入 TVBox 配置。"))
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    ForEach(vod.sources) { s in
                        sourceRow(s)
                            .contentShape(Rectangle())
                            .onTapGesture { editing = s }
                            .swipeActions(edge: .leading) {
                                Button { vod.test([s]) } label: { Label(L("测速"), systemImage: "speedometer") }.tint(.blue)
                            }
                    }
                    .onDelete { vod.removeSources(at: $0) }
                    .onMove { vod.moveSources(from: $0, to: $1) }
                } header: {
                    HStack {
                        Text(L("影视源"))
                        Spacer()
                        if !vod.sources.isEmpty {
                            Button { vod.checkAll() } label: {
                                Label(vod.checking || !vod.testing.isEmpty ? L("检测中…") : L("一键检测"), systemImage: "stethoscope").font(.caption.weight(.semibold))
                            }
                            .disabled(vod.checking || !vod.testing.isEmpty)
                        }
                    }
                } footer: {
                    Text(L("支持苹果CMS v10 采集接口（JSON 和 XML，例如 …/api.php/provide/vod/ 或 …/provide/vod/at/xml/）。左滑删除，右滑测速，点按编辑。"))
                }

                if !vod.status.isEmpty && !vod.checking {
                    healthSection
                }

                GlassSection {
                    Button { showImport = true } label: { SettingRow(L("导入 TVBox 配置"), "square.and.arrow.down.fill", .indigo) }
                } footer: {
                    Text(L("导入苹果CMS站点（type 0 / 1、实际是CMS接口的 type 3）、远程爬虫站点（type 4）和解析接口；jar / js 插件站点 iOS 无法运行，会被跳过。"))
                }

                GlassSection {
                    ForEach(vod.parses) { p in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).font(.subheadline.weight(.medium))
                                Text(p.url).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(get: { p.enabled }, set: { v in
                                if let i = vod.parses.firstIndex(where: { $0.id == p.id }) { vod.parses[i].enabled = v }
                            }))
                            .labelsHidden()
                        }
                    }
                    .onDelete { vod.parses.remove(atOffsets: $0) }
                    .onMove { vod.parses.move(fromOffsets: $0, toOffset: $1) }
                    Button { showParseAdd = true } label: { SettingRow(L("添加解析接口"), "plus", .green) }
                } header: {
                    Text(L("解析接口"))
                } footer: {
                    Text(L("剧集地址不是直接的视频地址（网页播放页）时，按顺序把“解析接口 + 剧集地址”请求一遍，取返回里的视频地址。直链总是优先直接播放。"))
                }

                GlassSection {
                    Toggle(isOn: $vod.autoNext) { SettingRow(L("自动播放下一集"), "forward.end.fill", .orange) }
                    Toggle(isOn: $vod.skipAds) { SettingRow(L("自动跳过插播广告"), "scissors", .pink) }
                    Button(role: .destructive) { confirmHistory = true } label: { Text(L("清空播放记录")) }
                        .disabled(vod.history.isEmpty)
                    Button {
                        Task {
                            await PosterCache.shared.clear()
                            await VODPageCache.shared.clear()
                            posterSize = 0
                        }
                    } label: {
                        SettingRow(L("清除海报缓存"), "photo.fill.on.rectangle.fill", .gray,
                                   value: posterSize < 0 ? "…" : CacheSize.text(posterSize))
                    }
                } header: { Text(L("点播")) }
            }
            .listStyle(.insetGrouped)
            .modifier(ClearList())
        }
        .navigationTitle(L("影视源"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !vod.sources.isEmpty { EditButton() }
                Button { showAdd = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $showAdd) { VODSourceEditView(source: nil).environmentObject(vod) }
        .sheet(item: $editing) { s in VODSourceEditView(source: s).environmentObject(vod) }
        .sheet(isPresented: $showImport) { VODImportView().environmentObject(vod).environmentObject(store) }
        .sheet(isPresented: $showParseAdd) { VODParseEditView().environmentObject(vod) }
        .alert(L("清空播放记录？"), isPresented: $confirmHistory) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) { vod.clearHistory() }
        }
        .alert(LF("删除 %@ 个失效源？", "\(vod.deadSources.count)"), isPresented: $confirmDead) {
            Button(L("取消"), role: .cancel) {}
            Button(L("删除"), role: .destructive) { vod.removeDeadSources() }
        } message: {
            Text(vod.deadSources.map { $0.name }.prefix(12).joined(separator: "、") + (vod.deadSources.count > 12 ? " …" : ""))
        }
        .task {
            let v = await Task.detached(priority: .utility) { PosterCache.diskSize() }.value
            posterSize = v
        }
    }

    /// 一键检测结果汇总 + 删除失效源（需要确认）
    private var healthSection: some View {
        let checked = vod.sources.filter { vod.status[$0.id] != nil }
        let ok = checked.filter { vod.status[$0.id]?.ok == true }
        let noSearch = ok.filter { vod.status[$0.id]?.noSearch == true }.count
        let dead = vod.deadSources
        func count(_ f: (VODService.Ping) -> Bool) -> Int { dead.filter { vod.status[$0.id].map(f) ?? false }.count }
        let html = count { $0.message == "html" }
        let tls = count { $0.message == "tls" }
        let timeout = count { $0.message == "timeout" }
        let http = count { $0.message.hasPrefix("HTTP") }
        let other = dead.count - html - tls - timeout - http
        return GlassSection {
            HStack(spacing: 14) {
                stat(L("可用"), ok.count, .green)
                stat(L("不支持搜索"), noSearch, .orange)
                stat(L("失效"), dead.count, .red)
            }
            .frame(maxWidth: .infinity)
            if !dead.isEmpty {
                let parts = [(L("返回网页"), html), ("HTTP", http), (L("超时"), timeout), ("TLS", tls), (L("其他"), other)]
                    .filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }
                Text(parts.joined(separator: " · ")).font(.caption).foregroundColor(.secondary)
                Button(role: .destructive) { confirmDead = true } label: {
                    Label(L("删除失效源"), systemImage: "trash")
                }
            }
        } header: {
            Text(L("检测结果"))
        } footer: {
            Text(L("“不支持搜索”的源仍可浏览，已自动不参与全局搜索。超时可能只是网络临时不好，删除前可再检测一次。"))
        }
    }

    private func stat(_ title: String, _ n: Int, _ c: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(n)").font(.title3.weight(.bold).monospacedDigit()).foregroundColor(c)
            Text(title).font(.caption2).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func sourceRow(_ s: VODSource) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(s.name).font(.subheadline.weight(.semibold)).foregroundColor(s.enabled ? .primary : .secondary)
                    if s.id == vod.currentSource?.id && s.enabled {
                        Text(L("当前")).font(.system(size: 9, weight: .bold)).foregroundColor(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.red))
                    }
                    if CMSAPI.isXML(s) || s.format == .xml { tag("XML") }
                    if s.isT4 { tag(L("远程爬虫")) }
                    if s.searchUnsupported { tag(L("不支持搜索")) } else if !s.searchable { tag(L("不搜索")) }
                }
                Text(s.api).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            if vod.testing.contains(s.id) {
                ProgressView().scaleEffect(0.8)
            } else if let p = vod.status[s.id] {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(VODErrorText.ping(p)).font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundColor(p.ok ? (p.ms < 1500 ? .green : .orange) : .red)
                    if p.ok && p.total > 0 { Text(LF("%@ 部", "\(p.total)")).font(.caption2).foregroundColor(.secondary) }
                }
            }
            Toggle("", isOn: Binding(get: { s.enabled }, set: { _ in vod.toggle(s) })).labelsHidden()
        }
        .padding(.vertical, 2)
    }

    private func tag(_ t: String) -> some View {
        Text(t).font(.system(size: 9, weight: .bold)).foregroundColor(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 0.6))
    }
}

// MARK: 添加 / 编辑源

struct VODSourceEditView: View {
    @EnvironmentObject var vod: VODStore
    @Environment(\.dismiss) private var dismiss
    let source: VODSource?
    @State private var name = ""
    @State private var api = ""
    @State private var format: VODSource.Format = .auto
    @State private var searchable = true
    @State private var testing = false
    @State private var result: VODService.Ping?
    @State private var dupe = false

    var body: some View {
        NavigationView {
            Form {
                GlassSection {
                    TextField(L("名称（可留空）"), text: $name)
                    TextField("https://…/api.php/provide/vod/", text: $api)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text(L("接口")) } footer: {
                    if dupe { Text(L("这个地址已经添加过了")).foregroundColor(.orange) }
                }
                GlassSection {
                    Picker(L("格式"), selection: $format) {
                        Text(L("自动识别")).tag(VODSource.Format.auto)
                        Text("JSON").tag(VODSource.Format.json)
                        Text("XML").tag(VODSource.Format.xml)
                    }
                    Toggle(L("参与全局搜索"), isOn: $searchable)
                }
                GlassSection {
                    Button {
                        Task { await test() }
                    } label: {
                        HStack {
                            Text(L("测试接口"))
                            Spacer()
                            if testing { ProgressView() }
                            else if let r = result {
                                Text(r.ok ? LF("可用 · %@ · %@ 部", VODErrorText.ping(r), "\(r.total)") : VODErrorText.ping(r))
                                    .foregroundColor(r.ok ? .green : .red)
                            }
                        }
                    }
                    .disabled(!valid || testing)
                }
            }
            .modifier(GlassForm())
            .navigationTitle(source == nil ? L("添加影视源") : L("编辑影视源"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(L("保存")) { save() }.disabled(!valid) }
            }
        }
        .onAppear {
            if let s = source {
                name = s.name; api = s.api; format = s.format; searchable = s.searchable
            } else if let clip = UIPasteboard.general.string, clip.lowercased().hasPrefix("http"),
                      clip.contains("provide/vod") || clip.contains("api.php") {
                api = clip.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private var trimmed: String { api.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { trimmed.lowercased().hasPrefix("http") && URL(string: trimmed) != nil }

    private func draft() -> VODSource {
        var s = source ?? VODSource(name: "", api: "")
        s.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.name.isEmpty { s.name = URL(string: trimmed)?.host ?? L("影视源") }
        s.api = trimmed
        s.format = format
        // 用户手动打开搜索：清掉“接口不支持搜索”的自动标记（下次搜索会重新判断）
        if searchable && !s.searchable { s.searchUnsupported = false }
        s.searchable = searchable
        return s
    }

    private func test() async {
        testing = true
        result = await VODService.ping(draft())
        testing = false
    }

    private func save() {
        if let _ = source {
            let d = draft()
            if vod.sources.contains(where: { $0.api == d.api && $0.id != d.id }) { dupe = true; return }
            vod.update(d)
            if let r = result { vod.status[d.id] = r }
        } else {
            guard vod.addSource(name: name, api: trimmed, format: format, searchable: searchable) else { dupe = true; return }
            if let s = vod.sources.last { vod.test([s]) }
        }
        dismiss()
    }
}

// MARK: 解析接口

struct VODParseEditView: View {
    @EnvironmentObject var vod: VODStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""

    var body: some View {
        NavigationView {
            Form {
                GlassSection {
                    TextField(L("名称（可留空）"), text: $name)
                    TextField("https://…/?url=", text: $url)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: {
                    Text(L("播放时请求“解析接口地址 + 剧集地址”，支持返回 JSON（url 字段）、m3u8 或含视频地址的网页。"))
                }
            }
            .modifier(GlassForm())
            .navigationTitle(L("添加解析接口"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("保存")) { vod.addParse(name: name, url: url); dismiss() }
                        .disabled(!url.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http"))
                }
            }
        }
    }
}

// MARK: TVBox 导入

struct VODImportView: View {
    @EnvironmentObject var vod: VODStore
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0
    @State private var url = ""
    @State private var text = ""
    @State private var loading = false
    @State private var error: String?
    @State private var parsed: TVBoxImport?
    @State private var parsedBase: URL?
    @State private var importParses = true
    @State private var importLives = false
    @State private var summary: VODStore.ImportSummary?
    @State private var liveAdded = 0

    var body: some View {
        NavigationView {
            Form {
                if let s = summary {
                    doneSection(s)
                } else if let r = parsed {
                    if r.isRepoList { repoSection(r) } else { previewSection(r) }
                } else {
                    inputSection
                }
            }
            .modifier(GlassForm())
            .navigationTitle(L("导入 TVBox 配置"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(summary == nil ? L("取消") : L("完成")) { dismiss() }
                }
                // NPTV: ToolbarContentBuilder 里的 if 要 iOS 16，条件放进 item 内部（iOS 15 可用）
                ToolbarItem(placement: .confirmationAction) {
                    if summary == nil, let r = parsed, !r.isRepoList {
                        Button(L("导入")) { apply(r) }.disabled(r.sources.isEmpty && (r.parses.isEmpty || !importParses) && (r.lives.isEmpty || !importLives))
                    }
                }
            }
        }
    }

    private var inputSection: some View {
        Group {
            GlassSection {
                Picker("", selection: $mode) {
                    Text(L("配置地址")).tag(0)
                    Text(L("粘贴内容")).tag(1)
                }
                .pickerStyle(.segmented)
                if mode == 0 {
                    TextField("https://…", text: $url)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } else {
                    TextEditor(text: $text)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 180)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            } footer: {
                Text(L("支持 JSON（可带注释）、Base64、图片包装的配置，以及多仓库列表。"))
            }
            GlassSection {
                Button {
                    Task { await load() }
                } label: {
                    HStack {
                        Text(L("读取配置"))
                        Spacer()
                        if loading { ProgressView() }
                    }
                }
                .disabled(loading || (mode == 0 ? !url.lowercased().hasPrefix("http") : text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                if let e = error { Text(e).font(.footnote).foregroundColor(.orange) }
            }
        }
        .onAppear {
            if url.isEmpty, let c = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), c.lowercased().hasPrefix("http"), !c.contains(" ") {
                url = c
            }
        }
    }

    private func repoSection(_ r: TVBoxImport) -> some View {
        GlassSection {
            ForEach(r.repos, id: \.self) { repo in
                Button {
                    url = repo.url
                    mode = 0
                    parsed = nil
                    Task { await load() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(repo.name).foregroundColor(.primary)
                        Text(repo.url).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                    }
                }
            }
        } header: { Text(L("这是多仓库列表，选一个仓库")) }
    }

    @ViewBuilder private func previewSection(_ r: TVBoxImport) -> some View {
        GlassSection {
            Text(LF("%@ 个可用影视源，已跳过 %@ 个安卓插件源", "\(r.sources.count)", "\(r.skippedSites)"))
                .font(.subheadline.weight(.semibold))
            if r.salvaged > 0 || r.remote > 0 {
                Text(LF("其中 %@ 个由插件站点转换为苹果CMS接口，%@ 个远程爬虫（type 4）", "\(r.salvaged)", "\(r.remote)"))
                    .font(.footnote).foregroundColor(.secondary)
            }
            if r.skippedSites > 0 {
                let parts = [(L("jar 插件"), r.skippedJar), ("js（drpy）", r.skippedJS), (L("其他"), r.skippedOther)]
                    .filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }
                Text(parts.joined(separator: " · ")).font(.footnote.weight(.medium)).foregroundColor(.secondary)
                Text(L("jar / js 爬虫只能在安卓上运行。要在 iOS 上看这些站点，需要一台运行爬虫的服务器（把它们转成 type 4 远程接口）。")).font(.footnote).foregroundColor(.secondary)
            }
        }
        if !r.sources.isEmpty {
            GlassSection {
                ForEach(r.sources) { s in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(s.name)
                            if s.isT4 { Text(L("远程爬虫")).font(.caption2).foregroundColor(.blue) }
                            if vod.sources.contains(where: { $0.api == s.api && $0.ext == s.ext }) {
                                Text(L("已存在")).font(.caption2).foregroundColor(.secondary)
                            }
                        }
                        Text(s.api).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                    }
                }
            } header: { Text(L("影视源")) }
        }
        if !r.parses.isEmpty || r.skippedParses > 0 {
            GlassSection {
                if !r.parses.isEmpty {
                    Toggle(LF("导入 %@ 个解析接口", "\(r.parses.count)"), isOn: $importParses)
                }
                if r.skippedParses > 0 {
                    Text(LF("已跳过 %@ 个网页嗅探解析（iOS 不支持）", "\(r.skippedParses)")).font(.footnote).foregroundColor(.secondary)
                }
            } header: { Text(L("解析接口")) }
        }
        if !r.lives.isEmpty {
            GlassSection {
                Toggle(LF("把 %@ 个直播源加到订阅", "\(r.lives.count)"), isOn: $importLives)
                ForEach(r.lives, id: \.self) { l in
                    Text(l.url).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            } header: { Text(L("直播")) }
        }
        GlassSection {
            Button(L("重新选择")) { parsed = nil; error = nil }
        }
    }

    private func doneSection(_ s: VODStore.ImportSummary) -> some View {
        GlassSection {
            Label(LF("新增 %@ 个影视源", "\(s.added)"), systemImage: "checkmark.circle.fill").foregroundColor(.green)
            if s.duplicate > 0 { Text(LF("%@ 个已存在，未重复添加", "\(s.duplicate)")) }
            if s.parses > 0 { Text(LF("新增 %@ 个解析接口", "\(s.parses)")) }
            if liveAdded > 0 { Text(LF("新增 %@ 个直播订阅", "\(liveAdded)")) }
            if s.skipped > 0 {
                Text(LF("已跳过 %@ 个安卓插件源", "\(s.skipped)"))
                Text(L("此类源依赖安卓插件，iOS 无法运行")).font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let data: Data
            var base: URL?
            if mode == 0 {
                let t = url.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let u = URL(string: t) ?? URL(string: t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t) else {
                    error = L("地址无效"); return
                }
                data = try await VODService.fetchConfig(u)
                base = u
            } else {
                data = Data(text.utf8)
            }
            var r = try TVBoxConfig.parse(data, base: base)
            // 插件站点里转换出来的CMS接口：先实际请求确认能用
            if !r.salvagedIDs.isEmpty { r = await VODService.verifySalvaged(r) }
            parsedBase = base
            importLives = false
            parsed = r
        } catch TVBoxConfig.Failure.notConfig {
            error = L("没有识别出 TVBox 配置（内容不是 JSON / Base64 / 图片包装的配置）")
        } catch {
            self.error = VODErrorText.text(error)
        }
    }

    private func apply(_ r: TVBoxImport) {
        // 配置里的去广告规则（和 TVBox / FongMi 一样按主机名 + 正则识别插播广告）
        VODAdRules.store(r.adRules)
        var s = vod.apply(r, includeParses: importParses)
        if !importParses { s.parses = 0 }
        if importLives {
            for l in r.lives where !store.subscriptions.contains(where: { $0.url == l.url }) {
                store.addSubscription(name: l.name, url: l.url)
                liveAdded += 1
            }
        }
        summary = s
    }
}
