import Foundation
import SwiftUI
import UIKit
import AVFoundation
import CoreMedia
import UniformTypeIdentifiers
import MobileVLCKit

// 2.5.0 影视音轨 / 字幕（M1）。
// - 内嵌音轨 / 字幕轨：复用 PlayerTracks（直播和影视共用的轨道读取 / 切换）。各内核能力不同，如实显示：
//     VLC：音轨 + 字幕都能切（VLC 自己画字幕）；MPV：同上（mpv 自己画）；系统内核：AVMediaSelectionGroup（AVPlayerLayer 画）；
//     KSPlayer：当前内核不支持；AetherEngine：当前内核不支持。
// - 外挂字幕（.srt / .ass / .ssa / .vtt，来自“文件”或网址）：先存到本机缓存目录（不是本地服务器，只是文件）。
//     VLC：addPlaybackSlave（VLC 渲染）；系统 / MPV / KSPlayer / AetherEngine：App 自己按播放时间
//     把字幕画在画面上（VODSubtitleOverlay），延迟 / 字号都能调。
//     （MPVEngine 的 command 是 W3 的私有接口；等它开放 sub-add / sub-delay / sub-scale 后可改成 mpv 渲染，见 2.5.0 报告）
// - 字幕延迟 ±0.5 秒、字号：VLC（延迟实时生效；字号在下次起播生效，可“重新加载”立即生效）、
//     系统内核内嵌字幕（字号实时，延迟不支持）、自画字幕（都实时）；MPV / KSPlayer / AetherEngine 内嵌字幕：不支持。

/// 这一集的外挂字幕
struct VODExternalSub: Equatable {
    /// 本机缓存里的字幕文件
    var file: URL
    /// 显示用的名字（原文件名）
    var name: String
    var cues: [VODSubCue]
}

enum VODSubtitleFiles {
    /// 缓存目录：Caches/vod-subs
    static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("vod-subs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    enum LoadError: Error { case unreadable, empty, badType, network(String) }

    static func message(_ e: Error) -> String {
        switch e as? LoadError {
        case .unreadable?: return L("字幕文件读不出来")
        case .empty?: return L("没有在文件里找到字幕（支持 SRT / ASS / SSA / VTT）")
        case .badType?: return L("不支持的字幕格式（支持 SRT / ASS / SSA / VTT）")
        case .network(let m)?: return LF("字幕下载失败：%@", m)
        case nil: return e.localizedDescription
        }
    }

    /// 从“文件”选的字幕：复制到缓存目录（安全作用域文件只在选择后短时间可读）
    static func importFile(_ src: URL) throws -> VODExternalSub {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: src) else { throw LoadError.unreadable }
        return try store(data, name: src.lastPathComponent)
    }

    /// 网址上的字幕：下载到缓存目录（只下载这一个小文件）
    static func download(_ s: String) async throws -> VODExternalSub {
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), let sc = u.scheme?.lowercased(), sc == "http" || sc == "https" else {
            throw LoadError.network(L("网址无效"))
        }
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.setValue("AppleCoreMedia/1.0.0.23E244 (iPhone; U; CPU OS 26_4 like Mac OS X; zh_cn)", forHTTPHeaderField: "User-Agent")
        let data: Data
        let resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) } catch { throw LoadError.network(error.localizedDescription) }
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 { throw LoadError.network("HTTP \(h.statusCode)") }
        guard data.count < 20_000_000 else { throw LoadError.network(L("文件太大")) }
        var name = u.lastPathComponent
        if name.isEmpty || !name.contains(".") { name = "subtitle.srt" }
        return try store(data, name: name)
    }

    private static func store(_ data: Data, name: String) throws -> VODExternalSub {
        guard let text = VODSubtitleParser.decode(data) else { throw LoadError.unreadable }
        var ext = (name as NSString).pathExtension.lowercased()
        if !VODSubtitleParser.exts.contains(ext) {
            // 没有扩展名 / 扩展名不对：按内容判断
            let head = text.prefix(400).lowercased()
            if head.contains("[script info]") || head.contains("[events]") { ext = "ass" }
            else if head.hasPrefix("webvtt") || head.hasPrefix("\u{FEFF}webvtt") { ext = "vtt" }
            else if text.contains("-->") { ext = "srt" }
            else { throw LoadError.badType }
        }
        if ext == "webvtt" { ext = "vtt" }
        let cues = VODSubtitleParser.parse(text, ext: ext)
        guard !cues.isEmpty else { throw LoadError.empty }
        // 统一存成 UTF-8（VLC / mpv 读 GBK 字幕可能乱码）
        let f = dir.appendingPathComponent(String(UUID().uuidString.prefix(8)) + "." + ext)
        try Data(text.utf8).write(to: f, options: .atomic)
        return VODExternalSub(file: f, name: name, cues: cues)
    }
}

