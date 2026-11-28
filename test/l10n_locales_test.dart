// 三种界面语言下 Material / Cupertino / 本应用文案都能解析出来。
//
// Flutter 3.50 把 material.dart 标为弃用后,迁移指南提到 gen-l10n 应用在非英语
// 语言下可能出运行时错误(flutter/flutter#191072)。本工程暂不迁 material_ui,
// 这里钉住:中文、日文、英文都能拿到对应语言的系统文案,不抛、不回落到英文。
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/l10n/app_localizations.dart';
import 'package:plana_app/l10n/l10n.dart';

void main() {
  for (final (locale, ok, cancel) in const [
    (Locale('zh'), '确定', '取消'),
    (Locale('ja'), 'OK', 'キャンセル'),
    (Locale('en'), 'OK', 'Cancel'),
  ]) {
    testWidgets('${locale.languageCode}:系统与本应用文案都按该语言解析', (tester) async {
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          supportedLocales: kSupportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(MaterialLocalizations.of(ctx).okButtonLabel, ok);
      expect(MaterialLocalizations.of(ctx).cancelButtonLabel, cancel);
      expect(CupertinoLocalizations.of(ctx), isNotNull);
      expect(AppLocalizations.of(ctx).localeName, locale.languageCode);
    });
  }
}
