/** 备份核心逻辑（纯函数，供 Worker 路由与 Durable Object 打包共用，无路由依赖）。
 *  备份产物 = ZIP 归档包（对齐 beecount 方案：数据 + 附件以原始文件流式入包，无 base64 内嵌
 *  JSON 的大小上限问题）：
 *    - meta.json          元信息（exported_at / app_version）
 *    - db.json            全库业务表数据（{exported_at, data}，恢复合并导入）
 *    - attachments/<key>  附件原始文件（key 与 attachment_refs.file_key 一致，恢复写回存储端）
 *  手动导出 JSON（GET /backup）仍保留：轻量存档/对账用，附件总大小 ≤ 上限时内嵌 base64。 */
import type { Env } from '../types';
import { createStorage, type AttachmentStorage } from './storage';
import { APP_VERSION } from '../version';
import { expireSnapshots } from '../lib/snapshot';

/** 备份排除表（内部/运行时，非业务数据）：login_attempts 限流/登录防爆破、schema_meta 建表标记、
 *  sync_changes 变更流(恢复后由 fullSync 重建，导入会导致客户端重放旧游标)、audit_logs 操作审计（量大且可再生成）、
 *  backup_runs 备份运行状态（运行时数据，不随备份导出）
 */
const EXCLUDED_TABLES = new Set(['login_attempts', 'schema_meta', 'sync_changes', 'audit_logs', 'backup_runs']);

/// 动态枚举全部业务表（参考 sqlite_master 全量 - 内部表），不再硬编码——
/// 新增表（价格组/分享/账号/设备…）自动纳入备份，杜绝"备份不全"
export async function listBusinessTables(db: D1Database): Promise<string[]> {
  const r = await db.prepare(
    `SELECT name FROM sqlite_master WHERE type = 'table'
       AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '_cf_%' AND name NOT LIKE 'd1_%'
     ORDER BY name`,
  ).all<{ name: string }>();
  return (r.results || []).map((x) => x.name).filter((n) => !EXCLUDED_TABLES.has(n));
}

/// 分页拉取单表（LIMIT 1000）：一次性 SELECT * 全表在大库超 Worker 内存/CPU → 503
/// rows_read 关键：不能用 LIMIT/OFFSET——SQLite 每页都要重新扫描并跳过前 N 行，
/// 10 万行表分 100 页累计读约 500 万行（O(n²)），是定时备份烧穿 D1 读取额度的主因。
/// 改用 rowid 游标（keyset）：每页只读自己的 1000 行，全表累计 O(n)，且并发写入不重不漏。
/// 所有业务表都是普通 rowid 表（schema 无 WITHOUT ROWID）；__tz_rid 只作游标，导出前剥离，
/// 保证 db.json 行结构与旧版逐列一致（恢复端按列名 INSERT OR IGNORE）。
export async function exportTablePages(db: D1Database, table: string): Promise<unknown[]> {
  const rows: unknown[] = [];
  let lastRowId = 0;
  for (;;) {
    const r = await db.prepare(
      `SELECT rowid AS __tz_rid, * FROM ${table} WHERE rowid > ? ORDER BY rowid LIMIT 1000`,
    ).bind(lastRowId).all();
    const page = r.results as Array<Record<string, unknown>>;
    for (const row of page) {
      const { __tz_rid, ...rest } = row;
      lastRowId = Number(__tz_rid);
      rows.push(rest);
    }
    if (page.length < 1000) break;
  }
  return rows;
}

/// 导入顺序权重：父表(被引用)在前、子表在后，剩余表按字母序（动态枚举——新增表自动插入尾部不阻塞恢复）
const IMPORT_ORDER = [
  'categories', 'clients', 'items', 'item_prices', 'price_groups', 'item_group_prices',
  'sale_items', 'purchase_items', 'payments', 'settings', 'payment_accounts', 'stocks',
  'users', 'devices', 'share_links', 'attachment_refs',
] as const;

/// 按导入权重排序（未列入权重的新表按字母序追加在末尾）
async function sortImportTables(db: D1Database, data: Record<string, unknown[]>): Promise<string[]> {
  const names = Object.keys(data);
  const known = IMPORT_ORDER.filter((t) => names.includes(t));
  const rest = names.filter((n) => !(IMPORT_ORDER as readonly string[]).includes(n)).sort();
  const tables = [...known, ...rest];
  // 生产库可能因老版本缺表/导入包含且表存在才恢复——过滤掉当前库不存在的表
  const all = new Set(await listBusinessTables(db));
  return tables.filter((t) => all.has(t));
}

