// 业务日期（东八区日历日）单测：北京时间 00:00–08:00 时 UTC 仍是前一天，
// 直接 toISOString 会把单写到昨天（跨月=整月错位）——这条口径必须钉死。
import { describe, expect, it } from 'vitest';
import { addDaysISO, localTodayISO } from '../biz-date';

describe('localTodayISO（东八区日历日）', () => {
  it('UTC 20:00 = 北京次日 04:00 → 取次日', () => {
    expect(localTodayISO(new Date('2026-12-15T20:00:00Z'))).toBe('2026-12-16');
  });
  it('UTC 10:00 = 北京 18:00 → 当日', () => {
    expect(localTodayISO(new Date('2026-12-15T10:00:00Z'))).toBe('2026-12-15');
  });
  it('UTC 16:00（北京 0 点整）→ 次日', () => {
    expect(localTodayISO(new Date('2026-12-15T16:00:00Z'))).toBe('2026-12-16');
  });
  it('跨月临界：UTC 30 日 20:00 → 北京 31 日', () => {
    expect(localTodayISO(new Date('2026-12-30T20:00:00Z'))).toBe('2026-12-31');
  });
});

describe('addDaysISO（纯 UTC 日历日加减）', () => {
  it('跨月进位', () => {
    expect(addDaysISO('2026-12-31', 1)).toBe('2027-01-01');
  });
  it('跨年进位', () => {
    expect(addDaysISO('2026-12-31', 2)).toBe('2027-01-02');
  });
  it('退到上月（平年 2 月）', () => {
    expect(addDaysISO('2026-03-01', -1)).toBe('2026-02-28');
  });
  it('退到上月（闰年 2 月）', () => {
    expect(addDaysISO('2024-03-01', -1)).toBe('2024-02-29');
  });
  it('非法日期原样返回', () => {
    expect(addDaysISO('不是日期', 1)).toBe('不是日期');
  });
  it('月末 31 日存在时跨月直接落 30/31', () => {
    expect(addDaysISO('2026-01-31', 1)).toBe('2026-02-01');
  });
});
