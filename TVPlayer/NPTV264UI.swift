import SwiftUI

// 2.6.4 UI：画质增强（MPV）和去广告设置行已在 2.6.5 全部移除。
// 影视首页顶部保持 2.6.3 原样（“影视”大标题 + 4 个圆形按钮 + 源条 + 分类 chips + 筛选条，
// 滚动收起照旧），不做“发现 / 直播 / 我的”三字切换。
// 2.6.6：只加回超分选择（FSR 1.0 / Anime4K A·B·C），HDR 色调映射 / EDR / 大缓冲 / 人声增强不恢复。

extension Notification.Name {
    /// 回顶部：object = Int（当前标签值）；影视页和直播页各自接
    static let nptvScrollToTop = Notification.Name("nptvScrollToTop")
}

// MARK: - 超分（2.6.6，MPV 专用）

/// 超分选择（设置 → 播放内核与解码 → 超分）：FSR 1.0 / Anime4K A·B·C 三档 / 关闭。
/// FSR 和 Anime4K 互斥：一个 Picker 值只对应一份着色器表，选一个自动关掉另一个。
/// Anime4K 只适合动漫 / 动画，真人实拍用它反而更差——选中 Anime4K 档时直接在下面写明。
struct UpscalerSection: View {
    @EnvironmentObject var store: Store
    @AppStorage(NPTV264Logic.upscalerKey) private var upscaler = NPTV264Logic.Upscaler.off.rawValue
    @AppStorage(NPTV264Logic.fsrSharpnessKey) private var fsrSharpness = NPTV264Logic.fsrSharpnessDefault

    private var isMPV: Bool { store.kernel == .mpv }
    private var selected: NPTV264Logic.Upscaler { NPTV264Logic.Upscaler(rawValue: upscaler) ?? .off }

    var body: some View {
        GlassSection {
            if !isMPV {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
                    Text(L("仅 MPV 内核可用，当前是 \(store.kernel.title) 内核。切到 MPV 内核后这些选项才生效。"))
                        .font(.subheadline).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
            Picker(selection: $upscaler) {
                ForEach(NPTV264Logic.Upscaler.allCases) { u in
                    Text(u.title).tag(u.rawValue)
                }
            } label: {
                SettingRow(L("超分"), "wand.and.stars", .indigo, value: selected.title)
            }
            .disabled(!isMPV)
            if selected == .fsr {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L("锐化")).font(.subheadline)
                        Spacer()
                        Text(String(format: "%.2f", fsrSharpness))
                            .font(.subheadline).foregroundColor(.secondary)
                    }
                    Slider(value: $fsrSharpness, in: 0...2, step: 0.05)
                        .disabled(!isMPV)
                    Text(L("0.00 最锐利，2.00 最柔和，默认 0.20。"))
                        .font(.caption).foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            }
            if selected.isAnime4K {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle").foregroundColor(.orange)
                    Text(L("Anime4K 只适合动漫 / 动画：真人实拍用它线条会发硬、反而更差。看真人请选 FSR 1.0 或关闭。"))
                        .font(.subheadline).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
        } header: { Text(L("超分（MPV）")) } footer: {
            Text(L("改完下次起播生效，播放中不热切换。FSR 和 Anime4K 只能二选一，选一个会自动关掉另一个。没选超分时用 MPV 内置缩放（ewa_lanczossharp / ewa_lanczos / mitchell + sigmoid-upscaling）。FSR 1.0 来自 AMD（MIT），Anime4K 来自 bloc97（MIT），版权见关于页。"))
        }
    }
}
