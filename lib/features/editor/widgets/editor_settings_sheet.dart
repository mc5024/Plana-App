import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/net/backend_http.dart';
import '../../../core/ui/app_modals.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/setting_row.dart';
import '../../../core/util/haptics.dart';
import '../data/danbooru_search.dart';
import '../editor_settings.dart';
import '../prompt_blacklist.dart';
import '../../../l10n/l10n.dart';
import '../../../core/ui/expressive/button_group.dart';

/// 编辑器设置弹层:行为开关 + 档位选择 + 加减调节,改动即时生效并持久化。
/// 按模块分组;子项跟随所属功能开关置灰(补全关了实体/逗号无意义)。
class EditorSettingsSheet extends ConsumerWidget {
  const EditorSettingsSheet({super.key});

  /// 正文之上那一坨固定高度:顶栏 72(返回行 54 + token 进度条 18)
  /// + 正文区自己的上内边距 8。
  static const _kChromeH = 80.0;

  /// 弹层上方要露出的正文行数 × 默认行高(字号 16 × 行高 2.0)。
  static const _kPeek = 2 * 32.0;

  /// 弹层封顶高度:**不顶满**,上面留出顶栏和两行正文。
  ///
  /// 字号、注音翻译、权重高亮这几项改的就是「正文长什么样」,把正文遮死了
  /// 只能关掉看一眼、再开、再调 —— 露两行就能边调边看。
  ///
  /// 按绝对高度扣而不是按屏高取百分比:要留的是「顶栏 + 两行字」这个**固定**
  /// 的量,屏幕越高百分比越不准。两头夹一下防极端屏幕。
  ///
  /// ⚠ 状态栏高度**不能**读 `MediaQuery.viewPaddingOf(context)`:
  /// ModalBottomSheetRoute 内部做过 `removePadding(removeTop: true)`,
  /// 弹层里读到的顶部安全区恒为 0 —— 少扣一整个状态栏,正文就只剩半行(踩过)。
  /// 直接问 View 拿原始 insets。
  static double _maxHeight(BuildContext context) {
    final h = MediaQuery.sizeOf(context).height;
    final top = MediaQueryData.fromView(View.of(context)).padding.top;
    return (h - top - _kChromeH - _kPeek).clamp(h * .5, h * .85);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final s = ref.watch(editorSettingsProvider).value ?? const EditorSettings();
    final notifier = ref.read(editorSettingsProvider.notifier);
    final ds =
        ref.watch(danbooruSearchConfigProvider).value ??
        const DanbooruSearchConfig();

    return Material(
      color: scheme.surfaceContainer,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: _maxHeight(context)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 抓手与标题栏留在滚动区**外面**:整片都塞进 SingleChildScrollView
            // 的话,下拉手势全被滚动条吃掉,弹层自带的下拉关闭永远轮不到。
            // 右侧再给一个 ✕ 兜底。
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: scheme.outline.withValues(alpha: .5),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 8, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.l10n.editorSettings,
                      style: context.texts.titleMedium!.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: context.l10n.close,
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.only(
                  bottom: MediaQuery.viewPaddingOf(context).bottom + 10,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    settingSection(context, context.l10n.settingDisplay),
                    SettingRow(
                      icon: Icons.translate,
                      title: context.l10n.showTranslations,
                      desc: context.l10n.showTranslationsDesc,
                      value: s.showTranslation,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(showTranslation: v)),
                    ),
                    SettingRow(
                      icon: Icons.format_color_fill,
                      title: context.l10n.weightHighlight,
                      desc: context.l10n.weightHighlightDesc,
                      value: s.showWeightWash,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(showWeightWash: v)),
                    ),
                    SettingStepperRow(
                      icon: Icons.format_size,
                      title: context.l10n.textFontSize,
                      desc: context.l10n.textFontSizeDesc,
                      value: s.fontSize,
                      min: EditorSettings.fontSizeMin,
                      max: EditorSettings.fontSizeMax,
                      step: EditorSettings.fontSizeStep,
                      format: (v) => v.toStringAsFixed(0),
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(fontSize: v)),
                    ),
                    SettingStepperRow(
                      icon: Icons.label_outline,
                      title: context.l10n.chipFontSize,
                      desc: context.l10n.chipFontSizeDesc,
                      value: s.chipFontSize,
                      min: EditorSettings.fontSizeMin,
                      max: EditorSettings.fontSizeMax,
                      step: EditorSettings.fontSizeStep,
                      format: (v) => v.toStringAsFixed(0),
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(chipFontSize: v)),
                    ),
                    settingSection(context, context.l10n.settingCompletion),
                    SettingRow(
                      icon: Icons.manage_search,
                      title: context.l10n.enableCompletion,
                      desc: context.l10n.enableCompletionDesc,
                      value: s.enableCompletion,
                      onChanged: (v) => notifier.patch(
                        (c) => c.copyWith(enableCompletion: v),
                      ),
                    ),
                    SettingRow(
                      icon: Icons.category_outlined,
                      title: context.l10n.entitySuggestions,
                      desc: context.l10n.entitySuggestionsDesc,
                      value: s.entitySuggest,
                      enabled: s.enableCompletion,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(entitySuggest: v)),
                    ),
                    SettingRow(
                      icon: Icons.travel_explore,
                      title: '在线语义联想',
                      desc:
                          '打中文时再问 DanbooruSearch，回来后并进本地词库的结果；'
                          '断网或限流时只用本地',
                      value: s.onlineTagSearch,
                      enabled: s.enableCompletion,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(onlineTagSearch: v)),
                    ),
                    SettingStepperRow(
                      icon: Icons.timer_outlined,
                      title: '停手多久再上网',
                      desc:
                          '本地词库的结果 0.25 秒就出；在线的要停手这么久、'
                          '输入法也选完字才问。越久越省额度',
                      value: s.onlineTagDelay,
                      min: EditorSettings.onlineTagDelayMin,
                      max: EditorSettings.onlineTagDelayMax,
                      step: EditorSettings.onlineTagDelayTick,
                      format: (v) => '${v.toStringAsFixed(1)} 秒',
                      enabled: s.enableCompletion && s.onlineTagSearch,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(onlineTagDelay: v)),
                    ),
                    _ActionRow(
                      icon: Icons.key_outlined,
                      title: 'DanbooruSearch Key',
                      desc: _dsDesc(ds),
                      enabled: s.enableCompletion && s.onlineTagSearch,
                      onTap: () => _editDanbooruSearch(context, ref, ds),
                    ),
                    _DsCheckRow(
                      config: ds,
                      enabled: s.enableCompletion && s.onlineTagSearch,
                    ),
                    SettingRow(
                      icon: Icons.auto_fix_high,
                      title: context.l10n.autoComma,
                      desc: context.l10n.autoCommaDesc,
                      value: s.autoComma,
                      enabled: s.enableCompletion,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(autoComma: v)),
                    ),
                    settingSection(context, context.l10n.settingTagBar),
                    SettingRow(
                      icon: Icons.sell_outlined,
                      title: context.l10n.enableTagPanel,
                      desc: context.l10n.enableTagPanelDesc,
                      value: s.enableTagPanel,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(enableTagPanel: v)),
                    ),
                    SettingRow(
                      icon: Icons.density_small,
                      title: context.l10n.compactTagBar,
                      desc: context.l10n.compactTagBarDesc,
                      value: s.compactTagPanel,
                      enabled: s.enableTagPanel,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(compactTagPanel: v)),
                    ),
                    SettingStepperRow(
                      icon: Icons.exposure,
                      title: context.l10n.weightStep,
                      desc: context.l10n.weightStepDesc,
                      value: s.weightStep,
                      min: EditorSettings.weightStepMin,
                      max: EditorSettings.weightStepMax,
                      step: EditorSettings.weightStepTick,
                      format: _fmtStep,
                      enabled: s.enableTagPanel,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(weightStep: v)),
                    ),
                    settingSection(context, '过滤'),
                    _ChoiceRow<PromptBlacklistMode>(
                      icon: Icons.rule_rounded,
                      title: '黑名单处理',
                      desc: s.promptBlacklistMode == PromptBlacklistMode.remove
                          ? '命中后立即删除完整标签'
                          : '保留并标红，可在编辑器中一键删除',
                      options: const [
                        (PromptBlacklistMode.remove, '自动删'),
                        (PromptBlacklistMode.highlight, '标红'),
                      ],
                      optWidth: 58,
                      value: s.promptBlacklistMode,
                      onChanged: (v) => notifier.patch(
                        (c) => c.copyWith(promptBlacklistMode: v),
                      ),
                    ),
                    _ActionRow(
                      icon: Icons.block_outlined,
                      title: '提示词黑名单',
                      desc: s.promptBlacklist.isEmpty
                          ? '未设置；支持完整标签与 /.../ 正则'
                          : '已设置 ${s.promptBlacklist.length} 条规则；空格与下划线等价',
                      onTap: () => _editPromptBlacklist(
                        context,
                        notifier,
                        s.promptBlacklist,
                      ),
                    ),
                    settingSection(context, 'SD 转换'),
                    SettingRow(
                      icon: Icons.swap_horiz,
                      title: '检测 SD 格式',
                      desc:
                          r'出现 (tag:1.2)、\(…\)、<lora:…>、BREAK 时，'
                          '提示一键转为 NAI 写法',
                      value: s.sdConvertBar,
                      onChanged: (v) =>
                          notifier.patch((c) => c.copyWith(sdConvertBar: v)),
                    ),
                    SettingRow(
                      icon: Icons.wrap_text,
                      title: '换行也触发转换',
                      desc: r'换行与 \n、\r\n 等转义也算待转换，转换时改成逗号分隔',
                      value: s.sdConvertNewlines,
                      enabled: s.sdConvertBar,
                      onChanged: (v) => notifier.patch(
                        (c) => c.copyWith(sdConvertNewlines: v),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Key 那一行的说明:填没填、还剩多少、最近一次没问成是为什么。
  static String _dsDesc(DanbooruSearchConfig ds) {
    final why = switch (DanbooruSearchApi.lastProblem) {
      DanbooruSearchProblem.keyRejected => '；Key 被拒，检查 Key 与 Client',
      DanbooruSearchProblem.quota => '；今日额度已用完，北京时间零点恢复',
      _ => '',
    };
    // 对方报的余额是扣完那一刻的快照;换过 Key 的话那份余额不是这把的
    final q = DanbooruSearchApi.lastQuota;
    final left = q != null && q.keyed == ds.hasKey && why.isEmpty
        ? '，今日还剩 ${q.remaining} 点'
        : '';
    return ds.hasKey
        ? '已填，用自己的额度$left$why'
        : '可不填，默认用公共试用池（全网共享额度$left）$why';
  }

  Future<void> _editDanbooruSearch(
    BuildContext context,
    WidgetRef ref,
    DanbooruSearchConfig current,
  ) async {
    final saved = await showAppDialog<DanbooruSearchConfig>(
      context: context,
      useRootNavigator: true,
      builder: (_) => _DsKeyDialog(current: current),
    );
    if (saved == null) return;
    await ref.read(danbooruSearchConfigProvider.notifier).set(saved);
  }

  Future<void> _editPromptBlacklist(
    BuildContext context,
    EditorSettingsNotifier notifier,
    List<String> current,
  ) async {
    final controller = TextEditingController(
      text: promptBlacklistText(current),
    );
    final raw = await showAppDialog<String>(
      context: context,
      useRootNavigator: true,
      builder: (ctx) => AlertDialog(
        title: const Text('提示词黑名单'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '每行一条，也可用逗号分隔。普通词按完整标签匹配，'
                '忽略大小写，空格与下划线视为相同。/penis/ '
                '这种写法为正则；正则命中子串后仍处理逗号之间的整枚标签。',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autofocus: true,
                minLines: 5,
                maxLines: 9,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                decoration: const InputDecoration(
                  hintText: '例如：\nhuge penis\n/penis/\nwatermark',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (raw == null) return;
    await notifier.patch(
      (settings) =>
          settings.copyWith(promptBlacklist: parsePromptBlacklistText(raw)),
    );
  }
}

/// 权重步进读数:两位小数去掉尾随的零(0.10 → 0.1,0.05 原样)。
/// 一列读数里只有它拖着个空转的小数位会很扎眼。
String _fmtStep(double v) {
  var t = v.toStringAsFixed(2);
  if (t.contains('.')) {
    t = t.replaceFirst(RegExp(r'0+$'), '');
    if (t.endsWith('.')) t = t.substring(0, t.length - 1);
  }
  return t;
}

/// 无开关的设置入口:点整行进入编辑页/对话框。
class _ChoiceRow<T> extends StatelessWidget {
  const _ChoiceRow({
    required this.icon,
    required this.title,
    required this.desc,
    required this.options,
    required this.value,
    required this.onChanged,
    this.enabled = true,
    this.optWidth = 48,
  });

  final IconData icon;
  final String title;
  final String desc;
  final List<(T, String)> options;
  final T value;
  final bool enabled;
  final ValueChanged<T> onChanged;
  final double optWidth;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return AnimatedOpacity(
      duration: Motion.fast,
      opacity: enabled ? 1 : .42,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 10, 16, 10),
        child: Row(
          children: [
            Icon(icon, size: 20, color: scheme.primary),
            const SizedBox(width: 14),
            Expanded(child: SettingRowTexts(title: title, desc: desc)),
            const SizedBox(width: 8),
            IgnorePointer(
              ignoring: !enabled,
              child: ButtonGroup<T>(
                segments: [
                  for (final option in options)
                    ButtonSegment<T>(
                      value: option.$1,
                      label: SizedBox(
                        width: optWidth,
                        child: Text(option.$2, textAlign: TextAlign.center),
                      ),
                    ),
                ],
                selected: {value},
                onSelectionChanged: (values) => onChanged(values.first),
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionRow extends StatelessWidget {
  const _ActionRow({
    required this.icon,
    required this.title,
    required this.desc,
    required this.onTap,
    this.enabled = true,
    this.trailing,
  });

  final IconData icon;
  final String title;
  final String desc;
  final VoidCallback onTap;

  /// 行尾换成别的(默认是 ›)。
  final Widget? trailing;

  /// 跟着所属开关置灰(同 [SettingRow.enabled])。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final row = InkWell(
      onTap: enabled
          ? () {
              Haptics.selection();
              onTap();
            }
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 10, 14, 10),
        child: Row(
          children: [
            Icon(icon, size: 20, color: context.scheme.primary),
            const SizedBox(width: 14),
            Expanded(
              child: SettingRowTexts(title: title, desc: desc),
            ),
            const SizedBox(width: 8),
            trailing ??
                Icon(Icons.chevron_right, color: context.scheme.outline),
          ],
        ),
      ),
    );
    return AnimatedOpacity(
      duration: Motion.fast,
      opacity: enabled ? 1 : .42,
      child: row,
    );
  }
}

/// 「测试连接」:真问 DanbooruSearch 一次,把结果(多快、几条、还剩几点,或者
/// 为什么没连上)写在这一行的说明里。不然开着在线联想也不知道到底连没连上。
class _DsCheckRow extends StatefulWidget {
  const _DsCheckRow({required this.config, required this.enabled});

  final DanbooruSearchConfig config;
  final bool enabled;

  @override
  State<_DsCheckRow> createState() => _DsCheckRowState();
}

class _DsCheckRowState extends State<_DsCheckRow> {
  bool _running = false;
  DanbooruSearchCheck? _last;

  @override
  void didUpdateWidget(_DsCheckRow old) {
    super.didUpdateWidget(old);
    // 换了 Key,上一把的结果就不作数了
    if (old.config != widget.config) _last = null;
  }

  Future<void> _run() async {
    if (_running) return;
    setState(() => _running = true);
    final client = backendHttpClient();
    try {
      final r = await DanbooruSearchApi(widget.config, client).check();
      if (!mounted) return;
      setState(() => _last = r);
    } finally {
      client.close();
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final last = _last;
    final Widget tail;
    if (_running) {
      tail = const SizedBox.square(
        key: ValueKey('run'),
        dimension: 18,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else if (last == null) {
      tail = Icon(
        Icons.chevron_right,
        key: const ValueKey('idle'),
        color: scheme.outline,
      );
    } else {
      tail = Icon(
        last.ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
        key: ValueKey(last.ok),
        size: 20,
        color: last.ok ? scheme.primary : scheme.error,
      );
    }
    return _ActionRow(
      icon: Icons.network_check_rounded,
      title: '测试连接',
      desc: _running
          ? '正在问「银发」…'
          : last?.summary ?? '真问一次「银发」，看连没连上、还剩多少额度（花 3 点）',
      enabled: widget.enabled,
      onTap: _run,
      trailing: SizedBox.square(
        dimension: 24,
        child: Center(
          child: AnimatedSwitcher(
            duration: Motion.reduced(context) ? Duration.zero : Motion.fast,
            switchInCurve: Motion.emphasized,
            transitionBuilder: (child, a) => FadeTransition(
              opacity: a,
              child: ScaleTransition(
                scale: Tween(begin: .6, end: 1.0).animate(a),
                child: child,
              ),
            ),
            child: tail,
          ),
        ),
      ),
    );
  }
}

/// DanbooruSearch Key 编辑框。输入框归它自己管:弹窗收起的动画里还在画输入框,
/// 在调用方 `await` 回来就释放控制器的话,调试版会报「用了已释放的控制器」。
class _DsKeyDialog extends StatefulWidget {
  const _DsKeyDialog({required this.current});

  final DanbooruSearchConfig current;

  @override
  State<_DsKeyDialog> createState() => _DsKeyDialogState();
}

class _DsKeyDialogState extends State<_DsKeyDialog> {
  late final _key = TextEditingController(text: widget.current.apiKey);
  late final _client = TextEditingController(text: widget.current.client);

  @override
  void dispose() {
    _key.dispose();
    _client.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('DanbooruSearch Key'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '不填也能用：走对方的公共试用池，全网无 Key 调用每天共用 '
              '15000 点，搜一次 3 点，忙时排在持 Key 请求后面。\n'
              '自己申请一把（Hugging Face 账号登录，个人默认 3000 点/日）'
              '更稳。Client 要和申请时登记的一字不差。',
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                icon: const Icon(Icons.open_in_new, size: 16),
                label: const Text('去申请'),
                onPressed: () => launchUrl(
                  Uri.parse(kDanbooruSearchApplyUrl),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            ),
            TextField(
              controller: _key,
              autocorrect: false,
              enableSuggestions: false,
              obscureText: true,
              decoration: const InputDecoration(
                isDense: true,
                labelText: 'API Key',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _client,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                isDense: true,
                labelText: 'Client',
                hintText: kDanbooruSearchDefaultClient,
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (widget.current.hasKey)
          TextButton(
            onPressed: () =>
                Navigator.of(context).pop(const DanbooruSearchConfig()),
            child: const Text('清除'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            DanbooruSearchConfig(
              apiKey: _key.text.trim(),
              client: _client.text.trim(),
            ),
          ),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
