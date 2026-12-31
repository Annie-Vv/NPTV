import SwiftUI
import UIKit
import AVFoundation
import Photos
import ImageIO
import UniformTypeIdentifiers
import CoreImage

// 2.6.0：截图与 GIF 片段。
// 各内核取帧方式不同（PlayerController / VODPlayer 的 grabFrame 按内核分派）：
//   VLC：saveVideoSnapshot 写临时文件（画中画交画面模式下直接用最近一帧）；MPV：screenshot-to-file；
//   KSPlayer / AetherEngine：内核自带 snapshot；系统内核：临时挂 AVPlayerItemVideoOutput 取一帧，用完马上移除。
// GIF：点「录 GIF」后往后录 N 秒（约 10 帧/秒、宽 720），不常驻缓冲，不录时零开销。
// 2.6.6：取帧的轮询 / 解码 / 缩放都在后台队列，只在完成时回主线程回调，录 GIF 不卡播放。
//   VLC（tap 交画面开时）与系统内核直接用内存像素缓冲，不走截图文件；
//   MPV 没有像素缓冲接口，仍走截图文件，但解码已移出主线程（JPG/PNG 选扩展名的分支在
//   PlayerController / VODPlayer 的 grabFrame 里，不在本文件，见 CaptureGIFLogic.frameFileExtension）。

// MARK: - GIF 纯逻辑（只用 Foundation；Linux 单元测试 v266capture/run.sh 按标记截取本段编译）
// TEST-SLICE-BEGIN
/// GIF 录制的纯逻辑：帧率 / 帧宽常量、诚实帧率换算、GIF 帧文件格式选择。
/// 不依赖 UIKit，所以 Linux 测试可以直接编译本段；CaptureSession 引用这里的常量，改一处两边一起变。
enum CaptureGIFLogic {
    /// GIF 每秒帧数（2.6.6：6 → 10）
    static let gifFPS = 10.0
    /// GIF 帧宽（2.6.6：360 → 720）
    static let gifWidth = 720.0

    /// 录 N 秒要抓的总帧数
    static func frameCount(seconds: Double, fps: Double) -> Int {
        max(Int(seconds * fps), 0)
    }

    /// 诚实帧率：实际帧数 / 实际用时（用时下限 0.5 秒防抖），下限 1，上限 cap。
    /// 不虚报：录不满目标帧率时写的是真实帧率，不是设定值。
    static func fps(frameCount: Int, elapsed: Double, cap: Double) -> Double {
        min(max(Double(frameCount) / max(elapsed, 0.5), 1), cap)
    }

    /// GIF 帧的文件格式：GIF 帧一律 PNG（JPG 有损压缩会让色块边缘发脏）；
    /// 非 GIF 截图保持老规则（要缩放时 JPG、原尺寸 PNG）。
    /// 注意：选扩展名的分支已由 PlayerController / VODPlayer 的 grabFrame 调用本函数；
    /// MPV 的 GIF 帧经此走 PNG。
    static func frameFileExtension(isGIF: Bool, maxWidth: Double) -> String {
        if isGIF { return "png" }
        return maxWidth > 0 ? "jpg" : "png"
    }
}
// TEST-SLICE-END

/// 图片像素尺寸（优先用 cgImage 的真实像素，拿不到时退回 size 点数）。
/// 只记录、不放大：框架返回低于原生尺寸的帧时，日志里能直接看到，不做上采样掩盖。
private func capturePixelSize(_ img: UIImage) -> String {
    if let cg = img.cgImage { return "\(cg.width)×\(cg.height)" }
    return "\(Int(img.size.width))×\(Int(img.size.height))"
}

/// 截图日志：CaptureSession 直播 / 影视共用，分不清在哪边，两边日志各记一行，
/// 用户无论打开哪个日志页都能看到取到的实际尺寸。
private func captureLog(_ text: String) {
    LiveLog.i("截图", text)
    VODLog.i("截图", text)
}

enum FrameGrabber {
    private static let ci = CIContext(options: nil)

