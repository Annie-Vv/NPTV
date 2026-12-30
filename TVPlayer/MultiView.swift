import SwiftUI
import UIKit
import MobileVLCKit

// 2.5.0 L1 多画面同看：2 或 4 个频道同时播放。
// - 每个格子自己一个 VLCMediaPlayer，换台 / 关闭都换新播放器，旧的交给 VLCReaper 在后台 stop / 销毁（主线程不等 VLC）
// - 只有选中的格子出声（白框），其他格子静音
// - 双击格子全屏看这一个，其他格子先停掉（省电），再双击回到多画面时重新连上
// - 自适应（多档）线路选低一档：4 格 ≤720p，2 格 ≤1080p
// - 简单换线：出错或 10 秒没画面，换这个频道的下一条线路
// - 画面按原比例完整显示，不裁切

@MainActor
final class MultiTile: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    enum Phase: Equatable { case empty, connecting, playing, failed }

    let id = UUID()
    @Published private(set) var channel: Channel?
    @Published private(set) var line = 0
    @Published private(set) var phase: Phase = .empty
    @Published private(set) var muted = true
    /// 格子的画面容器（里面放当前播放器的 drawable）
    let view = UIView()
    var maxHeight = 720

    private var player: VLCMediaPlayer?
    private var holder: UIView?
    private var startedAt = Date()
    private var lastFrame = Date.distantPast
    private var tried = Set<Int>()
    private var suspended = false

    override init() {
        super.init()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.clipsToBounds = true
    }

    func play(_ c: Channel, line l: Int? = nil) {
        channel = c
        tried = []
        suspended = false
        let pref = l ?? 0
        line = min(max(pref, 0), max(c.urls.count - 1, 0))
        startCurrent()
    }

    private func startCurrent() {
        guard let c = channel, c.urls.indices.contains(line), let url = URL(string: c.urls[line]) else {
            retire()
            phase = channel == nil ? .empty : .failed
            return
        }
        tried.insert(line)
        retire()
        let h = UIView(frame: view.bounds)
        h.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        h.isUserInteractionEnabled = false
        view.addSubview(h)
        holder = h
        let p = VLCMediaPlayer()
        p.drawable = h
        p.delegate = self
        let m = VLCMedia(url: url)
        let hdr = c.headers[c.urls[line]] ?? [:]
        func header(_ n: String) -> String? { hdr.first { $0.key.lowercased() == n.lowercased() }?.value }
        var opts: [String: Any] = [
            "network-caching": 1500,
            "live-caching": 1500,
            "http-reconnect": true,
            "codec": "videotoolbox,avcodec,all",
            "adaptive-logic": "highest",
            "preferred-resolution": maxHeight,
            "adaptive-maxheight": maxHeight,
            "avcodec-corrupted": false,
            "deinterlace": -1,
            "deinterlace-mode": "yadif2x",
            "spu": false,                    // 2.6.0：不显示字幕
            "sub-autodetect-file": false,
            "http-user-agent": header("User-Agent") ?? "AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)",
        ]
        if let r = header("Referer") ?? header("Referrer") { opts["http-referrer"] = r }
        if StreamProto.scheme(c.urls[line]) == "rtsp" { opts["rtsp-tcp"] = true }
        m.addOptions(opts)
        p.audio?.isMuted = muted
        p.audio?.volume = muted ? 0 : 100
        p.media = m
        player = p
        phase = .connecting
        startedAt = Date()
        lastFrame = .distantPast
        p.play()
        LiveLog.i("多画面", "\(c.name) · 线路 \(line + 1) · ≤\(maxHeight)p")
    }

    /// 换下当前播放器：后台 stop / 销毁
    private func retire() {
        guard let p = player else { return }
        player = nil
        let h = holder
        holder = nil
        h?.isHidden = true
        VLCReaper.retire(p) { h?.removeFromSuperview() }
    }

    func setMuted(_ m: Bool) {
        if muted != m { muted = m }
        guard let p = player else { return }
        p.audio?.isMuted = m
        p.audio?.volume = m ? 0 : 100
    }

    /// 全屏看别的格子时先停掉（省电），回来再连
    func suspend() {
        guard player != nil else { return }
        suspended = true
        retire()
    }

    func resumeIfSuspended() {
        guard suspended else { return }
        suspended = false
        tried = []
        startCurrent()
    }

    /// 关掉这个格子
    func close() {
        suspended = false
        retire()
        channel = nil
        phase = .empty
    }

    func setMaxHeight(_ h: Int) {
        guard h != maxHeight else { return }
        maxHeight = h
        if player != nil { tried = []; startCurrent() }   // 重新按新档位连
    }

    /// 每秒检查一次：10 秒没画面 / 卡住 10 秒 → 换下一条线路
    func tick() {
        guard let c = channel, player != nil, !suspended else { return }
        let now = Date()
        let stuck = phase == .playing ? now.timeIntervalSince(lastFrame) > 10 : now.timeIntervalSince(startedAt) > 10
        if stuck { nextLine(c, reason: phase == .playing ? "卡住" : "10 秒没画面") }
    }

    private func nextLine(_ c: Channel, reason: String) {
        if tried.count >= c.urls.count {
            LiveLog.e("多画面", "\(c.name)：所有线路都无法播放（\(reason)）")
            retire()
            phase = .failed
            return
        }
        var n = (line + 1) % max(c.urls.count, 1)
        while tried.contains(n) { n = (n + 1) % c.urls.count }
        LiveLog.w("多画面", "\(c.name)：\(reason)，换到线路 \(n + 1)")
        line = n
        startCurrent()
    }

    // MARK: VLCMediaPlayerDelegate

    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let p = aNotification.object as AnyObject?
        Task { @MainActor in self.stateChanged(p) }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        let p = aNotification.object as AnyObject?
        Task { @MainActor in self.timeChanged(p) }
    }

    private func stateChanged(_ obj: AnyObject?) {
        guard let p = player, obj == nil || obj === p, let c = channel else { return }
        switch p.state {
        case .error: nextLine(c, reason: "线路出错")
        case .ended: nextLine(c, reason: "线路中断")
        default: break
        }
    }

    private func timeChanged(_ obj: AnyObject?) {
        guard let p = player, obj == nil || obj === p else { return }
        lastFrame = Date()
        if phase != .playing, p.videoSize.height > 0 {
            phase = .playing
            tried = [line]
        }
    }
}

