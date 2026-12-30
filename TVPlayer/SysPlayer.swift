// SysPlayer.swift — 系统播放内核（AVPlayer）配套：画面层、画中画、AirPlay 按钮、编码 / HDR 识别、本机能力

import Foundation
import UIKit
import SwiftUI
import AVFoundation
import AVKit
import CoreMedia
import VideoToolbox
import Darwin

/// 2.6.0：不提供字幕功能。系统内核起播（readyToPlay）后明确关掉内嵌字幕组，音频保持默认轨
enum SubtitlesOff {
    static func system(_ item: AVPlayerItem?) {
        guard let item = item, let g = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible) else { return }
        item.select(nil, in: g)
    }
}

/// AVPlayer 的画面层。容器本身是 16:9，和 VLC 画面一样拉满容器（适应 / 填充 / 拉伸由外层容器决定）
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        playerLayer.videoGravity = .resize
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 编码 / 动态范围

struct StreamFormat: Equatable {
    var codec = ""      // H.264 / H.265 / …
    var range = ""      // SDR / HDR10 / HLG / Dolby Vision；空 = 不知道

    var isHDR: Bool { range == "HDR10" || range == "HLG" || range == "Dolby Vision" }

    /// 大端 FourCC（CoreMedia）
    static func fourCC(_ v: UInt32) -> String {
        let b: [UInt8] = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        return String(decoding: b, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// 小端 FourCC（libvlc 的 tracksInformation）
    static func vlcFourCC(_ v: UInt32) -> String {
        let b: [UInt8] = [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
        return String(decoding: b, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    static func codecName(_ fourcc: String) -> String {
        switch fourcc.lowercased() {
        case "avc1", "avc3", "h264", "x264": return "H.264"
        case "hvc1", "hev1", "hevc", "h265", "dvh1", "dvhe": return "H.265"
        case "mpgv", "mp2v": return "MPEG-2"
        case "mp4v": return "MPEG-4"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "": return ""
        default: return fourcc.uppercased()
        }
    }

    static func from(_ fd: CMFormatDescription) -> StreamFormat {
        let sub = fourCC(CMFormatDescriptionGetMediaSubType(fd))
        var f = StreamFormat(codec: codecName(sub), range: "SDR")
        if sub == "dvh1" || sub == "dvhe" { f.range = "Dolby Vision"; return f }
        if let tf = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String {
            if tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { f.range = "HDR10" }
            else if tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { f.range = "HLG" }
        }
        return f
    }
}

// MARK: - 本机能力（设置页「播放能力」）

enum Capability {
    static var hevcHardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }
    static var h264Hardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) }
    /// 屏幕和系统支持 HDR 播放（HDR10 / HLG / 杜比视界）
    static var hdrDisplay: Bool { AVPlayer.eligibleForHDRPlayback }
    static var pip: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    /// 本机当前有没有可用的公网 IPv6 地址（Wi-Fi 或蜂窝）
    static func hasGlobalIPv6() -> Bool {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return false }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let i = cur.pointee
            p = i.ifa_next
            guard let sa = i.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET6) else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(cString: host).lowercased()
            // 2000::/3 是公网地址；fe80 本地链路、fd/fc 内网不算
            if let c = s.first, c == "2" || c == "3" { return true }
        }
        return false
    }
}

// MARK: - 画中画

final class PiPState: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// 点播画中画的进度条：系统在任意线程来问（位置、总长、更新时的主机时间）
final class PiPClock: @unchecked Sendable {
    private let lock = NSLock()
    private var pos: Double = 0
    private var dur: Double = 0
    private var at: Double = 0
    private var paused = false
    func set(position: Double, duration: Double, paused p: Bool) {
        lock.lock()
        pos = position; dur = duration; paused = p
        at = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        lock.unlock()
    }
    /// 现在应该在第几秒（暂停时不走）
    var expected: Double {
        lock.lock(); defer { lock.unlock() }
        return paused ? pos : pos + (CMClockGetTime(CMClockGetHostTimeClock()).seconds - at)
    }
    var duration: Double { lock.lock(); defer { lock.unlock() }; return dur }
    /// 显示层用主机时钟：进度条 = [现在 - 当前位置, 现在 - 当前位置 + 总长]
    var range: CMTimeRange {
        lock.lock(); defer { lock.unlock() }
        guard dur > 0 else { return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let cur = paused ? pos : pos + (now - at)
        return CMTimeRange(start: CMTime(seconds: now - cur, preferredTimescale: 600),
                           duration: CMTime(seconds: dur, preferredTimescale: 600))
    }
}

/// 两套画中画：系统内核用 AVPlayerLayer；VLC 内核把解码后的画面送进 AVSampleBufferDisplayLayer 再画中画
@MainActor
final class PiPHub: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    var onActive: ((Bool) -> Void)?
    var onRestore: (() -> Void)?
    var onSetPlaying: ((Bool) -> Void)?
    /// 点播：小窗里点了快进 / 快退（秒）
    var onSkip: ((Double) -> Void)?

    /// 画中画里的暂停状态（系统在任意线程来问，每个小窗各一份：直播和点播互不影响）
    private let pausedState = PiPState()
    /// 点播：有进度条和快进快退；直播：没有进度条
    private let clock = PiPClock()
    private let vod: Bool
    /// 全 App 同一时间只开一个小窗：开新的先关掉别的（直播 / 点播）
    private static weak var current: PiPHub?

    init(vod: Bool = false) {
        self.vod = vod
        super.init()
    }

