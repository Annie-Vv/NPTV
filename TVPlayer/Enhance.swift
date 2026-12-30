// Enhance.swift — VLC 画面交出（libvlc vmem → CVPixelBuffer → AVSampleBufferDisplayLayer）
//
// 2.5.0：画面增强（超分 / 补帧）已整体移除，这里只保留 VLC 画中画和预览图用到的取帧 / 显示部分。

import Foundation
import UIKit
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage
@preconcurrency import VideoToolbox
import Darwin
@preconcurrency import MobileVLCKit

// MARK: - 能力判断

enum Enhance {
    /// VLC 能不能把画面交出来（运行时找 libvlc 函数）：VLC 画中画用
    static var tapAvailable: Bool { VLCFrameTap.isAvailable }
}

/// 正在播放的画面信息（设置页显示用）
struct VideoInfo: Equatable {
    var channel: String
    var width: Int
    var height: Int
    var fps: Double   // 0 = 还不知道
}

// MARK: - libvlc C API（运行时 dlsym 取，不需要 bridging header）

typealias VLCLockCB = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutableRawPointer?
typealias VLCUnlockCB = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafePointer<UnsafeMutableRawPointer?>?) -> Void
typealias VLCDisplayCB = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
typealias VLCFormatCB = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<CChar>?,
                                        UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?,
                                        UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> UInt32
typealias VLCCleanupCB = @convention(c) (UnsafeMutableRawPointer?) -> Void
typealias VLCSetCallbacksFn = @convention(c) (UnsafeMutableRawPointer?, VLCLockCB?, VLCUnlockCB?, VLCDisplayCB?, UnsafeMutableRawPointer?) -> Void
typealias VLCSetFormatCallbacksFn = @convention(c) (UnsafeMutableRawPointer?, VLCFormatCB?, VLCCleanupCB?) -> Void

enum LibVLC {
    static let setCallbacks: VLCSetCallbacksFn? = {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "libvlc_video_set_callbacks") else { return nil }
        return unsafeBitCast(p, to: VLCSetCallbacksFn.self)
    }()
    static let setFormatCallbacks: VLCSetFormatCallbacksFn? = {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "libvlc_video_set_format_callbacks") else { return nil }
        return unsafeBitCast(p, to: VLCSetFormatCallbacksFn.self)
    }()

    static let selector = NSSelectorFromString("libVLCMediaPlayer")

    /// VLCMediaPlayer 的私有属性 libVLCMediaPlayer -> libvlc_media_player_t*
    static func mediaPlayer(of p: VLCMediaPlayer) -> UnsafeMutableRawPointer? {
        guard p.responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
        let imp = p.method(for: selector)
        return unsafeBitCast(imp, to: Getter.self)(p, selector)
    }
}

// MARK: - VLC 帧回调：VLC 把解码帧（NV12）写进我们的缓冲，display 时拷进 IOSurface CVPixelBuffer

final class VLCFrameTap: @unchecked Sendable {
    static var isAvailable: Bool {
        LibVLC.setCallbacks != nil && LibVLC.setFormatCallbacks != nil && VLCMediaPlayer.instancesRespond(to: LibVLC.selector)
    }

    /// 每帧回调，在 VLC 的视频线程上、按播放时钟准点调用
    var onFrame: (@Sendable (CVPixelBuffer) -> Void)?

    private let lock = NSLock()
    private var width = 0, height = 0
    private var pitchY = 0, linesY = 0, pitchUV = 0, linesUV = 0
    private var planeY: UnsafeMutableRawPointer?
    private var planeUV: UnsafeMutableRawPointer?
    private var pool: CVPixelBufferPool?
    private var lastDisplay: CFTimeInterval = 0
    private var intervals: [Double] = []
    private var latestPB: CVPixelBuffer?
    private var fpsValue: Double = 0

