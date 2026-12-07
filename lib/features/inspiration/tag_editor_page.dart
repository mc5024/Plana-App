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
import '../../core/util/friendly_error.dart';
import '../../core/util/nai_tokenizer.dart';
import '../../core/util/image_pick.dart';
import '../gallery/gallery_state.dart';
import '../editor/editor_models.dart' show appendUnit;
import '../gallery/widgets/gallery_grid_sheet.dart' show showGalleryPicker;
import '../generate/display_names.dart'
    show characterDisplayName, sectionDisplayName;
import '../generate/generate_state.dart';
import '../generate/models.dart' show GenerateState;
import '../generate/prompt_presets.dart'
    show PromptPreset, promptPresetsProvider;
import '../generate/prompt_sections.dart' show withMainRow;
import '../generate/style_recipes.dart';
import '../import/image_metadata.dart' show extractImageMetadata;
import '../generate/widgets/common.dart'
    show confirmDialog, hintSnack, measureText, sharedAxisRoute;
import 'artist_models.dart';
import 'image_prompt.dart';
import 'public_tags.dart';
import 'tag_library.dart';
import 'tag_models.dart';
import 'tag_preview_gen.dart';
import 'widgets/image_prompt_card.dart';
import 'widgets/tag_sheets.dart' show confirmDeleteTagEntries, pickTagSheet;
import '../../l10n/l10n.dart';
import '../../core/ui/expressive/wavy_progress.dart';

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
  int _promptTab = 0; // 0 = 正向, 1 = 负面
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
  ({String positive, String negative, String filled, int count})? _imgFilled;

  bool get _hasPreview => _def.hasPreview;
  bool get _canGenerate =>
      widget.cat == TagCategory.character || widget.cat == TagCategory.artist;
  bool get _generating => _genIndex != null;

  bool _lastNameOk = false;
  bool _lastPositiveOk = false;

  bool get _nameOk => _name.text.trim().isNotEmpty;
  bool get _positiveOk => _positive.text.trim().isNotEmpty;
  bool get _canSave => _locked || (_nameOk && _positiveOk);

  void _onRequiredTextChanged() {
    final nameOk = _nameOk;
    final posOk = _positiveOk;
    if (nameOk == _lastNameOk && posOk == _lastPositiveOk) return;
    _lastNameOk = nameOk;
    _lastPositiveOk = posOk;
    setState(() {});
  }

  /// 填进去之后用户又改了正向:不再给撤销。
  void _onPositiveEdited() {
    if (_imgFilled case final f? when f.filled != _positive.text) {
      setState(() => _imgFilled = null);
    }
  }

  @override
  void initState() {
    super.initState();
    _lastNameOk = _nameOk;
    _lastPositiveOk = _positiveOk;
    // 仅在必填项空/非空状态切换时刷新保存与校验态，忽略光标与常规输入变动
    _name.addListener(_onRequiredTextChanged);
    _positive.addListener(_onRequiredTextChanged);
    _positive.addListener(_onPositiveEdited);
  }

  @override
  void dispose() {
    _name.removeListener(_onRequiredTextChanged);
    _positive.removeListener(_onRequiredTextChanged);
    _positive.removeListener(_onPositiveEdited);
    _name.dispose();
    _positive.dispose();
    _negative.dispose();
    super.dispose();
  }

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

  /// 点主按钮但必填未齐:把缺的字段描红,正向缺失时切回正向面。
  bool _guardValidation() {
    if (_canSave) return false;
    setState(() {
      _validationVisible = true;
      if (!_positiveOk) _promptTab = 0;
    });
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
      if (mounted) {
        hintSnack(context, friendlyError(e), icon: Icons.error_outline);
      }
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

  static String _cleanPromptPiece(String s) =>
      s.trim().replaceAll(RegExp(r'^[,，\s]+|[,，\s]+$'), '');

  /// 收集创作页可导入的提示词分区与角色提示词(空项跳过)。
  List<_CreatePromptItem> _collectCreatePromptItems(GenerateState gen) {
    final l = context.l10n;
    final items = <_CreatePromptItem>[];
    if (gen.sections.isEmpty) {
      final pos = gen.prompt.trim();
      final neg = gen.negativePrompt.trim();
      if (pos.isNotEmpty || neg.isNotEmpty) {
        items.add(
          _CreatePromptItem(
            id: 'sec:main',
            label: sectionDisplayName(l, '主体'),
            positive: pos,
            negative: neg,
            enabled: true,
            isCharacter: false,
            isMainSection: true,
          ),
        );
      }
    } else {
      var hasMain = false;
      for (final s in withMainRow(gen.sections, gen.prompt)) {
        if (s.isMain) {
          hasMain = true;
          final pos = gen.prompt.trim();
          final neg = gen.negativePrompt.trim();
          if (pos.isNotEmpty || neg.isNotEmpty) {
            items.add(
              _CreatePromptItem(
                id: 'sec:main',
                label: sectionDisplayName(l, s.name),
                positive: pos,
                negative: neg,
                enabled: s.enabled,
                isCharacter: false,
                isMainSection: true,
              ),
            );
          }
        } else {
          final pos = s.positive.trim();
          final neg = s.negative.trim();
          if (pos.isNotEmpty || neg.isNotEmpty) {
            items.add(
              _CreatePromptItem(
                id: 'sec:${s.id}',
                label: sectionDisplayName(l, s.name),
                positive: pos,
                negative: neg,
                enabled: s.enabled,
                isCharacter: false,
                isArtistSection: s.artist,
              ),
            );
          }
        }
      }
      if (!hasMain && gen.negativePrompt.trim().isNotEmpty) {
        items.add(
          _CreatePromptItem(
            id: 'sec:main',
            label: sectionDisplayName(l, '主体'),
            positive: '',
            negative: gen.negativePrompt.trim(),
            enabled: true,
            isCharacter: false,
            isMainSection: true,
          ),
        );
      }
    }
    for (final c in gen.characters) {
      final pos = c.positive.trim();
      final neg = c.negative.trim();
      if (pos.isNotEmpty || neg.isNotEmpty) {
        items.add(
          _CreatePromptItem(
            id: 'char:${c.id}',
            label: characterDisplayName(l, c.name),
            positive: pos,
            negative: neg,
            enabled: c.enabled,
            isCharacter: true,
          ),
        );
      }
    }
    return items;
  }

  static bool _hasCreatePromptItems(GenerateState gen) {
    if (gen.prompt.trim().isNotEmpty || gen.negativePrompt.trim().isNotEmpty) {
      return true;
    }
    for (final s in gen.sections) {
      if (!s.isMain &&
          (s.positive.trim().isNotEmpty || s.negative.trim().isNotEmpty)) {
        return true;
      }
    }
    for (final c in gen.characters) {
      if (c.positive.trim().isNotEmpty || c.negative.trim().isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  /// 打开创作页提示词选择面板:支持单选或多选分区与角色提示词,确认后按序合并。
  Future<void> _importFromCreate() async {
    final items = _collectCreatePromptItems(ref.read(generateProvider));
    if (items.isEmpty) return;
    final picked = await showAppSheet<List<_CreatePromptItem>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _CreatePromptImportSheet(items: items, cat: widget.cat),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final mergedPos = [for (final it in picked) _cleanPromptPiece(it.positive)]
        .where((s) => s.isNotEmpty)
        .join(', ');
    final mergedNeg = [for (final it in picked) _cleanPromptPiece(it.negative)]
        .where((s) => s.isNotEmpty)
        .join(', ');
    if (mergedPos.isEmpty && mergedNeg.isEmpty) return;
    setState(() {
      if (mergedPos.isNotEmpty) _positive.text = mergedPos;
      if (mergedNeg.isNotEmpty) _negative.text = mergedNeg;
      if (mergedPos.isNotEmpty) {
        _promptTab = 0;
      } else if (mergedNeg.isNotEmpty) {
        _promptTab = 1;
      }
    });
    hintSnack(
      context,
      context.l10n.promptImported,
      icon: Icons.check_circle_outline,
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
    final before = (positive: _positive.text, negative: _negative.text);
    setState(() {
      _positive.text = append ? appendUnit(_positive.text, positive) : positive;
      if (negative.isNotEmpty) {
        _negative.text = append
            ? appendUnit(_negative.text, negative)
            : negative;
      }
      _imgFilled = (
        positive: before.positive,
        negative: before.negative,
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
            e is BackendException ? e.message : friendlyError(e),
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

  // ---- 浮卡色阶与按钮样式 ----

  /// 卡内 / 底栏次级按钮实底:浅色走凹槽灰,深色浮卡在卡片底上提亮一档以拉开与凹槽输入框的层级。
  Color _softBtnBg(ColorScheme scheme) =>
      context.skin.float && scheme.brightness == Brightness.dark
      ? Color.alphaBlend(
          scheme.onSurface.withValues(alpha: .08),
          scheme.surfaceContainerLow,
        )
      : scheme.surfaceContainerHigh;

  Color _primarySoftBg(ColorScheme scheme) => scheme.primary.withValues(
    alpha: scheme.brightness == Brightness.dark ? .16 : .10,
  );

  Color _primarySoftBorder(ColorScheme scheme) => scheme.primary.withValues(
    alpha: scheme.brightness == Brightness.dark ? .34 : .26,
  );

  Color _disabledBg(ColorScheme scheme) =>
      scheme.onSurface.withValues(alpha: .10);

  Color _disabledFg(ColorScheme scheme) =>
      scheme.onSurface.withValues(alpha: .38);

  ButtonStyle _softBtnStyle(
    ColorScheme scheme, {
    double height = 42,
    double radius = 12,
    EdgeInsetsGeometry padding = const EdgeInsets.symmetric(horizontal: 12),
    Color? bg,
    Color? fg,
    BorderSide? side,
    double fontSize = 14,
    FontWeight fontWeight = FontWeight.w600,
  }) => FilledButton.styleFrom(
    elevation: 0,
    shadowColor: Colors.transparent,
    minimumSize: Size(0, height),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    padding: padding,
    backgroundColor: bg ?? _softBtnBg(scheme),
    foregroundColor: fg ?? scheme.onSurface,
    disabledBackgroundColor: _softBtnBg(scheme),
    disabledForegroundColor: _disabledFg(scheme),
    side: side,
    textStyle: context.texts.labelLarge!.copyWith(
      fontSize: fontSize,
      fontWeight: fontWeight,
    ),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius)),
  );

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
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 18),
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
                            indent: 46,
                            endIndent: 14,
                            color: scheme.outlineVariant.withValues(alpha: .35),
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
    final titleText = _isEdit
        ? context.l10n.editInCat(_def.label)
        : context.l10n.newInCat(_def.label);
    final titleChip = _switchable
        ? Lifted(
            radius: BorderRadius.circular(21),
            child: Material(
              color: context.pageControlFill,
              borderRadius: BorderRadius.circular(21),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _switchCategory,
                child: SizedBox(
                  height: 42,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(13, 0, 9, 0),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(_def.icon, size: 18, color: scheme.primary),
                        const SizedBox(width: 7),
                        Flexible(
                          child: Text(
                            titleText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.texts.titleMedium!.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.keyboard_arrow_down,
                          size: 20,
                          color: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(_def.icon, size: 20, color: scheme.primary),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  titleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.titleMedium!.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          );

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
      child: Row(
        children: [
          Lifted(
            child: Material(
              color: context.pageControlFill,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => Navigator.pop(context),
                child: SizedBox(
                  width: 42,
                  height: 42,
                  child: Icon(
                    Icons.arrow_back,
                    size: 22,
                    color: scheme.onSurface,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Flexible(child: titleChip),
          if (isCreated) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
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
            Icon(Icons.lock_outline, size: 16, color: scheme.onSurfaceVariant),
          ],
        ],
      ),
    );
  }

  /// 字段卡:白卡发丝边,必填缺失且校验可见时描红。
  Widget _card({
    required Widget child,
    bool errored = false,
    EdgeInsets padding = const EdgeInsets.all(14),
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
              ? scheme.error.withValues(alpha: .65)
              : context.skin.edge ?? Colors.transparent,
          width: errored ? 1.2 : 1,
        ),
      ),
      child: child,
    );
  }

  InputDecoration _fieldDeco(String hint, {bool errored = false}) {
    final scheme = context.scheme;
    final darkFloat =
        context.skin.float && scheme.brightness == Brightness.dark;
    final idleBorder = errored
        ? BorderSide(color: scheme.error.withValues(alpha: .7))
        : darkFloat && context.skin.edge != null
        ? BorderSide(color: context.skin.edge!.withValues(alpha: .7))
        : BorderSide.none;
    return InputDecoration(
      isDense: true,
      hintText: hint,
      filled: true,
      fillColor: scheme.surfaceContainerHigh,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: idleBorder,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: idleBorder,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(
          color: errored
              ? scheme.error.withValues(alpha: .85)
              : scheme.primary.withValues(alpha: .65),
          width: 1.2,
        ),
      ),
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
      style: context.texts.labelMedium!.copyWith(
        color: scheme.onSurfaceVariant,
        fontWeight: FontWeight.w600,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: Material(
        color: _softBtnBg(scheme),
        borderRadius: BorderRadius.circular(9),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 30,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 14, color: scheme.onSurfaceVariant),
                  const SizedBox(width: 4),
                  if (shrink) Flexible(child: text) else text,
                ],
              ),
            ),
          ),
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
      decoration: _fieldDeco(context.l10n.name, errored: errored).copyWith(
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        suffixIcon: widget.cat == TagCategory.artist && !_locked
            ? Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Lifted(
                  radius: BorderRadius.circular(10),
                  child: Material(
                    color: scheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(10),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: _suggestCode,
                      child: SizedBox(
                        height: 34,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.auto_awesome,
                                size: 14,
                                color: scheme.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                context.l10n.numberLabel,
                                style: context.texts.labelLarge!.copyWith(
                                  fontSize: 13.5,
                                  color: scheme.primary,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              )
            : null,
        suffixIconConstraints: const BoxConstraints(
          minHeight: 34,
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
      final scheme = context.scheme;
      final l = context.l10n;
      final n = _canGenerate ? 3 : 2;
      final measureStyle = context.texts.labelLarge!.copyWith(
        fontSize: 14,
        fontWeight: FontWeight.w700,
      );
      final cellW = (c.maxWidth - 8 * (n - 1)) / n;
      final icons = [
        l.upload,
        l.gallery,
        if (_canGenerate) ...[l.generate, l.generating],
      ].every((t) => measureText(context, t, measureStyle) + 50 <= cellW);
      final pad = EdgeInsets.symmetric(horizontal: icons ? 10 : 6);
      final canGenNow = !_generating && _positive.text.trim().isNotEmpty;

      return Row(
        children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: _generating ? null : _pickImages,
              style: _softBtnStyle(
                scheme,
                height: 42,
                radius: 12,
                padding: pad,
              ),
              icon: icons
                  ? Icon(
                      Icons.upload_outlined,
                      size: 17,
                      color: _generating
                          ? _disabledFg(scheme)
                          : scheme.onSurfaceVariant,
                    )
                  : null,
              label: Text(l.upload, maxLines: 1, softWrap: false),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton.icon(
              onPressed: _generating ? null : _pickFromHistory,
              style: _softBtnStyle(
                scheme,
                height: 42,
                radius: 12,
                padding: pad,
              ),
              icon: icons
                  ? Icon(
                      Icons.history,
                      size: 17,
                      color: _generating
                          ? _disabledFg(scheme)
                          : scheme.onSurfaceVariant,
                    )
                  : null,
              label: Text(l.gallery, maxLines: 1, softWrap: false),
            ),
          ),
          if (_canGenerate) ...[
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: canGenNow ? () => _generateInto([0]) : null,
                style: _softBtnStyle(
                  scheme,
                  height: 42,
                  radius: 12,
                  padding: pad,
                  bg: _primarySoftBg(scheme),
                  fg: scheme.primary,
                  fontWeight: FontWeight.w700,
                  side: canGenNow
                      ? BorderSide(color: _primarySoftBorder(scheme))
                      : BorderSide.none,
                ),
                icon: !icons
                    ? null
                    : _generating
                    ? SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: _disabledFg(scheme),
                        ),
                      )
                    : const Icon(Icons.auto_fix_high_outlined, size: 17),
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
    final hasCreateItems =
        !_locked && ref.watch(generateProvider.select(_hasCreatePromptItems));
    final darkFloat =
        context.skin.float && scheme.brightness == Brightness.dark;
    final activeController = _promptTab == 0 ? _positive : _negative;
    final posActive = _promptTab == 0;
    final selFg = context.segLabel(scheme.primary);
    final posFg = posActive ? selFg : scheme.onSurfaceVariant;
    final negFg = !posActive ? selFg : scheme.onSurfaceVariant;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const SkinIcon(Icons.subject),
            const SizedBox(width: 9),
            Text(
              context.l10n.prompt,
              style: context.texts.bodyLarge!.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            if (hasCreateItems)
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _miniAction(
                    Icons.download_outlined,
                    context.l10n.importToCreatePage,
                    _importFromCreate,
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
                () => _paste(activeController),
              ),
          ],
        ),
        if (!_locked) _imagePromptSlot(),
        const SizedBox(height: 10),
        // 正向 / 负面左右滑块切换
        SizedBox(
          height: 40,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(12),
              border: darkFloat && context.skin.edge != null
                  ? Border.all(color: context.skin.edge!.withValues(alpha: .7))
                  : null,
            ),
            child: Stack(
              children: [
                AnimatedAlign(
                  alignment: posActive
                      ? Alignment.centerLeft
                      : Alignment.centerRight,
                  duration: Motion.fast,
                  curve: Motion.standard,
                  child: FractionallySizedBox(
                    widthFactor: 0.5,
                    heightFactor: 1,
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: context.segThumb,
                          borderRadius: BorderRadius.circular(9),
                          boxShadow: context.skin.float
                              ? null
                              : [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: .06),
                                    blurRadius: 4,
                                    offset: const Offset(0, 1),
                                  ),
                                ],
                        ),
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _promptTab = 0),
                        child: Center(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                context.l10n.positiveLabel,
                                maxLines: 1,
                                softWrap: false,
                                style: context.texts.labelLarge!.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: posFg,
                                ),
                              ),
                              _PromptTokenPill(
                                controller: _positive,
                                leadingGap: 5,
                                color: posFg.withValues(alpha: .82),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _promptTab = 1),
                        child: Center(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                context.l10n.negativeLabel,
                                maxLines: 1,
                                softWrap: false,
                                style: context.texts.labelLarge!.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: negFg,
                                ),
                              ),
                              _PromptTokenPill(
                                controller: _negative,
                                hideWhenEmpty: true,
                                leadingGap: 5,
                                color: negFg.withValues(alpha: .82),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        IndexedStack(
          index: _promptTab,
          children: [
            TextField(
              controller: _positive,
              readOnly: _locked,
              maxLines: 8,
              minLines: 5,
              style: mono(context, size: 12.5).copyWith(height: 1.6),
              decoration: _fieldDeco(
                context.l10n.exampleArtists,
                errored: _validationVisible && !_positiveOk,
              ),
            ),
            TextField(
              controller: _negative,
              readOnly: _locked,
              maxLines: 8,
              minLines: 5,
              style: mono(context, size: 12.5).copyWith(height: 1.6),
              decoration: _fieldDeco(context.l10n.exampleNegative),
            ),
          ],
        ),
      ],
    );
  }

  /// 画风卡里的一行:图标 + 标题 + 右侧数据值 / 按钮。
  Widget _row({
    required IconData icon,
    required String title,
    required Widget trailing,
    VoidCallback? onTap,
  }) {
    final scheme = context.scheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 12, 6),
        child: SizedBox(
          height: 44,
          child: Row(
            children: [
              Icon(
                icon,
                size: 20,
                color: context.skin.float
                    ? scheme.primary
                    : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Text(
                title,
                style: context.texts.bodyMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Align(alignment: Alignment.centerRight, child: trailing),
              ),
            ],
          ),
        ),
      ),
    );
  }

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
        const SizedBox(width: 2),
        Icon(Icons.chevron_right, size: 20, color: scheme.outline),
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
    icon: Icons.memory_outlined,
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
        icon: Icons.tune,
        title: context.l10n.recommendedParams,
        trailing: LayoutBuilder(
          builder: (context, c) {
            final label = context.l10n.importToCreatePage;
            final measureStyle = context.texts.labelLarge!.copyWith(
              fontSize: 14,
              fontWeight: FontWeight.w600,
            );
            final icon =
                measureText(context, label, measureStyle) + 52 <= c.maxWidth;
            return FilledButton.icon(
              onPressed: () => setState(
                () => _recipe = recipeOf(ref.read(generateProvider).params),
              ),
              style: _softBtnStyle(
                scheme,
                height: 40,
                radius: 11,
                padding: EdgeInsets.symmetric(horizontal: icon ? 12 : 10),
                bg: _primarySoftBg(scheme),
                fg: scheme.primary,
                side: BorderSide(color: _primarySoftBorder(scheme)),
              ),
              icon: icon ? const Icon(Icons.download_outlined, size: 16) : null,
              label: Text(label, maxLines: 1, softWrap: false),
            );
          },
        ),
      );
    }
    return _row(
      icon: Icons.tune,
      title: context.l10n.recommendedParams,
      onTap: () => _editSheet((context, changed) => _recipeBody(changed)),
      trailing: _rowValue(recipeBrief(r)),
    );
  }

  Widget _slotView() {
    final scheme = context.scheme;
    final s = _slots[0];
    final generating = _genIndex == 0;
    final decodeW = (140 * MediaQuery.devicePixelRatioOf(context)).round();
    Widget content;
    if (s.bytes != null) {
      content = Image.memory(s.bytes!, fit: BoxFit.cover, cacheWidth: decodeW);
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
              cacheWidth: decodeW,
              errorBuilder: (_, _, _) => _emptySlotIcon(scheme),
            );
    } else {
      content = _emptySlotIcon(scheme);
    }
    return Lifted(
      radius: BorderRadius.circular(12),
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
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
                        WavyLinearProgressIndicator(
                          value: _genProgress!.$1 / _genProgress!.$2,
                          trackColor: Colors.white24,
                          color: scheme.primary,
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
        const SizedBox(height: 4),
        Text(
          context.l10n.tapToUpload,
          style: context.texts.labelSmall!.copyWith(
            color: scheme.outline,
            fontSize: 11,
            fontWeight: FontWeight.w500,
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
    final dangerBg = scheme.error.withValues(
      alpha: scheme.brightness == Brightness.dark ? .16 : .10,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          context.l10n.recommendedParams,
          style: context.texts.titleMedium!.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 12),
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
              child: FilledButton.icon(
                onPressed: () {
                  _recipe = recipeOf(ref.read(generateProvider).params);
                  changed();
                },
                style: _softBtnStyle(scheme, height: 42, radius: 11),
                icon: Icon(
                  Icons.download_outlined,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                label: Text(
                  context.l10n.useCurrent,
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: () {
                  _recipe = null;
                  changed();
                  Navigator.pop(context);
                },
                style: _softBtnStyle(
                  scheme,
                  height: 42,
                  radius: 11,
                  bg: dangerBg,
                  fg: scheme.error,
                ),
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

  /// 编辑态管理动作行(平铺常驻,不藏菜单)。压在页面背景上,浮卡下用白底发丝边。
  Widget _managementRow(ColorScheme scheme) {
    final origin = _edit!.origin;
    final edge = context.skin.edge;
    final pageBtnStyle = _softBtnStyle(
      scheme,
      height: 42,
      radius: 12,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      bg: context.pageControlFill,
      fg: scheme.onSurface,
      side: edge == null ? null : BorderSide(color: edge),
    );
    final deleteBtnStyle = _softBtnStyle(
      scheme,
      height: 42,
      radius: 12,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      bg: scheme.error.withValues(
        alpha: scheme.brightness == Brightness.dark ? .16 : .10,
      ),
      fg: scheme.error,
      side: BorderSide(color: scheme.error.withValues(alpha: .24)),
    );
    final buttons = <Widget>[
      if (origin == TagOrigin.created) ...[
        FilledButton.icon(
          onPressed: _busy ? null : _unpublish,
          style: pageBtnStyle,
          icon: Icon(Icons.undo, size: 17, color: scheme.onSurfaceVariant),
          label: const Text('取消发布'),
        ),
        FilledButton.icon(
          onPressed: _busy ? null : _transfer,
          style: pageBtnStyle,
          icon: Icon(
            Icons.manage_accounts_outlined,
            size: 17,
            color: scheme.onSurfaceVariant,
          ),
          label: const Text('转让'),
        ),
      ],
      if (origin == TagOrigin.favorited)
        FilledButton.icon(
          onPressed: _busy ? null : _saveAsCopy,
          style: pageBtnStyle,
          icon: Icon(
            Icons.file_copy_outlined,
            size: 17,
            color: scheme.onSurfaceVariant,
          ),
          label: const Text('另存为本地副本'),
        ),
      FilledButton.icon(
        onPressed: _busy ? null : _delete,
        style: deleteBtnStyle,
        icon: const Icon(Icons.delete_outline, size: 17),
        label: Text(context.l10n.delete),
      ),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 12, 2, 4),
      child: Wrap(spacing: 10, runSpacing: 8, children: buttons),
    );
  }

  // ---- Footer ----

  Widget _secondaryBtn(
    ColorScheme scheme, {
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    required bool showIcon,
  }) => FilledButton.icon(
    onPressed: _busy ? null : onPressed,
    style: _softBtnStyle(
      scheme,
      height: 52,
      radius: 15,
      fontSize: 15,
      fontWeight: FontWeight.w700,
      padding: EdgeInsets.symmetric(horizontal: showIcon ? 12 : 8),
    ),
    icon: showIcon
        ? Icon(icon, size: 17, color: scheme.onSurfaceVariant)
        : null,
    label: Text(label, maxLines: 1, softWrap: false),
  );

  /// 主按钮:必填未齐时切换为柔和禁用色但仍可点(触发校验描红),忙时真禁用。
  Widget _primaryBtn(
    ColorScheme scheme, {
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    required bool showIcon,
  }) {
    final bg = _canSave ? scheme.primary : _disabledBg(scheme);
    final fg = _canSave ? scheme.onPrimary : _disabledFg(scheme);
    return FilledButton.icon(
      onPressed: _busy ? null : onPressed,
      style: FilledButton.styleFrom(
        elevation: 0,
        shadowColor: Colors.transparent,
        minimumSize: const Size(0, 52),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.symmetric(horizontal: showIcon ? 12 : 8),
        backgroundColor: bg,
        foregroundColor: fg,
        disabledBackgroundColor: _disabledBg(scheme),
        disabledForegroundColor: _disabledFg(scheme),
        textStyle: context.texts.labelLarge!.copyWith(
          fontSize: 15,
          fontWeight: FontWeight.w700,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
      ),
      icon: !showIcon
          ? null
          : _busy
          ? SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2, color: fg),
            )
          : Icon(icon, size: 17),
      label: Text(label, maxLines: 1, softWrap: false),
    );
  }

  Widget _footer(ColorScheme scheme) {
    final origin = _edit?.origin;
    final ({IconData icon, String label, VoidCallback onPressed})? secondary;
    final ({IconData icon, String label, VoidCallback onPressed}) primary;

    if (!_isEdit) {
      if (_def.hasPublic) {
        secondary = (
          icon: Icons.save_outlined,
          label: context.l10n.saveLocal,
          onPressed: _saveLocal,
        );
        primary = (
          icon: Icons.public,
          label: context.l10n.saveAndPublish,
          onPressed: _publish,
        );
      } else {
        secondary = null;
        primary = (
          icon: Icons.save_outlined,
          label: context.l10n.save,
          onPressed: _saveLocal,
        );
      }
    } else if (origin == TagOrigin.created) {
      secondary = (
        icon: Icons.file_copy_outlined,
        label: '存为本地副本',
        onPressed: _saveAsCopy,
      );
      primary = (
        icon: Icons.cloud_sync_outlined,
        label: '保存并同步',
        onPressed: _syncPublic,
      );
    } else if (_def.hasPublic && origin == TagOrigin.local) {
      secondary = (
        icon: Icons.save_outlined,
        label: context.l10n.saveChanges,
        onPressed: _saveLocal,
      );
      primary = (
        icon: Icons.public,
        label: context.l10n.saveAndPublish,
        onPressed: _publish,
      );
    } else {
      secondary = null;
      primary = (
        icon: Icons.save_outlined,
        label: _locked ? context.l10n.saveTagChanges : context.l10n.saveChanges,
        onPressed: _locked ? _saveTagsOnly : _saveLocal,
      );
    }

    return Docked(
      child: Material(
        color: context.raisedFill(scheme.surfaceContainer),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
            child: LayoutBuilder(
              builder: (context, c) {
                final measureStyle = context.texts.labelLarge!.copyWith(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                );
                if (secondary == null) {
                  return SizedBox(
                    width: double.infinity,
                    child: _primaryBtn(
                      scheme,
                      icon: primary.icon,
                      label: primary.label,
                      onPressed: primary.onPressed,
                      showIcon: true,
                    ),
                  );
                }
                final cellW = (c.maxWidth - 10) / 2;
                final showIcons = [secondary.label, primary.label].every(
                  (t) => measureText(context, t, measureStyle) + 54 <= cellW,
                );
                return Row(
                  children: [
                    Expanded(
                      child: _secondaryBtn(
                        scheme,
                        icon: secondary.icon,
                        label: secondary.label,
                        onPressed: secondary.onPressed,
                        showIcon: showIcons,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _primaryBtn(
                        scheme,
                        icon: primary.icon,
                        label: primary.label,
                        onPressed: primary.onPressed,
                        showIcon: showIcons,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// chip 选择器:已选柔和主色微底 chip(点 × 移除)+ 一颗凹槽底「+ [addLabel]」chip。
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
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 30,
                            minHeight: 30,
                          ),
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
    IconData? leading,
    IconData? trailing,
    VoidCallback? onTap,
  }) {
    final dark = scheme.brightness == Brightness.dark;
    final bg = filled
        ? scheme.primary.withValues(alpha: dark ? .16 : .10)
        : context.skin.float && dark
        ? Color.alphaBlend(
            scheme.onSurface.withValues(alpha: .08),
            scheme.surfaceContainerLow,
          )
        : scheme.surfaceContainerHigh;
    final fg = filled ? scheme.primary : scheme.onSurfaceVariant;
    final borderColor = filled
        ? scheme.primary.withValues(alpha: dark ? .34 : .26)
        : null;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(17),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: borderColor == null
              ? null
              : BoxDecoration(
                  borderRadius: BorderRadius.circular(17),
                  border: Border.all(color: borderColor),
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
                  fontWeight: FontWeight.w600,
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

/// 局部监听文本框内容并防抖计算 token 数，避免每次敲字或移动光标重建整个编辑页。
class _PromptTokenPill extends ConsumerStatefulWidget {
  const _PromptTokenPill({
    required this.controller,
    this.hideWhenEmpty = false,
    this.leadingGap = 0,
    this.color,
  });

  final TextEditingController controller;
  final bool hideWhenEmpty;
  final double leadingGap;
  final Color? color;

  @override
  ConsumerState<_PromptTokenPill> createState() => _PromptTokenPillState();
}

class _PromptTokenPillState extends ConsumerState<_PromptTokenPill> {
  Timer? _debounce;
  late String _text = widget.controller.text;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(_PromptTokenPill old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_onChanged);
      _debounce?.cancel();
      _text = widget.controller.text;
      widget.controller.addListener(_onChanged);
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    widget.controller.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    final next = widget.controller.text;
    if (next == _text) return;
    _debounce?.cancel();
    if (next.trim().isEmpty || _text.trim().isEmpty) {
      setState(() => _text = next);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 200), () {
      if (mounted && _text != widget.controller.text) {
        setState(() => _text = widget.controller.text);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final trimmed = _text.trim();
    if (widget.hideWhenEmpty && trimmed.isEmpty) {
      return const SizedBox.shrink();
    }
    final tok = ref.watch(naiTokenizerProvider).value;
    final n = trimmed.isEmpty ? 0 : totalPromptTokens(tok, main: _text);
    final scheme = context.scheme;
    final text = Text(
      '$n',
      maxLines: 1,
      softWrap: false,
      style: mono(
        context,
        size: 11.5,
        color: widget.color ?? scheme.onSurfaceVariant,
      ),
    );
    if (widget.leadingGap <= 0) return text;
    return Padding(
      padding: EdgeInsets.only(left: widget.leadingGap),
      child: text,
    );
  }
}

/// 创作页的一条可导入提示词(主提示词分区或角色提示词)。
class _CreatePromptItem {
  const _CreatePromptItem({
    required this.id,
    required this.label,
    required this.positive,
    required this.negative,
    required this.enabled,
    required this.isCharacter,
    this.isArtistSection = false,
    this.isMainSection = false,
  });

  final String id;
  final String label;
  final String positive;
  final String negative;
  final bool enabled;
  final bool isCharacter;
  final bool isArtistSection;
  final bool isMainSection;
}

/// 「导入创作页」提示词多选面板:列出所有非空提示词分区与角色提示词,
/// 支持单选或多选后按列表顺序自动合并正负向。
class _CreatePromptImportSheet extends StatefulWidget {
  const _CreatePromptImportSheet({required this.items, required this.cat});

  final List<_CreatePromptItem> items;
  final TagCategory cat;

  @override
  State<_CreatePromptImportSheet> createState() =>
      _CreatePromptImportSheetState();
}

class _CreatePromptImportSheetState extends State<_CreatePromptImportSheet> {
  late final Set<String> _selected = _defaultSelection();

  Set<String> _defaultSelection() {
    final items = widget.items;
    if (items.isEmpty) return {};
    if (items.length == 1) return {items.first.id};
    if (widget.cat == TagCategory.character) {
      final firstChar = items
          .where((e) => e.isCharacter && e.enabled)
          .firstOrNull;
      if (firstChar != null) return {firstChar.id};
    } else if (widget.cat == TagCategory.artist) {
      final artistSecs = [
        for (final e in items)
          if (e.isArtistSection && e.enabled) e.id,
      ];
      if (artistSecs.isNotEmpty) return artistSecs.toSet();
    }
    final mainOn = items.where((e) => e.isMainSection && e.enabled).firstOrNull;
    if (mainOn != null) return {mainOn.id};
    final firstOn = items.where((e) => e.enabled).firstOrNull;
    return {(firstOn ?? items.first).id};
  }

  void _toggle(String id) => setState(
    () => _selected.contains(id) ? _selected.remove(id) : _selected.add(id),
  );

  void _toggleAll() {
    setState(() {
      if (_selected.length == widget.items.length) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(widget.items.map((e) => e.id));
      }
    });
  }

  void _confirm() {
    final picked = [
      for (final it in widget.items)
        if (_selected.contains(it.id)) it,
    ];
    Navigator.pop(context, picked);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final dark = scheme.brightness == Brightness.dark;
    final sections = [
      for (final it in widget.items)
        if (!it.isCharacter) it,
    ];
    final chars = [
      for (final it in widget.items)
        if (it.isCharacter) it,
    ];
    final allSelected = _selected.length == widget.items.length;
    final softBg = context.skin.float && dark
        ? Color.alphaBlend(
            scheme.onSurface.withValues(alpha: .08),
            scheme.surfaceContainerLow,
          )
        : scheme.surfaceContainerHigh;
    final btnTextStyle = context.texts.labelLarge!.copyWith(
      fontSize: 15,
      fontWeight: FontWeight.w700,
    );

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .82,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 10, 6),
              child: Row(
                children: [
                  Icon(
                    Icons.download_outlined,
                    size: 20,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l.importToCreatePage,
                      style: context.texts.titleMedium!.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (widget.items.length > 1)
                    TextButton(
                      onPressed: _toggleAll,
                      child: Text(allSelected ? l.deselectAll : l.selectAll),
                    ),
                ],
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                children: [
                  if (sections.isNotEmpty) ...[
                    _groupLabel(context, Icons.subject, l.prompt),
                    for (var i = 0; i < sections.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _itemTile(context, sections[i], softBg),
                    ],
                  ],
                  if (sections.isNotEmpty && chars.isNotEmpty)
                    const SizedBox(height: 14),
                  if (chars.isNotEmpty) ...[
                    _groupLabel(
                      context,
                      Icons.person_outline,
                      l.characterPrompts,
                    ),
                    for (var i = 0; i < chars.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _itemTile(context, chars[i], softBg),
                    ],
                  ],
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed: () => Navigator.pop(context),
                      style: FilledButton.styleFrom(
                        elevation: 0,
                        shadowColor: Colors.transparent,
                        minimumSize: const Size(0, 48),
                        backgroundColor: softBg,
                        foregroundColor: scheme.onSurface,
                        textStyle: btnTextStyle,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: Text(l.cancel, maxLines: 1, softWrap: false),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: _selected.isEmpty ? null : _confirm,
                      style: FilledButton.styleFrom(
                        elevation: 0,
                        shadowColor: Colors.transparent,
                        minimumSize: const Size(0, 48),
                        textStyle: btnTextStyle,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: Text(
                        _selected.length > 1
                            ? '${l.importLabel} (${_selected.length})'
                            : l.importLabel,
                        maxLines: 1,
                        softWrap: false,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _groupLabel(BuildContext context, IconData icon, String title) {
    final scheme = context.scheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 2, 2, 8),
      child: Row(
        children: [
          Icon(icon, size: 15, color: scheme.onSurfaceVariant),
          const SizedBox(width: 6),
          Text(
            title,
            style: context.texts.labelMedium!.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _itemTile(BuildContext context, _CreatePromptItem item, Color softBg) {
    final scheme = context.scheme;
    final dark = scheme.brightness == Brightness.dark;
    final on = _selected.contains(item.id);
    final preview = item.positive.isNotEmpty ? item.positive : item.negative;
    final bg = on ? scheme.primary.withValues(alpha: dark ? .16 : .10) : softBg;
    final borderColor = on
        ? scheme.primary.withValues(alpha: dark ? .40 : .32)
        : context.skin.float && dark && context.skin.edge != null
        ? context.skin.edge!.withValues(alpha: .5)
        : Colors.transparent;

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _toggle(item.id),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: AnimatedContainer(
                  duration: Motion.fast,
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: on ? scheme.primary : Colors.transparent,
                    border: on
                        ? null
                        : Border.all(color: scheme.outline, width: 1.5),
                  ),
                  child: on
                      ? Icon(Icons.check, size: 13, color: scheme.onPrimary)
                      : null,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            item.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.texts.bodyMedium!.copyWith(
                              fontWeight: FontWeight.w700,
                              color: item.enabled
                                  ? scheme.onSurface
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        if (!item.enabled) ...[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.power_settings_new,
                            size: 14,
                            color: scheme.outline,
                          ),
                        ],
                        if (item.negative.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerLow.withValues(
                                alpha: .85,
                              ),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              context.l10n.negativeLabel,
                              style: context.texts.labelSmall!.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      preview,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: mono(
                        context,
                        size: 12,
                        weight: FontWeight.w500,
                        color: scheme.onSurfaceVariant,
                      ).copyWith(height: 1.4),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
