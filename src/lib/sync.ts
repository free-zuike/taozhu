/** 同步协议核心：变更流（append-only 日志，业务表即投影）+ LWW 冲突解决。
 *  - 变更流 sync_changes：id 自增即拉取游标；同一实体多次变更按行递增，pull 按游标增量下发。
 *  - 冲突 LWW（Last-Write-Wins）：updated_at 决胜，时间戳相同按 device_id 字典序，同设备=幂等重放。
 *  - payload 为实体完整快照（admin 视角，pull 时按角色打码敏感价）；push 时服务端应用到业务表。
 *  - 单据（sale/purchase）upsert/delete 复用与在线路由一致的库存联动（stockDelta 进 batch）。
 */
import { stockDelta, stockDeltaFor } from './stock';
import { randomId } from './password';
import { createStorage } from '../services/storage';
import { parseAttachmentKey, deleteEntityAttachments, deleteEntityAttachmentRefs } from './image-key';
import { recordChange, type SyncChangeInput } from './changes';
import { getRoundingConfig, roundMoney } from './money';
import { consumeFifoStatements, consumeLossStatements, releaseSaleUsesStatements } from './fifo';
import { localTodayISO } from './biz-date';
import { recordAudit } from '../routes/audit';
import type { Env } from '../types';

export const SYNC_ENTITIES = ['client', 'item', 'category', 'payment_account', 'price_group', 'sale', 'purchase', 'payment', 'attachment', 'sale_item', 'purchase_item', 'loss_record', 'stock_adjustment', 'stock_threshold'] as const;
export type SyncEntityType = (typeof SYNC_ENTITIES)[number];

// recordChange / SyncChangeInput 现定义于 ./changes 并由此重新导出（保持外部 import 路径不变）
export { recordChange, type SyncChangeInput };

/** 查询某实体的最新一条变更（LWW 比较与幂等判断用） */
export async function latestChange(
  db: D1Database,
  entityType: string,
  entitySyncId: string,
): Promise<{ id: number; action: string; updated_at: string; updated_by_device_id: string | null } | null> {
  return db.prepare(
    'SELECT id, action, updated_at, updated_by_device_id FROM sync_changes WHERE entity_type = ? AND entity_sync_id = ? ORDER BY id DESC LIMIT 1',
  ).bind(entityType, entitySyncId).first<{ id: number; action: string; updated_at: string; updated_by_device_id: string | null }>();
}

/** 当前变更流最大游标 */
export async function maxCursor(db: D1Database): Promise<number> {
  const row = await db.prepare('SELECT MAX(id) AS m FROM sync_changes').first<{ m: number | null }>();
  return row?.m ?? 0;
}

