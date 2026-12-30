import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var lock: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.lock
    }

    /// 2.5.0：后台任务必须在启动完成前注册（追剧更新提醒）
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        VODRefresh.register()
        return true
    }

    /// 2.5.0：离线下载的后台会话完成后，系统把 App 唤醒交回完成回调
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == VODDownloads.sessionID { VODDownloads.shared.backgroundCompletion = completionHandler } else { completionHandler() }
    }

    /// 在后台播放时从多任务里划掉 App：关掉灵动岛 / 锁屏实时活动，不留残影
    func applicationWillTerminate(_ application: UIApplication) {
        LiveNow.endAllBlocking()
    }
}

/// 横竖屏切换（iOS 16+ 用新接口，iOS 15 用旧办法）
enum Orientation {
    static var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }

    static var isLandscape: Bool { scene?.interfaceOrientation.isLandscape ?? false }

    /// iPad：不强制转屏（分屏 / 侧拉 / 台前调度下系统也不允许），播放页按窗口大小布局
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private static func refresh() {
        var vc = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene?.windows.first?.rootViewController
        while let v = vc {
            if #available(iOS 16.0, *) { v.setNeedsUpdateOfSupportedInterfaceOrientations() }
            vc = v.presentedViewController
        }
    }

    static func set(landscape: Bool) {
        // iPad 不锁方向、不强制旋转：锁成竖屏会让横着拿的 iPad 整个界面转过去
        if isPad { return }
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
