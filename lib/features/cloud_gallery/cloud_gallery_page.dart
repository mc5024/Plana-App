import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/store/storage_stats.dart' show fmtBytes;
import '../../core/theme/app_theme.dart';
import '../../core/ui/app_modals.dart';
import '../../core/util/haptics.dart';
import '../generate/widgets/common.dart' show confirmDialog, hintSnack;
import '../profile/widgets/settings_ui.dart';
import 'cloud_gallery_config.dart';
import 'cloud_gallery_engine.dart';
import 'cloud_gallery_state.dart';

/// 云端图库:作品原图存进自己的 Cloudflare R2(或其他 S3 兼容存储)桶,
/// 本机清空、换机后图库照样显示云端的作品。机制见 cloud_gallery_engine.dart。
class CloudGalleryPage extends ConsumerStatefulWidget {
  const CloudGalleryPage({super.key});

  @override
  ConsumerState<CloudGalleryPage> createState() => _CloudGalleryPageState();
}

class _CloudGalleryPageState extends ConsumerState<CloudGalleryPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(cloudGalleryProvider.notifier).refreshUsage();
    });
  }

  CloudGalleryNotifier get _n => ref.read(cloudGalleryProvider.notifier);

  Future<void> _syncNow({bool restoreAll = false}) async {
    final report = await _n.sync(restoreAll: restoreAll);
    if (!mounted) return;
    final error = ref.read(cloudGalleryProvider).error;
    if (error != null) {
      hintSnack(context, error, icon: Icons.error_outline);
      return;
    }
    if (report == null) return;
    hintSnack(
      context,
      report.idle ? '已经是最新的了' : cloudGallerySummary(report),
      icon: Icons.check_circle_outline,
    );
  }

  Future<void> _restoreAll() async {
    final ok = await confirmDialog(
      context,
      title: '从云端恢复全部',
      message:
          '把云端有、本机图库里没有的作品全部拉回来，包括因为图库上限被裁掉的。'
          '只拉缩略图和参数，原图点开时再下载。',
      confirmLabel: '恢复',
      danger: false,
    );
    if (ok) await _syncNow(restoreAll: true);
  }

  Future<void> _toggleCloudOnly(bool value) async {
    if (value) {
      final ok = await confirmDialog(
        context,
        title: '只留云端',
        message:
            '已经传到云端、核对无误的原图会从本机移走，本机只留缩略图和参数；'
            '最近看过的原图会在本机缓存 ${fmtBytes(kCloudCacheCapBytes)} 以内，'
            '其余点开时从云端下载。',
        confirmLabel: '打开',
        danger: false,
      );
      if (!ok) return;
    }
    await _n.setCloudOnly(value);
    if (!mounted || value) return;
    final left = _n.remoteOnlyTotal;
    if (left.count == 0) return;
    final ok = await confirmDialog(
      context,
      title: '把原图下载回本机？',
      message:
          '现在有 ${left.count} 张的原图只在云端（约 ${fmtBytes(left.bytes)}）。'
          '下载回来之后本机和云端各有一份；不下载的话点开时会自动下回来。',
      confirmLabel: '全部下载',
      cancelLabel: '先不用',
      danger: false,
    );
    if (ok) await _downloadAll();
  }

  Future<void> _downloadAll() async {
    final n = await _n.downloadAll();
    if (!mounted) return;
    final error = ref.read(cloudGalleryProvider).error;
    hintSnack(
      context,
      error ?? (n == null || n == 0 ? '没有需要下载的原图' : '已下载 $n 张原图到本机'),
      icon: error == null ? Icons.check_circle_outline : Icons.error_outline,
    );
  }

  Future<void> _disconnect() async {
    final left = _n.remoteOnlyTotal;
    final ok = await confirmDialog(
      context,
      title: '断开云端图库',
      message: left.count == 0
          ? '之后不再上传和拉取。云端和本机的图都原样保留，连回同一个桶就接着用。'
          : '有 ${left.count} 张的原图只在云端，断开后这些只能看缩略图，打不开原图；'
                '连回同一个桶就恢复。要留在本机的话先点「全部下载回本机」。',
      confirmLabel: '断开',
    );
    if (ok) await _n.disconnect();
  }

  Future<void> _clearCache() async {
    await _n.clearCache();
    if (!mounted) return;
    hintSnack(context, '已清空原图缓存', icon: Icons.check_circle_outline);
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(cloudGalleryProvider);
    final remoteOnly = s.remoteOnly.length;
    return Scaffold(
      appBar: AppBar(title: const Text('云端图库')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
        children: [
          _StatusCard(
            state: s,
            onConnect: s.running
                ? null
                : () => showCloudGalleryConnectSheet(context),
            onSync: s.running ? null : _syncNow,
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: s.connected
                ? Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: _UsageCard(state: s),
                  )
                : const SizedBox(width: double.infinity),
          ),
          const SizedBox(height: 18),
          const SettingsLabel('同步方式'),
          SettingsCard(
            children: [
              _SwitchRow(
                title: '自动同步',
                subtitle: '出新图、回到应用时自动上传和拉取',
                value: s.settings.auto,
                onChanged: _n.setAuto,
              ),
              _SwitchRow(
                title: '只留云端',
                subtitle: s.settings.cloudOnly
                    ? '原图传上去核对无误后从本机移走，本机只留缩略图、参数和最近看过的原图'
                    : '本机也留一份原图，云端当备份；清空本机后照样从云端恢复',
                value: s.settings.cloudOnly,
                onChanged: s.running ? null : _toggleCloudOnly,
              ),
            ],
          ),
          if (s.connected) ...[
            const SizedBox(height: 18),
            const SettingsLabel('云端'),
            SettingsCard(
              children: [
                SettingsRow(
                  icon: Icons.key_outlined,
                  title: '连接设置',
                  value: s.config!.displayName,
                  onTap: s.running
                      ? null
                      : () => showCloudGalleryConnectSheet(context),
                ),
                SettingsRow(
                  icon: Icons.settings_backup_restore,
                  title: '从云端恢复全部',
                  onTap: s.running ? null : _restoreAll,
                ),
                if (remoteOnly > 0)
                  SettingsRow(
                    icon: Icons.download_outlined,
                    title: '全部下载回本机',
                    value: '$remoteOnly 张',
                    onTap: s.running ? null : _downloadAll,
                  ),
                SettingsRow(
                  icon: Icons.cleaning_services_outlined,
                  title: '清空原图缓存',
                  value: fmtBytes(s.cacheBytes),
                  onTap: s.cacheBytes > 0 ? _clearCache : null,
                ),
                SettingsRow(
                  icon: Icons.link_off,
                  title: '断开',
                  onTap: s.running ? null : _disconnect,
                ),
              ],
            ),
          ],
          const SizedBox(height: 18),
          const _Note(
            '怎么开 R2：Cloudflare 后台 → R2 对象存储 → 创建存储桶；再到「管理 API 令牌」'
            '建一个权限为「对象读和写」的令牌，把账户 ID、Access Key ID 和 Secret Access Key '
            '填进「连接 R2」。Backblaze B2、MinIO、AWS S3 这类 S3 兼容存储填它们的 S3 地址即可。\n'
            '密钥只存在本机钥匙串里，只发给你填的这个存储服务。\n'
            '删除：移进回收站不动云端；在回收站彻底删除（或 30 天到期）会连云端一起删。'
            '图库上限裁掉的和「清空图库」都只动本机，清空后云端的作品会重新出现在图库里。\n'
            '另一台设备连同一个桶，两边的作品会互相出现；同一张图只存一份。',
          ),
        ],
      ),
    );
  }
}

