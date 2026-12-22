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

  test('折叠重复默认开启,暂存与回收站保留天数支持自定义与越界夹取', () {
    const def = UiPrefs();
    expect(def.galleryFoldStacks, isTrue);
    expect(def.galleryStageExpireDays, kDefaultStageExpireDays);
    expect(def.galleryTrashKeepDays, 30);

    final empty = UiPrefs.fromJson(const {});
    expect(empty.galleryFoldStacks, isTrue);
    expect(empty.galleryStageExpireDays, 14);
    expect(empty.galleryTrashKeepDays, 30);

    final custom = const UiPrefs(
      galleryFoldStacks: false,
      galleryStageExpireDays: 5,
      galleryTrashKeepDays: 7,
    );
    final back = UiPrefs.fromJson(custom.toJson());
    expect(back.galleryFoldStacks, isFalse);
    expect(back.galleryStageExpireDays, 5);
    expect(back.galleryTrashKeepDays, 7);

    expect(
      UiPrefs.fromJson({
        'galleryStageExpireDays': 0,
        'galleryTrashKeepDays': 0,
      }).galleryStageExpireDays,
      0,
    );
    expect(
      UiPrefs.fromJson({
        'galleryStageExpireDays': 999,
        'galleryTrashKeepDays': -2,
      }).galleryStageExpireDays,
      kMaxRetentionDays,
    );
    expect(
      UiPrefs.fromJson({
        'galleryStageExpireDays': 999,
        'galleryTrashKeepDays': -2,
      }).galleryTrashKeepDays,
      0,
    );
    final dirty = UiPrefs.fromJson({
      'galleryFoldStacks': 'no',
      'galleryStageExpireDays': 'bad',
      'galleryTrashKeepDays': 'bad',
      'galleryBrowseAlbum': '__all__',
      'gallerySaveAlbum': '__all__',
    });
    expect(dirty.galleryFoldStacks, isTrue);
    expect(dirty.galleryStageExpireDays, 14);
    expect(dirty.galleryTrashKeepDays, 30);
    expect(dirty.galleryBrowseAlbum, '');
    expect(dirty.gallerySaveAlbum, '');
  });
}
