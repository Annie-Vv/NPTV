import UIKit
import MobileVLCKit

/// 安全回收 VLC 播放器。
///
/// libVLC 的 stop / 销毁会等待解码、网络、画面输出线程退出；而画面输出线程在创建/销毁时
/// 又要同步回到主线程。若在主线程上 stop 或释放最后一个引用，两边互相等待，主线程卡死，
/// 10 秒后被系统看门狗杀掉（崩溃日志 0x8BADF00D，libvlc_media_player_destroy → pthread_join）。
/// 这里把 stop 和最后一次释放都放到后台串行队列，主线程永远不等 VLC。
enum VLCReaper {
    /// 并发队列：每个旧播放器各自 stop，不会排在前一个（卡在网络上的）后面，旧声音不再拖着播
    private static let queue = DispatchQueue(label: "nptv.vlc.reaper", qos: .userInitiated, attributes: .concurrent)

    private final class Box: @unchecked Sendable {
        var player: VLCMediaPlayer?
        var keep: [AnyObject]
        init(_ p: VLCMediaPlayer, _ k: [AnyObject]) { player = p; keep = k }
    }

    /// 交出播放器（调用方不要再持有它）。keep：需要活到播放器销毁之后的对象（帧回调等）。
    /// done 在主线程执行，适合移除画面容器。
    @MainActor
    static func retire(_ p: VLCMediaPlayer, keep: [AnyObject] = [], done: (@MainActor () -> Void)? = nil) {
        p.delegate = nil
        // 换台时旧频道必须马上无声。单靠静音不保险（输出还没建好时静音会失败，之后声音又出来），
        // 所以四道一起上，都是只发指令、不等线程的操作，主线程安全：
        // 1. 音量 0  2. 静音  3. 关掉音轨（音频解码器直接撤掉）  4. 暂停（停止往声卡送数据）
        p.audio?.volume = 0
        p.audio?.isMuted = true
        p.currentAudioTrackIndex = -1
        if p.isPlaying { p.pause() }
        let box = Box(p, keep)
        queue.async {
            box.player?.stop()
            // 稍等调用方在主线程放掉自己的引用，确保最后一次释放发生在后台
            Thread.sleep(forTimeInterval: 0.3)
            box.player = nil          // libvlc 销毁（等线程退出）在后台完成
            box.keep.removeAll()
            if let d = done { DispatchQueue.main.async { d() } }
        }
    }
}