/// 一轮同步的一句话总结。
String cloudGallerySummary(CloudGalleryReport r) => [
  if (r.uploaded > 0) '上传 ${r.uploaded} 张',
  if (r.pulled > 0) '拉回 ${r.pulled} 张',
  if (r.freed > 0) '本机腾出 ${fmtBytes(r.freedBytes)}',
  if (r.vanished > 0) '${r.vanished} 张云端已删除',
].join(' · ');

/// 同步进度的一句话;没在同步时返回 null。
String? cloudGalleryProgressText(CloudGalleryState s) {
  if (!s.running) return null;
  final n = s.total > 0 ? ' ${s.done} / ${s.total}' : '';
  return switch (s.phase) {
    CloudGalleryPhase.checking => '正在检查云端…',
    CloudGalleryPhase.uploading => '正在上传$n',
    CloudGalleryPhase.pulling => '正在从云端拉回$n',
    CloudGalleryPhase.freeing => '正在腾出本机空间$n',
    CloudGalleryPhase.downloading => '正在下载原图$n',
  };
}

double? cloudGalleryProgressValue(CloudGalleryState s) {
  if (!s.running || s.phase == CloudGalleryPhase.checking || s.total <= 0) {
    return null;
  }
  return (s.done / s.total).clamp(0.0, 1.0);
}