    /// CVPixelBuffer → UIImage，保持原比例，宽度不超过 maxWidth（0 = 原尺寸）
    static func image(_ pb: CVPixelBuffer, maxWidth: CGFloat) -> UIImage? {
        var img = CIImage(cvPixelBuffer: pb)
        let w = img.extent.width
        guard w > 0, img.extent.height > 0 else { return nil }
        if maxWidth > 0, w > maxWidth {
            let s = maxWidth / w
            img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        guard let cg = ci.createCGImage(img, from: img.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// CVPixelBuffer → UIImage（后台解码版）：解码 + 缩放在后台队列，只回主线程回调。
    /// 供 grabFrame 的内存取帧路径（VLC tap / 系统输出）使用，避免逐帧 CI 解码卡主线程。
    /// 注意：PlayerController / VODPlayer 的 grabFrame 目前仍同步调用 image(pb:)，
    /// 改成 imageAsync 需改那两个文件，本文件只提供这个入口。
    static func imageAsync(_ pb: CVPixelBuffer, maxWidth: CGFloat, _ done: @escaping (UIImage?) -> Void) {
        Task.detached(priority: .userInitiated) {
            let img = image(pb, maxWidth: maxWidth)
            await MainActor.run { done(img) }
        }
    }

    static func scaled(_ img: UIImage, maxWidth: CGFloat) -> UIImage {
        guard maxWidth > 0, img.size.width > maxWidth else { return img }
        let s = maxWidth / img.size.width
        let size = CGSize(width: (img.size.width * s).rounded(), height: (img.size.height * s).rounded())
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// 等内核把截图写进文件（最多 timeout 秒），读出来后删掉临时文件。
    /// 2.6.6：轮询 + 文件解码 + 缩放都在后台队列做，只在完成时回主线程回调，录 GIF 时播放不卡。
    static func waitFile(_ path: String, timeout: Double = 1.6, maxWidth: CGFloat, _ done: @escaping (UIImage?) -> Void) {
        Task.detached(priority: .userInitiated) {
            var waited = 0.0
            var lastSize = -1
            while waited < timeout {
                try? await Task.sleep(nanoseconds: 80_000_000)
                waited += 0.08
                let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? nil
                if let s = size, s > 0 {
                    if s == lastSize { break }   // 大小两次一样 = 写完了
                    lastSize = s
                }
            }
            let img = UIImage(contentsOfFile: path).map { scaled($0, maxWidth: maxWidth) }
            try? FileManager.default.removeItem(atPath: path)
            await MainActor.run { done(img) }
        }
    }

    static func tempPath(_ ext: String) -> String {
        NSTemporaryDirectory() + "grab-\(UUID().uuidString).\(ext)"
    }

    /// 系统内核：临时挂一个视频输出取当前帧（直接取像素缓冲，不走截图文件）。
    /// 2.6.6：轮询 + 像素缓冲解码在后台队列做，只回主线程移除输出并回调。
    static func grabAV(_ player: AVPlayer?, maxWidth: CGFloat, _ done: @escaping (UIImage?) -> Void) {
        guard let item = player?.currentItem else { done(nil); return }
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(out)
        Task.detached(priority: .userInitiated) {
            var img: UIImage?
            for _ in 0..<12 {
                let t = item.currentTime()
                if out.hasNewPixelBuffer(forItemTime: t), let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                    img = image(pb, maxWidth: maxWidth)
                    break
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            let final = img
            await MainActor.run {
                item.remove(out)
                done(final)
            }
        }
    }
}

// MARK: - GIF / 保存

enum CaptureIO {
    static func writeGIF(_ frames: [UIImage], fps: Double) -> URL? {
        guard !frames.isEmpty else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("NPTV-\(Int(Date().timeIntervalSince1970)).gif")
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil) else { return nil }
        CGImageDestinationSetProperties(dst, [kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFLoopCount as String: 0]] as CFDictionary)
        let delay = 1.0 / max(fps, 1)
        let props = [kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFDelayTime as String: delay,
                                                               kCGImagePropertyGIFUnclampedDelayTime as String: delay]] as CFDictionary
        for f in frames { if let cg = f.cgImage { CGImageDestinationAddImage(dst, cg, props) } }
        return CGImageDestinationFinalize(dst) ? url : nil
    }

    static func writePNG(_ img: UIImage) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("NPTV-\(Int(Date().timeIntervalSince1970)).png")
        guard let d = img.pngData() else { return nil }
        do { try d.write(to: url, options: .atomic); return url } catch { return nil }
    }

    /// 存到相册（只要“添加照片”权限）；GIF 按文件存，相册里能动
    static func saveToPhotos(image: UIImage?, gif: URL?, _ done: @escaping (String) -> Void) {
        let save = {
            PHPhotoLibrary.shared().performChanges({
                if let g = gif {
                    let req = PHAssetCreationRequest.forAsset()
                    req.addResource(with: .photo, fileURL: g, options: nil)
                } else if let i = image {
                    PHAssetChangeRequest.creationRequestForAsset(from: i)
                }
            }) { ok, _ in
                DispatchQueue.main.async { done(ok ? L("已保存到相册") : L("保存失败")) }
            }
        }
        let st = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch st {
        case .authorized, .limited: save()
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { s in
                if s == .authorized || s == .limited { save() }
                else { DispatchQueue.main.async { done(L("没有相册权限，请到「设置 › NPTV › 照片」允许添加")) } }
            }
        default: done(L("没有相册权限，请到「设置 › NPTV › 照片」允许添加"))
        }
    }
}

// MARK: - 录制状态

/// 截图 / 录 GIF 的状态（直播和影视各一个）
@MainActor
final class CaptureSession: ObservableObject {
    struct Result: Identifiable {
        let id = UUID()
        let image: UIImage
        let gif: URL?
    }

