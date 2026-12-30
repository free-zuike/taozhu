/** 附件路由测试：R2 用内存 mock（put/get/list/delete），验证上传/列表/代理读取/删除与参数校验 */
import { beforeEach, describe, expect, it, vi } from 'vitest';
import app from '../src/index';
import { ensureSchema, resetSchemaState } from '../src/schema';
import { createStorage } from '../src/services/storage';
import { createFakeD1, fakeAssets } from './helpers/fake-d1';
import { runDailyMaintenance } from '../src/services/maintenance';

const JWT_SECRET = 'test-secret';
const BASE = 'http://localhost';

/** 内存 R2Bucket mock（仅实现本路由用到的接口） */
class FakeBucket {
  private store = new Map<string, { bytes: Uint8Array }>();
  /** 记录 list 调用次数，用于验证「一次性兜底扫描」后不再列 R2 */
  listCalls = 0;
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
  async list(opts?: { prefix?: string }) {
    this.listCalls++;
    const prefix = opts?.prefix ?? '';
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
      start(controller) {
        controller.enqueue(bytes);
        controller.close();
      },
    });
  }
  writeHttpMetadata(headers: Headers) { headers.set('content-type', 'image/jpeg'); }
}

type Env = { DB: unknown; ASSETS: typeof fakeAssets; JWT_SECRET: string; BUCKET: FakeBucket };

async function setup() {
  resetSchemaState();
  const db = await createFakeD1();
  await ensureSchema(db as never);
  const env: Env = { DB: db, ASSETS: fakeAssets, JWT_SECRET, BUCKET: new FakeBucket() };
  return env;
}

async function call(env: Env, method: string, path: string, token?: string, body?: unknown, isForm = false) {
  const headers: Record<string, string> = {};
  if (token) headers['Authorization'] = `Bearer ${token}`;
  let reqBody: BodyInit | undefined;
  if (body !== undefined) {
    if (isForm) {
      reqBody = body as FormData;
      // 不手动设 Content-Type：由 fetch/undici 自动附加 multipart boundary，否则解析失败
    } else {
      reqBody = JSON.stringify(body);
      headers['Content-Type'] = 'application/json';
    }
  }
  return app.request(`${BASE}${path}`, { method, headers, body: reqBody }, env as never);
}

async function loginAdmin(env: Env) {
  const res = await call(env, 'POST', '/api/v1/auth/bootstrap', undefined, { username: 'boss', password: 'admin1234' });
  return ((await res.json()) as { token: string }).token;
}

function photoForm(): FormData {
  const fd = new FormData();
  fd.append('photo', new File([new Uint8Array([0xff, 0xd8, 0xff, 0x00])], 'photo.jpg', { type: 'image/jpeg' }));
  return fd;
}

