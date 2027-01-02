/// 对账单模板渲染：跨月自定义账期（rangeMode）回归。
/// 此前 `_dailyOf` 只聚合 from 所在月 → 自定义跨月账期生成的日行/合计只有单月数据。
import 'package:flutter_test/flutter_test.dart';
import 'package:taozhu_app/statement_tmpl.dart';

TemplateData mkData({
  String from = '2026-12-01',
  String to = '2026-12-31',
  List<Map<String, dynamic>> sales = const [],
}) =>
    TemplateData(sales: sales, from: from, to: to, clientName: '测试店');

XlsCfg mkCfg(List<TmplComp> comps) => XlsCfg()..comps = comps;

void main() {
  final sales = <Map<String, dynamic>>[
    {'amount': 10, 'item_name': '苹果', 'quantity': 1, 'unit': '斤', 'happened_at': '2026-12-30'},
    {'amount': 20, 'item_name': '苹果', 'quantity': 2, 'unit': '斤', 'happened_at': '2026-12-31'},
    {'amount': 30, 'item_name': '苹果', 'quantity': 3, 'unit': '斤', 'happened_at': '2027-01-01'},
    {'amount': 40, 'item_name': '苹果', 'quantity': 4, 'unit': '斤', 'happened_at': '2027-01-02'},
  ];

  test('标准模板跨月：日行按实际日期展开、合计含整段数据（不只 from 月）', () {
    final cfg = XlsCfg()..grid = defaultTemplateGrid();
    final rows = renderTemplateRows(cfg, mkData(from: '2026-12-30', to: '2027-01-02', sales: sales));
    expect(rows.first.first.text, contains('2026-12-30 至 2027-01-02'));
    expect(
      rows.any((r) => r.length >= 2 && r[0].text == '2026.12.30' && r[1].text == '10.00'),
      isTrue,
    );
    expect(
      rows.any((r) => r.length >= 2 && r[0].text == '2027.1.2' && r[1].text == '40.00'),
      isTrue,
    );
    final totalRow = rows.firstWhere((r) => r[0].text == '合计');
    expect(totalRow[1].text, '100.00');
  });

  test('{月合计}/days 组件跨月：整段合计 + 实际日期标签', () {
    final d = mkData(from: '2026-12-30', to: '2027-01-02', sales: sales);
    final rows = renderTemplateRows(
      mkCfg([TmplComp(type: 'text', text: '{月合计}')]),
      d,
    );
    expect(rows[0][0].text, '100.00');
    final days = renderTemplateRows(mkCfg([TmplComp(type: 'days')]), d);
    expect(days.length, 6); // 表头 + 4 天 + 总计
    expect([days[1][0].text, days[1][1].text], ['2026.12.30', '10.00']);
    expect([days[4][0].text, days[4][1].text], ['2027.1.2', '40.00']);
    expect([days[5][0].text, days[5][1].text], ['总计', '100.00']);
  });

  test('同月账期行为不变（1..31 日行 + 合计）', () {
    final cfg = XlsCfg()..grid = defaultTemplateGrid();
    final rows = renderTemplateRows(
      cfg,
      mkData(
        from: '2026-12-01',
        to: '2026-12-31',
        sales: [
          {'amount': 9, 'item_name': '苹果', 'quantity': 1, 'unit': '斤', 'happened_at': '2026-12-05'},
        ],
      ),
    );
    expect(
      rows.any((r) => r.length >= 2 && r[0].text == '2026.12.5' && r[1].text == '9.00'),
      isTrue,
    );
    final totalRow = rows.firstWhere((r) => r[0].text == '合计');
    expect(totalRow[1].text, '9.00');
    expect(rows.length, 34); // 标题+表头+31天+合计
  });
}
