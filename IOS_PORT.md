# Plana App iOS 移植说明

## 当前状态

这个分支提供可落地的 **iOS 前台版**：核心 Flutter 功能共用，移动端图库选择、照片保存、Keychain、文件导入导出与平台文案已做适配。

当前刻意不伪装支持以下能力：

- **iOS 26 以前**切到后台后长时间维持 NovelAI 流式 HTTP 或后端 WebSocket（切走时会向系统申请一段
  收尾时间，把在跑的这张收完；循环 / 队列 / AI 连出在后台不派新单，回前台再继续）。iOS 26 起
  这几样和本地超分都能在后台接着跑，见下方「后台接着跑」；
- 自绘的 Live Activity / 灵动岛（单张生成不上岛；后台接着跑时的那条进度是系统自己画的）；
- 应用内下载安装更新（「检查更新」只查本仓库 Releases 并打开 Release 页，IPA 需自行重签）；
- 「我的 → 备份」里的 Google 云端硬盘备份（需要在 Info.plist 配 GIDClientID 与回调 URL scheme，未配置时点连接会闪退；iOS 请用 iCloud 同步）。

当前 iOS 前台版另外提供：本地图库（自动汇总生成历史，也支持照片/Files 导入、元数据搜索、分类、收藏、集合与批量操作）、
在线画廊（Danbooru / Safebooru / Gelbooru / AI TAG / 法典图鉴）、生成队列管理、生成结果详情、
固定词库与精准参考库。文件夹扫描依赖桌面/Android 文件选择器；iOS 上使用系统 Files 多选导入，
避免承诺不存在的长期目录访问权限。

iOS 26 以前生成时请保持 App 在前台。Android 原有前台服务与通知逻辑不受影响。

## 后台接着跑（iOS 26+）

循环出图、生成队列、AI 助手连续出图、本地超分开跑时，会向系统提交一条**持续处理任务**
（`BGContinuedProcessingTask`）。切到别的 App 或锁屏后进程不被挂起，活照常跑完；系统在锁屏和
灵动岛上用一条实时活动显示标题（「循环出图」「Real-ESRGAN 4× 超分」）、副标题（「第 3/10 张」
「已完成 45%」）和进度条，在那里点停止等于应用里的停止：循环 / 队列 / 连出把手上这张跑完就不再续
（NAI 多半已经扣了点），本地超分当场取消。几样同时在跑时合成一条，进度按各自的进度合计。

- 原生侧在 `tool/ios/SceneDelegate.swift` 的 `ContinuedProcessing`，Dart 侧在
  `lib/core/platform/continued_work.dart`。活本身还是 Dart 里那一套，这条任务只负责「向系统担保」，
  并每秒报一次进度（出图按步数、超分按块数）—— 系统会收回长时间没有进度的任务；
- Info.plist 登记通配标识符 `$(PRODUCT_BUNDLE_IDENTIFIER).continued.*`（`prepare_ios.sh` 写入），
  不需要额外权限：只用 CPU / 神经网络引擎和网络，不申请后台 GPU；
- 只能在前台、因用户操作提交。后台自动开始的活（例如 AI 回复落地后自动开始的连出）等回到前台再补一条；
- 系统一时排不上（同时在跑的持续任务太多）、iOS 26 以前、或重签工具改了包名却没改上面那条标识符时，
  一律退回老办法：在跑的这张有收尾时间，下一张等回到前台再派；
- 从多任务里把 App 划掉，系统直接结束任务，不会有回调。

## iCloud 同步

「我的 → iCloud 同步」里选一个 iCloud Drive 文件夹后，生成历史与外部导入的原图会以
`Plana_<生成时刻>_<哈希>.png` 写进去（PNG 元数据原样保留）；另一台设备选同一个文件夹，
就会把对方的图拉进本地图库。出新图、回到前台时自动同步，也可以只做单向备份。

走「用户选的文件夹」而不是 CloudKit：重签用的描述文件不带 iCloud 容器，带 iCloud
entitlement 的包装上去起不来；文件夹授权不需要任何 entitlement，免费 Apple ID 重签也能用。
原生部分在 `tool/ios/SceneDelegate.swift` 的 `CloudFolderBridge`（书签 + NSFileCoordinator 读写）。

删除不双向同步：在哪台设备删都只删本机，文件夹里的图请到「文件」App 里删。

**重签时包名必须和描述文件的 App ID 一致。** 用显式 App ID 的描述文件（例如
`XXXXXXXXXX.app.example.name`）重签时，要把包名改成 `app.example.name`；只换证书、
保留 `com.sora214.plana.app` 的话，App 能装能用，但系统文件夹选择器点「打开」毫无反应，
面板也不关 —— iPadOS 在 App 进程里解析选中的文件夹时被拒（日志：`Could not resolve
bookmark … NSCocoaErrorDomain 257`、`Tried to call delegate -documentBrowser:didPickDocumentURLs:
with an empty array of items`），根本不会回调 App。通配 App ID（`XXXXXXXXXX.*`）的描述文件
签名时 App ID 跟着包名走，按理不会碰到（未实测）。
改包名等于装一个新 App，旧包里的图库与设置不会自动带过去。

