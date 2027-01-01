/** 认证端点：登录 / 当前用户 / 首次管理员引导 / 个人资料（改名/改密/头像）/ 两步验证（TOTP） */
import { Hono } from 'hono';
import { signToken, verifyToken, verifyTokenFull } from '../lib/jwt';
import { hashPassword, randomId, verifyPassword } from '../lib/password';
import { randomSecret, verifyTotp } from '../lib/totp';
import { authMiddleware } from '../middleware/auth';
import { createStorage } from '../services/storage';
import { notifyClients } from '../services/sync-hub';
import { APP_NAME, APP_VERSION, MIN_SUPPORTED_VERSION, versionBelow } from '../version';
import { clientTypeOf, recordAudit } from './audit';
import { upsertDevice } from './devices';
import type { Env, UserRow } from '../types';

export const authRouter = new Hono<{ Bindings: Env; Variables: { user: UserRow } }>();

const nowIso = () => new Date().toISOString();

// POST /auth/bootstrap — 仅当系统无任何用户时可用，创建第一个老板账号
authRouter.post('/bootstrap', async (c) => {
  const db = c.env.DB;
  const row = await db.prepare('SELECT COUNT(*) as cnt FROM users').first<{ cnt: number }>();
  if ((row?.cnt ?? 0) > 0) return c.json({ error: '系统已初始化' }, 409);

  const body = await c.req.json().catch(() => null) as { username?: string; password?: string } | null;
  const username = body?.username?.trim();
  const password = body?.password;
  if (!username || !password) return c.json({ error: '请输入邮箱 / 账号和密码' }, 400);
  if (password.length < 6) return c.json({ error: '密码至少 6 位' }, 400);

  const id = randomId();
  const passwordHash = await hashPassword(password);
  // 显示名默认取登录账号 @ 前部分（无 @ 取全名）
  const displayName = username.includes('@') ? username.split('@')[0] : username;
  await db.prepare('INSERT INTO users (id, username, display_name, password_hash, role) VALUES (?, ?, ?, ?, ?)')
    .bind(id, username, displayName, passwordHash, 'admin').run();
  const nowSec = Math.floor(Date.now() / 1000);
  const access = await signToken(c.env.JWT_SECRET, { sub: id, username, role: 'admin', typ: 'access' }, 24 * 3600, nowSec);
  const refresh = await signToken(c.env.JWT_SECRET, { sub: id, username, role: 'admin', typ: 'refresh' }, 30 * 24 * 3600, nowSec);
  try {
    await db.prepare('UPDATE users SET refresh_iat = ? WHERE id = ?').bind(nowSec, id).run();
  } catch (_) { /* 老库缺列（迁移尚未执行）时降级：refresh 锚点不落库，登录不受影响 */ }
  return c.json({ token: access, refresh_token: refresh, user: { id, username, display_name: displayName, role: 'admin' } }, 201);
});

// POST /auth/refresh — 刷新访问令牌（双 token 静默续期）：
// 每次刷新签发新 access + 新 refresh（30 天滑动窗口，活跃设备不会过期）。
// 不做「单次轮换即作废」比对：App/小程序/网页多端共用同一账号时，A 端刷新会使 B 端旧
// refresh 立即失效 → 隔几天就强制重新登录（用户实测反馈）。refresh 令牌本身 30 天有效，
// 被盗的暴露面与登录态窗口一致（TLS 传输，可接受）。
// 撤销：users.refresh_iat 仅作"会话锚点"——登录/刷新时更新；改密码时清空（NULL）= 全部
// refresh 作废，所有端需重新登录。旧版单 token（无 refresh_token）不受影响。
authRouter.post('/refresh', async (c) => {
  const body = await c.req.json().catch(() => null) as { refresh_token?: string } | null;
  const rt = body?.refresh_token ?? '';
  if (!rt) return c.json({ error: '缺少刷新令牌' }, 401);
  const r = await verifyTokenFull(c.env.JWT_SECRET, rt);
  if (!r.ok || r.payload.typ !== 'refresh') {
    return c.json({ error: '刷新令牌无效或已过期，请重新登录' }, 401);
  }
  const user = await c.env.DB.prepare('SELECT * FROM users WHERE id = ?').bind(r.payload.sub).first<UserRow>();
  if (!user) return c.json({ error: '用户不存在，请重新登录' }, 401);
  // 会话已撤销（改密码后 refresh_iat=null）→ 旧 refresh 一律作废；NULL 也可能是老库缺列/旧版
  // 单 token 会话，同样需重新登录一次
  const storedIat = user.refresh_iat as number | null | undefined;
  if (storedIat === null) {
    return c.json({ error: '登录已失效，请重新登录' }, 401);
  }
  const nowSec = Math.floor(Date.now() / 1000);
  const access = await signToken(c.env.JWT_SECRET, { sub: user.id, username: user.username, role: user.role, typ: 'access' }, 24 * 3600, nowSec);
  const refresh = await signToken(c.env.JWT_SECRET, { sub: user.id, username: user.username, role: user.role, typ: 'refresh' }, 30 * 24 * 3600, nowSec);
  try {
    await c.env.DB.prepare('UPDATE users SET refresh_iat = ? WHERE id = ?').bind(nowSec, user.id).run();
  } catch (_) { /* 老库缺列时降级：刷新仍成功，锚点下次再更新 */ }
  return c.json({ token: access, refresh_token: refresh });
});

