import SwiftUI
import UIKit
import AVFoundation

/// 启动动画：直接播放设计预览视频（splash.mp4），与设计稿一比一还原。
/// 约 5 秒，触感与画面卡点同步，播完淡出进首页。
struct SplashView: View {
    @Binding var showing: Bool
    @State private var fadeOut = false

    var body: some View {
        SplashPlayer()
            .ignoresSafeArea()
            .background(Color(red: 0.03, green: 0.03, blue: 0.09).ignoresSafeArea())
            .opacity(fadeOut ? 0 : 1)
            .onAppear { play() }
            // 2.5.0：从小组件 / Siri / nptv:// 链接打开时直接跳过启动动画，马上开播
            .onReceive(DeepLinkCenter.shared.$pending) { url in
                guard url != nil, showing else { return }
                fadeOut = true
                showing = false
            }
    }

    private func play() {
        let soft = UIImpactFeedbackGenerator(style: .medium)
        let light = UIImpactFeedbackGenerator(style: .heavy)
        let rigid = UIImpactFeedbackGenerator(style: .rigid)
        let notify = UINotificationFeedbackGenerator()
        [soft, light, rigid].forEach { $0.prepare() }
        notify.prepare()

        // 泡泡升起：柔震
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { soft.impactOccurred(intensity: 1.0) }
        // 收缩成球露出图标：轻震
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.9) { light.impactOccurred() }
        // 彩色泡泡喷涌：连续小震点
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5 + Double(i) * 0.3) {
                rigid.impactOccurred(intensity: 1.0)
            }
        }
        // 成功感震动 + 淡出
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.6) {
            notify.notificationOccurred(.success)
            withAnimation(.easeOut(duration: 0.3)) { fadeOut = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.3) { showing = false }
    }
}

private struct SplashPlayer: UIViewRepresentable {
    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.backgroundColor = UIColor(red: 0.03, green: 0.03, blue: 0.09, alpha: 1)
        if let url = Bundle.main.url(forResource: "splash", withExtension: "mp4") {
            let player = AVPlayer(url: url)
            player.isMuted = false
            v.playerLayer.player = player
            v.playerLayer.videoGravity = .resizeAspectFill
            player.play()
            context.coordinator.player = player
        }
        return v
    }

    func updateUIView(_ v: PlayerView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator { var player: AVPlayer? }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
