import Foundation
import Network
import CommonCrypto

// 影视秒播加速：手机本地 127.0.0.1 上的小型 HLS 代理。
// 慢的原因：播放器要串行走 主列表 → 子列表 → 密钥 → 第一片 四次往返（每次 1～2 秒），再加内核自己的缓冲。
// 这里提前（打开详情 / 选集时）把这些都取好：
// - 主列表选最高画质的子列表（有分辨率上限时按上限），压平成一个本地播放列表；
// - AES-128 在本地解密（播放列表里不再有 KEY），四个内核都能直接播；SAMPLE-AES 等其他加密不处理（直接播原地址）；
// - 去插播广告：DISCONTINUITY 隔开的、不同主机 / 不同目录、总长 < 90 秒的片段（保守判断，可在设置里关）；
// - 预取：选集后第一时间并发取前几片，播放时保持前方约 30 秒（至少 6 片）、最多 4 个并发；内存缓存上限 200 MB；
// - 拖动进度：请求到哪一片，预取窗口就从哪一片重新开始。
// 主列表 / 子列表返回 403、网页、JSON 时判定“不可用”（交给自动换线路）；超时等无法确认时直接播原地址（不误杀）。

/// 加速准备结果
enum VODAccelResult {
    /// 本地地址（http://127.0.0.1:端口/s/会话/index.m3u8）
    case local(url: String, sid: String)
    /// 明确不可用（原因）
    case bad(String)
    /// 不加速，直接播原地址（原因）
    case passthrough(String)
}

final class VODAccel: @unchecked Sendable {
    static let shared = VODAccel()

    /// 设置：秒播加速（默认开）
    static var enabled: Bool { UserDefaults.standard.object(forKey: "vodAccel") as? Bool ?? true }
    /// 设置：自动跳过插播广告（默认开）
    static var skipAds: Bool { UserDefaults.standard.object(forKey: "vodSkipAds") as? Bool ?? true }

    /// 能不能走本地加速：http(s) 的 m3u8
    static func canAccelerate(_ s: String) -> Bool {
        guard enabled, let u = URL(string: s), let sc = u.scheme?.lowercased(), sc == "http" || sc == "https" else { return false }
        let h = (u.host ?? "").lowercased()
        if h == "127.0.0.1" || h == "localhost" { return false }
        return s.lowercased().contains("m3u8")
    }

    /// 全局分辨率上限（设置 › 分辨率），-1 = 最高
    static func maxHeight() -> Int {
        MaxRes(rawValue: UserDefaults.standard.string(forKey: "maxRes") ?? "")?.height ?? -1
    }

    struct Status {
        /// 起播那一片已经下载好
        var firstReady: Bool
        /// 起播那一片下载用时
        var firstMs: Int?
        /// 起播那一片下载失败
        var firstFailed: Bool
        /// 第一次把视频数据交给播放器的时间
        var servedAt: Date?
    }

    private let q: DispatchQueue
    private let net: URLSession
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var ready = false
    private var loopbackOnly = true
    private var readyWaiters: [(Bool) -> Void] = []
    private var sessions: [String: AccelSession] = [:]
    private var byKey: [String: String] = [:]
    private var loading: [String: [(Double, Bool, String, (VODAccelResult) -> Void)]] = [:]
    private var totalBytes = 0
    private let cap = 200 * 1024 * 1024
    private var counter = 0

    private init() {
        let queue = DispatchQueue(label: "nptv.vod.accel", qos: .userInitiated)
        q = queue
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 6
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 90
        let oq = OperationQueue()
        oq.maxConcurrentOperationCount = 1
        oq.underlyingQueue = queue
        net = URLSession(configuration: c, delegate: nil, delegateQueue: oq)
    }

    // MARK: 对外接口

    /// 准备加速播放。warm = true：只预热（取列表、密钥和前 2 片），不开始持续预取
    func prepare(_ src: String, headers: [String: String], start: Double, warm: Bool, label: String) async -> VODAccelResult {
        await withCheckedContinuation { (c: CheckedContinuation<VODAccelResult, Never>) in
            q.async { self.prepareOnQ(src, headers: headers, start: start, warm: warm, label: label) { c.resume(returning: $0) } }
        }
    }

    /// 当前会话的状态（主线程每 0.5 秒查一次）
    func status(_ sid: String) -> Status? {
        q.sync { () -> Status? in
            guard let s = sessions[sid] else { return nil }
            return Status(firstReady: s.cache[s.startIndex] != nil || s.firstReadyMs != nil,
                          firstMs: s.firstReadyMs, firstFailed: s.firstFailed, servedAt: s.servedAt)
        }
    }

    /// 回到前台：本地服务如果被系统停掉了就重新开（尽量用原端口，正在播的地址不变）
    func wake() {
        q.async {
            if let l = self.listener, case .ready = l.state { return }
            self.ensureListener { _ in }
        }
    }

    /// 退出点播：缓存缩到 50 MB 以内（保留最近的会话，回来接着看还能秒开）
    func shrink() {
        q.async { self.trim(to: 50 * 1024 * 1024) }
    }

    // MARK: 准备

