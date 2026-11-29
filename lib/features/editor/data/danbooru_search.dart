import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../../../core/auth/secure_storage.dart';

/// DanbooruSearch(SAkizuki/DanbooruSearch,GPL-3.0)的官方在线实例:中英文语义
/// 搜 Danbooru 标签。补全的中文那一路直接问它,问不到再用 Plana 后端的
/// `/api/tags/search`(同一套引擎的代理,词库版本旧一些)。
const kDanbooruSearchBase = 'https://sakizuki-danboorusearch.hf.space';

/// 申请个人 Key 的页面(Hugging Face 账号登录;个人首把、默认额度内自动批准)。
const kDanbooruSearchApplyUrl = '$kDanbooruSearchBase/developer/apply';

/// 不填 Client 时请求头里报的名字。无 Key 调用不校验它,只是让对方知道流量从哪来。
const kDanbooruSearchDefaultClient = 'Plana-iOS';

/// 用户自己的 DanbooruSearch Key(可选)。
///
/// 不填走对方的**公共试用池**:全网无 Key 调用共用每天 15000 点,搜一次 3 点,
/// 北京时间零点重置;忙时无 Key 请求排在持 Key 请求后面。填了 Key 用自己的额度
/// (个人默认 3000 点/日),排队优先。持 Key 调用时 [client] 必须与申请时登记的
/// Client 一字不差,对方校验。
class DanbooruSearchConfig {
  const DanbooruSearchConfig({this.apiKey = '', this.client = ''});

  final String apiKey;
  final String client;

  bool get hasKey => apiKey.trim().isNotEmpty;

  DanbooruSearchConfig copyWith({String? apiKey, String? client}) =>
      DanbooruSearchConfig(
        apiKey: apiKey ?? this.apiKey,
        client: client ?? this.client,
      );

  factory DanbooruSearchConfig.fromJson(Map<String, dynamic> j) =>
      DanbooruSearchConfig(
        apiKey: '${j['apiKey'] ?? ''}'.trim(),
        client: '${j['client'] ?? ''}'.trim(),
      );

  Map<String, dynamic> toJson() => {'apiKey': apiKey, 'client': client};

  @override
  bool operator ==(Object other) =>
      other is DanbooruSearchConfig &&
      other.apiKey == apiKey &&
      other.client == client;

  @override
  int get hashCode => Object.hash(apiKey, client);
}

const _storageKey = 'danbooru_search';

/// Key 是机密,存加密存储(同 AI 助手的联网搜索配置)。
final danbooruSearchConfigProvider =
    AsyncNotifierProvider<DanbooruSearchConfigNotifier, DanbooruSearchConfig>(
      DanbooruSearchConfigNotifier.new,
    );

class DanbooruSearchConfigNotifier extends AsyncNotifier<DanbooruSearchConfig> {
  FlutterSecureStorage get _storage => ref.read(secureStorageProvider);

  @override
  Future<DanbooruSearchConfig> build() async {
    try {
      final raw = await _storage.read(key: _storageKey);
      if (raw == null || raw.isEmpty) return const DanbooruSearchConfig();
      return DanbooruSearchConfig.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return const DanbooruSearchConfig();
    }
  }

  Future<void> set(DanbooruSearchConfig next) async {
    state = AsyncData(next);
    DanbooruSearchApi.resume(); // 换了 Key,之前因为 Key 不对歇着的立刻重试
    try {
      await _storage.write(key: _storageKey, value: jsonEncode(next.toJson()));
    } catch (_) {}
  }
}

/// 最近一次没问成的原因,给设置页的 Key 那一行看。成功一次就清掉。
enum DanbooruSearchProblem { quota, keyRejected, busy, offline }

/// `/api/search` 的客户端。拿不到一律回 null(调用方回落),不抛。
///
/// 对方的限流是全站一盘:无 Key 调用共用一个桶,搜索全站同一时刻只跑一个。
/// 所以碰上限流 / 额度用完 / Key 被拒,这台设备**先歇一阵**再问,歇着的时候
/// 直接回落 —— 每打一个字都去撞 429,既白等又给对方添堵。
class DanbooruSearchApi {
  DanbooruSearchApi(this.config, this._client);

