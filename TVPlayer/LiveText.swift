import Foundation
#if canImport(Compression)
import Compression
#elseif canImport(CZlib)
import CZlib
#endif

/// 2.5.0：订阅 / 节目单的文本处理（编码识别、内容校验、gzip、频道名归一化）
enum LiveText {
    /// GB18030（兼容 GBK / GB2312）。kCFStringEncodingGB_18030_2000 = 0x0632 → NSStringEncoding 0x80000632
    static let gb18030: String.Encoding = {
#if canImport(Darwin)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
#else
        return String.Encoding(rawValue: 0x8000_0632)
#endif
    }()

    /// 订阅字节转文字：UTF-8（去 BOM）→ UTF-16（有 BOM）→ GB18030 → 尽量按 UTF-8
    static func decode(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let b = [UInt8](data.prefix(3))
        var s: String?
        if b.count >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF {
            s = String(data: data.dropFirst(3), encoding: .utf8)
        } else if b.count >= 2, (b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF) {
            s = String(data: data, encoding: .utf16)
        }
        if s == nil { s = String(data: data, encoding: .utf8) }
        if s == nil { s = String(data: data, encoding: gb18030) }
        if s == nil { s = String(decoding: data, as: UTF8.self) }
        guard var t = s else { return nil }
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
        return t
    }

    /// 是不是一份频道列表：不能是 HTML 错误页；要有 #EXTM3U，或至少一行 `名称,流地址`
    static func isChannelList(_ text: String) -> Bool {
        let head = String(text.prefix(2048)).lowercased()
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<!doctype") || trimmed.hasPrefix("<html") || head.contains("<html") || head.contains("<!doctype html") {
            return false
        }
        if text.prefix(4096).uppercased().contains("#EXTM3U") {
            // 还要至少有一个 #EXTINF 或地址
            return text.contains("#EXTINF") || text.contains("://")
        }
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            guard let comma = raw.firstIndex(of: ",") else { continue }
            let rest = raw[raw.index(after: comma)...].trimmingCharacters(in: .whitespaces)
            if hasStreamURL(rest) { return true }
        }
        return false
    }

    private static func hasStreamURL(_ rest: String) -> Bool {
        for p in rest.components(separatedBy: "#") where M3UParser.parseURL(p) != nil { return true }
        return false
    }

    /// 节目单数据是否像 XMLTV（明文或 gzip）
    static func looksLikeEPG(_ d: Data) -> Bool {
        if Gzip.isGzip(d) { return true }
        guard let s = String(data: d.prefix(4096), encoding: .utf8) ?? String(data: d.prefix(4096), encoding: .isoLatin1) else { return false }
        return s.contains("<tv")
    }

    // MARK: 频道名归一化（节目单 / 台标匹配）

    /// "CCTV-1 综合" → "cctv1"，"CCTV5+ 体育赛事" → "cctv5+"，"湖南卫视 HD" → "湖南卫视"
    static func normalize(_ name: String) -> String {
        var s = name.lowercased()
        for x in [" ", "-", "_", "·", "　", "\t", "|", "(", ")", "（", "）", "[", "]", "【", "】"] {
            s = s.replacingOccurrences(of: x, with: "")
        }
        // 央视：只保留编号部分
        if s.hasPrefix("cctv") {
            let rest = s.dropFirst(4)
            if rest.hasPrefix("4k") { return "cctv4k" }
            if rest.hasPrefix("8k") { return "cctv8k" }
            var num = ""
            for ch in rest {
                if ch.isASCII && ch.isNumber { num.append(ch) } else { break }
            }
            if !num.isEmpty {
                let after = rest.dropFirst(num.count)
                if after.hasPrefix("+") { num += "+" }
                return "cctv" + num
            }
        }
        for suf in ["超高清", "高清", "超清", "标清", "蓝光", "频道", "uhd", "fhd", "hd", "sd", "hevc", "h265", "h264", "50fps", "60fps"] {
            if s.count > suf.count + 1, s.hasSuffix(suf) { s = String(s.dropLast(suf.count)) }
        }
        // 再去一次（"湖南卫视高清hd" 这种）
        for suf in ["高清", "超清", "hd"] {
            if s.count > suf.count + 1, s.hasSuffix(suf) { s = String(s.dropLast(suf.count)) }
        }
        return s
    }

    /// 台标文件名候选（fanmingming/live 的命名：CCTV1.png、CCTV5+.png、湖南卫视.png）
    static func logoNames(_ name: String) -> [String] {
        let n = normalize(name)
        var out: [String] = []
        if n.hasPrefix("cctv") { out.append("CCTV" + n.dropFirst(4).uppercased()) }
        var plain = name
        for x in [" ", "-", "　"] { plain = plain.replacingOccurrences(of: x, with: "") }
        for suf in ["超高清", "高清", "超清", "标清", "HD", "hd", "4K", "4k"] where plain.hasSuffix(suf) && plain.count > suf.count + 1 {
            plain = String(plain.dropLast(suf.count))
        }
        if !out.contains(plain) { out.append(plain) }
        if !n.hasPrefix("cctv"), !out.contains(n.uppercased()), n.allSatisfy({ $0.isASCII }) { out.append(n.uppercased()) }
        return out.filter { !$0.isEmpty }
    }
}

