import Foundation
import SwiftUI
import UIKit

// 2.5.0：离线下载（M4）。
// - 直链文件（mp4 / mkv / flv …）：后台 URLSession 下载（App 退到后台 / 被系统挂起也继续），暂停时保留断点数据。
// - HLS：取最高画质的子播放列表，逐个下载分片（每个任务同时 4 片），AES-128 加密的分片下载时就解密，
//   写一份本地 index.m3u8（相对路径）。播放直接用 file://…/index.m3u8，不起本地服务器。
//   HLS 分片用前台会话：App 在后台时向系统申请后台时间继续，被挂起后下次打开 App 自动从断点（已下好的分片）继续。
// - 同时下载 2 个任务；任务列表存 Application Support/Downloads/tasks.json，重启后未完成的自动继续。
// W4：播放某一集时先查 VODDownloads.shared.localFile(forEpisodeURL:)，有就直接播本地文件。

@MainActor
final class VODDownloads: ObservableObject {
    static let shared = VODDownloads()
    static let sessionID = "com.anniev.tvplayer.vod.downloads"
    static let maxConcurrent = 2

    @Published private(set) var tasks: [VODDownloadTask] = []
    @Published private(set) var usedBytes: Int64 = 0
    /// AppDelegate.handleEventsForBackgroundURLSession 交进来的完成回调
    var backgroundCompletion: (() -> Void)?

