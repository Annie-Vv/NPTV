import Foundation

// 2.6.4 纯逻辑（只用 Foundation，Linux 上有单元测试）：
// - 画面锁按钮的可达性状态机（2.6.3 真机：锁按钮点按被播放区手势层吞掉，锁不上）
// - 导航栏 4 种样式（设置 → 外观，UserDefaults 持久化）
// - MPV 画质选项映射（HDR 色调映射 / 人声增强 / 大缓冲；选项名按 mpv 官方手册核对过）
// - 海报精选详情排版格式化（豆瓣详情字段 → 显示行）
// - 去广告最近一次剥离结果（设置页“去广告”行展示，用户自己验证有没有效果）

enum NPTV264Logic {

    // MARK: 画面锁

    /// 锁按钮什么时候显示：控制层出现、设置里开了锁按钮、没锁上、没有侧栏/选集面板。
    /// 和 PlayerLockButton 的显示条件同一份逻辑，改一处两边一起变。
    static func lockButtonVisible(controls: Bool, lockBtn: Bool, locked: Bool,
                                  panelOpen: Bool, showEpisodes: Bool) -> Bool {
        controls && lockBtn && !locked && !panelOpen && !showEpisodes
    }

    /// 点锁按钮 → 锁上（幂等：已经锁了再点还是锁着，不会误解锁）
    static func lockTap(locked: Bool) -> Bool { true }

    /// 锁住后，播放区的手势/按钮哪些放行：只有解锁按钮（复用 2.6.3 的规则）
    static func lockedActionAllowed(_ a: NPTV263Logic.PlayerAction, locked: Bool) -> Bool {
        NPTV263Logic.allowed(a, locked: locked)
    }

    // MARK: 导航栏样式

    enum NavBarStyle: String, CaseIterable, Identifiable {
        case capsule, standard, autoHide, miniBall
        var id: String { rawValue }
        var title: String {
            switch self {
            case .capsule: return "悬浮胶囊"
            case .standard: return "标准标签栏"
            case .autoHide: return "悬浮胶囊 · 自动隐藏"
            case .miniBall: return "迷你悬浮球"
            }
        }
        var detail: String {
            switch self {
            case .capsule: return "底部悬浮胶囊 + 独立搜索圆钮"
            case .standard: return "系统标签栏，图标 + 文字"
            case .autoHide: return "往下滚动时底栏滑走，往上滑回来；点当前项回顶部"
            case .miniBall: return "只留一个小圆钮，点开弹出四个入口"
            }
        }
    }

    static let navBarStyleKey = "navBarStyle"

    /// 读样式（默认悬浮胶囊；iOS 15 下悬浮样式不可用，调用方回退到标准）
    static func navBarStyle(_ defaults: UserDefaults = .standard) -> NavBarStyle {
        guard let raw = defaults.string(forKey: navBarStyleKey),
              let s = NavBarStyle(rawValue: raw) else { return .capsule }
        return s
    }

    static func setNavBarStyle(_ s: NavBarStyle, _ defaults: UserDefaults = .standard) {
        defaults.set(s.rawValue, forKey: navBarStyleKey)
    }

    /// 自动隐藏：滚动方向决定底栏显隐（down = 往下滚 → 藏；up = 往上滚 → 现）
    static func autoHideVisible(current: Bool, scrollingDown: Bool) -> Bool {
        scrollingDown ? false : true
    }

    // MARK: MPV 画质（选项名按 mpv 官方手册 stable 核对；vo=gpu-next）

