import Foundation
#if canImport(AVFoundation) && canImport(UIKit)
import AVFoundation
#endif
#if canImport(MobileVLCKit)
import MobileVLCKit
#endif

// 2.5.0 音轨 / 字幕轨切换（直播和影视共用）。
// 每个内核如实报告自己能不能切：不能切的显示“当前内核不支持”，不假装。
//   VLC：audioTrackIndexes / videoSubTitlesIndexes（音轨、字幕都能切，字幕由 VLC 自己画）
//   MPV：track-list（aid / sid，字幕由 mpv 自己画）
//   系统内核（AVPlayer）：AVMediaSelectionGroup（音频 / 字幕，字幕由 AVPlayerLayer 画）
//   KSPlayer：音轨能切（需要 KSCore 的音轨接口）；字幕没有渲染层 → 不支持
//   AetherEngine：框架没有轨道接口 → 不支持

/// 一条轨道。id 是内核自己的编号（VLC 的 index / mpv 的 id / AVPlayer 选项的序号 / KSPlayer 的 trackID）；
/// 字幕里 id = -1 表示“关闭字幕”
struct PlayerTrack: Identifiable, Hashable {
    let id: Int
    let name: String
}

struct PlayerTrackList: Equatable {
    var audio: [PlayerTrack] = []
    var subtitles: [PlayerTrack] = []
    /// 当前音轨 id（nil = 不知道）
    var currentAudio: Int?
    /// 当前字幕 id（-1 = 关闭，nil = 不知道）
    var currentSubtitle: Int?
    /// 这个内核能不能切音轨 / 字幕（false 时界面显示“当前内核不支持”）
    var audioSupported = false
    var subtitleSupported = false

    static let unsupported = PlayerTrackList()
}

enum PlayerTracks {
    static let offID = -1

    /// 语言代码转成好认的名字
    static func languageName(_ code: String?) -> String? {
        guard let c = code?.lowercased(), !c.isEmpty, c != "und" else { return nil }
        let map: [String: String] = [
            "chi": "中文", "zho": "中文", "zh": "中文", "chs": "简体中文", "cht": "繁体中文",
            "yue": "粤语", "cmn": "国语", "eng": "英语", "en": "英语", "jpn": "日语", "ja": "日语",
            "kor": "韩语", "ko": "韩语", "fre": "法语", "fra": "法语", "ger": "德语", "deu": "德语",
            "spa": "西班牙语", "rus": "俄语", "tha": "泰语",
        ]
        return map[c] ?? c
    }

    // MARK: MPV（track-list 的 JSON 文字）

