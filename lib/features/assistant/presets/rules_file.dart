/// 规则文件:YAML,段落写法与服务端预设文件一致(name / when / content: |),两边的段可以
/// 直接互相复制;导入时也认一整份服务端预设文件,只取其中 group: rules 那段。
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:yaml/yaml.dart';

import '../../../l10n/l10n.dart';
import 'preset_rule.dart';

const _fileFormat = 'plana-rules';

/// 导入时给工具层留的余量:发出去的是「预设 + 工具层」,整份还得在服务端上限里。
const _toolLayerReserveChars = 6000;

/// 规则文件最大输入体积(5 MiB)、YAML 解析最大递归深度与节点预算。
const _maxRulesInputBytes = 5 * 1024 * 1024;
const _maxYamlDepth = 32;
const _maxYamlNodes = 50000;

class _YamlLimitError implements Exception {
  const _YamlLimitError(this.message);

  final String message;
}

class _YamlBudget {
  int nodes = 0;

  void visit() {
    if (++nodes > _maxYamlNodes) {
      throw const _YamlLimitError('文件结构过于庞大');
    }
  }
}

/// 改完的规则是否超限(同导入的门槛),没超返回 null。
String? rulesEditLimitError(List<PresetRule> rules) =>
    rulesLimitError(rules, reserveChars: _toolLayerReserveChars);

/// 读出来的规则文件。名字、作者、模型文件里可能没写(比如一整份服务端预设),
/// 由导入界面让用户补上。
class RulesFile {
  const RulesFile({
    required this.name,
    required this.author,
    required this.models,
    required this.rules,
  });

  final String name;
  final String author;
  final Set<RulesFamily> models;
  final List<PresetRule> rules;
}

/// 预设 → 文件文本。
String encodeRulesFile({
  required String name,
  required String author,
  required Set<RulesFamily> models,
  required List<PresetRule> rules,
}) {
  final b = StringBuffer()
    ..writeln(l10nNow.rulesHeader1)
    ..writeln(l10nNow.rulesHeader2)
    ..writeln(l10nNow.rulesHeader3)
    ..writeln(l10nNow.rulesHeader4)
    ..writeln('format: $_fileFormat')
    ..writeln('version: 2')
    // 名字、作者用 JSON 字符串写:JSON 的双引号串本身就是合法 YAML,
    // 里面带冒号、井号也不会被读歪
    ..writeln('name: ${jsonEncode(name)}')
    ..writeln('author: ${jsonEncode(author)}')
    ..writeln(
      'models: [${[for (final m in RulesFamily.values)
        if (models.contains(m)) m.name].join(', ')}]',
    )
    ..writeln('sections:');
  for (final r in rules) {
    b.writeln('  - name: ${jsonEncode(r.name)}');
    if (r.when.isNotEmpty) b.writeln('    when: ${jsonEncode(r.when)}');
    if (!r.enabled) b.writeln('    enabled: false');
    final lines = r.content.split('\n');
    // 第一行以空格开头时必须写缩进指示符,否则 YAML 会把那几个空格当成缩进吃掉
    final firstIndented = lines
        .firstWhere((l) => l.trim().isNotEmpty, orElse: () => '')
        .startsWith(RegExp(r'\s'));
    b.writeln('    content: |${firstIndented ? '2' : ''}');
    for (final l in lines) {
      b.writeln(l.isEmpty ? '' : '      $l');
    }
  }
  return b.toString();
}

Object? _plainDocValue(
  Object? v,
  Set<Object> active,
  _YamlBudget budget,
  int depth,
) {
  budget.visit();
  if (depth > _maxYamlDepth) {
    throw const _YamlLimitError('嵌套层级过深');
  }
  if (v is Map) {
    if (!active.add(v)) {
      throw const _YamlLimitError('检测到循环引用');
    }
    try {
      return <String, Object?>{
        for (final e in v.entries)
          '${e.key}': _plainDocValue(e.value, active, budget, depth + 1),
      };
    } finally {
      active.remove(v);
    }
  }
  if (v is List) {
    if (!active.add(v)) {
      throw const _YamlLimitError('检测到循环引用');
    }
    try {
      return [
        for (final e in v) _plainDocValue(e, active, budget, depth + 1),
      ];
    } finally {
      active.remove(v);
    }
  }
  return v;
}

