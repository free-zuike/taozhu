/** 云备份 ZIP 归档包测试：buildBackupArchive（db.json + attachments/ 附件原始文件）与
 *  restoreBackupArchive（解包 → db.json 合并导入 + 附件写回存储端）；formatBackupName 兼容 .zip。 */
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { ensureSchema, resetSchemaState } from '../src/schema';
import { createFakeD1, fakeAssets, type FakeD1 } from './helpers/fake-d1';
import { buildBackupArchive, restoreBackupArchive, restoreBackupByKey, failStaleRuns, formatBackupName, BACKUP_PREFIX, exportTablePages } from '../src/services/backup-core';

/** 内存 R2Bucket mock（对齐 attachments.test.ts） */
class FakeBucket {
  private store = new Map<string, { bytes: Uint8Array }>();
  async put(key: string, value: BodyInit) {
    const bytes = new Uint8Array(await new Response(value).arrayBuffer());
    this.store.set(key, { bytes });
    return {} as R2Object;
  }
  async get(key: string) {
    const o = this.store.get(key);
    if (!o) return null;
    return new R2TestObject(o.bytes) as unknown as R2ObjectBody;
  }
  async getRange(key: string, offset: number, length: number) {
    const o = this.store.get(key);
    if (!o) return null;
    return { body: new Response(o.bytes.slice(offset, offset + length)).body! };
  }
  // 兼容两种调用形态：AttachmentStorage 适配器 list(prefix) 与原生 R2Bucket list({prefix})
  // ——备份核心按适配器接口调用（前缀为第一个参数），此前只有对象形态导致前缀被无视
  async list(opts?: { prefix?: string } | string) {
    const prefix = typeof opts === 'string' ? opts : opts?.prefix ?? '';
    return {
      objects: [...this.store.keys()].filter((k) => k.startsWith(prefix)).map((k) => ({
        key: k, size: this.store.get(k)!.bytes.byteLength, uploaded: new Date(),
      })),
      truncated: false,
    } as R2Objects;
  }
  async delete(key: string) {
    this.store.delete(key);
  }
}
class R2TestObject {
  constructor(private bytes: Uint8Array) {}
  get size() { return this.bytes.byteLength; }
  get uploaded() { return new Date(); }
  get httpEtag() { return 'test-etag'; }
  get body() {
    const bytes = this.bytes;
    return new ReadableStream<Uint8Array>({
      start(controller) { controller.enqueue(bytes); controller.close(); },
    });
  }
  writeHttpMetadata(headers: Headers) { headers.set('content-type', 'image/jpeg'); }
}

const store = new FakeBucket();
let db: FakeD1;

beforeEach(async () => {
  resetSchemaState();
  db = await createFakeD1();
  await ensureSchema(db as never);
});

