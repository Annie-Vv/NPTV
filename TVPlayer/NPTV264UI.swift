import SwiftUI

// 2.6.4 UI：画质增强卡片（MPV）、去广告设置行。
// 影视首页顶部保持 2.6.3 原样（“影视”大标题 + 4 个圆形按钮 + 源条 + 分类 chips + 筛选条，
// 滚动收起照旧），不做“发现 / 直播 / 我的”三字切换。
// 风格沿用 2.6.3 的成熟克制：深色近黑、黑白灰 + 克制暖金强调（Quiet.accent）、细线、留白；
// 不要霓虹、不要弹跳卡通。Liquid Glass 只用在导航栏/按钮/播放器控件，列表行不上玻璃。

extension Notification.Name {
    /// 回顶部：object = Int（当前标签值）；影视页和直播页各自接
    static let nptvScrollToTop = Notification.Name("nptvScrollToTop")
}

// MARK: - 画质增强（MPV 内核，图 2–6）

/// 设置 → 播放内核与解码里的“画质增强”分组（卡片式，图 5–6 的样式，带状态角标）。
/// 只对 MPV 内核生效，其他内核显示“仅 MPV 内核可用”。
/// 所有选项改完下次起播生效，播放中不热切换（MPVEngine.load 里统一应用）。
struct PictureQualitySection: View {
    @EnvironmentObject var store: Store
    @AppStorage(NPTV264Logic.toneMappingKey) private var toneMapping = NPTV264Logic.MPVToneMapping.auto.rawValue
    @AppStorage(NPTV264Logic.hdrEDRKey) private var hdrEDR = false
    @AppStorage(NPTV264Logic.anime4KKey) private var anime4K = false
    @AppStorage(NPTV264Logic.bigBufferKey) private var bigBuffer = false
    @AppStorage(NPTV264Logic.voicePresetKey) private var voicePreset = NPTV264Logic.MPVVoicePreset.off.rawValue

    private var isMPV: Bool { store.kernel == .mpv }
    /// 这台设备是不是 XDR/OLED 屏（近似判断：P3 广色域；脚注里写明）
    private var hdrCapable: Bool {
        UITraitCollection.current.displayGamut == .P3
    }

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
            // HDR 色调映射（图 2–3）：5 档菜单
            Picker(selection: $toneMapping) {
                ForEach(NPTV264Logic.MPVToneMapping.allCases) { m in
                    Text(m.title).tag(m.rawValue)
                }
            } label: {
                SettingRow(L("HDR 色调映射"), "sun.max.fill", .orange,
                           value: (NPTV264Logic.MPVToneMapping(rawValue: toneMapping) ?? .auto).title)
            }
            .disabled(!isMPV)
            // HDR10 原生 EDR 输出（实验，图 2）：默认关，只在 P3 屏上显示
            if hdrCapable {
                Toggle(isOn: $hdrEDR) {
                    SettingRow(L("HDR10 原生 EDR 输出（实验）"), "tv.fill", .red,
                               value: hdrEDR ? L("已开启") : L("已关闭"))
                }
                .disabled(!isMPV)
            }
            // Anime4K 轻量化超分 + 大缓冲：卡片式（图 5–6）
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                PQCard(icon: "wand.and.stars", tint: .indigo, title: L("Anime4K 超分"),
                       sub: L("低功耗动漫线条锐化"), on: anime4K) { anime4K.toggle() }
                .disabled(!isMPV)
                if NPTV264Logic.bigBufferAvailable() {
                    PQCard(icon: "memorychip", tint: .teal, title: L("256MB 大缓冲"),
                           sub: L("高码率 4K 防卡顿预读"), on: bigBuffer) { bigBuffer.toggle() }
                    .disabled(!isMPV)
                }
            }
            .padding(.vertical, 4)
            if !NPTV264Logic.bigBufferAvailable() {
                Text(L("大缓冲需要 6GB 以上内存，这台设备不显示。"))
                    .font(.caption).foregroundColor(.secondary)
            }
            // 人声增强预设（图 4）：4 档菜单
            Picker(selection: $voicePreset) {
                ForEach(NPTV264Logic.MPVVoicePreset.allCases) { p in
                    Text(p.title).tag(p.rawValue)
                }
            } label: {
                SettingRow(L("人声增强预设"), "waveform", .blue,
                           value: (NPTV264Logic.MPVVoicePreset(rawValue: voicePreset) ?? .off).title)
            }
            .disabled(!isMPV)
        } header: { Text(L("画质增强（MPV）")) } footer: {
            Text(L("改完下次起播生效，播放中不热切换。HDR 色调映射按 mpv 官方选项设置；HDR10 原生 EDR 是实验功能，只告诉 mpv 目标屏是 PQ + BT.2020、让 HDR 内容直通，iPhone 是否真的输出 EDR 取决于 libmpv 层，需要真机验证。Anime4K 着色器来自 bloc97/Anime4K（MIT 许可，轻量 S 档），加载失败时不影响播放。人声增强开时，2.6.2 的音量均衡不再叠加。"))
        }
    }
}

