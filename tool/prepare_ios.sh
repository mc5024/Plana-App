#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SKIP_BUILD=0
CLEAN=0
for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    --clean) CLEAN=1 ;;
    *)
      echo "用法:$0 [--skip-build] [--clean]" >&2
      echo "  --clean  删掉现有 ios/ 用本机 Flutter 的模板重新生成(ios/ 不入库)" >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "错误：iOS 工程必须在 macOS 上准备。" >&2
  exit 1
fi
if ! command -v flutter >/dev/null 2>&1; then
  echo "错误：找不到 Flutter。请先安装 Flutter 3.44 或更新版本。" >&2
  exit 1
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "错误：找不到 Xcode Command Line Tools。请先安装并启动一次 Xcode。" >&2
  exit 1
fi

# 用本机 Flutter 的模板生成 Xcode 工程，避免把某个旧版 Flutter 的 pbxproj
# 硬塞进仓库。仅生成 iOS，不会重建或覆盖 Android 平台代码。
if [[ "$CLEAN" == 1 && -d ios ]]; then
  rm -rf ios
fi
if [[ ! -f ios/Runner.xcodeproj/project.pbxproj ]]; then
  flutter create \
    --platforms=ios \
    --org com.sora214 \
    --project-name plana_app \
    .
fi

# Flutter 工程不入库,每次生成后注入 Plana 的 AppDelegate。这里负责 iPad
# 外部图片拖放,并把原始字节交给 Dart 侧现有导入面板。
APP_DELEGATE_TEMPLATE="$ROOT/tool/ios/AppDelegate.swift"
SCENE_DELEGATE_TEMPLATE="$ROOT/tool/ios/SceneDelegate.swift"
if [[ ! -f "$APP_DELEGATE_TEMPLATE" || ! -f "$SCENE_DELEGATE_TEMPLATE" ]]; then
  echo "错误：找不到 iOS 生命周期模板。" >&2
  exit 1
fi
cp "$APP_DELEGATE_TEMPLATE" ios/Runner/AppDelegate.swift
cp "$SCENE_DELEGATE_TEMPLATE" ios/Runner/SceneDelegate.swift

PLIST="ios/Runner/Info.plist"
PB="/usr/libexec/PlistBuddy"
PBX="ios/Runner.xcodeproj/project.pbxproj"
if [[ ! -f "$PLIST" || ! -x "$PB" || ! -f "$PBX" ]]; then
  echo "错误：iOS 工程生成不完整，找不到 Info.plist、PlistBuddy 或 project.pbxproj。" >&2
  exit 1
fi

# 原生桥(iCloud 文件夹、导出、后台收尾 / 持续处理、拖放导入)全挂在 SceneDelegate 上。
# 旧版 Flutter 生成的 ios/ 没有 UIScene,或模板改了结构时,拷进去的文件不会被
# 编译、也不会被系统当成场景代理 —— 编得过、装得上,功能却静默失效,只在 Dart
# 侧看到 MissingPluginException。这里先拦下来。
SCENE_CLASS="$("$PB" -c "Print :UIApplicationSceneManifest:UISceneConfigurations:UIWindowSceneSessionRoleApplication:0:UISceneDelegateClassName" "$PLIST" 2>/dev/null || true)"
if ! grep -q "SceneDelegate.swift in Sources" "$PBX" || [[ "$SCENE_CLASS" != *SceneDelegate ]]; then
  echo "错误：ios/ 工程没有接上 SceneDelegate(多半是旧版 Flutter 生成的)。" >&2
  echo "请用 --clean 重新生成:./tool/prepare_ios.sh --clean" >&2
  exit 1
fi
if ! grep -q "FlutterImplicitEngineDelegate" ios/Runner/AppDelegate.swift; then
  echo "错误：AppDelegate 模板与当前工程不匹配。" >&2
  exit 1
fi

# 隐私清单:用到 UserDefaults、文件时间戳等需说明理由的 API,上传 App Store /
# TestFlight 时没有它会被拒。拷进 Runner 并挂进资源(可重复运行)。
cp "$ROOT/tool/ios/PrivacyInfo.xcprivacy" ios/Runner/PrivacyInfo.xcprivacy
python3 "$ROOT/tool/ios/pbx_add_resource.py" "$PBX" PrivacyInfo.xcprivacy

