/** 统计区间测试：summary/daily/clients 的自定义起止日期、按店过滤、欠款含区间前累计 */
import { beforeEach, describe, expect, it } from 'vitest';
import app from '../src/index';
import { ensureSchema, resetSchemaState } from '../src/schema';
import { hashPassword, randomId } from '../src/lib/password';
import { localTodayISO } from '../src/lib/biz-date';
import { createFakeD1, fakeAssets, type FakeD1 } from './helpers/fake-d1';

const JWT_SECRET = 'test-secret';
const BASE = 'http://localhost';

async function setup() {
  resetSchemaState();
  const db = await createFakeD1();
  await ensureSchema(db as never);
  const env = { DB: db, ASSETS: fakeAssets, JWT_SECRET };
  return { db, env };
}

async function call(
  env: { DB: FakeD1; ASSETS: typeof fakeAssets; JWT_SECRET: string },
  method: string,
  path: string,
  token?: string,
  body?: unknown,
): Promise<Response> {
  const headers: Record<string, string> = {};
  if (token) headers['Authorization'] = `Bearer ${token}`;
  if (body !== undefined) headers['Content-Type'] = 'application/json';
  return app.request(`${BASE}${path}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  }, env as never);
}

async function loginAdmin(env: { DB: FakeD1; ASSETS: typeof fakeAssets; JWT_SECRET: string }) {
  const res = await call(env, 'POST', '/api/v1/auth/bootstrap', undefined, { username: 'boss', password: 'admin1234' });
  return ((await res.json()) as { token: string }).token;
}

/** 直接造多日期数据（绕过 POST 接口的 now 日期限制） */
async function seed(db: FakeD1) {
  // 店铺 A/B
  await db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind('c-a', 'A店').run();
  await db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind('c-b', 'B店').run();
  // 商品白菜（进1出2）
  await db.prepare('INSERT INTO items (id, name) VALUES (?, ?)').bind('i-1', '白菜').run();
  await db.prepare('INSERT INTO item_prices (id, item_id, unit, purchase_price, sale_price) VALUES (?, ?, ?, ?, ?)')
    .bind('p-1', 'i-1', '斤', 1, 2).run();
  // 7月：A店出货100（区间前，计入截止欠款）——去单据化：行即主记录，无 sales 头
  await db.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
    .bind('si-0', 's-0', 'c-a', 'i-1', '斤', 50, 2, 1, 100, '2026-07-01').run();
  // 9月1日：A店出货50（毛利50）、9月2日 B店出货40
  await db.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
    .bind('si-1', 's-1', 'c-a', 'i-1', '斤', 25, 2, 1, 50, '2026-09-01').run();
  await db.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
    .bind('si-2', 's-2', 'c-b', 'i-1', '斤', 20, 2, 1, 40, '2026-09-02').run();
  // 9月3日：进货30——去单据化：无 purchases 头
  await db.prepare('INSERT INTO purchase_items (id, purchase_id, item_id, unit, quantity, purchase_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
    .bind('pi-1', 'pu-1', 'i-1', '斤', 30, 1, 30, '2026-09-03').run();
  // 9月4日：A店收款30
  await db.prepare('INSERT INTO payments (id, client_id, happened_at, amount) VALUES (?, ?, ?, ?)')
    .bind('pay-1', 'c-a', '2026-09-04', 30).run();
}

describe('统计区间', () => {
  let env: { DB: FakeD1; ASSETS: typeof fakeAssets; JWT_SECRET: string };
  let token: string;
  beforeEach(async () => {
    env = (await setup()).env;
    token = await loginAdmin(env);
    await seed(env.DB);
  });

  it('summary 区间汇总（出货/毛利/收款/进货）', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/summary?start=2026-09-01&end=2026-09-30', token);
    expect(res.status).toBe(200);
    const d = (await res.json()) as Record<string, number>;
    expect(d.sales_total).toBe(90);      // 50 + 40
    expect(d.gross_profit).toBe(45);     // 毛利 = (2-1)*45
    expect(d.paid_total).toBe(30);
    expect(d.purchase_total).toBe(30);
    expect(d.sales_count).toBe(2);
  });

  it('summary 欠款含区间前累计（截止 end 全部出货−收款）', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/summary?start=2026-09-01&end=2026-09-30', token);
    const d = (await res.json()) as Record<string, number>;
    expect(d.debt).toBe(160); // (100+50+40) − 30
  });

  it('summary 区间外无数据', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/summary?start=2026-10-01&end=2026-10-31', token);
    const d = (await res.json()) as Record<string, number>;
    expect(d.sales_total).toBe(0);
    expect(d.debt).toBe(160); // 截止10-31：190−30（区间后仍累计到 end）
  });

  it('summary 按店铺过滤', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/summary?start=2026-09-01&end=2026-09-30&client_id=c-a', token);
    const d = (await res.json()) as Record<string, number>;
    expect(d.sales_total).toBe(50);   // 仅 A 店 9月1日那笔
    expect(d.paid_total).toBe(30);
    expect(d.debt).toBe(120);         // (100+50) − 30
  });

  it('daily 按日序列', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/daily?start=2026-09-01&end=2026-09-04', token);
    expect(res.status).toBe(200);
    const d = (await res.json()) as { days: Array<Record<string, number | string>> };
    const days = d.days.map((x) => x.day);
    expect(days).toEqual(['2026-09-01', '2026-09-02']);
    const day1 = d.days.find((x) => x.day === '2026-09-01')!;
    expect(day1.sales_total).toBe(50);
    expect(day1.gross_profit).toBe(25);
  });

  it('daily 按店铺过滤', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/daily?start=2026-09-01&end=2026-09-04&client_id=c-b', token);
    const d = (await res.json()) as { days: Array<Record<string, number | string>> };
    expect(d.days.length).toBe(1);
    expect(d.days[0].day).toBe('2026-09-02');
    expect(d.days[0].sales_total).toBe(40);
  });

  it('daily 全部店铺带 shop_days 按店序列（多色折线数据源）', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/daily?start=2026-09-01&end=2026-09-04', token);
    const d = (await res.json()) as {
      days: Array<Record<string, number | string>>;
      shop_days: Array<{ client_id: string; client_name: string; day: string; sales_total: number }>;
    };
    expect(d.shop_days).toBeDefined();
    expect(d.shop_days.length).toBe(2); // A店 9-01 + B店 9-02
    const a = d.shop_days.find((x) => x.client_id === 'c-a')!;
    expect(a.client_name).toBe('A店');
    expect(a.day).toBe('2026-09-01');
    expect(a.sales_total).toBe(50);
    const b = d.shop_days.find((x) => x.client_id === 'c-b')!;
    expect(b.client_name).toBe('B店');
    expect(b.sales_total).toBe(40);
    // 单店过滤不带 shop_days
    const single = await call(env, 'GET', '/api/v1/stats/daily?start=2026-09-01&end=2026-09-04&client_id=c-a', token);
    const sd = (await single.json()) as { shop_days?: unknown };
    expect(sd.shop_days).toBeUndefined();
    // 进货口径不带 shop_days
    const buy = await call(env, 'GET', '/api/v1/stats/daily?start=2026-09-01&end=2026-09-04&kind=purchase', token);
    const bd = (await buy.json()) as { shop_days?: unknown };
    expect(bd.shop_days).toBeUndefined();
  });

  it('clients 区间过滤（全部店铺）；欠款=全部历史，不随区间缩成 0', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/clients?start=2026-09-01&end=2026-09-30', token);
    const d = (await res.json()) as { clients: Array<{ name: string; sales_total: number; paid_total: number; gross_profit: number; debt: number }> };
    const a = d.clients.find((x) => x.name === 'A店')!;
    const b = d.clients.find((x) => x.name === 'B店')!;
    expect(a.sales_total).toBe(50);
    expect(a.paid_total).toBe(30);
    expect(a.gross_profit).toBe(25);
    expect(b.sales_total).toBe(40);
    // A店 7 月还有 100 未收：区间视图欠款仍应是全部历史 150−30=120（旧实现按区间算成 20）
    expect(a.debt).toBe(120);
    expect(b.debt).toBe(40);
  });

  it('years 按店铺：first_date 只取该店出货/收款（其他店/进货不参与）', async () => {
    const a = (await (await call(env, 'GET', '/api/v1/stats/years?client_id=c-a', token)).json()) as { first_date: string };
    expect(a.first_date).toBe('2026-07-01');
    const b = (await (await call(env, 'GET', '/api/v1/stats/years?client_id=c-b', token)).json()) as { first_date: string };
    expect(b.first_date).toBe('2026-09-02');
    // 不传店铺=全部历史（含 7 月 A 店）
    const all = (await (await call(env, 'GET', '/api/v1/stats/years', token)).json()) as { first_date: string };
    expect(all.first_date).toBe('2026-07-01');
  });

  it('happened_at 带时间后缀：first_date 规范为日期、区间端点当天不漏', async () => {
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-ts', 's-ts', 'c-a', 'i-1', '斤', 5, 2, 1, 10, '2026-08-05T10:00:00Z').run();
    const ya = (await (await call(env, 'GET', '/api/v1/stats/years?client_id=c-a', token)).json()) as { years: number[]; first_date: string };
    expect(ya.first_date).toBe('2026-07-01');
    expect(ya.years).toContain(2026);
    // 单日区间 [2026-08-05, 2026-08-05] 应包含带时间后缀的当天记录
    const s = (await (await call(env, 'GET', '/api/v1/stats/summary?start=2026-08-05&end=2026-08-05&client_id=c-a', token)).json()) as { sales_total: number };
    expect(s.sales_total).toBe(10);
  });

  it('clients 无区间=全部历史累计', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/clients', token);
    const d = (await res.json()) as { clients: Array<{ name: string; sales_total: number }> };
    const a = d.clients.find((x) => x.name === 'A店')!;
    expect(a.sales_total).toBe(150); // 100 + 50
  });

  it('金额合计=每笔舍入后累加（digits=0 时 1.6+1.6=4，SUM 舍入会是 3）', async () => {
    // 设元整数位数（digits=0），再造两笔 1.6 元出货：单笔显示各 ¥2，合计必须 ¥4（与单笔对账一致）
    await env.DB.prepare("INSERT INTO settings (key, value) VALUES ('round_digits', '0')").run();
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-r1', 's-r', 'c-a', 'i-1', '斤', 0.8, 2, 1, 1.6, '2026-09-05').run();
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-r2', 's-r', 'c-a', 'i-1', '斤', 0.8, 2, 1, 1.6, '2026-09-05').run();
    const daily = (await (await call(env, 'GET', '/api/v1/stats/daily?start=2026-09-05&end=2026-09-05', token)).json()) as { days: Array<{ day: string; sales_total: number }> };
    expect(daily.days[0].sales_total).toBe(4); // 2+2；旧 SUM 舍入 = 3
    const sum = (await (await call(env, 'GET', '/api/v1/stats/summary?start=2026-09-05&end=2026-09-05', token)).json()) as { sales_total: number };
    expect(sum.sales_total).toBe(4);
    const clients = (await (await call(env, 'GET', '/api/v1/stats/clients?start=2026-09-05&end=2026-09-05', token)).json()) as { clients: Array<{ name: string; sales_total: number }> };
    expect(clients.clients.find((x) => x.name === 'A店')!.sales_total).toBe(4);
  });

  it('summary 缺 start/end 返回 400', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/summary', token);
    expect(res.status).toBe(400);
  });

  it('items 商品排行（区间内出货额 Top）', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/items?start=2026-09-01&end=2026-09-30', token);
    expect(res.status).toBe(200);
    const d = (await res.json()) as { items: Array<{ name: string; unit: string; quantity: number; amount: number }> };
    expect(d.items.length).toBe(1); // 只有白菜
    expect(d.items[0].name).toBe('白菜');
    expect(d.items[0].quantity).toBe(45); // 25 + 20 斤
    expect(d.items[0].amount).toBe(90);
  });

  it('items 按店铺过滤', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/items?start=2026-09-01&end=2026-09-30&client_id=c-b', token);
    const d = (await res.json()) as { items: Array<{ quantity: number; amount: number }> };
    expect(d.items[0].quantity).toBe(20);
    expect(d.items[0].amount).toBe(40);
  });

  it('clients 支持记账开始/结束日期 start_date/end_date', async () => {
    const post = await call(env, 'POST', '/api/v1/clients', token, { name: 'C店', start_date: '2026-09-07', end_date: '2026-10-07' });
    expect(post.status).toBe(201);
    const list = await (await call(env, 'GET', '/api/v1/clients', token)).json() as { clients: Array<{ id: string; name: string; start_date: string; end_date: string }> };
    const c3 = list.clients.find((x) => x.name === 'C店')!;
    expect(c3.start_date).toBe('2026-09-07');
    expect(c3.end_date).toBe('2026-10-07');
    // 编辑更新结束日期
    const id = c3.id;
    const patch = await call(env, 'PATCH', `/api/v1/clients/${id}`, token, { end_date: '2026-11-07' });
    expect(patch.status).toBe(200);
    const list2 = await (await call(env, 'GET', '/api/v1/clients', token)).json() as { clients: Array<{ name: string; end_date: string }> };
    expect(list2.clients.find((x) => x.name === 'C店')!.end_date).toBe('2026-11-07');
  });

  it('clients 每月起始日（默认1=自然月，可设1-28，非法拒绝）', async () => {
    const post = await call(env, 'POST', '/api/v1/clients', token, { name: 'D店' });
    expect(((await post.json()) as { month_start_day: number }).month_start_day).toBe(1);
    const post2 = await call(env, 'POST', '/api/v1/clients', token, { name: 'E店', month_start_day: 5 });
    expect(((await post2.json()) as { month_start_day: number }).month_start_day).toBe(5);
    const bad = await call(env, 'POST', '/api/v1/clients', token, { name: 'F店', month_start_day: 29 });
    expect(bad.status).toBe(400);
    const list = await (await call(env, 'GET', '/api/v1/clients', token)).json() as { clients: Array<{ id: string; name: string; month_start_day: number }> };
    const e5 = list.clients.find((x) => x.name === 'E店')!;
    expect(e5.month_start_day).toBe(5);
    const patch = await call(env, 'PATCH', `/api/v1/clients/${e5.id}`, token, { month_start_day: 15 });
    expect(patch.status).toBe(200);
    const list2 = await (await call(env, 'GET', '/api/v1/clients', token)).json() as { clients: Array<{ name: string; month_start_day: number }> };
    expect(list2.clients.find((x) => x.name === 'E店')!.month_start_day).toBe(15);
  });
});

describe('店员权限：统计接口拒绝访问（403，经营数据仅老板）', () => {
  let env: { DB: FakeD1; ASSETS: typeof fakeAssets; JWT_SECRET: string };
  let adminToken: string;
  let staffToken: string;

  beforeEach(async () => {
    env = (await setup()).env;
    adminToken = await loginAdmin(env);
    await seed(env.DB);
    await env.DB.prepare('INSERT INTO users (id, username, password_hash, role) VALUES (?, ?, ?, ?)')
      .bind(randomId(), 'staff1', await hashPassword('staff123'), 'staff').run();
    const login = await call(env, 'POST', '/api/v1/auth/login', undefined, { username: 'staff1', password: 'staff123' });
    staffToken = ((await login.json()) as { token: string }).token;
  });

  it('店员 overview → 200 且毛利不可见（can_see_profit=false）', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/overview', staffToken);
    expect(res.status).toBe(200);
    const d = (await res.json()) as { can_see_profit: boolean; today: { gross_profit: number } };
    expect(d.can_see_profit).toBe(false);
    expect(d.today.gross_profit).toBe(0);
  });

  it('店员 summary/monthly/clients/daily 可见出货收款欠款，毛利归零', async () => {
    const results = await Promise.all([
      call(env, 'GET', '/api/v1/stats/summary?start=2026-09-01&end=2026-09-30', staffToken),
      call(env, 'GET', '/api/v1/stats/monthly?year=2026', staffToken),
      call(env, 'GET', '/api/v1/stats/clients', staffToken),
      call(env, 'GET', '/api/v1/stats/daily?start=2026-09-01&end=2026-09-30', staffToken),
    ]);
    for (const res of results) {
      expect(res.status).toBe(200);
      const d = (await res.json()) as { can_see_profit: boolean };
      expect(d.can_see_profit).toBe(false);
    }
    // summary 的 gross_profit 归零
    const sum = (await (await call(env, 'GET', '/api/v1/stats/summary?start=2026-09-01&end=2026-09-30', staffToken)).json()) as { gross_profit: number };
    expect(sum.gross_profit).toBe(0);
  });

  it('老板正常访问统计（毛利可见）', async () => {
    const res = await call(env, 'GET', '/api/v1/stats/overview', adminToken);
    expect(res.status).toBe(200);
    const d = (await res.json()) as { can_see_profit: boolean };
    expect(d.can_see_profit).toBe(true);
  });
});

describe('按店铺分类汇总对账（美食城多档口总账）', () => {
  let env: { DB: FakeD1; ASSETS: typeof fakeAssets; JWT_SECRET: string };
  let token: string;

  beforeEach(async () => {
    env = (await setup()).env;
    token = await loginAdmin(env);
    // 店铺分类「美食城」+ 两个档口（client）
    await env.DB.prepare("INSERT INTO categories (id, type, name) VALUES (?, 'client', ?)").bind('cat-food', '美食城').run();
    await env.DB.prepare("INSERT INTO clients (id, name, category_id) VALUES (?, ?, ?)").bind('stall-1', '1号档', 'cat-food').run();
    await env.DB.prepare("INSERT INTO clients (id, name, category_id) VALUES (?, ?, ?)").bind('stall-2', '2号档', 'cat-food').run();
    await env.DB.prepare('INSERT INTO items (id, name) VALUES (?, ?)').bind('i-1', '白菜').run();
    await env.DB.prepare('INSERT INTO item_prices (id, item_id, unit, purchase_price, sale_price) VALUES (?, ?, ?, ?, ?)')
      .bind('p-1', 'i-1', '斤', 1, 2).run();
  });

  it('聚合分类下各档口出货/收款/期末欠款与总合计', async () => {
    const today = localTodayISO();
    // 1号档出货 5 斤（100 元，单价 2 → sale_items amount=10，重复两次=20）、2号档出货 10 斤=20
    // 用直接插入保证可控金额（happened_at 用纯日期，与生产格式一致：YYYY-MM-DD）——去单据化：无 sales 头
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-1', 's-1', 'stall-1', 'i-1', '斤', 10, 2, 1, 20, today).run();
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-2', 's-2', 'stall-2', 'i-1', '斤', 15, 2, 1, 30, today).run();
    // 1号档收款 8 元（欠 12）
    await env.DB.prepare('INSERT INTO payments (id, client_id, happened_at, amount) VALUES (?, ?, ?, ?)')
      .bind('pay-1', 'stall-1', today, 8).run();

    const d = (await (await call(env, 'GET', `/api/v1/stats/category-statement?category_id=cat-food&start=${today}&end=${today}`, token)).json()) as {
      category_name: string;
      clients: Array<{ id: string; sales_total: number; paid_total: number; debt: number }>;
      total: { sales_total: number; paid_total: number; debt: number };
    };
    expect(d.category_name).toBe('美食城');
    expect(d.clients.length).toBe(2);
    expect(d.total.sales_total).toBe(50); // 20 + 30
    expect(d.total.paid_total).toBe(8);
    expect(d.total.debt).toBe(42); // (20-8) + 30
    const stall1 = d.clients.find((x) => x.id === 'stall-1');
    expect(stall1?.sales_total).toBe(20);
    expect(stall1?.debt).toBe(12);
  });

  it('店员可查看分类总账（出货/收款/欠款，无毛利字段）', async () => {
    await env.DB.prepare('INSERT INTO users (id, username, password_hash, role) VALUES (?, ?, ?, ?)')
      .bind(randomId(), 'staff1', await hashPassword('staff123'), 'staff').run();
    const login = await call(env, 'POST', '/api/v1/auth/login', undefined, { username: 'staff1', password: 'staff123' });
    const staffToken = ((await login.json()) as { token: string }).token;
    const res = await call(env, 'GET', '/api/v1/stats/category-statement?category_id=cat-food&start=2026-09-01&end=2026-09-30', staffToken);
    expect(res.status).toBe(200);
    const d = (await res.json()) as { category_name: string; clients: unknown[] };
    expect(d.category_name).toBe('美食城');
    expect(Array.isArray(d.clients)).toBe(true);
  });

  it('kind=purchase 统计切换为进货口径：summary 进货额/无毛利无欠款、daily/items 换进货表', async () => {
    // 本 describe 种子无进货数据，测试内自造：9月3日 白菜 30 斤 ¥30
    await env.DB.prepare('INSERT INTO items (id, name) VALUES (?, ?)').bind('i-kind', '土豆').run();
    await env.DB.prepare('INSERT INTO purchase_items (id, purchase_id, item_id, unit, quantity, purchase_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('pi-kind', 'pu-kind', 'i-kind', '斤', 30, 1, 30, '2026-09-03').run();
    // 进货：9月3日 30 斤 ¥30
    const sum = (await (await call(env, 'GET',
      '/api/v1/stats/summary?start=2026-09-01&end=2026-09-30&kind=purchase', token)).json()) as {
      kind: string; sales_total: number; gross_profit: number; debt: number; sales_count: number;
    };
    expect(sum.kind).toBe('purchase');
    expect(sum.sales_total).toBe(30); // 进货额
    expect(sum.gross_profit).toBe(0); // 进货无毛利
    expect(sum.debt).toBe(0); // 进货无欠款
    expect(sum.sales_count).toBe(1);
    // daily：只含 9-03 进货日
    const daily = (await (await call(env, 'GET',
      '/api/v1/stats/daily?start=2026-09-01&end=2026-09-30&kind=purchase', token)).json()) as { days: Array<{ day: string; sales_total: number }> };
    expect(daily.days.length).toBe(1);
    expect(daily.days[0].day).toBe('2026-09-03');
    expect(daily.days[0].sales_total).toBe(30);
    // items：土豆 30 斤 ¥30
    const items = (await (await call(env, 'GET',
      '/api/v1/stats/items?start=2026-09-01&end=2026-09-30&kind=purchase', token)).json()) as { items: Array<{ name: string; quantity: number; amount: number }> };
    expect(items.items[0]?.name).toBe('土豆');
    expect(items.items[0]?.quantity).toBe(30);
    expect(items.items[0]?.amount).toBe(30);
  });

  it('店铺结账抹零：round_stage=day/round_unit=yuan 时欠款按日向下取整（12.9→12）', async () => {
    // 新建店铺并保存抹零配置（POST /clients 应持久化并回读）
    const created = (await (await call(env, 'POST', '/api/v1/clients', token,
      { name: '抹零店', round_stage: 'day', round_unit: 'yuan' })).json()) as { id: string; round_stage: string; round_unit: string };
    expect(created.round_stage).toBe('day');
    expect(created.round_unit).toBe('yuan');
    // 造两天出货：10-01 两笔合计 12.9（6.45+6.45）、10-02 一笔 8.7
    for (const [id, saleId, qty, amt, day] of [
      ['si-m1', 's-m1', 6.45, 6.45, '2026-10-01'],
      ['si-m2', 's-m2', 6.45, 6.45, '2026-10-01'],
      ['si-m3', 's-m3', 8.7, 8.7, '2026-10-02'],
    ] as Array<[string, string, number, number, string]>) {
      await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
        .bind(id, saleId, created.id, 'i-1', '斤', qty, 2, 1, amt, day).run();
    }
    // 无收款：欠款 = 12（10-01）+ 8（10-02）= 20
    const list = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string; debt: number }> };
    const row = list.clients.find((x) => x.id === created.id)!;
    expect(row.debt).toBe(20);
    // /stats/summary 单店同口径
    const sum = (await (await call(env, 'GET',
      `/api/v1/stats/summary?start=2026-10-01&end=2026-10-31&client_id=${created.id}`, token)).json()) as { debt: number };
    expect(sum.debt).toBe(20);
    // PATCH 改回不抹零：欠款恢复 12.9+8.7=21.6
    await call(env, 'PATCH', `/api/v1/clients/${created.id}`, token, { round_stage: 'none' });
    const list2 = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string; debt: number }> };
    expect(list2.clients.find((x) => x.id === created.id)!.debt).toBeCloseTo(21.6, 5);
  });

  it('店铺结账抹零：round_stage=txn 每单合计取整、total 结账总额取整、none 不变', async () => {
    // 店 T：单 a 两笔 6.45+6.45（单合计 12.9→12）+ 单 b 一笔 3.5（→3）= txn 欠款 15
    const created = (await (await call(env, 'POST', '/api/v1/clients', token,
      { name: 'T店', round_stage: 'txn', round_unit: 'yuan' })).json()) as { id: string };
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-t1', 's-ta', created.id, 'i-1', '斤', 6.45, 2, 1, 6.45, '2026-10-01').run();
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-t2', 's-ta', created.id, 'i-1', '斤', 6.45, 2, 1, 6.45, '2026-10-01').run();
    await env.DB.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('si-t3', 's-tb', created.id, 'i-1', '斤', 3.5, 2, 1, 3.5, '2026-10-02').run();
    let list = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string; debt: number }> };
    expect(list.clients.find((x) => x.id === created.id)!.debt).toBe(15);
    // 改 total：全部 12.9+3.5=16.4 → 16
    await call(env, 'PATCH', `/api/v1/clients/${created.id}`, token, { round_stage: 'total' });
    list = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string; debt: number }> };
    expect(list.clients.find((x) => x.id === created.id)!.debt).toBe(16);
  });
});
