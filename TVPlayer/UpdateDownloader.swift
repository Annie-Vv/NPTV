import Foundation
import UIKit
import CryptoKit

// MARK: - App 内下载新版本安装包
//
// 自签安装的 App 不能自己替换自己（iOS 限制），所以这里做到：
//   1. 在 App 里直接下载新安装包（几条加速线路先一起测速，选最快的；卡住自动换线路并断点续传）
//   2. 校验（大小 / sha256 / zip 头）
//   3. 弹出系统分享，选签名工具（如 LCSign）→ 更新工作区 → 签名安装
//
// 清单里需要的字段（老版本 App 会忽略这些字段）：
//   "ipa": "https://github.com/<owner>/<repo>/releases/download/build-N/NPTV-unsigned.ipa"
//   "size": 47497552        （可选，字节）
//   "sha256": "0595…"        （可选，小写十六进制）
//   "mirrors": ["https://example.com/"]   （可选，加速前缀，下载地址 = 前缀 + ipa）

/// 下载线程：URLSessionDataDelegate 把数据直接写进文件，支持从已下载的位置续传
final class UpdDLWorker: NSObject, URLSessionDataDelegate {
    private let fileURL: URL
    private var handle: FileHandle?
    private(set) var written: Int64
    private var failReason: String?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var cancelled = false

    /// 服务器告诉我们的完整大小（未知为 0）
    var onResponse: ((Int64) -> Void)?
    /// 已写入的总字节数
    var onData: ((Int64) -> Void)?
    /// 结束：nil = 成功，否则是失败原因
    var onDone: ((String?) -> Void)?

    init(file: URL, offset: Int64) {
        fileURL = file
        written = offset
        super.init()
    }

    func start(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
            written = 0
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60 * 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 2
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: q)
        session = s
        var req = URLRequest(url: url)
        req.setValue("NPTV-Updater", forHTTPHeaderField: "User-Agent")
        if written > 0 { req.setValue("bytes=\(written)-", forHTTPHeaderField: "Range") }
        let t = s.dataTask(with: req)
        task = t
        t.resume()
    }

    func cancel() {
        cancelled = true
        onResponse = nil
        onData = nil
        onDone = nil
        task?.cancel()
        // 文件句柄只在代理队列里关闭（didCompleteWithError），避免和正在进行的写入冲突
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let h = response as? HTTPURLResponse else {
            failReason = "无效响应"
            completionHandler(.cancel)
            return
        }
        let type = (h.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if type.contains("text/html") || type.contains("application/json") {
            failReason = "线路返回网页"
            completionHandler(.cancel)
            return
        }
        guard let fh = try? FileHandle(forWritingTo: fileURL) else {
            failReason = "无法写入文件"
            completionHandler(.cancel)
            return
        }
        switch h.statusCode {
        case 206 where written > 0:
            // 截到续传位置（同时把写入位置放到这里）
            fh.truncateFile(atOffset: UInt64(written))
        case 200, 206:
            // 不支持续传（或从头开始）：清空重下
            fh.truncateFile(atOffset: 0)
            written = 0
        default:
            failReason = "HTTP \(h.statusCode)"
            try? fh.close()
            completionHandler(.cancel)
            return
        }
        handle = fh
        let len = response.expectedContentLength
        onResponse?(len > 0 ? len + written : 0)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let fh = handle, !cancelled else { return }
        fh.write(data)
        written += Int64(data.count)
        onData?(written)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        if cancelled { return }
        if let r = failReason {
            onDone?(r)
        } else if let e = error {
            onDone?(e.localizedDescription)
        } else {
            onDone?(nil)
        }
    }
}

private enum UpdProbe: Sendable {
    case ok(String, Double)
    case bad
    case deadline
}

@MainActor
final class UpdateDownloader: ObservableObject {
    static let shared = UpdateDownloader()

    enum Phase: Equatable { case idle, probing, downloading, verifying, done, failed }

    @Published private(set) var phase: Phase = .idle
    /// 当前在下载 / 已下载的是哪个版本（build）
    @Published private(set) var build = 0
    @Published private(set) var received: Int64 = 0
    @Published private(set) var total: Int64 = 0
    /// 字节/秒
    @Published private(set) var speed: Double = 0
    @Published private(set) var message = ""
    @Published private(set) var sourceName = ""
    @Published private(set) var fileURL: URL?

