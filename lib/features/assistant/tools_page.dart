/// 工具页:一个工具一张卡,卡头是工具开关,附带的选项收在卡头下一块浅底里
/// (工具关着时淡显、点不动)。卡片与「我的」里的设置页同源([SettingsCard])。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/theme/app_theme.dart';
import '../../core/ui/fade_rise.dart';
import '../../core/util/haptics.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/l10n.dart';
import '../profile/widgets/settings_ui.dart';
import 'domain/agent_scope.dart';
import 'tools/agent_tool.dart';
import 'tools/tool_registry.dart';
import 'tools/tool_settings.dart';
import 'tools/web_search.dart';
import '../../core/ui/expressive/loading_indicator.dart';

class AssistantToolsPage extends ConsumerWidget {
  const AssistantToolsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(toolSettingsProvider).value;
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.assistantTools)),
      body: s == null
          ? const CenteredLoading()
          : ListView(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _ScopeCard(settings: s),
                ),
                for (final t in kAgentTools)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _ToolCard(tool: t, settings: s),
                  ),
              ],
            ),
    );
  }
}

class _ToolCard extends ConsumerWidget {
  const _ToolCard({required this.tool, required this.settings});

  final AgentTool tool;
  final ToolSettings settings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = ref.read(toolSettingsProvider.notifier);
    final t = tool;
    final on = settings.toolOn(t.name);
    return _CardShell(
      header: _ToolRow(
        icon: t.icon,
        title: t.label,
        value: on,
        onChanged: (v) => n.setTool(t.name, v),
      ),
      enabled: on,
      options: [
        for (final o in t.options)
          _SubRow(
            title: o.label,
            note: o.desc,
            value: settings.optionOn(t.name, o.id),
            enabled: on,
            onChanged: (v) => n.setOption(t.name, o.id, v),
          ),
        if (t.name == 'web_search') _WebSearchSettings(enabled: on),
      ],
    );
  }
}

/// 「AI 能看、能改什么」:提示词三样一项三档(可改 / 只看 / 隐藏),尺寸与连出一项一个开关。
class _ScopeCard extends ConsumerWidget {
  const _ScopeCard({required this.settings});

