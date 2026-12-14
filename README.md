# 小熊音乐 · iOS

面向 iPhone 的自签预览版，支持 iOS 17 及以上。使用 SwiftUI、AVFoundation、MediaPlayer 和 WebKit。默认应用标识为 `com.xiaoxiong.music`。

## 从这里开始

1. 打开应用会看到一首可删除的 48 秒原创器乐试听曲《星海来信》，配有示例歌词。首次启动保持暂停。
2. 点右上角 **音源** 查看线路、导入配置或脚本、测试搜索、调整音质和缓存。首次使用已开启小窝、小狗、小云、小Q 和汽水五条线路。哔哩哔哩和小粉默认关闭。
3. 点放大镜，输入歌名或歌手。可以限定某条线路，或点 **查找可播** 分批检查小段音频。混合搜索会兼顾直接取音和跨线路匹配，点 **再查一组** 可检查更多版本。检测结果仅代表当时能读取音频开头。来源可能限制地区、账号或特定录音的使用。在线播放时会标注实际来源。
4. 上下滑动封面切歌，点封面查看同步歌词，点歌词行跳转。拖动波形预览时间与歌词，松开定位。波形由本地文件或完整音频缓存解码计算，分析期间使用可拖动的直线进度条。
5. 点 **发现** 进入私人电台、探索新歌、喜欢的歌或 DJ 电台。喜欢、少推荐、听歌时长、听完和快速切歌会影响本机排序。DJ 电台会按所选场景、节奏风格与偏好排歌，可切换氛围和自定义关键词，保留歌曲原速。
6. **我的** 提供收藏、历史、曲库、已缓存和歌单。可创建歌单、编辑歌曲资料或移除本机副本。退出应用会保存进度，重新打开先暂停。

## 音源和音质

