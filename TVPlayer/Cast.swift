// Cast.swift — DLNA 投屏：在同一个 Wi-Fi 里找电视 / 盒子（UPnP MediaRenderer），把当前线路地址交给它播放
//
// 发现：SSDP M-SEARCH。先发组播；没有组播权限的签名发不出组播，所以同时对本网段 1–254 逐个发单播 M-SEARCH
//      （UPnP 1.1 规定设备要回应单播搜索，大部分电视、盒子都支持）。
// 控制：读设备描述 XML 找 AVTransport 服务，SOAP 调 SetAVTransportURI + Play / Stop。

import Foundation
import Darwin

struct DLNADevice: Identifiable, Hashable {
    var id: String { controlURL.absoluteString }
    let name: String
    let model: String
    let controlURL: URL
}

@MainActor
final class DLNA: ObservableObject {
    static let shared = DLNA()

    @Published private(set) var devices: [DLNADevice] = []
    @Published private(set) var searching = false
    @Published private(set) var current: DLNADevice?
    @Published private(set) var busy = false
    @Published var message: String?

    private init() {}

    func search() {
        guard !searching else { return }
        searching = true
        message = nil
        Task {
            let locations = await Task.detached(priority: .userInitiated) { SSDP.discover(seconds: 3.5) }.value
            var found: [DLNADevice] = []
            await withTaskGroup(of: DLNADevice?.self) { g in
                for l in locations { g.addTask { await DLNA.describe(l) } }
                for await d in g {
                    if let d = d, !found.contains(where: { $0.controlURL == d.controlURL }) { found.append(d) }
                }
            }
            devices = found.sorted { $0.name < $1.name }
            searching = false
            if found.isEmpty {
                message = L("没有找到可投屏的设备。请确认电视或盒子已开机、和手机在同一个 Wi-Fi，并在系统设置里允许 NPTV 访问“本地网络”。")
            }
        }
    }

    /// 正在投的是暂停状态（影视投屏控制面板用）
    @Published private(set) var paused = false
    /// 电视端的播放位置 / 总长（秒；影视投屏控制面板轮询，拿不到为 0）
    @Published private(set) var remotePosition: Double = 0
    @Published private(set) var remoteDuration: Double = 0
    /// 投出去的标题（影视投屏控制面板显示）
    @Published private(set) var castTitle = ""
    private var pollTask: Task<Void, Never>?

    /// 投屏。start：从第几秒开始（影视接着手机上的进度，电视不支持跳转时从头播）；mime：m3u8 等给电视的类型提示
    func cast(_ url: String, title: String, to d: DLNADevice, start: Double = 0, mime: String? = nil) {
        busy = true
        message = nil
        Task {
            do {
                try? await DLNA.soap(d.controlURL, action: "Stop", body: "")
                let meta = DLNA.didl(title: title, url: url, mime: mime ?? DLNA.mime(for: url))
                try await DLNA.soap(d.controlURL, action: "SetAVTransportURI",
                                    body: "<CurrentURI>\(DLNA.esc(url))</CurrentURI><CurrentURIMetaData>\(DLNA.esc(meta))</CurrentURIMetaData>")
                try await DLNA.soap(d.controlURL, action: "Play", body: "<Speed>1</Speed>")
                current = d
                paused = false
                castTitle = title
                remotePosition = 0
                remoteDuration = 0
                message = LF("已投到 %@", d.name)
                if start > 5 {
                    // 电视刚开始拉流时不一定接受跳转：等几秒再跳，失败就算了（从头播）
                    let ctl = d.controlURL
                    Task {
                        for wait in [3.0, 3.0, 4.0] {
                            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                            if (try? await DLNA.soap(ctl, action: "Seek", body: "<Unit>REL_TIME</Unit><Target>\(DLNA.hms(start))</Target>")) != nil { break }
                        }
                    }
                }
            } catch {
                message = LF("投屏失败：%@ 没有接受这个地址", d.name)
            }
            busy = false
        }
    }

    func stop() {
        guard let d = current else { return }
        current = nil
        message = nil
        paused = false
        pollTask?.cancel()
        pollTask = nil
        Task { try? await DLNA.soap(d.controlURL, action: "Stop", body: "") }
    }

