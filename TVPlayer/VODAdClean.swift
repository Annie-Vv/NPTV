import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

// 2.6.1 无缝去广告（和 FongMi / OK影视一样：把广告片段从播放列表里删掉再交给播放器，片段之间直接衔接，不再播到时 seek）。
// 不做本地代理 / 本地服务器：
// - VLC / MPV / KSPlayer：改写后的媒体列表写到 App 临时目录，播 file:// 列表；片段仍是原网络地址（绝对地址），请求头照常带；
// - 系统内核（AVPlayer 不支持 file:// 的 m3u8）：AVURLAsset + AVAssetResourceLoaderDelegate，自定义 scheme 只返回改写后的列表文字，
//   片段仍直连原地址；
// - AetherEngine：只接受网络地址、不能喂改写后的列表，仍按时间段跳过（播到时 seek），见 VODPlayer.start。
// 识别不到广告时完全走原来的路径（不生成列表）。

/// 删掉广告片段后的播放列表
struct VODCleanList: Sendable {
    /// 改写后的 m3u8 文字
    var text: String
    /// 写到临时目录的本机列表（VLC / MPV / KSPlayer 播它）
    var file: URL
    /// 系统内核用的自定义 scheme 地址（经 AVAssetResourceLoaderDelegate 返回 text）
    var loaderURL: URL
    /// 删掉的片段数、时长（秒）
    var removed: Int
    var removedSecs: Double
    /// 改写后的总时长
    var total: Double
    /// 删掉的时间段（按原列表时间轴，已合并、从小到大）
    var cuts: [VODAdRange]

    /// 原时间轴 → 改写后时间轴（落在删掉的广告里：取广告结束处）
    func cleanTime(_ t: Double) -> Double { VODAdClean.cleanTime(t, cuts: cuts) }
    /// 改写后时间轴 → 原时间轴
    func originalTime(_ t: Double) -> Double { VODAdClean.originalTime(t, cuts: cuts) }
}

enum VODAdClean {
    static let scheme = "nptvclean"

    // MARK: 改写（纯函数，单元测试覆盖）

    struct Output: Equatable {
        var text: String
        var removed: Int
        var removedSecs: Double
        var total: Double
        var cuts: [VODAdRange]
    }

    /// 属性里的 URI="…" 改成绝对地址
    static func absolutizeURI(_ line: String, base: URL) -> String {
        guard let r = line.range(of: "URI=\"") else { return line }
        guard let end = line[r.upperBound...].firstIndex(of: "\"") else { return line }
        let v = String(line[r.upperBound..<end])
        guard !v.isEmpty, let u = resolve(v, base: base) else { return line }
        return String(line[..<r.upperBound]) + u.absoluteString + String(line[end...])
    }

    static func resolve(_ s: String, base: URL) -> URL? {
        if let u = URL(string: s, relativeTo: base) { return u.absoluteURL }
        let esc = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        return URL(string: esc, relativeTo: base)?.absoluteURL
    }

    /// AES-128 且没写 IV 时，IV 默认是片段的媒体序号；删掉片段后序号会变，所以按原序号补上显式 IV
    static func keyLine(_ k: String, seq: Int) -> String {
        let up = k.uppercased()
        guard up.contains("METHOD=AES-128"), !up.contains("IV=") else { return k }
        return k + ",IV=0x" + String(format: "%032llX", UInt64(max(0, seq)))
    }

