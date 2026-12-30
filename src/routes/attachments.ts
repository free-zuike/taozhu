/** 交易附件（凭证图片）：公共图片存储（taozhu/images/attachments/...，MD5 内容去重）。
 *  entity ∈ sale|purchase|payment（单据级）| sale_item|purchase_item（明细行级）；零 D1 写。 */
import { Hono } from 'hono';
import { authMiddleware, adminOnly } from '../middleware/auth';
import { verifyToken } from '../lib/jwt';
import { createStorage } from '../services/storage';
import { notifyClients } from '../services/sync-hub';
import { attachmentContentKey, LEGACY_IMAGE_PREFIXES, parseAttachmentKey, deleteEntityAttachmentRefs } from '../lib/image-key';
import { recordChange } from '../lib/sync';
import { versionedSnapshot, unaffectedTypes, expireSnapshots } from '../lib/snapshot';
import { loadGlobalCounts } from '../lib/global-counts';
import { orderRefCountsFromLines, refCountByEntity } from '../lib/attachment-counts';
import type { AuthUser, Env } from '../types';

type V = { user: AuthUser };
export const attachmentsRouter = new Hono<{ Bindings: Env; Variables: V }>();

/** 历史遗留（v0.17.84 前）在用的实体 id 集合。5 条无 WHERE 全表扫曾是 /in-use 兜底、
 *  /orphans、DELETE /orphans 每次请求的固定开销（约 20 万行/次，生产 #2 消耗源）。 */
async function queryInUseEntityIds(db: D1Database): Promise<Map<string, Set<string>>> {
  const [sales, saleItems, purchases, purchaseItems, payments] = await Promise.all([
    // 去单据化：无 sales/purchases 头表，单据 id 由商品行去重聚合
    db.prepare('SELECT DISTINCT sale_id AS id FROM sale_items').all<{ id: string }>(),
    db.prepare('SELECT id FROM sale_items').all<{ id: string }>(),
    db.prepare('SELECT DISTINCT purchase_id AS id FROM purchase_items').all<{ id: string }>(),
    db.prepare('SELECT id FROM purchase_items').all<{ id: string }>(),
    db.prepare('SELECT id FROM payments').all<{ id: string }>(),
  ]);
  const m = new Map<string, Set<string>>();
  const add = (entity: string, id: string) => {
    if (!id) return;
    let s = m.get(entity);
    if (!s) { s = new Set(); m.set(entity, s); }
    s.add(id);
  };
  sales.results.forEach((r) => add('sale', r.id));
  saleItems.results.forEach((r) => add('sale_item', r.id));
  purchases.results.forEach((r) => add('purchase', r.id));
  purchaseItems.results.forEach((r) => add('purchase_item', r.id));
  payments.results.forEach((r) => add('payment', r.id));
  return m;
}

/** 孤儿判定依据。/in-use 首次补写引用表并落 attachment_legacy_scan_done 标记后，
 *  历史遗留 key 都已有引用行，legacyIds 返回 null → 两个 orphans 路由 0 次全表扫。 */
async function orphanGuard(db: D1Database): Promise<{
  refKeys: Set<string>;
  legacyIds: Map<string, Set<string>> | null;
}> {
  const [refRows, legacyDone] = await Promise.all([
    db.prepare('SELECT file_key FROM attachment_refs').all<{ file_key: string }>(),
    db.prepare("SELECT value FROM schema_meta WHERE key = 'attachment_legacy_scan_done'").first<{ value: string }>(),
  ]);
  return {
    refKeys: new Set(refRows.results.map((r) => r.file_key)),
    legacyIds: legacyDone ? null : await queryInUseEntityIds(db),
  };
}

type OrphanGuard = Awaited<ReturnType<typeof orphanGuard>>;

/** 引用表权威；仅兜底期（标记未落）才按历史格式 key 的实体 id 判定在用。 */
function isInUseAttachment(key: string, entity: string, id: string, guard: OrphanGuard): boolean {
  if (guard.refKeys.has(key)) return true;
  if (entity && guard.legacyIds) return (guard.legacyIds.get(entity) ?? new Set()).has(id);
  return false;
}
// 非读取路由（上传/删除/列表/统计）严格鉴权；读取路由在下方单独处理（支持 query token，小程序 image 组件无法带请求头）
attachmentsRouter.use('*', async (c, next) => {
  if (c.req.method === 'GET' && c.req.path.includes('/attachments/')) {
    // 读取附件：允许 header token 或 query token（小程序 <image> 只能拼 URL）
    const qToken = c.req.query('token');
    if (qToken) {
      const payload = await verifyToken(c.env.JWT_SECRET, qToken);
      if (payload) {
        c.set('user', { id: payload.sub, username: payload.username, role: payload.role });
        return next();
      }
      return c.json({ error: '登录已过期，请重新登录' }, 401);
    }
    return authMiddleware()(c, next);
  }
  return authMiddleware()(c, next);
});