String _fmtTime(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(t.hour)}:${two(t.minute)}';
  if (t.year == now.year && t.month == now.month && t.day == now.day) {
    return '今天 $hm';
  }
  return '${t.month}月${t.day}日 $hm';
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({
    required this.state,
    required this.onConnect,
    required this.onSync,
  });

  final CloudGalleryState state;
  final VoidCallback? onConnect;
  final VoidCallback? onSync;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final config = state.config;
    final report = state.lastReport;

    final String title;
    final String detail;
    var detailColor = scheme.onSurfaceVariant;
    if (!state.loaded) {
      title = '正在读取…';
      detail = '';
    } else if (config == null) {
      title = '还没有连接云端';
      detail =
          '填上自己的 Cloudflare R2 存储桶，作品原图会自动传上去；'
          '本机清理之后图库照样显示云端的作品，点开再下载原图。';
    } else if (state.running) {
      title = config.displayName;
      detail = cloudGalleryProgressText(state)!;
    } else if (state.error != null) {
      title = config.displayName;
      detail = state.error!;
      detailColor = scheme.error;
    } else {
      title = config.displayName;
      final last = state.lastSyncAt > 0
          ? '上次同步 ${_fmtTime(state.lastSyncAt)}'
          : '还没同步过';
      final summary = report == null ? '' : cloudGallerySummary(report);
      detail = summary.isEmpty ? last : '$last · $summary';
    }

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                AnimatedSwitcher(
                  duration: Motion.fast,
                  switchInCurve: Motion.emphasized,
                  switchOutCurve: Motion.standard,
                  child: Icon(
                    config != null
                        ? Icons.cloud_done_outlined
                        : Icons.cloud_off_outlined,
                    key: ValueKey(config != null),
                    color: config != null
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.texts.titleSmall!.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            if (detail.isNotEmpty) ...[
              const SizedBox(height: 8),
              AnimatedSwitcher(
                duration: Motion.fast,
                switchInCurve: Motion.standard,
                switchOutCurve: Motion.standard,
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.topLeft,
                  children: [...previous, ?current],
                ),
                child: Text(
                  detail,
                  key: ValueKey(detail.split(' ').first),
                  style: context.texts.bodySmall!.copyWith(color: detailColor),
                ),
              ),
            ],
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              child: state.running
                  ? Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(
                          end: cloudGalleryProgressValue(state) ?? 0,
                        ),
                        duration: Motion.medium,
                        curve: Motion.standard,
                        builder: (context, v, _) => LinearProgressIndicator(
                          value: cloudGalleryProgressValue(state) == null
                              ? null
                              : v,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    )
                  : const SizedBox(width: double.infinity),
            ),
            const SizedBox(height: 14),
            if (state.loaded)
              config != null
                  ? FilledButton.icon(
                      onPressed: onSync,
                      icon: const Icon(Icons.sync),
                      label: const Text('立即同步'),
                    )
                  : FilledButton.icon(
                      onPressed: onConnect,
                      icon: const Icon(Icons.add_link),
                      label: const Text('连接 R2'),
                    ),
          ],
        ),
      ),
    );
  }
}

/// 云端占用:一根条 + 两行数。R2 免费额度 10 GB,条按它画。
class _UsageCard extends StatelessWidget {
  const _UsageCard({required this.state});

  final CloudGalleryState state;

