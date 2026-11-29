import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ui/app_modals.dart';
import '../../core/auth/bot_session_store.dart';
import '../../core/net/backend_client.dart';
import '../../core/net/remote_image.dart';
import '../../core/store/app_stores.dart';
import '../../core/store/ui_prefs.dart';
import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/ui/fade_rise.dart';
import '../../core/util/nai_tokenizer.dart';
import '../../core/util/image_pick.dart';
import '../gallery/gallery_state.dart';
import '../editor/editor_models.dart' show appendUnit;
import '../gallery/widgets/gallery_grid_sheet.dart' show showGalleryPicker;
import '../generate/generate_state.dart';
import '../generate/prompt_presets.dart'
    show PromptPreset, promptPresetsProvider;
import '../generate/style_recipes.dart';
import '../import/image_metadata.dart' show extractImageMetadata;
import '../generate/widgets/common.dart'
    show ExpandBody, confirmDialog, hintSnack, measureText, sharedAxisRoute;
import 'artist_models.dart';
import 'image_prompt.dart';
import 'public_tags.dart';
import 'tag_library.dart';
import 'tag_models.dart';
import 'tag_preview_gen.dart';
import 'widgets/image_prompt_card.dart';
import 'widgets/tag_sheets.dart' show confirmDeleteTagEntries, pickTagSheet;
import '../../l10n/l10n.dart';

/// 新建时预填的名字、正负向与标签(创作页「存到灵感库」带进来的,或新建页换类别时
/// 带到新类别的)。
typedef TagDraft = ({
  String name,
  String positive,
  String negative,
  List<String> tags,
});

/// 条目编辑器(创建/编辑统一,4 分类字段差异由配置驱动),字段全部平铺:
/// 头部(返回/标题/已发布)→ 本体卡(预览图 + 名称/别名/标签 + 上传/图库/生成)
/// → 提示词卡 →(画风)适用模型 / 推荐参数 → 编辑态管理动作行 → 底部按钮矩阵。
/// 必填未齐时主按钮视觉禁用但可点(点了把缺的字段描红);
/// 收藏副本(favorited)内容只读、仅标签可改。
class TagEditorPage extends ConsumerStatefulWidget {
  const TagEditorPage({
    super.key,
    required this.cat,
    this.edit,
    this.draft,
    this.categories,
    this.lastPageKey,
  });

  final TagCategory cat;
  final TagEntry? edit;

  /// 新建时预填;[edit] 不为 null 时不看它。
  final TagDraft? draft;

  /// 新建时可换成哪些类别(标题可点);null = 不能换。编辑时不看它。
  final List<TagCategory>? categories;

  /// 存成功后把类别记进偏好的哪一格(下次同一入口默认落这一类);null = 不记。
  final String? lastPageKey;

  @override
  ConsumerState<TagEditorPage> createState() => _TagEditorPageState();
}

/// 预览槽:既有引用(http URL / 本机路径)或本轮新图字节。
class _Slot {
  String? ref;
  Uint8List? bytes;

  bool get filled => bytes != null || (ref?.isNotEmpty ?? false);

  void clear() {
    ref = null;
    bytes = null;
  }
}

class _TagEditorPageState extends ConsumerState<TagEditorPage> {
  late final TagCategoryDef _def = tagCategoryDef(widget.cat);
  late final TagEntry? _edit = widget.edit;
  late final bool _isEdit = _edit != null;
  late final bool _locked = _edit?.origin == TagOrigin.favorited;
  late final String _entryId = _edit?.id ?? TagLibrary.newId(widget.cat);

  late final _name = TextEditingController(
    text: _edit?.name ?? widget.draft?.name ?? '',
  );
  late final _positive = TextEditingController(
    text: _edit?.positive ?? widget.draft?.positive ?? '',
  );
  late final _negative = TextEditingController(
    text: _edit?.negative ?? widget.draft?.negative ?? '',
  );
  late final List<String> _aliases = [...?_edit?.aliases];
  late final Set<String> _tags = {...?(_edit?.tags ?? widget.draft?.tags)};

  /// 适用模型(仅画风)。空 = 通用 —— 这是默认档,不是"没填完"。
  late final Set<String> _models = {...?_edit?.models};

  /// 推荐参数(仅画风),从创作页当前那张画布导入。
  late StyleRecipe? _recipe = _edit?.recipe;

  /// 编辑页只摆一张预览(封面)。画风存量的第 2~4 张不显示,跟着封面后面
  /// 原样存回;封面被移除时后面那张顶上来。
  late final List<_Slot> _slots = List.generate(
    !_hasPreview ? 0 : (_edit?.previews.length ?? 0).clamp(1, 4),
    (i) {
      final s = _Slot();
      final prev = _edit?.previews ?? const [];
      if (i < prev.length) s.ref = prev[i];
      return s;
    },
  );

  final int _cover = 0; // 封面槽(保存时排首位,发布传封面图)
  bool _showNegative = false;
  bool _validationVisible = false;
  bool _busy = false;

  int? _genIndex;
  (int, int)? _genProgress;

  /// 「读图填词」:最近导进来的那张图里读到的词(见 [_readImagePrompt]);
  /// null = 没读到 / 用户关掉了。
  ImagePrompt? _imgPrompt;

  /// 换图计数:晚到的旧结果作废;卡片按它换新,挑选状态不串到下一张图。
  int _imgSeq = 0;

  /// 刚从图里填进去的那一下:撤销用的原文 + 填进去之后的正向。用户再改
  /// 输入框就不给撤销了(那时撤回去会吞掉手改的字)。
  ({
    String positive,
    String negative,
    bool showNegative,
    String filled,
    int count,
  })?
  _imgFilled;

  bool get _hasPreview => _def.hasPreview;
  bool get _canGenerate =>
      widget.cat == TagCategory.character || widget.cat == TagCategory.artist;
  bool get _generating => _genIndex != null;

  bool get _nameOk => _name.text.trim().isNotEmpty;
  bool get _positiveOk => _positive.text.trim().isNotEmpty;
  bool get _canSave => _locked || (_nameOk && _positiveOk);

  @override
  void initState() {
    super.initState();
    _showNegative = _negative.text.trim().isNotEmpty;
    // 必填联动进度环/校验态
    _name.addListener(() => setState(() {}));
    _positive.addListener(
      () => setState(() {
        if (_imgFilled case final f? when f.filled != _positive.text) {
          _imgFilled = null;
        }
      }),
    );
  }

  @override
  void dispose() {
    _name.dispose();
    _positive.dispose();
    _negative.dispose();
    super.dispose();
  }

  /// NAI 口径的 token 数(同创作页角色卡的读数);空着算 0。
  int _tokens(String s) => s.trim().isEmpty
      ? 0
      : totalPromptTokens(ref.watch(naiTokenizerProvider).value, main: s);

  // ---- 构建与保存 ----

  /// 落盘内存字节 → 路径,拼出最终 previews(封面槽排首位,空槽跳过)。
  /// 存为副本(forId ≠ 本条目)时,本机文件引用也复制一份——
  /// 否则与原条目共用文件,原条目删除会连带毁掉副本预览。
  Future<List<String>> _buildPreviews(String forId) async {
    final order = [
      if (_cover < _slots.length) _cover,
      for (var i = 0; i < _slots.length; i++)
        if (i != _cover) i,
    ];
    final out = <String>[];
    for (final i in order) {
      final s = _slots[i];
      var bytes = s.bytes;
      final r = s.ref;
      if (bytes == null &&
          forId != _entryId &&
          r != null &&
          r.isNotEmpty &&
          !r.startsWith('http')) {
        try {
          bytes = await File(r).readAsBytes();
        } catch (_) {}
      }
      if (bytes != null) {
        out.add(await TagLibrary.savePreviewBytes(forId, i, bytes));
      } else if (r?.isNotEmpty ?? false) {
        out.add(r!);
      }
    }
    return out;
  }