    @Published var result: Result?
    @Published private(set) var recording = false
    @Published private(set) var progress: Double = 0
    @Published var message: String?

    static let gifFPS = CaptureGIFLogic.gifFPS
    static let gifWidth: CGFloat = CGFloat(CaptureGIFLogic.gifWidth)

    private var task: Task<Void, Never>?

    /// grab：按当前内核取一帧（取不到回调 nil）；unsupported：这个内核取不到帧时的说明
    func snapshot(grab: @escaping (CGFloat, @escaping (UIImage?) -> Void) -> Void, unsupported: String?) {
        if let u = unsupported { message = u; return }
        grab(0) { [weak self] img in
            guard let self else { return }
            if let img {
                captureLog("截图 \(capturePixelSize(img))")
                self.result = Result(image: img, gif: nil)
            }
            else { self.message = L("截图失败：这个内核暂时取不到画面，换个内核再试") }
        }
    }

    func recordGIF(seconds: Double, grab: @escaping (CGFloat, @escaping (UIImage?) -> Void) -> Void, unsupported: String?) {
        if let u = unsupported { message = u; return }
        guard !recording else { stopGIF(); return }
        recording = true
        progress = 0
        task = Task { [weak self] in
            let began = Date()
            var frames: [UIImage] = []
            let total = CaptureGIFLogic.frameCount(seconds: seconds, fps: Self.gifFPS)
            let interval = UInt64(1_000_000_000 / Self.gifFPS)
            for i in 0..<total {
                guard let self, !Task.isCancelled else { break }
                let start = DispatchTime.now().uptimeNanoseconds
                let img: UIImage? = await withCheckedContinuation { c in
                    grab(Self.gifWidth) { c.resume(returning: $0) }
                }
                if let img { frames.append(img) }
                self.progress = Double(i + 1) / Double(total)
                let spent = DispatchTime.now().uptimeNanoseconds - start
                if spent < interval { try? await Task.sleep(nanoseconds: interval - spent) }
            }
            guard let self else { return }
            self.recording = false
            self.task = nil
            guard frames.count >= 2 else {
                self.message = L("没录到画面：这个内核暂时取不到连续画面，换个内核再试")
                return
            }
            // 诚实帧率：实际帧数 / 实际用时，不虚报（见 CaptureGIFLogic.fps）
            let fps = CaptureGIFLogic.fps(frameCount: frames.count, elapsed: Date().timeIntervalSince(began), cap: Self.gifFPS)
            // 统一尺寸（中途分辨率变化时按第一帧）+ 写 GIF 都在后台做，主线程只收结果
            let (url, mid) = await Task.detached(priority: .userInitiated) { () -> (URL?, UIImage?) in
                let size = frames[0].size
                let fixed = frames.map { $0.size == size ? $0 : FrameGrabber.scaled($0, maxWidth: size.width) }
                return (CaptureIO.writeGIF(fixed, fps: fps), fixed[fixed.count / 2])
            }.value
            if let url, let mid = mid {
                captureLog("GIF \(capturePixelSize(mid)) · \(frames.count) 帧 · \(String(format: "%.1f", fps)) fps")
                self.result = Result(image: mid, gif: url)
            }
            else { self.message = L("生成 GIF 失败") }
        }
    }

