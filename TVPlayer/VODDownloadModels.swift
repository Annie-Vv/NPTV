import Foundation

// 2.5.0：离线下载的数据模型与 HLS 播放列表处理（只用 Foundation，Linux 上可测试）。
// 下载引擎和界面在 VODDownloads.swift。

struct VODDownloadTask: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case file, hls }
    enum State: String, Codable { case queued, resolving, downloading, paused, done, failed }

    var id: String
    /// 剧集原始地址（VODEpisode.url）：播放时按它找本地文件
    var episodeURL: String
    /// 解析出的媒体地址
    var mediaURL = ""
    var headers: [String: String] = [:]
    var title: String
    var episodeName: String
    var lineName: String
    var sourceID: UUID
    var vodID: String
    var pic = ""
    /// 在线路里的第几集（离线列表排序 / 连播用）
    var index = 0
    var kind: Kind = .file
    var state: State = .queued
    var progress: Double = 0
    var bytes: Int64 = 0
    var totalSegments = 0
    var doneSegments = 0
    var error = ""
    var created = Date()
    /// 相对 Downloads/ 的本地文件路径（<id>/index.m3u8 或 <id>/video.mp4）
    var localPath = ""

    static func makeID(_ episodeURL: String, sourceID: UUID) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in (sourceID.uuidString + "|" + episodeURL).utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    var groupKey: String { sourceID.uuidString + "|" + vodID }
}

/// HLS 播放列表
enum VODM3U8 {
    struct Variant: Equatable { var url: URL; var bandwidth: Int; var resolution: Int }

    struct Key: Equatable {
        var method: String
        var url: URL?
        var iv: Data?
    }

    struct Segment: Equatable {
        var url: URL
        var duration: Double
        var discontinuity: Bool
        var key: Key?
        var sequence: Int
        var byteRange: String?
    }

    struct Media: Equatable {
        var segments: [Segment] = []
        var targetDuration = 10
        var map: URL?
        var mapKey: Key?
        var total: Double { segments.reduce(0) { $0 + $1.duration } }
    }

    static func isMaster(_ text: String) -> Bool { text.contains("#EXT-X-STREAM-INF") }

    /// 属性列表：KEY=VALUE,KEY="VALUE"
    static func attributes(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = "", val = "", inKey = true, quoted = false
        func flush() {
            let k = key.trimmingCharacters(in: .whitespaces).uppercased()
            if !k.isEmpty { out[k] = val }
            key = ""; val = ""; inKey = true
        }
        for ch in s {
            if inKey {
                if ch == "=" { inKey = false } else if ch == "," { flush() } else { key.append(ch) }
            } else {
                if ch == "\"" { quoted.toggle() }
                else if ch == "," && !quoted { flush() }
                else { val.append(ch) }
            }
        }
        flush()
        return out
    }

    static func variants(_ text: String, base: URL) -> [Variant] {
        var out: [Variant] = []
        var pending: [String: String]?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if let p = pending, !line.isEmpty, !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: base)?.absoluteURL {
                    let res = (p["RESOLUTION"] ?? "").lowercased().split(separator: "x").compactMap { Int($0) }
                    out.append(Variant(url: u, bandwidth: Int(p["BANDWIDTH"] ?? "") ?? 0, resolution: res.count == 2 ? res[0] * res[1] : 0))
                }
                pending = nil
            }
        }
        return out
    }

    /// 最高画质：分辨率优先，其次码率
    static func best(_ v: [Variant]) -> Variant? {
        v.max { ($0.resolution, $0.bandwidth) < ($1.resolution, $1.bandwidth) }
    }

    static func media(_ text: String, base: URL) -> Media {
        var m = Media()
        var dur: Double = 0
        var disc = false
        var key: Key?
        var seq = 0
        var range: String?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF:") {
                let v = line.dropFirst("#EXTINF:".count).split(separator: ",", maxSplits: 1).first.map(String.init) ?? "0"
                dur = Double(v.trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                m.targetDuration = Int(Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 10)
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                seq = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                disc = true
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                range = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let a = attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (a["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" { key = nil }
                else {
                    var iv: Data?
                    if var h = a["IV"] {
                        if h.lowercased().hasPrefix("0x") { h = String(h.dropFirst(2)) }
                        iv = VODCrypto.hex(h)
                    }
                    key = Key(method: method, url: a["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }, iv: iv)
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let a = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                m.map = a["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
                m.mapKey = key
            } else if !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: base)?.absoluteURL {
                    m.segments.append(Segment(url: u, duration: dur, discontinuity: disc, key: key, sequence: seq, byteRange: range))
                }
                seq += 1
                dur = 0; disc = false; range = nil
            }
        }
        return m
    }

    /// AES-128 没写 IV 时用分片序号（16 字节大端）
    static func iv(for s: Segment) -> Data {
        if let v = s.key?.iv, v.count == 16 { return v }
        var d = Data(repeating: 0, count: 16)
        var n = UInt64(max(s.sequence, 0))
        for i in stride(from: 15, through: 8, by: -1) { d[i] = UInt8(n & 0xFF); n >>= 8 }
        return d
    }

    static func segmentName(_ i: Int, url: URL) -> String {
        var ext = url.pathExtension.lowercased()
        if ext.isEmpty || ext.count > 4 || ext == "m3u8" { ext = "ts" }
        return String(format: "seg_%05d.", i) + ext
    }

    /// 本地播放列表（相对路径，分片已解密，不带 KEY；容器路径变了也能播）
    static func localPlaylist(_ m: Media, mapName: String?) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:\(m.map == nil ? 3 : 7)", "#EXT-X-PLAYLIST-TYPE:VOD",
                     "#EXT-X-TARGETDURATION:\(max(m.targetDuration, Int((m.segments.map { $0.duration }.max() ?? 1).rounded(.up))))",
                     "#EXT-X-MEDIA-SEQUENCE:0"]
        if let mapName { lines.append("#EXT-X-MAP:URI=\"\(mapName)\"") }
        for (i, s) in m.segments.enumerated() {
            if s.discontinuity && i > 0 { lines.append("#EXT-X-DISCONTINUITY") }
            lines.append(String(format: "#EXTINF:%.3f,", s.duration))
            lines.append(segmentName(i, url: s.url))
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }
}