/** 悬空行级附件引用自愈清理：sale_item / purchase_item 引用指向的明细行已不存在
 *  （整单聚合 upsert 换行 id / 旧版编辑重建行等残留 → 服务器计数虚高、in-use 反复下发，
 *  客户端僵尸清理又删掉 = 同步面板"本地 N / 服务器 N+2"永远对不上且清理页无孤儿可清）。
 *  删除引用 + 补发 attachment 删除变更（各端 pull 清本地引用）+ 零引用文件回收 R2。
 *  安全阀：① 只清行级实体（单据级豁免，保护未保存单据/识别图先挂后存——与本地僵尸清理同口径）；
 *  ② 只清创建超过 24h 的（保护"附件先上传、行记录随后 push"的同轮同步窗口与未保存草稿）；
 *  ③ 回收站（voided_orders）快照里仍含该行 id 的不清（恢复单据时凭证要回来）。 */
async function purgeDanglingLineRefs(env: Env): Promise<number> {
  const db = env.DB;
  const cutoff = new Date(Date.now() - 24 * 60 * 60_000).toISOString();
  const stale: Array<{ id: string; entity: string; entity_id: string; file_key: string }> = [];
  for (const [entity, table] of [['sale_item', 'sale_items'], ['purchase_item', 'purchase_items']] as const) {
    const rows = await db.prepare(
      `SELECT ar.id, ar.entity, ar.entity_id, ar.file_key FROM attachment_refs ar
       WHERE ar.entity = ? AND ar.created_at < ?
         AND NOT EXISTS (SELECT 1 FROM ${table} t WHERE t.id = ar.entity_id)`,
    ).bind(entity, cutoff).all<{ id: string; entity: string; entity_id: string; file_key: string }>();
    for (const r of rows.results) {
      // 回收站快照里还有该行（作废单保留凭证等待恢复）→ 不清
      const inTrash = await db.prepare('SELECT 1 AS hit FROM voided_orders WHERE payload LIKE ? LIMIT 1')
        .bind(`%"id":"${r.entity_id}"%`).first<{ hit: number }>();
      if (!inTrash) stale.push(r);
    }
  }
  if (stale.length === 0) return 0;
  const store = createStorage(env);
  const keys = new Set<string>();
  for (const r of stale) {
    await db.prepare('DELETE FROM attachment_refs WHERE id = ?').bind(r.id).run();
    keys.add(r.file_key);
    try {
      await recordChange(db, {
        entity_type: 'attachment',
        entity_sync_id: r.file_key,
        action: 'delete',
        payload: { file_key: r.file_key, file: r.file_key.split('/').pop() ?? '', entity: r.entity, id: r.entity_id },
        updated_at: new Date().toISOString(),
      });
    } catch (_) {}
  }
  for (const key of keys) {
    const cnt = await db.prepare('SELECT COUNT(*) AS n FROM attachment_refs WHERE file_key = ?').bind(key).first<{ n: number }>();
    if ((cnt?.n ?? 0) === 0) {
      try { await store.delete(key); } catch (_) {}
    }
  }
  // 删除绕过常规写路径，计数/in-use 快照显式失效（recordChange 也会 bump 游标，双保险）
  await expireSnapshots(db);
  return stale.length;
}

const VALID_ENTITY = ['sale', 'purchase', 'payment', 'sale_item', 'purchase_item'];
/** 单据级实体（counts 支持按店铺汇总；行级无店铺维度，仅按 ids） */
const ORDER_ENTITY = ['sale', 'purchase', 'payment'];

/** 当前规范前缀：taozhu/images/attachments/{entity}/{id}/ */
const prefixOf = (entity: string, id: string) => `taozhu/images/attachments/${entity}/${id}/`;
/** 兼容前缀列表（历史规范）：{前缀}{entity}/{id}/ */
const legacyPrefixesOf = (entity: string, id: string) =>
  LEGACY_IMAGE_PREFIXES.map((p) => `${p}${entity}/${id}/`);

