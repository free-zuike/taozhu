/** 出货单（送店铺记账）：sales + sale_items，进价快照计毛利 */
import { Hono } from 'hono';
import { orderIdWith, randomId } from '../lib/password';
import { adminOnly, authMiddleware } from '../middleware/auth';
import { parsePage } from '../lib/paging';
import { stockDeltaFor } from '../lib/stock';
import { buildPayload, recordChange } from '../lib/sync';
import { deleteEntityAttachments } from '../lib/image-key';
import { getRoundingConfig, roundMoney } from '../lib/money';
import { chunkQuery } from '../lib/query';
import { versionedSnapshot, expireSnapshots } from '../lib/snapshot';
import { loadDerivedCore, type CoreSaleItem } from '../lib/derived-core';
import { consumeFifoStatements, releaseSaleUsesStatements } from '../lib/fifo';
import { recordAudit } from './audit';
import { createSaleOrder } from '../services/records';
import { archiveVoidedOrder } from '../services/voided';
import { ApiError } from '../lib/api-error';
import type { AuthUser, Env } from '../types';

type V = { user: AuthUser };

type SaleListSale = {
  id: string; client_id: string; client_name: string; happened_at: string;
  note: string; total: number; items: Record<string, unknown>[];
};

/** /sales 列表缓存精确失效：游标前进期间存在出货单写入才重算（客户/商品/收款等改动不影响单量）。 */
function saleAffected(db: D1Database): (prev: number, next: number) => Promise<boolean> {
  return async (prev: number, next: number): Promise<boolean> => {
    if (next <= prev) return true; // 游标回退/重置 → 保守重算
    const row = await db.prepare(
      `SELECT 1 AS hit FROM sync_changes WHERE id > ? AND id <= ? AND entity_type = 'sale' LIMIT 1`,
    ).bind(prev, next).first<{ hit: number }>();
    return !!row;
  };
}

export const salesRouter = new Hono<{ Bindings: Env; Variables: V }>();

salesRouter.use('*', authMiddleware());

interface SaleItemInput {
  id?: string;               // 行 id（编辑/批量直编保留原行 id，缺省服务端生成）
  price_id: string;          // item_prices.id
  item_id?: string;          // 快照直写（商品已删/价格停用时按行内值写回，缺省用 price 的 item_id）
  unit?: string;             // 快照直写单位（同上场景）
  quantity: number;
  count_qty?: number;        // 本单折合计数数量（卖货按大单位称重、备货按小单位计数→填折合出的计数单位数，库存按计数单位扣；缺省=quantity 按原单位）
  sale_price?: number;       // 可覆盖默认售价
  cost_price?: number;       // 手动进价（老板显式传 >0 生效；缺省=跟随最近进货价）
  happened_at?: string;      // 行独立日期（缺省用单据日期）
  note?: string;             // 行级备注（缺省空）
  sort?: number;             // 行序（批量直编跨单全局录入序；缺省服务端按数组序）
}

// POST /sales — 记一张出货单（原子事务；核心逻辑在 services/records，AI 落单共用）
salesRouter.post('/', async (c) => {
  const body = await c.req.json().catch(() => null) as {
    client_id?: string;
    happened_at?: string;
    note?: string;
    sync_key?: string;
    items?: SaleItemInput[];
  } | null;
  try {
    const r = await createSaleOrder(c.env.DB, c.get('user'), {
      client_id: body?.client_id ?? '',
      happened_at: body?.happened_at,
      note: body?.note,
      sync_key: body?.sync_key,
      items: body?.items ?? [],
    });
    return c.json({ id: r.id, client_id: r.client_id, happened_at: r.happened_at, note: r.note, total: r.total, items: r.items, ...(r.dup ? { dup: true } : {}) }, r.dup ? 200 : 201);
  } catch (err) {
    if (err instanceof ApiError) return c.json({ error: err.message }, err.status as 400 | 404);
    throw err;
  }
});

