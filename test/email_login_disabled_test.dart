import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/auth/auth_mode.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/gen_settings.dart';
import 'package:plana_app/features/onboarding/welcome_page.dart';
import 'package:plana_app/features/profile/widgets/token_add_sheet.dart';
import 'package:plana_app/l10n/l10n.dart';

class _NoMode extends AuthModeNotifier {
  @override
  Future<AuthMode?> build() async => null;
}

class _FreshSettings extends GenSettingsNotifier {
  @override
  Future<GenSettings> build() async => const GenSettings();
}

Widget _app(Widget home) => ProviderScope(
  overrides: [
    appStoresProvider.overrideWithValue(AppStores.ephemeral()),
    authModeProvider.overrideWith(_NoMode.new),
    genSettingsProvider.overrideWith(_FreshSettings.new),
  ],
  child: MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: kSupportedLocales,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    builder: (context, child) {
      syncL10nNow(context);
      return child!;
    },
    home: home,
  ),
);

void main() {
  const hint = '由于官网新增了人机验证，该功能暂时无法使用';

  testWidgets('添加令牌弹层中邮箱登录置灰且点击提示不可用、不切表单', (tester) async {
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => showTokenAddSheet(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('邮箱登录'), findsOneWidget);
    await tester.tap(find.text('邮箱登录'));
    await tester.pump();

    expect(find.text(hint), findsOneWidget);
    expect(find.text('登录并添加'), findsNothing);
    expect(find.text('添加'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('引导页邮箱登录按钮置灰并显示提示，点击不弹登录框', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_app(const WelcomePage()));
    await tester.pumpAndSettle();

    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();

    expect(find.text('没有令牌?用邮箱密码登录'), findsOneWidget);
    expect(find.text(hint), findsOneWidget);

    await tester.tap(find.text('没有令牌?用邮箱密码登录'));
    await tester.pump();

    expect(find.text('NovelAI 账号登录'), findsNothing);
    expect(find.text(hint), findsNWidgets(2));

    await tester.pump(const Duration(seconds: 4));
  });
}
