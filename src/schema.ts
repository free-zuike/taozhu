/** 幂等建表：首次请求时执行 DDL（CREATE TABLE IF NOT EXISTS），重复跑无副作用 */

/**
 * D1 rows_read 止血索引。
 *
 * 刻意不放进 DDL 数组：全量建表是 db.batch 原子事务，而存量库的行表可能还是旧结构
 * （sync_key/category_id 等列要等后面的 ALTER 才补上），batch 里任何一条 CREATE INDEX
 * 引用缺列 → 整批回滚 → ensureSchema 抛错 → 所有 API 500。
 * 这些索引统一交给 ensureIndexes 逐条建立（单条失败独立吞掉），且在迁移链末尾还会再跑一次，
 * 保证「先补列、后建索引」。
 * 同理切勿插到 DDL 表定义中间：存量库补建靠 DDL[i+1] / DDL[i+2] 取紧邻的索引，中间插入会全盘错位。
 *
 * 选型原则：等值列在前、范围列在后（现有 idx_*_date_client 是 (happened_at, client_id)，
 * 前导列是范围，WHERE client_id = ? AND happened_at 区间 用不上）；只补高频过滤列，
 * 不加覆盖索引，避免每行写入要更新过多索引反而推高 rows_written。
 */
const PERF_INDEX_DDL: string[] = [
  // 店铺 + 日期：对账单/统计/附件/同步面板/AI 查询最密集的组合
  `CREATE INDEX IF NOT EXISTS idx_sale_items_client_date ON sale_items (client_id, happened_at)`,
  `CREATE INDEX IF NOT EXISTS idx_payments_client_date ON payments (client_id, happened_at)`,
  // 写入幂等查重（每单必查，无索引＝每写一次全表扫）
  `CREATE INDEX IF NOT EXISTS idx_sale_items_sync_key ON sale_items (sync_key)`,
  `CREATE INDEX IF NOT EXISTS idx_purchase_items_sync_key ON purchase_items (sync_key)`,
  // 分类筛选 / 分类对账单
  `CREATE INDEX IF NOT EXISTS idx_clients_category ON clients (category_id, deleted_at)`,
  `CREATE INDEX IF NOT EXISTS idx_items_category ON items (category_id, deleted_at)`,
  // 临期提醒（批次量与进货行同量级）、盘点单防重
  `CREATE INDEX IF NOT EXISTS idx_stock_batches_expiry ON stock_batches (expiry_date, remaining)`,
  `CREATE INDEX IF NOT EXISTS idx_stock_adjustments_adjust ON stock_adjustments (adjust_id)`,
  // 库存建议/商品近 30 天均量：item_id IN + 时间范围（stocks.ts）——先按 item 定位再扫时间，避免全表
  `CREATE INDEX IF NOT EXISTS idx_sale_items_item_date ON sale_items (item_id, happened_at)`,
  // 单据列表计数：client_id 过滤 + GROUP BY sale_id（sales.ts 单据数）——sale_id 随 client 有序，免排序
  `CREATE INDEX IF NOT EXISTS idx_sale_items_client_sale ON sale_items (client_id, sale_id)`,
];