// GET /sales?client_id=&date_from=&date_to=&limit=&offset= — 出货单列表（含明细与总额，分页）
salesRouter.get('/', async (c) => {
  const user = c.get('user');
  const clientId = c.req.query('client_id')?.trim();
  const dateFrom = c.req.query('date_from')?.trim();
  const dateTo = c.req.query('date_to')?.trim();
  const { limit, offset } = parsePage(c.req.query('limit'), c.req.query('offset'));

  const money = await getRoundingConfig(c.env.DB);

  // 去单据化：head 表已物理删除，列表从商品行聚合组装（每单一行：店铺/日期/总额由行派生）。
  // 整份聚合结果按「过滤条件 + 舍入配置」维度缓存（versionedSnapshot）：前端反复翻页、重开页面、
  // 切筛选只命中快照（只读 2 行）。底层明细来自 derived_core 快照（一次全扫、按出货/收款/进货
  // 写入失效），这里只做 JS 过滤 + 分组，不再每次请求全表扫 COUNT + GROUP BY + 明细 IN。
  const fp = `v1|${clientId ?? ''}|${dateFrom ?? ''}|${dateTo ?? ''}|${money.carry}|${money.digits}`;
  const { data: full } = await versionedSnapshot<{ sales: SaleListSale[]; sale_items: Record<string, unknown>[] }>(
    c.env.DB, 'sales_list', async () => {
      const core = await loadDerivedCore(c.env.DB);
      // 从 core 明细按筛选条件过滤（等同于原 SQL 的 WHERE client_id/date 全扫，现读 1 行快照后 JS 过滤）
      const filtered = core.saleItems.filter((x) => {
        if (clientId && x.client_id !== clientId) return false;
        const h = x.happened_at ?? '';
        if (dateFrom && h < dateFrom) return false;
        if (dateTo && h > dateTo) return false;
        return true;
      });
      // 按 sale_id 聚合（与原 GROUP BY + MAX/MIN/SUM 一致）
      const bySaleMap = new Map<string, CoreSaleItem[]>();
      for (const x of filtered) {
        const arr = bySaleMap.get(x.sale_id) ?? [];
        arr.push(x);
        bySaleMap.set(x.sale_id, arr);
      }
      const listRows = [...bySaleMap.entries()].map(([id, rows]) => {
        let happened_at = '';
        let total = 0;
        let note = '';
        for (const x of rows) {
          const h = x.happened_at ?? '';
          if (h && h > happened_at) happened_at = h;
          total += Number(x.amount) || 0;
          const n = x.note ?? '';
          if (n && (note === '' || n < note)) note = n; // MIN(NULLIF(note,''))
        }
        return { id, client_id: rows[0].client_id, happened_at, total, note };
      }).sort((a, b) => {
        if (a.happened_at !== b.happened_at) return a.happened_at < b.happened_at ? 1 : -1; // DESC
        return a.id < b.id ? 1 : a.id > b.id ? -1 : 0; // id DESC
      });
      const clientIds = [...new Set(filtered.map((r) => r.client_id))];
      const [clientRows, itemRows] = await Promise.all([
        clientIds.length
          ? chunkQuery(clientIds, (chunk) =>
              c.env.DB.prepare(`SELECT id, name FROM clients WHERE id IN (${chunk.map(() => '?').join(',')})`).bind(...chunk).all<{ id: string; name: string }>().then((r) => r.results))
          : Promise.resolve([] as Array<{ id: string; name: string }>),
        c.env.DB.prepare('SELECT id, name, category FROM items').all<{ id: string; name: string | null; category: string | null }>(),
      ]);
      const clientName = new Map(clientRows.map((x) => [x.id, x.name]));
      const itemInfo = new Map(itemRows.results.map((i) => [i.id, { name: i.name ?? '', category: i.category ?? '' }]));
      const bySale = new Map<string, Record<string, unknown>[]>();
      const flat: Record<string, unknown>[] = [];
      for (const r of filtered) {
        const info = itemInfo.get(r.item_id) ?? { name: '', category: '' };
        const row = { ...r, item_name: info.name, item_category: info.category } as Record<string, unknown>;
        const sid = String(r.sale_id);
        bySale.set(sid, [...(bySale.get(sid) ?? []), row]);
        flat.push(row);
      }
      // 行级主记录排序：**订单(批次)优先 → 批内 sort**（与原逻辑一致，不按 sort 全局交错）
      const rowIdNum = (id: string | null | undefined): string => {
        const m = /^(s|p|si|pi|sl|pl)?(\d+)/.exec(String(id ?? '').trim());
        if (!m) return String(id ?? '');
        const prefix = m[1] || '';
        const digits = m[2];
        const tsLen = prefix.includes('i') ? 16 : 13;
        const core = digits.length >= tsLen ? digits.slice(0, tsLen) : digits;
        return core.padStart(24, '0');
      };
      flat.sort((a, b) => {
        const oa = rowIdNum((a as { sale_id?: string }).sale_id);
        const ob = rowIdNum((b as { sale_id?: string }).sale_id);
        if (oa !== ob) return oa < ob ? -1 : 1;
        const sa = Number((a as { sort?: number }).sort ?? 0);
        const sb = Number((b as { sort?: number }).sort ?? 0);
        if (sa !== sb) return sa - sb;
        const ia = rowIdNum((a as { id?: string }).id);
        const ib = rowIdNum((b as { id?: string }).id);
        return ia < ib ? -1 : ia > ib ? 1 : 0;
      });
      return {
        sales: listRows.map((row) => ({
          id: row.id, client_id: row.client_id, client_name: clientName.get(row.client_id) ?? '',
          happened_at: row.happened_at, note: row.note ?? '', total: roundMoney(Number(row.total) || 0, money),
          items: bySale.get(row.id) ?? [],
        })),
        sale_items: flat.map((x) => {
          const r = x as Record<string, unknown>;
          return {
            id: r.id, sale_id: r.sale_id, client_id: r.client_id,
            client_name: clientName.get(String(r.client_id)) ?? '',
            item_id: r.item_id,
            item_name: itemInfo.get(String(r.item_id))?.name ?? '',
            item_category: itemInfo.get(String(r.item_id))?.category ?? '',
            unit: r.unit, quantity: r.quantity, sale_price: r.sale_price,
            cost_price: r.cost_price, amount: r.amount,
            happened_at: r.happened_at, note: r.note, created_by: r.created_by, sort: r.sort,
          };
        }),
      };
    }, fp, { ttlMs: 60_000, affectedSince: saleAffected(c.env.DB) });

  const total = full.sales.length;
  const pageSales = full.sales.slice(offset, offset + limit);
  const pageIds = new Set(pageSales.map((s) => s.id));
  const salesOut = pageSales.map((s) => ({
    ...s,
    items: (s.items ?? []).map((it) => (user.role === 'staff' ? { ...it, cost_price: 0 } : it)),
  }));
  // 去单据化主结构：行级商品记录（新客户端优先读，整单 sales 字段兼容保留）
  const saleItemsOut = full.sale_items
    .filter((x) => pageIds.has(String((x as { sale_id?: string }).sale_id)))
    .map((x) => (user.role === 'staff' ? { ...x, cost_price: 0 } : x));
  return c.json({ total, sales: salesOut, sale_items: saleItemsOut });
});

