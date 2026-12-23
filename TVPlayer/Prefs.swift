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
    var id: String { rawValue }
    var title: String { L(rawValue) }
    var detail: String {
        switch self {
        case .auto: return L("HLS 线路用系统内核（HDR、画中画、AirPlay 投屏），其他协议和系统播不了的线路自动交给 VLC")
        case .vlc: return L("全部用 VLC：兼容性最好，HTTP-TS、RTMP、RTSP、组播转发都能播")
        case .system: return L("尽量用系统内核（AVPlayer）：HDR / 杜比视界原生显示，播不了时仍会退回 VLC")
        }
    }
}
