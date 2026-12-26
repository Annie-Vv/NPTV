import SwiftUI
import UIKit
import Metal
import LiquidGlassKit

// NPTV glass helpers built on the vendored metneo/LiquidGlass library
// (TVPlayer/ThirdParty/LiquidGlass, MIT). The library provides
// `liquidGlass(shape:opacity:)`, `liquidGlassVersion(_:)`, `glassStyleButton(...)`
// and `GlassToggleStyle`: native Liquid Glass on iOS 26+, its own frosted-glass
// renderer (highlight, edge light, shadow) on iOS 15–25.
//
// Everything that needs an iOS 26 symbol is gated twice: `#if compiler(>=6.2)`
// (SDK 26 / Xcode 26) and `#available(iOS 26.0, *)` at run time.

/// Groups neighbouring glass elements so iOS 26 renders them as one glass
/// layer (GlassEffectContainer). Plain content below 26.
struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
#if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
#else
        content
#endif
    }
}

extension View {
    /// Tappable glass (player buttons, chips): iOS 26 interactive Liquid Glass
    /// that reacts to touch; library fallback below 26.
    @ViewBuilder
    func glassControl(_ shape: BackgroundShape = .circle, opacity: CGFloat = 0.5) -> some View {
#if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: shape)
        } else {
            self.trueGlass(shape)
        }
#else
        self.trueGlass(shape)
#endif
    }

    /// Large glass card (settings header, subscription status).
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = 24, opacity: CGFloat = 0.55) -> some View {
        if #available(iOS 26.0, *) {
            self.liquidGlass(shape: .roundedRect(cornerRadius: cornerRadius), opacity: opacity)
        } else {
            self.trueGlass(.roundedRect(cornerRadius: cornerRadius))
        }
    }

    /// Dark glass panel laid over video (landscape channel panel, episode panel).
    /// A light dark tint keeps text readable over bright video.
    @ViewBuilder
    func glassPanel() -> some View {
#if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.background(
                Rectangle().fill(Color.black.opacity(0.2))
                    .glassEffect(.regular.tint(Color.black.opacity(0.45)), in: Rectangle())
                    .environment(\.colorScheme, .dark)
                    .ignoresSafeArea()
            )
        } else {
            self.background(PanelFallback())
        }
#else
        self.background(PanelFallback())
#endif
    }
}

private struct PanelFallback: View {
    var body: some View {
        Rectangle().fill(.ultraThinMaterial)
            .overlay(Rectangle().fill(Color.black.opacity(0.4)))
            .environment(\.colorScheme, .dark)
            .ignoresSafeArea()
    }
}

/// Row background for grouped settings / config lists.
/// Like iOS 26 system Settings (and Apple's HIG: Liquid Glass belongs to the
/// navigation/control layer, not content rows), rows use the standard grouped
/// cell colour. 1.8.8 put per-row glass here and on device it rendered as
/// light-grey slabs with white seams and unreadable text.
struct GlassRowBackground: View {
    var body: some View {
        Color(UIColor.secondarySystemGroupedBackground)
    }
}

/// `Section` whose rows sit on glass. Same trailing-closure syntax as `Section`.
struct GlassSection<Content: View, Header: View, Footer: View>: View {
    let content: Content
    let header: Header
    let footer: Footer

    init(@ViewBuilder content: () -> Content,
         @ViewBuilder header: () -> Header,
         @ViewBuilder footer: () -> Footer) {
        self.content = content()
        self.header = header()
        self.footer = footer()
    }

    var body: some View {
        Section {
            content.listRowBackground(GlassRowBackground())
        } header: {
            header
        } footer: {
            footer
        }
    }
}

extension GlassSection where Footer == EmptyView {
    init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) {
        self.init(content: content, header: header, footer: { EmptyView() })
    }
}

extension GlassSection where Header == EmptyView, Footer == EmptyView {
    init(@ViewBuilder content: () -> Content) {
        self.init(content: content, header: { EmptyView() }, footer: { EmptyView() })
    }
}

extension GlassSection where Header == EmptyView {
    init(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.init(content: content, header: { EmptyView() }, footer: footer)
    }
}

/// Transparent grouped list over the shared app background.
struct GlassForm: ViewModifier {
    func body(content: Content) -> some View {
        content
            .modifier(ClearList())
            .background(AppBackground())
    }
}


/// True refractive liquid glass on iOS < 26 (DnV1eX/LiquidGlassKit, Metal
/// shader + CABackdropLayer background capture). Falls back to the vendored
/// frosted-glass renderer when Metal is unavailable.
extension View {
    @ViewBuilder
    func trueGlass(_ shape: BackgroundShape) -> some View {
        if MTLCreateSystemDefaultDevice() != nil {
            self.background(TrueGlassBackground(shape: shape))
                .clipShape(shape)
        } else {
            self.liquidGlass(shape: shape, opacity: 0.5)
        }
    }
}

private struct TrueGlassBackground: UIViewRepresentable {
    let shape: BackgroundShape

    func makeUIView(context: Context) -> LiquidGlassEffectView {
        let v = LiquidGlassEffectView(effect: LiquidGlassEffect(style: .regular, isNative: false))
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ v: LiquidGlassEffectView, context: Context) {
        switch shape {
        case .circle, .capsule:
            v.layer.cornerRadius = min(v.bounds.width, v.bounds.height) / 2
        case .roundedRect(let r):
            v.layer.cornerRadius = r
        }
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
    }
}