/// 合并导入备份数据（逐表逐行 INSERT OR IGNORE；JSON 导入与 ZIP 恢复共用）
/// 附件文件随备份内嵌：env 提供时写回存储端（恢复后附件本体在，不再是空引用）
export async function importBackupData(
  db: D1Database,
  data: Record<string, Record<string, unknown>[]>,
  env?: Env,
): Promise<{ report: Record<string, { inserted: number; skipped: number }>; total_inserted: number }> {
  const report: Record<string, { inserted: number; skipped: number }> = {};
  let totalInserted = 0;
  const order = await sortImportTables(db, data);
  for (const t of order) {
    const rows = data[t];
    if (!Array.isArray(rows)) continue;
    let inserted = 0;
    let skipped = 0;
    for (const row of rows) {
      if (!row || typeof row !== 'object' || !('id' in row)) {
        skipped++;
        continue;
      }
      const cols = Object.keys(row).filter((k) => /^[a-zA-Z_][a-zA-Z0-9_]*$/.test(k));
      if (cols.length === 0) {
        skipped++;
        continue;
      }
      const sql = `INSERT OR IGNORE INTO ${t} (${cols.join(',')}) VALUES (${cols.map(() => '?').join(',')})`;
      try {
        const r = await db.prepare(sql).bind(...cols.map((k) => row[k])).run();
        if ((r.meta.changes ?? 0) > 0) {
          inserted++;
          totalInserted++;
        } else {
          skipped++;
        }
      } catch {
        skipped++;
      }
    }
    report[t] = { inserted, skipped };
  }
  // 附件：JSON 备份为内嵌清单（{key,data}，有 data 才写回存储端——跨环境导入/旧备份留底）
  if (env) {
    const files = data['__attachments'];
    if (Array.isArray(files)) {
      const store = createStorage(env);
      let restored = 0;
      const list = files as Array<{ key?: string; data?: string }>;
      const putOne = async (f: { key?: string; data?: string }): Promise<boolean> => {
        const key = f?.key;
        if (!key) return false;
        if (!f.data) return true; // 引用模式：本体已在存储端，无需重传
        try {
          const bin = atob(f.data);
          const bytes = Uint8Array.from(bin, (c) => c.charCodeAt(0));
          await store.put(key, bytes, 'application/octet-stream');
          return true;
        } catch (_) {
          return false;
        }
      };
      for (let i = 0; i < list.length; i += 6) {
        const batch = await Promise.all(list.slice(i, i + 6).map(putOne));
        restored += batch.filter(Boolean).length;
      }
      report['__attachments'] = { inserted: restored, skipped: list.length - restored };
      totalInserted += restored;
    }
  }
  // 恢复逐表 INSERT OR IGNORE，不经过 recordChange → 变更流游标不变，版本化快照会误判「数据没变」。
  // 主动清空，让下一次面板/库存请求立即重算（否则要等各快照自己的 TTL：
  // 默认 60s、库存 5 分钟、建议阈值 24 小时，恢复后库存必须立刻准确）。
  await expireSnapshots(db);
  return { report, total_inserted: totalInserted };
}

/** 备份文件前缀（与附件同库同 R2，走 createStorage 工厂——STORAGE_DRIVER 可切换备份端） */
export const BACKUP_PREFIX = 'taozhu/backups/backup-';

// 自动备份保留份数（settings 表 key）：用户可配置（1-90），默认 14
export const KEY_BACKUP_KEEP = 'backup_keep';
export const DEFAULT_BACKUP_KEEP = 14;

export async function getBackupKeep(db: D1Database): Promise<number> {
  const row = await db.prepare('SELECT value FROM settings WHERE key = ?').bind(KEY_BACKUP_KEEP).first<{ value: string }>();
  const n = Number((row?.value ?? '').trim());
  return Number.isInteger(n) && n >= 1 && n <= 90 ? n : DEFAULT_BACKUP_KEEP;
}

