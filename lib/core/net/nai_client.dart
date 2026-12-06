import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:msgpack_dart/msgpack_dart.dart' as msgpack;

import '../util/friendly_error.dart';
import '../util/log.dart';
import '../util/webp_to_png.dart' show isWebp;
import 'backend_config.dart' show kDefaultBackendBase;
import 'gen_abort.dart';
import 'nai_chat_compat.dart';
import 'nai_endpoint.dart';
import 'nai_proxy.dart';
import '../../l10n/l10n.dart';

/// 流式生成的一帧:step 非空=中间预览,isFinal=终图。
typedef NaiFrame = ({int? step, bool isFinal, Uint8List bytes});

/// 直连出图共用的连接池,连续出图复用连接。官方与 Plana 代理(都在 Cloudflare
/// 后面)、Plana 后端(nginx 保活 60s)空闲连接留 50s;第三方站点保活时长不定,只留 4s。
final HttpClient _longIdleHttp = HttpClient()
  ..connectionTimeout = const Duration(seconds: 30)
  ..idleTimeout = const Duration(seconds: 50);
final HttpClient _shortIdleHttp = HttpClient()
  ..connectionTimeout = const Duration(seconds: 30)
  ..idleTimeout = const Duration(seconds: 4);
final _longIdleIo = _NoRedirectNaiClient(IOClient(_longIdleHttp));
final _shortIdleIo = _NoRedirectNaiClient(IOClient(_shortIdleHttp));

class _NoRedirectNaiClient extends http.BaseClient {
  _NoRedirectNaiClient(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.followRedirects = false;
    return _inner.send(request);
  }
}

/// NAI 域共用的连接池客户端(供登录续期等辅助请求复用 TCP/TLS 连接)。
http.Client naiHttpClient({required bool longIdle}) =>
    longIdle ? _longIdleIo : _shortIdleIo;

/// 直连请求体编码结果:附带本次复用的缓存键与新上传的缓存键。
typedef EncodedNaiBody = ({
  String contentType,
  Uint8List bytes,
  Set<String> usedCacheKeys,
  Set<String> uploadedCacheKeys,
});

/// 请求体编码。带图且对面收分片时照官网:JSON 里图片字段的值换成分片名,字节单独
/// 成片,request 分片放最后,省掉 base64 的三分之一。图片字段必须全部外提 ——
/// 留在 JSON 里的 base64 会被 NAI 当成分片名去找,整单 400。
@visibleForTesting
({String contentType, Uint8List bytes}) encodeNaiBody(
  Map<String, dynamic> body, {
  required bool multipart,
}) {
  final r = encodeNaiBodyWithCache(body, multipart: multipart);
  return (contentType: r.contentType, bytes: r.bytes);
}

/// 同 [encodeNaiBody],传入 [cacheSecret] 时启用官网图片缓存键协议:
/// 单图带 `<field>_cache_secret_key`,列表换为 `*_cached`,命中 [knownCacheKeys]
/// 时省略分片字节,仅发缓存键。
@visibleForTesting
EncodedNaiBody encodeNaiBodyWithCache(
  Map<String, dynamic> body, {
  required bool multipart,
  Uint8List? cacheSecret,
  Set<String> knownCacheKeys = const {},
}) {
  EncodedNaiBody asJson() => (
    contentType: 'application/json',
    bytes: utf8.encode(jsonEncode(body)),
    usedCacheKeys: const {},
    uploadedCacheKeys: const {},
  );
  final p = body['parameters'];
  if (!multipart || p is! Map) return asJson();
  final params = Map<String, dynamic>.from(p);
  final parts = <String, Uint8List>{};
  final seen = <String, String>{};
  final usedCacheKeys = <String>{};
  final uploadedCacheKeys = <String>{};
  final keyMemo = <String, String>{};
  final hmac = cacheSecret != null ? Hmac(sha256, cacheSecret) : null;

  String keyOf(String b64) =>
      keyMemo[b64] ??= hmac!.convert(utf8.encode(b64)).toString();

  try {
    String put(String b64, String name) {
      final hit = seen[b64];
      if (hit != null) return hit;
      parts[name] = base64Decode(b64);
      seen[b64] = name;
      return name;
    }

    if (hmac == null) {
      for (final k in const ['image', 'mask']) {
        final v = params[k];
        if (v is String && v.isNotEmpty) params[k] = put(v, k);
      }
      for (final k in const [
        'reference_image_multiple',
        'director_reference_images',
      ]) {
        final v = params[k];
        if (v is List && v.isNotEmpty) {
          params[k] = [
            for (var i = 0; i < v.length; i++)
              v[i] is String && (v[i] as String).isNotEmpty
                  ? put(v[i] as String, '${k}_$i')
                  : v[i],
          ];
        }
      }
    } else {
      for (final k in const ['image', 'mask', 'reference_image']) {
        final v = params[k];
        if (v is String && v.isNotEmpty) {
          final key = keyOf(v);
          params['${k}_cache_secret_key'] = key;
          if (knownCacheKeys.contains(key)) {
            params.remove(k);
            usedCacheKeys.add(key);
          } else {
            params[k] = put(v, k);
            uploadedCacheKeys.add(key);
          }
        }
      }
      for (final (oldKey, newKey, prefix) in const [
        (
          'reference_image_multiple',
          'reference_image_multiple_cached',
          'ref_multiple',
        ),
        (
          'director_reference_images',
          'director_reference_images_cached',
          'director_ref',
        ),
      ]) {
        final v = params[oldKey];
        if (v is List && v.isNotEmpty) {
          final items = <Object?>[];
          for (var i = 0; i < v.length; i++) {
            final x = v[i];
            if (x is String && x.isNotEmpty) {
              final key = keyOf(x);
              if (knownCacheKeys.contains(key)) {
                usedCacheKeys.add(key);
                items.add({'cache_secret_key': key});
              } else {
                uploadedCacheKeys.add(key);
                items.add({
                  'cache_secret_key': key,
                  'data': put(x, '${prefix}_$i'),
                });
              }
            } else {
              items.add(x);
            }
          }
          params.remove(oldKey);
          params[newKey] = items;
        }
      }
    }
  } on FormatException {
    return asJson();
  }
  if (parts.isEmpty && usedCacheKeys.isEmpty) return asJson();
  final boundary =
      '----PlanaFormBoundary${Random().nextInt(1 << 32).toRadixString(16)}'
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
  final out = BytesBuilder(copy: false);
  void part(String name, String type, List<int> data) {
    out.add(
      utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="$name"; filename="blob"\r\n'
        'Content-Type: $type\r\n\r\n',
      ),
    );
    out.add(data);
    out.add(const [13, 10]);
  }

  parts.forEach((name, data) => part(name, 'image/png', data));
  part(
    'request',
    'application/json',
    utf8.encode(jsonEncode({...body, 'parameters': params})),
  );
  out.add(utf8.encode('--$boundary--\r\n'));
  return (
    contentType: 'multipart/form-data; boundary=$boundary',
    bytes: out.takeBytes(),
    usedCacheKeys: usedCacheKeys,
    uploadedCacheKeys: uploadedCacheKeys,
  );
}

