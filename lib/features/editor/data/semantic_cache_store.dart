import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../core/store/atomic_file.dart';
import 'suggestions.dart';

/// 中文在线语义搜索(DanbooruSearch / 后端代理)的结果在本机存一份。
///
/// 对方的免费额度是全网共享的,同一个词问过一次就不该再花额度:重开 App、
/// 换个提示词再打「银发」,直接用存下的。只存问成了的;按最近用到的先后
/// 留 [cap] 条,存满 [ttl] 就作废重问(对方的词库偶尔会更新)。
class SemanticCacheStore {
  SemanticCacheStore(Directory root)
    : _file = File(
        '${root.path}${Platform.pathSeparator}tag_semantic_cache.json',
      );

  final File _file;

  /// 查询词(小写)→ (存下的时刻, 结果)。插入序即新旧序,末尾最新。
  final _entries = <String, ({DateTime at, List<Suggestion> rows})>{};

  Timer? _debounce;
  bool _dirty = false;
  Future<void> _chain = Future.value();

  static const cap = 2000;
  static const ttl = Duration(days: 30);

  /// 测试注入时钟。
  DateTime Function() now = DateTime.now;

  /// 排队中的写全部落盘(测试用)。
  Future<void> get idle => _chain;

  int get length => _entries.length;

  Future<void> load() async {
    try {
      if (!await _file.exists()) return;
      final j = jsonDecode(await _file.readAsString());
      if (j is! Map) return;
      for (final e in j.entries) {
        final v = e.value;
        if (e.key is! String || v is! Map) continue;
        final at = DateTime.fromMillisecondsSinceEpoch(
          (v['t'] as num?)?.toInt() ?? 0,
        );
        final rows = v['r'];
        if (rows is! List) continue;
        _entries[e.key as String] = (
          at: at,
          rows: [for (final r in rows) ?_decode(r)],
        );
      }
    } catch (_) {}
  }

  /// 存过且没过期的结果;没有回 null。用到一次就挪到最新,免得被挤掉。
  List<Suggestion>? get(String key) {
    final hit = _entries[key];
    if (hit == null) return null;
    if (now().difference(hit.at) > ttl) {
      _entries.remove(key);
      _touch();
      return null;
    }
    _entries
      ..remove(key)
      ..[key] = hit;
    // 注音层 / 词条栏的反查跟着回填,跟刚问回来一样
    for (final s in hit.rows) {
      cacheTagMeta(s.text, trans: s.trans, count: s.count);
    }
    return hit.rows;
  }

  /// 记下一次问成了的结果(空结果也记:同一个词再问也是空),稍后落盘。
  void put(String key, List<Suggestion> rows) {
    _entries
      ..remove(key)
      ..[key] = (at: now(), rows: rows);
    while (_entries.length > cap) {
      _entries.remove(_entries.keys.first);
    }
    _touch();
  }

  void _touch() {
    _dirty = true;
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 3), flush);
  }

  /// 有改动就立即落盘(退后台时调)。
  void flush() {
    _debounce?.cancel();
    _debounce = null;
    if (!_dirty) return;
    _dirty = false;
    final payload = jsonEncode({
      for (final e in _entries.entries)
        e.key: {
          't': e.value.at.millisecondsSinceEpoch,
          'r': [for (final s in e.value.rows) _encode(s)],
        },
    });
    _chain = _chain
        .then((_) => writeStringAtomic(_file, payload))
        .catchError((Object _) {});
  }

  static List<Object?> _encode(Suggestion s) => [
    s.text,
    s.kind.name,
    s.trans,
    s.count,
  ];

  static Suggestion? _decode(Object? r) {
    if (r is! List || r.length < 4) return null;
    final text = r[0], kind = r[1], trans = r[2], count = r[3];
    if (text is! String || text.isEmpty || kind is! String) return null;
    return Suggestion(
      text: text,
      kind: SuggestionKind.values.asNameMap()[kind] ?? SuggestionKind.tag,
      trans: trans is String ? trans : null,
      count: count is num ? count.toInt() : 0,
    );
  }
}
