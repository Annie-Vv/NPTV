import Foundation
import Network
import UIKit
import SwiftUI

// 2.6.0：直播线路自动体检。
// - 进入频道列表 / 回到前台时低频测订阅线路：同一轮最多 60 条、同时最多 3 条、两轮之间至少 30 分钟；
//   默认只在 Wi-Fi 下跑，低电量模式不跑，播放器打开时不跑（不和播放抢网速、不耗电发热）。
// - 连续失败 2 次算坏线：频道线路列表里沉到最后并打标记（手选 / 最近成功播放的首选线路不动）。
// - 实际播放结果也会记进来：起播连不上记失败，出画面记成功（这样不用额外请求也能发现坏线）。
// 结果存在 Caches/line-health.json，7 天没更新的自动清掉。

@MainActor
final class LiveHealth: ObservableObject {
    static let shared = LiveHealth()

    @Published private(set) var records: [String: LineHealthRecord] = [:]
    /// 现在算坏线的地址
    @Published private(set) var bad: Set<String> = []
    @Published private(set) var running = false
    @Published private(set) var lastRun: Date?
    @Published private(set) var lastSummary = ""

    @Published var enabled: Bool { didSet { UserDefaults.standard.set(enabled, forKey: "lhOn") } }
    @Published var wifiOnly: Bool { didSet { UserDefaults.standard.set(wifiOnly, forKey: "lhWifi") } }

    static let minInterval: TimeInterval = 30 * 60
    static let maxPerRound = 60
    static let concurrency = 3

    weak var store: Store?
    private let monitor = NWPathMonitor()
    private var onWiFi = false
    private var task: Task<Void, Never>?
    private var saveWork: DispatchWorkItem?

    private init() {
        let ud = UserDefaults.standard
        enabled = ud.object(forKey: "lhOn") as? Bool ?? true
        wifiOnly = ud.object(forKey: "lhWifi") as? Bool ?? true
        lastRun = ud.object(forKey: "lhLast") as? Date
        load()
        monitor.pathUpdateHandler = { [weak self] p in
            let wifi = p.status == .satisfied && !p.isExpensive && (p.usesInterfaceType(.wifi) || p.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in self?.onWiFi = wifi }
        }
        monitor.start(queue: DispatchQueue(label: "nptv.linehealth.path"))
    }

    func attach(_ s: Store) { store = s }

    // MARK: 查询

    func isBad(_ url: String) -> Bool { bad.contains(url) }
    func record(_ url: String) -> LineHealthRecord? { records[url] }

    /// 某个频道里坏线的序号
    func badIndices(_ urls: [String]) -> Set<Int> {
        guard !bad.isEmpty else { return [] }
        var s = Set<Int>()
        for (i, u) in urls.enumerated() where bad.contains(u) { s.insert(i) }
        return s
    }

    // MARK: 播放结果

    /// 出画面了
    func notePlayed(_ url: String) {
        guard url.lowercased().hasPrefix("http") || url.contains("://") else { return }
        let r = LineHealthLogic.update(records[url], ms: max(Latency.shared.value(url) ?? 1, 1))
        set(url, r)
    }

    /// 这条线路没出过画面就失败了（连不上 / 超时 / 解码不出）
    func noteFailed(_ url: String) {
        let r = LineHealthLogic.update(records[url], ms: -1)
        set(url, r)
    }

    private func set(_ url: String, _ r: LineHealthRecord) {
        let wasBad = bad.contains(url)
        records[url] = r
        let nowBad = LineHealthLogic.isBad(r)
        if nowBad != wasBad {
            if nowBad { bad.insert(url) } else { bad.remove(url) }
            store?.healthChanged()
        }
        scheduleSave()
    }

    // MARK: 体检