    /// HDR 色调映射（图 2–3 的 5 档）。auto 在 gpu-next 下是 spline；
    /// “自动（BT.2390 动态）”按图标注用 bt.2390 + 逐帧算峰值（hdr-compute-peak=yes）。
    enum MPVToneMapping: String, CaseIterable, Identifiable {
        case auto, bt2390, bt2446a, hable, clip
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: return "自动（BT.2390 动态）"
            case .bt2390: return "BT.2390 电影动态映射"
            case .bt2446a: return "BT.2446a 高亮保留"
            case .hable: return "Hable 柔和映射"
            case .clip: return "原生高光直出（Clip）"
            }
        }
        /// (tone-mapping, hdr-compute-peak)。hable 按手册建议开逐帧峰值。
        var mpv: (tone: String, peak: String) {
            switch self {
            case .auto: return ("bt.2390", "yes")
            case .bt2390: return ("bt.2390", "yes")
            case .bt2446a: return ("bt.2446a", "yes")
            case .hable: return ("hable", "yes")
            case .clip: return ("clip", "no")
            }
        }
    }

    static let toneMappingKey = "mpvToneMapping"

    static func toneMapping(_ defaults: UserDefaults = .standard) -> MPVToneMapping {
        guard let raw = defaults.string(forKey: toneMappingKey),
              let m = MPVToneMapping(rawValue: raw) else { return .auto }
        return m
    }

    /// HDR10 原生 EDR 输出（实验）：告诉 mpv 目标屏是 PQ + BT.2020，让 HDR 内容直通不经过色调映射。
    /// 手册原话：mpv 只按指定曲线编码，不会设置 HDMI 标志等信令；iOS 上 ANGLE/Metal 换链是否真的输出 EDR，
    /// 取决于 libmpv 层，真机验证前只能算“实验”。默认关。
    /// 开：target-trc=pq、target-prim=bt.2020、target-peak=auto、hdr-compute-peak=no；
    /// 关：全部恢复默认（target-trc=auto、target-prim=auto、target-peak=auto）。
    static let hdrEDRKey = "mpvHdrEDR"

    static func hdrEDROptions(enabled: Bool) -> [(String, String)] {
        enabled
            ? [("target-trc", "pq"), ("target-prim", "bt.2020"), ("target-peak", "auto"), ("hdr-compute-peak", "no")]
            : [("target-trc", "auto"), ("target-prim", "auto"), ("target-peak", "auto")]
    }

    /// 这台设备是不是 XDR/OLED 屏（近似判断：P3 广色域；LCD 的 iPhone 8 等也是 P3，只能算近似，
    /// 设置页脚注里写明）。真机是 iPhone 15 Pro，一定是。
    static func likelyHDRDisplay(displayGamutP3: Bool) -> Bool { displayGamutP3 }

    /// Anime4K 轻量化超分（MIT，bloc97/Anime4K）：S 档 5 个着色器，
    /// 按 Anime4K 官方 mpv 安装说明的顺序串起来。
    /// 文件在包里 TVPlayer/Resources/Anime4K/，加载不到时 mpv 会报错但继续播（不阻塞）。
    static let anime4KKey = "mpvAnime4K"
    static let anime4KShaders = [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_S.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
    ]

    /// libmpv 高内存大缓冲 256 MiB：只在 6GB+ 内存设备上显示。
    /// 对应 demuxer-max-bytes=256MiB、demuxer-readahead-secs=30；关掉恢复 50MiB/20s（点播默认值）。
    static let bigBufferKey = "mpvBigBuffer"
    static let bigBufferBytes: UInt64 = 6 * 1024 * 1024 * 1024

    static func bigBufferAvailable(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physicalMemory >= bigBufferBytes
    }

    static func bigBufferOptions(enabled: Bool) -> [(String, String)] {
        enabled
            ? [("demuxer-max-bytes", "256MiB"), ("demuxer-readahead-secs", "30")]
            : [("demuxer-max-bytes", "50MiB"), ("demuxer-readahead-secs", "20")]
    }

    /// 人声增强预设。全部用 FFmpeg dynaudnorm（2.6.2 音量均衡已经在用的滤镜，不引新滤镜）：
    /// f=帧长(ms)、g=高斯窗口、m=最大增益。数值都在 FFmpeg dynaudnorm 允许范围内。
    enum MPVVoicePreset: String, CaseIterable, Identifiable {
        case off, light, standard, cinema
        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: return "关闭"
            case .light: return "轻度"
            case .standard: return "标准"
            case .cinema: return "影院人声"
            }
        }
        /// 对应的 af 值（"" = 不设）。影院档增益最大、帧最短，人声最靠前。
        var af: String {
            switch self {
            case .off: return ""
            case .light: return "lavfi=[dynaudnorm=f=250:g=5:m=8]"
            case .standard: return "lavfi=[dynaudnorm=f=250:g=15:m=8]"
            case .cinema: return "lavfi=[dynaudnorm=f=150:g=25:m=12]"
            }
        }
    }

    static let voicePresetKey = "mpvVoicePreset"

    static func voicePreset(_ defaults: UserDefaults = .standard) -> MPVVoicePreset {
        guard let raw = defaults.string(forKey: voicePresetKey),
              let p = MPVVoicePreset(rawValue: raw) else { return .off }
        return p
    }

    /// 音频滤镜联动（2.6.2 音量均衡 和 人声增强不能叠加两次 dynaudnorm）：
    /// 人声增强开了 → 用人声档的滤镜，音量均衡开关不起作用；
    /// 人声增强关了 → 音量均衡开时用原来的 dynaudnorm(f=250:g=15:m=8)，关时不设 af。
    /// 返回最终要设的 af 值。
    static func audioFilter(voice: MPVVoicePreset, normalizeAudio: Bool) -> String {
        if voice != .off { return voice.af }
        return normalizeAudio ? MPVVoicePreset.standard.af : ""
    }

    // MARK: 海报精选详情排版（图 1 全屏大海报的信息行）

    /// 类型 / 地区 / 年份行：图里是“电影 · 西班牙 · 剧情·悬疑·惊悚 · 2026”带小图标。
    /// 豆瓣详情里没有地区字段：用类型（genres）+ 年份；kind 是电影/剧集。
    /// 拿不到详情时返回 nil，该行隐藏，不留空位。
    static func metaLine(kind: String, genres: [String], year: String) -> String? {
        var parts: [String] = [kind]
        if !genres.isEmpty { parts.append(genres.joined(separator: "·")) }
        if !year.isEmpty { parts.append(year) }
        guard parts.count > 1 else { return nil }
        return parts.joined(separator: " · ")
    }

    /// 主演行：DoubanInfo.actors 前 5 个，图里是“主演：A · B · C”。
    static func castLine(actors: [String], max: Int = 5) -> String? {
        let a = Array(actors.prefix(max)).filter { !$0.isEmpty }
        guard !a.isEmpty else { return nil }
        return a.joined(separator: " · ")
    }

    /// 评分：绿豆标 + 大数字，沿用 2.6.3 的 rateText（空/0 不显示）
    static func rateText(_ rate: String) -> String? {
        NPTV263Logic.rateText(rate)
    }
}

/// 去广告最近一次剥离结果（UserDefaults 持久化，设置页“去广告”行展示）。
/// 只记数字（段数/秒数/来源站/时间），不记片名和地址。
struct VODAdStripLast: Codable, Equatable {
    var removed: Int
    var secs: Double
    var source: String
    var at: Date

    static let key = "vodAdStripLast"

    var summary: String {
        let s = Int(secs.rounded())
        if removed <= 0 { return "" }
        return "\(removed) 段共 \(s) 秒"
    }

    static func load(_ defaults: UserDefaults = .standard) -> VODAdStripLast? {
        guard let d = defaults.data(forKey: key),
              let v = try? JSONDecoder().decode(VODAdStripLast.self, from: d) else { return nil }
        return v
    }

    /// 记录一次剥离（无缝删列表 / 播到时跳过都记；烧在画面里的角标不算，记了就是骗人）
    static func record(removed: Int, secs: Double, source: String, at: Date = Date(),
                       _ defaults: UserDefaults = .standard) {
        guard removed > 0, secs > 0 else { return }
        let v = VODAdStripLast(removed: removed, secs: secs, source: source, at: at)
        if let d = try? JSONEncoder().encode(v) { defaults.set(d, forKey: key) }
    }
}
