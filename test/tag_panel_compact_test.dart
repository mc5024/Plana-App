// 精简词条栏回归测试:单行双胶囊布局、窄屏适配与「⋯」二级菜单能力。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/editor/editor_models.dart';
import 'package:plana_app/features/editor/widgets/tag_panel.dart';

Tok _tok({
  String name = 'blue eyes',
  int braceLevel = 0,
  double numMult = 1.0,
  bool disabled = false,
  double groupMult = 1.0,
}) => Tok(
  segStart: 0,
  segEnd: name.length,
  coreStart: 0,
  coreEnd: name.length,
  innerStart: 0,
  innerEnd: name.length,
  nameStart: 0,
  nameEnd: name.length,
  braceLevel: braceLevel,
  numMult: numMult,
  disabled: disabled,
  name: name,
  trans: '蓝眼',
  groupMult: groupMult,
);

Widget _host({
  required bool compact,
  bool tightBottom = false,
  Tok? tok,
  bool favorited = false,
  VoidCallback? onOpenDetail,
  VoidCallback? onToggleFavorite,
  VoidCallback? onSelectGroup,
  VoidCallback? sdConvert,
  void Function(String name)? onRename,
  VoidCallback? onClose,
}) => MaterialApp(
  theme: AppTheme.light(),
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: TagPanel(
        tok: tok ?? _tok(),
        count: 1234567,
        related: const ['blue hair', 'green eyes'],
        compact: compact,
        tightBottom: tightBottom,
        favorited: favorited,
        onOpenDetail: onOpenDetail,
        onToggleFavorite: onToggleFavorite,
        onSelectGroup: onSelectGroup,
        sdConvert: sdConvert,
        onRename: onRename,
        onWrap: (_) {},
        onSetMult: (_) {},
        onClear: () {},
        onToggleDisabled: () {},
        onDelete: () {},
        onAddRelated: (_) {},
        onClose: onClose ?? () {},
      ),
    ),
  ),
);

