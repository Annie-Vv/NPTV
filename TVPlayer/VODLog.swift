import Foundation

// 影视（点播）运行日志：网络请求、接口解析、剧集地址解析、播放内核起播 / 失败 / 切换。
// 只用 Foundation（和 VODService 一样可以在 Linux 上编译）。内存里保留最近 3000 条，
// 同时写到 Caches/vod-log.txt，App 重启后还能看到上一次的记录（超过 1 MB 自动裁掉旧的）。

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

    /// 日志变化时调用（任意线程）；界面层自己切回主线程
    var onChange: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return change }
        set { lock.lock(); change = newValue; lock.unlock() }
    }

    private let lock = NSLock()
    private var change: (() -> Void)?
    private var buf: [Entry] = []
    private var seq = 0
    private var startedSession = false
    private let maxEntries = 3000
    private let maxFileBytes = 1_000_000
    private let io = DispatchQueue(label: "nptv.vodlog", qos: .utility)
    private let fileURL: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("vod-log.txt")

    private static let lineFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        // 读回上一次的日志（最多最近 1500 行）
        guard let u = fileURL, let s = try? String(contentsOf: u, encoding: .utf8) else { return }
        let lines = s.split(separator: "\n", omittingEmptySubsequences: true).suffix(1500)
        for l in lines {
            seq += 1
            buf.append(Self.parse(String(l), id: seq))
        }
    }

    /// 一行："MM-dd HH:mm:ss.SSS L 标签 | 内容"
    private static func parse(_ l: String, id: Int) -> Entry {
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

    private static func format(_ e: Entry) -> String {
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
            buf.append(head)
            lines.append(head)
        }
        seq += 1
        let e = Entry(id: seq, time: Date(), level: level, tag: tag, text: clean)
        buf.append(e)
        lines.append(e)
        if buf.count > maxEntries { buf.removeFirst(buf.count - maxEntries) }
        let cb = change
        lock.unlock()
        write(lines)
        cb?()
    }

    var entries: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return buf
    }

    func clear() {
        lock.lock()
        buf.removeAll()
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
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("NPTV-影视日志.txt")
        try? text().write(to: u, atomically: true, encoding: .utf8)
        return u
    }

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
                    // 太大了：只留内存里最近的部分
                    let keep = self.entries.suffix(1500).map(Self.format).joined(separator: "\n") + "\n"
                    try? keep.write(to: u, atomically: true, encoding: .utf8)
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
