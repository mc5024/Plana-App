// AI 助手里点图回创作页:图库快照填回当前画布,填的是这张图怎么出的,
// 手头的素材(底图、角色参考)、种子开关、看不见的模块、全局设置都不动。
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/features/generate/gen_modules.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/prompt_sections.dart';
import 'package:plana_app/features/generate/reuse_input.dart';

var _ids = 0;
String _id() => 'n${_ids++}';

/// 画布现在的样子:另一组词、挂着底图和角色参考、自己的种子。
GenerateState _canvas() => GenerateState.initial().copyWith(
  prompt: 'cat, outdoors',
  negativePrompt: 'bad hands',
  characters: const [CharacterPrompt(id: 'c0', name: '旧角色', positive: 'dog')],
  vibes: const [VibeItem(id: 'v0', name: '旧 Vibe')],
  charRefs: const [CharRefItem(id: 'r0', name: '角色参考')],
  img2img: Img2ImgConfig(image: Uint8List.fromList(const [1, 2, 3])),
  nsfw: true,
  params: const GenParams(
    model: 'NAI 4.5 Full',
    width: 832,
    height: 1216,
    steps: 28,
    seed: '42',
    batchCount: 3,
  ),
);

/// 图库里那张图的快照(助手出图:不带底图和角色参考)。
GenerateState _input() => GenerateState.initial().copyWith(
  prompt: '1girl, smile, window light',
  negativePrompt: 'lowres',
  characters: const [
    CharacterPrompt(id: 'preview0', name: '女孩', positive: 'girl, blonde'),
  ],
  vibes: const [],
  promptPresetId: 'light',
  params: const GenParams(
    model: 'NAI 4.5 Full',
    width: 1024,
    height: 1024,
    steps: 23,
    sampler: 'DPM++ 2M',
    seed: '',
    useCoords: true,
    batchCount: 1,
  ),
);

void main() {
  test('填这张图的词、角色、预设和采样参数,画布上的素材和全局设置不动', () {
    final out = reuseInputInto(
      _canvas(),
      _input(),
      const GenModuleSettings(),
      newId: _id,
    );
    expect(out.prompt, '1girl, smile, window light');
    expect(out.negativePrompt, 'lowres');
    expect(out.characters.single.positive, 'girl, blonde');
    expect(out.params.useCoords, isTrue);
    expect(out.promptPresetId, 'light');
    expect((out.params.width, out.params.height), (1024, 1024));
    expect(out.params.steps, 23);
    expect(out.params.sampler, 'DPM++ 2M');
    // 快照里没有 Vibe 就是这张图没挂
    expect(out.vibes, isEmpty);

    // 手头的素材留着
    expect(out.charRefs.single.id, 'r0');
    expect(out.img2img?.image, isNotNull);
    // 种子不开就不动;张数、NSFW 这些全局设置不跟图走
    expect(out.params.seed, '42');
    expect(out.params.batchCount, 3);
    expect(out.nsfw, isTrue);
  });

  test('读图导入开了种子:填这张图实际出图的种子', () {
    final out = reuseInputInto(
      _canvas(),
      _input(),
      const GenModuleSettings(),
      seed: '123456',
      newId: _id,
    );
    expect(out.params.seed, '123456');
  });

  test('快照模型下看不见的模块:快照里是空的,留着画布原来那份', () {
    final out = reuseInputInto(
      _canvas(),
      _input(),
      const GenModuleSettings(
        enabled: {GenModule.vibe: false, GenModule.character: false},
      ),
      newId: _id,
    );
    expect(out.vibes.single.id, 'v0');
    expect(out.characters.single.id, 'c0');
    expect(out.params.useCoords, isFalse);
    // 词照填
    expect(out.prompt, '1girl, smile, window light');
  });

  test('快照里拼进主提示词的分区照原样拆回几格', () {
    final snap = composeSections(
      _input().copyWith(
        prompt: '1girl, smile',
        negativePrompt: 'lowres',
        sections: const [
          PromptSection(
            id: 'a',
            name: '画风',
            positive: 'artist:wlop',
            negative: 'blurry',
            artist: true,
          ),
          PromptSection.main(),
          PromptSection(id: 'b', name: '场景', positive: 'night'),
        ],
      ),
    );
    expect(snap.sections, isEmpty);
    final out = reuseInputInto(
      _canvas(),
      snap,
      const GenModuleSettings(),
      newId: _id,
    );
    expect([for (final s in out.sections) s.name], ['画风', '主体', '场景']);
    expect(out.sections.first.artist, isTrue);
    expect(out.prompt, '1girl, smile');
    expect(joinSections(out.sections, out.prompt, positive: true), snap.prompt);
    expect(
      joinSections(out.sections, out.negativePrompt, positive: false),
      snap.negativePrompt,
    );
  });

  test('画布原来有分区、快照没有:整列换成这张图的一整串', () {
    final out = reuseInputInto(
      _canvas().copyWith(
        sections: const [
          PromptSection.main(),
          PromptSection(id: 'x', name: '旧分区', positive: 'rain'),
        ],
      ),
      _input(),
      const GenModuleSettings(),
      newId: _id,
    );
    expect(out.sections, isEmpty);
    expect(out.prompt, '1girl, smile, window light');
  });
}