plist_string() {
  local key="$1" value="$2"
  "$PB" -c "Delete :$key" "$PLIST" >/dev/null 2>&1 || true
  "$PB" -c "Add :$key string \"$value\"" "$PLIST"
}
plist_bool() {
  local key="$1" value="$2"
  "$PB" -c "Delete :$key" "$PLIST" >/dev/null 2>&1 || true
  "$PB" -c "Add :$key bool $value" "$PLIST"
}

plist_string "CFBundleDisplayName" "Plana App"
# 选图走系统选择器(PHPicker),不需要相册权限;读写权限只在「存到指定相册」时
# 才申请(建相册、找相册都要它)。文案按实际用途写,审核看的就是这个。
plist_string "NSPhotoLibraryUsageDescription" "用于把生成的图片存进你指定的相册(创建或查找相册需要访问照片)。"
plist_string "NSPhotoLibraryAddUsageDescription" "用于把生成或处理后的图片保存到系统照片。"
# file_picker 用 Swift Package Manager 集成时会把音乐选择器一并编进来(CocoaPods
# 下由 Podfile 关掉,见下)。本应用不选音乐,但缺这条说明上传会被拒(ITMS-90683)。
plist_string "NSAppleMusicUsageDescription" "本应用不会访问你的音乐资料库。"
plist_string "NSLocalNetworkUsageDescription" "用于连接你在设置中填写的局域网 Plana 后端。"
plist_bool "LSSupportsOpeningDocumentsInPlace" true
# 本应用只使用系统 TLS、Keychain 与标准密码派生，没有自研或非豁免加密出口。
plist_bool "ITSAppUsesNonExemptEncryption" false

# iOS 26 的持续处理任务(循环 / 队列 / AI 连出 / 本地超分切到后台接着跑,
# 见 SceneDelegate.swift 的 ContinuedProcessing):标识符必须以包名开头,
# 末尾 `.*` 是通配,每次提交现拼一个后缀。值里的 $(PRODUCT_BUNDLE_IDENTIFIER)
# 由 Xcode 编译时展开,不需要任何额外权限(不申请后台 GPU)。
"$PB" -c "Delete :BGTaskSchedulerPermittedIdentifiers" "$PLIST" >/dev/null 2>&1 || true
"$PB" -c "Add :BGTaskSchedulerPermittedIdentifiers array" "$PLIST"
"$PB" -c 'Add :BGTaskSchedulerPermittedIdentifiers:0 string $(PRODUCT_BUNDLE_IDENTIFIER).continued.*' "$PLIST"

# 只放行本地网络，不为公网请求全局关闭 ATS。
"$PB" -c "Add :NSAppTransportSecurity dict" "$PLIST" >/dev/null 2>&1 || true
"$PB" -c "Delete :NSAppTransportSecurity:NSAllowsLocalNetworking" "$PLIST" >/dev/null 2>&1 || true
"$PB" -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$PLIST"

# 最低 iOS 16(打码模型是 iOS 16 规格的 Core ML 包,推理用到 iOS 15.4+ 的接口);
# 统一 Runner、测试 target 与 Flutter framework 的下限。
perl -0pi -e 's/IPHONEOS_DEPLOYMENT_TARGET = [0-9.]+;/IPHONEOS_DEPLOYMENT_TARGET = 16.0;/g; s/com\.sora214\.planaApp/com.sora214.plana.app/g; s/com\.sora214\.plana_app/com.sora214.plana.app/g' "$PBX"
FRAMEWORK_PLIST="ios/Flutter/AppFrameworkInfo.plist"
if [[ -f "$FRAMEWORK_PLIST" ]]; then
  "$PB" -c "Set :MinimumOSVersion 16.0" "$FRAMEWORK_PLIST" >/dev/null 2>&1 || true
fi

flutter pub get
# 只生成 iOS 图标:pubspec 里那份配置会连安卓图标一起重写,把入库的 android/ 改脏
dart run flutter_launcher_icons -f tool/ios/launcher_icons.yaml