({Object? doc, String? yamlError, int? yamlLine}) _parseRawRulesDoc(
  String text,
) {
  if (text.length > _maxRulesInputBytes) {
    return (doc: null, yamlError: '文件过大', yamlLine: null);
  }
  Object? doc;
  // 酒馆预设是 JSON,动辄几十万字:先按 JSON 读,比 YAML 解析器快得多
  if (text.trimLeft().startsWith('{')) {
    try {
      doc = jsonDecode(text);
    } on FormatException {
      doc = null;
    }
  }
  if (doc != null) return (doc: doc, yamlError: null, yamlLine: null);
  try {
    final loaded = loadYaml(text);
    return (
      doc: _plainDocValue(loaded, Set<Object>.identity(), _YamlBudget(), 0),
      yamlError: null,
      yamlLine: null,
    );
  } on _YamlLimitError catch (e) {
    return (doc: null, yamlError: e.message, yamlLine: null);
  } on YamlException catch (e) {
    return (doc: null, yamlError: e.message, yamlLine: e.span?.start.line);
  }
}

RulesFile _decodeRulesDoc(
  ({Object? doc, String? yamlError, int? yamlLine}) parsed, {
  String fileName = '',
}) {
  if (parsed.yamlError != null) {
    final line = parsed.yamlLine;
    throw FormatException(
      line == null
          ? l10nNow.badFileFormat(parsed.yamlError!)
          : l10nNow.badFileFormatLine(line + 1, parsed.yamlError!),
    );
  }
  final doc = parsed.doc;
  if (doc is! Map) throw FormatException(l10nNow.noSections);
  final base = fileName.replaceFirst(RegExp(r'\.[^.]*$'), '').trim();

  if (doc['sections'] is! List && doc['prompts'] is List) {
    final rules = _sillyTavernRules(doc);
    if (rules.isEmpty) throw FormatException(l10nNow.noUsableRules);
    final err = rulesLimitError(rules, reserveChars: _toolLayerReserveChars);
    if (err != null) throw FormatException(err);
    // 酒馆预设里没有名字、作者,也不分 NAI 模型:名字用文件名,模型让用户选
    return RulesFile(name: base, author: '', models: const {}, rules: rules);
  }

  final sections = doc['sections'];
  if (sections is! List) throw FormatException(l10nNow.noSections);

  // 带 group 字段的是一整份服务端预设:只取规则主体那段,外壳不要
  final isServerPreset = sections.any(
    (s) => s is Map && s.containsKey('group'),
  );
  final rules = <PresetRule>[];
  for (final s in sections) {
    if (s is! Map) continue;
    if (isServerPreset && '${s['group'] ?? ''}'.trim() != 'rules') continue;
    // 工具层 app 自带:服务端预设里标了 layer: tools 的、以及老文件里同名的那段都不要
    if ('${s['layer'] ?? ''}'.trim() == 'tools') continue;
    final rule = PresetRule.fromJson(s);
    if (rule == null || rule.name == kToolLayerName) continue;
    rules.add(rule);
  }
  if (rules.isEmpty) throw FormatException(l10nNow.noUsableRules);
  final err = rulesLimitError(rules, reserveChars: _toolLayerReserveChars);
  if (err != null) throw FormatException(err);

  var models = decodeModels(doc['models']);
  if (models.isEmpty) models = decodeModels(doc['model']); // v1
  if (models.isEmpty && isServerPreset) {
    // prompts_nai5.yaml / prompts_nai45.yaml 这类:按文件名认
    final m = RegExp(r'nai(45|5)(?![0-9])').firstMatch(base.toLowerCase());
    if (m != null) models = decodeModels('nai${m.group(1)}');
  }
  return RulesFile(
    name: '${doc['name'] ?? ''}'.trim().isNotEmpty
        ? '${doc['name']}'.trim()
        : base,
    author: '${doc['author'] ?? ''}'.trim(),
    models: models,
    rules: rules,
  );
}

