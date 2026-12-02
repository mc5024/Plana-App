// AI 助手升级成 agent 之后新加的几道闸:尺寸只在免费档里自己定、花点数要授权、
// 连续出图、编辑范围、联网搜索。闸都在本机,这里逐条钉住。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:markdown/markdown.dart' as md;

import 'package:plana_app/features/assistant/application/assistant_controller.dart';
import 'package:plana_app/features/assistant/assistant_settings.dart'
    show ThinkLevel;
import 'package:plana_app/features/assistant/application/proposal_service.dart';
import 'package:plana_app/features/assistant/domain/agent_event.dart';
import 'package:plana_app/features/assistant/domain/agent_result.dart';
import 'package:plana_app/features/assistant/domain/agent_scope.dart';
import 'package:plana_app/features/assistant/domain/conversation.dart';
import 'package:plana_app/features/assistant/domain/turn_request.dart';
import 'package:plana_app/features/assistant/domain/usage.dart';
import 'package:plana_app/features/assistant/llm/llm_provider.dart';
import 'package:plana_app/features/assistant/protocol/reply_parser.dart';
import 'package:plana_app/features/assistant/runtime/local_runtime.dart';
import 'package:plana_app/features/assistant/runtime/placeholders.dart';
import 'package:plana_app/features/assistant/runtime/prompt_assets.dart';
import 'package:plana_app/features/assistant/runtime/prompt_composer.dart';
import 'package:plana_app/features/assistant/tools/ask_tool.dart';
import 'package:plana_app/features/assistant/tools/tool_registry.dart';
import 'package:plana_app/features/assistant/tools/tool_settings.dart';
import 'package:plana_app/features/assistant/tools/tool_context.dart';
import 'package:plana_app/features/assistant/tools/web_search.dart';
import 'package:plana_app/features/assistant/tools/web_tool.dart';
import 'package:plana_app/features/assistant/widgets/ask_card.dart';
import 'package:plana_app/features/assistant/widgets/inline_images.dart';
import 'package:plana_app/features/assistant/widgets/markdown_view.dart';
import 'package:plana_app/features/assistant/widgets/proposal_actions.dart';
import 'package:plana_app/features/assistant/widgets/reply_body.dart';
import 'package:plana_app/features/assistant/widgets/result_strip.dart';
import 'package:plana_app/features/assistant/widgets/tag_diff.dart';
import 'package:plana_app/features/assistant/prompt_diff.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/util/nai_tokenizer.dart';
import 'package:image/image.dart' as img;
import 'package:plana_app/features/gallery/gallery_state.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/generate_state.dart';
import 'package:plana_app/features/generate/prompt_sections.dart';
import 'package:plana_app/features/shell/shell_state.dart';
import 'package:plana_app/l10n/app_localizations.dart';

PromptTexts _texts() =>
    PromptTexts.parse(File('assets/prompts/texts.yaml').readAsStringSync());

Map<String, dynamic>? _draw(String body) =>
    parseReply('好的\n```nai_draw\n$body\n```', _texts()).draw;

/// 记下每一跳的请求,按顺序回预设好的话(回完了就重复最后一句)。
class _ScriptedLlm implements LlmProvider {
  _ScriptedLlm(this.replies);

  final List<String> replies;
  final requests = <LlmRequest>[];

  @override
  LlmCapabilities get capabilities =>
      const LlmCapabilities(streaming: false, thinking: false);

  @override
  String? thinkNote(ThinkLevel level) => null;

  @override
  Stream<LlmText> chat(
    LlmRequest request, {
    required http.Client client,
    bool stream = true,
    Duration? timeout,
    void Function(TokenUsage usage)? onUsage,
  }) async* {
    requests.add(request);
    final i = requests.length - 1;
    yield (
      text: replies[i < replies.length ? i : replies.length - 1],
      reasoning: '',
    );
  }
}

