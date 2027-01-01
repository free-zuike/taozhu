// 金额工具单测：输入框去尾零（fmtPrice/fmtNumInput——曾出现编辑框 3.00 要手动删 0）、
// 舍入口径（roundMoney 进位临界/负数对称）、抹零取整（floorToUnit）、配置归一化。
import 'package:flutter_test/flutter_test.dart';
import 'package:taozhu_app/utils/money.dart';

void main() {
  group('fmtPrice 输入值显示：最多 2 位去尾零（不进位）', () {
    test('整数与小数去零', () {
      expect(fmtPrice(3), '3');
      expect(fmtPrice(3.00), '3');
      expect(fmtPrice(3.50), '3.5');
      expect(fmtPrice(0.10), '0.1');
      expect(fmtPrice(0), '0');
      expect(fmtPrice(2.58), '2.58'); // 三位输入值不该进位成 2.6
      expect(fmtPrice(-9), '-9');
      expect(fmtPrice(1234.56), '1234.56');
    });
  });

  group('fmtNumInput 数量显示：去尾零但不舍入（0.125 保留）', () {
    test('去零', () {
      expect(fmtNumInput(3.00), '3');
      expect(fmtNumInput(3.50), '3.5');
      expect(fmtNumInput(0.10), '0.1');
      expect(fmtNumInput(-3.0), '-3');
    });
    test('不悄悄舍入数量', () {
      expect(fmtNumInput(0.125), '0.125'); // 三位数量是合法输入，编辑时不能被改
      expect(fmtNumInput(10), '10');
    });
  });

  group('roundMoney 进位临界舍入（负数对称）', () {
    test('四舍五入（carry=0.5）', () {
      expect(roundMoney(2.5, 0.5, 0), 3);
      expect(roundMoney(2.4, 0.5, 0), 2);
      expect(roundMoney(1.25, 0.5, 1), 1.3);
      expect(roundMoney(1.24, 0.5, 1), 1.2);
    });
    test('5舍6入（carry=0.6）', () {
      expect(roundMoney(2.5, 0.6, 0), 2); // 临界位 5 舍
      expect(roundMoney(2.6, 0.6, 0), 3); // 临界位 6 入
    });
    test('负数对称（远离零）', () {
      expect(roundMoney(-2.5, 0.5, 0), -3);
      expect(roundMoney(-2.4, 0.5, 0), -2);
    });
  });

  group('floorToUnit 抹零向下取整（负数同向）', () {
    test('元/角/分档位', () {
      expect(floorToUnit(2.99, 'yuan'), 2);
      expect(floorToUnit(1.29, 'jiao'), 1.2);
      expect(floorToUnit(1.239, 'fen'), 1.23);
    });
    test('负数对称（-2.99 抹到 -2）', () {
      expect(floorToUnit(-2.99, 'yuan'), -2);
    });
  });

  group('normalizeRoundConfig 非法值兜底', () {
    test('合法配置透传', () {
      final r = normalizeRoundConfig('day', 'fen', 0.6);
      expect(r.stage, 'day');
      expect(r.unit, 'fen');
      expect(r.carry, 0.6);
    });
    test('非法值回退默认', () {
      expect(normalizeRoundConfig('xxx', 'jiao', null).stage, 'none');
      expect(normalizeRoundConfig('total', 'xxx', null).unit, 'yuan');
      expect(normalizeRoundConfig('total', 'yuan', 2).carry, null); // 越界 carry 丢弃
    });
  });

  group('fmtByUnit 欠款按店铺精度显示', () {
    test('元=整数（千分位）', () {
      expect(fmtByUnit(1234.5, 'yuan'), '1,235');
      expect(fmtByUnit(-1234.5, 'yuan'), '-1,235');
    });
    test('角=1 位', () {
      expect(fmtByUnit(12.34, 'jiao'), '12.3');
    });
    test('分=2 位（走 fmtMoney 千分位）', () {
      expect(fmtByUnit(1234.5, 'fen'), '1,234.50');
    });
  });

  group('displayUnitOf 店铺显示精度（未回款等）', () {
    test('不舍零店跟随全局舍入位数（默认 2 位=分），不直接用 round_unit', () {
      // 未加载舍入口径时默认 digits=2；none+yuan 不能显示成整数
      expect(displayUnitOf('none', 'yuan'), 'fen');
      expect(displayUnitOf('', 'yuan'), 'fen');
    });
    test('抹零店按店铺 round_unit；缺省 fen', () {
      expect(displayUnitOf('day', 'yuan'), 'yuan');
      expect(displayUnitOf('txn', 'jiao'), 'jiao');
      expect(displayUnitOf('total', 'fen'), 'fen');
      expect(displayUnitOf('day', ''), 'fen');
    });
  });
}
