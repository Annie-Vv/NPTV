// MetalFXExport.swift — 2.6.6（测试版）
// MetalFX 离线导出放大版：把一段已有视频用 MetalFX 空间放大器放大后，
// 转码导出成一个新文件（HEVC 视频 + 原音频直通），不是实时播放放大。
//
// 边界（已验证的研究结论，写死在这里，免得以后有人误改）：
// - MetalFX 是 Apple 的 SDK 框架（iOS 16+），没有可 vendoring 的仓库。
// - 实时播放里用 MetalFX 是不可能的：libplacebo 没有 Metal 后端，
//   vo=gpu-next 没有 render-API 支持，也不存在现成的桥接层。
//   唯一真实形态就是这里的离线转码导出。
// - 只用 MTLFXSpatialScaler（空间放大）。MTLFXTemporalScaler 不用：
//   它需要深度图和运动矢量，普通视频里根本没有。
// - App 目标仍是 iOS 15：MetalFX.framework 在 iOS 15 上不存在，
//   必须弱链接（project.yml 里加 -weak_framework MetalFX），
//   下面所有 MetalFX 代码都用 @available(iOS 16.0, *) + 运行时检查包住。
// - 本文件不引用任何订阅/源地址，不联网，不走服务器。
// - 实现只按 Apple 文档写，没有从任何无许可证仓库抄代码。

import Foundation

#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif
#if canImport(Metal)
import Metal
#endif
#if canImport(MetalFX)
import MetalFX
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(PhotosUI)
import PhotosUI
#endif

// MARK: - 放大倍数（纯逻辑，Linux 单元测试覆盖）

/// 导出放大倍数：只提供 1.5× / 2× 两档。
/// 1.5× 适合 720p→1080p 这类小幅提升；2× 适合 1080p→4K。
/// 两档互斥，不叠加；MetalFX 空间放大是单次重采样，没有“1.5× 再 2×”这种用法。
public enum MetalFXScaleOption: String, CaseIterable, Equatable {
    case x1_5 = "1.5x"
    case x2_0 = "2x"

    /// 放大系数
    public var factor: Double {
        switch self {
        case .x1_5: return 1.5
        case .x2_0: return 2.0
        }
    }

    /// 界面显示：1.5× / 2×
    public var title: String {
        switch self {
        case .x1_5: return "1.5×"
        case .x2_0: return "2×"
        }
    }

    /// 文件名后缀：@1.5x / @2x
    public var fileSuffix: String { "@" + rawValue }
}

// MARK: - 可用性（纯逻辑）

/// 这台设备能不能做 MetalFX 离线导出。
public enum MetalFXAvailability: Equatable {
    /// 可以导出
    case available
    /// 系统版本不够（MetalFX 需要 iOS 16+）
    case needsNewerOS
    /// 系统够了，但芯片不支持（需要 A17 Pro 或更新的芯片）
    case deviceUnsupported

    /// 给界面看的说明文字
    public var message: String {
        switch self {
        case .available:
            return "支持 MetalFX 离线导出"
        case .needsNewerOS:
            return "需要 iOS 16 或更高版本才能离线导出放大版"
        case .deviceUnsupported:
            return "这台设备不支持 MetalFX 放大（需要 A17 Pro 或更新的芯片）"
        }
    }

    /// 纯逻辑判定：系统大版本号 + 设备是否支持 MetalFX。
    /// 设备支持与否由导出引擎在真机上问 MTLFXSpatialScalerDescriptor.supportsDevice(_:)，
    /// 这里只做“版本不够”和“芯片不支持”的分流，不猜具体机型。
    public static func current(osMajorVersion: Int, deviceSupports: Bool) -> MetalFXAvailability {
        if osMajorVersion < 16 { return .needsNewerOS }
        return deviceSupports ? .available : .deviceUnsupported
    }
}

// MARK: - 导出错误（纯逻辑：可读的中文说明，绝不闪退、不静默出坏文件）

public enum MetalFXExportError: Error, Equatable {
    /// 系统版本不够
    case unsupportedOS
    /// 芯片不支持 MetalFX
    case deviceUnsupported
    /// 找不到可用的图形设备
    case noMetalDevice
    /// 原视频里没有视频轨道
    case noVideoTrack
    /// 读原视频失败（带底层原因）
    case readerFailed(String)
    /// 写导出文件失败（带底层原因）
    case writerFailed(String)
    /// 用户取消
    case cancelled

