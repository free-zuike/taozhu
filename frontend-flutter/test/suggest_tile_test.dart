// 商品联想候选交互测试：v0.17.533/536 两次「首次联想点不上」都靠真机手点回归，
// 这里把判定规则固化——①指针抬起即选中且只回调一次（输入法吞 onTap 的兜底通道）；
// ②按住拖动超过阈值视为滚动，不选中；③点候选不算「点输入框外部」，
// 不会先收起列表导致点击落空（TextFieldTapRegion）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taozhu_app/theme.dart';
import 'package:taozhu_app/widgets/suggest_tile.dart';

Widget _wrap(Widget child, {void Function(PointerDownEvent)? onTapOutside}) {
  return MaterialApp(
    theme: buildLightTheme(const Color(0xFF409EFF)),
    home: Scaffold(
      body: Column(children: [
        if (onTapOutside != null)
          TextField(
            onTapOutside: (e) => onTapOutside(e),
            decoration: const InputDecoration(labelText: '商品名称'),
          ),
        child,
      ]),
    ),
  );
}

void main() {
  testWidgets('点击候选只回调一次（指针抬起 + InkWell.onTap 不重复）', (tester) async {
    var picks = 0;
    await tester.pumpWidget(_wrap(SuggestPanel(children: [
      SuggestTile(title: '苹果', subtitle: '水果', onPick: () async => picks++),
    ])));
    await tester.tap(find.text('苹果'));
    await tester.pumpAndSettle();
    expect(picks, 1);
  });

  testWidgets('按住拖动超过阈值不选中（滚动容错）', (tester) async {
    var picks = 0;
    await tester.pumpWidget(_wrap(SuggestPanel(children: [
      SuggestTile(title: '苹果', onPick: () async => picks++),
    ])));
    final center = tester.getCenter(find.text('苹果'));
    final g = await tester.startGesture(center);
    await g.moveBy(const Offset(0, 24));
    await g.up();
    await tester.pumpAndSettle();
    expect(picks, 0);
  });

  testWidgets('点候选不算点输入框外部：onTapOutside 不触发，点拾起后正常选中', (tester) async {
    var outside = 0;
    var picks = 0;
    await tester.pumpWidget(_wrap(
      SuggestPanel(children: [
        SuggestTile(title: '苹果', onPick: () async => picks++),
      ]),
      onTapOutside: (_) => outside++,
    ));
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    await tester.tap(find.text('苹果'));
    await tester.pumpAndSettle();
    expect(outside, 0, reason: '候选面板属文本点按区域，不应触发 onTapOutside');
    expect(picks, 1);
  });
}