- **音源 → 导入音源 → 使用链接 → 读取** 可预览 HTTPS 链接，也可通过 **选择文件** 选取 UTF-8 编码的 JSON 或 JS。请勿向第三方发送密码、密钥、脚本内的私人地址或签名证书。
- JSON 支持带注释头和 `lines` 的线路配置，可刷新订阅并保留个人开关。只有搜索和详情函数名的配置无法授予取音服务权限。**测试线路** 反映目录搜索状态。内置目录走在线服务，返回结果和接口可能变化。
- 可使用本人有权使用的 [LX 自定义音源](https://lxmusic.toside.cn/mobile/custom-source)。导入 JS 前会显示确认。支持常见的初始化、取音、歌词和部分 HTTPS 请求，具备响应大小和超时限制。需要完整桌面运行环境、特定加密或压缩扩展、Cookie、专有授权或 HTTP 明文接口的脚本可能不兼容。仅安装可信脚本。
- **Windows 兼容取音接口** 只供有权访问相应服务的用户填写。请使用完整 HTTPS 接口地址。应用向该地址发送 JSON 格式的 POST 请求，仅含 `source`、`rid`、`level`。成功响应应包含 `code: 0` 和 `data.url`，可选 `data.level`、`data.duration`。订阅不能自动配置接口。需要原客户端专属票据或设备签名的服务无法直接使用。
- 播放优先使用本人设置的兼容接口、LX 取音源和可用的公开音频，再尝试已开启线路中歌名、歌手和时长相符的录音。没有可播放地址时可以重试或搜索其他版本。本项目不包含任何第三方客户端凭据或付费曲库权限。
- 音质默认 **自动**。网络正常时优先请求高品质，网络受限时优先标准。可在歌曲标题旁记住标准、高品质、无损或 Hi-Res 偏好。LX 模式按提供方声明逐级尝试，曲目本身可能无该等级。切换时先检查新音频，再从当前进度继续。没有可确认品质的直链显示 **源端音质**。固定直链播放时调整偏好不会中断当前歌曲。
- 播放器按队列预热下一首。网络较差时减少额外请求，等待缓冲并有限重试。缓存默认 512 MB，非计费网络下连续播放后尝试缓存可独立解码的完整歌曲，可调上限和清空。iOS 可能收回缓存空间，原始音频应另行备份。

## 本地歌曲和资料

- 在 **我的 → 导入本地音乐和同名 LRC 歌词** 或播放页 **… → 导入本地音乐** 多选歌曲，可同时选同名的歌词文件，例如 `歌手 - 曲名.mp3` 和 `歌手 - 曲名.lrc`。音频复制到应用内。支持 MP3、M4A、AAC、WAV、FLAC、AIF、AIFF、CAF、ALAC，实际支持取决于系统解码器和编码。
- 播放页 **… → 导入 LRC 歌词** 可指定不同文件名的歌词。支持 UTF-8 及带 BOM 的 UTF-16，单个文件最多 2 MB。**… → 从文件更换封面** 支持不超过 15 MB 的图片。
- 优先读取现有资料和内嵌标签。开启 **自动补全歌曲信息** 后，可使用歌曲标识、歌名、歌手、专辑和时长，从原始来源、Apple 音乐目录或 LRCLIB 匹配缺失资料。可关闭自动补齐，也可点 **… → 补齐歌曲资料** 单次查找。找不到可靠匹配时保留现状，手动歌词和已有封面优先。
- 偏好、收藏和收听数据保存在设备上。在线搜索会把关键词发给所选服务，电台可能发送歌手名、风格或自定义关键词。脚本能取得所请求歌曲的信息并发起受限制的网络请求。请按来源使用条款和授权使用服务。

## 在 Windows 上获取未签名 IPA

在 [GitHub Actions](https://github.com/lvweidong272/xiaoxiongmusic-ios/actions/workflows/ios.yml) 查看本项目的构建记录。使用自己的仓库时需开启 GitHub Actions，无需向仓库提供签名证书。macOS 运行器的用量和费用取决于账户设置。

1. 在仓库打开 **Actions → Build unsigned iOS IPA → Run workflow**。
2. 选包含本项目的默认分支，普通版保持 **carplay** 未勾选，点击 **Run workflow**。
3. 流程会在 macOS 上运行 iPhone 模拟器 XCTest，再构建 Release 真机程序并检查 IPA 结构。
4. 成功后从该次运行的 **Artifacts** 下载 `BearMusic-unsigned.ipa`。构建日志末尾提供 SHA-256。产物默认保留 7 天。
5. 使用自己的签名工具和适用的描述文件签名后安装。每台设备需满足相应的签名与安装条件。保留相同的应用标识和签名团队有助于后续覆盖升级。

维护者推送 `ios-build-*` 标签也会触发构建，其中 `ios-build-carplay-*` 专用于带车机场景的测试包。只推送分支不会自动打包。**仅在希望公开下载时**使用 `ios-build-preview-*` 标签。预览任务使用 macOS 15，优先采用 Xcode 26.3，成功后在 [GitHub Releases](https://github.com/lvweidong272/xiaoxiongmusic-ios/releases) 公开普通版未签名 IPA、SHA-256 校验文件和可用的模拟器截图。其余构建仅在 Actions 保留产物。

如需在 Mac 本地运行，可用 Xcode 16 或更新版本打开 `BearMusic.xcodeproj`，选择共享方案 **BearMusic**。安装 iOS 17 或更新的模拟器运行时后，也可以在项目根目录运行以下命令。

```bash
bash scripts/build-ios.sh
```

产物保存在 `build/BearMusic-unsigned.ipa`。使用 [GitHub macOS 运行器](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-arm64-Readme.md) 时，脚本优先选择新系统上可用的 iPhone 17 Pro Max 模拟器。

## CarPlay 与后台播放

普通版提供后台播放、系统“正在播放”信息、锁屏和外部媒体按键控制。在支持灵动岛的 iPhone 上，可按住正在播放的活动展开系统控件，轻点返回应用。[灵动岛的显示与交互由 iOS 决定](https://support.apple.com/guide/iphone/view-live-activities-in-the-dynamic-island-iph28f50d10d/ios)。车机是否显示这些系统控件还取决于设备和连接环境。

独立 CarPlay 界面使用系统模板，提供推荐、喜欢、曲库和正在播放，和手机共用播放器。车机列表遵循系统规定的最大项目数。按 [Apple CarPlay 开发说明](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development)，独立界面需要 Apple 批准 [CarPlay Audio](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.carplay-audio) 权限，并关联到 App ID 和描述文件。

获得相应授权后，勾选工作流的 **carplay** 或运行 `CARPLAY=1 bash scripts/build-ios.sh`。生成的 `BearMusic-CarPlay-unsigned.ipa` 包含车机场景。签名时需使用带该权限的描述文件并保留 `Config/CarPlay.entitlements` 中的权限。开关本身无法授予权限。

## 分发与测试

当前为自签预览。公开上架前需要核实各来源的服务及内容授权，评估 JS 运行、缓存功能和第三方数据处理，完善隐私披露并按 [App Store 审核指南](https://developer.apple.com/app-store/review/guidelines/) 复核。签名时应保留原包的 `UILaunchStoryboardName`、编译后的 `LaunchScreen.storyboardc` 和后台音频配置。

安装带平台开发依赖的 Swift 5.10 或更新工具链后，可在 Windows、Linux 或 macOS 上运行 `swift test`。此命令只覆盖可移植核心逻辑。完整应用与音频集成测试需要 Xcode。

真机验证时建议使用两首自己的歌与配套歌词，依次检查切换、收藏、波形拖动、滚动歌词和重新打开。再测试锁屏切歌、拔出耳机、来电恢复、蓝牙及后台连续播放。CarPlay 需另行验证车机连接、断开与重连。