    private func prepareOnQ(_ src: String, headers: [String: String], start: Double, warm: Bool, label: String,
                            done: @escaping (VODAccelResult) -> Void) {
        let maxH = Self.maxHeight()
        let key = src + "|\(maxH)|" + headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        if let sid = byKey[key], let s = sessions[sid] {
            if Date().timeIntervalSince(s.created) < 1800 && s.failedSegs < 6 {
                s.lastAccess = Date()
                let idx = s.index(for: start)
                if warm {
                    if s.warmOnly { s.playhead = idx; s.startIndex = idx; pump(s) }
                } else {
                    s.warmOnly = false
                    s.playhead = idx
                    if s.startIndex != idx { s.startIndex = idx; s.firstReadyMs = nil; s.firstFailed = false }
                    s.firstStart = Date()
                    s.servedAt = nil
                    if s.cache[idx] != nil {
                        VODLog.i("加速", "\(label) 命中预热：起播片段已在本地（第 \(idx + 1)/\(s.segs.count) 片）")
                    }
                    pump(s)
                }
                ensureListener { ok in
                    done(ok ? .local(url: self.localURL(s), sid: s.sid) : .passthrough("本地加速服务没有启动"))
                }
                return
            }
            // 过期 / 失败太多：丢掉重来（地址可能带时效签名）
            drop(s)
        }
        if loading[key] != nil {
            loading[key]?.append((start, warm, label, done))
            return
        }
        loading[key] = []
        guard let u = URL(string: src) else {
            finish(key, src, headers, nil, .passthrough("地址无效"), (start, warm, label, done))
            return
        }
        let t0 = Date()
        get(u, headers: headers, timeout: 8) { d, r, e in
            let ms = VODLog.ms(t0)
            switch Self.judge(d, r, e, u) {
            case .bad(let why):
                VODLog.w("加速", "\(label) 主列表不可用（\(why)）· \(ms) ms · \(VODLog.short(src))")
                self.finish(key, src, headers, nil, .bad(why), (start, warm, label, done))
            case .soft(let why):
                VODLog.w("加速", "\(label) 主列表无法确认（\(why)）· \(ms) ms，直接交给播放内核")
                self.finish(key, src, headers, nil, .passthrough(why), (start, warm, label, done))
            case .text(let t, let final):
                VODLog.i("加速", "\(label) 主列表 \(ms) ms · \(d?.count ?? 0) 字节")
                if t.contains("#EXT-X-STREAM-INF") {
                    let m = Self.parseMaster(t, base: final)
                    guard let v = Self.pick(m.variants, maxH: maxH) else {
                        self.finish(key, src, headers, nil, .bad("主列表里没有子列表"), (start, warm, label, done))
                        return
                    }
                    if let g = v.audio, m.audioGroups.contains(g) {
                        VODLog.i("加速", "\(label) 音轨单独分开，不加速，直接播放")
                        self.finish(key, src, headers, nil, .passthrough("音轨分离"), (start, warm, label, done))
                        return
                    }
                    let t1 = Date()
                    self.get(v.url, headers: headers, timeout: 8) { d2, r2, e2 in
                        let ms2 = VODLog.ms(t1)
                        switch Self.judge(d2, r2, e2, v.url) {
                        case .bad(let why):
                            VODLog.w("加速", "\(label) 子列表不可用（\(why)）· \(ms2) ms · \(VODLog.short(v.url))")
                            self.finish(key, src, headers, nil, .bad("子列表 " + why), (start, warm, label, done))
                        case .soft(let why):
                            VODLog.w("加速", "\(label) 子列表无法确认（\(why)）· \(ms2) ms，直接交给播放内核")
                            self.finish(key, src, headers, nil, .passthrough(why), (start, warm, label, done))
                        case .text(let t2, let final2):
                            let res = v.h > 0 ? "\(v.h)p" : "未知分辨率"
                            VODLog.i("加速", "\(label) 子列表 \(ms2) ms · \(d2?.count ?? 0) 字节 · 选 \(res) / \(v.bw / 1000) kbps（共 \(m.variants.count) 档）")
                            self.media(key, src, headers, t2, final2, (start, warm, label, done))
                        }
                    }
                } else {
                    self.media(key, src, headers, t, final, (start, warm, label, done))
                }
            }
        }
    }

    private func media(_ key: String, _ src: String, _ headers: [String: String], _ text: String, _ base: URL,
                       _ req: (Double, Bool, String, (VODAccelResult) -> Void)) {
        let label = req.2
        let m = Self.parseMedia(text, base: base)
        if let why = m.unsupported {
            VODLog.i("加速", "\(label) 不加速（\(why)），直接播放")
            finish(key, src, headers, nil, .passthrough(why), req)
            return
        }
        guard !m.segs.isEmpty else {
            finish(key, src, headers, nil, .bad("播放列表是空的"), req)
            return
        }
        var segs = m.segs
        if Self.skipAds {
            let r = Self.stripAds(segs)
            if !r.removed.isEmpty {
                let total = r.removed.reduce(0.0) { $0 + $1.dur }
                let detail = r.removed.map { "\($0.count) 片 \(String(format: "%.1f", $0.dur)) 秒 @\($0.host)" }.joined(separator: "，")
                VODLog.i("去广告", "\(label) 去掉 \(r.removed.count) 段插播广告，共 \(String(format: "%.1f", total)) 秒：\(detail)")
                segs = r.kept
            }
        }
        counter += 1
        let sid = String(counter, radix: 36) + String(Int(Date().timeIntervalSince1970) % 100000, radix: 36)
        let s = AccelSession(sid: sid, key: key, headers: headers, label: label)
        s.segs = segs
        s.maps = m.maps
        s.fmp4 = !m.maps.isEmpty
        s.playlist = Self.buildPlaylist(segs, fmp4: s.fmp4)
        sessions[sid] = s
        byKey[key] = sid
        dropOldSessions()
        let dur = segs.reduce(0.0) { $0 + $1.dur }
        let enc = segs.contains { $0.key != nil }
        VODLog.i("加速", "\(label) 本地播放列表：\(segs.count) 片 · 共 \(Self.clock(dur))" + (enc ? " · AES-128 在本地解密" : "") + (s.fmp4 ? " · fMP4" : ""))
        // 密钥提前取
        if let k = segs.first(where: { $0.key != nil })?.key { fetchKey(s, k.url) { _ in } }
        finish(key, src, headers, s, nil, req)
    }

