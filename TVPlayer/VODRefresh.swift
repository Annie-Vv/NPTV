import Foundation
import BackgroundTasks
import UserNotifications
import UIKit

// 2.5.0：追剧更新提醒。
// 收藏的剧：后台刷新（BGAppRefreshTask）+ 每次启动 / 回到前台检查一次，重新取详情，
// 线路集数比上次多就发本地通知「《片名》更新到第N集」。开关：影视源 › 中转（点播设置）›「追剧更新提醒」。
// 只读 UserDefaults 里的收藏和影视源（后台任务里 VODStore 可能还没创建），不改动收藏数据。

enum VODRefresh {
    static let taskID = "com.anniev.tvplayer.vodrefresh"
    private static let countsKey = "vodRefreshCounts"
    private static let lastRunKey = "vodRefreshLast"
    private static var registered = false

    static var enabled: Bool { UserDefaults.standard.bool(forKey: "vodUpdateAlerts") }

    /// 必须在 App 启动完成前调用（NPTVApp.init）
    static func register() {
        guard !registered else { return }
        registered = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            guard let t = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            handle(t)
        }
        // 前台：启动 / 回到前台时检查（距上次 ≥ 1 小时）
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            guard enabled else { return }
            schedule()
            let last = UserDefaults.standard.double(forKey: lastRunKey)
            if Date().timeIntervalSince1970 - last >= 3600 {
                Task.detached(priority: .utility) { _ = await check() }
            }
        }
    }

    /// 打开开关时：要通知权限、记下当前集数（不对已有集数发通知）、排后台任务
    static func enable() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        schedule()
        Task.detached(priority: .utility) { _ = await check(notify: false) }
    }

    static func schedule() {
        guard enabled else { return }
        let r = BGAppRefreshTaskRequest(identifier: taskID)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 4 * 3600)
        do { try BGTaskScheduler.shared.submit(r) }
        catch { VODLog.w("追剧", "后台刷新排程失败：\(error.localizedDescription)") }
    }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule()
        let work = Task.detached(priority: .utility) {
            let ok = await check()
            task.setTaskCompleted(success: ok)
        }
        task.expirationHandler = { work.cancel() }
    }

    /// 检查所有收藏：返回是否完成（没出错）
    @discardableResult
    static func check(notify: Bool = true) async -> Bool {
        guard enabled else { return true }
        let ud = UserDefaults.standard
        ud.set(Date().timeIntervalSince1970, forKey: lastRunKey)
        let dec = JSONDecoder()
        guard let fd = ud.data(forKey: "vodFav"), let favs = try? dec.decode([VODRecord].self, from: fd), !favs.isEmpty,
              let sd = ud.data(forKey: "vodSources"), let sources = try? dec.decode([VODSource].self, from: sd) else { return true }
        var counts = (ud.dictionary(forKey: countsKey) as? [String: Int]) ?? [:]
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var updates: [(String, Int, String)] = []
        // 最多 30 部，并发 4
        let targets = Array(favs.prefix(30)).compactMap { f in byID[f.sourceID].map { (f, $0) } }
        await withTaskGroup(of: (String, Int, String)?.self) { g in
            var it = targets.makeIterator()
            func add(_ x: (VODRecord, VODSource)) {
                g.addTask {
                    if Task.isCancelled { return nil }
                    guard let item = try? await VODService.withTimeout(15, { try await VODService.detail(x.1, id: x.0.vodID) }) else { return nil }
                    let line = item.lines.first { $0.name == x.0.lineName } ?? item.sortedLines.first
                    guard let n = line?.episodes.count, n > 0 else { return nil }
                    return (x.0.id, n, item.name.isEmpty ? x.0.name : item.name)
                }
            }
            for _ in 0..<4 { if let x = it.next() { add(x) } }
            for await r in g {
                if let r { updates.append(r) }
                if let x = it.next() { add(x) }
            }
        }
        var notes: [(String, Int)] = []
        for (id, n, name) in updates {
            if let old = counts[id], n > old, notify { notes.append((name, n)) }
            counts[id] = n
        }
        ud.set(counts, forKey: countsKey)
        for (name, n) in notes { post(name: name, episode: n) }
        if !notes.isEmpty { VODLog.i("追剧", "\(notes.count) 部收藏有更新") }
        return !Task.isCancelled
    }

    private static func post(name: String, episode: Int) {
        let c = UNMutableNotificationContent()
        c.title = L("追剧更新")
        c.body = LF("《%@》更新到第%@集", name, "\(episode)")
        c.sound = .default
        let r = UNNotificationRequest(identifier: "vodrefresh-\(name)-\(episode)", content: c, trigger: nil)
        UNUserNotificationCenter.current().add(r)
    }
}
