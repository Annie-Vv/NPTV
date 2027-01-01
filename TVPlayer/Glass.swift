import SwiftUI
import UIKit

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
            self.glassBG(shape)
        }
#else
        self.glassBG(shape)
#endif
    }

    /// Large glass card (settings header, subscription status).
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = 24, opacity: CGFloat = 0.55) -> some View {
        if #available(iOS 26.0, *) {
            self.glassBG(.roundedRect(cornerRadius: cornerRadius))
        } else {
            self.glassBG(.roundedRect(cornerRadius: cornerRadius))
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

/// 多选模式行前的勾选圈（订阅 / 影视源 / 解析接口共用）
struct SelectCircle: View {
    let on: Bool
    var body: some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 20))
            .foregroundColor(on ? .red : .secondary.opacity(0.6))
    }
}

/// 多选操作条：全选 / 取消全选 + 删除所选（带数量）
struct MultiSelectBar: View {
    let total: Int
    let selected: Int
    let onToggleAll: () -> Void
    let onDelete: () -> Void
    var body: some View {
        HStack {
            Button(selected >= total && total > 0 ? L("取消全选") : L("全选")) { onToggleAll() }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
            Spacer()
            Button(role: .destructive) { onDelete() } label: {
                Label(LF("删除所选（%@）", "\(selected)"), systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .disabled(selected == 0)
        }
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


/// Glass background: native Liquid Glass on iOS 26+, plain solid fill below
/// (no simulated glass on older systems — it cost performance and battery).
extension View {
    @ViewBuilder
    func glassBG(_ shape: BackgroundShape) -> some View {
#if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.background(Color.clear.glassEffect(.regular, in: shape))
        } else {
            self.background(shape.fill(Color(UIColor.secondarySystemBackground).opacity(0.85)))
                .clipShape(shape)
        }
#else
        self.background(shape.fill(Color(UIColor.secondarySystemBackground).opacity(0.85)))
            .clipShape(shape)
#endif
    }
}

/// 实际延迟徽标：绿 <800ms / 橙 <2000ms / 红 ≥2000ms；未测「—」，失效「失效」
/// 2.6.8：数字是暖连接等待首字节中位数（不是旧版流水线总耗时），旁边标路标
/// （直连/备用/DoH/中转/网页）；延迟过期（>1 小时）置灰并标“旧”；样本 <3 标“~”表示样本不足
struct SourceLatencyBadge: View {
    let ms: Int?
    var failed = false
    var testing = false
    var route = ""
    var stale = false
    var samples = 0
    var body: some View {
        Group {
            if testing { ProgressView().scaleEffect(0.65).frame(width: 44) }
            else if failed { badge(L("失效"), .red) }
            else if let ms = ms {
                let label = VODProbeCache.routeLabel(route)
                let t = "\(ms) ms" + (label.isEmpty ? "" : " · \(label)") + (samples > 0 && samples < 3 ? " ~" : "") + (stale ? " · 旧" : "")
                badge(t, stale ? .secondary : (ms < 800 ? .green : (ms < 2000 ? .orange : .red)))
            }
            else { badge("—", .secondary) }
        }
    }
    private func badge(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2.weight(.bold).monospacedDigit()).foregroundColor(c)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(c.opacity(0.14)))
            .frame(minWidth: 44)
    }
}
