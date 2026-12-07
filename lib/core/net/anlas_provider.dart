import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../auth/auth_mode.dart';
import '../auth/bot_session_store.dart';
import '../auth/token_store.dart';
import 'backend_client.dart';
import 'backend_config.dart';
import 'nai_client.dart';

/// 点数信息(Anlas + 是否 Opus + NAI 5 额度电池)。按接入方式取源:
///  - token 直连:NAI `/user/subscription`(用户账户剩余 Anlas)。
///  - bot 授权:后端 `/api/anlas`(共享服务账户余额,对齐 web,isOpus 恒 true;
///    NAI 5 额度由服务端把主池各 Opus 号合并成一块水位再回来)。
/// 模式/令牌/后端地址变化自动重拉;失败回退 null。
final anlasProvider = AsyncNotifierProvider<AnlasNotifier, NaiSubscription?>(
  AnlasNotifier.new,
);

class AnlasNotifier extends AsyncNotifier<NaiSubscription?> {
  var _gen = 0;

  @override
  Future<NaiSubscription?> build() async {
    ++_gen;
    // await 依赖(而非取 .value):懒加载 storage 首读期间 .value 是 null,
    // 会先空跑一轮返回 null、再等重建,首帧点数/Opus 状态平白慢一拍。
    final mode = await ref.watch(authModeProvider.future);
    if (mode == AuthMode.bot) {
      final base = await ref.watch(backendBaseProvider.future);
      if (base.isEmpty) return null;
      try {
        final res = await ref.read(backendClientProvider).getAnlas();
        // 后端只回一个点数合计,分不出订阅额/已购额,整笔按订阅额记(界面于是
        // 只显示一个数,不会摊成「x+0」)。NAI 5 额度那边已按主池合并好再回来。
        return (
          anlas: res.anlas,
          fixedAnlas: res.anlas,
          purchasedAnlas: 0,
          isOpus: true,
          tier: 3,
          usage: res.usage,
        );
      } catch (_) {
        return null;
      }
    }
    final key = await ref.watch(primaryNaiKeyProvider.future);
    if (key == null || key.token.isEmpty) return null;
    try {
      // watch:换了主账号、或它打的机器变了,客户端跟着换,这里重查一次
      // (读到的是另一台机器上的账户读数,留着旧数就是错数)。
      return await ref
          .watch(naiClientProvider(key.endpoint))
          .subscription(key.token);
    } catch (_) {
      return null;
    }
  }

  /// 主动刷新(顶栏点按 / 生成后):**静默**拉新,成功才替换。
  /// 不置 loading——那会让所有消费端瞬间丢值:点数闪没、isOpus 丢失导致
  /// 免费图的费用胶囊闪现 20 Anlas 再变回免费。
  /// 例外是手里本来就没数:没有值可丢,置 loading 顶栏那格才转得起来。
  Future<void> refresh() async {
    final gen = ++_gen;
    final blank = state.asData?.value == null && !state.isLoading;
    try {
      final mode = await ref.read(authModeProvider.future);
      if (gen != _gen) return;
      String? keyId;
      String? keyEndpoint;
      final NaiSubscription? next;
      if (mode == AuthMode.bot) {
        // bot 线顶栏报的是钱包余额,扣费处都走这里刷新,钱包一并拉
        unawaited(
          ref.read(walletSummaryProvider.notifier).refresh().catchError((_) {}),
        );
        final base = await ref.read(backendBaseProvider.future);
        if (base.isEmpty || gen != _gen) return;
        if (blank) state = const AsyncLoading();
        final res = await ref.read(backendClientProvider).getAnlas();
        next = (
          anlas: res.anlas,
          fixedAnlas: res.anlas,
          purchasedAnlas: 0,
          isOpus: true,
          tier: 3,
          usage: res.usage,
        );
      } else {
        final key = await ref.read(primaryNaiKeyProvider.future);
        if (key == null || key.token.isEmpty || gen != _gen) return;
        keyId = key.id;
        keyEndpoint = key.endpoint;
        if (blank) state = const AsyncLoading();
        next = await ref
            .read(naiClientProvider(key.endpoint))
            .subscription(key.token);
      }
      if (gen != _gen) return;
      if (ref.read(authModeProvider).value != mode) return;
      if (mode != AuthMode.bot) {
        final curKey = ref.read(primaryNaiKeyProvider).asData?.value;
        if (curKey?.id != keyId || curKey?.endpoint != keyEndpoint) return;
      }
      state = AsyncData(next);
    } catch (_) {
      // 拉失败保留旧值(旧行为会把显示清掉,更糟);本来就没数的退回「没数」,
      // 不然顶栏那格会一直转下去。
      if (gen == _gen && blank) state = const AsyncData(null);
    }
  }
}

