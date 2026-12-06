<div align="center">

<img src="screenshots/app_icon.png" width="96" alt="Plana App">

# Plana App

**A third-party NovelAI mobile client** — a more comfortable mobile workspace for AI image generation

[![License](https://img.shields.io/badge/license-GPL--3.0-blue.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/StingGrey/Plana-App-ios?include_prereleases&label=iOS%20release)](https://github.com/StingGrey/Plana-App-ios/releases)
[![Android](https://img.shields.io/badge/Android-7.0%2B-3ddc84?logo=android&logoColor=white)](#building)
[![iOS](https://img.shields.io/badge/iOS-16%2B%20beta-000000?logo=apple&logoColor=white)](IOS_PORT.md)
[![Flutter](https://img.shields.io/badge/built%20with-Flutter-02569B?logo=flutter&logoColor=white)](https://flutter.dev)

[![Download latest IPA](https://img.shields.io/github/v/release/StingGrey/Plana-App-ios?label=Download%20IPA&style=for-the-badge&logo=apple&logoColor=white&color=000000)](https://github.com/StingGrey/Plana-App-ios/releases/latest)

[简体中文](README.md) · **English**

</div>

---

> The app UI is available in Simplified Chinese, English and Japanese (since 1.2.3); a few settings pages and
> the linked [IOS_PORT.md](IOS_PORT.md) are still Chinese-only.

## Highlights

- **Prompt editor** A dedicated full-screen editor built for mobile, with completion candidates popping up at the bottom as you type.
  Prompts can be shown as plain text or as chips; the weight panel lets you raise, lower or clear weights, copy, disable, delete,
  and convert SD syntax

- **Tag completion & translation** Search tags and characters in Chinese or English; candidates come with Danbooru summaries
  and aliases, and tags are translated into Chinese automatically

- **Background generation (Android)** Generation keeps going when the app is in the background, with progress pinned in the notification
  shade and shown as a Live Update / status bar chip on Android 16

- **iOS edition** Core generation, gallery, libraries and import / export all work; from iOS 26, loops, the queue,
  assistant batches and on-device upscaling keep running in the background, with progress on the Lock Screen and in the
  Dynamic Island

- **Queue & loop** Queue up several tag sets to generate one after another; loop generation runs for a set count or indefinitely,
  and can be paused at any time

- **Metadata import** The advanced import panel shows all metadata embedded in an image and lets you pick fields one by one;
  works with NAI stealth info as well as ComfyUI / A1111 metadata

- **Local gallery** Originals and parameter snapshots are kept on device and searchable by model and tag; on export, metadata
  can be kept, stripped or rewritten. Press-and-release to preview, drag from the filmstrip to the trash bar to delete,
  multi-select in the grid for batch actions; after deleting an image the neighboring one is shown.
  Filter by today, last 7 / 30 days, a specific date or a range, with draggable start and end dates in the range calendar

- **Libraries** The inspiration library stores prompts by character / style / scene and can generate preview images;
  the Vibe library imports and exports `.naiv4vibe` and manages encodings per model; the character reference library
  keeps the reference images you've used

- **Codex** Browse community-curated prompts, artist strings and collections, and add them to the generate page in one tap

- **Usage stats** Daily on-device accounting of image count and Anlas spent, with trend charts and per-day details

- **Prompt presets** Built-in presets match the official ones; create your own and choose whether they go before or after
  the positive prompt; presets are detected and stripped automatically when importing images

- **Toolbox** Convert whole prompts between SD and NAI weight syntax, with weight highlighting and direct import into the
  generate page; plus an image metadata viewer and editor

- **Local gallery** Collects generation history automatically, imports from Photos / Files and scans folders on desktop;
  search by prompt, model, date, category, favorites and collections, with multi-select save, share, categorize,
  collect and remove; generated images keep a single original, and imported files are managed separately

- **Online gallery** A tab to the right of "Other" on the Inspiration page. Switch between Danbooru, Safebooru, Gelbooru,
  AI TAG and Codex sources, with search, rankings, date / rating filters, a blacklist, favorites, details, and sending
  prompts or reference images back to the generate page. Optional per-source API keys (Danbooru login + key, Gelbooru
  user ID + key, a Jina Reader key for AI TAG's fallback proxy) are kept in the device's secure storage;
  as Danbooru asks of API clients, its requests carry your account ID in the User-Agent (read from your key, or entered on its own)

- **Reusable resources** Fixed tags support positive / negative, prefix / suffix, weights and on/off toggles; the new
  Precise Reference library saves reference type, strength, fidelity and favorites

Everything you'd expect from the NAI web app — multiple characters with positions, Vibe Transfer, Precise Reference,
img2img, inpainting and outpainting, upscaling, resolution and cost estimates, token counts — is fully supported.

## Screenshots

Shown on iPad in landscape; on phones the app uses a single-column layout with a bottom navigation bar.

| Generate | Prompt editor |
|:---:|:---:|
| <img src="screenshots/generate.jpg" width="400" alt="Generate"> | <img src="screenshots/editor.jpg" width="400" alt="Prompt editor"> |

| Gallery | Inspiration · Codex |
|:---:|:---:|
| <img src="screenshots/gallery.jpg" width="400" alt="Gallery"> | <img src="screenshots/codex.jpg" width="400" alt="Inspiration · Codex"> |

| Metadata import | Usage stats |
|:---:|:---:|
| <img src="screenshots/import.jpg" width="400" alt="Metadata import"> | <img src="screenshots/stats.jpg" width="400" alt="Usage stats"> |

## Usage

**Direct token connection — fully functional, no third-party service required.** Enter your own NovelAI token
(or sign in with your email and password) and requests go straight to NovelAI. Every feature listed above works this way;
this is the app's default mode.

### About Bot authorization

Some free extended features are currently offered through Bot authorization. Because server and quota resources are
limited, it is invite-only for now; we'll try to open it up further when we can.

Cloud backup and the public library will open once the server side is ready.

Authorization is entirely optional: without it, nothing in direct mode is affected. In the onboarding screen and in
「我的 → 账号与接入」 (Me → Account & Connection) you can switch to a self-hosted address at any time, or leave it blank
and not use it at all. The server is not part of this repository.

## Roadmap

| Plan | Description | Stage |
|---|---|---|
| **Multiple tokens** | Save several accounts, switch between main and secondary, generate concurrently | Done |
| **More platforms** | iOS edition is ported; from iOS 26, loops, the queue, assistant batches and local upscaling keep running in the background | In progress |
| **Built-in AI assistant** | In-app chat help: write and rewrite prompts, explain parameter values | Long-term |
| **Built-in image editing** | Integrate image editing models to edit images inside the app, no export to other tools needed | Long-term |
| **ComfyUI connector** | Use a self-hosted ComfyUI as the generation backend | Long-term |

## Community & feedback

QQ group: **1078261982**

Joining the QQ group does not grant Bot authorization, but feedback and suggestions are welcome there.

Please report bugs and feature requests via [Issues](https://github.com/mc5024/Plana-App/issues).

## Building

Requires Dart SDK ^3.14.0 (Flutter 3.50.1+).

### Android

Android 7.0 (API 24) or later, compileSdk 36 (needed for Live Update progress).

```bash
flutter pub get
flutter build apk --release --target-platform android-arm64
```

The output is `build/app/outputs/apk/release/Plana-<version>-arm64-v8a.apk`; only arm64-v8a is built.

### iOS

[Download the latest iOS package](https://github.com/StingGrey/Plana-App-ios/releases). Release packages are unsigned;
re-sign them with your own certificate before installing.

Current packages require iOS 16 or later. You need macOS and Xcode, plus CocoaPods if the generated project uses it.
The first time, run from the project root:

```bash
chmod +x tool/prepare_ios.sh
./tool/prepare_ios.sh
```

Then open `ios/Runner.xcworkspace`, pick your own developer Team under Signing & Capabilities, and run on a device.
The script sets up the Photos and local network permissions, the app icon, the minimum OS version and an unsigned build check.

From iOS 26, loops, the queue, assistant batches and local upscaling keep running in the background (progress on the Lock Screen and in the Dynamic Island); earlier versions only finish the image in flight. See [IOS_PORT.md](IOS_PORT.md) (in Chinese).

Release packages are built locally on macOS; the build command and IPA packaging steps are in
[Local build](IOS_PORT.md#本地构建未签名-ipa) (in Chinese). Without a Mac, download the IPA from Releases and re-sign it with
Sideloadly / AltStore.

### Tests

```bash
flutter analyze && flutter test
```

About 80k lines of Dart, 60 test files / 660 test cases. The tokenizer, Anlas formula, Vibe hash scheme,
NAI 5 payload contract and Argon2id derivation are all pinned by reference vectors, so any mismatch fails the tests.

## Credits & sources

This project stands on the following work.

### Data & upstream

| Source | Used for |
|---|---|
| [Danbooru](https://danbooru.donmai.us/) | Tag taxonomy and alias data |
| [Auto-NovelAI-Refactor](https://github.com/zhulinyv/Auto-NovelAI-Refactor) · zhulinyv | Tag list, popularity, categories and Chinese translations for the offline completion dictionary (`assets/danbooru.tsv`, bundled), taken from its `danbooru_tags_full_zh.csv` (GPL-3.0) |
| [DanbooruSearchOnline](https://github.com/SuzumiyaAkizuki/DanbooruSearchOnline) · SuzumiyaAkizuki | Online Chinese tag search, translations and one-line descriptions for completion |
| [quicktagcloud](https://novelai.quicktagcloud.com/) | All Codex data (entries / artist strings / collections / sample images). Read-only access; the data is not bundled, and this app neither modifies nor republishes Codex content. All content belongs to its original authors |
| [@huggingface/tokenizers](https://github.com/huggingface/tokenizers) | Reference implementation for the T5 tokenizer port |
| [nai5-prompting](https://github.com/Miint-Sunny/nai5-prompting) · Miint-Sunny | The comic section of the AI assistant presets (`assets/prompts/nai5.json`, bundled) (GPL-3.0) |
| [anime_censor_detection](https://huggingface.co/deepghs/anime_censor_detection) · deepghs | Detection model for auto-censoring (`assets/models/censor_n.mlpackage`, bundled), i.e. its `censor_detect_v1.0_n`; this project only converted the weights to Core ML (MIT) |
| [waifu2x / nunif](https://github.com/nagadomi/nunif) · nagadomi | waifu2x CUNet model for on-device upscaling, converted to Core ML and downloaded on demand (MIT) |
| [Real-CUGAN](https://github.com/bilibili/ailab/tree/main/Real-CUGAN) · bilibili | Real-CUGAN v3 models for on-device upscaling, converted to Core ML and downloaded on demand (MIT) |
| [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN) · xinntao | Real-ESRGAN anime model for on-device upscaling, converted to Core ML and downloaded on demand (BSD-3-Clause) |
| [NovelAI](https://novelai.net/) · Anlatan | The image generation service itself |

Copyright of third-party content belongs to the respective authors. The bundled and downloaded parts (tag dictionary,
T5 vocabulary, censor model, upscale models, comic presets) are listed in [THIRD_PARTY_NOTICES.en.md](THIRD_PARTY_NOTICES.en.md); everything else is
only indexed or called at runtime.

### Open-source libraries

Built with [Flutter](https://flutter.dev) (BSD-3-Clause, © The Flutter Authors), using:

- **State & UI** — [flutter_riverpod](https://pub.dev/packages/flutter_riverpod) ·
  [animations](https://pub.dev/packages/animations) ·
  [material_color_utilities](https://pub.dev/packages/material_color_utilities)
- **Networking & codecs** — [http](https://pub.dev/packages/http) ·
  [archive](https://pub.dev/packages/archive) ·
  [msgpack_dart](https://pub.dev/packages/msgpack_dart) ·
  [image](https://pub.dev/packages/image) ·
  [crypto](https://pub.dev/packages/crypto) ·
  [cryptography](https://pub.dev/packages/cryptography) (Blake2b + Argon2id, used for email/password sign-in) ·
  [unorm_dart](https://pub.dev/packages/unorm_dart)
- **Platform** — [flutter_secure_storage](https://pub.dev/packages/flutter_secure_storage) ·
  [photo_manager](https://pub.dev/packages/photo_manager) ·
  [photo_manager_image_provider](https://pub.dev/packages/photo_manager_image_provider) ·
  [path_provider](https://pub.dev/packages/path_provider) ·
  [gal](https://pub.dev/packages/gal) ·
  [file_picker](https://pub.dev/packages/file_picker) ·
  [url_launcher](https://pub.dev/packages/url_launcher) ·
  [share_plus](https://pub.dev/packages/share_plus)
- **Build time** — [flutter_lints](https://pub.dev/packages/flutter_lints) ·
  [flutter_launcher_icons](https://pub.dev/packages/flutter_launcher_icons)

All of the above are permissively licensed (BSD / MIT / Apache-2.0); see the per-package list in
[THIRD_PARTY_NOTICES.en.md](THIRD_PARTY_NOTICES.en.md). The full list is also available in the app under
「关于 → 开源许可」 (About → Open-source licenses).

## License

Copyright (C) 2026 Sora_Light

This project is released under GPL-3.0; see [LICENSE](LICENSE) for the full text. Modified versions you distribute
(including as an APK) must also be open-sourced under GPL-3.0. This program comes with no warranty.

Third-party content is not covered by this license and remains the property of its respective authors; see
[THIRD_PARTY_NOTICES.en.md](THIRD_PARTY_NOTICES.en.md).

## Disclaimer

This is an unofficial third-party client and is not affiliated with NovelAI (Anlatan). Users are responsible for
complying with NovelAI's Terms of Service. Any account issues, content issues or other consequences arising from
use of this app are the user's own responsibility.