/// 把超时未完成的 running 运行标记为失败：DO 被平台杀死（OOM/重启）时异常来不及写库，
/// 记录会永久停在 'running'（「我的」页一直显示"正在备份…"）。新备份开始时自愈存量卡死记录。
export async function failStaleRuns(db: D1Database): Promise<void> {
  try {
    await db.prepare(
      "UPDATE backup_runs SET status = 'failed', message = '备份中断（超时未完成，可能被平台重启），请重试', finished_at = ? WHERE status = 'running' AND started_at < ?",
    ).bind(new Date().toISOString(), new Date(Date.now() - 15 * 60_000).toISOString()).run();
  } catch (_) {}
}

/// 北京时间戳（YYYYMMDD-HHMMSSmmm），备份文件名唯一（定时/手动/同秒均不覆盖）
export function bjStamp(d: Date): string {
  const b = new Date(d.getTime() + 8 * 3600 * 1000);
  const p = (n: number) => String(n).padStart(2, '0');
  return `${b.getUTCFullYear()}${p(b.getUTCMonth() + 1)}${p(b.getUTCDate())}-${p(b.getUTCHours())}${p(b.getUTCMinutes())}${p(b.getUTCSeconds())}${String(b.getUTCMilliseconds()).padStart(3, '0')}`;
}

/// 备份文件名统一显示：backup-2026-09-18 → 2026-09-18；backup-20260918-150505123.zip/json → 2026-09-18 15:05:05
export function formatBackupName(name: string): string {
  const clean = name.replace(/^backup-/, '').replace(/\.(json|zip)$/, '');
  const old = /^(\d{4})-(\d{2})-(\d{2})$/.exec(clean);
  if (old) return `${old[1]}-${old[2]}-${old[3]}`;
  const now = /^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})\d{3}$/.exec(clean);
  if (now) return `${now[1]}-${now[2]}-${now[3]} ${now[4]}:${now[5]}:${now[6]}`;
  return name;
}

/** Uint8Array → base64（分段拼接，防 String.fromCharCode.apply 参数栈溢出） */
function bytesToBase64(bytes: Uint8Array): string {
  let bin = '';
  const CHUNK = 0x8000;
  for (let i = 0; i < bytes.length; i += CHUNK) {
    bin += String.fromCharCode(...bytes.subarray(i, i + CHUNK));
  }
  return btoa(bin);
}

/// 手动导出（GET /backup）附件内嵌上限：全量 base64 内嵌使备份 JSON 巨大 → Worker stringify
/// 内存/CPU 超限 503（用户曾报"备份 503"根因）。附件总大小 ≤ 上限才内嵌本体；超出仅引用清单。
const MAX_ATTACHMENT_EMBED_BYTES = 12 * 1024 * 1024;

/// 导出附件（手动导出 JSON 用）：总大小 ≤ 上限 → 内嵌本体 [{key, data(base64), size}]（跨环境恢复附件不丢）；
/// 超出 → 只列引用 [{key, size}]（同环境恢复仍完整），返回 omitted=true 供前端提示。
async function exportAttachments(env: Env): Promise<{
  files: Array<{ key: string; data?: string; size: number }>;
  count: number;
  bytes: number;
  embedded: boolean;
}> {
  const refs = await env.DB.prepare('SELECT DISTINCT file_key AS key FROM attachment_refs').all<{ key: string }>();
  const keys = refs.results.map((r) => r.key).filter((k): k is string => !!k);
  if (keys.length === 0) return { files: [], count: 0, bytes: 0, embedded: false };
  const store = createStorage(env);
  // 先汇总物理大小：超上限直接引用清单（不读内容，省内存防 503）
  const sizes = new Map<string, number>();
  let total = 0;
  for (let i = 0; i < keys.length; i += 100) {
    const part = keys.slice(i, i + 100);
    const groups = await Promise.all(part.map((k) => store.list(k)));
    for (let j = 0; j < part.length; j++) {
      const size = groups[j].objects[0]?.size ?? 0;
      sizes.set(part[j], size);
      total += size;
    }
  }
  if (total > MAX_ATTACHMENT_EMBED_BYTES) {
    return {
      files: keys.map((k) => ({ key: k, size: sizes.get(k) ?? 0 })),
      count: keys.length, bytes: total, embedded: false,
    };
  }
  // 读本体内嵌（并发 6 防存储端限流；单个失败降级为引用，不中断整体导出）
  const files: Array<{ key: string; data?: string; size: number }> = [];
  const one = async (k: string) => {
    try {
      const obj = await store.get(k);
      if (!obj) { files.push({ key: k, size: sizes.get(k) ?? 0 }); return; }
      const buf = await new Response(obj.body).arrayBuffer();
      files.push({ key: k, data: bytesToBase64(new Uint8Array(buf)), size: buf.byteLength });
    } catch {
      files.push({ key: k, size: sizes.get(k) ?? 0 });
    }
  };
  for (let i = 0; i < keys.length; i += 6) {
    await Promise.all(keys.slice(i, i + 6).map(one));
  }
  return { files, count: keys.length, bytes: total, embedded: true };
}

