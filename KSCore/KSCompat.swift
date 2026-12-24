// 只 vendored 了 KSPlayer 的播放核心（MEPlayer / Metal / AVPlayer / Subtitle / Core 工具），
// 没带它的 UI（Video/、SwiftUI/、Core/PlayerView 等）。这里补上核心里引用到、原本定义在那些 UI 文件里的少量成员。
import UIKit

extension KSOptions {
    /// 原定义在 Video/VideoPlayerView.swift（KSPlayerLayer 用）。NPTV 不用 KSPlayerLayer，后台视频开关由 KSCore 自己处理。
    static var canBackgroundPlay = true
}

extension UIView {
    /// 原定义在 Core/PlayerView.swift（KSPictureInPictureController 用）
    var viewController: UIViewController? {
        var next = next
        while next != nil {
            if let viewController = next as? UIViewController {
                return viewController
            }
            next = next?.next
        }
        return nil
    }
}
