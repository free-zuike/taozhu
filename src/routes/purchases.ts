/** 进货单：purchases + purchase_items（记成本） */
import { Hono } from 'hono';
import { orderIdWith, randomId } from '../lib/password';
import { adminOnly, authMiddleware } from '../middleware/auth';
import { parsePage } from '../lib/paging';
import { stockDeltaFor } from '../lib/stock';
import { buildPayload, recordChange } from '../lib/sync';
import { deleteEntityAttachments } from '../lib/image-key';
import { getRoundingConfig, roundMoney } from '../lib/money';
import { chunkQuery } from '../lib/query';
import { expireSnapshots } from '../lib/snapshot';
import { recordAudit } from './audit';
import { createPurchaseOrder } from '../services/records';
import { archiveVoidedOrder } from '../services/voided';
import { ApiError } from '../lib/api-error';
import type { AuthUser, Env } from '../types';

type V = { user: AuthUser };
export const purchasesRouter = new Hono<{ Bindings: Env; Variables: V }>();

purchasesRouter.use('*', authMiddleware());

interface PurchaseItemInput {
  id?: string;               // 行 id（编辑/批量直编保留原行 id，缺省服务端生成）
  price_id: string;
  item_id?: string;          // 快照直写（商品已删/价格停用时按行内值写回，缺省用 price 的 item_id）
  unit?: string;             // 快照直写单位（同上场景）
  quantity: number;
  count_qty?: number;        // 本单折合计数数量（进 1 大单位折合 N 个计数单位→填 N，库存按计数单位累计；缺省=quantity 按原单位）
  purchase_price?: number;   // 可覆盖默认进价
  happened_at?: string;      // 行独立日期（缺省用单据日期）
  note?: string;             // 行级备注（缺省空）
  expiry_date?: string;      // 行级到期日（YYYY-MM-DD，缺省空=不参与临期提醒）
  sort?: number;             // 行序（批量直编跨单全局录入序；缺省服务端按数组序）
}

// POST /purchases
purchasesRouter.post('/', async (c) => {
  const body = await c.req.json().catch(() => null) as {
    happened_at?: string;
    note?: string;
    items?: PurchaseItemInput[];
    sync_key?: string;
  } | null;
  try {
    const r = await createPurchaseOrder(c.env.DB, c.get('user'), {
      happened_at: body?.happened_at,
      note: body?.note,
      sync_key: body?.sync_key,
      items: body?.items ?? [],
    });
    return c.json({ id: r.id, happened_at: r.happened_at, note: r.note, total: r.total, items: r.items, ...(r.dup ? { dup: true } : {}) }, r.dup ? 200 : 201);
  } catch (err) {
    if (err instanceof ApiError) return c.json({ error: err.message }, err.status as 400 | 404);
    throw err;
  }
});

