import SwiftUI
import UIKit

// 影视运行日志页面：入口在影视首页右上角，以及播放出错时的“查看日志”。

@MainActor
final class VODLogModel: ObservableObject {
    @Published private(set) var entries: [VODLog.Entry] = []
    private var pending = false

    init() {
        entries = VODLog.shared.entries
        VODLog.shared.onChange = { [weak self] in
            Task { @MainActor in self?.schedule() }
        }
    }

    /// 合并短时间内的多条日志，避免频繁刷新
    private func schedule() {
        guard !pending else { return }
        pending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self = self else { return }
            self.pending = false
            self.entries = VODLog.shared.entries
        }
    }

    func reload() { entries = VODLog.shared.entries }
}

struct VODLogView: View {
    @StateObject private var model = VODLogModel()
    @State private var problemsOnly = false
    @State private var copied = false
    @State private var confirmClear = false
    @State private var shareURL: URL?

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private var list: [VODLog.Entry] {
        problemsOnly ? model.entries.filter { $0.level != .info } : model.entries
    }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                Picker("", selection: $problemsOnly) {
                    Text(L("全部")).tag(false)
                    Text(L("警告和错误")).tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                if list.isEmpty {
                    Spacer()
                    Text(L("暂无日志")).foregroundColor(.secondary)
                    Spacer()
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(list) { e in row(e).id(e.id) }
                            }
                            .padding(.horizontal, 12)
                            .padding(.bottom, 20)
                        }
                        .onAppear { scrollToEnd(proxy, animated: false) }
                        .onChange(of: list.count) { _ in scrollToEnd(proxy, animated: true) }
                        .onChange(of: problemsOnly) { _ in scrollToEnd(proxy, animated: false) }
                    }
                }
            }
        }
        .navigationTitle(L("影视运行日志"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = VODLog.shared.text(problemsOnly: problemsOnly)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                Button { shareURL = VODLog.shared.exportFile() } label: { Image(systemName: "square.and.arrow.up") }
                Button { confirmClear = true } label: { Image(systemName: "trash") }
            }
        }
        .alert(L("清空日志？"), isPresented: $confirmClear) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) { VODLog.shared.clear(); model.reload() }
        }
        .sheet(item: Binding(get: { shareURL.map { ShareItem(url: $0) } }, set: { shareURL = $0?.url })) { it in
            VODActivityView(items: [it.url])
        }
        .onAppear { model.reload() }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let last = list.last else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) }
        } else {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    private func color(_ l: VODLog.Level) -> Color {
        switch l {
        case .info: return .secondary
        case .warn: return .orange
        case .error: return .red
        }
    }

    private func row(_ e: VODLog.Entry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(e.time == Date.distantPast ? "" : Self.timeFmt.string(from: e.time))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                if !e.tag.isEmpty {
                    Text(e.tag)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(e.level == .info ? .accentColor : color(e.level))
                }
                if e.level != .info {
                    Text(e.level == .error ? L("错误") : L("警告"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(color(e.level)))
                }
            }
            Text(e.text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(e.level == .error ? .red : .primary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Divider().opacity(0.4) }
    }
}

private struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct VODActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 从播放页弹出来用
struct VODLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            VODLogView()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L("关闭")) { dismiss() }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }
}