// POST /auth/login
authRouter.post('/login', async (c) => {
  const body = await c.req.json().catch(() => null) as { username?: string; password?: string; code?: string } | null;
  const username = body?.username?.trim() ?? '';
  const password = body?.password ?? '';
  if (!username || !password) return c.json({ error: '请输入邮箱 / 账号和密码' }, 400);

  // 登录防爆破：username:IP 维度，15 分钟窗口内失败 ≥5 次 → 429 锁定（公网自托管安全加固）
  const ip = c.req.header('CF-Connecting-IP') ?? c.req.header('x-forwarded-for') ?? 'unknown';
  const failKey = `${username}:${ip}`;
  if (await loginBlocked(c.env.DB, failKey)) {
    return c.json({ error: '尝试次数过多，请 15 分钟后再试' }, 429);
  }

  const user = await c.env.DB.prepare('SELECT * FROM users WHERE username = ?').bind(username).first<UserRow>();
  if (!user || !(await verifyPassword(password, user.password_hash))) {
    await recordLoginFail(c.env.DB, failKey);
    return c.json({ error: '用户名或密码错误' }, 401);
  }
  // 两步验证：已开启且未带验证码 → 返回 need_totp 让前端补输入（密码已校验，不额外暴露信息）
  if (user.totp_enabled) {
    if (!body?.code) return c.json({ need_totp: true });
    if (!(await verifyTotp(user.totp_secret ?? '', body.code))) {
      await recordLoginFail(c.env.DB, failKey);
      return c.json({ error: '两步验证码错误' }, 401);
    }
  }
  await clearLoginFails(c.env.DB, failKey);
  // 审计记录操作端（App/Web/小程序）+ 登录设备 upsert（设备管理页可见）
  const ua = c.req.header('user-agent') ?? '';
  const clientType = clientTypeOf(ua);
  const uaL = ua.toLowerCase();
  const platform = uaL.includes('android') ? 'Android' : uaL.includes('iphone') || uaL.includes('ipad') ? 'iOS' : clientType === 'app' ? 'App' : clientType === 'miniprogram' ? '小程序' : 'Web';
  await recordAudit(c.env.DB, { username: user.username, action: 'login', detail: `登录成功（${user.role}${user.totp_enabled ? '，两步验证' : ''}）`, clientType });
  try {
    const devId = c.req.header('x-device-id') ?? '';
    const devIp = c.req.header('CF-Connecting-IP') ?? c.req.header('x-forwarded-for') ?? '';
    const devVer = c.req.header('x-app-version') ?? '';
    await upsertDevice(c.env.DB, user.id, devId, `${platform}端`, platform, devIp, devVer);
  } catch (_) { /* 设备记录失败不阻断登录 */ }
  // 双 token 签发（access 24h + refresh 30 天）；refresh_iat 落库=会话锚点（改密码清空时全部作废）
  const nowSec = Math.floor(Date.now() / 1000);
  const access = await signToken(c.env.JWT_SECRET, { sub: user.id, username: user.username, role: user.role, typ: 'access' }, 24 * 3600, nowSec);
  const refresh = await signToken(c.env.JWT_SECRET, { sub: user.id, username: user.username, role: user.role, typ: 'refresh' }, 30 * 24 * 3600, nowSec);
  try {
    await c.env.DB.prepare('UPDATE users SET refresh_iat = ? WHERE id = ?').bind(nowSec, user.id).run();
  } catch (_) { /* 老库缺列（迁移尚未执行）时降级：refresh 锚点不落库，登录不受影响 */ }
  return c.json({ token: access, refresh_token: refresh, user: { id: user.id, username: user.username, role: user.role } });
});

