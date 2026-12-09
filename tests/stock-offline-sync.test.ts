/** 库存操作离线推送：报损 / 盘点调整 / 安全库存阈值走 sync push（本地优先）。
 *  重点：FIFO 批次扣减/建批正确、同 id 重放幂等（不二次扣）、阈值按商品+单位落库。 */
import { beforeEach, describe, expect, it } from 'vitest';
import app from '../src/index';
import { ensureSchema, resetSchemaState } from '../src/schema';
import { createFakeD1, fakeAssets, type FakeD1 } from './helpers/fake-d1';

const JWT_SECRET = 'test-secret';
const BASE = 'http://localhost';
type Env = { DB: FakeD1; ASSETS: typeof fakeAssets; JWT_SECRET: string };

async function setup() {
  resetSchemaState();
  const db = await createFakeD1();
  await ensureSchema(db as never);
  return { DB: db, ASSETS: fakeAssets, JWT_SECRET } as Env;
}

async function call(env: Env, method: string, path: string, token?: string, body?: unknown): Promise<Response> {
  const headers: Record<string, string> = {};
  if (token) headers['Authorization'] = `Bearer ${token}`;
  if (body !== undefined) headers['Content-Type'] = 'application/json';
  return app.request(`${BASE}${path}`, {
    method, headers, body: body === undefined ? undefined : JSON.stringify(body),
  }, env as never);
}

async function loginAdmin(env: Env): Promise<string> {
  const res = await call(env, 'POST', '/api/v1/auth/bootstrap', undefined, { username: 'boss', password: 'admin1234' });
  return ((await res.json()) as { token: string }).token;
}

/** 建商品 + 进货 10 斤 @2：产生 stock_batches 批次（remaining=10） */
async function seedBatch(env: Env, token: string): Promise<{ itemId: string; unit: string }> {
  const item = await call(env, 'POST', '/api/v1/items', token, {
    name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 3 }],
  });
  const itemId = ((await item.json()) as { id: string }).id;
  const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
    items: Array<{ id: string; prices: Array<{ id: string; unit: string }> }>;
  };
  const row = items.items.find((x) => x.id === itemId)!;
  const priceId = row.prices[0].id;
  const purchase = await call(env, 'POST', '/api/v1/purchases', token, {
    happened_at: '2026-09-01',
    items: [{ price_id: priceId, quantity: 10, purchase_price: 2 }],
  });
  expect(purchase.status).toBe(201);
  return { itemId, unit: row.prices[0].unit };
}

async function remaining(env: Env, itemId: string): Promise<number> {
  const r = await env.DB.prepare(
    'SELECT COALESCE(SUM(remaining), 0) AS n FROM stock_batches WHERE item_id = ?',
  ).bind(itemId).first<{ n: number }>();
  return Number(r?.n ?? 0);
}

async function push(env: Env, token: string, changes: unknown[], device = 'phone-a', updatedAt?: string) {
  return call(env, 'POST', '/api/v1/sync/push', token, {
    device_id: device,
    changes: changes.map((c) => ({
      ...(c as Record<string, unknown>),
      updated_at: updatedAt ?? new Date(Date.now() + 60_000).toISOString(),
    })),
  });
}