/// NAI 5 的 Opus 充电式额度(官方叫 Opus Generations allowance)。
///
/// **只有 Opus 且订阅有效时接口才下发这一块**,其余情况为 null —— 非 Opus、
/// 以及 V5 之前的所有图像/文本模型都不受这层额度约束,照旧只看 Anlas。
///
/// - [percent]          剩余百分比 0~100
/// - [isNegative]       已耗尽(逻辑上跌破 0)。为真时按 0 显示,且 V5 免费尺寸图
///                      不再免费、转扣 Anlas,回充过 0 自动恢复
/// - [secondsToNextPct] 距下一次 +1% 回充还剩多少秒(回充纯时间驱动,与是否在
///                      花 Anlas 无关,充满 100% 封顶,没有「周/月」周期)
/// - [accounts]         这块额度合了几个号。直连线恒 1;bot 线是服务端主池里
///                      Opus 号的个数,那时 [percent] 是**平均水位** —— 界面上
///                      的读数和折算张数都要乘回号数(每个号满值都是 ≈1730 张),
///                      换算一律走 [NaiUsageX],别直接读这个字段去画
/// - [purchasedPercent] 单独购买的 Extra Usage(Opus Usage Boost,每个 +100%,
///                      最多 400%)。不回充,常规额度用完才扣它;多号时同 [percent]
///                      是平均值
typedef NaiUsage = ({
  double percent,
  bool isNegative,
  int secondsToNextPct,
  int accounts,
  double purchasedPercent,
});

/// `/user/subscription` 响应里的 `usage` 块 → [NaiUsage];整块缺省时返回 null。
///
/// 这三个字段名是从官方前端扒的,官方没有文档承诺过 —— 所以**只认 percent**:
/// 它读不到就整块作废,让界面干干净净回落到「只显示 Anlas」。反过来若拿个
/// 默认 0 顶上,用户看到的就是一块「额度已耗尽」的假警报,比不显示糟得多。
///
/// bot 线走的是同一个解析器:服务端 `/api/anlas` 把主池各号并成一块后,
/// 沿用了 NAI 这套字段名,只多带一个 `accounts`(号数)。直连响应没这个字段,
/// 缺省算 1 —— 一套字段名一处实现,两条线不会各自漂。
NaiUsage? parseNaiUsage(Object? raw) {
  if (raw is! Map) return null;
  final pct = (raw['percent'] as num?)?.toDouble();
  if (pct == null) return null;
  return (
    percent: pct,
    isNegative: raw['isNegative'] == true,
    secondsToNextPct: (raw['timeUntilNextPercent'] as num?)?.toInt() ?? 0,
    accounts: max(1, (raw['accounts'] as num?)?.toInt() ?? 1),
    purchasedPercent: max(
      0.0,
      (raw['purchasedPercent'] as num?)?.toDouble() ?? 0,
    ),
  );
}

/// 订阅信息:剩余点数 + 是否 Opus(决定免费额度)+ NAI 5 额度电池。
///
/// [anlas] 是两笔钱的合计,给计费估算用;界面要摊开显示时看后面两项:
/// [fixedAnlas] 是订阅每月赠送的固定额(月底重置),[purchasedAnlas] 是自己买断
/// 的已购额(不过期)。合计相同但构成不同 —— 只报一个数看不出还剩多少是自己的。
///
/// [tier] 为生效档位:订阅有效(active/宽限)时取原 tier(1 Tablet /
/// 2 Scroll / 3 Opus),失效按 0(未订阅)。
/// [usage] 见 [NaiUsage];非 Opus / 订阅失效时为 null。bot 授权线由服务端把
/// 主池各 Opus 号合并成一块水位下发,那时 `accounts` > 1。
typedef NaiSubscription = ({
  int anlas,
  int fixedAnlas,
  int purchasedAnlas,
  bool isOpus,
  int tier,
  NaiUsage? usage,
});

/// 档位显示名。
String naiTierName(int tier) => switch (tier) {
  3 => 'Opus',
  2 => 'Scroll',
  1 => 'Tablet',
  _ => l10nNow.notSubscribed,
};

/// [NaiUsage] 的派生显示值。常数取自官方前端:满值 100% ≈ 1730 张免费尺寸
/// V5 图,故每 1% 合 17.3 张;回充按天算就是 86400 秒 ÷ 每 1% 所需秒数。
///
/// 全是纯函数,不碰 UI —— 电池条、约图数、回充速率三处读的是同一份算法,
/// 免得各自在 widget 里手抄一遍再抄歪。
extension NaiUsageX on NaiUsage {
  /// 每 1% 额度约合多少张免费尺寸 V5 图。
  static const imagesPerPct = 17.3;