/// 格子的画面
private struct TileSurface: UIViewRepresentable {
    let tile: MultiTile
    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .black
        host.isUserInteractionEnabled = false
        host.clipsToBounds = true
        attach(host)
        return host
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        if tile.view.superview !== uiView { attach(uiView) }
    }
    private func attach(_ host: UIView) {
        let v = tile.view
        v.removeFromSuperview()
        v.frame = host.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(v)
    }
}

/// 多画面页面。initial：一开始放进格子的频道（最多 4 个，不够的格子空着点“+”选台）
struct MultiViewScreen: View {
    let initial: [Channel]
    let all: [Channel]
    @ObservedObject var store: Store
    /// 关闭时回调：返回全屏看的那个频道（没有就是 nil），调用方可以接着用直播播放器播它
    var onClose: ((Channel?) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = MultiViewModel()
    @State private var picking: Int?
    @State private var showWarn = true
    @State private var showBar = true

    init(initial: [Channel], all: [Channel], store: Store, onClose: ((Channel?) -> Void)? = nil) {
        self.initial = initial
        self.all = all
        self.store = store
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()
                grid(geo.size)
                if showBar { topBar.transition(.opacity) }
                if showWarn {
                    Text(L("多画面会增加发热和耗电"))
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassBG(.capsule)
                        .foregroundColor(.white)
                        .padding(.top, 64)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .onAppear {
            Thumbs.shared.paused = true
            if !Orientation.isPad { Orientation.set(landscape: true) }
            model.setup(initial: initial)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                withAnimation { showWarn = false }
            }
        }
        .onDisappear {
            model.closeAll()
            Thumbs.shared.paused = false
            if !Orientation.isPad { Orientation.set(landscape: false) }
            Orientation.unlock()
        }
        // 睡眠定时到点：全部停掉并关闭
        .onReceive(NotificationCenter.default.publisher(for: .nptvSleepTimerFired)) { _ in
            LiveLog.i("睡眠定时", "到点，关闭多画面")
            close(nil)
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in model.tick() }
        .sheet(item: Binding(get: { picking.map { PickSlot(index: $0) } }, set: { picking = $0?.index })) { s in
            MultiChannelPicker(channels: all, store: store) { c in
                model.put(c, at: s.index)
                picking = nil
            }
        }
    }

    private func close(_ c: Channel?) {
        model.closeAll()
        onClose?(c)
        dismiss()
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { close(nil) } label: {
                Image(systemName: "xmark").font(.body.weight(.bold))
                    .frame(width: 40, height: 40).glassControl(.circle, opacity: 0.45)
            }
            .buttonStyle(PressStyle())
            Text(L("多画面同看")).font(.headline)
            Spacer()
            HStack(spacing: 0) {
                ForEach([2, 4], id: \.self) { n in
                    Button { model.setCount(n) } label: {
                        Text(LF("%@ 画面", "\(n)")).font(.subheadline.weight(model.count == n ? .bold : .regular))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Capsule().fill(model.count == n ? Color.white.opacity(0.22) : .clear))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .glassControl(.capsule, opacity: 0.45)
            if let t = model.activeTile, let c = t.channel {
                Button {
                    close(c)
                } label: {
                    Label(L("单独看"), systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .glassControl(.capsule, opacity: 0.45)
                }
                .buttonStyle(PressStyle())
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).allowsHitTesting(false))
    }

    // MARK: 格子

    @ViewBuilder
    private func grid(_ size: CGSize) -> some View {
        let tiles = Array(model.tiles.prefix(model.count))
        if let z = model.zoomed, tiles.indices.contains(z) {
            tileView(tiles[z], index: z)
                .frame(width: size.width, height: size.height)
        } else if model.count == 2 {
            let wide = size.width > size.height
            let layout = wide ? AnyLayoutBox.h : AnyLayoutBox.v
            layout.stack {
                ForEach(Array(tiles.enumerated()), id: \.element.id) { i, t in tileView(t, index: i) }
            }
            .frame(width: size.width, height: size.height)
        } else {
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    if tiles.count > 0 { tileView(tiles[0], index: 0) }
                    if tiles.count > 1 { tileView(tiles[1], index: 1) }
                }
                HStack(spacing: 2) {
                    if tiles.count > 2 { tileView(tiles[2], index: 2) }
                    if tiles.count > 3 { tileView(tiles[3], index: 3) }
                }
            }
            .frame(width: size.width, height: size.height)
        }
    }

    private func tileView(_ t: MultiTile, index i: Int) -> some View {
        TileCell(tile: t, active: model.active == i, zoomed: model.zoomed == i,
                 onTap: {
                     model.activate(i)
                     withAnimation { showBar.toggle() }
                 },
                 onDoubleTap: { model.toggleZoom(i) },
                 onPick: { picking = i },
                 onClear: { model.clear(i) })
    }
}

private struct PickSlot: Identifiable {
    let index: Int
    var id: Int { index }
}

/// 2 画面：横屏左右、竖屏上下
private enum AnyLayoutBox {
    case h, v
    @ViewBuilder
    func stack<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        switch self {
        case .h: HStack(spacing: 2) { content() }
        case .v: VStack(spacing: 2) { content() }
        }
    }
}