    /// 测速最快 / 当前正在用的下载地址（“复制下载链接”用）
    private(set) var bestURL: String?

    /// 内置加速前缀（下载地址 = 前缀 + GitHub 地址）。在手机上会和直连一起测速，取最快的
    nonisolated static let builtInMirrors: [String] = [
        "https://gh-proxy.com/",
        "https://ghproxy.net/",
        "https://ghfast.top/",
        "https://gh.ddlc.top/",
        "https://github.moeyy.xyz/"
    ]

    private var manifest: UpdateManifest?
    private var ranked: [String] = []
    private var index = 0
    private var rounds = 0
    private var worker: UpdDLWorker?
    private var token = UUID()
    private var genID = 0
    private var lastBytesAt = Date()
    private var sampleBytes: Int64 = 0
    private var sampleAt = Date()
    private var watchdog: Timer?
    private var idleWas = false
    private var keepingAwake = false
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    private init() {}

    var busy: Bool { phase == .probing || phase == .downloading || phase == .verifying }

    var fraction: Double {
        let t = total > 0 ? total : Int64(manifest?.size ?? 0)
        guard t > 0 else { return 0 }
        return min(1, max(0, Double(received) / Double(t)))
    }

    // MARK: 文件位置

    nonisolated static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let f = docs.appendingPathComponent("Updates", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }

    nonisolated static var partialURL: URL { folder.appendingPathComponent("download.part") }

    nonisolated static func dest(for m: UpdateManifest) -> URL {
        let v = m.version.isEmpty ? String(m.build) : m.version
        return folder.appendingPathComponent("NPTV-\(v).ipa")
    }

    /// 已经是最新版本：删掉下载过的安装包
    nonisolated static func purgeStale() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let f = docs.appendingPathComponent("Updates", isDirectory: true)
        if FileManager.default.fileExists(atPath: f.path) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    nonisolated static func candidates(for m: UpdateManifest) -> [String] {
        guard let ipa = m.ipaURL?.absoluteString else { return [] }
        var out: [String] = []
        var prefixes = builtInMirrors
        for p in m.mirrors ?? [] where !p.isEmpty { prefixes.append(p) }
        for var p in prefixes {
            if !p.hasSuffix("/") { p += "/" }
            let s = p + ipa
            if !out.contains(s) { out.append(s) }
        }
        out.append(ipa)
        return out
    }

    nonisolated static func hostName(_ s: String) -> String {
        guard let h = URL(string: s)?.host else { return s }
        return h == "github.com" ? "GitHub" : h
    }

    // MARK: 开始 / 取消

    func start(_ m: UpdateManifest) {
        guard m.ipaURL != nil else { return }
        if busy, build == m.build { return }
        if phase == .done, build == m.build, let f = fileURL, FileManager.default.fileExists(atPath: f.path) {
            Self.presentShare(f)
            return
        }
        stopWorker()
        genID += 1
        let gen = genID
        manifest = m
        build = m.build
        received = 0
        total = Int64(m.size ?? 0)
        speed = 0
        message = ""
        fileURL = nil
        keepAwake(true)
        let dest = Self.dest(for: m)
        if FileManager.default.fileExists(atPath: dest.path) {
            // 之前已经下好：校验通过直接用
            phase = .verifying
            Task {
                let err = await Self.verify(dest, m)
                guard gen == self.genID else { return }
                if err == nil {
                    self.finish(dest)
                } else {
                    try? FileManager.default.removeItem(at: dest)
                    self.beginProbe(m, gen)
                }
            }
            return
        }
        beginProbe(m, gen)
    }

    func cancel() {
        genID += 1
        stopWorker()
        if phase != .done { try? FileManager.default.removeItem(at: Self.partialURL) }
        phase = .idle
        speed = 0
        keepAwake(false)
    }

    /// 复制最快的下载地址（还没测速就先测一下）
    func copyLink(_ m: UpdateManifest) {
        if let b = bestURL, build == m.build {
            UIPasteboard.general.string = b
            Updater.shared.showToast(L("下载链接已复制"))
            return
        }
        let cands = Self.candidates(for: m)
        guard !cands.isEmpty else { return }
        Updater.shared.showToast(L("正在选择最快的下载线路…"))
        Task {
            let r = await Self.probe(cands)
            let s = r.first ?? cands[cands.count - 1]
            if self.build == m.build || self.build == 0 { self.bestURL = s }
            UIPasteboard.general.string = s
            Updater.shared.showToast(L("下载链接已复制"))
        }
    }