  /// 池子满值:每个号 100%,所以 N 个号是 100N。直连线恒 100。
  ///
  /// 百分比一律按**相加**显示(5 个号平均 74.8% → 374%,而不是平均后的 74.8%):
  /// 平均水位那个数看着像单号的电量,跟旁边「约 6470 张」这个池子总量对不上,
  /// 两个数摆在一起反而要人心算号数才对得上账。相加之后两者同尺度。
  ///
  /// 代价是满值不再是 100 —— 所以凡是拿百分比跟 100 比的地方都要换成它。
  double get fullPct => 100.0 * accounts;

  /// 电池读数(**池子合计**):耗尽按 0,其余夹到 0~[fullPct](接口给过 100.4
  /// 这种越界值)。会超过 100,那是有意的,见 [fullPct]。
  double get batteryPct =>
      isNegative ? 0 : (percent * accounts).clamp(0.0, fullPct).toDouble();

  /// 加购的 Extra Usage 读数(池子合计),不封顶 100。
  double get extraPct => purchasedPercent * accounts;

  /// 常规 + 加购,一共还剩多少。
  double get totalPct => batteryPct + extraPct;

  /// 约合还能出多少张免费尺寸 V5 图(常规 + 加购)。读数已是池子合计,不再乘号数。
  int get imagesRemaining => (imagesPerPct * totalPct).round();

  /// 回充速率(百分点/天,**池子合计**:每个号都在各自回充,所以乘号数),
  /// 保留一位小数;拿不到回充节奏时为 0。
  /// 电池条上那截「24 小时后」的预测、以及 [daysToFull] 都按它算。
  double get refillPctPerDay => secondsToNextPct <= 0
      ? 0
      : (86400 / secondsToNextPct * accounts * 10).round() / 10;

  /// 回充速率(百分点/小时,同样是池子合计)。**不预先取整** —— 单号实际速率在
  /// 0.6%/时 这个量级,照日速率那样先四舍五入到一位小数会把它压成 0.0,
  /// 连带张数也变 0。取整交给显示层按大小挑位数。
  double get refillPctPerHour =>
      secondsToNextPct <= 0 ? 0 : 3600 / secondsToNextPct * accounts;

  /// 回充速率折成张数/小时。速率已含号数,这里不再乘。
  int get imagesPerHour => (imagesPerPct * refillPctPerHour).round();

  /// 从**当前**充到满还要几天;不回充时为 null(界面显示「—」,不写 ∞)。
  ///
  /// 官方 bundle 里那个数是 `100 / 回充速率` —— 那是从 0 充满一整轮要多久,
  /// 跟标签写的「还要多久充满」并不是一回事。这里按标签的字面意思算剩余缺口,
  /// 让读数和文案对得上;满电时自然是 0 天。
  double? get daysToFull {
    final rate = refillPctPerDay;
    if (rate <= 0) return null;
    return (fullPct - batteryPct) / rate;
  }

  /// 低电量或已耗尽:该提醒用户「再生成就要扣 Anlas 了」。阈值取自官方前端。
  ///
  /// 这里**故意读 percent 原值**(单号口径)而不是相加后的读数:门槛问的是
  /// 「一个号还剩多少」,跟着号数放大的话,5 个号各剩 4% 也会被算作健康。
  /// 加购额度还有 5% 以上时不算低电。
  bool get isLowOrEmpty => (isNegative || percent < 5) && purchasedPercent < 5;
}

/// NovelAI 直连客户端(v1:App 用用户自己的 Bearer token 直接打 NAI)。
/// 复刻后端 `novelai_web_ui/server/app.py` 的原生请求。
///
/// 按**基址**分实例(family 参数即基址,空串 = 官方 [kNaiOfficialBase])。
///
/// 不是单例:基址跟着每把令牌走(见 `NaiKey.endpoint`),官方号和第三方中转的
/// key 可以同时存着,各打各的机器 —— 没有「当前接口地址」这种全局状态可依赖,
/// 调用方拿的是哪把 Key 就传哪个地址。换地址等于换 family 键,`watch` 它的
/// 账户查询会自己重来一遍。
///
/// 唯一的全局量是代理开关([naiProxyProvider]),只作用于官方那份:开关一拨,
/// 官方客户端重建,账户查询同样自己重来;第三方的不看它,也就不随它重建。
final naiClientProvider = Provider.family<NaiClient, String>(
  (ref, base) =>
      NaiClient(base: base, proxy: base.isEmpty && ref.watch(naiProxyProvider)),
);

class NaiException implements Exception {
  NaiException(this.message, {this.status});
  final String message;
  final int? status;
  @override
  String toString() => 'NaiException($status): $message';
}

/// 服务端明确不认这把令牌(401):账号删了、令牌重置了、JWT 过期了,或者压根
/// 贴错了。官方对这几种回的是同一句(image 子域都回 `Unauthorized`,api 子域都回
/// `User not found.`),分不出是哪种 —— 所以界面只说「令牌失效」,不替它猜原因。
///
/// 要跟「查询失败」分开摆:那边是网络/服务器的事,点按重试有意义;这边重查多少
/// 遍都一样,只能换令牌。
bool naiTokenRejected(Object? e) => e is NaiException && e.status == 401;

/// V5 扩散超分用的模型:官方前端写死这个。
/// 实测只有 nai-diffusion-5-full / -curated 支持 standalone upscaling。
const kNaiV5UpscaleModel = 'nai-diffusion-5-curated';

class NaiClient {
  /// [base] 为空 = 官方 [kNaiOfficialBase],此时开了 [proxy] 改经 [kNaiProxyBase];
  /// 非空则整条直连线改打它,[proxy] 不起作用。
  NaiClient({
    String base = '',
    bool proxy = false,
    @visibleForTesting this.multipartOverride,
    @visibleForTesting this.imageCacheOverride,
  }) : _host = naiBaseOf(base, proxy: proxy),
       _chat = naiEndpointIsChat(base);

