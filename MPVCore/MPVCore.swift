import Foundation
import QuartzCore
// 只在这个动态框架内部用 libmpv：MPVKit 的 FFmpeg / libplacebo / libass 等静态库全部链接进 NPTVMPV.framework，
// 链接时看不到 MobileVLCKit（它导出了自己旧版本的 av_* / pl_* / ass_* 符号），两套库不会被链接器混用。
// App 只通过下面的 Swift 接口用它，不直接 import Libmpv（否则自动链接会把静态库再链进主程序）。
@_implementationOnly import Libmpv

public final class MPVCore {
    public enum Format { case flag, int64, double, string }
    public enum Value { case none, flag(Bool), int(Int64), double(Double), string(String) }
    public enum EndReason { case eof, stop, quit, error, redirect, other }
    public enum Event {
        case startFile
        case endFile(EndReason)
        case property(UInt64, Value)
        case shutdown
    }

    private let handle: OpaquePointer

    private static let errLock = NSLock()
    private static var endError = ""
    /// 最近一次“出错结束”（MPV_END_FILE_REASON_ERROR）的错误文字（mpv_error_string），给点播日志用
    public static var lastEndError: String {
        errLock.lock()
        defer { errLock.unlock() }
        return endError
    }

    /// layer：画面输出的 CAMetalLayer（作为 mpv 的 wid，调用方负责让它一直存活）
    /// options：mpv_initialize 之前设置；不认识的选项忽略
    public init?(layer: CALayer, options: [(String, String)]) {
        guard let h = mpv_create() else { return nil }
        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        _ = mpv_set_option(h, "wid", MPV_FORMAT_INT64, &wid)
        for (k, v) in options { _ = mpv_set_option_string(h, k, v) }
        guard mpv_initialize(h) >= 0 else {
            mpv_terminate_destroy(h)
            return nil
        }
        handle = h
    }

    public func observe(_ id: UInt64, _ name: String, _ f: Format) {
        let fmt: mpv_format
        switch f {
        case .flag: fmt = MPV_FORMAT_FLAG
        case .int64: fmt = MPV_FORMAT_INT64
        case .double: fmt = MPV_FORMAT_DOUBLE
        case .string: fmt = MPV_FORMAT_STRING
        }
        _ = mpv_observe_property(handle, id, name, fmt)
    }

    /// 异步命令（不等待）。mpv 在返回前复制参数，按发出顺序执行
    public func command(_ args: [String]) {
        let owned: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        defer { owned.forEach { free($0) } }
        var argv: [UnsafePointer<CChar>?] = owned.map { (p: UnsafeMutablePointer<CChar>?) -> UnsafePointer<CChar>? in
            guard let p = p else { return nil }
            return UnsafePointer(p)
        }
        argv.append(nil)
        let h = handle
        argv.withUnsafeMutableBufferPointer { buf in
            _ = mpv_command_async(h, 0, buf.baseAddress)
        }
    }

    /// 启动事件线程；handler 在这个线程上按顺序调用
    public func startEvents(_ handler: @escaping (Event) -> Void) {
        let h = handle
        let t = Thread { MPVCore.loop(h, handler) }
        t.name = "mpv-events"
        t.qualityOfService = .userInitiated
        t.start()
    }

    private static func loop(_ h: OpaquePointer, _ out: (Event) -> Void) {
        while true {
            guard let ev = mpv_wait_event(h, -1)?.pointee else { continue }
            switch ev.event_id {
            case MPV_EVENT_SHUTDOWN:
                out(.shutdown)
                return
            case MPV_EVENT_START_FILE:
                out(.startFile)
            case MPV_EVENT_END_FILE:
                guard let d = ev.data else { break }
                let ef = d.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                let r = ef.reason
                let reason: EndReason
                if r == MPV_END_FILE_REASON_EOF { reason = .eof }
                else if r == MPV_END_FILE_REASON_STOP { reason = .stop }
                else if r == MPV_END_FILE_REASON_QUIT { reason = .quit }
                else if r == MPV_END_FILE_REASON_ERROR { reason = .error }
                else if r == MPV_END_FILE_REASON_REDIRECT { reason = .redirect }
                else { reason = .other }
                if reason == .error {
                    let msg = String(cString: mpv_error_string(ef.error))
                    errLock.lock()
                    endError = msg + "（\(ef.error)）"
                    errLock.unlock()
                }
                out(.endFile(reason))
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let d = ev.data else { break }
                let p = d.assumingMemoryBound(to: mpv_event_property.self).pointee
                var v = Value.none
                if let raw = p.data {
                    if p.format == MPV_FORMAT_FLAG { v = .flag(raw.load(as: Int32.self) != 0) }
                    else if p.format == MPV_FORMAT_INT64 { v = .int(raw.load(as: Int64.self)) }
                    else if p.format == MPV_FORMAT_DOUBLE { v = .double(raw.load(as: Double.self)) }
                    else if p.format == MPV_FORMAT_STRING, let c = raw.load(as: UnsafePointer<CChar>?.self) { v = .string(String(cString: c)) }
                }
                out(.property(ev.reply_userdata, v))
            default:
                break
            }
        }
    }
}