    /// 给用户看的错误文字：只说发生了什么，不甩术语。
    public var message: String {
        switch self {
        case .unsupportedOS:
            return "需要 iOS 16 或更高版本才能离线导出放大版"
        case .deviceUnsupported:
            return "这台设备不支持 MetalFX 放大（需要 A17 Pro 或更新的芯片）"
        case .noMetalDevice:
            return "找不到可用的图形设备，无法导出"
        case .noVideoTrack:
            return "这个视频里没有可以放大的视频轨道"
        case .readerFailed(let detail):
            return "读取原视频失败：\(detail)"
        case .writerFailed(let detail):
            return "写入导出文件失败：\(detail)"
        case .cancelled:
            return "已取消导出"
        }
    }
}

// MARK: - 纯逻辑（只用 Foundation，Linux 单元测试覆盖）

public enum MetalFXExportLogic {

    /// 导出分辨率：原尺寸 × 倍数，再向偶数取整。
    /// HEVC 编码要求宽高都是偶数，奇数会直接写失败，所以这里统一处理，
    /// 导出引擎不再自己算。
    public static func outputSize(width: Int, height: Int, scale: MetalFXScaleOption) -> (width: Int, height: Int) {
        let w = Int((Double(width) * scale.factor).rounded())
        let h = Int((Double(height) * scale.factor).rounded())
        return (width: w % 2 == 0 ? w : w + 1, height: h % 2 == 0 ? h : h + 1)
    }

    /// 导出进度：已处理秒数 / 总秒数，钳制在 0…1 之间。
    /// 总时长 <= 0（读不到时长）时返回 0，不除零、不返回 NaN。
    public static func progress(processedSeconds: Double, totalSeconds: Double) -> Double {
        guard totalSeconds > 0 else { return 0 }
        return min(1, max(0, processedSeconds / totalSeconds))
    }

    /// 导出文件名：原名（去掉扩展名、去掉非法字符）+ 倍数后缀 + .mp4。
    /// 例如：旅行.mp4 用 2× 导出 → 旅行@2x.mp4；原名为空时用“导出视频”。
    public static func outputFileName(sourceName: String, scale: MetalFXScaleOption) -> String {
        let trimmed = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空名直接给默认值：fileURLWithPath("") 在不同平台行为不一致，别依赖它
        guard !trimmed.isEmpty else { return "导出视频" + scale.fileSuffix + ".mp4" }
        let base = sanitizedBaseName(
            URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent)
        return base + scale.fileSuffix + ".mp4"
    }

    /// 导出写到哪里：系统临时目录 + 导出文件名。
    /// 临时目录由系统管理，导出完成交给调用方分享/保存，失败时引擎会删掉残留文件。
    public static func tempOutputURL(sourceName: String, scale: MetalFXScaleOption) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(outputFileName(sourceName: sourceName, scale: scale))
    }

    /// 文件名消毒：去掉路径分隔符和控制字符、截断过长名字、空名给默认值。
    /// 只做文件名安全，不改原名的正常文字（中文、空格、横线都保留）。
    public static func sanitizedBaseName(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "/", with: "_")
        s = s.replacingOccurrences(of: "\\", with: "_")
        s = s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map { String($0) }.joined()
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > 100 { s = String(s.prefix(100)) }
        return s.isEmpty ? "导出视频" : s
    }
}

// MARK: - 导出引擎（Apple 平台，iOS 16+）
//
// 流程：AVAssetReader 逐帧读 → CVMetalTextureCache 转成 Metal 纹理 →
// MTLFXSpatialScaler 放大 → 写回像素缓冲池 → AVAssetWriter 写 HEVC，
// 音频轨道原样直通（不重编码）。
// 全程在后台队列跑，进度通过回调报 0.0…1.0；可取消；失败只返回错误，不产生坏文件。

#if canImport(MetalFX) && canImport(AVFoundation) && canImport(Metal) && canImport(CoreVideo) && canImport(CoreMedia)

