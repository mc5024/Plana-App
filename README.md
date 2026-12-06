<div align="center">

<img src="screenshots/app_icon.png" width="96" alt="Plana App">

# Plana App For iOS

**NovelAI 第三方iOS客户端** —— 更舒适的 AI 绘图iOS创作端

[![License](https://img.shields.io/badge/license-GPL--3.0-blue.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/StingGrey/Plana-App-ios?include_prereleases&label=iOS%20release)](https://github.com/StingGrey/Plana-App-ios/releases)
[![iOS](https://img.shields.io/badge/iOS-16%2B%20beta-000000?logo=apple&logoColor=white)](IOS_PORT.md)
[![Flutter](https://img.shields.io/badge/built%20with-Flutter-02569B?logo=flutter&logoColor=white)](https://flutter.dev)

[![下载最新版 IPA](https://img.shields.io/github/v/release/StingGrey/Plana-App-ios?label=%E4%B8%8B%E8%BD%BD%20IPA&style=for-the-badge&logo=apple&logoColor=white&color=000000)](https://github.com/StingGrey/Plana-App-ios/releases/latest)

**简体中文** · [English](README.en.md)

</div>

---

## 亮点

- **提示词编辑器** 专为移动端设计的独占全屏编辑页,底部自动弹出补全候选;正文支持文本与芯片两种显示形态,
  权重面板提供权重增减与清除、复制、禁用、删除及 SD 语法转换

- **标签补全与翻译** 支持中英文搜词与搜角色,输中文或拼音(`yinfa` / `yf`)也能联想出英文 tag,
  本地词库离线秒出,再并进 DanbooruSearch 的在线语义搜索;候选附中文释义、热度、Danbooru 摘要与别名,标签自动翻译

- **后台生成(Android)** 退至后台继续出图不中断,进度常驻通知栏,并适配灵动岛与状态栏胶囊(Android 16)

- **队列与循环** 多组标签可连续入队依次生成;循环出图可指定张数或不限,随时暂停

- **参数导入** 高级导入面板完整展示图片内嵌的元数据并支持逐项勾选,兼容 NAI 隐写信息与 ComfyUI / A1111 元数据

- **本地图库** 原图与参数快照本地留存,可按模型与标签检索,导出时元数据可保留、清除或改写;
  支持按住抬起预览、胶片条拖至垃圾条删除、网格多选批量操作;删除图片后继续显示相邻作品;
  日期可按今天、近 7 / 30 天、指定日期或范围筛选,范围日历支持拖动起止日期

- **素材库** 灵感库按角色 / 画风 / 场景归类存储并可生成预览图;Vibe 库支持 `.naiv4vibe` 导入导出与逐模型编码管理;
  角色参考图库留存用过的参考图

- **法典图鉴** 可浏览社区整理的提示词、画师串与合集,一键加入创作页;选法典里还有「社区绘集」实时投稿广场,能按最新 / 最多喜欢 / 本周精选 / 随机刷,按分类、模型、画师、创作者筛,原图带生成参数可直接导入

- **用量统计** 本机按天记账,统计张数与消耗点数,提供趋势图与当日明细

- **提示词预设** 内置档位对齐官方,支持自建预设并指定拼接在正向词之前或之后;导入图片时自动识别并剥离

- **工具箱** SD ⇄ NAI 权重语法整串互转,结果带权重高亮并可直接导入创作页;另附图片元数据查看与改写

- **本地图库** 自动汇总生成历史，并可从照片/Files 导入、在桌面端扫描文件夹;按 Prompt、模型、日期、分类、收藏和集合检索,
  支持多选保存、分享、分类、集合与移出;生成图片只保留一份原图，外部导入文件单独托管

- **在线画廊** 在灵感页「其他」右边的页签里,支持 Danbooru、Safebooru、Gelbooru、AI TAG 与法典图鉴来源切换,
  提供搜索、排行、日期/分级筛选、黑名单、收藏、详情及提示词/参考图回填;
  可选填各来源的 API Key(Danbooru 用户名 + Key、Gelbooru User ID + Key、AI TAG 中转用的 Jina Reader Key),存于本机加密存储;
  访问 Danbooru 时按站方要求在 User-Agent 里带上你的账号 ID(填了 Key 自动读取,也可单独填)

- **可复用资源** 固定词库支持正负向、前后置、权重与启停;新增精准参考库,保存参考类型、强度、保真度和收藏状态

NAI 网页端的常规能力 —— 多角色与位置、Vibe Transfer、角色参考、图生图、局部重绘与扩图、
放大、分辨率与费用预估、token 读数 —— 均已完整支持。

## 截图

iPad 横屏界面;手机上为单栏布局,底部导航。

| 创作页 | 提示词编辑器 |
|:---:|:---:|
| <img src="screenshots/generate.jpg" width="400" alt="创作页"> | <img src="screenshots/editor.jpg" width="400" alt="提示词编辑器"> |

| 图库 | 灵感 · 法典图鉴 |
|:---:|:---:|
| <img src="screenshots/gallery.jpg" width="400" alt="图库"> | <img src="screenshots/codex.jpg" width="400" alt="灵感 · 法典图鉴"> |

| 参数导入 | 用量统计 |
|:---:|:---:|
| <img src="screenshots/import.jpg" width="400" alt="参数导入"> | <img src="screenshots/stats.jpg" width="400" alt="用量统计"> |

## 使用方式

**Token 直连 —— 完整可用,不依赖任何第三方服务。** 填入自己的 NovelAI Token(或用账号密码登录),
请求直接发往 NovelAI,上面列出的功能全部可用,这是本应用的默认形态。

### 关于 Bot 授权

目前通过 Bot 授权的限定范围形式提供了一些公益性的扩展功能,由于服务器和额度资源有限,
所以采用了限定范围,以邀请制授权的形式,未来如有能力会尝试扩展可用范围。

对于云备份和公共库这两项功能则会在未来服务端完善后开放。

授权完全可选:不授权不影响直连下的任何功能,引导页与「我的 → 账号与接入」里也可随时改成自建地址或留空彻底不用,
服务端不在本仓库内。

## 开发计划

| 计划 | 说明 | 阶段 |
|---|---|---|
| **多 Token 管理** | 多账号保存、主副账号切换与并发生成 | 已完成 |
| **多平台适配** | iOS 版已适配;iOS 26 起循环、队列、AI 连出与本地超分可在后台接着跑 | 进行中 |
| **内置 AI 助手** | 应用内对话式协助:撰写与改写提示词、解释参数取值 | 远期 |
| **内置图像编辑** | 接入图像编辑模型,直接在应用内改图,不必导出到其他工具 | 远期 |
| **ComfyUI 连接器** | 接入自建 ComfyUI 作为出图后端 | 远期 |

## 交流与反馈

## 不要在群里反馈任何本fork版本的bug，遇到问题直接发issue

原作者 QQ 群:**1078261982**

## 构建

要求 Dart SDK ^3.14.0(Flutter 3.50.1 起)。


### iOS

[下载最新 iOS 安装包](https://github.com/StingGrey/Plana-App-ios/releases)。发布包未签名，需使用自己的证书重签后安装。

当前发布包要求 iOS 16 以上。需要 macOS 与 Xcode;若生成的工程使用 CocoaPods，还需安装 CocoaPods。首次在项目根目录执行:

```bash
chmod +x tool/prepare_ios.sh
./tool/prepare_ios.sh
```

随后打开 `ios/Runner.xcworkspace`,在 Signing & Capabilities 选择自己的开发者 Team
即可真机运行。照片与局域网权限、App Icon、最低系统版本和无签名编译检查均由脚本配置。

iOS 26 起循环、队列、AI 连出与本地超分切到后台也会接着跑,进度显示在锁屏与灵动岛;更早的系统只把在跑的那张收完。详情见 [IOS_PORT.md](IOS_PORT.md#后台接着跑ios-26)。

发布包在本地 macOS 上编译，构建命令与 IPA 打包步骤见 [本地构建](IOS_PORT.md#本地构建未签名-ipa)。
没有 Mac 时，可下载 Releases 中的 IPA，再用 Sideloadly / AltStore 重签安装。

### 测试

```bash
flutter analyze && flutter test
```

约 8 万行 Dart、60 个测试文件 / 660 个用例。分词器、Anlas 公式、Vibe 哈希口径、
NAI 5 载荷契约、Argon2id 派生均由参考向量钉住,改动对不上即失败。

## 致谢与出处

本项目站在这些工作之上。

### 数据与上游

| 来源 | 用途 |
|---|---|
| [Danbooru](https://danbooru.donmai.us/) | 标签体系与别名数据 |
| [Auto-NovelAI-Refactor](https://github.com/zhulinyv/Auto-NovelAI-Refactor) · zhulinyv | 离线补全词库(`assets/danbooru.tsv`,随包分发)的标签表、热度、类目与中文译名,取自其 `danbooru_tags_full_zh.csv`(GPL-3.0) |
| [DanbooruSearchOnline](https://github.com/SuzumiyaAkizuki/DanbooruSearchOnline) · SuzumiyaAkizuki | 补全的在线中文语义搜词(直接问其 [Hugging Face 实例](https://huggingface.co/spaces/SAkizuki/DanbooruSearch),后端代理兜底)、译名与一句话简介;离线词库的中文同义叫法(`assets/danbooru_zh.tsv`,随包分发)也取自其建库产物(GPL-3.0) |
| [pypinyin](https://github.com/mozillazg/python-pinyin) · mozillazg | 拼音联想的汉字常用读音(`assets/zh_pinyin.tsv`,随包分发)(MIT) |
| [quicktagcloud](https://novelai.quicktagcloud.com/) | 法典图鉴的全部数据(词条 / 画师串 / 合集 / 例图)与社区绘集的公开投稿(实时读取、不落盘)。只读接入,数据不随包分发,本应用不修改也不发布法典内容,所有内容归原作者所有 |
| [@huggingface/tokenizers](https://github.com/huggingface/tokenizers) | T5 分词器移植的参照实现 |
| [nai5-prompting](https://github.com/Miint-Sunny/nai5-prompting) · Miint-Sunny | AI 助手预设的漫画部分(`assets/prompts/nai5.json`,随包分发)(GPL-3.0) |
| [anime_censor_detection](https://huggingface.co/deepghs/anime_censor_detection) · deepghs | 自动打码的检测模型(`assets/models/censor_n.mlpackage`,随包分发),即其 `censor_detect_v1.0_n`,本项目只把权重转成了 Core ML(MIT) |
| [waifu2x / nunif](https://github.com/nagadomi/nunif) · nagadomi | 本地超分的 waifu2x CUNet 模型,转成 Core ML 后按需下载(MIT) |
| [Real-CUGAN](https://github.com/bilibili/ailab/tree/main/Real-CUGAN) · bilibili | 本地超分的 Real-CUGAN v3 模型,转成 Core ML 后按需下载(MIT) |
| [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN) · xinntao | 本地超分的 Real-ESRGAN 动漫模型,转成 Core ML 后按需下载(BSD-3-Clause) |
| [NovelAI](https://novelai.net/) · Anlatan | 图像生成服务本身 |

第三方内容的版权归其各自作者所有;其中随包分发或按需下载的部分(标签库、T5 词表、打码模型、超分模型、漫画预设)见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md),其余仅作运行时索引与调用。

### 开源库

由 [Flutter](https://flutter.dev)(BSD-3-Clause,© The Flutter Authors)构建,并使用:

- **状态与界面** — [flutter_riverpod](https://pub.dev/packages/flutter_riverpod) ·
  [animations](https://pub.dev/packages/animations) ·
  [material_color_utilities](https://pub.dev/packages/material_color_utilities)
- **网络与编解码** — [http](https://pub.dev/packages/http) ·
  [archive](https://pub.dev/packages/archive) ·
  [msgpack_dart](https://pub.dev/packages/msgpack_dart) ·
  [image](https://pub.dev/packages/image) ·
  [crypto](https://pub.dev/packages/crypto) ·
  [cryptography](https://pub.dev/packages/cryptography)(Blake2b + Argon2id,账号密码登录靠它) ·
  [unorm_dart](https://pub.dev/packages/unorm_dart)
- **平台能力** — [flutter_secure_storage](https://pub.dev/packages/flutter_secure_storage) ·
  [photo_manager](https://pub.dev/packages/photo_manager) ·
  [photo_manager_image_provider](https://pub.dev/packages/photo_manager_image_provider) ·
  [path_provider](https://pub.dev/packages/path_provider) ·
  [gal](https://pub.dev/packages/gal) ·
  [file_picker](https://pub.dev/packages/file_picker) ·
  [url_launcher](https://pub.dev/packages/url_launcher) ·
  [share_plus](https://pub.dev/packages/share_plus)
- **构建期** — [flutter_lints](https://pub.dev/packages/flutter_lints) ·
  [flutter_launcher_icons](https://pub.dev/packages/flutter_launcher_icons)

以上均为宽松许可(BSD / MIT / Apache-2.0),逐包清单见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md);应用内「关于 → 开源许可」亦有完整入口。

## 许可

Copyright (C) 2026 Sora_Light

本项目以 GPL-3.0 发布,全文见 [LICENSE](LICENSE)。分发修改版(含打包成 APK 分发)
须同样以 GPL-3.0 开源;本程序不作任何担保。

第三方内容不在本许可范围内,版权归各自作者所有,详见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 免责声明

本项目为非官方的第三方客户端,与 NovelAI (Anlatan) 无关联。用户需自行遵守
NovelAI 的服务条款。因使用本应用导致的账号问题、内容问题及任何其他后果,
均由用户自行承担。