// GET /sales/last-price?client_id=&item_id= — 该店铺最近一笔该商品的单位/售价（选商品默认带出：
// 不同店铺单价不同，小程序无本地库直连查；App 本地查同语义）
// 优先级：最近成交 → 店铺价格组等级价 → 无（返回 null 由前端商品库兜底）
salesRouter.get('/last-price', async (c) => {
  const clientId = c.req.query('client_id');
  const itemId = c.req.query('item_id');
  if (!clientId || !itemId) return c.json({ error: 'client_id/item_id 必填' }, 400);
  const r = await c.env.DB.prepare(
    'SELECT si.unit AS unit, si.sale_price AS sale_price FROM sale_items si WHERE si.client_id = ? AND si.item_id = ? ORDER BY si.id DESC LIMIT 1',
  ).bind(clientId, itemId).first<{ unit: string | null; sale_price: number | null }>();
  if (r) return c.json({ unit: r.unit ?? '', sale_price: r.sale_price ?? null });
  // 无该店铺最近成交 → 店铺价格组等级价（item_group_prices 该商品第一条组价）
  const client = await c.env.DB.prepare('SELECT price_group_id FROM clients WHERE id = ? AND deleted_at IS NULL').bind(clientId).first<{ price_group_id: string | null }>();
  const groupId = client?.price_group_id ?? '';
  if (groupId) {
    const gp = await c.env.DB.prepare(
      'SELECT unit, sale_price FROM item_group_prices WHERE item_id = ? AND group_id = ? ORDER BY unit LIMIT 1',
    ).bind(itemId, groupId).first<{ unit: string; sale_price: number }>();
    if (gp) return c.json({ unit: gp.unit ?? '', sale_price: gp.sale_price ?? null, from_group: true });
  }
  return c.json({ unit: '', sale_price: null });
});

// POST /sales/items/date — 批量改明细行日期（出货流水「日期栏批量编辑」用；不改库存/金额/店铺）
salesRouter.post('/items/date', async (c) => {
  const body = await c.req.json().catch(() => null) as { updates?: Array<{ item_id?: string; happened_at?: string }> } | null;
  const updates = (body?.updates ?? []).filter((u) => u && u.item_id && u.happened_at).slice(0, 500);
  if (updates.length === 0) return c.json({ error: '请提供明细行 id 与目标日期' }, 400);
  for (const u of updates) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(u.happened_at!)) return c.json({ error: '日期格式应为 YYYY-MM-DD' }, 400);
  }
  const ids = updates.map((u) => u.item_id!);
  const rows = await chunkQuery(ids, (chunk) =>
    c.env.DB.prepare(
      `SELECT id, sale_id FROM sale_items WHERE id IN (${chunk.map(() => '?').join(',')})`,
    ).bind(...chunk).all<{ id: string; sale_id: string }>().then((r) => r.results));
  if (rows.length === 0) return c.json({ error: '明细行不存在' }, 404);
  const byId = new Map(rows.map((r) => [r.id, r.sale_id]));
  const batch: D1PreparedStatement[] = [];
  for (const u of updates) {
    const saleId = byId.get(u.item_id!);
    if (saleId) batch.push(c.env.DB.prepare('UPDATE sale_items SET happened_at = ? WHERE id = ?').bind(u.happened_at, u.item_id));
  }
  await c.env.DB.batch(batch);
  // 无头表：组装时 happened_at=明细行最大日期，无需再同步 head
  const saleIds = [...new Set(rows.map((r) => r.sale_id))];
  for (const sid of saleIds) {
    await recordChange(c.env.DB, { entity_type: 'sale', entity_sync_id: sid, payload: await buildPayload(c.env.DB, 'sale', sid), updated_by_username: c.get('user').username });
  }
  await recordAudit(c.env.DB, { username: c.get('user').username, action: 'update', entity_type: 'sale_item', detail: `批量修改出货日期：${updates.length} 行` });
  return c.json({ updated: batch.length });
});

// GET /sales/:id — 单张出货记录详情（去单据化：头字段由商品行聚合，契约不变）
salesRouter.get('/:id', async (c) => {
  const id = c.req.param('id');
  const rows = await c.env.DB.prepare(
    `SELECT si.*, i.name AS item_name, i.category AS item_category
     FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.sale_id = ? ORDER BY si.sort, si.created_at`,
  ).bind(id).all<Record<string, unknown>>();
  if (rows.results.length === 0) return c.json({ error: '出货记录不存在' }, 404);
  const first = rows.results[0];
  const clientRow = await c.env.DB.prepare('SELECT name FROM clients WHERE id = ?').bind(first.client_id).first<{ name: string }>();
  const total = rows.results.reduce((s, r) => s + (Number(r.amount) || 0), 0);
  return c.json({
    id,
    client_id: first.client_id ?? '',
    client_name: clientRow?.name ?? '',
    happened_at: rows.results.map((r) => `${r.happened_at ?? ''}`).reduce((a, b) => (a >= b ? a : b), ''),
    note: `${first.note ?? ''}`,
    total: roundMoney(total, await getRoundingConfig(c.env.DB)),
    items: rows.results,
  });
});