// GET /attachments/bulk?order_entity=sale&order_ids=id1,id2&line_entity=sale_item&line_ids=si1,si2
// 批量返回某单（单据级）+ 其所有明细行的附件：一次 IN 查询替代前端整单附件视图打开时逐行 N 请求。
// 引用表权威（同 /in-use 的 ①），不列 R2 兜底（现代库引用表已含全部在用 key）。
attachmentsRouter.get('/bulk', async (c) => {
  const orderEntity = c.req.query('order_entity');
  const orderIds = (c.req.query('order_ids') ?? '').split(',').map((s) => s.trim()).filter(Boolean);
  const lineEntity = c.req.query('line_entity');
  const lineIds = (c.req.query('line_ids') ?? '').split(',').map((s) => s.trim()).filter(Boolean);
  if (!orderEntity && !lineEntity) return c.json({ error: '至少需要 order_entity 或 line_entity' }, 400);
  if (
    (orderEntity && !VALID_ENTITY.includes(orderEntity)) ||
    (lineEntity && !VALID_ENTITY.includes(lineEntity))
  )
    return c.json({ error: 'entity 必须为 sale/purchase/payment 或明细行级 sale_item/purchase_item' }, 400);
  const rows: Array<{ file_key: string }> = [];
  const queryGroup = async (entity: string, ids: string[]) => {
    if (ids.length === 0) return;
    // D1 单条查询上限 100 绑定参数：entity(1) + ids(≤99) = 100，故按 99 切片
    for (let i = 0; i < ids.length; i += 99) {
      const chunk = ids.slice(i, i + 99);
      if (chunk.length === 1) {
        const r = await c.env.DB.prepare(
          'SELECT file_key FROM attachment_refs WHERE entity = ? AND entity_id = ?',
        ).bind(entity, chunk[0]).all<{ file_key: string }>();
        rows.push(...r.results);
      } else {
        const ph = chunk.map(() => '?').join(',');
        const r = await c.env.DB.prepare(
          `SELECT file_key FROM attachment_refs WHERE entity = ? AND entity_id IN (${ph})`,
        ).bind(entity, ...chunk).all<{ file_key: string }>();
        rows.push(...r.results);
      }
    }
  };
  if (orderEntity) await queryGroup(orderEntity, orderIds);
  if (lineEntity) await queryGroup(lineEntity, lineIds);
  const byKey = new Map<string, { key: string; size: number }>();
  for (const r of rows) byKey.set(r.file_key, { key: r.file_key, size: 0 });
  const attachments = [...byKey.values()].sort((a, b) => a.key.localeCompare(b.key));
  return c.json({
    attachments: attachments.map((o) => ({ key: o.key, size: o.size, uploaded: '' })),
  });
});

// GET /attachments?entity=&id= — 列出某交易的全部附件。
// 引用表权威（含新格式内容 key，同图共享一份）；历史前缀 R2 列兜底（旧格式 key 含实体前缀）
attachmentsRouter.get('/', async (c) => {
  const entity = c.req.query('entity');
  const id = c.req.query('id');
  if (!entity || !VALID_ENTITY.includes(entity)) return c.json({ error: 'entity 必须为 sale/purchase/payment 或明细行级 sale_item/purchase_item' }, 400);
  if (!id) return c.json({ error: '缺少 id' }, 400);
  const store = createStorage(c.env);
  const byKey = new Map<string, { key: string; size: number; uploaded?: Date }>();
  // ① 引用表（权威）：该实体引用的全部 file_key。
  // size 不再逐条调 R2 list 反查（N 张凭证=N 次 R2 操作，打开整单凭证明显变慢）；
  // 附件查看器/小程序都不展示该字段，统一返回 0（与 /bulk 口径一致），
  // 真实大小由清理页的孤儿扫描（一次前缀 list）提供。
  try {
    const refs = await c.env.DB.prepare(
      'SELECT file_key FROM attachment_refs WHERE entity = ? AND entity_id = ?',
    ).bind(entity, id).all<{ file_key: string }>();
    for (const r of refs.results) {
      byKey.set(r.file_key, { key: r.file_key, size: 0 });
    }
  } catch (_) {}
  // ② 历史前缀 R2 列（旧格式 key 引用行缺失的极老数据兜底）
  const prefixes = [prefixOf(entity, id), ...legacyPrefixesOf(entity, id)];
  const groups = await Promise.all(prefixes.map((p) => store.list(p)));
  for (const group of groups) for (const o of group.objects) byKey.set(o.key, o);
  const attachments = [...byKey.values()].sort((a, b) => a.key.localeCompare(b.key));
  return c.json({
    attachments: attachments.map((o) => ({ key: o.key, size: o.size, uploaded: o.uploaded?.toISOString() ?? '' })),
  });
});