/// 文件文本 → 规则文件。认四种:本 app 导出的预设(v2)、上一版导出的无名规则
/// (v1,只有一个 `model`)、一整份服务端预设,以及酒馆(SillyTavern)的对话补全预设。
///
/// [fileName] 用来补缺:文件里没写名字就用文件名;服务端预设文件名里带着
/// `nai5` / `nai45`,顺手认出支持的模型。
RulesFile decodeRulesFile(String text, {String fileName = ''}) =>
    _decodeRulesDoc(_parseRawRulesDoc(text), fileName: fileName);

/// 后台 isolate 解析规则文本,避免大体积 YAML / 酒馆 JSON 阻塞 UI 线程。
Future<RulesFile> decodeRulesFileAsync(
  String text, {
  String fileName = '',
}) async {
  final parsed = await Isolate.run(() => _parseRawRulesDoc(text));
  return _decodeRulesDoc(parsed, fileName: fileName);
}

/// 后台 isolate 解码 UTF-8 并解析规则字节。UTF-8 损坏抛非 FormatException 以便区分提示。
Future<RulesFile> decodeRulesBytesAsync(
  Uint8List bytes, {
  String fileName = '',
}) async {
  if (bytes.length > _maxRulesInputBytes) {
    return _decodeRulesDoc(
      (doc: null, yamlError: '文件过大', yamlLine: null),
      fileName: fileName,
    );
  }
  final ttd = TransferableTypedData.fromList([bytes]);
  final res = await Isolate.run(() {
    final String text;
    try {
      text = utf8.decode(ttd.materialize().asUint8List());
    } catch (_) {
      return (utf8Bad: true, parsed: null);
    }
    return (utf8Bad: false, parsed: _parseRawRulesDoc(text));
  });
  if (res.utf8Bad || res.parsed == null) {
    throw StateError('invalid utf8');
  }
  return _decodeRulesDoc(res.parsed!, fileName: fileName);
}

/// 酒馆全局那份提示词顺序的 character_id(不跟角色卡走的那份)。
const _stGlobalOrderId = '100001';

/// 酒馆的注释宏 `{{// …}}`:酒馆发出去前会删掉,这里也删。
final _stComment = RegExp(r'\{\{//[\s\S]*?\}\}');

/// 酒馆对话补全预设 → 段落:`prompts` 里一条提示词一段,顺序和开关按 `prompt_order`
/// (优先全局那份,没有就取条目最多的一份,都没有按 `prompts` 原顺序)。
/// 占位条目(marker:聊天记录、角色卡、世界书这类由酒馆现填的)和空条目跳过;
/// 注释宏删掉,`{{char}}` 这类别的宏原样留着。
List<PresetRule> _sillyTavernRules(Map doc) {
  final byId = <String, Map>{};
  final all = <Map>[];
  for (final p in doc['prompts'] as List) {
    if (p is! Map) continue;
    all.add(p);
    final id = '${p['identifier'] ?? ''}';
    if (id.isNotEmpty) byId[id] = p;
  }
  final orders = [
    if (doc['prompt_order'] case final List l)
      for (final o in l)
        if (o is Map && o['order'] is List) o,
  ];
  final List<(Map, bool)> seq;
  if (orders.isEmpty) {
    seq = [for (final p in all) (p, p['enabled'] != false)];
  } else {
    final pick =
        orders
            .where((o) => '${o['character_id']}' == _stGlobalOrderId)
            .firstOrNull ??
        orders.reduce(
          (a, b) =>
              (b['order'] as List).length > (a['order'] as List).length ? b : a,
        );
    seq = [
      for (final e in pick['order'] as List)
        if (e is Map)
          if (byId['${e['identifier'] ?? ''}'] case final p?)
            (p, e['enabled'] != false),
    ];
  }
  return [
    for (final (p, on) in seq)
      if (p['marker'] != true)
        if (PresetRule.fromJson({
              'name': '${p['name'] ?? ''}'.trim().isNotEmpty
                  ? p['name']
                  : p['identifier'],
              'content': '${p['content'] ?? ''}'.replaceAll(_stComment, ''),
              'enabled': on,
            })
            case final r?)
          if (r.name != kToolLayerName) r,
  ];
}
