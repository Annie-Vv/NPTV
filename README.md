# NPTV

iOS 直播播放器，支持添加任意 m3u / txt 订阅。SwiftUI + VLC 内核，iOS 26 原生液态玻璃界面。

<p>
<img src="docs/screenshots/1-home.jpg" width="19%">
<img src="docs/screenshots/2-player.jpg" width="19%">
<img src="docs/screenshots/3-settings.jpg" width="19%">
<img src="docs/screenshots/4-settings-2.jpg" width="19%">
<img src="docs/screenshots/5-config.jpg" width="19%">
</p>

- 两列频道网格：实时预览图、正在播 / 下一个节目、线路延迟
- 播放器支持 HLS、HTTP-TS（udpxy）、HEVC 4K；多线路自动合并与故障切换
- 左 / 中 / 右滑动手势：亮度 / 换台 / 音量
- 画面增强（iOS 26）：超分辨率、低延迟补帧
- 灵动岛与锁屏实时活动、后台播放
- 横屏 适应 / 填充 / 拉伸，深色 / 浅色 / 跟随系统，15 种界面语言，缓存清理

每次推送到 main，GitHub Actions 自动编译未签名 IPA，发布在 Releases 里。