// POST /attachments?entity=&id= — multipart 上传 photo（上限 10MB；同内容 MD5 去重=同一 key）
attachmentsRouter.post('/', async (c) => {
  const entity = c.req.query('entity');
  const id = c.req.query('id');
  if (!entity || !VALID_ENTITY.includes(entity)) return c.json({ error: 'entity 必须为 sale/purchase/payment 或明细行级 sale_item/purchase_item' }, 400);
  if (!id) return c.json({ error: '缺少 id' }, 400);
  let file: File | null = null;
  try {
    const form = await c.req.formData();
    const f = form.get('photo');
    if (f && typeof f === 'object') file = f as unknown as File;
  } catch {
    return c.json({ error: '请以 multipart 上传 photo 字段（图片）' }, 400);
  }
  if (!file) return c.json({ error: '请选择图片上传' }, 400);
  if (file.size === 0 || file.size > 10 * 1024 * 1024) return c.json({ error: '图片过大（上限 10MB）' }, 400);

  try {
    const bytes = new Uint8Array(await file.arrayBuffer());
    // 附件内容 key（同图一份物理文件）：key 仅按内容 md5 命名；同内容多实体引用 = R2 一份 + 引用表多行
    const key = attachmentContentKey(bytes);
    // 实体引用 id = `${entity}:${id}:${key}`（引用表主键语义）：同图多实体各自一条变更，
    // LWW/幂等按引用 id 判定不串；幂等重传（引用已存在）不重复写变更（同内容同实体无变化）
    const refId = `${entity}:${id}:${key}`;
    // 关键：先落 D1 引用行、再传 R2 文件。D1 额度耗尽时引用写不进→整体失败（无文件无引用，
    // 干净回退）；R2 写入偶发失败 → 回滚本次新插入的引用行（见下方 catch），客户端重试时
    // 重新落引用+补文件。绝不留下「有引用行、无文件」的坏引用：那种引用在 in-use 里永远算在用，
    // 各端每次同步下载 404、孤儿判定又认为它在用，永远清不掉。
    const upserted = await c.env.DB.prepare(
      'INSERT OR IGNORE INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, ?, ?, ?, ?)',
    ).bind(refId, entity, id, key, key.split('/').pop()?.replace('.jpg', '') ?? '').run();
    const inserted = (upserted.meta.changes ?? 0) > 0;
    const needChange = inserted || !(await c.env.DB.prepare(
      'SELECT 1 FROM sync_changes WHERE entity_type = ? AND entity_sync_id = ? LIMIT 1',
    ).bind('attachment', refId).first());
    try {
      await createStorage(c.env).put(key, bytes, file.type || 'image/jpeg');
    } catch (e) {
      // 只回滚本次新插入的引用行；已有引用行（inserted=false）可能属于此前成功上传，不能删
      if (inserted) {
        try {
          await c.env.DB.prepare('DELETE FROM attachment_refs WHERE id = ?').bind(refId).run();
        } catch (_) {}
      }
      throw e;
    }
    if (needChange) {
      const user = c.get('user');
      await recordChange(c.env.DB, {
        entity_type: 'attachment',
        entity_sync_id: refId,
        action: 'upsert',
        payload: { file_key: key, file: key.split('/').pop() ?? '', entity, id, md5: key.split('/').pop()?.replace('.jpg', '') ?? '' },
        updated_at: new Date().toISOString(),
        updated_by_username: user?.username ?? null,
      });
    }
    return c.json({ key }, 201);
  } catch (e) {
    // 500 明细进 Cloudflare 实时日志（控制台 → Workers → 实时日志可见），定位 R2/D1 失败原因
    console.error('[taozhu] 附件上传失败', entity, id, (e as Error)?.message ?? String(e), (e as Error)?.stack ?? '');
    return c.json({ error: `附件上传失败: ${(e as Error)?.message ?? String(e)}` }, 500);
  }
});