@available(iOS 16.0, *)
public final class MetalFXExporter {
    public typealias ProgressHandler = (Double) -> Void
    public typealias CompletionHandler = (Result<URL, MetalFXExportError>) -> Void

    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    /// 取消正在进行的导出。线程安全，取消后引擎会删掉未写完的临时文件。
    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// 这台设备是否支持 MetalFX 空间放大（运行时问系统，不猜机型）。
    /// A17 Pro 支持；更老的芯片会返回 false。
    public static func deviceSupportsMetalFX() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(device)
    }

    /// 开始导出。progress / completion 都在主线程回调。
    /// sourceURL：原视频文件地址（本地文件）；scale：放大倍数。
    /// 成功时 completion 给出临时目录里的导出文件地址，调用方负责分享/保存；
    /// 失败时 completion 给出 MetalFXExportError，不留坏文件。
    public func export(sourceURL: URL, scale: MetalFXScaleOption,
                       progress: @escaping ProgressHandler,
                       completion: @escaping CompletionHandler) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.runExport(sourceURL: sourceURL, scale: scale,
                           progress: progress, completion: completion)
        }
    }

    private func runExport(sourceURL: URL, scale: MetalFXScaleOption,
                           progress: @escaping ProgressHandler,
                           completion: @escaping CompletionHandler) {
        let finish: (Result<URL, MetalFXExportError>) -> Void = { result in
            DispatchQueue.main.async { completion(result) }
        }
        let report: (Double) -> Void = { value in
            DispatchQueue.main.async { progress(value) }
        }

        // 1. 设备检查
        guard let device = MTLCreateSystemDefaultDevice() else {
            finish(.failure(.noMetalDevice))
            return
        }
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            finish(.failure(.deviceUnsupported))
            return
        }

        // 2. 原视频与视频轨道（按存储方向取尺寸，输出时把原方向写回去）
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            finish(.failure(.noVideoTrack))
            return
        }
        var srcWidth = Int(videoTrack.naturalSize.width)
        var srcHeight = Int(videoTrack.naturalSize.height)
        guard srcWidth > 0, srcHeight > 0 else {
            finish(.failure(.readerFailed("视频尺寸无效")))
            return
        }
        // 90°/270° 旋转的视频：存储尺寸和显示尺寸互换
        let transform = videoTrack.preferredTransform
        if transform.a == 0 && transform.d == 0 {
            swap(&srcWidth, &srcHeight)
        }
        let outSize = MetalFXExportLogic.outputSize(width: srcWidth, height: srcHeight, scale: scale)
        let totalSeconds = CMTimeGetSeconds(asset.duration)
        let audioTrack = asset.tracks(withMediaType: .audio).first

        // 3. 导出目标：临时文件（已存在先删掉，避免 AVAssetWriter 因文件已存在失败）
        let outputURL = MetalFXExportLogic.tempOutputURL(sourceName: sourceURL.lastPathComponent, scale: scale)
        try? FileManager.default.removeItem(at: outputURL)

        // 4. Reader：视频输出 BGRA（Metal 可直接用）+ 音频直通
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            finish(.failure(.readerFailed(error.localizedDescription)))
            return
        }
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            finish(.failure(.readerFailed("无法添加视频读取输出")))
            return
        }
        reader.add(videoOutput)
        var audioOutput: AVAssetReaderTrackOutput?
        if let audioTrack {
            let ao = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            ao.alwaysCopiesSampleData = false
            if reader.canAdd(ao) {
                reader.add(ao)
                audioOutput = ao
            }
        }

        // 5. Writer：HEVC 视频 + 音频直通
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            finish(.failure(.writerFailed(error.localizedDescription)))
            return
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: outSize.width,
            AVVideoHeightKey: outSize.height,
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.85],
        ])
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        guard writer.canAdd(videoInput) else {
            finish(.failure(.writerFailed("无法添加视频写入输入")))
            return
        }
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outSize.width,
                kCVPixelBufferHeightKey as String: outSize.height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            ai.expectsMediaDataInRealTime = false
            if writer.canAdd(ai) {
                writer.add(ai)
                audioInput = ai
            }
        }

        // 6. Metal：纹理缓存 + 空间放大器
        var textureCache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache) == kCVReturnSuccess,
              let textureCache else {
            finish(.failure(.writerFailed("无法创建 Metal 纹理缓存")))
            return
        }
        let scalerDescriptor = MTLFXSpatialScalerDescriptor()
        scalerDescriptor.inputWidth = srcWidth
        scalerDescriptor.inputHeight = srcHeight
        scalerDescriptor.outputWidth = outSize.width
        scalerDescriptor.outputHeight = outSize.height
        scalerDescriptor.colorTextureFormat = .bgra8Unorm
        scalerDescriptor.outputTextureFormat = .bgra8Unorm
        guard let scaler = scalerDescriptor.makeSpatialScaler(device: device),
              let commandQueue = device.makeCommandQueue() else {
            finish(.failure(.deviceUnsupported))
            return
        }

        // 7. 开始读写
        guard writer.startWriting() else {
            finish(.failure(.writerFailed(writer.error?.localizedDescription ?? "启动写入失败")))
            return
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            finish(.failure(.readerFailed(reader.error?.localizedDescription ?? "启动读取失败")))
            return
        }

        // 8. 视频：逐帧读 → 放大 → 写
        var exportError: MetalFXExportError?
        videoLoop: while let sample = videoOutput.copyNextSampleBuffer() {
            if isCancelled {
                exportError = .cancelled
                break videoLoop
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sample)

            // 等写入端就绪（离线写一般立刻就绪；一直没就绪就当写入失败，不死等）
            var waited = 0
            while !videoInput.isReadyForMoreMediaData {
                if isCancelled { exportError = .cancelled; break videoLoop }
                if waited > 500 { exportError = .writerFailed("写入端长时间未就绪"); break videoLoop }
                Thread.sleep(forTimeInterval: 0.01)
                waited += 1
            }
            if exportError != nil { break videoLoop }

            guard let inputTexture = metalTexture(from: pixelBuffer, cache: textureCache,
                                                  width: srcWidth, height: srcHeight,
                                                  usage: .shaderRead) else {
                exportError = .writerFailed("无法把视频帧转成 Metal 纹理")
                break videoLoop
            }
            guard let pool = adaptor.pixelBufferPool else {
                exportError = .writerFailed("无法获取输出像素缓冲池")
                break videoLoop
            }
            var outputPixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outputPixelBuffer) == kCVReturnSuccess,
                  let outputPixelBuffer else {
                exportError = .writerFailed("无法分配输出像素缓冲")
                break videoLoop
            }
            // 输出纹理必须可写：用 kCVMetalTextureUsage 声明 shaderWrite，
            // 否则 MetalFX 编码会失败（纹理缓存默认只给 shaderRead）。
            guard let outputTexture = metalTexture(from: outputPixelBuffer, cache: textureCache,
                                                   width: outSize.width, height: outSize.height,
                                                   usage: [.shaderRead, .shaderWrite]) else {
                exportError = .writerFailed("无法创建输出 Metal 纹理")
                break videoLoop
            }
            guard let commandBuffer = commandQueue.makeCommandBuffer() else {
                exportError = .writerFailed("无法创建 Metal 命令缓冲")
                break videoLoop
            }
            // MetalFX 空间放大是“属性式”API，不是三参数 encode：
            // 先把输入/输出纹理挂到 scaler 的属性上，再调只有一个参数的
            // encode(commandBuffer:)。三参数写法不存在，编译会报
            // "extra arguments at positions #2, #3 in call"（2.6.6 首轮 CI）。
            scaler.colorTexture = inputTexture
            scaler.inputContentWidth = inputTexture.width
            scaler.inputContentHeight = inputTexture.height
            scaler.outputTexture = outputTexture
            scaler.encode(commandBuffer: commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let commandError = commandBuffer.error {
                exportError = .writerFailed(commandError.localizedDescription)
                break videoLoop
            }
            if !adaptor.append(outputPixelBuffer, withPresentationTime: presentationTime) {
                exportError = .writerFailed(writer.error?.localizedDescription ?? "写入视频帧失败")
                break videoLoop
            }
            report(MetalFXExportLogic.progress(processedSeconds: CMTimeGetSeconds(presentationTime),
                                               totalSeconds: totalSeconds))
        }
        if reader.status == .failed, exportError == nil {
            exportError = .readerFailed(reader.error?.localizedDescription ?? "读取视频失败")
        }
        videoInput.markAsFinished()

        // 9. 音频：原样直通（不重编码，音质不变）
        if exportError == nil, let audioOutput, let audioInput {
            audioLoop: while let sample = audioOutput.copyNextSampleBuffer() {
                if isCancelled {
                    exportError = .cancelled
                    break audioLoop
                }
                var waited = 0
                while !audioInput.isReadyForMoreMediaData {
                    if isCancelled { exportError = .cancelled; break audioLoop }
                    if waited > 500 { exportError = .writerFailed("音频写入端长时间未就绪"); break audioLoop }
                    Thread.sleep(forTimeInterval: 0.01)
                    waited += 1
                }
                if exportError != nil { break audioLoop }
                if !audioInput.append(sample) {
                    exportError = .writerFailed(writer.error?.localizedDescription ?? "写入音频失败")
                    break audioLoop
                }
            }
        }
        audioInput?.markAsFinished()

        // 10. 收尾：取消则删临时文件；失败也删，不留坏文件；成功才交出文件地址
        if let exportError {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            finish(.failure(exportError))
            return
        }
        if reader.status == .cancelled || isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            finish(.failure(.cancelled))
            return
        }
        writer.finishWriting {
            if writer.status == .completed {
                report(1)
                finish(.success(outputURL))
            } else {
                try? FileManager.default.removeItem(at: outputURL)
                finish(.failure(.writerFailed(writer.error?.localizedDescription ?? "完成写入失败")))
            }
        }
    }

    /// CVPixelBuffer → Metal 纹理。usage != shaderRead 时用 kCVMetalTextureUsage 声明，
    /// 输出纹理需要 shaderWrite，否则 MetalFX 写不进去。
    private func metalTexture(from pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache,
                              width: Int, height: Int, usage: MTLTextureUsage) -> MTLTexture? {
        var cvTexture: CVMetalTexture?
        var attributes: [String: Any]?
        if usage != .shaderRead {
            attributes = [kCVMetalTextureUsage as String: NSNumber(value: usage.rawValue)]
        }
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer,
            attributes as CFDictionary?,
            .bgra8Unorm, width, height, 0, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return texture
    }
}

