import Foundation

// 2.5.0 直播运行日志：起播（内核 / 线路）、第一帧耗时、内核回退原因、换线、卡住 / 看门狗、打断、回看、错误。
// 只是记录和查看，不改任何日志级别、不加自动重试。只用 Foundation（可以在 Linux 上做单元测试）。
// 内存里保留最近 2000 条（环形），同时写到 Caches/live.log，App 重启后还能看到上一次的记录（超过 1 MB 自动裁掉旧的）。

final class LiveLog: @unchecked Sendable {
    enum Level: String { case info = "I", warn = "W", error = "E" }

    struct Entry: Identifiable {
        let id: Int
        let time: Date
        let level: Level
        let tag: String
        let text: String
    }

    static let shared = LiveLog()

    static func i(_ tag: String, _ text: String) { shared.add(.info, tag, text) }
    static func w(_ tag: String, _ text: String) { shared.add(.warn, tag, text) }
    static func e(_ tag: String, _ text: String) { shared.add(.error, tag, text) }

    /// 日志变化时调用（任意线程）；界面层自己切回主线程
    var onChange: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return change }
        set { lock.lock(); change = newValue; lock.unlock() }
    }

    private let lock = NSLock()
    private var change: (() -> Void)?
    /// 环形缓冲：ring[head..] + ring[..head] 是按时间顺序的全部日志
    private var ring: [Entry] = []
    private var head = 0
    private var seq = 0
    private var startedSession = false
    let maxEntries: Int
    private let maxFileBytes = 1_000_000
    private let io = DispatchQueue(label: "nptv.livelog", qos: .utility)
    private let fileURL: URL?

    private static let lineFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    private convenience init() {
        self.init(fileURL: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("live.log"), maxEntries: 2000)
    }

    /// 单元测试用：自定义文件和容量
    init(fileURL: URL?, maxEntries: Int) {
        self.fileURL = fileURL
        self.maxEntries = max(10, maxEntries)
        // 读回上一次的日志（最多最近 1000 行）
        guard let u = fileURL, let s = try? String(contentsOf: u, encoding: .utf8) else { return }
        let lines = s.split(separator: "\n", omittingEmptySubsequences: true).suffix(min(1000, self.maxEntries))
        for l in lines {
            seq += 1
            append(Self.parse(String(l), id: seq))
        }
    }

    private func append(_ e: Entry) {
        if ring.count < maxEntries {
            ring.append(e)
        } else {
            ring[head] = e
            head = (head + 1) % maxEntries
        }
    }

    /// 一行："MM-dd HH:mm:ss.SSS L 标签 | 内容"
    static func parse(_ l: String, id: Int) -> Entry {
        let parts = l.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        if parts.count == 4, let lv = Level(rawValue: String(parts[2])),
           let d = lineFmt.date(from: String(parts[0]) + " " + String(parts[1])) {
            let rest = String(parts[3])
            if let r = rest.range(of: " | ") {
                return Entry(id: id, time: d, level: lv, tag: String(rest[..<r.lowerBound]), text: String(rest[r.upperBound...]))
            }
            return Entry(id: id, time: d, level: lv, tag: "", text: rest)
        }
        return Entry(id: id, time: Date.distantPast, level: .info, tag: "", text: l)
    }

    static func format(_ e: Entry) -> String {
        "\(lineFmt.string(from: e.time)) \(e.level.rawValue) \(e.tag) | \(e.text)"
    }

    func add(_ level: Level, _ tag: String, _ text: String) {
        let clean = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        var lines: [Entry] = []
        lock.lock()
        if !startedSession {
            startedSession = true
            let info = Bundle.main.infoDictionary
            let v = (info?["CFBundleShortVersionString"] as? String) ?? "?"
            let b = (info?["CFBundleVersion"] as? String) ?? "?"
            seq += 1
            let head = Entry(id: seq, time: Date(), level: .info, tag: "启动",
                             text: "—— NPTV \(v) (\(b)) · \(ProcessInfo.processInfo.operatingSystemVersionString) ——")
            append(head)
            lines.append(head)
        }
        seq += 1
        let e = Entry(id: seq, time: Date(), level: level, tag: tag, text: clean)
        append(e)
        lines.append(e)
        let cb = change
        lock.unlock()
        write(lines)
        cb?()
    }

    /// 按时间顺序的全部日志
    var entries: [Entry] {
        lock.lock(); defer { lock.unlock() }
        if ring.count < maxEntries || head == 0 { return ring }
        return Array(ring[head...]) + Array(ring[..<head])
    }

    func clear() {
        lock.lock()
        ring.removeAll()
        head = 0
        let cb = change
        lock.unlock()
        io.async { [fileURL] in
            if let u = fileURL { try? FileManager.default.removeItem(at: u) }
        }
        cb?()
    }

    /// 全部日志的文字（复制 / 分享用）
    func text(problemsOnly: Bool = false) -> String {
        entries.filter { !problemsOnly || $0.level != .info }.map(Self.format).joined(separator: "\n")
    }

    /// 导出成临时文件（分享用）
    func exportFile() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("NPTV-直播日志.txt")
        try? text().write(to: u, atomically: true, encoding: .utf8)
        return u
    }

    /// 等所有待写入的内容落盘（测试用）
    func flush() { io.sync {} }

    private func write(_ es: [Entry]) {
        guard let u = fileURL else { return }
        let s = es.map(Self.format).joined(separator: "\n") + "\n"
        io.async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            if !fm.fileExists(atPath: u.path) { fm.createFile(atPath: u.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: u) {
                h.seekToEndOfFile()
                h.write(Data(s.utf8))
                let size = h.offsetInFile
                h.closeFile()
                if size > UInt64(self.maxFileBytes) {
                    let keep = self.entries.suffix(1000).map(Self.format).joined(separator: "\n") + "\n"
                    try? keep.write(to: u, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    // MARK: 小工具

    /// 地址太长时截短（保留开头和结尾）
    static func short(_ s: String, _ max: Int = 200) -> String {
        guard s.count > max else { return s }
        return String(s.prefix(max - 50)) + "…" + String(s.suffix(40))
    }

    static func ms(_ t0: Date) -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
}