## 一键生成 iOS 工程

要求：

- macOS；
- Xcode（首次安装后至少启动一次）；
- Flutter 3.50.1 或更新版本（Dart 3.14+，pubspec 的 `environment` 卡着）；
- 若生成的工程含有 `ios/Podfile`，还需安装 CocoaPods。

在项目根目录执行：

```bash
chmod +x tool/prepare_ios.sh
./tool/prepare_ios.sh
```

脚本会：

1. 用你本机 Flutter 的模板创建 `ios/`，注入 `tool/ios/` 下的 AppDelegate / SceneDelegate
   （iCloud 文件夹、文件导出、后台收尾、拖放导入几座原生桥都在 SceneDelegate 上），
   并检查它们真的接进了工程 —— 旧版 Flutter 生成的 `ios/` 没有 UIScene 时直接报错；
2. 拷入隐私清单 `PrivacyInfo.xcprivacy` 并挂进 Runner 的资源（上传 App Store / TestFlight 必需）；
3. 设置最低 iOS 16；
4. 写入照片保存、局域网权限说明；
5. 仅允许 ATS 本地网络访问，不为公网全局放开明文流量；
6. 只生成 iOS 的 App Icon（不含透明通道，不动入库的 android/），Xcode 26 起改用
   Liquid Glass 分层图标 `icons/AppIcon.icon`（见下方「App 图标」）；
7. 获取依赖；工程使用 CocoaPods 时改好 Podfile（iOS 16、关掉 file_picker 的音乐选择器）并安装 Pods；
8. 执行一次无签名 Debug 编译检查。

`ios/` 是旧版 Flutter 生成的、或想按当前 Flutter 模板重来时：

```bash
./tool/prepare_ios.sh --clean
```

如只想生成工程而暂不编译：

```bash
./tool/prepare_ios.sh --skip-build
```

## App 图标

- **iOS 26 起**用 `icons/AppIcon.icon`（Icon Composer 的文档包，文件夹形式）。三层：背景渐变
  （`icon.json` 里的 `fill-specializations`，浅色暖黄、深色暖黑）、`Assets/letters.png`（NAI 字，
  白色磨砂玻璃、偏通透，阴影带字的颜色，深色外观改成黄色）、`Assets/character.png`（角色，不开玻璃）。玻璃高光、阴影，
  以及深色 / 着色 / 透明几种外观都由系统按这份描述现画。`groups` 里**排在前面的组画在上面**。
- **iOS 26 以前**的系统用 Xcode 从 `.icon` 拍平生成的图（浅色外观，渐变背景和玻璃高光都烤进去）。
  `.icon` 和 flutter_launcher_icons 生成的 `AppIcon.appiconset` 同名，Xcode 26+ 只认 `.icon`，
  appiconset 整套不进包；`--enable-icon-stack-fallback-generation=disabled` 这个 actool 开关
  在 Xcode 27.2 上实测不起作用，也别往 pbxproj 里写 `ASSETCATALOG_*`：flutter_launcher_icons
  每跑一次都会把这类行改成 `= AppIcon;`。用 Xcode 26 以前编译时脚本跳过 `.icon`，
  只用 `icons/app_icon.png` 那张平面图。
- **改图标**：用 Xcode 自带的 Icon Composer 打开 `icons/AppIcon.icon` 调整后存回即可。命令行预览
  某种外观：

  ```bash
  ICTOOL="$(dirname "$(xcode-select -p)")/Applications/Icon Composer.app/Contents/Executables/ictool"
  "$ICTOOL" icons/AppIcon.icon --export-image --output-file /tmp/icon.png \
    --platform iOS --rendition Dark --width 512 --height 512 --scale 1
  # --rendition: Default / Dark / TintedLight / TintedDark / ClearLight / ClearDark
  ```

- README 顶上那颗是 ictool 渲染的浅色外观（`screenshots/app_icon.png`，256²、sRGB），改了 `.icon` 记得重出一张。
- 两张图层是从 `icons/app_icon.png` 里拆出来的（被角色挡住的那截 NAI 字按字形补齐）。换了平面图，
  `.icon` 不会跟着变，要重新拆层。

## 真机运行

1. 打开 `ios/Runner.xcworkspace`，不要打开 `.xcodeproj`；
2. 选择 `Runner` target；
3. 在 **Signing & Capabilities** 选择自己的 Team；
4. 如果 Bundle Identifier 被占用，改成你自己的唯一标识；
5. 连接 iPhone 并点击 Run。

免费 Apple ID 签名通常只能在设备上保留约 7 天；正式 TestFlight / App Store 分发需要 Apple Developer Program。