void main() {
  group('尺寸怎么读', () {
    test('名字、宽x高、分开写的宽高都认', () {
      expect(parseDrawSize('Portrait'), (832, 1216));
      expect(parseDrawSize('landscape'), (1216, 832));
      expect(parseDrawSize('832x1216'), (832, 1216));
      expect(parseDrawSize('1024×1024'), (1024, 1024));
      expect(parseDrawSize(null, width: 900, height: '1200'), (896, 1216));
      expect(parseDrawSize('huge'), isNull);
    });

    test('超出像素预算的按比例缩回来,不让生成端拒', () {
      final (w, h) = parseDrawSize('3072x3072')!;
      expect(w * h, lessThanOrEqualTo(1024 * 3072));
    });

    test('免费档以 1024×1024 像素为界', () {
      expect(isFreeSize(832, 1216), isTrue);
      expect(isFreeSize(1024, 1024), isTrue);
      expect(isFreeSize(1024, 1536), isFalse);
    });
  });

  group('出图块里的尺寸 / 张数 / 变体', () {
    test('size 规整成宽x高,count 夹在上限内', () {
      final d = _draw(
        '{"positive": "1girl", "size": "Portrait", "count": 99}',
      )!;
      expect(d['size'], '832x1216');
      expect(d['count'], kMaxAgentBatch);
    });

    test('认不出的 size 扔掉,不让模型为它重写', () {
      final d = _draw('{"positive": "1girl", "size": "big please"}')!;
      expect(d.containsKey('size'), isFalse);
    });

    test('变体缺的字段从本体补齐,只写一串的当正向', () {
      final d = _draw('''
{"positive": "1girl, smile", "negative": "lowres",
 "variants": [{"positive": "1girl, crying"}, "1girl, angry"]}''')!;
      final vs = d['variants'] as List;
      expect(vs, hasLength(2));
      expect(vs[0]['negative'], 'lowres');
      expect(vs[1]['positive'], '1girl, angry');
    });

    test('变体里各自写的 size / count 不算:一批图一个尺寸', () {
      final d = _draw(
        '''
{"positive": "1girl", "variants": [{"positive": "a", "size": "1536x1536", "count": 3}]}''',
      )!;
      final v = (d['variants'] as List).single as Map;
      expect(v.containsKey('size'), isFalse);
      expect(v.containsKey('count'), isFalse);
    });

    test('变体里的画师占位符也会展开', () {
      final texts = drawTexts({
        'positive': 'a',
        'variants': [
          {'positive': 'b'},
        ],
      }).toList();
      expect(texts, containsAll(['a', 'b']));
    });
  });

  group('提议:授权与连出', () {
    test('免费尺寸直接用', () {
      const p = DrawProposal(positive: '1girl', width: 832, height: 1216);
      expect(p.paidSize, isFalse);
      expect(p.effectiveSize, (832, 1216));
    });

    test('收费尺寸没点允许时按同比例缩回免费档', () {
      const p = DrawProposal(
        positive: '1girl',
        width: 1024,
        height: 1536,
        approval: Approval.pending,
      );
      final (w, h) = p.effectiveSize!;
      expect(isFreeSize(w, h), isTrue);
      expect(p.copyWith(approval: Approval.declined).effectiveSize, (w, h));
      expect(p.copyWith(approval: Approval.approved).effectiveSize, (
        1024,
        1536,
      ));
    });

    test('锁了尺寸就不碰', () {
      const p = DrawProposal(
        positive: '1girl',
        width: 832,
        height: 1216,
        locked: {AgentField.size},
      );
      expect(p.effectiveSize, isNull);
    });

    test('总张数 = 画面数 × 张数;锁了连出只出一张', () {
      const p = DrawProposal(
        positive: 'a',
        count: 3,
        variants: [
          DrawProposal(positive: 'b'),
          DrawProposal(positive: 'c'),
        ],
      );
      expect(p.total, 9);
      expect(p.frames, hasLength(3));
      const locked = DrawProposal(
        positive: 'a',
        count: 3,
        locked: {AgentField.batch},
      );
      expect(locked.total, 1);
    });

    test('变体跟着本体的尺寸、锁和授权', () {
      const p = DrawProposal(
        positive: 'a',
        width: 1024,
        height: 1536,
        approval: Approval.approved,
        locked: {AgentField.negative},
        variants: [DrawProposal(positive: 'b')],
      );
      expect(p.frames, hasLength(2));
      for (final f in p.frames) {
        expect(f.effectiveSize, (1024, 1536));
        expect(f.isLocked(AgentField.negative), isTrue);
      }
    });

    List<String> positives(DrawProposal p) => [
      for (final f in p.frames) f.positive,
    ];

    test('本体就是第 1 个画面:要 3 张写成外层 + 2 个变体,3 张都出', () {
      const p = DrawProposal(
        positive: '1girl, smile',
        negative: 'lowres',
        variants: [
          DrawProposal(positive: '1girl, crying', negative: 'lowres'),
          DrawProposal(positive: '1girl, angry', negative: 'lowres'),
        ],
      );
      expect(positives(p), ['1girl, smile', '1girl, crying', '1girl, angry']);
      expect(p.total, 3);
      expect(p.isBatch, isTrue);
      // 只有一个变体也是两张,不是只出那个变体
      const two = DrawProposal(
        positive: 'a',
        variants: [DrawProposal(positive: 'b')],
      );
      expect(positives(two), ['a', 'b']);
      expect(two.isBatch, isTrue);
    });

    test('本体照抄了某个变体就只算一次:先后、空白、负面不同都不算另一张', () {
      const copied = DrawProposal(
        positive: '1girl, smile',
        negative: 'lowres',
        variants: [
          DrawProposal(positive: 'smile,1girl ', negative: 'blurry'),
          DrawProposal(positive: '1girl, crying'),
          DrawProposal(positive: '1girl, angry'),
        ],
      );
      expect(positives(copied), [
        'smile,1girl ',
        '1girl, crying',
        '1girl, angry',
      ]);
      // 抄的不是第一个也认得出,画面顺序照变体
      const middle = DrawProposal(
        positive: 'b',
        variants: [
          DrawProposal(positive: 'a'),
          DrawProposal(positive: 'b'),
        ],
      );
      expect(positives(middle), ['a', 'b']);
      // 正向一样、角色不一样:是另一张
      const chars = DrawProposal(
        positive: '2girls',
        characters: [AgentCharacter(name: 'A', positive: 'smile')],
        variants: [
          DrawProposal(
            positive: '2girls',
            characters: [AgentCharacter(name: 'A', positive: 'crying')],
          ),
        ],
      );
      expect(chars.frames, hasLength(2));
      // 角色一样、只挪了站位:也是另一张
      const moved = DrawProposal(
        positive: '2girls',
        characters: [
          AgentCharacter(name: 'A', positive: 'smile', position: '0.3,0.5'),
        ],
        variants: [
          DrawProposal(
            positive: '2girls',
            characters: [
              AgentCharacter(name: 'A', positive: 'smile', position: '0.7,0.5'),
            ],
          ),
        ],
      );
      expect(moved.frames, hasLength(2));
    });

    test('外层 + 变体也最多 16 个画面', () {
      final p = DrawProposal(
        positive: 'first',
        variants: [
          for (var i = 0; i < kMaxAgentBatch; i++)
            DrawProposal(positive: 'v$i'),
        ],
      );
      expect(p.frames, hasLength(kMaxAgentBatch));
      expect(p.frames.first.positive, 'first');
      expect(p.total, kMaxAgentBatch);
    });

    test('落盘再读回来一字不差;回带历史不带本机记账', () {
      const p = DrawProposal(
        positive: 'a',
        width: 1024,
        height: 1536,
        count: 2,
        variants: [DrawProposal(positive: 'b')],
        locked: {AgentField.characters},
        approval: Approval.pending,
      );
      final back = DrawProposal.fromJson(p.toJson());
      expect(back.width, 1024);
      expect(back.count, 2);
      expect(back.variants.single.positive, 'b');
      expect(back.locked, {AgentField.characters});
      expect(back.approval, Approval.pending);
      expect(p.toDrawJson().containsKey('approval'), isFalse);
      expect(p.toDrawJson().containsKey('locked'), isFalse);
      expect(p.toDrawJson()['size'], '1024x1536');
    });
  });

  group('编辑范围', () {
    final canvas = GenerateState.initial().copyWith(
      prompt: 'mine, sunset',
      negativePrompt: 'my negatives',
      characters: const [
        CharacterPrompt(id: 'c1', name: '初音', positive: 'hatsune_miku'),
      ],
      params: const GenParams(
        model: 'nai-diffusion-4-5-full',
        width: 1216,
        height: 832,
      ),
    );

    GenerateState send(DrawProposal r, [SectionImport m = SectionImport.main]) {
      var i = 0;
      return proposalSendState(canvas, r, m, newId: () => 'p${i++}');
    }

    test('锁了负向:负向照创作页,正向用 AI 的', () {
      final s = send(
        const DrawProposal(
          positive: '1girl',
          negative: 'ai negatives',
          locked: {AgentField.negative},
        ),
      );
      expect(s.prompt, '1girl');
      expect(s.negativePrompt, 'my negatives');
    });

    test('锁了正向:正向照创作页', () {
      final s = send(
        const DrawProposal(
          positive: '1girl',
          negative: 'ai negatives',
          locked: {AgentField.positive},
        ),
      );
      expect(s.prompt, 'mine, sunset');
      expect(s.negativePrompt, 'ai negatives');
    });

    test('整列清掉的写法下锁着的那一侧也不丢', () {
      final s = send(
        const DrawProposal(
          positive: '1girl',
          negative: 'x',
          locked: {AgentField.negative},
        ),
        SectionImport.clear,
      );
      expect(s.negativePrompt, 'my negatives');
    });

    test('锁了角色:画布上的角色原样留着', () {
      final s = send(
        const DrawProposal(
          positive: '1girl',
          characters: [AgentCharacter(name: 'x', positive: 'x')],
          locked: {AgentField.characters},
        ),
      );
      expect(s.characters.single.id, 'c1');
    });

    test('AI 定的免费尺寸会用上,没定照创作页', () {
      expect(
        send(const DrawProposal(positive: 'a', width: 832, height: 1216))
            .params
            .width,
        832,
      );
      expect(send(const DrawProposal(positive: 'a')).params.width, 1216);
    });

    test('工具设置里锁的字段能存能读', () {
      const s = ToolSettings(lockedFields: {AgentField.size});
      final back = ToolSettings.fromJson(s.toJson());
      expect(back.fieldOn(AgentField.size), isFalse);
      expect(back.fieldOn(AgentField.positive), isTrue);
    });

    test('锁了什么、现在多大,都告诉模型(尺寸跟着本轮那条,不进系统提示)', () {
      const req = AgentTurnRequest(
        userText: '',
        imageModel: 'nai_v45_full',
        locked: {AgentField.negative},
        canvasWidth: 1024,
        canvasHeight: 1536,
      );
      final notes = scopeNotes(req, _texts()).join('\n');
      expect(notes, contains('负面提示词'));
      expect(notes, isNot(contains('1024x1536')));
      final size = sizeNote(req, _texts());
      expect(size, contains('1024x1536'));
      expect(size, contains('点数'));
      // 尺寸锁着就不提
      expect(
        sizeNote(
          const AgentTurnRequest(
            userText: '',
            imageModel: 'nai_v45_full',
            locked: {AgentField.size},
            canvasWidth: 1024,
            canvasHeight: 1536,
          ),
          _texts(),
        ),
        isEmpty,
      );
    });
  });

  group('提示词给不给 AI 看', () {
    final canvas = GenerateState.initial().copyWith(
      prompt: 'SECRET_POS, sunset',
      negativePrompt: 'SECRET_NEG',
      characters: const [
        CharacterPrompt(id: 'c1', name: '初音', positive: 'hatsune_miku'),
      ],
      params: const GenParams(
        model: 'nai-diffusion-4-5-full',
        width: 1216,
        height: 832,
      ),
    );

    test('三档:隐藏的一定也算锁住,存读来回一致', () {
      const s = ToolSettings(
        lockedFields: {AgentField.negative, AgentField.size},
        hiddenFields: {AgentField.positive},
      );
      expect(s.access(AgentField.positive), FieldAccess.hidden);
      expect(s.access(AgentField.negative), FieldAccess.view);
      expect(s.access(AgentField.characters), FieldAccess.edit);
      expect(s.fieldOn(AgentField.positive), isFalse);
      expect(s.locked, {
        AgentField.positive,
        AgentField.negative,
        AgentField.size,
      });
      final back = ToolSettings.fromJson(s.toJson());
      expect(back.hiddenFields, {AgentField.positive});
      expect(back.lockedFields, {AgentField.negative, AgentField.size});
      // 尺寸、连出没有「隐藏」这一档:手改出来的也不认
      expect(
        ToolSettings.fromJson(const {
          'hiddenFields': ['size', 'negative'],
        }).hiddenFields,
        {AgentField.negative},
      );
    });

    test('隐藏的内容不装进画布快照,只剩它们时等于没画布', () {
      final snap = canvasSnapshotOf(
        canvas,
        hidden: const {AgentField.positive, AgentField.characters},
      );
      expect(snap.positive, isEmpty);
      expect(snap.characters, isEmpty);
      expect(snap.negative, 'SECRET_NEG');
      expect(snap.hidden, {AgentField.positive, AgentField.characters});
      expect(canvasHasContent(canvas, hidden: const {}), isTrue);
      expect(canvasHasContent(canvas, hidden: kPromptFields.toSet()), isFalse);
    });

    test('画布块里隐藏的写「没给你看」,不写成空', () {
      final block = canvasBlockOf(
        canvasSnapshotOf(canvas, hidden: const {AgentField.positive}),
        'intro',
      );
      expect(block, isNot(contains('SECRET_POS')));
      expect(block, contains('positive: $kHiddenFieldMark'));
      expect(block, contains('negative: SECRET_NEG'));
      expect(block, contains('hatsune_miku'));
      final noChars = canvasBlockOf(
        canvasSnapshotOf(canvas, hidden: const {AgentField.characters}),
        'intro',
      );
      expect(noChars, contains('characters: $kHiddenFieldMark'));
      expect(noChars, isNot(contains('hatsune_miku')));
    });

    test('隐藏单独一句,锁定那句只列看得见的', () {
      final notes = scopeNotes(
        const AgentTurnRequest(
          userText: '',
          imageModel: 'nai_v45_full',
          locked: {AgentField.positive, AgentField.negative},
          hidden: {AgentField.positive},
        ),
        _texts(),
      );
      final locked = notes.firstWhere((n) => n.startsWith('[编辑范围]'));
      final hidden = notes.firstWhere((n) => n.startsWith('[隐藏内容]'));
      expect(locked, contains('负面提示词'));
      expect(locked, isNot(contains('正面提示词')));
      expect(hidden, contains('正面提示词'));
      expect(hidden, isNot(contains('负面提示词')));
      expect(hidden, contains('AI 能看、能改什么'));
    });

    test('正面锁着时出图块的 positive 可以空着 / 不写', () {
      String reply(String body) => '好的\n```nai_draw\n$body\n```';
      final empty = parseReply(
        reply('{"positive": "", "negative": "lowres"}'),
        _texts(),
        positiveOptional: true,
      ).draw!;
      expect(empty['positive'], '');
      expect(empty['negative'], 'lowres');
      final missing = parseReply(
        reply('{"negative": "lowres", "variants": [{"negative": "blurry"}]}'),
        _texts(),
        positiveOptional: true,
      ).draw!;
      expect(missing['positive'], '');
      expect((missing['variants'] as List).single['negative'], 'blurry');
      // 没锁照旧要模型补上
      expect(
        () => parseReply(reply('{"positive": ""}'), _texts()),
        throwsA(isA<OutputFailure>()),
      );
    });

    test('只改了负面也算出图', () {
      expect(const AgentResult(negative: 'x', drew: true).hasDraw, isTrue);
      expect(const AgentResult(negative: 'x').hasDraw, isFalse);
    });

    test('回带历史时抹掉隐藏的内容,存盘时照存', () {
      const p = DrawProposal(
        positive: 'SECRET_POS',
        negative: 'ai negatives',
        characters: [AgentCharacter(name: '初音', positive: 'SECRET_CHAR')],
        variants: [
          DrawProposal(
            positive: 'SECRET_POS, smile',
            characters: [AgentCharacter(name: '初音', positive: 'SECRET_CHAR')],
          ),
        ],
        locked: {AgentField.positive, AgentField.characters},
        hidden: {AgentField.positive, AgentField.characters},
      );
      final replay = jsonEncode(p.toDrawJson());
      expect(replay, isNot(contains('SECRET')));
      expect(replay, contains('ai negatives'));
      final back = DrawProposal.fromJson(p.toJson());
      expect(back.positive, 'SECRET_POS');
      expect(back.characters.single.positive, 'SECRET_CHAR');
      expect(back.hidden, {AgentField.positive, AgentField.characters});
    });

    test('隐藏的导入 / 生成时照创作页', () {
      var i = 0;
      final s = proposalSendState(
        canvas,
        const DrawProposal(
          positive: 'whatever',
          negative: 'ai negatives',
          characters: [AgentCharacter(name: 'x', positive: 'x')],
          locked: {AgentField.positive, AgentField.characters},
          hidden: {AgentField.positive, AgentField.characters},
        ),
        SectionImport.main,
        newId: () => 'p${i++}',
      );
      expect(s.prompt, 'SECRET_POS, sunset');
      expect(s.negativePrompt, 'ai negatives');
      expect(s.characters.single.id, 'c1');
    });

    test('跑一轮:隐藏的不进请求,正面留空不会被打回重写', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const hidden = {AgentField.positive, AgentField.negative};
      final llm = _ScriptedLlm([
        '换了个姿势\n```nai_draw\n'
            '{"positive": "", "negative": "", "characters": '
            '[{"name": "初音", "positive": "hatsune_miku, waving"}]}\n```',
      ]);
      AgentResult? result;
      await for (final e
          in LocalAgentRuntime(provider: llm, tools: const []).run(
            AgentTurnRequest(
              userText: '让她挥手',
              imageModel: 'nai_v45_full',
              canvas: canvasSnapshotOf(canvas, hidden: hidden),
              locked: hidden,
              hidden: hidden,
              stream: false,
            ),
          )) {
        if (e is AgentDone) result = e.result;
      }
      expect(llm.requests, hasLength(1));
      final sent = [
        llm.requests.single.system,
        for (final m in llm.requests.single.messages) m.content,
      ].join('\n');
      expect(sent, isNot(contains('SECRET')));
      expect(sent, contains(kHiddenFieldMark));
      expect(sent, contains('[隐藏内容]'));
      expect(sent, contains('hatsune_miku'));
      expect(result!.hasDraw, isTrue);
      expect(result.characters.single.positive, 'hatsune_miku, waving');
    });
  });

  group('联网', () {
    test('两个联网工具都登记了', () {
      final names = [for (final t in kAgentTools) t.name];
      expect(names, containsAll(['web_search', 'read_webpage']));
    });

    test('DuckDuckGo 结果页:解回原链接,跳过广告', () {
      const html = '''
<div class="result"><a class="result__a" href="https://duckduckgo.com/y.js?ad=1">Ad</a></div>
<div class="result"><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fplana&amp;rut=x">Plana &amp; Arona</a>
<a class="result__snippet" href="#">Blue <b>Archive</b> character</a></div>''';
      final hits = parseDuckDuckGo(html);
      expect(hits, hasLength(1));
      expect(hits.single.url, 'https://example.com/plana');
      expect(hits.single.title, 'Plana & Arona');
      expect(hits.single.snippet, 'Blue Archive character');
    });

    test('网页转纯文本:去脚本和样式,保留段落', () {
      final r = htmlToText(
        '<html><head><title>T</title><style>x{}</style></head>'
        '<body><script>alert(1)</script><p>Hello&nbsp;world</p><p>Line 2</p></body></html>',
      );
      expect(r.title, 'T');
      expect(r.text, 'Hello world\nLine 2');
    });

    test('不读本机和内网地址', () {
      for (final u in [
        'http://localhost/a',
        'http://127.0.0.1/',
        'http://192.168.1.1/',
        'http://10.0.0.2/',
        'http://[::1]/',
        'file:///etc/passwd',
      ]) {
        expect(() => checkFetchable(u), throwsFormatException, reason: u);
      }
      expect(checkFetchable('https://example.com/x').host, 'example.com');
    });

    test('要密钥的搜索源没填就不算配好', () {
      expect(const WebSearchConfig().usable, isTrue);
      expect(
        const WebSearchConfig(provider: WebSearchProvider.wikipedia).usable,
        isTrue,
      );
      for (final p in WebSearchProvider.values.where((p) => p.needsKey)) {
        expect(WebSearchConfig(provider: p).usable, isFalse, reason: p.name);
        expect(p.signup, isNotNull, reason: '${p.name} 要给申请 Key 的地方');
      }
      expect(
        const WebSearchConfig(
          provider: WebSearchProvider.searxng,
          baseUrl: 'https://s.example',
        ).usable,
        isTrue,
      );
    });

    test('每家的 Key 各存各的;旧存档的那一格归当时选的那家', () {
      final c = const WebSearchConfig()
          .copyWith(provider: WebSearchProvider.brave, apiKey: 'b')
          .copyWith(provider: WebSearchProvider.exa, apiKey: 'e')
          .copyWith(provider: WebSearchProvider.brave);
      expect(c.apiKey, 'b');
      expect(c.keyOf(WebSearchProvider.exa), 'e');
      final back = WebSearchConfig.fromJson(
        jsonDecode(jsonEncode(c.toJson())) as Map<String, dynamic>,
      );
      expect(back.provider, WebSearchProvider.brave);
      expect(back.keyOf(WebSearchProvider.exa), 'e');
      expect(back.apiKey, 'b');
      final old = WebSearchConfig.fromJson({
        'provider': 'tavily',
        'apiKey': 'tv',
      });
      expect(old.apiKey, 'tv');
      expect(old.usable, isTrue);
      expect(
        WebSearchConfig.fromJson({'provider': '没有这家'}).provider,
        WebSearchProvider.duckduckgo,
      );
    });

    test('维基百科按搜索词的语言查', () {
      expect(wikiLangOf('プラナ ブルアカ'), 'ja');
      expect(wikiLangOf('普拉娜 蔚蓝档案'), 'zh');
      expect(wikiLangOf('Plana Blue Archive'), 'en');
    });

    group('各家接口', () {
      /// 每家:请求要发对(地址、鉴权头、查询词、条数),回来的形状读得出来。
      final cases = <WebSearchProvider, (bool Function(http.Request), Object)>{
        WebSearchProvider.wikipedia: (
          (r) =>
              r.url.host == 'zh.wikipedia.org' &&
              r.url.queryParameters['srsearch'] == '普拉娜' &&
              r.url.queryParameters['srlimit'] == '3',
          {
            'query': {
              'search': [
                {
                  'title': '蔚蓝档案 角色',
                  'snippet': '<span class="searchmatch">普拉娜</span>是…',
                },
              ],
            },
          },
        ),
        WebSearchProvider.brave: (
          (r) =>
              r.url.host == 'api.search.brave.com' &&
              r.headers['X-Subscription-Token'] == 'K' &&
              r.url.queryParameters['count'] == '3',
          {
            'web': {
              'results': [
                {
                  'title': 'T',
                  'url': 'https://a.example/1',
                  'description': '<strong>S</strong>',
                },
              ],
            },
          },
        ),
        WebSearchProvider.tavily: (
          (r) =>
              r.url.toString() == 'https://api.tavily.com/search' &&
              r.headers['Authorization'] == 'Bearer K' &&
              (jsonDecode(r.body) as Map)['max_results'] == 3,
          {
            'results': [
              {'title': 'T', 'url': 'https://a.example/1', 'content': 'S'},
            ],
          },
        ),
        WebSearchProvider.exa: (
          (r) =>
              r.url.toString() == 'https://api.exa.ai/search' &&
              r.headers['x-api-key'] == 'K' &&
              (jsonDecode(r.body) as Map)['numResults'] == 3,
          {
            'results': [
              {
                'title': 'T',
                'url': 'https://a.example/1',
                'highlights': ['S'],
                'text': 'long text',
              },
            ],
          },
        ),
        WebSearchProvider.serper: (
          (r) =>
              r.url.toString() == 'https://google.serper.dev/search' &&
              r.headers['X-API-KEY'] == 'K' &&
              (jsonDecode(r.body) as Map)['q'] == '普拉娜',
          {
            'organic': [
              {'title': 'T', 'link': 'https://a.example/1', 'snippet': 'S'},
            ],
          },
        ),
        WebSearchProvider.serpapi: (
          (r) =>
              r.url.host == 'serpapi.com' &&
              r.url.queryParameters['api_key'] == 'K' &&
              r.url.queryParameters['engine'] == 'google',
          {
            'organic_results': [
              {'title': 'T', 'link': 'https://a.example/1', 'snippet': 'S'},
            ],
          },
        ),
        WebSearchProvider.jina: (
          (r) =>
              r.url.host == 's.jina.ai' &&
              r.headers['Authorization'] == 'Bearer K' &&
              r.headers['X-Respond-With'] == 'no-content' &&
              r.url.queryParameters['q'] == '普拉娜',
          {
            'code': 200,
            'data': [
              {'title': 'T', 'url': 'https://a.example/1', 'description': 'S'},
            ],
          },
        ),
        WebSearchProvider.perplexity: (
          (r) =>
              r.url.toString() == 'https://api.perplexity.ai/search' &&
              r.headers['Authorization'] == 'Bearer K' &&
              (jsonDecode(r.body) as Map)['max_results'] == 3,
          {
            'results': [
              {'title': 'T', 'url': 'https://a.example/1', 'snippet': 'S'},
            ],
          },
        ),
        WebSearchProvider.bocha: (
          (r) =>
              r.url.toString() == 'https://api.bochaai.com/v1/web-search' &&
              r.headers['Authorization'] == 'Bearer K' &&
              (jsonDecode(r.body) as Map)['count'] == 3,
          {
            'code': 200,
            'data': {
              'webPages': {
                'value': [
                  {
                    'name': 'T',
                    'url': 'https://a.example/1',
                    'snippet': 'short',
                    'summary': 'S',
                  },
                ],
              },
            },
          },
        ),
        WebSearchProvider.zhipu: (
          (r) =>
              r.url.toString() ==
                  'https://open.bigmodel.cn/api/paas/v4/web_search' &&
              r.headers['Authorization'] == 'Bearer K' &&
              (jsonDecode(r.body) as Map)['search_engine'] == 'search_std',
          {
            'search_result': [
              {'title': 'T', 'link': 'https://a.example/1', 'content': 'S'},
            ],
          },
        ),
        WebSearchProvider.searxng: (
          (r) => r.url.toString() == 'https://s.example/searx/search?q=%E6%99%AE%E6%8B%89%E5%A8%9C&format=json',
          {
            'results': [
              {'title': 'T', 'url': 'https://a.example/1', 'content': 'S'},
            ],
          },
        ),
      };

      for (final MapEntry(key: p, value: (ok, reply)) in cases.entries) {
        test(p.name, () async {
          final seen = <http.Request>[];
          final web = HttpWebAccess(
            WebSearchConfig(
              provider: p,
              keys: {p: ' K '},
              baseUrl: 'https://s.example/searx/',
            ),
            client: MockClient((r) async {
              seen.add(r);
              return http.Response(
                jsonEncode(reply),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }),
          );
          final r = await web.search('普拉娜', limit: 3);
          expect(seen, hasLength(1));
          expect(ok(seen.single), isTrue, reason: '${seen.single.url}');
          expect(r.source, p);
          expect(r.note, isEmpty);
          final h = r.hits.single;
          expect(h.snippet, p == WebSearchProvider.wikipedia ? '普拉娜是…' : 'S');
          if (p == WebSearchProvider.wikipedia) {
            expect(
              h.url,
              'https://zh.wikipedia.org/wiki/${Uri.encodeComponent('蔚蓝档案_角色')}',
            );
          } else {
            expect((h.title, h.url), ('T', 'https://a.example/1'));
          }
        });
      }

      test('每家都有用例', () {
        expect({
          ...cases.keys,
          WebSearchProvider.duckduckgo,
        }, WebSearchProvider.values.toSet());
      });
    });

    group('换源', () {
      const ddg =
          '<a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fd.example">D</a>'
          '<a class="result__snippet" href="#">dd</a>';

      test('选的那家出错:退到 DuckDuckGo,告诉模型为什么换', () async {
        final web = HttpWebAccess(
          const WebSearchConfig(
            provider: WebSearchProvider.brave,
            keys: {WebSearchProvider.brave: 'K'},
          ),
          client: MockClient(
            (r) async => r.url.host == 'html.duckduckgo.com'
                ? http.Response(ddg, 200)
                : http.Response('{"error":"bad key"}', 401),
          ),
        );
        final r = await web.search('plana');
        expect(r.source, WebSearchProvider.duckduckgo);
        expect(r.hits.single.url, 'https://d.example');
        expect(r.note, contains('Brave 出错(HTTP 401'));
        expect(r.note, contains('改用 DuckDuckGo'));
      });

      test('没配好就不去试它;DuckDuckGo 被限流再退到维基百科', () async {
        final hosts = <String>[];
        final web = HttpWebAccess(
          const WebSearchConfig(provider: WebSearchProvider.exa),
          client: MockClient((r) async {
            hosts.add(r.url.host);
            return r.url.host == 'html.duckduckgo.com'
                ? http.Response('<div class="anomaly-modal"></div>', 202)
                : http.Response(
                    jsonEncode({
                      'query': {
                        'search': [
                          {'title': 'Plana', 'snippet': 'x'},
                        ],
                      },
                    }),
                    200,
                  );
          }),
        );
        final r = await web.search('plana');
        expect(hosts, ['html.duckduckgo.com', 'en.wikipedia.org']);
        expect(r.source, WebSearchProvider.wikipedia);
        expect(r.note, contains('Exa 还没配好'));
        expect(r.note, contains('DuckDuckGo 出错(要求人机验证'));
      });

      test('都失败就报错;错误里不带请求地址(SerpApi 的 Key 在地址里)', () async {
        final web = HttpWebAccess(
          const WebSearchConfig(
            provider: WebSearchProvider.serpapi,
            keys: {WebSearchProvider.serpapi: 'SECRET'},
          ),
          client: MockClient(
            (r) async => throw http.ClientException('连不上', r.url),
          ),
        );
        await expectLater(
          web.search('plana'),
          throwsA(
            isA<Exception>().having(
              (e) => '$e',
              'message',
              allOf(
                contains('SerpApi 出错(连不上)'),
                contains('Wikipedia 出错'),
                isNot(contains('SECRET')),
              ),
            ),
          ),
        );
      });

      test('工具回给模型的:用的哪家、换源说明、结果', () async {
        final r = await const WebSearchTool().call(
          ToolContext(
            userText: '',
            settings: const ToolSettings(),
            texts: _texts(),
            web: HttpWebAccess(
              const WebSearchConfig(provider: WebSearchProvider.tavily),
              client: MockClient((r) async => http.Response(ddg, 200)),
            ),
          ),
          {'query': 'plana'},
        );
        final data = r.data! as Map;
        expect(data['source'], 'DuckDuckGo');
        expect(data['note'], contains('Tavily 还没配好'));
        expect((data['results'] as List).single['url'], 'https://d.example');
      });
    });
  });

  group('Markdown 渲染', () {
    test('流到一半的代码围栏先补上收尾', () {
      expect(closeOpenFence('看:\n```text\n1girl'), '看:\n```text\n1girl\n```');
      expect(closeOpenFence('```\na\n```'), '```\na\n```');
      expect(closeOpenFence('没有围栏'), '没有围栏');
    });

    test('GFM:表格、任务列表、删除线、提示块都认', () {
      List<String> tags(List<md.Node> ns) => [
        for (final n in ns)
          if (n is md.Element) ...[n.tag, ...tags(n.children ?? const [])],
      ];
      final t = tags(
        parseMarkdown(
          '| a | b |\n|---|---|\n| 1 | 2 |\n\n- [x] done\n\n~~x~~\n\n> [!NOTE]\n> hi',
        ),
      );
      expect(t, containsAll(['table', 'th', 'td', 'input', 'del', 'div']));
    });

    testWidgets('代码块、表格、列表画出来,没收尾的围栏也按代码显示', (t) async {
      await t.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ReplyBody(
                '# 标题\n\n- 一\n- 二\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```\n1girl, solo',
              ),
            ),
          ),
        ),
      );
      expect(find.byType(CodeBlock), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(find.textContaining('1girl, solo'), findsOneWidget);
      expect(find.textContaining('```'), findsNothing);
    });

    testWidgets('纯文本直接一个 Text', (t) async {
      await t.pumpWidget(const MaterialApp(home: ReplyBody('好的,这就画')));
      expect(find.text('好的,这就画'), findsOneWidget);
    });
  });

  group('反问用户', () {
    test('ask_user 登记了,参数读得宽一点', () {
      expect([for (final t in kAgentTools) t.name], contains('ask_user'));
      expect(askOf({'question': '  '}), isNull);
      final a = askOf({
        'question': '要竖图还是横图?',
        'options': [
          '竖图',
          {'label': '横图'},
          '竖图',
          '',
          '方图',
          'a',
          'b',
          'c',
          'd',
        ],
      })!;
      expect(a.question, '要竖图还是横图?');
      expect(a.options, ['竖图', '横图', '方图', 'a', 'b', 'c']);
      expect(askOf({'question': '几张?', 'options': '1|2|4'})!.options, [
        '1',
        '2',
        '4',
      ]);
    });

    test('存得下也读得回来;历史里带上问过什么', () {
      const m = AssistantMsg(
        id: 'a1',
        role: MsgRole.ai,
        text: '先确认一下',
        at: 0,
        ask: AgentAsk(question: '竖图还是横图?', options: ['竖图', '横图']),
      );
      final back = AssistantMsg.fromJson(
        jsonDecode(jsonEncode(m.toJson())) as Map<String, dynamic>,
      );
      expect(back.ask?.question, '竖图还是横图?');
      expect(back.ask?.options, ['竖图', '横图']);
      expect(withAskText(m, m.text), '先确认一下\n\n[我问用户] 竖图还是横图?（选项：竖图｜横图）');
      expect(
        withAskText(
          const AssistantMsg(
            id: 'a2',
            role: MsgRole.ai,
            text: '',
            at: 0,
            ask: AgentAsk(question: '要几张?'),
          ),
          '',
        ),
        '[我问用户] 要几张?',
      );
    });

    testWidgets('点选项就当下一句发出去;答过的卡不能再点', (t) async {
      const ask = AssistantMsg(
        id: 'a1',
        role: MsgRole.ai,
        text: '',
        at: 0,
        ask: AgentAsk(question: '竖图还是横图?', options: ['竖图', '横图']),
      );
      final fake = _AskFake(const AssistantState(msgs: [ask]));
      await t.pumpWidget(
        ProviderScope(
          overrides: [assistantProvider.overrideWith(() => fake)],
          child: const MaterialApp(
            locale: Locale('zh'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(body: AskCard(msg: ask)),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('竖图还是横图?'), findsOneWidget);
      expect(find.text('也可以直接在下面打字回答'), findsOneWidget);
      await t.tap(find.text('横图'));
      await t.pumpAndSettle();
      expect(fake.sent, ['横图']);
      expect(find.byIcon(Icons.check), findsOneWidget);
      expect(find.text('也可以直接在下面打字回答'), findsNothing);
      await t.tap(find.text('竖图'));
      await t.pumpAndSettle();
      expect(fake.sent, ['横图'], reason: '答过就定格');
    });
  });
  group('连续出的图平铺', () {
    test('几张排几列:窄屏最多三列', () {
      expect(gridColumns(1, 360), 1);
      expect(gridColumns(2, 360), 2);
      expect(gridColumns(3, 360), 3);
      expect(gridColumns(4, 360), 2);
      expect(gridColumns(6, 360), 3);
      expect(gridColumns(8, 360), 3);
      expect(gridColumns(8, 900), 4);
      expect(gridColumns(16, 900), 4);
    });

    final png = Uint8List.fromList(
      img.encodePng(img.Image(width: 4, height: 6)),
    );
    // 这张图出图时的参数快照(点图回创作页要填的就是它)
    final snap = GenerateState.initial().copyWith(
      prompt: '1girl, smile',
      negativePrompt: 'lowres',
      params: const GenParams(width: 1024, height: 1024, steps: 23),
    );
    ResultImage shot(String id, {bool withInput = true}) => ResultImage(
      id: id,
      width: 832,
      height: 1216,
      seed: 1,
      bytes: png,
      input: withInput ? snap : null,
    );
    AssistantMsg msg({int batch = 4}) => AssistantMsg(
      id: 'm',
      role: MsgRole.ai,
      text: '',
      at: 0,
      imageIds: const ['old', 'a', 'b', 'c', 'd'],
      imageBatch: batch,
    );

    const phone = Size(390, 844);
    const pad = Size(1194, 834);

    Future<void> pump(
      WidgetTester t,
      AssistantMsg m, {
      Map<String, BatchProgress> batches = const {},
      Size size = phone,
      bool withInput = true,
    }) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        ProviderScope(
          overrides: [
            appStoresProvider.overrideWithValue(AppStores.ephemeral()),
            assistantProvider.overrideWith(
              () => _AskFake(AssistantState(msgs: [m], batches: batches)),
            ),
            galleryProvider.overrideWith(
              () => _Gallery([
                for (final id in ['old', 'a', 'b', 'c', 'd'])
                  shot(id, withInput: withInput),
              ]),
            ),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: SingleChildScrollView(child: InlineImages(msg: m)),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    testWidgets('出完的一批:平铺,不再左右翻', (t) async {
      await pump(t, msg());
      expect(find.byType(Image), findsNWidgets(4));
      expect(find.byType(PageView), findsNothing);
      expect(find.text('点开看大图，长按引用到输入框'), findsOneWidget);
    });

    ProviderContainer scope(WidgetTester t) =>
        ProviderScope.containerOf(t.element(find.byType(InlineImages)));

    // 选图、写画布都是防抖落盘,提示条也自己定时收:走完再收尾
    Future<void> drain(WidgetTester t) => t.pump(const Duration(seconds: 5));

    testWidgets('手机上点一格:切去图库看大图', (t) async {
      await pump(t, msg());
      final c = scope(t);
      final before = c.read(generateProvider).prompt;
      await t.tap(find.byType(Image).at(1));
      await t.pumpAndSettle();
      expect(c.read(galleryProvider).selectedId, 'b');
      expect(c.read(shellIndexProvider), kTabGallery);
      expect(c.read(generateProvider).prompt, before);
      await drain(t);
    });

    testWidgets('iPad 上点一格:回创作页,把这张图的参数填进去', (t) async {
      await pump(t, msg(), size: pad);
      expect(find.text('点开填入创作页，长按引用到输入框'), findsOneWidget);
      final c = scope(t);
      c.read(shellIndexProvider.notifier).select(kTabAssistant);
      c.read(generateProvider.notifier).setPrompts(positive: 'cat');
      final before = c.read(generateProvider);
      await t.tap(find.byType(Image).at(1));
      await t.pumpAndSettle();
      final g = c.read(generateProvider);
      expect(g.prompt, '1girl, smile');
      expect(g.negativePrompt, 'lowres');
      expect(
        (g.params.width, g.params.height, g.params.steps),
        (1024, 1024, 23),
      );
      expect(c.read(shellIndexProvider), kTabCreate);
      // 横屏工作台右边那份画布就是这张
      expect(c.read(galleryProvider).selectedId, 'b');
      expect(find.text('已导入到创作页'), findsOneWidget);
      // 提示条上的撤销:整份放回
      await t.tap(find.text('撤销'));
      await t.pumpAndSettle();
      final undone = c.read(generateProvider);
      expect(undone.prompt, 'cat');
      expect(undone.params.width, before.params.width);
      await drain(t);
    });

    testWidgets('iPad 上没有参数快照的图:照旧看大图', (t) async {
      await pump(t, msg(), size: pad, withInput: false);
      final c = scope(t);
      await t.tap(find.byType(Image).at(1));
      await t.pumpAndSettle();
      expect(c.read(shellIndexProvider), kTabGallery);
      expect(c.read(galleryProvider).selectedId, 'b');
      await drain(t);
    });

    testWidgets('只出了一张:还是单张大框', (t) async {
      await pump(t, msg(batch: 1));
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('点开看大图，长按引用到输入框'), findsNothing);
    });

    testWidgets('跑着的一批:整批的格子先排好,只算这一批挂上的', (t) async {
      await pump(
        t,
        msg(batch: 1),
        batches: {
          'm': const BatchProgress(
            total: 6,
            done: 2,
            attached: 2,
            inline: true,
          ),
        },
      );
      expect(find.byType(Image), findsNWidgets(2), reason: 'c、d,不混进上一批');
      expect(t.widget<Wrap>(find.byType(Wrap)).children, hasLength(6));
      expect(find.text('点开看大图，长按引用到输入框'), findsNothing);
    });

    testWidgets('按了停:没轮到的空格收起来', (t) async {
      await pump(
        t,
        msg(batch: 1),
        batches: {
          'm': const BatchProgress(
            total: 6,
            done: 2,
            attached: 2,
            inline: true,
            stopping: true,
          ),
        },
      );
      expect(t.widget<Wrap>(find.byType(Wrap)).children, hasLength(2));
    });

    testWidgets('图不显示在对话里时:跑批也不排格子', (t) async {
      await pump(
        t,
        msg(batch: 1),
        batches: {'m': const BatchProgress(total: 6)},
      );
      expect(find.byType(Wrap), findsNothing);
    });
  });

  group('连续出图的结果条', () {
    const prev = DrawProposal(positive: '1girl, standing');
    const set3 = DrawProposal(
      positive: '1girl, smile',
      count: 2,
      variants: [
        DrawProposal(positive: '1girl, smile'),
        DrawProposal(positive: '1girl, crying, tears'),
        DrawProposal(positive: '1girl, angry'),
      ],
    );
    List<String> texts(List<PromptUnit> us) => [for (final u in us) u.text];

    test('第一个画面对比上一轮,之后的对比第一个', () {
      final pages = framePages(set3.frames, prev: prev, count: 2);
      expect(pages, hasLength(3));
      expect(texts(pages[0].diff.added), ['smile']);
      expect(texts(pages[0].diff.removed), ['standing']);
      expect(pages[0].note, '对比上一轮 · 这个画面连出 2 张');
      expect(texts(pages[1].diff.added), ['crying', 'tears']);
      expect(texts(pages[1].diff.removed), ['smile']);
      expect(pages[1].note, '对比画面 1 · 这个画面连出 2 张');
      expect(pages[1].emptyNote, '和画面 1 的提示词一样');
      // 头一份提议、每个画面只出一张:第一页不用说对比谁
      final first = framePages(set3.frames, prev: null, count: 1);
      expect(first[0].note, isNull);
      expect(texts(first[0].diff.added), ['1girl', 'smile']);
      expect(first[2].note, '对比画面 1');
    });

    const msg = AssistantMsg(
      id: 'm',
      role: MsgRole.ai,
      text: 'ok',
      at: 0,
      draw: set3,
    );

    Future<_FrameFake> pump(WidgetTester t, AssistantMsg m) async {
      final fake = _FrameFake(AssistantState(msgs: [m]));
      await t.pumpWidget(
        ProviderScope(
          overrides: [
            // 弹层里的标准芯片要查译文
            appStoresProvider.overrideWithValue(AppStores.ephemeral()),
            assistantProvider.overrideWith(() => fake),
            naiTokenizerProvider.overrideWith(
              (ref) => Completer<NaiT5Tokenizer>().future,
            ),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: Center(
                child: ResultStrip(msg: m, prev: prev),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      return fake;
    }

    testWidgets('条上说一整组,不拿预览报增删', (t) async {
      await pump(t, msg);
      expect(find.text('生成了 3 个画面'), findsOneWidget);
      expect(find.text('2–3 tag'), findsOneWidget);
      expect(find.byType(DiffCount), findsNothing);
      expect(find.textContaining('生成了 2 tag'), findsNothing);
    });

    testWidgets('外层写第 1 张、变体写其余:条上也是一整组', (t) async {
      await pump(
        t,
        const AssistantMsg(
          id: 'm',
          role: MsgRole.ai,
          text: 'ok',
          at: 0,
          draw: DrawProposal(
            positive: '1girl, smile',
            variants: [
              DrawProposal(positive: '1girl, crying, tears'),
              DrawProposal(positive: '1girl, angry'),
            ],
          ),
        ),
      );
      expect(find.text('生成了 3 个画面'), findsOneWidget);
      expect(find.byType(DiffCount), findsNothing);
    });

    testWidgets('单个画面照旧:tag 数 + 增删', (t) async {
      await pump(
        t,
        const AssistantMsg(
          id: 'm',
          role: MsgRole.ai,
          text: 'ok',
          at: 0,
          draw: DrawProposal(positive: '1girl, smile', count: 4),
        ),
      );
      expect(find.text('生成了 2 tag'), findsOneWidget);
      expect(find.byType(DiffCount), findsOneWidget);
      expect(find.textContaining('个画面'), findsNothing);
    });

    testWidgets('弹层一个画面一页:点胶囊、左右滑都能翻,按钮跟着这一页', (t) async {
      final fake = await pump(t, msg);
      await t.tap(find.text('展开'));
      await t.pumpAndSettle();
      expect(find.text('AI 给了 3 个画面'), findsOneWidget);
      for (final n in [1, 2, 3]) {
        expect(find.text('画面 $n'), findsOneWidget);
      }
      int? frame() =>
          t.widget<ProposalActions>(find.byType(ProposalActions)).frame;
      expect(frame(), 0);
      expect(find.text('对比上一轮 · 这个画面连出 2 张'), findsOneWidget);

      await t.tap(find.text('画面 3'));
      await t.pumpAndSettle();
      expect(frame(), 2);
      expect(find.text('对比画面 1 · 这个画面连出 2 张'), findsOneWidget);
      expect(find.text('1girl, angry'), findsOneWidget);

      // 往右滑回画面 2
      await t.drag(find.byType(PageView), const Offset(500, 0));
      await t.pumpAndSettle();
      expect(frame(), 1);

      await t.tap(find.text('生成'));
      await t.pumpAndSettle();
      expect(fake.generated, [1]);
    });

    test('导入、生成、估价都按指定的那个画面', () async {
      final stores = AppStores.ephemeral();
      final c = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(stores),
          assistantProvider.overrideWith(
            () => _LiveFake(const AssistantState(msgs: [msg])),
          ),
        ],
      );
      addTearDown(() async {
        c.dispose();
        stores.flushNow();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      final n = c.read(assistantProvider.notifier);
      expect(n.previewSendState('m')!.prompt, '1girl, smile');
      expect(n.previewSendState('m', frame: 2)!.prompt, '1girl, angry');
      // 越界就是本体
      expect(n.previewSendState('m', frame: 9)!.prompt, '1girl, smile');
      expect(n.applyProposal('m', frame: 1), isTrue);
      expect(
        c.read(assistantProvider).msgs.single.change!.after.positive,
        '1girl, crying, tears',
      );
    });
  });
}

class _Gallery extends GalleryNotifier {
  _Gallery(this.results);
  final List<ResultImage> results;

  @override
  GalleryState build() => GalleryState(results: results, selectedId: null);
}

class _AskFake extends AssistantController {
  _AskFake(this.initial);
  final AssistantState initial;
  final sent = <String>[];

  @override
  AssistantState build() => initial;

  @override
  Future<void> submit(
    String text, {
    List<Uint8List> images = const [],
    bool withCanvas = false,
  }) async {
    sent.add(text);
    state = state.copyWith(
      msgs: [
        ...state.msgs,
        AssistantMsg(id: 'u', role: MsgRole.user, text: text, at: 1),
      ],
    );
  }
}

/// 结果条 / 弹层用:按钮点下去记下是哪个画面,不真出图。
class _FrameFake extends AssistantController {
  _FrameFake(this.initial);
  final AssistantState initial;
  final generated = <int?>[];

  @override
  AssistantState build() => initial;

  @override
  GenerateState? previewSendState(String msgId, {int? frame}) => null;

  @override
  Future<void> generateFrom(String msgId, {int? frame}) async =>
      generated.add(frame);
}

/// 真的控制器,只是一开始就带着给定的消息。
class _LiveFake extends AssistantController {
  _LiveFake(this.initial);
  final AssistantState initial;

  @override
  AssistantState build() {
    super.build();
    return initial;
  }
}