// GET /purchases?date_from=&date_to=&limit=&offset=
purchasesRouter.get('/', async (c) => {
  const user = c.get('user');
  const dateFrom = c.req.query('date_from')?.trim();
  const dateTo = c.req.query('date_to')?.trim();
  const { limit, offset } = parsePage(c.req.query('limit'), c.req.query('offset'));

  let where = ' WHERE 1=1';
  const params: string[] = [];
  if (dateFrom) { where += ' AND pi.happened_at >= ?'; params.push(dateFrom); }
  if (dateTo) { where += ' AND pi.happened_at <= ?'; params.push(dateTo); }
  const money = await getRoundingConfig(c.env.DB);

  // 去单据化：head 表已物理删除，列表从商品行聚合组装（每单一行：日期/总额由行派生）
  const aggWhere = where.replace(/pi\.happened_at/g, 'happened_at');
  const countRow = await c.env.DB.prepare(
    `SELECT COUNT(*) AS cnt FROM (SELECT purchase_id FROM purchase_items pi ${aggWhere} GROUP BY purchase_id)`,
  ).bind(...params).first<{ cnt: number }>();

  const aggRows = await c.env.DB.prepare(
    `SELECT pi.purchase_id AS id,
            MAX(COALESCE(pi.happened_at, '')) AS happened_at,
            SUM(pi.amount) AS total,
            MIN(NULLIF(pi.note, '')) AS note
     FROM purchase_items pi ${aggWhere}
     GROUP BY pi.purchase_id
     ORDER BY happened_at DESC, id DESC LIMIT ? OFFSET ?`,
  ).bind(...params, limit, offset).all<{ id: string; happened_at: string; total: number; note: string }>();
  if (aggRows.results.length === 0) return c.json({ purchases: [], total: 0, purchase_items: [] });

  const ids = aggRows.results.map((r) => r.id);
  const detail = await chunkQuery(ids, (chunk) =>
    c.env.DB.prepare(
      `SELECT pi.*, i.name AS item_name, i.category AS item_category FROM purchase_items pi JOIN items i ON i.id = pi.item_id WHERE pi.purchase_id IN (${chunk.map(() => '?').join(',')}) ORDER BY pi.sort, pi.created_at`,
    ).bind(...chunk).all().then((r) => r.results));
  const byId = new Map<string, unknown[]>();
  for (const d of detail) {
    const pid = (d as { purchase_id: string }).purchase_id;
    const list = byId.get(pid) ?? [];
    list.push(d);
    byId.set(pid, list);
  }
  // 行级主记录数组（去单据化：每条商品一行，自带日期/备注/金额——客户端主读数）
  const purchaseItemRows = await chunkQuery(ids, (chunk) =>
    c.env.DB.prepare(
      `SELECT pi.id, pi.purchase_id, pi.item_id, i.name AS item_name, i.category AS item_category,
            pi.unit, pi.quantity, pi.purchase_price, pi.amount,
            pi.happened_at, pi.note, pi.created_by, pi.sort
     FROM purchase_items pi
     LEFT JOIN items i ON i.id = pi.item_id
     WHERE pi.purchase_id IN (${chunk.map(() => '?').join(',')})
     ORDER BY pi.sort, pi.created_at`,
    ).bind(...chunk).all().then((r) => r.results));
  return c.json({
    total: countRow?.cnt ?? 0,
    purchases: aggRows.results.map((row) => ({
      id: row.id, happened_at: row.happened_at, note: row.note ?? '', total: roundMoney(Number(row.total) || 0, money), items: byId.get(row.id) ?? [],
    })),
    // 去单据化主结构：行级商品记录（新客户端优先读，整单 purchases 字段兼容保留）
    purchase_items: purchaseItemRows.map((x) => {
      const r = x as Record<string, unknown>;
      return user.role === 'staff' ? { ...r, purchase_price: 0 } : r;
    }),
  });
});

// GET /purchases/:id — 单张进货记录详情（去单据化：头字段由商品行聚合，契约不变）
purchasesRouter.get('/:id', async (c) => {
  const id = c.req.param('id');
  const rows = await c.env.DB.prepare(
    `SELECT pi.*, i.name AS item_name, i.category AS item_category
     FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.purchase_id = ? ORDER BY pi.sort, pi.created_at`,
  ).bind(id).all<Record<string, unknown>>();
  if (rows.results.length === 0) return c.json({ error: '进货记录不存在' }, 404);
  const total = rows.results.reduce((s, r) => s + (Number(r.amount) || 0), 0);
  const first = rows.results[0];
  return c.json({
    id,
    happened_at: rows.results.map((r) => `${r.happened_at ?? ''}`).reduce((a, b) => (a >= b ? a : b), ''),
    note: `${first.note ?? ''}`,
    total: roundMoney(total, await getRoundingConfig(c.env.DB)),
    items: rows.results,
  });
});

// POST /purchases/items/date — 批量改明细行日期（进货记录「日期栏批量编辑」用；不改库存/金额）
purchasesRouter.post('/items/date', async (c) => {
  const body = await c.req.json().catch(() => null) as { updates?: Array<{ item_id?: string; happened_at?: string }> } | null;
  const updates = (body?.updates ?? []).filter((u) => u && u.item_id && u.happened_at).slice(0, 500);
  if (updates.length === 0) return c.json({ error: '请提供明细行 id 与目标日期' }, 400);
  for (const u of updates) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(u.happened_at!)) return c.json({ error: '日期格式应为 YYYY-MM-DD' }, 400);
  }
  const ids = updates.map((u) => u.item_id!);
  const rows = await chunkQuery(ids, (chunk) =>
    c.env.DB.prepare(
      `SELECT id, purchase_id FROM purchase_items WHERE id IN (${chunk.map(() => '?').join(',')})`,
    ).bind(...chunk).all<{ id: string; purchase_id: string }>().then((r) => r.results));
  if (rows.length === 0) return c.json({ error: '明细行不存在' }, 404);
  const byId = new Map(rows.map((r) => [r.id, r.purchase_id]));
  const batch: D1PreparedStatement[] = [];
  for (const u of updates) {
    const purchaseId = byId.get(u.item_id!);
    if (purchaseId) batch.push(c.env.DB.prepare('UPDATE purchase_items SET happened_at = ? WHERE id = ?').bind(u.happened_at, u.item_id));
  }
  await c.env.DB.batch(batch);
  // 无头表：组装时 happened_at=明细行最大日期，无需再同步 head
  const purchaseIds = [...new Set(rows.map((r) => r.purchase_id))];
  for (const pid of purchaseIds) {
    await recordChange(c.env.DB, { entity_type: 'purchase', entity_sync_id: pid, payload: await buildPayload(c.env.DB, 'purchase', pid), updated_by_username: c.get('user').username });
  }
  await recordAudit(c.env.DB, { username: c.get('user').username, action: 'update', entity_type: 'purchase_item', detail: `批量修改进货日期：${updates.length} 行` });
  return c.json({ updated: batch.length });
});