// POST /attachments/counts — 统计一批单据/明细行的附件数（同步面板「当前店铺附件差异」用）。
// body: { entity, ids?: string[] } 或 { entity, client_id }（按店铺直接汇总，返回该店全部单据/明细行 id 便于前端对账本地副本）
attachmentsRouter.post('/counts', async (c) => {
  const body = await c.req.json().catch(() => null) as { entity?: string; ids?: string[]; client_id?: string } | null;
  const entity = body?.entity;
  if (!entity || !VALID_ENTITY.includes(entity)) return c.json({ error: 'entity 必须为 sale/purchase/payment 或明细行级 sale_item/purchase_item' }, 400);
  let ids: string[] = [];
  const clientId = body?.client_id?.trim();
  if (clientId && entity === 'sale') {
    // 去单据化：无 sales 头表，按商品行 client_id 聚合该店单据 id（整单凭证实际挂在行级附件）
    const rows = await c.env.DB.prepare(`SELECT DISTINCT sale_id AS id FROM sale_items WHERE client_id = ?`).bind(clientId).all<{ id: string }>();
    ids = rows.results.map((r) => r.id);
  } else if (clientId && entity === 'payment') {
    const rows = await c.env.DB.prepare(`SELECT id FROM payments WHERE client_id = ?`).bind(clientId).all<{ id: string }>();
    ids = rows.results.map((r) => r.id);
  } else if (clientId && entity === 'purchase') {
    // 进货不分店铺（purchase_items 无 client_id）：按店聚合无意义
    ids = [];
  } else if (clientId && entity === 'sale_item') {
    // 行级附件按店铺聚合：商品行自带 client_id，不再 JOIN sales 头表
    const rows = await c.env.DB.prepare(
      `SELECT id FROM sale_items WHERE client_id = ?`,
    ).bind(clientId).all<{ id: string }>();
    ids = rows.results.map((r) => r.id);
  } else {
    ids = (body?.ids ?? []).filter((x) => x.trim().length > 0).slice(0, 500);
  }
  if (ids.length === 0) return c.json({ counts: {}, total: 0, ids: [] });
  // 引用表计数：一次 GROUP BY 取全量后 JS 过滤，不再按 90 分批 IN（见 lib/attachment-counts.ts）。
  // 旧形态在索引缺失时每批都全表扫，单日 39 万 rows_read（#1 消耗源）。
  const counts: Record<string, number> = {};
  const refCounts = await refCountByEntity(c.env.DB, entity);
  for (const id of ids) {
    const n = refCounts.get(id);
    if (n) counts[id] = n;
  }
  // 单据级（sale/purchase）统计：计入该单全部明细行的行级引用——
  // 整单凭证入口上传的图实际批量挂各明细行（行级引用），单据图标/面板口径需含行级。
  // 一次 JOIN GROUP BY 直接按单据聚合，不再按 90 分批 IN 回表扫 sale_items / purchase_items。
  if (entity === 'sale' || entity === 'purchase') {
    const lineTotals = await orderRefCountsFromLines(
      c.env.DB,
      entity === 'sale' ? 'sale_item' : 'purchase_item',
      { clientId, orderIds: ids },
    );
    for (const [orderId, n] of lineTotals) {
      if (n > 0) counts[orderId] = (counts[orderId] ?? 0) + n;
    }
  }
  const total = Object.values(counts).reduce((a, b) => a + b, 0);
  return c.json({ counts, total, ids });
});

// GET /attachments/total — 在用附件物理文件数（同步面板「物理副本/总计」差异行用）。
// 口径=引用表 DISTINCT file_key（本地下载只下在用文件、同图一份，与此一致）——
// 不计 R2 孤儿/历史残留对象（孤儿由清理页单独扫描删除，避免"本地7/服务器11"类虚高差异）。
attachmentsRouter.get('/total', async (c) => {
  // 与同步面板共用版本化快照：DISTINCT 全表扫描只在数据版本变化后跑一次
  const { data: g } = await loadGlobalCounts(c.env.DB);
  return c.json({ total: g.attach_file_total });
});

// GET /attachments/in-use — 列出云端"在用"附件（与 orphans 对称）：
// ① attachment_refs 引用表（引用表权威：上传即写引用行，实体删除即级联清引用，有引用行=在用）
// ② 兼容历史：R2 中尚未写引用行但仍有对应单据的 key（v0.17.84 之前上传的存量附件）
// 返回规范化三元组 {key, entity, id, file} —— 前端同步下载/清理页在用判定直接用三元组，
// 不再各自用正则解析 key（此前前后端正则不一致：历史根级前缀 sale/s1/a.jpg 前端匹配失败，
// 导致在用附件被清理页误列为孤儿、同步也不下载）。
/** 非附件类同步实体：这些实体的变更不影響 attachment_refs，/in-use 快照可安全复用。
 *  任何未列出的类型（含 'attachment' 本身）一律视为"相关"→ 保守重算。 */
