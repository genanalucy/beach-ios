# Beach iOS

Beach 是适用于 iOS 17 及以上 iPhone 的媒体客户端。可以连接自己的 Emby 或 Beach 服务。应用不提供影视内容。

[下载与更新](https://github.com/genanalucy/beach-releases/releases) · [反馈问题](https://github.com/genanalucy/beach-releases/issues)

## 播放

在「我的 → 播放器设置」中选择 MPV 或 VLC，重新打开影片后生效。MPV 支持内嵌字幕、音轨选择、画质预设和本地着色器。先使用原始画质，按需开启显示插值。系统画中画和设备硬解需在真机上测试。

## 构建

在 macOS 上安装 Xcode、XcodeGen 和 CocoaPods，选定完整 Xcode 开发环境。在仓库根目录运行以下命令生成未签名 IPA。

```bash
bash scripts/build-ipa.sh
```

产物位于 `build/Beach-unsigned.ipa`。安装到 iPhone 前需要自行签名。也可运行 `xcodegen generate` 和 `pod install`，再用 Xcode 打开 `Beach.xcworkspace` 配置自己的开发团队。GitHub Actions 的手动工作流还会在模拟器上进行回归测试。

本仓库只包含 iOS 客户端和构建所需的资源。反馈时请勿粘贴访问令牌、完整播放地址或个人服务器信息。

## 第三方组件

使用 [MPVKit](https://github.com/mpvkit/MPVKit)、[MobileVLCKit](https://code.videolan.org/videolan/VLCKit)、[Anime4K](https://github.com/bloc97/Anime4K) 和 [Mozilla CA 证书集](https://curl.se/docs/caextract.html)。详见[播放组件许可](Beach/PlaybackLicenses.txt)和[着色器署名](Beach/Anime4K_Upscale_CNN_x2_S.glsl)。