// PATCH /sales/items/:id — 编辑单条出货明细行（数量/单位/售价/进价/日期/备注；回滚旧库存再按新值扣减，重算金额与单据日期）
salesRouter.patch('/items/:id', async (c) => {
  const id = c.req.param('id');
  const body = await c.req.json().catch(() => null) as {
    quantity?: number; unit?: string; sale_price?: number; cost_price?: number; happened_at?: string; note?: string; count_qty?: number;
  } | null;
  const row = await c.env.DB.prepare(
    `SELECT si.id, si.sale_id, si.item_id, si.unit, si.quantity, si.count_qty, si.sale_price, si.cost_price, si.happened_at, si.note, i.count_unit
     FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.id = ?`,
  ).bind(id).first<{ id: string; sale_id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; sale_price: number; cost_price: number; happened_at: string | null; note: string | null; count_unit?: string | null }>();
  if (!row) return c.json({ error: '明细行不存在' }, 404);

  const qty = body?.quantity !== undefined ? Number(body.quantity) : row.quantity;
  // 负数量=退货（库存加回、金额为负）；0 为无效行
  if (!Number.isFinite(qty) || qty === 0) return c.json({ error: '数量不能为 0' }, 400);
  const unit = body?.unit?.trim() || row.unit;
  const countQty = body?.count_qty !== undefined ? Number(body.count_qty) : Number(row.count_qty ?? 0);
  const sp = body?.sale_price !== undefined ? Number(body.sale_price) : row.sale_price;
  const salePrice = Number.isFinite(sp) && sp > 0 ? sp : row.sale_price;
  // 进价快照可改（历史记录补齐当时成本；用户"之前的记录进价更改不了"）：仅老板可改，
  // 显式传值即生效（0=清空进价，留空=保持原值）；店员无成本数据且禁止改
  const user = c.get('user');
  const costGiven = body?.cost_price !== undefined && body?.cost_price !== null;
  let costPrice = row.cost_price;
  if (costGiven) {
    if (user.role !== 'admin') return c.json({ error: '仅老板可修改进价' }, 403);
    const cp = Number(body?.cost_price);
    if (!Number.isFinite(cp) || cp < 0) return c.json({ error: '进价不合法' }, 400);
    costPrice = cp;
  }
  const happenedAt = body?.happened_at?.trim() || row.happened_at || '';
  if (happenedAt && !/^\d{4}-\d{2}-\d{2}$/.test(happenedAt)) return c.json({ error: '日期格式应为 YYYY-MM-DD' }, 400);
  const note = body?.note !== undefined ? (body.note ?? '').trim() : (row.note ?? '');

  // 存储浮点原值（对齐参考项目 REAL：入库不取整；舍入配置只在统计/欠款/展示层换算）
  const amount = qty * salePrice;
  // FIFO 批次：先释放旧占用（落库后 SELECT 才能看到恢复后的 remaining），再按新数量/单位重新消耗
  const oldIsReturn = Number(row.quantity) < 0;
  if (!oldIsReturn) {
    const relStmts = await releaseSaleUsesStatements(c.env.DB, id);
    await c.env.DB.batch(relStmts);
  }
  const archivePrice = (await c.env.DB.prepare(
    'SELECT purchase_price FROM item_prices WHERE item_id = ? AND unit = ? AND active = 1 ORDER BY created_at DESC LIMIT 1',
  ).bind(row.item_id, unit).first<{ purchase_price: number }>())?.purchase_price ?? 0;
  const fifoStmts: D1PreparedStatement[] = [];
  if (qty < 0) {
    // 退货：不消耗批次；按退货成本恢复一个批次（显式进价优先，否则原行成本/档案进价）
    const cost = costGiven && costPrice > 0 ? costPrice : (Number(row.cost_price) > 0 ? Number(row.cost_price) : archivePrice);
    costPrice = cost;
    fifoStmts.push(c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id));
    fifoStmts.push(c.env.DB.prepare(
      'INSERT INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at) VALUES (?, ?, ?, ?, ?, ?)',
    ).bind(id, row.item_id, unit, cost, -qty, happenedAt || row.happened_at || ''));
  } else {
    // 退货改回正常出货：退货批次必须先落库删除，consume 的 SELECT 不能看到即将删除的批次
    if (oldIsReturn) await c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id).run();
    const { result: fifo, stmts } = await consumeFifoStatements(c.env.DB, row.item_id, unit, qty, id);
    fifoStmts.push(...stmts);
    if (!costGiven) {
      // 未显式改进价：按当前批次先进先出重算成本（改数量/单位后成本自动跟随批次）
      costPrice = fifo.leftover > 0
        ? (fifo.cost + fifo.leftover * archivePrice) / qty
        : (fifo.cost > 0 ? fifo.cost / qty : row.cost_price);
    }
  }
  const batch: D1PreparedStatement[] = [
    ...fifoStmts,
    stockDeltaFor(c.env.DB, { item_id: row.item_id, unit: row.unit, quantity: row.quantity, count_qty: row.count_qty, count_unit: row.count_unit }, 1),  // 出货扣减恢复（旧值；退货则为撤销加回）
    stockDeltaFor(c.env.DB, { item_id: row.item_id, unit, quantity: qty, count_qty: countQty !== 0 ? countQty : null, count_unit: row.count_unit }, -1), // 按新值扣减（退货则为加回）
    c.env.DB.prepare(
      'UPDATE sale_items SET quantity = ?, unit = ?, count_qty = ?, sale_price = ?, cost_price = ?, amount = ?, happened_at = ?, note = ? WHERE id = ?',
    ).bind(qty, unit, countQty !== 0 ? countQty : null, salePrice, costPrice, amount, happenedAt || null, note, id),
  ];
  await c.env.DB.batch(batch);
  // 无头表：组装时 happened_at=明细行最大日期，无需再同步 head
  const saleId = row.sale_id;
  await recordChange(c.env.DB, { entity_type: 'sale', entity_sync_id: saleId, payload: await buildPayload(c.env.DB, 'sale', saleId), updated_by_username: c.get('user').username });
  await recordAudit(c.env.DB, {
    username: c.get('user').username, action: 'update', entity_type: 'sale_item', entity_id: id,
    detail: `修改出货商品行：${happenedAt ? `日期 ${happenedAt}` : ''} 数量 ${qty}${unit}${countQty !== 0 ? ` ${countQty}${row.count_unit ?? '计'}` : ''}${body?.sale_price !== undefined ? ` 售价 ${salePrice}` : ''}${costGiven ? ` 进价 ${costPrice}` : ''}`,
  });
  return c.json({ id, sale_id: saleId, item_id: row.item_id, unit, quantity: qty, count_qty: countQty !== 0 ? countQty : null, sale_price: salePrice, cost_price: costPrice, amount, happened_at: happenedAt || null });
});