/// 2.5.0：gzip 解压（.xml.gz 节目单）。iOS 用系统 Compression（COMPRESSION_ZLIB = 裸 deflate），先按 RFC 1952 跳过 gzip 头
enum Gzip {
    static func isGzip(_ d: Data) -> Bool {
        d.count > 18 && d[d.startIndex] == 0x1F && d[d.startIndex + 1] == 0x8B
    }

    /// gzip 头长度（RFC 1952）；不是合法头返回 nil
    static func headerLength(_ b: [UInt8]) -> Int? {
        guard b.count > 18, b[0] == 0x1F, b[1] == 0x8B, b[2] == 8 else { return nil }
        let flg = b[3]
        var i = 10
        if flg & 0x04 != 0 {          // FEXTRA
            guard i + 2 <= b.count else { return nil }
            let xlen = Int(b[i]) | (Int(b[i + 1]) << 8)
            i += 2 + xlen
        }
        if flg & 0x08 != 0 {          // FNAME
            while i < b.count, b[i] != 0 { i += 1 }
            i += 1
        }
        if flg & 0x10 != 0 {          // FCOMMENT
            while i < b.count, b[i] != 0 { i += 1 }
            i += 1
        }
        if flg & 0x02 != 0 { i += 2 } // FHCRC
        return i < b.count ? i : nil
    }

    /// 解压 gzip；不是 gzip 原样返回
    static func gunzipIfNeeded(_ d: Data) -> Data? {
        guard isGzip(d) else { return d }
        return gunzip(d)
    }

    static func gunzip(_ d: Data) -> Data? {
        let bytes = [UInt8](d)
        guard let h = headerLength(bytes) else { return nil }
        let end = max(h, bytes.count - 8)   // 末尾 8 字节是 CRC32 + ISIZE
        return inflateRaw(Array(bytes[h..<end]))
    }

    /// 解压裸 deflate 数据
    static func inflateRaw(_ input: [UInt8]) -> Data? {
        guard !input.isEmpty else { return nil }
#if canImport(Compression)
        let bufSize = 256 * 1024
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(streamPtr) }
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { dst.deallocate() }
        var out = Data()
        var status = COMPRESSION_STATUS_OK
        input.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { status = COMPRESSION_STATUS_ERROR; return }
            streamPtr.pointee.src_ptr = base
            streamPtr.pointee.src_size = src.count
            streamPtr.pointee.dst_ptr = dst
            streamPtr.pointee.dst_size = bufSize
            repeat {
                status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                if status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END {
                    let n = bufSize - streamPtr.pointee.dst_size
                    if n > 0 { out.append(dst, count: n) }
                    streamPtr.pointee.dst_ptr = dst
                    streamPtr.pointee.dst_size = bufSize
                }
            } while status == COMPRESSION_STATUS_OK
        }
        if status == COMPRESSION_STATUS_END { return out }
        return out.isEmpty ? nil : out
#elseif canImport(CZlib)
        var strm = z_stream()
        guard inflateInit2_(&strm, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&strm) }
        var src = input
        var out = Data()
        let bufSize = 256 * 1024
        var buf = [UInt8](repeating: 0, count: bufSize)
        var ret: Int32 = Z_OK
        src.withUnsafeMutableBufferPointer { sp in
            strm.next_in = sp.baseAddress
            strm.avail_in = uInt(sp.count)
            repeat {
                buf.withUnsafeMutableBufferPointer { bp in
                    strm.next_out = bp.baseAddress
                    strm.avail_out = uInt(bufSize)
                    ret = inflate(&strm, Z_NO_FLUSH)
                    let n = bufSize - Int(strm.avail_out)
                    if n > 0 { out.append(bp.baseAddress!, count: n) }
                }
            } while ret == Z_OK
        }
        if ret == Z_STREAM_END { return out }
        return out.isEmpty ? nil : out
#else
        return nil
#endif
    }
}

/// 2.5.0：节目单里的台标（<channel><icon src>），按归一化频道名 / id 查。台标视图在 Store 之外，所以单独放一个线程安全的表
final class LiveLogoIndex: @unchecked Sendable {
    static let shared = LiveLogoIndex()
    private let lock = NSLock()
    private var map: [String: String] = [:]

    func set(_ m: [String: String]) {
        lock.lock(); map = m; lock.unlock()
    }

    func icon(for name: String) -> String? {
        let k = LiveText.normalize(name)
        lock.lock(); defer { lock.unlock() }
        return map[k] ?? map[name]
    }
}

extension Notification.Name {
    /// 2.5.0：影视里全源搜索（object = 关键词 String）。深链 nptv://vod/search?wd= 由 RootView 发出，影视页（W2）接收
    static let nptvVODSearch = Notification.Name("nptv.vod.search")
}
