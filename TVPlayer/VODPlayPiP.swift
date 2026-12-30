import SwiftUI
import UIKit

// 2.5.0（bug 11）影视画中画：和直播一样，画中画中关掉播放页，小窗继续播；
// 从小窗点“还原”时播放页已经不在了，就在最上层重新弹出播放页（同一个会话、同一个位置，不重新起播）。
// 播放页原本由详情页的 fullScreenCover 弹出；详情页可能已经不在了，所以这里直接用 UIKit 弹在最上层的页面上，
// 不需要改 ContentView。

@MainActor
enum VODPlayPiP {
    /// 从小窗还原：重新弹出播放页
    static func present(_ session: VODPlayback) {
        guard let p = session.vodPlayer, let v = session.vodStore, let store = p.store, let top = topController() else {
            VODLog.w("画中画", "还原时找不到页面，停止播放")
            session.finishDetached(endPiP: false)
            return
        }
        weak var host: UIViewController?
        let screen = VODPlayerScreen(session: session, onClose: {
            host?.dismiss(animated: true)
        })
        .environmentObject(v)
        .environmentObject(p)
        .environmentObject(store)
        let vc = UIHostingController(rootView: AnyView(screen))
        vc.modalPresentationStyle = .fullScreen
        vc.overrideUserInterfaceStyle = .dark
        vc.view.backgroundColor = .black
        host = vc
        top.present(vc, animated: true)
    }

    /// 最上层正在显示的页面
    static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first,
              var top = window.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
