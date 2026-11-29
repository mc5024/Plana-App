// UiPrefs 的编解码兜底:每一项各自回默认,一项是垃圾值不连累其余项。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/store/ui_prefs.dart';

void main() {
  test('往返一致', () {
    const p = UiPrefs(
      statsRange: 'month',
      toolsTab: 2,
      genSettingsTab: 'comfy',
      completionByHeat: false,
      galleryDaysFilter: 7,
      galleryColumns: 5,
    );
    final back = UiPrefs.fromJson(p.toJson());
    expect(back.galleryColumns, 5);
    expect(back.galleryDaysFilter, 7);
    expect(back.statsRange, 'month');
  });

  test('图库列数越界夹回,缺键给默认', () {
    // 双指捏合存的是夹过的值,但存档可能来自旧版/被改过
    expect(UiPrefs.fromJson({'galleryColumns': 99}).galleryColumns, 5);
    expect(UiPrefs.fromJson({'galleryColumns': 1}).galleryColumns, 2);
    expect(UiPrefs.fromJson({'galleryColumns': 0}).galleryColumns, 2);
    expect(UiPrefs.fromJson({'galleryColumns': -3}).galleryColumns, 2);
    expect(UiPrefs.fromJson(const {}).galleryColumns, 3);
    // 字符串不能让整份 fromJson 抛异常 —— 抛了就是「所有偏好一起被重置」
    expect(UiPrefs.fromJson({'galleryColumns': 'x'}).galleryColumns, 3);
    expect(UiPrefs.fromJson({'toolsTab': 'x'}).toolsTab, 0);
    expect(kGalleryMinColumns, 2);
    expect(kGalleryMaxColumns, 5);
  });

  test('平板图库页瀑布流列数:0 = 自动,往返一致,越界夹回', () {
    expect(const UiPrefs().galleryWallColumns, 0);
    final back = UiPrefs.fromJson(
      jsonDecode(jsonEncode(const UiPrefs(galleryWallColumns: 6).toJson()))
          as Map<String, dynamic>,
    );
    expect(back.galleryWallColumns, 6);
    expect(UiPrefs.fromJson({'galleryWallColumns': 99}).galleryWallColumns, 8);
    expect(UiPrefs.fromJson({'galleryWallColumns': 1}).galleryWallColumns, 2);
    expect(UiPrefs.fromJson({'galleryWallColumns': 0}).galleryWallColumns, 0);
    expect(UiPrefs.fromJson({'galleryWallColumns': -2}).galleryWallColumns, 0);
    expect(UiPrefs.fromJson({'galleryWallColumns': 'x'}).galleryWallColumns, 0);
    expect(UiPrefs.fromJson(const {}).galleryWallColumns, 0);
  });

  test('灵感页列数按分类各记各的:往返一致,坏项只丢那一类', () {
    const p = UiPrefs(inspirationColumns: {'character': 3, 'artist': 1});
    final back = UiPrefs.fromJson(
      jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>,
    );
    expect(back.inspirationColumns, {'character': 3, 'artist': 1});

    final bad = UiPrefs.fromJson({
      'inspirationColumns': {'character': 'x', 'scene': 4, 'other': 2.0},
      'galleryColumns': 4,
    });
    expect(bad.inspirationColumns, {'scene': 4, 'other': 2});
    expect(bad.galleryColumns, 4, reason: '一项是垃圾值不该连累其余项');
    expect(UiPrefs.fromJson({'inspirationColumns': 7}).inspirationColumns, {});
    expect(UiPrefs.fromJson(const {}).inspirationColumns, {});
  });

  test('吸底栏按钮显隐与灵感「清除并添加」:往返一致,缺键 / 坏值回默认', () {
    const p = UiPrefs(
      barImport: false,
      barLoop: true,
      barQueue: false,
      inspirationReplace: true,
    );
    final back = UiPrefs.fromJson(
      jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>,
    );
    expect(back.barImport, isFalse);
    expect(back.barLoop, isTrue);
    expect(back.barQueue, isFalse);
    expect(back.inspirationReplace, isTrue);

    // 默认:三颗全显示、追加
    const d = UiPrefs();
    final empty = UiPrefs.fromJson(const {});
    for (final x in [d, empty]) {
      expect([x.barImport, x.barLoop, x.barQueue], [true, true, true]);
      expect(x.inspirationReplace, isFalse);
    }
    final bad = UiPrefs.fromJson({
      'barImport': 'x',
      'barQueue': 0,
      'inspirationReplace': 'yes',
      'galleryColumns': 4,
    });
    expect(bad.barImport, isTrue);
    expect(bad.barQueue, isTrue);
    expect(bad.inspirationReplace, isFalse);
    expect(bad.galleryColumns, 4, reason: '一项是垃圾值不该连累其余项');
  });

  test('提示词卡头四颗按钮的显隐:往返一致,缺键 / 坏值回默认(全显示)', () {
    const p = UiPrefs(
      cardLibrary: false,
      cardFixedTags: true,
      cardUnderscore: false,
      cardAddSection: false,
    );
    final back = UiPrefs.fromJson(
      jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>,
    );
    expect(
      [
        back.cardLibrary,
        back.cardFixedTags,
        back.cardUnderscore,
        back.cardAddSection,
      ],
      [false, true, false, false],
    );
    final empty = UiPrefs.fromJson({'cardLibrary': 'x', 'cardAddSection': 1});
    expect(
      [
        empty.cardLibrary,
        empty.cardFixedTags,
        empty.cardUnderscore,
        empty.cardAddSection,
      ],
      [true, true, true, true],
    );
  });
}
