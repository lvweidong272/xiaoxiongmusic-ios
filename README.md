# 小熊音乐 · iOS

面向 iPhone 的离线播放器。目标为 iOS 17 及以上，使用 SwiftUI、AVFoundation 和 MediaPlayer，无第三方应用依赖。默认 Bundle ID 为 `com.xiaoxiong.music`。

## 在 iPhone 上使用

- 首次打开会载入可删除的 48 秒原创器乐试听曲《星海来信》，默认暂停。配套的示例歌词用于体验同步定位。
- 点右上角 **＋**，从“文件”多选歌曲，可同时选同名的 `.lrc`。例如 `歌手 - 曲名.mp3` 和 `歌手 - 曲名.lrc`。音频复制到应用内，卸载前请另行保留原文件。
- 可导入 MP3、M4A、AAC、WAV、FLAC、AIF、AIFF、CAF、ALAC。实际支持取决于系统解码器和音频编码。相同文件名且内容一致的音频会跳过。
- 点击封面显示同步歌词，点歌词行可跳转。若文件名不同，播放页的 **… → 为当前歌曲导入 LRC** 可单独指定。歌词支持 UTF-8 和带 BOM 的 UTF-16，单个文件最多 2 MB。
- 整曲波形由本地音频解码计算。拖动预览时间和歌词，松手跳转。尚未分析完或无法分析时显示直线进度条。
- 从 **曲库** 播放全部歌曲、喜欢或推荐结果，列表右侧可收藏，左滑可移除应用内副本。推荐仅使用设备上的收藏、完播、快速切歌和歌手偏好。无账号或在线曲源。
- 播放器左侧切换列表循环、随机或单曲循环，右侧查看当前队列。播放器按实际队列准备下一首。重开应用恢复上次歌曲和已保存的进度，保持暂停。

## 在 Windows 上获取未签名 IPA

在 [GitHub Actions](https://github.com/lvweidong272/xiaoxiongmusic-ios/actions/workflows/ios.yml) 查看本项目的构建记录。使用自己的仓库时需开启 GitHub Actions，无需向仓库提供签名证书。macOS 运行器的用量和费用取决于账户设置。

1. 在仓库打开 **Actions → Build unsigned iOS IPA → Run workflow**。
2. 选包含本项目的默认分支，普通版保持 **carplay** 未勾选，点击 **Run workflow**。
3. 流程会在 macOS 上运行 iPhone 模拟器 XCTest，再构建 Release 真机程序并检查 IPA 结构。
4. 成功后从该次运行的 **Artifacts** 下载 `BearMusic-unsigned.ipa`。构建日志末尾提供 SHA-256。产物默认保留 7 天。
5. 使用自己的签名工具和适用的描述文件签名后安装。每台设备需满足相应的签名与安装条件。保留相同的应用标识和签名团队有助于后续覆盖升级。

维护者推送 `ios-build-*` 标签也会触发普通版构建。只推送分支不会自动打包。**仅在希望公开下载时**使用 `ios-build-preview-*` 标签。预览任务使用 macOS 15 和 Xcode 26.3，成功后在 [GitHub Releases](https://github.com/lvweidong272/xiaoxiongmusic-ios/releases) 公开未签名 IPA、SHA-256 校验文件和可用的模拟器截图。普通构建仅在 Actions 保留产物。

如需在 Mac 本地运行，可用 Xcode 16 或更新版本打开 `BearMusic.xcodeproj`，选择共享方案 **BearMusic**。安装 iOS 17 或更新的模拟器运行时后，也可以在项目根目录运行以下命令。

```bash
bash scripts/build-ios.sh
```

产物保存在 `build/BearMusic-unsigned.ipa`。使用 [GitHub macOS 运行器](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-arm64-Readme.md) 时，脚本优先选择新系统上可用的 iPhone 17 Pro Max 模拟器。

## CarPlay 与后台播放

普通版提供后台播放、系统“正在播放”信息、锁屏和外部媒体按键控制。车机是否显示这些系统控件还取决于设备和连接环境。

独立 CarPlay 界面使用系统模板，提供推荐、喜欢、曲库和正在播放，和手机共用播放器。车机列表遵循系统规定的最大项目数。按 [Apple CarPlay 开发说明](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development)，独立界面需要 Apple 批准 [CarPlay Audio](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.carplay-audio) 权限，并关联到 App ID 和描述文件。

获得相应授权后，勾选工作流的 **carplay** 或运行 `CARPLAY=1 bash scripts/build-ios.sh`。生成的 `BearMusic-CarPlay-unsigned.ipa` 包含车机场景。签名时需使用带该权限的描述文件并保留 `Config/CarPlay.entitlements` 中的权限。开关本身无法授予权限。

## 测试

安装带平台开发依赖的 Swift 5.10 或更新工具链后，可在 Windows、Linux 或 macOS 上运行 `swift test`。此命令只覆盖可移植核心逻辑。完整应用与音频集成测试需要 Xcode。

真机验证时建议使用两首自己的歌与配套歌词，依次检查切换、收藏、波形拖动、滚动歌词和重新打开。再测试锁屏切歌、拔出耳机、来电恢复、蓝牙及后台连续播放。CarPlay 需另行验证车机连接、断开与重连。
