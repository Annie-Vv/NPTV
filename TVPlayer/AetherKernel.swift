import Foundation
import UIKit

/// AetherEngine 内核（superuser404notfound/AetherEngine，LGPL-3.0 + App Store 例外）。
/// - AetherEngine 最低要求 iOS 17.4，而 NPTV 仍支持 iOS 15：引擎放在单独的 NPTVAether.framework 里，
///   App 不链接、不 import 它（否则 iOS 15/16 启动就会因为找不到符号闪退），只在 iOS 17.4+ 第一次用到时
///   Bundle.load() 加载，然后通过 Objective-C 运行时（类名 NPTVAetherCore + 下面的协议选择子）调用。
/// - 框架不在包里（构建时关掉了）、系统低于 17.4、加载失败：available = false，所有调用方退回 VLC。
/// - 整个 App 只有一个引擎，换台 = 再 load 一次，旧会话由引擎先拆掉，结构上不会串音；主线程不等网络。
/// - 只用于 HTTP / HTTPS 线路（引擎没有 RTMP / RTSP / UDP 网络栈）。
enum AetherEvent {
    case opened                  // 线路已打开
    case firstFrame(Int, Int)    // 第一帧画面（宽、高，可能暂时是 0）
    case size(Int, Int)          // 画面尺寸
    case time(Double)            // 播放时间在走
    case buffering(Bool)         // 因缓冲暂停 / 恢复
    case codec(String)
    case fps(Double)
    case range(String)           // 动态范围：HDR10 / HDR10+ / HLG / DV，SDR 为空
    case ended(error: Bool)      // error = 打不开 / 出错；false = 流断了（点播：播完）
}

/// 和 NPTVAether 框架里同名的 Objective-C 协议（选择子必须一字不差，见 AetherCore/AetherCore.swift）
@objc(NPTVAetherCoreAPI)
@MainActor
protocol NPTVAetherCoreAPI: NSObjectProtocol {
    @objc(view) var view: UIView { get }
    @objc(ready) var ready: Bool { get }
    @objc(active) var active: Bool { get }
    @objc(paused) var paused: Bool { get }
    @objc(engineVersion) var engineVersion: String { get }
    @objc(onEvent) var onEvent: ((Int, Double, Double, String) -> Void)? { get set }
    @objc(loadURL:muted:hls:userAgent:) func load(url: String, muted: Bool, hls: Bool, userAgent: String)
    @objc(stop) func stop()
    @objc(setMuted:) func setMuted(_ m: Bool)
    @objc(setPaused:) func setPaused(_ p: Bool)
    @objc(setVideoEnabled:) func setVideoEnabled(_ on: Bool)
    @objc(setFillMode:) func setFillMode(_ mode: Int)
    @objc(snapshot:) func snapshot(_ done: @escaping (UIImage?) -> Void)
    // 点播（1.8.4 起）
    @objc(nptvLoadVODURL:muted:headers:startAt:speed:) func loadVOD(url: String, muted: Bool, headers: [String: String], startAt: Double, speed: Double)
    @objc(nptvSeekTo:) func seekTo(_ seconds: Double)
    @objc(nptvSetSpeed:) func setSpeed(_ speed: Double)
    @objc(nptvMediaPosition) var mediaPosition: Double { get }
    @objc(nptvMediaDuration) var mediaDuration: Double { get }
    @objc(nptvMaxSpeed) var maxSpeed: Double { get }
}

@MainActor
final class AetherKernel {
    /// 自动模式是否优先用 AetherEngine。真机验证通过前保持 false（自动 = VLC）。
    nonisolated static let autoPreferred = false
    /// AetherEngine 要求的最低系统
    nonisolated static let minOSText = "17.4"

    private static var instance: AetherKernel?
    /// 加载框架 / 创建引擎失败过：本次运行不再尝试
    nonisolated(unsafe) private static var failed = false

    /// 第一次用到时才加载框架、创建引擎（不用这个内核的人不加载 FFmpeg、不占内存）
    static var shared: AetherKernel? {
        if let k = instance { return k }
        guard available, let core = loadCore() else {
            failed = true
            return nil
        }
        let k = AetherKernel(core)
        instance = k
        return k
    }
    static var existing: AetherKernel? { instance }

    /// 系统够新（iOS 17.4+）
    nonisolated static var osSupported: Bool {
        if #available(iOS 17.4, *) { return true }
        return false
    }

    /// 这个安装包里有 NPTVAether.framework
    nonisolated static var bundled: Bool {
        guard let dir = Bundle.main.privateFrameworksPath else { return false }
        return FileManager.default.fileExists(atPath: dir + "/NPTVAether.framework/NPTVAether")
    }

    /// 能不能用：包里有框架、系统 ≥ 17.4、之前没有加载失败
    nonisolated static var available: Bool { !failed && osSupported && bundled }

    /// 框架带点播接口（加载后才知道；没加载前按“有”算，加载后发现没有就退回别的内核）
    nonisolated(unsafe) private(set) static var vodSupported = true
    /// 影视能不能用这个内核
    nonisolated static var vodAvailable: Bool { available && vodSupported }