// 登录防爆破限流（login_attempts 表，username:IP 维度滑动窗口）：15 分钟内失败 ≥5 次锁定
const LOGIN_WINDOW_MS = 15 * 60 * 1000;
const LOGIN_MAX_FAILS = 5;

async function loginBlocked(db: D1Database, key: string): Promise<boolean> {
  const row = await db.prepare('SELECT fails, updated_at FROM login_attempts WHERE key = ?').bind(key)
    .first<{ fails: number; updated_at: string }>();
  if (!row) return false;
  const updated = Date.parse(row.updated_at);
  if (Number.isNaN(updated) || Date.now() - updated > LOGIN_WINDOW_MS) return false;
  return row.fails >= LOGIN_MAX_FAILS;
}

async function recordLoginFail(db: D1Database, key: string): Promise<void> {
  const row = await db.prepare('SELECT fails, updated_at FROM login_attempts WHERE key = ?').bind(key)
    .first<{ fails: number; updated_at: string }>();
  const updated = row ? Date.parse(row.updated_at) : 0;
  const fails = row && !Number.isNaN(updated) && Date.now() - updated <= LOGIN_WINDOW_MS ? row.fails + 1 : 1;
  const nowIso = new Date().toISOString();
  await db.prepare(
    'INSERT INTO login_attempts (key, fails, updated_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET fails = ?, updated_at = ?',
  ).bind(key, fails, nowIso, fails, nowIso).run();
}

async function clearLoginFails(db: D1Database, key: string): Promise<void> {
  await db.prepare('DELETE FROM login_attempts WHERE key = ?').bind(key).run();
}

// GET /auth/me — 当前用户（登录账号/显示名/头像+版本/两步验证；实时查库）
// avatar_version 对齐参考架构 profile 体系：客户端按版本比对决定是否重下载头像
authRouter.get('/me', authMiddleware(), async (c) => {
  const u = c.get('user');
  const row = await c.env.DB.prepare(
    'SELECT id, username, display_name, role, avatar, avatar_version, totp_enabled FROM users WHERE id = ?',
  ).bind(u.id).first<{
    id: string; username: string; display_name: string | null; role: string; avatar: string | null; avatar_version: number; totp_enabled: number;
  }>();
  if (!row) return c.json({ error: '账号不存在' }, 404);
  return c.json({ user: row });
});

// PATCH /auth/profile — 自助修改显示名/密码（本人）。
// 登录账号（username）不可更改；改密码需旧密码。
authRouter.patch('/profile', authMiddleware(), async (c) => {
  const me = c.get('user');
  const body = await c.req.json().catch(() => null) as
    { display_name?: string; old_password?: string; password?: string } | null;
  const row = await c.env.DB.prepare('SELECT * FROM users WHERE id = ?').bind(me.id).first<UserRow>();
  if (!row) return c.json({ error: '账号不存在' }, 404);

  let displayName = row.display_name || row.username;
  if (body?.display_name !== undefined) {
    const dn = body.display_name.trim();
    if (dn.length < 1 || dn.length > 30) return c.json({ error: '用户名长度需在 1-30 个字符' }, 400);
    displayName = dn;
  }
  let passwordHash = row.password_hash;
  let passwordChanged = false;
  if (body?.password) {
    if (!body.old_password || !(await verifyPassword(body.old_password, row.password_hash))) {
      return c.json({ error: '旧密码不正确' }, 400);
    }
    if (body.password.length < 6) return c.json({ error: '密码至少 6 位' }, 400);
    passwordHash = await hashPassword(body.password);
    passwordChanged = true;
  }
  // 改密码=会话失效：清空 refresh_iat（所有 refresh token 立即作废，其他端需重新登录）
  // 老库缺列（迁移尚未执行）时降级：改密成功但 refresh 防重放暂不生效
  try {
    await c.env.DB.prepare('UPDATE users SET display_name = ?, password_hash = ?, refresh_iat = CASE WHEN ? THEN NULL ELSE refresh_iat END WHERE id = ?')
      .bind(displayName, passwordHash, passwordChanged ? 1 : 0, me.id).run();
  } catch (_) {
    await c.env.DB.prepare('UPDATE users SET display_name = ?, password_hash = ? WHERE id = ?')
      .bind(displayName, passwordHash, me.id).run();
  }
  // 资料变更广播 profile_change：其他在线端收到后 syncMyProfile 拉取最新显示名（对齐参考架构 WS 分发）
  await notifyClients('profile_change');
  return c.json({ user: { id: me.id, username: row.username, display_name: displayName, role: row.role } });
});