    func reshare() {
        if let f = fileURL { Self.presentShare(f) }
    }

    // MARK: 流程

    private func beginProbe(_ m: UpdateManifest, _ gen: Int) {
        phase = .probing
        let cands = Self.candidates(for: m)
        Task {
            let r = await Self.probe(cands)
            guard gen == self.genID else { return }
            // 一个都没测通：还是按顺序都试一遍（直连放最前）
            if r.isEmpty {
                var all: [String] = [cands[cands.count - 1]]
                all.append(contentsOf: cands.dropLast())
                self.ranked = all
            } else {
                self.ranked = r
            }
            self.index = 0
            self.rounds = 0
            try? FileManager.default.removeItem(at: Self.partialURL)
            self.startCurrent()
        }
    }

    private func startCurrent() {
        stopWorker()
        if index >= ranked.count {
            if rounds < 1, !ranked.isEmpty {
                rounds += 1
                index = 0
            } else {
                fail(L("下载失败，请检查网络后重试"))
                return
            }
        }
        let s = ranked[index]
        guard let u = URL(string: s) else {
            index += 1
            startCurrent()
            return
        }
        bestURL = s
        sourceName = Self.hostName(s)
        phase = .downloading
        message = ""
        lastBytesAt = Date()
        sampleAt = Date()
        let offset = Self.fileSize(Self.partialURL)
        sampleBytes = offset
        received = offset
        let tk = UUID()
        token = tk
        let w = UpdDLWorker(file: Self.partialURL, offset: offset)
        w.onResponse = { [weak self] t in
            Task { @MainActor in
                guard let self = self, self.token == tk else { return }
                if t > 0, (self.manifest?.size ?? 0) <= 0 { self.total = t }
            }
        }
        w.onData = { [weak self] n in
            Task { @MainActor in
                guard let self = self, self.token == tk else { return }
                self.received = n
                self.lastBytesAt = Date()
            }
        }
        w.onDone = { [weak self] err in
            Task { @MainActor in
                guard let self = self, self.token == tk else { return }
                self.workerDone(err)
            }
        }
        worker = w
        w.start(u)
        startWatchdog()
    }