void main() {
  Future<void> pumpAt(WidgetTester t, Widget w, {double width = 369}) async {
    t.view.physicalSize = Size(width * 3, 800 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(w);
    await t.pumpAndSettle();
  }

  testWidgets('精简版保持单行且高度显著低于完整版', (t) async {
    await pumpAt(t, _host(compact: true));
    final compactH = t.getSize(find.byType(TagPanel)).height;
    expect(compactH, lessThanOrEqualTo(52), reason: '单行 38dp 胶囊 + 上下内边距');

    await pumpAt(t, _host(compact: true, tightBottom: true));
    final tightH = t.getSize(find.byType(TagPanel)).height;
    expect(tightH, lessThan(compactH), reason: '紧贴底栏时省去底边 6dp 内边距');

    await pumpAt(t, _host(compact: false));
    final fullH = t.getSize(find.byType(TagPanel)).height;
    expect(compactH, lessThan(fullH / 2));
  });

  testWidgets('主行控件齐全:括号 / 加减 / 读数 / 复位 / 禁用 / 删除 / 更多', (t) async {
    await pumpAt(t, _host(compact: true, tok: _tok(numMult: 1.2)));

    expect(find.text('[ ]'), findsOneWidget);
    expect(find.text('{ }'), findsOneWidget);
    expect(find.byIcon(Icons.remove), findsOneWidget);
    expect(find.byIcon(Icons.add), findsOneWidget);
    expect(find.text('×1.2'), findsOneWidget);
    expect(find.byIcon(Icons.restart_alt_rounded), findsOneWidget);
    expect(find.byIcon(Icons.visibility_off), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsOneWidget);
    expect(find.byIcon(Icons.more_horiz_rounded), findsOneWidget);
  });

  testWidgets('×1 常驻显示、括号档计入读数、禁用态切睁眼图标', (t) async {
    await pumpAt(t, _host(compact: true));
    expect(find.text('×1'), findsOneWidget);

    await pumpAt(t, _host(compact: true, tok: _tok(braceLevel: 2)));
    expect(find.text('×1.1'), findsOneWidget);

    await pumpAt(t, _host(compact: true, tok: _tok(disabled: true)));
    expect(find.byIcon(Icons.visibility), findsOneWidget);
    expect(find.byIcon(Icons.visibility_off), findsNothing);
  });

  testWidgets('括号键文字不超出按钮宽', (t) async {
    await pumpAt(t, _host(compact: true));
    for (final label in ['[ ]', '{ }']) {
      final text = t.getSize(find.text(label));
      final btn = t.getSize(
        find
            .ancestor(of: find.text(label), matching: find.byType(SizedBox))
            .first,
      );
      expect(text.width, lessThanOrEqualTo(btn.width));
    }
  });

  testWidgets('360 / 369 宽度一屏摆下不滚,280 极窄退化横向可滚且不溢出', (t) async {
    for (final w in [369.0, 360.0]) {
      await pumpAt(t, _host(compact: true, tok: _tok(numMult: 1.2)), width: w);
      expect(t.takeException(), isNull, reason: '$w');
      expect(
        find.byType(SingleChildScrollView),
        findsNothing,
        reason: '$w 不应退化为横向滚动',
      );
    }

    await pumpAt(t, _host(compact: true, tok: _tok(numMult: 1.2)), width: 280);
    expect(t.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsWidgets);
    expect(find.byIcon(Icons.more_horiz_rounded), findsOneWidget);
  });

  testWidgets('「⋯」菜单承接详情 / 收藏 / 选中整组 / SD 转换 / 关闭', (t) async {
    var detailTapped = false;
    var favTapped = false;
    var groupTapped = false;
    var sdTapped = false;
    var closeTapped = false;

    Future<void> openMenu() async {
      await t.tap(find.byIcon(Icons.more_horiz_rounded));
      await t.pumpAndSettle();
    }

    await pumpAt(
      t,
      _host(
        compact: true,
        tok: _tok(numMult: 1.2, groupMult: 1.15),
        onOpenDetail: () => detailTapped = true,
        onToggleFavorite: () => favTapped = true,
        onSelectGroup: () => groupTapped = true,
        sdConvert: () => sdTapped = true,
        onClose: () => closeTapped = true,
      ),
    );

    await openMenu();
    expect(find.text('blue eyes'), findsOneWidget);
    expect(find.text('蓝眼'), findsOneWidget);
    await t.tap(find.byIcon(Icons.info_outline_rounded));
    await t.pumpAndSettle();
    expect(detailTapped, isTrue);

    await openMenu();
    await t.tap(find.byIcon(Icons.star_outline_rounded));
    await t.pumpAndSettle();
    expect(favTapped, isTrue);

    await openMenu();
    await t.tap(find.textContaining('×1.15'));
    await t.pumpAndSettle();
    expect(groupTapped, isTrue);

    await openMenu();
    await t.tap(find.byIcon(Icons.autorenew));
    await t.pumpAndSettle();
    expect(sdTapped, isTrue);

    await openMenu();
    await t.tap(find.byIcon(Icons.close));
    await t.pumpAndSettle();
    expect(closeTapped, isTrue);
  });

  testWidgets('芯片模式从「⋯」进入单行行内改名并提交', (t) async {
    String? renamed;
    await pumpAt(
      t,
      _host(compact: true, onRename: (v) => renamed = v),
    );

    await t.tap(find.byIcon(Icons.more_horiz_rounded));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.edit_outlined));
    await t.pumpAndSettle();

    expect(find.byType(TextField), findsOneWidget);
    expect(t.getSize(find.byType(TagPanel)).height, lessThanOrEqualTo(52));

    await t.enterText(find.byType(TextField), 'red eyes');
    await t.tap(find.byIcon(Icons.check));
    await t.pumpAndSettle();

    expect(renamed, 'red eyes');
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('点击「⋯」菜单与操作项不抢正文输入框焦点', (t) async {
    final focus = FocusNode();
    final ctrl = TextEditingController(text: 'blue eyes');
    var favTapped = false;
    addTearDown(() {
      focus.dispose();
      ctrl.dispose();
    });

    await pumpAt(
      t,
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Column(
            children: [
              Expanded(
                child: TextField(controller: ctrl, focusNode: focus),
              ),
              TagPanel(
                tok: _tok(numMult: 1.2),
                count: 1234567,
                related: const [],
                compact: true,
                tightBottom: true,
                onToggleFavorite: () => favTapped = true,
                onWrap: (_) {},
                onSetMult: (_) {},
                onClear: () {},
                onToggleDisabled: () {},
                onDelete: () {},
                onAddRelated: (_) {},
                onClose: () {},
              ),
            ],
          ),
        ),
      ),
    );

    focus.requestFocus();
    await t.pumpAndSettle();
    expect(focus.hasFocus, isTrue);

    await t.tap(find.byIcon(Icons.more_horiz_rounded));
    await t.pumpAndSettle();
    expect(find.text('blue eyes'), findsWidgets);
    expect(focus.hasFocus, isTrue, reason: '打开三点浮层菜单不应丢焦点');

    await t.tap(find.byIcon(Icons.star_outline_rounded));
    await t.pumpAndSettle();
    expect(favTapped, isTrue);
    expect(focus.hasFocus, isTrue, reason: '点菜单项后焦点仍应留在输入框');
  });
}
