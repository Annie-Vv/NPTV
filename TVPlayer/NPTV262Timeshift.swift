import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking   // Linux 单元测试用；iOS 上不存在这个模块
#endif

// 2.6.2 直播暂停续看（本机时移）。
//
// 做法和 TiviMate / APTV 的“暂停直播”一样：平时不缓存；用户按暂停的那一刻才开始把直播的 HLS 片段
// 一段段下载到临时目录，继续播放时播放本机列表（file:// 的 m3u8，片段是本机文件），从暂停处接着看，
// 进度条可以在已缓存的范围里往回 / 往前拖。没有本地代理、没有本地服务器：播放器直接读文件。
// 上限 600 MB / 30 分钟（超出从最早的片段开始删）；回到直播、换台、退出播放时整个目录删掉。
// 只支持 HLS 线路（m3u8）；其他协议 VLC 用自带的 timeshift，系统内核用 AVPlayer 原生暂停。

@MainActor
final class LiveTimeshiftRecorder {
    static let maxBytes = 600 * 1024 * 1024
    static let maxSeconds: Double = 30 * 60

    let source: String
    private let headers: [String: String]
    private let maxHeight: Int
    let dir: URL
    private var task: Task<Void, Never>?
    private let session: URLSession

    /// 已下载的片段（按顺序）
    private(set) var segments: [LiveTimeshiftPlaylist.Local] = []
    private var sizes: [Int: Int] = [:]
    /// 因超出上限被删掉的片段总时长（秒）：时间轴从“开始缓存”算，删掉的部分不能再拖回去
    private(set) var droppedSeconds: Double = 0
    private(set) var failed = false
    private var target: Double = 6
    private var snapSeq = 0
    /// 正在播放的片段序号：上限裁剪时不删它之后的
    var playingFromSeq: Int?

    /// 已缓存内容在时间轴上的终点（秒）
    var endOffset: Double { droppedSeconds + segments.reduce(0) { $0 + $1.duration } }
    var startOffset: Double { droppedSeconds }
    var hasContent: Bool { !segments.isEmpty }

