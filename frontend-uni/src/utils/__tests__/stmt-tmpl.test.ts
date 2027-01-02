// 对账单模板渲染单测（对齐 App test/statement_totals_test.dart）：出货/退货拆分
// （负金额=退货、退货合计单列）、行级/整单两种数据形态、stats 统计卡、明细行、
// 月度日聚合变量。此前 {退货合计} 与明细行靠真机肉眼验证，回归过一次。
import { describe, expect, it } from 'vitest';
import { renderTemplateRows, defaultStdTemplate, defaultMultiTemplate, type TemplateData, type XlsCfg } from '../stmt-tmpl';

function mkCfg(comps: Array<{ type: string; text: string; align?: string }>): XlsCfg {
  return {
    name: '测试', title: '陶朱对账单', orientation: 'portrait', content: '', grid: [], colAligns: [],
    comps: comps.map((c) => ({ type: c.type, text: c.text, align: c.align ?? 'left' })),
    headClient: true, headPeriod: true, headSaleTotal: true, headPayTotal: true, headDebt: true,
    mode: 'detail', colDate: true, colItem: true, colQty: true, colPrice: true, colAmount: true,
  };
}

function mkData(partial: Partial<TemplateData> = {}): TemplateData {
  return {
    sales: [], payments: [], from: '2026-12-01', to: '2026-12-31', clientName: '测试店',
    debtEnd: 0, debtUnit: 'fen', roundMode: true, displayUnit: 'fen', ...partial,
  };
}

describe('出货/退货拆分（行级 sale_items 形态）', () => {
  it('{出货合计} 只算正数、{退货合计} 单列负数、{收款合计} 含减免', () => {
    const d = mkData({
      sales: [
        { amount: 100, item_name: '苹果', quantity: 10, unit: '斤', happened_at: '2026-12-05' },
        { amount: -9, item_name: '苹果', quantity: -3, unit: '斤', happened_at: '2026-12-06' },
      ],
      payments: [{ amount: 48, waived: 2 }],
    });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: 'G={出货合计}|R={退货合计}|P={收款合计}|N={出货笔数}' }]), d);
    expect(rows[0][0].t).toBe('G=100.00|R=-9.00|P=50.00|N=2');
  });

  it('无退货时 {退货合计} 为 0.00（不出负零）', () => {
    const d = mkData({ sales: [{ amount: 100, item_name: '苹果', quantity: 10, unit: '斤', happened_at: '2026-12-05' }] });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: '{退货合计}' }]), d);
    expect(rows[0][0].t).toBe('0.00');
  });

  it('整单旧形态（items 数组）逐行拆：行金额合计进出货合计', () => {
    const d = mkData({
      sales: [{
        happened_at: '2026-12-05',
        items: [
          { amount: 12, item_name: '梨', quantity: 2, unit: '斤', happened_at: '2026-12-05' },
          { amount: 8, item_name: '枣', quantity: 1, unit: '斤', happened_at: '2026-12-06' },
        ],
      }],
    });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: '{出货合计}' }]), d);
    expect(rows[0][0].t).toBe('20.00');
  });
});

describe('stats 统计卡：退货列只在有退货时出现', () => {
  it('有退货 → 出货/退货/收款/欠款 4 格', () => {
    const d = mkData({
      sales: [
        { amount: 100, item_name: '苹果', quantity: 10, unit: '斤', happened_at: '2026-12-05' },
        { amount: -9, item_name: '苹果', quantity: -3, unit: '斤', happened_at: '2026-12-06' },
      ],
    });
    const rows = renderTemplateRows(mkCfg([{ type: 'stats', text: '' }]), d);
    expect(rows.length).toBe(1);
    expect(rows[0].length).toBe(4);
    expect(rows[0][0].t).toContain('出货合计');
    expect(rows[0][1].t).toContain('退货合计');
    expect(rows[0][1].t).toContain('-9.00');
    expect(rows[0][2].t).toContain('收款合计');
    expect(rows[0][3].t).toContain('期末欠款');
  });

  it('无退货 → 3 格（不出现退货合计空卡）', () => {
    const d = mkData({ sales: [{ amount: 100, item_name: '苹果', quantity: 10, unit: '斤', happened_at: '2026-12-05' }] });
    const rows = renderTemplateRows(mkCfg([{ type: 'stats', text: '' }]), d);
    expect(rows[0].length).toBe(3);
    expect(rows[0].some((c) => c.t.includes('退货合计'))).toBe(false);
  });
});

describe('detail 明细行', () => {
  it('退货行数量带负号、金额为负', () => {
    const d = mkData({
      sales: [
        { amount: 100, item_name: '苹果', quantity: 10, unit: '斤', happened_at: '2026-12-05' },
        { amount: -9, item_name: '苹果', quantity: -3, unit: '斤', happened_at: '2026-12-06' },
      ],
    });
    const rows = renderTemplateRows(mkCfg([{ type: 'detail', text: '' }]), d);
    // 表头 + 2 行明细
    expect(rows.length).toBe(3);
    expect(rows[1].map((c) => c.t)).toEqual(['2026-12-05', '苹果', '10斤', '100.00']);
    expect(rows[2].map((c) => c.t)).toEqual(['2026-12-06', '苹果', '-3斤', '-9.00']);
  });
});

