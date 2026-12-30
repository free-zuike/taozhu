/** 附件引用 GC 自愈：清理指向已不存在明细行的悬空行级引用（sale_item / purchase_item）。
 *
 *  背景：整单聚合 upsert 换行 id / 旧版编辑重建行等残留 → 服务器 attachment_refs 计数虚高、
 *  in-use 反复下发，客户端僵尸清理又删掉 = 同步面板"本地 N / 服务器 N+2"永远对不上且清理页
 *  无孤儿可清。保留：引用表权威 + 零引用 R2 回收（对齐 BeeCount-Cloud 的 gc_orphan_attachments）：
 *  删引用 + 补发 attachment 删除变更（各端 pull 清本地引用）+ 零引用文件回收 R2。
 *
 *  安全阀：① 只清行级实体（单据级豁免，保护未保存单据/识别图先挂后存——与本地僵尸清理同口径）；
 *  ② 只清创建超过 24h 的（保护"附件先上传、行记录随后 push"的同轮同步窗口与未保存草稿）；
 *  ③ 回收站（voided_orders）快照里仍含该行 id 的不清（恢复单据时凭证要回来）。
 *
 *  调用点：/attachments/in-use 计算快照时 + 每日维护（App 0.17.547 起同步不再拉 in-use，
 *  必须有定时入口兜底）。 */
import { createStorage } from '../services/storage';
import { recordChange } from './changes';
import { expireSnapshots } from './snapshot';
import type { Env } from '../types';

export async function purgeDanglingLineRefs(env: Env): Promise<number> {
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