    /// 电视端暂停 / 继续
    func setPaused(_ p: Bool) {
        guard let d = current else { return }
        paused = p
        Task {
            if p { try? await DLNA.soap(d.controlURL, action: "Pause", body: "") }
            else { try? await DLNA.soap(d.controlURL, action: "Play", body: "<Speed>1</Speed>") }
        }
    }

    /// 电视端跳转（秒）
    func seek(to t: Double) {
        guard let d = current else { return }
        remotePosition = max(0, t)
        Task { try? await DLNA.soap(d.controlURL, action: "Seek", body: "<Unit>REL_TIME</Unit><Target>\(DLNA.hms(max(0, t)))</Target>") }
    }

    /// 控制面板打开期间每 2 秒读一次电视的播放位置（GetPositionInfo）；面板关掉时 stopPolling
    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self, let d = self.current else { return }
                if let x = try? await DLNA.soapResponse(d.controlURL, action: "GetPositionInfo", body: "") {
                    let rel = DLNA.tag("RelTime", in: x).flatMap(DLNA.seconds)
                    let dur = DLNA.tag("TrackDuration", in: x).flatMap(DLNA.seconds)
                    if let r = rel { self.remotePosition = r }
                    if let u = dur, u > 0 { self.remoteDuration = u }
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: 设备描述

    nonisolated static func describe(_ location: String) async -> DLNADevice? {
        guard let url = URL(string: location) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.setValue("NPTV/1.0 UPnP/1.1", forHTTPHeaderField: "User-Agent")
        guard let res = try? await URLSession.shared.data(for: req) else { return nil }
        let data = res.0
        let p = DescParser()
        let xml = XMLParser(data: data)
        xml.delegate = p
        guard xml.parse(), let ctl = p.avControl else { return nil }
        let base = p.urlBase.flatMap { URL(string: $0) } ?? url
        guard let control = URL(string: ctl, relativeTo: base)?.absoluteURL else { return nil }
        let name = p.friendlyName ?? url.host ?? "DLNA"
        return DLNADevice(name: name, model: p.modelName ?? "", controlURL: control)
    }

    // MARK: SOAP

    nonisolated static func soap(_ url: URL, action: String, body: String) async throws {
        _ = try await soapResponse(url, action: action, body: body)
    }

    /// SOAP 调用并返回响应文字
    nonisolated static func soapResponse(_ url: URL, action: String, body: String) async throws -> String {
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        let env = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
            + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
            + "<s:Body><u:\(action) xmlns:u=\"urn:schemas-upnp-org:service:AVTransport:1\"><InstanceID>0</InstanceID>\(body)</u:\(action)></s:Body>"
            + "</s:Envelope>"
        req.httpBody = Data(env.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 300 { throw URLError(.badServerResponse) }
        return String(decoding: data, as: UTF8.self)
    }

    /// 取 XML 里某个标签的文字（不分命名空间前缀）
    nonisolated static func tag(_ name: String, in x: String) -> String? {
        guard let r = x.range(of: "<\(name)>") ?? x.range(of: ":\(name)>"),
              let e = x.range(of: "</", range: r.upperBound..<x.endIndex) else { return nil }
        return String(x[r.upperBound..<e.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// “01:02:03” / “0:02:03.500” → 秒；NOT_IMPLEMENTED 等返回 nil
    nonisolated static func seconds(_ s: String) -> Double? {
        let parts = s.split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + sec
    }

    /// 秒 → “H:MM:SS”（DLNA Seek 的 REL_TIME 格式）
    nonisolated static func hms(_ t: Double) -> String {
        let v = max(0, Int(t))
        return String(format: "%d:%02d:%02d", v / 3600, (v % 3600) / 60, v % 60)
    }

    /// 按地址猜给电视的类型（m3u8 → HLS，mp4，flv；其他 video/*）
    nonisolated static func mime(for url: String) -> String {
        let l = (URL(string: url)?.path ?? url).lowercased()
        if l.hasSuffix(".m3u8") || url.lowercased().contains(".m3u8") { return "application/vnd.apple.mpegurl" }
        if l.hasSuffix(".mp4") || l.hasSuffix(".m4v") { return "video/mp4" }
        if l.hasSuffix(".flv") { return "video/x-flv" }
        if l.hasSuffix(".mkv") { return "video/x-matroska" }
        return "video/*"
    }

    nonisolated static func didl(title: String, url: String, mime: String = "video/*") -> String {
        "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">"
            + "<item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>\(esc(title))</dc:title>"
            + "<upnp:class>object.item.videoItem.videoBroadcast</upnp:class>"
            + "<res protocolInfo=\"http-get:*:\(mime):*\">\(esc(url))</res></item></DIDL-Lite>"
    }

    nonisolated static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

/// 解析设备描述：名称、型号、AVTransport 的 controlURL
final class DescParser: NSObject, XMLParserDelegate {
    var friendlyName: String?
    var modelName: String?
    var urlBase: String?
    var avControl: String?
    private var text = ""
    private var serviceType = ""
    private var controlURL = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        if local(elementName) == "service" { serviceType = ""; controlURL = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local(elementName) {
        case "friendlyName": if friendlyName == nil, !v.isEmpty { friendlyName = v }
        case "modelName": if modelName == nil, !v.isEmpty { modelName = v }
        case "URLBase": if !v.isEmpty { urlBase = v }
        case "serviceType": serviceType = v
        case "controlURL": controlURL = v
        case "service":
            if avControl == nil, serviceType.contains("AVTransport"), !controlURL.isEmpty { avControl = controlURL }
        default: break
        }
        text = ""
    }

    private func local(_ n: String) -> String {
        if let i = n.lastIndex(of: ":") { return String(n[n.index(after: i)...]) }
        return n
    }
}

// MARK: - SSDP

enum SSDP {
    /// 返回设备描述地址（LOCATION）列表
    static func discover(seconds: Double) -> [String] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var ttl: UInt8 = 4
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        let renderer = "urn:schemas-upnp-org:device:MediaRenderer:1"
        let avt = "urn:schemas-upnp-org:service:AVTransport:1"

        func message(_ host: String, _ st: String) -> [UInt8] {
            Array("M-SEARCH * HTTP/1.1\r\nHOST: \(host):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\nUSER-AGENT: iOS UPnP/1.1 NPTV/1.0\r\n\r\n".utf8)
        }

        func send(_ ip: String, _ bytes: [UInt8]) {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = in_port_t(1900).bigEndian
            guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { return }
            bytes.withUnsafeBufferPointer { b in
                withUnsafePointer(to: &a) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                        _ = sendto(fd, b.baseAddress, b.count, 0, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        let hosts = LocalNet.hosts()
        func sendAll() {
            for st in [renderer, avt] { send("239.255.255.250", message("239.255.255.250", st)) }
            for ip in hosts { send(ip, message(ip, renderer)) }
        }

        var locations: [String] = []
        var buf = [UInt8](repeating: 0, count: 4096)
        let start = Date()
        var resent = false
        sendAll()
        while Date().timeIntervalSince(start) < seconds {
            if !resent && Date().timeIntervalSince(start) > 1.2 { resent = true; sendAll() }   // UDP 可能丢包，再发一轮
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { continue }
            let text = String(decoding: buf[0..<n], as: UTF8.self)
            for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("location:") {
                let loc = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                if !loc.isEmpty, !locations.contains(loc) { locations.append(loc) }
            }
        }
        return locations
    }
}

enum LocalNet {
    /// 本机 Wi-Fi 的 IPv4 地址
    static func ipv4() -> String? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        var found: String?
        while let cur = p {
            let i = cur.pointee
            p = i.ifa_next
            guard let sa = i.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(cString: host)
            if s.hasPrefix("169.254.") { continue }
            if name == "en0" { return s }
            if found == nil { found = s }
        }
        return found
    }

    /// 本网段（按 /24）其他地址
    static func hosts() -> [String] {
        guard let ip = ipv4() else { return [] }
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return [] }
        let pre = parts[0...2].joined(separator: ".")
        return (1...254).map { "\(pre).\($0)" }.filter { $0 != ip }
    }
}
