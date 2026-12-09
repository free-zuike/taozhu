/** 对账单分享页：出货/退货合计拆分与旧 payload 兼容（退货不应被算进"出货合计"）。 */
import { describe, expect, it } from 'vitest';
import { renderShareHtml } from '../src/routes/share';

describe('对账单分享页金额渲染', () => {
  it('新 payload：出货只算正数、退货单列，退货行金额显示 -¥', () => {
    const html = renderShareHtml(JSON.stringify({
      client: 'A店', from: '2026-09-01', to: '2026-09-30', debt: 12,
      sale_gross: 21, sale_returns: 9,
      sales: [
        { date: '2026-09-01', name: 'A店', items: '白菜 ×7斤', amount: 21 },
        { date: '2026-09-02', name: 'A店', items: '白菜 退货 3斤', amount: -9 },
      ],
      payments: [{ date: '2026-09-03', method: '微信', amount: 0, waived: 0 }],
    }));
    expect(html).toContain('出货合计 ¥21.00');
    expect(html).toContain('退货合计 -¥9.00');
    expect(html).toContain('-¥9.00');
    expect(html).not.toContain('出货合计 ¥12.00');
  });

  it('旧 payload（无拆分字段）：回退为明细净额，不显示退货合计', () => {
    const html = renderShareHtml(JSON.stringify({
      client: 'A店', from: '2026-09-01', to: '2026-09-30', debt: 0,
      sales: [{ date: '2026-09-01', name: 'A店', items: '白菜 ×4斤', amount: 12 }],
      payments: [],
    }));
    expect(html).toContain('出货合计 ¥12.00');
    expect(html).not.toContain('退货合计');
  });
});