  Future<TagEntry> _buildEntry({
    String? id,
    String? name,
    TagOrigin? origin,
    String? publicId,
  }) async {
    final eid = id ?? _entryId;
    return TagEntry(
      id: eid,
      category: widget.cat,
      name: name ?? _name.text.trim(),
      positive: _positive.text.trim(),
      negative: _negative.text.trim(),
      aliases: _def.key == TagCategory.character ? [..._aliases] : const [],
      tags: _tags.toList()..sort(),
      models: normalizeArtistModels(_models.toList()),
      origin: origin ?? _edit?.origin ?? TagOrigin.local,
      publicId:
          publicId ?? (origin == TagOrigin.local ? null : _edit?.publicId),
      previews: await _buildPreviews(eid),
      createdAt: _edit?.createdAt ?? DateTime.now().millisecondsSinceEpoch,
      createdBy: _edit?.createdBy,
      recipe: widget.cat == TagCategory.artist ? _recipe : null,
    );
  }

  /// 点主按钮但必填未齐:把缺的字段描红。
  bool _guardValidation() {
    if (_canSave) return false;
    setState(() => _validationVisible = true);
    hintSnack(
      context,
      !_nameOk ? context.l10n.enterNameFirst : context.l10n.enterPromptFirst,
      icon: Icons.error_outline,
    );
    return true;
  }