  /// `/ai/*` 与 `/user/subscription` 的基址(已带协议、无尾斜杠);
  /// OpenAI 兼容接口则是整条 chat 地址。
  final String _host;

  /// OpenAI 兼容接口(见 `nai_chat_compat.dart`):这种格式只有出图一个端点,
  /// 点数查询、Vibe 编码、超分都没有对应的地址可打。
  final bool _chat;

  @visibleForTesting
  final bool? multipartOverride;
  @visibleForTesting
  final bool? imageCacheOverride;

  /// 进程级随机 HMAC 密钥,用于生成官网图片缓存键 `cache_secret_key`。
  static final Uint8List _cacheSecret = Uint8List.fromList(
    List.generate(32, (_) => Random.secure().nextInt(256)),
  );

  /// 按 `hostGroup|tokenSha256` 记已上传且收到 200 的官网图片缓存键。
  static const _imageCacheMax = 256;
  static const _imageCacheTtl = Duration(minutes: 90);
  static final _imageCache = <String, Map<String, DateTime>>{};

  @visibleForTesting
  static void clearImageCacheForTest() => _imageCache.clear();

  /// 有没有逐步预览。OpenAI 兼容接口只回终图。
  bool get streams => !_chat;

  /// 仅供测试观察。
  String get host => _host;

  /// 报错文案里的主机名(自定义地址时不能再张口就说「novelai.net 被拦了」)。
  String get _hostName => Uri.tryParse(_host)?.host ?? _host;

  /// 官方、Plana 代理、Plana 后端(对外 API)均支持长保活、官网分片与图片缓存键。
  bool get _longIdle =>
      _host == kNaiOfficialBase ||
      _host == kNaiProxyBase ||
      _host == kDefaultBackendBase;

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36';