    /// 结束加载：成功就让所有等待者走“已有会话”的路径；失败就把结果给所有等待者
    private func finish(_ key: String, _ src: String, _ headers: [String: String], _ s: AccelSession?, _ fail: VODAccelResult?,
                        _ req: (Double, Bool, String, (VODAccelResult) -> Void)) {
        let waiters = [req] + (loading[key] ?? [])
        loading[key] = nil
        for w in waiters {
            if s != nil {
                prepareOnQ(src, headers: headers, start: w.0, warm: w.1, label: w.2, done: w.3)
            } else {
                w.3(fail ?? .passthrough("未知原因"))
            }
        }
    }

    private func localURL(_ s: AccelSession) -> String {
        "http://127.0.0.1:\(port)/s/\(s.sid)/index.m3u8"
    }

    private func drop(_ s: AccelSession) {
        for (_, d) in s.cache { totalBytes -= d.count }
        s.cache = [:]
        sessions[s.sid] = nil
        if byKey[s.key] == s.sid { byKey[s.key] = nil }
    }

    /// 最多保留 8 个会话
    private func dropOldSessions() {
        guard sessions.count > 8 else { return }
        let old = sessions.values.sorted { $0.lastAccess < $1.lastAccess }
        for s in old.prefix(sessions.count - 8) { drop(s) }
    }

    // MARK: 预取 / 下载

    private func pump(_ s: AccelSession) {
        guard !s.segs.isEmpty, sessions[s.sid] != nil else { return }
        let ahead = s.warmOnly ? 2 : aheadCount(s, from: s.playhead)
        let maxPar = s.warmOnly ? 2 : 4
        let end = min(s.segs.count, s.playhead + ahead)
        var i = max(0, s.playhead)
        let now = Date()
        while i < end && s.active < maxPar {
            if s.cache[i] == nil && !s.inflight.contains(i) {
                if let f = s.failedAt[i], now.timeIntervalSince(f) < 5 { i += 1; continue }
                download(s, i)
            }
            i += 1
        }
    }

    /// 前方预取多少片：约 30 秒，至少 6 片，最多 30 片
    private func aheadCount(_ s: AccelSession, from i: Int) -> Int {
        var n = 0, d = 0.0, j = max(0, i)
        while j < s.segs.count && n < 30 && (n < 6 || d < 30) {
            d += s.segs[j].dur
            n += 1
            j += 1
        }
        return max(n, 1)
    }

    private func download(_ s: AccelSession, _ i: Int, attempt: Int = 0) {
        guard s.segs.indices.contains(i) else { return }
        s.inflight.insert(i)
        s.active += 1
        let g = s.segs[i]
        let t0 = Date()
        get(g.url, headers: s.headers, timeout: 15) { [weak self] d, r, e in
            guard let self = self else { return }
            s.active = max(0, s.active - 1)
            let code = r?.statusCode ?? 0
            if e == nil, (200..<300).contains(code), let d = d, !d.isEmpty, !Self.looksText(d) {
                self.decode(s, g, d) { out in
                    guard let out = out else { self.segFailed(s, i, attempt, "解密失败"); return }
                    s.inflight.remove(i)
                    s.failedAt[i] = nil
                    guard self.sessions[s.sid] != nil else { return }
                    self.store(s, i, out)
                    if i == s.startIndex && s.firstReadyMs == nil {
                        let ms = max(1, VODLog.ms(s.firstStart))
                        let dl = max(1, VODLog.ms(t0))
                        s.firstReadyMs = ms
                        let mbps = Double(d.count) * 8 / Double(dl) / 1000
                        VODLog.i("测速", "\(s.label) 首片就绪 \(ms) ms（下载 \(dl) ms · \(d.count / 1024) KB · \(String(format: "%.1f", mbps)) Mbps）")
                    }
                    let ws = s.waiters.removeValue(forKey: i) ?? []
                    ws.forEach { $0(out) }
                    self.pump(s)
                }
            } else {
                let why: String
                if let e = e as? URLError { why = "网络错误 \(e.code.rawValue)" }
                else if e != nil { why = "网络错误" }
                else if !(200..<300).contains(code) { why = "HTTP \(code)" }
                else { why = "内容异常" }
                self.segFailed(s, i, attempt, why)
            }
        }
    }