extension VODPlayer {
    // MARK: 内嵌音轨 / 字幕

    /// 当前内核的轨道（不支持的内核 audioSupported / subtitleSupported 为 false）
    func trackList() -> PlayerTrackList {
        guard active, hasStarted else { return .unsupported }
        switch core {
        case .vlc: return vlc.media != nil ? PlayerTracks.vlc(vlc) : .unsupported
        case .system: return PlayerTracks.system(sys?.currentItem)
        case .mpv: return MPVEngine.existing?.tracks ?? .unsupported
        case .ks: return KSEngine.existing?.tracks ?? .unsupported
        case .aether: return AetherKernel.existing?.tracks ?? .unsupported
        }
    }

    func selectAudioTrack(_ id: Int) {
        guard active else { return }
        switch core {
        case .vlc: PlayerTracks.selectVLC(vlc, audio: id)
        case .system: PlayerTracks.selectSystem(sys?.currentItem, audio: id)
        case .mpv: MPVEngine.existing?.setAudioTrack(id)
        case .ks: KSEngine.existing?.setAudioTrack(id)
        case .aether: break
        }
        VODLog.i("音轨", "切换到音轨 \(id)（\(Self.coreName(core))）")
    }

    func selectSubtitleTrack(_ id: Int) {
        guard active else { return }
        switch core {
        case .vlc: PlayerTracks.selectVLC(vlc, subtitle: id)
        case .system: PlayerTracks.selectSystem(sys?.currentItem, subtitle: id)
        case .mpv: MPVEngine.existing?.setSubtitleTrack(id)
        case .ks: KSEngine.existing?.setSubtitleTrack(id)
        case .aether: break
        }
        VODLog.i("字幕", id < 0 ? "关闭内嵌字幕" : "切换到字幕 \(id)（\(Self.coreName(core))）")
    }

    // MARK: 外挂字幕

    /// 外挂字幕由内核自己渲染（VLC）；否则 App 自己画（VODSubtitleOverlay）
    var externalSubNative: Bool { core == .vlc }

    /// 需要 App 自己画外挂字幕
    var overlaySubActive: Bool { externalSub != nil && !externalSubNative }

    /// 加上 / 去掉外挂字幕（去掉时 VLC / MPV 关掉当前字幕轨）
    func setExternalSubtitle(_ s: VODExternalSub?) {
        let had = externalSub != nil
        externalSub = s
        externalSubAttached = false
        if let s = s {
            VODLog.i("字幕", "外挂字幕：\(s.name)（\(s.cues.count) 条）· " + (externalSubNative ? "\(Self.coreName(core)) 渲染" : "App 绘制"))
            attachExternalSubIfNeeded()
        } else if had {
            VODLog.i("字幕", "去掉外挂字幕")
            if active, hasStarted {
                if core == .vlc { PlayerTracks.selectVLC(vlc, subtitle: PlayerTracks.offID) }
            }
        }
    }

    /// 把外挂字幕交给 VLC（起播后才能加）
    func attachExternalSubIfNeeded() {
        guard let s = externalSub, !externalSubAttached, active, hasStarted, externalSubNative, vlc.media != nil else { return }
        externalSubAttached = true
        let r = vlc.addPlaybackSlave(s.file, type: .subtitle, enforce: true)
        if r != 0 { VODLog.w("字幕", "VLC 没有接受外挂字幕（\(r)）") }
        applySubDelay()
    }

    /// 起播后（第一次出进度）：外挂字幕、延迟、字号重新交给新内核
    func applySubtitlesOnStart() {
        attachExternalSubIfNeeded()
        if subDelay != 0 { applySubDelay() }
        if subScale != 1 { applySubScale() }
        if core == .system { applySystemSubtitleStyle() }
    }

    // MARK: 延迟 / 字号

    /// 当前内核能不能调字幕延迟（自画字幕总是能调）
    var subDelaySupported: Bool {
        if overlaySubActive { return true }
        return core == .vlc
    }

    /// 当前内核能不能调字号
    var subScaleSupported: Bool {
        if overlaySubActive { return true }
        return core == .vlc || core == .system
    }

    func changeSubDelay(by d: Double) {
        subDelay = ((subDelay + d) * 10).rounded() / 10
        applySubDelay()
    }

    func resetSubDelay() {
        subDelay = 0
        applySubDelay()
    }

    func changeSubScale(by d: Double) {
        subScale = min(2.5, max(0.5, ((subScale + d) * 10).rounded() / 10))
        applySubScale()
    }

    func applySubDelay() {
        guard active, hasStarted else { return }
        switch core {
        case .vlc:
            if vlc.media != nil { vlc.currentVideoSubTitleDelay = Int(subDelay * 1_000_000) }
        default: break   // 自画字幕在 VODSubtitleOverlay 里按 subDelay 取时间
        }
    }