const NON_ATTACHMENT_TYPES = [
  'client', 'item', 'category', 'payment_account', 'price_group',
  'sale', 'purchase', 'payment', 'sale_item', 'purchase_item',
  'loss_record', 'stock_adjustment',
];

/** 计算云端"在用"附件全集（引用表权威 ① + 历史兜底 ② + 存量收敛迁移 ③）。
 *  抽离为纯函数供版本化快照缓存：仅当 attachment 类变更（上传/删除）才重算；
 *  无关写（交易/商品/客户…）复用快照，避免每次同步全表扫 attachment_refs 烧 D1 额度。 */
async function computeInUse(env: Env): Promise<Array<{ key: string; entity: string; id: string; file: string; size: number }>> {
  const store = createStorage(env);
  const db = env.DB;
  const out: Array<{ key: string; entity: string; id: string; file: string; size: number }> = [];
  const seen = new Set<string>();
  // 先清悬空行级引用（自愈）：返回的 in-use 不含指向已不存在明细行的脏引用，各端随之收敛
  try { await purgeDanglingLineRefs(env); } catch (_) {}
  // ① 引用表（权威）：entity/id/file 直接从表取，不做任何正则
  const refRows = await db.prepare('SELECT file_key, entity, entity_id FROM attachment_refs').all<{
    file_key: string; entity: string; entity_id: string;
  }>();
  for (const r of refRows.results) {
    const file = r.file_key.split('/').pop() ?? '';
    if (!file) continue;
    seen.add(r.file_key);
    out.push({ key: r.file_key, entity: r.entity, id: r.entity_id, file, size: 0 });
  }
  // ② 历史兜底：R2 所有附件 key 对照 D1 在用单据 id，未写入引用表的视为在用（仅一次性补列，不写表）
  const legacyDone = await db.prepare("SELECT value FROM schema_meta WHERE key = 'attachment_legacy_scan_done'").first<{ value: string }>();
  let backfillFailed = false;
  const legacy: Array<{ key: string; entity: string; id: string; file: string; size: number }> = [];
  const scanPrefixes = ['taozhu/images/attachments/', 'taozhu/attachments/', 'sale/', 'sale_item/', 'purchase/', 'purchase_item/', 'payment/'];
  for (const prefix of (legacyDone ? [] : scanPrefixes)) {
    let cursor: string | undefined;
    do {
      const r = await store.list(prefix, cursor);
      for (const o of r.objects) {
        if (seen.has(o.key)) continue; // 引用表已列
        const parsed = parseAttachmentKey(o.key);
        if (!parsed) continue;
        legacy.push({ key: o.key, entity: parsed.entity, id: parsed.id, file: o.key.split('/').pop() ?? '', size: o.size });
      }
      cursor = r.truncated ? r.cursor : undefined;
    } while (cursor);
  }
  if (!legacyDone && legacy.length > 0) {
    const inUse = await queryInUseEntityIds(db);
    for (const lk of legacy) {
      if ((inUse.get(lk.entity) ?? new Set()).has(lk.id)) {
        try {
          await db.prepare(
            'INSERT OR IGNORE INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, ?, ?, ?, ?)',
          ).bind(`${lk.entity}:${lk.id}:${lk.key}`, lk.entity, lk.id, lk.key, lk.key.split('/').pop()?.replace('.jpg', '') ?? '').run();
        } catch (_) { backfillFailed = true; }
        seen.add(lk.key);
        out.push({ key: lk.key, entity: lk.entity, id: lk.id, file: lk.file, size: lk.size });
      }
    }
    // 历史引用补写绕过变更流（游标不变）→ 让计数/派生快照失效，下次请求重算。
    await expireSnapshots(db);
  }
  if (!legacyDone && !backfillFailed) {
    try {
      await db.prepare("INSERT OR REPLACE INTO schema_meta (key, value) VALUES ('attachment_legacy_scan_done', '1')").run();
    } catch (_) { /* 写标记失败不阻塞 in-use，下次自动重试 */ }
  }
  // ③ 存量凭证收敛迁移（幂等，单条 SQL 无 JS 循环）
  const consolidateLineRefs = async (orderType: 'sale' | 'purchase') => {
    const lineType = orderType === 'sale' ? 'sale_item' : 'purchase_item';
    const orderCol = `${orderType}_id`;
    const lineTable = `${lineType}s`;
    await db.prepare(
      `INSERT OR IGNORE INTO attachment_refs (id, entity, entity_id, file_key, md5)
       SELECT '${orderType}:' || g.${orderCol} || ':' || g.file_key, '${orderType}', g.${orderCol}, g.file_key, g.file_key
       FROM (
         SELECT si.${orderCol}, r.file_key
         FROM attachment_refs r JOIN ${lineTable} si ON si.id = r.entity_id
         WHERE r.entity = ?
         GROUP BY si.${orderCol}, r.file_key
         HAVING COUNT(*) > 1
       ) g`,
    ).bind(lineType).run();
    await db.prepare(
      `DELETE FROM attachment_refs
       WHERE entity = ? AND file_key IN (
         SELECT r.file_key FROM attachment_refs r JOIN ${lineTable} si ON si.id = r.entity_id
         WHERE r.entity = ? AND EXISTS (
           SELECT 1 FROM attachment_refs o
           WHERE o.entity = ? AND o.entity_id = si.${orderCol} AND o.file_key = r.file_key
         )
       )`,
    ).bind(lineType, lineType, orderType).run();
  };
  {
    const consolidated = await db.prepare("SELECT value FROM schema_meta WHERE key = 'attachment_line_consolidated'").first<{ value: string }>();
    if (!consolidated) {
      await consolidateLineRefs('sale');
      await consolidateLineRefs('purchase');
      await expireSnapshots(db);
      await db.prepare("INSERT OR REPLACE INTO schema_meta (key, value) VALUES ('attachment_line_consolidated', '1')").run();
    }
  }
  return out;
}