  final ToolSettings settings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = ref.read(toolSettingsProvider.notifier);
    final l = context.l10n;
    final prompts = <(AgentField, String)>[
      (AgentField.positive, l.agentScopePositive),
      (AgentField.negative, l.agentScopeNegative),
      (AgentField.characters, l.agentScopeCharacters),
    ];
    final rows = <(AgentField, String, String?)>[
      (AgentField.size, l.agentScopeSize, l.agentScopeSizeNote),
      (AgentField.batch, l.agentScopeBatch, l.agentScopeBatchNote),
    ];
    final scheme = context.scheme;
    return _CardShell(
      enabled: true,
      header: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
        child: Row(
          children: [
            Icon(Icons.tune, size: 20, color: scheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l.agentScopeTitle,
                    style: context.texts.bodyLarge!.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    l.agentScopeNote,
                    style: context.texts.labelSmall!.copyWith(
                      color: scheme.outline,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      options: [
        for (final (f, title) in prompts)
          _AccessRow(
            title: title,
            value: settings.access(f),
            onChanged: (a) => n.setAccess(f, a),
          ),
        for (final (f, title, note) in rows)
          _SubRow(
            title: title,
            note: note,
            value: settings.fieldOn(f),
            enabled: true,
            onChanged: (v) => n.setField(f, v),
          ),
      ],
    );
  }
}

/// 提示词一项:左边名字(选了只看 / 隐藏时下面补一句这一档意味着什么),右边三档。
class _AccessRow extends StatelessWidget {
  const _AccessRow({
    required this.title,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final FieldAccess value;
  final ValueChanged<FieldAccess> onChanged;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final scheme = context.scheme;
    final note = switch (value) {
      FieldAccess.edit => null,
      FieldAccess.view => l.agentAccessViewNote,
      FieldAccess.hidden => l.agentAccessHiddenNote,
    };
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: _optionMinHeight),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: context.texts.bodyMedium!.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  // 换档:旧的那句先淡走,新的浮上来,行高跟着弹簧收放
                  AnimatedSize(
                    duration: Motion.reduced(context)
                        ? Duration.zero
                        : Motion.medium,
                    curve: Motion.emphasized,
                    alignment: Alignment.topLeft,
                    child: AnimatedSwitcher(
                      duration: Motion.medium,
                      reverseDuration: Motion.quick,
                      switchInCurve: const Interval(
                        .3,
                        1,
                        curve: Motion.emphasized,
                      ),
                      transitionBuilder: FadeRise.transition(dy: .3),
                      layoutBuilder: (current, previous) => Stack(
                        alignment: Alignment.topLeft,
                        children: [...previous, ?current],
                      ),
                      child: note == null
                          ? const SizedBox(key: ValueKey('none'), width: 0)
                          : Padding(
                              key: ValueKey(value),
                              padding: const EdgeInsets.only(top: 1),
                              child: Text(
                                note,
                                style: context.texts.labelSmall!.copyWith(
                                  color: scheme.outline,
                                ),
                              ),
                            ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            _AccessSegments(value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

/// 三档分段:凹槽底、实心主色的滑块,换档时滑块以弹簧滑过去,文字颜色跟着渐变。
/// 「减弱动态效果」开着时滑块不滑,直接落到新的一格(颜色照旧渐变)。
class _AccessSegments extends StatelessWidget {
  const _AccessSegments({required this.value, required this.onChanged});

  final FieldAccess value;
  final ValueChanged<FieldAccess> onChanged;

  static const _h = 32.0;
  static const _segW = 48.0;
  static const _inset = 2.0;

  void _pick(FieldAccess a) {
    if (a == value) return;
    Haptics.selection();
    onChanged(a);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final scheme = context.scheme;
    final labels = {
      FieldAccess.edit: l.agentAccessEdit,
      FieldAccess.view: l.agentAccessView,
      FieldAccess.hidden: l.agentAccessHidden,
    };
    final i = FieldAccess.values.indexOf(value);
    return Semantics(
      container: true,
      child: Container(
        height: _h,
        width: _segW * FieldAccess.values.length + _inset * 2,
        padding: const EdgeInsets.all(_inset),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(_h / 2),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            AnimatedAlign(
              duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
              curve: Motion.snappy,
              alignment: Alignment(
                -1 + 2 * i / (FieldAccess.values.length - 1),
                0,
              ),
              child: Container(
                width: _segW,
                height: _h - _inset * 2,
                decoration: BoxDecoration(
                  color: scheme.primary,
                  borderRadius: BorderRadius.circular((_h - _inset * 2) / 2),
                ),
              ),
            ),
            Row(
              children: [
                for (final a in FieldAccess.values)
                  Expanded(
                    child: Semantics(
                      button: true,
                      selected: a == value,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _pick(a),
                        child: Center(
                          child: AnimatedDefaultTextStyle(
                            duration: Motion.fast,
                            curve: Motion.standard,
                            style: context.texts.labelMedium!.copyWith(
                              color: a == value
                                  ? scheme.onPrimary
                                  : scheme.onSurfaceVariant,
                              fontWeight: a == value
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                            child: Text(labels[a]!, maxLines: 1),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 网络搜索卡里的搜索源:按「免密钥 / 自带 Key / 自建」分三组挑一家,下面跟着这家的
/// 一句介绍和要填的那一格。每家的 Key 各存各的,换来换去不丢。
class _WebSearchSettings extends ConsumerStatefulWidget {
  const _WebSearchSettings({required this.enabled});

  final bool enabled;

  @override
  ConsumerState<_WebSearchSettings> createState() => _WebSearchSettingsState();
}

class _WebSearchSettingsState extends ConsumerState<_WebSearchSettings> {
  /// 每家一格 Key:切走时旧的那格还在淡出,不能和新的共用一个。
  final _keys = <WebSearchProvider, TextEditingController>{};
  final _base = TextEditingController();
  Timer? _save;
  var _loaded = false;

  @override
  void deactivate() {
    // 离开页面前把还没存的那几个字存掉(dispose 里已经不能碰 ref)
    _save?.cancel();
    _flush();
    super.deactivate();
  }

  @override
  void dispose() {
    _save?.cancel();
    for (final c in _keys.values) {
      c.dispose();
    }
    _base.dispose();
    super.dispose();
  }

  WebSearchConfig get _cfg =>
      ref.read(webSearchConfigProvider).value ?? const WebSearchConfig();

  TextEditingController _keyOf(WebSearchProvider p) =>
      _keys.putIfAbsent(p, () => TextEditingController(text: _cfg.keyOf(p)));

  /// 打字时不每个字都写一次加密存储:停手半秒再存。
  void _later() {
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 500), _flush);
  }

  void _flush() {
    if (!_loaded) return;
    final c = _cfg;
    final next = WebSearchConfig(
      provider: c.provider,
      keys: {
        ...c.keys,
        for (final MapEntry(:key, :value) in _keys.entries)
          key: value.text.trim(),
      },
      baseUrl: _base.text.trim(),
    );
    final same =
        next.baseUrl == c.baseUrl &&
        WebSearchProvider.values.every((p) => next.keyOf(p) == c.keyOf(p));
    if (same) return;
    ref.read(webSearchConfigProvider.notifier).set(next);
  }

  void _pick(WebSearchProvider p) {
    Haptics.selection();
    _save?.cancel();
    _flush();
    ref.read(webSearchConfigProvider.notifier).set(_cfg.copyWith(provider: p));
  }

  @override
  Widget build(BuildContext context) {
    final cfg = ref.watch(webSearchConfigProvider).value;
    if (cfg != null && !_loaded) {
      _loaded = true;
      _base.text = cfg.baseUrl;
    }
    final c = cfg ?? const WebSearchConfig();
    final l = context.l10n;
    final scheme = context.scheme;
    final provider = c.provider;
    final caption = context.texts.labelSmall!.copyWith(color: scheme.outline);

    Widget group(String title, WebSearchKind kind) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: caption),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final p in WebSearchProvider.values)
                if (p.kind == kind)
                  // 不用勾:勾会把这一颗撑宽、整排重新折行。选中的和提问卡的选项一个样子
                  ChoiceChip(
                    label: Text(p.label),
                    selected: p == provider,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    selectedColor: scheme.primaryContainer,
                    side: BorderSide(
                      color: p == provider
                          ? scheme.primary.withValues(alpha: .5)
                          : scheme.outlineVariant,
                    ),
                    labelStyle: TextStyle(
                      color: p == provider ? scheme.onPrimaryContainer : null,
                      fontWeight: p == provider
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                    onSelected: (_) => _pick(p),
                  ),
            ],
          ),
        ],
      ),
    );

    final field = switch (provider.kind) {
      WebSearchKind.key => TextField(
        controller: _keyOf(provider),
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (_) => _later(),
        onEditingComplete: _flush,
        decoration: InputDecoration(
          labelText: '${provider.label} ${l.webSearchKey}',
          isDense: true,
          border: const OutlineInputBorder(),
        ),
      ),
      WebSearchKind.selfHosted => TextField(
        controller: _base,
        autocorrect: false,
        keyboardType: TextInputType.url,
        onChanged: (_) => _later(),
        onEditingComplete: _flush,
        decoration: InputDecoration(
          labelText: l.webSearchBase,
          hintText: 'https://searx.example.org',
          isDense: true,
          border: const OutlineInputBorder(),
        ),
      ),
      WebSearchKind.free => null,
    };

    return IgnorePointer(
      ignoring: !widget.enabled,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l.webSearchSource,
              style: context.texts.bodyMedium!.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            group(l.webSearchGroupFree, WebSearchKind.free),
            group(l.webSearchGroupKey, WebSearchKind.key),
            group(l.webSearchGroupSelf, WebSearchKind.selfHosted),
            // 换一家:旧的介绍和输入框先淡走,新的浮上来,高度跟着弹簧收放
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topLeft,
              child: AnimatedSwitcher(
                duration: Motion.medium,
                reverseDuration: Motion.quick,
                switchInCurve: const Interval(.3, 1, curve: Motion.emphasized),
                transitionBuilder: FadeRise.transition(dy: .15),
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.topLeft,
                  children: [...previous, ?current],
                ),
                child: Padding(
                  key: ValueKey(provider),
                  padding: const EdgeInsets.only(top: 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _about(l, provider),
                        style: context.texts.bodySmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      if (field != null) ...[const SizedBox(height: 10), field],
                      if (provider.signup case final url?)
                        Align(
                          alignment: Alignment.centerRight,
                          child: TextButton.icon(
                            onPressed: () => launchUrl(
                              Uri.parse(url),
                              mode: LaunchMode.externalApplication,
                            ),
                            icon: const Icon(Icons.open_in_new, size: 14),
                            label: Text(l.webSearchGetKey),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, 30),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              visualDensity: VisualDensity.compact,
                              textStyle: context.texts.labelMedium,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            // 没配好时红字提醒,配好了就是一行灰字说明退路;两句之间交叉淡入
            Padding(
              padding: EdgeInsets.only(top: provider.signup == null ? 8 : 2),
              child: AnimatedSwitcher(
                duration: Motion.medium,
                reverseDuration: Motion.quick,
                // 旧的那句先淡走,新的再浮上来,两行字不叠在一起
                switchInCurve: const Interval(.3, 1, curve: Motion.emphasized),
                switchOutCurve: Curves.easeIn,
                transitionBuilder: FadeRise.transition(dy: .2),
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.topLeft,
                  children: [...previous, ?current],
                ),
                child: Text(
                  c.usable ? l.webSearchFallback : l.webSearchNotReady,
                  key: ValueKey(c.usable),
                  style: c.usable
                      ? caption
                      : caption.copyWith(color: scheme.error),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _about(AppLocalizations l, WebSearchProvider p) => switch (p) {
  WebSearchProvider.duckduckgo => l.webSearchFreeNote,
  WebSearchProvider.wikipedia => l.webSearchAboutWikipedia,
  WebSearchProvider.brave => l.webSearchAboutBrave,
  WebSearchProvider.tavily => l.webSearchAboutTavily,
  WebSearchProvider.exa => l.webSearchAboutExa,
  WebSearchProvider.serper => l.webSearchAboutSerper,
  WebSearchProvider.serpapi => l.webSearchAboutSerpapi,
  WebSearchProvider.jina => l.webSearchAboutJina,
  WebSearchProvider.perplexity => l.webSearchAboutPerplexity,
  WebSearchProvider.bocha => l.webSearchAboutBocha,
  WebSearchProvider.zhipu => l.webSearchAboutZhipu,
  WebSearchProvider.searxng => l.webSearchAboutSearxng,
};

/// 一张工具卡:卡头 + 卡头下一块浅底装着的选项。没有选项就只有卡头。
class _CardShell extends StatelessWidget {
  const _CardShell({
    required this.header,
    required this.enabled,
    this.options = const [],
  });

  final Widget header;
  final bool enabled;
  final List<Widget> options;

  @override
  Widget build(BuildContext context) {
    return SettingsCard(
      children: [
        Column(
          children: [
            header,
            if (options.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: AnimatedOpacity(
                  duration: Motion.fast,
                  opacity: enabled ? 1 : .42,
                  child: Material(
                    color: context.scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(12),
                    clipBehavior: Clip.antiAlias,
                    child: Column(children: options),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// 卡头:工具图标 + 名字 + 开关,整行可点。
class _ToolRow extends StatelessWidget {
  const _ToolRow({
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final bool value;
  final ValueChanged<bool> onChanged;

  void _flip(bool v) {
    Haptics.selection();
    onChanged(v);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return InkWell(
      onTap: () => _flip(!value),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 10, 6),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color: value ? scheme.primary : scheme.outline,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                style: context.texts.bodyLarge!.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Switch(value: value, onChanged: _flip),
          ],
        ),
      ),
    );
  }
}

/// 浅底里一行开关的最低高度。
const _optionMinHeight = 52.0;

/// 浅底里的一行开关,[note] 是标题下的一行小字。
class _SubRow extends StatelessWidget {
  const _SubRow({
    required this.title,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.note,
  });

  final String title;
  final String? note;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  void _flip(bool v) {
    Haptics.selection();
    onChanged(v);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return InkWell(
      onTap: enabled ? () => _flip(!value) : null,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: _optionMinHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 4, 2),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: context.texts.bodyMedium!.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (note != null) ...[
                      const SizedBox(height: 1),
                      Text(
                        note!,
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.outline,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Switch(value: value, onChanged: enabled ? _flip : null),
            ],
          ),
        ),
      ),
    );
  }
}
