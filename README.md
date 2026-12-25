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

## 许可

NPTV 以 [GNU 通用公共许可证 v3.0（GPL-3.0）](LICENSE.md) 开源，Copyright © 2026 Annie-Vv。你可以自由使用、修改和分发；分发修改后的版本时，必须同样以 GPL-3.0 开源并保留版权声明。

第三方组件：

- [MobileVLCKit](https://code.videolan.org/videolan/VLCKit)（VideoLAN，LGPL-2.1）— 播放内核
- [MPVKit](https://github.com/mpvkit/MPVKit)（libmpv + FFmpeg，LGPL-3.0）— MPV 播放内核
- [KSPlayer](https://github.com/kingslay/KSPlayer) 2.3.4（kingslay，GPL-3.0）— KSPlayer 播放内核，源码位于 `KSCore/KSPlayer`（仅保留播放核心，按 GPL-3.0 随 NPTV 开源，改动处标注 `NPTV:`）
- [AetherEngine](https://github.com/superuser404notfound/AetherEngine) 7.85.0（Vincent Herbst，LGPL-3.0 + App Store 例外，未修改）— AetherEngine 播放内核，iOS 17.4+ 可用；其 FFmpeg 来自 [FFmpegBuild](https://github.com/superuser404notfound/FFmpegBuild)（FFmpeg n9.1，LGPL-2.1+，以 `AetherLib*.framework` 动态库嵌入，可替换为同版本的自编译版本）
- [LiquidGlass](https://github.com/metneo/LiquidGlass)（metneo，MIT，commit e04d6b8）— 液态玻璃界面效果：iOS 26 使用系统原生 Liquid Glass，iOS 15–25 使用其仿制效果；源码位于 `TVPlayer/ThirdParty/LiquidGlass`（只保留 SwiftUI 部分，改动处标注 `NPTV edit`，许可证见 `LiquidGlass-LICENSE.txt`）

NPTV 只是播放器，本身不提供任何频道或节目内容；订阅源由用户自行添加，请遵守当地法律法规。