## 本地构建未签名 IPA

在 macOS 的项目根目录准备工程并编译 Release 版本：

```bash
./tool/prepare_ios.sh --skip-build
flutter build ios --release --no-codesign
```

编译产物是 `build/ios/iphoneos/Runner.app`。在临时目录打包，避免混入旧文件：

```bash
plana_package_dir=$(mktemp -d)
mkdir -p "$plana_package_dir/Payload"
ditto build/ios/iphoneos/Runner.app "$plana_package_dir/Payload/Runner.app"
ditto -c -k --keepParent "$plana_package_dir/Payload" build/ios/Plana-App-unsigned.ipa
rm -rf "$plana_package_dir"
unzip -tq build/ios/Plana-App-unsigned.ipa
shasum -a 256 build/ios/Plana-App-unsigned.ipa > build/ios/Plana-App-unsigned.sha256
```

该 IPA 未签名，需用 Sideloadly、AltStore 等工具，以自己的 Apple ID 重签安装。
本地构建完成后可将 IPA 与 SHA-256 文件上传到 GitHub Releases。

**Release 的 tag 用 `ios-v<版本>-<构建号>`**（如 `ios-v1.2.5-25`，即 pubspec 的
`version: 1.2.5+25`）。App 内「检查更新」查本仓库的 Releases，按版本号、再按构建号判断
有没有新版；同一版本重新发包请升构建号，否则已装的包看不出它是新的。

## iOS 专属的实现

- **网络**：HTTP 走系统 URLSession（`cupertino_http`，见 `lib/core/net/url_session.dart`）：
  HTTP/2 多路复用、跟随系统代理与描述文件证书。第三方中转仍走 dart:io 的短保活池，
  Bot 的 WebSocket 仍是 dart:io。
- **自动打码**：检测模型是 Core ML 包（`assets/models/censor_n.mlpackage`，由
  `tool/coreml/convert_censor.py` 从上游 YOLOv8n 权重转出），首次使用时在设备上编译并缓存，
  推理可以排到神经网络引擎上；包里不再带 ONNX Runtime。
- **后台收尾、导出、iCloud 文件夹、拖放导入**：都是 `tool/ios/SceneDelegate.swift` 里的原生桥。

## Flutter 版本与 material_ui

工程跟 Flutter 3.50.1。3.50 起 `package:flutter/material.dart` / `cupertino.dart` 标为弃用、
改由独立包 `material_ui` / `cupertino_ui` 提供，`flutter analyze` 会给两百多条
`deprecated_member_use` 提示。**暂不迁移**：迁移要改到两百多个文件的 import，合并上游
Plana-App 时会大面积冲突；旧库只是弃用、照常可用，等上游迁了再跟
（`dart fix --apply --code=migrate_design_widgets`）。

## CI

`.github/workflows/ios.yml`：每次推送在 Linux 上跑 `flutter analyze` 与全部测试，再在 macOS 上
按 `prepare_ios.sh` 现生成工程、编一次无签名 Release 并把未签名 IPA 作为构建产物留 14 天。
CI 不会自动发 Release：要发版时在 Actions 页手动 Run workflow 并勾上「发 Release」，会按 pubspec 的
`version` 建 `ios-v<版本>-<构建号>` 的 tag 和 Release，附 IPA 与 SHA-256。

## 首轮真机检查

- Token 与账号密码登录后重启仍能从 Keychain 读取；
- 选择单图、多图，以及从系统 Files 导入文件；
- 保存 PNG/JPG、批量保存和自定义相册；
- 导入/导出 `.naiv4vibe`、bundle 与 JSON；
- 直连生成、Bot 生成、取消、队列及有限循环；
- iOS 26：循环 / 本地超分开跑后切走，锁屏与灵动岛上有进度、在那里点停止能停下；回到应用图都在；
- 锁屏或切换 App 后回到前台的错误提示是否清楚；
- 局域网自建后端；若使用明文 HTTP，优先改成 HTTPS。
- iCloud 同步：选 iCloud Drive 文件夹、重启后仍记得文件夹、两台设备互相拉到对方的图。

## 后台生成的后续方案

iOS 26 的持续处理任务已经接上（见上），下面是给 iOS 26 以前、以及单张生成的备选：

- 直连 NovelAI：用 Swift `URLSession` 后台传输承接非流式端点；
- 自建后端：提交服务器任务后保存 task ID，恢复前台时继续轮询；
- 完成提醒：由服务器通过 APNs 推送；
- 灵动岛：自建 ActivityKit Widget Extension 只能展示状态、不能保活，重签时还要给扩展单独配描述文件，
  暂不做（iOS 26 起后台接着跑的那条进度系统会自己画）。

## 分发提醒

仓库采用 GPL-3.0。正式 App Store 分发前应确认 GPLv3 与 Apple 分发条款、素材权利、NovelAI 第三方客户端政策及生成内容审核要求。本文不是法律意见。