attachmentsRouter.get('/in-use', async (c) => {
  const db = c.env.DB;
  // 历史遗留补写/存量收敛迁移未跑完时不做缓存（需每次实算以保证重试）；
  // 现代库（两标记已落）才走版本化快照：仅 attachment 类变更使其失效，无关写复用。
  const mig = await db.prepare(
    "SELECT COUNT(*) AS n FROM schema_meta WHERE key IN ('attachment_legacy_scan_done','attachment_line_consolidated')",
  ).first<{ n: number }>();
  let attachments: Array<{ key: string; entity: string; id: string; file: string; size: number }>;
  if ((mig?.n ?? 0) >= 2) {
    const r = await versionedSnapshot(db, 'attachment_inuse', () => computeInUse(c.env), '', {
      affectedSince: unaffectedTypes(db, NON_ATTACHMENT_TYPES),
    });
    attachments = r.data;
  } else {
    attachments = await computeInUse(c.env);
  }
  return c.json({ attachments, total: attachments.length });
});

// GET /attachments/orphans — 扫描云端孤儿附件（参考原版实现 B1/B3）：
// R2 中所有附件 key 对照 D1 在用的单据/明细行 id —— 无对应单据的 = 孤儿（单据已删但 R2 残留）。
// 返回孤儿列表（key/entity/id/size），供清理页展示与删除；只读扫描不改数据。
attachmentsRouter.get('/orphans', async (c) => {
  const store = createStorage(c.env);
  const db = c.env.DB;
  // 引用表权威；仅一次性兜底标记未落时才额外扫 5 张业务表
  const guard = await orphanGuard(db);
  const orphans: Array<{ key: string; entity: string; id: string; size: number }> = [];
  // 附件前缀同 in-use：限定实体前缀扫描，避免空前缀全 bucket（含备份/头像）拖慢列表
  const scanPrefixes = ['taozhu/images/attachments/', 'taozhu/attachments/', 'sale/', 'sale_item/', 'purchase/', 'purchase_item/', 'payment/'];
  for (const prefix of scanPrefixes) {
    let cursor: string | undefined;
    do {
      const r = await store.list(prefix, cursor);
      for (const o of r.objects) {
        const parsed = parseAttachmentKey(o.key);
        if (!parsed) {
          // 新格式内容 key（md5-only）：引用表有=在用（同图共享），无=孤儿
          if (!isInUseAttachment(o.key, '', '', guard)) {
            orphans.push({ key: o.key, entity: '', id: '', size: o.size });
          }
          continue;
        }
        if (!isInUseAttachment(o.key, parsed.entity, parsed.id, guard)) {
          orphans.push({ key: o.key, entity: parsed.entity, id: parsed.id, size: o.size });
        }
      }
      cursor = r.truncated ? r.cursor : undefined;
    } while (cursor);
  }
  return c.json({
    orphans,
    total: orphans.length,
    bytes: orphans.reduce((s, o) => s + o.size, 0),
  });
});

