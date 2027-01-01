// 金额口径单测（对齐 App test/money_test.dart）：roundMoney 进位临界（四舍五入/5舍6入、
// 负数对称）、roundingCfg 本地缓存兜底、fmtPrice 输入值去尾零不进位、fmtByUnit 抹零精度。
// money.ts 引用 uni.* 全局与 ../api（网络）——先桩后动态导入，单测不碰小程序运行时。
import { beforeAll, describe, expect, it } from 'vitest';
import type * as moneyModule from '../money';

let roundMoney: typeof moneyModule.roundMoney;
let roundAmount: typeof moneyModule.roundAmount;
let fmtAmount: typeof moneyModule.fmtAmount;
let fmtPrice: typeof moneyModule.fmtPrice;
let fmtByUnit: typeof moneyModule.fmtByUnit;
let displayUnitOf: typeof moneyModule.displayUnitOf;
let applyRounding: typeof moneyModule.applyRounding;

beforeAll(async () => {
  // uni 全局桩：空 storage → roundingCfg 回落默认（carry=0.5 四舍五入、digits=2 分）
  (globalThis as Record<string, unknown>).uni = {
    getStorageSync: () => '',
    setStorageSync: () => undefined,
  };
  ({ roundMoney, roundAmount, fmtAmount, fmtPrice, fmtByUnit, displayUnitOf, applyRounding } = await import('../money'));
});

describe('roundMoney 进位临界舍入（负数对称）', () => {
  it('四舍五入（carry=0.5）', () => {
    expect(roundMoney(2.5, 0.5, 0)).toBe(3);
    expect(roundMoney(2.4, 0.5, 0)).toBe(2);
    expect(roundMoney(1.25, 0.5, 1)).toBe(1.3);
    expect(roundMoney(1.24, 0.5, 1)).toBe(1.2);
  });
  it('5舍6入（carry=0.6）', () => {
    expect(roundMoney(2.5, 0.6, 0)).toBe(2); // 临界位 5 舍
    expect(roundMoney(2.6, 0.6, 0)).toBe(3); // 临界位 6 入
  });
  it('负数对称（远离零）', () => {
    expect(roundMoney(-2.5, 0.5, 0)).toBe(-3);
    expect(roundMoney(-2.4, 0.5, 0)).toBe(-2);
  });
});

describe('roundingCfg 默认与 applyRounding 缓存', () => {
  it('无缓存时按默认口径（四舍五入到分）', () => {
    expect(roundAmount(2.005)).toBe(2.01);
    expect(fmtAmount(3)).toBe('3.00');
  });
  it('applyRounding 后跟随新口径', () => {
    applyRounding(0.6, 0); // 5舍6入 + 精度元
    expect(roundAmount(2.5)).toBe(2);
    expect(roundAmount(2.6)).toBe(3);
    expect(fmtAmount(3.4)).toBe('3');
    applyRounding(0.5, 2); // 还原默认，避免影响后续用例
    expect(fmtAmount(3.4)).toBe('3.40');
  });
  it('非法配置不生效（沿用当前口径）', () => {
    applyRounding(0.5, 2); // 先回到默认口径
    applyRounding(2, 2); // carry 越界 → 忽略
    expect(roundAmount(2.005)).toBe(2.01); // 仍是 carry=0.5 四舍五入
    applyRounding(0.5, 5); // digits 非法 → 忽略
    expect(fmtAmount(3.4)).toBe('3.40'); // 仍是 2 位精度
  });
});

describe('fmtPrice 输入值显示：最多 2 位去尾零（不进位）', () => {
  it('去零', () => {
    expect(fmtPrice(3)).toBe('3');
    expect(fmtPrice(3.5)).toBe('3.5');
    expect(fmtPrice(0.1)).toBe('0.1');
    expect(fmtPrice(0)).toBe('0');
  });
  it('价格 2.58 不能显示成 2.6', () => {
    expect(fmtPrice(2.58)).toBe('2.58');
    expect(fmtPrice(-9)).toBe('-9');
  });
});

describe('fmtByUnit 欠款按店铺精度显示', () => {
  it('元=整数', () => {
    expect(fmtByUnit(1234.5, 'yuan')).toBe('1235');
    expect(fmtByUnit(-1234.5, 'yuan')).toBe('-1235'); // 负半元远离零（对齐 Dart round，三端一致）
  });
  it('角=1 位', () => {
    expect(fmtByUnit(12.34, 'jiao')).toBe('12.3');
  });
  it('分=按口径 2 位（无千分位——uni 交易金额口径）', () => {
    expect(fmtByUnit(1234.5, 'fen')).toBe('1234.50');
    expect(fmtByUnit(1234.5)).toBe('1234.50'); // 空档位=分
  });
});

describe('displayUnitOf 店铺显示精度（未回款等）', () => {
  it('不舍零店跟随全局舍入位数（不能拿抹零档位 round_unit 当显示精度）', () => {
    applyRounding(0.5, 2);
    expect(displayUnitOf('none', 'yuan')).toBe('fen');
    expect(displayUnitOf('', 'yuan')).toBe('fen');
    applyRounding(0.5, 1);
    expect(displayUnitOf('none', 'yuan')).toBe('jiao');
    applyRounding(0.5, 0);
    expect(displayUnitOf('none', 'yuan')).toBe('yuan');
    applyRounding(0.5, 2); // 还原默认
  });
  it('抹零店按店铺 round_unit；缺省 fen', () => {
    expect(displayUnitOf('day', 'yuan')).toBe('yuan');
    expect(displayUnitOf('txn', 'jiao')).toBe('jiao');
    expect(displayUnitOf('total', 'fen')).toBe('fen');
    expect(displayUnitOf('day', '')).toBe('fen');
  });
});