describe('云备份 ZIP 归档包（附件以原始文件入包）', () => {
  it('buildBackupArchive 生成 backup-*.zip：含 db.json + attachments/ 附件原始字节', async () => {
    // 造数据 + 附件（引用行 + 存储端文件）
    await db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind('c-1', 'A店').run();
    const photo = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
    await store.put('taozhu/images/attachments/md5abc.jpg', photo);
    await db.prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES ('sale:s-1:taozhu/images/attachments/md5abc.jpg', 'sale', 's-1', 'taozhu/images/attachments/md5abc.jpg', 'md5abc')",
    ).run();

    const r = await buildBackupArchive(db, store);
    expect(r.status).toBe('succeeded');
    expect(r.key).toMatch(/^taozhu\/backups\/backup-.*\.zip$/);
    expect(r.size).toBeGreaterThan(0);
    expect(r.tables.total).toBeGreaterThan(0);
    expect(r.attachments).toEqual({ total: 1, ok: 1, failed: 0 });

    // 解包校验：db.json 有数据、attachments/ 附件字节一致（r.key 是逻辑名，实际对象为 part1）
    const stamp = r.key.slice(BACKUP_PREFIX.length).replace(/\.zip$/, '');
    const obj = await store.get(`${BACKUP_PREFIX}${stamp}.part1.zip`);
    expect(obj).not.toBeNull();
    const zipBytes = new Uint8Array(await new Response(obj!.body).arrayBuffer());
    const { ZipReader, BlobReader, TextWriter, Uint8ArrayWriter } = await import('@zip.js/zip.js');
    const reader = new ZipReader(new BlobReader(new Blob([zipBytes])));
    const entries = await reader.getEntries();
    const names = entries.map((e) => e.filename);
    expect(names).toContain('db.json');
    expect(names).toContain('meta.json');
    expect(names).toContain('attachments/taozhu/images/attachments/md5abc.jpg');
    let dbJson: string | null = null;
    let attBytes: Uint8Array | null = null;
    for (const e of entries) {
      if (e.filename === 'db.json') {
        dbJson = await (e as { getData(w: unknown): Promise<unknown> }).getData(new TextWriter()) as string;
      } else if (e.filename.startsWith('attachments/')) {
        attBytes = await (e as { getData(w: unknown): Promise<unknown> }).getData(new Uint8ArrayWriter()) as Uint8Array;
      }
    }
    expect(dbJson).toContain('A店');
    expect(attBytes).toEqual(photo);
    await reader.close();
  });

  it('restoreBackupArchive 解包：db.json 合并导入 + 附件写回存储端', async () => {
    await db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind('c-1', 'A店').run();
    const photo = new Uint8Array([9, 8, 7, 6]);
    await store.put('taozhu/images/attachments/md5xyz.jpg', photo);
    await db.prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES ('sale:s-1:taozhu/images/attachments/md5xyz.jpg', 'sale', 's-1', 'taozhu/images/attachments/md5xyz.jpg', 'md5xyz')",
    ).run();
    const r = await buildBackupArchive(db, store);
    expect(r.status).toBe('succeeded');
    const stamp = r.key.slice(BACKUP_PREFIX.length).replace(/\.zip$/, '');
    const zipBytes = new Uint8Array(await new Response((await store.get(`${BACKUP_PREFIX}${stamp}.part1.zip`))!.body).arrayBuffer());

    // 模拟跨环境：清空存储端附件 → 从归档恢复（全新库）
    store.delete('taozhu/images/attachments/md5xyz.jpg');
    resetSchemaState(); // ensureSchema 有模块级已建短路，新库需先重置
    const db2 = await createFakeD1();
    await ensureSchema(db2 as never);
    const out = await restoreBackupArchive(db2, store, zipBytes);
    expect(out.ok).toBe(true);
    expect(out.ok).toBe(true);
    expect(out.total_inserted).toBeGreaterThan(0);
    expect(out.attachments).toBe(1);
    // 附件写回，字节一致
    const restored = await store.get('taozhu/images/attachments/md5xyz.jpg');
    expect(restored).not.toBeNull();
    const bytes = new Uint8Array(await new Response(restored!.body).arrayBuffer());
    expect(bytes).toEqual(photo);
    // 数据导入
    const clients = await db2.prepare("SELECT name FROM clients WHERE id = 'c-1'").all<{ name: string }>();
    expect(clients.results[0]?.name).toBe('A店');
  });

  it('restoreBackupArchive 支持存储端 key：按 range 流式解包（不整包读入）', async () => {
    await db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind('c-key', 'B店').run();
    const photo = new Uint8Array([1, 3, 5, 7, 9]);
    await store.put('taozhu/images/attachments/md5key.jpg', photo);
    await db.prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES ('sale:s-key:taozhu/images/attachments/md5key.jpg', 'sale', 's-key', 'taozhu/images/attachments/md5key.jpg', 'md5key')",
    ).run();
    const r = await buildBackupArchive(db, store);
    expect(r.status).toBe('succeeded');
    store.delete('taozhu/images/attachments/md5key.jpg');
    resetSchemaState();
    const db2 = await createFakeD1();
    await ensureSchema(db2 as never);
    // 传分卷对象 key（不是 bytes）：走 R2 range Reader 随机读，附件逐条写回
    const stamp = r.key.slice(BACKUP_PREFIX.length).replace(/\.zip$/, '');
    const out = await restoreBackupArchive(db2, store, `${BACKUP_PREFIX}${stamp}.part1.zip`);
    expect(out.ok).toBe(true);
    expect(out.attachments).toBe(1);
    const restored = await store.get('taozhu/images/attachments/md5key.jpg');
    expect(new Uint8Array(await new Response(restored!.body).arrayBuffer())).toEqual(photo);
  });

  it('多分卷：附件跨卷（partTargetBytes 小值触发）+ restoreBackupByKey 按 stamp 聚合恢复', async () => {
    await db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind('c-mp', '多卷店').run();
    const atts = ['md5mp1', 'md5mp2', 'md5mp3', 'md5mp4'];
    for (let i = 0; i < atts.length; i++) {
      const k = `taozhu/images/attachments/${atts[i]}.jpg`;
      await store.put(k, new Uint8Array(64).fill(i + 1));
      await db.prepare(
        "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 's-mp', ?, ?)",
      ).bind(`sale:s-mp:${k}`, k, atts[i]).run();
    }
    // 每卷目标 200 字节：db.json 单独占第 1 卷，附件被切到后续卷（v0.17.542 分卷机制）。
    // bjStamp 毫秒精度：等 5ms 避免与前一个用例的备份同 stamp（生产中日备份+手动也不会毫秒级相撞）
    await new Promise((r2) => setTimeout(r2, 5));
    const r = await buildBackupArchive(db, store, { partTargetBytes: 200 });
    expect(r.status).toBe('succeeded');
    const stamp = r.key.slice(BACKUP_PREFIX.length).replace(/\.zip$/, '');
    const list = await store.list(`${BACKUP_PREFIX}${stamp}`);
    const parts = list.objects.filter((o) => o.key.includes('.part'));
    expect(parts.length).toBeGreaterThanOrEqual(2);
    // 恢复：删光附件与库 → 按逻辑名（{stamp}.zip）聚合恢复全部卷
    for (const a of atts) store.delete(`taozhu/images/attachments/${a}.jpg`);
    resetSchemaState();
    const db2 = await createFakeD1();
    await ensureSchema(db2 as never);
    const out = await restoreBackupByKey(db2, store, r.key.slice(BACKUP_PREFIX.length));
    expect(out.ok).toBe(true);
    expect(out.attachments).toBe(atts.length);
    expect(out.total_inserted).toBeGreaterThan(0);
    for (let i = 0; i < atts.length; i++) {
      const got = await store.get(`taozhu/images/attachments/${atts[i]}.jpg`);
      expect(new Uint8Array(await new Response(got!.body).arrayBuffer())).toEqual(new Uint8Array(64).fill(i + 1));
    }
    const clients = await db2.prepare("SELECT name FROM clients WHERE id = 'c-mp'").all<{ name: string }>();
    expect(clients.results[0]?.name).toBe('多卷店');
  });

  it('failStaleRuns：超 15 分钟的 running 标记失败（卡死自愈），15 分钟内的不动', async () => {
    const stale = new Date(Date.now() - 20 * 60_000).toISOString();
    const fresh = new Date().toISOString();
    await db.prepare(
      "INSERT INTO backup_runs (id, status, started_at, message, log_text) VALUES ('R-stale', 'running', ?, '', ''), ('R-fresh', 'running', ?, '', '')",
    ).bind(stale, fresh).run();
    await failStaleRuns(db);
    const rows = await db.prepare('SELECT id, status, finished_at FROM backup_runs ORDER BY id').all<{ id: string; status: string; finished_at: string | null }>();
    const stale1 = rows.results.find((x) => x.id === 'R-stale');
    const fresh1 = rows.results.find((x) => x.id === 'R-fresh');
    expect(stale1?.status).toBe('failed');
    expect(stale1?.finished_at).toBeTruthy();
    expect(fresh1?.status).toBe('running');
  });

  it('formatBackupName 兼容 .zip / .json 后缀与旧格式', () => {
    expect(formatBackupName('backup-20261022-150505123.zip')).toBe('2026-10-22 15:05:05');
    expect(formatBackupName('backup-20261022-150505123.json')).toBe('2026-10-22 15:05:05');
    expect(formatBackupName('backup-2026-09-18.json')).toBe('2026-09-18');
    expect(formatBackupName('backup-2026-09-18')).toBe('2026-09-18');
    expect(formatBackupName('unknown-name')).toBe('unknown-name');
  });

  it('buildBackupArchive 带 runId/onLog：backup_runs 从 running 收尾为 succeeded 且日志落库', async () => {
    await db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind('c-1', 'A店').run();
    const photo = new Uint8Array([1, 2, 3]);
    await store.put('taozhu/images/attachments/md5run.jpg', photo);
    await db.prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES ('sale:s-1:taozhu/images/attachments/md5run.jpg', 'sale', 's-1', 'taozhu/images/attachments/md5run.jpg', 'md5run')",
    ).run();
    const logs: string[] = [];
    // DO 流程=先建 running 记录再打包（单测模拟同序）
    await db.prepare(
      "INSERT INTO backup_runs (id, status, started_at, message, log_text) VALUES ('RUN1', 'running', '2026-10-22T00:00:00.000Z', '开始备份…', '')",
    ).run();
    const r = await buildBackupArchive(db, store, {
      runId: 'RUN1',
      onLog: (line) => logs.push(line),
    });
    expect(r.status).toBe('succeeded');
    expect(logs.length).toBeGreaterThanOrEqual(3); // 数据导出/打包完成/已写入…
    expect(logs.some((l) => l.includes('归档打包完成'))).toBe(true);
    const row = await db.prepare("SELECT status, message, file_name, size FROM backup_runs WHERE id = 'RUN1'").first<{
      status: string; message: string; file_name: string; size: number;
    }>();
    expect(row?.status).toBe('succeeded');
    expect(row?.file_name).toMatch(/\.zip$/);
    expect(row?.size).toBeGreaterThan(0);
    // backup_runs 不计入业务表（不随备份导出）
    const tables = await (await import('../src/services/backup-core')).listBusinessTables(db);
    expect(tables).not.toContain('backup_runs');
  });

  it('exportTablePages：>1000 行走 rowid keyset 分页，不重不漏且剥离游标列', async () => {
    const TOTAL = 1234;
    await db.prepare('DELETE FROM clients').run();
    const stmts = [];
    for (let i = 0; i < TOTAL; i++) {
      stmts.push(db.prepare('INSERT INTO clients (id, name) VALUES (?, ?)').bind(`c-${i}`, `店${i}`));
    }
    for (let i = 0; i < stmts.length; i += 200) await db.batch(stmts.slice(i, i + 200));

    const sqls: string[] = [];
    const orig = db.prepare.bind(db);
    const spy = vi.spyOn(db, 'prepare').mockImplementation(((sql: string) => {
      sqls.push(sql);
      return orig(sql);
    }) as typeof db.prepare);
    let rows: Array<Record<string, unknown>>;
    try {
      rows = await exportTablePages(db as never, 'clients') as Array<Record<string, unknown>>;
    } finally {
      spy.mockRestore();
    }

    expect(rows).toHaveLength(TOTAL);
    expect(Object.keys(rows[0])).not.toContain('__tz_rid'); // db.json 行结构与旧版一致
    expect(rows[0]).toMatchObject({ id: 'c-0', name: '店0' });
    expect(rows.at(-1)).toMatchObject({ id: `c-${TOTAL - 1}` });
    expect(new Set(rows.map((r) => r.id)).size).toBe(TOTAL);
    const pageSqls = sqls.filter((s) => /FROM clients WHERE rowid > \?/i.test(s));
    expect(pageSqls.length).toBeGreaterThan(1); // 确实跨了多页
    expect(pageSqls.some((s) => /OFFSET/i.test(s))).toBe(false); // 不再用 O(n²) 的 OFFSET 分页
  });
});