    /// 解析 mpv `track-list` 属性（MPV_FORMAT_STRING 读出来是 JSON 数组）
    static func parseMPV(_ json: String) -> PlayerTrackList {
        var r = PlayerTrackList()
        r.audioSupported = true
        r.subtitleSupported = true
        guard let d = json.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] else { return r }
        var na = 0, ns = 0
        for t in arr {
            guard let type = t["type"] as? String, let id = (t["id"] as? NSNumber)?.intValue else { continue }
            let title = (t["title"] as? String) ?? ""
            let lang = languageName(t["lang"] as? String)
            let codec = (t["codec"] as? String) ?? ""
            let selected = (t["selected"] as? Bool) ?? ((t["selected"] as? NSNumber)?.boolValue ?? false)
            switch type {
            case "audio":
                na += 1
                var parts: [String] = []
                if !title.isEmpty { parts.append(title) }
                if let l = lang, !title.contains(l) { parts.append(l) }
                if parts.isEmpty { parts.append("音轨 \(na)") }
                if !codec.isEmpty { parts.append(codec.uppercased()) }
                if let ch = (t["demux-channel-count"] as? NSNumber)?.intValue, ch > 0 { parts.append("\(ch)ch") }
                r.audio.append(PlayerTrack(id: id, name: parts.joined(separator: " · ")))
                if selected { r.currentAudio = id }
            case "sub":
                ns += 1
                var parts: [String] = []
                if !title.isEmpty { parts.append(title) }
                if let l = lang, !title.contains(l) { parts.append(l) }
                if parts.isEmpty { parts.append("字幕 \(ns)") }
                r.subtitles.append(PlayerTrack(id: id, name: parts.joined(separator: " · ")))
                if selected { r.currentSubtitle = id }
            default:
                break
            }
        }
        if !r.subtitles.isEmpty {
            r.subtitles.insert(PlayerTrack(id: offID, name: "关闭字幕"), at: 0)
            if r.currentSubtitle == nil { r.currentSubtitle = offID }
        }
        return r
    }

    // MARK: VLC

    #if canImport(MobileVLCKit)
    static func vlc(_ p: VLCMediaPlayer) -> PlayerTrackList {
        var r = PlayerTrackList()
        r.audioSupported = true
        r.subtitleSupported = true
        let ai = p.audioTrackIndexes.compactMap { ($0 as? NSNumber)?.intValue }
        let an = p.audioTrackNames.map { "\($0)" }
        for (k, id) in ai.enumerated() where id >= 0 {
            let n = k < an.count ? an[k] : "音轨 \(k + 1)"
            r.audio.append(PlayerTrack(id: id, name: n))
        }
        r.currentAudio = Int(p.currentAudioTrackIndex)
        let si = p.videoSubTitlesIndexes.compactMap { ($0 as? NSNumber)?.intValue }
        let sn = p.videoSubTitlesNames.map { "\($0)" }
        var subs: [PlayerTrack] = []
        for (k, id) in si.enumerated() where id >= 0 {
            let n = k < sn.count ? sn[k] : "字幕 \(k + 1)"
            subs.append(PlayerTrack(id: id, name: n))
        }
        if !subs.isEmpty {
            r.subtitles = [PlayerTrack(id: offID, name: "关闭字幕")] + subs
            let cur = Int(p.currentVideoSubTitleIndex)
            r.currentSubtitle = cur >= 0 ? cur : offID
        }
        return r
    }

    /// 只发指令，不等线程：主线程安全
    static func selectVLC(_ p: VLCMediaPlayer, audio id: Int) {
        p.currentAudioTrackIndex = Int32(id)
    }

    static func selectVLC(_ p: VLCMediaPlayer, subtitle id: Int) {
        p.currentVideoSubTitleIndex = Int32(id)
    }
    #endif

    // MARK: 系统内核（AVPlayer）

    #if canImport(AVFoundation) && canImport(UIKit)
    private static func group(_ item: AVPlayerItem, _ c: AVMediaCharacteristic) -> AVMediaSelectionGroup? {
        // iOS 15 起可用的同步接口（HLS 的选项在 readyToPlay 后已经加载）
        item.asset.mediaSelectionGroup(forMediaCharacteristic: c)
    }

    private static func optionName(_ o: AVMediaSelectionOption, _ k: Int, _ fallback: String) -> String {
        let n = o.displayName
        if !n.isEmpty { return n }
        return languageName(o.extendedLanguageTag ?? o.locale?.identifier) ?? "\(fallback) \(k + 1)"
    }

    static func system(_ item: AVPlayerItem?) -> PlayerTrackList {
        var r = PlayerTrackList()
        r.audioSupported = true
        r.subtitleSupported = true
        guard let item = item else { return r }
        if let g = group(item, .audible) {
            let cur = item.currentMediaSelection.selectedMediaOption(in: g)
            for (k, o) in g.options.enumerated() {
                r.audio.append(PlayerTrack(id: k, name: optionName(o, k, "音轨")))
                if o == cur { r.currentAudio = k }
            }
        }
        if let g = group(item, .legible) {
            let cur = item.currentMediaSelection.selectedMediaOption(in: g)
            var subs: [PlayerTrack] = []
            for (k, o) in g.options.enumerated() {
                subs.append(PlayerTrack(id: k, name: optionName(o, k, "字幕")))
                if o == cur { r.currentSubtitle = k }
            }
            if !subs.isEmpty {
                r.subtitles = [PlayerTrack(id: offID, name: "关闭字幕")] + subs
                if r.currentSubtitle == nil { r.currentSubtitle = offID }
            }
        }
        return r
    }

    static func selectSystem(_ item: AVPlayerItem?, audio id: Int) {
        guard let item = item, let g = group(item, .audible), g.options.indices.contains(id) else { return }
        item.select(g.options[id], in: g)
    }

    static func selectSystem(_ item: AVPlayerItem?, subtitle id: Int) {
        guard let item = item, let g = group(item, .legible) else { return }
        if id < 0 || !g.options.indices.contains(id) { item.select(nil, in: g) }
        else { item.select(g.options[id], in: g) }
    }
    #endif
}