# iOS 26 起的 Liquid Glass 图标:icons/AppIcon.icon 是 Icon Composer 的文档包(背景渐变、
# NAI 字、角色分层),系统自己加玻璃高光,并出深色 / 着色 / 透明几种外观。它和上面刚生成
# 的 AppIcon.appiconset 同名:iOS 26+ 用 .icon;更早的系统关掉「从 .icon 生成回退图」,
# 照旧用 appiconset 那套平面图(Icon Composer 图标回退到旧系统渲染不稳,背景可能丢)。
# Xcode 26 以前的 actool 不认 .icon,也不认那个开关,这种情况只用平面图标。
XCODE_MAJOR="$(xcodebuild -version 2>/dev/null | awk '/^Xcode /{split($2, v, "."); print v[1]; exit}')"
if [[ "${XCODE_MAJOR:-0}" -ge 26 ]]; then
  rm -rf ios/Runner/AppIcon.icon
  cp -R "$ROOT/icons/AppIcon.icon" ios/Runner/AppIcon.icon
  python3 "$ROOT/tool/ios/pbx_add_resource.py" "$PBX" AppIcon.icon
  if ! grep -q 'enable-icon-stack-fallback-generation' "$PBX"; then
    perl -0pi -e 's/^([ \t]*)ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n/$1ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n$1ASSETCATALOG_OTHER_FLAGS = "--enable-icon-stack-fallback-generation=disabled";\n/mg' "$PBX"
  fi
  if ! grep -q 'enable-icon-stack-fallback-generation' "$PBX"; then
    echo "错误：没能给 Runner 设上 ASSETCATALOG_OTHER_FLAGS(模板里找不到 ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon)。" >&2
    exit 1
  fi
else
  echo "提示：Xcode ${XCODE_MAJOR:-?} 不支持 Icon Composer 图标，这次只用平面图标。" >&2
fi

# Podfile 是 Flutter 在准备 Xcode 配置时才生成的(用 CocoaPods 集成插件时),
# 刚 create 完的工程里还没有:先让 Flutter 把配置备好,再改 Podfile。
flutter build ios --config-only --no-codesign

if [[ -f ios/Podfile ]]; then
  if ! command -v pod >/dev/null 2>&1; then
    echo "错误：此 Flutter 工程使用 CocoaPods，但系统找不到 pod。" >&2
    echo "可先执行：brew install cocoapods" >&2
    exit 1
  fi
  # 模板里那行是 `# platform :ios, '13.0'`(# 后有空格)
  if grep -Eq '^#? *platform :ios' ios/Podfile; then
    sed -i '' -E "s/^#? *platform :ios, .*/platform :ios, '16.0'/" ios/Podfile
  else
    printf "platform :ios, '16.0'\n\n" | cat - ios/Podfile > ios/Podfile.tmp
    mv ios/Podfile.tmp ios/Podfile
  fi
  # file_picker 默认把音乐选择器(MPMediaPickerController)编进来,本应用用不到,
  # 编进来就得在 Info.plist 解释为什么要访问音乐资料库。见 file_picker 的 podspec。
  if ! grep -q 'Pod::PICKER_AUDIO' ios/Podfile; then
    printf "Pod::PICKER_AUDIO = false\n" | cat - ios/Podfile > ios/Podfile.tmp
    mv ios/Podfile.tmp ios/Podfile
  fi
  (
    cd ios
    pod install
  )
fi

if [[ "$SKIP_BUILD" != 1 ]]; then
  # 无需开发者证书即可做一次编译检查；真机安装时再在 Xcode 选择自己的 Team。
  flutter build ios --debug --no-codesign
fi

cat <<'MSG'

iOS 工程准备完成。
下一步：
  1. 打开 ios/Runner.xcworkspace
  2. Runner > Signing & Capabilities 选择你的 Apple Developer Team
  3. 连接 iPhone 后点击 Run

后台：iOS 26 起循环 / 队列 / AI 连出 / 本地超分切到后台也会接着跑，进度在锁屏和
灵动岛上显示；更早的系统只给在跑的这张一段收尾时间，下一张等回到前台再派。
MSG
