import SwiftUI
import UIKit
import AVFoundation
import PhotosUI
import CoreImage

// 2.6.0：扫码导入。相机扫二维码（AVCaptureMetadataOutput）或从相册图片识别（CIDetector），
// 只在打开扫码页时开相机，关掉立即停，不常驻。识别到的文字交给调用方（QRPayload.classify 判断类型）。

struct QRScanSheet: View {
    let title: String
    let onResult: (String) -> Void
    init(title: String, onResult: @escaping (String) -> Void) { self.title = title; self.onResult = onResult }
    @Environment(\.dismiss) private var dismiss
    @State private var denied = false
    @State private var picking = false
    @State private var message: String?
    @State private var done = false
    @State private var torch = false

    var body: some View {
        NavigationView {
            ZStack {
                Color.black.ignoresSafeArea()
                if denied {
                    VStack(spacing: 12) {
                        Image(systemName: "camera.fill").font(.system(size: 36)).foregroundColor(.white.opacity(0.7))
                        Text(L("没有相机权限")).font(.headline).foregroundColor(.white)
                        Text(L("到「设置 › NPTV」打开相机，或从相册选二维码图片。")).font(.footnote).foregroundColor(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                        Button(L("打开设置")) {
                            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(30)
                } else {
                    QRCameraView(torch: torch) { s in found(s) }
                        .ignoresSafeArea()
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.white.opacity(0.85), lineWidth: 3)
                        .frame(width: 240, height: 240)
                        .allowsHitTesting(false)
                }
                VStack {
                    Spacer()
                    if let m = message {
                        Text(m).font(.footnote).foregroundColor(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Capsule().fill(Color.black.opacity(0.6)))
                    }
                    HStack(spacing: 16) {
                        Button { picking = true } label: {
                            Label(L("从相册识别"), systemImage: "photo.on.rectangle")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16).padding(.vertical, 10)
                        }
                        .glassStyleButton(shape: .capsule, prominent: false, tint: .white)
                        if !denied {
                            Button { torch.toggle() } label: {
                                Image(systemName: torch ? "flashlight.on.fill" : "flashlight.off.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(10)
                            }
                            .glassStyleButton(shape: .circle, prominent: false, tint: .white)
                        }
                    }
                    .padding(.bottom, 30)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消")) { dismiss() } }
            }
            .sheet(isPresented: $picking) {
                QRPhotoPicker { img in
                    picking = false
                    guard let img else { return }
                    if let s = QRDecode.decode(img) { found(s) } else { message = L("这张图片里没有找到二维码") }
                }
            }
            .onAppear {
                switch AVCaptureDevice.authorizationStatus(for: .video) {
                case .denied, .restricted: denied = true
                case .notDetermined:
                    AVCaptureDevice.requestAccess(for: .video) { ok in
                        DispatchQueue.main.async { denied = !ok }
                    }
                default: break
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func found(_ s: String) {
        guard !done else { return }
        done = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onResult(s)
        dismiss()
    }
}

enum QRDecode {
    /// 识别图片里的二维码（多个时取第一个）
    static func decode(_ image: UIImage) -> String? {
        guard let ci = image.ciImage ?? image.cgImage.map({ CIImage(cgImage: $0) }) else { return nil }
        let det = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let feats = det?.features(in: ci) ?? []
        for f in feats {
            if let q = f as? CIQRCodeFeature, let s = q.messageString, !s.isEmpty { return s }
        }
        return nil
    }
}

/// 相册选图（PHPicker 不需要相册读取权限）
struct QRPhotoPicker: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var cfg = PHPickerConfiguration()
        cfg.filter = .images
        cfg.selectionLimit = 1
        let vc = PHPickerViewController(configuration: cfg)
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(done) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let done: (UIImage?) -> Void
        init(_ d: @escaping (UIImage?) -> Void) { done = d }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let p = results.first?.itemProvider, p.canLoadObject(ofClass: UIImage.self) else { done(nil); return }
            p.loadObject(ofClass: UIImage.self) { obj, _ in
                let img = obj as? UIImage
                DispatchQueue.main.async { self.done(img) }
            }
        }
    }
}

/// 相机取景 + 二维码识别
struct QRCameraView: UIViewRepresentable {
    var torch: Bool
    let onCode: (String) -> Void

    func makeUIView(context: Context) -> QRPreviewView {
        let v = QRPreviewView()
        v.onCode = onCode
        v.start()
        return v
    }
    func updateUIView(_ v: QRPreviewView, context: Context) {
        v.onCode = onCode
        v.setTorch(torch)
    }
    static func dismantleUIView(_ v: QRPreviewView, coordinator: ()) { v.stop() }
}

final class QRPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    private let capture = QRCaptureController()
    var onCode: ((String) -> Void)? {
        get { capture.onCode }
        set { capture.onCode = newValue }
    }

    func start() {
        if let l = layer as? AVCaptureVideoPreviewLayer {
            l.videoGravity = .resizeAspectFill
            l.session = capture.session
        }
        capture.start()
    }

    func stop() { capture.stop() }
    func setTorch(_ on: Bool) { capture.setTorch(on) }
}

/// 相机会话（在自己的队列上配置 / 启停，不占主线程）
final class QRCaptureController: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "nptv.qrscan")
    private var device: AVCaptureDevice?
    private var configured = false
    private var fired = false
    /// 在主线程回调
    var onCode: ((String) -> Void)?

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            if !self.configured { self.configure() }
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    func stop() {
        let s = session
        queue.async { if s.isRunning { s.stopRunning() } }
    }

    private func configure() {
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: dev) else { return }
        session.beginConfiguration()
        session.sessionPreset = .high
        if session.canAddInput(input) { session.addInput(input) }
        let out = AVCaptureMetadataOutput()
        if session.canAddOutput(out) {
            session.addOutput(out)
            out.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            if out.availableMetadataObjectTypes.contains(.qr) { out.metadataObjectTypes = [.qr] }
        }
        session.commitConfiguration()
        device = dev
        configured = true
    }

    func setTorch(_ on: Bool) {
        queue.async { [weak self] in
            guard let d = self?.device, d.hasTorch, (try? d.lockForConfiguration()) != nil else { return }
            d.torchMode = on ? .on : .off
            d.unlockForConfiguration()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objs: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !fired, let o = objs.first as? AVMetadataMachineReadableCodeObject, let s = o.stringValue, !s.isEmpty else { return }
        fired = true
        stop()
        onCode?(s)
    }
}