    private var running: [String: Task<Void, Never>] = [:]
    private var fileTasks: [String: URLSessionDownloadTask] = [:]
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private lazy var bgSession: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: c, delegate: VODDownloadDelegate.shared, delegateQueue: nil)
    }()
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 600
        c.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: c)
    }()
    private var lastSave = Date.distantPast

    nonisolated static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Downloads", isDirectory: true)
    }
    nonisolated static func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    private static var indexFile: URL { root.appendingPathComponent("tasks.json") }

    private init() {
        var dir = Self.root
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? dir.setResourceValues(rv)
        if let d = try? Data(contentsOf: Self.indexFile), let t = try? JSONDecoder().decode([VODDownloadTask].self, from: d) {
            tasks = t.map { x in
                var y = x
                // 上次运行中被打断的：重新排队（已下好的分片会跳过）
                if y.state == .downloading || y.state == .resolving { y.state = .queued }
                return y
            }
        }
        refreshUsage()
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { VODDownloads.shared.enteredBackground() }
        }
        // 重新连上后台会话：上次还在后台下载的直链任务接着用，不重复开
        bgSession.getAllTasks { list in
            let alive: [(String, URLSessionDownloadTask)] = list.compactMap { t in
                guard let d = t as? URLSessionDownloadTask, let id = t.taskDescription?.split(separator: "|").first.map(String.init),
                      t.state == .running || t.state == .suspended else { return nil }
                return (id, d)
            }
            Task { @MainActor in
                let me = VODDownloads.shared
                for (id, t) in alive {
                    guard let i = me.tasks.firstIndex(where: { $0.id == id }), me.tasks[i].state != .done else { t.cancel(); continue }
                    me.fileTasks[id] = t
                    me.tasks[i].state = .downloading
                    me.tasks[i].kind = .file
                    if t.state == .suspended { t.resume() }
                }
                me.pump()
            }
        }
    }

    // MARK: 查询

    /// 这一集下载好了：返回本地文件（file://）
    func localFile(forEpisodeURL url: String) -> URL? {
        guard let t = tasks.first(where: { $0.episodeURL == url && $0.state == .done }), !t.localPath.isEmpty else { return nil }
        let f = Self.root.appendingPathComponent(t.localPath)
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }

    func task(forEpisodeURL url: String, sourceID: UUID) -> VODDownloadTask? {
        tasks.first { $0.episodeURL == url && $0.sourceID == sourceID }
    }

    var activeCount: Int { tasks.filter { $0.state == .downloading || $0.state == .resolving || $0.state == .queued }.count }

    // MARK: 操作

    /// 加入下载（同一集不重复加）
    func enqueue(item: VODItem, line: VODLine, episodeIndex: Int, source: VODSource?) {
        guard line.episodes.indices.contains(episodeIndex) else { return }
        let ep = line.episodes[episodeIndex]
        let id = VODDownloadTask.makeID(ep.url, sourceID: item.sourceID)
        if let i = tasks.firstIndex(where: { $0.id == id }) {
            if tasks[i].state == .failed || tasks[i].state == .paused { tasks[i].state = .queued; tasks[i].error = ""; save(); pump() }
            return
        }
        let t = VODDownloadTask(id: id, episodeURL: ep.url, title: item.name, episodeName: ep.name, lineName: line.name,
                                sourceID: item.sourceID, vodID: item.vodID, pic: item.pic, index: episodeIndex)
        tasks.append(t)
        VODLog.i("下载", "加入下载：\(item.name) \(ep.name)")
        save(force: true)
        pump()
    }

    func enqueueAll(item: VODItem, line: VODLine, source: VODSource?) {
        for i in line.episodes.indices { enqueue(item: item, line: line, episodeIndex: i, source: source) }
    }

    func pause(_ id: String) {
        guard let i = tasks.firstIndex(where: { $0.id == id }), tasks[i].state != .done else { return }
        running[id]?.cancel(); running[id] = nil
        if let ft = fileTasks[id] {
            ft.cancel(byProducingResumeData: { data in
                if let data { try? data.write(to: Self.folder(id).appendingPathComponent("resume.data")) }
            })
            fileTasks[id] = nil
        }
        tasks[i].state = .paused
        save(force: true)
        pump()
    }

    func resume(_ id: String) {
        guard let i = tasks.firstIndex(where: { $0.id == id }), tasks[i].state == .paused || tasks[i].state == .failed else { return }
        tasks[i].state = .queued
        tasks[i].error = ""
        save(force: true)
        pump()
    }

    func delete(_ id: String) {
        running[id]?.cancel(); running[id] = nil
        fileTasks[id]?.cancel(); fileTasks[id] = nil
        tasks.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: Self.folder(id))
        save(force: true)
        refreshUsage()
        pump()
    }

    func deleteGroup(_ key: String) {
        for t in tasks where t.groupKey == key { delete(t.id) }
    }

    func refreshUsage() {
        let root = Self.root
        Task.detached(priority: .utility) {
            let n = VODDownloads.folderSize(root)
            await MainActor.run { VODDownloads.shared.usedBytes = n }
        }
    }

    nonisolated static func folderSize(_ u: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var n: Int64 = 0
        for case let f as URL in e { n += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return n
    }

    // MARK: 调度

    private func pump() {
        let busy = tasks.filter { $0.state == .downloading || $0.state == .resolving }.count
        var slots = Self.maxConcurrent - busy
        guard slots > 0 else { return }
        for t in tasks where t.state == .queued && slots > 0 {
            slots -= 1
            start(t.id)
        }
        if busy == 0 && slots == Self.maxConcurrent { endBackground() }
    }

    private func start(_ id: String) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[i].state = .resolving
        beginBackground()
        let t = tasks[i]
        running[id] = Task { [weak self] in
            await self?.run(t)
        }
    }

    private func update(_ id: String, _ f: (inout VODDownloadTask) -> Void) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        f(&tasks[i])
        save()
    }

    private func fail(_ id: String, _ why: String) {
        update(id) { $0.state = .failed; $0.error = why }
        running[id] = nil
        VODLog.w("下载", "下载失败：\(why)")
        save(force: true)
        pump()
    }

    private func finish(_ id: String, localPath: String) {
        update(id) { $0.state = .done; $0.progress = 1; $0.localPath = localPath; $0.error = "" }
        running[id] = nil
        fileTasks[id] = nil
        if let t = tasks.first(where: { $0.id == id }) { VODLog.i("下载", "下载完成：\(t.title) \(t.episodeName)") }
        save(force: true)
        refreshUsage()
        pump()
    }

    private func run(_ t: VODDownloadTask) async {
        // 1. 解析出真实媒体地址（和点播放一样：直链 / 探测网页 / 解析接口，结果 10 分钟缓存）
        var media = t.mediaURL
        var headers = t.headers
        if media.isEmpty {
            let store = VODStoreBridge.current
            let src = store?.source(t.sourceID)
            let r = await VODService.resolveCached(t.episodeURL, parses: (store?.parses ?? []).filter { $0.enabled }, source: src, flag: t.lineName)
            if Task.isCancelled { return }
            switch r {
            case .media(let p):
                media = p.url
                headers = p.headers
            case .failed(let why):
                fail(t.id, why); return
            }
            update(t.id) { $0.mediaURL = media; $0.headers = headers }
        }
        guard let u = URL(string: media), u.scheme?.lowercased().hasPrefix("http") == true else {
            fail(t.id, L("这一集的地址无法下载")); return
        }
        update(t.id) { $0.state = .downloading }
        try? FileManager.default.createDirectory(at: Self.folder(t.id), withIntermediateDirectories: true)
        // 2. 判断是不是 HLS（地址后缀或者内容）
        let isHLS: Bool
        if u.path.lowercased().hasSuffix(".m3u8") { isHLS = true }
        else if ["mp4", "mkv", "flv", "mov", "m4v", "webm", "avi", "ts"].contains(u.pathExtension.lowercased()) { isHLS = false }
        else {
            var req = URLRequest(url: u, timeoutInterval: 15)
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
            let head = (try? await session.data(for: req))?.0 ?? Data()
            isHLS = String(decoding: head.prefix(2048), as: UTF8.self).contains("#EXTM3U")
        }
        if Task.isCancelled { return }
        if isHLS { await runHLS(t.id, u, headers) } else { startFile(t.id, u, headers) }
    }

    // MARK: 直链文件（后台会话）

    private func startFile(_ id: String, _ u: URL, _ headers: [String: String]) {
        update(id) { $0.kind = .file }
        let resumeFile = Self.folder(id).appendingPathComponent("resume.data")
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resumeFile) {
            task = bgSession.downloadTask(withResumeData: data)
            try? FileManager.default.removeItem(at: resumeFile)
        } else {
            var req = URLRequest(url: u)
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(VODService.userAgent, forHTTPHeaderField: "User-Agent") }
            task = bgSession.downloadTask(with: req)
        }
        let ext = u.pathExtension.isEmpty ? "mp4" : u.pathExtension.lowercased()
        task.taskDescription = id + "|" + ext
        fileTasks[id] = task
        running[id] = nil
        task.resume()
    }

    /// 后台会话回调（主线程）
    func fileProgress(_ id: String, written: Int64, total: Int64) {
        guard let i = tasks.firstIndex(where: { $0.id == id }), tasks[i].state != .paused else { return }
        tasks[i].bytes = written
        tasks[i].progress = total > 0 ? Double(written) / Double(total) : 0
        if tasks[i].state != .downloading { tasks[i].state = .downloading }
        save()
    }

    func fileDone(_ id: String, localPath: String?, error: String?) {
        guard tasks.contains(where: { $0.id == id }) else { return }
        if let p = localPath { finish(id, localPath: p) }
        else if let e = error, tasks.first(where: { $0.id == id })?.state != .paused { fileTasks[id] = nil; fail(id, e) }
    }

    // MARK: HLS

    private func fetch(_ u: URL, _ headers: [String: String], range: String? = nil) async throws -> Data {
        var req = URLRequest(url: u, timeoutInterval: 20)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(VODService.userAgent, forHTTPHeaderField: "User-Agent") }
        if let r = range {
            // BYTERANGE "长度@起点"
            let p = r.split(separator: "@").compactMap { Int64($0) }
            if let len = p.first { let start = p.count > 1 ? p[1] : 0; req.setValue("bytes=\(start)-\(start + len - 1)", forHTTPHeaderField: "Range") }
        }
        let (d, resp) = try await session.data(for: req)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw VODError.http(h.statusCode) }
        return d
    }

    private func runHLS(_ id: String, _ u0: URL, _ headers: [String: String]) async {
        update(id) { $0.kind = .hls }
        do {
            var u = u0
            var text = String(decoding: try await fetch(u, headers), as: UTF8.self)
            if VODM3U8.isMaster(text), let best = VODM3U8.best(VODM3U8.variants(text, base: u)) {
                u = best.url
                text = String(decoding: try await fetch(u, headers), as: UTF8.self)
            }
            // 2.6.1 去广告：识别到插播广告就不下载广告片段（和在线播放一样，用删掉广告后的列表）
            if let c = VODHLS.cleanedForDownload(text, base: u, src: u0.absoluteString) {
                text = c.text
                VODLog.i("去广告", "离线下载：已从列表删除 \(c.removed) 段广告共 \(Int(c.secs.rounded())) 秒，不下载广告片段")
            }
            let m = VODM3U8.media(text, base: u)
            guard !m.segments.isEmpty else { fail(id, L("播放列表里没有分片")); return }
            let dir = Self.folder(id)
            update(id) { $0.totalSegments = m.segments.count }
            var keys: [URL: Data] = [:]
            func key(_ k: VODM3U8.Key?) async throws -> Data? {
                guard let k, k.method == "AES-128", let ku = k.url else {
                    if let k, k.method != "AES-128" { throw VODError.http(-2) }
                    return nil
                }
                if let d = keys[ku] { return d }
                let d = try await fetch(ku, headers)
                guard d.count == 16 else { throw VODError.http(-3) }
                keys[ku] = d
                return d
            }
            // init 分片（fMP4）
            var mapName: String?
            if let mu = m.map {
                let name = "init." + (mu.pathExtension.isEmpty ? "mp4" : mu.pathExtension.lowercased())
                let f = dir.appendingPathComponent(name)
                if !FileManager.default.fileExists(atPath: f.path) {
                    var d = try await fetch(mu, headers)
                    if let kd = try await key(m.mapKey), let iv = m.mapKey?.iv, let dec = VODCrypto.aesCBCDecrypt(d, key: kd, iv: iv) { d = dec }
                    try d.write(to: f, options: .atomic)
                }
                mapName = name
            }
            // 先取一次密钥（顺序下载，避免并发重复请求）
            for s in m.segments { _ = try await key(s.key) }
            // 分片：同时 4 个；已存在的跳过（断点续传）
            var done = 0
            var bytes: Int64 = 0
            var pending: [Int] = []
            for (i, s) in m.segments.enumerated() {
                let f = dir.appendingPathComponent(VODM3U8.segmentName(i, url: s.url))
                if let sz = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.int64Value, sz > 0 {
                    done += 1; bytes += sz
                } else { pending.append(i) }
            }
            update(id) { $0.doneSegments = done; $0.bytes = bytes; $0.progress = Double(done) / Double(m.segments.count) }
            let keyCopy = keys
            try await withThrowingTaskGroup(of: Int64.self) { g in
                var it = pending.makeIterator()
                let sess = session
                func add(_ i: Int) {
                    let s = m.segments[i]
                    let f = dir.appendingPathComponent(VODM3U8.segmentName(i, url: s.url))
                    g.addTask {
                        var lastErr: Error = VODError.timeout
                        for attempt in 0..<3 {
                            if Task.isCancelled { throw CancellationError() }
                            do {
                                var req = URLRequest(url: s.url, timeoutInterval: 30)
                                for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                                if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(VODService.userAgent, forHTTPHeaderField: "User-Agent") }
                                if let r = s.byteRange {
                                    let p = r.split(separator: "@").compactMap { Int64($0) }
                                    if let len = p.first { let st = p.count > 1 ? p[1] : 0; req.setValue("bytes=\(st)-\(st + len - 1)", forHTTPHeaderField: "Range") }
                                }
                                let (d0, resp) = try await sess.data(for: req)
                                if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw VODError.http(h.statusCode) }
                                var d = d0
                                if let k = s.key, let ku = k.url, let kd = keyCopy[ku] {
                                    guard let dec = VODCrypto.aesCBCDecrypt(d0, key: kd, iv: VODM3U8.iv(for: s)) else { throw VODError.http(-4) }
                                    d = dec
                                }
                                try d.write(to: f, options: .atomic)
                                return Int64(d.count)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                lastErr = error
                                try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 800_000_000)
                            }
                        }
                        throw lastErr
                    }
                }
                for _ in 0..<4 { if let i = it.next() { add(i) } }
                while let n = try await g.next() {
                    done += 1; bytes += n
                    let d = done, b = bytes
                    self.update(id) { $0.doneSegments = d; $0.bytes = b; $0.progress = Double(d) / Double(m.segments.count) }
                    if let i = it.next() { add(i) }
                }
            }
            if Task.isCancelled { return }
            let playlist = VODM3U8.localPlaylist(m, mapName: mapName)
            try Data(playlist.utf8).write(to: dir.appendingPathComponent("index.m3u8"), options: .atomic)
            finish(id, localPath: id + "/index.m3u8")
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            let why: String
            switch error {
            case VODError.http(-2): why = L("不支持这种加密方式（只支持 AES-128）")
            case VODError.http(-3): why = L("解密密钥无效")
            case VODError.http(-4): why = L("分片解密失败")
            default: why = VODErrorText.text(error)
            }
            fail(id, why)
        }
    }

    // MARK: 存盘 / 后台

    private func save(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastSave) > 3 else { return }
        lastSave = Date()
        let t = tasks
        let f = Self.indexFile
        DispatchQueue.global(qos: .utility).async {
            if let d = try? JSONEncoder().encode(t) { try? d.write(to: f, options: .atomic) }
        }
    }

    private func enteredBackground() {
        save(force: true)
        if activeCount > 0 { beginBackground() }
    }

    private func beginBackground() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "nptv.vod.download") { [weak self] in
            MainActor.assumeIsolated {
                self?.save(force: true)
                self?.endBackground()
            }
        }
    }

    private func endBackground() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }
}