// DELETE /attachments/orphans — 批量删除云端孤儿附件（body: { keys: string[] }）
// 参考原版 cleaner：删无引用的附件文件（孤儿）。best-effort 逐个删。
attachmentsRouter.delete('/orphans', adminOnly(), async (c) => {
  const body = await c.req.json().catch(() => null) as { keys?: string[] } | null;
  const keys = (body?.keys ?? []).filter((k) => typeof k === 'string' && k);
  if (keys.length === 0) return c.json({ error: '请提供要删除的附件 key 列表' }, 400);
  // 安全校验：只允许删除孤儿（引用表权威判定，防误删在用凭证）
  const store = createStorage(c.env);
  const db = c.env.DB;
  const guard = await orphanGuard(db);
  let deleted = 0;
  for (const key of keys) {
    const parsed = parseAttachmentKey(key);
    if (isInUseAttachment(key, parsed?.entity ?? '', parsed?.id ?? '', guard)) continue; // 在用防误删
    try {
      await store.delete(key);
      // 引用行同步清理（孤儿本来就不应存在引用；防御性删除防脏引用残留）
      await db.prepare('DELETE FROM attachment_refs WHERE file_key = ?').bind(key).run();
      deleted++;
    } catch (_) {}
  }
  // 防御性清理的引用行绕过变更流（游标不变）→ 计数快照必须显式失效；
  // WS 广播只通知前端，不会 bump sync_changes。
  if (deleted > 0) {
    await expireSnapshots(db);
    await notifyClients();
  }
  return c.json({ deleted });
});

// GET /attachments/:key{.+} — 代理读取图片内容（key 含斜杠如 sale/s1/123.jpg，{.+} 捕获多段）
attachmentsRouter.get('/:key{.+}', async (c) => {
  const key = c.req.param('key');
  const obj = await createStorage(c.env).get(key);
  if (!obj) return c.json({ error: '附件不存在' }, 404);
  const headers = new Headers();
  if (obj.contentType) headers.set('content-type', obj.contentType);
  return new Response(obj.body, { headers });
});

// DELETE /attachments?key=&entity=&id= — 删除附件（Web/直连路径：删该实体的引用行；共用文件被其他实体引用则保留 R2）。
// entity/id 参数：新格式内容 key（md5-only）解析不出实体，调用方必须显式带实体（批量=逐行传 sale_item/lid）；
// 两个都没有 → 拒绝（防误删共用图：直接全删引用会把其他单引用的共享图一并删掉）
attachmentsRouter.delete('/', async (c) => {
  const key = c.req.query('key');
  if (!key) return c.json({ error: 'key 必填' }, 400);
  const store = createStorage(c.env);
  const db = c.env.DB;
  // 实体级引用删除：只删该 key 对应实体的引用行（共用图不误删其他实体引用）
  const parsed = parseAttachmentKey(key);
  const qEntity = c.req.query('entity') ?? '';
  const qId = c.req.query('id') ?? '';
  const entity = parsed?.entity ?? qEntity;
  const entityId = parsed?.id ?? qId;
  if (!entity || !entityId) {
    return c.json({ error: '附件删除需 entity/id（共用图保护）' }, 400);
  }
  // 精确 key 匹配 + 旧格式 key 被客户端重构时的同实体同 basename 兜底：
  // 否则 0 行删除仍回 204，客户端以为删成功 → 服务器引用残留 → 本地/服务器计数永远对不上
  const deleted = await deleteEntityAttachmentRefs(c.env, key, entity, entityId);
  if (deleted.length === 0) {
    // 引用本就不在：保持幂等成功；顺手回收无引用的同 key 残留对象
    const cnt = await db.prepare('SELECT COUNT(*) AS n FROM attachment_refs WHERE file_key = ?').bind(key).first<{ n: number }>();
    if ((cnt?.n ?? 0) === 0) {
      try { await store.delete(key); } catch (_) {}
    }
    // 重复删除也补一条 delete 变更（其他端 pull 后清本地引用+副本）
    const user = c.get('user');
    await recordChange(db, {
      entity_type: 'attachment',
      entity_sync_id: key,
      action: 'delete',
      payload: { file_key: key, file: key.split('/').pop() ?? '', entity, id: entityId },
      updated_at: new Date().toISOString(),
      updated_by_username: user?.username ?? null,
    });
  }
  return c.body(null, 204);
});