describe('库存操作离线推送（sync push）', () => {
  let env: Env;
  let token: string;
  beforeEach(async () => {
    env = await setup();
    token = await loginAdmin(env);
  });

  it('报损：扣 FIFO 批次、记流水；同 id 重试幂等不二次扣', async () => {
    const { itemId, unit } = await seedBatch(env, token);
    expect(await remaining(env, itemId)).toBe(10);

    const change = {
      entity_type: 'loss_record', entity_sync_id: 'loss-offline-1', action: 'upsert',
      payload: { id: 'loss-offline-1', item_id: itemId, unit, qty: 3, happened_at: '2026-09-02', note: '菜叶损坏' },
    };
    const first = await push(env, token, [change]);
    expect(((await first.json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(7);
    const rec = await env.DB.prepare("SELECT qty, amount FROM loss_records WHERE id = 'loss-offline-1'").first<{ qty: number; amount: number }>();
    expect(rec?.qty).toBe(3);
    expect(rec?.amount).toBe(6); // 3 斤 × 批次进价 2

    // 换设备更晚时间戳重放同一条（模拟推送成功但响应丢失后的重试）→ 已存在则幂等跳过批次扣减
    const retry = await push(env, token, [change], 'phone-b', new Date(Date.now() + 120_000).toISOString());
    expect(((await retry.json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(7);
  });

  it('盘点：盘盈建批、盘亏扣批，同 id 幂等', async () => {
    const { itemId, unit } = await seedBatch(env, token);

    // 盘盈 +5（按档案进价 2 建批）
    const surplus = {
      entity_type: 'stock_adjustment', entity_sync_id: 'adj-plus-1', action: 'upsert',
      payload: { id: 'adj-plus-1', adjust_id: 'count-1', item_id: itemId, unit, qty: 5, happened_at: '2026-09-02', note: '盘盈' },
    };
    expect(((await (await push(env, token, [surplus])).json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(15);
    const plus = await env.DB.prepare("SELECT qty, price, amount FROM stock_adjustments WHERE id = 'adj-plus-1'").first<{ qty: number; price: number; amount: number }>();
    expect(plus?.qty).toBe(5);
    expect(plus?.price).toBe(2);
    expect(plus?.amount).toBe(10);

    // 同 id 重放（不同设备更晚时间戳）→ 不重复建批
    await push(env, token, [surplus], 'phone-b', new Date(Date.now() + 120_000).toISOString());
    expect(await remaining(env, itemId)).toBe(15);

    // 盘亏 -4：从最早批（进价 2）扣
    const shortage = {
      entity_type: 'stock_adjustment', entity_sync_id: 'adj-minus-1', action: 'upsert',
      payload: { id: 'adj-minus-1', adjust_id: 'count-1', item_id: itemId, unit, qty: -4, happened_at: '2026-09-02', note: '盘亏' },
    };
    expect(((await (await push(env, token, [shortage])).json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(11);
    const minus = await env.DB.prepare("SELECT qty, amount FROM stock_adjustments WHERE id = 'adj-minus-1'").first<{ qty: number; amount: number }>();
    expect(minus?.qty).toBe(-4);
    expect(minus?.amount).toBe(8);
  });

  it('报损超过库存 → 拒绝（进不了业务表），队列变更不会被静默应用', async () => {
    const { itemId, unit } = await seedBatch(env, token);
    const res = await push(env, token, [{
      entity_type: 'loss_record', entity_sync_id: 'loss-too-much', action: 'upsert',
      payload: { id: 'loss-too-much', item_id: itemId, unit, qty: 99, happened_at: '2026-09-02' },
    }]);
    const d = (await res.json()) as { accepted: number; rejected: number };
    expect(d.accepted).toBe(0);
    expect(d.rejected).toBe(1);
    expect(await remaining(env, itemId)).toBe(10);
    const rec = await env.DB.prepare("SELECT COUNT(*) AS n FROM loss_records WHERE id = 'loss-too-much'").first<{ n: number }>();
    expect(rec?.n ?? 0).toBe(0);
  });

  it('安全库存阈值：upsert 落 stocks.min_stock，重复推送更新同值；pull 下发', async () => {
    const { itemId, unit } = await seedBatch(env, token);
    const id = `${itemId}::${unit}`;
    const mk = (min: number, ts: string) => ({
      entity_type: 'stock_threshold', entity_sync_id: id, action: 'upsert',
      payload: { id, item_id: itemId, unit, min_stock: min },
    });
    expect(((await (await push(env, token, [mk(5, new Date(Date.now() + 60_000).toISOString())])).json()) as { accepted: number }).accepted).toBe(1);
    let row = await env.DB.prepare('SELECT min_stock FROM stocks WHERE item_id = ? AND unit = ?').bind(itemId, unit).first<{ min_stock: number }>();
    expect(row?.min_stock).toBe(5);

    // 更晚时间戳再推 → 更新
    expect(((await (await push(env, token, [mk(8, new Date(Date.now() + 120_000).toISOString())], 'phone-b')).json()) as { accepted: number }).accepted).toBe(1);
    row = await env.DB.prepare('SELECT min_stock FROM stocks WHERE item_id = ? AND unit = ?').bind(itemId, unit).first<{ min_stock: number }>();
    expect(row?.min_stock).toBe(8);

    // pull 下发（其他设备收到阈值变更）
    const pull = (await (await call(env, 'GET', '/api/v1/sync/pull?since=0&device_id=phone-c', token)).json()) as {
      changes: Array<{ entity_type: string; payload: { min_stock?: number } }>;
    };
    const thr = pull.changes.filter((c) => c.entity_type === 'stock_threshold').at(-1);
    expect(thr?.payload.min_stock).toBe(8);
  });

  it('行级进货/出货 upsert 维护 FIFO 批次账（App 主写入路径：建批/消耗/编辑/幂等）', async () => {
    const item = await call(env, 'POST', '/api/v1/items', token, {
      name: '土豆', prices: [{ unit: '斤', purchase_price: 2, sale_price: 3 }],
    });
    const itemId = ((await item.json()) as { id: string }).id;
    const ts = (s: number) => new Date(Date.now() + s * 1000).toISOString();

    // 1) App 进货行级 upsert（此前不建批次）→ 建批 remaining=10
    let res = await push(env, token, [{
      entity_type: 'purchase_item', entity_sync_id: 'pi-off-1', action: 'upsert',
      payload: {
        id: 'pi-off-1', purchase_id: 'p-off-1', item_id: itemId, unit: '斤',
        quantity: 10, purchase_price: 2, amount: 20, happened_at: '2026-09-01',
      },
    }], 'phone-a', ts(1));
    expect(((await res.json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(10);

    // 2) App 出货行级 upsert → 消耗 4 斤（此前不消耗批次）
    const salePayload = {
      id: 'si-off-1', sale_id: 's-off-1', client_id: '', item_id: itemId, unit: '斤',
      quantity: 4, sale_price: 3, cost_price: 2, amount: 12, happened_at: '2026-09-02',
    };
    res = await push(env, token, [{
      entity_type: 'sale_item', entity_sync_id: 'si-off-1', action: 'upsert', payload: salePayload,
    }], 'phone-a', ts(2));
    expect(((await res.json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(6);
    const uses = await env.DB.prepare('SELECT qty FROM sale_batch_uses WHERE sale_item_id = ?')
      .bind('si-off-1').first<{ qty: number }>();
    expect(uses?.qty).toBe(4);

    // 3) 同一出货变更换设备重放（幂等）→ 先释放再重新消耗，剩余仍 6
    res = await push(env, token, [{
      entity_type: 'sale_item', entity_sync_id: 'si-off-1', action: 'upsert', payload: salePayload,
    }], 'phone-b', ts(3));
    expect(((await res.json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(6);

    // 4) 编辑进货 10→12（已消耗 4 保持）→ 剩余 8
    await push(env, token, [{
      entity_type: 'purchase_item', entity_sync_id: 'pi-off-1', action: 'upsert',
      payload: {
        id: 'pi-off-1', purchase_id: 'p-off-1', item_id: itemId, unit: '斤',
        quantity: 12, purchase_price: 2, amount: 24, happened_at: '2026-09-01',
      },
    }], 'phone-a', ts(4));
    expect(await remaining(env, itemId)).toBe(8);

    // 5) 编辑出货 4→5 → 释放旧占用后重新消耗 → 剩余 7
    await push(env, token, [{
      entity_type: 'sale_item', entity_sync_id: 'si-off-1', action: 'upsert',
      payload: { ...salePayload, quantity: 5, amount: 15 },
    }], 'phone-a', ts(5));
    expect(await remaining(env, itemId)).toBe(7);
  });

  it('退货（REST 整单编辑）：替换明细删除旧退货批次、按新退货重建（不残留幽灵批次）', async () => {
    const { itemId } = await seedBatch(env, token);
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ id: string; prices: Array<{ id: string }> }>;
    };
    const priceId = items.items.find((x) => x.id === itemId)!.prices[0].id;
    await call(env, 'POST', '/api/v1/clients', token, { name: '整单编辑客户' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as {
      clients: Array<{ id: string; name: string }>;
    };
    const clientId = clients.clients.find((c) => c.name === '整单编辑客户')!.id;
    const created = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clientId, happened_at: '2026-09-02',
      items: [{ price_id: priceId, quantity: -3, sale_price: 3 }],
    });
    const order = (await created.json()) as { id: string };
    expect(await remaining(env, itemId)).toBe(13);

    // 整单替换为退货 -2：旧 -3 批次删除后按 -2 重建 → 库存 10+2=12，只有 1 个退货批
    const patched = await call(env, 'PATCH', `/api/v1/sales/${order.id}`, token, {
      items: [{ price_id: priceId, quantity: -2, sale_price: 3 }],
    });
    expect(patched.status).toBe(200);
    expect(await remaining(env, itemId)).toBe(12);
    const retBatches = await env.DB.prepare(
      'SELECT COUNT(*) AS n FROM stock_batches WHERE item_id = ?',
    ).bind(itemId).first<{ n: number }>();
    // 进货批 1 个 + 退货批 1 个 = 2（旧退货批已删除，未残留）
    expect(retBatches?.n ?? 0).toBe(2);

    // 整单删除：退货批随单删除、库存回 10
    expect((await call(env, 'DELETE', `/api/v1/sales/${order.id}`, token)).status).toBe(204);
    expect(await remaining(env, itemId)).toBe(10);
    const batches = await env.DB.prepare('SELECT COUNT(*) AS n FROM stock_batches WHERE item_id = ?')
      .bind(itemId).first<{ n: number }>();
    expect(batches?.n ?? 0).toBe(1); // 只剩进货批
  });

  it('退货（REST）：负数量出货建退货批次/库存加回；行级改回正数、整单删除均撤销干净', async () => {
    const { itemId } = await seedBatch(env, token); // 进货 10 斤 @2
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ id: string; prices: Array<{ id: string; unit: string }> }>;
    };
    const priceId = items.items.find((x) => x.id === itemId)!.prices[0].id;
    await call(env, 'POST', '/api/v1/clients', token, { name: '退货客户' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as {
      clients: Array<{ id: string; name: string }>;
    };
    const clientId = clients.clients.find((c) => c.name === '退货客户')!.id;

    // 退货 -3：库存 10 → 13；退货批 3 @2；金额 -9
    const created = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clientId, happened_at: '2026-09-02',
      items: [{ price_id: priceId, quantity: -3, sale_price: 3 }],
    });
    expect(created.status).toBe(201);
    const order = (await created.json()) as { id: string; total: number };
    expect(order.total).toBe(-9);
    expect(await remaining(env, itemId)).toBe(13);
    const row = await env.DB.prepare('SELECT id, quantity, amount FROM sale_items WHERE sale_id = ?')
      .bind(order.id).first<{ id: string; quantity: number; amount: number }>();
    expect(row?.quantity).toBe(-3);
    expect(row?.amount).toBe(-9);
    let batch = await env.DB.prepare('SELECT remaining, price FROM stock_batches WHERE batch_id = ?')
      .bind(row!.id).first<{ remaining: number; price: number }>();
    expect(batch?.remaining).toBe(3);
    expect(batch?.price).toBe(2);

    // 行级改回正常出货 +2：撤销退货加回（13→10）再扣 2 → 8；退货批删除、产生批次占用
    const patched = await call(env, 'PATCH', `/api/v1/sales/items/${row!.id}`, token, { quantity: 2, sale_price: 3 });
    expect(patched.status).toBe(200);
    expect(await remaining(env, itemId)).toBe(8);
    batch = await env.DB.prepare('SELECT remaining FROM stock_batches WHERE batch_id = ?')
      .bind(row!.id).first<{ remaining: number }>();
    expect(batch).toBeFalsy();
    const uses = await env.DB.prepare('SELECT SUM(qty) AS n FROM sale_batch_uses WHERE sale_item_id = ?')
      .bind(row!.id).first<{ n: number }>();
    expect(uses?.n).toBe(2);

    // 整单删除：出货 2 加回 → 10，批次占用释放
    const del = await call(env, 'DELETE', `/api/v1/sales/${order.id}`, token);
    expect(del.status).toBe(204);
    expect(await remaining(env, itemId)).toBe(10);
    const gone = await env.DB.prepare('SELECT COUNT(*) AS n FROM sale_items WHERE sale_id = ?')
      .bind(order.id).first<{ n: number }>();
    expect(gone?.n ?? 0).toBe(0);
  });

  it('退货改回出货：先删退货批再消耗，新出货不会挂到已删除的退货批上', async () => {
    const item = await call(env, 'POST', '/api/v1/items', token, {
      name: '青菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 3 }],
    });
    const itemId = ((await item.json()) as { id: string }).id;
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ id: string; prices: Array<{ id: string }> }>;
    };
    const priceId = items.items.find((x) => x.id === itemId)!.prices[0].id;
    // 进货只有 2 斤：退货 3 斤的批次会排在后面，改回出货 4 斤时旧实现会消耗到即将删除的退货批
    expect((await call(env, 'POST', '/api/v1/purchases', token, {
      happened_at: '2026-09-01', items: [{ price_id: priceId, quantity: 2, purchase_price: 2 }],
    })).status).toBe(201);
    await call(env, 'POST', '/api/v1/clients', token, { name: '改单客户' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as {
      clients: Array<{ id: string; name: string }>;
    };
    const clientId = clients.clients.find((c) => c.name === '改单客户')!.id;
    const created = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clientId, happened_at: '2026-09-02',
      items: [{ price_id: priceId, quantity: -3, sale_price: 3 }],
    });
    const order = (await created.json()) as { id: string };
    const row = await env.DB.prepare('SELECT id FROM sale_items WHERE sale_id = ?')
      .bind(order.id).first<{ id: string }>();
    const patched = await call(env, 'PATCH', `/api/v1/sales/items/${row!.id}`, token, { quantity: 4, sale_price: 3 });
    expect(patched.status).toBe(200);
    const dangling = await env.DB.prepare(
      'SELECT COUNT(*) AS n FROM sale_batch_uses WHERE sale_item_id = ? AND batch_id = ?',
    ).bind(row!.id, row!.id).first<{ n: number }>();
    expect(dangling?.n ?? 0).toBe(0); // 旧退货批已删除，不能再被新出货占用
    const retBatch = await env.DB.prepare('SELECT COUNT(*) AS n FROM stock_batches WHERE batch_id = ?')
      .bind(row!.id).first<{ n: number }>();
    expect(retBatch?.n ?? 0).toBe(0);
  });

  it('退货：负数量出货行 → 建退货批次/库存加回/金额为负；删除退货撤销', async () => {
    const { itemId, unit } = await seedBatch(env, token); // 进货 10 斤 @2
    const ts = (s: number) => new Date(Date.now() + s * 1000).toISOString();
    const ret = {
      id: 'si-ret-1', sale_id: 's-ret-1', client_id: '', item_id: itemId, unit,
      quantity: -3, sale_price: 3, cost_price: 2, amount: -9, happened_at: '2026-09-02',
    };
    // 1) 退货推送：库存 10 + 3 = 13；退货批次 3 @2；行金额 -9
    let res = await push(env, token, [{
      entity_type: 'sale_item', entity_sync_id: 'si-ret-1', action: 'upsert', payload: ret,
    }], 'phone-a', ts(1));
    expect(((await res.json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(13);
    const row = await env.DB.prepare('SELECT quantity, amount FROM sale_items WHERE id = ?')
      .bind('si-ret-1').first<{ quantity: number; amount: number }>();
    expect(row?.quantity).toBe(-3);
    expect(row?.amount).toBe(-9);
    const batch = await env.DB.prepare('SELECT remaining, price FROM stock_batches WHERE batch_id = ?')
      .bind('si-ret-1').first<{ remaining: number; price: number }>();
    expect(batch?.remaining).toBe(3);
    expect(batch?.price).toBe(2);

    // 2) 删除退货行：批次删除、库存回 10
    res = await push(env, token, [{
      entity_type: 'sale_item', entity_sync_id: 'si-ret-1', action: 'delete', payload: {},
    }], 'phone-a', ts(2));
    expect(((await res.json()) as { accepted: number }).accepted).toBe(1);
    expect(await remaining(env, itemId)).toBe(10);
    const gone = await env.DB.prepare('SELECT COUNT(*) AS n FROM sale_items WHERE id = ?')
      .bind('si-ret-1').first<{ n: number }>();
    expect(gone?.n ?? 0).toBe(0);
    const batchGone = await env.DB.prepare('SELECT COUNT(*) AS n FROM stock_batches WHERE batch_id = ?')
      .bind('si-ret-1').first<{ n: number }>();
    expect(batchGone?.n ?? 0).toBe(0);
  });
});
