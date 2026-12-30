import WidgetKit
import SwiftUI
import ActivityKit

@main
struct NPTVWidgetBundle: WidgetBundle {
    var body: some Widget {
        FavoritesWidget()
        NowPlayingLiveActivity()
    }
}

struct NowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingAttributes.self) { ctx in
            LockScreenView(s: ctx.state)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { ctx in
            let s = ctx.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ChannelBadge(name: s.channel, size: 44).padding(.leading, 2)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LiveTag(s: s).padding(.trailing, 2)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(s.channel).font(.caption.weight(.semibold)).foregroundColor(.white.opacity(0.7)).lineLimit(1)
                        Text(s.title).font(.headline).foregroundColor(.white).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressRow(s: s).padding(.horizontal, 4)
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    Image(systemName: s.playing ? "play.tv.fill" : "pause.fill").foregroundColor(.red)
                    Text(short(s.channel)).font(.caption2.weight(.bold)).foregroundColor(.white).lineLimit(1)
                }
            } compactTrailing: {
                if let r = range(s) {
                    ProgressView(timerInterval: r, countsDown: false, label: { EmptyView() }, currentValueLabel: { EmptyView() })
                        .progressViewStyle(.circular)
                        .tint(.red)
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundColor(.red)
                }
            } minimal: {
                Image(systemName: "play.tv.fill").foregroundColor(.red)
            }
            .keylineTint(.red)
        }
    }
}

private func range(_ s: NowPlayingAttributes.ContentState) -> ClosedRange<Date>? {
    s.stop > s.start ? s.start...s.stop : nil
}

private func short(_ name: String) -> String {
    let n = name.replacingOccurrences(of: "卫视", with: "")
    return String(n.prefix(n.hasPrefix("CCTV") ? 6 : 3))
}

struct ChannelBadge: View {
    let name: String
    var size: CGFloat = 48
    var body: some View {
        Text(short(name))
            .font(.system(size: size * 0.28, weight: .heavy, design: .rounded))
            .minimumScaleFactor(0.5)
            .lineLimit(1)
            .foregroundColor(.white)
            .padding(4)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 1, green: 0.25, blue: 0.35), Color(red: 0.55, green: 0.3, blue: 1)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            )
    }
}

struct LiveTag: View {
    let s: NowPlayingAttributes.ContentState
    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(s.playing ? Color.red : Color.gray).frame(width: 6, height: 6)
                Text(s.playing ? "直播" : "已暂停").font(.caption2.weight(.bold)).foregroundColor(.white)
            }
            if !s.quality.isEmpty {
                Text(s.quality).font(.caption2.weight(.semibold)).foregroundColor(.white.opacity(0.6))
            }
        }
    }
}

struct ProgressRow: View {
    let s: NowPlayingAttributes.ContentState
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let r = range(s) {
                ProgressView(timerInterval: r, countsDown: false, label: { EmptyView() }, currentValueLabel: { EmptyView() })
                    .tint(.red)
                HStack {
                    Text(s.start, style: .time)
                    Spacer()
                    Text(s.stop, style: .time)
                }
                .font(.caption2.monospacedDigit())
                .foregroundColor(.white.opacity(0.6))
            }
            if !s.next.isEmpty {
                Text("接下来 " + s.next).font(.caption).foregroundColor(.white.opacity(0.75)).lineLimit(1)
            }
        }
    }
}

struct LockScreenView: View {
    let s: NowPlayingAttributes.ContentState
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ChannelBadge(name: s.channel, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(s.channel).font(.subheadline.weight(.semibold)).foregroundColor(.white.opacity(0.8)).lineLimit(1)
                    Spacer()
                    LiveTag(s: s)
                }
                Text(s.title).font(.headline).foregroundColor(.white).lineLimit(1)
                ProgressRow(s: s)
            }
        }
        .padding(14)
    }
}
