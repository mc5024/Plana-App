import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plana_app/core/store/app_stores.dart' show prefsStoreProvider;
import 'package:plana_app/core/store/prefs_store.dart';
import 'package:plana_app/features/update/release_notes.dart';
import 'package:plana_app/features/update/update_service.dart';
import 'package:plana_app/features/update/update_sheet.dart';
import 'package:plana_app/l10n/app_localizations.dart';

/// 更新判定的纯逻辑。错了不会崩,只会"永远不提示"或"反复提示已装的版本" ——
/// 两种都是用户不会报、你也看不见的静默故障,所以钉在这里。
void main() {
  group('compareSemver', () {
    void newer(String a, String b) {
      expect(compareSemver(a, b), greaterThan(0), reason: '$a 应比 $b 新');
      expect(compareSemver(b, a), lessThan(0), reason: '$b 应比 $a 旧');
    }

    test('主次修订逐段按数字比', () {
      newer('1.0.1', '1.0.0');
      newer('1.1.0', '1.0.9');
      newer('2.0.0', '1.99.99');
    });

    test('**预发布段按数字比,不按字典序** —— beta.10 必须比 beta.9 新', () {
      // 字符串比会判反,这正是不能偷懒用 String.compareTo 的原因
      newer('1.0.0-beta.10', '1.0.0-beta.9');
      newer('1.0.0-beta.2', '1.0.0-beta.1');
    });

    test('带预发布标识的版本小于同号正式版', () {
      newer('1.0.0', '1.0.0-beta.1');
      newer('1.0.0', '1.0.0-rc.1');
    });

    test('预发布标识:数字段 < 字母段;前缀相同则段数少的更小', () {
      newer('1.0.0-beta', '1.0.0-1');
      newer('1.0.0-beta.1', '1.0.0-beta');
      newer('1.0.0-rc.1', '1.0.0-beta.1');
    });

    test('剥前导 v,忽略 +build 元数据', () {
      expect(compareSemver('v1.0.0', '1.0.0'), 0);
      expect(compareSemver('1.0.0+3', '1.0.0+9'), 0);
      newer('v1.0.1+1', '1.0.0+99');
    });

    test('缺段按 0 补(1.0 == 1.0.0)', () {
      expect(compareSemver('1.0', '1.0.0'), 0);
      newer('1.1', '1.0.5');
    });

    test('相等就是相等 —— 不能把自己判成有新版', () {
      expect(compareSemver('1.0.0-beta.1', 'v1.0.0-beta.1'), 0);
    });
  });

  group('isPrerelease', () {
    test('识别预发布', () {
      expect(isPrerelease('1.0.0-beta.1'), isTrue);
      expect(isPrerelease('v1.0.0'), isFalse);
      expect(isPrerelease('1.0.0+3'), isFalse);
    });
  });

  group('pickNewer', () {
    Map<String, dynamic> rel(
      String tag, {
      bool pre = false,
      bool draft = false,
    }) => {
      'tag_name': tag,
      'html_url': 'https://github.com/x/y/releases/tag/$tag',
      'name': '',
      'body': '',
      'prerelease': pre,
      'draft': draft,
    };

    test('挑出更新的那个', () {
      final r = pickNewer('1.0.0-beta.1', [rel('v1.0.0-beta.2', pre: true)]);
      expect(r?.tag, 'v1.0.0-beta.2');
    });

    test('同版本或更旧 → 无更新', () {
      expect(
        pickNewer('1.0.0-beta.2', [rel('v1.0.0-beta.2', pre: true)]),
        isNull,
      );
      expect(pickNewer('1.0.0', [rel('v0.9.0')]), isNull);
    });

    test('草稿不算数', () {
      expect(pickNewer('1.0.0', [rel('v2.0.0', draft: true)]), isNull);
    });

    test('正式版用户不会被推预发布', () {
      expect(pickNewer('1.0.0', [rel('v1.1.0-beta.1', pre: true)]), isNull);
      // 但正式版仍然推
      expect(pickNewer('1.0.0', [rel('v1.1.0')])?.tag, 'v1.1.0');
    });

    test('beta 用户照收 beta', () {
      final r = pickNewer('1.0.0-beta.1', [rel('v1.0.0-beta.2', pre: true)]);
      expect(r?.tag, 'v1.0.0-beta.2');
    });

    test('列表里混着旧版也能挑对(GitHub 按时间倒序,不保证版本序)', () {
      final r = pickNewer('1.0.0-beta.1', [
        rel('v0.9.0'),
        rel('v1.0.0-beta.3', pre: true),
      ]);
      expect(r?.tag, 'v1.0.0-beta.3');
    });

    test('脏数据条目跳过,不整体炸掉', () {
      final r = pickNewer('1.0.0', [
        {'no_tag': true},
        rel('v1.2.0'),
      ]);
      expect(r?.tag, 'v1.2.0');
    });

    test('展示名:release 标题为空时回落到 tag', () {
      final r = pickNewer('1.0.0', [rel('v1.2.0')]);
      expect(r?.display, 'v1.2.0');
    });

    test('下载地址:后端给的相对直链拼上基址;没给就回落到 Release 页', () {
      final direct = pickNewer('1.0.0', [
        {...rel('v1.2.0'), 'download_url': '/api/app/download'},
      ], base: 'https://b.test');
      expect(direct?.downloadUrl, 'https://b.test/api/app/download');
      expect(
        pickNewer('1.0.0', [rel('v1.2.0')])?.downloadUrl,
        'https://github.com/x/y/releases/tag/v1.2.0',
      );
    });
  });

  group('fetchLatestRelease', () {
    final asked = <http.Request>[];
    Future<GithubRelease?> fetch(int status, {String body = '[]'}) =>
        http.runWithClient(
          () => fetchLatestRelease('1.0.0', base: 'https://b.test'),
          () => MockClient((req) async {
            asked.add(req);
            return http.Response(body, status);
          }),
        );

    Matcher failsWith(String text) => throwsA(
      isA<UpdateException>().having(
        (e) => e.message,
        'message',
        contains(text),
      ),
    );

    test('200 且无更新 → null;查的是后端并携带当前版本头', () async {
      asked.clear();
      expect(await fetch(200), isNull);
      expect(asked.single.url.toString(), 'https://b.test/api/app/releases');
      expect(asked.single.headers['X-App-Version'], '1.0.0');
    });

    test('有新版 → 下载地址是后端直链', () async {
      const body =
          '[{"tag_name":"v1.2.0","html_url":"https://github.com/x/y/releases/tag/v1.2.0",'
          '"name":"","body":"","prerelease":false,"download_url":"/api/app/download"}]';
      final r = await fetch(200, body: body);
      expect(r?.downloadUrl, 'https://b.test/api/app/download');
    });

    test('后端暂时拿不到版本(503)→ 报错,不当成已是最新', () async {
      await expectLater(fetch(503), failsWith('HTTP 503'));
    });

    test('其他非 200(含 403 / 404)→ 报错', () async {
      await expectLater(fetch(403), failsWith('HTTP 403'));
      await expectLater(fetch(404), failsWith('HTTP 404'));
    });

    test('200 但不是 JSON → 报错', () async {
      await expectLater(fetch(200, body: '<html></html>'), failsWith('失败'));
    });
  });

  group('shouldAutoCheck', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('plana_update'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('从没查过 → 查', () {
      expect(shouldAutoCheck(PrefsStore.emptyForTest(tmp)), isTrue);
    });

    test('刚查过 → 不查;超过间隔 → 查', () async {
      final prefs = PrefsStore.emptyForTest(tmp);
      await markUpdateChecked(prefs);
      expect(shouldAutoCheck(prefs), isFalse);
      expect(shouldAutoCheck(prefs, interval: Duration.zero), isTrue);
    });

    test('存的值是脏数据 → 当作没查过,不要因此永远不检查', () async {
      final prefs = PrefsStore.emptyForTest(tmp);
      await prefs.write(key: 'update_last_check', value: 'oops');
      expect(shouldAutoCheck(prefs), isTrue);
    });
  });

  group('iOS 移植版的 Release', () {
    Map<String, dynamic> rel(String tag, {bool pre = false}) => {
      'tag_name': tag,
      'name': '',
      'body': '',
      'html_url': 'https://github.com/x/y/releases/tag/$tag',
      'prerelease': pre,
    };

    test('版本更大 → 新;多条里挑最新的那条', () {
      final r = pickNewerIos('1.2.3', 23, [
        rel('ios-v1.2.6-26'),
        rel('ios-v1.2.5-25-20261127-2'),
        rel('ios-v1.2.3-23-20261115'),
      ]);
      expect(r?.tag, 'ios-v1.2.6-26');
      expect(r?.downloadUrl, r?.url, reason: '没有直链,打开 Release 页');
    });

    test('同版本:构建号更大才算新;老的带日期后缀的 tag 也认', () {
      expect(
        pickNewerIos('1.2.5', 25, [rel('ios-v1.2.5-25-20261127-2')]),
        isNull,
      );
      expect(
        pickNewerIos('1.2.5', 25, [rel('ios-v1.2.5-26')])?.tag,
        'ios-v1.2.5-26',
      );
    });

    test('预发布与不合格式的 tag(pre、pre-beta)跳过', () {
      expect(
        pickNewerIos('1.2.5', 25, [
          rel('pre-beta', pre: true),
          rel('pre'),
          rel('v9.9.9'),
          rel('ios-v9.0.0-90-20270101', pre: true),
        ]),
        isNull,
      );
    });
  });

  test('更新说明按块切:标题 / 粗体小标题 / 列表 / 正文', () {
    // 照 v1.1.0 的写法,GitHub 存的是 \r\n
    const raw =
        '## 新增\r\n\r\n**AI 助手(BETA)**\r\n\r\n- 底栏新增「AI」页\r\n'
        '- 支持 `1.2::a::` 写法\r\n  续一行\r\n\r\n---\r\n'
        '本次更新**旧版本**无法使用\r\n1. 第一步';
    final b = parseReleaseNotes(raw);
    expect(b.map((e) => e.kind).toList(), [
      NoteKind.heading,
      NoteKind.sub,
      NoteKind.item,
      NoteKind.item,
      NoteKind.para,
      NoteKind.item,
    ]);
    expect(b[0].text, '新增');
    expect(b[1].text, 'AI 助手(BETA)');
    expect(b[3].text, '支持 `1.2::a::` 写法\n续一行');
    expect(b[4].text, '本次更新**旧版本**无法使用'); // 行内粗体留给渲染
    expect(b[5].marker, '1.');
  });
  group('跳过这个版本', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('plana_skip'));
    tearDown(() => tmp.deleteSync(recursive: true));

    GithubRelease rel(String tag) => GithubRelease(
      tag: tag,
      name: 'Plana App iOS',
      notes: '## 最近更新\n\n- 修了点东西',
      url: 'https://github.com/x/y/releases/tag/$tag',
      downloadUrl: 'https://github.com/x/y/releases/tag/$tag',
      prerelease: false,
    );

    test('只跳过点过的那一版,更新的照常提醒', () async {
      final prefs = PrefsStore.emptyForTest(tmp);
      expect(isReleaseSkipped(prefs, rel('ios-v1.2.5-27')), isFalse);
      await skipRelease(prefs, rel('ios-v1.2.5-27'));
      expect(isReleaseSkipped(prefs, rel('ios-v1.2.5-27')), isTrue);
      expect(isReleaseSkipped(prefs, rel('ios-v1.2.5-28')), isFalse);
      // 跳过新的那版,旧记录被换掉
      await skipRelease(prefs, rel('ios-v1.2.5-28'));
      expect(isReleaseSkipped(prefs, rel('ios-v1.2.5-28')), isTrue);
    });

    testWidgets('卡上点「跳过这个版本」:记下、关卡;再查到同一版时注明已跳过', (t) async {
      final prefs = PrefsStore.emptyForTest(tmp);
      final release = rel('ios-v1.2.5-27');
      late BuildContext ctx;
      await t.pumpWidget(
        ProviderScope(
          overrides: [prefsStoreProvider.overrideWithValue(prefs)],
          child: MaterialApp(
            locale: const Locale('zh'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: Builder(
                builder: (c) {
                  ctx = c;
                  return const SizedBox();
                },
              ),
            ),
          ),
        ),
      );
      const check = InstalledInfo(versionName: '1.2.5', versionCode: 26);
      void open() =>
          showUpdateSheet(ctx, UpdateCheck(installed: check, release: release));

      open();
      await t.pumpAndSettle();
      expect(find.text('这个版本跳过了，启动时不会再弹'), findsNothing);
      await t.tap(find.text('跳过这个版本'));
      await t.pumpAndSettle();
      expect(isReleaseSkipped(prefs, release), isTrue);
      expect(find.text('跳过这个版本'), findsNothing, reason: '点完卡就收起');
      expect(find.text('已跳过这个版本，出了更新的再提醒你'), findsOneWidget);

      // 关于页手动查,照样弹出来,只是注明一句、不再给跳过按钮
      open();
      await t.pumpAndSettle();
      expect(find.text('这个版本跳过了，启动时不会再弹'), findsOneWidget);
      expect(find.text('跳过这个版本'), findsNothing);
      expect(find.text('下载新版'), findsOneWidget);
    });
  });
}
