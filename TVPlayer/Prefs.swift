import SwiftUI
import MediaPlayer
import AVFoundation

/// 播放页滑动手势：屏幕分左 / 中 / 右三块，每块可选一个功能
enum SwipeAction: String, CaseIterable, Identifiable {
    case brightness = "亮度"
    case zap = "换台"
    case volume = "音量"
    case off = "无"
    var id: String { rawValue }
    var title: String { L(rawValue) }
    var icon: String {
        switch self {
        case .brightness: return "sun.max.fill"
        case .zap: return "arrow.up.arrow.down"
        case .volume: return "speaker.wave.2.fill"
        case .off: return "nosign"
        }
    }
    var color: Color {
        switch self {
        case .brightness: return .orange
        case .zap: return Color(red: 0.95, green: 0.25, blue: 0.4)
        case .volume: return .purple
        case .off: return .gray
        }
    }
}

/// 横屏画面：适应（完整显示，可能有黑边）/ 填充（等比放大铺满，裁掉边缘）/ 拉伸（拉满整个屏幕，不裁切）
/// 旧版本保存的“铺满”读出来当作“填充”。
enum FitMode: String, CaseIterable, Identifiable {
    case fit = "适应"
    case fill = "填充"
    case stretch = "拉伸"
    var id: String { rawValue }
    var title: String { L(rawValue) }
    var next: FitMode {
        switch self {
        case .fit: return .fill
        case .fill: return .stretch
        case .stretch: return .fit
        }
    }
    var icon: String {
        switch self {
        case .fit: return "rectangle.arrowtriangle.2.inward"
        case .fill: return "rectangle.arrowtriangle.2.outward"
        case .stretch: return "arrow.left.and.right.square"
        }
    }
    static func load(_ s: String?) -> FitMode {
        if s == "铺满" { return .fill }
        return FitMode(rawValue: s ?? "") ?? .fill
    }
}

/// 系统音量（用隐藏的 MPVolumeView 调，顺便屏蔽系统音量弹窗）
@MainActor
enum SystemVolume {
    static let view: MPVolumeView = {
        let v = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 10, height: 10))
        v.alpha = 0.01
        v.isUserInteractionEnabled = false
        return v
    }()

    static func attach() {
        if view.superview == nil, let w = Orientation.scene?.windows.first { w.addSubview(view) }
    }

    static var value: Float { AVAudioSession.sharedInstance().outputVolume }

    static func set(_ v: Float) {
        attach()
        let x = max(0, min(1, v))
        if let s = view.subviews.compactMap({ $0 as? UISlider }).first {
            s.value = x
            s.sendActions(for: .valueChanged)
        }
    }
}

/// 外观：跟随系统 / 浅色 / 深色
enum Appearance: String, CaseIterable, Identifiable {
    case system = "跟随系统", light = "浅色", dark = "深色"
    var id: String { rawValue }
    var title: String { L(rawValue) }
    var scheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// 播放内核
enum PlayKernel: String, CaseIterable, Identifiable {
    case auto = "自动"
    case vlc = "VLC"
    case system = "系统"
    case mpv = "MPV"
    case ks = "KSPlayer"
    case aether = "AetherEngine"
    var id: String { rawValue }
    var title: String { L(rawValue) }
    var detail: String {
        switch self {
        case .auto: return MPVEngine.autoPreferred
            ? L("优先用 MPV：换台不串音、硬件解码；MPV 播不了的线路自动换 VLC；投 AirPlay 时 HLS 线路自动换系统内核投画面")
            : L("全部先用 VLC：换台最快，不用等内核切换；投 AirPlay 时 HLS 线路自动换系统内核投画面")
        case .vlc: return L("全部用 VLC：兼容性最好，HTTP-TS、RTMP、RTSP、组播转发都能播")
        case .system: return L("尽量用系统内核（AVPlayer）：HDR / 杜比视界原生显示，播不了时仍会退回 VLC")
        case .mpv: return MPVEngine.available
            ? L("用 MPV（libmpv + FFmpeg）：同一个核心换台，旧台先停再起新台，不串音；VideoToolbox 硬解，gpu-next 高质量缩放。播不了或没画面的线路自动换 VLC。画中画、画面增强需要 VLC")
            : L("这个版本没有包含 MPV 内核，会使用 VLC")
        case .ks: return KSEngine.available
            ? L("用 KSPlayer（FFmpeg + VideoToolbox 硬解 + Metal 显示）：同一个播放器换台，旧台在后台关闭，不串音；直播小缓冲起播快。4 秒没画面或播不了的线路自动换 VLC。画中画、画面增强需要 VLC")
            : L("这个版本没有包含 KSPlayer 内核，会使用 VLC")
        case .aether:
            if !AetherKernel.bundled { return L("这个版本没有包含 AetherEngine 内核，会使用 VLC") }
            if !AetherKernel.osSupported { return L("AetherEngine 需要 iOS 17.4 或更新的系统，当前系统会使用 VLC") }
            return L("用 AetherEngine（FFmpeg 解封装 + VideoToolbox 硬解 + 系统画面层显示）：同一个引擎换台，旧台先拆再起新台，不串音；HDR10 / HLG / 杜比视界原生显示，1080i 用 Metal 去隔行。只接 HTTP / HTTPS 线路，4 秒没画面或播不了的线路自动换 VLC。画中画、画面增强需要 VLC")
        }
    }
}

/// 全局画面比例（竖屏、横屏都用）
enum AspectMode: String, CaseIterable, Identifiable {
    case auto = "原始比例"
    case r16x9 = "16:9"
    case r4x3 = "4:3"
    case r21x9 = "21:9"
    case fill = "铺满屏幕"
    case stretch = "拉伸铺满"
    var id: String { rawValue }
    var title: String { L(rawValue) }
    /// 强制的比例（nil = 按画面原始比例）
    var ratio: CGFloat? {
        switch self {
        case .r16x9: return 16.0 / 9.0
        case .r4x3: return 4.0 / 3.0
        case .r21x9: return 21.0 / 9.0
        default: return nil
        }
    }
    /// 交给 VLC 的比例字符串
    var vlc: String? {
        switch self {
        case .r16x9: return "16:9"
        case .r4x3: return "4:3"
        case .r21x9: return "21:9"
        default: return nil
        }
    }
    var icon: String {
        switch self {
        case .auto: return "rectangle"
        case .r16x9: return "aspectratio"
        case .r4x3: return "aspectratio"
        case .r21x9: return "aspectratio"
        case .fill: return "arrow.up.left.and.arrow.down.right"
        case .stretch: return "arrow.left.and.right.square"
        }
    }
}

/// 全局分辨率上限：多码率（自适应）线路按这个选档位；单码率线路不受影响
enum MaxRes: String, CaseIterable, Identifiable {
    case auto = "自动（最高）"
    case uhd = "4K"
    case fhd = "1080p"
    case hd = "720p"
    case sd = "480p"
    var id: String { rawValue }
    var title: String { L(rawValue) }
    var height: Int {
        switch self {
        case .auto: return -1
        case .uhd: return 2160
        case .fhd: return 1080
        case .hd: return 720
        case .sd: return 480
        }
    }
    var size: CGSize { height > 0 ? CGSize(width: CGFloat(height) * 16 / 9, height: CGFloat(height)) : .zero }
}