const DDL: string[] = [
  `CREATE TABLE IF NOT EXISTS users (
    id TEXT PRIMARY KEY,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    role TEXT NOT NULL DEFAULT 'staff' CHECK (role IN ('admin','staff')),
    display_name TEXT,
    avatar TEXT,
    totp_secret TEXT,
    totp_enabled INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE TABLE IF NOT EXISTS clients (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    contact TEXT DEFAULT '',
    phone TEXT DEFAULT '',
    note TEXT DEFAULT '',
    start_date TEXT,
    end_date TEXT,
    month_start_day INTEGER NOT NULL DEFAULT 1,
    round_stage TEXT NOT NULL DEFAULT 'none',
    round_unit TEXT NOT NULL DEFAULT 'yuan',
    round_carry REAL,
    category_id TEXT,
    deleted_at TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_clients_deleted ON clients (deleted_at)`,
  `CREATE TABLE IF NOT EXISTS items (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    category TEXT DEFAULT '',
    category_id TEXT,
    count_unit TEXT DEFAULT '',
    deleted_at TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_items_deleted ON items (deleted_at)`,
  `CREATE TABLE IF NOT EXISTS item_prices (
    id TEXT PRIMARY KEY,
    item_id TEXT NOT NULL REFERENCES items(id),
    unit TEXT NOT NULL,
    purchase_price REAL NOT NULL DEFAULT 0,
    sale_price REAL NOT NULL DEFAULT 0,
    per REAL,
    active INTEGER NOT NULL DEFAULT 1,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_item_prices_item ON item_prices (item_id)`,
  // v0.17.368.0：价格组（店铺等级→取价档；商品×单位×组 售价存 item_group_prices）
  `CREATE TABLE IF NOT EXISTS price_groups (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    sort INTEGER NOT NULL DEFAULT 0,
    deleted_at TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE TABLE IF NOT EXISTS item_group_prices (
    id TEXT PRIMARY KEY,
    item_id TEXT NOT NULL REFERENCES items(id),
    unit TEXT NOT NULL,
    group_id TEXT NOT NULL REFERENCES price_groups(id),
    sale_price REAL NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_item_group_prices_item ON item_group_prices (item_id)`,
  `CREATE INDEX IF NOT EXISTS idx_item_group_prices_group ON item_group_prices (group_id)`,
  `CREATE TABLE IF NOT EXISTS purchase_items (
    id TEXT PRIMARY KEY,
    purchase_id TEXT NOT NULL,
    item_id TEXT NOT NULL,
    unit TEXT NOT NULL,
    quantity REAL NOT NULL CHECK (quantity > 0),
    count_qty REAL,
    purchase_price REAL NOT NULL DEFAULT 0,
    amount REAL NOT NULL DEFAULT 0,
    happened_at TEXT,
    note TEXT DEFAULT '',
    expiry_date TEXT DEFAULT '',
    created_by TEXT,
    sync_key TEXT,
    sort INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_purchase_items_purchase ON purchase_items (purchase_id)`,
  `CREATE INDEX IF NOT EXISTS idx_purchase_items_date ON purchase_items (happened_at)`,
  `CREATE INDEX IF NOT EXISTS idx_purchase_items_item ON purchase_items (item_id, unit)`,
  `CREATE TABLE IF NOT EXISTS sale_items (
    id TEXT PRIMARY KEY,
    sale_id TEXT NOT NULL,
    item_id TEXT NOT NULL,
    client_id TEXT,
    unit TEXT NOT NULL,
    quantity REAL NOT NULL,
    count_qty REAL,
    sale_price REAL NOT NULL DEFAULT 0,
    cost_price REAL NOT NULL DEFAULT 0,
    amount REAL NOT NULL DEFAULT 0,
    happened_at TEXT,
    note TEXT DEFAULT '',
    created_by TEXT,
    sync_key TEXT,
    sort INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_sale_items_sale ON sale_items (sale_id)`,
  `CREATE INDEX IF NOT EXISTS idx_sale_items_item ON sale_items (item_id)`,
  `CREATE INDEX IF NOT EXISTS idx_sale_items_date ON sale_items (happened_at)`,
  // v0.17.138.0：按店统计/对账/店铺列表高频（client_id 等值 + 日期范围）——单列 + 复合索引避免全表扫
  `CREATE INDEX IF NOT EXISTS idx_sale_items_client ON sale_items (client_id)`,
  `CREATE INDEX IF NOT EXISTS idx_sale_items_date_client ON sale_items (happened_at, client_id)`,
  `CREATE TABLE IF NOT EXISTS payments (
    id TEXT PRIMARY KEY,
    client_id TEXT NOT NULL REFERENCES clients(id),
    happened_at TEXT NOT NULL,
    amount REAL NOT NULL CHECK (amount > 0),
    waived REAL NOT NULL DEFAULT 0 CHECK (waived >= 0),
    method TEXT DEFAULT '',
    note TEXT DEFAULT '',
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    created_by TEXT REFERENCES users(id),
    sync_key TEXT
  )`,
  `CREATE UNIQUE INDEX IF NOT EXISTS idx_payments_sync_key ON payments (sync_key)`,
  `CREATE INDEX IF NOT EXISTS idx_payments_client ON payments (client_id)`,
  `CREATE INDEX IF NOT EXISTS idx_payments_date ON payments (happened_at)`,
  // v0.17.138.0：收款区间+店铺过滤（stats summary/对账单 paid 子查询）
  `CREATE INDEX IF NOT EXISTS idx_payments_date_client ON payments (happened_at, client_id)`,
  `CREATE TABLE IF NOT EXISTS settings (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
  )`,
  `CREATE TABLE IF NOT EXISTS categories (
    id TEXT PRIMARY KEY,
    type TEXT NOT NULL CHECK (type IN ('item','client')),
    name TEXT NOT NULL,
    parent_id TEXT REFERENCES categories(id),
    sort INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_categories_type ON categories (type)`,
  `CREATE TABLE IF NOT EXISTS payment_accounts (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    bank_name TEXT DEFAULT '',
    card_last_four TEXT DEFAULT '',
    sort INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE TABLE IF NOT EXISTS stocks (
    id TEXT PRIMARY KEY,
    item_id TEXT NOT NULL REFERENCES items(id),
    unit TEXT NOT NULL,
    quantity REAL NOT NULL DEFAULT 0,
    min_stock REAL NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE UNIQUE INDEX IF NOT EXISTS idx_stocks_item_unit ON stocks (item_id, unit)`,
  // v0.17.432：FIFO 批次库存账——进货每行一个批次（batch_id=进货行 id），出货按 happened_at/created_at
  // 先进先出逐批扣减并算成本；报损/盘点后续可直接减批次 remaining 并记损耗流水
  `CREATE TABLE IF NOT EXISTS stock_batches (
    batch_id TEXT PRIMARY KEY,
    item_id TEXT NOT NULL,
    unit TEXT NOT NULL,
    price REAL NOT NULL DEFAULT 0,
    remaining REAL NOT NULL DEFAULT 0,
    happened_at TEXT NOT NULL DEFAULT '',
    expiry_date TEXT DEFAULT '',
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_stock_batches_item ON stock_batches (item_id, unit)`,
  `CREATE TABLE IF NOT EXISTS sale_batch_uses (
    sale_item_id TEXT NOT NULL,
    batch_id TEXT NOT NULL,
    qty REAL NOT NULL DEFAULT 0,
    PRIMARY KEY (sale_item_id, batch_id)
  )`,
  // v0.17.433：损耗/报损流水——菜品损坏/变质从 FIFO 批次扣减 remaining，金额=损量×批次进价（加权），单独统计不混进出货毛利
  `CREATE TABLE IF NOT EXISTS loss_records (
    id TEXT PRIMARY KEY,
    item_id TEXT NOT NULL,
    unit TEXT NOT NULL,
    qty REAL NOT NULL DEFAULT 0,
    price REAL NOT NULL DEFAULT 0,
    amount REAL NOT NULL DEFAULT 0,
    happened_at TEXT NOT NULL DEFAULT '',
    note TEXT DEFAULT '',
    created_by TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_loss_records_item ON loss_records (item_id, unit)`,
  `CREATE INDEX IF NOT EXISTS idx_loss_records_date ON loss_records (happened_at)`,
  `CREATE TABLE IF NOT EXISTS share_links (
    token TEXT PRIMARY KEY,
    payload TEXT NOT NULL,
    expires_at TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    created_by TEXT
  )`,
  `CREATE INDEX IF NOT EXISTS idx_share_links_expires ON share_links (expires_at)`,
  `CREATE TABLE IF NOT EXISTS sync_changes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_type TEXT NOT NULL,
    entity_sync_id TEXT NOT NULL,
    action TEXT NOT NULL DEFAULT 'upsert',
    payload_json TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL,
    updated_by_device_id TEXT,
    updated_by_username TEXT
  )`,
  `CREATE INDEX IF NOT EXISTS idx_sync_changes_entity ON sync_changes (entity_type, entity_sync_id)`,
  `CREATE TABLE IF NOT EXISTS attachment_refs (
    id TEXT PRIMARY KEY,
    entity TEXT NOT NULL,          -- sale | purchase | payment | sale_item | purchase_item
    entity_id TEXT NOT NULL,
    file_key TEXT NOT NULL,        -- R2 唯一 key（taozhu/images/attachments/...）
    md5 TEXT NOT NULL,             -- 内容去重（一图多单共用：同 md5 多个实体各自引用）
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_attachment_refs_entity ON attachment_refs (entity, entity_id)`,
  `CREATE INDEX IF NOT EXISTS idx_attachment_refs_key ON attachment_refs (file_key)`,
  // v0.17.118.0：登录防爆破限流计数（username:IP 维度，滑动窗口）
  `CREATE TABLE IF NOT EXISTS login_attempts (
    key TEXT PRIMARY KEY,
    fails INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL
  )`,
  // v0.17.126.0：操作审计（谁在什么时候对哪个实体做了什么——删除/改价/导入导出等关键操作留痕）
  `CREATE TABLE IF NOT EXISTS audit_logs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT NOT NULL,
    action TEXT NOT NULL,
    entity_type TEXT,
    entity_id TEXT,
    detail TEXT,
    client_type TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_audit_logs_created ON audit_logs (created_at DESC)`,
  // 登录设备表：每台设备独立记录（前端设备唯一 id + 平台端 + IP + App 版本 + 最后活跃），设备管理页可查看/删除
  `CREATE TABLE IF NOT EXISTS devices (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    device_name TEXT NOT NULL,
    platform TEXT,
    ip TEXT,
    version TEXT,
    last_active_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_devices_user ON devices (user_id)`,
  // 云端备份运行状态（v0.17.471）：每次备份一条（running/succeeded/failed + 日志），
  // 前端备份页展示"进行中/成功/失败"状态与日志；运行时数据不随备份导出
  `CREATE TABLE IF NOT EXISTS backup_runs (
    id TEXT PRIMARY KEY,
    status TEXT NOT NULL DEFAULT 'running',
    started_at TEXT NOT NULL,
    finished_at TEXT,
    message TEXT,
    file_name TEXT,
    size INTEGER,
    log_text TEXT NOT NULL DEFAULT ''
  )`,
  // 库存盘点调整流水（v0.17.473）：盘点按实际数校对，差异=盘盈(+) / 盘亏(−) 记流水，
  // 库存聚合纳入（盘点差异=一条流水，不破坏"库存=流水计算"）；adjust_id=盘点单 id（防重复提交）
  `CREATE TABLE IF NOT EXISTS stock_adjustments (
    id TEXT PRIMARY KEY,
    adjust_id TEXT NOT NULL,
    item_id TEXT NOT NULL,
    unit TEXT NOT NULL,
    qty REAL NOT NULL DEFAULT 0,
    price REAL NOT NULL DEFAULT 0,
    amount REAL NOT NULL DEFAULT 0,
    happened_at TEXT NOT NULL DEFAULT '',
    note TEXT DEFAULT '',
    created_by TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_stock_adjustments_item ON stock_adjustments (item_id, unit)`,
  `CREATE INDEX IF NOT EXISTS idx_stock_adjustments_date ON stock_adjustments (happened_at)`,
  // AI 助手记忆（v0.17.476，对齐参考 App Agent 记忆）：用户显式让助手"记住"的事项，
  // 按用户隔离、软删（status），每次对话注入相关记忆；助手页可管理（查看/删除/清空）
  `CREATE TABLE IF NOT EXISTS ai_memories (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    content TEXT NOT NULL,
    keywords TEXT DEFAULT '',
    source_message_id TEXT,
    status TEXT NOT NULL DEFAULT 'active',
    expires_at TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_ai_memories_user ON ai_memories (user_id, status)`,
  // AI 助手会话（v0.17.476）：服务端持久化对话历史（跨设备续聊）；当前每用户单会话
  `CREATE TABLE IF NOT EXISTS ai_conversations (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_ai_conversations_user ON ai_conversations (user_id)`,
  `CREATE TABLE IF NOT EXISTS ai_messages (
    id TEXT PRIMARY KEY,
    conversation_id TEXT NOT NULL,
    role TEXT NOT NULL,
    content TEXT NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_ai_messages_conv ON ai_messages (conversation_id, created_at)`,
  // AI 工具权限（v0.17.478，对齐参考 App Agent 权限体系）：每用户每工具的授权策略
  // （ask=执行前询问 / allow=总是允许 / deny=总是拒绝；缺省读工具 allow、写工具 ask）
  `CREATE TABLE IF NOT EXISTS ai_tool_permissions (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    tool_name TEXT NOT NULL,
    policy TEXT NOT NULL DEFAULT 'ask',
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE UNIQUE INDEX IF NOT EXISTS idx_ai_tool_permissions_user_tool ON ai_tool_permissions (user_id, tool_name)`,
  `CREATE INDEX IF NOT EXISTS idx_ai_tool_permissions_user ON ai_tool_permissions (user_id)`,
  // AI 助手运行审计（v0.17.478，对齐参考 App Agent 活动页 agentRuns）：每次对话一条运行记录
  `CREATE TABLE IF NOT EXISTS ai_runs (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    intent TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'ok',
    started_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    finished_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    summary TEXT NOT NULL DEFAULT ''
  )`,
  `CREATE INDEX IF NOT EXISTS idx_ai_runs_user ON ai_runs (user_id, started_at DESC)`,
  // AI 工具调用明细（v0.17.478）：每次对话内各工具执行记录（查数据/记忆/落单；活动页时间线）
  `CREATE TABLE IF NOT EXISTS ai_tool_calls (
    id TEXT PRIMARY KEY,
    run_id TEXT NOT NULL,
    user_id TEXT NOT NULL,
    tool_name TEXT NOT NULL,
    args TEXT NOT NULL DEFAULT '',
    result TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'ok',
    duration_ms INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_ai_tool_calls_run ON ai_tool_calls (run_id)`,
  `CREATE INDEX IF NOT EXISTS idx_ai_tool_calls_user ON ai_tool_calls (user_id, created_at DESC)`,
  // AI 待授权动作（v0.17.478）：写工具（落单/记忆）执行前需用户确认时暂存（approval_id 一次性）
  `CREATE TABLE IF NOT EXISTS ai_pending_actions (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    tool_name TEXT NOT NULL,
    args TEXT NOT NULL,
    preview TEXT NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
    expires_at TEXT NOT NULL
  )`,
  `CREATE INDEX IF NOT EXISTS idx_ai_pending_actions_user ON ai_pending_actions (user_id, expires_at)`,
  // 建表迁移标记：已初始化的库冷启动只查这一行即跳过下方 20+ 次 PRAGMA（首请求提速，避免 Web 首访超时）
  `CREATE TABLE IF NOT EXISTS schema_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
  )`,
];

