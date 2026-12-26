# NPTV

iOS 直播 + 影视点播播放器。支持添加任意 m3u / txt 直播订阅与影视源，SwiftUI 界面，iOS 26 原生液态玻璃。

> 最新安装包见 [Releases](https://github.com/Annie-Vv/NPTV/releases/latest)。每次推送到 main，GitHub Actions 自动编译未签名 IPA 并发布到 Releases，同时更新 `docs/version.json` 更新清单。

<p>
<img src="docs/screenshots/1-home.jpg" width="19%">
<img src="docs/screenshots/2-player.jpg" width="19%">
<img src="docs/screenshots/3-settings.jpg" width="19%">
<img src="docs/screenshots/4-settings-2.jpg" width="19%">
<img src="docs/screenshots/5-config.jpg" width="19%">
</p>

## 功能

### 直播

- 两列频道网格：实时预览图、正在播 / 下一个节目（EPG）、线路延迟
- 支持 HLS、HTTP-TS（udpxy）、RTMP、RTSP、UDP/RTP 等协议，HEVC 4K
- 同名频道多线路自动合并，卡顿自动重连与故障切换，记住每频道首选线路
- 左 / 中 / 右滑动手势：亮度 / 换台 / 音量（可自定义）
- 横屏适应 / 填充 / 拉伸，画面比例与分辨率上限可调

### 影视点播

- 支持苹果 CMS v10 采集接口与 TVBox type 4 影视源、TVBox 配置导入
- 全局搜索、分类浏览、播放记录与收藏、断点续播
- 插播广告识别与自动跳过（规则 + 通用判断）
- 点播手势：左侧亮度、右侧音量、左右滑动快进快退

### 播放与系统

- 多播放内核自动选择与回退：系统（AVPlayer）/ VLC / MPV / KSPlayer / AetherEngine
- 画面增强（iOS 26）：ML 超分辨率、低延迟补帧
- 画中画、后台播放、灵动岛与锁屏实时活动、DLNA 投屏、AirPlay
- 深色 / 浅色 / 跟随系统，15 种界面语言，缓存清理

## 下载与安装

- 系统要求：iOS 15.0 及以上（部分功能需要更高系统版本，如画面增强需要 iOS 26）
- 在 [Releases](https://github.com/Annie-Vv/NPTV/releases/latest) 下载未签名 IPA，使用 Sideloadly / AltStore / 自己的证书签名安装
- App 内可检查更新，更新清单位于 `docs/version.json`

## 说明

NPTV 只是播放器，本身不提供任何频道或节目内容；订阅源与影视源由用户自行添加，请遵守当地法律法规。

## 第三方组件

- [MobileVLCKit](https://code.videolan.org/videolan/VLCKit)（VideoLAN，LGPL-2.1）— VLC 播放内核
- [MPVKit](https://github.com/mpvkit/MPVKit)（libmpv + FFmpeg，LGPL-3.0）— MPV 播放内核
- [KSPlayer](https://github.com/kingslay/KSPlayer)（kingslay，GPL-3.0）— KSPlayer 播放内核
- [AetherEngine](https://github.com/superuser404notfound/AetherEngine)（Vincent Herbst，LGPL-3.0 + App Store 例外）— AetherEngine 播放内核，iOS 17.4+ 可用
- [LiquidGlass](https://github.com/metneo/LiquidGlass)（metneo，MIT）— 液态玻璃界面效果

## 许可

NPTV 以 [GNU 通用公共许可证 v3.0（GPL-3.0）](LICENSE.md) 开源，Copyright © 2026 Annie-Vv。你可以自由使用、修改和分发；分发修改后的版本时，必须同样以 GPL-3.0 开源并保留版权声明。
