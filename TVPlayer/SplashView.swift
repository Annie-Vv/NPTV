import SwiftUI
import UIKit

/// 启动动画：液态玻璃泡泡升起折射标题 → 收缩成球露出图标 → 彩色泡泡喷涌。
/// 约 2.1 秒，触感与画面卡点同步，播完自动消失进首页。
struct SplashView: View {
    @Binding var showing: Bool
    @State private var bubbleY: CGFloat = 900        // 大泡泡纵向偏移
    @State private var bubbleScale: CGFloat = 1
    @State private var iconOpacity: Double = 0
    @State private var burst = false
    @State private var fadeOut = false

    private let bubbles: [(x: CGFloat, size: CGFloat, delay: Double, color: Color)] = [
        (-140, 54, 0.00, .red), (-90, 38, 0.06, .orange), (-45, 66, 0.03, .purple),
        (0, 44, 0.10, .pink), (50, 72, 0.02, .blue), (100, 40, 0.08, .teal),
        (145, 58, 0.05, .indigo), (-115, 30, 0.14, .yellow), (125, 32, 0.12, .green),
        (-20, 34, 0.16, .cyan), (75, 28, 0.18, .mint),
    ]

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.99, green: 0.95, blue: 0.96),
                                    Color(red: 0.94, green: 0.93, blue: 0.99)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                Text("NPTV")
                    .font(.system(size: 54, weight: .bold, design: .rounded))
                    .foregroundColor(.black)
                Text(L("直播 · 影视点播播放器"))
                    .font(.subheadline)
                    .foregroundColor(.black.opacity(0.55))
            }
            .offset(y: -60)

            // 彩色小泡泡（喷涌）
            ForEach(Array(bubbles.enumerated()), id: \.offset) { _, b in
                Circle()
                    .fill(LinearGradient(colors: [b.color.opacity(0.85), b.color.opacity(0.45)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Image(systemName: "play.fill")
                        .font(.system(size: b.size * 0.32))
                        .foregroundColor(.white.opacity(0.9)))
                    .overlay(Circle().stroke(Color.white.opacity(0.5), lineWidth: 1))
                    .frame(width: b.size, height: b.size)
                    .offset(x: b.x, y: burst ? -520 : 40)
                    .opacity(burst ? 1 : 0)
                    .animation(.easeOut(duration: 0.85).delay(b.delay), value: burst)
            }

            // 大液态玻璃泡泡
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.08))
                Circle()
                    .stroke(AngularGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red],
                                            center: .center), lineWidth: 3)
                    .opacity(0.75)
                Circle()
                    .stroke(Color.white.opacity(0.65), lineWidth: 1.5)
                    .padding(5)
                Ellipse()
                    .fill(Color.white.opacity(0.55))
                    .frame(width: 90, height: 34)
                    .rotationEffect(.degrees(-28))
                    .offset(x: -95, y: -120)
                    .blur(radius: 6)
                // 图标（收缩成球后浮现）
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.08, green: 0.05, blue: 0.18),
                                                  Color(red: 0.16, green: 0.08, blue: 0.32)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 104, height: 104)
                    .overlay(
                        Image(systemName: "play.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(LinearGradient(colors: [.red, .purple],
                                                            startPoint: .leading, endPoint: .trailing))
                    )
                    .opacity(iconOpacity)
            }
            .frame(width: 340, height: 340)
            .scaleEffect(bubbleScale)
            .offset(y: bubbleY)
            .shadow(color: .purple.opacity(0.18), radius: 24, y: 12)
        }
        .opacity(fadeOut ? 0 : 1)
        .ignoresSafeArea()
        .onAppear { play() }
    }

    private func play() {
        let soft = UIImpactFeedbackGenerator(style: .soft)
        let light = UIImpactFeedbackGenerator(style: .light)
        let rigid = UIImpactFeedbackGenerator(style: .rigid)
        let notify = UINotificationFeedbackGenerator()
        [soft, light, rigid].forEach { $0.prepare() }
        notify.prepare()

        // 0.15s 泡泡升起，柔震跟随
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { soft.impactOccurred(intensity: 0.7) }
        withAnimation(.spring(response: 0.85, dampingFraction: 0.82).delay(0.1)) {
            bubbleY = 40
        }
        // 1.0s 收缩成球，轻震
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            light.impactOccurred()
            withAnimation(.spring(response: 0.45, dampingFraction: 0.7)) {
                bubbleScale = 0.42
                bubbleY = -60
                iconOpacity = 1
            }
        }
        // 1.3s 彩色泡泡喷涌，连续小震点
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
            burst = true
            for i in 0..<3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.14) {
                    rigid.impactOccurred(intensity: 0.55)
                }
            }
        }
        // 1.85s 成功感震动，淡出进首页
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.85) {
            notify.notificationOccurred(.success)
            withAnimation(.easeOut(duration: 0.35)) { fadeOut = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.25) { showing = false }
    }
}