/**
 * 关键索引：D1 额度紧张时 ensureIndexes 可能只来得及建成功前几条（逐条容错、失败下次重试），
 * 因此把 rows_read 影响最大的排到最前，保证「额度只够建一条」时先救最痛的查询。
 * 这个顺序也用于 /maintenance/indexes 的自检清单。
 */
export const CRITICAL_INDEXES = [
  'idx_attachment_refs_entity', // 附件计数/查重：缺失时每批 IN 变全表扫（历史 #1 消耗源）
  'idx_attachment_refs_key',
  'idx_sync_changes_entity',
  'idx_sale_items_client_date',
  'idx_sale_items_sale',
  'idx_sale_items_item_date',
] as const;

/** 全部索引 DDL：DDL 里的历史索引 + 止血索引（逐条容错补齐，见 PERF_INDEX_DDL 注释） */
const INDEX_DDL = [
  ...DDL.filter((s) => /^\s*CREATE\s+(UNIQUE\s+)?INDEX\b/i.test(s)),
  ...PERF_INDEX_DDL,
].sort((a, b) => indexRank(b) - indexRank(a));

function indexRank(sql: string): number {
  const m = /CREATE\s+(?:UNIQUE\s+)?INDEX\s+IF\s+NOT\s+EXISTS\s+(\w+)/i.exec(sql);
  const i = m ? CRITICAL_INDEXES.indexOf(m[1] as typeof CRITICAL_INDEXES[number]) : -1;
  return i < 0 ? 0 : CRITICAL_INDEXES.length - i;
}

let schemaReady = false;
// 索引补齐独立于 schemaReady：即使热 isolate（schemaReady 已真）也持续重试直到所有索引建成功，
// 避免冷启动期间 D1 不可用导致 ensureIndexes 没跑成、却被 schemaReady 永久屏蔽（生产库缺索引根因）
let indexesReady = false;
/** 索引补齐失败后的重试退避：避免每次请求都查一遍 sqlite_master（约百行/次，
 *  额度紧张时纯浪费），失败后 60s 内跳过，到期自动重试。 */
let indexRetryAfter = 0;
/** 进程内互斥：同一 Worker isolate 并发请求同时触发冷启动迁移时串行化（多 isolate 场景靠 ensureColumn 幂等兜底） */
let schemaLock: Promise<void> = Promise.resolve();

function withSchemaLock<T>(fn: () => Promise<T>): Promise<T> {
  const run = schemaLock.then(fn, fn);
  schemaLock = run.then(() => undefined, () => undefined);
  return run;
}