#endif

// MARK: - 界面（SwiftUI，iOS 16+）
//
// MetalFXExportSheet：选倍数 → 开始导出 → 进度条/取消 → 完成分享/保存。
// 全程只说“离线导出/转码”，绝不说成实时播放放大。
// MetalFXExportEntryView：给设置页放的一行入口（自带相册选视频），
// iOS 15 或芯片不支持时显示原因、点不了。

#if canImport(SwiftUI) && canImport(PhotosUI)

/// 导出 sheet：源视频地址由调用方给（设置入口用相册选视频）。
@available(iOS 16.0, *)
public struct MetalFXExportSheet: View {
    public let sourceURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var scale: MetalFXScaleOption = .x2_0
    @State private var progress: Double = 0
    @State private var isRunning = false
    @State private var outputURL: URL?
    @State private var outputSizeText: String?
    @State private var errorText: String?
    @State private var exporter: MetalFXExporter?

    public init(sourceURL: URL) {
        self.sourceURL = sourceURL
    }

    public var body: some View {
        NavigationView {
            Form {
                Section {
                    Text("离线导出放大版（转码，非实时播放）")
                        .font(.headline)
                    Text("把原视频用 MetalFX 放大后导出成一个新文件（HEVC 视频，音频原样保留）。导出在后台转码，需要一点时间；这不是播放时的实时放大，播原视频不会变清晰。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    HStack {
                        Text("原视频")
                        Spacer()
                        Text(sourceURL.lastPathComponent)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }

                Section("放大倍数") {
                    Picker("放大倍数", selection: $scale) {
                        ForEach(MetalFXScaleOption.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isRunning)
                    Text("1.5× 适合 720p 提到 1080p；2× 适合 1080p 提到 4K。倍数越大，导出越慢、文件越大。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section {
                    if isRunning {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: progress)
                            Text("正在导出… \(Int((progress * 100).rounded()))%")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        Button("取消导出", role: .destructive) {
                            exporter?.cancel()
                        }
                    } else if let outputURL {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("已导出")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                if let outputSizeText {
                                    Text(outputSizeText)
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Text(outputURL.lastPathComponent)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        ShareLink(item: outputURL) {
                            Label("分享 / 保存导出的视频", systemImage: "square.and.arrow.up")
                        }
                        Button("完成") { dismiss() }
                    } else {
                        Button("开始导出") { startExport() }
                            .disabled(isRunning)
                        Text("需要 iOS 16 或更高版本，且设备支持 MetalFX（A17 Pro 或更新的芯片）。导出时请保持 App 在前台。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let errorText {
                        Text(errorText)
                            .font(.subheadline)
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("离线导出放大版")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(isRunning)
                }
            }
        }
    }

    private func startExport() {
        guard !isRunning else { return }
        guard MetalFXExporter.deviceSupportsMetalFX() else {
            errorText = MetalFXExportError.deviceUnsupported.message
            return
        }
        errorText = nil
        outputURL = nil
        outputSizeText = nil
        progress = 0
        isRunning = true
        let exporter = MetalFXExporter()
        self.exporter = exporter
        exporter.export(sourceURL: sourceURL, scale: scale) { value in
            progress = value
        } completion: { result in
            isRunning = false
            self.exporter = nil
            switch result {
            case .success(let url):
                outputURL = url
                outputSizeText = formattedSize(of: url)
                progress = 1
            case .failure(let error):
                if error != .cancelled {
                    errorText = error.message
                } else {
                    errorText = "已取消导出"
                }
            }
        }
    }

    private func formattedSize(of url: URL) -> String? {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else {
            return nil
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size.int64Value)
    }
}

/// iOS 16+ 的选片行：PhotosPickerItem 只在 iOS 16 存在，选片状态必须放在
/// 这个带 @available 的子视图里，不能放在入口视图的属性上——否则在 iOS 15
/// 目标上编译不过：'PhotosPickerItem' is only available in iOS 16.0 or newer
///（2.6.6 首轮 CI 的第二个错误）。
@available(iOS 16.0, *)
private struct MetalFXExportPickerRow: View {
    @Binding var pendingURL: URL?
    @Binding var showSheet: Bool
    var available: Bool

    @State private var pickerItem: PhotosPickerItem?

    var body: some View {
        PhotosPicker(selection: $pickerItem, matching: .videos) {
            HStack(spacing: 13) {
                Image(systemName: "arrow.up.right.square.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.gray)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text("离线导出放大版")
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text("MetalFX 转码导出，非实时播放")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
        }
        .disabled(!available)
        .onChange(of: pickerItem) { item in
            guard let item else { return }
            Task {
                if let url = try? await item.loadTransferable(type: URL.self) {
                    pendingURL = url
                    showSheet = true
                }
            }
        }
        .sheet(isPresented: $showSheet) {
            if let pendingURL {
                MetalFXExportSheet(sourceURL: pendingURL)
            }
        }
    }
}

/// 设置页入口：一行，可直接放进设置 Form 的 Section 里。
/// 点它先从相册选一段视频，再打开导出 sheet；设备不支持时整行置灰并写明原因。
public struct MetalFXExportEntryView: View {
    @State private var pendingURL: URL?
    @State private var showSheet = false
    @State private var available: Bool?
    @State private var reason: String?

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if #available(iOS 16.0, *) {
                MetalFXExportPickerRow(pendingURL: $pendingURL, showSheet: $showSheet, available: available ?? false)
            } else {
                HStack(spacing: 13) {
                    Image(systemName: "arrow.up.right.square.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.gray)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("离线导出放大版")
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Text("需要 iOS 16 或更高版本")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 3)
                .opacity(0.5)
            }
            if let reason {
                Text(reason)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .onAppear { checkAvailability() }
    }

    private func checkAvailability() {
        if #available(iOS 16.0, *) {
#if canImport(MetalFX) && canImport(Metal)
            if let device = MTLCreateSystemDefaultDevice() {
                let ok = MTLFXSpatialScalerDescriptor.supportsDevice(device)
                available = ok
                reason = ok ? nil : MetalFXExportError.deviceUnsupported.message
            } else {
                available = false
                reason = MetalFXExportError.noMetalDevice.message
            }
#else
            available = false
            reason = MetalFXExportError.unsupportedOS.message
#endif
        } else {
            available = false
            reason = MetalFXExportError.unsupportedOS.message
        }
    }
}

#endif
