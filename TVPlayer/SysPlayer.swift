// SysPlayer.swift — 系统播放内核（AVPlayer）配套：画面层、画中画、AirPlay 按钮、编码 / HDR 识别、本机能力

import Foundation
import UIKit
import SwiftUI
import AVFoundation
import AVKit
import CoreMedia
import VideoToolbox
import Darwin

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

/// 画中画里的暂停状态：系统在任意线程来问，所以放在全局
private let pipPausedState = PiPState()

/// 两套画中画：系统内核用 AVPlayerLayer；VLC 内核把解码后的画面送进 AVSampleBufferDisplayLayer 再画中画
@MainActor
final class PiPHub: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    var onActive: ((Bool) -> Void)?
    var onRestore: (() -> Void)?
    var onSetPlaying: ((Bool) -> Void)?

    private var layerPiP: AVPictureInPictureController?
    private var bufferPiP: AVPictureInPictureController?
    private var useSystem = false
    private var bufferReady = false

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
        if #available(iOS 14.2, *) {
            layerPiP?.canStartPictureInPictureAutomaticallyFromInline = auto && system
            bufferPiP?.canStartPictureInPictureAutomaticallyFromInline = auto && !system && sampleReady
        }
        bufferPiP?.invalidatePlaybackState()
    }

    func setPaused(_ p: Bool) {
        if pipPausedState.paused != p {
            pipPausedState.paused = p
            bufferPiP?.invalidatePlaybackState()
        }
    }

    func start() {
        let c = useSystem ? layerPiP : (bufferReady ? bufferPiP : nil)
        if let c = c, !c.isPictureInPictureActive { c.startPictureInPicture() }
    }

    func stop() {
        if layerPiP?.isPictureInPictureActive == true { layerPiP?.stopPictureInPicture() }
        if bufferPiP?.isPictureInPictureActive == true { bufferPiP?.stopPictureInPicture() }
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.onActive?(true) }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.onActive?(false) }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in self.onActive?(false) }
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
        pipPausedState.paused = !playing
        Task { @MainActor in self.onSetPlaying?(playing) }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        // 直播：没有进度条
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        pipPausedState.paused
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        completionHandler()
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
