import SwiftUI

// Local replacement for the metneo/LiquidGlass package (its Swift 6.3 tools
// version breaks Xcode 26.3 builders). iOS 26+: native Liquid Glass;
// older iOS: frosted material with a light rim.
enum GlassShape {
    case capsule
    case circle
    case roundedRect(cornerRadius: CGFloat)
}

enum GlassVersion { case v27 }

struct GlassModifier: ViewModifier {
    let shape: GlassShape
    let opacity: Double

    func body(content: Content) -> some View {
        switch shape {
        case .capsule: apply(content, Capsule())
        case .circle: apply(content, Circle())
        case .roundedRect(let r): apply(content, RoundedRectangle(cornerRadius: r, style: .continuous))
        }
    }

    @ViewBuilder
    private func apply<S: Shape>(_ content: Content, _ s: S) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: s)
        } else {
            content
                .background(s.fill(.ultraThinMaterial))
                .overlay(s.stroke(Color.white.opacity(0.18 + opacity * 0.2), lineWidth: 0.8))
        }
    }
}

extension View {
    func liquidGlass(shape: GlassShape, opacity: Double = 0.5) -> some View {
        modifier(GlassModifier(shape: shape, opacity: opacity))
    }
    func liquidGlassVersion(_ v: GlassVersion) -> some View { self }
}