// PATCH /purchases/items/:id — 编辑单条进货明细行（数量/单位/进价/日期/备注；回滚旧库存再按新值增加，重算金额与单据日期）
purchasesRouter.patch('/items/:id', async (c) => {
  const id = c.req.param('id');
  const body = await c.req.json().catch(() => null) as {
    quantity?: number; unit?: string; purchase_price?: number; happened_at?: string; note?: string; count_qty?: number; expiry_date?: string;
  } | null;
  const row = await c.env.DB.prepare(
    `SELECT pi.id, pi.purchase_id, pi.item_id, pi.unit, pi.quantity, pi.count_qty, pi.purchase_price, pi.happened_at, pi.note, pi.expiry_date, i.count_unit
     FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.id = ?`,
  ).bind(id).first<{ id: string; purchase_id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; purchase_price: number; happened_at: string | null; note: string | null; expiry_date: string | null; count_unit?: string | null }>();
  if (!row) return c.json({ error: '明细行不存在' }, 404);

  const qty = body?.quantity !== undefined ? Number(body.quantity) : row.quantity;
  if (!Number.isFinite(qty) || qty <= 0) return c.json({ error: '数量必须大于 0' }, 400);
  const unit = body?.unit?.trim() || row.unit;
  const countQty = body?.count_qty !== undefined ? Number(body.count_qty) : Number(row.count_qty ?? 0);
  const pp = body?.purchase_price !== undefined ? Number(body.purchase_price) : row.purchase_price;
  const purchasePrice = Number.isFinite(pp) && pp > 0 ? pp : row.purchase_price;
  const happenedAt = body?.happened_at?.trim() || row.happened_at || '';
  if (happenedAt && !/^\d{4}-\d{2}-\d{2}$/.test(happenedAt)) return c.json({ error: '日期格式应为 YYYY-MM-DD' }, 400);
  const note = body?.note !== undefined ? (body.note ?? '').trim() : (row.note ?? '');
  const expiryDate = body?.expiry_date !== undefined ? (body.expiry_date ?? '').trim() : (row.expiry_date ?? '');

  // 存储浮点原值（对齐参考项目 REAL：入库不取整；舍入配置只在统计/欠款/展示层换算）
  const amount = qty * purchasePrice;
  // FIFO 批次联动：已消耗量保持（该批卖出的成本不变），只剩量按新数量/新进价调整
  const curBatch = await c.env.DB.prepare(
    'SELECT remaining FROM stock_batches WHERE batch_id = ?',
  ).bind(id).first<{ remaining: number }>();
  const usedQty = Math.max(0, row.quantity - (curBatch?.remaining ?? 0));
  const newRemaining = Math.max(0, qty - usedQty);
  const batch: D1PreparedStatement[] = [
    stockDeltaFor(c.env.DB, { item_id: row.item_id, unit: row.unit, quantity: row.quantity, count_qty: row.count_qty, count_unit: row.count_unit }, -1), // 回滚旧值
    stockDeltaFor(c.env.DB, { item_id: row.item_id, unit, quantity: qty, count_qty: countQty > 0 ? countQty : null, count_unit: row.count_unit }, 1),  // 按新值增加
    c.env.DB.prepare(
      'UPDATE purchase_items SET quantity = ?, unit = ?, count_qty = ?, purchase_price = ?, amount = ?, happened_at = ?, note = ?, expiry_date = ? WHERE id = ?',
    ).bind(qty, unit, countQty > 0 ? countQty : null, purchasePrice, amount, happenedAt || null, note, expiryDate, id),
    c.env.DB.prepare(
      'UPDATE stock_batches SET price = ?, remaining = ?, unit = ?, happened_at = ?, expiry_date = ? WHERE batch_id = ?',
    ).bind(purchasePrice, newRemaining, unit, happenedAt || null, expiryDate, id),
  ];
  await c.env.DB.batch(batch);
  // 无头表：组装时 happened_at=明细行最大日期，无需再同步 head
  const purchaseId = row.purchase_id;
  await recordChange(c.env.DB, { entity_type: 'purchase', entity_sync_id: purchaseId, payload: await buildPayload(c.env.DB, 'purchase', purchaseId), updated_by_username: c.get('user').username });
  await recordAudit(c.env.DB, {
    username: c.get('user').username, action: 'update', entity_type: 'purchase_item', entity_id: id,
    detail: `修改进货商品行：${happenedAt ? `日期 ${happenedAt}` : ''} 数量 ${qty}${unit}${countQty > 0 ? ` ${countQty}${row.count_unit ?? '计'}` : ''}${body?.purchase_price !== undefined ? ` 进价 ${purchasePrice}` : ''}`,
  });
  return c.json({ id, purchase_id: purchaseId, item_id: row.item_id, unit, quantity: qty, count_qty: countQty > 0 ? countQty : null, purchase_price: purchasePrice, amount, happened_at: happenedAt || null });
});

