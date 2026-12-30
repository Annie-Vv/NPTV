import Foundation
import UIKit

/// KSPlayer 内核（KSPlayer 2.3.4 源码 vendored，GPL-3.0，kingslay；FFmpeg 和 MPV 共用 MPVKit 那一份）。
/// - 整个 App 只有一个 KSMEPlayer，从不销毁：换台 = replace(url:)，旧线路在 KSPlayer 的后台队列里关闭，
///   同一时刻只有一路音频输出，结构上不会串音；主线程不等网络 / 解码。
/// - 画面：VideoToolbox 硬解 → AVSampleBufferDisplayLayer，横竖屏跟随视图大小（不需要 MPV 那样的固定尺寸画布）。
/// - NPTVMPV 框架不可用时编译成空实现，App 照常只用 VLC / 系统内核。
enum KSEvent {
    case opened                  // 线路已打开
    case firstFrame(Int, Int)    // 第一帧画面（宽、高）
    case time(Double)            // 播放时间在走
    case buffering(Bool)         // 因缓冲暂停 / 恢复
    case codec(String)
    case fps(Double)
    case ended(error: Bool)      // error = 打不开 / 出错；false = 流断了
}

#if canImport(NPTVMPV)
import NPTVMPV

@MainActor
final class KSEngine {
    /// 自动模式是否优先用 KSPlayer。真机验证通过前保持 false（自动 = VLC）。
    nonisolated static let autoPreferred = false

    private static var instance: KSEngine?
    /// 第一次用到时才创建（不用 KSPlayer 的人不占内存）
    static var shared: KSEngine? {
        if let e = instance { return e }
        let e = KSEngine()
        instance = e
        return e
    }
    static var existing: KSEngine? { instance }
    nonisolated static var available: Bool { true }

    private let core = KSCore()
    var view: UIView { core.view }
    var onEvent: ((KSEvent) -> Void)?
    var active: Bool { core.active }
    var paused: Bool { core.paused }

    private init() {
        core.onEvent = { [weak self] e in
            // KSCore 的事件已经在主线程
            MainActor.assumeIsolated { self?.forward(e) }
        }
    }

    private func forward(_ e: KSCore.Event) {
        let ev: KSEvent
        switch e {
        case .opened: ev = .opened
        case .firstFrame(let w, let h): ev = .firstFrame(w, h)
        case .time(let t): ev = .time(t)
        case .buffering(let b): ev = .buffering(b)
        case .codec(let c): ev = .codec(c)
        case .fps(let f): ev = .fps(f)
        case .ended(let err): ev = .ended(error: err)
        }
        onEvent?(ev)
    }

    func load(_ url: String, muted: Bool, hwDecode: Bool, maxHeight: Int, aspect: AspectMode?,
              start: Double = 0, vod: Bool = false, speed: Double = 1, headers: [String: String] = [:]) {
        apply(aspect)
        core.load(url, muted: muted, hwDecode: hwDecode, maxHeight: maxHeight, aspect: aspect?.ratio,
                  startAt: start, vod: vod, rate: Float(speed), headers: headers)
    }

    /// 最近一次出错结束时 KSPlayer 给的错误文字
    var lastErrorText: String { core.lastErrorText }

    /// 点播：总时长 / 当前位置（秒）
    var duration: Double { core.duration }
    var position: Double { core.currentTime }
    func seek(to t: Double) { core.seek(to: t) }
    func setSpeed(_ r: Double) { core.setRate(Float(r)) }

    func stop() { core.stop() }
    func setMuted(_ m: Bool) { core.setMuted(m) }
    func setPaused(_ p: Bool) { core.setPaused(p) }
    func setVideoEnabled(_ on: Bool) { core.setVideoEnabled(on) }

    func setAspect(_ a: AspectMode?) {
        apply(a)
        core.setAspect(a?.ratio)
    }

    private func apply(_ a: AspectMode?) {
        switch a {
        case .fill?: core.fill = .fill
        case .stretch?: core.fill = .stretch
        default: core.fill = .fit
        }
    }

    func snapshot(_ done: @escaping (UIImage?) -> Void) { core.snapshot(done) }

    // MARK: 2.5.0 音轨 / 字幕
    // 音轨：KSCore.audioTracks / selectAudioTrack（2.5.0 加的接口）。
    // 字幕：vendored 的 KSPlayer 只有解码、没有字幕渲染层，切了也看不到 → 一直不支持。
    var tracks: PlayerTrackList {
        var r = PlayerTrackList()
        r.audioSupported = true
        r.subtitleSupported = false
        for (i, t) in core.audioTracks.enumerated() {
            let name = t.name.isEmpty ? (PlayerTracks.languageName(t.language) ?? "音轨 \(i + 1)") : t.name
            r.audio.append(PlayerTrack(id: t.id, name: name))
            if t.selected { r.currentAudio = t.id }
        }
        return r
    }
    func setAudioTrack(_ id: Int) { core.selectAudioTrack(id) }
    func setSubtitleTrack(_ id: Int) {}
}

#else

/// NPTVMPV 不可用时的空实现：shared 永远是 nil，所有调用方会退回 VLC
@MainActor
final class KSEngine {
    nonisolated static let autoPreferred = false
    static var shared: KSEngine? { nil }
    static var existing: KSEngine? { nil }
    nonisolated static var available: Bool { false }
    let view = UIView(frame: .zero)
    var onEvent: ((KSEvent) -> Void)?
    var active: Bool { false }
    var paused: Bool { false }
    var duration: Double { 0 }
    var position: Double { 0 }
    var lastErrorText: String { "" }
    private init() {}
    func load(_ url: String, muted: Bool, hwDecode: Bool, maxHeight: Int, aspect: AspectMode?,
              start: Double = 0, vod: Bool = false, speed: Double = 1, headers: [String: String] = [:]) {}
    func seek(to t: Double) {}
    func setSpeed(_ r: Double) {}
    func stop() {}
    func setMuted(_ m: Bool) {}
    func setPaused(_ p: Bool) {}
    func setVideoEnabled(_ on: Bool) {}
    func setAspect(_ a: AspectMode?) {}
    func snapshot(_ done: @escaping (UIImage?) -> Void) { done(nil) }
    var tracks: PlayerTrackList { .unsupported }
    func setAudioTrack(_ id: Int) {}
    func setSubtitleTrack(_ id: Int) {}
}

#endif