/// 导出全部业务表数据（手动导出 GET /backup）：附件总大小 ≤ 上限时内嵌本体（{key, data}），
/// 超出保持引用清单。返回 {data, attachments:{count,bytes,embedded}} 供响应提示。
export async function exportAllData(db: D1Database, env?: Env): Promise<{
  data: Record<string, unknown[]>;
  attachments: { count: number; bytes: number; embedded: boolean };
  /** 附件导出失败的原因；存在即表示这份 JSON 备份不含附件，不可当作完整备份 */
  attachment_error?: string;
}> {
  const data: Record<string, unknown[]> = {};
  const tables = await listBusinessTables(db);
  for (const t of tables) {
    data[t] = await exportTablePages(db, t);
  }
  let attachments = { count: 0, bytes: 0, embedded: false };
  let attachmentError: string | undefined;
  if (env) {
    try {
      const att = await exportAttachments(env);
      if (att.files.length > 0) data['__attachments'] = att.files;
      attachments = { count: att.count, bytes: att.bytes, embedded: att.embedded };
    } catch (e) {
      // 原先静默吞掉，用户会以为备份完整、实际丢了全部附件。显式标记并返回错误字段。
      attachmentError = e instanceof Error ? e.message : '附件导出失败';
      data['__attachment_export_failed'] = [attachmentError];
    }
  }
  return { data, attachments, attachment_error: attachmentError };
}

/** 云备份归档结果（POST /backup/now 与定时共用返回形态） */
export interface BackupArchiveResult {
  key: string;
  size: number;
  status: 'succeeded' | 'failed';
  message: string;
  tables: { total: number; ok: number; failed: string[] };
  attachments: { total: number; ok: number; failed: number };
}

/// buildBackupArchive 可选参数：runId=备份运行记录 id（提供则同时写 backup_runs 状态/日志，前端可查进行中/成功/失败）；
/// partTargetBytes=每卷目标字节数（默认 16MB；测试用小值触发多卷）
export interface BuildBackupOptions {
  runId?: string;
  onLog?: (line: string) => void;
  partTargetBytes?: number;
}

/// 备份键 → 逻辑备份标识（stamp）：'xxx.part1.zip'/'xxx.zip'/'xxx.json' → 'xxx'
export function backupStampOf(name: string): string {
  return name.replace(/\.part\d+\.zip$/, '').replace(/\.zip$/, '').replace(/\.json$/, '');
}