    func applySubScale() {
        guard active else { return }
        switch core {
        case .vlc: break   // VLC 字号是起播参数（sub-text-scale），下次起播生效
        case .system: applySystemSubtitleStyle()
        default: break
        }
    }

    /// 系统内核内嵌字幕（WebVTT / CEA-608 等）字号：AVTextStyleRule 相对字号（100 = 默认）
    func applySystemSubtitleStyle() {
        guard let item = sys?.currentItem else { return }
        if abs(subScale - 1) < 0.01 {
            if !(item.textStyleRules ?? []).isEmpty { item.textStyleRules = nil }
            return
        }
        let attrs: [String: Any] = [kCMTextMarkupAttribute_RelativeFontSize as String: subScale * 100]
        if let r = AVTextStyleRule(textMarkupAttributes: attrs) { item.textStyleRules = [r] }
    }

    /// VLC：字号改了，从当前位置重新加载一次让它生效
    func reloadForSubtitleScale() {
        guard core == .vlc, active else { return }
        VODLog.i("字幕", "字号 \(Int(subScale * 100))%：从当前位置重新加载")
        use(.vlc)
    }

    /// VLC 起播参数里的字号（百分比）
    var vlcSubTextScale: Int { Int((subScale * 100).rounded()) }
}

// MARK: - App 自己画的外挂字幕（系统 / KSPlayer / AetherEngine）

/// 按播放时间取字幕文字：0.15 秒查一次，文字变了才刷新界面
@MainActor
final class VODSubtitleClock: ObservableObject {
    @Published private(set) var text: String?
    private var timer: Timer?
    private weak var player: VODPlayer?

    func start(_ p: VODPlayer) {
        player = p
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if text != nil { text = nil }
    }

    private func tick() {
        guard let p = player, let s = p.externalSub, p.overlaySubActive else {
            if text != nil { text = nil }
            return
        }
        let t = p.playbackTime() - p.subDelay
        let x = VODSubtitleParser.text(at: t, in: s.cues)
        if x != text { text = x }
    }
}

struct VODSubtitleOverlay: View {
    @ObservedObject var player: VODPlayer
    @StateObject private var clock = VODSubtitleClock()
    var landscape: Bool

    var body: some View {
        VStack {
            Spacer()
            if let t = clock.text {
                Text(t)
                    .font(.system(size: (landscape ? 20 : 15) * CGFloat(player.subScale), weight: .semibold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.9), radius: 1.5, x: 0, y: 1)
                    .shadow(color: .black.opacity(0.7), radius: 3, x: 0, y: 0)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.25)))
                    .padding(.horizontal, landscape ? 60 : 16)
                    .padding(.bottom, landscape ? 28 : 10)
            }
        }
        .allowsHitTesting(false)
        .onAppear { clock.start(player) }
        .onDisappear { clock.stop() }
    }
}

// MARK: - 音轨 / 字幕面板