    private var layerPiP: AVPictureInPictureController?
    private var bufferPiP: AVPictureInPictureController?
    private var useSystem = false
    private var bufferReady = false
    /// 2.6.1 回桌面自动画中画现在允不允许（开关开 + 播放页在屏幕上 + 真在出画面播放；由播放器算好传进来）
    private var autoAllowed = false
    /// 2.6.1 这次小窗是不是用户点按钮 / 换内核接力开的（这类不受自动画中画条件限制）
    private var manualRequested = false
    /// 2.6.1 刚被兜底关掉的误弹小窗：它的“已关闭”回调不当成用户关小窗
    private var vetoed = false

    static var supported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    var isActive: Bool {
        (layerPiP?.isPictureInPictureActive ?? false) || (bufferPiP?.isPictureInPictureActive ?? false)
    }

    /// 当前内核对应的画中画能不能开
    var possible: Bool {
        let c = useSystem ? layerPiP : (bufferReady ? bufferPiP : nil)
        return c?.isPictureInPicturePossible ?? false
    }

    func use(system: Bool, playerLayer: AVPlayerLayer, sampleLayer: AVSampleBufferDisplayLayer, sampleReady: Bool, auto: Bool) {
        guard Self.supported else { return }
        useSystem = system
        bufferReady = sampleReady
        if system, layerPiP == nil, let c = AVPictureInPictureController(playerLayer: playerLayer) {
            c.delegate = self
            layerPiP = c
        }
        if !system, sampleReady, sampleLayer.controlTimebase == nil {
            // 画面时间戳用的是主机时钟：给显示层同一个时钟，小窗里的画面按时显示、和声音对齐
            var tb: CMTimebase?
            CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
            if let tb = tb {
                CMTimebaseSetTime(tb, time: CMClockGetTime(CMClockGetHostTimeClock()))
                CMTimebaseSetRate(tb, rate: 1)
                sampleLayer.controlTimebase = tb
            }
        }
        if !system, sampleReady, bufferPiP == nil {
            let src = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: sampleLayer, playbackDelegate: self)
            let c = AVPictureInPictureController(contentSource: src)
            c.delegate = self
            bufferPiP = c
        }
        applyAuto(auto)
        bufferPiP?.invalidatePlaybackState()
    }

    /// 2.6.1 只改“回桌面能不能自动开小窗”（播放状态 / 播放页显示 / 开关任何一项变了都重新算）
    func setAuto(_ auto: Bool) {
        guard Self.supported else { return }
        applyAuto(auto)
    }

    private func applyAuto(_ auto: Bool) {
        autoAllowed = auto
        if #available(iOS 14.2, *) {
            let sys = auto && useSystem
            let buf = auto && !useSystem && bufferReady
            if let c = layerPiP, c.canStartPictureInPictureAutomaticallyFromInline != sys { c.canStartPictureInPictureAutomaticallyFromInline = sys }
            if let c = bufferPiP, c.canStartPictureInPictureAutomaticallyFromInline != buf { c.canStartPictureInPictureAutomaticallyFromInline = buf }
        }
    }

    /// 2.6.1 停止 / 关闭播放页 / 出错：立即不许自动开小窗，并告诉系统“已暂停”（不再拿最后一帧当在播）
    func disarm() {
        applyAuto(false)
        if !pausedState.paused {
            pausedState.paused = true
            bufferPiP?.invalidatePlaybackState()
        }
    }

    func setPaused(_ p: Bool) {
        if pausedState.paused != p {
            pausedState.paused = p
            bufferPiP?.invalidatePlaybackState()
        }
    }

    /// 点播：更新小窗进度条（只在跳转、总长变化、暂停切换时让系统重新读，平时它自己按时钟走）
    func setProgress(position: Double, duration: Double, paused: Bool) {
        guard vod else { return }
        let drift = abs(clock.expected - position)
        let changed = abs(clock.duration - duration) >= 1 || drift > 1.5 || paused != pausedState.paused
        clock.set(position: position, duration: duration, paused: paused)
        if changed { bufferPiP?.invalidatePlaybackState() }
    }

    func start() {
        let c = useSystem ? layerPiP : (bufferReady ? bufferPiP : nil)
        if let other = Self.current, other !== self { other.stop() }
        Self.current = self
        if let c = c, !c.isPictureInPictureActive {
            manualRequested = true
            c.startPictureInPicture()
        }
    }

    func stop() {
        manualRequested = false
        if layerPiP?.isPictureInPictureActive == true { layerPiP?.stopPictureInPicture() }
        if bufferPiP?.isPictureInPictureActive == true { bufferPiP?.stopPictureInPicture() }
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            // 2.6.1 兜底：不是用户点开的、而当前又不满足自动画中画条件（没在播 / 播放页不在 / 开关关）→ 立即关掉
            if !self.manualRequested && !self.autoAllowed {
                self.vetoed = true
                self.stop()
                return
            }
            // 自动画中画（回到桌面）不经过 start()：这里也保证只有一个小窗
            if let other = Self.current, other !== self { other.stop() }
            Self.current = self
            self.onActive?(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.manualRequested = false
            if self.vetoed { self.vetoed = false; return }
            self.onActive?(false)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            self.manualRequested = false
            self.onActive?(false)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            self.onRestore?()
            completionHandler(true)
        }
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate（VLC 画面的画中画）

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        pausedState.paused = !playing
        Task { @MainActor in self.onSetPlaying?(playing) }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        // 直播：没有进度条；点播：按当前位置和总长
        vod ? clock.range : CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        pausedState.paused
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        let secs = skipInterval.seconds
        Task { @MainActor in
            if self.vod, secs.isFinite { self.onSkip?(secs) }
            completionHandler()
        }
    }
}

// MARK: - AirPlay 按钮

struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = UIColor(red: 1, green: 0.32, blue: 0.42, alpha: 1)
        v.prioritizesVideoDevices = true
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
