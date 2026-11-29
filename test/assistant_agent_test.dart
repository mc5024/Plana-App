// AI 助手升级成 agent 之后新加的几道闸:尺寸只在免费档里自己定、花点数要授权、
// 连续出图、编辑范围、联网搜索。闸都在本机,这里逐条钉住。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;

import 'package:plana_app/features/assistant/application/assistant_controller.dart';
import 'package:plana_app/features/assistant/application/proposal_service.dart';
import 'package:plana_app/features/assistant/domain/agent_result.dart';
import 'package:plana_app/features/assistant/domain/agent_scope.dart';
import 'package:plana_app/features/assistant/domain/conversation.dart';
import 'package:plana_app/features/assistant/domain/turn_request.dart';
import 'package:plana_app/features/assistant/protocol/reply_parser.dart';
import 'package:plana_app/features/assistant/runtime/local_runtime.dart';
import 'package:plana_app/features/assistant/runtime/placeholders.dart';
import 'package:plana_app/features/assistant/runtime/prompt_assets.dart';
import 'package:plana_app/features/assistant/tools/ask_tool.dart';
import 'package:plana_app/features/assistant/tools/tool_registry.dart';
import 'package:plana_app/features/assistant/tools/tool_settings.dart';
import 'package:plana_app/features/assistant/tools/web_search.dart';
import 'package:plana_app/features/assistant/widgets/ask_card.dart';
import 'package:plana_app/features/assistant/widgets/markdown_view.dart';
import 'package:plana_app/features/assistant/widgets/reply_body.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/prompt_sections.dart';
import 'package:plana_app/l10n/app_localizations.dart';

PromptTexts _texts() =>
    PromptTexts.parse(File('assets/prompts/texts.yaml').readAsStringSync());

Map<String, dynamic>? _draw(String body) =>
    parseReply('好的\n```nai_draw\n$body\n```', _texts()).draw;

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
      const v = DrawProposal(positive: 'b');
      const p = DrawProposal(positive: 'a', count: 3, variants: [v, v]);
      expect(p.total, 6);
      expect(p.frames, hasLength(2));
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
      final f = p.frames.single;
      expect(f.effectiveSize, (1024, 1536));
      expect(f.isLocked(AgentField.negative), isTrue);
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

    test('锁了什么、现在多大,都告诉模型', () {
      final notes = scopeNotes(
        const AgentTurnRequest(
          userText: '',
          imageModel: 'nai_v45_full',
          locked: {AgentField.negative},
          canvasWidth: 1024,
          canvasHeight: 1536,
        ),
        _texts(),
      ).join('\n');
      expect(notes, contains('负面提示词'));
      expect(notes, contains('1024x1536'));
      expect(notes, contains('点数'));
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
        const WebSearchConfig(provider: WebSearchProvider.brave).usable,
        isFalse,
      );
      expect(
        const WebSearchConfig(
          provider: WebSearchProvider.searxng,
          baseUrl: 'https://s.example',
        ).usable,
        isTrue,
      );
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