/// 云备份：生成 ZIP 归档包（meta.json + db.json + attachments/ 附件原始文件）写入存储端，
/// 清理超保留份数。在 Durable Object（30s CPU 预算）内调用——附件多时 Worker 10ms CPU
/// 限制会超（对齐参考项目：打包放 DO，绕开 Worker 限制）。
/// 分卷（v0.17.542）：R2 put 不接受未知长度的普通流——TransformStream 的 readable 会被
/// workerd 在隔离内存里整包缓冲，跨过 DO 128MB 上限时进程被直接杀死（异常都来不及抛），
/// 表现为 backup_runs 永久 'running'（12-16 起 3 次备份全卡）。改为每卷 ~16MB 用 BlobWriter
/// 在内存构建、以 Blob（已知长度）put，峰值内存受控；恢复端按 stamp 聚合多卷（见 restoreBackupByKey）。
export async function buildBackupArchive(
  db: D1Database,
  store: AttachmentStorage,
  opts?: BuildBackupOptions,
): Promise<BackupArchiveResult> {
  const log = opts?.onLog;
  const runId = opts?.runId;
  /// 运行状态写库（best-effort，不阻塞打包）
  const touch = async (status: 'running' | 'succeeded' | 'failed', message: string, extra?: { file_name?: string; size?: number; finished?: boolean }) => {
    if (!runId) return;
    try {
      await db.prepare(
        `UPDATE backup_runs SET status = ?, message = ?, finished_at = COALESCE(finished_at, ?),
           file_name = COALESCE(?, file_name), size = COALESCE(?, size) WHERE id = ?`,
      ).bind(status, message, extra?.finished ? new Date().toISOString() : '', extra?.file_name ?? '', extra?.size ?? '', runId).run();
    } catch (_) {}
  };
  const keep = await getBackupKeep(db);
  log?.('开始备份：读取数据…');
  // 1) 导出各表：单表失败不中断（收集 failed 表清单）
  const tables = await listBusinessTables(db);
  const data: Record<string, unknown[]> = {};
  const failedTables: string[] = [];
  for (const t of tables) {
    try {
      data[t] = await exportTablePages(db, t);
    } catch {
      failedTables.push(t);
    }
  }
  log?.(`数据导出完成：${tables.length} 张表${failedTables.length ? `（${failedTables.length} 张失败）` : ''}`);
  // 2) 附件清单（DISTINCT file_key；物理文件在存储端，恢复时按 key 写回）
  const refs = await db.prepare('SELECT DISTINCT file_key AS key FROM attachment_refs').all<{ key: string }>();
  const keys = refs.results.map((r) => r.key).filter((k): k is string => !!k);
  log?.(`附件 ${keys.length} 个，开始打包…`);
  // 3) 分卷打包：每卷内存构建（BlobWriter）→ 已知长度 put；卷满（或附件过大跨卷）即落盘
  const { ZipWriter, BlobWriter } = await import('@zip.js/zip.js');
  const stamp = bjStamp(new Date());
  const key = `${BACKUP_PREFIX}${stamp}.zip`; // 逻辑键（列表/恢复入口）；实际对象为 {stamp}.partN.zip
  const PART_TARGET = opts?.partTargetBytes ?? 16 * 1024 * 1024;
  const now = new Date().toISOString();
  const metaBlob = new Blob([JSON.stringify({ schemaVersion: 1, appVersion: APP_VERSION, exported_at: now }, null, 2)], { type: 'application/json' });
  const dbBlob = new Blob([JSON.stringify({ exported_at: now, data })], { type: 'application/json' });
  const parts: string[] = [];
  let written = 0;
  let attOk = 0;
  const attFailed: string[] = [];
  let zipWriter: InstanceType<typeof ZipWriter> | null = null;
  let blobWriter: InstanceType<typeof BlobWriter> | null = null;
  let partBytes = 0;
  let partIdx = 0;
  const openPart = () => {
    partIdx += 1;
    blobWriter = new BlobWriter();
    zipWriter = new ZipWriter(blobWriter, { useWebWorkers: false });
  };
  const closePart = async (): Promise<void> => {
    if (!zipWriter) return;
    await zipWriter.close();
    const blob = await blobWriter!.getData();
    const partKey = `${BACKUP_PREFIX}${stamp}.part${partIdx}.zip`;
    try {
      await store.put(partKey, blob, 'application/zip'); // Blob 已知长度：R2 直接落盘，无未知长流缓冲
      parts.push(partKey);
      written += blob.size;
    } catch (e) {
      throw new Error(`上传分卷失败（第 ${partIdx} 卷）：${(e as Error).message}`);
    } finally {
      zipWriter = null;
      blobWriter = null;
      partBytes = 0;
    }
  };
  try {
    openPart();
    await zipWriter!.add('meta.json', metaBlob.stream());
    await zipWriter!.add('db.json', dbBlob.stream());
    partBytes = metaBlob.size + dbBlob.size;
    for (const k of keys) {
      try {
        const obj = await store.get(k);
        if (!obj) {
          attFailed.push(k);
          continue;
        }
        if (partBytes > 0 && partBytes + obj.size > PART_TARGET) {
          await closePart();
          openPart();
        }
        await zipWriter!.add(`attachments/${k}`, obj.body);
        partBytes += obj.size;
        attOk++;
      } catch {
        attFailed.push(k);
      }
    }
    await closePart();
  } catch (e) {
    const message = (e as Error).message || '备份打包失败';
    log?.(message);
    await touch('failed', message, { finished: true });
    // 半成品分卷清理：留下不完整的一组会卡住列表与恢复
    for (const p of parts) await store.delete(p).catch(() => {});
    return {
      key, size: 0, status: 'failed', message,
      tables: { total: tables.length, ok: tables.length - failedTables.length, failed: failedTables },
      attachments: { total: keys.length, ok: attOk, failed: attFailed.length },
    };
  }
  log?.(`归档打包完成：${(written / 1048576).toFixed(2)} MB · ${parts.length} 卷`);
  log?.(`已写入存储端：${key.slice(BACKUP_PREFIX.length)}`);
  // 5) 清理超保留份数（按 stamp 分组；失败不改变备份结果，best-effort）
  try {
    const list = await store.list(BACKUP_PREFIX);
    const byStamp = new Map<string, string[]>();
    for (const o of list.objects) {
      const s = backupStampOf(o.key.slice(BACKUP_PREFIX.length));
      const arr = byStamp.get(s) ?? [];
      arr.push(o.key);
      byStamp.set(s, arr);
    }
    const ordered = [...byStamp.keys()].sort();
    const keepSet = new Set(ordered.slice(-keep));
    for (const [s, ks] of byStamp) {
      if (!keepSet.has(s)) for (const k of ks) await store.delete(k);
    }
  } catch {}
  // 6) 汇总状态
  const tableOk = failedTables.length === 0;
  const attOkAll = attFailed.length === 0;
  const status: 'succeeded' | 'failed' = tableOk && attOkAll ? 'succeeded' : 'failed';
  const message = tableOk && attOkAll
    ? `备份成功：${tables.length} 张表 · 附件 ${attOk} 个`
    : `备份不完整：${failedTables.length > 0 ? `表 <${failedTables.join(', ')}> ` : ''}${attFailed.length > 0 ? `附件 ${attFailed.length} 个读取失败` : ''}导出失败`;
  log?.(message);
  await touch(status, message, {
    finished: true,
    file_name: key.slice(BACKUP_PREFIX.length),
    size: written,
  });
  return {
    key, size: written, status, message,
    tables: { total: tables.length, ok: tables.length - failedTables.length, failed: failedTables },
    attachments: { total: keys.length, ok: attOk, failed: attFailed.length },
  };
}

