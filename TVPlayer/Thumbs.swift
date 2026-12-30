import UIKit
import Combine
import Network
@preconcurrency import MobileVLCKit

/// 频道预览图：后台悄悄连一下线路截一帧（不出声）。
/// 屏幕上看得到的台 5 分钟更新，其他台 30 分钟；播放时暂停截图省流量。
/// 图片在后台线程解码好再交给界面，滑动列表不掉帧；每张卡片只在自己的图变了时才刷新。
@MainActor
final class Thumbs {
    static let shared = Thumbs()

    /// 某个频道的预览图更新了（参数是频道名）
    let changed = PassthroughSubject<String, Never>()
    var enabled = true
    var wifiOnly = true
    /// 播放时暂停：排队的清空，正在截图的后台连接也立即断开（不和正在起播的频道抢带宽）
    var paused = false {
        didSet {
            if !paused { refreshVisible(); return }
            queue.removeAll()
            background.removeAll()
            cancelRunning()
        }
    }

    /// 内存缓存有上限（约 24 MB，按位图字节算），收到内存警告全部清掉；手机里的缓存不受影响
    private let mem: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 24 * 1024 * 1024
        c.countLimit = 400
        return c
    }()
    /// 内存里有图的频道名（NSCache 不能遍历；清理时用来通知卡片）
    private var memNames = Set<String>()
    private var memoryObserver: NSObjectProtocol?
    /// 预览图最大宽度（和 VLC 截图一样 480）
    nonisolated static let maxWidth: CGFloat = 480
    private var loading = Set<String>()
    private var stamps: [String: Date] = [:]
    private var queue: [(name: String, url: String)] = []
    private var background: [(name: String, url: String)] = []
    private var inflight = Set<String>()
    private var jobs: [String: SnapJob] = [:]
    private var visible: [String: String] = [:]   // 频道名 -> 线路地址
    private var expensive = false
    private let monitor = NWPathMonitor()
    private var timer: Timer?
    private let maxRunning = 3
    private let maxAge: TimeInterval = 300
    private nonisolated static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("thumbs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private init() {
        monitor.pathUpdateHandler = { [weak self] p in
            let e = p.isExpensive
            Task { @MainActor in self?.expensive = e }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshVisible() }
        }
        // 读出手机里已有预览图的时间，决定哪些需要重新截
        let found: [(String, Date)] = {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
            return items.compactMap { u in
                let key = u.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: "/")
                guard let d = Data(base64Encoded: key), let n = String(data: d, encoding: .utf8),
                      let t = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
                return (n, t)
            }
        }()
        for (n, t) in found { stamps[n] = t }
        memoryObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropMemory() }
        }
    }

    /// 内存警告：清掉内存里的预览图（卡片之后从手机缓存重新读）
    private func dropMemory() {
        mem.removeAllObjects()
        memNames.removeAll()
    }

    private func memGet(_ name: String) -> UIImage? { mem.object(forKey: name as NSString) }

    private func memSet(_ name: String, _ img: UIImage) {
        mem.setObject(img, forKey: name as NSString, cost: Self.cost(img))
        memNames.insert(name)
    }

    /// 解码后的位图字节数
    nonisolated private static func cost(_ img: UIImage) -> Int {
        if let cg = img.cgImage { return max(cg.bytesPerRow * cg.height, 1) }
        let s = img.size, sc = img.scale
        return max(Int(s.width * sc * s.height * sc * 4), 1)
    }

    /// 缩到最大 480 宽（MPV / KSPlayer / AetherEngine 截的是原画，1080p 一张约 8 MB 位图、4K 约 33 MB）
    nonisolated static func downscaled(_ img: UIImage) -> UIImage {
        // 只用 CoreGraphics：后台线程安全
        guard let cg = img.cgImage, cg.width > Int(maxWidth), cg.height > 0 else { return img }
        let w = Int(maxWidth)
        let h = max(1, Int((maxWidth * CGFloat(cg.height) / CGFloat(cg.width)).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return img }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return img }
        return UIImage(cgImage: out)
    }

    /// 停掉正在跑的截图（播放器在后台回收），不当作失败
    private func cancelRunning() {
        let running = Array(jobs.values)
        jobs.removeAll()
        inflight.removeAll()
        for j in running { j.cancel() }
    }

    private nonisolated static func file(_ name: String) -> URL {
        let key = Data(name.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent(key + ".jpg")
    }

    /// 内存里已有的图（不读磁盘）
    func cached(_ name: String) -> UIImage? { memGet(name) }

    /// 后台读手机里缓存的图，读好后通知卡片
    func load(_ name: String) {
        guard memGet(name) == nil, !loading.contains(name) else { return }
        loading.insert(name)
        Task.detached(priority: .utility) {
            // 旧版本存过原画尺寸的图：读出来也先缩到 480 宽
            let img = UIImage(contentsOfFile: Self.file(name).path).map { Self.downscaled($0) }.flatMap { $0.preparingForDisplay() ?? $0 }
            await MainActor.run {
                self.loading.remove(name)
                if let i = img, self.memGet(name) == nil { self.memSet(name, i); self.changed.send(name) }
            }
        }
    }

    func put(_ name: String, _ img: UIImage) {
        stamps[name] = Date()
        Task.detached(priority: .utility) {
            let small = Self.downscaled(img)
            let ready = small.preparingForDisplay() ?? small
            if let d = small.jpegData(compressionQuality: 0.7) { try? d.write(to: Self.file(name)) }
            await MainActor.run {
                self.memSet(name, ready)
                self.changed.send(name)
            }
        }
    }

    // MARK: 缓存清理

    nonisolated static func diskSize() -> Int64 { CacheSize.folder(dir) }

    /// 删掉所有预览图（内存 + 手机里的），卡片会回到显示台标，之后重新截图
    func clearAll() {
        let names = Array(memNames)
        dropMemory()
        stamps.removeAll()
        queue.removeAll()
        background.removeAll()
        let d = Self.dir
        Task.detached(priority: .utility) { CacheSize.clear(d) }
        for n in names { changed.send(n) }
    }

    private var allowed: Bool { enabled && !paused && !(wifiOnly && expensive) }

    func appear(_ name: String, url: String) {
        visible[name] = url
        load(name)
        request(name, url)
    }

    /// 把整个频道列表排在后面慢慢截，滑到哪儿图都已经有了
    func prefetch(_ list: [(String, String)]) {
        guard allowed else { return }
        for (n, u) in list {
            if let t = stamps[n], Date().timeIntervalSince(t) < 1800 { continue }   // 不在屏幕上的台 30 分钟才更新一次
            if inflight.contains(n) || queue.contains(where: { $0.name == n }) { continue }
            background.append((n, u))
        }
        pump()
    }
    func disappear(_ name: String) {
        visible[name] = nil
        queue.removeAll { $0.name == name }
    }

    private func refreshVisible() {
        for (n, u) in visible { request(n, u) }
    }

    private func request(_ name: String, _ url: String) {
        guard allowed else { return }
        if let t = stamps[name], Date().timeIntervalSince(t) < maxAge { return }
        if inflight.contains(name) || queue.contains(where: { $0.name == name }) { return }
        queue.append((name, url))
        pump()
    }

    private func pump() {
        while inflight.count < maxRunning, allowed, !(queue.isEmpty && background.isEmpty) {
            let j = queue.isEmpty ? background.removeFirst() : queue.removeFirst()
            if let t = stamps[j.name], Date().timeIntervalSince(t) < (visible[j.name] != nil ? maxAge : 1800) { continue }
            if inflight.contains(j.name) { continue }
            guard let u = URL(string: j.url) else { continue }
            inflight.insert(j.name)
            let job = SnapJob(url: u)
            jobs[j.name] = job
            job.run { [weak self] img in
                guard let self = self else { return }
                self.inflight.remove(j.name)
                self.jobs[j.name] = nil
                if let i = img { self.put(j.name, i) } else { self.stamps[j.name] = Date().addingTimeInterval(-self.maxAge + 120) } // 失败 2 分钟后再试
                self.pump()
            }
        }
    }
}