    private func segFailed(_ s: AccelSession, _ i: Int, _ attempt: Int, _ why: String) {
        if attempt < 2 && sessions[s.sid] != nil {
            // 很快重试（保持 inflight，别的请求不会重复下载）
            q.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.download(s, i, attempt: attempt + 1)
            }
            return
        }
        s.inflight.remove(i)
        s.failedAt[i] = Date()
        s.failedSegs += 1
        if i == s.startIndex && s.firstReadyMs == nil { s.firstFailed = true }
        VODLog.w("加速", "\(s.label) 第 \(i + 1) 片下载失败（\(why)），已重试 2 次")
        let ws = s.waiters.removeValue(forKey: i) ?? []
        ws.forEach { $0(nil) }
        pump(s)
    }

    /// 解密 + 去掉伪装的图片头
    private func decode(_ s: AccelSession, _ g: AccelSession.Seg, _ d: Data, done: @escaping (Data?) -> Void) {
        guard let k = g.key else {
            done(s.fmp4 ? d : Self.fixTS(d))
            return
        }
        fetchKey(s, k.url) { kd in
            guard let kd = kd else { done(nil); return }
            let iv = k.iv ?? Self.ivFrom(g.seq)
            guard let out = Self.decrypt(d, key: kd, iv: iv) else { done(nil); return }
            done(s.fmp4 ? out : Self.fixTS(out))
        }
    }

    private func fetchKey(_ s: AccelSession, _ u: URL, done: @escaping (Data?) -> Void) {
        if let k = s.keys[u] { done(k); return }
        if s.keyWaiters[u] != nil { s.keyWaiters[u]?.append(done); return }
        s.keyWaiters[u] = [done]
        let t0 = Date()
        get(u, headers: s.headers, timeout: 10) { d, r, e in
            let code = r?.statusCode ?? 0
            var key: Data?
            if e == nil, (200..<300).contains(code), let d = d {
                if d.count == 16 {
                    key = d
                } else if d.count == 32, let txt = String(data: d, encoding: .ascii), let h = Self.hexData(txt), h.count == 16 {
                    key = h   // 少数源用十六进制文字给密钥
                }
            }
            if let k = key {
                s.keys[u] = k
                VODLog.i("加速", "\(s.label) 密钥 \(VODLog.ms(t0)) ms")
            } else {
                VODLog.w("加速", "\(s.label) 密钥获取失败（" + (e != nil ? "网络错误" : "HTTP \(code) · \(d?.count ?? 0) 字节") + "）")
            }
            let ws = s.keyWaiters.removeValue(forKey: u) ?? []
            ws.forEach { $0(key) }
        }
    }

    private func store(_ s: AccelSession, _ i: Int, _ d: Data) {
        if let old = s.cache[i] { totalBytes -= old.count }
        s.cache[i] = d
        totalBytes += d.count
        if totalBytes > cap { trim(to: cap * 8 / 10) }
    }

    /// 缓存超限：先清最久没用的会话，再清当前会话里离播放位置最远的片段（前方预取窗口内的不清）
    private func trim(to limit: Int) {
        guard totalBytes > limit else { return }
        let ordered = sessions.values.sorted { $0.lastAccess < $1.lastAccess }
        for s in ordered.dropLast() {
            for (k, d) in s.cache {
                s.cache[k] = nil
                totalBytes -= d.count
                if totalBytes <= limit { return }
            }
        }
        guard let cur = ordered.last else { return }
        let keep = cur.playhead...(cur.playhead + aheadCount(cur, from: cur.playhead))
        let keys = cur.cache.keys.filter { !keep.contains($0) }.sorted { abs($0 - cur.playhead) > abs($1 - cur.playhead) }
        for k in keys {
            if let d = cur.cache.removeValue(forKey: k) { totalBytes -= d.count }
            if totalBytes <= limit { return }
        }
    }

    private func get(_ u: URL, headers: [String: String], timeout: TimeInterval,
                     done: @escaping (Data?, HTTPURLResponse?, Error?) -> Void) {
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if r.value(forHTTPHeaderField: "User-Agent") == nil { r.setValue(VODService.userAgent, forHTTPHeaderField: "User-Agent") }
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        net.dataTask(with: r) { d, resp, e in done(d, resp as? HTTPURLResponse, e) }.resume()
    }

    // MARK: 本地 HTTP 服务

    private func ensureListener(_ done: @escaping (Bool) -> Void) {
        if ready, let l = listener, case .ready = l.state { done(true); return }
        readyWaiters.append(done)
        guard readyWaiters.count == 1 else { return }
        startListener(preferred: port)
    }

    private func flushReady(_ ok: Bool) {
        let ws = readyWaiters
        readyWaiters = []
        ws.forEach { $0(ok) }
    }

    private func startListener(preferred: UInt16) {
        listener?.cancel()
        listener = nil
        ready = false
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        if loopbackOnly { p.requiredInterfaceType = .loopback }
        let l: NWListener
        do {
            if preferred > 0, let np = NWEndpoint.Port(rawValue: preferred) {
                l = try NWListener(using: p, on: np)
            } else {
                l = try NWListener(using: p, on: .any)
            }
        } catch {
            if preferred > 0 { startListener(preferred: 0); return }
            if loopbackOnly { loopbackOnly = false; startListener(preferred: 0); return }
            VODLog.e("加速", "本地加速服务无法启动（\(error)）")
            flushReady(false)
            return
        }
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self = self, let l = l, l === self.listener else { return }
            switch st {
            case .ready:
                self.port = l.port?.rawValue ?? 0
                self.ready = true
                VODLog.i("加速", "本地加速服务已启动 · 端口 \(self.port)")
                self.flushReady(true)
            case .failed(let e):
                VODLog.w("加速", "本地加速服务出错（\(e)）")
                self.ready = false
                l.cancel()
                self.listener = nil
                guard !self.readyWaiters.isEmpty else { return }
                if preferred > 0 { self.startListener(preferred: 0) }
                else if self.loopbackOnly { self.loopbackOnly = false; self.startListener(preferred: 0) }
                else { self.flushReady(false) }
            case .cancelled:
                self.ready = false
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener = l
        l.start(queue: q)
        q.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, !self.ready, !self.readyWaiters.isEmpty else { return }
            VODLog.w("加速", "本地加速服务 3 秒没有就绪，本次不加速")
            self.flushReady(false)
        }
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: q)
        receive(c, Data())
    }

    private func receive(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] d, _, complete, err in
            guard let self = self else { c.cancel(); return }
            var b = buf
            if let d = d { b.append(d) }
            if let r = b.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(c, String(decoding: b[b.startIndex..<r.lowerBound], as: UTF8.self))
            } else if err != nil || complete || b.count > 32768 {
                c.cancel()
            } else {
                self.receive(c, b)
            }
        }
    }

    private func handle(_ c: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { send(c, status: "400 Bad Request", type: "text/plain", Data(), range: nil, head: false); return }
        let isHead = parts[0].uppercased() == "HEAD"
        let path = String(parts[1]).components(separatedBy: "?")[0]
        var range: (Int, Int?)?
        for l in lines.dropFirst() where l.lowercased().hasPrefix("range:") {
            range = Self.parseRange(String(l.dropFirst(6)))
        }
        let comps = path.split(separator: "/").map(String.init)
        guard comps.count == 3, comps[0] == "s", let s = sessions[comps[1]] else {
            send(c, status: "404 Not Found", type: "text/plain", Data(), range: nil, head: isHead)
            return
        }
        s.lastAccess = Date()
        let file = comps[2]
        if file == "index.m3u8" {
            send(c, status: "200 OK", type: "application/vnd.apple.mpegurl", Data(s.playlist.utf8), range: nil, head: isHead)
            return
        }
        if file.hasPrefix("m"), file.hasSuffix(".mp4"), let k = Int(file.dropFirst().dropLast(4)), s.maps.indices.contains(k) {
            mapData(s, k) { [weak self] d in
                guard let self = self else { return }
                if let d = d { self.send(c, status: "200 OK", type: "video/mp4", d, range: range, head: isHead) }
                else { self.send(c, status: "502 Bad Gateway", type: "text/plain", Data(), range: nil, head: isHead) }
            }
            return
        }
        guard let n = file.split(separator: ".").first, let i = Int(n), s.segs.indices.contains(i) else {
            send(c, status: "404 Not Found", type: "text/plain", Data(), range: nil, head: isHead)
            return
        }
        segment(s, i) { [weak self] d in
            guard let self = self else { return }
            guard let d = d else {
                self.send(c, status: "502 Bad Gateway", type: "text/plain", Data(), range: nil, head: isHead)
                return
            }
            if s.servedAt == nil { s.servedAt = Date() }
            self.send(c, status: "200 OK", type: s.fmp4 ? "video/mp4" : "video/mp2t", d, range: range, head: isHead)
        }
    }

    private func segment(_ s: AccelSession, _ i: Int, done: @escaping (Data?) -> Void) {
        s.warmOnly = false
        s.playhead = i
        if let d = s.cache[i] {
            done(d)
            pump(s)
            return
        }
        s.waiters[i, default: []].append(done)
        if !s.inflight.contains(i) {
            // 播放器要的这一片优先下载（不受并发上限限制）
            s.failedAt[i] = nil
            download(s, i)
        }
        pump(s)
    }

    private func mapData(_ s: AccelSession, _ k: Int, done: @escaping (Data?) -> Void) {
        if let d = s.mapCache[k] { done(d); return }
        get(s.maps[k], headers: s.headers, timeout: 10) { d, r, e in
            if e == nil, (200..<300).contains(r?.statusCode ?? 0), let d = d, !d.isEmpty {
                s.mapCache[k] = d
                done(d)
            } else {
                done(nil)
            }
        }
    }

    private func send(_ c: NWConnection, status: String, type: String, _ data: Data, range: (Int, Int?)?, head: Bool) {
        var body = data
        var st = status
        var extra = ""
        if let rg = range, status.hasPrefix("200"), rg.0 >= 0, rg.0 < data.count {
            let a = rg.0, b = rg.1
            let e = min(b ?? (data.count - 1), data.count - 1)
            if e >= a {
                body = data.subdata(in: (data.startIndex + a)..<(data.startIndex + e + 1))
                st = "206 Partial Content"
                extra = "Content-Range: bytes \(a)-\(e)/\(data.count)\r\n"
            }
        }
        let h = "HTTP/1.1 \(st)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nAccept-Ranges: bytes\r\n\(extra)Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
        var out = Data(h.utf8)
        if !head { out.append(body) }
        c.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            c.cancel()
        })
    }

    // MARK: 播放列表解析（纯函数）

    struct Variant {
        var url: URL
        var bw: Int
        var h: Int
        var audio: String?
    }

    struct Media {
        var segs: [AccelSession.Seg]
        var maps: [URL]
        var unsupported: String?
    }

    private enum Fetched {
        case text(String, URL)
        case bad(String)
        case soft(String)
    }

    private static func judge(_ d: Data?, _ r: HTTPURLResponse?, _ e: Error?, _ u: URL) -> Fetched {
        if let e = e as? URLError {
            if VODService.isTLS(e.code) { return .bad("TLS 错误 \(e.code.rawValue)") }
            switch e.code {
            case .cannotFindHost, .dnsLookupFailed: return .bad("域名无法解析")
            case .cannotConnectToHost: return .bad("连不上服务器")
            case .timedOut: return .soft("超时")
            default: return .soft("网络错误 \(e.code.rawValue)")
            }
        }
        if e != nil { return .soft("网络错误") }
        guard let r = r else { return .soft("没有响应") }
        guard (200..<300).contains(r.statusCode) else { return .bad("HTTP \(r.statusCode)") }
        guard let d = d, !d.isEmpty else { return .bad("空内容") }
        let raw = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1) ?? ""
        let t = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if t.hasPrefix("#EXTM3U") { return .text(t, r.url ?? u) }
        if t.hasPrefix("{") || t.hasPrefix("[") { return .bad("返回 JSON") }
        if t.hasPrefix("<") { return .bad("返回网页") }
        return .soft("不是 m3u8 播放列表")
    }

    /// 属性列表：KEY=VALUE,KEY="VALUE,带逗号"
    static func attrs(_ line: String) -> [String: String] {
        guard let c = line.firstIndex(of: ":") else { return [:] }
        var out: [String: String] = [:]
        var key = "", val = "", inKey = true, inQuote = false
        for ch in line[line.index(after: c)...] {
            if inKey {
                if ch == "=" { inKey = false } else if ch != "," { key.append(ch) }
            } else if ch == "\"" {
                inQuote.toggle()
            } else if ch == "," && !inQuote {
                out[key.trimmingCharacters(in: .whitespaces).uppercased()] = val
                key = ""; val = ""; inKey = true
            } else {
                val.append(ch)
            }
        }
        if !key.isEmpty { out[key.trimmingCharacters(in: .whitespaces).uppercased()] = val }
        return out
    }

    private static func resolveURL(_ s: String, base: URL) -> URL? {
        if let u = URL(string: s, relativeTo: base) { return u.absoluteURL }
        let esc = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        return URL(string: esc, relativeTo: base)?.absoluteURL
    }

    static func parseMaster(_ t: String, base: URL) -> (variants: [Variant], audioGroups: Set<String>) {
        var vs: [Variant] = []
        var groups = Set<String>()
        var pending: [String: String]?
        for raw in t.components(separatedBy: .newlines) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            if l.hasPrefix("#EXT-X-STREAM-INF") { pending = attrs(l); continue }
            if l.hasPrefix("#EXT-X-MEDIA:") {
                let a = attrs(l)
                if a["TYPE"]?.uppercased() == "AUDIO", a["URI"] != nil, let g = a["GROUP-ID"] { groups.insert(g) }
                continue
            }
            if l.hasPrefix("#") { continue }
            if let a = pending, let u = resolveURL(l, base: base) {
                let res = (a["RESOLUTION"] ?? "").lowercased()
                let h = Int(res.split(separator: "x").last ?? "") ?? 0
                vs.append(Variant(url: u, bw: Int(a["BANDWIDTH"] ?? "") ?? 0, h: h, audio: a["AUDIO"]))
            }
            pending = nil
        }
        return (vs, groups)
    }

    /// 选子列表：画质优先（最高分辨率，同分辨率取最高码率）；有分辨率上限时取不超过上限的最高一档
    static func pick(_ vs: [Variant], maxH: Int) -> Variant? {
        let sorted = vs.sorted { ($0.h, $0.bw) < ($1.h, $1.bw) }
        if maxH > 0 {
            if let v = sorted.last(where: { $0.h > 0 && $0.h <= maxH }) { return v }
            if sorted.allSatisfy({ $0.h == 0 }) { return sorted.last }
            return sorted.first
        }
        return sorted.last
    }

    static func parseMedia(_ t: String, base: URL) -> Media {
        var segs: [AccelSession.Seg] = []
        var maps: [URL] = []
        var key: AccelSession.KeyRef?
        var seq0 = 0
        var dur = 0.0
        var disc = false
        var endlist = false
        var unsupported: String?
        var curMap: Int?
        for raw in t.components(separatedBy: .newlines) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            if l.hasPrefix("#") {
                if l.hasPrefix("#EXTINF:") {
                    let v = l.dropFirst(8).split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map { String($0) } ?? ""
                    dur = Double(v.trimmingCharacters(in: .whitespaces)) ?? 0
                } else if l.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                    seq0 = Int(l.dropFirst(22).trimmingCharacters(in: .whitespaces)) ?? 0
                } else if l.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                    // 忽略
                } else if l.hasPrefix("#EXT-X-DISCONTINUITY") {
                    disc = true
                } else if l.hasPrefix("#EXT-X-KEY:") {
                    let a = attrs(l)
                    let m = (a["METHOD"] ?? "NONE").uppercased()
                    if m == "NONE" {
                        key = nil
                    } else if m == "AES-128", let uri = a["URI"], let ku = resolveURL(uri, base: base) {
                        if let kf = a["KEYFORMAT"], kf.lowercased() != "identity" { unsupported = "密钥格式 \(kf)" }
                        key = AccelSession.KeyRef(url: ku, iv: a["IV"].flatMap { hexData($0) })
                    } else {
                        unsupported = "加密方式 \(m)"
                    }
                } else if l.hasPrefix("#EXT-X-MAP:") {
                    let a = attrs(l)
                    if a["BYTERANGE"] != nil { unsupported = "MAP 分段" }
                    if let uri = a["URI"], let mu = resolveURL(uri, base: base) {
                        maps.append(mu)
                        curMap = maps.count - 1
                    }
                } else if l.hasPrefix("#EXT-X-BYTERANGE") {
                    unsupported = "BYTERANGE 分段"
                } else if l.hasPrefix("#EXT-X-ENDLIST") {
                    endlist = true
                } else if l.hasPrefix("#EXT-X-STREAM-INF") {
                    unsupported = "多层主列表"
                }
                continue
            }
            guard let u = resolveURL(l, base: base) else { dur = 0; disc = false; continue }
            segs.append(AccelSession.Seg(url: u, dur: dur, key: key, disc: disc, seq: seq0 + segs.count, map: curMap))
            dur = 0
            disc = false
        }
        if unsupported == nil, !maps.isEmpty, segs.contains(where: { $0.key != nil }) { unsupported = "加密的 fMP4" }
        if unsupported == nil, !endlist { unsupported = "直播列表（没有结束标记）" }
        return Media(segs: segs, maps: maps, unsupported: unsupported)
    }

    private static func host(_ u: URL) -> String { (u.host ?? "").lowercased() }
    private static func dir(_ u: URL) -> String { host(u) + u.deletingLastPathComponent().path }

    /// 去插播广告：DISCONTINUITY 隔开的一段，全部来自“非主要主机”或“非主要目录”，且总长 < 90 秒、不到全片 20%
    static func stripAds(_ segs: [AccelSession.Seg]) -> (kept: [AccelSession.Seg], removed: [(count: Int, dur: Double, host: String)]) {
        guard segs.count > 4 else { return (segs, []) }
        var runs: [Range<Int>] = []
        var s0 = 0
        for i in segs.indices where i > 0 && segs[i].disc {
            runs.append(s0..<i)
            s0 = i
        }
        runs.append(s0..<segs.count)
        guard runs.count > 1 else { return (segs, []) }
        let total = segs.reduce(0.0) { $0 + $1.dur }
        guard total > 0 else { return (segs, []) }
        var hostDur: [String: Double] = [:]
        var dirDur: [String: Double] = [:]
        for g in segs {
            hostDur[host(g.url), default: 0] += g.dur
            dirDur[dir(g.url), default: 0] += g.dur
        }
        guard let mh = hostDur.max(by: { $0.value < $1.value }), let md = dirDur.max(by: { $0.value < $1.value }) else { return (segs, []) }
        let hostRule = mh.value >= total * 0.8
        let dirRule = md.value >= total * 0.8
        guard hostRule || dirRule else { return (segs, []) }
        var drop = Set<Int>()
        var removed: [(count: Int, dur: Double, host: String)] = []
        for r in runs {
            let d = segs[r].reduce(0.0) { $0 + $1.dur }
            guard d < 90, d < total * 0.2 else { continue }
            let foreignHost = hostRule && segs[r].allSatisfy { host($0.url) != mh.key }
            let foreignDir = dirRule && segs[r].allSatisfy { dir($0.url) != md.key }
            guard foreignHost || foreignDir else { continue }
            removed.append((count: r.count, dur: d, host: host(segs[r.lowerBound].url)))
            for i in r { drop.insert(i) }
        }
        guard !drop.isEmpty else { return (segs, []) }
        var kept: [AccelSession.Seg] = []
        var gap = false
        for (i, g) in segs.enumerated() {
            if drop.contains(i) { gap = true; continue }
            var x = g
            if gap { x.disc = true; gap = false }
            if kept.isEmpty { x.disc = false }
            kept.append(x)
        }
        return (kept, removed)
    }

    static func buildPlaylist(_ segs: [AccelSession.Seg], fmp4: Bool) -> String {
        let maxd = segs.map { $0.dur }.max() ?? 10
        var out = "#EXTM3U\n#EXT-X-VERSION:\(fmp4 ? 7 : 3)\n#EXT-X-TARGETDURATION:\(max(1, Int(ceil(maxd))))\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MEDIA-SEQUENCE:0\n"
        var lastMap: Int?
        for (i, g) in segs.enumerated() {
            if g.disc && i > 0 { out += "#EXT-X-DISCONTINUITY\n" }
            if let m = g.map, m != lastMap {
                out += "#EXT-X-MAP:URI=\"m\(m).mp4\"\n"
                lastMap = m
            }
            out += String(format: "#EXTINF:%.3f,\n", g.dur)
            out += "\(i)" + (fmp4 ? ".m4s" : ".ts") + "\n"
        }
        out += "#EXT-X-ENDLIST\n"
        return out
    }

    /// 时长文字（日志用）
    static func clock(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "--:--" }
        let x = Int(t)
        return x >= 3600 ? String(format: "%d:%02d:%02d", x / 3600, (x % 3600) / 60, x % 60) : String(format: "%02d:%02d", x / 60, x % 60)
    }

    static func hexData(_ s: String) -> Data? {
        var h = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.lowercased().hasPrefix("0x") { h = String(h.dropFirst(2)) }
        if h.count % 2 == 1 { h = "0" + h }
        var d = Data()
        var i = h.startIndex
        while i < h.endIndex {
            let j = h.index(i, offsetBy: 2)
            guard let b = UInt8(h[i..<j], radix: 16) else { return nil }
            d.append(b)
            i = j
        }
        if d.count < 16 { d = Data(repeating: 0, count: 16 - d.count) + d }
        return d.count == 16 ? d : nil
    }

    /// 没写 IV 时用媒体序号（16 字节大端）
    static func ivFrom(_ seq: Int) -> Data {
        var d = Data(repeating: 0, count: 16)
        var v = UInt64(max(0, seq))
        for i in stride(from: 15, through: 8, by: -1) {
            d[i] = UInt8(v & 0xff)
            v >>= 8
        }
        return d
    }

    static func decrypt(_ d: Data, key: Data, iv: Data) -> Data? {
        guard key.count == 16, iv.count == 16, !d.isEmpty, d.count % 16 == 0 else { return nil }
        if let out = crypt(d, key: key, iv: iv, options: CCOptions(kCCOptionPKCS7Padding)) { return out }
        // 少数源最后一块没有标准填充：不去填充再试
        return crypt(d, key: key, iv: iv, options: 0)
    }

    private static func crypt(_ d: Data, key: Data, iv: Data, options: CCOptions) -> Data? {
        let cap = d.count + kCCBlockSizeAES128
        var out = Data(count: cap)
        var moved = 0
        let st: CCCryptorStatus = out.withUnsafeMutableBytes { ob in
            d.withUnsafeBytes { ib in
                key.withUnsafeBytes { kb in
                    iv.withUnsafeBytes { vb in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), options,
                                kb.baseAddress, key.count, vb.baseAddress,
                                ib.baseAddress, d.count, ob.baseAddress, cap, &moved)
                    }
                }
            }
        }
        guard st == CCCryptorStatus(kCCSuccess) else { return nil }
        out.count = moved
        return out
    }

    /// 有的源把 TS 片段伪装成图片（前面加 PNG/JPG 头）：找到 TS 同步字节（0x47，每 188 字节一个）从那里开始
    static func fixTS(_ d: Data) -> Data {
        guard d.count > 564, d[d.startIndex] != 0x47 else { return d }
        let n = min(d.count - 377, 65536)
        let start: Int? = d.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Int? in
            var i = 0
            while i < n {
                if p[i] == 0x47 && p[i + 188] == 0x47 && p[i + 376] == 0x47 { return i }
                i += 1
            }
            return nil
        }
        guard let s = start, s > 0 else { return d }
        return d.subdata(in: (d.startIndex + s)..<d.endIndex)
    }

    /// 片段内容其实是网页 / JSON（防盗链、过期）
    static func looksText(_ d: Data) -> Bool {
        guard d.count < 200_000, let f = d.first(where: { $0 != 0x20 && $0 != 0x0a && $0 != 0x0d && $0 != 0x09 }) else { return false }
        return f == UInt8(ascii: "<") || f == UInt8(ascii: "{")
    }

    static func parseRange(_ v: String) -> (Int, Int?)? {
        let t = v.trimmingCharacters(in: .whitespaces).lowercased()
        guard t.hasPrefix("bytes=") else { return nil }
        let r = t.dropFirst(6).split(separator: ",").first.map { String($0) } ?? ""
        let p = r.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        guard p.count == 2, let a = Int(p[0]) else { return nil }
        return (a, Int(p[1]))
    }
}