    /// 实测帧率（0 = 还没测出来）
    var fps: Double { lock.lock(); defer { lock.unlock() }; return fpsValue }
    /// 最近一帧（截预览图用）
    var latest: CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return latestPB }

    /// 必须在 player.play() 之前调用。
    func attach(to player: VLCMediaPlayer) -> Bool {
        guard let set = LibVLC.setCallbacks, let fmt = LibVLC.setFormatCallbacks,
              let mp = LibVLC.mediaPlayer(of: player) else { return false }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        fmt(mp, VLCFrameTap.formatCB, VLCFrameTap.cleanupCB)
        set(mp, VLCFrameTap.lockCB, nil, VLCFrameTap.displayCB, opaque)
        return true
    }

    deinit { releaseBuffers() }

    fileprivate func releaseBuffers() {
        if let p = planeY { free(p) }
        if let p = planeUV { free(p) }
        planeY = nil; planeUV = nil; pool = nil
    }

    fileprivate static func align(_ v: Int, _ a: Int) -> Int { (v + a - 1) / a * a }

    fileprivate func setup(chroma: UnsafeMutablePointer<CChar>, w: UnsafeMutablePointer<UInt32>, h: UnsafeMutablePointer<UInt32>,
                           pitches: UnsafeMutablePointer<UInt32>, lines: UnsafeMutablePointer<UInt32>) -> UInt32 {
        // 要 NV12（双平面 4:2:0），VLC 会把硬解出来的 CVPX 帧转换过来
        chroma[0] = CChar(UInt8(ascii: "N")); chroma[1] = CChar(UInt8(ascii: "V"))
        chroma[2] = CChar(UInt8(ascii: "1")); chroma[3] = CChar(UInt8(ascii: "2"))
        let W = Int(w.pointee), H = Int(h.pointee)
        guard W > 0, H > 0, W <= 4096, H <= 4096 else { return 0 }
        releaseBuffers()
        width = W; height = H
        pitchY = Self.align(W, 64); linesY = Self.align(H, 32)
        pitchUV = Self.align(W, 64); linesUV = Self.align((H + 1) / 2, 32)
        pitches[0] = UInt32(pitchY); lines[0] = UInt32(linesY)
        pitches[1] = UInt32(pitchUV); lines[1] = UInt32(linesUV)
        var p: UnsafeMutableRawPointer?
        // 多留 1 行余量，防止 VLC 越界
        guard posix_memalign(&p, 64, pitchY * (linesY + 1)) == 0 else { return 0 }
        planeY = p
        p = nil
        guard posix_memalign(&p, 64, pitchUV * (linesUV + 1)) == 0 else { releaseBuffers(); return 0 }
        planeUV = p
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 6]
        var newPool: CVPixelBufferPool?
        _ = CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &newPool)
        pool = newPool
        lock.lock(); intervals = []; fpsValue = 0; lastDisplay = 0; lock.unlock()
        return newPool == nil ? 0 : 1
    }

    fileprivate func planes(_ planes: UnsafeMutablePointer<UnsafeMutableRawPointer?>) {
        planes[0] = planeY
        planes[1] = planeUV
    }

    fileprivate func emit() {
        guard let pool = pool, let srcY = planeY, let srcUV = planeUV, width > 0 else { return }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let pb = out else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let dY = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let rows = min(height, CVPixelBufferGetHeightOfPlane(pb, 0))
            let n = min(width, bpr, pitchY)
            for r in 0..<rows { memcpy(dY + r * bpr, srcY + r * pitchY, n) }
        }
        if let dUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let rows = min((height + 1) / 2, CVPixelBufferGetHeightOfPlane(pb, 1))
            let n = min((width + 1) / 2 * 2, bpr, pitchUV)
            for r in 0..<rows { memcpy(dUV + r * bpr, srcUV + r * pitchUV, n) }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let now = CACurrentMediaTime()
        lock.lock()
        if lastDisplay > 0 {
            let dt = now - lastDisplay
            if dt > 0.008 && dt < 0.2 {
                intervals.append(dt)
                if intervals.count > 40 { intervals.removeFirst() }
                if intervals.count >= 12 {
                    let sorted = intervals.sorted()
                    fpsValue = 1 / sorted[sorted.count / 2]
                }
            }
        }
        lastDisplay = now
        latestPB = pb
        lock.unlock()
        onFrame?(pb)
    }

    // ---- C 回调（不能捕获上下文，用 opaque 找回对象）----

    static let formatCB: VLCFormatCB = { opaquePtr, chroma, w, h, pitches, lines in
        guard let opaquePtr = opaquePtr, let raw = opaquePtr.pointee, let chroma = chroma,
              let w = w, let h = h, let pitches = pitches, let lines = lines else { return 0 }
        return Unmanaged<VLCFrameTap>.fromOpaque(raw).takeUnretainedValue()
            .setup(chroma: chroma, w: w, h: h, pitches: pitches, lines: lines)
    }

    static let cleanupCB: VLCCleanupCB = { raw in
        guard let raw = raw else { return }
        Unmanaged<VLCFrameTap>.fromOpaque(raw).takeUnretainedValue().releaseBuffers()
    }

    static let lockCB: VLCLockCB = { raw, planes in
        guard let raw = raw, let planes = planes else { return nil }
        Unmanaged<VLCFrameTap>.fromOpaque(raw).takeUnretainedValue().planes(planes)
        return nil
    }

    static let displayCB: VLCDisplayCB = { raw, _ in
        guard let raw = raw else { return }
        Unmanaged<VLCFrameTap>.fromOpaque(raw).takeUnretainedValue().emit()
    }
}

// MARK: - 显示层

/// 增强后的画面显示在这里（和 VLC 的画面放在同一个容器里，铺满 / 适应 / 手势都不变）
final class EnhancedVideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        // 容器本身就是 16:9，电视信号（含 720×576 这种非方形像素）拉满 16:9 才是正确比例
        displayLayer.videoGravity = .resize
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 任意线程把 CVPixelBuffer 送去显示
@available(iOS 17.0, *)
final class FrameRenderer: @unchecked Sendable {
    private let renderer: AVSampleBufferVideoRenderer
    private let queue = DispatchQueue(label: "nptv.render", qos: .userInteractive)

    init(renderer: AVSampleBufferVideoRenderer) { self.renderer = renderer }

    func show(_ pb: CVPixelBuffer) {
        var fmtOut: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmtOut)
        guard let fmt = fmtOut else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sbOut: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt,
                                                 sampleTiming: &timing, sampleBufferOut: &sbOut)
        guard let sb = sbOut else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let r = renderer
        queue.async {
            if r.status == .failed { r.flush() }
            r.enqueue(sb)
        }
    }

    func clear() {
        let r = renderer
        queue.async { r.flush() }
    }
}

// MARK: - 预览图：增强模式下 VLC 截图可能失效，直接用最近一帧

enum FrameSnapshot {
    private static let context = CIContext(options: nil)

    static func image(_ pb: CVPixelBuffer, width: CGFloat = 480) -> UIImage? {
        let ci = CIImage(cvPixelBuffer: pb)
        let w = ci.extent.width, h = ci.extent.height
        guard w > 0, h > 0 else { return nil }
        // 统一按 16:9 输出（和播放画面一致）
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: width / w, y: width * 9 / 16 / h))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