/// V5 的免费尺寸**现在还免不免**:true = 额度已见底,免费尺寸转按 Anlas 计价。
///
/// V5 的免费尺寸图吃的是 Opus 充电式额度([NaiUsage]),额度见底后 NAI **不报错**,
/// 而是安静地改用 Anlas 计费 —— 界面上那个「免费」得跟着变回真实点数,不然用户
/// 是在不知情的状态下花钱,而且下一眼看到的是余额莫名其妙少了一截。
///
/// **只对 token 直连线成立**:bot 线花的是共享号池,服务端取号时就把见底的号排除
/// 了(全见底直接拒绝出图,回 `NO_V5_QUOTA_MSG`),那条线上的免费是真免费 ——
/// 报个点数出来反而是假的。
final v5ChargedProvider = Provider<bool>((ref) {
  if (ref.watch(authModeProvider).value != AuthMode.token) return false;
  final usage = ref.watch(anlasProvider).asData?.value?.usage;
  return usage != null && usage.isNegative;
});

/// 我的 NAI 5 出图额度(`GET /api/user/quota`,**bot 授权线专有**)。
///
/// token 直连线没有这回事:那条线花的是自己账户的 Opus 电池
/// ([NaiSubscription.usage]),不经我们发配额,所以这里恒 null。
///
/// 与 [anlasProvider] 分开而不是并进同一个 notifier:两者来源不同(一个公开
/// 端点、一个要会话),任一失败都不该把另一个也拖没 —— 点数拉不到时至少还能
/// 告诉用户「还能出几张」,反过来也一样。
final naiQuotaProvider = AsyncNotifierProvider<NaiQuotaNotifier, NaiQuota?>(
  NaiQuotaNotifier.new,
);

class NaiQuotaNotifier extends AsyncNotifier<NaiQuota?> {
  @override
  Future<NaiQuota?> build() async {
    final mode = await ref.watch(authModeProvider.future);
    if (mode != AuthMode.bot) return null;
    final session = await ref.watch(botSessionProvider.future);
    if (session == null) return null;
    return _fetch(session.sessionId);
  }

  /// 主动刷新(弹层打开 / 点刷新 / 生成后):**静默**拉新,理由同
  /// [AnlasNotifier.refresh] —— 置 loading 会让读数先闪没再回来。
  Future<void> refresh() async {
    try {
      if (ref.read(authModeProvider).value != AuthMode.bot) return;
      final session = await ref.read(botSessionProvider.future);
      if (session == null) return;
      final next = await _fetch(session.sessionId);
      if (next != null) state = AsyncData(next); // 拉失败保留旧值
    } catch (_) {}
  }

  /// 拨中转开关,成功后只改本地那两项(回执就是开关的最新状态)。失败抛出。
  Future<void> setRelay(bool enabled) async {
    final session = await ref.read(botSessionProvider.future);
    if (session == null) throw StateError('未授权');
    final r = await ref
        .read(backendClientProvider)
        .setMyRelay(session.sessionId, enabled);
    final q = state.value;
    if (q != null) {
      state = AsyncData(
        q.copyWith(relayEnabled: r.enabled, relayAvailable: r.available),
      );
    }
  }

  /// 拿不到就 null:老服务端根本没有这个端点(404),那时整块不显示,
  /// 而不是弹一个用户什么也做不了的错。
  Future<NaiQuota?> _fetch(String sessionId) async {
    try {
      return await ref.read(backendClientProvider).myNaiQuota(sessionId);
    } catch (_) {
      return null;
    }
  }
}

/// 我的钱包(`GET /api/wallet`,余额 + 在跑的租卡,**bot 授权线专有**)。
/// 创作页顶栏、统计页的入口副行和钱包页顶部共用。
/// 最近几笔不要(limit=0):钱包页的列表走流水翻页,不靠这里。
final walletSummaryProvider =
    AsyncNotifierProvider<WalletSummaryNotifier, WalletSummary?>(
      WalletSummaryNotifier.new,
    );

class WalletSummaryNotifier extends AsyncNotifier<WalletSummary?> {
  @override
  Future<WalletSummary?> build() async {
    final session = await ref.watch(botSessionProvider.future);
    if (session == null) return null;
    try {
      return await ref
          .watch(backendClientProvider)
          .wallet(session.sessionId, limit: 0);
    } catch (_) {
      return null;
    }
  }

  /// 静默拉新(生成后 / 弹层打开):不置 loading,拉失败保留旧值。
  Future<void> refresh() async {
    try {
      final session = await ref.read(botSessionProvider.future);
      if (session == null) return;
      final next = await ref
          .read(backendClientProvider)
          .wallet(session.sessionId, limit: 0);
      state = AsyncData(next);
    } catch (_) {}
  }
}
