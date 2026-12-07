# 第三方组件与许可

**简体中文** · [English](THIRD_PARTY_NOTICES.en.md)

Plana 使用了下列第三方组件。相关许可要求在分发时保留版权声明与免责条款,
本文件即为该声明的载体。

> 1.0.6 下线的旧版本地超分(ncnn-vulkan / stb / Upscayl 模型)相关组件已全部移除,本文件不再列出;
> 现在的本地超分改跑系统自带的 Core ML,用到的模型见下文「按需下载的模型」。

> 分发本应用(APK / 应用商店 / 侧载包)时,请连同本文件一并提供,或在应用内「关于」页
> 提供等效的开源许可入口。

---

## Dart / Flutter 依赖

全部经 pub.dev 分发,许可均为宽松型(无 GPL 系):

| 许可 | 包 |
|---|---|
| BSD | `animations` · `crypto` · `cupertino_http` · `flutter_secure_storage` · `gal` · `google_sign_in` · `google_sign_in_platform_interface` · `http` · `http_parser` · `intl` · `markdown` · `path_provider` · `share_plus` · `url_launcher` |
| MIT | `archive` · `file_picker` · `flutter_riverpod` · `image` · `msgpack_dart` · `unorm_dart` · `yaml` |
| Apache-2.0 | `cryptography` · `material_color_utilities` · `material_symbols_icons` · `photo_manager` · `photo_manager_image_provider` |

Flutter SDK 及其自带组件遵循 BSD 3-Clause(Copyright 2014 The Flutter Authors)。
完整的依赖许可清单可由 `flutter build` 生成的 `LICENSE` 汇总文件获得,
应用内亦可通过 `showLicensePage()` 展示。

仅构建期使用、不进包的依赖(`flutter_lints`、`flutter_launcher_icons`)不在此列 ——
本文件是随包分发的声明载体,只覆盖真正打进 APK 的东西。