/// 下载任务里需要影视源 / 解析接口：由 VODDownloadsView / VODDetailView 出现时登记当前 VODStore
@MainActor
enum VODStoreBridge {
    static weak var current: VODStore?
}

/// 后台会话代理（任意线程回调）：文件必须在回调返回前移走
final class VODDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    static let shared = VODDownloadDelegate()
    private var lastTick: [Int: Date] = [:]
    private let lock = NSLock()

    private static func parse(_ task: URLSessionTask) -> (id: String, ext: String)? {
        guard let d = task.taskDescription else { return nil }
        let p = d.split(separator: "|").map(String.init)
        guard let id = p.first, !id.isEmpty else { return nil }
        return (id, p.count > 1 ? p[1] : "mp4")
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let info = Self.parse(downloadTask) else { return }
        let id = info.id, ext = info.ext
        if let h = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            let code = h.statusCode
            Task { @MainActor in VODDownloads.shared.fileDone(id, localPath: nil, error: "HTTP \(code)") }
            return
        }
        let dir = VODDownloads.folder(id)
        let name = "video." + (ext.count <= 4 ? ext : "mp4")
        let dest = dir.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            Task { @MainActor in VODDownloads.shared.fileDone(id, localPath: id + "/" + name, error: nil) }
        } catch {
            let e = error.localizedDescription
            Task { @MainActor in VODDownloads.shared.fileDone(id, localPath: nil, error: e) }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = Self.parse(downloadTask)?.id else { return }
        lock.lock()
        let k = downloadTask.taskIdentifier
        let now = Date()
        let ok = now.timeIntervalSince(lastTick[k] ?? .distantPast) > 0.5
        if ok { lastTick[k] = now }
        lock.unlock()
        guard ok else { return }
        Task { @MainActor in VODDownloads.shared.fileProgress(id, written: totalBytesWritten, total: totalBytesExpectedToWrite) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = Self.parse(task)?.id else { return }
        // 暂停（cancel 产生断点数据）不算失败
        if (error as? URLError)?.code == .cancelled { return }
        if let data = (error as? URLError)?.downloadTaskResumeData {
            try? data.write(to: VODDownloads.folder(id).appendingPathComponent("resume.data"))
        }
        let e = error.localizedDescription
        Task { @MainActor in VODDownloads.shared.fileDone(id, localPath: nil, error: e) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            VODDownloads.shared.backgroundCompletion?()
            VODDownloads.shared.backgroundCompletion = nil
        }
    }
}