/** 构建实体当前完整快照（admin 视角；不存在返回 null） */
export async function buildPayload(db: D1Database, entityType: string, id: string): Promise<Record<string, unknown> | null> {
  switch (entityType) {
    case 'client': {
      const r = await db.prepare('SELECT * FROM clients WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      return {
        id: r.id, name: r.name, contact: r.contact ?? '', phone: r.phone ?? '', note: r.note ?? '',
        start_date: r.start_date ?? '', end_date: r.end_date ?? '', month_start_day: r.month_start_day ?? 1,
        round_stage: r.round_stage ?? 'none', round_unit: r.round_unit ?? 'yuan', round_carry: r.round_carry ?? null,
        category_id: r.category_id ?? '', price_group_id: r.price_group_id ?? '', deleted_at: r.deleted_at ?? null,
      };
    }
    case 'item': {
      const r = await db.prepare('SELECT * FROM items WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      const prices = await db.prepare('SELECT * FROM item_prices WHERE item_id = ? ORDER BY unit').bind(id).all();
      const groupPrices = await db.prepare('SELECT * FROM item_group_prices WHERE item_id = ? ORDER BY unit, group_id').bind(id).all();
      return {
        id: r.id, name: r.name, category: r.category ?? '', category_id: r.category_id ?? '',
        deleted_at: r.deleted_at ?? null, prices: prices.results, group_prices: groupPrices.results,
      };
    }
    case 'price_group': {
      const r = await db.prepare('SELECT * FROM price_groups WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      return { id: r.id, name: r.name, sort: r.sort ?? 0, deleted_at: r.deleted_at ?? null };
    }
    case 'category': {
      const r = await db.prepare('SELECT * FROM categories WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      return { id: r.id, type: r.type, name: r.name, parent_id: r.parent_id ?? null, sort: r.sort ?? 0 };
    }
    case 'payment_account': {
      const r = await db.prepare('SELECT * FROM payment_accounts WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      return { id: r.id, name: r.name, bank_name: r.bank_name ?? '', card_last_four: r.card_last_four ?? '', sort: r.sort ?? 0 };
    }
    case 'sale': {
      // 去单据化：head 表已物理删除，头字段由该批商品行聚合派生（契约不变）
      const rows = await db.prepare(
        `SELECT si.*, i.name AS item_name, i.category AS item_category
         FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.sale_id = ? ORDER BY si.sort, si.created_at`,
      ).bind(id).all<Record<string, unknown>>();
      if (rows.results.length === 0) return null;
      const clientId = `${rows.results[0].client_id ?? ''}`;
      const clientRow = await db.prepare('SELECT name FROM clients WHERE id = ?').bind(clientId).first<{ name: string }>();
      const happenedAt = rows.results.map((r) => `${r.happened_at ?? ''}`).reduce((a, b) => (a >= b ? a : b), '');
      const total = rows.results.reduce((s, r) => s + (Number(r.amount) || 0), 0);
      const money = await getRoundingConfig(db);
      const refs = await db.prepare(
        "SELECT entity, entity_id, file_key FROM attachment_refs WHERE (entity = 'sale' AND entity_id = ?) OR (entity = 'sale_item' AND entity_id IN (SELECT id FROM sale_items WHERE sale_id = ?))",
      ).bind(id, id).all<{ entity: string; entity_id: string; file_key: string }>();
      return {
        id, client_id: clientId, client_name: clientRow?.name ?? '',
        happened_at: happenedAt, note: `${rows.results[0].note ?? ''}`, total: roundMoney(total, money),
        items: rows.results,
        attachments: refs.results.map((x) => x.file_key),
      };
    }
    case 'purchase': {
      const rows = await db.prepare(
        `SELECT pi.*, i.name AS item_name, i.category AS item_category
         FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.purchase_id = ? ORDER BY pi.sort, pi.created_at`,
      ).bind(id).all<Record<string, unknown>>();
      if (rows.results.length === 0) return null;
      const happenedAt = rows.results.map((r) => `${r.happened_at ?? ''}`).reduce((a, b) => (a >= b ? a : b), '');
      const total = rows.results.reduce((s, r) => s + (Number(r.amount) || 0), 0);
      const money = await getRoundingConfig(db);
      const refs = await db.prepare(
        "SELECT entity, entity_id, file_key FROM attachment_refs WHERE (entity = 'purchase' AND entity_id = ?) OR (entity = 'purchase_item' AND entity_id IN (SELECT id FROM purchase_items WHERE purchase_id = ?))",
      ).bind(id, id).all<{ entity: string; entity_id: string; file_key: string }>();
      return {
        id, happened_at: happenedAt, note: `${rows.results[0].note ?? ''}`, total: roundMoney(total, money),
        items: rows.results,
        attachments: refs.results.map((x) => x.file_key),
      };
    }
    case 'sale_item': {
      const r = await db.prepare(
        `SELECT si.*, i.name AS item_name, i.category AS item_category
         FROM sale_items si JOIN items i ON i.id = si.item_id WHERE si.id = ?`,
      ).bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      const refs = await db.prepare(
        "SELECT entity, entity_id, file_key FROM attachment_refs WHERE entity = 'sale_item' AND entity_id = ?",
      ).bind(id).all<{ entity: string; entity_id: string; file_key: string }>();
      return {
        id: r.id, sale_id: r.sale_id, client_id: r.client_id ?? '', item_id: r.item_id,
        item_name: r.item_name, item_category: r.item_category ?? '', unit: r.unit ?? '',
        quantity: r.quantity ?? 0, count_qty: r.count_qty ?? null, sale_price: r.sale_price ?? 0, cost_price: r.cost_price ?? 0,
        amount: r.amount ?? 0, happened_at: r.happened_at ?? '', note: r.note ?? '', sort: Number(r.sort) || 0,
        attachments: refs.results.map((x) => x.file_key),
      };
    }
    case 'purchase_item': {
      const r = await db.prepare(
        `SELECT pi.*, i.name AS item_name, i.category AS item_category
         FROM purchase_items pi JOIN items i ON i.id = pi.item_id WHERE pi.id = ?`,
      ).bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      const refs = await db.prepare(
        "SELECT entity, entity_id, file_key FROM attachment_refs WHERE entity = 'purchase_item' AND entity_id = ?",
      ).bind(id).all<{ entity: string; entity_id: string; file_key: string }>();
      return {
        id: r.id, purchase_id: r.purchase_id, item_id: r.item_id,
        item_name: r.item_name, item_category: r.item_category ?? '', unit: r.unit ?? '',
        quantity: r.quantity ?? 0, count_qty: r.count_qty ?? null, purchase_price: r.purchase_price ?? 0,
        amount: r.amount ?? 0, happened_at: r.happened_at ?? '', note: r.note ?? '', sort: Number(r.sort) || 0,
        attachments: refs.results.map((x) => x.file_key),
      };
    }
    case 'payment': {
      const r = await db.prepare('SELECT * FROM payments WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      const refs = await db.prepare(
        "SELECT entity, entity_id, file_key FROM attachment_refs WHERE entity = 'payment' AND entity_id = ?",
      ).bind(id).all<{ entity: string; entity_id: string; file_key: string }>();
      return {
        id: r.id, client_id: r.client_id, happened_at: r.happened_at,
        amount: r.amount, waived: r.waived ?? 0, method: r.method ?? '', note: r.note ?? '',
        attachments: refs.results.map((x) => x.file_key),
      };
    }
    case 'loss_record': {
      const r = await db.prepare('SELECT * FROM loss_records WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      return {
        id: r.id, item_id: r.item_id, unit: r.unit,
        qty: r.qty, price: r.price, amount: r.amount, happened_at: r.happened_at,
        note: r.note ?? '', created_by: r.created_by ?? null, created_at: r.created_at ?? '',
      };
    }
    case 'stock_adjustment': {
      const r = await db.prepare('SELECT * FROM stock_adjustments WHERE id = ?').bind(id).first<Record<string, unknown>>();
      if (!r) return null;
      return {
        id: r.id, adjust_id: r.adjust_id, item_id: r.item_id, unit: r.unit,
        qty: r.qty, price: r.price, amount: r.amount, happened_at: r.happened_at,
        note: r.note ?? '', created_by: r.created_by ?? null, created_at: r.created_at ?? '',
      };
    }
    default:
      return null;
  }
}

/** staff 拉取时对敏感价打码（item 进价、单据进价快照——与在线 GET 打码口径一致） */
export function maskPayload(entityType: string, payload: unknown): unknown {
  if (entityType === 'item') {
    const p = payload as { prices?: Array<Record<string, unknown>> };
    if (!Array.isArray(p.prices)) return payload;
    return { ...p, prices: p.prices.map((x) => ({ ...x, purchase_price: 0 })) };
  }
  if (entityType === 'sale_item') {
    const p = payload as Record<string, unknown>;
    return { ...p, cost_price: 0 };
  }
  if (entityType === 'purchase_item') {
    const p = payload as Record<string, unknown>;
    return { ...p, purchase_price: 0 };
  }
  if (entityType === 'loss_record') {
    const p = payload as Record<string, unknown>;
    return { ...p, price: 0, amount: 0 };
  }
  if (entityType === 'stock_adjustment') {
    const p = payload as Record<string, unknown>;
    return { ...p, price: 0, amount: 0 };
  }
  if (entityType === 'sale' || entityType === 'purchase') {
    const p = payload as { items?: Array<Record<string, unknown>> };
    if (!Array.isArray(p.items)) return payload;
    const costKey = entityType === 'sale' ? 'cost_price' : 'purchase_price';
    return { ...p, items: p.items.map((x) => ({ ...x, [costKey]: 0 })) };
  }
  return payload;
}

// ---------------------------------------------------------------------------
// push 应用到业务表（业务表 = 投影）。与在线路由一致的校验与库存联动。
// ---------------------------------------------------------------------------

async function applySaleUpsert(db: D1Database, env: Env, id: string, p: Record<string, any>): Promise<void> {
  // 明细行缺失/为空（客户端异常 payload）→ 拒绝应用，保留服务器已有明细——防全量覆盖后丢数据
  const items = p.items as Record<string, any>[] | undefined;
  if (!Array.isArray(items) || items.length === 0) {
    throw new Error('出货单明细缺失（items 为空），保留服务器原明细');
  }
  // 去单据化：无 sales 头表（已物理删除），行即主记录，头字段由行聚合派生
  // 已有旧明细：回滚其库存（出货扣减恢复）+ 释放批次占用，再整体替换
  const old = await db.prepare(
    `SELECT si.id, si.item_id, si.unit, si.quantity, si.count_qty, i.count_unit
     FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.sale_id = ?`).bind(id)
    .all<{ id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
  const batch: D1PreparedStatement[] = [];
  const relAll: D1PreparedStatement[] = [];
  for (const o of old.results) {
    if (Number(o.quantity) < 0) {
      // 退货行没有批次占用，但它的恢复批次必须先物理删除——否则下面 consume 的 SELECT
      // 仍会看到这个即将删除的批次，把新出货行挂到幽灵批次上（退货改回出货时成本/库存错乱）
      relAll.push(db.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(o.id));
      continue;
    }
    relAll.push(...(await releaseSaleUsesStatements(db, o.id)));
  }
  // 释放批次先落库：下面 FIFO 消耗的 SELECT 才能看到恢复后的 remaining / 退货批已删除
  if (relAll.length > 0) await db.batch(relAll);
  batch.push(...old.results.map((it) => stockDeltaFor(db, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, 1)));
  batch.push(db.prepare('DELETE FROM sale_items WHERE sale_id = ?').bind(id));
  const newLineIds = new Set<string>();
  for (const it of ((p.items as Record<string, any>[]) ?? [])) {
    const qty = Number(it.quantity) || 0;
    const itemId = String(it.item_id ?? '').trim();
    // 行级校验：数量为 0 或 item_id 为空（客户端坏行/脏数据）→ 跳过不插入；
    // 负数量=退货（库存加回、金额为负）
    if (qty === 0 || itemId === '') continue;
    const amount = Number(it.amount) || qty * (Number(it.sale_price) || 0);
    const clientId = String(it.client_id ?? p.client_id ?? '');
    const countQty = Number(it.count_qty);
    const effCount = Number.isFinite(countQty) && countQty !== 0 ? countQty : qty;
    const saleItemId = it.id ?? randomId();
    newLineIds.add(saleItemId);
    const manual = it.cost_manual === true && Number(it.cost_price) > 0;
    const archivePrice = (await db.prepare(
      'SELECT purchase_price FROM item_prices WHERE item_id = ? AND unit = ? AND active = 1 ORDER BY created_at DESC LIMIT 1',
    ).bind(itemId, it.unit ?? '').first<{ purchase_price: number }>())?.purchase_price ?? 0;
    let costPrice: number;
    if (qty < 0) {
      // 退货：不消耗批次；按退货成本恢复一个批次（手动进价优先，否则档案进价）
      costPrice = manual ? Number(it.cost_price) : (Number(it.cost_price) > 0 ? Number(it.cost_price) : archivePrice);
      batch.push(db.prepare(
        'INSERT INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at) VALUES (?, ?, ?, ?, ?, ?)',
      ).bind(saleItemId, itemId, it.unit ?? '', costPrice, -qty, it.happened_at || p.happened_at || ''));
    } else {
      // FIFO 批次消耗（无论成本如何都消耗，保证批次与库存一致）；不足部分按档案进价兜底
      const { result: fifo, stmts: fifoStmts } = await consumeFifoStatements(db, itemId, it.unit ?? '', qty, saleItemId);
      costPrice = manual
        ? Number(it.cost_price)
        : (fifo.leftover > 0 ? (fifo.cost + fifo.leftover * archivePrice) / qty : fifo.cost / qty);
      batch.push(...fifoStmts);
    }
    batch.push(db.prepare(
      'INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, count_qty, sale_price, cost_price, amount, happened_at, note, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    ).bind(saleItemId, id, clientId, itemId, it.unit ?? '', qty, effCount === qty ? null : effCount,
      Number(it.sale_price) || 0, costPrice, amount,
      it.happened_at || p.happened_at || null, it.note ?? '', Number(it.sort) || 0));
    batch.push(stockDeltaFor(db, { item_id: itemId, unit: it.unit ?? '', quantity: qty, count_qty: effCount === qty ? null : effCount, count_unit: it.count_unit ?? null }, -1));
  }
  await db.batch(batch);
  // 整单聚合 upsert 换掉/移除的旧行：行级附件引用必须一并清理（引用驱动：行没了引用即删）。
  // 此前只删旧行不清理 sale_item 引用 → 服务器 attachment_refs 残留悬空引用：
  // 服务端计数虚高、in-use 反复下发，客户端僵尸清理又删掉 → 同步面板"本地 N / 服务器 N+2"
  // 永远对不上，且文件仍被有效引用占着 → 孤儿扫描也清不掉。
  for (const o of old.results) {
    if (newLineIds.has(o.id)) continue;
    try { await deleteEntityAttachments(env, 'sale_item', o.id); } catch (_) {}
  }
}

async function applyPurchaseUpsert(db: D1Database, env: Env, id: string, p: Record<string, any>): Promise<void> {
  // 明细行缺失/为空（客户端异常 payload）→ 拒绝应用，保留服务器已有明细——防全量覆盖后丢数据
  const items = p.items as Record<string, any>[] | undefined;
  if (!Array.isArray(items) || items.length === 0) {
    throw new Error('进货单明细缺失（items 为空），保留服务器原明细');
  }
  // 去单据化：无 purchases 头表（已物理删除），行即主记录，头字段由行聚合派生
  const old = await db.prepare(
    `SELECT pi.id, pi.item_id, pi.unit, pi.quantity, pi.count_qty, i.count_unit
     FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.purchase_id = ?`).bind(id)
    .all<{ id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
  const batch: D1PreparedStatement[] = old.results.map((it) => stockDeltaFor(db, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, -1));
  batch.push(db.prepare('DELETE FROM purchase_items WHERE purchase_id = ?').bind(id));
  const newLineIds = new Set<string>();
  for (const it of ((p.items as Record<string, any>[]) ?? [])) {
    const qty = Number(it.quantity) || 0;
    const itemId = String(it.item_id ?? '').trim();
    // 行级校验：数量 ≤0 或 item_id 为空（客户端坏行/脏数据）→ 跳过不插入，防 JOIN items 失败产出"无明细/未分类/价0"脏行
    if (qty <= 0 || itemId === '') continue;
    const amount = Number(it.amount) || qty * (Number(it.purchase_price) || 0);
    const countQty = Number(it.count_qty);
    const effCount = Number.isFinite(countQty) && countQty > 0 ? countQty : qty;
    const lineId = it.id ?? randomId();
    newLineIds.add(lineId);
    batch.push(db.prepare(
      'INSERT INTO purchase_items (id, purchase_id, item_id, unit, quantity, count_qty, purchase_price, amount, happened_at, note, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    ).bind(lineId, id, itemId, it.unit ?? '', qty, effCount === qty ? null : effCount,
      Number(it.purchase_price) || 0, amount,
      it.happened_at || p.happened_at || null, it.note ?? '', Number(it.sort) || 0));
    batch.push(stockDeltaFor(db, { item_id: itemId, unit: it.unit ?? '', quantity: qty, count_qty: effCount === qty ? null : effCount, count_unit: it.count_unit ?? null }, 1));
  }
  await db.batch(batch);
  // 同 applySaleUpsert：整单聚合 upsert 换掉/移除的旧行，行级附件引用一并清理（防服务器残留悬空引用）
  for (const o of old.results) {
    if (newLineIds.has(o.id)) continue;
    try { await deleteEntityAttachments(env, 'purchase_item', o.id); } catch (_) {}
  }
}

/** 单据级实体 upsert 后：附件引用差集对齐（引用差集驱动——payload.attachments 为期望引用全集）：
 *  将 attachment_refs 中属于该单据（含明细行）但不在 payload.attachments 的引用删除；
 *  删除后若某 file_key 无任何引用（其他单据也不再用）→ 物理删除 R2 文件（GC）。
 *  新增引用在 POST /attachments 上传时已写入 refs，此处只做"删除侧"收敛。
 *  删除按引用行主键（entity:entity_id:file_key）精确删本实体范围——共用文件的其他实体引用不受影响。 */
async function syncAttachRefsAfterUpsert(
  env: Env,
  entityType: 'sale' | 'purchase' | 'payment',
  id: string,
  wantKeys: Set<string>,
): Promise<void> {
  const db = env.DB;
  let refs: Array<{ id: string; file_key: string }>;
  if (entityType === 'sale') {
    refs = (await db.prepare(
      `SELECT r.id, r.file_key FROM attachment_refs r
       WHERE (r.entity = 'sale' AND r.entity_id = ?)
          OR (r.entity = 'sale_item' AND r.entity_id IN (SELECT id FROM sale_items WHERE sale_id = ?))`,
    ).bind(id, id).all<{ id: string; file_key: string }>()).results;
  } else if (entityType === 'purchase') {
    refs = (await db.prepare(
      `SELECT r.id, r.file_key FROM attachment_refs r
       WHERE (r.entity = 'purchase' AND r.entity_id = ?)
          OR (r.entity = 'purchase_item' AND r.entity_id IN (SELECT id FROM purchase_items WHERE purchase_id = ?))`,
    ).bind(id, id).all<{ id: string; file_key: string }>()).results;
  } else {
    refs = (await db.prepare(
      "SELECT id, file_key FROM attachment_refs WHERE entity = 'payment' AND entity_id = ?",
    ).bind(id).all<{ id: string; file_key: string }>()).results;
  }
  if (refs.length === 0) return;
  const remove = refs.filter((r) => !wantKeys.has(r.file_key));
  if (remove.length === 0) return;
  const store = createStorage(env);
  for (const r of remove) {
    // 只删本实体引用行（主键精确删），共用文件的其他实体引用保留
    await db.prepare('DELETE FROM attachment_refs WHERE id = ?').bind(r.id).run();
    // 引用变化入变更流（对齐参考架构：附件删除=delete 变更，其他端 pull 到后删本地引用+副本）
    try {
      const parts = String(r.id).split(':');
      await recordChange(db, {
        entity_type: 'attachment',
        entity_sync_id: r.file_key,
        action: 'delete',
        payload: { file_key: r.file_key, file: r.file_key.split('/').pop() ?? '', entity: parts[0] ?? entityType, id: parts[1] ?? id },
        updated_at: new Date().toISOString(),
      });
    } catch (_) {}
    // 删除后该文件是否零引用 → 才物理删 R2（删除以引用差集驱动）
    const cnt = await db.prepare('SELECT COUNT(*) AS n FROM attachment_refs WHERE file_key = ?').bind(r.file_key).first<{ n: number }>();
    if ((cnt?.n ?? 0) === 0) {
      try { await store.delete(r.file_key); } catch (_) {}
    }
  }
}

/** 把一条变更应用到业务表；返回是否成功（校验/异常失败 → rejected） */
export async function applyChange(
  db: D1Database,
  env: Env,
  ch: { entity_type: string; entity_sync_id: string; action: string; payload: unknown },
  username?: string, // 同步发起者（push 认证用户）——审计"谁干的"用实际登录人，而非 payload.deep 空值
  /** keepAttachments=true：单据级删除已先落回收站快照（作废/软删），附件引用与 R2 文件必须保留，
   *  恢复时凭证才能一起回来；未归档的硬删除（行级删除、归档失败）仍按原行为清附件。 */
  opts?: { keepAttachments?: boolean },
): Promise<{ ok: boolean; error?: string }> {
  const { entity_type, entity_sync_id: id, action } = ch;
  const p = (ch.payload ?? {}) as Record<string, any>;
  try {
    switch (entity_type) {
      case 'client':
        if (action === 'delete') {
          // 店铺软删（与 DELETE /clients/:id 一致）。此前直接 break=空操作 → App 删除推送后
          // 服务端未删 → pull 拉回旧值（用户"删除会恢复"根因，价格组/商品同样存在）
          await db.prepare('UPDATE clients SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL')
            .bind(new Date().toISOString(), id).run();
          break;
        }
        await db.prepare(
          `INSERT INTO clients (id, name, contact, phone, note, start_date, end_date, month_start_day, round_stage, round_unit, round_carry, category_id, price_group_id, deleted_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
           ON CONFLICT(id) DO UPDATE SET name = excluded.name, contact = excluded.contact, phone = excluded.phone,
             note = excluded.note, start_date = excluded.start_date, end_date = excluded.end_date,
             month_start_day = excluded.month_start_day, round_stage = excluded.round_stage, round_unit = excluded.round_unit,
             round_carry = CASE WHEN excluded.round_carry IS NOT NULL THEN excluded.round_carry ELSE round_carry END,
             category_id = excluded.category_id, price_group_id = excluded.price_group_id, deleted_at = excluded.deleted_at`,
        ).bind(id, p.name ?? '', p.contact ?? '', p.phone ?? '', p.note ?? '',
          p.start_date ?? null, p.end_date ?? null, Number(p.month_start_day) || 1,
          p.round_stage ?? 'none', p.round_unit ?? 'yuan',
          p.round_carry !== undefined && p.round_carry !== null ? Number(p.round_carry) : null,
          p.category_id ?? null, p.price_group_id ?? null, p.deleted_at ?? null).run();
        break;
      case 'item': {
        if (action === 'delete') {
          // 商品软删（与 DELETE /items/:id 一致）：停用价格行，保留行被引用不误删
          await db.prepare('UPDATE items SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL')
            .bind(new Date().toISOString(), id).run();
          await db.prepare('UPDATE item_prices SET active = 0 WHERE item_id = ?').bind(id).run();
          break;
        }
        await db.prepare(
          `INSERT INTO items (id, name, category, category_id, deleted_at) VALUES (?, ?, ?, ?, ?)
           ON CONFLICT(id) DO UPDATE SET name = excluded.name, category = excluded.category,
             category_id = excluded.category_id, deleted_at = excluded.deleted_at
           WHERE items.name IS NOT excluded.name OR items.category IS NOT excluded.category
             OR items.category_id IS NOT excluded.category_id OR items.deleted_at IS NOT excluded.deleted_at`,
        ).bind(id, p.name ?? '', p.category ?? '', p.category_id ?? null, p.deleted_at ?? null).run();
        // 整体替换价格组合：仅停用 payload 中**不再 active** 的旧行（条件写，避免每次推送改写全表价格行 → 写入放大）。
        // 保留原 id 防单据引用断裂；值未变的价格行不再被反复 UPDATE。
        const prices = ((p.prices as Record<string, any>[]) ?? []);
        const activeIds = prices.filter((pr) => String(pr?.id ?? '') && Number(pr.active) === 1).map((pr) => String(pr.id));
        if (activeIds.length === 0) {
          await db.prepare('UPDATE item_prices SET active = 0 WHERE item_id = ? AND active = 1').bind(id).run();
        } else {
          const ph = activeIds.map(() => '?').join(',');
          await db.prepare(`UPDATE item_prices SET active = 0 WHERE item_id = ? AND active = 1 AND id NOT IN (${ph})`).bind(id, ...activeIds).run();
        }
        for (const price of prices) {
          const pid = String(price?.id ?? '');
          if (!pid || Number(price.active) !== 1) continue;
          await db.prepare(
            `INSERT INTO item_prices (id, item_id, unit, purchase_price, sale_price, active) VALUES (?, ?, ?, ?, ?, 1)
             ON CONFLICT(id) DO UPDATE SET item_id = excluded.item_id, unit = excluded.unit,
               purchase_price = excluded.purchase_price, sale_price = excluded.sale_price, active = 1
             WHERE item_prices.active IS NOT 1 OR item_prices.unit IS NOT excluded.unit
               OR item_prices.purchase_price IS NOT excluded.purchase_price
               OR item_prices.sale_price IS NOT excluded.sale_price`,
          ).bind(pid, id, price.unit ?? '', Number(price.purchase_price) || 0, Number(price.sale_price) || 0).run();
        }
        // v0.17.368.0 价格组售价：仅删除 payload 中**不再存在**的行（条件写，避免每次推送删全表 → 写入放大）
        const groupPrices = ((p.group_prices as Record<string, any>[]) ?? []);
        const gpIds = groupPrices.filter((g) => String(g?.id ?? '')).map((g) => String(g.id));
        if (gpIds.length === 0) {
          await db.prepare('DELETE FROM item_group_prices WHERE item_id = ?').bind(id).run();
        } else {
          const gph = gpIds.map(() => '?').join(',');
          await db.prepare(`DELETE FROM item_group_prices WHERE item_id = ? AND id NOT IN (${gph})`).bind(id, ...gpIds).run();
        }
        for (const gp of groupPrices) {
          const gid = String(gp?.id ?? '');
          if (!gid) continue;
          await db.prepare(
            `INSERT INTO item_group_prices (id, item_id, unit, group_id, sale_price) VALUES (?, ?, ?, ?, ?)
             ON CONFLICT(id) DO UPDATE SET item_id = excluded.item_id, unit = excluded.unit,
               group_id = excluded.group_id, sale_price = excluded.sale_price
             WHERE item_group_prices.unit IS NOT excluded.unit OR item_group_prices.group_id IS NOT excluded.group_id
               OR item_group_prices.sale_price IS NOT excluded.sale_price`,
          ).bind(gid, id, gp.unit ?? '', gp.group_id ?? '', Number(gp.sale_price) || 0).run();
        }
        break;
      }
      case 'price_group':
        if (action === 'delete') {
          // 价格组软删（与 DELETE /price-groups/:id 一致）：deleted_at 置当前时间 + 店铺引用清空。
          // 此前直接 break=空操作 → App 删除推送后服务端未删 → pull 拉回（用户"价格组删了又恢复"实测根因）
          const deletedAt = new Date().toISOString();
          await db.prepare('UPDATE price_groups SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL')
            .bind(deletedAt, id).run();
          await db.prepare('UPDATE clients SET price_group_id = NULL WHERE price_group_id = ?').bind(id).run();
          break;
        }
        await db.prepare(
          `INSERT INTO price_groups (id, name, sort, deleted_at) VALUES (?, ?, ?, ?)
           ON CONFLICT(id) DO UPDATE SET name = excluded.name, sort = excluded.sort, deleted_at = excluded.deleted_at`,
        ).bind(id, p.name ?? '', Number(p.sort) || 0, p.deleted_at ?? null).run();
        break;
      case 'category':
        if (action === 'delete') {
          await db.prepare('UPDATE clients SET category_id = NULL WHERE category_id = ?').bind(id).run();
          await db.prepare("UPDATE items SET category_id = NULL, category = '' WHERE category_id = ?").bind(id).run();
          await db.prepare('DELETE FROM categories WHERE id = ?').bind(id).run();
        } else {
          await db.prepare(
            `INSERT INTO categories (id, type, name, parent_id, sort) VALUES (?, ?, ?, ?, ?)
             ON CONFLICT(id) DO UPDATE SET type = excluded.type, name = excluded.name,
               parent_id = excluded.parent_id, sort = excluded.sort`,
          ).bind(id, p.type ?? 'item', p.name ?? '', p.parent_id ?? null, Number(p.sort) || 0).run();
        }
        break;
      case 'payment_account':
        if (action === 'delete') {
          await db.prepare('DELETE FROM payment_accounts WHERE id = ?').bind(id).run();
        } else {
          await db.prepare(
            `INSERT INTO payment_accounts (id, name, bank_name, card_last_four, sort) VALUES (?, ?, ?, ?, ?)
             ON CONFLICT(id) DO UPDATE SET name = excluded.name, bank_name = excluded.bank_name,
               card_last_four = excluded.card_last_four, sort = excluded.sort`,
          ).bind(id, p.name ?? '', p.bank_name ?? '', p.card_last_four ?? '', Number(p.sort) || 0).run();
        }
        break;
      case 'loss_record': {
        // 报损（库存损耗）：本地优先推送路径。与 POST /stocks/loss 同口径——
        // 从 FIFO 最早批次扣减 remaining，金额=损量×批次进价（加权），单独记流水。
        if (action === 'delete') return { ok: false, error: '报损记录不支持删除（请用盘点调整反向修正）' };
        const itemId = String(p.item_id ?? '').trim();
        const unit = String(p.unit ?? '').trim();
        const qty = Number(p.qty);
        if (!itemId || !unit || !Number.isFinite(qty) || qty <= 0) {
          return { ok: false, error: '报损需商品/单位/数量（>0）' };
        }
        // 幂等：同 id 已应用（推送重试）→ 直接成功，不再二次扣批次
        if (await db.prepare('SELECT 1 FROM loss_records WHERE id = ?').bind(id).first()) return { ok: true };
        const happenedAt = String(p.happened_at ?? '').trim() || localTodayISO();
        const note = String(p.note ?? '');
        const loss = await consumeLossStatements(db, itemId, unit, qty);
        if (loss.leftover > 0) {
          return { ok: false, error: `损耗数量超过当前库存（还差 ${Math.round(loss.leftover * 100) / 100}${unit}）` };
        }
        await db.batch([
          ...loss.stmts,
          db.prepare(
            'INSERT INTO loss_records (id, item_id, unit, qty, price, amount, happened_at, note, created_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          ).bind(id, itemId, unit, qty, loss.amount / qty, loss.amount, happenedAt, note, p.created_by ?? null),
        ]);
        try {
          await recordAudit(db, {
            username: username ?? String(p.created_by ?? 'sync'), action: 'loss', entity_type: 'stocks',
            detail: `报损（同步）：${itemId} ${unit} ${qty}，金额 ¥${Math.round(loss.amount * 100) / 100}${note ? `（${note}）` : ''}`,
          });
        } catch (_) {}
        return { ok: true };
      }
      case 'stock_adjustment': {
        // 盘点调整（本地优先推送路径）：客户端按本地账面算出**有符号差异** qty（盘盈+/盘亏-）
        // 并给出 price/amount 估值；服务端按批次账重算权威金额（盘亏从最早批次扣、盘盈按档案进价建批）。
        if (action === 'delete') return { ok: false, error: '盘点调整不支持删除' };
        if (await db.prepare('SELECT 1 FROM stock_adjustments WHERE id = ?').bind(id).first()) return { ok: true }; // 幂等
        const itemId = String(p.item_id ?? '').trim();
        const unit = String(p.unit ?? '').trim();
        const qty = Number(p.qty); // 有符号差异
        const adjustId = String(p.adjust_id ?? '').trim();
        if (!itemId || !unit || !adjustId || !Number.isFinite(qty) || qty === 0) {
          return { ok: false, error: '盘点行需商品/单位/调整量（非 0）/盘点单号' };
        }
        const happenedAt = String(p.happened_at ?? '').trim() || localTodayISO();
        const note = String(p.note ?? '');
        let price = Number(p.price) || 0;
        let amount = 0;
        const stmts: D1PreparedStatement[] = [];
        if (qty > 0) {
          // 盘盈：建新批次（客户端带价优先，缺失按档案进价；与 POST /stocks/adjust 同口径）
          if (!(price > 0)) {
            price = (await db.prepare(
              'SELECT purchase_price FROM item_prices WHERE item_id = ? AND unit = ? AND active = 1 ORDER BY created_at DESC LIMIT 1',
            ).bind(itemId, unit).first<{ purchase_price: number }>())?.purchase_price ?? 0;
          }
          amount = Math.round(qty * price * 100) / 100;
          stmts.push(db.prepare(
            'INSERT INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at) VALUES (?, ?, ?, ?, ?, ?)',
          ).bind(id, itemId, unit, price, qty, happenedAt));
        } else {
          // 盘亏：从最早批次扣减（与报损同口径）；不足则整条拒绝，不回退半截库存
          const loss = await consumeLossStatements(db, itemId, unit, -qty);
          if (loss.leftover > 0) {
            return { ok: false, error: `「${itemId}（${unit}）」盘亏超过账面库存（还差 ${Math.round(loss.leftover * 100) / 100}${unit}）` };
          }
          amount = Math.round(loss.amount * 100) / 100;
          price = Math.round((loss.amount / (-qty)) * 100) / 100;
          stmts.push(...loss.stmts);
        }
        await db.batch([
          ...stmts,
          db.prepare(
            'INSERT INTO stock_adjustments (id, adjust_id, item_id, unit, qty, price, amount, happened_at, note, created_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          ).bind(id, adjustId, itemId, unit, qty, price, amount, happenedAt, note, p.created_by ?? null),
        ]);
        return { ok: true };
      }
      case 'stock_threshold': {
        // 安全库存阈值（stocks.min_stock）：按 商品+单位 定位 stocks 行，不存在则建行。
        // 实体 id 用 item_id::unit 的稳定键（客户端可离线生成，不依赖服务端 stock 行 id）。
        if (action === 'delete') return { ok: false, error: '库存阈值不支持删除' };
        const itemId = String(p.item_id ?? '').trim();
        const unit = String(p.unit ?? '').trim();
        const minStock = Number(p.min_stock);
        if (!itemId || !unit || !Number.isFinite(minStock) || minStock < 0) {
          return { ok: false, error: '阈值需商品/单位/非负数值' };
        }
        const val = Math.round(minStock * 100) / 100;
        const cur = await db.prepare('SELECT id FROM stocks WHERE item_id = ? AND unit = ?')
          .bind(itemId, unit).first<{ id: string }>();
        if (cur) {
          await db.prepare('UPDATE stocks SET min_stock = ? WHERE id = ?').bind(val, cur.id).run();
        } else {
          await db.prepare('INSERT INTO stocks (id, item_id, unit, quantity, min_stock) VALUES (?, ?, ?, 0, ?)')
            .bind(randomId(), itemId, unit, val).run();
        }
        return { ok: true };
      }
      case 'sale_item': {
        // 行级出货记录（去单据化）：upsert 单行商品；delete 删行并级联清单据（防空壳）
        if (action === 'delete') {
          const row = await db.prepare(
            `SELECT si.sale_id, si.item_id, si.unit, si.quantity, si.count_qty, i.count_unit
             FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.id = ?`,
          ).bind(id).first<{ sale_id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
          if (row) {
            const isReturn = Number(row.quantity) < 0;
            const stmts: D1PreparedStatement[] = [];
            // 退货行没有批次占用（反而建了恢复批）：跳过 release，删行同时删该退货批次；
            // stockDeltaFor(...,1) 对负数量 → 负增量（撤销退货加回的库存）
            if (!isReturn) stmts.push(...(await releaseSaleUsesStatements(db, id)));
            stmts.push(stockDeltaFor(db, { item_id: row.item_id, unit: row.unit, quantity: row.quantity, count_qty: row.count_qty, count_unit: row.count_unit }, 1));
            stmts.push(db.prepare('DELETE FROM sale_items WHERE id = ?').bind(id));
            if (isReturn) stmts.push(db.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id));
            await db.batch(stmts);
            const remain = await db.prepare('SELECT COUNT(*) AS n FROM sale_items WHERE sale_id = ?').bind(row.sale_id).first<{ n: number }>();
            if ((remain?.n ?? 0) === 0) {
              // 无 head 表（已物理删除）：批内无行即无记录，无需级联删头
            }
          }
          // 行级删除：该行凭证附件（sale_item 引用）一并清（R2 + 引用表）
          try { await deleteEntityAttachments(env, 'sale_item', id); } catch (_) {}
          break;
        }
        // upsert：行自包含（店铺从 payload 带出，不再依赖单据头）
        const qty = Number(p.quantity) || 0;
        const itemId = String(p.item_id ?? '').trim();
        // 负数量=退货（客户退回商品；可补录前几天）：库存加回、欠款减少、金额为负
        if (qty === 0 || itemId === '') return { ok: false, error: '出货商品缺数量或商品' };
        const saleId = String(p.sale_id ?? '');
        const amount = Number(p.amount) || qty * (Number(p.sale_price) || 0);
        const countQty = Number(p.count_qty);
        const effCount = Number.isFinite(countQty) && countQty !== 0 ? countQty : qty;
        const isReturn = qty < 0;
        // 库存联动：出货扣减（行级 upsert——App 主同步路径；旧行存在=修改，先恢复旧卖出量再按新扣）
        const oldRow = await db.prepare(
          `SELECT si.item_id, si.unit, si.quantity, si.count_qty, i.count_unit
           FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.id = ?`,
        ).bind(id).first<{ item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
        const isNew = oldRow == null;
        // FIFO（行级=主写入路径）：先释放旧行的批次占用并落库（consume 的 SELECT 才能看到恢复后的
        // remaining），再按新数量/单位重新消耗。此前该分支只改库存汇总、不动批次账 →
        // App 出货不消耗批次，服务端 FIFO/库存金额对 App 单据失真。
        const unit = String(p.unit ?? '');
        try {
          const rel = await releaseSaleUsesStatements(db, id);
          if (rel.length > 0) await db.batch(rel);
        } catch (_) {}
        let fifoStmts: D1PreparedStatement[] = [];
        // 行内进价快照：退货缺价时按档案进价（批次价与行成本保持一致，否则毛利虚高）
        let rowCost = Number(p.cost_price) || 0;
        try {
          if (isReturn) {
            // 退货：不消耗批次；按退货成本恢复一个批次（手动进价优先，否则档案进价）。
            // 同 id 先删后插：编辑退货行不会残留旧批次。
            if (!(rowCost > 0)) {
              rowCost = (await db.prepare(
                'SELECT purchase_price FROM item_prices WHERE item_id = ? AND unit = ? AND active = 1 ORDER BY created_at DESC LIMIT 1',
              ).bind(itemId, unit).first<{ purchase_price: number }>())?.purchase_price ?? 0;
            }
            const happenedAt = String(p.happened_at ?? '') || new Date().toISOString().slice(0, 10);
            fifoStmts.push(db.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id));
            fifoStmts.push(db.prepare(
              'INSERT INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at) VALUES (?, ?, ?, ?, ?, ?)',
            ).bind(id, itemId, unit, rowCost, -qty, happenedAt));
          } else {
            // 退货改回正常出货：退货批次必须先落库删除，consume 的 SELECT 不能看到即将删除的批次
            if (oldRow && Number(oldRow.quantity) < 0) {
              try { await db.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id).run(); } catch (_) {}
            }
            fifoStmts.push(...(await consumeFifoStatements(db, itemId, unit, qty, id)).stmts);
          }
        } catch (_) {}
        const stock = oldRow
          ? [
              stockDeltaFor(db, { item_id: oldRow.item_id, unit: oldRow.unit, quantity: oldRow.quantity, count_qty: oldRow.count_qty, count_unit: oldRow.count_unit }, 1),
              stockDeltaFor(db, { item_id: itemId, unit, quantity: qty, count_qty: effCount === qty ? null : effCount, count_unit: oldRow.count_unit ?? null }, -1),
            ]
          : [stockDeltaFor(db, { item_id: itemId, unit, quantity: qty, count_qty: effCount === qty ? null : effCount, count_unit: p.count_unit ?? null }, -1)];
        await db.batch([
          ...fifoStmts,
          db.prepare(
            `INSERT INTO sale_items (id, sale_id, item_id, unit, quantity, count_qty, sale_price, cost_price, amount, happened_at, note, client_id, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(id) DO UPDATE SET sale_id = excluded.sale_id, item_id = excluded.item_id, unit = excluded.unit,
               quantity = excluded.quantity, count_qty = excluded.count_qty, sale_price = excluded.sale_price, cost_price = excluded.cost_price,
               amount = excluded.amount, happened_at = excluded.happened_at, note = excluded.note, client_id = excluded.client_id, sort = excluded.sort`,
          ).bind(id, saleId, itemId, unit, qty, effCount === qty ? null : effCount,
            Number(p.sale_price) || 0, rowCost, amount,
            p.happened_at || null, p.note ?? '', p.client_id ?? '', Number(p.sort) || 0),
          ...stock,
        ]);
        if (isNew) {
          try {
            // 商品名：payload 缺失时查 items 表（避免显示行 id）；审计人=同步发起用户（真实登录人）
            const nameRow = p.item_name
              ? null
              : await db.prepare('SELECT name FROM items WHERE id = ?').bind(itemId).first<{ name: string }>();
            const itemName = p.item_name || nameRow?.name || itemId;
            await recordAudit(db, {
              username: username ?? String(p.created_by ?? 'sync'),
              action: 'create', entity_type: 'sale_item', entity_id: id,
              detail: `添加出货商品行（同步）：${itemName} × ${qty}${String(p.unit ?? '')}`,
            });
          } catch (_) {}
        }
        break;
      }
      case 'purchase_item': {
        if (action === 'delete') {
          const row = await db.prepare(
            `SELECT pi.purchase_id, pi.item_id, pi.unit, pi.quantity, pi.count_qty, i.count_unit
             FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.id = ?`,
          ).bind(id).first<{ purchase_id: string; item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
          if (row) {
            await db.batch([
              stockDeltaFor(db, { item_id: row.item_id, unit: row.unit, quantity: row.quantity, count_qty: row.count_qty, count_unit: row.count_unit }, -1),
              db.prepare('DELETE FROM purchase_items WHERE id = ?').bind(id),
              // FIFO 批次随行删除（与 REST 删除路径同口径）：否则幽灵批次留在 stock_batches，
              // 后续出货 FIFO 会把已删进货的批次继续消耗 → 成本错乱
              db.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(id),
            ]);
            const remain = await db.prepare('SELECT COUNT(*) AS n FROM purchase_items WHERE purchase_id = ?').bind(row.purchase_id).first<{ n: number }>();
            if ((remain?.n ?? 0) === 0) {
              // 无 head 表（已物理删除）：批内无行即无记录，无需级联删头
            }
          }
          // 行级删除：该行凭证附件（purchase_item 引用）一并清（R2 + 引用表）
          try { await deleteEntityAttachments(env, 'purchase_item', id); } catch (_) {}
          break;
        }
        const qty2 = Number(p.quantity) || 0;
        const itemId2 = String(p.item_id ?? '').trim();
        if (qty2 <= 0 || itemId2 === '') return { ok: false, error: '进货商品缺数量或商品' };
        const purchaseId = String(p.purchase_id ?? '');
        const amount2 = Number(p.amount) || qty2 * (Number(p.purchase_price) || 0);
        const countQty2 = Number(p.count_qty);
        const effCount2 = Number.isFinite(countQty2) && countQty2 > 0 ? countQty2 : qty2;
        // 库存联动：进货增加（行级 upsert——App 主同步路径；旧行存在=修改，先恢复旧进货量再按新加）
        const oldRow2 = await db.prepare(
          `SELECT pi.item_id, pi.unit, pi.quantity, pi.count_qty, i.count_unit
           FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.id = ?`,
        ).bind(id).first<{ item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
        const isNew2 = oldRow2 == null;
        // FIFO 批次（行级=主写入路径）：新行建批；已存在行按"已消耗量保持"调整剩余
        //（与 REST PATCH /purchases/items 同口径）。此前 App 进货不建批次 → 服务端批次账
        // 缺这批库存，Web 出货/回收站恢复/库存金额估值会回退档案进价，盘点盘亏也会多扣。
        const batchStmts: D1PreparedStatement[] = [];
        if (isNew2) {
          batchStmts.push(db.prepare(
            'INSERT OR IGNORE INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at) VALUES (?, ?, ?, ?, ?, ?)',
          ).bind(id, itemId2, p.unit ?? '', Number(p.purchase_price) || 0, qty2, p.happened_at || ''));
        } else {
          const curB = await db.prepare('SELECT remaining FROM stock_batches WHERE batch_id = ?').bind(id)
            .first<{ remaining: number }>();
          const oldQty = Number(oldRow2.quantity) || 0;
          const usedQty = Math.max(0, oldQty - (curB?.remaining ?? 0));
          const newRemaining = Math.max(0, qty2 - usedQty);
          if (curB) {
            batchStmts.push(db.prepare(
              'UPDATE stock_batches SET price = ?, remaining = ?, unit = ?, happened_at = ? WHERE batch_id = ?',
            ).bind(Number(p.purchase_price) || 0, newRemaining, p.unit ?? '', p.happened_at || '', id));
          } else {
            // 历史 App 进货没建过批次：补一条（按本次数量全额；历史消耗无法回溯）
            batchStmts.push(db.prepare(
              'INSERT OR IGNORE INTO stock_batches (batch_id, item_id, unit, price, remaining, happened_at) VALUES (?, ?, ?, ?, ?, ?)',
            ).bind(id, itemId2, p.unit ?? '', Number(p.purchase_price) || 0, qty2, p.happened_at || ''));
          }
        }
        const stock2 = oldRow2
          ? [
              stockDeltaFor(db, { item_id: oldRow2.item_id, unit: oldRow2.unit, quantity: oldRow2.quantity, count_qty: oldRow2.count_qty, count_unit: oldRow2.count_unit }, -1),
              stockDeltaFor(db, { item_id: itemId2, unit: p.unit ?? '', quantity: qty2, count_qty: effCount2 === qty2 ? null : effCount2, count_unit: oldRow2.count_unit ?? null }, 1),
            ]
          : [stockDeltaFor(db, { item_id: itemId2, unit: p.unit ?? '', quantity: qty2, count_qty: effCount2 === qty2 ? null : effCount2, count_unit: p.count_unit ?? null }, 1)];
        await db.batch([
          db.prepare(
            `INSERT INTO purchase_items (id, purchase_id, item_id, unit, quantity, count_qty, purchase_price, amount, happened_at, note, sort) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(id) DO UPDATE SET purchase_id = excluded.purchase_id, item_id = excluded.item_id, unit = excluded.unit,
               quantity = excluded.quantity, count_qty = excluded.count_qty, purchase_price = excluded.purchase_price,
               amount = excluded.amount, happened_at = excluded.happened_at, note = excluded.note, sort = excluded.sort`,
          ).bind(id, purchaseId, itemId2, p.unit ?? '', qty2, effCount2 === qty2 ? null : effCount2,
            Number(p.purchase_price) || 0, amount2,
            p.happened_at || null, p.note ?? '', Number(p.sort) || 0),
          ...stock2,
          ...batchStmts,
        ]);
        if (isNew2) {
          try {
            // 商品名：payload 缺失时查 items 表；审计人=同步发起用户（真实登录人）
            const nameRow2 = p.item_name
              ? null
              : await db.prepare('SELECT name FROM items WHERE id = ?').bind(itemId2).first<{ name: string }>();
            const itemName2 = p.item_name || nameRow2?.name || itemId2;
            await recordAudit(db, {
              username: username ?? String(p.created_by ?? 'sync'),
              action: 'create', entity_type: 'purchase_item', entity_id: id,
              detail: `添加进货商品行（同步）：${itemName2} × ${qty2}${String(p.unit ?? '')}`,
            });
          } catch (_) {}
        }
        break;
      }
      case 'sale':
        if (action === 'delete') {
          const old = await db.prepare(
            `SELECT si.item_id, si.unit, si.quantity, si.count_qty, i.count_unit
             FROM sale_items si LEFT JOIN items i ON i.id = si.item_id WHERE si.sale_id = ?`).bind(id)
            .all<{ item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
          // 行 id 先取：行级附件清理与 FIFO 批次占用释放都要用（删行后查不到）
          const lineRows = await db.prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(id)
            .all<{ id: string }>();
          // R2 行级文件清理：删行前拿行 id（行级附件按 sale_item/{lineId}/ 存储）。
          // keepAttachments（已归档到回收站）→ 保留引用与文件，恢复单据时凭证一起回来。
          if (!opts?.keepAttachments) {
            try {
              for (const lr of lineRows.results) {
                await deleteEntityAttachments(env, 'sale_item', lr.id);
              }
            } catch (_) {}
          }
          const bt: D1PreparedStatement[] = [];
          // FIFO：释放全部行批次占用（remaining 恢复）——不释放则恢复单据时会二次消耗批次；
          // 退货行没有占用，但其恢复批次（batch_id=行 id）随单删除，防幽灵批次
          for (const lr of lineRows.results) {
            bt.push(...(await releaseSaleUsesStatements(db, lr.id)));
            bt.push(db.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(lr.id));
          }
          bt.push(...old.results.map((it) => stockDeltaFor(db, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, 1)));
          bt.push(db.prepare('DELETE FROM sale_items WHERE sale_id = ?').bind(id));
          await db.batch(bt);
          // 单据级附件：由 deleteEntityAttachments 级联删引用并补发 attachment 删除变更
          // （不再直接 DELETE——直接删不进变更流，/in-use 版本化快照会失效不了、留孤儿）
          if (!opts?.keepAttachments) {
            try { await deleteEntityAttachments(env, 'sale', id); } catch (_) {}
          }
        } else {
          await applySaleUpsert(db, env, id, p);
          // 附件引用差集：仅当 payload 显式提供 attachments 数组才收敛（payload 为期望全集）。
          // 未提供（历史客户端/页面保存快照不含附件字段）→ 跳过收敛，保留现有引用（防误删已挂图单据）
          if (Array.isArray(p.attachments)) {
            await syncAttachRefsAfterUpsert(env, 'sale', id, new Set((p.attachments as string[]).map(String)));
          }
        }
        break;
      case 'purchase':
        if (action === 'delete') {
          const old = await db.prepare(
            `SELECT pi.item_id, pi.unit, pi.quantity, pi.count_qty, i.count_unit
             FROM purchase_items pi LEFT JOIN items i ON i.id = pi.item_id WHERE pi.purchase_id = ?`).bind(id)
            .all<{ item_id: string; unit: string; quantity: number; count_qty: number | null; count_unit?: string | null }>();
          // 行 id 先取：行级附件清理与 FIFO 批次删除都要用（删行后查不到）
          const lineRows = await db.prepare('SELECT id FROM purchase_items WHERE purchase_id = ?').bind(id)
            .all<{ id: string }>();
          // R2 行级文件清理：删行前拿行 id（行级附件按 purchase_item/{lineId}/ 存储）。
          // keepAttachments（已归档到回收站）→ 保留引用与文件。
          if (!opts?.keepAttachments) {
            try {
              for (const lr of lineRows.results) {
                await deleteEntityAttachments(env, 'purchase_item', lr.id);
              }
            } catch (_) {}
          }
          const bt: D1PreparedStatement[] = old.results.map((it) => stockDeltaFor(db, { item_id: it.item_id, unit: it.unit, quantity: it.quantity, count_qty: it.count_qty, count_unit: it.count_unit }, -1));
          // FIFO 批次随单删除（与 REST 删除路径同口径）：幽灵批次会被后续出货继续消耗 → 成本错乱
          for (const lr of lineRows.results) {
            bt.push(db.prepare('DELETE FROM stock_batches WHERE batch_id = ?').bind(lr.id));
          }
          bt.push(db.prepare('DELETE FROM purchase_items WHERE purchase_id = ?').bind(id));
          await db.batch(bt);
          // 单据级附件：由 deleteEntityAttachments 级联删引用并补发 attachment 删除变更
          if (!opts?.keepAttachments) {
            try { await deleteEntityAttachments(env, 'purchase', id); } catch (_) {}
          }
        } else {
          await applyPurchaseUpsert(db, env, id, p);
          if (Array.isArray(p.attachments)) {
            await syncAttachRefsAfterUpsert(env, 'purchase', id, new Set((p.attachments as string[]).map(String)));
          }
        }
        break;
      case 'payment':
        if (action === 'delete') {
          // 核销行与收款同删（与 REST 撤销收款同口径）：否则留下指向已删收款的孤儿核销行，
          // 待收/欠款口径按核销行汇总时会失真。老库无该表时跳过，不让删除失败。
          try {
            await db.prepare('DELETE FROM payment_allocations WHERE payment_id = ?').bind(id).run();
          } catch (_) {}
          await db.prepare('DELETE FROM payments WHERE id = ?').bind(id).run();
          // 附件：由 deleteEntityAttachments 级联删引用并补发 attachment 删除变更。
          // keepAttachments（已归档到回收站）→ 保留引用与文件。
          if (!opts?.keepAttachments) {
            try { await deleteEntityAttachments(env, 'payment', id); } catch (_) {}
          }
        } else {
          await db.prepare(
            `INSERT INTO payments (id, client_id, happened_at, amount, waived, method, note) VALUES (?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(id) DO UPDATE SET client_id = excluded.client_id, happened_at = excluded.happened_at,
               amount = excluded.amount, waived = excluded.waived, method = excluded.method, note = excluded.note`,
          ).bind(id, p.client_id ?? '', p.happened_at ?? '', Number(p.amount) || 0, Number(p.waived) || 0,
            p.method ?? '', p.note ?? '').run();
          if (Array.isArray(p.attachments)) {
            await syncAttachRefsAfterUpsert(env, 'payment', id, new Set((p.attachments as string[]).map(String)));
          }
        }
        break;
      case 'attachment':
        // 附件删除变更：客户端已删本地副本 → 推送 → 云端删该实体的 attachment_refs 引用，
        // 该文件无其他实体引用（共用图保护）才物理删除 R2（删除以引用差集驱动，不直连删云端）
        if (action !== 'delete') break;
        {
          const key = String(p?.file_key ?? p?.key ?? '').trim();
          if (!key) return { ok: false, error: 'attachment 删除需 file_key' };
          // 实体级引用删除：payload 优先带 entity/entity_id（新客户端），否则从 key 解析（兼容历史）
          let entity = String(p?.entity ?? '').trim();
          let entityId = String(p?.entity_id ?? p?.id ?? '').trim();
          if (!entity || !entityId) {
            const parsed = parseAttachmentKey(key);
            if (parsed) { entity = parsed.entity; entityId = parsed.id; }
          }
          if (!entity || !entityId) {
            // 新格式内容 key（md5-only 解析不出实体）且 payload 无实体信息 → 无法定位引用，
            // 拒绝删除防误删共用图（同图被多实体引用时兜底删全部=误删共享）
            return { ok: false, error: '附件删除需 entity/entity_id（共用图保护）' };
          }
          // 精确 key 匹配 + 旧格式 key 误重构兜底（同实体同 basename）：删引用+补发删除变更+零引用回收 R2
          await deleteEntityAttachmentRefs(env, key, entity, entityId);
        }
        break;
      default:
        return { ok: false, error: `未知实体类型: ${entity_type}` };
    }
    return { ok: true };
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : String(e) };
  }
}