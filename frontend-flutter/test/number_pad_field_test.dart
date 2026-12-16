// 数字键盘 widget 测试：输入/小数点/退格/确定写回 + 退货"-"符号切换（出货为正、
// 负=退货）+ allowNegative/maxLength 约束。此前键盘行为全靠真机手点验证，改一处就
// 回归一次（v0.17.533/536 两次翻车），这里把交互规则固化下来。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:taozhu_app/widgets/number_pad_field.dart';

void main() {
  // 测试默认画布 800x600：键盘弹层高度上限 9/16，含"-"键时内容会溢出屏幕，
  // 拉高画布保证所有键可见可点（tester.view 只能在 testWidgets 内设置，
  // binding.setSurfaceSize 在 setUpAll 里会触发 inTest 断言——CI 上踩过）
  Future<void> pumpField(
    WidgetTester tester, {
    required TextEditingController controller,
    bool allowNegative = false,
    int? maxLength,
    ValueChanged<String>? onChanged,
  }) async {
    tester.view.physicalSize = const Size(800, 1280);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NumberPadField(
          controller: controller,
          label: '数量',
          allowNegative: allowNegative,
          maxLength: maxLength,
          onChanged: onChanged,
        ),
      ),
    ));
    // 点输入框弹键盘（弹层标题跟随初始值：空→（空），有值→原值）
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    final expectHeader = '当前值：${controller.text.isEmpty ? '（空）' : controller.text}';
    expect(find.text(expectHeader), findsOneWidget, reason: '键盘弹层应打开');
  }

  testWidgets('数字+小数点输入，确定写回 controller 并回调 onChanged', (tester) async {
    final controller = TextEditingController();
    String? changed;
    await pumpField(tester, controller: controller, onChanged: (v) => changed = v);
    for (final k in ['1', '2', '.', '5']) {
      await tester.tap(find.text(k));
      await tester.pump();
    }
    expect(find.text('当前值：12.5'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(controller.text, '12.5');
    expect(changed, '12.5');
    expect(find.text('当前值：12.5'), findsNothing, reason: '弹层应已关闭');
  });

  testWidgets('重复小数点被忽略', (tester) async {
    final controller = TextEditingController();
    await pumpField(tester, controller: controller);
    for (final k in ['1', '.', '2', '.']) {
      await tester.tap(find.text(k));
      await tester.pump();
    }
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(controller.text, '1.2');
  });

  testWidgets('退格删除末位', (tester) async {
    final controller = TextEditingController();
    await pumpField(tester, controller: controller);
    for (final k in ['1', '2', '⌫']) {
      await tester.tap(find.text(k));
      await tester.pump();
    }
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(controller.text, '1');
  });

  testWidgets('"-"键切换符号：默认正数=出货，按一次负=退货，再按取消', (tester) async {
    final controller = TextEditingController();
    await pumpField(tester, controller: controller, allowNegative: true);
    await tester.tap(find.text('-'));
    await tester.pump();
    await tester.tap(find.text('5'));
    await tester.pump();
    expect(find.text('当前值：-5'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(controller.text, '-5');
  });

  testWidgets('"-"再按一次恢复正数', (tester) async {
    final controller = TextEditingController();
    await pumpField(tester, controller: controller, allowNegative: true);
    await tester.tap(find.text('-'));
    await tester.pump();
    await tester.tap(find.text('-'));
    await tester.pump();
    await tester.tap(find.text('3'));
    await tester.pump();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(controller.text, '3');
  });

  testWidgets('allowNegative=false 不显示"-"键', (tester) async {
    final controller = TextEditingController();
    await pumpField(tester, controller: controller, allowNegative: false);
    expect(find.text('-'), findsNothing);
    // 底行只有 . 0 ⌫（无符号键）
    expect(find.text('.'), findsOneWidget);
    expect(find.text('0'), findsOneWidget);
  });

  testWidgets('maxLength 超长忽略', (tester) async {
    final controller = TextEditingController();
    await pumpField(tester, controller: controller, maxLength: 2);
    for (final k in ['1', '2', '3']) {
      await tester.tap(find.text(k));
      await tester.pump();
    }
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(controller.text, '12');
  });

  testWidgets('弹层沿用初始值继续编辑（取消不写回）', (tester) async {
    final controller = TextEditingController(text: '7');
    await pumpField(tester, controller: controller);
    expect(find.text('当前值：7'), findsOneWidget);
    await tester.tap(find.text('8'));
    await tester.pump();
    // 点弹层外关闭（不按确定）→ 不写回
    await tester.tapAt(const Offset(400, 40));
    await tester.pumpAndSettle();
    expect(controller.text, '7');
  });
}