// MARK: 界面

/// 详情页每集的下载状态小图标
struct VODDownloadBadge: View {
    let task: VODDownloadTask?
    var body: some View {
        Group {
            if let t = task {
                switch t.state {
                case .done: Image(systemName: "arrow.down.circle.fill").foregroundColor(.green)
                case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundColor(.orange)
                case .paused: Image(systemName: "pause.circle.fill").foregroundColor(.secondary)
                default: Image(systemName: "arrow.down.circle").foregroundColor(.blue)
                }
            }
        }
        .font(.system(size: 10, weight: .bold))
    }
}

/// 下载管理：按影片分组，可播放 / 暂停 / 继续 / 删除，显示占用空间
struct VODDownloadsView: View {
    @EnvironmentObject var vod: VODStore
    @EnvironmentObject var player: VODPlayer
    @EnvironmentObject var store: Store
    @ObservedObject private var dl = VODDownloads.shared
    @State private var session: VODPlayback?

    private struct DLGroup: Identifiable {
        var id: String
        var items: [VODDownloadTask]
    }

    private var groups: [DLGroup] {
        var order: [String] = []
        var map: [String: [VODDownloadTask]] = [:]
        for t in dl.tasks {
            if map[t.groupKey] == nil { order.append(t.groupKey) }
            map[t.groupKey, default: []].append(t)
        }
        return order.map { k in DLGroup(id: k, items: (map[k] ?? []).sorted { $0.index < $1.index }) }
    }

