import Foundation
import Combine

// 失效剧集记忆 + 解析接口健康记录 + 官方视频站判断。
// - 某条线路的某一集在源站 404 / 410：记 30 分钟。换线路时跳过它，所有线路都失效时立刻提示，不再反复请求。
// - 解析接口返回 5xx / 网页 / 空 / 超时：记 10 分钟，这段时间内不再请求它（日志只提示一次）。
// - 解析接口只对官方视频站的网页地址有用（爱奇艺、腾讯、优酷、芒果……）；采集站 CDN 的分享页不该交给它们。

/// 失效剧集（线程安全，界面可以订阅 rev 刷新）
final class VODDead: ObservableObject, @unchecked Sendable {
    static let shared = VODDead()
    /// 每次有新的失效记录就加 1（详情页据此刷新“失效”标记）
    @Published private(set) var rev = 0

    private let lock = NSLock()
    private var dead: [String: (why: String, at: Date)] = [:]
    private static let ttl: TimeInterval = 30 * 60

    static func key(_ raw: String, source: VODSource?, flag: String) -> String {
        (source?.id.uuidString ?? "") + "|" + flag + "|" + raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 失败原因是不是“源站文件不存在”（404 / 410）
    static func isGone(_ why: String) -> Bool {
        why.contains("HTTP 404") || why.contains("HTTP 410")
    }

    static func isGone(_ e: Error) -> Bool {
        if let v = e as? VODError, case .http(let c) = v { return c == 404 || c == 410 }
        return false
    }

    func mark(_ raw: String, source: VODSource?, flag: String, why: String) {
        let k = Self.key(raw, source: source, flag: flag)
        lock.lock()
        let isNew = dead[k] == nil
        dead[k] = (why: why, at: Date())
        lock.unlock()
        guard isNew else { return }
        DispatchQueue.main.async { self.rev += 1 }
    }

    /// 已知失效：返回原因；否则 nil
    func reason(_ raw: String, source: VODSource?, flag: String) -> String? {
        let k = Self.key(raw, source: source, flag: flag)
        lock.lock(); defer { lock.unlock() }
        guard let d = dead[k] else { return nil }
        if Date().timeIntervalSince(d.at) > Self.ttl { dead[k] = nil; return nil }
        return d.why
    }

    func isDead(_ raw: String, source: VODSource?, flag: String) -> Bool {
        reason(raw, source: source, flag: flag) != nil
    }

    /// 用户手动重试：清掉这一集的失效记录
    func clear(_ raw: String, source: VODSource?, flag: String) {
        let k = Self.key(raw, source: source, flag: flag)
        lock.lock(); dead[k] = nil; lock.unlock()
    }
}

/// 解析接口健康记录：最近失败的接口 10 分钟内跳过
final class VODParseHealth: @unchecked Sendable {
    static let shared = VODParseHealth()
    private let lock = NSLock()
    private var bad: [String: Date] = [:]
    private var notedSkip: Set<String> = []
    private static let ttl: TimeInterval = 10 * 60

    func markBad(_ url: String) {
        lock.lock(); bad[url] = Date(); notedSkip.remove(url); lock.unlock()
    }

    func markGood(_ url: String) {
        lock.lock(); bad[url] = nil; lock.unlock()
    }

    /// 分出能用的和最近失败要跳过的；newlySkipped = 这次才开始跳过的（日志只提示一次）
    func split(_ parses: [VODParse]) -> (usable: [VODParse], skipped: [VODParse], newlySkipped: [VODParse]) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        var u: [VODParse] = [], s: [VODParse] = [], n: [VODParse] = []
        for p in parses {
            if let t = bad[p.url], now.timeIntervalSince(t) < Self.ttl {
                s.append(p)
                if !notedSkip.contains(p.url) { notedSkip.insert(p.url); n.append(p) }
            } else {
                if bad[p.url] != nil { bad[p.url] = nil; notedSkip.remove(p.url) }
                u.append(p)
            }
        }
        return (u, s, n)
    }
}

/// 官方视频站（解析接口就是为这些网页准备的）
enum OfficialSite {
    private static let domains = [
        "iqiyi.com", "iq.com", "qq.com", "youku.com", "tudou.com", "mgtv.com", "bilibili.com", "b23.tv",
        "le.com", "letv.com", "pptv.com", "sohu.com", "m1905.com", "1905.com", "miguvideo.com", "migu.cn",
        "cctv.com", "cntv.cn", "ixigua.com", "wasu.cn", "fun.tv", "acfun.cn", "douyin.com", "kankan.com"
    ]

    /// TVBox 默认的 VIP 线路 flag（config 里的 "flags"）：这些线路的剧集地址是官方站网页，要交给解析接口
    private static let vipFlags: Set<String> = [
        "youku", "qq", "iqiyi", "qiyi", "letv", "le", "sohu", "tudou", "pptv", "mgtv", "wasu", "bilibili",
        "renrenmi", "xigua", "m1905", "migu", "miguvideo", "imgo", "cntv", "funshion", "acfun"
    ]

    /// 线路 flag 是不是 VIP 线路（和 TVBox 一样按 flag 全名匹配，不分大小写）
    /// 2.5.0：再加上已导入配置根级 flags 里的线路名（和 TVBox 一样，配置的 flags 决定哪些线路走解析）
    static func isVIPFlag(_ flag: String) -> Bool {
        let f = flag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return vipFlags.contains(f) || VODConfigExtras.flags().contains(f)
    }

    static func matches(_ url: String) -> Bool {
        guard let h = URL(string: url)?.host?.lowercased() else { return false }
        return domains.contains { h == $0 || h.hasSuffix("." + $0) }
    }
}