/// 一个加速会话（一个播放地址）。只在 VODAccel 的队列上访问
final class AccelSession {
    struct KeyRef {
        var url: URL
        var iv: Data?
    }

    struct Seg {
        var url: URL
        var dur: Double
        var key: KeyRef?
        var disc: Bool
        /// 原播放列表里的媒体序号（没写 IV 时用它算 IV）
        var seq: Int
        var map: Int?
    }

    let sid: String
    let key: String
    let headers: [String: String]
    let label: String
    var segs: [Seg] = []
    var maps: [URL] = []
    var fmp4 = false
    var playlist = ""
    var cache: [Int: Data] = [:]
    var mapCache: [Int: Data] = [:]
    var inflight = Set<Int>()
    var failedAt: [Int: Date] = [:]
    var waiters: [Int: [(Data?) -> Void]] = [:]
    var keys: [URL: Data] = [:]
    var keyWaiters: [URL: [(Data?) -> Void]] = [:]
    var active = 0
    var playhead = 0
    var startIndex = 0
    var warmOnly = true
    let created = Date()
    var lastAccess = Date()
    var firstStart = Date()
    var firstReadyMs: Int?
    var firstFailed = false
    var servedAt: Date?
    var failedSegs = 0

    init(sid: String, key: String, headers: [String: String], label: String) {
        self.sid = sid
        self.key = key
        self.headers = headers
        self.label = label
    }