private struct TileCell: View {
    @ObservedObject var tile: MultiTile
    let active: Bool
    let zoomed: Bool
    let onTap: () -> Void
    let onDoubleTap: () -> Void
    let onPick: () -> Void
    let onClear: () -> Void

    var body: some View {
        ZStack {
            Color.black
            if tile.channel != nil {
                TileSurface(tile: tile).allowsHitTesting(false)
            }
            switch tile.phase {
            case .empty:
                Button(action: onPick) {
                    VStack(spacing: 6) {
                        Image(systemName: "plus.circle").font(.largeTitle)
                        Text(L("选择频道")).font(.footnote)
                    }
                    .foregroundColor(.white.opacity(0.75))
                }
                .buttonStyle(PressStyle())
            case .connecting:
                ProgressView().tint(.white).allowsHitTesting(false)
            case .failed:
                Text(L("所有线路都无法播放")).font(.footnote).foregroundColor(.white.opacity(0.8)).allowsHitTesting(false)
            case .playing:
                EmptyView()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if tile.channel != nil { onDoubleTap() } }
        .onTapGesture { onTap() }
        .overlay(alignment: .bottomLeading) {
            if let c = tile.channel {
                HStack(spacing: 6) {
                    Image(systemName: tile.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.caption2)
                    Text(c.name).font(.caption.weight(.semibold)).lineLimit(1)
                }
                .foregroundColor(.white)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Capsule().fill(Color.black.opacity(0.5)))
                .padding(8)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if tile.channel != nil && active {
                HStack(spacing: 6) {
                    Button(action: onPick) {
                        Image(systemName: "arrow.left.arrow.right").font(.caption.weight(.bold))
                            .frame(width: 30, height: 30).glassControl(.circle, opacity: 0.45)
                    }
                    Button(action: onClear) {
                        Image(systemName: "xmark").font(.caption.weight(.bold))
                            .frame(width: 30, height: 30).glassControl(.circle, opacity: 0.45)
                    }
                }
                .foregroundColor(.white)
                .buttonStyle(PressStyle())
                .padding(8)
            }
        }
        .overlay(
            Rectangle().stroke(active && !zoomed ? Color.white.opacity(0.9) : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        )
    }
}

@MainActor
final class MultiViewModel: ObservableObject {
    @Published private(set) var tiles: [MultiTile] = (0..<4).map { _ in MultiTile() }
    @Published private(set) var count = 2
    @Published private(set) var active = 0
    @Published private(set) var zoomed: Int?
    private var ready = false

    var activeTile: MultiTile? { tiles.indices.contains(active) ? tiles[active] : nil }

    func setup(initial: [Channel]) {
        guard !ready else { return }
        ready = true
        count = initial.count > 2 ? 4 : 2
        applyRes()
        for (i, c) in initial.prefix(count).enumerated() { tiles[i].play(c) }
        activate(0)
    }

    private func applyRes() {
        let h = count == 4 ? 720 : 1080
        for t in tiles { t.setMaxHeight(h) }
    }

    func setCount(_ n: Int) {
        guard n != count else { return }
        count = n
        zoomed = nil
        if n == 2 { for t in tiles.suffix(2) { t.close() } }
        if active >= n { active = 0 }
        applyRes()
        for t in tiles.prefix(n) { t.resumeIfSuspended() }
        syncAudio()
    }

    func activate(_ i: Int) {
        if active != i { active = i }
        syncAudio()
    }

    private func syncAudio() {
        for (i, t) in tiles.enumerated() { t.setMuted(i != active) }
    }

    func put(_ c: Channel, at i: Int) {
        guard tiles.indices.contains(i) else { return }
        tiles[i].play(c)
        activate(i)
    }

    func clear(_ i: Int) {
        guard tiles.indices.contains(i) else { return }
        if zoomed == i { toggleZoom(i) }
        tiles[i].close()
    }

    /// 双击：全屏看这一个（其他格子停掉省电），再双击回到多画面
    func toggleZoom(_ i: Int) {
        if zoomed == i {
            zoomed = nil
            // 回到多画面：格子按多画面档位重新连上
            applyRes()
            for t in tiles.prefix(count) { t.resumeIfSuspended() }
        } else {
            zoomed = i
            for (j, t) in tiles.prefix(count).enumerated() where j != i { t.suspend() }
            // 全屏的这一格换回 1080p 档（4 画面时是 720p）
            tiles[i].setMaxHeight(1080)
        }
        activate(i)
    }

    func tick() { for t in tiles.prefix(count) { t.tick() } }

    func closeAll() { for t in tiles { t.close() } }
}

/// 选台（带搜索）
private struct MultiChannelPicker: View {
    let channels: [Channel]
    let store: Store
    let onPick: (Channel) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var list: [Channel] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return channels }
        return channels.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.group.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationView {
            List(list) { c in
                Button { onPick(c) } label: {
                    HStack(spacing: 10) {
                        Logo(url: c.logo, name: c.name).frame(width: 48, height: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name).foregroundColor(.primary)
                            if let n = store.nowNext(c).now { Text(n.title).font(.caption).foregroundColor(.secondary).lineLimit(1) }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: Text(L("搜索频道")))
            .navigationTitle(L("选择频道"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("关闭")) { dismiss() } }
            }
        }
        .navigationViewStyle(.stack)
    }
}
