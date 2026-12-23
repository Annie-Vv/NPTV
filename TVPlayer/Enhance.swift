// Enhance.swift — 画面增强（画质增强 = 实时 ML 超分；帧率增强 = 低延迟 ML 补帧）
//
// 增强关闭：VLC 直接渲染到 UIView（和以前完全一样）。
// 增强打开：VLC 把解码后的每一帧交给我们（libvlc vmem 回调）→ IOSurface CVPixelBuffer
//          → VideoToolbox VTFrameProcessor（iOS 26，Apple 自带的 ML 模型）→ AVSampleBufferDisplayLayer 显示。

import Foundation
import UIKit
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage
@preconcurrency import VideoToolbox
import Darwin
@preconcurrency import MobileVLCKit

// MARK: - 能力判断（设置页“可用 / 不可用”）

enum Enhance {
    /// VLC 能不能把画面交出来（运行时找 libvlc 函数）
    static var tapAvailable: Bool { VLCFrameTap.isAvailable }

    static var superResDevice: Bool {
        guard tapAvailable else { return false }
        if #available(iOS 26.0, *) { return VTLowLatencySuperResolutionScalerConfiguration.isSupported }
        return false
    }

    static var frameInterpDevice: Bool {
        guard tapAvailable else { return false }
        if #available(iOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
        return false
    }

    /// 这个分辨率能不能超分；能的话返回放大倍数（优先 2 倍）
    static func superResScale(width: Int, height: Int) -> Float? {
        guard superResDevice, width > 0, height > 0, height < 1080 else { return nil }
        if #available(iOS 26.0, *) {
            let s = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: width, frameHeight: height)
                .filter { $0 > 1 }
            if s.isEmpty { return nil }
            if s.contains(2) { return 2 }
            return s.max()
        }
        return nil
    }

    /// 这个分辨率 / 帧率能不能补帧（只补 25 / 29.97 / 30 fps 这类）
    static func frameInterpOK(width: Int, height: Int, fps: Double) -> Bool {
        guard frameInterpDevice, width > 0, height > 0, height <= 1080, fps < 31 else { return false }
        if #available(iOS 26.0, *) {
            let c: VTLowLatencyFrameInterpolationConfiguration? =
                VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1)
            return c != nil
        }
        return false
    }

    static func fpsText(_ f: Double) -> String {
        if abs(f - 29.97) < 0.3 { return "29.97" }
        return String(Int(f.rounded()))
    }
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

// MARK: - 增强引擎（iOS 26 VTFrameProcessor）

@available(iOS 26.0, *)
final class EnhanceEngine: @unchecked Sendable {
    enum Mode: Equatable, Sendable {
        case off
        case superRes(Float)
        case interp
        case interpAndScale2x
    }

    private struct Key: Equatable { var w = 0, h = 0, sr = false, fi = false, fps30 = true }
    private enum EngineError: Error { case unsupported }

    private let queue = DispatchQueue(label: "nptv.enhance", qos: .userInteractive)
    private let lock = NSLock()
    // 以下只在 queue 上读写
    private var processor: VTFrameProcessor?
    private var mode: Mode = .off
    private var configured = Key()
    private var configuring = false
    private var srcPool: CVPixelBufferPool?
    private var dstPool: CVPixelBufferPool?
    private var dstPool2: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private var previous: VTFrameProcessorFrame?
    private var previousPB: CVPixelBuffer?
    private var slowCount = 0
    private var stopped = false
    // lock 保护
    private var wantSR = false
    private var wantFI = false
    private var pending = 0

    let renderer: FrameRenderer
    /// 模式确定 / 变化后回调（主线程）：实际模式、源宽高、帧率
    var onMode: (@Sendable (Mode, Int, Int, Double) -> Void)?
    /// 跟不上自动关闭时回调（主线程）
    var onDegrade: (@Sendable (String) -> Void)?

    init(renderer: FrameRenderer) { self.renderer = renderer }

