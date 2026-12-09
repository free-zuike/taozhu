/**
 * schema.sql（CI 部署时执行）与 schema.ts（ensureSchema）一致性测试：
 * ① schema.sql 能在全新库独立建出全部 11 张表
 * ② 建过的库再跑 ensureSchema 幂等（不抛错、不重复建）
 */
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { ensureSchema, resetSchemaState } from '../src/schema';
import { createFakeD1 } from './helpers/fake-d1';

const TABLES = [
  'users', 'clients', 'items', 'item_prices',
  'purchase_items', 'sale_items',
  'payments', 'settings', 'categories',
];

/** 把 schema.sql 拆成可逐条执行的语句（去注释、空行，按分号拆分） */
function statements(): string[] {
  const sql = readFileSync('src/schema.sql', 'utf8')
    .split('\n')
    .filter((l) => !l.trim().startsWith('--'))
    .join('\n');
  return sql.split(';').map((s) => s.trim()).filter((s) => s.length > 0);
}

/** 从 DDL 文本里抽取 CREATE TABLE / CREATE INDEX 的对象名（两处格式统一带 IF NOT EXISTS） */
function schemaObjects(text: string): { tables: Set<string>; indexes: Set<string> } {
  const tables = new Set<string>();
  const indexes = new Set<string>();
  for (const m of text.matchAll(/CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+(\w+)\s*\(/gi)) tables.add(m[1]);
  for (const m of text.matchAll(/CREATE\s+(?:UNIQUE\s+)?INDEX\s+IF\s+NOT\s+EXISTS\s+(\w+)\s+ON\s+\w+/gi)) indexes.add(m[1]);
  return { tables, indexes };
}

describe('schema.sql 完整建表与幂等', () => {
  it('schema.sql 能在空库建出全部核心表（含新表 categories/settings）', async () => {
    const db = await createFakeD1();
    for (const stmt of statements()) {
      await db.prepare(stmt).run();
    }
    for (const t of TABLES) {
      const row = await db.prepare(
        "SELECT name FROM sqlite_master WHERE type='table' AND name = ?",
      ).bind(t).first<{ name: string }>();
      expect(row, `表 ${t} 应已建出`).toBeTruthy();
    }
  });

  it('schema.sql 建过的库再跑 ensureSchema 幂等（不抛错）', async () => {
    const db = await createFakeD1();
    for (const stmt of statements()) {
      await db.prepare(stmt).run();
    }
    resetSchemaState();
    await expect(ensureSchema(db as never)).resolves.toBeUndefined();
    // 数据可用性抽查：categories 表可写读
    await db.prepare('INSERT INTO categories (id, type, name) VALUES (?, ?, ?)')
      .bind('c1', 'item', '蔬菜').run();
    const row = await db.prepare('SELECT name FROM categories WHERE id = ?').bind('c1').first<{ name: string }>();
    expect(row?.name).toBe('蔬菜');
  });

  it('schema.sql 重复执行幂等（IF NOT EXISTS）', async () => {
    const db = await createFakeD1();
    for (const stmt of statements()) {
      await db.prepare(stmt).run();
    }
    // 再执行一轮不报错
    for (const stmt of statements()) {
      await db.prepare(stmt).run();
    }
    const row = await db.prepare(
      "SELECT COUNT(*) AS cnt FROM sqlite_master WHERE type='table' AND name IN ('users','categories')",
    ).first<{ cnt: number }>();
    expect(row?.cnt).toBe(2);
  });

  it('并发冷启动迁移幂等：同一库并发 ensureSchema 不抛 duplicate column（回归 v0.17.90 500）', async () => {
    // 先完整迁移一次建出全部表（schema.sql 落后不含 payment_accounts，直接走 ensureSchema），
    // 再把 payment_accounts 还原成老结构（缺 bank_name/card_last_four）制造"缺列"场景
    const db = await createFakeD1();
    resetSchemaState();
    await ensureSchema(db as never);
    await db.prepare('DROP TABLE payment_accounts').run();
    await db.prepare('CREATE TABLE payment_accounts (id TEXT PRIMARY KEY, name TEXT NOT NULL, sort INTEGER NOT NULL DEFAULT 0)').run();
    // 清迁移标记：否则 ensureSchema 快检直接返回，不触发补列（模拟"老库缺列待迁移"）
    await db.prepare("DELETE FROM schema_meta WHERE key = 'schema_version'").run();
    resetSchemaState();
    // 同一库并发触发两次迁移：若 ALTER 竞争未被锁/幂等兜底，第二个会抛 duplicate column name
    await expect(Promise.all([
      ensureSchema(db as never),
      ensureSchema(db as never),
    ])).resolves.toBeDefined();
    // 迁移后列存在且数据可写读
    const cols = await db.prepare('PRAGMA table_info(payment_accounts)').all<{ name: string }>();
    expect(cols.results.map((c) => c.name)).toEqual(
      expect.arrayContaining(['bank_name', 'card_last_four']),
    );
  });

  it('v0.17.139 回归：老生产库（users 已存在、无 schema_meta 表）跑 ensureSchema → 不抛错、补建标记表、写入标记、二次调用走快检', async () => {
    // 模拟老库：全部业务表已建（users 存在 → 跳过全量 DDL batch），schema_meta 不存在
    // （v0.17.137 缺陷场景：迁移末尾 INSERT schema_meta 抛 no such table → 每次请求都 500，Web 全卡）
    const db = await createFakeD1();
    await db.prepare('CREATE TABLE users (id TEXT PRIMARY KEY, username TEXT NOT NULL UNIQUE, password_hash TEXT NOT NULL, role TEXT NOT NULL DEFAULT \'staff\', display_name TEXT, avatar TEXT, totp_secret TEXT, totp_enabled INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)').run();
    await db.prepare('CREATE TABLE sale_items (id TEXT PRIMARY KEY, sale_id TEXT NOT NULL, item_id TEXT NOT NULL, client_id TEXT, unit TEXT NOT NULL, quantity REAL NOT NULL, sale_price REAL NOT NULL DEFAULT 0, cost_price REAL NOT NULL DEFAULT 0, amount REAL NOT NULL DEFAULT 0, happened_at TEXT, note TEXT DEFAULT \'\', created_at TEXT NOT NULL)').run();
    await db.prepare('CREATE TABLE purchase_items (id TEXT PRIMARY KEY, purchase_id TEXT NOT NULL, item_id TEXT NOT NULL, unit TEXT NOT NULL, quantity REAL NOT NULL, purchase_price REAL NOT NULL DEFAULT 0, amount REAL NOT NULL DEFAULT 0, happened_at TEXT, note TEXT DEFAULT \'\', created_at TEXT NOT NULL)').run();
    await db.prepare('CREATE TABLE payments (id TEXT PRIMARY KEY, client_id TEXT NOT NULL, happened_at TEXT NOT NULL, amount REAL NOT NULL, waived REAL NOT NULL DEFAULT 0, method TEXT DEFAULT \'\', note TEXT DEFAULT \'\', created_at TEXT NOT NULL, created_by TEXT, sync_key TEXT)').run();
    await db.prepare('CREATE TABLE clients (id TEXT PRIMARY KEY, name TEXT NOT NULL, contact TEXT DEFAULT \'\', phone TEXT DEFAULT \'\', note TEXT DEFAULT \'\', start_date TEXT, end_date TEXT, month_start_day INTEGER NOT NULL DEFAULT 1, category_id TEXT, deleted_at TEXT, created_at TEXT NOT NULL)').run();
    await db.prepare('CREATE TABLE items (id TEXT PRIMARY KEY, name TEXT NOT NULL, category TEXT DEFAULT \'\', deleted_at TEXT, created_at TEXT NOT NULL)').run();
    await db.prepare('CREATE TABLE payment_accounts (id TEXT PRIMARY KEY, name TEXT NOT NULL, sort INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)').run();
    resetSchemaState();
    await expect(ensureSchema(db as never)).resolves.toBeUndefined();
    // 标记表已补建且有行（0.17.323 店铺结账抹零 → clients.round_stage/round_unit 列 → 快检版本 '7'；
    // 0.17.326 行序 → sale_items/purchase_items.sort 列 → 快检版本 '8'；
    // 0.17.368 价格组 → price_groups/item_group_prices 表 + clients.price_group_id 列 → 快检版本 '9'；
    // 0.17.432 FIFO 批次账 → stock_batches/sale_batch_uses 表 → 快检版本 '10'；
    // 0.17.433 报损 → loss_records 表 → 快检版本 '11'；
    // 0.17.463 临期提醒 → stock_batches/purchase_items 补 expiry_date 列 → 快检版本 '12'；
    // 0.17.471 备份运行状态 → backup_runs 表 → '13'
    // 0.17.472 backup_runs 缺表事故 → 前置建表兜底 + 快检版本 '14'
    // 0.17.473 库存盘点 → stock_adjustments 表 → '15'
    // 0.17.476 AI 记忆/会话/消息 3 表 → '16'
    // 0.17.478 AI 工具权限/运行审计/待授权 4 表 → '17'
    const meta = await db.prepare("SELECT value FROM schema_meta WHERE key = 'schema_version'").first<{ value: string }>();
    expect(meta?.value).toBe('17');
    // 二次调用（模拟后续请求）不抛
    resetSchemaState();
    await expect(ensureSchema(db as never)).resolves.toBeUndefined();
  });

  it('0.17.472 回归：老生产库（schema_version=13、缺 backup_runs 表）跑 ensureSchema → 前置建表兜底补出表、可写读', async () => {
    // 复现事故现场：库已初始化（标记 13、全量表已建），但缺 backup_runs——
    // 0.17.471 把建表逻辑放在版本快检之后且未 bump 版本，老库被短路卡死，表永远建不出来
    const db = await createFakeD1();
    resetSchemaState();
    await ensureSchema(db as never); // 全新库跑通（含 backup_runs）
    await db.prepare('DROP TABLE backup_runs').run(); // 模拟老库缺表
    await db.prepare("UPDATE schema_meta SET value = '13' WHERE key = 'schema_version'").run(); // 模拟老库标记 13
    resetSchemaState();
    // 部署 0.17.472 后再冷启动：前置幂等建表（快检之前）应补出 backup_runs
    await expect(ensureSchema(db as never)).resolves.toBeUndefined();
    const t = await db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name = 'backup_runs'").first<{ name: string }>();
    expect(t, 'backup_runs 表应被补建').toBeTruthy();
    // 可写读（/backup/runs/latest 查询依赖）
    await db.prepare("INSERT INTO backup_runs (id, status, started_at, message, log_text) VALUES ('R1', 'running', '2026-10-22T00:00:00.000Z', '开始备份…', '')").run();
    const row = await db.prepare("SELECT status FROM backup_runs WHERE id = 'R1'").first<{ status: string }>();
    expect(row?.status).toBe('running');
    // 迁移标记已升级到 17（后续冷启动走快检）
    const meta = await db.prepare("SELECT value FROM schema_meta WHERE key = 'schema_version'").first<{ value: string }>();
    expect(meta?.value).toBe('17');
  });

  it('v0.17.114 彻底删表迁移：旧库（含头表+FK 与数据）跑 ensureSchema → 头表删除、行表无 FK、数据保留自包含', async () => {
    // 构造旧库：头表 + 带 FK 的行表 + 数据（模拟 v0.17.113 之前的物理结构）
    const db = await createFakeD1();
    await db.prepare('CREATE TABLE sales (id TEXT PRIMARY KEY, client_id TEXT, happened_at TEXT, note TEXT, created_by TEXT, sync_key TEXT)').run();
    await db.prepare('CREATE TABLE purchase_items (id TEXT PRIMARY KEY, purchase_id TEXT REFERENCES purchases(id) ON DELETE CASCADE, item_id TEXT, unit TEXT, quantity REAL, purchase_price REAL, amount REAL, happened_at TEXT, note TEXT, created_at TEXT)').run();
    await db.prepare('CREATE TABLE purchases (id TEXT PRIMARY KEY, happened_at TEXT, note TEXT, created_by TEXT, sync_key TEXT)').run();
    await db.prepare('CREATE TABLE sale_items (id TEXT PRIMARY KEY, sale_id TEXT NOT NULL REFERENCES sales(id) ON DELETE CASCADE, item_id TEXT, client_id TEXT, unit TEXT, quantity REAL, sale_price REAL, cost_price REAL, amount REAL, happened_at TEXT, note TEXT, created_at TEXT)').run();
    await db.prepare('INSERT INTO sales (id, client_id, happened_at) VALUES (?, ?, ?)').bind('s1', 'c1', '2026-01-01').run();
    await db.prepare('INSERT INTO sale_items (id, sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('x1', 's1', 'c1', 'i1', '斤', 5, 2, 1, 10, '2026-01-01').run();
    await db.prepare('INSERT INTO purchases (id, happened_at) VALUES (?, ?)').bind('p1', '2026-01-02').run();
    await db.prepare('INSERT INTO purchase_items (id, purchase_id, item_id, unit, quantity, purchase_price, amount, happened_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .bind('y1', 'p1', 'i1', '斤', 3, 1, 3, '2026-01-02').run();
    resetSchemaState();
    await ensureSchema(db as never);
    // 头表已物理删除
    for (const t of ['sales', 'purchases']) {
      const r = await db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name = ?").bind(t).first<{ name: string }>();
      expect(r, `头表 ${t} 应已删除`).toBeFalsy();
    }
    // 行表不再引用头表（FK 已去除）
    for (const t of ['sale_items', 'purchase_items']) {
      const fks = await db.prepare(`PRAGMA foreign_key_list(${t})`).all<{ table: string }>();
      expect(fks.results.length, `${t} 外键应已去除`).toBe(0);
    }
    // 数据保留且行自包含
    const sale = await db.prepare('SELECT * FROM sale_items WHERE id = ?').bind('x1').first<{ client_id: string; happened_at: string; note: string; created_by: string }>();
    expect(sale?.client_id).toBe('c1');
    expect(sale?.happened_at).toBe('2026-01-01');
    const buy = await db.prepare('SELECT * FROM purchase_items WHERE id = ?').bind('y1').first<{ purchase_id: string }>();
    expect(buy?.purchase_id).toBe('p1');
    // 索引重建完整（含 v0.17.138 店铺维度索引）
    const idx = await db.prepare("SELECT name FROM sqlite_master WHERE type='index' AND name IN ('idx_sale_items_sale','idx_sale_items_item','idx_sale_items_date','idx_sale_items_client','idx_sale_items_date_client','idx_payments_date_client','idx_purchase_items_purchase','idx_purchase_items_date')").all<{ name: string }>();
    expect(idx.results.length).toBe(8);
    // 迁移幂等：再跑一轮不抛错、数据仍在
    resetSchemaState();
    await ensureSchema(db as never);
    const after = await db.prepare('SELECT COUNT(*) AS cnt FROM sale_items').first<{ cnt: number }>();
    expect(after?.cnt).toBe(1);
  });

  // CI 部署执行 schema.sql；已初始化的生产库不会重跑 ensureSchema 的全量 DDL。
  // 两份 DDL 一旦漂移，新表/新索引就永远落不了地 → 全表扫描烧穿 D1 rows_read 额度。
  it('schema.sql 与 schema.ts 的表/索引集合一致（防漂移回归）', () => {
    const ts = schemaObjects(readFileSync('src/schema.ts', 'utf8'));
    const sql = schemaObjects(readFileSync('src/schema.sql', 'utf8'));
    expect([...sql.tables].sort()).toEqual([...ts.tables].sort());
    // 唯一例外：payments 上的 UNIQUE 索引。存量库若有历史重复 sync_key，
    // wrangler d1 execute --file 会整批失败并阻断部署，故交由运行时 ensureIndexes 带容错补齐。
    const expected = [...ts.indexes].filter((n) => n !== 'idx_payments_sync_key').sort();
    expect([...sql.indexes].sort()).toEqual(expected);
  });

  it('退货迁移：旧库 sale_items 带 CHECK(quantity>0) → 重建后允许负数量，数据保留且幂等', async () => {
    const db = await createFakeD1();
    // 构造 v0.17.530 之前的旧表：quantity 带 CHECK（退货负数量会被数据库拒绝）
    await db.prepare(`CREATE TABLE sale_items (
      id TEXT PRIMARY KEY, sale_id TEXT NOT NULL, item_id TEXT NOT NULL, client_id TEXT,
      unit TEXT NOT NULL, quantity REAL NOT NULL CHECK (quantity > 0),
      sale_price REAL NOT NULL DEFAULT 0, cost_price REAL NOT NULL DEFAULT 0, amount REAL NOT NULL DEFAULT 0,
      happened_at TEXT, note TEXT DEFAULT '', created_by TEXT, sync_key TEXT,
      sort INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
    )`).run();
    await db.prepare(
      'INSERT INTO sale_items (id, sale_id, item_id, unit, quantity, amount, happened_at, note) VALUES (?,?,?,?,?,?,?,?)',
    ).bind('old-1', 's1', 'i1', '斤', 2, 6, '2026-01-01', '老数据').run();
    // 迁移前 CHECK 生效：负数量插不进去（退货必然失败）
    await expect(db.prepare(
      'INSERT INTO sale_items (id, sale_id, item_id, unit, quantity, amount) VALUES (?,?,?,?,?,?)',
    ).bind('ret-0', 's1', 'i1', '斤', -1, -3).run()).rejects.toThrow(/CHECK/i);

    resetSchemaState();
    await ensureSchema(db as never);

    // 表已重建为无 CHECK，旧行数据完整保留
    const ddl = await db.prepare("SELECT sql FROM sqlite_master WHERE type='table' AND name='sale_items'")
      .first<{ sql: string }>();
    expect(ddl?.sql).not.toMatch(/CHECK\s*\(\s*quantity\s*>\s*0\s*\)/i);
    const old = await db.prepare("SELECT quantity, amount, note FROM sale_items WHERE id = 'old-1'")
      .first<{ quantity: number; amount: number; note: string }>();
    expect(old).toMatchObject({ quantity: 2, amount: 6, note: '老数据' });
    // 迁移后负数量（退货）可正常写入
    await db.prepare(
      'INSERT INTO sale_items (id, sale_id, item_id, unit, quantity, amount) VALUES (?,?,?,?,?,?)',
    ).bind('ret-1', 's1', 'i1', '斤', -1, -3).run();
    const ret = await db.prepare("SELECT quantity FROM sale_items WHERE id = 'ret-1'").first<{ quantity: number }>();
    expect(ret?.quantity).toBe(-1);

    // 幂等：再跑一轮不重建表、数据仍在（不会因已迁移而丢行/报错）
    resetSchemaState();
    await ensureSchema(db as never);
    const cnt = await db.prepare('SELECT COUNT(*) AS n FROM sale_items').first<{ n: number }>();
    expect(cnt?.n).toBe(2);
  });

  it('已初始化老库（schema_version 最新、索引全缺）冷启动仍会补齐索引', async () => {
    const db = await createFakeD1();
    for (const stmt of statements()) await db.prepare(stmt).run();
    // 模拟事故现场：表都在、schema_version 已是最新，但一个业务索引都没有
    const existing = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%'",
    ).all<{ name: string }>();
    for (const r of existing.results) await db.prepare(`DROP INDEX ${r.name}`).run();
    await db.prepare("INSERT OR REPLACE INTO schema_meta (key, value) VALUES ('schema_version', '17')").run();
    resetSchemaState();
    await expect(ensureSchema(db as never)).resolves.toBeUndefined();
    const names = (await db.prepare("SELECT name FROM sqlite_master WHERE type='index'").all<{ name: string }>())
      .results.map((r) => r.name);
    // 覆盖：原有索引、新表索引、rows_read 止血索引
    for (const n of [
      'idx_sale_items_sale', 'idx_sale_items_client_date', 'idx_sale_items_sync_key',
      'idx_attachment_refs_entity', 'idx_stock_batches_expiry', 'idx_ai_messages_conv',
      'idx_payments_sync_key',
    ]) expect(names, `索引 ${n} 应被补齐`).toContain(n);
    expect(names.length).toBeGreaterThanOrEqual(40);
  });
});