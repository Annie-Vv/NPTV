// MARK: - 影视运行日志（diagnostics）
//
// 2.6.11：保留规则改成 max(5000 行，4 小时)——取较大者：
//   - 内存 + 磁盘（Caches/vod-log.txt）都按这条保留；磁盘是 durable 记录，
//     启动时读回整份文件（不再只读最后 1500 行）；
//   - 导出读内存（与磁盘一致，异步落盘最多差最后几行）；
//   - 导出被截断时第一行写明“日志已截断，仅保留最近 N 行，从 HH:MM:SS 起”；
//   - 干净退出（willTerminate）/ 进入后台记会话标记；启动时若上次会话没有
//     干净退出标记，记一行“上次会话未正常结束，最后记录 HH:MM:SS”——
//     这样 19:56 出问题、19:58 导出，19:56 那段一定在文件里（旧结构：
//     内存环 3000 条 + 文件超 1MB 只留最近 1500 行 + 导出只写内存，
//     555 行/11 分钟的量级下当天稍早的记录就丢了）。
// 性能：内存环 + 异步落盘，不逐片刷屏；只记聚合与关键事件。
// App 日志不经过这里；播放内核的细节在 VODPlayer 里记。
import Foundation

final class VODLog: @unchecked Sendable {
    enum Level: String { case info = "I", warn = "W", error = "E" }
    struct Entry: Identifiable {
        let id: Int
        let time: Date
        let level: Level
        let tag: String
        let text: String
    }

    static let shared = VODLog()
    static func i(_ tag: String, _ text: String) { shared.add(.info, tag, text) }
    static func w(_ tag: String, _ text: String) { shared.add(.warn, tag, text) }
    static func e(_ tag: String, _ text: String) { shared.add(.error, tag, text) }

    /// App 进后台：记会话标记（下次启动可判断上次是否正常结束）。同步落盘，避免被杀时丢失。
    static func markBackgrounded() { shared.appendSync(.info, "会话", "进入后台") }
    /// App 正常退出（willTerminate）：同步落盘，尽力而为。
    static func markCleanExit() { shared.appendSync(.info, "退出", "—— 正常退出 ——") }