    func want(superRes: Bool, frameInterp: Bool) {
        lock.lock(); wantSR = superRes; wantFI = frameInterp; lock.unlock()
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.processor?.endSession()
            self.processor = nil
            self.previous = nil; self.previousPB = nil
            self.mode = .off
        }
    }

    static func pick(width w: Int, height h: Int, fps: Double, sr: Bool, fi: Bool) -> Mode {
        let fiOK = fi && Enhance.frameInterpOK(width: w, height: h, fps: fps)
        let scale = sr ? Enhance.superResScale(width: w, height: h) : nil
        if fiOK, scale == 2 {
            let c: VTLowLatencyFrameInterpolationConfiguration? =
                VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, spatialScaleFactor: 2)
            if c != nil { return .interpAndScale2x }
        }
        if fiOK { return .interp }
        if let s = scale { return .superRes(s) }
        return .off
    }

    /// VLC 视频线程调用：每来一帧
    func submit(_ pb: CVPixelBuffer, fps: Double) {
        lock.lock()
        let sr = wantSR, fi = wantFI
        let busy = pending > 0
        if !busy { pending += 1 }
        lock.unlock()
        if busy {
            // 上一帧还没处理完：这帧直接显示，不排队，保证低延迟
            renderer.show(pb)
            return
        }
        queue.async { self.handle(pb, fps: fps, sr: sr, fi: fi) }
    }

    private func finish() { lock.lock(); pending = max(0, pending - 1); lock.unlock() }

    private func handle(_ pb: CVPixelBuffer, fps: Double, sr: Bool, fi: Bool) {
        guard !stopped else { renderer.show(pb); finish(); return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let key = Key(w: w, h: h, sr: sr, fi: fi, fps30: fps <= 0 || fps < 31)
        if key != configured && !configuring {
            // 帧率还没测出来时先原样显示
            if fps <= 0 && fi { renderer.show(pb); finish(); return }
            configure(key, fps: fps)
        }
        guard !configuring, let processor = processor, mode != .off else { renderer.show(pb); finish(); return }

        guard let src = convert(pb) else { renderer.show(pb); finish(); return }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let srcFrame: VTFrameProcessorFrame? = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: pts)
        guard let source = srcFrame else { renderer.show(pb); finish(); return }
        let interval = 1 / max(fps, 1)
        let t0 = CACurrentMediaTime()

        switch mode {
        case .superRes:
            guard let out = Self.frame(dstPool, pts: pts) else { renderer.show(pb); finish(); return }
            let made: VTLowLatencySuperResolutionScalerParameters? =
                VTLowLatencySuperResolutionScalerParameters(sourceFrame: source, destinationFrame: out)
            guard let params = made else { renderer.show(pb); finish(); return }
            processor.process(parameters: params, completionHandler: { _, err in
                self.queue.async {
                    if err == nil { self.renderer.show(out.buffer) } else { self.renderer.show(pb) }
                    self.track(cost: CACurrentMediaTime() - t0, budget: interval)
                    self.finish()
                }
            })

        case .interp, .interpAndScale2x:
            guard let prev = previous else {
                previous = source; previousPB = src
                renderer.show(pb); finish(); return
            }
            guard let mid = Self.frame(dstPool, pts: pts) else { renderer.show(pb); finish(); return }
            var dests = [mid]
            var scaledCur: VTFrameProcessorFrame?
            if mode == .interpAndScale2x {
                guard let s = Self.frame(dstPool2, pts: pts) else { renderer.show(pb); finish(); return }
                dests.append(s); scaledCur = s
            }
            let made: VTLowLatencyFrameInterpolationParameters? =
                VTLowLatencyFrameInterpolationParameters(sourceFrame: source, previousFrame: prev,
                                                         interpolationPhase: [0.5], destinationFrames: dests)
            previous = source; previousPB = src
            guard let params = made else { renderer.show(pb); finish(); return }
            let scaled = scaledCur
            processor.process(parameters: params, completionHandler: { _, err in
                self.queue.async {
                    if err == nil {
                        // 中间帧马上显示，当前帧半个帧间隔后显示 → 25 fps 变 50 fps
                        self.renderer.show(mid.buffer)
                        let cur = scaled?.buffer ?? pb
                        let r = self.renderer
                        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + interval / 2) {
                            r.show(cur)
                        }
                    } else {
                        self.renderer.show(pb)
                    }
                    self.track(cost: CACurrentMediaTime() - t0, budget: interval)
                    self.finish()
                }
            })

        case .off:
            renderer.show(pb); finish()
        }
    }

    /// 连续处理太慢就关掉，避免越来越卡
    private func track(cost: Double, budget: Double) {
        if cost > budget * 0.9 { slowCount += 1 } else { slowCount = max(0, slowCount - 1) }
        if slowCount >= 40 {
            slowCount = 0
            stopped = true
            processor?.endSession(); processor = nil; mode = .off
            let cb = onDegrade
            DispatchQueue.main.async { cb?("手机处理不过来，已关闭画面增强") }
        }
    }

    /// 建 session（会加载 ML 模型，比较慢）：在后台做，期间画面原样显示
    private func configure(_ key: Key, fps: Double) {
        configuring = true
        configured = key
        processor?.endSession()
        processor = nil; previous = nil; previousPB = nil
        srcPool = nil; dstPool = nil; dstPool2 = nil
        mode = .off
        let newMode = Self.pick(width: key.w, height: key.h, fps: fps, sr: key.sr, fi: key.fi)
        let w = key.w, h = key.h
        DispatchQueue.global(qos: .userInitiated).async {
            var result: Mode = .off
            var p: VTFrameProcessor?
            var srcAttrs: [String: Any] = [:]
            var dstAttrs: [String: Any] = [:]
            var outW = w, outH = h
            if newMode != .off {
                let proc = VTFrameProcessor()
                do {
                    switch newMode {
                    case .superRes(let s):
                        let made: VTLowLatencySuperResolutionScalerConfiguration? =
                            VTLowLatencySuperResolutionScalerConfiguration(frameWidth: w, frameHeight: h, scaleFactor: s)
                        guard let c = made else { throw EngineError.unsupported }
                        try proc.startSession(configuration: c)
                        srcAttrs = Self.dict(c.sourcePixelBufferAttributes)
                        dstAttrs = Self.dict(c.destinationPixelBufferAttributes)
                        outW = Int((Float(w) * s).rounded()); outH = Int((Float(h) * s).rounded())
                    case .interp:
                        let made: VTLowLatencyFrameInterpolationConfiguration? =
                            VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: 1)
                        guard let c = made else { throw EngineError.unsupported }
                        try proc.startSession(configuration: c)
                        srcAttrs = Self.dict(c.sourcePixelBufferAttributes)
                        dstAttrs = Self.dict(c.destinationPixelBufferAttributes)
                    case .interpAndScale2x:
                        let made: VTLowLatencyFrameInterpolationConfiguration? =
                            VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, spatialScaleFactor: 2)
                        guard let c = made else { throw EngineError.unsupported }
                        try proc.startSession(configuration: c)
                        srcAttrs = Self.dict(c.sourcePixelBufferAttributes)
                        dstAttrs = Self.dict(c.destinationPixelBufferAttributes)
                        outW = w * 2; outH = h * 2
                    case .off:
                        break
                    }
                    p = proc
                    result = newMode
                } catch {
                    proc.endSession()
                    result = .off
                }
            }
            let sPool = result == .off ? nil : Self.makePool(srcAttrs, w: w, h: h)
            let dPool = result == .off ? nil : Self.makePool(dstAttrs, w: outW, h: outH)
            let dPool2 = result == .interpAndScale2x ? Self.makePool(dstAttrs, w: outW, h: outH) : nil
            var ts: VTPixelTransferSession?
            if result != .off { _ = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &ts) }
            let ok = result == .off || (sPool != nil && dPool != nil && ts != nil && (result != .interpAndScale2x || dPool2 != nil))
            if !ok { p?.endSession(); p = nil; result = .off }

            self.queue.async {
                self.configuring = false
                if self.stopped || self.configured != key {
                    p?.endSession()
                } else {
                    self.processor = p
                    self.mode = result
                    self.srcPool = sPool; self.dstPool = dPool; self.dstPool2 = dPool2
                    self.transfer = ts
                    self.slowCount = 0
                }
                let cb = self.onMode
                DispatchQueue.main.async { cb?(result, w, h, fps) }
            }
        }
    }

    /// VLC 给的 NV12 → 处理器要求的像素格式（GPU 拷贝，很便宜）
    private func convert(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool = srcPool, let ts = transfer else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let dst = out else { return nil }
        guard VTPixelTransferSessionTransferImage(ts, from: pb, to: dst) == noErr else { return nil }
        return dst
    }

    private static func dict<V>(_ d: [String: V]) -> [String: Any] {
        var o: [String: Any] = [:]
        for (k, v) in d { o[k] = v }
        return o
    }

    private static func makePool(_ attrs: [String: Any], w: Int, h: Int) -> CVPixelBufferPool? {
        var a = attrs
        a[kCVPixelBufferWidthKey as String] = w
        a[kCVPixelBufferHeightKey as String] = h
        if a[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        }
        if a[kCVPixelBufferPixelFormatTypeKey as String] == nil {
            a[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 6]
        var pool: CVPixelBufferPool?
        _ = CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, a as CFDictionary, &pool)
        return pool
    }

    private static func frame(_ pool: CVPixelBufferPool?, pts: CMTime) -> VTFrameProcessorFrame? {
        guard let pool = pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let pb = out else { return nil }
        let f: VTFrameProcessorFrame? = VTFrameProcessorFrame(buffer: pb, presentationTimeStamp: pts)
        return f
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