/// 一次截图：静音连上线路，出画面 1 秒后截一帧，15 秒内没截到就放弃
@MainActor
final class SnapJob {
    private var player: VLCMediaPlayer! = VLCMediaPlayer()
    private let view = UIView(frame: CGRect(x: -1000, y: 0, width: 320, height: 180))
    private let path = NSTemporaryDirectory() + "snap-\(UUID().uuidString).png"
    private var timer: Timer?
    private var started = Date()
    private var firstFrame: Date?
    private var requested = false
    private var done: (@MainActor (UIImage?) -> Void)?

    init(url: URL) {
        let m = VLCMedia(url: url)
        m.addOption(":no-audio")
        m.addOptions(["network-caching": 300, "live-caching": 300, "spu": false])
        player.media = m
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        player.drawable = view
    }

    func run(_ completion: @escaping @MainActor (UIImage?) -> Void) {
        done = completion
        if let w = Orientation.scene?.windows.first { w.insertSubview(view, at: 0) }
        started = Date()
        player.play()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard let player = player else { return }
        if Date().timeIntervalSince(started) > 10 { finish(nil); return }
        if firstFrame == nil, player.hasVideoOut { firstFrame = Date() }
        if let f = firstFrame, !requested, Date().timeIntervalSince(f) > 0.3 {
            requested = true
            player.saveVideoSnapshot(at: path, withWidth: 480, andHeight: 0)
        }
        if requested, let i = UIImage(contentsOfFile: path), i.size.width > 0 { finish(i) }
    }

    /// 取消：马上断开（后台回收），不回调
    func cancel() {
        done = nil
        finish(nil)
    }

    private func finish(_ img: UIImage?) {
        timer?.invalidate()
        timer = nil
        if let p = player {
            player = nil
            let v = view
            VLCReaper.retire(p) { v.removeFromSuperview() }   // 截图播放器也在后台停止/销毁
        }
        try? FileManager.default.removeItem(atPath: path)
        let d = done
        done = nil
        d?(img)
    }
}