describe('交易附件（R2）', () => {
  let env: Env;
  let token: string;

  beforeEach(async () => {
    env = await setup();
    token = await loginAdmin(env);
  });

  it('上传、列表、代理读取、删除全链路', async () => {
    const up = await call(env, 'POST', '/api/v1/attachments?entity=sale&id=s1', token, photoForm(), true);
    if (up.status !== 201) console.log('DEBUG upload:', up.status, await up.text());
    expect(up.status).toBe(201);
    const { key } = (await up.json()) as { key: string };
    // 同图一份物理文件：key 按内容 md5 命名（不含实体/行 id，对齐参考实现；实体挂载在引用表）
    expect(key.startsWith('taozhu/images/attachments/')).toBe(true);
    expect(key.endsWith('.jpg')).toBe(true);

    const list = await (await call(env, 'GET', '/api/v1/attachments?entity=sale&id=s1', token)).json() as {
      attachments: Array<{ key: string; size: number }>;
    };
    expect(list.attachments).toHaveLength(1);
    expect(list.attachments[0].key).toBe(key);
    // size 不再逐条 list R2 反查（附件查看器/小程序不展示），统一 0（与 /bulk 口径一致）
    expect(list.attachments[0].size).toBe(0);

    const read = await call(env, 'GET', `/api/v1/attachments/${key}`, token);
    expect(read.status).toBe(200);
    expect(new Uint8Array(await read.arrayBuffer())).toEqual(new Uint8Array([0xff, 0xd8, 0xff, 0x00]));

    // 小程序 <image> 组件无法带 Authorization 头：读取需支持 ?token= 查询参数（对齐 WS 鉴权方式）
    const qRead = await call(env, 'GET', `/api/v1/attachments/${key}?token=${token}`, undefined);
    expect(qRead.status).toBe(200);
    expect(new Uint8Array(await qRead.arrayBuffer())).toEqual(new Uint8Array([0xff, 0xd8, 0xff, 0x00]));
    // 错误 token → 401
    const badRead = await call(env, 'GET', `/api/v1/attachments/${key}?token=bad.token.here`, undefined);
    expect(badRead.status).toBe(401);

    const del = await call(env, 'DELETE', `/api/v1/attachments?key=${key}&entity=sale&id=s1`, token);
    expect(del.status).toBe(204);
    const after = await (await call(env, 'GET', '/api/v1/attachments?entity=sale&id=s1', token)).json() as {
      attachments: unknown[];
    };
    expect(after.attachments).toHaveLength(0);
  });

  it('按前缀隔离：不同交易互不可见', async () => {
    await call(env, 'POST', '/api/v1/attachments?entity=sale&id=a', token, photoForm(), true);
    const other = await (await call(env, 'GET', '/api/v1/attachments?entity=sale&id=b', token)).json() as {
      attachments: unknown[];
    };
    expect(other.attachments).toHaveLength(0);
    const self = await (await call(env, 'GET', '/api/v1/attachments?entity=sale&id=a', token)).json() as {
      attachments: unknown[];
    };
    expect(self.attachments).toHaveLength(1);
  });

  it('参数校验：entity 非法 / 缺 id / 无文件 → 400', async () => {
    expect((await call(env, 'POST', '/api/v1/attachments?entity=xxx&id=a', token, photoForm())).status).toBe(400);
    expect((await call(env, 'GET', '/api/v1/attachments?entity=sale', token)).status).toBe(400);
    const empty = new FormData();
    const up = await call(env, 'POST', '/api/v1/attachments?entity=sale&id=a', token, empty);
    expect(up.status).toBe(400);
  });

  it('MD5 去重：同一张图重复上传 → 同一 key，列表只有一份', async () => {
    const up1 = await call(env, 'POST', '/api/v1/attachments?entity=sale&id=s1', token, photoForm(), true);
    const up2 = await call(env, 'POST', '/api/v1/attachments?entity=sale&id=s1', token, photoForm(), true);
    const k1 = ((await up1.json()) as { key: string }).key;
    const k2 = ((await up2.json()) as { key: string }).key;
    expect(k1).toBe(k2); // 同内容 → 同 MD5 → 同 key（幂等覆盖）
    const list = await (await call(env, 'GET', '/api/v1/attachments?entity=sale&id=s1', token)).json() as {
      attachments: unknown[];
    };
    expect(list.attachments).toHaveLength(1);
  });

  it('旧前缀兼容：taozhu 前缀上线前的遗留附件仍可列出', async () => {
    // 模拟旧规范（v0.13.1 前 key=sale/id/xx.jpg）遗留数据
    await env.BUCKET.put('sale/a/legacy.jpg', new Uint8Array([1, 2, 3]));
    const list = await (await call(env, 'GET', '/api/v1/attachments?entity=sale&id=a', token)).json() as {
      attachments: Array<{ key: string }>;
    };
    expect(list.attachments).toHaveLength(1);
    expect(list.attachments[0].key).toBe('sale/a/legacy.jpg');
  });

  it('未登录 → 401', async () => {
    expect((await call(env, 'GET', '/api/v1/attachments?entity=sale&id=a')).status).toBe(401);
  });

  it('云端孤儿扫描：R2 附件对照 D1 单据，无对应单据的列为孤儿', async () => {
    // 建一笔真实出货单 s1（在用），附件挂上去 → 不算孤儿
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-02',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    // 上传到在用 sale（不算孤儿）
    const up1 = await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json() as { key: string };
    // 直接塞孤儿附件：挂在不存在的 sale/ghost（单据已删的残留）
    const ghostKey = 'taozhu/images/attachments/sale/ghost123/deadbeef.jpg';
    await env.BUCKET.put(ghostKey, new Uint8Array([9, 9, 9]));
    // 历史前缀孤儿
    const legacyGhost = 'sale/olddeleted/legacy.jpg';
    await env.BUCKET.put(legacyGhost, new Uint8Array([8, 8, 8]));

    const scan = await (await call(env, 'GET', '/api/v1/attachments/orphans', token)).json() as {
      orphans: Array<{ key: string; id: string }>;
      total: number;
    };
    // 在用 sale 的附件不出现；2 个孤儿出现
    expect(scan.orphans.some((o) => o.key === up1.key)).toBe(false);
    expect(scan.orphans.some((o) => o.key === ghostKey)).toBe(true);
    expect(scan.orphans.some((o) => o.key === legacyGhost)).toBe(true);
    // 在用 sale 的 id 不出现在孤儿列表
    expect(scan.orphans.every((o) => o.id !== saleId)).toBe(true);
  });

  it('在用附件扫描：R2 附件对照 D1 单据，有对应单据的列为在用（同步后据此下载本地副本）', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-02',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    // 上传到在用 sale（在用）
    const up1 = await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json() as { key: string };
    // 孤儿：不存在的 sale/ghost（不应出现在在用列表）
    const ghostKey = 'taozhu/images/attachments/sale/ghost123/deadbeef.jpg';
    await env.BUCKET.put(ghostKey, new Uint8Array([9, 9, 9]));

    const scan = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as {
      attachments: Array<{ key: string; id: string; entity: string; file: string }>;
      total: number;
    };
    // 在用 sale 的附件出现在列表；孤儿不出现
    expect(scan.attachments.some((o) => o.key === up1.key)).toBe(true);
    expect(scan.attachments.some((o) => o.key === ghostKey)).toBe(false);
    expect(scan.attachments.length).toBe(1);
    // 规范化三元组：entity/id/file 与 key 对照（前端同步下载/清理页在用判定直接用，不做正则）
    const hit = scan.attachments[0];
    expect(hit.entity).toBe('sale');
    expect(hit.id).toBe(saleId);
    expect(hit.file).toBe(up1.key.split('/').pop());
  });

  it('历史兜底补写引用表：旧格式在用对象（引用表无行）→ in-use 列出并补写，二次调用走引用表权威', async () => {
    // 在用 sale + 旧格式 R2 对象（未写引用表的存量：如 v0.17.84 前 sale/s1/a.jpg 根级前缀）
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-03',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    // 直接塞 R2 旧格式在用对象（不经过上传接口 = 引用表无行），并放一个无关孤儿对象
    const legacyKey = `sale/${saleId}/legacy.jpg`;
    await env.BUCKET.put(legacyKey, new Uint8Array([7, 7, 7]));
    const ghostKey = 'taozhu/images/attachments/sale/ghost456/deadbeef.jpg';
    await env.BUCKET.put(ghostKey, new Uint8Array([9, 9, 9]));

    const first = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as {
      attachments: Array<{ key: string; id: string; entity: string; file: string }>;
    };
    expect(first.attachments.some((o) => o.key === legacyKey)).toBe(true); // 在用旧格式对象列入
    expect(first.attachments.some((o) => o.key === ghostKey)).toBe(false); // 孤儿不列

    // 补写引用表后：二次调用 in-use 该对象仍列出且引用表已有行（幂等收敛，本地 putAll 可对齐）
    const second = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as {
      attachments: Array<{ key: string; id: string; entity: string; file: string }>;
    };
    expect(second.attachments.some((o) => o.key === legacyKey)).toBe(true);
    const row = await env.DB.prepare(
      "SELECT COUNT(*) AS n FROM attachment_refs WHERE file_key = ? AND entity = 'sale' AND entity_id = ?",
    ).bind(legacyKey, saleId).first<{ n: number }>();
    expect(row?.n ?? 0).toBe(1);
  });

  it('一次性兜底扫描：首次落标记后不再列 R2；删标记可强制重扫（省每同步 7 前缀分页）', async () => {
    // 空库无遗留：首次同步列全 R2 前缀并落 schema_meta 标记
    const first = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as { attachments: unknown[] };
    expect(first.attachments).toHaveLength(0);
    const afterFirst = env.BUCKET.listCalls;
    expect(afterFirst).toBeGreaterThan(0);
    const meta = await (env.DB as FakeD1).prepare(
      "SELECT value FROM schema_meta WHERE key = 'attachment_legacy_scan_done'",
    ).first<{ value: string }>();
    expect(meta?.value).toBe('1');

    // 第二次同步：标记命中 → 不再列任何 R2 前缀，结果仍一致
    await call(env, 'GET', '/api/v1/attachments/in-use', token);
    expect(env.BUCKET.listCalls).toBe(afterFirst);

    // 删除标记 → 强制重扫（数据恢复/迁移后的手动通道）
    await (env.DB as FakeD1).prepare("DELETE FROM schema_meta WHERE key = 'attachment_legacy_scan_done'").run();
    await call(env, 'GET', '/api/v1/attachments/in-use', token);
    expect(env.BUCKET.listCalls).toBeGreaterThan(afterFirst);
  });

  it('in-use 不再自动清除引用（避免误删尚未同步到云端的交易附件）', async () => {
    // 真实单据 + 正常引用（应保留并列出）
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-09',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };
    // 坏引用：目标单据不存在（如实体尚未同步到云端 / 删除交易时引用清理失败残留）
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 'ghost-sale', 'taozhu/images/attachments/sale/ghost-sale/deadbeef.jpg', 'm0')",
    ).bind('ref-ghost').run();

    const scan = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as {
      attachments: Array<{ key: string }>;
    };
    // 真实引用保留并列出
    expect(scan.attachments.some((o) => o.key === up.key)).toBe(true);
    // 引用表即权威在用：所有引用（含坏引用）都列出，不再基于"inUse 快照缺失"就删除并广播 delete——
    // 否则交易尚未同步到云端（如 D1 额度耗尽期间）会被误判为"已删除"，导致跨设备附件被删
    // （用户"附件持续数天完全丢失"根因，v0.17.482 修复）
    expect(scan.attachments.some((o) => o.key === 'taozhu/images/attachments/sale/ghost-sale/deadbeef.jpg')).toBe(true);
    // 坏引用行不再被 in-use 自愈清除（清理交给 /attachments/orphans，手动触发且有在用防误删）
    const ghost = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE id = 'ref-ghost'").first<{ n: number }>();
    expect(ghost?.n ?? 0).toBe(1);
  });

  it('附件引用表：上传写引用、删附件清引用、删单据级联清引用', async () => {
    // 建真实单据
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-05',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;

    // 上传 → refs 表有对应行
    const up = await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json() as { key: string };
    const refs = await (env.DB as FakeD1).prepare(
      "SELECT id, entity, entity_id, file_key FROM attachment_refs WHERE entity = 'sale' AND entity_id = ?",
    ).bind(saleId).all<{ id: string; entity: string; entity_id: string; file_key: string }>();
    expect(refs.results.length).toBe(1);
    expect(refs.results[0].file_key).toBe(up.key);

    // 删除单个附件 → refs 行被清（新格式内容 key 解析不出实体，须带 entity/id 防误删共享）
    await call(env, 'DELETE', `/api/v1/attachments?key=${up.key}&entity=sale&id=${saleId}`, token);
    const afterDel = await (env.DB as FakeD1).prepare(
      "SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'sale' AND entity_id = ?",
    ).bind(saleId).first<{ n: number }>();
    expect(afterDel?.n ?? 0).toBe(0);

    // 重新上传，删单据 → 归档到回收站：附件引用保留（恢复后凭证完整）
    const up2 = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };
    const delSale = await call(env, 'DELETE', `/api/v1/sales/${saleId}`, token);
    expect(delSale.status).toBe(204);
    const afterSale = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs").first<{ n: number }>();
    expect(afterSale?.n ?? 0).toBe(1);
    // 彻底清除回收站记录 → 才是真正清理点（删引用 + 零引用文件物理删）
    const trashList = (await (await call(env, 'GET', '/api/v1/trash', token)).json()) as { items: Array<{ id: string }> };
    expect(trashList.items.length).toBe(1);
    const purge = await call(env, 'DELETE', `/api/v1/trash/${trashList.items[0].id}`, token);
    expect(purge.status).toBe(204);
    const afterPurge = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs").first<{ n: number }>();
    expect(afterPurge?.n ?? 0).toBe(0);
    const gone = await call(env, 'GET', `/api/v1/attachments/${up2.key}`, token);
    expect(gone.status).toBe(404);
  });

  it('删除交易 → 附件随回收站保留，彻底清除后才全清（整单与单行两条路径）', async () => {
    // 建真实单据（2 明细行）
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const priceId = items.items[0].prices[0].id;
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-05',
      items: [
        { price_id: priceId, quantity: 1 },
        { price_id: priceId, quantity: 2 },
      ],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const detail = (await (await call(env, 'GET', `/api/v1/sales/${saleId}`, token)).json()) as {
      items: Array<{ id: string }>;
    };
    const [line1, line2] = detail.items.map((x) => x.id);

    // 两行各传一张凭证（行级 sale_item 引用；不同内容 = 不同 key 物理文件，同图则共享一份）
    const up1 = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale_item&id=${line1}`, token, photoForm(), true)).json()) as { key: string };
    const fd2 = new FormData();
    fd2.append('photo', new File([new Uint8Array([0xff, 0xd8, 0xff, 0x05])], 'photo2.jpg', { type: 'image/jpeg' }));
    const up2 = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale_item&id=${line2}`, token, fd2, true)).json()) as { key: string };
    // 同图一份物理文件：key 按内容 md5 命名（不含行 id，对齐参考实现）
    expect(up1.key.startsWith('taozhu/images/attachments/')).toBe(true);
    expect(up2.key.startsWith('taozhu/images/attachments/')).toBe(true);
    expect(up1.key).not.toBe(up2.key);
    const total0 = (await (await call(env, 'GET', '/api/v1/attachments/total', token)).json()) as { total: number };
    expect(total0.total).toBe(2);

    // 删除单行（line1）→ 该行附件清、line2 与单据保留
    const delLine = await call(env, 'DELETE', `/api/v1/sales/items/${line1}`, token);
    expect(delLine.status).toBe(200);
    const afterLine = (await (await call(env, 'GET', '/api/v1/attachments/total', token)).json()) as { total: number };
    expect(afterLine.total).toBe(1);
    const lineRefs = await (env.DB as FakeD1).prepare(
      "SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'sale_item' AND entity_id = ?",
    ).bind(line1).first<{ n: number }>();
    expect(lineRefs?.n ?? 0).toBe(0);

    // 删除整单（剩 line2 为末行）→ 归档到回收站：附件引用保留（恢复后凭证完整），彻底清除才全清
    const delSale = await call(env, 'DELETE', `/api/v1/sales/${saleId}`, token);
    expect(delSale.status).toBe(204);
    const totalAfterVoid = (await (await call(env, 'GET', '/api/v1/attachments/total', token)).json()) as { total: number };
    expect(totalAfterVoid.total).toBe(1);
    const refsAfterVoid = await (env.DB as FakeD1).prepare('SELECT COUNT(*) AS n FROM attachment_refs').first<{ n: number }>();
    expect(refsAfterVoid?.n ?? 0).toBe(1);
    const trashList = (await (await call(env, 'GET', '/api/v1/trash', token)).json()) as { items: Array<{ id: string }> };
    expect(trashList.items.length).toBe(1);
    const purge = await call(env, 'DELETE', `/api/v1/trash/${trashList.items[0].id}`, token);
    expect(purge.status).toBe(204);
    const totalEnd = (await (await call(env, 'GET', '/api/v1/attachments/total', token)).json()) as { total: number };
    expect(totalEnd.total).toBe(0);
    const refsEnd = await (env.DB as FakeD1).prepare('SELECT COUNT(*) AS n FROM attachment_refs').first<{ n: number }>();
    expect(refsEnd?.n ?? 0).toBe(0);
    const gone = await call(env, 'GET', `/api/v1/attachments/${up2.key}`, token);
    expect(gone.status).toBe(404);
  });

  it('counts 单据级统计计入明细行前缀（整单凭证=批量存入各行的行级图）', async () => {
    // 建真实单据（1 明细行，取出行 id）
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-10',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const lineRows = await (env.DB as FakeD1).prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(saleId).all<{ id: string }>();
    const lineId = lineRows.results[0].id;

    // 只有行级图（整单凭证批量存入各行的形态）：单据级 counts 应计 1
    await call(env, 'POST', `/api/v1/attachments?entity=sale_item&id=${lineId}`, token, photoForm(), true);
    const c1 = await (await call(env, 'POST', '/api/v1/attachments/counts', token, {
      entity: 'sale', ids: [saleId],
    })).json() as { counts: Record<string, number> };
    expect(c1.counts[saleId]).toBe(1);

    // 单据级历史份 + 行级份 = 2（客户端整单图标=单据份+行份合计）
    await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true);
    const c2 = await (await call(env, 'POST', '/api/v1/attachments/counts', token, {
      entity: 'sale', ids: [saleId],
    })).json() as { counts: Record<string, number> };
    expect(c2.counts[saleId]).toBe(2);

    // 行级 counts 不受影响：只计该行自身前缀
    const cl = await (await call(env, 'POST', '/api/v1/attachments/counts', token, {
      entity: 'sale_item', ids: [lineId],
    })).json() as { counts: Record<string, number> };
    expect(cl.counts[lineId]).toBe(1);
  });

  it('删除孤儿：仅删无引用的附件，在用附件不动；非 admin 拒绝', async () => {
    // 塞孤儿 + 在用
    await call(env, 'POST', '/api/v1/clients', token, { name: '店B' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '土豆', prices: [{ unit: '斤', purchase_price: 1, sale_price: 1.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-03',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 2 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const inUseKey = ((await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string }).key;
    const ghostKey = 'taozhu/images/attachments/sale/ghost999/x.jpg';
    await env.BUCKET.put(ghostKey, new Uint8Array([7]));

    // 非 admin（无 token）→ 401
    expect((await call(env, 'DELETE', '/api/v1/attachments/orphans', undefined, { keys: [ghostKey] })).status).toBe(401);

    // admin 删除孤儿
    const del = await (await call(env, 'DELETE', '/api/v1/attachments/orphans', token, { keys: [ghostKey, inUseKey] })).json() as { deleted: number };
    expect(del.deleted).toBe(1); // 只删了孤儿，在用 sale 的没删

    // ghost 已删，在用仍可用
    const ghostStill = await env.BUCKET.get(ghostKey);
    expect(ghostStill).toBeNull();
    const inUseStill = await env.BUCKET.get(inUseKey);
    expect(inUseStill).not.toBeNull();
  });

  it('附件计数：不再按 90 分批 IN 扫 attachment_refs / 回表 sale_items（rows_read 护栏）', async () => {
    // 250 个 id：旧实现按 90 分批会产生 3 条实体级 + 3 条行级分批回表 SQL
    const ids = Array.from({ length: 250 }, (_, i) => `s-${i}`);
    const db = env.DB as FakeD1;
    const sqls: string[] = [];
    const orig = db.prepare.bind(db);
    const spy = vi.spyOn(db, 'prepare').mockImplementation(((sql: string) => {
      sqls.push(sql);
      return orig(sql);
    }) as typeof db.prepare);
    try {
      const res = await call(env, 'POST', '/api/v1/attachments/counts', token, { entity: 'sale', ids });
      expect(res.status).toBe(200);
      expect(((await res.json()) as { total: number }).total).toBe(0);
    } finally {
      spy.mockRestore();
    }
    const refQueries = sqls.filter((s) => /FROM attachment_refs/i.test(s));
    expect(refQueries).toHaveLength(2); // 单据级 GROUP BY 1 条 + 行级 JOIN 聚合 1 条，与 ids 数量无关
    expect(refQueries.some((s) => /entity_id\s+IN\s*\(/i.test(s))).toBe(false);
    expect(refQueries.some((s) => /GROUP BY entity_id/i.test(s))).toBe(true);
    expect(refQueries.some((s) => /JOIN sale_items/i.test(s) && /GROUP BY si\.sale_id/i.test(s))).toBe(true);
    // 旧形态：每 90 个单据 id 一次 `WHERE sale_id IN (...)` 回表扫 sale_items
    expect(sqls.filter((s) => /FROM sale_items/i.test(s) && /sale_id\s+IN\s*\(/i.test(s))).toHaveLength(0);
  });

  it('单据级行级附件：单次 JOIN 聚合且按店铺隔离（counts 与 sync/panel 两条路径）', async () => {
    const db = env.DB as FakeD1;
    // 120 个单据 × 2 明细行（超过 D1 单条 100 绑定参数上限，旧实现必分批）
    for (let i = 0; i < 120; i++) {
      for (let j = 0; j < 2; j++) {
        await db.prepare(
          `INSERT INTO sale_items (id, sale_id, item_id, client_id, unit, quantity)
           VALUES (?, ?, ?, ?, ?, 1)`,
        ).bind(`l-${i}-${j}`, `s-${i}`, 'it', 'shopA', '斤').run();
      }
    }
    await db.prepare(
      `INSERT INTO sale_items (id, sale_id, item_id, client_id, unit, quantity)
       VALUES (?, ?, ?, ?, ?, 1)`,
    ).bind('l-other', 's-other', 'it', 'shopB', '斤').run();
    // 本店 3 条行级引用（s-0 两行、s-119 一行），他店 1 条应被隔离
    for (const [rid, line] of [['r1', 'l-0-0'], ['r2', 'l-0-1'], ['r3', 'l-119-0'], ['r4', 'l-other']]) {
      await db.prepare(
        'INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, ?, ?, ?, ?)',
      ).bind(rid, 'sale_item', line, `taozhu/images/attachments/${rid}.jpg`, rid).run();
    }

    const sqls: string[] = [];
    const orig = db.prepare.bind(db);
    const spy = vi.spyOn(db, 'prepare').mockImplementation(((sql: string) => {
      sqls.push(sql);
      return orig(sql);
    }) as typeof db.prepare);
    let countsBody: { counts: Record<string, number>; total: number; ids: string[] };
    let panelBody: Record<string, unknown>;
    try {
      const res = await call(env, 'POST', '/api/v1/attachments/counts', token, { entity: 'sale', client_id: 'shopA' });
      expect(res.status).toBe(200);
      countsBody = (await res.json()) as typeof countsBody;
      const panel = await call(env, 'GET', '/api/v1/sync/panel?client_id=shopA', token);
      expect(panel.status).toBe(200);
      panelBody = (await panel.json()) as Record<string, unknown>;
    } finally {
      spy.mockRestore();
    }

    expect(countsBody.ids).toHaveLength(120);
    expect(countsBody.counts['s-0']).toBe(2);
    expect(countsBody.counts['s-119']).toBe(1);
    expect(countsBody.counts['s-other']).toBeUndefined();
    expect(countsBody.total).toBe(3);
    expect((panelBody.client_sale_attach as { total: number }).total).toBe(3);
    // 两个调用点都各只有 1 条 JOIN 聚合，且彻底没有 sale_id IN(...) 分批回表
    expect(sqls.filter((s) => /FROM sale_items/i.test(s) && /sale_id\s+IN\s*\(/i.test(s))).toHaveLength(0);
    expect(sqls.filter((s) => /JOIN sale_items/i.test(s) && /GROUP BY si\.sale_id/i.test(s))).toHaveLength(2);
  });

  it('孤儿扫描：一次性兜底标记落库后不再全表扫 5 张业务表（rows_read 护栏）', async () => {
    const db = env.DB as FakeD1;
    await call(env, 'GET', '/api/v1/attachments/in-use', token); // 落 attachment_legacy_scan_done
    const marker = await db.prepare(
      "SELECT value FROM schema_meta WHERE key = 'attachment_legacy_scan_done'",
    ).first<{ value: string }>();
    expect(marker?.value).toBe('1');

    const sqls: string[] = [];
    const orig = db.prepare.bind(db);
    const spy = vi.spyOn(db, 'prepare').mockImplementation(((sql: string) => {
      sqls.push(sql);
      return orig(sql);
    }) as typeof db.prepare);
    try {
      expect((await call(env, 'GET', '/api/v1/attachments/orphans', token)).status).toBe(200);
      expect((await call(env, 'DELETE', '/api/v1/attachments/orphans', token, { keys: ['sale/none/x.jpg'] })).status).toBe(200);
    } finally {
      spy.mockRestore();
    }
    expect(sqls.some((s) => /SELECT DISTINCT sale_id AS id FROM sale_items/i.test(s))).toBe(false);
    expect(sqls.some((s) => /SELECT id FROM sale_items/i.test(s))).toBe(false);
    expect(sqls.some((s) => /FROM purchase_items/i.test(s) && !/WHERE/i.test(s))).toBe(false);
    expect(sqls.some((s) => /SELECT file_key FROM attachment_refs/i.test(s))).toBe(true); // 引用表权威仍在
  });
});

describe('附件删除走同步变更流（引用变更流驱动：本地删 → push → 云端删引用+GC → 其他端 pull 同步删）', () => {
  let env: Env;
  let token: string;

  beforeEach(async () => {
    env = await setup();
    token = await loginAdmin(env);
  });

  it('push attachment delete 后：引用表被清、R2 文件被 GC、in-use 不再列出', async () => {
    // 建真实单据 + 上传两附件 → 2 条引用
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-06',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const up1 = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };
    const fd2 = new FormData();
    fd2.append('photo', new File([new Uint8Array([0xff, 0xd8, 0xff, 0x01])], 'photo2.jpg', { type: 'image/jpeg' }));
    const up2 = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, fd2, true)).json()) as { key: string };
    expect(up1.key).not.toBe(up2.key); // 不同内容 → 不同 key
    const refs0 = await (env.DB as FakeD1).prepare('SELECT COUNT(*) AS n FROM attachment_refs').first<{ n: number }>();
    expect(refs0?.n).toBe(2);

    // 模拟 App 删除其中一张：push attachment delete 变更（payload.file_key）→ 云端删该引用 + GC 文件
    const delPush = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-delete-test',
      changes: [
        {
          entity_type: 'attachment', entity_sync_id: up1.key, action: 'delete',
          updated_at: new Date().toISOString(),
          // 新格式内容 key 解析不出实体 → payload 带 entity/id（对齐新客户端，防共用图误删）
          payload: { file_key: up1.key, entity: 'sale', id: saleId },
        },
      ],
    });
    const delRes = (await delPush.json()) as { accepted: number; rejected: number };
    expect(delRes.accepted).toBe(1);
    expect(delRes.rejected).toBe(0);

    // 引用表只剩 up2；up1 R2 文件被 GC（零引用）；in-use 只列 up2
    const refs1 = await (env.DB as FakeD1).prepare('SELECT file_key FROM attachment_refs').all<{ file_key: string }>();
    expect(refs1.results.length).toBe(1);
    expect(refs1.results[0].file_key).toBe(up2.key);
    expect(await env.BUCKET.get(up1.key)).toBeNull();
    expect(await env.BUCKET.get(up2.key)).not.toBeNull();

    const inUse = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as {
      attachments: Array<{ key: string }>;
    };
    expect(inUse.attachments.some((a) => a.key === up1.key)).toBe(false);
    expect(inUse.attachments.some((a) => a.key === up2.key)).toBe(true);
  });

  it('一图多单共用：删除一个实体的引用，文件与其他实体的引用行都保留', async () => {
    // 建两个单据，同一内容（同 md5）各传一次（不同 entity_id → 两个 key）
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-07',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const upA = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };

    // 另一实体也引用同一文件（共用图场景）
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 'other-sale', ?, 'deadbeef')",
    ).bind('ref-other', upA.key).run();
    const delPush = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-c',
      changes: [{
        entity_type: 'attachment', entity_sync_id: upA.key, action: 'delete',
        updated_at: new Date().toISOString(),
        // 新客户端带 entity/id（新格式内容 key 解析不出实体，靠三元组定位，防共用图误删）
        payload: { file_key: upA.key, entity: 'sale', id: saleId },
      }],
    });
    expect(((await delPush.json()) as { accepted: number }).accepted).toBe(1);
    // 文件保留，且其他实体的引用行也保留（实体级删除，不伤共用引用）
    expect(await env.BUCKET.get(upA.key)).not.toBeNull();
    const refs = await (env.DB as FakeD1).prepare('SELECT id, entity, entity_id FROM attachment_refs').all<{ id: string; entity: string; entity_id: string }>();
    expect(refs.results).toHaveLength(1);
    expect(refs.results[0].id).toBe('ref-other');
  });

  it('attachment delete 带 entity/id：只删该实体引用，共用文件与其他实体引用保留', async () => {
    // 同一文件被两个实体引用（共用图），从一端删除（payload 带 entity/id，新客户端）
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 's-a', 'taozhu/images/attachments/sale/s-a/f.jpg', 'm1')",
    ).bind('r1').run();
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 's-b', 'taozhu/images/attachments/sale/s-a/f.jpg', 'm1')",
    ).bind('r2').run();
    await env.BUCKET.put('taozhu/images/attachments/sale/s-a/f.jpg', new Uint8Array([1]));
    const delPush = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-d',
      changes: [{
        entity_type: 'attachment', entity_sync_id: 'taozhu/images/attachments/sale/s-a/f.jpg', action: 'delete',
        updated_at: new Date().toISOString(),
        payload: { file_key: 'taozhu/images/attachments/sale/s-a/f.jpg', entity: 'sale', id: 's-a' },
      }],
    });
    expect(((await delPush.json()) as { accepted: number }).accepted).toBe(1);
    // 只删了 s-a 的引用；s-b 引用行与 R2 文件都保留
    const refs = await (env.DB as FakeD1).prepare('SELECT id FROM attachment_refs').all<{ id: string }>();
    expect(refs.results.map((r) => r.id)).toEqual(['r2']);
    expect(await env.BUCKET.get('taozhu/images/attachments/sale/s-a/f.jpg')).not.toBeNull();
  });

  it('DELETE /attachments?key= 共用图：只删本实体引用行，文件与其他实体引用保留', async () => {
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 's-a', 'taozhu/images/attachments/sale/s-a/f.jpg', 'm1')",
    ).bind('ra').run();
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 's-b', 'taozhu/images/attachments/sale/s-a/f.jpg', 'm1')",
    ).bind('rb').run();
    await env.BUCKET.put('taozhu/images/attachments/sale/s-a/f.jpg', new Uint8Array([1]));
    const del = await call(env, 'DELETE', '/api/v1/attachments?key=taozhu/images/attachments/sale/s-a/f.jpg', token);
    expect(del.status).toBe(204);
    const refs = await (env.DB as FakeD1).prepare('SELECT id FROM attachment_refs').all<{ id: string }>();
    expect(refs.results.map((r) => r.id)).toEqual(['rb']);
    expect(await env.BUCKET.get('taozhu/images/attachments/sale/s-a/f.jpg')).not.toBeNull();
  });

  it('新格式内容 key：DELETE 必须带 entity/id（防共用图误删）；带参按实体删引用，零引用才回收 R2', async () => {
    // 同一张图（同内容=同 key）挂到两个实体引用（同图一份物理文件、两行共享）
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale_item&id=l1`, token, photoForm(), true)).json()) as { key: string };
    await call(env, 'POST', `/api/v1/attachments?entity=sale_item&id=l2`, token, photoForm(), true);
    // 新格式 key = md5-only（解析不出实体）：无 entity/id → 拒绝（防误删共享）
    const bare = await call(env, 'DELETE', `/api/v1/attachments?key=${up.key}`, token);
    expect(bare.status).toBe(400);
    // 带实体 → 只删该行引用，另一行引用 + R2 物理文件保留
    const delL1 = await call(env, 'DELETE', `/api/v1/attachments?key=${up.key}&entity=sale_item&id=l1`, token);
    expect(delL1.status).toBe(204);
    const refs1 = await (env.DB as FakeD1).prepare("SELECT entity_id FROM attachment_refs WHERE file_key = ?").bind(up.key).all<{ entity_id: string }>();
    expect(refs1.results.map((r) => r.entity_id)).toEqual(['l2']);
    expect(await env.BUCKET.get(up.key)).not.toBeNull();
    // 删最后一处引用 → 零引用才物理删 R2
    const delL2 = await call(env, 'DELETE', `/api/v1/attachments?key=${up.key}&entity=sale_item&id=l2`, token);
    expect(delL2.status).toBe(204);
    const refs2 = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE file_key = ?").bind(up.key).first<{ n: number }>();
    expect(refs2?.n ?? 0).toBe(0);
    expect(await env.BUCKET.get(up.key)).toBeNull();
  });

  it('单据 upsert 不带 attachments 字段 → 现有附件引用保留（不收敛不误删）', async () => {
    // 建单据 + 上传附件（引用行在）
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-08',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };
    // push 单据 upsert（payload 无 attachments 字段——历史/页面保存快照形态；items 为真实明细行）
    const ts = new Date().toISOString();
    const itPush = await call(env, 'GET', '/api/v1/items', token);
    const itemRows = ((await itPush.json()) as { items: Array<{ id: string; prices: Array<{ id: string; unit: string }> }> }).items;
    const push = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-e',
      changes: [{
        entity_type: 'sale', entity_sync_id: saleId, action: 'upsert',
        updated_at: ts,
        payload: {
          id: saleId, client_id: clients.clients[0].id, happened_at: '2026-01-08', note: '', total: 2.5,
          items: [{ id: 'si-e1', item_id: itemRows[0].id, unit: '斤', quantity: 1, sale_price: 2.5, cost_price: 2, amount: 2.5, happened_at: '2026-01-08', note: '' }],
        },
      }],
    });
    expect(((await push.json()) as { accepted: number }).accepted).toBe(1);
    // 引用保留、文件保留、in-use 仍列出（附件不被误删）
    const refs = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'sale' AND entity_id = ?").bind(saleId).first<{ n: number }>();
    expect(refs?.n ?? 0).toBe(1);
    expect(await env.BUCKET.get(up.key)).not.toBeNull();
  });

  it('单据 upsert 带 attachments 差集 → 只删本单据移出的引用；共用文件被其他实体引用则保留', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-09',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    // 挂两张附件（不同内容 → 不同 key）
    const up1 = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };
    const fd2 = new FormData();
    fd2.append('photo', new File([new Uint8Array([0xff, 0xd8, 0xff, 0x02])], 'photo2.jpg', { type: 'image/jpeg' }));
    const up2 = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, fd2, true)).json()) as { key: string };
    // 共用场景：up1 也被另一实体引用（保护文件）
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale', 'shared-x', ?, 'm2')",
    ).bind('ref-shared', up1.key).run();
    // push 单据 upsert：attachments 只保留 up2（up1 被移出）→ 只删本单据 up1 引用；文件因共用保留
    const ts = new Date().toISOString();
    const itPush = await call(env, 'GET', '/api/v1/items', token);
    const itemRows = ((await itPush.json()) as { items: Array<{ id: string }> }).items;
    const push = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-f',
      changes: [{
        entity_type: 'sale', entity_sync_id: saleId, action: 'upsert',
        updated_at: ts,
        payload: {
          id: saleId, client_id: clients.clients[0].id, happened_at: '2026-01-09', note: '', total: 2.5,
          items: [{ id: 'si-f1', item_id: itemRows[0].id, unit: '斤', quantity: 1, sale_price: 2.5, cost_price: 2, amount: 2.5, happened_at: '2026-01-09', note: '' }],
          attachments: [up2.key],
        },
      }],
    });
    expect(((await push.json()) as { accepted: number }).accepted).toBe(1);
    // 本单据只剩 up2 引用；共用引用 ref-shared 保留；up1 文件保留
    const refs = await (env.DB as FakeD1).prepare("SELECT id, file_key FROM attachment_refs WHERE entity = 'sale' AND entity_id = ?").bind(saleId).all<{ id: string; file_key: string }>();
    expect(refs.results.map((r) => r.file_key)).toEqual([up2.key]);
    const shared = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE file_key = ?").bind(up1.key).first<{ n: number }>();
    expect(shared?.n ?? 0).toBe(1); // 只剩 shared-x 的引用
    expect(await env.BUCKET.get(up1.key)).not.toBeNull();
    expect(await env.BUCKET.get(up2.key)).not.toBeNull();
  });

  it('收敛迁移：同单同图行级引用 → in-use 后合并为单据级一条（识别图整单一份），单行独立凭证保留', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-01-11',
      items: [
        { price_id: items.items[0].prices[0].id, quantity: 1 },
        { price_id: items.items[0].prices[0].id, quantity: 2 },
        { price_id: items.items[0].prices[0].id, quantity: 3 },
      ],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const lineRows = await (env.DB as FakeD1).prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(saleId).all<{ id: string }>();
    expect(lineRows.results.length).toBe(3);
    const lines = lineRows.results.map((r) => r.id);
    const db = env.DB as FakeD1;
    // 模拟 0.17.295/296 扩散产物：同一张识别图（同 file_key）挂满全部 3 个明细行
    const sharedKey = 'taozhu/images/attachments/diffused.jpg';
    const singleKey = 'taozhu/images/attachments/single.jpg';
    for (const lid of lines) {
      await db.prepare(
        'INSERT OR IGNORE INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, ?, ?, ?, ?)',
      ).bind(`sale_item:${lid}:${sharedKey}`, 'sale_item', lid, sharedKey, 'diffused').run();
    }
    // 模拟真实单行凭证：仅挂第一个明细行、独立 key
    await db.prepare(
      'INSERT OR IGNORE INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, ?, ?, ?, ?)',
    ).bind(`sale_item:${lines[0]}:${singleKey}`, 'sale_item', lines[0], singleKey, 'single').run();
    // in-use 触发收敛：扩散产物 → 单据级一条；单行独立凭证保留
    await call(env, 'GET', '/api/v1/attachments/in-use', token);
    const orderRef = await db.prepare(
      "SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'sale' AND entity_id = ? AND file_key = ?",
    ).bind(saleId, sharedKey).first<{ n: number }>();
    expect(orderRef?.n ?? 0).toBe(1);
    const sharedLeft = await db.prepare(
      "SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'sale_item' AND file_key = ?",
    ).bind(sharedKey).first<{ n: number }>();
    expect(sharedLeft?.n ?? 0).toBe(0);
    const singleLeft = await db.prepare(
      "SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'sale_item' AND entity_id = ? AND file_key = ?",
    ).bind(lines[0], singleKey).first<{ n: number }>();
    expect(singleLeft?.n ?? 0).toBe(1);
  });

  it('作废 → 回收站恢复：附件引用与 R2 文件保留，凭证随单据一起恢复', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-02-01',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };

    // 作废（归档到回收站；附件引用与文件保留）
    expect((await call(env, 'DELETE', `/api/v1/sales/${saleId}`, token)).status).toBe(204);
    const trashList = (await (await call(env, 'GET', '/api/v1/trash', token)).json()) as { items: Array<{ id: string }> };
    expect(trashList.items.length).toBe(1);
    // 恢复 → 单据与凭证都回来（此前附件在作废时被物理删除，恢复后永久丢失）
    expect((await call(env, 'POST', `/api/v1/trash/${trashList.items[0].id}/restore`, token)).status).toBe(200);
    const list = (await (await call(env, 'GET', `/api/v1/attachments?entity=sale&id=${saleId}`, token)).json()) as {
      attachments: Array<{ key: string }>;
    };
    expect(list.attachments).toHaveLength(1);
    expect(list.attachments[0].key).toBe(up.key);
    expect((await call(env, 'GET', `/api/v1/attachments/${up.key}`, token)).status).toBe(200);

    // 再作废 + 彻底清除回收站 → 附件才真正清掉（零引用文件物理删除）
    expect((await call(env, 'DELETE', `/api/v1/sales/${saleId}`, token)).status).toBe(204);
    const trash2 = (await (await call(env, 'GET', '/api/v1/trash', token)).json()) as { items: Array<{ id: string }> };
    expect(trash2.items.length).toBe(1);
    expect((await call(env, 'DELETE', `/api/v1/trash/${trash2.items[0].id}`, token)).status).toBe(204);
    expect((await call(env, 'GET', `/api/v1/attachments/${up.key}`, token)).status).toBe(404);
  });

  it('sync push 删单据（原生离线删除）→ 归档保留附件；恢复后凭证仍在', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-02-02',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };

    // 原生客户端离线删除走 sync push（不经过 REST DELETE）：服务端必须先归档再删，
    // 且保留附件引用/文件（此前这类删除不进回收站、附件也被物理删除）
    const push = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'phone-a',
      changes: [{
        entity_type: 'sale', entity_sync_id: saleId, action: 'delete', payload: {},
        updated_at: new Date(Date.now() + 60_000).toISOString(),
      }],
    });
    expect(push.status).toBe(200);
    expect(((await push.json()) as { accepted: number }).accepted).toBe(1);

    const trashList = (await (await call(env, 'GET', '/api/v1/trash', token)).json()) as { items: Array<{ id: string }> };
    expect(trashList.items.length).toBe(1);
    expect((await call(env, 'POST', `/api/v1/trash/${trashList.items[0].id}/restore`, token)).status).toBe(200);
    const list = (await (await call(env, 'GET', `/api/v1/attachments?entity=sale&id=${saleId}`, token)).json()) as {
      attachments: Array<{ key: string }>;
    };
    expect(list.attachments).toHaveLength(1);
    expect(list.attachments[0].key).toBe(up.key);
    expect((await call(env, 'GET', `/api/v1/attachments/${up.key}`, token)).status).toBe(200);
  });

  it('R2 写入失败 → 回滚引用行（不留"有引用无文件"的坏引用），重试可成功', async () => {
    const bucket = env.BUCKET as FakeBucket;
    const origPut = bucket.put.bind(bucket);
    (bucket as unknown as { put: FakeBucket['put'] }).put = async () => { throw new Error('r2 down'); };
    const failed = await call(env, 'POST', '/api/v1/attachments?entity=sale&id=s1', token, photoForm(), true);
    (bucket as unknown as { put: FakeBucket['put'] }).put = origPut;
    expect(failed.status).toBe(500);
    const refs = await (env.DB as FakeD1).prepare('SELECT COUNT(*) AS n FROM attachment_refs').first<{ n: number }>();
    expect(refs?.n ?? 0).toBe(0);
    // 恢复后重试 → 成功（客户端上传重试路径）
    const ok = await call(env, 'POST', '/api/v1/attachments?entity=sale&id=s1', token, photoForm(), true);
    expect(ok.status).toBe(201);
  });

  it('回收站快照过期（每日维护）→ 附件引用与 R2 文件一并清理', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-02-01',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale&id=${saleId}`, token, photoForm(), true)).json()) as { key: string };
    expect((await call(env, 'DELETE', `/api/v1/sales/${saleId}`, token)).status).toBe(204);
    // 把归档时间改到保留期之外 → 每日维护应清理快照 + 附件
    await (env.DB as FakeD1).prepare("UPDATE voided_orders SET voided_at = '2000-01-01T00:00:00.000Z'").run();
    const out = await runDailyMaintenance(env.DB as never, true, env as never);
    expect(out.voided_orders).toBe(1);
    const refs = await (env.DB as FakeD1).prepare('SELECT COUNT(*) AS n FROM attachment_refs').first<{ n: number }>();
    expect(refs?.n ?? 0).toBe(0);
    expect((await call(env, 'GET', `/api/v1/attachments/${up.key}`, token)).status).toBe(404);
  });

  it('出货整单聚合 upsert 换掉旧行：旧行行级附件引用清理 + 零引用 R2 回收', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ id: string; prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-03-01',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const line = await (env.DB as FakeD1).prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(saleId).first<{ id: string }>();
    const oldLineId = line!.id;
    // 行级凭证（附件挂在旧明细行）
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale_item&id=${oldLineId}`, token, photoForm(), true)).json()) as { key: string };
    // 整单聚合 upsert：明细整体替换换新行 id（旧行被删）——旧行行级引用必须一并清理
    const push = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-agg',
      changes: [{
        entity_type: 'sale', entity_sync_id: saleId, action: 'upsert', updated_at: new Date().toISOString(),
        payload: {
          id: saleId, client_id: clients.clients[0].id, happened_at: '2026-03-01', note: '', total: 2.5,
          items: [{ id: 'si-agg-new', item_id: items.items[0].id, unit: '斤', quantity: 1, sale_price: 2.5, cost_price: 2, amount: 2.5, happened_at: '2026-03-01', note: '' }],
        },
      }],
    });
    expect(((await push.json()) as { accepted: number }).accepted).toBe(1);
    // 旧行引用已清、R2 文件零引用回收、in-use 不再下发
    const left = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'sale_item'").first<{ n: number }>();
    expect(left?.n ?? 0).toBe(0);
    expect(await env.BUCKET.get(up.key)).toBeNull();
    const inUse = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as { attachments: Array<{ key: string }> };
    expect(inUse.attachments.some((a) => a.key === up.key)).toBe(false);
  });

  it('进货整单聚合 upsert 换掉旧行：旧行 purchase_item 行级附件引用同样清理', async () => {
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ id: string; prices: Array<{ id: string }> }>;
    };
    const purchase = await call(env, 'POST', '/api/v1/purchases', token, {
      happened_at: '2026-03-02',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 5 }],
    });
    const purchaseId = ((await purchase.json()) as { id: string }).id;
    const line = await (env.DB as FakeD1).prepare('SELECT id FROM purchase_items WHERE purchase_id = ?').bind(purchaseId).first<{ id: string }>();
    const oldLineId = line!.id;
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=purchase_item&id=${oldLineId}`, token, photoForm(), true)).json()) as { key: string };
    const push = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-agg',
      changes: [{
        entity_type: 'purchase', entity_sync_id: purchaseId, action: 'upsert', updated_at: new Date().toISOString(),
        payload: {
          id: purchaseId, happened_at: '2026-03-02', note: '', total: 10,
          items: [{ id: 'pi-agg-new', item_id: items.items[0].id, unit: '斤', quantity: 5, purchase_price: 2, amount: 10, happened_at: '2026-03-02', note: '' }],
        },
      }],
    });
    expect(((await push.json()) as { accepted: number }).accepted).toBe(1);
    const left = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE entity = 'purchase_item'").first<{ n: number }>();
    expect(left?.n ?? 0).toBe(0);
    expect(await env.BUCKET.get(up.key)).toBeNull();
  });

  it('in-use 自愈清理悬空行级引用：>24h 且非回收站的清掉；新鲜引用与回收站行保留', async () => {
    const db = env.DB as FakeD1;
    const oldKey = 'taozhu/images/attachments/oldghost.jpg';
    const freshKey = 'taozhu/images/attachments/freshghost.jpg';
    const trashKey = 'taozhu/images/attachments/trashghost.jpg';
    await env.BUCKET.put(oldKey, new Uint8Array([1, 2, 3]));
    await env.BUCKET.put(freshKey, new Uint8Array([4, 5, 6]));
    await env.BUCKET.put(trashKey, new Uint8Array([7, 8, 9]));
    // ① 悬空且超过 24h（旧行已被换掉残留）→ 应清理
    await db.prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5, created_at) VALUES (?, 'sale_item', 'ghost-old', ?, 'oldghost', '2020-01-01T00:00:00.000Z')",
    ).bind(`sale_item:ghost-old:${oldKey}`, oldKey).run();
    // ② 悬空但刚创建（附件先上传、行记录随后 push 的窗口）→ 24h 宽限期保护
    await db.prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale_item', 'ghost-fresh', ?, 'freshghost')",
    ).bind(`sale_item:ghost-fresh:${freshKey}`, freshKey).run();
    // ③ 回收站快照里还有该行（作废单等待恢复，凭证要回来）→ 保留
    await db.prepare(
      "INSERT INTO voided_orders (id, entity_type, payload, reason, client_id, total, voided_at, voided_by) VALUES ('tr-1', 'sale', ?, '', 'c1', 0, '2026-01-01T00:00:00.000Z', 'boss')",
    ).bind(JSON.stringify({ id: 's-ghost', items: [{ id: 'ghost-trashed' }] })).run();
    await db.prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5, created_at) VALUES (?, 'sale_item', 'ghost-trashed', ?, 'trashghost', '2020-01-01T00:00:00.000Z')",
    ).bind(`sale_item:ghost-trashed:${trashKey}`, trashKey).run();

    const inUse = await (await call(env, 'GET', '/api/v1/attachments/in-use', token)).json() as {
      attachments: Array<{ key: string }>;
    };
    // ① 引用行已删、R2 零引用回收、in-use 不列出
    const gone = await db.prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE entity_id = 'ghost-old'").first<{ n: number }>();
    expect(gone?.n ?? 0).toBe(0);
    expect(await env.BUCKET.get(oldKey)).toBeNull();
    expect(inUse.attachments.some((a) => a.key === oldKey)).toBe(false);
    // ② 新鲜悬空引用保留
    const fresh = await db.prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE entity_id = 'ghost-fresh'").first<{ n: number }>();
    expect(fresh?.n ?? 0).toBe(1);
    expect(await env.BUCKET.get(freshKey)).not.toBeNull();
    // ③ 回收站行保留
    const trashed = await db.prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE entity_id = 'ghost-trashed'").first<{ n: number }>();
    expect(trashed?.n ?? 0).toBe(1);
    expect(await env.BUCKET.get(trashKey)).not.toBeNull();
    expect(inUse.attachments.some((a) => a.key === trashKey)).toBe(true);
  });

  it('删除附件 key 命中不到时按同实体同 basename 兜底（旧格式 key 被误重构为新格式）', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-03-03',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const line = await (env.DB as FakeD1).prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(saleId).first<{ id: string }>();
    const lineId = line!.id;
    // 旧格式 key（含实体段）引用行 + R2 文件
    const legacyKey = `taozhu/attachments/sale_item/${lineId}/legacyabc.jpg`;
    await env.BUCKET.put(legacyKey, new Uint8Array([9, 9, 9]));
    await (env.DB as FakeD1).prepare(
      "INSERT INTO attachment_refs (id, entity, entity_id, file_key, md5) VALUES (?, 'sale_item', ?, ?, 'legacyabc')",
    ).bind(`sale_item:${lineId}:${legacyKey}`, lineId, legacyKey).run();
    // 客户端按新格式重构 key 发删除（旧版行为：匹配不到 → 0 行删除却回 204 → 永久残留）
    const push = await call(env, 'POST', '/api/v1/sync/push', token, {
      device_id: 'dev-legacy-del',
      changes: [{
        entity_type: 'attachment', entity_sync_id: 'taozhu/images/attachments/legacyabc.jpg', action: 'delete',
        updated_at: new Date().toISOString(),
        payload: { file_key: 'taozhu/images/attachments/legacyabc.jpg', entity: 'sale_item', id: lineId },
      }],
    });
    const res = (await push.json()) as { accepted: number; rejected: number };
    expect(res.accepted).toBe(1);
    expect(res.rejected).toBe(0);
    const left = await (env.DB as FakeD1).prepare("SELECT COUNT(*) AS n FROM attachment_refs WHERE entity_id = ?").bind(lineId).first<{ n: number }>();
    expect(left?.n ?? 0).toBe(0);
    expect(await env.BUCKET.get(legacyKey)).toBeNull();
  });

  it('/sync/full 下发结构化附件引用（entity/entity_id/file/key）——App 全量同步据此重建本地引用表', async () => {
    await call(env, 'POST', '/api/v1/clients', token, { name: '店A' });
    const clients = (await (await call(env, 'GET', '/api/v1/clients', token)).json()) as { clients: Array<{ id: string }> };
    await call(env, 'POST', '/api/v1/items', token, {
      name: '白菜', prices: [{ unit: '斤', purchase_price: 2, sale_price: 2.5 }],
    });
    const items = (await (await call(env, 'GET', '/api/v1/items', token)).json()) as {
      items: Array<{ prices: Array<{ id: string }> }>;
    };
    const sale = await call(env, 'POST', '/api/v1/sales', token, {
      client_id: clients.clients[0].id, happened_at: '2026-03-04',
      items: [{ price_id: items.items[0].prices[0].id, quantity: 1 }],
    });
    const saleId = ((await sale.json()) as { id: string }).id;
    const line = await (env.DB as FakeD1).prepare('SELECT id FROM sale_items WHERE sale_id = ?').bind(saleId).first<{ id: string }>();
    const up = (await (await call(env, 'POST', `/api/v1/attachments?entity=sale_item&id=${line!.id}`, token, photoForm(), true)).json()) as { key: string };
    const full = (await (await call(env, 'GET', '/api/v1/sync/full', token)).json()) as {
      attachments: Array<{ entity: string; entity_id: string; file: string; key: string }>;
    };
    expect(full.attachments).toContainEqual({
      entity: 'sale_item',
      entity_id: line!.id,
      file: up.key.split('/').pop(),
      key: up.key,
    });
  });
});

describe('附件存储工厂（createStorage）', () => {
  it('r2 驱动返回 R2Storage；不支持的驱动抛错', () => {
    const base = { DB: {}, ASSETS: fakeAssets, JWT_SECRET: 'x', BUCKET: new FakeBucket() } as never;
    expect(createStorage({ ...base, STORAGE_DRIVER: 'r2' } as never)).toBeTruthy();
    expect(() => createStorage({ ...base, STORAGE_DRIVER: 'webdav' } as never)).toThrow(/不支持|webdav/);
    // 缺省默认 r2
    expect(createStorage(base)).toBeTruthy();
  });
});