  final DanbooruSearchConfig config;
  final http.Client _client;

  /// 对方搜索是排队的,忙时一两秒常见;再久就不等了(本地结果早已出来)。
  static const timeout = Duration(seconds: 6);

  static DateTime? _pausedUntil;
  static DanbooruSearchProblem? _problem;

  /// 测试与时钟注入。
  static DateTime Function() now = DateTime.now;

  static DanbooruSearchProblem? get lastProblem => _problem;

  /// 歇着的到点时间;没在歇是 null。
  static DateTime? get pausedUntil {
    final p = _pausedUntil;
    return p != null && now().isBefore(p) ? p : null;
  }

  /// 立刻恢复(换了 Key、或测试复位)。
  static void resume() {
    _pausedUntil = null;
    _problem = null;
  }

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    'X-DanbooruSearch-Client': config.client.isNotEmpty
        ? config.client
        : kDanbooruSearchDefaultClient,
    if (config.hasKey) 'Authorization': 'Bearer ${config.apiKey.trim()}',
  };

  /// 语义搜标签。成功回结果数组(每条至少有 `tag`、`cn_name`、`category`、`count`,
  /// 与后端 `/api/tags/search` 同形);用不了回 null。
  Future<List<Map<String, dynamic>>?> search(String query) async {
    final q = query.trim();
    if (q.isEmpty || pausedUntil != null) return null;
    try {
      final r = await _client
          .post(
            Uri.parse('$kDanbooruSearchBase/api/search'),
            headers: _headers,
            body: jsonEncode({
              'query': q,
              // 每个关键词每层召回多少;5 太紧(「长筒袜」只回 4 条),15 够补全用
              'top_k': 15,
              'limit': 60,
              'show_nsfw': true,
              'use_segmentation': true,
              'target_categories': ['General', 'Character', 'Copyright'],
            }),
          )
          .timeout(timeout);
      if (r.statusCode != 200) {
        _pauseFor(r);
        return null;
      }
      final j = jsonDecode(utf8.decode(r.bodyBytes));
      final results = j is Map ? j['results'] : null;
      if (results is! List) return null;
      _problem = null;
      return [
        for (final e in results)
          if (e is Map) e.cast<String, dynamic>(),
      ];
    } catch (_) {
      // 断网、超时、对方重启:歇 20 秒,这段时间中文直接走后端 / 本地
      _pause(const Duration(seconds: 20), DanbooruSearchProblem.offline);
      return null;
    }
  }

  void _pauseFor(http.Response r) {
    String detail = '';
    try {
      final j = jsonDecode(utf8.decode(r.bodyBytes));
      if (j is Map) detail = '${j['detail'] ?? ''}';
    } catch (_) {}
    if (r.statusCode == 401 || r.statusCode == 403) {
      // Key 不对 / Client 对不上 / 被停用。对方不会退回匿名池,换 Key 前一直这样
      _pause(const Duration(minutes: 10), DanbooruSearchProblem.keyRejected);
    } else if (r.statusCode == 429 && detail.contains('quota')) {
      // 当日额度用完:到北京时间零点才恢复
      _pausedUntil = nextBeijingMidnight(now());
      _problem = DanbooruSearchProblem.quota;
    } else {
      final retry = int.tryParse(r.headers['retry-after'] ?? '');
      _pause(
        Duration(seconds: (retry ?? 30).clamp(5, 300)),
        DanbooruSearchProblem.busy,
      );
    }
  }

  static void _pause(Duration d, DanbooruSearchProblem why) {
    _pausedUntil = now().add(d);
    _problem = why;
  }
}

/// [t] 之后的下一个北京时间(UTC+8)零点。对方的日额度按它重置。
DateTime nextBeijingMidnight(DateTime t) {
  final bj = t.toUtc().add(const Duration(hours: 8));
  final next = DateTime.utc(bj.year, bj.month, bj.day + 1);
  return next.subtract(const Duration(hours: 8));
}