// GET /auth/totp/setup — 获取两步验证密钥（未开启时；已生成过则复用，便于确认前重看）
authRouter.get('/totp/setup', authMiddleware(), async (c) => {
  const me = c.get('user');
  const row = await c.env.DB.prepare('SELECT username, totp_secret, totp_enabled FROM users WHERE id = ?')
    .bind(me.id).first<{ username: string; totp_secret: string | null; totp_enabled: number }>();
  if (!row) return c.json({ error: '账号不存在' }, 404);
  if (row.totp_enabled) return c.json({ error: '两步验证已开启' }, 409);
  let secret = row.totp_secret;
  if (!secret) {
    secret = randomSecret();
    await c.env.DB.prepare('UPDATE users SET totp_secret = ? WHERE id = ?').bind(secret, me.id).run();
  }
  const uri = `otpauth://totp/taozhu:${encodeURIComponent(row.username)}?secret=${secret}&issuer=taozhu&period=30&digits=6&algorithm=SHA1`;
  return c.json({ secret, otpauth: uri });
});

// POST /auth/totp/confirm — 输入验证码开启两步验证
authRouter.post('/totp/confirm', authMiddleware(), async (c) => {
  const me = c.get('user');
  const body = await c.req.json().catch(() => null) as { code?: string } | null;
  const row = await c.env.DB.prepare('SELECT totp_secret, totp_enabled FROM users WHERE id = ?')
    .bind(me.id).first<{ totp_secret: string | null; totp_enabled: number }>();
  if (!row) return c.json({ error: '账号不存在' }, 404);
  if (row.totp_enabled) return c.json({ error: '两步验证已开启' }, 409);
  if (!row.totp_secret) return c.json({ error: '请先获取验证密钥（重新打开两步验证开关）' }, 400);
  if (!(await verifyTotp(row.totp_secret, body?.code ?? ''))) {
    return c.json({ error: '验证码错误或已过期' }, 400);
  }
  await c.env.DB.prepare('UPDATE users SET totp_enabled = 1 WHERE id = ?').bind(me.id).run();
  return c.json({ ok: true });
});

// POST /auth/totp/disable — 输入验证码关闭两步验证
authRouter.post('/totp/disable', authMiddleware(), async (c) => {
  const me = c.get('user');
  const body = await c.req.json().catch(() => null) as { code?: string } | null;
  const row = await c.env.DB.prepare('SELECT totp_secret, totp_enabled FROM users WHERE id = ?')
    .bind(me.id).first<{ totp_secret: string | null; totp_enabled: number }>();
  if (!row) return c.json({ error: '账号不存在' }, 404);
  if (!row.totp_enabled) return c.json({ error: '两步验证未开启' }, 400);
  if (!(await verifyTotp(row.totp_secret ?? '', body?.code ?? ''))) {
    return c.json({ error: '验证码错误或已过期' }, 400);
  }
  await c.env.DB.prepare('UPDATE users SET totp_enabled = 0, totp_secret = NULL WHERE id = ?').bind(me.id).run();
  return c.json({ ok: true });
});