    private static func loadCore() -> NPTVAetherCoreAPI? {
        guard #available(iOS 17.4, *) else { return nil }
        guard let dir = Bundle.main.privateFrameworksPath,
              let b = Bundle(path: dir + "/NPTVAether.framework") else { return nil }
        if !b.isLoaded {
            do { try b.loadAndReturnError() } catch {
                NSLog("[NPTV] NPTVAether load failed: \(error)")
                return nil
            }
        }
        guard let cls = NSClassFromString("NPTVAetherCore") as? NSObject.Type else {
            NSLog("[NPTV] NPTVAetherCore class not found")
            return nil
        }
        let obj = cls.init()
        // 每个选择子都要在，防止框架和 App 的接口对不上时调用到不存在的方法直接崩溃
        let sels = ["view", "ready", "active", "paused", "engineVersion", "onEvent", "setOnEvent:",
                    "loadURL:muted:hls:userAgent:", "stop", "setMuted:", "setPaused:",
                    "setVideoEnabled:", "setFillMode:", "snapshot:"]
        for s in sels where !obj.responds(to: NSSelectorFromString(s)) {
            NSLog("[NPTV] NPTVAetherCore missing \(s)")
            return nil
        }
        // 点播接口（1.8.4 新增）：缺了只影响影视，直播照常
        let vodSels = ["nptvLoadVODURL:muted:headers:startAt:speed:", "nptvSeekTo:", "nptvSetSpeed:",
                       "nptvMediaPosition", "nptvMediaDuration", "nptvMaxSpeed"]
        vodSupported = vodSels.allSatisfy { obj.responds(to: NSSelectorFromString($0)) }
        if !vodSupported { NSLog("[NPTV] NPTVAetherCore has no VOD interface") }
        let core: NPTVAetherCoreAPI = (obj as? NPTVAetherCoreAPI) ?? unsafeBitCast(obj, to: NPTVAetherCoreAPI.self)
        guard core.ready else {
            NSLog("[NPTV] AetherEngine init failed")
            return nil
        }
        NSLog("[NPTV] AetherEngine \(core.engineVersion) loaded")
        return core
    }

    private let core: NPTVAetherCoreAPI
    var view: UIView { core.view }
    var onEvent: ((AetherEvent) -> Void)?
    var active: Bool { core.active }
    var paused: Bool { core.paused }
    var version: String { core.engineVersion }
    /// 最近一次出错时引擎给的文字（日志用）
    private(set) var lastErrorText = ""

    private init(_ core: NPTVAetherCoreAPI) {
        self.core = core
        core.onEvent = { [weak self] code, a, b, s in
            // 框架的事件已经在主线程
            MainActor.assumeIsolated { self?.forward(code, a, b, s) }
        }
    }

    private func forward(_ code: Int, _ a: Double, _ b: Double, _ s: String) {
        let ev: AetherEvent
        switch code {
        case 0: ev = .opened
        case 1: ev = .firstFrame(Int(a), Int(b))
        case 2: ev = .time(a)
        case 3: ev = .buffering(a != 0)
        case 4: ev = .codec(s)
        case 5: ev = .fps(a)
        case 6:
            lastErrorText = a != 0 ? s : ""
            ev = .ended(error: a != 0)
        case 7: ev = .range(s)
        case 8: ev = .size(Int(a), Int(b))
        default: return
        }
        onEvent?(ev)
    }

    func load(_ url: String, muted: Bool, hls: Bool, userAgent: String, aspect: AspectMode?) {
        setAspect(aspect)
        core.load(url: url, muted: muted, hls: hls, userAgent: userAgent)
    }

    // MARK: 点播

    /// 点播起播：isLive = false，带续播位置、Referer / UA 请求头、倍速
    func loadVOD(_ url: String, muted: Bool, headers: [String: String], start: Double, speed: Double) {
        guard Self.vodSupported else { return }
        core.setFillMode(0)
        core.loadVOD(url: url, muted: muted, headers: headers, startAt: start, speed: speed)
    }
    func seek(to t: Double) { if Self.vodSupported { core.seekTo(t) } }
    func setSpeed(_ r: Double) { if Self.vodSupported { core.setSpeed(r) } }
    var position: Double { Self.vodSupported ? core.mediaPosition : 0 }
    var duration: Double { Self.vodSupported ? core.mediaDuration : 0 }
    /// 引擎当前路线允许的最高倍速（AVPlayer 路线 2×）
    var maxSpeed: Double { Self.vodSupported ? core.maxSpeed : 1 }

    func stop() { core.stop() }
    func setMuted(_ m: Bool) { core.setMuted(m) }
    func setPaused(_ p: Bool) { core.setPaused(p) }
    func setVideoEnabled(_ on: Bool) { core.setVideoEnabled(on) }

    /// 铺满 / 拉伸照办；16:9、4:3、21:9 这类强制比例引擎不支持，按原始比例显示
    func setAspect(_ a: AspectMode?) {
        switch a {
        case .fill?: core.setFillMode(1)
        case .stretch?: core.setFillMode(2)
        default: core.setFillMode(0)
        }
    }

    func snapshot(_ done: @escaping (UIImage?) -> Void) { core.snapshot(done) }

    /// 2.5.0：NPTVAether 框架没有轨道接口 → 音轨 / 字幕都如实显示“当前内核不支持”
    var tracks: PlayerTrackList { .unsupported }
}