/**
 * 幂等加列：SQLite 无 ADD COLUMN IF NOT EXISTS，需 PRAGMA 查列。
 * 并发冷启动（多 isolate 同库同时触发迁移）时第二个 ALTER 会抛 "duplicate column name"——
 * 已存在即忽略（返回 false=本次未加），避免整个 ensureSchema 抛错导致同刻全部 API 请求 500。
 */
async function ensureColumn(
  db: D1Database, table: string, column: string, ddl: string,
): Promise<boolean> {
  try {
    const cols = await db.prepare(`PRAGMA table_info(${table})`).all<{ name: string }>();
    if (cols.results.some((x) => x.name === column)) return false;
    await db.prepare(`ALTER TABLE ${table} ADD COLUMN ${column} ${ddl}`).run();
    return true;
  } catch (e) {
    // 并发下其他 isolate 已先加上该列：忽略（幂等），只重抛非并发错误
    if (`${e}`.includes('duplicate column')) return false;
    throw e;
  }
}

/**
 * 存量库索引补齐：必须在 schema_version 快检之前调用。
 *
 * 事故根因：全量 DDL（含索引）只在 users 表不存在时执行，老库永远跳过；
 * 而快检 `schema_version='17'` 会直接 return，把迁移链末尾的索引补齐也短路，
 * 于是已初始化的生产库里除 schema.sql 那 18 条外一个索引都没有，
 * 每次带条件的查询都退化成全表扫描 → D1 rows_read 额度被烧穿。
 *
 * 代价控制：只查一次 sqlite_master（表名单 + 索引名单），
 * 仅对「表存在且索引缺失」的语句发 DDL；补齐后冷启动只有这 1 次读，
 * 不 bump 版本号（避免老库重跑整条 ALTER / DROP 重建迁移链）。
 * 单条失败独立吞掉：UNIQUE 索引遇历史重复 sync_key 时不能让全体 API 500。
 */