struct VODTracksPanel: View {
    @ObservedObject var player: VODPlayer
    let onClose: () -> Void
    let flash: (String) -> Void
    @State private var list = PlayerTrackList.unsupported
    @State private var importing = false
    @State private var urlText = ""
    @State private var showURL = false
    @State private var loading = false
    @State private var scaleDirty = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("音轨与字幕"), systemImage: "captions.bubble").font(.headline)
                Spacer()
                Text(VODPlayer.coreName(player.core)).font(.caption.weight(.semibold)).foregroundColor(.white.opacity(0.6))
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(8)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section(L("音轨")) {
                        if !list.audioSupported {
                            hint(L("当前内核不支持切换音轨（可在右上角换 VLC / MPV / 系统内核）"))
                        } else if list.audio.isEmpty {
                            hint(player.hasStarted ? L("这条线路只有一条音轨") : L("起播后显示"))
                        } else {
                            ForEach(list.audio) { t in
                                row(t.name, on: list.currentAudio == t.id) { player.selectAudioTrack(t.id); refresh(after: 0.4) }
                            }
                        }
                    }
                    section(L("内嵌字幕")) {
                        if !list.subtitleSupported {
                            hint(L("当前内核不支持内嵌字幕（外挂字幕可以用）"))
                        } else if list.subtitles.isEmpty {
                            hint(player.hasStarted ? L("这条线路没有内嵌字幕") : L("起播后显示"))
                        } else {
                            ForEach(list.subtitles) { t in
                                row(t.name, on: list.currentSubtitle == t.id) { player.selectSubtitleTrack(t.id); refresh(after: 0.4) }
                            }
                        }
                    }
                    section(L("外挂字幕")) {
                        if let s = player.externalSub {
                            HStack {
                                Image(systemName: "doc.text").foregroundColor(.white.opacity(0.7))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.name).font(.subheadline).lineLimit(1)
                                    Text(LF("%@ 条 · %@", String(s.cues.count), player.externalSubNative ? VODPlayer.coreName(player.core) + L("渲染") : L("App 绘制")))
                                        .font(.caption2).foregroundColor(.white.opacity(0.55))
                                }
                                Spacer()
                                Button { player.setExternalSubtitle(nil) } label: {
                                    Text(L("移除")).font(.caption.weight(.bold)).foregroundColor(.red)
                                        .padding(.horizontal, 10).padding(.vertical, 5)
                                        .background(Capsule().fill(Color.white.opacity(0.1)))
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            chip(L("从文件导入"), "folder") { importing = true }
                            chip(L("从网址加载"), "link") { showURL.toggle() }
                            if loading { ProgressView().scaleEffect(0.7).tint(.white) }
                        }
                        if showURL {
                            HStack(spacing: 8) {
                                TextField(L("字幕地址（.srt / .ass / .vtt）"), text: $urlText)
                                    .textInputAutocapitalization(.never)
                                    .disableAutocorrection(true)
                                    .keyboardType(.URL)
                                    .font(.subheadline)
                                    .padding(.horizontal, 10).padding(.vertical, 7)
                                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.1)))
                                Button(L("加载")) { loadURL() }
                                    .font(.subheadline.weight(.semibold))
                                    .disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty || loading)
                            }
                        }
                        hint(L("支持 SRT / ASS / SSA / VTT。换集后外挂字幕自动去掉。"))
                    }
                    section(L("字幕延迟")) {
                        if player.subDelaySupported {
                            HStack(spacing: 10) {
                                chip("−0.5s", "minus") { player.changeSubDelay(by: -0.5) }
                                Text(String(format: "%+.1f s", player.subDelay)).font(.subheadline.monospacedDigit()).frame(minWidth: 60)
                                chip("+0.5s", "plus") { player.changeSubDelay(by: 0.5) }
                                if player.subDelay != 0 { chip(L("归零"), "arrow.uturn.backward") { player.resetSubDelay() } }
                            }
                            hint(L("字幕比声音早就加，晚就减"))
                        } else {
                            hint(L("当前内核不支持调整内嵌字幕延迟（外挂字幕可以调）"))
                        }
                    }
                    section(L("字幕大小")) {
                        if player.subScaleSupported {
                            HStack(spacing: 10) {
                                chip(L("小"), "textformat.size.smaller") { player.changeSubScale(by: -0.1); scaleDirty = true }
                                Text("\(Int((player.subScale * 100).rounded()))%").font(.subheadline.monospacedDigit()).frame(minWidth: 50)
                                chip(L("大"), "textformat.size.larger") { player.changeSubScale(by: 0.1); scaleDirty = true }
                            }
                            if player.core == .vlc && !player.overlaySubActive {
                                hint(L("VLC 的字幕大小在下次起播 / 换集时生效"))
                                if scaleDirty {
                                    chip(L("立即生效（从当前位置重新加载）"), "arrow.clockwise") {
                                        scaleDirty = false
                                        player.reloadForSubtitleScale()
                                        onClose()
                                    }
                                }
                            }
                        } else {
                            hint(L("当前内核不支持调整字幕大小"))
                        }
                    }
                }
            }
        }
        .foregroundColor(.white)
        .padding(18)
        .onAppear { refresh(after: 0) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType.data, UTType.text], allowsMultipleSelection: false) { r in
            switch r {
            case .success(let urls):
                guard let u = urls.first else { return }
                do {
                    let s = try VODSubtitleFiles.importFile(u)
                    player.setExternalSubtitle(s)
                    flash(LF("已加载字幕：%@", s.name))
                } catch {
                    flash(VODSubtitleFiles.message(error))
                }
            case .failure(let e):
                flash(e.localizedDescription)
            }
        }
    }

    private func loadURL() {
        let s = urlText
        loading = true
        Task {
            do {
                let sub = try await VODSubtitleFiles.download(s)
                player.setExternalSubtitle(sub)
                flash(LF("已加载字幕：%@", sub.name))
                showURL = false
            } catch {
                flash(VODSubtitleFiles.message(error))
            }
            loading = false
        }
    }

    private func refresh(after secs: Double) {
        if secs <= 0 { list = player.trackList(); return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            list = player.trackList()
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.bold)).foregroundColor(.white.opacity(0.85))
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func hint(_ t: String) -> some View {
        Text(t).font(.caption).foregroundColor(.white.opacity(0.55)).fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ t: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(t).font(.subheadline).lineLimit(1)
                Spacer()
                if on { Image(systemName: "checkmark").foregroundColor(Color(red: 1, green: 0.32, blue: 0.42)) }
            }
            .padding(.vertical, 7).padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }

    private func chip(_ t: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(t, systemImage: icon).font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }
}
