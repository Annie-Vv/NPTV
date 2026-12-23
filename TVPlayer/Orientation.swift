import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var lock: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.lock
    }
}

/// 横竖屏切换（iOS 16+ 用新接口，iOS 15 用旧办法）
enum Orientation {
    static var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }

    static var isLandscape: Bool { scene?.interfaceOrientation.isLandscape ?? false }

    private static func refresh() {
        var vc = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene?.windows.first?.rootViewController
        while let v = vc {
            if #available(iOS 16.0, *) { v.setNeedsUpdateOfSupportedInterfaceOrientations() }
            vc = v.presentedViewController
        }
    }

    static func set(landscape: Bool) {
        AppDelegate.lock = landscape ? .landscape : .portrait
        refresh()
        if #available(iOS 16.0, *) {
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { _ in }
        } else {
            let o: UIInterfaceOrientation = landscape ? .landscapeRight : .portrait
            UIDevice.current.setValue(o.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    /// 退出播放后恢复跟随手机方向
    static func unlock() {
        AppDelegate.lock = .allButUpsideDown
        refresh()
    }
}