/// 从 ZIP 归档包恢复：解包 → db.json 合并导入 D1 + attachments/* 写回存储端（key 与引用表一致）。
/// source 为存储端 key 时用 R2 range 随机读（ZipReader 只读中央目录/条目片段，不把整个 zip
/// 读进内存）；为 Uint8Array 时走内存 Blob（测试/旧调用）。附件逐条读出即写回，不累积全部附件。
export async function restoreBackupArchive(
  db: D1Database,
  store: AttachmentStorage,
  source: Uint8Array | string,
  opts?: { requireDb?: boolean },
): Promise<{ ok: boolean; error?: string; report?: Record<string, { inserted: number; skipped: number }>; total_inserted?: number; attachments?: number; attachment_failures?: number; warning?: string }> {
  const { ZipReader, BlobReader, TextWriter, Uint8ArrayWriter } = await import('@zip.js/zip.js');
  let data: Record<string, Record<string, unknown>[]> | null = null;
  let restored = 0;
  let attachmentFailures = 0;
  try {
    let reader: InstanceType<typeof ZipReader>;
    if (typeof source === 'string') {
      const obj = await store.get(source);
      if (!obj) return { ok: false, error: '备份不存在或已被清理' };
      // 自定义随机读 Reader：zip.js 解析中央目录/条目时按需读取字节范围，内存只保留当前块
      const readRange = async (index: number, length: number): Promise<Uint8Array> => {
        const part = await store.getRange(source, index, length);
        if (!part) throw new Error('备份读取失败');
        return new Uint8Array(await new Response(part.body).arrayBuffer());
      };
      const rangeReader = {
        size: obj.size,
        readUint8Array: readRange,
        // zip.js 解压条目时用 createReadable 拉流；默认实现不存在，需按 range 分块输出
        createReadable(options?: { offset?: number; size?: number; chunkSize?: number }): ReadableStream<Uint8Array> {
          const start = options?.offset ?? 0;
          const end = Math.min(obj.size, start + (options?.size ?? obj.size));
          const chunk = Math.max(64 * 1024, options?.chunkSize ?? 256 * 1024);
          let pos = start;
          return new ReadableStream<Uint8Array>({
            async pull(controller) {
              if (pos >= end) {
                controller.close();
                return;
              }
              try {
                const bytes = await readRange(pos, Math.min(chunk, end - pos));
                if (bytes.length === 0) {
                  controller.close();
                  return;
                }
                controller.enqueue(bytes);
                pos += bytes.length;
              } catch (e) {
                controller.error(e);
              }
            },
          });
        },
      };
      reader = new ZipReader(rangeReader as never);
    } else {
      reader = new ZipReader(new BlobReader(new Blob([source])));
    }
    const entries = await reader.getEntries();
    for (const entry of entries) {
      const e = entry as { filename: string; getData(w: unknown): Promise<unknown> };
      if (e.filename === 'db.json') {
        const text = await e.getData(new TextWriter()) as string;
        const parsed = JSON.parse(text) as { data?: Record<string, Record<string, unknown>[]> };
        data = parsed.data ?? null;
      } else if (e.filename.startsWith('attachments/')) {
        // 逐条读→立即写回：不把几百个附件同时留在 DO 内存（此前 restore 也会 OOM）
        const bytes = await e.getData(new Uint8ArrayWriter()) as Uint8Array;
        const path = e.filename.slice('attachments/'.length);
        try {
          await store.put(path, bytes, 'application/octet-stream');
          restored++;
        } catch (_) {
          attachmentFailures++;
        }
      }
    }
    await reader.close();
  } catch (e) {
    console.error('[taozhu] restore zip failed', e);
    return { ok: false, error: '备份文件内容损坏（无法解包）' };
  }
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    // 分卷恢复（requireDb=false）：第 2+ 卷只带附件，db.json 在第 1 卷
    if (opts?.requireDb === false) {
      return {
        ok: true, report: undefined, total_inserted: 0, attachments: restored,
        ...(attachmentFailures ? { attachment_failures: attachmentFailures } : {}),
      };
    }
    return { ok: false, error: '备份文件缺少 db.json' };
  }
  const { report, total_inserted } = await importBackupData(db, data);
  // 数据已写入但附件缺失是静默的不一致（引用行在、文件不在）；必须显式返回失败数与警告
  return {
    ok: true, report, total_inserted, attachments: restored,
    ...(attachmentFailures ? {
      attachment_failures: attachmentFailures,
      warning: `${attachmentFailures} 个附件写回失败：数据已恢复，但这些凭证文件缺失，请重新上传`,
    } : {}),
  };
}