describe('月度日聚合变量', () => {
  it('{月合计}/{1-10日合计}/{11-20日合计} 按日归属分段', () => {
    const d = mkData({
      sales: [
        { amount: 100, item_name: '苹果', quantity: 10, unit: '斤', happened_at: '2026-12-05' },
        { amount: 50, item_name: '梨', quantity: 5, unit: '斤', happened_at: '2026-12-15' },
        { amount: 30, item_name: '枣', quantity: 3, unit: '斤', happened_at: '2026-11-30' }, // 账期外不计
      ],
    });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: '{月合计}|{1-10日合计}|{11-20日合计}|{21-30日合计}' }]), d);
    expect(rows[0][0].t).toBe('150.00|100.00|50.00|0.00');
  });

  it('days 组件按 1..月末逐日 + 总计', () => {
    const d = mkData({ sales: [{ amount: 100, item_name: '苹果', quantity: 10, unit: '斤', happened_at: '2026-12-05' }] });
    const rows = renderTemplateRows(mkCfg([{ type: 'days', text: '' }]), d);
    expect(rows.length).toBe(33); // 表头 + 31 天 + 总计
    expect(rows[5].map((c) => c.t)).toEqual(['5日', '100.00']); // arr[4] 是 5 日
    const last = rows[rows.length - 1];
    expect(last.map((c) => c.t)).toEqual(['总计', '100.00']);
  });
});

describe('基础变量替换', () => {
  it('{店铺}/{账期}/{期末欠款}（分=2 位）', () => {
    const d = mkData({ debtEnd: 120 });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: '{店铺} {账期} {期末欠款}' }]), d);
    expect(rows[0][0].t).toBe('测试店 2026-12-01 至 2026-12-31 120.00');
  });
  it('欠款精度 yuan → 整元', () => {
    const d = mkData({ debtEnd: 120.45, debtUnit: 'yuan' });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: '{期末欠款}' }]), d);
    expect(rows[0][0].t).toBe('120');
  });
  it('负半元远离零（-1234.5 → -1235）：与 Dart num.round 对齐，三端同渲染', () => {
    const d = mkData({ debtEnd: -1234.5, debtUnit: 'yuan', displayUnit: 'yuan' });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: '{期末欠款}' }]), d);
    expect(rows[0][0].t).toBe('-1235');
    const rows2 = renderTemplateRows(mkCfg([{ type: 'stats', text: '' }]), d);
    const debtCell = rows2[0].find((c) => c.t.includes('期末欠款'));
    expect(debtCell?.t).toBe('期末欠款\n-1235');
  });
});

describe('跨月自定义账期（rangeMode）', () => {
  const sales = [
    { amount: 10, item_name: '苹果', quantity: 1, unit: '斤', happened_at: '2026-12-30' },
    { amount: 20, item_name: '苹果', quantity: 2, unit: '斤', happened_at: '2026-12-31' },
    { amount: 30, item_name: '苹果', quantity: 3, unit: '斤', happened_at: '2027-01-01' },
    { amount: 40, item_name: '苹果', quantity: 4, unit: '斤', happened_at: '2027-01-02' },
  ];

  it('标准模板：日行按实际日期展开、合计含整段数据（不只 from 月）', () => {
    const d = mkData({ from: '2026-12-30', to: '2027-01-02', sales });
    const rows = renderTemplateRows(defaultStdTemplate(), d);
    expect(rows[0][0].t).toContain('2026-12-30 至 2027-01-02');
    expect(rows.some((r) => r[0].t === '2026.12.30' && r[1].t === '10.00')).toBe(true);
    expect(rows.some((r) => r[0].t === '2027.1.2' && r[1].t === '40.00')).toBe(true);
    const totalRow = rows.find((r) => r[0].t === '合计');
    expect(totalRow?.[1].t).toBe('100.00'); // =sum(b3:b33) 重映射为覆盖 4 天
  });

  it('{月合计}/days 组件：整段合计 + 实际日期标签', () => {
    const d = mkData({ from: '2026-12-30', to: '2027-01-02', sales });
    const rows = renderTemplateRows(mkCfg([{ type: 'text', text: '{月合计}' }]), d);
    expect(rows[0][0].t).toBe('100.00');
    const days = renderTemplateRows(mkCfg([{ type: 'days', text: '' }]), d);
    expect(days.length).toBe(6); // 表头 + 4 天 + 总计
    expect(days[1].map((c) => c.t)).toEqual(['2026.12.30', '10.00']);
    expect(days[4].map((c) => c.t)).toEqual(['2027.1.2', '40.00']);
    expect(days[5].map((c) => c.t)).toEqual(['总计', '100.00']);
  });

  it('多栏模板：列数不变、行数按天数扩展，小计/总计覆盖整段', () => {
    const d = mkData({
      from: '2026-12-29', to: '2027-01-02',
      sales: [
        { amount: 1, item_name: '苹果', quantity: 1, unit: '斤', happened_at: '2026-12-29' },
        { amount: 2, item_name: '苹果', quantity: 2, unit: '斤', happened_at: '2027-01-02' },
      ],
    });
    const rows = renderTemplateRows(defaultMultiTemplate(), d);
    expect(rows.some((r) => r.some((c) => c.t === '2026.12.29'))).toBe(true);
    expect(rows.some((r) => r.some((c) => c.t === '2027.1.2'))).toBe(true);
    const totalRow = rows.find((r) => r[0].t === '总计');
    expect(totalRow?.[totalRow.length - 1].t).toBe('3.00');
  });

  it('同月账期行为不变（1..31 日行 + 合计）', () => {
    const d = mkData({ from: '2026-12-01', to: '2026-12-31', sales: [{ amount: 9, item_name: '苹果', quantity: 1, unit: '斤', happened_at: '2026-12-05' }] });
    const rows = renderTemplateRows(defaultStdTemplate(), d);
    expect(rows.some((r) => r[0].t === '2026.12.5' && r[1].t === '9.00')).toBe(true);
    const totalRow = rows.find((r) => r[0].t === '合计');
    expect(totalRow?.[1].t).toBe('9.00');
    expect(rows.length).toBe(34); // 标题+表头+31天+合计
  });
});
