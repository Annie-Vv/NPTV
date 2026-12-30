import Foundation
import SwiftUI
import Combine

/// 线路延迟测速：请求一下线路地址，从发出到收到响应头的时间（毫秒）。
/// HLS 测的是取 m3u8 的时间，udpxy 直连 TS 测的是首字节时间。拿到响应头立刻断开，只用几 KB 流量。
/// 结果缓存 10 分钟，最多同时测 4 条。
@MainActor
final class Latency {
    static let shared = Latency()

    /// 某条线路的测速结果更新了（参数是线路地址）
    let changed = PassthroughSubject<String, Never>()

    static let timeout = -1          // 超时 / 失败
    private var results: [String: (ms: Int, at: Date)] = [:]
    private var v6: [String: Bool] = [:]
    private var queue: [String] = []
    private var running = Set<String>()
    private let maxRunning = 4
    private let maxAge: TimeInterval = 600

    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        c.timeoutIntervalForResource = 6
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c)
    }()

    private init() {}

    /// 2.5.0：每条线路要带的请求头（Store 解析订阅后写入），测速时带上，和播放时一致
    private var headerMap: [String: [String: String]] = [:]
    func setHeaders(_ m: [String: [String: String]]) { headerMap = m }

    /// 2.5.0：一次测一组线路（并行，最多 6 条同时），返回 地址 → 毫秒（-1 = 失败），结果也写进缓存
    func measureAll(_ urls: [String], headers: [String: [String: String]] = [:], limit: Int = 6) async -> [String: Int] {
        let list = urls.filter { $0.hasPrefix("http") }
        guard !list.isEmpty else { return [:] }
        let s = session
        var hdrs: [String: [String: String]] = [:]
        for u in list { hdrs[u] = headers[u] ?? headerMap[u] ?? [:] }
        let fixed = hdrs
        let res: [(String, Int, Bool?)] = await withTaskGroup(of: (String, Int, Bool?).self) { g in
            var next = 0
            while next < list.count && next < max(limit, 1) {
                let u = list[next]
                let h = fixed[u] ?? [:]
                g.addTask { let r = await Latency.measure(u, session: s, headers: h); return (u, r.ms, r.v6) }
                next += 1
            }
            var out: [(String, Int, Bool?)] = []
            for await r in g {
                out.append(r)
                if next < list.count {
                    let u = list[next]
                    let h = fixed[u] ?? [:]
                    g.addTask { let r = await Latency.measure(u, session: s, headers: h); return (u, r.ms, r.v6) }
                    next += 1
                }
            }
            return out
        }
        var map: [String: Int] = [:]
        for (u, ms, v6) in res {
            map[u] = ms
            results[u] = (ms, Date())
            if let b = v6 { self.v6[u] = b }
            changed.send(u)
        }
        return map
    }

    /// 缓存里的结果：nil = 还没测；-1 = 超时；其他 = 毫秒
    func value(_ url: String) -> Int? { results[url]?.ms }

    /// 这条线路是不是走 IPv6 连上的（nil = 还不知道）。地址本身是 IPv6 的直接判定。
    func isIPv6(_ url: String) -> Bool? {
        if Self.literalV6(url) { return true }
        return v6[url]
    }

    nonisolated static func literalV6(_ url: String) -> Bool {
        guard let h = URL(string: url)?.host else { return url.contains("://[") }
        return h.contains(":")
    }

    func isMeasuring(_ url: String) -> Bool { running.contains(url) || queue.contains(url) }

    /// 需要时测一下（10 分钟内测过就不测）
    func request(_ url: String, force: Bool = false) {
        guard url.hasPrefix("http") else { return }
        if !force, let r = results[url], Date().timeIntervalSince(r.at) < maxAge { return }
        if running.contains(url) { return }
        if let i = queue.firstIndex(of: url) {
            if force { queue.remove(at: i); queue.insert(url, at: 0) }
        } else if force {
            queue.insert(url, at: 0)
        } else {
            queue.append(url)
        }
        pump()
    }

    /// 屏幕上看不到的卡片不用测了
    func cancel(_ url: String) { queue.removeAll { $0 == url } }

    private func pump() {
        while running.count < maxRunning, !queue.isEmpty {
            let u = queue.removeFirst()
            if running.contains(u) { continue }
            running.insert(u)
            let s = session
            let h = headerMap[u] ?? [:]
            Task { [weak self] in
                let r = await Self.measure(u, session: s, headers: h)
                self?.finish(u, r.ms, r.v6)
            }
        }
    }

    private func finish(_ url: String, _ ms: Int, _ isV6: Bool?) {
        running.remove(url)
        results[url] = (ms, Date())
        if let b = isV6 { v6[url] = b }
        changed.send(url)
        pump()
    }

    private nonisolated static func measure(_ s: String, session: URLSession, headers: [String: String] = [:]) async -> (ms: Int, v6: Bool?) {
        guard let u = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s) else { return (-1, nil) }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        req.setValue("Mozilla/5.0 (iPhone) TVPlayer", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers where !v.isEmpty { req.setValue(v, forHTTPHeaderField: k) }
        let catcher = MetricsCatcher()
        let t0 = Date()
        do {
            let (bytes, resp) = try await session.bytes(for: req, delegate: catcher)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            bytes.task.cancel()
            // 连接用的是哪个地址：系统在任务结束后才给，最多等 0.5 秒
            var v6: Bool?
            for _ in 0..<10 {
                if let a = catcher.remote { v6 = a.contains(":"); break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if let h = resp as? HTTPURLResponse, h.statusCode >= 400 { return (-1, v6) }
            return (max(ms, 1), v6)
        } catch {
            return (-1, catcher.remote.map { $0.contains(":") })
        }
    }

    /// 显示用的文字和颜色
    nonisolated static func text(_ ms: Int?) -> String {
        guard let ms = ms else { return "…" }
        if ms < 0 { return L("超时") }
        return "\(ms)ms"
    }

    nonisolated static func color(_ ms: Int?) -> Color {
        guard let ms = ms else { return .gray }
        if ms < 0 { return .red }
        if ms < 150 { return .green }
        if ms < 400 { return .yellow }
        return .red
    }
}

/// 延迟小标签：自己订阅这条线路的测速结果，只在结果变化时重绘
struct LatencyBadge: View {
    let url: String
    var compact = false
    /// 出现时自动测速
    var auto = true
    @State private var ms: Int?
    @State private var v6 = false

    var body: some View {
        HStack(spacing: 3) {
            Circle().fill(Latency.color(ms)).frame(width: 5, height: 5)
            Text(StreamProto.isHTTP(url) ? Latency.text(ms) : StreamProto.label(url))
                .font(.system(size: compact ? 9 : 11, weight: .semibold).monospacedDigit())
                .lineLimit(1)
            if v6 {
                Text("IPv6")
                    .font(.system(size: compact ? 8 : 9, weight: .heavy))
                    .foregroundColor(.white)
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color(red: 0.2, green: 0.55, blue: 1)))
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, compact ? 5 : 7).padding(.vertical, compact ? 2 : 3)
        .background(Capsule().fill(Color.black.opacity(0.5)))
        .onAppear {
            ms = Latency.shared.value(url)
            v6 = Latency.shared.isIPv6(url) ?? false
            if auto { Latency.shared.request(url) }
        }
        .onDisappear { if auto { Latency.shared.cancel(url) } }
        .onReceive(Latency.shared.changed.filter { [url] u in u == url }.receive(on: RunLoop.main)) { _ in
            ms = Latency.shared.value(url)
            v6 = Latency.shared.isIPv6(url) ?? false
        }
        .onChange(of: url) { u in
            ms = Latency.shared.value(u)
            v6 = Latency.shared.isIPv6(u) ?? false
            if auto { Latency.shared.request(u) }
        }
    }
}

/// 记下这次请求实际连到的服务器地址（判断走的是不是 IPv6）
final class MetricsCatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var addr: String?
    var remote: String? { lock.lock(); defer { lock.unlock() }; return addr }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let a = metrics.transactionMetrics.last(where: { $0.remoteAddress != nil })?.remoteAddress
        lock.lock(); addr = a; lock.unlock()
    }
}
