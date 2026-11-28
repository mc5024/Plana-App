import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../../features/generate/widgets/common.dart' show hintSnack;
import '../../l10n/l10n.dart';
import '../util/log.dart';

/// [context] 对应的那块控件在屏幕上的矩形(逻辑像素);还没布局好返回 null。
///
/// 给系统分享面板当锚点用:iPad 上分享面板是个气泡,必须指着屏幕上的某块区域。
Rect? shareOriginOf(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize) return null;
  return box.localToGlobal(Offset.zero) & box.size;
}

/// 弹系统分享面板分享 [files]。
///
/// **iPad 必须给锚点**:share_plus 在 iPad 上拿到空的 `sharePositionOrigin`
/// 会直接报错返回,面板根本不出来 —— 表现为「点了分享没反应」。
/// [origin] 传点下去的那颗按钮(见 [shareOriginOf]);不传就用 [context]
/// 那块区域的正中一点,气泡从屏幕中间弹出,总比不出来强。iPhone 上锚点不起作用。
///
/// 弹不出来时提示一句,不往上抛 —— 调用点都是按钮回调,抛了也没人接。
Future<void> shareFiles(
  BuildContext context,
  List<XFile> files, {
  Rect? origin,
}) async {
  final area = origin ?? _centerOf(context);
  try {
    await SharePlus.instance.share(
      ShareParams(files: files, sharePositionOrigin: area),
    );
  } catch (e) {
    logi('[share] 分享面板没弹出来: $e');
    if (context.mounted) {
      hintSnack(context, context.l10n.shareFailed, icon: Icons.error_outline);
    }
  }
}

Rect? _centerOf(BuildContext context) {
  final r = shareOriginOf(context);
  if (r == null) return null;
  return Rect.fromCenter(center: r.center, width: 1, height: 1);
}