  Future<void> _run(Future<void> Function() op) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await op();
    } on BackendException catch (e) {
      if (mounted) hintSnack(context, e.message, icon: Icons.error_outline);
    } catch (e) {
      if (mounted) hintSnack(context, '$e', icon: Icons.error_outline);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveLocal() async {
    if (_guardValidation()) return;
    await _run(() async {
      await ref.read(tagLibraryProvider.notifier).upsert(await _buildEntry());
      _rememberCategory();
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(
        context,
        context.l10n.savedLabel,
        icon: Icons.check_circle_outline,
      );
    });
  }

  void _rememberCategory() {
    final key = widget.lastPageKey;
    if (key == null || _isEdit) return;
    ref.read(uiPrefsProvider.notifier).setLastPage(key, _def.webId);
  }

  bool get _switchable => !_isEdit && (widget.categories?.length ?? 0) > 1;

  /// 新建时换类别:选好后换成那一类的新建页,名字、提示词、标签带过去
  /// (预览图形状各类不同,不带)。
  Future<void> _switchCategory() async {
    final cats = widget.categories!;
    final picked = await showAppSheet<TagCategory>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (sheet) => _CategoryPickSheet(cats: cats, current: widget.cat),
    );
    if (picked == null || picked == widget.cat || !mounted) return;
    unawaited(
      Navigator.of(context).pushReplacement(
        sharedAxisRoute(
          TagEditorPage(
            cat: picked,
            draft: (
              name: _name.text.trim(),
              positive: _positive.text,
              negative: _negative.text,
              tags: _tags.toList(),
            ),
            categories: cats,
            lastPageKey: widget.lastPageKey,
          ),
        ),
      ),
    );
  }

  /// favorited:内容锁定,仅保存标签改动。
  Future<void> _saveTagsOnly() async {
    await _run(() async {
      await ref
          .read(tagLibraryProvider.notifier)
          .upsert(
            _edit!.copyWith(
              tags: _tags.toList()..sort(),
              models: normalizeArtistModels(_models.toList()),
              recipe: _recipe ?? TagEntry.clearRecipe,
            ),
          );
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(
        context,
        context.l10n.savedLabel,
        icon: Icons.check_circle_outline,
      );
    });
  }

  Future<String?> _coverPreviewBase64() async {
    if (_slots.isEmpty) return null;
    final s = _slots[_cover < _slots.length ? _cover : 0];
    if (s.bytes != null) return base64Encode(s.bytes!);
    final r = s.ref;
    if (r != null && r.isNotEmpty && !r.startsWith('http')) {
      try {
        return base64Encode(await File(r).readAsBytes());
      } catch (_) {}
    }
    return null;
  }

  /// 发布前提醒。**按类目分文案**,对齐 web `PublishGuidelinesDialog` ——
  /// 原先是一份「内容为本人创作/提示词不含违规/发布后所有用户可见」的通用话术,
  /// 三条都对,但没一条告诉用户**这一类**具体该怎么整理,读完还是不知道该改什么。
  ///
  /// 措辞跟着 app 自己的类目名走:web 那边叫「画师串」,app 一路叫「画风」,
  /// 提醒里跟着叫画风,免得弹窗自造一个用户在别处没见过的词。
  Future<bool> _publishGuidelines() {
    final isChar = widget.cat == TagCategory.character;
    final bullets = isChar
        ? const [
            '必须是原创角色(OC),请勿上传二创 / 同人角色',
            '仅保留与角色外貌相关的提示词(服装 / 发型 / 瞳色等),'
                '请去除场景 / 背景 / 动作等无关内容',
            '尽量避免明显 R18 / 裸露描写,保持适度',
          ]
        : const [
            '请先自行测试过画风效果,确认品质后再发布',
            '未经原作者授权请勿搬运他人发布的画风',
            '剔除与画风无关的 tag(角色 / 动作 / 构图等),仅描述画风',
          ];
    final name = _name.text.trim();
    return confirmDialog(
      context,
      title: isChar ? '发布到公共角色库' : '发布到公共画风库',
      message: [
        '发布前请阅读以下规范\n',
        for (final b in bullets) '· $b',
        if (name.isNotEmpty) '\n即将发布:$name',
      ].join('\n'),
      confirmLabel: '我已确认,发布',
      danger: false, // 发布不毁数据,别用红底吓人
    );
  }

  /// 创建态「保存并发布」:发布成功后本地落 created 副本(对齐 web)。
  Future<void> _publish() async {
    if (_guardValidation()) return;
    final session = ref.read(botSessionProvider).value;
    if (session == null) {
      hintSnack(
        context,
        context.l10n.notAvailableYet,
        icon: Icons.cloud_off_outlined,
      );
      return;
    }
    if (!_slots.any((s) => s.filled)) {
      hintSnack(context, '发布需要一张预览图', icon: Icons.image_not_supported_outlined);
      return;
    }
    if (!await _publishGuidelines()) return;
    await _run(() async {
      final client = ref.read(backendClientProvider);
      final preview = await _coverPreviewBase64();
      final String publicId;
      var finalName = _name.text.trim();
      if (widget.cat == TagCategory.character) {
        publicId = await client.createPublicOc(
          sessionId: session.sessionId,
          zhName: finalName,
          aliases: _aliases,
          tagGroup: _positive.text.trim(),
          negativePrompt: _negative.text.trim(),
          previewBase64: preview,
          createdBy: session.botUserId,
        );
      } else {
        final r = await client.createPublicArtist(
          sessionId: session.sessionId,
          name: finalName,
          artistString: _positive.text.trim(),
          negative: _negative.text.trim(),
          previewBase64: preview,
          addedBy: session.botUserId,
          models: normalizeArtistModels(_models.toList()),
          recipe: _recipe?.toJson(),
        );
        publicId = r.id;
        finalName = r.name;
      }
      await ref
          .read(tagLibraryProvider.notifier)
          .upsert(
            await _buildEntry(
              name: finalName,
              origin: TagOrigin.created,
              publicId: publicId,
            ),
          );
      ref.invalidate(publicTagsProvider(widget.cat));
      _rememberCategory();
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(context, '已发布到公共库', icon: Icons.public);
    });
  }

  /// 编辑 created「保存并同步」:同步服务端 + 更新本地副本。
  Future<void> _syncPublic() async {
    if (_guardValidation()) return;
    final session = ref.read(botSessionProvider).value;
    if (session == null) {
      hintSnack(
        context,
        context.l10n.notAvailableYet,
        icon: Icons.cloud_off_outlined,
      );
      return;
    }
    await _run(() async {
      final client = ref.read(backendClientProvider);
      // 预览:本轮换了新图(内存字节)才重传
      final coverSlot = _slots.isNotEmpty
          ? _slots[_cover < _slots.length ? _cover : 0]
          : null;
      final preview = coverSlot?.bytes != null
          ? base64Encode(coverSlot!.bytes!)
          : null;
      if (widget.cat == TagCategory.character) {
        await client.updatePublicOc(
          sessionId: session.sessionId,
          enName: _edit!.publicId!,
          zhName: _name.text.trim(),
          aliases: _aliases,
          tagGroup: _positive.text.trim(),
          negativePrompt: _negative.text.trim(),
          previewBase64: preview,
        );
      } else {
        await client.updatePublicArtist(
          sessionId: session.sessionId,
          id: _edit!.publicId!,
          artistString: _positive.text.trim(),
          negative: _negative.text.trim(),
          previewBase64: preview,
          // 空列表照发:用户取消掉全部标注 = 改回通用,和「本次不改」不是一回事
          models: normalizeArtistModels(_models.toList()),
          // 同理,清掉推荐参数要发 {}
          recipe: _recipe?.toJson() ?? const {},
        );
      }
      await ref.read(tagLibraryProvider.notifier).upsert(await _buildEntry());
      ref.invalidate(publicTagsProvider(widget.cat));
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(context, '已保存并同步', icon: Icons.cloud_done_outlined);
    });
  }

  /// 存为脱钩本地副本(编辑 created 次按钮 / favorited 管理行)。
  Future<void> _saveAsCopy() async {
    if (_guardValidation()) return;
    await _run(() async {
      final lib = ref.read(tagLibraryProvider.notifier);
      final entry = await _buildEntry(
        id: TagLibrary.newId(widget.cat),
        name: lib.uniqueName(widget.cat, _name.text.trim()),
        origin: TagOrigin.local, // origin=local ⇒ publicId 自动为空,脱钩
      );
      await lib.upsert(entry);
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(context, '已存为本地副本', icon: Icons.file_copy_outlined);
    });
  }

  Future<void> _unpublish() async {
    final edit = _edit!;
    final ok = await confirmDialog(
      context,
      title: '撤回公共发布',
      message: '将从公共库撤回「${edit.name}」，本地会保留一份可继续编辑的副本。',
      confirmLabel: '撤回',
    );
    if (!ok || !mounted) return;
    final session = ref.read(botSessionProvider).value;
    if (session == null) {
      hintSnack(
        context,
        context.l10n.notAvailableYet,
        icon: Icons.cloud_off_outlined,
      );
      return;
    }
    await _run(() async {
      final client = ref.read(backendClientProvider);
      if (widget.cat == TagCategory.character) {
        await client.deletePublicOc(session.sessionId, edit.publicId!);
      } else {
        await client.deletePublicArtist(session.sessionId, edit.publicId!);
      }
      await ref
          .read(tagLibraryProvider.notifier)
          .upsert(
            edit.copyWith(
              origin: TagOrigin.local,
              publicId: TagEntry.clearPublicId,
            ),
          );
      ref.invalidate(publicTagsProvider(widget.cat));
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(context, '已撤回发布,本地保留', icon: Icons.undo);
    });
  }

  /// 转让所有者:说明 + ID 输入 + 红色确认,单弹窗完成。
  Future<void> _transfer() async {
    final edit = _edit!;
    final input = TextEditingController();
    final target = await showAppDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Icon(
              Icons.manage_accounts_outlined,
              size: 20,
              color: context.scheme.primary,
            ),
            const SizedBox(width: 8),
            const Text('转让所有者'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text.rich(
              TextSpan(
                text: '把「${edit.name}」的所有权转让给其他用户,转让后你将',
                children: [
                  TextSpan(
                    text: '失去管理权',
                    style: TextStyle(
                      color: context.scheme.error,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const TextSpan(text: '(不能再编辑/撤回此条目)。'),
                ],
              ),
              style: context.texts.bodySmall!.copyWith(height: 1.5),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: input,
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                isDense: true,
                labelText: '新主人 ID(QQ 号)',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.l10n.cancel),
          ),
          ValueListenableBuilder(
            valueListenable: input,
            builder: (context, v, _) => FilledButton(
              onPressed: v.text.trim().isEmpty
                  ? null
                  : () => Navigator.pop(context, v.text.trim()),
              style: FilledButton.styleFrom(
                backgroundColor: context.scheme.error,
                foregroundColor: context.scheme.onError,
              ),
              child: const Text('确认转让'),
            ),
          ),
        ],
      ),
    );
    input.dispose();
    if (target == null || target.isEmpty || !mounted) return;
    final session = ref.read(botSessionProvider).value;
    if (session == null) {
      hintSnack(
        context,
        context.l10n.notAvailableYet,
        icon: Icons.cloud_off_outlined,
      );
      return;
    }
    await _run(() async {
      final client = ref.read(backendClientProvider);
      try {
        if (widget.cat == TagCategory.character) {
          await client.updatePublicOc(
            sessionId: session.sessionId,
            enName: edit.publicId!,
            createdBy: target,
          );
        } else {
          await client.updatePublicArtist(
            sessionId: session.sessionId,
            id: edit.publicId!,
            addedBy: target,
          );
        }
      } on BackendException catch (e) {
        if (e.status == 404) throw BackendException('公共库里已没有这条');
        rethrow;
      }
      ref.invalidate(publicTagsProvider(widget.cat));
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(context, '已转让', icon: Icons.manage_accounts_outlined);
    });
  }

  Future<void> _delete() async {
    final edit = _edit!;
    final isCreated = edit.origin == TagOrigin.created && edit.publicId != null;
    final ok = await confirmDeleteTagEntries(context, [edit]);
    if (!ok || !mounted) return;
    await _run(() async {
      if (isCreated) {
        final session = ref.read(botSessionProvider).value;
        if (session == null) throw BackendException('暂未开放');
        final client = ref.read(backendClientProvider);
        try {
          if (widget.cat == TagCategory.character) {
            await client.deletePublicOc(session.sessionId, edit.publicId!);
          } else {
            await client.deletePublicArtist(session.sessionId, edit.publicId!);
          }
        } on BackendException catch (e) {
          // 公共条目早被删了(404):当作已删,接着删本地副本
          if (e.status != 404) rethrow;
        }
        ref.invalidate(publicTagsProvider(widget.cat));
      }
      await ref.read(tagLibraryProvider.notifier).remove(edit.id);
      if (!mounted) return;
      Navigator.pop(context);
      hintSnack(context, context.l10n.deletedLabel, icon: Icons.delete_outline);
    });
  }

  // ---- 名称 / 提示词工具 ----

  void _suggestCode() {
    final lib = ref.read(tagLibraryProvider).value;
    final pub = ref.read(publicTagsProvider(TagCategory.artist)).value;
    final occupied = <String>{
      ...?lib?.of(TagCategory.artist).map((e) => e.name),
      ...?pub?.map((e) => e.name),
    };
    final code = suggestArtistCode(occupied);
    if (code == null) {
      hintSnack(
        context,
        context.l10n.numbersExhausted,
        icon: Icons.error_outline,
      );
      return;
    }
    setState(() => _name.text = code);
  }

  /// 导入:角色分类优先取启用的角色卡提示词,否则主提示词(对齐 web)。
  (String label, VoidCallback run)? _importSource() {
    final gen = ref.read(generateProvider);
    if (widget.cat == TagCategory.character) {
      final usable = [
        for (final c in gen.characters)
          if (c.enabled && c.positive.trim().isNotEmpty) c,
      ];
      if (usable.isNotEmpty) {
        return (
          context.l10n.importCharPrompt,
          () => setState(() {
            _positive.text = usable.first.positive.trim();
            final neg = usable.first.negative.trim();
            if (neg.isNotEmpty) {
              _negative.text = neg;
              _showNegative = true;
            }
          }),
        );
      }
    }
    if (gen.prompt.trim().isEmpty) return null;
    return (
      context.l10n.importMainPrompt,
      () => setState(() {
        _positive.text = gen.prompt.trim();
        final neg = gen.negativePrompt.trim();
        if (neg.isNotEmpty) {
          _negative.text = neg;
          _showNegative = true;
        }
      }),
    );
  }

  Future<void> _paste(TextEditingController c) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return;
    setState(() => c.text = text);
  }

  // ---- 预览图操作 ----

  Future<void> _pickImages() async {
    final f = await pickImageFile(context);
    if (f == null || !mounted) return;
    setState(() {
      _slots[0]
        ..bytes = f.bytes
        ..ref = null;
    });
    unawaited(_readImagePrompt(f.bytes));
  }

  Future<void> _pickFromHistory() async {
    if (ref.read(galleryProvider).results.isEmpty) {
      hintSnack(
        context,
        context.l10n.galleryNoImages,
        icon: Icons.photo_library_outlined,
      );
      return;
    }
    final picked = (await showGalleryPicker(context)).firstOrNull;
    if (picked == null || !mounted) return;
    final bytes =
        ref
            .read(galleryProvider)
            .results
            .where((r) => r.id == picked)
            .firstOrNull
            ?.bytes ??
        await ref.read(galleryImageProvider(picked).future);
    if (bytes == null) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.readImageFailed,
          icon: Icons.error_outline,
        );
      }
      return;
    }
    setState(() {
      _slots[0]
        ..bytes = bytes
        ..ref = null;
    });
    unawaited(_readImagePrompt(bytes, historyId: picked));
  }

  // ---- 读图填词 ----

  /// 读导进来的那张图里带着的提示词。**只读图自己的信息**,不反推:
  /// 图库里的图先看参数快照(那就是当时编辑器里的原文,不用剥预设),
  /// 没有再读图里嵌的元数据(NovelAI / SD / ComfyUI)。读到就在提示词卡上
  /// 浮出一张卡片,读不到给一句轻提示。
  Future<void> _readImagePrompt(Uint8List bytes, {String? historyId}) async {
    if (_locked) return;
    final seq = ++_imgSeq;
    if (_imgPrompt != null || _imgFilled != null) {
      setState(() {
        _imgPrompt = null;
        _imgFilled = null;
      });
    }
    ImagePrompt? found;
    try {
      if (historyId != null) {
        final snap = await ref
            .read(appStoresProvider)
            .gallery
            .readInput(historyId);
        if (snap != null) {
          found = imagePromptFromSnapshot(snap, cat: widget.cat);
        }
      }
      if (found == null) {
        final meta = await extractImageMetadata(bytes);
        if (meta != null) {
          var presets = const <PromptPreset>[];
          try {
            presets = (await ref.read(promptPresetsProvider.future)).presets;
          } catch (_) {}
          found = imagePromptFromMetadata(
            meta,
            cat: widget.cat,
            presets: presets,
          );
        }
      }
    } catch (_) {}
    if (!mounted || seq != _imgSeq) return;
    if (found == null) {
      hintSnack(
        context,
        context.l10n.imagePromptNone,
        icon: Icons.info_outline,
      );
      return;
    }
    setState(() => _imgPrompt = found);
  }

  /// 卡片上点了填入 / 替换 / 追加。[negative] 为空时负面不动。
  void _applyImagePrompt(
    String positive,
    String negative, {
    required bool append,
  }) {
    final before = (
      positive: _positive.text,
      negative: _negative.text,
      showNegative: _showNegative,
    );
    setState(() {
      _positive.text = append ? appendUnit(_positive.text, positive) : positive;
      if (negative.isNotEmpty) {
        _negative.text = append
            ? appendUnit(_negative.text, negative)
            : negative;
        _showNegative = true;
      }
      _imgFilled = (
        positive: before.positive,
        negative: before.negative,
        showNegative: before.showNegative,
        filled: _positive.text,
        count: promptTagCount(positive),
      );
    });
  }

  /// 撤回刚才那次填入,卡片原样回来,可以重新挑。
  void _undoImagePrompt() {
    final f = _imgFilled;
    if (f == null) return;
    setState(() {
      _imgFilled = null;
      _positive.text = f.positive;
      _negative.text = f.negative;
      _showNegative = f.showNegative;
    });
  }

  void _dismissImagePrompt() => setState(() {
    _imgSeq++;
    _imgPrompt = null;
    _imgFilled = null;
  });

  /// 没有预览图的类别(其他 / 无图的自定义类)也能读一张图里的词:
  /// 只读,不留图。
  void _readImageMenu() {
    showAppSheet<void>(
      context: context,
      useSafeArea: true,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: Text(context.l10n.upload),
              onTap: () async {
                Navigator.pop(sheet);
                final f = await pickImageFile(context);
                if (f == null || !mounted) return;
                unawaited(_readImagePrompt(f.bytes));
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(context.l10n.pickFromGallery),
              onTap: () async {
                Navigator.pop(sheet);
                await _readFromHistory();
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 同 [_pickFromHistory],只读词、不放进预览。
  Future<void> _readFromHistory() async {
    if (ref.read(galleryProvider).results.isEmpty) {
      hintSnack(
        context,
        context.l10n.galleryNoImages,
        icon: Icons.photo_library_outlined,
      );
      return;
    }
    final picked = (await showGalleryPicker(context)).firstOrNull;
    if (picked == null || !mounted) return;
    final bytes =
        ref
            .read(galleryProvider)
            .results
            .where((r) => r.id == picked)
            .firstOrNull
            ?.bytes ??
        await ref.read(galleryImageProvider(picked).future);
    if (!mounted) return;
    if (bytes == null) {
      hintSnack(
        context,
        context.l10n.readImageFailed,
        icon: Icons.error_outline,
      );
      return;
    }
    unawaited(_readImagePrompt(bytes, historyId: picked));
  }

  /// 卡片 / 填好之后那一行 / 什么都没有,三态之间淡入上浮、高度顺滑过渡。
  Widget _imagePromptSlot() {
    final p = _imgPrompt, f = _imgFilled;
    final Widget child;
    if (f != null) {
      child = Padding(
        key: ValueKey('filled$_imgSeq'),
        padding: const EdgeInsets.only(top: 8),
        child: ImagePromptFilledRow(
          count: f.count,
          onUndo: _undoImagePrompt,
          onDismiss: _dismissImagePrompt,
        ),
      );
    } else if (p != null) {
      child = Padding(
        key: ValueKey('card$_imgSeq'),
        padding: const EdgeInsets.only(top: 8),
        child: ImagePromptCard(
          prompt: p,
          hasExisting: _positive.text.trim().isNotEmpty,
          onApply: _applyImagePrompt,
          onDismiss: _dismissImagePrompt,
        ),
      );
    } else {
      child = const SizedBox(key: ValueKey('none'), width: double.infinity);
    }
    return AnimatedSize(
      duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
      curve: Motion.emphasized,
      alignment: Alignment.topCenter,
      child: AnimatedSwitcher(
        duration: Motion.medium,
        reverseDuration: Motion.quick,
        switchInCurve: Motion.emphasized,
        switchOutCurve: Curves.easeIn,
        transitionBuilder: FadeRise.transition(dy: .06),
        layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.topCenter,
          children: [...previous, ?current],
        ),
        child: child,
      ),
    );
  }

  Future<void> _generateInto(List<int> indexes) async {
    if (_positive.text.trim().isEmpty) {
      hintSnack(
        context,
        context.l10n.enterPositiveFirst,
        icon: Icons.error_outline,
      );
      return;
    }
    if (_generating) return;
    for (final i in indexes) {
      setState(() {
        _genIndex = i;
        _genProgress = null;
      });
      try {
        final bytes = await generateTagPreview(
          ref,
          cat: widget.cat,
          positive: _positive.text,
          slot: i,
          onStep: (s, t) {
            if (mounted) setState(() => _genProgress = (s, t));
          },
        );
        if (!mounted) return;
        setState(() {
          _slots[i]
            ..bytes = bytes
            ..ref = null;
        });
      } catch (e) {
        if (mounted) {
          hintSnack(
            context,
            e is BackendException ? e.message : '$e',
            icon: Icons.error_outline,
          );
        }
        break;
      }
    }
    if (mounted) {
      setState(() {
        _genIndex = null;
        _genProgress = null;
      });
    }
  }

  void _slotMenu() {
    showAppSheet<void>(
      context: context,
      useSafeArea: true,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: Text(context.l10n.replace),
              onTap: () {
                Navigator.pop(sheet);
                _pickImages();
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(context.l10n.pickFromGallery),
              onTap: () {
                Navigator.pop(sheet);
                _pickFromHistory();
              },
            ),
            if (_canGenerate)
              ListTile(
                leading: const Icon(Icons.auto_fix_high_outlined),
                title: Text(context.l10n.regenerate),
                onTap: () {
                  Navigator.pop(sheet);
                  _generateInto([0]);
                },
              ),
            ListTile(
              leading: Icon(Icons.delete_outline, color: context.scheme.error),
              title: Text(
                context.l10n.remove,
                style: TextStyle(color: context.scheme.error),
              ),
              onTap: () {
                Navigator.pop(sheet);
                setState(() {
                  if (_slots.length > 1) {
                    _slots.removeAt(0);
                  } else {
                    _slots[0].clear();
                  }
                  // 图拿走了,读它得来的卡片也收起(已经填进去的字不动)
                  _imgSeq++;
                  _imgPrompt = null;
                  _imgFilled = null;
                });
              },
            ),
          ],
        ),
      ),
    );
  }

  // ---- build ----

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final isArtist = widget.cat == TagCategory.artist;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _header(scheme),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
                children: [
                  _card(child: _identityBody(scheme)),
                  _card(
                    errored: _validationVisible && !_positiveOk,
                    child: _promptBody(scheme),
                  ),
                  // 只有画风有这两项 —— 角色/场景/其他标模型、记参数没有意义
                  if (isArtist)
                    _card(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        children: [
                          _modelsRow(scheme),
                          Divider(
                            height: 1,
                            indent: 14,
                            endIndent: 14,
                            color: scheme.outlineVariant,
                          ),
                          _recipeRow(scheme),
                        ],
                      ),
                    ),
                  if (_isEdit) _managementRow(scheme),
                ],
              ),
            ),
            _footer(scheme),
          ],
        ),
      ),
    );
  }

  Widget _header(ColorScheme scheme) {
    final isCreated = _edit?.origin == TagOrigin.created;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 14, 4),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.pop(context),
          ),
          const SizedBox(width: 2),
          // 新建时能换类别的话,标题就是选类别的入口
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _switchable ? _switchCategory : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _isEdit
                        ? context.l10n.editInCat(_def.label)
                        : context.l10n.newInCat(_def.label),
                    style: context.texts.titleMedium!.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  if (_switchable)
                    Icon(
                      Icons.keyboard_arrow_down,
                      size: 20,
                      color: scheme.onSurfaceVariant,
                    ),
                ],
              ),
            ),
          ),
          if (isCreated) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: context.solidFill(scheme.primaryContainer),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                '已发布',
                style: context.texts.labelSmall!.copyWith(
                  color: context.onSolidFill(scheme.onPrimaryContainer),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
          if (_locked) ...[
            const SizedBox(width: 8),
            Icon(Icons.lock_outline, size: 15, color: scheme.onSurfaceVariant),
          ],
        ],
      ),
    );
  }

  /// 字段卡:底色同创作页的卡(亮色是灰底上的白卡),卡里的输入框、小按钮
  /// 那一档灰才分得出来;必填缺失且校验可见时描红。
  Widget _card({
    required Widget child,
    bool errored = false,
    EdgeInsets padding = const EdgeInsets.all(12),
  }) {
    final scheme = context.scheme;
    return AnimatedContainer(
      duration: Motion.medium,
      curve: Motion.standard,
      margin: const EdgeInsets.symmetric(vertical: 5),
      padding: padding,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: errored
              ? scheme.error.withValues(alpha: .55)
              : context.skin.edge ?? Colors.transparent,
        ),
      ),
      child: child,
    );
  }

  InputDecoration _fieldDeco(String hint) => InputDecoration(
    isDense: true,
    hintText: hint,
    filled: true,
    fillColor: context.scheme.surfaceContainerHigh,
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide.none,
    ),
  );

  Widget _tokenPill(int n) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Text('$n tokens', style: mono(context, size: 10.5)),
    );
  }

  /// [shrink]:放不下时文字省略(调用处要给它有界宽度)。
  Widget _miniAction(
    IconData icon,
    String label,
    VoidCallback onTap, {
    bool shrink = false,
  }) {
    final scheme = context.scheme;
    final text = Text(
      label,
      maxLines: shrink ? 1 : null,
      overflow: shrink ? TextOverflow.ellipsis : null,
      style: context.texts.labelSmall!.copyWith(
        color: scheme.onSurfaceVariant,
        fontWeight: FontWeight.w700,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 13, color: scheme.onSurfaceVariant),
                const SizedBox(width: 4),
                if (shrink) Flexible(child: text) else text,
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 折叠小节头:chevron 旋转 + 标题 + 状态后缀(可选/已加 N 个)。
  Widget _foldHeader({
    required bool open,
    required String title,
    required String suffix,
    required VoidCallback onTap,
    List<Widget> actions = const [],
  }) {
    final scheme = context.scheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            AnimatedRotation(
              turns: open ? 0 : -0.25,
              duration: Motion.fast,
              child: Icon(
                Icons.expand_more,
                size: 17,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              title,
              style: context.texts.labelMedium!.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              suffix,
              style: context.texts.labelSmall!.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            ...actions,
          ],
        ),
      ),
    );
  }

  /// 本体卡:预览图 + 名称 / 别名 / 标签。竖图、方图放左边,右边一栏写字;
  /// 横图(画风)铺满在上;无图的分类只有字。
  Widget _identityBody(ColorScheme scheme) {
    final fields = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _nameField(),
        if (widget.cat == TagCategory.character) ...[
          const SizedBox(height: 10),
          _ChipPicker(
            selected: _aliases,
            locked: _locked,
            addLabel: context.l10n.aliasLabel,
            placeholder: context.l10n.enterAlias,
            onAdd: (t) => setState(() => _aliases.add(t)),
            onRemove: (t) => setState(() => _aliases.remove(t)),
          ),
        ],
        const SizedBox(height: 10),
        _ChipPicker(
          selected: _tags.toList(),
          chipPrefix: '#',
          addLabel: context.l10n.kindTag,
          placeholder: '',
          onAddTap: _pickTag,
          onAdd: (t) => setState(() => _tags.add(t)),
          onRemove: (t) => setState(() => _tags.remove(t)),
        ),
      ],
    );
    if (!_hasPreview) return fields;
    final landscape = _def.previewAspect > 1;
    final preview = AspectRatio(
      aspectRatio: _def.previewAspect,
      child: _slotView(),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (landscape) ...[
          preview,
          const SizedBox(height: 12),
          fields,
        ] else
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: _def.previewAspect < 1 ? 108 : 120,
                child: preview,
              ),
              const SizedBox(width: 12),
              Expanded(child: fields),
            ],
          ),
        if (!_locked) ...[const SizedBox(height: 12), _previewButtons()],
      ],
    );
  }

  Widget _nameField() {
    final scheme = context.scheme;
    final errored = _validationVisible && !_nameOk;
    return TextField(
      controller: _name,
      readOnly: _locked,
      style: context.texts.bodyLarge!.copyWith(fontWeight: FontWeight.w700),
      decoration: _fieldDeco(context.l10n.name).copyWith(
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        enabledBorder: errored
            ? OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: scheme.error.withValues(alpha: .7),
                ),
              )
            : null,
        suffixIcon: widget.cat == TagCategory.artist && !_locked
            ? Padding(
                padding: const EdgeInsets.only(right: 5),
                child: FilledButton.tonalIcon(
                  onPressed: _suggestCode,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  icon: const Icon(Icons.auto_awesome, size: 13),
                  label: Text(context.l10n.numberLabel),
                ),
              )
            : null,
        suffixIconConstraints: const BoxConstraints(
          minHeight: 32,
          minWidth: 40,
        ),
      ),
    );
  }

  /// 加标签:同多选栏「标签」那张面板,池里挑一个或现场新建。
  Future<void> _pickTag() async {
    final t = await pickTagSheet(context, ref, widget.cat);
    if (t == null || !mounted || _tags.contains(t)) return;
    setState(() => _tags.add(t));
  }

  /// 上传 / 图库 / 生成:三等分固定布局,生成中也不改 flex、不加长文案
  /// (进度在预览上显示),否则相邻按钮被挤到换行。
  /// 每颗都放得下「图标 + 文案」才带图标,否则整排只留文案。
  Widget _previewButtons() => LayoutBuilder(
    builder: (context, c) {
      final l = context.l10n;
      final n = _canGenerate ? 3 : 2;
      final style = context.texts.labelLarge!;
      final icons =
          [
            l.upload,
            l.gallery,
            if (_canGenerate) ...[l.generate, l.generating],
          ].every(
            (t) =>
                measureText(context, t, style) <=
                (c.maxWidth - 8 * (n - 1)) / n - 64,
          );
      final textOnly = icons
          ? null
          : const ButtonStyle(
              padding: WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 8),
              ),
            );
      return Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: _generating ? null : _pickImages,
              style: textOnly,
              icon: icons ? const Icon(Icons.upload_outlined, size: 16) : null,
              label: Text(l.upload, maxLines: 1, softWrap: false),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: _generating ? null : _pickFromHistory,
              style: textOnly,
              icon: icons ? const Icon(Icons.history, size: 16) : null,
              label: Text(l.gallery, maxLines: 1, softWrap: false),
            ),
          ),
          if (_canGenerate) ...[
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: _generating || _positive.text.trim().isEmpty
                    ? null
                    : () => _generateInto([0]),
                style: textOnly,
                icon: !icons
                    ? null
                    : _generating
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.auto_fix_high_outlined, size: 16),
                label: Text(
                  _generating ? l.generating : l.generate,
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
          ],
        ],
      );
    },
  );

  Widget _promptBody(ColorScheme scheme) {
    final import = _locked ? null : _importSource();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              context.l10n.prompt,
              style: context.texts.labelLarge!.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 6),
            _tokenPill(_tokens(_positive.text)),
            if (import != null)
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _miniAction(
                    Icons.download_outlined,
                    import.$1,
                    import.$2,
                    shrink: true,
                  ),
                ),
              )
            else
              const Spacer(),
            if (!_locked && !_hasPreview)
              _miniAction(
                Icons.image_search_outlined,
                context.l10n.imagePromptReadImage,
                _readImageMenu,
              ),
            if (!_locked)
              _miniAction(
                Icons.content_paste,
                context.l10n.paste,
                () => _paste(_positive),
              ),
          ],
        ),
        if (!_locked) _imagePromptSlot(),
        const SizedBox(height: 8),
        TextField(
          controller: _positive,
          readOnly: _locked,
          maxLines: 8,
          minLines: 4,
          style: mono(context, size: 12.5).copyWith(height: 1.6),
          decoration: _fieldDeco(context.l10n.exampleArtists),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 6),
        _foldHeader(
          open: _showNegative,
          title: context.l10n.negativePromptAlt,
          suffix: '',
          onTap: () => setState(() => _showNegative = !_showNegative),
          actions: [
            if (_negative.text.trim().isNotEmpty)
              _tokenPill(_tokens(_negative.text)),
            if (_showNegative && !_locked)
              _miniAction(
                Icons.content_paste,
                context.l10n.paste,
                () => _paste(_negative),
              ),
          ],
        ),
        ExpandBody(
          expanded: _showNegative,
          child: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: TextField(
              controller: _negative,
              readOnly: _locked,
              maxLines: 4,
              minLines: 3,
              style: mono(context, size: 12.5).copyWith(height: 1.6),
              decoration: _fieldDeco(context.l10n.exampleNegative),
              onChanged: (_) => setState(() {}),
            ),
          ),
        ),
      ],
    );
  }

  /// 画风卡里的一行:标题 + 右侧数据值 / 按钮。
  Widget _row({
    required String title,
    required Widget trailing,
    VoidCallback? onTap,
  }) => InkWell(
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
      child: SizedBox(
        height: 40,
        child: Row(
          children: [
            Text(
              title,
              style: context.texts.labelLarge!.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Align(alignment: Alignment.centerRight, child: trailing),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _rowValue(String text) {
    final scheme = context.scheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.texts.bodyMedium!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        Icon(Icons.chevron_right, size: 20, color: scheme.onSurfaceVariant),
      ],
    );
  }

  /// 弹层里改页面上的值:弹层自己也要跟着重画。
  Future<void> _editSheet(
    Widget Function(BuildContext context, VoidCallback changed) body,
  ) => showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => StatefulBuilder(
      builder: (context, setLocal) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
          child: body(context, () {
            setLocal(() {});
            setState(() {});
          }),
        ),
      ),
    ),
  );

  Widget _modelsRow(ColorScheme scheme) => _row(
    title: context.l10n.applicableModels,
    onTap: _locked
        ? null
        : () => _editSheet((context, changed) => _modelsBody(scheme, changed)),
    trailing: _rowValue(
      _models.isEmpty
          ? kGenericModelLabel
          : normalizeArtistModels(_models.toList())
                .map(artistModelShort)
                .join(' · '),
    ),
  );

  /// 推荐参数:没导入时只摆一颗导入按钮;导入后写简述,点开看全表、换成当前或清除。
  Widget _recipeRow(ColorScheme scheme) {
    final r = _recipe;
    if (r == null) {
      return _row(
        title: context.l10n.recommendedParams,
        // 放不下「图标 + 文案」时只留文案
        trailing: LayoutBuilder(
          builder: (context, c) {
            final label = context.l10n.importToCreatePage;
            final icon =
                measureText(context, label, context.texts.labelLarge!) + 64 <=
                c.maxWidth;
            return OutlinedButton.icon(
              onPressed: () => setState(
                () => _recipe = recipeOf(ref.read(generateProvider).params),
              ),
              style: icon
                  ? null
                  : const ButtonStyle(
                      padding: WidgetStatePropertyAll(
                        EdgeInsets.symmetric(horizontal: 12),
                      ),
                    ),
              icon: icon ? const Icon(Icons.download_outlined, size: 16) : null,
              label: Text(label, maxLines: 1, softWrap: false),
            );
          },
        ),
      );
    }
    return _row(
      title: context.l10n.recommendedParams,
      onTap: () => _editSheet((context, changed) => _recipeBody(changed)),
      trailing: _rowValue(recipeBrief(r)),
    );
  }

  Widget _slotView() {
    final scheme = context.scheme;
    final s = _slots[0];
    final generating = _genIndex == 0;
    Widget content;
    if (s.bytes != null) {
      content = Image.memory(s.bytes!, fit: BoxFit.cover);
    } else if (s.ref?.isNotEmpty ?? false) {
      final r = s.ref!;
      content = r.startsWith('http')
          ? RemoteImage(
              r,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => _emptySlotIcon(scheme),
            )
          : Image.file(
              File(r),
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => _emptySlotIcon(scheme),
            );
    } else {
      content = _emptySlotIcon(scheme);
    }
    return Material(
      color: scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(11),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _locked || generating
            ? null
            : () => s.filled ? _slotMenu() : _pickImages(),
        child: Stack(
          fit: StackFit.expand,
          children: [
            content,
            if (generating)
              Container(
                color: scheme.scrim.withValues(alpha: .68),
                padding: const EdgeInsets.symmetric(horizontal: 18),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (_genProgress != null && _genProgress!.$2 > 0) ...[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: _genProgress!.$1 / _genProgress!.$2,
                          minHeight: 5,
                          backgroundColor: Colors.white24,
                          color: scheme.primary,
                        ),
                      ),
                      const SizedBox(height: 7),
                      Text(
                        '${_genProgress!.$1} / ${_genProgress!.$2}',
                        style: mono(context, size: 11, color: Colors.white),
                      ),
                    ] else
                      const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2.5),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _emptySlotIcon(ColorScheme scheme) => Center(
    child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(
          Icons.add_photo_alternate_outlined,
          size: 26,
          color: scheme.outline,
        ),
        const SizedBox(height: 3),
        Text(
          context.l10n.tapToUpload,
          style: context.texts.labelSmall!.copyWith(
            color: scheme.outline,
            fontSize: 10,
          ),
        ),
      ],
    ),
  );

  /// 适用模型多选。按分档分组列 —— 十二个模型平铺一屏放不下,
  /// 而用户心里本来就是「这串是给 V5 调的」这个粒度。
  Widget _modelsBody(ColorScheme scheme, VoidCallback changed) {
    final groups = <ArtistModelGroup, List<ArtistModelDef>>{};
    for (final m in kArtistModels) {
      (groups[m.group] ??= []).add(m);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          context.l10n.applicableModels,
          style: context.texts.titleMedium!.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          _models.isEmpty
              ? context.l10n.modelsNoneMeansAll
              : context.l10n.selectedNCount(_models.length),
          style: context.texts.labelSmall!.copyWith(color: scheme.outline),
        ),
        const SizedBox(height: 10),
        for (final e in groups.entries) ...[
          Text(
            e.key.filterLabel,
            style: context.texts.labelMedium!.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final m in e.value)
                FilterChip(
                  label: Text(m.short),
                  selected: _models.contains(m.id),
                  showCheckmark: false,
                  visualDensity: VisualDensity.compact,
                  shape: const StadiumBorder(),
                  labelStyle: context.texts.labelMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                    color: _models.contains(m.id)
                        ? scheme.onPrimary
                        : scheme.onSurfaceVariant,
                  ),
                  selectedColor: scheme.primary,
                  backgroundColor: scheme.surfaceContainerHigh,
                  side: BorderSide.none,
                  onSelected: (on) {
                    on ? _models.add(m.id) : _models.remove(m.id);
                    changed();
                  },
                ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        // 目录里没有的 id(模型下线 / 来自更新的客户端)也要能看见并取消,
        // 否则它会一直挂在这条画风上、还没法处理。
        if (_models.any((id) => findArtistModel(id) == null)) ...[
          Text(
            context.l10n.unknownModelOtherVersion,
            style: context.texts.labelMedium!.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final id in _models.where((i) => findArtistModel(i) == null))
                InputChip(
                  label: Text(id),
                  visualDensity: VisualDensity.compact,
                  shape: const StadiumBorder(),
                  backgroundColor: scheme.surfaceContainerHigh,
                  side: BorderSide.none,
                  onDeleted: () {
                    _models.remove(id);
                    changed();
                  },
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// 推荐参数的弹层(导入过才进得来):全表 + 换成当前 / 清除。
  /// 参数从创作页当前那张画布导入,连同当前模型;用这条画风时模型对得上才
  /// 提示套用,不切模型。
  Widget _recipeBody(VoidCallback changed) {
    final scheme = context.scheme;
    final r = _recipe;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          context.l10n.recommendedParams,
          style: context.texts.titleMedium!.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 4),
        const SizedBox(height: 8),
        if (r != null)
          Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(12),
            ),
            child: StyleRecipeTable(r),
          ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () {
                  _recipe = recipeOf(ref.read(generateProvider).params);
                  changed();
                },
                icon: const Icon(Icons.download_outlined, size: 16),
                label: Text(
                  context.l10n.useCurrent,
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () {
                  _recipe = null;
                  changed();
                  Navigator.pop(context);
                },
                icon: const Icon(Icons.close, size: 16),
                label: Text(
                  context.l10n.clearMeta,
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// 编辑态管理动作行(平铺常驻,不藏菜单)。
  Widget _managementRow(ColorScheme scheme) {
    final origin = _edit!.origin;
    final buttons = <Widget>[
      if (origin == TagOrigin.created) ...[
        OutlinedButton.icon(
          onPressed: _busy ? null : _unpublish,
          icon: const Icon(Icons.undo, size: 16),
          label: const Text('取消发布'),
        ),
        OutlinedButton.icon(
          onPressed: _busy ? null : _transfer,
          icon: const Icon(Icons.manage_accounts_outlined, size: 16),
          label: const Text('转让'),
        ),
      ],
      if (origin == TagOrigin.favorited)
        OutlinedButton.icon(
          onPressed: _busy ? null : _saveAsCopy,
          icon: const Icon(Icons.file_copy_outlined, size: 16),
          label: const Text('另存为本地副本'),
        ),
      OutlinedButton.icon(
        onPressed: _busy ? null : _delete,
        style: OutlinedButton.styleFrom(foregroundColor: scheme.error),
        icon: const Icon(Icons.delete_outline, size: 16),
        label: Text(context.l10n.delete),
      ),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 14, 2, 4),
      child: Wrap(spacing: 10, runSpacing: 8, children: buttons),
    );
  }

  // ---- Footer ----

  ButtonStyle _outStyle() => OutlinedButton.styleFrom(
    minimumSize: const Size(0, 52),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
  );

  Widget _footer(ColorScheme scheme) {
    final origin = _edit?.origin;
    final List<Widget> children;
    if (!_isEdit) {
      children = _def.hasPublic
          ? [
              Expanded(
                child: OutlinedButton(
                  onPressed: _busy ? null : _saveLocal,
                  style: _outStyle(),
                  child: Text(context.l10n.saveLocal, maxLines: 1),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _primaryBtn(
                  icon: Icons.public,
                  label: context.l10n.saveAndPublish,
                  onPressed: _publish,
                ),
              ),
            ]
          : [
              Expanded(
                child: _primaryBtn(
                  icon: Icons.save_outlined,
                  label: context.l10n.save,
                  onPressed: _saveLocal,
                ),
              ),
            ];
    } else if (origin == TagOrigin.created) {
      children = [
        Expanded(
          child: OutlinedButton.icon(
            onPressed: _busy ? null : _saveAsCopy,
            style: _outStyle(),
            icon: const Icon(Icons.file_copy_outlined, size: 16),
            label: const Text('存为本地副本'),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _primaryBtn(
            icon: Icons.cloud_sync_outlined,
            label: '保存并同步',
            onPressed: _syncPublic,
          ),
        ),
      ];
    } else if (_def.hasPublic && origin == TagOrigin.local) {
      // 本地条目也该有发布的路。以前编辑态只有 created 给两个按钮,本地条目
      // 只剩一个「保存修改」—— 想把攒好的本地 OC / 画风发出去,只能照着重新
      // 建一条,原来那条还得手动删。版式与创建态对齐:左保存、右发布。
      //
      // 复用 [_publish] 是安全的:它用 `_buildEntry` 建条目,而 `_entryId` 在
      // 编辑态就是原条目的 id,upsert 是原地把 origin 翻成 created + 补上
      // publicId,不会多出一条。favorited 不给这个按钮 —— 那是别人的东西,
      // 要改要发得先「存为本地副本」。
      children = [
        Expanded(
          child: OutlinedButton(
            onPressed: _busy ? null : _saveLocal,
            style: _outStyle(),
            child: Text(context.l10n.saveChanges, maxLines: 1),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _primaryBtn(
            icon: Icons.public,
            label: context.l10n.saveAndPublish,
            onPressed: _publish,
          ),
        ),
      ];
    } else {
      children = [
        Expanded(
          child: _primaryBtn(
            icon: Icons.save_outlined,
            label: _locked
                ? context.l10n.saveTagChanges
                : context.l10n.saveChanges,
            onPressed: _locked ? _saveTagsOnly : _saveLocal,
          ),
        ),
      ];
    }
    return Docked(
      child: Material(
        color: context.raisedFill(scheme.surfaceContainer),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
            child: Row(children: children),
          ),
        ),
      ),
    );
  }

  /// 主按钮:必填未齐时视觉禁用但可点(点了亮校验并展开缺失卡),忙时真禁用。
  Widget _primaryBtn({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
  }) {
    return Opacity(
      opacity: _canSave ? 1 : .45,
      child: FilledButton.icon(
        onPressed: _busy ? null : onPressed,
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 52),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
        ),
        icon: _busy
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(icon, size: 17),
        label: Text(label, style: const TextStyle(fontWeight: FontWeight.w800)),
      ),
    );
  }
}

/// chip 选择器:已选实底 chip(点 × 移除)+ 一颗「+ [addLabel]」描边 chip。
/// 给了 [onAddTap] 就交给它(标签走池子面板),否则原地变内联输入
/// (提交/失焦空则收起)。
class _ChipPicker extends StatefulWidget {
  const _ChipPicker({
    required this.selected,
    this.chipPrefix = '',
    required this.addLabel,
    required this.placeholder,
    required this.onAdd,
    required this.onRemove,
    this.onAddTap,
    this.locked = false,
  });

  final List<String> selected;
  final String chipPrefix;
  final String addLabel;
  final String placeholder;
  final ValueChanged<String> onAdd;
  final ValueChanged<String> onRemove;
  final VoidCallback? onAddTap;
  final bool locked;

  @override
  State<_ChipPicker> createState() => _ChipPickerState();
}

class _ChipPickerState extends State<_ChipPicker> {
  bool _creating = false;
  final _input = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus && _input.text.trim().isEmpty && _creating) {
        setState(() => _creating = false);
      }
    });
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    final t = _input.text.trim();
    if (t.isNotEmpty && !widget.selected.contains(t)) {
      widget.onAdd(t);
    }
    _input.clear();
    setState(() => _creating = false);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return SizedBox(
      width: double.infinity,
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final t in widget.selected)
            _chip(
              scheme,
              label: '${widget.chipPrefix}$t',
              filled: true,
              trailing: widget.locked ? null : Icons.close,
              onTap: widget.locked ? null : () => widget.onRemove(t),
            ),
          if (!widget.locked)
            _creating
                ? Container(
                    height: 34,
                    padding: const EdgeInsets.only(left: 12, right: 4),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(17),
                      border: Border.all(
                        color: scheme.primary.withValues(alpha: .6),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 110,
                          child: TextField(
                            controller: _input,
                            focusNode: _focus,
                            autofocus: true,
                            style: context.texts.labelLarge,
                            decoration: InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              hintText: widget.placeholder,
                            ),
                            onSubmitted: (_) => _submit(),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.add,
                            size: 17,
                            color: scheme.primary,
                          ),
                          onPressed: _submit,
                        ),
                      ],
                    ),
                  )
                : _chip(
                    scheme,
                    label: widget.addLabel,
                    leading: Icons.add,
                    dashed: true,
                    onTap:
                        widget.onAddTap ??
                        () => setState(() => _creating = true),
                  ),
        ],
      ),
    );
  }

  Widget _chip(
    ColorScheme scheme, {
    required String label,
    bool filled = false,
    bool dashed = false,
    IconData? leading,
    IconData? trailing,
    VoidCallback? onTap,
  }) {
    final fg = filled ? scheme.onPrimary : scheme.onSurfaceVariant;
    return Material(
      color: filled ? scheme.primary : Colors.transparent,
      borderRadius: BorderRadius.circular(17),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: filled
              ? null
              : BoxDecoration(
                  borderRadius: BorderRadius.circular(17),
                  border: Border.all(
                    // Flutter 无原生虚线边框,「新建」以浅色实线近似
                    color: dashed ? scheme.outline : scheme.outlineVariant,
                  ),
                ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (leading != null) ...[
                Icon(leading, size: 14, color: fg),
                const SizedBox(width: 4),
              ],
              Text(
                label,
                style: context.texts.labelLarge!.copyWith(
                  fontWeight: FontWeight.w700,
                  color: fg,
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 4),
                Icon(trailing, size: 14, color: fg),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 图库缩略图(异步懒读)。
/// 新建页换类别的面板:每类一行(图标 + 名字),当前那类打勾。
class _CategoryPickSheet extends StatelessWidget {
  const _CategoryPickSheet({required this.cats, required this.current});

  final List<TagCategory> cats;
  final TagCategory current;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .82,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(0, 14, 0, 10),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
              child: Text(
                context.l10n.storeIn,
                style: context.texts.titleMedium!.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            for (final c in cats)
              ListTile(
                leading: Icon(
                  tagCategoryDef(c).icon,
                  color: c == current
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
                title: Text(
                  tagCategoryDef(c).label,
                  style: TextStyle(
                    fontWeight: c == current
                        ? FontWeight.w700
                        : FontWeight.w500,
                    color: c == current ? scheme.primary : null,
                  ),
                ),
                trailing: c == current
                    ? Icon(Icons.check, color: scheme.primary)
                    : null,
                onTap: () => Navigator.pop(context, c),
              ),
          ],
        ),
      ),
    );
  }
}