export async function ensureIndexes(db: D1Database): Promise<boolean> {
  let rows;
  try {
    rows = await db.prepare(
      "SELECT name, tbl_name, type FROM sqlite_master WHERE type IN ('table', 'index')",
    ).all<{ name: string; tbl_name: string; type: string }>();
  } catch (e) {
    // sqlite_master 查询失败（D1 不可用/额度耗尽）→ 视为未达成，下次请求重试，
    // 避免冷启动期间 D1 不可用导致索引永久缺、每次查询全表扫描烧 D1 额度（生产事故根因）
    console.warn('[taozhu] ensureIndexes 查询 sqlite_master 失败，下次重试:', e);
    return false;
  }
  const tables = new Set(rows.results.filter((r) => r.type === 'table').map((r) => r.name));
  const indexes = new Set(rows.results.filter((r) => r.type === 'index').map((r) => r.name));
  let allOk = true;
  for (const sql of INDEX_DDL) {
    const m = /CREATE\s+(?:UNIQUE\s+)?INDEX\s+IF\s+NOT\s+EXISTS\s+(\w+)\s+ON\s+(\w+)\s*\(/i.exec(sql);
    if (!m) continue;
    const [, name, table] = m;
    // 表还不存在（残缺老库 / 前置建表未覆盖）：跳过，不能对不存在的表建索引
    if (!tables.has(table) || indexes.has(name)) continue;
    try {
      await db.prepare(sql).run();
      indexes.add(name);
      if ((CRITICAL_INDEXES as readonly string[]).includes(name)) {
        console.log(`[taozhu] 已补建关键索引 ${name}`);
      }
    } catch (e) {
      console.warn(`[taozhu] skip index ${name}:`, e);
      allOk = false;
    }
  }
  if (!allOk) console.warn('[taozhu] 索引补齐未完成（关键索引已优先），下次请求继续重试');
  return allOk;
}

export interface IndexDiagnostic {
  critical: Array<{ name: string; present: boolean; sql: string | null }>;
  missing: string[];
  plans: Array<{ name: string; detail: string }>;
  totalIndexes: number;
}

/** 关键查询是否走索引（EXPLAIN 只生成计划、不执行查询，不消耗业务行数） */
const EXPLAIN_TARGETS = [
  {
    name: 'attachment_refs_entity_count',
    sql: `SELECT entity_id, COUNT(*) AS cnt FROM attachment_refs WHERE entity = 'sale_item' AND entity_id IN ('x') GROUP BY entity_id`,
  },
  { name: 'attachment_refs_key_lookup', sql: `SELECT 1 FROM attachment_refs WHERE file_key = 'x' LIMIT 1` },
  { name: 'sale_items_client_date', sql: `SELECT id FROM sale_items WHERE client_id = 'x' AND happened_at = '2026-01-01'` },
];

/**
 * 索引自检：结果由代码产出（GET /api/v1/maintenance/indexes），不需要去 D1 控制台手工跑 SQL。
 * 一次 sqlite_master 查询 + 3 条 EXPLAIN QUERY PLAN；只读、开销极小。
 */
export async function inspectIndexes(db: D1Database): Promise<IndexDiagnostic> {
  const rows = await db.prepare(
    "SELECT name, sql FROM sqlite_master WHERE type = 'index'",
  ).all<{ name: string; sql: string | null }>();
  const byName = new Map(rows.results.map((r) => [r.name, r.sql]));
  const critical = CRITICAL_INDEXES.map((name) => ({
    name, present: byName.has(name), sql: byName.get(name) ?? null,
  }));
  const plans: Array<{ name: string; detail: string }> = [];
  for (const t of EXPLAIN_TARGETS) {
    try {
      const p = await db.prepare(`EXPLAIN QUERY PLAN ${t.sql}`).all<{ detail: string }>();
      plans.push({ name: t.name, detail: p.results.map((r) => r.detail).join(' | ') });
    } catch (e) {
      plans.push({ name: t.name, detail: `EXPLAIN 失败: ${e}` });
    }
  }
  return {
    critical,
    missing: critical.filter((c) => !c.present).map((c) => c.name),
    plans,
    totalIndexes: rows.results.length,
  };
}

/**
 * v0.17.517 新增表：独立于全量 DDL batch（老库 CREATE TABLE IF NOT EXISTS 若失败
 * 不会连累整批回滚）。三张表分别支撑单据幂等、收款核销、作废回收站。
 * 必须在「版本快检」之前执行：已初始化老库 schema_version 已最新会被短路，
 * 放在快检之后的表永远建不出来（0.17.471 backup_runs 事故同源）。
 */
const EXTRA_DDL = [
  `CREATE TABLE IF NOT EXISTS idempotency_keys (
    key TEXT PRIMARY KEY,
    entity_type TEXT NOT NULL,
    entity_id TEXT NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE TABLE IF NOT EXISTS payment_allocations (
    id TEXT PRIMARY KEY,
    payment_id TEXT NOT NULL,
    sale_id TEXT NOT NULL,
    amount REAL NOT NULL CHECK (amount > 0),
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  )`,
  `CREATE INDEX IF NOT EXISTS idx_alloc_payment ON payment_allocations (payment_id)`,
  `CREATE INDEX IF NOT EXISTS idx_alloc_sale ON payment_allocations (sale_id)`,
  `CREATE TABLE IF NOT EXISTS voided_orders (
    id TEXT PRIMARY KEY,
    entity_type TEXT NOT NULL,
    payload TEXT NOT NULL,
    reason TEXT NOT NULL DEFAULT '',
    client_id TEXT NOT NULL DEFAULT '',
    total REAL NOT NULL DEFAULT 0,
    voided_at TEXT NOT NULL,
    voided_by TEXT NOT NULL DEFAULT ''
  )`,
  `CREATE INDEX IF NOT EXISTS idx_voided_type_time ON voided_orders (entity_type, voided_at DESC)`,
];

async function ensureExtraSchema(db: D1Database): Promise<void> {
  for (const sql of EXTRA_DDL) {
    try { await db.prepare(sql).run(); } catch (_) { /* 单条失败不影响其它补建 */ }
  }
  // 退货支持：sale_items.quantity 允许负数（客户退货；可补录前几天的退货）。
  // SQLite 不能 DROP CHECK → 一次性重建表（幂等：仅当表 DDL 仍带 CHECK 时执行）；
  // 旧表索引随 DROP 删除，ensureIndexes 紧随其后会重建。
  try {
    const si = await db.prepare(
      "SELECT sql FROM sqlite_master WHERE type='table' AND name='sale_items'",
    ).first<{ sql: string }>();
    if (si?.sql && /CHECK\s*\(\s*quantity\s*>\s*0\s*\)/i.test(si.sql)) {
      const colRows = await db.prepare('PRAGMA table_info(sale_items)').all<{ name: string }>();
      const cols = colRows.results.map((c) => `"${c.name}"`).join(', ');
      await db.batch([
        db.prepare('ALTER TABLE sale_items RENAME TO sale_items_check_legacy'),
        db.prepare(`CREATE TABLE sale_items (
          id TEXT PRIMARY KEY,
          sale_id TEXT NOT NULL,
          item_id TEXT NOT NULL,
          client_id TEXT,
          unit TEXT NOT NULL,
          quantity REAL NOT NULL,
          count_qty REAL,
          sale_price REAL NOT NULL DEFAULT 0,
          cost_price REAL NOT NULL DEFAULT 0,
          amount REAL NOT NULL DEFAULT 0,
          happened_at TEXT,
          note TEXT DEFAULT '',
          created_by TEXT,
          sync_key TEXT,
          sort INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
        )`),
        db.prepare(`INSERT INTO sale_items (${cols}) SELECT ${cols} FROM sale_items_check_legacy`),
        db.prepare('DROP TABLE sale_items_check_legacy'),
      ]);
      console.log('[taozhu] sale_items 已迁移：quantity 允许负数量（退货）');
    }
  } catch (e) {
    console.error('[taozhu] sale_items 退货迁移失败（下次启动重试）:', e);
  }
  // share_links 归属列：老库补列，历史无归属行统一归到最早用户，
  // 之后 DELETE/PATCH 才能严格按 created_by 校验（避免 admin 互删他人分享）。
  try {
    const shareCols = await db.prepare('PRAGMA table_info(share_links)').all<{ name: string }>();
    if (!shareCols.results.some((x) => x.name === 'created_by')) {
      try { await db.prepare('ALTER TABLE share_links ADD COLUMN created_by TEXT').run(); } catch (_) {}
    }
    await db.prepare(
      "UPDATE share_links SET created_by = (SELECT id FROM users ORDER BY created_at LIMIT 1) WHERE created_by IS NULL",
    ).run();
  } catch (_) { /* share_links 尚未建立时由后续全量迁移补建 */ }
}

/** 首次调用时建表；失败不置标志，下次重试 */
export async function ensureSchema(db: D1Database): Promise<void> {
  if (schemaReady && indexesReady) return;
  // schemaReady 已达成但索引补齐未达成（冷启动期间 D1 不可用导致 ensureIndexes 没跑成）：
  // 仍补跑索引，避免被 schemaReady 永久屏蔽造成生产库缺索引、每次查询全表扫描烧 D1 额度
  if (!schemaReady) {
    await withSchemaLock(async () => {
    if (schemaReady) return;
    // 新增表的前置幂等建表：必须放在版本快检之前——快检短路后（老库 schema_version 已最新）
    // 短路之后的建表逻辑永远不跑。0.17.471 事故根因：backup_runs 建表写在短路后且版本号未 bump，
    // 老库被短路卡死 → /backup/runs/latest 报 no such table:backup_runs → 备份页状态卡 500。
    // 规则：以后新增表，除在 DDL 数组 + 下方增量迁移里加，还必须加入此清单（CREATE TABLE IF NOT EXISTS 幂等）。
    for (const marker of [
      'CREATE TABLE IF NOT EXISTS backup_runs',
      'CREATE TABLE IF NOT EXISTS stock_adjustments',
      'CREATE TABLE IF NOT EXISTS ai_memories',
      'CREATE TABLE IF NOT EXISTS ai_conversations',
      'CREATE TABLE IF NOT EXISTS ai_messages',
      'CREATE TABLE IF NOT EXISTS ai_tool_permissions',
      'CREATE TABLE IF NOT EXISTS ai_runs',
      'CREATE TABLE IF NOT EXISTS ai_tool_calls',
      'CREATE TABLE IF NOT EXISTS ai_pending_actions',
    ]) {
      const i = DDL.findIndex((s) => s.includes(marker));
      if (i >= 0) await db.prepare(DDL[i]).run();
    }
    // 新增表/列的前置补建（必须早于下方版本快检，否则已初始化老库永远缺表）
    await ensureExtraSchema(db);
    // 索引补齐必须先于版本快检：上面的前置建表只建表不建索引，且快检会短路整条迁移链。
    // 存量库（schema_version 已是最新）靠这里把缺失索引一次性补上，不再需要 bump 版本号。
    indexesReady = await ensureIndexes(db);
    // 已初始化库：只查一次标记即返回（冷启动首请求不再跑下方 20+ 次 PRAGMA/ALTER 迁移链）
    // 注意：短路值必须与末尾写入值一致，否则新增列的迁移永远不跑（生产曾缺 round_carry/price_group_id → 全接口 500）；
    // 每新增一次表/列迁移，版本号 +1（0.17.472：backup_runs 缺表事故后，前置建表兜底 + 快检版本升 '14' 让老库重走全量迁移；
    // 0.17.473：库存盘点 stock_adjustments 表 → '15'；0.17.476：AI 记忆/对话历史 3 表 → '16'；
    // 0.17.478：AI 工具权限/运行审计/待授权 4 表 → '17'）
    try {
      const meta = await db.prepare(
        "SELECT value FROM schema_meta WHERE key = 'schema_version'",
      ).first<{ value: string }>();
      if (meta?.value === '17') {
        schemaReady = true;
        return;
      }
    } catch (e) {
      // schema_meta 表尚不存在（老库）→ 落入全量迁移路径补齐
      if (!`${e}`.includes('no such table')) throw e;
    }
    try {
    const exists = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'users'",
    ).first<{ name: string }>();
    if (!exists) {
      await db.batch(DDL.map((sql) => db.prepare(sql)));
    }
    // 迁移标记表必须存在（老库 users 已存在会跳过上方全量 DDL batch，此处独立补建——
    // 否则末尾 INSERT schema_meta 抛 no such table → 每次请求都 500，Web 全卡）
    await db.prepare(`CREATE TABLE IF NOT EXISTS schema_meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    )`).run();
    // 增量迁移（幂等，已有库也会补齐新表/新列；SQLite 无 ADD COLUMN IF NOT EXISTS，需查列）
    const catTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'categories'",
    ).first<{ name: string }>();
    if (!catTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS categories'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1])]);
    }
    // 库存表（v0.14.0.0）：商品+单位 唯一，进货 + / 出货 −
    const stockTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'stocks'",
    ).first<{ name: string }>();
    if (!stockTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS stocks'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1])]);
    }
    // FIFO 批次账（v0.17.432）：stock_batches + sale_batch_uses；存量库补建（D1 无列级 IF NOT EXISTS，表级幂等）
    const batchTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'stock_batches'",
    ).first<{ name: string }>();
    if (!batchTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS stock_batches'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1]), db.prepare(DDL[i + 2])]);
    }
    // v0.17.461：库存临期提醒——stock_batches/purchase_items 加到期日列（存量库补列；SQLite 无 ADD COLUMN IF NOT EXISTS，需查列）
    const sbCols = await db.prepare('PRAGMA table_info(stock_batches)').all<{ name: string }>();
    if (!sbCols.results.some((x) => x.name === 'expiry_date')) {
      await db.prepare(`ALTER TABLE stock_batches ADD COLUMN expiry_date TEXT DEFAULT ''`).run();
    }
    const piCols = await db.prepare('PRAGMA table_info(purchase_items)').all<{ name: string }>();
    if (!piCols.results.some((x) => x.name === 'expiry_date')) {
      await db.prepare(`ALTER TABLE purchase_items ADD COLUMN expiry_date TEXT DEFAULT ''`).run();
    }
    // 损耗流水（v0.17.433）：报损从批次扣减并记损耗；存量库补建
    const lossTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'loss_records'",
    ).first<{ name: string }>();
    if (!lossTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS loss_records'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1]), db.prepare(DDL[i + 2])]);
    }
    // v0.17.471：云端备份运行状态 backup_runs（进行中/成功/失败+日志，前端备份页状态卡）；存量库补建
    const brTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'backup_runs'",
    ).first<{ name: string }>();
    if (!brTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS backup_runs'));
      await db.batch([db.prepare(DDL[i])]);
    }
    // v0.17.473：库存盘点调整流水 stock_adjustments（差异=盘盈/盘亏，库存聚合纳入）；存量库补建
    const adjTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'stock_adjustments'",
    ).first<{ name: string }>();
    if (!adjTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS stock_adjustments'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1]), db.prepare(DDL[i + 2])]);
    }
    // v0.17.476：AI 助手记忆/会话/消息 3 表（记住的事项 + 跨设备对话历史）；存量库补建
    for (const marker of ['CREATE TABLE IF NOT EXISTS ai_memories', 'CREATE TABLE IF NOT EXISTS ai_conversations', 'CREATE TABLE IF NOT EXISTS ai_messages']) {
      const i = DDL.findIndex((s) => s.includes(marker));
      if (i >= 0) await db.prepare(DDL[i]).run();
    }
    // v0.17.478：AI 工具权限/运行审计/待授权 4 表（权限体系 + 活动页 + 授权门）；存量库补建
    for (const marker of ['CREATE TABLE IF NOT EXISTS ai_tool_permissions', 'CREATE TABLE IF NOT EXISTS ai_runs', 'CREATE TABLE IF NOT EXISTS ai_tool_calls', 'CREATE TABLE IF NOT EXISTS ai_pending_actions']) {
      const i = DDL.findIndex((s) => s.includes(marker));
      if (i >= 0) await db.prepare(DDL[i]).run();
    }
    // 分享链接表（v0.16.17.0）：对账单分享页面用
    const shareTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'share_links'",
    ).first<{ name: string }>();
    if (!shareTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS share_links'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1])]);
    }
    // 同步变更流（v0.17.0.0）：append-only 变更日志（id=游标）
    const syncTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'sync_changes'",
    ).first<{ name: string }>();
    if (!syncTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS sync_changes'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1])]);
    }
    // v0.17.84.0：附件引用表 attachment_refs（引用驱动：文件被哪些实体引用 → 孤儿=零引用）
    const aRefTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'attachment_refs'",
    ).first<{ name: string }>();
    if (!aRefTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS attachment_refs'));
      await db.batch([
        db.prepare(DDL[i]),
        db.prepare(DDL[i + 1]), // idx_attachment_refs_entity
        db.prepare(DDL[i + 2]), // idx_attachment_refs_key
      ]);
    }
    // v0.17.68.0：收款账户 payment_accounts（收款方式预设：现金/微信/支付宝等，同步实体）
    const paTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'payment_accounts'",
    ).first<{ name: string }>();
    if (!paTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS payment_accounts'));
      await db.batch([db.prepare(DDL[i])]);
    }
    // v0.17.368.0：价格组（店铺等级→取价档）+ 商品×单位×组 售价（默认预置 零售/批发/VIP）
    const pgTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'price_groups'",
    ).first<{ name: string }>();
    if (!pgTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS price_groups'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1]), db.prepare(DDL[i + 2]), db.prepare(DDL[i + 3])]);
    }
    await ensureColumn(db, 'clients', 'price_group_id', 'TEXT');
    // 价格组空表自动写入默认三组（零售/批发/VIP），用户可增删改
    const pgCount = await db.prepare('SELECT COUNT(*) AS n FROM price_groups').first<{ n: number }>();
    if (!pgCount || (pgCount.n ?? 0) === 0) {
      await db.prepare('INSERT OR IGNORE INTO price_groups (id, name, sort) VALUES (?, ?, ?), (?, ?, ?), (?, ?, ?)')
        .bind('pg_retail', '零售', 0, 'pg_wholesale', '批发', 1, 'pg_vip', 'VIP', 2).run();
    }
    // v0.17.90.0：payment_accounts 加开户行 bank_name + 卡号后四位 card_last_four
    // （多张同类型卡靠卡号区分；老表无列 → ALTER 补齐，新表 DDL 已含；ensureColumn 并发幂等）
    await ensureColumn(db, 'payment_accounts', 'bank_name', "TEXT DEFAULT ''");
    await ensureColumn(db, 'payment_accounts', 'card_last_four', "TEXT DEFAULT ''");
    // v0.17.118.0：登录防爆破限流计数表（username:IP 维度）
    const laTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'login_attempts'",
    ).first<{ name: string }>();
    if (!laTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS login_attempts'));
      await db.prepare(DDL[i]).run();
    }
    // v0.17.126.0：操作审计表（关键写操作留痕）
    const auditTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'audit_logs'",
    ).first<{ name: string }>();
    if (!auditTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS audit_logs'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1])]);
    }
    // v0.17.222.0：审计记录操作端（App/Web/小程序）；新表 DDL 已含，老表补列
    await ensureColumn(db, 'audit_logs', 'client_type', 'TEXT');
    // 登录设备表：无则建（幂等；必须先建表再加列）
    const devTable = await db.prepare(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'devices'",
    ).first<{ name: string }>();
    if (!devTable) {
      const i = DDL.findIndex((s) => s.includes('CREATE TABLE IF NOT EXISTS devices'));
      await db.batch([db.prepare(DDL[i]), db.prepare(DDL[i + 1])]);
    }
    // v0.17.229.0：设备记录 IP/版本（设备管理显示）；老表补列
    await ensureColumn(db, 'devices', 'ip', 'TEXT');
    await ensureColumn(db, 'devices', 'version', 'TEXT');
    // 首次使用（空表）自动写入默认账户（现金/微信/支付宝/银行卡/转账），用户可后续增删改；
    // 空表才插，避免覆盖用户已自定义的列表
    const paCount = await db.prepare('SELECT COUNT(*) AS n FROM payment_accounts').first<{ n: number }>();
    if (!paCount || (paCount.n ?? 0) === 0) {
      await db.prepare('INSERT OR IGNORE INTO payment_accounts (id, name, sort) VALUES (?, ?, ?), (?, ?, ?), (?, ?, ?), (?, ?, ?), (?, ?, ?)')
        .bind('acct_cash', '现金', 0, 'acct_wechat', '微信', 1, 'acct_alipay', '支付宝', 2, 'acct_bank', '银行卡', 3, 'acct_transfer', '转账', 4).run();
    }
    // v0.17.17.0：users 账号列（头像 / 两步验证 TOTP）
    await ensureColumn(db, 'users', 'avatar', 'TEXT');
    // 头像版本号（对齐参考架构 profile 体系）：每次上传 +1，客户端按版本比对决定是否重下载（省流量/防脏缓存）
    await ensureColumn(db, 'users', 'avatar_version', 'INTEGER NOT NULL DEFAULT 0');
    await ensureColumn(db, 'users', 'totp_secret', 'TEXT');
    await ensureColumn(db, 'users', 'totp_enabled', 'INTEGER NOT NULL DEFAULT 0');
    // 双 token：refresh_iat = 会话锚点（登录/刷新时更新）。撤销=改密码时清空（NULL）→ 全部
    // refresh 作废；不做单次轮换比对（多端共用账号时 A 端刷新会使 B 端旧 refresh 失效→频繁掉登录）
    await ensureColumn(db, 'users', 'refresh_iat', 'INTEGER');
    // v0.17.18.0：users 显示名 display_name（登录账号不可改，用户名=显示名可改；默认取登录账号 @ 前部分）
    if (await ensureColumn(db, 'users', 'display_name', 'TEXT')) {
      await db.prepare(
        `UPDATE users SET display_name = CASE
          WHEN instr(username, '@') > 0 THEN substr(username, 1, instr(username, '@') - 1)
          ELSE username END
        WHERE display_name IS NULL OR display_name = ''`,
      ).run();
    }
    // v0.17.24.0：单据明细行独立日期 happened_at（每行商品可有自己的日期；历史行回退用单据日期）
    for (const t of ['sale_items', 'purchase_items'] as const) {
      await ensureColumn(db, t, 'happened_at', 'TEXT');
    }
    // v0.17.101.0 去单据化：商品行自包含店铺 client_id（同步/删除/统计按行走，不再依赖单据头）
    await ensureColumn(db, 'sale_items', 'client_id', 'TEXT');
    // v0.17.326.0：行序 sort（批量直编插入行保持插入位置；同单行按提交顺序展示）
    for (const t of ['sale_items', 'purchase_items'] as const) {
      await ensureColumn(db, t, 'sort', 'INTEGER NOT NULL DEFAULT 0');
    }
    // 头表（sales/purchases）仅旧库存在：删除行表自包含回填依赖头表数据，新库/已删头表库跳过
    const hasSalesHead = (await db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'sales'").first()) != null;
    const hasPurchasesHead = (await db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'purchases'").first()) != null;
    if (hasSalesHead) {
      await db.prepare(
        `UPDATE sale_items SET client_id = (SELECT s.client_id FROM sales s WHERE s.id = sale_items.sale_id)
         WHERE client_id IS NULL OR client_id = ''`,
      ).run();
    }
    // v0.17.104.0 彻底去单据化：商品行升级为独立主记录，头表字段（创建人/幂等键）全部并入行
    for (const t of ['sale_items', 'purchase_items'] as const) {
      await ensureColumn(db, t, 'created_by', 'TEXT');
    }
    for (const t of ['sale_items', 'purchase_items'] as const) {
      await ensureColumn(db, t, 'sync_key', 'TEXT');
    }
    if (hasSalesHead) {
      await db.prepare(
        `UPDATE sale_items SET created_by = (SELECT s.created_by FROM sales s WHERE s.id = sale_items.sale_id)
         WHERE created_by IS NULL OR created_by = ''`,
      ).run();
    }
    if (hasPurchasesHead) {
      await db.prepare(
        `UPDATE purchase_items SET created_by = (SELECT p.created_by FROM purchases p WHERE p.id = purchase_items.purchase_id)
         WHERE created_by IS NULL OR created_by = ''`,
      ).run();
    }
    // v0.17.82.0：明细行 happened_at 为 NULL 的历史行回填单据日期（此后查询可直接走列索引，无需 COALESCE 包裹导致全表扫）
    if (hasSalesHead) {
      await db.prepare(
        `UPDATE sale_items SET happened_at = (SELECT s.happened_at FROM sales s WHERE s.id = sale_items.sale_id)
         WHERE happened_at IS NULL`,
      ).run();
    }
    if (hasPurchasesHead) {
      await db.prepare(
        `UPDATE purchase_items SET happened_at = (SELECT p.happened_at FROM purchases p WHERE p.id = purchase_items.purchase_id)
         WHERE happened_at IS NULL`,
      ).run();
    }
    // v0.17.68.0：明细行级备注 note（每行商品可加备注；历史行回退单据级备注）
    for (const t of ['sale_items', 'purchase_items'] as const) {
      await ensureColumn(db, t, 'note', "TEXT DEFAULT ''");
    }
    // v0.17.175.0 进销单位换算（通用字段，不依赖具体商品）：
    // items.count_unit = 备货/库存计数单位（袋/个/份…，空=不折）；item_prices.per = 该价格行 1 单位折合计数单位数（1箱=40袋）
    // sale/purchase_items.count_qty = 本单折合计数数量（如进 1 箱(per40) 记 count_qty=40；卖 5 袋记 5），空=NULL 按 quantity 兜底
    await ensureColumn(db, 'items', 'count_unit', "TEXT DEFAULT ''");
    // 老库无 item_prices 表（极端残缺库）→ ensureColumn 对不存在表会抛错：先查表存在再加列
    const hasPricesTable = (await db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'item_prices'").first()) != null;
    if (hasPricesTable) {
      await ensureColumn(db, 'item_prices', 'per', 'REAL');
    }
    for (const t of ['sale_items', 'purchase_items'] as const) {
      await ensureColumn(db, t, 'count_qty', 'REAL');
    }
    for (const t of ['clients', 'items'] as const) {
      await ensureColumn(db, t, 'category_id', 'TEXT');
    }
    // clients 另有：记账开始/结束日期（结账周期起止）+ 每月起始日（1-28，1=自然月）+ 结账抹零配置
    await ensureColumn(db, 'clients', 'start_date', 'TEXT');
    await ensureColumn(db, 'clients', 'end_date', 'TEXT');
    await ensureColumn(db, 'clients', 'month_start_day', 'INTEGER NOT NULL DEFAULT 1');
    // v0.17.323.0：店铺级结账抹零（stage：none/txn/day/total；unit：yuan/jiao/fen）
    await ensureColumn(db, 'clients', 'round_stage', "TEXT NOT NULL DEFAULT 'none'");
    await ensureColumn(db, 'clients', 'round_unit', "TEXT NOT NULL DEFAULT 'yuan'");
    // v0.17.409.0：店铺级进位临界（round_carry 0.5 四舍五入/0.6 5舍6入；NULL=跟随全局，兼容旧库不突变欠款）
    await ensureColumn(db, 'clients', 'round_carry', 'REAL');
    // payments 平账减免列（waived：欠款 = Σsales − Σ(amount+waived)）
    await ensureColumn(db, 'payments', 'waived', 'REAL NOT NULL DEFAULT 0');
    // v0.16.26.0：支付表幂等键 sync_key（sales/purchases 头表已物理删除，行级携带 sync_key）
    await ensureColumn(db, 'payments', 'sync_key', 'TEXT');
    // v0.17.105.0 彻底删表：sale_items/purchase_items 为独立主记录（自包含 client_id/日期/备注/创建人/幂等键），
    // 物理删除 sales/purchases 头表——回填已全部并入行；旧库在此 DROP，新库（DDL 已无头表）IF EXISTS no-op。
    // 业务读路径（stats/attachments/clients/stocks/sync）已验证全部行级直查，无残留 JOIN。
    // 先重建行表去外键（SQLite 无法 ALTER 去除 FK；旧库行表 FK 引用将被删的头表——
    // 若外键约束开启，删头后 INSERT 行会违约失败）。幂等：foreign_key_list 已无对应头表则跳过。
    for (const [table, headTable, rebuild] of [
      ['sale_items', 'sales', `CREATE TABLE sale_items_new (
        id TEXT PRIMARY KEY, sale_id TEXT NOT NULL, item_id TEXT NOT NULL, client_id TEXT,
        unit TEXT NOT NULL, quantity REAL NOT NULL CHECK (quantity > 0),
        sale_price REAL NOT NULL DEFAULT 0, cost_price REAL NOT NULL DEFAULT 0, amount REAL NOT NULL DEFAULT 0,
        happened_at TEXT, note TEXT DEFAULT '', created_by TEXT, sync_key TEXT,
        created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
      )`],
      ['purchase_items', 'purchases', `CREATE TABLE purchase_items_new (
        id TEXT PRIMARY KEY, purchase_id TEXT NOT NULL, item_id TEXT NOT NULL,
        unit TEXT NOT NULL, quantity REAL NOT NULL CHECK (quantity > 0),
        purchase_price REAL NOT NULL DEFAULT 0, amount REAL NOT NULL DEFAULT 0,
        happened_at TEXT, note TEXT DEFAULT '', created_by TEXT, sync_key TEXT,
        created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
      )`],
    ] as const) {
      const fks = await db.prepare(`PRAGMA foreign_key_list(${table})`).all<{ table: string }>();
      if (!fks.results.some((x) => x.table === headTable)) continue;
      await db.prepare(rebuild).run();
      await db.prepare(
        `INSERT INTO ${table}_new (id, ${table === 'sale_items' ? 'sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount' : 'purchase_id, item_id, unit, quantity, purchase_price, amount'}, happened_at, note, created_at)
         SELECT id, ${table === 'sale_items' ? 'sale_id, client_id, item_id, unit, quantity, sale_price, cost_price, amount' : 'purchase_id, item_id, unit, quantity, purchase_price, amount'}, happened_at, note, COALESCE(created_at, strftime('%Y-%m-%dT%H:%M:%fZ','now')) FROM ${table}`,
      ).run();
      await db.prepare(`DROP TABLE ${table}`).run();
      await db.prepare(`ALTER TABLE ${table}_new RENAME TO ${table}`).run();
      // 重建索引（DROP 时随表删除）
      const relCol = table === 'sale_items' ? 'sale' : 'purchase';
      await db.prepare(`CREATE INDEX IF NOT EXISTS idx_${table}_${relCol} ON ${table} (${relCol}_id)`).run();
      await db.prepare(`CREATE INDEX IF NOT EXISTS idx_${table}_item ON ${table} (item_id)`).run();
      await db.prepare(`CREATE INDEX IF NOT EXISTS idx_${table}_date ON ${table} (happened_at)`).run();
    }
    await db.prepare('DROP TABLE IF EXISTS sales').run();
    await db.prepare('DROP TABLE IF EXISTS purchases').run();
    // 上面的行表重建（DROP TABLE）会连索引一起删掉：迁移链末尾再补一次全部索引。
    // 用完整清单而非旧的 8 个 marker，避免新增索引只在全新库生效。
    indexesReady = await ensureIndexes(db);
    // 迁移完成：写标记（INSERT OR REPLACE——老库首次部署后也置位，此后冷启动走快检）
    // v0.17.175 进销单位换算新增三列（items.count_unit/item_prices.per/行 count_qty）→
    // v0.17.222 审计操作端列（audit_logs.client_type）+ 登录设备表（devices）→
    // v0.17.229 设备 IP/版本列 → 快检版本 +1：老库重走全量迁移补齐新表/新列
    // v0.17.472 backup_runs 缺表事故 → 前置建表兜底 + 快检版本 '14'：老库（标记 13）重走全量迁移
    // v0.17.473 库存盘点 stock_adjustments 表 → 快检版本 '15'
    // v0.17.476 AI 记忆/会话/消息 3 表 → 快检版本 '16'
    // v0.17.478 AI 工具权限/运行审计/待授权 4 表 → 快检版本 '17'
    // 迁移链会回填/重建业务行表（UPDATE sale_items 等），这些写入绕过 sync_changes，
    // 游标不变 ⇒ 精确失效快照不会自行发现数据已变。收尾统一让全部快照失效（下次请求重算）。
    await db.prepare("DELETE FROM schema_meta WHERE key LIKE 'snapshot:%'").run();
    await db.prepare(
      "INSERT OR REPLACE INTO schema_meta (key, value) VALUES ('schema_version', '17')",
    ).run();
    schemaReady = true;
    } catch (err) {
      console.error('[taozhu] ensureSchema failed:', err);
      throw err;
    }
    });
  }
  // 热 isolate 也补索引：schemaReady 已真但 indexesReady 未达成时持续重试，直到所有索引建成功，
  // 否则冷启动期间 D1 不可用导致 ensureIndexes 没跑成会被 schemaReady 永久屏蔽
  // （生产库缺索引、每次带条件查询退化全表扫描、D1 rows_read 额度被烧穿的根因）
  if (!indexesReady && Date.now() >= indexRetryAfter) {
    try {
      indexesReady = await ensureIndexes(db);
      indexRetryAfter = indexesReady ? 0 : Date.now() + 60_000;
    } catch (e) {
      console.warn('[taozhu] 索引补齐失败，60s 后重试:', e);
      indexRetryAfter = Date.now() + 60_000;
    }
  }
}

/** 仅供测试：重置建表缓存（每个用例用独立内存库时需要） */
export function resetSchemaState(): void {
  schemaReady = false;
  indexesReady = false;
  indexRetryAfter = 0;
}