    /// 删掉广告片段。ads：按原列表时间轴的广告时间段（VODAdRules 算出来的，和片段边界对齐）。
    /// 片段 / KEY / MAP 改成绝对地址；KEY / MAP 在每个保留片段前按需重发（广告段里换过 KEY 也不影响正片）；
    /// BYTERANGE 一律写成“长度@偏移”（前一片被删掉时，省略偏移会算错）；
    /// 删掉的地方最多留一个 DISCONTINUITY（列表开头不留）。没删掉任何片段返回 nil
    static func rewrite(_ text: String, base: URL, ads: [VODAdRange]) -> Output? {
        guard !ads.isEmpty else { return nil }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var header: [String] = []
        var body: [String] = []
        var tail: [String] = []
        var pending: [String] = []       // 下一个片段的标签（EXTINF、BYTERANGE 除外的其他标签）
        var extinf: String?
        var dur = 0.0
        var byterange: String?
        var pendingDisc = false
        var curKey: String?, curMap: String?
        var sentKey: String?, sentMap: String?
        var lastRange: [String: Int] = [:]   // 同一地址上一片的结束偏移（BYTERANGE 省略偏移时用）
        var seenSegment = false
        var seq = 0
        var emitted = false
        var gap = false                  // 刚删过广告：下一个保留片段前要一个 DISCONTINUITY
        var t = 0.0
        var removed = 0
        var removedSecs = 0.0
        var total = 0.0
        var cuts: [VODAdRange] = []
        let headerTags = ["#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE",
                          "#EXT-X-PLAYLIST-TYPE", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-START",
                          "#EXT-X-DISCONTINUITY-SEQUENCE", "#EXT-X-ALLOW-CACHE"]

        func isAd(_ start: Double, _ d: Double) -> Bool {
            let mid = start + max(d, 0) / 2
            return ads.contains { mid >= $0.start - 0.01 && mid < $0.end + 0.01 }
        }

        for l in lines {
            if l.isEmpty { continue }
            if l.hasPrefix("#") {
                if l.hasPrefix("#EXT-X-ENDLIST") { tail.append(l); continue }
                if !seenSegment, headerTags.contains(where: { l.hasPrefix($0) }) {
                    // DISCONTINUITY-SEQUENCE 也是头部标签（注意别和 DISCONTINUITY 混）
                    if l.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") { seq = Int(l.dropFirst(22).trimmingCharacters(in: .whitespaces)) ?? 0 }
                    header.append(l)
                    continue
                }
                if l.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") { continue }
                if l.hasPrefix("#EXT-X-DISCONTINUITY") { pendingDisc = true; continue }
                if l.hasPrefix("#EXT-X-KEY") { curKey = absolutizeURI(l, base: base); continue }
                if l.hasPrefix("#EXT-X-MAP") { curMap = absolutizeURI(l, base: base); continue }
                if l.hasPrefix("#EXTINF:") {
                    extinf = l
                    let v = l.dropFirst(8).split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map { String($0) } ?? ""
                    dur = Double(v.trimmingCharacters(in: .whitespaces)) ?? 0
                    continue
                }
                if l.hasPrefix("#EXT-X-BYTERANGE:") { byterange = String(l.dropFirst(17)); continue }
                if l.hasPrefix("#EXT-X-ENDLIST") { tail.append(l); continue }
                if !l.hasPrefix("#EXT") { continue }   // 注释
                pending.append(l)
                continue
            }
            // 片段地址
            seenSegment = true
            guard let u = resolve(l, base: base) else {
                pending = []; extinf = nil; byterange = nil; dur = 0; pendingDisc = false; seq += 1
                continue
            }
            let key = u.absoluteString
            // BYTERANGE 换成显式偏移
            var br: String?
            if let b = byterange {
                let parts = b.split(separator: "@", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
                if let n = Int(parts[0]) {
                    let off = parts.count > 1 ? (Int(parts[1]) ?? 0) : (lastRange[key] ?? 0)
                    lastRange[key] = off + n
                    br = "#EXT-X-BYTERANGE:\(n)@\(off)"
                } else {
                    br = "#EXT-X-BYTERANGE:" + b
                }
            }
            let start = t
            t += dur
            if isAd(start, dur) {
                removed += 1
                removedSecs += dur
                if let last = cuts.last, abs(last.end - start) < 0.02 { cuts[cuts.count - 1].end = start + dur }
                else { cuts.append(VODAdRange(start: start, end: start + dur)) }
                gap = true
            } else {
                if emitted && (gap || pendingDisc) { body.append("#EXT-X-DISCONTINUITY") }
                if let k0 = curKey {
                    let k = keyLine(k0, seq: seq)
                    if k != sentKey { body.append(k); sentKey = k }
                }
                if let m = curMap, m != sentMap { body.append(m); sentMap = m }
                body.append(contentsOf: pending)
                body.append(extinf ?? "#EXTINF:\(dur),")
                if let br = br { body.append(br) }
                body.append(key)
                total += dur
                emitted = true
                gap = false
            }
            pending = []
            extinf = nil
            byterange = nil
            dur = 0
            pendingDisc = false
            seq += 1
        }
        guard removed > 0, emitted else { return nil }
        if !header.contains(where: { $0.hasPrefix("#EXTM3U") }) { header.insert("#EXTM3U", at: 0) }
        if tail.isEmpty { tail = ["#EXT-X-ENDLIST"] }
        let out = (header + body + tail).joined(separator: "\n") + "\n"
        return Output(text: out, removed: removed, removedSecs: removedSecs, total: total, cuts: cuts)
    }

    // MARK: 时间轴换算

    static func cleanTime(_ t: Double, cuts: [VODAdRange]) -> Double {
        var x = t
        for c in cuts {
            if t >= c.end { x -= c.dur }
            else if t > c.start { x -= (t - c.start) }
        }
        return max(0, x)
    }

    static func originalTime(_ t: Double, cuts: [VODAdRange]) -> Double {
        var x = t
        for c in cuts {
            if x >= c.start { x += c.dur } else { break }
        }
        return x
    }

    // MARK: 迟到的 clean 列表（2.6.6）

    /// 快路径先播了原地址、后台预解析回来才拿到改写后的列表时，要不要立刻换到改写列表重新起播。
    /// - 还没出过进度（!played）：还在缓冲，什么都没播出来，换列表用户看不见；
    /// - 已出进度且当前位置正落在某个广告段里：换到改写列表等于直接切到正片（cleanTime 会把位置换算到
    ///   广告结束处），比播到时 seek 跳过顺滑，不会顿；
    /// - 其他情况（已在正片里、已过全部广告段、cuts 为空）：不换，只留着 clean 供以后重试 / 换内核用。
    /// 边界约定：位置落在 [start, end) 算“在广告段里”（起点含、终点不含），和 cleanTime 把“落在广告里”
    /// 的位置换算到广告结束处的规则一致。
    static func shouldSwapToClean(played: Bool, position: Double, cuts: [VODAdRange]) -> Bool {
        guard !cuts.isEmpty else { return false }
        guard played else { return true }
        return cuts.contains { position >= $0.start && position < $0.end }
    }

    // MARK: 生成（写临时文件）

    private static let dirName = "nptv-clean-hls"
    private static let cleanupOnce: Void = {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(dirName, isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let old = Date().addingTimeInterval(-86_400)
        for u in items {
            let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if d < old { try? fm.removeItem(at: u) }
        }
    }()

    /// FNV-1a（文件名用）
    static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// 改写并写到临时目录。失败（没删掉片段 / 写文件失败）返回 nil，调用方走原路径
    static func make(_ text: String, base: URL, ads: [VODAdRange]) -> VODCleanList? {
        guard let o = rewrite(text, base: base, ads: ads) else { return nil }
        _ = cleanupOnce
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(dirName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = hash(base.absoluteString + "|" + o.text) + ".m3u8"
        let file = dir.appendingPathComponent(name)
        guard let data = o.text.data(using: .utf8) else { return nil }
        do { try data.write(to: file, options: .atomic) } catch { return nil }
        guard let lu = URL(string: "\(scheme)://list/\(name)") else { return nil }
        VODCleanStore.shared.put(name, data)
        return VODCleanList(text: o.text, file: file, loaderURL: lu, removed: o.removed, removedSecs: o.removedSecs,
                            total: o.total, cuts: o.cuts)
    }
}

/// 系统内核取改写后列表文字的地方（内存里留最近 20 份，取不到再读临时文件）
final class VODCleanStore: @unchecked Sendable {
    static let shared = VODCleanStore()
    private let lock = NSLock()
    private var items: [(String, Data)] = []

    func put(_ name: String, _ d: Data) {
        lock.lock(); defer { lock.unlock() }
        items.removeAll { $0.0 == name }
        items.append((name, d))
        if items.count > 20 { items.removeFirst(items.count - 20) }
    }

    func get(_ name: String) -> Data? {
        lock.lock()
        let d = items.first { $0.0 == name }?.1
        lock.unlock()
        if let d = d { return d }
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("nptv-clean-hls", isDirectory: true).appendingPathComponent(name)
        return try? Data(contentsOf: f)
    }
}

#if canImport(AVFoundation)
/// 系统内核：自定义 scheme 只返回改写后的 m3u8 文字（片段是绝对 https 地址，AVPlayer 直接去原站取，不经过这里）
final class VODCleanLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let queue = DispatchQueue(label: "nptv.clean.loader")

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let u = loadingRequest.request.url, u.scheme == VODAdClean.scheme else { return false }
        guard let d = VODCleanStore.shared.get(u.lastPathComponent) else {
            loadingRequest.finishLoading(with: NSError(domain: "NPTV", code: 404, userInfo: [NSLocalizedDescriptionKey: "去广告播放列表不见了"]))
            return true
        }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "public.m3u-playlist"
            info.contentLength = Int64(d.count)
            info.isByteRangeAccessSupported = false
        }
        if let dr = loadingRequest.dataRequest {
            let off = Int(max(0, dr.requestedOffset))
            if off < d.count {
                let len = dr.requestsAllDataToEndOfResource ? d.count - off : min(dr.requestedLength, d.count - off)
                dr.respond(with: d.subdata(in: off..<(off + len)))
            }
        }
        loadingRequest.finishLoading()
        return true
    }
}
#endif
