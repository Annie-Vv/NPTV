import Foundation

// 2.6.4 纯逻辑（只用 Foundation，Linux 上有单元测试）：
// - 画面锁按钮的可达性状态机（2.6.3 真机：锁按钮点按被播放区手势层吞掉，锁不上）
// - 海报精选详情排版格式化（豆瓣详情字段 → 显示行）
// - 去广告最近一次剥离结果（设置页“去广告”行展示，用户自己验证有没有效果）
// - 2.6.6 超分（FSR 1.0 / Anime4K A·B·C，互斥）+ 内置缩放梯子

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

    // MARK: MPV 超分（2.6.6，测试版）：FSR 1.0 / Anime4K A·B·C，互斥，只能二选一

    /// 超分档位（设置 → 播放内核与解码 → 超分）。一个值只对应一份着色器文件表，
    /// 选 FSR 就自动关掉 Anime4K，反之亦然——互斥靠“只有一个 UserDefaults 键”保证。
    enum Upscaler: String, CaseIterable, Identifiable {
        case off, fsr, anime4KA, anime4KB, anime4KC
        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: return "关闭"
            case .fsr: return "FSR 1.0"
            case .anime4KA: return "Anime4K A（标准）"
            case .anime4KB: return "Anime4K B（柔和）"
            case .anime4KC: return "Anime4K C（降噪）"
            }
        }
        var detail: String {
            switch self {
            case .off: return "只用 MPV 内置缩放"
            case .fsr: return "AMD 超分 + 锐化，通用（动漫 / 真人都能用）"
            case .anime4KA: return "动漫专用：线条修复 + 2x 超分（标准）"
            case .anime4KB: return "动漫专用：柔和修复，线条不那么硬"
            case .anime4KC: return "动漫专用：先降噪再超分，适合有噪点的老片"
            }
        }
        /// 是否 Anime4K（设置页显示“只适合动漫”提示用）
        var isAnime4K: Bool {
            switch self {
            case .anime4KA, .anime4KB, .anime4KC: return true
            default: return false
            }
        }
    }

    static let upscalerKey = "mpvUpscaler"
    static let fsrSharpnessKey = "mpvFSRSharpness"

    static func upscaler(_ defaults: UserDefaults = .standard) -> Upscaler {
        guard let raw = defaults.string(forKey: upscalerKey),
              let u = Upscaler(rawValue: raw) else { return .off }
        return u
    }

    static func setUpscaler(_ u: Upscaler, _ defaults: UserDefaults = .standard) {
        defaults.set(u.rawValue, forKey: upscalerKey)
    }

    /// FSR 着色器在包里的子目录；Anime4K 同理。
    static let fsrShaders = ["FSR.glsl"]
    static let fsrDirectory = "FSR"
    static let anime4KDirectory = "Anime4K"

    /// Anime4K A 档（Fast）：官方 6 文件链，按 Anime4K 官方 mpv 安装说明的顺序串起来。
    /// 2.6.4 只捆了 5 个（S 档精简链），2.6.6 改成官方 6 文件 Mode A Fast。
    static let anime4KShadersA = [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_M.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ]
    /// B 档（Fast）：Restore 换成 Soft（柔和修复），其余和 A 档一样。
    static let anime4KShadersB = [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Restore_CNN_Soft_M.glsl",
        "Anime4K_Upscale_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ]
    /// C 档（Fast）：降噪超分代替修复 + 超分，其余和 A 档一样。
    static let anime4KShadersC = [
        "Anime4K_Clamp_Highlights.glsl",
        "Anime4K_Upscale_Denoise_CNN_x2_M.glsl",
        "Anime4K_AutoDownscalePre_x2.glsl",
        "Anime4K_AutoDownscalePre_x4.glsl",
        "Anime4K_Upscale_CNN_x2_S.glsl",
    ]

    /// 某个超分档对应的着色器文件表（包内子目录 + 文件名，按加载顺序）。
    /// 关 = nil。互斥：一次只返回一份表，FSR 和 Anime4K 不会同时出现。
    static func shaderFiles(for u: Upscaler) -> (directory: String, files: [String])? {
        switch u {
        case .off: return nil
        case .fsr: return (fsrDirectory, fsrShaders)
        case .anime4KA: return (anime4KDirectory, anime4KShadersA)
        case .anime4KB: return (anime4KDirectory, anime4KShadersB)
        case .anime4KC: return (anime4KDirectory, anime4KShadersC)
        }
    }

    /// FSR 锐化 0.0–2.0：0.0 最锐利，2.0 最柔和，默认 0.2（和 FSR.glsl 里写死的默认值一致）。
    static let fsrSharpnessDefault = 0.2

    static func fsrSharpness(_ defaults: UserDefaults = .standard) -> Double {
        guard defaults.object(forKey: fsrSharpnessKey) != nil else { return fsrSharpnessDefault }
        return clampedFSRSharpness(defaults.double(forKey: fsrSharpnessKey))
    }

    /// 越界值夹回 0–2（滑块本身不会越界，防旧数据 / 手改）。
    static func clampedFSRSharpness(_ v: Double) -> Double {
        guard v.isFinite else { return fsrSharpnessDefault }
        return min(2.0, max(0.0, v))
    }

    /// FSR 锐化在着色器里的写法：vendored 的 FSR.glsl 没有 //!OPTION 声明，
    /// glsl-shader-opts 设了也不生效；锐化是 RCAS 那一段写死的 `#define SHARPNESS 0.2`。
    /// MPVEngine 把包里的文件拷到可写目录时，把这一行换成用户选的值（包里的原文件不动，仍是 pinned 的版本）。
    static let fsrSharpnessDefinePrefix = "#define SHARPNESS "

    /// 替换后的整行（0.2 → "#define SHARPNESS 0.20"，GLSL 接受）。
    static func fsrSharpnessLine(_ v: Double) -> String {
        fsrSharpnessDefinePrefix + String(format: "%.2f", clampedFSRSharpness(v))
    }

    /// 识别 FSR.glsl 里要换的那一行（前面可能有空格；只认 RCAS 段的 SHARPNESS，不动别的 #define）。
    static func isFSRSharpnessLine(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix(fsrSharpnessDefinePrefix)
    }

    /// FSR 1.0 这个移植版两段 hook 都是 LUMA（只在亮度平面上算，比 RGB 省一半以上纹理读取），
    /// 所以 UpscaleMode=1（LUMA）是这个文件本身的行为，不用、也没法再用选项改。
    /// 这里只记下来，供设置页脚注 / 日志用。
    static let fsrUpscaleMode = 1

    /// 没选超分时的内置缩放梯子（mpv 官方手册的推荐组合，下次起播生效）：
    /// 放大 ewa_lanczossharp、缩小 ewa_lanczos、下采样 mitchell、sigmoid 抗振铃、antiring 0.7。
    static func scalerLadderOptions() -> [(String, String)] {
        [("scale", "ewa_lanczossharp"),
         ("cscale", "ewa_lanczos"),
         ("dscale", "mitchell"),
         ("sigmoid-upscaling", "yes"),
         ("scale-antiring", "0.7")]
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