    /// 第 start 秒所在的片段
    func index(for start: Double) -> Int {
        guard start > 1 else { return 0 }
        var t = 0.0
        for (i, g) in segs.enumerated() {
            if t + g.dur > start { return i }
            t += g.dur
        }
        return max(0, segs.count - 1)
    }
}

// MARK: 预热

enum VODPreload {
    /// 预热一集：解析地址（结果缓存 10 分钟）→ 取列表、密钥和前 2 片。返回加速会话 id
    @discardableResult
    static func warm(_ raw: String, parses: [VODParse], source: VODSource?, flag: String, start: Double) async -> String? {
        guard VODAccel.enabled else { return nil }
        let r = await VODService.resolveCached(raw, parses: parses, source: source, flag: flag)
        guard case .media(let m) = r, VODAccel.canAccelerate(m.url) else { return nil }
        let a = await VODAccel.shared.prepare(m.url, headers: m.headers, start: start, warm: true, label: flag)
        if case .local(_, let sid) = a { return sid }
        return nil
    }

    /// 后台预热（不等结果）
    static func warmInBackground(_ raw: String, parses: [VODParse], source: VODSource?, flag: String, start: Double) {
        guard VODAccel.enabled else { return }
        Task.detached(priority: .utility) {
            _ = await VODPreload.warm(raw, parses: parses, source: source, flag: flag, start: start)
        }
    }
}
