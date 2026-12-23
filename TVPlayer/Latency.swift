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

    /// 缓存里的结果：nil = 还没测；-1 = 超时；其他 = 毫秒
    func value(_ url: String) -> Int? { results[url]?.ms }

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
            Task { [weak self] in
                let ms = await Self.measure(u, session: s)
                self?.finish(u, ms)
            }
        }
    }

    private func finish(_ url: String, _ ms: Int) {
        running.remove(url)
        results[url] = (ms, Date())
        changed.send(url)
        pump()
    }

    private nonisolated static func measure(_ s: String, session: URLSession) async -> Int {
        guard let u = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s) else { return -1 }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        req.setValue("Mozilla/5.0 (iPhone) TVPlayer", forHTTPHeaderField: "User-Agent")
        let t0 = Date()
        do {
            let (bytes, resp) = try await session.bytes(for: req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            bytes.task.cancel()
            if let h = resp as? HTTPURLResponse, h.statusCode >= 400 { return -1 }
            return max(ms, 1)
        } catch {
            return -1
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

    var body: some View {
        HStack(spacing: 3) {
            Circle().fill(Latency.color(ms)).frame(width: 5, height: 5)
            Text(Latency.text(ms))
                .font(.system(size: compact ? 9 : 11, weight: .semibold).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundColor(.white)
        .padding(.horizontal, compact ? 5 : 7).padding(.vertical, compact ? 2 : 3)
        .background(Capsule().fill(Color.black.opacity(0.5)))
        .onAppear {
            ms = Latency.shared.value(url)
            if auto { Latency.shared.request(url) }
        }
        .onDisappear { if auto { Latency.shared.cancel(url) } }
        .onReceive(Latency.shared.changed.filter { [url] u in u == url }.receive(on: RunLoop.main)) { _ in
            ms = Latency.shared.value(url)
        }
        .onChange(of: url) { u in
            ms = Latency.shared.value(u)
            if auto { Latency.shared.request(u) }
        }
    }
}