// POST /auth/avatar — 上传头像（multipart photo，存 R2；key 固定为 taozhu/images/avatars/{userId}.jpg）
// 版本号递增（对齐参考架构 avatar_version 体系）：客户端按版本比对决定是否重下载；
// 上传后广播 profile_change，其他在线端收到即同步新头像，无需重启/手动刷新
authRouter.post('/avatar', authMiddleware(), async (c) => {
  const me = c.get('user');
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
  const bytes = new Uint8Array(await file.arrayBuffer());
  const key = `taozhu/images/avatars/${me.id}.jpg`;
  await createStorage(c.env).put(key, bytes, file.type || 'image/jpeg');
  const cur = await c.env.DB.prepare('SELECT avatar_version FROM users WHERE id = ?')
    .bind(me.id).first<{ avatar_version: number | null }>();
  const ver = (cur?.avatar_version ?? 0) + 1;
  await c.env.DB.prepare('UPDATE users SET avatar = ?, avatar_version = ? WHERE id = ?').bind(key, ver, me.id).run();
  await notifyClients('profile_change');
  return c.json({ ok: true, avatar_version: ver });
});

// GET /auth/avatar — 读取当前用户头像（带鉴权；支持 header token 或 query token——小程序 <image> 只能拼 URL）
authRouter.get('/avatar', async (c) => {
  const qToken = c.req.query('token');
  const hToken = c.req.header('Authorization')?.replace(/^Bearer\s+/i, '');
  const token = qToken || hToken;
  if (!token) return c.json({ error: '未登录' }, 401);
  const payload = await verifyToken(c.env.JWT_SECRET, token);
  if (!payload) return c.json({ error: '登录已过期，请重新登录' }, 401);
  const row = await c.env.DB.prepare('SELECT avatar FROM users WHERE id = ?').bind(payload.sub).first<{ avatar: string | null }>();
  if (!row?.avatar) return c.json({ error: '未设置头像' }, 404);
  const obj = await createStorage(c.env).get(row.avatar);
  if (!obj) return c.json({ error: '头像不存在' }, 404);
  const headers = new Headers();
  headers.set('content-type', obj.contentType ?? 'image/jpeg');
  headers.set('Cache-Control', 'no-store');
  return new Response(obj.body, { headers });
});

// GET /auth/avatar/:id — 读取指定成员头像（成员管理列表显示他人头像；支持 query token——小程序/Web <image>）
// 任一登录用户可读（头像非敏感；成员列表本身仍仅老板可取）
authRouter.get('/avatar/:id', async (c) => {
  const qToken = c.req.query('token');
  const hToken = c.req.header('Authorization')?.replace(/^Bearer\s+/i, '');
  const token = qToken || hToken;
  if (!token) return c.json({ error: '未登录' }, 401);
  const payload = await verifyToken(c.env.JWT_SECRET, token);
  if (!payload) return c.json({ error: '登录已过期，请重新登录' }, 401);
  const row = await c.env.DB.prepare('SELECT avatar FROM users WHERE id = ?')
    .bind(c.req.param('id')).first<{ avatar: string | null }>();
  if (!row?.avatar) return c.json({ error: '未设置头像' }, 404);
  const obj = await createStorage(c.env).get(row.avatar);
  if (!obj) return c.json({ error: '头像不存在' }, 404);
  const headers = new Headers();
  headers.set('content-type', obj.contentType ?? 'image/jpeg');
  headers.set('Cache-Control', 'no-store');
  return new Response(obj.body, { headers });
});

// GET /auth/ping — 部署探活（无需认证）
authRouter.get('/ping', (c) => c.json({ ok: true, now: nowIso(), app: APP_NAME, version: APP_VERSION }));

// GET /auth/latest-version — 检查更新（无鉴权）：多源探测 + 短缓存。
// 源1 GitHub Release API（权威，可确认资产就绪）；源2 部署时生成的 /latest.json（本域静态，零网络依赖）；
// 源3 jsDelivr CDN 镜像读取仓库版本文件（GitHub API 不可达时的兜底，国内可达性好）。
// 返回 ready=false 表示该版本 release 已创建但安装包（CI 构建）尚未就绪——前端应提示"构建中"而非引导下载。
// 全部失败返回 latest=''，前端手动兜底。60 秒内复用成功结果（构建中→就绪切换更及时）。
type LatestCacheEntry = {
  at: number; latest: string; ready: boolean; building: boolean;
  source: 'github' | 'backup'; notes: string; channel: 'stable' | 'preview';
};
// 按 channel 分开缓存：预发布用户与正式用户拿到的版本号不同，共用缓存会互相污染。
const latestCache: Partial<Record<'stable' | 'preview', LatestCacheEntry>> = {};
const LATEST_CACHE_MS = 60 * 1000;
// 最近一次 GitHub Release 的更新日志（release body）长缓存：GitHub 探测失败走备源时，
// 版本号来自备源、更新日志复用最近一次拿到的 notes——避免弹窗只剩"当前→最新"没有更新内容。
let notesCache: { at: number; notes: string } | null = null;
const NOTES_CACHE_MS = 24 * 60 * 60 * 1000; // 24h：日志随版本发布而变，一天内复用足够

