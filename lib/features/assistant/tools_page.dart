/// 工具页:一个工具一张卡,卡头是工具开关,附带的选项收在卡头下一块浅底里
/// (工具关着时淡显、点不动)。卡片与「我的」里的设置页同源([SettingsCard])。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_theme.dart';
import '../../core/ui/fade_rise.dart';
import '../../core/util/haptics.dart';
import '../../l10n/l10n.dart';
import '../profile/widgets/settings_ui.dart';
import 'domain/agent_scope.dart';
import 'tools/agent_tool.dart';
import 'tools/tool_registry.dart';
import 'tools/tool_settings.dart';
import 'tools/web_search.dart';

class AssistantToolsPage extends ConsumerWidget {
  const AssistantToolsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(toolSettingsProvider).value;
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.assistantTools)),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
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

/// 「AI 能改什么」:一项一个开关,关掉的 AI 只看不改。
class _ScopeCard extends ConsumerWidget {
  const _ScopeCard({required this.settings});

  final ToolSettings settings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = ref.read(toolSettingsProvider.notifier);
    final l = context.l10n;
    final rows = <(AgentField, String, String?)>[
      (AgentField.positive, l.agentScopePositive, null),
      (AgentField.negative, l.agentScopeNegative, null),
      (AgentField.characters, l.agentScopeCharacters, null),
      (AgentField.size, l.agentScopeSize, l.agentScopeSizeNote),
      (AgentField.batch, l.agentScopeBatch, l.agentScopeBatchNote),
    ];
    final scheme = context.scheme;
    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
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
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Material(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(12),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (final (f, title, note) in rows)
                  _SubRow(
                    title: title,
                    note: note,
                    value: settings.fieldOn(f),
                    enabled: true,
                    onChanged: (v) => n.setField(f, v),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 网络搜索卡里的搜索源:选哪家,要密钥 / 实例地址的再展开一格填。
class _WebSearchSettings extends ConsumerStatefulWidget {
  const _WebSearchSettings({required this.enabled});

  final bool enabled;

  @override
  ConsumerState<_WebSearchSettings> createState() => _WebSearchSettingsState();
}

class _WebSearchSettingsState extends ConsumerState<_WebSearchSettings> {
  final _key = TextEditingController();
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
    _key.dispose();
    _base.dispose();
    super.dispose();
  }

  WebSearchConfig get _cfg =>
      ref.read(webSearchConfigProvider).value ?? const WebSearchConfig();

  /// 打字时不每个字都写一次加密存储:停手半秒再存。
  void _later() {
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 500), _flush);
  }

  void _flush() {
    if (!_loaded) return;
    final c = _cfg;
    final next = c.copyWith(
      apiKey: _key.text.trim(),
      baseUrl: _base.text.trim(),
    );
    if (next.apiKey == c.apiKey && next.baseUrl == c.baseUrl) return;
    ref.read(webSearchConfigProvider.notifier).set(next);
  }

  @override
  Widget build(BuildContext context) {
    final cfg = ref.watch(webSearchConfigProvider).value;
    if (cfg != null && !_loaded) {
      _loaded = true;
      _key.text = cfg.apiKey;
      _base.text = cfg.baseUrl;
    }
    final c = cfg ?? const WebSearchConfig();
    final l = context.l10n;
    final scheme = context.scheme;
    final provider = c.provider;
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
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final p in WebSearchProvider.values)
                  ChoiceChip(
                    label: Text(p.label),
                    selected: p == provider,
                    onSelected: (_) {
                      Haptics.selection();
                      _flush();
                      ref
                          .read(webSearchConfigProvider.notifier)
                          .set(_cfg.copyWith(provider: p));
                    },
                  ),
              ],
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topLeft,
              child: AnimatedSwitcher(
                duration: Motion.medium,
                switchInCurve: Motion.emphasized,
                transitionBuilder: FadeRise.transition(dy: .15),
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.topLeft,
                  children: [...previous, ?current],
                ),
                child: KeyedSubtree(
                  key: ValueKey(provider),
                  child: Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: provider.needsKey
                        ? TextField(
                            controller: _key,
                            obscureText: true,
                            autocorrect: false,
                            enableSuggestions: false,
                            onChanged: (_) => _later(),
                            onEditingComplete: _flush,
                            decoration: InputDecoration(
                              labelText: l.webSearchKey,
                              isDense: true,
                              border: const OutlineInputBorder(),
                            ),
                          )
                        : provider.needsBase
                        ? TextField(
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
                          )
                        : Text(
                            l.webSearchFreeNote,
                            style: context.texts.labelSmall!.copyWith(
                              color: scheme.outline,
                            ),
                          ),
                  ),
                ),
              ),
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topLeft,
              child: c.usable
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        l.webSearchNotReady,
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.error,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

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