/// 按逻辑备份名恢复（多卷聚合入口，DO /restore 与测试共用）：
/// name = '{stamp}.zip'（列表逻辑名）| '{stamp}.partN.zip'（单卷）→ 列出同 stamp 全部分卷，
/// 按卷序逐个流式解包（第 1 卷含 db.json，后续卷只含附件），聚合统计。兼容旧版单文件 .zip。
export async function restoreBackupByKey(
  db: D1Database,
  store: AttachmentStorage,
  name: string,
): Promise<{ ok: boolean; error?: string; report?: Record<string, { inserted: number; skipped: number }>; total_inserted?: number; attachments?: number; attachment_failures?: number; warning?: string }> {
  const stamp = backupStampOf(name);
  if (!stamp) return { ok: false, error: '非法备份标识' };
  const list = await store.list(`${BACKUP_PREFIX}${stamp}`);
  // 按卷号数值排序（part10 的字符串序会排在 part2 前）；旧版单文件 '{stamp}.zip' 无卷号排最前
  const partIdx = (k: string) => Number(k.match(/\.part(\d+)\.zip$/)?.[1] ?? 0);
  const zipKeys = list.objects.map((o) => o.key)
    .filter((k) => k.endsWith('.zip'))
    .sort((a, b) => partIdx(a) - partIdx(b));
  if (zipKeys.length === 0) return { ok: false, error: '备份不存在或已被清理' };
  let attachments = 0;
  let attachmentFailures = 0;
  let totalInserted = 0;
  let report: Record<string, { inserted: number; skipped: number }> | undefined;
  for (let i = 0; i < zipKeys.length; i++) {
    const r = await restoreBackupArchive(db, store, zipKeys[i], { requireDb: i === 0 });
    if (!r.ok) return r;
    attachments += r.attachments ?? 0;
    attachmentFailures += r.attachment_failures ?? 0;
    totalInserted += r.total_inserted ?? 0;
    report = r.report ?? report;
  }
  return {
    ok: true, report, total_inserted: totalInserted, attachments,
    ...(attachmentFailures ? {
      attachment_failures: attachmentFailures,
      warning: `${attachmentFailures} 个附件写回失败：数据已恢复，但这些凭证文件缺失，请重新上传`,
    } : {}),
  };
}
