import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/ui/app_modals.dart';
import '../../core/store/ui_prefs.dart';

import '../../core/platform/platform_support.dart';
import '../../core/store/gen_settings.dart';
import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../gallery/save_settings.dart';
import '../generate/gen_modules.dart';
import 'widgets/settings_ui.dart';
import '../../l10n/l10n.dart';
import '../../core/ui/expressive/button_group.dart';

class GenSettingsPage extends ConsumerWidget {
  const GenSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(genSettingsProvider).value ?? const GenSettings();
    void patch(GenSettings Function(GenSettings) change) =>
        ref.read(genSettingsProvider.notifier).patch(change);

    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.genSettings)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
        children: [
          SettingsCard(
            children: [
              if (supportsGenerationProgressNotifications)
                SwitchListTile(
                  value: s.genNotify,
                  onChanged: (v) => patch((x) => x.copyWith(genNotify: v)),
                  title: Text(
                    context.l10n.genNotify,
                    style: context.texts.bodyMedium!.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  contentPadding: const EdgeInsets.fromLTRB(16, 2, 10, 2),
                )
              else if (isIOSPlatform)
                ListTile(
                  leading: const Icon(Icons.phone_iphone_outlined),
                  title: Text(
                    '生成期间请保持应用在前台',
                    style: context.texts.bodyMedium!.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: const Text('iOS 首版切换到其他应用后，系统可能暂停生成连接。'),
                  contentPadding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
                ),
              SwitchListTile(
                value: s.streamGen,
                onChanged: (v) => patch((x) => x.copyWith(streamGen: v)),
                title: Text(
                  context.l10n.streamingGen,
                  style: context.texts.bodyMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                contentPadding: const EdgeInsets.fromLTRB(16, 2, 10, 2),
              ),
              SwitchListTile(
                value: s.straightAlpha,
                onChanged: (v) => patch((x) => x.copyWith(straightAlpha: v)),
                title: Text(
                  context.l10n.straightAlpha,
                  style: context.texts.bodyMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                contentPadding: const EdgeInsets.fromLTRB(16, 2, 10, 2),
              ),
              SwitchListTile(
                value: s.retryOn429,
                onChanged: (v) => patch((x) => x.copyWith(retryOn429: v)),
                title: Text(
                  context.l10n.autoRetry,
                  style: context.texts.bodyMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                contentPadding: const EdgeInsets.fromLTRB(16, 2, 10, 2),
              ),
              if (s.retryOn429) ...[
                _ValueRow(
                  label: context.l10n.retryDelay,
                  value: s.retryDelaySecs > 0
                      ? context.l10n.secondsN(s.retryDelaySecs)
                      : context.l10n.immediately,
                  dialogTitle: context.l10n.retryDelay,
                  unit: context.l10n.unitSeconds,
                  current: s.retryDelaySecs,
                  zeroLabel: context.l10n.immediately,
                  min: 0,
                  max: 600,
                  onChanged: (v) => patch((x) => x.copyWith(retryDelaySecs: v)),
                ),
                _ValueRow(
                  label: context.l10n.retryCount,
                  value: context.l10n.timesN(s.retryCount),
                  dialogTitle: context.l10n.retryCount,
                  unit: context.l10n.unitTimes,
                  current: s.retryCount,
                  min: 1,
                  max: 99,
                  onChanged: (v) => patch((x) => x.copyWith(retryCount: v)),
                ),
              ],
            ],
          ),
          const SizedBox(height: 16),
          SettingsLabel(context.l10n.keepImageFormat),
          SettingsCard(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                child: SizedBox(
                  width: double.infinity,
                  child: ButtonGroup<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('PNG')),
                      ButtonSegment(value: true, label: Text('WebP')),
                    ],
                    selected: {s.keepWebp},
                    onSelectionChanged: (v) =>
                        patch((x) => x.copyWith(keepWebp: v.first)),
                    showSelectedIcon: false,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const _ModulesSection(),
          const SizedBox(height: 16),
          const SettingsLabel('提示词卡按钮'),
          _ButtonsCard([
            (
              icon: Icons.grid_view,
              title: context.l10n.inspirationLibrary,
              get: (p) => p.cardLibrary,
              set: (p, v) => p.copyWith(cardLibrary: v),
            ),
            (
              icon: Icons.push_pin_outlined,
              title: '固定词库',
              get: (p) => p.cardFixedTags,
              set: (p, v) => p.copyWith(cardFixedTags: v),
            ),
            (
              icon: Icons.space_bar_outlined,
              title: '下划线替换为空格',
              get: (p) => p.cardUnderscore,
              set: (p, v) => p.copyWith(cardUnderscore: v),
            ),
            (
              icon: Icons.add,
              title: context.l10n.addSection,
              get: (p) => p.cardAddSection,
              set: (p, v) => p.copyWith(cardAddSection: v),
            ),
          ]),
          const SizedBox(height: 16),
          const SettingsLabel('创作页吸底栏'),
          _ButtonsCard([
            (
              icon: Icons.input,
              title: context.l10n.importImage,
              get: (p) => p.barImport,
              set: (p, v) => p.copyWith(barImport: v),
            ),
            (
              icon: Icons.autorenew,
              title: context.l10n.loopGenerate,
              get: (p) => p.barLoop,
              set: (p, v) => p.copyWith(barLoop: v),
            ),
            (
              icon: Icons.queue_play_next_outlined,
              title: '加入生成队列',
              get: (p) => p.barQueue,
              set: (p, v) => p.copyWith(barQueue: v),
            ),
          ]),
          const SizedBox(height: 16),
          const SettingsLabel('灵感'),
          const _InspirationCard(),
          const SizedBox(height: 16),
          SettingsLabel(context.l10n.galleryDefaultSave),
          const _SaveDefaultsCard(),
        ],
      ),
    );
  }
}

/// 创作页功能模块:开关控制显隐,长按拖动调顺序(与主页卡片即时同步)。
///
/// 三个父类**共用一张卡**,顶上切换 —— 原先三组各一张标签 + 一张卡平铺,
/// 十行开关加三个标题占掉大半页,而模块本就归属唯一父类:改 Anima 的排布
/// 时看着 NAI 那四行,除了让页面变长没有任何用。
///
/// 开了几个记在标题右侧,不然收起另外两组之后,「我是不是在别处关过什么」
/// 这件事就没处看了。
class _ModulesSection extends ConsumerStatefulWidget {
  const _ModulesSection();

  @override
  ConsumerState<_ModulesSection> createState() => _ModulesSectionState();
}

class _ModulesSectionState extends ConsumerState<_ModulesSection> {
  late GenProvider _tab = GenProvider.values.firstWhere(
    (e) => e.name == ref.read(uiPrefsProvider).genSettingsTab,
    orElse: () => GenProvider.nai,
  );

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(genModulesProvider).value ?? const GenModuleSettings();
    final order = s.orderOf(_tab);
    final on = order.where(s.isEnabled).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
          child: Row(
            children: [
              Text(
                context.l10n.createPageModules,
                style: context.texts.labelMedium!.copyWith(
                  color: context.scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const Spacer(),
              Text(
                context.l10n.modulesOn(on, order.length),
                style: context.texts.labelMedium!.copyWith(
                  color: context.scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        ButtonGroup<GenProvider>(
          showSelectedIcon: false,
          segments: [
            for (final p in GenProvider.values)
              ButtonSegment(value: p, label: Text(providerLabel(p))),
          ],
          selected: {_tab},
          onSelectionChanged: (v) {
            ref
                .read(uiPrefsProvider.notifier)
                .patch((p) => p.copyWith(genSettingsTab: v.first.name));
            setState(() => _tab = v.first);
          },
        ),
        const SizedBox(height: 8),
        _ModulesCard(_tab),
      ],
    );
  }
}

class _ModulesCard extends ConsumerWidget {
  const _ModulesCard(this.provider);

  final GenProvider provider;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(genModulesProvider).value ?? const GenModuleSettings();
    final notifier = ref.read(genModulesProvider.notifier);
    final scheme = context.scheme;
    // 管理页列该组全部模块(型号能力门槛只影响主页显隐,偏好在此常驻可调)
    final order = s.orderOf(provider);

    return SettingsCard(
      children: [
        ReorderableListView(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          proxyDecorator: (child, index, animation) => Material(
            color: context.raisedFill(scheme.surfaceContainerHigh),
            borderRadius: BorderRadius.circular(12),
            elevation: 3,
            child: child,
          ),
          onReorderItem: (from, to) {
            notifier.patch((x) {
              final next = [...x.orderOf(provider)];
              next.insert(to, next.removeAt(from));
              return x.copyWith(order: {...x.order, provider: next});
            });
          },
          children: [
            for (var i = 0; i < order.length; i++)
              _ModuleRow(
                key: ValueKey(order[i]),
                index: i,
                module: order[i],
                enabled: s.isEnabled(order[i]),
                onChanged: (m, v) => notifier.patch(
                  (x) => x.copyWith(enabled: {...x.enabled, m: v}),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// 单个模块行:抓手 + 图标 + 名称 + 开关;按住抓手即拖,整行长按也可拖。
class _ModuleRow extends StatelessWidget {
  const _ModuleRow({
    super.key,
    required this.index,
    required this.module,
    required this.enabled,
    required this.onChanged,
  });

  final int index;
  final GenModule module;
  final bool enabled;
  final void Function(GenModule, bool) onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final def = genModuleDef(module);
    return ReorderableDelayedDragStartListener(
      index: index,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 4, 10, 4),
        child: Row(
          children: [
            ReorderableDragStartListener(
              index: index,
              child: SizedBox(
                width: 30,
                height: 40,
                child: Icon(
                  Icons.drag_indicator,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              def.icon,
              size: 20,
              color: enabled ? scheme.onSurfaceVariant : scheme.outline,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                genModuleLabel(context.l10n, def),
                style: context.texts.bodyMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                  color: enabled ? null : scheme.outline,
                ),
              ),
            ),
            Switch(value: enabled, onChanged: (v) => onChanged(module, v)),
          ],
        ),
      ),
    );
  }
}

/// 创作页上一排按钮的显隐开关(提示词卡头、吸底栏)。图标与按钮本身一致,一眼对上。
typedef _ButtonToggle = ({
  IconData icon,
  String title,
  bool Function(UiPrefs) get,
  UiPrefs Function(UiPrefs, bool) set,
});

class _ButtonsCard extends ConsumerWidget {
  const _ButtonsCard(this.items);

  final List<_ButtonToggle> items;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = ref.watch(uiPrefsProvider);
    return SettingsCard(
      children: [
        for (final it in items)
          SwitchListTile(
            value: it.get(p),
            onChanged: (v) => ref
                .read(uiPrefsProvider.notifier)
                .patch((x) => it.set(x, v)),
            secondary: Icon(it.icon, size: 20),
            title: Text(
              it.title,
              style: context.texts.bodyMedium!.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            contentPadding: const EdgeInsets.fromLTRB(16, 2, 10, 2),
          ),
      ],
    );
  }
}

/// 灵感页写进主提示词的方式:追加(默认)/ 清除并添加。
class _InspirationCard extends ConsumerWidget {
  const _InspirationCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(uiPrefsProvider.select((p) => p.inspirationReplace));
    return SettingsCard(
      children: [
        SwitchListTile(
          value: on,
          onChanged: (v) => ref
              .read(uiPrefsProvider.notifier)
              .patch((x) => x.copyWith(inspirationReplace: v)),
          title: Text(
            '清除并添加',
            style: context.texts.bodyMedium!.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          subtitle: const Text('加入主提示词前先清空正向提示词和分区;关掉则追加在后面'),
          contentPadding: const EdgeInsets.fromLTRB(16, 2, 10, 2),
        ),
      ],
    );
  }
}

/// 图库的默认保存方式(与长按保存的保存面板共用同一份设置)。
class _SaveDefaultsCard extends ConsumerWidget {
  const _SaveDefaultsCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(saveSettingsProvider).value ?? const SaveSettings();
    void patch(SaveSettings Function(SaveSettings) change) =>
        ref.read(saveSettingsProvider.notifier).patch(change);

    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ButtonGroup<SaveFormat>(
                segments: [
                  ButtonSegment(
                    value: SaveFormat.png,
                    label: Text(context.l10n.pngLossless),
                  ),
                  ButtonSegment(
                    value: SaveFormat.jpg,
                    label: Text(context.l10n.jpgLossy),
                  ),
                ],
                selected: {s.format},
                onSelectionChanged: (v) =>
                    patch((x) => x.copyWith(format: v.first)),
                showSelectedIcon: false,
              ),
              if (s.format == SaveFormat.png) ...[
                const SizedBox(height: 8),
                ButtonGroup<SaveMeta>(
                  segments: [
                    ButtonSegment(
                      value: SaveMeta.original,
                      label: Text(context.l10n.rawMetadata),
                    ),
                    ButtonSegment(
                      value: SaveMeta.clean,
                      label: Text(context.l10n.clearMeta),
                    ),
                    ButtonSegment(
                      value: SaveMeta.custom,
                      label: Text(context.l10n.sizeCustom),
                    ),
                  ],
                  selected: {s.meta},
                  onSelectionChanged: (v) =>
                      patch((x) => x.copyWith(meta: v.first)),
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (s.format == SaveFormat.jpg)
          _ValueRow(
            label: context.l10n.compressQuality,
            value: '${(s.quality * 100).round()}',
            dialogTitle: context.l10n.compressQualityDialog,
            unit: '',
            current: (s.quality * 100).round(),
            min: 10,
            max: 100,
            onChanged: (v) => patch((x) => x.copyWith(quality: v / 100)),
          ),
        if (s.format == SaveFormat.png && s.meta == SaveMeta.custom)
          _PromptRow(
            prompt: s.customPrompt,
            onChanged: (v) => patch((x) => x.copyWith(customPrompt: v)),
          ),
      ],
    );
  }
}

/// 自定义提示词行:点按弹多行输入。
class _PromptRow extends StatelessWidget {
  const _PromptRow({required this.prompt, required this.onChanged});

  final String prompt;
  final ValueChanged<String> onChanged;

  Future<void> _edit(BuildContext context) async {
    final ctl = TextEditingController(text: prompt);
    final result = await showAppDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(context.l10n.customPrompt),
        content: TextField(
          controller: ctl,
          autofocus: true,
          minLines: 2,
          maxLines: 6,
          decoration: InputDecoration(hintText: context.l10n.customPromptHint),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctl.text),
            child: Text(context.l10n.ok),
          ),
        ],
      ),
    );
    if (result != null) onChanged(result.trim());
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final excerpt = prompt.trim().replaceAll('\n', ' ');
    return InkWell(
      onTap: () => _edit(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          children: [
            Text(
              context.l10n.customPrompt,
              style: context.texts.bodyMedium!.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                excerpt.isEmpty ? context.l10n.notSet : excerpt,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.texts.bodySmall!.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 5),
            Icon(Icons.edit_outlined, size: 15, color: scheme.outline),
          ],
        ),
      ),
    );
  }
}

/// 数值设置行:点按弹输入框;[zeroLabel] 非空时提供「0 = 该档」快捷键。
class _ValueRow extends StatelessWidget {
  const _ValueRow({
    required this.label,
    required this.value,
    required this.dialogTitle,
    required this.unit,
    required this.current,
    required this.min,
    required this.max,
    required this.onChanged,
    this.zeroLabel,
  });

  final String label;
  final String value;
  final String dialogTitle;
  final String unit;
  final int current;
  final int min;
  final int max;
  final String? zeroLabel;
  final ValueChanged<int> onChanged;

  Future<void> _edit(BuildContext context) async {
    final ctl = TextEditingController(text: current > 0 ? '$current' : '');
    final result = await showAppDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(dialogTitle),
        content: TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(suffixText: unit),
          onSubmitted: (v) =>
              Navigator.of(ctx).pop(int.tryParse(v.trim()) ?? min),
        ),
        actions: [
          if (zeroLabel != null)
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(0),
              child: Text(zeroLabel!),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(ctx).pop(int.tryParse(ctl.text.trim()) ?? min),
            child: Text(context.l10n.ok),
          ),
        ],
      ),
    );
    if (result != null) onChanged(result.clamp(min, max));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return InkWell(
      onTap: () => _edit(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: context.texts.bodyMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              value,
              style: mono(context, size: 13, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(width: 5),
            Icon(Icons.edit_outlined, size: 15, color: scheme.outline),
          ],
        ),
      ),
    );
  }
}
