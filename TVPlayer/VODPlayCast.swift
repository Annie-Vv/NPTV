import SwiftUI
import UIKit

// 2.5.0 影视投屏（M2）：AirPlay（系统投屏按钮）+ DLNA（同一 Wi-Fi 的电视 / 盒子）。
// DLNA 只能把地址交给电视，没法带请求头（Referer / User-Agent）：线路需要请求头时如实提醒“电视可能播不了”。
// 投出去后手机端暂停；控制面板：暂停 / 继续、±10 秒、进度条跳转、停止投屏（停止后可以在手机上接着看）。

struct VODCastPanel: View {
    @ObservedObject var session: VODPlayback
    @ObservedObject var player: VODPlayer
    let onClose: () -> Void
    @ObservedObject private var dlna = DLNA.shared
    @State private var scrub: Double = 0
    @State private var scrubbing = false

    private var needsHeaders: Bool {
        player.currentHeaders.keys.contains { k in
            let l = k.lowercased()
            return l == "referer" || l == "cookie" || l == "origin" || l == "authorization" || l == "user-agent"
        }
    }

    private var localFile: Bool { VODPlayer.isLocalFile(player.currentURL ?? "") }

    private var castTitle: String {
        session.subtitle.isEmpty ? session.item.name : session.item.name + " " + session.subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("投屏"), systemImage: "tv").font(.headline)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).padding(8)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let d = dlna.current { controlCard(d) }
                    card {
                        HStack(spacing: 10) {
                            RoutePicker().frame(width: 30, height: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("AirPlay").font(.subheadline.weight(.semibold))
                                Text(L("投到 Apple TV / 支持 AirPlay 的电视（系统内核画面最完整）"))
                                    .font(.caption).foregroundColor(.white.opacity(0.55))
                            }
                        }
                    }
                    card {
                        HStack {
                            Text(L("DLNA 设备")).font(.subheadline.weight(.semibold))
                            Spacer()
                            if dlna.searching { ProgressView().scaleEffect(0.7).tint(.white) }
                            Button { dlna.search() } label: {
                                Label(L("搜索"), systemImage: "arrow.clockwise").font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(Capsule().fill(Color.white.opacity(0.12)))
                            }
                            .disabled(dlna.searching)
                        }
                        if localFile {
                            warn(L("正在播放离线文件：电视无法读取手机里的文件，请用 AirPlay"))
                        } else if needsHeaders {
                            warn(L("此线路需要 Referer / 请求头，DLNA 无法发送，电视可能无法播放（可换线路或用 AirPlay）"))
                        }
                        if player.currentURL == nil {
                            Text(L("还没有可投的播放地址，请等起播后再投")).font(.caption).foregroundColor(.white.opacity(0.55))
                        }
                        ForEach(dlna.devices) { d in
                            Button { cast(to: d) } label: {
                                HStack {
                                    Image(systemName: "tv").foregroundColor(.white.opacity(0.75))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(d.name).font(.subheadline).lineLimit(1)
                                        if !d.model.isEmpty { Text(d.model).font(.caption2).foregroundColor(.white.opacity(0.5)).lineLimit(1) }
                                    }
                                    Spacer()
                                    if dlna.current == d { Image(systemName: "checkmark").foregroundColor(.green) }
                                }
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(PressStyle())
                            .disabled(dlna.busy || player.currentURL == nil || localFile)
                        }
                        if let m = dlna.message {
                            Text(m).font(.caption).foregroundColor(.white.opacity(0.7)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .foregroundColor(.white)
        .padding(18)
        .onAppear {
            if dlna.devices.isEmpty && !dlna.searching { dlna.search() }
            if dlna.current != nil { dlna.startPolling() }
        }
        .onDisappear { dlna.stopPolling() }
    }

    private func cast(to d: DLNADevice) {
        guard let u = player.currentURL else { return }
        let start = player.position
        VODLog.i("投屏", "DLNA 投到 \(d.name)：\(castTitle)，从 \(VODPlayer.timeText(start))" + (needsHeaders ? "（线路需要请求头，DLNA 发不了）" : ""))
        dlna.cast(u, title: castTitle, to: d, start: start)
        // 投出去后手机端暂停（停止投屏后可以接着看）
        if player.isPlaying { player.pause() }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if dlna.current != nil { dlna.startPolling() }
        }
    }

    @ViewBuilder
    private func controlCard(_ d: DLNADevice) -> some View {
        card {
            HStack {
                Image(systemName: "dot.radiowaves.left.and.right").foregroundColor(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text(LF("正在投到 %@", d.name)).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if !dlna.castTitle.isEmpty { Text(dlna.castTitle).font(.caption).foregroundColor(.white.opacity(0.6)).lineLimit(1) }
                }
                Spacer()
            }
            let dur = dlna.remoteDuration
            HStack(spacing: 8) {
                Text(VODPlayer.timeText(scrubbing ? scrub : dlna.remotePosition)).font(.caption.monospacedDigit())
                Slider(value: Binding(get: { scrubbing ? scrub : min(dlna.remotePosition, max(dur, 1)) }, set: { scrub = $0 }),
                       in: 0...max(dur, 1), onEditingChanged: { e in
                    if e { scrub = dlna.remotePosition; scrubbing = true } else { dlna.seek(to: scrub); scrubbing = false }
                })
                .tint(Color(red: 1, green: 0.3, blue: 0.42))
                .disabled(dur <= 0)
                Text(dur > 0 ? VODPlayer.timeText(dur) : "--:--").font(.caption.monospacedDigit()).foregroundColor(.white.opacity(0.7))
            }
            HStack(spacing: 22) {
                Spacer()
                Button { dlna.seek(to: dlna.remotePosition - 10) } label: { Image(systemName: "gobackward.10").font(.title3) }
                Button { dlna.setPaused(!dlna.paused) } label: {
                    Image(systemName: dlna.paused ? "play.fill" : "pause.fill").font(.title2)
                        .frame(width: 48, height: 48).background(Circle().fill(Color.white.opacity(0.14)))
                }
                Button { dlna.seek(to: dlna.remotePosition + 10) } label: { Image(systemName: "goforward.10").font(.title3) }
                Spacer()
            }
            HStack {
                Spacer()
                Button {
                    let pos = dlna.remotePosition
                    dlna.stop()
                    VODLog.i("投屏", "停止 DLNA 投屏" + (pos > 5 ? "，手机从 \(VODPlayer.timeText(pos)) 接着播" : ""))
                    if pos > 5 { player.seek(to: pos) }
                    player.resume()
                } label: {
                    Label(L("停止投屏，回到手机播放"), systemImage: "stop.fill").font(.caption.weight(.bold)).foregroundColor(.red)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Capsule().fill(Color.white.opacity(0.1)))
                }
                Spacer()
            }
        }
    }

    private func warn(_ t: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange).font(.caption)
            Text(t).font(.caption).foregroundColor(.orange.opacity(0.95)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) { c() }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}