    var body: some View {
        ZStack {
            AppBackground()
            List {
                Section {
                    HStack {
                        Text(L("已用空间"))
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: dl.usedBytes, countStyle: .file)).foregroundColor(.secondary)
                    }
                } footer: {
                    Text(L("下载好的剧集不联网也能播放（直接播放本地文件）。直链视频在后台也会继续下载；m3u8 分片在 App 退到后台后会继续一段时间，被系统暂停的下次打开 App 自动续传。"))
                }
                if dl.tasks.isEmpty {
                    Text(L("还没有下载。在影片详情里点「下载」。")).font(.footnote).foregroundColor(.secondary)
                }
                ForEach(groups) { g in
                    Section {
                        ForEach(g.items) { t in row(t, group: g.items) }
                            .onDelete { idx in for i in idx { dl.delete(g.items[i].id) } }
                    } header: {
                        Text(g.items.first?.title ?? "")
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
        .navigationTitle(L("下载"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { VODStoreBridge.current = vod; dl.refreshUsage() }
        .fullScreenCover(item: $session, onDismiss: { session = nil; vod.flushProgress() }) { s in
            VODPlayerScreen(session: s)
                .environmentObject(vod)
                .environmentObject(player)
                .environmentObject(store)
        }
    }

    private func row(_ t: VODDownloadTask, group: [VODDownloadTask]) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(t.episodeName.isEmpty ? t.title : t.episodeName).font(.subheadline.weight(.medium)).lineLimit(1)
                Group {
                    switch t.state {
                    case .done: Text(ByteCountFormatter.string(fromByteCount: t.bytes, countStyle: .file) + " · " + L("已下载"))
                    case .queued: Text(L("等待下载"))
                    case .resolving: Text(L("正在解析地址…"))
                    case .paused: Text(LF("已暂停 · %@%%", "\(Int(t.progress * 100))"))
                    case .failed: Text(t.error.isEmpty ? L("下载失败") : t.error).foregroundColor(.orange)
                    case .downloading:
                        Text(t.kind == .hls && t.totalSegments > 0
                             ? LF("%@/%@ 片 · %@", "\(t.doneSegments)", "\(t.totalSegments)", ByteCountFormatter.string(fromByteCount: t.bytes, countStyle: .file))
                             : LF("%@%% · %@", "\(Int(t.progress * 100))", ByteCountFormatter.string(fromByteCount: t.bytes, countStyle: .file)))
                    }
                }
                .font(.caption2).foregroundColor(.secondary).lineLimit(2)
                if t.state == .downloading || t.state == .paused {
                    ProgressView(value: t.progress).progressViewStyle(.linear)
                }
            }
            Spacer()
            switch t.state {
            case .done:
                Button { play(t, group: group) } label: { Image(systemName: "play.circle.fill").font(.title2) }
                    .buttonStyle(.borderless)
            case .paused, .failed:
                Button { dl.resume(t.id) } label: { Image(systemName: "arrow.clockwise.circle").font(.title2) }
                    .buttonStyle(.borderless)
            default:
                Button { dl.pause(t.id) } label: { Image(systemName: "pause.circle").font(.title2) }
                    .buttonStyle(.borderless)
            }
        }
    }

    /// 离线播放：用下载好的剧集组成一条「离线」线路，交给现有播放页（本地 file:// 地址直接起播）
    private func play(_ t: VODDownloadTask, group: [VODDownloadTask]) {
        let done = group.filter { $0.state == .done }
        let eps: [VODEpisode] = done.compactMap { x in
            guard let f = dl.localFile(forEpisodeURL: x.episodeURL) else { return nil }
            return VODEpisode(name: x.episodeName, url: f.absoluteString)
        }
        guard let idx = done.filter({ dl.localFile(forEpisodeURL: $0.episodeURL) != nil }).firstIndex(where: { $0.id == t.id }) else { return }
        var item = VODItem(sourceID: t.sourceID, vodID: t.vodID, name: t.title)
        item.pic = t.pic
        item.lines = [VODLine(name: L("离线"), episodes: eps)]
        player.store = store
        session = VODPlayback(item: item, lines: item.lines, line: 0, episode: idx, vod: vod, player: player)
    }
}