`lib/core/ui/shapes/` 下的圆角多边形、M3 Expressive 预置形状与形状变形代码移植自
Flutter 官方 [`material_ui`](https://pub.dev/packages/material_ui) 1.11.1
(BSD 3-Clause,Copyright 2013 The Flutter Authors;其本身是 AndroidX
graphics-shapes 与 Compose Material 3 `MaterialShapes` 的 Dart 移植),
原文件头的版权声明照原样保留。`vector_math`(BSD / zlib)为其矩阵运算依赖。

---

## 功能移植说明

本版本的本地图库、在线画廊、生成队列管理、固定词库与精准参考库在功能
设计上参考了 [Aaalice_NAI_Launcher](https://github.com/Aaalice233/Aaalice_NAI_Launcher)
的公开实现与产品说明。当前仓库中的移动端实现使用本项目自身的状态、存储与
网络层重写；如后续直接引入该项目的代码，须继续保留其 MIT License 版权与许可
声明。在线画廊所展示的图片与标签仍归各来源站点及其作者所有，本项目不随包分发
这些第三方内容。

## 算法实现

图片混淆与解混淆功能的 Gilbert 曲线像素置换算法参考
[KeyMove/PNGPKG](https://github.com/KeyMove/PNGPKG)，遵循 MIT License：

Copyright (c) 2026 KeyMove

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

---

## 随包分发的数据文件

`assets/` 下有五份**非本项目创作**的数据,随 APK 一同分发:

| 文件 | 出处 | 许可 |
|---|---|---|
| `danbooru.tagidx` | 离线词库二进制索引(由 `assets/danbooru.tsv` 构建期编译);标签表、热度、类目与中文译名取自 [zhulinyv/Auto-NovelAI-Refactor](https://github.com/zhulinyv/Auto-NovelAI-Refactor) 的 `assets/danbooru_tags_full_zh.csv`,上游已不收录的少量旧 tag 沿用其早先的 `danbooru_e621_merged_with_zh.csv`;标签体系与别名归 [Danbooru](https://danbooru.donmai.us/) | 上游项目为 **GPL-3.0**,与本项目同许可,再分发合规 |
| `danbooru_zh.tsv`(编进 `danbooru.tagidx`) | 中文联想用的同义叫法(「银发」→ white_hair),取自 [SAkizuki/DanbooruSearch](https://huggingface.co/spaces/SAkizuki/DanbooruSearch) 的 `origin_database/tags_enhanced.csv` 的 `cn_name` 列,由 `tool/import_zh_synonyms.dart` 导入 | 上游项目为 **GPL-3.0**,与本项目同许可,再分发合规 |
| `zh_pinyin.tsv`(编进 `danbooru.tagidx`) | 拼音联想用的汉字常用读音,由 `tool/gen_zh_pinyin.py` 从 [pypinyin](https://github.com/mozillazg/python-pinyin) 的字音与词组数据统计生成 | **MIT** |
| `t5_tokenizer.json` | NovelAI 的 T5 分词器词表,字节级原样拷贝 | 版权归 Anlatan;本项目仅为 token 计数而调用,不作他用 |
| `models/censor_n.mlpackage` | 自动打码的检测模型,[deepghs/anime_censor_detection](https://huggingface.co/deepghs/anime_censor_detection) 的 `censor_detect_v1.0_n`。本项目只做了格式转换(PyTorch 权重 → Core ML,FP16,见 `tool/coreml/convert_censor.py`),**权重未经再训练** | **MIT**(权重仓库)。另见下方关于 YOLOv8 的说明 |
| `prompts/nai5.json` 的 `comic_composition` / `mode_comic` 两段 | AI 助手预设的漫画部分,取自 [Miint-Sunny/nai5-prompting](https://github.com/Miint-Sunny/nai5-prompting) | 上游项目为 **GPL-3.0**,与本项目同许可,再分发合规 |

法典图鉴(quicktagcloud)的数据**不随包分发**,运行时只读拉取,故不在此列。

### 关于检测模型的 YOLOv8 血统

该模型是用 [Ultralytics](https://github.com/ultralytics/ultralytics) 的 YOLOv8
训练的,而 Ultralytics 的代码是 **AGPL-3.0**;权重仓库自身标注 MIT。Ultralytics
主张"用其代码训练/导出的模型受 AGPL-3.0 约束",这一主张在业界有争议,本项目
不做法律判断。

就本项目而言这不构成问题:**本应用整体已是 GPL-3.0 且开源**,而 GPL-3.0 明确
允许与 AGPL-3.0 作品结合(GPLv3 §13)。AGPL 特有的"网络交互需提供源码"条款
针对的是通过网络向用户提供服务的场景,本应用的检测**完全在设备本地运行**,
不经任何服务端。

Ultralytics 的代码本身**不随包分发**,仅在离线转换模型时用过一次
(见 `tool/coreml/convert_censor.py`)。

## 按需下载的模型

本地超分的三家模型**不随包分发**:第一次用到哪个,App 才从本仓库的预发布 Release
[`upscale-models-v1`](https://github.com/StingGrey/Plana-App-ios/releases/tag/upscale-models-v1)
下载哪个(核对 SHA-256 后解压到本机)。它们同样由本项目再分发,故在此列出。

| 文件 | 出处 | 许可 |
|---|---|---|
| `waifu2x_cunet_2x.mlpackage` | [nagadomi/nunif](https://github.com/nagadomi/nunif) 的 waifu2x CUNet(`cunet/art/noise0_scale2x.pth`) | **MIT** |
| `realcugan_2x.mlpackage` / `realcugan_4x.mlpackage` | [bilibili/ailab](https://github.com/bilibili/ailab/tree/main/Real-CUGAN) 的 Real-CUGAN v3(`up2x/up4x-latest-conservative.pth`) | **MIT** |
| `realesrgan_anime_4x.mlpackage` | [xinntao/Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN) 的 `RealESRGAN_x4plus_anime_6B.pth` | **BSD-3-Clause** |

本项目只做了格式转换(PyTorch 权重 → Core ML,FP16,见 `tool/coreml/convert_upscale.py`),
**权重未经再训练**。转换用的网络结构(`tool/coreml/upscale_nets.py`)是照上游代码重写的,
同样遵循上述许可。上游代码本身不随包分发。

### waifu2x / nunif

```text
The MIT License

Copyright (C) 2019-2023 nagadomi <https://github.com/nagadomi/>

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

### Real-CUGAN

```text
MIT License

Copyright (c) 2022 bilibili

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### Real-ESRGAN

```text
BSD 3-Clause License

Copyright (c) 2021, Xintao Wang
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

---

## 随包分发的原生库

iOS 版不随包分发任何第三方原生推理库:自动打码的检测跑在系统自带的 Core ML 上
(见上文 `models/censor_n.mlpackage`)。

仓库里的 `tools/build_ort_aar.py` 与 `android/ort-local-repo/` 是上游安卓版自编
ONNX Runtime 精简构建(MIT,Copyright (c) Microsoft Corporation)的遗留,
iOS 版不使用。