    /// 进入列表 / 回到前台时调用；不满足条件直接返回（不排队）
    func runIfDue(force: Bool = false) {
        guard enabled || force, task == nil, let store else { return }
        if !force {
            if let t = lastRun, Date().timeIntervalSince(t) < Self.minInterval { return }
            if ProcessInfo.processInfo.isLowPowerModeEnabled { return }
            if wifiOnly && !onWiFi { return }
            if store.playerBusy { return }
            if UIApplication.shared.applicationState != .active { return }
        }
        // 收藏、最近在前，其余按列表顺序
        let chans = store.visibleChannels
        let byName = Dictionary(chans.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var ordered: [Channel] = []
        var seen = Set<String>()
        for n in store.favorites + store.recents {
            if let c = byName[n], !seen.contains(n) { ordered.append(c); seen.insert(n) }
        }
        for c in chans where !seen.contains(c.name) { ordered.append(c); seen.insert(c.name) }
        let urls = LineHealthLogic.pick(ordered.map { $0.urls }, records: records, maxURLs: Self.maxPerRound)
        lastRun = Date()
        UserDefaults.standard.set(lastRun, forKey: "lhLast")
        guard !urls.isEmpty else { lastSummary = L("线路都已体检过"); return }
        var headers: [String: [String: String]] = [:]
        for c in ordered { for u in c.urls where urls.contains(u) { headers[u] = c.headers[u] } }
        running = true
        let hdrs = headers
        task = Task { [weak self] in
            var okCount = 0, badCount = 0, done = 0
            // 每批 12 条：批与批之间检查播放器是否打开了 / 是否进入后台，打开了就停（下次再测剩下的）
            var i = 0
            while i < urls.count {
                guard let self, !Task.isCancelled else { break }
                if !force && (self.store?.playerBusy ?? true) { break }
                if UIApplication.shared.applicationState != .active { break }
                let batch = Array(urls[i..<min(i + 12, urls.count)])
                let res = await Latency.shared.measureAll(batch, headers: hdrs, limit: Self.concurrency)
                for u in batch {
                    let ms = res[u] ?? -1
                    self.set(u, LineHealthLogic.update(self.records[u], ms: ms))
                    if ms > 0 { okCount += 1 } else { badCount += 1 }
                }
                done += batch.count
                i += 12
            }
            guard let self else { return }
            self.running = false
            self.task = nil
            self.lastSummary = LF("体检 %@ 条：%@ 条正常，%@ 条无响应", "\(done)", "\(okCount)", "\(badCount)")
            LiveLog.i("体检", self.lastSummary)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        running = false
    }

    /// 清空体检结果（坏线标记全部去掉）
    func reset() {
        cancel()
        records = [:]
        bad = []
        lastRun = nil
        UserDefaults.standard.removeObject(forKey: "lhLast")
        store?.healthChanged()
        scheduleSave()
    }

    // MARK: 存取

    private static var file: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("line-health.json")
    }

    private func load() {
        guard let d = try? Data(contentsOf: Self.file),
              let m = try? JSONDecoder().decode([String: LineHealthRecord].self, from: d) else { return }
        records = LineHealthLogic.prune(m)
        bad = Set(records.filter { LineHealthLogic.isBad($0.value) }.keys)
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let snapshot = records
        let w = DispatchWorkItem {
            let m = LineHealthLogic.prune(snapshot)
            if let d = try? JSONEncoder().encode(m) { try? d.write(to: LiveHealth.file, options: .atomic) }
        }
        saveWork = w
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: w)
    }
}

/// 2.6.0：线路行上的“坏线”标记（体检连续失败）
struct LineHealthMark: View {
    let url: String
    @ObservedObject private var health = LiveHealth.shared
    init(url: String) { self.url = url }
    var body: some View {
        if health.isBad(url) {
            Text(L("坏线"))
                .font(.caption2.weight(.bold))
                .foregroundColor(.orange)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.orange.opacity(0.15)))
        }
    }
}

/// 2.6.0：设置 › 线路自动体检
struct LiveHealthSettingsView: View {
    @ObservedObject private var health = LiveHealth.shared
    @EnvironmentObject var store: Store
    init() {}

    var body: some View {
        Form {
            GlassSection {
                Toggle(isOn: $health.enabled) { Label(L("自动体检"), systemImage: "stethoscope") }
                Toggle(isOn: $health.wifiOnly) { Label(L("只在 Wi-Fi 下体检"), systemImage: "wifi") }
                    .disabled(!health.enabled)
            } footer: {
                Text(L("打开 App / 回到前台时，在后台低频测一下订阅里的线路（收藏和最近看的频道优先）：每轮最多 60 条、同时 3 条，两轮至少间隔 30 分钟；低电量模式、正在播放时不测。连续两次连不上的线路会排到最后并标“坏线”，你手选 / 正在用的首选线路位置不变。播放中线路卡死或断开时，自动跳过坏线切到下一条可用线路，并在画面上提示。"))
            }
            GlassSection {
                Button {
                    health.runIfDue(force: true)
                } label: {
                    HStack {
                        Label(L("立即体检"), systemImage: "waveform.path.ecg")
                        Spacer()
                        if health.running { ProgressView() }
                    }
                }
                .disabled(health.running || store.channels.isEmpty)
                HStack {
                    Text(L("坏线"))
                    Spacer()
                    Text("\(health.bad.count)").foregroundColor(.secondary)
                }
                if let t = health.lastRun {
                    HStack {
                        Text(L("上次体检"))
                        Spacer()
                        Text(VODSourcesView.ago(t)).foregroundColor(.secondary)
                    }
                }
                if !health.lastSummary.isEmpty {
                    Text(health.lastSummary).font(.footnote).foregroundColor(.secondary)
                }
                Button(role: .destructive) { health.reset() } label: { Label(L("清除体检结果"), systemImage: "trash") }
                    .disabled(health.records.isEmpty)
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("线路自动体检"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