  /// origin / referer 恒写官方站:这两个头是**给 NAI 看的**,自建反代把请求原样
  /// 转上去时改了反而对不上。自定义地址只换主机,不改请求的样子。
  Map<String, String> _genHeaders(String token) => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
    'accept': '*/*',
    'origin': 'https://novelai.net',
    'referer': 'https://novelai.net/',
    'user-agent': _ua,
  };

  /// 官方、Plana 代理与 Plana 对外 API 收二进制分片与官网缓存键;第三方站点照旧发 JSON。
  bool get _multipart => multipartOverride ?? _longIdle;
  bool get _useImageCache => imageCacheOverride ?? _longIdle;

  String _cacheScope(String token) {
    final hostGroup = (_host == kNaiOfficialBase || _host == kNaiProxyBase)
        ? 'nai-official'
        : _host;
    final tokenId = sha256.convert(utf8.encode(token)).toString();
    return '$hostGroup|$tokenId';
  }

  Set<String> _knownCacheKeys(String scope) {
    final map = _imageCache[scope];
    if (map == null || map.isEmpty) return const {};
    final cutoff = DateTime.now().subtract(_imageCacheTtl);
    map.removeWhere((_, ts) => ts.isBefore(cutoff));
    return Set<String>.of(map.keys);
  }

  void _recordCacheKeys(String scope, Iterable<String> keys) {
    if (keys.isEmpty) return;
    final now = DateTime.now();
    final map = _imageCache.putIfAbsent(scope, () => <String, DateTime>{});
    for (final k in keys) {
      map.remove(k);
      map[k] = now;
    }
    while (map.length > _imageCacheMax) {
      map.remove(map.keys.first);
    }
  }

  void _forgetCacheKeys(String scope, Iterable<String> keys) {
    final map = _imageCache[scope];
    if (map == null) return;
    for (final k in keys) {
      map.remove(k);
    }
  }

  /// 解析官网 400 `INVALID_CACHE_KEYS` 响应中的失效键列表;非此错误返回 null。
  static List<String>? _parseInvalidCacheKeys(int statusCode, String text) {
    if (statusCode != 400) return null;
    try {
      final j = jsonDecode(text);
      if (j is! Map || j['message'] != 'INVALID_CACHE_KEYS') return null;
      final details = j['details'];
      final raw = details is Map ? details['invalidKeys'] : null;
      return [
        if (raw is List)
          for (final k in raw)
            if (k is String && k.isNotEmpty) k,
      ];
    } catch (_) {
      return null;
    }
  }

  /// 请求体在后台 isolate 里编码(几 MB 的 base64 图解码、拼分片与算缓存键都不占主线程)。
  Future<EncodedNaiBody> _encodeBody(
    Map<String, dynamic> body, {
    required String token,
  }) {
    final cacheOn = _multipart && _useImageCache;
    return _encodeNaiBodyInIsolate(
      body,
      multipart: _multipart,
      cacheSecret: cacheOn ? _cacheSecret : null,
      knownCacheKeys: cacheOn ? _knownCacheKeys(_cacheScope(token)) : const {},
    );
  }

  /// 流式端点头:NAI 前端每请求都带 x-correlation-id(6 hex)+ x-initiated-at。
  Map<String, String> _streamHeaders(String token) => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
    'accept': '*/*',
    'accept-language': 'en-US,en;q=0.9',
    'origin': 'https://novelai.net',
    'referer': 'https://novelai.net/',
    'user-agent': _ua,
    'x-correlation-id': _corrId(),
    'x-initiated-at': _isoNow(),
  };

  String _corrId() {
    final r = Random();
    return List<int>.generate(
      3,
      (_) => r.nextInt(256),
    ).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  }

  String _isoNow() {
    final d = DateTime.now().toUtc();
    String p2(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${p2(d.month)}-${p2(d.day)}'
        'T${p2(d.hour)}:${p2(d.minute)}:${p2(d.second)}.000Z';
  }

  /// 流式文生图:POST /ai/generate-image-stream。
  /// 响应为「4 字节大端长度 + msgpack 消息」帧序列,消息
  /// {event_type, step_ix, image, code}:event_type 为 intermediate / final / error;
  /// code!=200 也是错误。单帧解析失败跳过(与后端一致)。
  Stream<NaiFrame> generateImageStream({
    required String token,
    required Map<String, dynamic> body,
    GenAbort? abort,
  }) async* {
    if (_chat) {
      final bytes = await _chatGenerate(token, body, abort);
      yield (step: null, isFinal: true, bytes: bytes);
      return;
    }
    final uri = Uri.parse('$_host/ai/generate-image-stream');
    // 取消:中止这一个请求,进行中的流随即断开(对齐 web abort fetch)。
    // 连接池是共用的,不能整个关掉。响应头到了之后 req.abort() 不再生效,
    // 得取消响应流,连接随之拆掉。
    HttpClientRequest? req;
    StreamIterator<List<int>>? chunks;
    var finished = false;
    abort?.whenAbort(() {
      req?.abort();
      if (!finished) {
        final c = chunks;
        if (c != null) unawaited(c.cancel().catchError((_) {}));
      }
    });

    var received = 0; // 诊断:累计字节
    var parseFails = 0; // 诊断:解析失败帧数
    var consecutiveParseFails = 0;
    String? firstParseErr;
    var yielded = 0;

    try {
      final cacheScope = _cacheScope(token);
      late HttpClientResponse resp;
      for (var attempt = 0; ; attempt++) {
        final payload = await _encodeBody(body, token: token);
        final r = req = await (_longIdle ? _longIdleHttp : _shortIdleHttp)
            .postUrl(uri);
        r.followRedirects = false;
        if (abort?.aborted ?? false) throw NaiException(l10nNow.genCancelled);
        _streamHeaders(token).forEach(r.headers.set);
        r.headers.set('Content-Type', payload.contentType);
        r.contentLength = payload.bytes.length;
        r.add(payload.bytes);

        resp = await r.close().timeout(const Duration(seconds: 60));
        if (resp.statusCode == 200) {
          if (_multipart && _useImageCache) {
            _recordCacheKeys(cacheScope, [
              ...payload.uploadedCacheKeys,
              ...payload.usedCacheKeys,
            ]);
          }
          break;
        }
        final text = await resp
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 10), onTimeout: () => '');
        final invalid = _parseInvalidCacheKeys(resp.statusCode, text);
        if (_multipart &&
            _useImageCache &&
            attempt == 0 &&
            payload.usedCacheKeys.isNotEmpty &&
            invalid != null) {
          _forgetCacheKeys(
            cacheScope,
            invalid.isNotEmpty ? invalid : payload.usedCacheKeys,
          );
          req = null;
          logi('[nai] 图片缓存键失效,补发原图重试');
          continue;
        }
        throw NaiException(
          _errorTextRaw(text, resp.statusCode),
          status: resp.statusCode,
        );
      }

      // 收到还没拆完的字节:buf[0, size)
      var buf = Uint8List(64 << 10);
      var size = 0;
      // 帧间隔超 90s 视为断流(出图步间通常 1~3s)
      final it = chunks = StreamIterator(
        resp.timeout(const Duration(seconds: 90)),
      );
      while (await it.moveNext()) {
        final chunk = it.current;
        received += chunk.length;
        if (received > _kMaxStreamBytes) {
          throw NaiException(l10nNow.streamBadFrame('$received'));
        }
        if (size + chunk.length > buf.length) {
          final grown = Uint8List(max(buf.length * 2, size + chunk.length));
          grown.setRange(0, size, buf);
          buf = grown;
        }
        buf.setRange(size, size + chunk.length, chunk);
        size += chunk.length;
        var off = 0;
        while (size - off >= 4) {
          final len =
              (buf[off] << 24) |
              (buf[off + 1] << 16) |
              (buf[off + 2] << 8) |
              buf[off + 3];
          if (len < 0 || len > (64 << 20)) {
            throw NaiException(l10nNow.streamBadFrame('$len'));
          }
          if (size - off < 4 + len) break;
          final msgBytes = buf.sublist(off + 4, off + 4 + len);
          off += 4 + len;

          if (!isValidMsgpackFrame(msgBytes)) {
            parseFails++;
            consecutiveParseFails++;
            firstParseErr ??= 'invalid msgpack frame';
            if (consecutiveParseFails >= _kMaxConsecutiveParseFails) {
              throw NaiException(
                l10nNow.noImageFrameParse(received, parseFails, firstParseErr),
              );
            }
            continue;
          }

          dynamic msg;
          try {
            msg = msgpack.deserialize(msgBytes);
          } catch (e) {
            parseFails++;
            consecutiveParseFails++;
            firstParseErr ??= '$e';
            if (consecutiveParseFails >= _kMaxConsecutiveParseFails) {
              throw NaiException(
                l10nNow.noImageFrameParse(received, parseFails, firstParseErr),
              );
            }
            continue; // 与后端一致:坏帧跳过,不断流
          }
          consecutiveParseFails = 0;
          if (msg is! Map) continue;

          final type = msg['event_type'];
          final code = msg['code'];
          if (type == 'error' || (code != null && code != 200)) {
            final m = msg['message'];
            throw NaiException(
              m is String ? m : l10nNow.genFailedCode('$code'),
              status: code is int ? code : null,
            );
          }

          final img = msg['image'];
          if (img is List<int>) {
            final stepIx = msg['step_ix'];
            // 带 event_type 的按它认;老格式没有这个字段,靠 step_ix 为空认终图
            final isFinal = type is String ? type == 'final' : stepIx == null;
            yielded++;
            if (isFinal) {
              // 下游拿到成图就停止收流:剩下的响应交给后台读完,连接才能回池
              finished = true;
              unawaited(_drain(it).catchError((_) {}));
            }
            yield (
              step: stepIx is int ? stepIx + 1 : null,
              isFinal: isFinal,
              bytes: img is Uint8List ? img : Uint8List.fromList(img),
            );
            if (isFinal) return;
          }
        }
        if (off > 0) {
          buf.setRange(0, size - off, buf, off);
          size -= off;
        }
      }

      if (abort?.aborted ?? false) throw NaiException(l10nNow.genCancelled);
      if (yielded == 0) {
        throw NaiException(
          parseFails > 0
              ? l10nNow.noImageFrameParse(
                  received,
                  parseFails,
                  '$firstParseErr',
                )
              : l10nNow.noImageFrame(received),
        );
      }
      finished = true;
    } on NaiException {
      rethrow;
    } on TimeoutException {
      throw NaiException(l10nNow.genTimeout);
    } on SocketException catch (e) {
      throw NaiException(l10nNow.cantConnect(_hostName, e.message));
    } on HandshakeException {
      throw NaiException(l10nNow.tlsFailed(_hostName));
    } catch (e) {
      throw NaiException(l10nNow.streamGenFailed('$e'));
    } finally {
      // 没正常读完(出错、超时、取消、下游不再收)就拆掉这条连接,别放回池里
      if (!finished) {
        req?.abort();
        final c = chunks;
        if (c != null) unawaited(c.cancel().catchError((_) {}));
      }
    }
  }

  static const _kMaxStreamBytes = 128 << 20;
  static const _kMaxConsecutiveParseFails = 64;

  /// 读完成图帧之后的剩余响应;15 秒内读不完就断开,不放回池。
  static Future<void> _drain(StreamIterator<List<int>> chunks) async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    try {
      while (true) {
        final left = deadline.difference(DateTime.now());
        if (left <= Duration.zero) throw TimeoutException('drain');
        if (!await chunks.moveNext().timeout(left)) return;
      }
    } catch (_) {
      try {
        await chunks.cancel();
      } catch (_) {}
    }
  }

  /// 一次性生成:POST /ai/generate-image → zip,解出首张 PNG 字节。
  ///
  /// 两种情况走这条:用户在生成设置里关了流式,或流式端点回 404/405。
  /// 没有逐步预览 —— 整张图画完才回来。
  ///
  /// [abort] 一触发就中止这个请求,进行中的请求随即断开(同流式那条)。取消之后
  /// 这里抛的是「网络错误」,调用方先看 `abort.aborted` 再判错误。
  Future<Uint8List> generateImage({
    required String token,
    required Map<String, dynamic> body,
    GenAbort? abort,
  }) async {
    if (_chat) return _chatGenerate(token, body, abort);
    final uri = Uri.parse('$_host/ai/generate-image');
    final stop = Completer<void>();
    void stopNow() {
      if (!stop.isCompleted) stop.complete();
    }

    abort?.whenAbort(stopNow);
    final cacheScope = _cacheScope(token);
    for (var attempt = 0; ; attempt++) {
      if (stop.isCompleted) throw NaiException(l10nNow.genCancelled);
      final payload = await _encodeBody(body, token: token);
      final req = http.AbortableRequest('POST', uri, abortTrigger: stop.future)
        ..followRedirects = false
        ..headers.addAll(_genHeaders(token))
        ..headers['Content-Type'] = payload.contentType
        ..bodyBytes = payload.bytes;
      final http.Response resp;
      try {
        resp = await (_longIdle ? _longIdleIo : _shortIdleIo)
            .send(req)
            .then(http.Response.fromStream)
            .timeout(const Duration(seconds: 120));
      } catch (e) {
        stopNow();
        throw NaiException(l10nNow.networkError('$e'));
      }

      if (resp.statusCode == 200) {
        if (_multipart && _useImageCache) {
          _recordCacheKeys(cacheScope, [
            ...payload.uploadedCacheKeys,
            ...payload.usedCacheKeys,
          ]);
        }
        return _pngFromMaybeZip(resp.bodyBytes);
      }
      final invalid = _parseInvalidCacheKeys(resp.statusCode, resp.body);
      if (_multipart &&
          _useImageCache &&
          attempt == 0 &&
          payload.usedCacheKeys.isNotEmpty &&
          invalid != null) {
        _forgetCacheKeys(
          cacheScope,
          invalid.isNotEmpty ? invalid : payload.usedCacheKeys,
        );
        logi('[nai] 图片缓存键失效,补发原图重试');
        continue;
      }
      throw NaiException(_errorText(resp), status: resp.statusCode);
    }
  }

  /// OpenAI 兼容接口出图:官方请求体转成 chat 请求,从回复里取图。
  /// 取消同 [generateImage]。
  Future<Uint8List> _chatGenerate(
    String token,
    Map<String, dynamic> body,
    GenAbort? abort,
  ) async {
    final payload = await Isolate.run(() => jsonEncode(naiChatBody(body)));
    final client = http.Client();
    abort?.whenAbort(() {
      try {
        client.close();
      } catch (_) {}
    });
    final req = http.Request('POST', Uri.parse(_host))
      ..followRedirects = false
      ..headers.addAll({
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      })
      ..body = payload;
    final http.Response resp;
    try {
      resp = await client
          .send(req)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 120));
    } catch (e) {
      throw NaiException(l10nNow.networkError(friendlyError(e)));
    } finally {
      client.close();
    }
    if (resp.statusCode != 200) {
      final text = utf8.decode(resp.bodyBytes, allowMalformed: true);
      throw NaiException(
        _errorTextRaw(text, resp.statusCode),
        status: resp.statusCode,
      );
    }
    final rawTransfer = TransferableTypedData.fromList([resp.bodyBytes]);
    final parsed = await Isolate.run<
      ({TransferableTypedData? image, String? errKind, String? errText})
    >(() {
      final text = utf8.decode(
        rawTransfer.materialize().asUint8List(),
        allowMalformed: true,
      );
      final r = parseNaiChatImage(text);
      return (
        image: r.image == null
            ? null
            : TransferableTypedData.fromList([r.image!]),
        errKind: r.errKind,
        errText: r.errText,
      );
    });
    if (parsed.image != null) return parsed.image!.materialize().asUint8List();
    if (parsed.errKind == 'not_json') {
      throw NaiException(l10nNow.notJsonResponse);
    }
    if (parsed.errText != null) throw NaiException(parsed.errText!);
    throw NaiException(l10nNow.noImageData);
  }

  /// 从响应字节取成图:直接是 PNG / WebP(请求里 image_format 填了 webp)就用,
  /// 否则在后台 isolate 解压 zip 取第一张。
  Future<Uint8List> _pngFromMaybeZip(Uint8List bytes) async {
    if ((bytes.length > 8 &&
            bytes[0] == 0x89 &&
            bytes[1] == 0x50 &&
            bytes[2] == 0x4E &&
            bytes[3] == 0x47) ||
        isWebp(bytes)) {
      return bytes;
    }
    final transfer = TransferableTypedData.fromList([bytes]);
    final res = await Isolate.run<({TransferableTypedData? data, String? err})>(
      () {
        final src = transfer.materialize().asUint8List();
        try {
          final zip = ZipDecoder().decodeBytes(src);
          for (final f in zip.files) {
            final name = f.name.toLowerCase();
            if (f.isFile &&
                (name.endsWith('.png') || name.endsWith('.webp'))) {
              final out = f.content;
              return (data: TransferableTypedData.fromList([out]), err: null);
            }
          }
          return (data: null, err: null);
        } catch (e) {
          return (data: null, err: '$e');
        }
      },
    );
    if (res.data != null) return res.data!.materialize().asUint8List();
    if (res.err != null) throw NaiException(l10nNow.unzipFailed(res.err!));
    throw NaiException(l10nNow.noImageInResult);
  }

  /// V5 扩散超分:POST image.novelai.net/ai/upscale(固定 ×2、无尺寸白名单)。
  ///
  /// [model] 仅 nai-diffusion-5-full / -curated 支持 standalone upscaling。
  /// [declaredBlurSigma] = 源图模糊度(官方默认 0)。
  Future<Uint8List> upscaleV5({
    required String token,
    required String imageBase64,
    String model = kNaiV5UpscaleModel,
    double declaredBlurSigma = 0,
    GenAbort? abort,
  }) async {
    if (_chat) throw NaiException(l10nNow.apiNoUpscale);
    final uri = Uri.parse('$_host/ai/upscale');
    final stop = Completer<void>();
    void stopNow() {
      if (!stop.isCompleted) stop.complete();
    }

    abort?.whenAbort(stopNow);
    if (stop.isCompleted) throw NaiException(l10nNow.genCancelled);
    final req = http.AbortableRequest('POST', uri, abortTrigger: stop.future)
      ..followRedirects = false
      ..headers.addAll({..._genHeaders(token), 'accept': 'application/zip'})
      ..body = jsonEncode({
        'image': imageBase64,
        'model': model,
        'declared_blur_sigma': declaredBlurSigma,
      });
    final http.Response resp;
    try {
      resp = await (_longIdle ? _longIdleIo : _shortIdleIo)
          .send(req)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 300));
    } catch (e) {
      stopNow();
      if (abort?.aborted ?? false) throw NaiException(l10nNow.genCancelled);
      throw NaiException(l10nNow.networkError('$e'));
    }
    if (resp.statusCode != 200) {
      throw NaiException(_errorText(resp), status: resp.statusCode);
    }
    return _pngFromMaybeZip(resp.bodyBytes);
  }

  /// 订阅信息:GET /user/subscription。
  /// anlas = 固定额 + 已购额;isOpus = tier==3 且 active/宽限期(与 web `novelai.ts` 一致)。
  /// 同一份响应里还带 NAI 5 的额度电池(`usage`),见 [parseNaiUsage]。
  Future<NaiSubscription> subscription(String token) async {
    if (_chat) throw NaiException(l10nNow.apiNoAccountStatus);
    final uri = Uri.parse('$_host/user/subscription');
    final http.Response resp;
    try {
      resp = await (_longIdle ? _longIdleIo : _shortIdleIo)
          .get(uri, headers: {'Authorization': 'Bearer $token'})
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      throw NaiException(l10nNow.networkError(friendlyError(e)));
    }
    if (resp.statusCode != 200) {
      throw NaiException(_errorText(resp), status: resp.statusCode);
    }
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    final steps = (data['trainingStepsLeft'] as Map?) ?? const {};
    final fixed = (steps['fixedTrainingStepsLeft'] as num?)?.toInt() ?? 0;
    final purchased = (steps['purchasedTrainingSteps'] as num?)?.toInt() ?? 0;
    final alive = data['active'] == true || data['isGracePeriod'] == true;
    final tier = alive ? ((data['tier'] as num?)?.toInt() ?? 0) : 0;
    return (
      anlas: fixed + purchased,
      fixedAnlas: fixed,
      purchasedAnlas: purchased,
      isOpus: tier == 3,
      tier: tier,
      usage: parseNaiUsage(data['usage']),
    );
  }

  /// Vibe 编码:POST /ai/encode-vibe(每次固定耗 2 Anlas)。
  /// 请求体 `{image: 原始 base64(无 data: 前缀), information_extracted, model}`;
  /// 直连响应是二进制向量 → base64 化(与 web token 模式 `btoa(binary)` 一致)。
  Future<String> encodeVibe({
    required String token,
    required String imageBase64,
    required double infoExtracted,
    required String model,
  }) async {
    if (_chat) throw NaiException(l10nNow.apiNoVibe);
    final uri = Uri.parse('$_host/ai/encode-vibe');
    final http.Response resp;
    try {
      resp = await (_longIdle ? _longIdleIo : _shortIdleIo)
          .post(
            uri,
            headers: {
              'accept': '*/*',
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
              'origin': 'https://novelai.net',
              'referer': 'https://novelai.net/',
            },
            body: jsonEncode({
              'image': imageBase64,
              'information_extracted': infoExtracted,
              'model': model,
            }),
          )
          .timeout(const Duration(seconds: 120));
    } catch (e) {
      throw NaiException(l10nNow.vibeEncodeFailed(friendlyError(e)));
    }
    if (resp.statusCode != 200) {
      throw NaiException(_errorText(resp), status: resp.statusCode);
    }
    return base64Encode(resp.bodyBytes);
  }

  String _errorText(http.Response r) => _errorTextRaw(r.body, r.statusCode);

  String _errorTextRaw(String body, int code) {
    try {
      final j = jsonDecode(body);
      if (j is Map && j['message'] is String) return j['message'] as String;
      // OpenAI 风格:{"error": {"message": …}}
      final e = j is Map ? j['error'] : null;
      if (e is Map && e['message'] is String) return e['message'] as String;
    } catch (_) {}
    return switch (code) {
      401 => l10nNow.http401,
      402 => l10nNow.http402,
      429 => l10nNow.http429,
      _ => l10nNow.httpFailed(code),
    };
  }
}