    func stopGIF() {
        // 提前结束：用已经录到的帧生成
        task?.cancel()
        task = nil
        recording = false
    }
}

// MARK: - 结果页

struct CaptureResultSheet: View {
    let result: CaptureSession.Result
    @Environment(\.dismiss) private var dismiss
    @State private var note: String?
    @State private var gifFrames: [UIImage] = []

    init(result: CaptureSession.Result) { self.result = result }

    var body: some View {
        NavigationView {
            VStack(spacing: 18) {
                Group {
                    if result.gif != nil, !gifFrames.isEmpty {
                        AnimatedFrames(frames: gifFrames, fps: CaptureSession.gifFPS)
                    } else {
                        Image(uiImage: result.image).resizable().scaledToFit()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: 360)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
                Text(result.gif != nil ? LF("GIF · %@ 帧", "\(gifFrames.count)")
                                       : "\(Int(result.image.size.width))×\(Int(result.image.size.height))")
                    .font(.caption).foregroundColor(.secondary)
                HStack(spacing: 14) {
                    Button {
                        CaptureIO.saveToPhotos(image: result.gif == nil ? result.image : nil, gif: result.gif) { note = $0 }
                    } label: {
                        Label(L("存到相册"), systemImage: "square.and.arrow.down")
                            .font(.body.weight(.semibold)).padding(.horizontal, 18).padding(.vertical, 10)
                    }
                    .glassStyleButton(shape: .capsule, prominent: true, tint: PlayerTheme.current.color)
                    Button {
                        if let g = result.gif { SharePresenter.share([g]) }
                        else if let u = CaptureIO.writePNG(result.image) { SharePresenter.share([u]) }
                    } label: {
                        Label(L("分享"), systemImage: "square.and.arrow.up")
                            .font(.body.weight(.semibold)).padding(.horizontal, 18).padding(.vertical, 10)
                    }
                    .glassStyleButton(shape: .capsule, prominent: false)
                }
                if let n = note { Text(n).font(.footnote).foregroundColor(.secondary) }
                Spacer()
            }
            .padding(.top, 20)
            .navigationTitle(result.gif != nil ? L("GIF 片段") : L("截图"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("完成")) { dismiss() } } }
            .onAppear {
                captureLog("结果页\(result.gif != nil ? " GIF 中帧" : "截图") \(capturePixelSize(result.image))")
            }
            .task {
                guard let g = result.gif else { return }
                let frames = await Task.detached(priority: .userInitiated) { () -> [UIImage] in
                    guard let src = CGImageSourceCreateWithURL(g as CFURL, nil) else { return [] }
                    return (0..<CGImageSourceGetCount(src)).compactMap { i in CGImageSourceCreateImageAtIndex(src, i, nil).map { UIImage(cgImage: $0) } }
                }.value
                gifFrames = frames
            }
        }
        .navigationViewStyle(.stack)
    }
}

/// 预览 GIF（逐帧播放）
struct AnimatedFrames: View {
    let frames: [UIImage]
    let fps: Double
    init(frames: [UIImage], fps: Double) { self.frames = frames; self.fps = fps }
    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1.0 / max(fps, 1))) { ctx in
            let i = Int(ctx.date.timeIntervalSinceReferenceDate * fps) % max(frames.count, 1)
            Image(uiImage: frames[i]).resizable().scaledToFit()
        }
    }
}

/// 录 GIF 时画面上的小进度条（点一下提前结束）
struct CaptureRecordingBadge: View {
    @ObservedObject var session: CaptureSession
    init(session: CaptureSession) { self.session = session }
    var body: some View {
        if session.recording {
            Button { session.stopGIF() } label: {
                HStack(spacing: 8) {
                    Circle().fill(Color.red).frame(width: 9, height: 9)
                    Text(L("录制 GIF")).font(.caption.weight(.semibold))
                    ProgressView(value: session.progress).tint(.white).frame(width: 70)
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12).padding(.vertical, 7)
            }
            .glassStyleButton(shape: .capsule, prominent: false)
        }
    }
}