    /// 日志变化时调用（任意线程）；界面层自己切回主线程
    var onChange: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return change }
        set { lock.lock(); change = newValue; lock.unlock() }
    }
    var entries: [Entry] { lock.lock(); defer { lock.unlock() }; return buf }
    /// 全部日志的文字（复制 / 分享用）
    func text(problemsOnly: Bool = false) -> String {
        entries.filter { !problemsOnly || $0.level != .info }.map(Self.format).joined(separator: "\n")
    }
    func clear() {
        lock.lock()
        buf.removeAll(); seq = 0; startedSession = false; pendingUnclean = nil
        droppedLines = 0; retainedFrom = nil
        UserDefaults.standard.removeObject(forKey: droppedKey)
        UserDefaults.standard.removeObject(forKey: retainedFromKey)
        let cb = change
        lock.unlock()
        io.async { [fileURL] in
            if let u = fileURL { try? FileManager.default.removeItem(at: u) }
        }
        cb?()
    }
    /// 导出成临时文件（分享用）：读内存（与磁盘一致，异步落盘最多差最后几行）；
    /// 被截断时第一行写明截断信息。
    func exportFile() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("NPTV-影视日志.txt")
        lock.lock()
        let all = buf
        let dropped = droppedLines
        let from = retainedFrom
        lock.unlock()
        var s = all.map(Self.format).joined(separator: "\n")
        if let n = Self.truncationNotice(dropped: dropped, from: from, count: all.count) {
            s = n + "\n" + s
        }
        try? s.write(to: u, atomically: true, encoding: .utf8)
        return u
    }

    // MARK: - 诊断行格式（2.6.11：纯函数，可单测）

    /// 播放失败原因链（15 秒没起播时跟在失败行后面）：列表、分片、内核错误、各阶段耗时、已试内核。
    static func startFailureChain(title: String, line: String, core: String, list: String, segment: String,
                                  engineError: String, tapToKernelMs: Int, waitSecs: Double, tried: String) -> String {
        let tap = tapToKernelMs < 0 ? "未知" : "\(tapToKernelMs)ms"
        return "原因链：\(title) · \(line) · \(core) 15 秒没起播｜列表：\(list)｜分片：\(segment)｜内核最后错误：\(engineError)｜阶段：选集→内核 \(tap)，内核等待 \(String(format: "%.1f", waitSecs)) 秒｜已试内核：\(tried.isEmpty ? "无" : tried)"
    }

    /// DoH 分提供商汇总行：parts 按固定顺序（阿里/腾讯/360/订阅），每项如“阿里 120ms·3 IP（首答）”或“腾讯 超时/不可达”。
    static func dohSummary(host: String, parts: [String], tail: String) -> String {
        "DoH 解析 \(host)：\(parts.joined(separator: "；")) → \(tail)"
    }

    /// 多 IP 竞速汇总行：一行一个 host，含每个 IP 的 v4/v6、结果、延迟，胜出者 + 是否用了记住的好 IP。
    /// results 每项 (ip, v6, 结果文案, 毫秒)：未试的 IP 结果文案传“未试”，毫秒传 nil。
    static func multiIPLine(host: String, results: [(ip: String, v6: Bool, result: String, ms: Int?)], winner: String?, remembered: String?) -> String {
        let parts = results.map { r in "\(r.v6 ? "v6" : "v4") \(r.ip) \(r.result)" + (r.ms.map { " \($0)ms" } ?? "") }
        var s = "多 IP 直连 \(host)：\(parts.joined(separator: "；"))"
        if let w = winner {
            s += " → 胜出 \(w)" + (w == remembered ? "（记住的好 IP）" : "")
        } else {
            s += " → 全部失败"
        }
        return s
    }

    /// getUnshared 原始网络错误行的文案：-1000（badURL）不叫“错误的URL”——
    /// 2.6.10 已证 URL 字节干净，是请求在联网前被系统拒绝；其他码保持系统原话。
    static func networkErrorText(code: Int, localized: String) -> String {
        if code == URLError.badURL.rawValue { return "无法发起请求（-1000）" }
        return "\(localized)（\(code)）"
    }

    /// 导出被截断时的首行说明；没丢行返回 nil。
    static func truncationNotice(dropped: Int, from: Date?, count: Int) -> String? {
        guard dropped > 0, let from else { return nil }
        return "日志已截断，仅保留最近 \(count) 行，从 \(noticeFmt.string(from: from)) 起"
    }

    /// 纯函数版保留规则：只裁“超过 5000 行且早于 4 小时”的旧行；取较大者——
    /// 4 小时内的行即使超过 5000 也全留，5000 行以内的旧行也全留。
    /// 返回（保留的，丢掉的行数）。trimLocked 的逻辑与它一致。
    static func applyRetention(_ entries: [Entry], now: Date, maxEntries: Int = 5000, retainHours: TimeInterval = 4 * 3600) -> (kept: [Entry], dropped: Int) {
        guard entries.count > maxEntries else { return (entries, 0) }
        let cutoff = now.addingTimeInterval(-retainHours)
        var drop = 0
        while drop < entries.count, entries.count - drop > maxEntries, entries[drop].time < cutoff { drop += 1 }
        return (Array(entries.dropFirst(drop)), drop)
    }

    /// 文件行时间 "MM-dd" + "HH:mm:ss.SSS"（无年份）：按当前年份解释，落在未来则减一年。
    /// 2.6.11：保留规则要按真实时间裁旧行，旧 parse() 用无年份格式会得到 2000 年的日期。
    static func fileDate(mmdd: String, time: String) -> Date? {
        let year = Calendar.current.component(.year, from: Date())
        guard let d = fileDateFmt.date(from: "\(year)-\(mmdd) \(time)") else { return nil }
        if d > Date() { return Calendar.current.date(byAdding: .year, value: -1, to: d) }
        return d
    }

    private let lock = NSLock()
    private var change: (() -> Void)?
    private var buf: [Entry] = []
    private var seq = 0
    private var startedSession = false
    /// 上次会话最后一条记录的时间（仅当它不是后台/退出标记时才设）；本会话第一条日志前记警告行。
    private var pendingUnclean: Date?
    /// 累计丢弃的行数（跨重启持久化，供导出截断说明用）
    private var droppedLines = 0
    /// 保留下来的第一行的时间（跨重启持久化，供导出截断说明用）
    private var retainedFrom: Date?
    private let maxEntries = 5000
    private let retainHours: TimeInterval = 4 * 3600
    private let maxFileBytes = 3_000_000
    private let io = DispatchQueue(label: "nptv.vodlog", qos: .utility)
    private let fileURL: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("vod-log.txt")
    private let droppedKey = "vodLogDroppedLines"
    private let retainedFromKey = "vodLogRetainedFrom"

    private static let lineFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()
    private static let fileDateFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()
    private static let noticeFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "MM-dd HH:mm:ss"; return f
    }()
    private static func format(_ e: Entry) -> String {
        "\(lineFmt.string(from: e.time)) \(e.level.rawValue) \(e.tag) | \(e.text)"
    }

    private init() {
        droppedLines = UserDefaults.standard.integer(forKey: droppedKey)
        if let t = UserDefaults.standard.object(forKey: retainedFromKey) as? Double, t > 0 { retainedFrom = Date(timeIntervalSince1970: t) }
        guard let u = fileURL, let s = try? String(contentsOf: u, encoding: .utf8) else { return }
        // 2.6.11：读回整份文件（旧代码只读最后 1500 行，跨重启丢记录）
        let lines = s.split(separator: "\n", omittingEmptySubsequences: true)
        for l in lines {
            seq += 1
            buf.append(Self.parse(String(l), id: seq))
        }
        trimLocked(now: Date())
        if retainedFrom == nil, droppedLines > 0 { retainedFrom = buf.first?.time }
        // 上次会话没有干净退出标记（最后一条既不是后台标记也不是退出标记）
        if let last = buf.last, last.time != .distantPast, !Self.isSessionEndMarker(last) {
            pendingUnclean = last.time
        }
    }
    private static func isSessionEndMarker(_ e: Entry) -> Bool {
        (e.tag == "会话" && e.text.hasPrefix("进入后台")) || (e.tag == "退出" && e.text.contains("正常退出"))
    }
    /// 一行："MM-dd HH:mm:ss.SSS L 标签 | 内容"
    private static func parse(_ l: String, id: Int) -> Entry {
        let parts = l.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        if parts.count == 4, let lv = Level(rawValue: String(parts[2])),
           let d = fileDate(mmdd: String(parts[0]), time: String(parts[1])) {
            let rest = String(parts[3])
            if let r = rest.range(of: " | ") {
                return Entry(id: id, time: d, level: lv, tag: String(rest[..<r.lowerBound]), text: String(rest[r.upperBound...]))
            }
            return Entry(id: id, time: d, level: lv, tag: "", text: rest)
        }
        return Entry(id: id, time: Date.distantPast, level: .info, tag: "", text: l)
    }

    /// 锁内：若本会话第一条日志，写入启动横幅 +（若上次未正常结束）警告行；返回新行的格式化文本。
    private func ensureBannerLocked() -> [String] {
        guard !startedSession else { return [] }
        startedSession = true
        var out: [String] = []
        let info = Bundle.main.infoDictionary
        let v = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        let b = (info?["CFBundleVersion"] as? String) ?? "?"
        seq += 1
        let head = Entry(id: seq, time: Date(), level: .info, tag: "启动",
                         text: "—— NPTV \(v) (\(b)) · \(ProcessInfo.processInfo.operatingSystemVersionString) ——")
        buf.append(head); out.append(Self.format(head))
        if let u = pendingUnclean {
            pendingUnclean = nil
            seq += 1
            let w = Entry(id: seq, time: Date(), level: .warn, tag: "会话", text: "上次会话未正常结束，最后记录 \(Self.noticeFmt.string(from: u))")
            buf.append(w); out.append(Self.format(w))
        }
        return out
    }

    /// 保留规则（2.6.11）：只裁“超过 5000 行且早于 4 小时”的旧行；取较大者。
    /// 调用方须已持 lock。丢掉的行数与保留起点持久化，供导出截断说明用。
    private func trimLocked(now: Date = Date()) {
        let r = Self.applyRetention(buf, now: now, maxEntries: maxEntries, retainHours: retainHours)
        guard r.dropped > 0 else { return }
        buf = r.kept
        droppedLines += r.dropped
        retainedFrom = buf.first?.time
        UserDefaults.standard.set(droppedLines, forKey: droppedKey)
        if let f = retainedFrom { UserDefaults.standard.set(f.timeIntervalSince1970, forKey: retainedFromKey) }
    }

    func add(_ level: Level, _ tag: String, _ text: String) {
        let clean = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        var lines: [String] = []
        lock.lock()
        lines.append(contentsOf: ensureBannerLocked())
        seq += 1
        let e = Entry(id: seq, time: Date(), level: level, tag: tag, text: clean)
        buf.append(e)
        lines.append(Self.format(e))
        trimLocked()
        let cb = change
        lock.unlock()
        write(lines)
        cb?()
    }

    /// 同步追加一行（进后台/退出标记用）：异步写可能来不及。不持锁调用 io.sync——
    /// io 队列串行所有文件写，sync 块里只做文件追加、不碰锁，不会死锁。
    private func appendSync(_ level: Level, _ tag: String, _ text: String) {
        let clean = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        var lines: [String] = []
        lock.lock()
        lines.append(contentsOf: ensureBannerLocked())
        seq += 1
        let e = Entry(id: seq, time: Date(), level: level, tag: tag, text: clean)
        buf.append(e)
        lines.append(Self.format(e))
        trimLocked()
        let cb = change
        lock.unlock()
        let s = lines.joined(separator: "\n") + "\n"
        io.sync {
            guard let u = fileURL else { return }
            if !FileManager.default.fileExists(atPath: u.path) { _ = FileManager.default.createFile(atPath: u.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: u) {
                h.seekToEndOfFile()
                h.write(Data(s.utf8))
                h.closeFile()
            }
        }
        cb?()
    }

    private func write(_ lines: [String]) {
        guard let u = fileURL else { return }
        let s = lines.joined(separator: "\n") + "\n"
        io.async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            if !fm.fileExists(atPath: u.path) { _ = fm.createFile(atPath: u.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: u) {
                h.seekToEndOfFile()
                h.write(Data(s.utf8))
                h.closeFile()
                let size = (try? fm.attributesOfItem(atPath: u.path)[.size] as? UInt64) ?? 0
                // 2.6.11：超上限才重写为内存里保留的全部行（旧代码只留最近 1500 行）；
                // 只有确实能瘦身才重写，避免每次写日志都全量重写。
                if size > UInt64(self.maxFileBytes) {
                    let keep = self.entries.map(Self.format).joined(separator: "\n") + "\n"
                    if keep.utf8.count < Int(size) * 4 / 5 {
                        try? keep.write(to: u, atomically: true, encoding: .utf8)
                    }
                }
            }
        }
    }

    // MARK: 小工具

    /// 地址太长时截短（保留开头和结尾）
    static func short(_ s: String, _ max: Int = 260) -> String {
        guard s.count > max else { return s }
        return String(s.prefix(max - 60)) + "…" + String(s.suffix(50))
    }
    static func short(_ u: URL) -> String { short(u.absoluteString) }

    /// 返回内容的开头（解析失败时看看到底返回了什么）
    static func preview(_ d: Data, _ n: Int = 160) -> String {
        let s = String(decoding: d.prefix(n * 3), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "（空）" : String(s.prefix(n))
    }

    static func ms(_ t0: Date) -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
}