// PATCH /sales/:id — 编辑出货记录（改店铺/日期/备注；传 items 则整体替换明细，原子事务）
salesRouter.patch('/:id', adminOnly(), async (c) => {
  const id = c.req.param('id');
  const body = await c.req.json().catch(() => null) as {
    client_id?: string; happened_at?: string; note?: string; items?: SaleItemInput[];
  } | null;
  // 去单据化：无 head 表，按该批是否存在商品行判断
  const exist = await c.env.DB.prepare('SELECT client_id FROM sale_items WHERE sale_id = ? LIMIT 1').bind(id)
    .first<{ client_id: string }>();
  if (!exist) return c.json({ error: '出货记录不存在' }, 404);

  const clientId = body?.client_id ?? exist.client_id;
  const client = await c.env.DB.prepare('SELECT id FROM clients WHERE id = ? AND deleted_at IS NULL').bind(clientId).first();
  if (!client) return c.json({ error: '店铺不存在' }, 404);
  // 整单顶层字段（改日期/备注/店铺）应用到全部商品行：行即主记录，head 由行派生
  const batch: D1PreparedStatement[] = [];
  if (body?.client_id !== undefined) {
    batch.push(c.env.DB.prepare('UPDATE sale_items SET client_id = ? WHERE sale_id = ?').bind(clientId, id));
  }
  if (body?.happened_at !== undefined && body.happened_at.trim()) {
    batch.push(c.env.DB.prepare('UPDATE sale_items SET happened_at = ? WHERE sale_id = ?').bind(body.happened_at.trim(), id));
  }
  // 整单备注：仅"纯整单字段更新（不含明细 items）"时应用到所有行；含 items 时行备注由 items 决定，
  // 不覆盖（否则保存单据会把已填的行备注冲掉——用户"整单备注一填、所有行备注丢失"根因）
  if (body?.note !== undefined && body?.items === undefined) {
    batch.push(c.env.DB.prepare('UPDATE sale_items SET note = ? WHERE sale_id = ?').bind(body.note.trim() ?? '', id));
  }
  let total: number;
  // 编辑重建明细换掉/移除的旧行 id：batch 提交后走 deleteEntityAttachments 清理其行级附件引用
  //（引用驱动 + 零引用 R2 回收 + attachment 删除变更进流；此前只在 batch 里裸删引用行）
  const removedLineIds: string[] = [];
  if (body?.items !== undefined) {
    const items = body.items;
    if (!Array.isArray(items) || items.length === 0) return c.json({ error: '请至少添加一种商品' }, 400);
    // 编辑替换明细：先回滚原明细的库存（出货扣减恢复），再按新明细扣减
    const oldItems = await c.env.DB.prepare(
      `SELECT si.item_id, si.unit, si.quantity, si.count_qty, i.count_unit
       FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.sale_id = ?`).bind(id)
      .all<{ item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
    for (const it of oldItems.results) {
      batch.push(stockDeltaFor(c.env.DB, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, 1));
    }
    // 退货行没有批次占用，反而建了恢复批次：重建前**先落库删除**（不是放进 batch 延后执行），
    // 否则下面 consume 的 SELECT 仍会看到即将删除的退货批，把新出货行挂到幽灵批次上
    await c.env.DB.prepare(
      'DELETE FROM stock_batches WHERE batch_id IN (SELECT id FROM sale_items WHERE sale_id = ? AND quantity < 0)',
    ).bind(id).run();
    // 记录旧行 id：重建换 id 的行其 sale_item 附件引用会残留（服务器多计），重建后清理
    const oldLineIds = (await c.env.DB.prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(id)
      .all<{ id: string }>()).results.map((r) => r.id);
    const priceIds = items.map((i) => i.price_id);
    // 快照行（商品已删/价格停用）price_id 可为空——由循环内 item_id 校验兜底，勿整单 400
    const priceRows = await chunkQuery(priceIds, (chunk) =>
      c.env.DB.prepare(
        `SELECT p.id, p.item_id, p.unit, p.purchase_price, p.sale_price, p.active, p.per, i.count_unit
         FROM item_prices p LEFT JOIN items i ON i.id = p.item_id WHERE p.id IN (${chunk.map(() => '?').join(',')})`,
      ).bind(...chunk).all<{ id: string; item_id: string; unit: string; purchase_price: number; sale_price: number; active: number; per?: number | null; count_unit?: string | null }>().then((r) => r.results));
    const priceMap = new Map(priceRows.map((p) => [p.id, p]));
    total = 0;
    const money2 = await getRoundingConfig(c.env.DB);
    for (const item of items) {
      const price = priceMap.get(item.price_id);
      const qty = Number(item.quantity);
      // 负数量=退货（库存加回、金额为负）；0 为无效行
      if (!Number.isFinite(qty) || qty === 0) return c.json({ error: '数量不能为 0' }, 400);
      const salePrice = Number(item.sale_price);
      if (price && price.active) {
        const effectiveSale = Number.isFinite(salePrice) && salePrice > 0 ? salePrice : price.sale_price;
        total += qty * effectiveSale;
      } else {
        // 商品已删/价格停用：快照直写（数量/价格按行内值，不扣库存不走 FIFO）
        if (!item.item_id) return c.json({ error: '商品已删除或价格停用，请先重新选择商品' }, 400);
        total += qty * (Number.isFinite(salePrice) && salePrice > 0 ? salePrice : 0);
      }
    }
    batch.push(c.env.DB.prepare('DELETE FROM sale_items WHERE sale_id = ?').bind(id));
    // FIFO：先释放旧明细的批次占用（单独落库，重新消耗的 SELECT 才能看到恢复后的 remaining）
    const relAll: D1PreparedStatement[] = [];
    for (const lid of oldLineIds) {
      relAll.push(...(await releaseSaleUsesStatements(c.env.DB, lid)));
    }
    await c.env.DB.batch(relAll);
    const happenedAt = body?.happened_at?.trim() || '';
    const newLineIds: string[] = [];
    for (const [i, item] of items.entries()) {
      const price = priceMap.get(item.price_id);
      const qty = Number(item.quantity);
      const salePrice = Number(item.sale_price);
      // 行序：客户端显式传 sort（批量直编跨单全局录入序）优先，缺省回退数组索引（批内扫描顺序）
      const lineSort = Number.isFinite(Number(item.sort)) && Number(item.sort) >= 0 ? Number(item.sort) : i;
      if (price && price.active) {
        const effectiveSale = Number.isFinite(salePrice) && salePrice > 0 ? salePrice : price.sale_price;
        const amount = qty * effectiveSale;
        // 折合计数数量：记单时显式填 > 价格行规格 per > 缺省 quantity（按原单位）
        const countQty = Number(item.count_qty);
        const per = Number(price.per ?? 0);
        const effCount = Number.isFinite(countQty) && countQty !== 0 ? countQty : (per > 0 ? Math.round(qty * per * 100) / 100 : qty);
        const newId = item.id ?? randomId();
        newLineIds.push(newId);
        // 出货成本（进价快照）：老板显式传手动进价 >0 优先
        const manualCost = item.cost_price !== undefined && Number(item.cost_price) > 0 ? Number(item.cost_price) : null;
        let costPrice: number;
        if (qty < 0) {
          // 退货：不消耗批次；按退货成本恢复一个批次（手动进价优先，否则档案进价）
          costPrice = c.get('user').role === 'admin' && manualCost !== null ? manualCost : price.purchase_price;
          batch.push(c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(newId));
          batch.push(c.env.DB.prepare(
            'INSERT INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at) VALUES (?, ?, ?, ?, ?, ?)',
          ).bind(newId, price.item_id, price.unit, costPrice, -qty, item.happened_at?.trim() || happenedAt));
        } else {
          // FIFO 批次消耗（无论成本是否手动指定都消耗批次，保证批次与库存一致）；不足部分按档案进价兜底
          const { result: fifo, stmts: fifoStmts } = await consumeFifoStatements(
              c.env.DB, price.item_id, price.unit, qty, newId);
          costPrice = c.get('user').role === 'admin' && manualCost !== null
            ? manualCost
            : (fifo.leftover > 0 ? (fifo.cost + fifo.leftover * price.purchase_price) / qty : fifo.cost / qty);
          batch.push(...fifoStmts);
        }
        batch.push(
          c.env.DB.prepare(
            'INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, count_qty, sale_price, cost_price, amount, happened_at, note, created_by, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          ).bind(newId, id, clientId, price.item_id, price.unit, qty, effCount === qty ? null : effCount, effectiveSale, costPrice, amount,
            item.happened_at?.trim() || happenedAt, item.note?.trim() ?? '', c.get('user').id, lineSort),
        );
        // 按新明细扣减库存（进销单位换算：折合过则按计数单位扣减）
        batch.push(stockDeltaFor(c.env.DB, { item_id: price.item_id, unit: price.unit, quantity: qty, count_qty: effCount === qty ? null : effCount, count_unit: price.count_unit, per }, -1));
      } else {
        // 快照直写：商品已删/价格停用——保留行并允许改数量/价格（按行内值写回，不扣库存不走 FIFO）
        if (!item.item_id) continue;
        const effectiveSale = Number.isFinite(salePrice) && salePrice > 0 ? salePrice : 0;
        const newId = item.id ?? randomId();
        newLineIds.push(newId);
        const costPrice = Number(item.cost_price) > 0 ? Number(item.cost_price) : 0;
        batch.push(
          c.env.DB.prepare(
            'INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, count_qty, sale_price, cost_price, amount, happened_at, note, created_by, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          ).bind(newId, id, clientId, item.item_id, item.unit || '', qty, Number(item.count_qty) > 0 ? Number(item.count_qty) : null, effectiveSale, costPrice, qty * effectiveSale,
            item.happened_at?.trim() || happenedAt, item.note?.trim() ?? '', c.get('user').id, lineSort),
        );
      }
    }
    // 重建换 id 的行：记下要清附件引用的旧行 id（batch 后统一清：引用+零引用 R2+变更流）
    const keep = new Set(newLineIds);
    for (const lid of oldLineIds) {
      if (!keep.has(lid)) removedLineIds.push(lid);
    }
  } else {
    const tot = await c.env.DB.prepare('SELECT COALESCE(SUM(amount),0) AS total FROM sale_items WHERE sale_id = ?').bind(id).first<{ total: number }>();
    total = tot?.total ?? 0;
  }
  await c.env.DB.batch(batch);
  for (const lid of removedLineIds) {
    try { await deleteEntityAttachments(c.env, 'sale_item', lid); } catch (_) {}
  }
  await recordChange(c.env.DB, { entity_type: 'sale', entity_sync_id: id, payload: await buildPayload(c.env.DB, 'sale', id), updated_by_username: c.get('user').username });
  await recordAudit(c.env.DB, {
    username: c.get('user').username, action: 'update', entity_type: 'sale', entity_id: id,
    detail: `修改出货记录${body?.happened_at ? `：日期 ${body.happened_at.trim()}` : ''}${body?.client_id ? ` 店铺 ${body.client_id}` : ''}${body?.items ? `（${body.items.length} 件商品）` : ''}`,
  });
  return c.json({ id, client_id: clientId, happened_at: body?.happened_at?.trim() || '', note: body?.note?.trim() ?? '', total: roundMoney(total, await getRoundingConfig(c.env.DB)) });
});

// DELETE /sales/items/:id — 删除单条出货明细行（出货流水行级删除；回滚该行库存，重算单据日期）
salesRouter.delete('/items/:id', async (c) => {
  const id = c.req.param('id');
  const row = await c.env.DB.prepare(
    `SELECT si.id, si.sale_id, si.item_id, si.unit, si.quantity, si.count_qty, i.count_unit
     FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.id = ?`,
  ).bind(id).first<{ id: string; sale_id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
  if (!row) return c.json({ error: '明细行不存在' }, 404);
  const saleId = row.sale_id;
  // 删的是该单最后一行商品 → 整条记录随之消失：先归档到回收站（可恢复）。
  // 归档成功 → 保留附件引用与文件（恢复后凭证完整）；归档失败/非最后一行 → 按原行为硬删附件。
  const remainBefore = await c.env.DB.prepare('SELECT COUNT(*) AS n FROM sale_items WHERE sale_id = ?')
    .bind(saleId).first<{ n: number }>();
  const lastLine = (remainBefore?.n ?? 0) <= 1;
  const trashId = lastLine
    ? await archiveVoidedOrder(c.env.DB, {
        entity_type: 'sale', id: saleId,
        reason: '删除/作废', username: c.get('user').username,
      })
    : null;
  const batch: D1PreparedStatement[] = [
    ...(await releaseSaleUsesStatements(c.env.DB, id)), // FIFO：释放该行批次占用（remaining 恢复）
    stockDeltaFor(c.env.DB, { item_id: row.item_id, unit: row.unit, quantity: row.quantity, count_qty: row.count_qty, count_unit: row.count_unit }, 1), // 出货扣减恢复（退货则撤销加回）
    c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id), // 退货行的恢复批次随行删除（正常行无此批，no-op）
    c.env.DB.prepare('DELETE FROM sale_items WHERE id = ?').bind(id),
  ];
  await c.env.DB.batch(batch);
  // 该行若有凭证附件（行级 sale_item 引用），未归档时级联删除引用+R2（best-effort 不阻塞删除）
  if (!trashId) {
    try {
      await deleteEntityAttachments(c.env, 'sale_item', id);
    } catch (_) {}
  }
  // 删的是该单最后一行商品 → 该批记录无商品，按用户语义（无单据概念）整体删除该条记录；
  // 无 head 表（已物理删除），只清行级附件引用，避免服务端残留"无明细"空壳
  const remain = await c.env.DB.prepare('SELECT COUNT(*) AS n FROM sale_items WHERE sale_id = ?').bind(saleId).first<{ n: number }>();
  if ((remain?.n ?? 0) === 0) {
    if (!trashId) {
      try {
        await deleteEntityAttachments(c.env, 'sale', saleId);
      } catch (_) {}
    }
    await recordChange(c.env.DB, { entity_type: 'sale', entity_sync_id: saleId, action: 'delete', payload: {}, updated_by_username: c.get('user').username });
    return c.json({ ok: true, order_deleted: true });
  }
  // 无 head 表：组装时 happened_at=明细行最大日期，无需再同步 head
  await recordChange(c.env.DB, { entity_type: 'sale', entity_sync_id: saleId, payload: await buildPayload(c.env.DB, 'sale', saleId), updated_by_username: c.get('user').username });
  return c.json({ ok: true });
});

// POST /sales/fix-sort — 存量数据批次内顺序修复：按每单内行「创建序」重排 sort（0,1,2…）。
// 用途：旧版本保存时服务端用数组索引覆盖了客户端传入的 sort（或本地镜像缺 sort），
// 导致账本/批量直编批内顺序乱。按 created_at（≈录入/扫描序）重算后全量同步即可恢复。
// 仅老板；不触发同步流（客户端 fullSync 拉新 sort 即可生效）。
salesRouter.post('/fix-sort', adminOnly(), async (c) => {
  const rows = await c.env.DB.prepare(
    `SELECT id, sale_id, created_at FROM sale_items ORDER BY sale_id, created_at, id`,
  ).all<{ id: string; sale_id: string; created_at: string }>();
  // 每单内按 created_at（+id 稳定）排序，重新编号 sort
  const byOrder = new Map<string, Array<{ id: string; created_at: string }>>();
  for (const r of rows.results) {
    const list = byOrder.get(r.sale_id) ?? [];
    list.push({ id: r.id, created_at: r.created_at });
    byOrder.set(r.sale_id, list);
  }
  const batch: D1PreparedStatement[] = [];
  let orders = 0;
  let lines = 0;
  for (const [oid, list] of byOrder.entries()) {
    list.sort((a, b) => (a.created_at < b.created_at ? -1 : a.created_at > b.created_at ? 1 : (a.id < b.id ? -1 : 1)));
    orders++;
    list.forEach((r, i) => {
      batch.push(c.env.DB.prepare('UPDATE sale_items SET sort = ? WHERE id = ?').bind(i, r.id));
      lines++;
    });
  }
  if (batch.length > 0) {
    // 分批执行（D1 batch 单次上限）
    for (let i = 0; i < batch.length; i += 100) {
      await c.env.DB.batch(batch.slice(i, i + 100));
    }
    // 裸写 sale_items.sort 不追加 sync_changes（见端点注释），游标不变 → 显式让快照失效，
    // 否则 derived_core 里的 sort 会一直停留在旧值。
    await expireSnapshots(c.env.DB);
  }
  await recordAudit(c.env.DB, {
    username: c.get('user').username, action: 'fix', entity_type: 'sale_item',
    detail: `修复出货批内顺序：${orders} 单 ${lines} 行（按创建序重排 sort）`,
  });
  return c.json({ ok: true, orders, lines });
});

// POST /sales/fix-id — 存量数据批次 id 统一为时间戳格式：旧版服务端（小程序/Web 保存走 POST /sales）
// 用 randomId() 生成 32 位 hex 单 id（无时间戳），客户端按"订单 id 数字段"还原批次创建序时提取失败
// → hex 批次与 App 录入批次（s{毫秒}{随机}）混排乱序。此处按每单最早行 created_at 重写为新格式，
// 级联附件引用（entity_id + 引用主键 id = entity:id:key），并记变更流（客户端增量 pull 自动收敛
// 行级 store 与本地附件引用）。仅老板；执行后客户端做一次全量同步最稳。
salesRouter.post('/fix-id', adminOnly(), async (c) => {
  const user = c.get('user');
  const rows = await c.env.DB.prepare(
    'SELECT sale_id, MIN(created_at) AS first_ts FROM sale_items GROUP BY sale_id',
  ).all<{ sale_id: string; first_ts: string | null }>();
  // 标准格式 = s/p 前缀 + 纯数字（客户端录入/新 POST 均如此）；hex（含字母）即存量待修
  const targets = rows.results.filter((r) => r.sale_id.length > 0 && !/^[sp]\d+$/.test(r.sale_id));
  let orders = 0;
  for (const t of targets) {
    const ms = t.first_ts ? Date.parse(t.first_ts) : Date.now();
    if (!Number.isFinite(ms)) continue;
    const newId = orderIdWith('s');
    // 附件引用级联：引用主键 id 含 entity_id，必须同步改（否则同 key 新旧 id 引用冲突/查看器查不到）
    const refs = await c.env.DB.prepare(
      "SELECT id, file_key, md5 FROM attachment_refs WHERE entity = 'sale' AND entity_id = ?",
    ).bind(t.sale_id).all<{ id: string; file_key: string; md5: string | null }>();
    const batch: D1PreparedStatement[] = [
      c.env.DB.prepare('UPDATE sale_items SET sale_id = ? WHERE sale_id = ?').bind(newId, t.sale_id),
    ];
    for (const ref of refs.results) {
      const newRefId = `sale:${newId}:${ref.file_key}`;
      batch.push(
        c.env.DB.prepare('UPDATE attachment_refs SET id = ?, entity_id = ? WHERE id = ?').bind(newRefId, newId, ref.id),
      );
      await recordChange(c.env.DB, {
        entity_type: 'attachment', entity_sync_id: newRefId, action: 'upsert',
        payload: {
          file_key: ref.file_key, file: ref.file_key.split('/').pop() ?? '',
          entity: 'sale', id: newId, md5: ref.md5 ?? '',
        },
        updated_at: new Date().toISOString(), updated_by_username: user.username,
      });
    }
    await c.env.DB.batch(batch);
    // 整单 upsert 变更：客户端 pull 按快照对齐行级 store（sale_id 随行更新）
    await recordChange(c.env.DB, {
      entity_type: 'sale', entity_sync_id: newId,
      payload: await buildPayload(c.env.DB, 'sale', newId), updated_by_username: user.username,
    });
    orders++;
  }
  await recordAudit(c.env.DB, {
    username: user.username, action: 'fix', entity_type: 'sale',
    detail: `修复出货批次 id：${orders} 单（hex → s{创建时间}{随机}，恢复批次创建序）`,
  });
  return c.json({ ok: true, orders });
});

// DELETE /sales/:id — 作废/红冲出货记录（?reason= 写原因）：先归档到回收站，再回滚库存并删全部商品行（仅老板）
salesRouter.delete('/:id', adminOnly(), async (c) => {
  const id = c.req.param('id');
  const oldItems = await c.env.DB.prepare(
    `SELECT si.item_id, si.unit, si.quantity, si.count_qty, si.client_id, i.count_unit
     FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.sale_id = ?`).bind(id)
    .all<{ item_id: string; unit: string; quantity: number; count_qty: number | null; client_id: string; count_unit?: string | null }>();
  // 删前归档（软删）：payload 必须在业务行还在时构建，否则回收站只能存空壳。
  // 单据不存在时 buildPayload 返回 null → 不写回收站，删除仍保持幂等（204）。
  const trashId = await archiveVoidedOrder(c.env.DB, {
    entity_type: 'sale', id,
    reason: c.req.query('reason')?.trim() || '删除/作废', username: c.get('user').username,
  });
  // 审计留痕带店铺名：以前在删行后才查 client_id，永远是「未知店铺」
  const delClientId = oldItems.results[0]?.client_id ?? '';
  const delClientName = delClientId
    ? (await c.env.DB.prepare('SELECT name FROM clients WHERE id = ?').bind(delClientId).first<{ name: string }>())?.name ?? ''
    : '';
  // 行级凭证附件：删行前拿行 id 清理（行级附件按 sale_item/{lineId}/ 存储）。
  // 已归档到回收站 → 保留引用与 R2 文件，恢复单据时凭证一起回来。
  const lineRows = await c.env.DB.prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(id)
    .all<{ id: string }>();
  if (!trashId) {
    for (const lr of lineRows.results) {
      try {
        await deleteEntityAttachments(c.env, 'sale_item', lr.id);
      } catch (_) {}
    }
  }
  const batch: D1PreparedStatement[] = [];
  // FIFO：释放全部行批次占用（remaining 恢复）；退货行没有占用，但其恢复批次随行删除
  for (const lr of lineRows.results) {
    batch.push(...(await releaseSaleUsesStatements(c.env.DB, lr.id)));
    batch.push(c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(lr.id));
  }
  batch.push(...oldItems.results
    .map((it) => stockDeltaFor(c.env.DB, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, 1))); // 出货扣的加回（退货则撤销加回）
  batch.push(c.env.DB.prepare('DELETE FROM sale_items WHERE sale_id = ?').bind(id));
  await c.env.DB.batch(batch);
  await recordChange(c.env.DB, { entity_type: 'sale', entity_sync_id: id, action: 'delete', payload: {}, updated_by_username: c.get('user').username });
  await recordAudit(c.env.DB, { username: c.get('user').username, action: 'delete', entity_type: 'sale', entity_id: id, detail: `作废出货：${delClientName || '未知店铺'}（${oldItems.results.length} 件商品${c.req.query('reason') ? `，原因：${c.req.query('reason')}` : ''}）` });
  // 删除交易附带的凭证图片（单据级 + 全部明细行级，best-effort 不阻塞删除）。
  // 已归档到回收站 → 保留（恢复后凭证完整）；未归档的硬删除才清理。
  if (!trashId) {
    try {
      await deleteEntityAttachments(c.env, 'sale', id);
    } catch (_) {}
  }
  return c.body(null, 204);
});