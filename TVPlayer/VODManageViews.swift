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
    @State private var selectingSources = false
    @State private var selectedSources = Set<UUID>()
    @State private var confirmDeleteSources = false
    @State private var selectingParses = false
    @State private var selectedParses = Set<UUID>()
    @State private var confirmDeleteParses = false
    @State private var relayText = ""
    @State private var relayTesting = false
    @State private var relayResult: String?
    @State private var relayStage = ""
    @State private var relayTask: Task<Void, Never>?
    @State private var relayRun = 0
    @State private var tab = 0
    @State private var expandedGroups: Set<String> = ["available"]
    @State private var deletingConfig: VODConfigSubscription?
    /// 2.6.0：扫码导入 / 地址批量导入导出
    @State private var scanning = false
    @State private var importReq: VODImportReq?
    @State private var addrImport: AddrImportReq?
    @State private var addrExport = false
    @State private var scanNote: String?
    @State private var scannedLive: String?

    private var filteredSources: [VODSource] {
        // 2.6.8：按路分组 + 健康分排序（组内延迟截断 8000ms）
        vod.sortedByLatency(vod.sources)
    }
    private var filteredParses: [VODParse] { vod.parses }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    Picker("", selection: $tab) {
                        Text(L("影视源")).tag(0)
                        Text(L("解析接口")).tag(1)
                        Text(L("中转")).tag(2)
                    }
                    .pickerStyle(.segmented)
                    actionBar
                }
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
            List {
                if tab == 0 { sourcesSections }
                else if tab == 1 { parsesSection }
                else { relaySections }
            }
            .listStyle(.insetGrouped)
            .modifier(ClearList())
            }
        }
        .navigationTitle(L("影视源"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !vod.sources.isEmpty { EditButton() }
                Button { showAdd = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $showAdd) { VODSourceEditView(source: nil).environmentObject(vod).environmentObject(store) }
        .sheet(item: $editing) { s in VODSourceEditView(source: s).environmentObject(vod).environmentObject(store) }
        .sheet(isPresented: $showImport) { VODImportView().environmentObject(vod).environmentObject(store) }
        .sheet(isPresented: $showParseAdd) { VODParseEditView().environmentObject(vod) }
        .sheet(isPresented: $scanning) { QRScanSheet(title: L("扫码导入配置")) { handleScan($0) } }
        .sheet(item: $importReq) { r in VODImportView(initialURL: r.url, initialText: r.text).environmentObject(vod).environmentObject(store) }
        .sheet(item: $addrImport) { r in AddressImportSheet(scope: .vod, initialText: r.text) { vod.importVODAddresses($0) } }
        .sheet(isPresented: $addrExport) { AddressExportSheet(scope: .vod, items: vod.vodAddressEntries()) }
        .alert(scanNote ?? "", isPresented: Binding(get: { scanNote != nil }, set: { if !$0 { scanNote = nil } })) {
            Button(L("好"), role: .cancel) {}
        }
        .confirmationDialog(L("这像是直播订阅地址"), isPresented: Binding(get: { scannedLive != nil }, set: { if !$0 { scannedLive = nil } }),
                            titleVisibility: .visible, presenting: scannedLive) { u in
            Button(L("加到直播订阅")) {
                let r = store.importLiveAddresses([AddressEntry(name: "", url: u, kind: .live)])
                scanNote = LF("新增 %@ 条、跳过 %@ 条", "\(r.added)", "\(r.skipped)")
            }
            Button(L("当作 TVBox 配置读取")) { importReq = VODImportReq(url: u, text: "") }
            Button(L("取消"), role: .cancel) {}
        } message: { u in Text(u) }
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
        .alert(LF("删除所选 %@ 个影视源？", "\(selectedSources.count)"), isPresented: $confirmDeleteSources) {
            Button(L("取消"), role: .cancel) {}
            Button(L("删除"), role: .destructive) {
                vod.removeSources(ids: selectedSources)
                selectedSources = []
                selectingSources = false
            }
        } message: {
            Text(L("删掉当前影视源会自动切到下一个可用源。"))
        }
        .alert(LF("删除所选 %@ 个解析接口？", "\(selectedParses.count)"), isPresented: $confirmDeleteParses) {
            Button(L("取消"), role: .cancel) {}
            Button(L("删除"), role: .destructive) {
                vod.removeParses(ids: selectedParses)
                selectedParses = []
                selectingParses = false
            }
        }
        // 2.3.2：切到“中转”就自动测试一次连接（改地址保存 / 恢复默认后也会自动测），不用再手动点
        .onChange(of: tab) { t in if t == 2 { runRelayTest() } }
        .onDisappear { relayTask?.cancel() }
        .task {
            relayText = VODDoH.relayEndpoint ?? "off"
            if tab == 2 { runRelayTest() }
            let v = await Task.detached(priority: .utility) { PosterCache.diskSize() }.value
            posterSize = v
        }
    }


    @ViewBuilder private var sourcesSections: some View {
                GlassSection {
                    if vod.sources.isEmpty {
                        Text(L("还没有影视源。点右上角“+”添加苹果CMS接口，或导入 TVBox 配置。"))
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    sourceGroup("available", L("可用 · 按延迟排序"), filteredSources.filter { vod.isAvailable($0) && !vod.isBad($0) })
                    sourceGroup("untested", L("未测"), filteredSources.filter { !vod.isAvailable($0) && !vod.latencyFailed.contains($0.id) && !vod.isBad($0) })
                    sourceGroup("failed", L("失效"), filteredSources.filter { vod.latencyFailed.contains($0.id) || vod.isBad($0) })
                    if selectingSources && !vod.sources.isEmpty {
                        MultiSelectBar(total: vod.sources.count, selected: selectedSources.count,
                                       onToggleAll: {
                                           selectedSources = selectedSources.count >= filteredSources.count
                                               ? [] : Set(filteredSources.map { $0.id })
                                       },
                                       onDelete: { confirmDeleteSources = true })
                    }
                } header: {
                    // 2.3.1：多选 / 一键检测只放在顶部固定操作区，这里不再重复一份
                    Text(L("影视源"))
                } footer: {
                    Text(L("支持苹果CMS v10 采集接口（JSON 和 XML，例如 …/api.php/provide/vod/ 或 …/provide/vod/at/xml/）。左滑删除，右滑测速，点按编辑；点“多选”可全选批量删除。贴入 TVBox 配置地址会自动识别并导入可用部分。"))
                }

                if !vod.status.isEmpty && !vod.checking {
                    healthSection
                }

                if !vod.configs.isEmpty { configSection }

                GlassSection {
                    Button { showImport = true } label: { SettingRow(L("导入 TVBox 配置"), "square.and.arrow.down.fill", .indigo) }
                    Button { scanning = true } label: { SettingRow(L("扫码导入"), "qrcode.viewfinder", .teal) }
                    Button { addrImport = AddrImportReq(text: "") } label: { SettingRow(L("批量导入配置地址"), "square.and.arrow.down.on.square", .blue) }
                    Button { addrExport = true } label: { SettingRow(L("导出配置地址"), "square.and.arrow.up.on.square", .green) }
                        .disabled(vod.configs.allSatisfy { !$0.canSync } && !vod.sources.contains { $0.configID.isEmpty })
                } footer: {
                    Text(L("导入苹果CMS站点（type 0 / 1、实际是CMS接口的 type 3）、远程爬虫站点（type 4）和解析接口；jar / js 插件站点 iOS 无法运行，会被跳过。"))
                }
    }

    /// 2.5.0：配置订阅（导入过的 TVBox 配置地址，启动时 / 每 12 小时自动同步）
    @ViewBuilder private var configSection: some View {
        GlassSection {
            ForEach(vod.configs) { c in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(c.url.isEmpty ? L("粘贴内容导入（不能同步）") : TVBoxConfig.splitKey(c.url).url)
                                .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if vod.syncing.contains(c.id) {
                            ProgressView()
                        } else if c.canSync {
                            Button(L("立即同步")) { Task { await vod.syncConfig(c.id, force: true) } }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(LF("%@ 个影视源", "\(c.sourceCount)"))
                        if let t = c.lastSync { Text("· " + LF("上次同步 %@", Self.ago(t))) }
                    }
                    .font(.caption2).foregroundColor(.secondary)
                    if !c.lastError.isEmpty {
                        Text(c.lastError).font(.caption2).foregroundColor(.orange).lineLimit(2)
                    }
                    if c.canSync {
                        Toggle(isOn: Binding(get: { c.autoSync }, set: { vod.setAutoSync(c.id, $0) })) {
                            Text(L("自动同步")).font(.footnote)
                        }
                    }
                }
                .padding(.vertical, 2)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) { deletingConfig = c } label: { Label(L("删除"), systemImage: "trash") }
                }
            }
        } header: {
            Text(L("配置订阅"))
        } footer: {
            Text(L("导入过的 TVBox 配置会记在这里：打开 App 时和每 12 小时自动重新下载，新增站点自动加入、配置里删掉的站点自动移除，你设置的启用 / 停用保持不变。左滑删除。"))
        }
        .confirmationDialog(L("删除配置订阅？"), isPresented: Binding(get: { deletingConfig != nil }, set: { if !$0 { deletingConfig = nil } }),
                            titleVisibility: .visible, presenting: deletingConfig) { c in
            Button(LF("删除订阅和它的 %@ 个影视源", "\(c.sourceCount)"), role: .destructive) { vod.removeConfig(c.id, removeSources: true) }
            Button(L("只删除订阅，保留影视源")) { vod.removeConfig(c.id, removeSources: false) }
            Button(L("取消"), role: .cancel) {}
        }
    }

    /// 2.6.0：扫码结果分流
    private func handleScan(_ raw: String) {
        switch QRPayload.classify(raw) {
        case .deepLink(let u):
            if let url = URL(string: u) { UIApplication.shared.open(url) }
        case .vod(let u), .url(let u):
            importReq = VODImportReq(url: u, text: "")
        case .vodText(let t):
            importReq = VODImportReq(url: "", text: t)
        case .live(let u):
            scannedLive = u
        case .list(let items):
            addrImport = AddrImportReq(text: AddressIO.exportText(items))
        case .liveText:
            scanNote = L("这是直播频道列表，请到「配置」里导入。")
        case .unknown(let t):
            // 可能是 Base64 / 加密配置正文：交给 TVBox 配置解析试试
            importReq = VODImportReq(url: "", text: t)
        }
    }

    static func ago(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return L("刚刚") }
        if s < 3600 { return LF("%@ 分钟前", "\(s / 60)") }
        if s < 86400 { return LF("%@ 小时前", "\(s / 3600)") }
        return LF("%@ 天前", "\(s / 86400)")
    }

    @ViewBuilder private var parsesSection: some View {
                GlassSection {
                    ForEach(filteredParses) { p in
                        HStack(spacing: 10) {
                            if selectingParses { SelectCircle(on: selectedParses.contains(p.id)) }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).font(.subheadline.weight(.medium))
                                Text(p.url).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(get: { p.enabled }, set: { v in
                                if let i = vod.parses.firstIndex(where: { $0.id == p.id }) { vod.parses[i].enabled = v }
                            }))
                            .labelsHidden()
                            .disabled(selectingParses)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard selectingParses else { return }
                            if selectedParses.contains(p.id) { selectedParses.remove(p.id) }
                            else { selectedParses.insert(p.id) }
                        }
                    }
                    .onDelete { idx in vod.removeParses(ids: Set(idx.map { filteredParses[$0].id })) }
                    .onMove { vod.parses.move(fromOffsets: $0, toOffset: $1) }
                    if selectingParses && !vod.parses.isEmpty {
                        MultiSelectBar(total: vod.parses.count, selected: selectedParses.count,
                                       onToggleAll: {
                                           selectedParses = selectedParses.count >= filteredParses.count
                                               ? [] : Set(filteredParses.map { $0.id })
                                       },
                                       onDelete: { confirmDeleteParses = true })
                    }
                    Button { showParseAdd = true } label: { SettingRow(L("添加解析接口"), "plus", .green) }
                } header: {
                    Text(L("解析接口"))
                } footer: {
                    Text(L("剧集地址不是直接的视频地址（网页播放页）时，按顺序把“解析接口 + 剧集地址”请求一遍，取返回里的视频地址。直链总是优先直接播放。"))
                }
    }

    @ViewBuilder private var relaySections: some View {
                GlassSection {
                    Toggle(isOn: $vod.autoNext) { SettingRow(L("自动播放下一集"), "forward.end.fill", .orange) }
                    Toggle(isOn: $vod.skipAds) { SettingRow(L("自动跳过插播广告"), "scissors", .pink) }
                    Toggle(isOn: Binding(get: { vod.updateAlerts }, set: { v in
                        vod.updateAlerts = v
                        if v { VODRefresh.enable() }
                    })) { SettingRow(L("追剧更新提醒"), "bell.badge.fill", .red) }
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

                GlassSection {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.branch").foregroundColor(.secondary).frame(width: 20)
                        TextField(VODDoH.presetRelay, text: $relayText)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    HStack(spacing: 16) {
                        Button(L("保存")) {
                            let v = relayText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if v.isEmpty { UserDefaults.standard.removeObject(forKey: "vodRelayEndpoint") }
                            else { UserDefaults.standard.set(v, forKey: "vodRelayEndpoint") }
                            relayResult = L("已保存")
                            runRelayTest(restart: true)
                        }
                        .buttonStyle(.borderless)
                        Button(L("恢复默认")) {
                            UserDefaults.standard.removeObject(forKey: "vodRelayEndpoint")
                            relayText = VODDoH.presetRelay
                            relayResult = L("已恢复默认")
                            runRelayTest(restart: true)
                        }
                        .buttonStyle(.borderless)
                        Button(L("关闭")) {
                            UserDefaults.standard.set("off", forKey: "vodRelayEndpoint")
                            relayTask?.cancel(); relayRun += 1; relayTesting = false
                            relayText = "off"
                            relayResult = L("已关闭中转")
                        }
                        .buttonStyle(.borderless)
                        Spacer()
                        Button {
                            if relayTesting { relayTask?.cancel() } else { runRelayTest() }
                        } label: {
                            if relayTesting {
                                HStack(spacing: 6) {
                                    ProgressView().scaleEffect(0.8)
                                    Text(L("取消"))
                                }
                            } else { Text(L("测试连接")) }
                        }
                        .buttonStyle(.borderless)
                    }
                    .font(.subheadline.weight(.semibold))
                    if relayTesting {
                        Text(relayStage).font(.footnote).foregroundColor(.secondary)
                    } else if let r = relayResult {
                        Text(r).font(.footnote).foregroundColor(.secondary)
                    }
                } header: { Text(L("中转通道")) } footer: {
                    Text(L("直连和加密 DNS 通道都连不上时，经你自己的 Cloudflare Worker 中转。默认已预置，不用填；改地址后点保存，填 off 或点关闭可停用。"))
                }
    }

    /// 测试中转连接。restart = true：正在测也重新测（地址刚改过）；中转已关闭时不测
    private func runRelayTest(restart: Bool = false) {
        if relayTesting {
            guard restart else { return }
            relayTask?.cancel()
        }
        guard VODDoH.relayEndpoint != nil else { return }
        relayRun += 1
        let run = relayRun
        relayTesting = true; relayResult = nil; relayStage = L("解析中转地址")
        relayTask = Task { @MainActor in
            let t0 = Date()
            let ticker = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if relayTesting {
                        relayStage = relayStage.components(separatedBy: " · ").first!
                            + " · \(Int(Date().timeIntervalSince(t0)))s"
                    }
                }
            }
            let r = await VODDoH.testRelay { stage in
                Task { @MainActor in if relayTesting { relayStage = stage } }
            }
            ticker.cancel()
            // 被新一轮测试取代时（地址刚改过），不用旧结果覆盖新一轮
            guard run == relayRun else { return }
            relayResult = r
            relayTesting = false
        }
    }

    /// 可折叠分组行：点标题收起/展开，默认只展开可用组
    @ViewBuilder
    private func sourceGroup(_ key: String, _ title: String, _ list: [VODSource]) -> some View {
        if !list.isEmpty {
            Button {
                if expandedGroups.contains(key) { expandedGroups.remove(key) } else { expandedGroups.insert(key) }
            } label: {
                HStack {
                    Text(title).font(.subheadline.weight(.bold)).foregroundColor(.primary)
                    Text("\(list.count)").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Image(systemName: expandedGroups.contains(key) ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.bold)).foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expandedGroups.contains(key) || selectingSources {
                ForEach(list) { s in
                    sourceRow(s)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selectingSources {
                                if selectedSources.contains(s.id) { selectedSources.remove(s.id) }
                                else { selectedSources.insert(s.id) }
                            } else { editing = s }
                        }
                        .swipeActions(edge: .leading) {
                            Button { vod.test([s]) } label: { Label(L("测速"), systemImage: "speedometer") }.tint(.blue)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { vod.removeSources(ids: [s.id]) } label: { Label(L("删除"), systemImage: "trash") }
                        }
                }
            }
        }
    }

    /// 顶部固定操作区：不用滑到底
    @ViewBuilder
    private var actionBar: some View {
        if tab == 0 {
            HStack(spacing: 14) {
                Button(selectingSources ? L("完成") : L("多选")) {
                    selectingSources.toggle()
                    if !selectingSources { selectedSources = [] }
                }.buttonStyle(.borderless)
                if selectingSources {
                    Button(selectedSources.count >= filteredSources.count && !filteredSources.isEmpty ? L("取消全选") : L("全选")) {
                        selectedSources = selectedSources.count >= filteredSources.count ? [] : Set(filteredSources.map { $0.id })
                    }.buttonStyle(.borderless)
                    Button(role: .destructive) { confirmDeleteSources = true } label: {
                        Label(LF("删除所选（%@）", "\(selectedSources.count)"), systemImage: "trash")
                    }.buttonStyle(.borderless).disabled(selectedSources.isEmpty)
                }
                Spacer()
                Button { vod.checkAll() } label: {
                    Label(vod.checking ? "\(vod.checkPhase) \(vod.checkDone)/\(vod.checkTotal) · 可用 \(vod.checkOK)" : L("一键检测"), systemImage: "stethoscope")
                }.buttonStyle(.borderless).disabled(vod.checking || !vod.testing.isEmpty || selectingSources)
            }
            .font(.subheadline.weight(.semibold))
        } else if tab == 1 {
            HStack(spacing: 14) {
                Button(selectingParses ? L("完成") : L("多选")) {
                    selectingParses.toggle()
                    if !selectingParses { selectedParses = [] }
                }.buttonStyle(.borderless)
                if selectingParses {
                    Button(selectedParses.count >= filteredParses.count && !filteredParses.isEmpty ? L("取消全选") : L("全选")) {
                        selectedParses = selectedParses.count >= filteredParses.count ? [] : Set(filteredParses.map { $0.id })
                    }.buttonStyle(.borderless)
                    Button(role: .destructive) { confirmDeleteParses = true } label: {
                        Label(LF("删除所选（%@）", "\(selectedParses.count)"), systemImage: "trash")
                    }.buttonStyle(.borderless).disabled(selectedParses.isEmpty)
                }
                Spacer()
                Button { showParseAdd = true } label: { Label(L("添加"), systemImage: "plus") }.buttonStyle(.borderless)
            }
            .font(.subheadline.weight(.semibold))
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
        // 2.6.12（B4）：DNS / 连接失败单独立类；A1：App 加密接口暂不支持
        let dns = count { $0.message == "dns" }
        let conn = count { $0.message == "conn" }
        let appapi = count { $0.message == "appapi" }
        let other = dead.count - html - tls - timeout - http - dns - conn - appapi
        return GlassSection {
            HStack(spacing: 14) {
                stat(L("可用"), ok.count, .green)
                stat(L("不支持搜索"), noSearch, .orange)
                stat(L("失效"), dead.count, .red)
            }
            .frame(maxWidth: .infinity)
            if !dead.isEmpty {
                let parts = [(L("返回网页"), html), ("HTTP", http), (L("超时"), timeout), ("TLS", tls),
                             (L("DNS 解析失败"), dns), (L("无法连接"), conn), (L("App 加密接口暂不支持"), appapi), (L("其他"), other)]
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
            if selectingSources { SelectCircle(on: selectedSources.contains(s.id)) }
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
            SourceLatencyBadge(ms: vod.latency[s.id], failed: vod.latencyFailed.contains(s.id) || vod.isBad(s), testing: vod.testing.contains(s.id),
                               route: vod.latencyRoute[s.id] ?? "", stale: vod.latencyStale[s.id] ?? false,
                               samples: vod.status[s.id]?.samples ?? 0)
            Toggle("", isOn: Binding(get: { s.enabled }, set: { _ in vod.toggle(s) })).labelsHidden()
                .disabled(selectingSources)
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
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let source: VODSource?
    @State private var name = ""
    @State private var api = ""
    @State private var format: VODSource.Format = .auto
    @State private var searchable = true
    @State private var testing = false
    @State private var result: VODService.Ping?
    @State private var dupe = false
    /// 识别到的 TVBox 配置（添加时贴了配置地址，确认后导入可用部分，不存成影视源）
    @State private var pendingConfig: TVBoxImport?
    @State private var showConfigConfirm = false
    @State private var checkingConfig = false
    // 2.5.0：TVBox 站点高级字段
    @State private var headerText = ""
    @State private var playUrl = ""
    @State private var timeout = 0
    @State private var changeable = true
    @State private var quickSearch = true

    var body: some View {
        NavigationView {
            Form {
                GlassSection {
                    TextField(L("名称（可留空）"), text: $name)
                    TextField("https://…/api.php/provide/vod/", text: $api)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text(L("接口")) } footer: {
                    if checkingConfig {
                        Text(L("正在识别这个地址是不是 TVBox 配置…")).foregroundColor(.secondary)
                    } else if dupe {
                        Text(L("这个地址已经添加过了")).foregroundColor(.orange)
                    } else if source == nil && TVBoxConfig.looksLikeConfig(trimmed) {
                        Text(L("这个地址像 TVBox 配置，保存时会先识别并导入里面可用的影视源 / 解析接口 / 直播源。"))
                            .foregroundColor(.secondary)
                    }
                }
                GlassSection {
                    Picker(L("格式"), selection: $format) {
                        Text(L("自动识别")).tag(VODSource.Format.auto)
                        Text("JSON").tag(VODSource.Format.json)
                        Text("XML").tag(VODSource.Format.xml)
                    }
                    Toggle(L("参与全局搜索"), isOn: $searchable)
                    Toggle(L("参与换源搜索同名"), isOn: $changeable)
                    Toggle(L("参与快速搜索（热门榜点进去）"), isOn: $quickSearch)
                }
                GlassSection {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("请求头（每行一个 名称: 值）")).font(.caption).foregroundColor(.secondary)
                        TextEditor(text: $headerText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 64)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    TextField(L("playUrl 前缀（可留空）"), text: $playUrl)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Stepper(value: $timeout, in: 0...60, step: 5) {
                        Text(timeout == 0 ? L("请求超时：默认") : LF("请求超时：%@ 秒", "\(timeout)"))
                    }
                } header: { Text(L("高级（TVBox 站点参数）")) } footer: {
                    Text(L("请求头会用在这个源的所有请求和播放上（例如 User-Agent、Referer）。playUrl：剧集地址前面加的前缀；json: 开头 = JSON 解析接口，parse:名称 = 用指定的解析接口。"))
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
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("保存")) { save() }.disabled(!valid || checkingConfig)
                }
            }
            .alert(L("这是 TVBox 配置"), isPresented: $showConfigConfirm) {
                Button(L("导入可用部分")) { importPendingConfig() }
                Button(L("仍按影视源保存")) { saveAsSource() }
                Button(L("取消"), role: .cancel) { pendingConfig = nil }
            } message: {
                Text(configSummary)
            }
        }
        .onAppear {
            if let s = source {
                name = s.name; api = s.api; format = s.format; searchable = s.searchable
                headerText = s.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
                playUrl = s.playUrl; timeout = Int(s.timeout); changeable = s.changeable; quickSearch = s.quickSearch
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
        s.api = CMSAPI.normalize(trimmed)
        s.format = format
        // 用户手动打开搜索：清掉“接口不支持搜索”的自动标记（下次搜索会重新判断）
        if searchable && !s.searchable { s.searchUnsupported = false }
        s.searchable = searchable
        var h: [String: String] = [:]
        for line in headerText.components(separatedBy: .newlines) {
            guard let i = line.firstIndex(of: ":") else { continue }
            let k = line[..<i].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty, !v.isEmpty { h[k] = v }
        }
        s.headers = h
        s.playUrl = playUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        s.timeout = Double(timeout)
        s.changeable = changeable
        s.quickSearch = quickSearch
        return s
    }

    private var configSummary: String {
        guard let r = pendingConfig else { return "" }
        // 2.6.12（A2）：已验证的可播数，未验证的单独列（type 0/1 死站不再数成可用；远程爬虫导入后按需验证）
        let verified = r.verifiedIDs.count
        let unverified = r.sources.filter { !$0.isT4 && !r.verifiedIDs.contains($0.id) }.count
        var lines = [LF("可用影视源 %@ 个（已验证），未验证 %@ 个，解析接口 %@ 个，直播源 %@ 个",
                        "\(verified)", "\(unverified)", "\(r.parses.count)", "\(r.lives.count)")]
        if r.skippedSites > 0 {
            lines.append(LF("另有 %@ 个 jar / js 插件站点，iOS 无法运行，会跳过", "\(r.skippedSites)"))
        }
        if r.skippedParses > 0 {
            lines.append(LF("已跳过 %@ 个聚合 / 本地代理解析（iOS 用不了）", "\(r.skippedParses)"))
        }
        if r.skippedLives > 0 {
            lines.append(LF("已跳过 %@ 个需先请求接口再解析的直播项（type 非 0，iOS 暂不支持）", "\(r.skippedLives)"))
        }
        lines.append(L("导入后不会把这个配置地址存成影视源，而是记成「配置订阅」，以后自动同步。"))
        return lines.joined(separator: "\n")
    }

    /// 下载并解析，看看是不是 TVBox 配置；是就弹确认
    private func detectConfig() async -> Bool {
        let (cu, key) = TVBoxConfig.splitKey(trimmed)
        guard let u = URL(string: cu) else { return false }
        checkingConfig = true
        defer { checkingConfig = false }
        do {
            let data = try await VODService.fetchConfig(u)
            var r = try TVBoxConfig.parse(data, base: u, key: key)
            // 2.6.12（A10）：多仓列表不是单个源，提示去导入页选仓库
            if r.isRepoList {
                result = VODService.Ping(ok: false, ms: 0, total: 0, message: "repolist")
                return false
            }
            if !r.salvagedIDs.isEmpty { r = await VODService.verifySalvaged(r) }
            // 2.6.12（A2）：导入屏“可用”按实际验证数，不按解析数
            r = await VODService.verifyImportSources(r)
            pendingConfig = r
            showConfigConfirm = true
            return true
        } catch {
            return false
        }
    }

    private func importPendingConfig() {
        guard let r = pendingConfig else { return }
        pendingConfig = nil
        // 2.5.0：记成配置订阅（以后自动同步）；去广告规则 / flags / ads / hosts / doh 一起保存
        vod.attach(live: store)
        vod.importConfig(url: trimmed, name: "", result: r, includeParses: true, importLives: true)
        dismiss()
    }

    private func test() async {
        // 像 TVBox 配置的地址先识别，别拿它当 CMS 接口测出 0 部
        if source == nil && TVBoxConfig.looksLikeConfig(trimmed) {
            if await detectConfig() { return }
        }
        testing = true
        result = await VODService.ping(draft())
        testing = false
        // 测不通且不像 CMS 接口：再看看是不是 TVBox 配置
        if source == nil, let r = result, !r.ok, !trimmed.lowercased().contains("provide/vod") {
            _ = await detectConfig()
        }
    }

    private func save() {
        // 2.6.12（A1）：App 加密接口（api.php/app/）NPTV 没有请求格式与解密，
        // 明确提示“暂不支持”，不要存成一个永远测不通的源
        if source == nil && CMSAPI.isAppAPIURL(trimmed) {
            result = VODService.Ping(ok: false, ms: 0, total: 0, message: "appapi")
            return
        }
        // 2.6.12（A10）：保存时也像 test() 一样兜底识别 TVBox 配置
        // （.php / 裸路径配置地址：looksLikeConfig 只认 .jpg/.json/.txt 等后缀，
        // 这类地址 save() 以前直接存成源，永远测不通）
        if source == nil && !CMSAPI.looksLikeCMSEndpoint(trimmed) {
            Task {
                if await detectConfig() { return }
                // 多仓列表不是单个源，提示去导入页选仓库，不存成源
                if result?.message == "repolist" { return }
                saveAsSource()
            }
            return
        }
        saveAsSource()
    }

    private func saveAsSource() {
        if let _ = source {
            let d = draft()
            // 2.6.12（B6）：编辑时去重也按“地址 + ext”（同 api 不同 ext 的 type 4 源是两个源）
            if vod.sources.contains(where: { $0.id != d.id && VODStore.sameSource($0, api: d.api, ext: d.ext) }) { dupe = true; return }
            vod.update(d)
            if let r = result { vod.status[d.id] = r }
        } else {
            guard vod.addSource(name: name, api: trimmed, format: format, searchable: searchable, ext: draft().ext) else { dupe = true; return }
            if var s = vod.sources.last {
                let d = draft()
                s.headers = d.headers; s.playUrl = d.playUrl; s.timeout = d.timeout
                s.changeable = d.changeable; s.quickSearch = d.quickSearch
                vod.update(s)
                vod.test([s])
            }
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
    /// 2.6.0：扫码 / 外部带进来的地址或内容
    var initialURL = ""
    var initialText = ""
    init(initialURL: String = "", initialText: String = "") {
        self.initialURL = initialURL
        self.initialText = initialText
    }
    @State private var scanning = false
    @State private var appliedInitial = false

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
                Text(L("支持 JSON（可带注释）、Base64、2423 加密、图片包装的配置，以及多仓库列表；带密钥的配置填「地址;pk;密钥」。用地址导入的配置会记成配置订阅，自动同步。"))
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
                Button { scanning = true } label: {
                    Label(L("扫码"), systemImage: "qrcode.viewfinder")
                }
                if let e = error { Text(e).font(.footnote).foregroundColor(.orange) }
            }
        }
        .sheet(isPresented: $scanning) {
            QRScanSheet(title: L("扫码导入配置")) { s in
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                switch QRPayload.classify(t) {
                case .vod(let u), .url(let u), .live(let u): mode = 0; url = u
                case .list(let items): if let u = items.first?.url { mode = 0; url = u }
                default: mode = 1; text = t
                }
                Task { await load() }
            }
        }
        .onAppear {
            if !appliedInitial {
                appliedInitial = true
                if !initialURL.isEmpty { mode = 0; url = initialURL; Task { await load() }; return }
                if !initialText.isEmpty { mode = 1; text = initialText; Task { await load() }; return }
            }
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
            // 2.6.12（A2）：“可用”按实际验证数，未验证的单独列（type 0/1 死站不再数成可用）
            let verified = r.verifiedIDs.count
            let unverified = r.sources.filter { !$0.isT4 && !r.verifiedIDs.contains($0.id) }.count
            Text(LF("%@ 个可用影视源（已验证），%@ 个未验证，已跳过 %@ 个安卓插件源", "\(verified)", "\(unverified)", "\(r.skippedSites)"))
                .font(.subheadline.weight(.semibold))
            if r.sources.isEmpty && (!r.parses.isEmpty || !r.lives.isEmpty) {
                Text(LF("没有可直接导入的影视源，但可以导入下面的 %@ 个解析接口和 %@ 个直播源",
                        "\(r.parses.count)", "\(r.lives.count)"))
                    .font(.footnote).foregroundColor(.orange)
            }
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
                    // 2.6.12（A3）：type 2/3/4 聚合/插件解析不导入（本身不发请求）
                    Text(LF("已跳过 %@ 个聚合 / 本地代理解析接口（iOS 用不了；网页嗅探 / JSON 解析已支持并保留）", "\(r.skippedParses)"))
                        .font(.footnote).foregroundColor(.secondary)
                }
            } header: { Text(L("解析接口")) }
        }
        if !r.lives.isEmpty || r.skippedLives > 0 {
            GlassSection {
                if !r.lives.isEmpty {
                    Toggle(LF("把 %@ 个直播源加到订阅", "\(r.lives.count)"), isOn: $importLives)
                }
                // 2.6.12（A4）：type 非 0 的直播项需先请求接口再解析列表，iOS 暂不支持
                if r.skippedLives > 0 {
                    Text(LF("已跳过 %@ 个需先请求接口再解析的直播项（type 非 0，iOS 暂不支持）", "\(r.skippedLives)"))
                        .font(.footnote).foregroundColor(.secondary)
                }
                ForEach(r.lives, id: \.self) { l in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(l.name).font(.caption)
                        Text(l.url.isEmpty ? L("配置内的频道列表（保存为本地订阅）") : l.url)
                            .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        if !l.ua.isEmpty || !l.epg.isEmpty {
                            Text([l.ua.isEmpty ? nil : "UA", l.referer.isEmpty ? nil : "Referer", l.epg.isEmpty ? nil : L("节目单")]
                                    .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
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
            if s.updated > 0 { Text(LF("更新 %@ 个影视源", "\(s.updated)")) }
            if s.removed > 0 { Text(LF("移除 %@ 个配置里已删除的影视源", "\(s.removed)")) }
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
            var key = ""
            if mode == 0 {
                // 2.5.0：支持「配置地址;pk;密钥」（AES/ECB 加密配置）
                let (t, k) = TVBoxConfig.splitKey(url)
                guard let u = URL(string: t) ?? URL(string: t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t) else {
                    error = L("地址无效"); return
                }
                data = try await VODService.fetchConfig(u)
                base = u
                key = k
            } else {
                data = Data(text.utf8)
            }
            var r = try TVBoxConfig.parse(data, base: base, key: key)
            // 插件站点里转换出来的CMS接口：先实际请求确认能用
            if !r.salvagedIDs.isEmpty { r = await VODService.verifySalvaged(r) }
            // 2.6.12（A2）：导入屏“可用”按实际验证数，不按解析数
            r = await VODService.verifyImportSources(r)
            parsedBase = base
            // 没有可用影视源时，直播源默认勾上（不然导入等于什么都没导）
            importLives = r.sources.isEmpty && !r.lives.isEmpty
            parsed = r
        } catch TVBoxConfig.Failure.notConfig {
            error = L("没有识别出 TVBox 配置（内容不是 JSON / Base64 / 2423 加密 / 图片包装的配置；带密钥的配置请用「地址;pk;密钥」）")
        } catch {
            self.error = VODErrorText.text(error)
        }
    }

    private func apply(_ r: TVBoxImport) {
        // 配置里的去广告规则（和 TVBox / FongMi 一样按主机名 + 正则识别插播广告）
        // 2.5.0：记成配置订阅（地址导入的会自动同步）；去广告规则 / flags / ads / hosts / doh 一起保存
        vod.attach(live: store)
        let src = mode == 0 ? url.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        var s = vod.importConfig(url: src, name: "", result: r, includeParses: importParses, importLives: importLives)
        if !importParses { s.parses = 0 }
        liveAdded = s.lives
        summary = s
    }
}

/// 2.6.0：带地址 / 内容打开 TVBox 配置导入页
struct VODImportReq: Identifiable {
    let id = UUID()
    let url: String
    let text: String
}