// PATCH /purchases/:id — 编辑进货记录（改日期/备注；传 items 则整体替换明细，原子事务）
purchasesRouter.patch('/:id', adminOnly(), async (c) => {
  const id = c.req.param('id');
  const body = await c.req.json().catch(() => null) as {
    happened_at?: string; note?: string; items?: PurchaseItemInput[];
  } | null;
  // 去单据化：无 head 表，按该批是否存在商品行判断
  const exist = await c.env.DB.prepare('SELECT purchase_id FROM purchase_items WHERE purchase_id = ? LIMIT 1').bind(id).first();
  if (!exist) return c.json({ error: '进货记录不存在' }, 404);

  // 整单顶层字段（改日期/备注）应用到全部商品行：行即主记录，head 由行派生
  const batch: D1PreparedStatement[] = [];
  if (body?.happened_at !== undefined && body.happened_at.trim()) {
    batch.push(c.env.DB.prepare('UPDATE purchase_items SET happened_at = ? WHERE purchase_id = ?').bind(body.happened_at.trim(), id));
  }
  // 整单备注：仅"纯整单字段更新（不含明细 items）"时应用到所有行；含 items 时行备注由 items 决定，
  // 不覆盖（否则保存单据会把已填的行备注冲掉——用户"整单备注一填、所有行备注丢失"根因）
  if (body?.note !== undefined && body?.items === undefined) {
    batch.push(c.env.DB.prepare('UPDATE purchase_items SET note = ? WHERE purchase_id = ?').bind(body.note.trim() ?? '', id));
  }
  let total: number;
  // 编辑重建明细换掉/移除的旧行 id：batch 提交后走 deleteEntityAttachments 清理其行级附件引用
  //（引用驱动 + 零引用 R2 回收 + attachment 删除变更进流；此前只在 batch 里裸删引用行）
  const removedLineIds: string[] = [];
  if (body?.items !== undefined) {
    const items = body.items;
    if (!Array.isArray(items) || items.length === 0) return c.json({ error: '请至少添加一种商品' }, 400);
    // 编辑替换明细：先回滚原明细库存（进货加的减回），再按新明细增加
    const oldItems = await c.env.DB.prepare(
      `SELECT pi.item_id, pi.unit, pi.quantity, pi.count_qty, i.count_unit
       FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.purchase_id = ?`).bind(id)
      .all<{ item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
    for (const it of oldItems.results) {
      batch.push(stockDeltaFor(c.env.DB, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, -1));
    }
    const priceIds = items.map((i) => i.price_id);
    // 快照行（商品已删/价格停用）price_id 可为空——由循环内 item_id 校验兜底，勿整单 400
    const priceRows = await chunkQuery(priceIds, (chunk) =>
      c.env.DB.prepare(
        `SELECT p.id, p.item_id, p.unit, p.purchase_price, p.per, i.count_unit
         FROM item_prices p LEFT JOIN items i ON i.id = p.item_id WHERE p.id IN (${chunk.map(() => '?').join(',')})`,
      ).bind(...chunk).all<{ id: string; item_id: string; unit: string; purchase_price: number; per?: number | null; count_unit?: string | null }>().then((r) => r.results));
    const priceMap = new Map(priceRows.map((p) => [p.id, p]));
    total = 0;
    for (const item of items) {
      const price = priceMap.get(item.price_id);
      const qty = Number(item.quantity);
      if (!Number.isFinite(qty) || qty <= 0) return c.json({ error: '数量必须大于 0' }, 400);
      const priceIn = Number(item.purchase_price);
      if (price) {
        const effective = Number.isFinite(priceIn) && priceIn > 0 ? priceIn : price.purchase_price;
        total += qty * effective;
      } else {
        // 商品已删/价格停用：快照直写（数量/价格按行内值，不建批不增库存）
        if (!item.item_id) return c.json({ error: '商品已删除或价格停用，请先重新选择商品' }, 400);
        total += qty * (Number.isFinite(priceIn) && priceIn > 0 ? priceIn : 0);
      }
    }
    // 记录旧行 id：重建换 id 的行其 purchase_item 附件引用会残留（服务器多计），重建后清理
    const oldLineIds = (await c.env.DB.prepare('SELECT id FROM purchase_items WHERE purchase_id = ?').bind(id)
      .all<{ id: string }>()).results.map((r) => r.id);
    batch.push(c.env.DB.prepare('DELETE FROM purchase_items WHERE purchase_id = ?').bind(id));
    // FIFO 批次：旧行批次删除（已消耗部分不追溯——卖出的成本快照留在 sale_items）
    for (const lid of oldLineIds) {
      batch.push(c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(lid));
    }
    const newLineIds: string[] = [];
    for (const [i, item] of items.entries()) {
      const price = priceMap.get(item.price_id);
      const qty = Number(item.quantity);
      const priceIn = Number(item.purchase_price);
      // 行序：客户端显式传 sort（批量直编跨单全局录入序）优先，缺省回退数组索引（批内扫描顺序）
      const lineSort = Number.isFinite(Number(item.sort)) && Number(item.sort) >= 0 ? Number(item.sort) : i;
      if (price) {
        const effective = Number.isFinite(priceIn) && priceIn > 0 ? priceIn : price.purchase_price;
        const amount2 = qty * effective;
        // 折合计数数量：记单时显式填 > 价格行规格 per > 缺省 quantity
        const countQty = Number(item.count_qty);
        const per = Number(price.per ?? 0);
        const effCount = Number.isFinite(countQty) && countQty > 0 ? countQty : (per > 0 ? Math.round(qty * per * 100) / 100 : qty);
        const newId = item.id ?? randomId();
        newLineIds.push(newId);
        batch.push(
          c.env.DB.prepare(
            'INSERT INTO purchase_items (id, purchase_id, item_id, unit, quantity, count_qty, purchase_price, amount, happened_at, note, expiry_date, created_by, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          ).bind(newId, id, price.item_id, price.unit, qty, effCount === qty ? null : effCount, effective, amount2,
            item.happened_at?.trim() || body?.happened_at?.trim() || '', item.note?.trim() ?? '', item.expiry_date?.trim() ?? '', c.get('user').id, lineSort),
        );
        // FIFO 批次：新行建批
        batch.push(
          c.env.DB.prepare(
            'INSERT INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at, expiry_date) VALUES (?, ?, ?, ?, ?, ?, ?)',
          ).bind(newId, price.item_id, price.unit, effective, qty, item.happened_at?.trim() || body?.happened_at?.trim() || '', item.expiry_date?.trim() || ''),
        );
        // 按新明细增加库存（进销单位换算：折合过则按计数单位累计）
        batch.push(stockDeltaFor(c.env.DB, { item_id: price.item_id, unit: price.unit, quantity: qty, count_qty: effCount === qty ? null : effCount, count_unit: price.count_unit, per }, 1));
      } else {
        // 快照直写：商品已删/价格停用——保留行并允许改数量/价格（按行内值写回，不建批不增库存）
        if (!item.item_id) continue;
        const effective = Number.isFinite(priceIn) && priceIn > 0 ? priceIn : 0;
        const newId = item.id ?? randomId();
        newLineIds.push(newId);
        batch.push(
          c.env.DB.prepare(
            'INSERT INTO purchase_items (id, purchase_id, item_id, unit, quantity, count_qty, purchase_price, amount, happened_at, note, expiry_date, created_by, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          ).bind(newId, id, item.item_id, item.unit || '', qty, Number(item.count_qty) > 0 ? Number(item.count_qty) : null, effective, qty * effective,
            item.happened_at?.trim() || body?.happened_at?.trim() || '', item.note?.trim() ?? '', item.expiry_date?.trim() ?? '', c.get('user').id, lineSort),
        );
      }
    }
    // 重建换 id 的行：记下要清附件引用的旧行 id（batch 后统一清：引用+零引用 R2+变更流）
    const keep = new Set(newLineIds);
    for (const lid of oldLineIds) {
      if (!keep.has(lid)) removedLineIds.push(lid);
    }
  } else {
    const tot = await c.env.DB.prepare('SELECT COALESCE(SUM(amount),0) AS total FROM purchase_items WHERE purchase_id = ?').bind(id).first<{ total: number }>();
    total = tot?.total ?? 0;
  }
  await c.env.DB.batch(batch);
  for (const lid of removedLineIds) {
    try { await deleteEntityAttachments(c.env, 'purchase_item', lid); } catch (_) {}
  }
  await recordChange(c.env.DB, { entity_type: 'purchase', entity_sync_id: id, payload: await buildPayload(c.env.DB, 'purchase', id), updated_by_username: c.get('user').username });
  await recordAudit(c.env.DB, {
    username: c.get('user').username, action: 'update', entity_type: 'purchase', entity_id: id,
    detail: `修改进货记录${body?.happened_at ? `：日期 ${body.happened_at.trim()}` : ''}${body?.items ? `（${body.items.length} 件商品）` : ''}`,
  });
  return c.json({ id, happened_at: body?.happened_at?.trim() ?? '', note: body?.note?.trim() ?? '', total: roundMoney(total, await getRoundingConfig(c.env.DB)) });
});

// DELETE /purchases/items/:id — 删除单条进货明细行（进货记录行级删除；回滚该行库存，重算单据日期）
purchasesRouter.delete('/items/:id', async (c) => {
  const id = c.req.param('id');
  const row = await c.env.DB.prepare(
    `SELECT pi.id, pi.purchase_id, pi.item_id, pi.unit, pi.quantity, pi.count_qty, i.count_unit
     FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.id = ?`,
  ).bind(id).first<{ id: string; purchase_id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
  if (!row) return c.json({ error: '明细行不存在' }, 404);
  const purchaseId = row.purchase_id;
  // 删的是该单最后一行商品 → 整条记录随之消失：先归档到回收站（可恢复）。
  // 归档成功 → 保留附件引用与文件（恢复后凭证完整）；归档失败/非最后一行 → 按原行为硬删附件。
  const remainBefore = await c.env.DB.prepare('SELECT COUNT(*) AS n FROM purchase_items WHERE purchase_id = ?')
    .bind(purchaseId).first<{ n: number }>();
  const lastLine = (remainBefore?.n ?? 0) <= 1;
  const trashId = lastLine
    ? await archiveVoidedOrder(c.env.DB, {
        entity_type: 'purchase', id: purchaseId,
        reason: '删除/作废', username: c.get('user').username,
      })
    : null;
  const batch: D1PreparedStatement[] = [
    stockDeltaFor(c.env.DB, { item_id: row.item_id, unit: row.unit, quantity: row.quantity, count_qty: row.count_qty, count_unit: row.count_unit }, -1), // 进货增加恢复
    c.env.DB.prepare('DELETE FROM purchase_items WHERE id = ?').bind(id),
    // FIFO 批次：删批次（该批剩余丢弃；已消耗的成本快照保留在 sale_items 不追溯）
    c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id),
  ];
  await c.env.DB.batch(batch);
  // 该行若有凭证附件（行级 purchase_item 引用），未归档时级联删除引用+R2（best-effort 不阻塞删除）
  if (!trashId) {
    try {
      await deleteEntityAttachments(c.env, 'purchase_item', id);
    } catch (_) {}
  }
  // 删的是该单最后一行商品 → 该批记录无商品，按用户语义（无单据概念）整体删除该条记录；
  // 无 head 表（已物理删除），只清行级附件引用，避免服务端残留"无明细"空壳
  const remain = await c.env.DB.prepare('SELECT COUNT(*) AS n FROM purchase_items WHERE purchase_id = ?').bind(purchaseId).first<{ n: number }>();
  if ((remain?.n ?? 0) === 0) {
    if (!trashId) {
      try {
        await deleteEntityAttachments(c.env, 'purchase', purchaseId);
      } catch (_) {}
    }
    await recordChange(c.env.DB, { entity_type: 'purchase', entity_sync_id: purchaseId, action: 'delete', payload: {}, updated_by_username: c.get('user').username });
    return c.json({ ok: true, order_deleted: true });
  }
  // 无 head 表：组装时 happened_at=明细行最大日期，无需再同步 head
  await recordChange(c.env.DB, { entity_type: 'purchase', entity_sync_id: purchaseId, payload: await buildPayload(c.env.DB, 'purchase', purchaseId), updated_by_username: c.get('user').username });
  return c.json({ ok: true });
});

// POST /purchases/fix-sort — 存量数据批次内顺序修复：按每单内行「创建序」重排 sort（0,1,2…）。
// 用途：旧版本保存时服务端用数组索引覆盖了客户端传入的 sort，导致进货历史批内顺序乱。
// 仅老板；客户端 fullSync 拉新 sort 即可生效。
purchasesRouter.post('/fix-sort', adminOnly(), async (c) => {
  const rows = await c.env.DB.prepare(
    `SELECT id, purchase_id, created_at FROM purchase_items ORDER BY purchase_id, created_at, id`,
  ).all<{ id: string; purchase_id: string; created_at: string }>();
  const byOrder = new Map<string, Array<{ id: string; created_at: string }>>();
  for (const r of rows.results) {
    const list = byOrder.get(r.purchase_id) ?? [];
    list.push({ id: r.id, created_at: r.created_at });
    byOrder.set(r.purchase_id, list);
  }
  const batch: D1PreparedStatement[] = [];
  let orders = 0;
  let lines = 0;
  for (const [oid, list] of byOrder.entries()) {
    list.sort((a, b) => (a.created_at < b.created_at ? -1 : a.created_at > b.created_at ? 1 : (a.id < b.id ? -1 : 1)));
    orders++;
    list.forEach((r, i) => {
      batch.push(c.env.DB.prepare('UPDATE purchase_items SET sort = ? WHERE id = ?').bind(i, r.id));
      lines++;
    });
  }
  if (batch.length > 0) {
    for (let i = 0; i < batch.length; i += 100) {
      await c.env.DB.batch(batch.slice(i, i + 100));
    }
    // 裸写 purchase_items.sort 不追加 sync_changes → 显式让快照失效（与 /sales/fix-sort 同口径）。
    await expireSnapshots(c.env.DB);
  }
  await recordAudit(c.env.DB, {
    username: c.get('user').username, action: 'fix', entity_type: 'purchase_item',
    detail: `修复进货批内顺序：${orders} 单 ${lines} 行（按创建序重排 sort）`,
  });
  return c.json({ ok: true, orders, lines });
});

// POST /purchases/fix-id — 存量数据批次 id 统一为时间戳格式（对齐 POST /sales/fix-id 语义）：
// 旧版服务端 randomId() 生成 32 位 hex 单 id（无时间戳），客户端按"订单 id 数字段"还原批次创建序
// 时提取失败 → hex 批次与 App 录入批次（p{毫秒}{随机}）混排乱序。按每单最早行 created_at 重写，
// 级联附件引用 + 变更流。仅老板；执行后客户端做一次全量同步最稳。
purchasesRouter.post('/fix-id', adminOnly(), async (c) => {
  const user = c.get('user');
  const rows = await c.env.DB.prepare(
    'SELECT purchase_id, MIN(created_at) AS first_ts FROM purchase_items GROUP BY purchase_id',
  ).all<{ purchase_id: string; first_ts: string | null }>();
  const targets = rows.results.filter((r) => r.purchase_id.length > 0 && !/^[sp]\d+$/.test(r.purchase_id));
  let orders = 0;
  for (const t of targets) {
    const ms = t.first_ts ? Date.parse(t.first_ts) : Date.now();
    if (!Number.isFinite(ms)) continue;
    const newId = orderIdWith('p');
    const refs = await c.env.DB.prepare(
      "SELECT id, file_key, md5 FROM attachment_refs WHERE entity = 'purchase' AND entity_id = ?",
    ).bind(t.purchase_id).all<{ id: string; file_key: string; md5: string | null }>();
    const batch: D1PreparedStatement[] = [
      c.env.DB.prepare('UPDATE purchase_items SET purchase_id = ? WHERE purchase_id = ?').bind(newId, t.purchase_id),
    ];
    for (const ref of refs.results) {
      const newRefId = `purchase:${newId}:${ref.file_key}`;
      batch.push(
        c.env.DB.prepare('UPDATE attachment_refs SET id = ?, entity_id = ? WHERE id = ?').bind(newRefId, newId, ref.id),
      );
      await recordChange(c.env.DB, {
        entity_type: 'attachment', entity_sync_id: newRefId, action: 'upsert',
        payload: {
          file_key: ref.file_key, file: ref.file_key.split('/').pop() ?? '',
          entity: 'purchase', id: newId, md5: ref.md5 ?? '',
        },
        updated_at: new Date().toISOString(), updated_by_username: user.username,
      });
    }
    await c.env.DB.batch(batch);
    await recordChange(c.env.DB, {
      entity_type: 'purchase', entity_sync_id: newId,
      payload: await buildPayload(c.env.DB, 'purchase', newId), updated_by_username: user.username,
    });
    orders++;
  }
  await recordAudit(c.env.DB, {
    username: user.username, action: 'fix', entity_type: 'purchase',
    detail: `修复进货批次 id：${orders} 单（hex → p{创建时间}{随机}，恢复批次创建序）`,
  });
  return c.json({ ok: true, orders });
});

// DELETE /purchases/:id — 删除进货记录（回滚库存 + 删全部商品行，仅老板）
purchasesRouter.delete('/:id', adminOnly(), async (c) => {
  const id = c.req.param('id');
  const oldItems = await c.env.DB.prepare(
    `SELECT pi.item_id, pi.unit, pi.quantity, pi.count_qty, i.count_unit
     FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.purchase_id = ?`).bind(id)
    .all<{ item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
  // 行级凭证附件 + FIFO 批次 id 都必须在删行前取：原来用子查询
  // `batch_id IN (SELECT id FROM purchase_items ...)` 排在 DELETE purchase_items 之后执行，
  // 子查询结果已空 → 批次永远删不掉，恢复/重算时凭空多出库存批次。
  const lineIds = (await c.env.DB.prepare('SELECT id FROM purchase_items WHERE purchase_id = ?')
    .bind(id).all<{ id: string }>()).results.map((r) => r.id);
  // 归档必须在删附件/删行之前：快照要含完整明细与附件引用，恢复时凭证才能一起回来。
  // 归档成功 → 保留附件引用与 R2 文件；归档失败 → 按原行为硬删附件。
  const trashId = await archiveVoidedOrder(c.env.DB, {
    entity_type: 'purchase', id,
    reason: c.req.query('reason')?.trim() || '删除/作废', username: c.get('user').username,
  });
  if (!trashId) {
    try {
      for (const lineId of lineIds) {
        await deleteEntityAttachments(c.env, 'purchase_item', lineId);
      }
    } catch (_) {}
  }
  const batch: D1PreparedStatement[] = oldItems.results
    .map((it) => stockDeltaFor(c.env.DB, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, -1)); // 进货加的减回
  batch.push(c.env.DB.prepare('DELETE FROM purchase_items WHERE purchase_id = ?').bind(id));
  for (const lineId of lineIds) {
    batch.push(c.env.DB.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(lineId));
  }
  await c.env.DB.batch(batch);
  await recordChange(c.env.DB, { entity_type: 'purchase', entity_sync_id: id, action: 'delete', payload: {}, updated_by_username: c.get('user').username });
  await recordAudit(c.env.DB, { username: c.get('user').username, action: 'delete', entity_type: 'purchase', entity_id: id, detail: `作废进货记录（${oldItems.results.length} 件商品${c.req.query('reason') ? `，原因：${c.req.query('reason')}` : ''}）` });
  // 删除进货单附带的凭证图片（单据级 + 全部明细行级，best-effort 不阻塞删除）。
  // 已归档到回收站 → 保留（恢复后凭证完整）；未归档的硬删除才清理。
  if (!trashId) {
    try {
      await deleteEntityAttachments(c.env, 'purchase', id);
    } catch (_) {}
  }
  return c.body(null, 204);
});