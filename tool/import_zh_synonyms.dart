/// 由 DanbooruSearch 的建库产物生成离线词库的中文同义词表 `assets/danbooru_zh.tsv`,
/// 之后再跑 `dart run tool/build_tag_index.dart` 编进包的索引。
///
///     dart run tool/import_zh_synonyms.dart          # 下载钉死的上游版本(校验 SHA-256)
///     dart run tool/import_zh_synonyms.dart <csv>    # 用本地文件(同样校验)
///
/// 上游:SAkizuki/DanbooruSearch(Hugging Face Space,GPL-3.0,与本项目同许可)的
/// `origin_database/tags_enhanced.csv`。列序 `name,cn_name,wiki,post_count,category,nsfw`,
/// 4.8 万行(一般 / 角色 / 作品),`cn_name` 是逗号连起来的几个中文叫法 ——
/// `white_hair` 是「白发,银发,发色」,`grey_hair` 是「灰发,银发,发色」。
///
/// 离线词库(`danbooru.tsv`)每个 tag 只有一个译名,打「银发」就只能捞到名字里
/// 带这两个字的冷门角色;补上这些叫法,本地也能联想出 white_hair / grey_hair。
///
/// 口径:
///  - 只收 `danbooru.tsv` 里有的 tag(按正名对,上游与本地都是下划线形态);
///  - 叫法要含汉字;与本地译名首段相同的不重复收;
///  - **太泛的不收**:同一个叫法挂在 20 个及以上 tag 上的(「角色」「游戏」「服装」
///    「原神」),那是上游给的分类词,不是这个 tag 的名字。本地译名里本来就带作品名
///    的(「甘雨 (原神)」),照样能按子串搜到;
///  - 行序跟 `danbooru.tsv`(热度降序),格式 `tag<TAB>叫法1,叫法2`。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:plana_app/features/editor/data/suggestions.dart'
    show firstTransSegment;
import 'package:plana_app/features/editor/data/tag_index.dart'
    show kTagTsv, kTagZhTsv;

const _url =
    'https://huggingface.co/spaces/SAkizuki/DanbooruSearch/resolve/'
    '324bc30509f26153acc3a2b310f572dba3026321/origin_database/tags_enhanced.csv';
const _sha256 =
    '1ca0999176a1e2ad42c365ae61a235d9ed5131e6a47923130556385b7cea14fb';

/// 同一个叫法挂在这么多 tag 上就算分类词,不收。
const _genericAt = 20;

/// 叫法最长字节数(索引里按 u8 存长度)。
const _maxBytes = 120;

final _cjk = RegExp(r'[㐀-鿿]');

Future<void> main(List<String> args) async {
  final bytes = args.isEmpty
      ? await _download(_url)
      : await File(args.first).readAsBytes();
  final digest = sha256.convert(bytes).toString();
  if (digest != _sha256) {
    stderr.writeln('SHA-256 不符:$digest(期望 $_sha256)');
    exit(1);
  }

  final lines = const LineSplitter().convert(utf8.decode(bytes));
  final header = _csvFields(lines.first);
  final nameAt = header.indexOf('name');
  final cnAt = header.indexOf('cn_name');
  if (nameAt < 0 || cnAt < 0) {
    stderr.writeln('上游列名变了:$header');
    exit(1);
  }

  final names = <String, List<String>>{};
  final uses = <String, int>{};
  for (final line in lines.skip(1)) {
    if (line.isEmpty) continue;
    final f = _csvFields(line);
    if (f.length <= cnAt) continue;
    final tag = f[nameAt].trim().toLowerCase();
    if (tag.isEmpty) continue;
    final cn = <String>{
      for (final s in f[cnAt].split(','))
        if (s.trim().isNotEmpty) s.trim(),
    };
    names[tag] = cn.toList();
    for (final s in cn) {
      uses[s] = (uses[s] ?? 0) + 1;
    }
  }

  final out = StringBuffer();
  var rows = 0, kept = 0;
  for (final line in const LineSplitter().convert(
    File(kTagTsv).readAsStringSync(),
  )) {
    final f = line.split('\t');
    if (f.length < 2) continue;
    final tag = f[0].trim().toLowerCase();
    final cn = names.remove(tag);
    if (cn == null) continue;
    final own = firstTransSegment(
      f.length > 2 && f[2].isNotEmpty ? f[2] : null,
      tag: tag,
    );
    final syn = [
      for (final s in cn)
        if (_cjk.hasMatch(s) &&
            s != own &&
            (uses[s] ?? 0) < _genericAt &&
            utf8.encode(s).length <= _maxBytes)
          s,
    ];
    if (syn.isEmpty) continue;
    out
      ..write(tag)
      ..write('\t')
      ..write(syn.join(','))
      ..write('\n');
    rows++;
    kept += syn.length;
  }
  File(kTagZhTsv).writeAsStringSync(out.toString());
  stdout.writeln(
    '$kTagZhTsv  $rows 行 · $kept 个叫法;上游有 ${names.length} 个 tag 本地没有。'
    '接着跑 dart run tool/build_tag_index.dart',
  );
}

Future<List<int>> _download(String url) async {
  // 认 HTTP(S)_PROXY:Dart 的 HttpClient 默认直连,不读环境变量
  final client = HttpClient()..findProxy = HttpClient.findProxyFromEnvironment;
  try {
    var uri = Uri.parse(url);
    // Hugging Face 的 resolve 会 302 到 CDN,手动跟,免得代理环境下丢头
    for (var hop = 0; hop < 5; hop++) {
      final req = await client.getUrl(uri);
      req.followRedirects = false;
      final resp = await req.close();
      if (resp.isRedirect) {
        final loc = resp.headers.value(HttpHeaders.locationHeader);
        await resp.drain<void>();
        if (loc == null) break;
        uri = uri.resolve(loc);
        continue;
      }
      if (resp.statusCode != 200) {
        stderr.writeln('下载失败:HTTP ${resp.statusCode}');
        exit(1);
      }
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
      }
      return bytes;
    }
    stderr.writeln('下载失败:重定向太多');
    exit(1);
  } finally {
    client.close();
  }
}

/// 一行 CSV → 字段(RFC 4180:双引号包裹、`""` 转义)。上游没有跨行字段,
/// 逐行解析即可。
List<String> _csvFields(String line) {
  final out = <String>[];
  final sb = StringBuffer();
  var quoted = false;
  for (var i = 0; i < line.length; i++) {
    final c = line[i];
    if (quoted) {
      if (c != '"') {
        sb.write(c);
      } else if (i + 1 < line.length && line[i + 1] == '"') {
        sb.write('"');
        i++;
      } else {
        quoted = false;
      }
    } else if (c == '"') {
      quoted = true;
    } else if (c == ',') {
      out.add(sb.toString());
      sb.clear();
    } else {
      sb.write(c);
    }
  }
  out.add(sb.toString());
  return out;
}