/// 画质卡片（图 5–6）：彩色图标块 + 标题 + 一行说明 + 右上角“已开启/已关闭”角标，轻点切换
private struct PQCard: View {
    var icon: String
    var tint: Color
    var title: String
    var sub: String
    var on: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint))
                    Spacer()
                    Text(on ? L("已开启") : L("已关闭"))
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(on ? Quiet.accent : .secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundColor(.primary)
                    Text(sub).font(.caption).foregroundColor(.secondary).lineLimit(2)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(on ? Quiet.accent.opacity(0.5) : Color.primary.opacity(0.08), lineWidth: 0.5))
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - 去广告（设置页行 + 说明页）

/// 设置 → 影视里的“去广告”行：显示最近一次剥离结果（段数/秒数/来源站），点进去看说明
struct AdStripRow: View {
    @State private var last = VODAdStripLast.load()

    var body: some View {
        NavigationLink { AdStripInfoView() } label: {
            SettingRow(L("去广告"), "shield.lefthalf.filled", .green,
                       value: last?.summary ?? L("暂无记录"))
        }
        .onAppear { last = VODAdStripLast.load() }
    }
}

/// 去广告说明页：最近一次结果 + 能去什么 / 去不掉什么（说实话，不骗用户）
struct AdStripInfoView: View {
    @State private var last = VODAdStripLast.load()

    var body: some View {
        Form {
            GlassSection {
                if let l = last {
                    HStack { Text(L("最近一次")); Spacer(); Text(l.summary).foregroundColor(.secondary) }
                    HStack { Text(L("来源站")); Spacer(); Text(l.source).foregroundColor(.secondary) }
                    HStack {
                        Text(L("时间")); Spacer()
                        Text(l.at.formatted(date: .abbreviated, time: .shortened)).foregroundColor(.secondary)
                    }
                } else {
                    Text(L("还没有剥离过插播广告。播带插播广告的片子时，这里会显示剥离了几段、共几秒、是哪个来源站。"))
                        .font(.subheadline).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: { Text(L("最近一次剥离")) } footer: {
                Text(L("数字来自播放列表实测：无缝删片段的记“已从列表删除 N 段共 X 秒”，播到时跳过的记跳过的那一段。"))
            }
            GlassSection {
                Text(L("能剥离的：单独插播的广告片段（片头赞助段、片中插播、片尾广告）。播放前先读一遍播放列表，认出来就把广告片段从列表里删掉再播，前后直接衔接；删不掉的（独立音轨、AetherEngine）播到时跳过。"))
                    .font(.subheadline).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: { Text(L("能去掉的")) }
            GlassSection {
                Text(L("去不掉的：烧在正片画面里的字和角标（比如某些源片头画面上压着的“某某.com 赞助发布”、画面右下角的网址角标）。那是画在视频帧里的，不是独立的片段，删片段去不掉；也不能用黑块盖住或模糊掉——会挡住原画面，NPTV 不裁切、不遮挡画面。"))
                    .font(.subheadline).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: { Text(L("去不掉的（说实话）")) } footer: {
                Text(L("比如豪华资源《第二个信号》第 1 集：片头 00:08–00:13 的“本片由 02953.com 赞助发布”是压在正片画面上的，不是独立插播片段，所以剥离不掉，只能等它自己过去。"))
            }
        }
        .modifier(ClearList())
        .background(AppBackground())
        .navigationTitle(L("去广告"))
        .onAppear { last = VODAdStripLast.load() }
    }
}