interface VersionProbe {
  v: string;
  ready: boolean;
  building?: boolean;
  source: 'github' | 'backup'; // github=GitHub 实时确认（权威）；backup=备源兜底（无法确认安装文件）
  notes?: string;
}

const GH_RELEASES = 'https://api.github.com/repos/free-zuike/taozhu/releases';
const ghHeaders = { 'User-Agent': 'taozhu-worker', Accept: 'application/vnd.github+json' };
// 拆包产物（taozhu-app-{v}-{abi}.apk）或 universal（taozhu-app-{v}.apk）任一存在即视为有安装文件
const releaseHasApk = (v: string, assets: Array<{ name?: string }>): boolean =>
  assets.some((a) => String(a.name ?? '').startsWith(`taozhu-app-${v}-`) && String(a.name ?? '').endsWith('.apk'))
  || assets.some((a) => a.name === `taozhu-app-${v}.apk`);

authRouter.get('/latest-version', async (c) => {
  // ?channel=preview 查 GitHub prerelease；缺省/stable 完全保持原有行为。
  // 预发布与正式版共用 tag 格式 taozhu-vX.Y.Z（下载 URL 只依赖版本号），
  // /releases/latest 自动跳过 prerelease，正式通道用户不会被误升级。
  const channel: 'stable' | 'preview' = c.req.query('channel')?.trim().toLowerCase() === 'preview' ? 'preview' : 'stable';
  const now = Date.now();
  const cached = latestCache[channel];
  if (cached && now - cached.at < LATEST_CACHE_MS) {
    return c.json({
      current: APP_VERSION,
      latest: cached.latest,
      ready: cached.ready,
      building: cached.building,
      source: cached.source,
      notes: cached.notes,
      channel: cached.channel,
      min_supported: MIN_SUPPORTED_VERSION,
    });
  }
  // 预发布版信息只在 GitHub：latest.json / jsDelivr 都只有正式版。
  // 取最新一个带 APK 资产的 prerelease；没有则回退正式链，保证该通道至少能收到正式版更新。
  const checkPreview = async (): Promise<VersionProbe | null> => {
    try {
      const res = await fetch(`${GH_RELEASES}?per_page=20`, {
        headers: ghHeaders,
        signal: AbortSignal.timeout(6000),
      });
      if (!res.ok) return null;
      const list = (await res.json()) as Array<{
        tag_name?: string; prerelease?: boolean; body?: string; assets?: Array<{ name?: string }>;
      }>;
      if (!Array.isArray(list)) return null;
      let best: { v: string; notes: string } | null = null;
      for (const d of list) {
        if (d.prerelease !== true) continue;
        const v = String(d.tag_name ?? '').replace(/^taozhu-v/, '');
        if (!v || !releaseHasApk(v, d.assets ?? [])) continue;
        if (!best || versionBelow(best.v, v)) best = { v, notes: d.body ?? '' };
      }
      return best ? { v: best.v, ready: true, building: false, source: 'github', notes: best.notes } : null;
    } catch {
      return null;
    }
  };
  const checkGitHub = async (): Promise<VersionProbe | null> => {
    try {
      const res = await fetch('https://api.github.com/repos/free-zuike/taozhu/releases/latest', {
        headers: { 'User-Agent': 'taozhu-worker', Accept: 'application/vnd.github+json' },
        signal: AbortSignal.timeout(6000),
      });
      if (!res.ok) return null;
      const d = (await res.json()) as {
        tag_name?: string;
        assets?: Array<{ name?: string }>;
        body?: string;
      };
      const v = String(d.tag_name ?? '').replace(/^taozhu-v/, '');
      if (!v) return null;
      // 语义：有安装文件才提示新版本。APK 资产存在 → 可更新；不存在 → 该版本不参与提示（返回 null，
      // 由后续源决定，前端最多提示"暂无可用更新"，绝不再报"构建中"）
      const assets = d.assets ?? [];
      // 拆包产物（taozhu-app-{v}-{abi}.apk）或 universal（taozhu-app-{v}.apk）任一存在即视为有安装文件
      if (!assets.some((a) => String(a.name ?? '').startsWith(`taozhu-app-${v}-`) && String(a.name ?? '').endsWith('.apk'))
          && !assets.some((a) => a.name === `taozhu-app-${v}.apk`)) {
        return null;
      }
      return { v, ready: true, building: false, source: 'github', notes: d.body ?? '' };
    } catch {
      return null;
    }
  };
  // 备源（latest.json / jsDelivr）：无法直接确认 GitHub 安装资产，但版本号来自部署元数据/仓库主分支。
  // 有版本差异即视为"有更新可提示"（ready=true）：下载依赖前端多源探测/大小校验/换源兜底，
  // 不再因 GitHub API 探测失败而报"无法连接更新源"——修复"有新版反而检查不可达"的问题。
  // 与部署版本一致视为无更新。
  const probeVer = (v: string, notes?: string): VersionProbe | null =>
    v ? { v, ready: true, building: false, source: 'backup', notes: notes ?? '' } : null;
  const checkAsset = async (): Promise<VersionProbe | null> => {
    try {
      const r = await c.env.ASSETS.fetch(new Request(new URL('/latest.json', c.req.url)));
      if (!r.ok) return null;
      const d = (await r.json()) as { version?: string; notes?: string };
      // 部署时生成的 latest.json 带更新说明（GitHub API 被墙/限流时的备源，前端仍能展示 notes）
      return probeVer(String(d.version ?? '').trim(), String(d.notes ?? '').trim());
    } catch {
      return null;
    }
  };
  const checkJsDelivr = async (): Promise<VersionProbe | null> => {
    try {
      const res = await fetch('https://fastly.jsdelivr.net/gh/free-zuike/taozhu@main/frontend-flutter/lib/version.dart', {
        signal: AbortSignal.timeout(6000),
      });
      if (!res.ok) return null;
      const m = /APP_VERSION = '([^']+)'/.exec(await res.text());
      return probeVer(m?.[1] ?? '');
    } catch {
      return null;
    }
  };
  // 预发布通道优先取 prerelease；没有可用预发布或 GitHub 不可达时，
  // 依次回退正式 GitHub / latest.json / jsDelivr，保证至少能收到正式版更新。
  const probes = channel === 'preview'
    ? [checkPreview, checkGitHub, checkAsset, checkJsDelivr]
    : [checkGitHub, checkAsset, checkJsDelivr];
  for (const check of probes) {
    const r = await check();
    if (r) {
      // 更新日志：GitHub 成功时缓存最新 notes（24h）；备源（latest.json/jsDelivr 无日志）回退缓存，
      // 避免弹窗只剩"当前→最新"没有更新内容
      let notes = r.notes ?? '';
      if (r.source === 'github' && notes) {
        notesCache = { at: now, notes };
      } else if (!notes && notesCache && now - notesCache.at < NOTES_CACHE_MS) {
        notes = notesCache.notes;
      }
      // 回退到正式链时如实告知调用方「实际命中的是正式版」，别把正式版冒充预发布版
      const hitChannel: 'stable' | 'preview' = (channel === 'preview' && check === checkPreview) ? 'preview' : 'stable';
      latestCache[channel] = {
        at: now, latest: r.v, ready: r.ready, building: r.building ?? false,
        source: r.source, notes, channel: hitChannel,
      };
      return c.json({
        current: APP_VERSION,
        latest: r.v,
        ready: r.ready,
        building: r.building ?? false,
        source: r.source,
        notes,
        channel: hitChannel,
        min_supported: MIN_SUPPORTED_VERSION,
      });
    }
  }
  return c.json({ current: APP_VERSION, latest: '', ready: false, building: false, source: 'backup', notes: '', channel: 'stable', min_supported: MIN_SUPPORTED_VERSION });
});

// 统计系统是否已初始化（前端引导页判断）
authRouter.get('/bootstrap/status', async (c) => {
  const row = await c.env.DB.prepare('SELECT COUNT(*) as cnt FROM users').first<{ cnt: number }>();
  return c.json({ initialized: (row?.cnt ?? 0) > 0 });
});