  static const _r2Free = 10 * 1024 * 1024 * 1024;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final usage = state.usage;
    final isR2 = state.config?.isR2 ?? false;
    final ratio = usage == null ? 0.0 : (usage.bytes / _r2Free).clamp(0.0, 1.0);
    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '云端占用',
                          style: context.texts.bodySmall!.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        AnimatedSwitcher(
                          duration: Motion.fast,
                          child: Text(
                            usage == null ? '—' : fmtBytes(usage.bytes),
                            key: ValueKey(usage?.bytes),
                            style: context.texts.headlineSmall!.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (usage != null)
                    Text(
                      '${usage.images} 张作品',
                      style: mono(
                        context,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
              if (isR2) ...[
                const SizedBox(height: 10),
                TweenAnimationBuilder<double>(
                  tween: Tween(end: ratio),
                  duration: Motion.slow,
                  curve: Motion.emphasized,
                  builder: (context, v, _) => LinearProgressIndicator(
                    value: v,
                    minHeight: 6,
                    borderRadius: BorderRadius.circular(3),
                    backgroundColor: scheme.surfaceContainerHighest,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'R2 免费额度 10 GB，下载流量不收费',
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.outline,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Text(
                '只在云端 ${state.remoteOnly.length} 张 · 本机原图缓存 ${fmtBytes(state.cacheBytes)}',
                style: context.texts.labelSmall!.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    return SwitchListTile(
      value: value,
      onChanged: onChanged,
      title: Text(
        title,
        style: context.texts.bodyMedium!.copyWith(fontWeight: FontWeight.w600),
      ),
      subtitle: AnimatedSwitcher(
        duration: Motion.fast,
        layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.topLeft,
          children: [...previous, ?current],
        ),
        child: Text(subtitle, key: ValueKey(subtitle)),
      ),
      contentPadding: const EdgeInsets.fromLTRB(16, 2, 10, 2),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Text(
        text,
        style: context.texts.bodySmall!.copyWith(
          color: context.scheme.onSurfaceVariant,
          height: 1.6,
        ),
      ),
    );
  }
}

/// 连接 / 修改连接参数的面板:填完点「连接」先试连,通过才保存。
Future<void> showCloudGalleryConnectSheet(BuildContext context) =>
    showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const _ConnectSheet(),
    );

class _ConnectSheet extends ConsumerStatefulWidget {
  const _ConnectSheet();

  @override
  ConsumerState<_ConnectSheet> createState() => _ConnectSheetState();
}

class _ConnectSheetState extends ConsumerState<_ConnectSheet> {
  final _endpoint = TextEditingController();
  final _bucket = TextEditingController();
  final _keyId = TextEditingController();
  final _secret = TextEditingController();
  final _prefix = TextEditingController();
  final _region = TextEditingController();
  bool _virtualHosted = false;
  bool _showSecret = false;
  bool _advanced = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final c =
        ref.read(cloudGalleryProvider).config ?? const CloudGalleryConfig();
    _endpoint.text = c.endpoint;
    _bucket.text = c.bucket;
    _keyId.text = c.accessKeyId;
    _secret.text = c.secretAccessKey;
    _prefix.text = c.prefix == kDefaultCloudPrefix ? '' : c.prefix;
    _region.text = c.region == 'auto' ? '' : c.region;
    _virtualHosted = c.virtualHosted;
    _advanced =
        _prefix.text.isNotEmpty || _region.text.isNotEmpty || _virtualHosted;
  }

  @override
  void dispose() {
    for (final c in [_endpoint, _bucket, _keyId, _secret, _prefix, _region]) {
      c.dispose();
    }
    super.dispose();
  }

  CloudGalleryConfig get _draft => CloudGalleryConfig(
    endpoint: _endpoint.text.trim(),
    bucket: _bucket.text.trim(),
    accessKeyId: _keyId.text.trim(),
    secretAccessKey: _secret.text.trim(),
    prefix: _prefix.text.trim().isEmpty ? kDefaultCloudPrefix : _prefix.text,
    region: _region.text.trim().isEmpty ? 'auto' : _region.text.trim(),
    virtualHosted: _virtualHosted,
  );

  /// 输入时就能看出来的问题(地址认不出、桶名缺)。
  String? get _hint {
    final d = _draft;
    if (d.endpoint.isNotEmpty && d.endpointUri == null) {
      return '地址认不出来：填 R2 账户 ID，或 https:// 开头的 S3 地址';
    }
    if (d.endpoint.isNotEmpty && d.effectiveBucket.isEmpty) {
      return '还要填桶名';
    }
    return null;
  }

  Future<void> _connect() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final draft = _draft;
    final s = ref.read(cloudGalleryProvider);
    final old = s.config;
    // 换桶 / 换前缀:旧桶里只在云端的原图就对不上了,先说清楚
    if (old != null &&
        old.fingerprint != draft.fingerprint &&
        s.remoteOnly.isNotEmpty) {
      final ok = await confirmDialog(
        context,
        title: '换到另一个桶？',
        message:
            '有 ${s.remoteOnly.length} 张的原图只在现在这个桶里，换过去之后这些打不开原图。'
            '要留着的话先回去点「全部下载回本机」。',
        confirmLabel: '仍然换',
      );
      if (!ok || !mounted) return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await ref.read(cloudGalleryProvider.notifier).connect(draft);
    if (!mounted) return;
    if (error != null) {
      Haptics.medium();
      setState(() {
        _busy = false;
        _error = error;
      });
      return;
    }
    Haptics.selection();
    hintSnack(
      context,
      '已连接「${draft.displayName}」，开始同步',
      icon: Icons.cloud_done_outlined,
    );
    Navigator.of(context).pop();
  }

  /// R2 桶设置页那一整段 S3 地址贴进来时,把桶名拆到下一格。
  void _onEndpointChanged(String text) {
    final parsed = parseCloudEndpoint(text);
    if (parsed?.bucket != null && _bucket.text.trim().isEmpty) {
      _bucket.text = parsed!.bucket!;
      _endpoint.text = parsed.endpoint.toString();
      _endpoint.selection = TextSelection.collapsed(
        offset: _endpoint.text.length,
      );
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final hint = _hint;
    final error = _error ?? hint;
    final ready = _draft.complete && hint == null;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '连接 R2',
              style: context.texts.titleMedium!.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '在 Cloudflare 后台 R2 →「管理 API 令牌」新建一个「对象读和写」的令牌，'
              '把下面几项填上。也支持其他 S3 兼容存储。',
              style: context.texts.labelSmall!.copyWith(color: scheme.outline),
            ),
            const SizedBox(height: 14),
            _field(
              _endpoint,
              '账户 ID 或 S3 地址',
              help: '32 位的 R2 账户 ID；或者整段 https://….r2.cloudflarestorage.com',
              onChanged: _onEndpointChanged,
            ),
            const SizedBox(height: 10),
            _field(_bucket, '存储桶名'),
            const SizedBox(height: 10),
            _field(_keyId, 'Access Key ID'),
            const SizedBox(height: 10),
            _field(_secret, 'Secret Access Key', secret: true),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _busy
                    ? null
                    : () => setState(() => _advanced = !_advanced),
                icon: AnimatedRotation(
                  turns: _advanced ? .5 : 0,
                  duration: Motion.fast,
                  curve: Motion.standard,
                  child: const Icon(Icons.expand_more, size: 18),
                ),
                label: const Text('高级'),
              ),
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topCenter,
              child: _advanced
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _field(
                          _prefix,
                          '目录前缀（默认 $kDefaultCloudPrefix）',
                          help: '桶里放作品的目录；同一个桶分几套数据时改它',
                        ),
                        const SizedBox(height: 10),
                        _field(
                          _region,
                          '区域（默认 auto）',
                          help: 'R2 不用改；AWS 填桶所在区域，比如 us-east-1',
                        ),
                        SwitchListTile(
                          value: _virtualHosted,
                          onChanged: _busy
                              ? null
                              : (v) => setState(() => _virtualHosted = v),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 4,
                          ),
                          title: const Text('桶名放进域名'),
                          subtitle: const Text('AWS S3 新建的桶要打开；R2 不用'),
                        ),
                        const SizedBox(height: 4),
                      ],
                    )
                  : const SizedBox(width: double.infinity),
            ),
            AnimatedSize(
              duration: Motion.fast,
              curve: Motion.emphasized,
              alignment: Alignment.topCenter,
              child: error == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 10, top: 4),
                      child: Text(
                        error,
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.error,
                        ),
                      ),
                    ),
            ),
            const SizedBox(height: 4),
            FilledButton(
              onPressed: _busy || !ready ? null : _connect,
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(46),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(23),
                ),
              ),
              child: AnimatedSwitcher(
                duration: Motion.fast,
                child: _busy
                    ? const SizedBox(
                        key: ValueKey('busy'),
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('测试并连接', key: ValueKey('idle')),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _field(
    TextEditingController c,
    String label, {
    String? help,
    bool secret = false,
    ValueChanged<String>? onChanged,
  }) {
    final scheme = context.scheme;
    final hidden = secret && !_showSecret;
    return TextField(
      controller: c,
      enabled: !_busy,
      obscureText: hidden,
      autocorrect: false,
      enableSuggestions: false,
      keyboardType: TextInputType.visiblePassword,
      onChanged: (v) {
        onChanged?.call(v);
        if (onChanged == null) setState(() {});
        if (_error != null) setState(() => _error = null);
      },
      style: mono(context, size: 13),
      decoration: InputDecoration(
        isDense: true,
        filled: true,
        fillColor: scheme.surfaceContainerHigh,
        labelText: label,
        helperText: help,
        helperMaxLines: 2,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 13,
        ),
        suffixIcon: secret
            ? IconButton(
                tooltip: hidden ? '显示' : '隐藏',
                onPressed: () => setState(() => _showSecret = !_showSecret),
                icon: Icon(
                  hidden ? Icons.visibility : Icons.visibility_off,
                  size: 20,
                ),
                color: scheme.onSurfaceVariant,
              )
            : null,
      ),
    );
  }
}