    private func workerDone(_ err: String?) {
        worker = nil
        if let e = err {
            message = e
            index += 1
            startCurrent()
            return
        }
        guard let m = manifest else { return }
        stopWatchdog()
        phase = .verifying
        speed = 0
        let gen = genID
        let part = Self.partialURL
        Task {
            let verr = await Self.verify(part, m)
            guard gen == self.genID else { return }
            if let v = verr {
                try? FileManager.default.removeItem(at: part)
                self.message = v
                self.index += 1
                if self.index < self.ranked.count {
                    self.startCurrent()
                } else {
                    self.fail(v)
                }
                return
            }
            let dest = Self.dest(for: m)
            let fm = FileManager.default
            try? fm.removeItem(at: dest)
            do {
                try fm.moveItem(at: part, to: dest)
            } catch {
                self.fail(L("无法保存安装包"))
                return
            }
            // 删掉其他旧安装包
            if let items = try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil) {
                for f in items where f.lastPathComponent != dest.lastPathComponent {
                    try? fm.removeItem(at: f)
                }
            }
            self.finish(dest)
        }
    }

    private func finish(_ dest: URL) {
        stopWatchdog()
        fileURL = dest
        received = Self.fileSize(dest)
        total = received
        speed = 0
        phase = .done
        keepAwake(false)
        Self.presentShare(dest)
    }

    private func fail(_ msg: String) {
        stopWorker()
        message = msg
        speed = 0
        phase = .failed
        keepAwake(false)
    }

    private func stopWorker() {
        token = UUID()
        worker?.cancel()
        worker = nil
        stopWatchdog()
    }

    // MARK: 卡住检测 + 速度

    private func startWatchdog() {
        stopWatchdog()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    private func tick() {
        guard phase == .downloading else { return }
        let now = Date()
        let dt = now.timeIntervalSince(sampleAt)
        if dt >= 1 {
            let inst = Double(received - sampleBytes) / dt
            speed = speed <= 0 ? inst : speed * 0.6 + inst * 0.4
            sampleBytes = received
            sampleAt = now
        }
        // 8 秒没有新数据：换下一条线路（从已下载的位置续传）
        if now.timeIntervalSince(lastBytesAt) > 8 {
            message = LF("%@ 太慢，换线路", sourceName)
            index += 1
            startCurrent()
        }
    }

    // MARK: 保持亮屏 / 后台多跑一会儿

    private func keepAwake(_ on: Bool) {
        if on {
            if !keepingAwake {
                keepingAwake = true
                idleWas = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
            }
            if bgTask == .invalid {
                bgTask = UIApplication.shared.beginBackgroundTask(withName: "NPTVUpdate") { [weak self] in
                    Task { @MainActor in self?.endBackground() }
                }
            }
        } else {
            if keepingAwake {
                keepingAwake = false
                UIApplication.shared.isIdleTimerDisabled = idleWas
            }
            endBackground()
        }
    }

    private func endBackground() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    // MARK: 测速：每条线路下载前 256 KB，3 秒内返回 zip 数据的按用时排序

    nonisolated static func probe(_ cands: [String]) async -> [String] {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        cfg.timeoutIntervalForResource = 4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        return await withTaskGroup(of: UpdProbe.self) { g in
            for s in cands {
                g.addTask {
                    guard let u = URL(string: s) else { return UpdProbe.bad }
                    var req = URLRequest(url: u)
                    req.setValue("bytes=0-262143", forHTTPHeaderField: "Range")
                    req.setValue("NPTV-Updater", forHTTPHeaderField: "User-Agent")
                    let t0 = Date()
                    guard let res = try? await session.data(for: req),
                          let h = res.1 as? HTTPURLResponse,
                          h.statusCode == 200 || h.statusCode == 206 else { return UpdProbe.bad }
                    let type = (h.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    if type.contains("text/html") || type.contains("json") { return UpdProbe.bad }
                    let head = [UInt8](res.0.prefix(2))
                    guard head.count == 2, head[0] == 0x50, head[1] == 0x4B else { return UpdProbe.bad }
                    return UpdProbe.ok(s, Date().timeIntervalSince(t0))
                }
            }
            g.addTask {
                try? await Task.sleep(nanoseconds: 4_500_000_000)
                return UpdProbe.deadline
            }
            var got: [(String, Double)] = []
            var pending = cands.count
            var graceStarted = false
            while let r = await g.next() {
                switch r {
                case .ok(let s, let t):
                    got.append((s, t))
                    pending -= 1
                    if !graceStarted {
                        // 第一条测通后最多再等 1 秒
                        graceStarted = true
                        g.addTask {
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            return UpdProbe.deadline
                        }
                    }
                case .bad:
                    pending -= 1
                case .deadline:
                    if graceStarted || got.isEmpty {
                        g.cancelAll()
                        pending = 0
                    }
                }
                if pending <= 0 { break }
            }
            g.cancelAll()
            return got.sorted { $0.1 < $1.1 }.map { $0.0 }
        }
    }

    // MARK: 校验

    nonisolated static func fileSize(_ u: URL) -> Int64 {
        let a = try? FileManager.default.attributesOfItem(atPath: u.path)
        return (a?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// nil = 通过
    nonisolated static func verify(_ file: URL, _ m: UpdateManifest) async -> String? {
        let size = fileSize(file)
        if size < 1024 { return "安装包不完整" }
        if let want = m.size, want > 0, Int64(want) != size { return "安装包大小不对" }
        guard let fh = try? FileHandle(forReadingFrom: file) else { return "无法读取安装包" }
        defer { try? fh.close() }
        let head = [UInt8](fh.readData(ofLength: 2))
        guard head.count == 2, head[0] == 0x50, head[1] == 0x4B else { return "下载到的不是安装包" }
        guard let want = m.sha256?.lowercased(), want.count == 64 else { return nil }
        fh.seek(toFileOffset: 0)
        var hasher = SHA256()
        while true {
            let chunk: Data = autoreleasepool { fh.readData(ofLength: 1 << 20) }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return hex == want ? nil : "安装包校验失败"
    }

    // MARK: 系统分享（选 LCSign / 存储到文件）

    static func presentShare(_ url: URL) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
              var top = win.rootViewController else { return }
        while let p = top.presentedViewController {
            if p.isBeingDismissed { break }
            top = p
        }
        if top is UIActivityViewController { return }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = win
            pop.sourceRect = CGRect(x: win.bounds.midX, y: win.bounds.maxY - 140, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        top.present(vc, animated: true)
    }
}