    init(source: String, headers: [String: String], maxHeight: Int) {
        self.source = source
        self.headers = headers
        self.maxHeight = maxHeight
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("timeshift-\(UUID().uuidString)", isDirectory: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 30
        cfg.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: cfg)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func start() {
        guard task == nil else { return }
        LiveLog.i("时移", "开始本机缓存：\(LiveLog.short(source))")
        task = Task { [weak self] in await self?.run() }
    }

    /// 停止并删除所有缓存文件（删除在后台做）
    func stop() {
        task?.cancel()
        task = nil
        session.invalidateAndCancel()
        let d = dir
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: d) }
    }

    /// 写一份从 offset 秒开始、到当前已缓存末尾的本机列表（带 ENDLIST：播放器按点播从头播，不会跳到“直播点”）。
    /// 返回列表地址、这份列表在时间轴上的起点和终点
    func snapshot(from offset: Double) -> (url: URL, base: Double, end: Double)? {
        guard !segments.isEmpty else { return nil }
        let local = max(0, offset - droppedSeconds)
        let i = LiveTimeshiftPlaylist.index(at: local, in: segments)
        let part = Array(segments[i...])
        let base = droppedSeconds + segments[..<i].reduce(0) { $0 + $1.duration }
        let text = LiveTimeshiftPlaylist.build(part, target: target, ended: true)
        snapSeq += 1
        let url = dir.appendingPathComponent("play-\(snapSeq).m3u8")
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        // 旧的列表文件删掉（片段文件共用）
        if snapSeq > 1 { try? FileManager.default.removeItem(at: dir.appendingPathComponent("play-\(snapSeq - 1).m3u8")) }
        playingFromSeq = part.first?.seq
        return (url, base, base + part.reduce(0) { $0 + $1.duration })
    }

    // MARK: 下载

    private func request(_ s: String) -> URLRequest? {
        guard let u = URL(string: s) else { return nil }
        var r = URLRequest(url: u)
        for (k, v) in headers where !v.isEmpty { r.setValue(v, forHTTPHeaderField: k) }
        if r.value(forHTTPHeaderField: "User-Agent") == nil {
            r.setValue("AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)", forHTTPHeaderField: "User-Agent")
        }
        return r
    }

    private func fetchText(_ s: String) async -> (String, URL)? {
        guard let r = request(s), let res = try? await session.data(for: r) else { return nil }
        let (d, resp) = res
        guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let t = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) else { return nil }
        return (t, resp.url ?? URL(string: s)!)
    }

    private func download(_ s: String, to name: String) async -> Int? {
        guard let r = request(s), let res = try? await session.download(for: r) else { return nil }
        let (tmp, resp) = res
        guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else { return nil }
        let dst = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dst)
        do { try FileManager.default.moveItem(at: tmp, to: dst) } catch { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: dst.path)[.size] as? Int) ?? 0
    }

    private static func ext(_ url: String) -> String {
        let path = URL(string: url)?.path ?? ""
        let e = (path as NSString).pathExtension.lowercased()
        return ["ts", "aac", "m4s", "mp4", "m4a", "m4v", "mp3"].contains(e) ? e : "ts"
    }

    private func run() async {
        var media = source
        var lastSeq: Int?
        var maps: [String: String] = [:]
        var errors = 0
        while !Task.isCancelled {
            guard let (text, base) = await fetchText(media) else {
                errors += 1
                if errors >= 4 { failed = true; LiveLog.w("时移", "直播列表连续读取失败，停止本机缓存"); return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            if !text.contains("#EXTM3U") {
                failed = true
                LiveLog.i("时移", "这条线路不是 HLS（m3u8），不做本机缓存")
                return
            }
            var pl = LiveHLSPlaylist.parse(text, base: base)
            if !pl.variants.isEmpty, let v = pl.pickVariant(maxHeight: maxHeight) {
                media = v
                continue
            }
            if pl.segments.isEmpty {
                errors += 1
                if errors >= 4 { failed = true; LiveLog.w("时移", "直播列表里没有片段，停止本机缓存"); return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            errors = 0
            target = pl.target
            // 第一次：从最新的两段开始（和暂停时播放器所在的位置最接近）
            if lastSeq == nil { pl.segments = Array(pl.segments.suffix(2)) }
            // 序号回退（服务器重启 / 换源）：当成断点继续
            if let l = lastSeq, let first = pl.segments.first, first.seq + pl.segments.count <= l - 50 { lastSeq = first.seq - 1 }
            for s in pl.segments where lastSeq == nil || s.seq > lastSeq! {
                if Task.isCancelled { return }
                var mapFile: String?
                if let m = s.mapURL {
                    if let f = maps[m] { mapFile = f } else {
                        let f = "init-\(maps.count).\(Self.ext(m) == "ts" ? "mp4" : Self.ext(m))"
                        if await download(m, to: f) != nil { maps[m] = f; mapFile = f }
                    }
                }
                let name = "seg-\(s.seq).\(Self.ext(s.url))"
                guard let size = await download(s.url, to: name) else {
                    LiveLog.w("时移", "片段 \(s.seq) 下载失败，跳过")
                    lastSeq = s.seq
                    continue
                }
                let disc = s.discontinuity || (lastSeq != nil && s.seq != lastSeq! + 1 && !segments.isEmpty)
                segments.append(.init(seq: s.seq, file: name, duration: s.duration, discontinuity: disc, keyLine: s.keyLine, mapFile: mapFile))
                sizes[s.seq] = size
                lastSeq = s.seq
                trim()
            }
            if pl.ended { LiveLog.i("时移", "直播列表已结束"); return }
            // 刷新间隔：半个目标时长（主流播放器的直播刷新节奏），最少 1 秒
            try? await Task.sleep(nanoseconds: UInt64(max(1, pl.target / 2) * 1_000_000_000))
        }
    }

    private func trim() {
        let r = LiveTimeshiftPlaylist.trim(segments, sizes: sizes, maxBytes: Self.maxBytes, maxSeconds: Self.maxSeconds, keepFrom: playingFromSeq)
        guard !r.drop.isEmpty else { return }
        segments = r.keep
        for d in r.drop {
            droppedSeconds += d.duration
            sizes[d.seq] = nil
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(d.file))
        }
    }
}