Future<EncodedNaiBody> _encodeNaiBodyInIsolate(
  Map<String, dynamic> body, {
  required bool multipart,
  Uint8List? cacheSecret,
  Set<String> knownCacheKeys = const {},
}) => Isolate.run(
  () => encodeNaiBodyWithCache(
    body,
    multipart: multipart,
    cacheSecret: cacheSecret,
    knownCacheKeys: knownCacheKeys,
  ),
);

/// 线性预校验 msgpack 载荷边界与容器嵌套深度。
@visibleForTesting
bool isValidMsgpackFrame(Uint8List bytes, {int maxDepth = 16}) {
  if (bytes.isEmpty) return false;
  final bd = ByteData.sublistView(bytes);
  final len = bytes.length;
  var off = 0;
  final stack = <int>[1];
  var needed = 1;

  bool skip(int n) {
    if (n < 0 || n > (len - off) - needed) return false;
    off += n;
    return true;
  }

  while (stack.isNotEmpty) {
    if (stack.last == 0) {
      stack.removeLast();
      continue;
    }
    if (off >= len) return false;
    stack[stack.length - 1]--;
    needed--;

    final b = bytes[off++];
    final rem = len - off;

    if (b <= 0x7f || b >= 0xe0) {
      continue;
    } else if (b <= 0x8f) {
      if (stack.length > maxDepth) return false;
      final n = b & 0x0f;
      if (n > 0) {
        final items = n * 2;
        if (items > rem - needed) return false;
        stack.add(items);
        needed += items;
      }
    } else if (b <= 0x9f) {
      if (stack.length > maxDepth) return false;
      final n = b & 0x0f;
      if (n > 0) {
        if (n > rem - needed) return false;
        stack.add(n);
        needed += n;
      }
    } else if (b <= 0xbf) {
      if (!skip(b & 0x1f)) return false;
    } else {
      switch (b) {
        case 0xc0:
        case 0xc2:
        case 0xc3:
          break;
        case 0xc1:
          return false;
        case 0xc4:
        case 0xd9:
          if (rem < 1) return false;
          final n = bytes[off++];
          if (!skip(n)) return false;
        case 0xc5:
        case 0xda:
          if (rem < 2) return false;
          final n = bd.getUint16(off);
          off += 2;
          if (!skip(n)) return false;
        case 0xc6:
        case 0xdb:
          if (rem < 4) return false;
          final n = bd.getUint32(off);
          off += 4;
          if (!skip(n)) return false;
        case 0xc7:
          if (rem < 2) return false;
          final n = bytes[off++];
          off++;
          if (!skip(n)) return false;
        case 0xc8:
          if (rem < 3) return false;
          final n = bd.getUint16(off);
          off += 3;
          if (!skip(n)) return false;
        case 0xc9:
          if (rem < 5) return false;
          final n = bd.getUint32(off);
          off += 5;
          if (!skip(n)) return false;
        case 0xca:
        case 0xce:
        case 0xd2:
          if (!skip(4)) return false;
        case 0xcb:
        case 0xcf:
        case 0xd3:
          if (!skip(8)) return false;
        case 0xcc:
        case 0xd0:
          if (!skip(1)) return false;
        case 0xcd:
        case 0xd1:
          if (!skip(2)) return false;
        case 0xd4:
          if (!skip(2)) return false;
        case 0xd5:
          if (!skip(3)) return false;
        case 0xd6:
          if (!skip(5)) return false;
        case 0xd7:
          if (!skip(9)) return false;
        case 0xd8:
          if (!skip(17)) return false;
        case 0xdc:
          if (rem < 2 || stack.length > maxDepth) return false;
          final n = bd.getUint16(off);
          off += 2;
          if (n > 0) {
            if (n > (len - off) - needed) return false;
            stack.add(n);
            needed += n;
          }
        case 0xdd:
          if (rem < 4 || stack.length > maxDepth) return false;
          final n = bd.getUint32(off);
          off += 4;
          if (n > 0) {
            if (n > (len - off) - needed) return false;
            stack.add(n);
            needed += n;
          }
        case 0xde:
          if (rem < 2 || stack.length > maxDepth) return false;
          final n = bd.getUint16(off);
          off += 2;
          if (n > 0) {
            final items = n * 2;
            if (items > (len - off) - needed) return false;
            stack.add(items);
            needed += items;
          }
        case 0xdf:
          if (rem < 4 || stack.length > maxDepth) return false;
          final n = bd.getUint32(off);
          off += 4;
          if (n > 0) {
            if (n > ((len - off) - needed) ~/ 2) return false;
            final items = n * 2;
            stack.add(items);
            needed += items;
          }
        default:
          return false;
      }
    }
  }
  return true;
}
