/** 系统设置（仅老板）：AI 配置（多服务商 + 能力绑定），供 AI 记账识别使用 */
import { Hono } from 'hono';
import { authMiddleware, adminOnly } from '../middleware/auth';
import { ZHIPU_PROVIDER, DEFAULT_BINDING, type AiConfig, type AiProviderConfig, type AiBinding } from '../services/ai-parse';
import { notifyClients } from '../services/sync-hub';
import { getRoundingConfig, DEFAULT_ROUNDING } from '../lib/money';
import type { AuthUser, Env } from '../types';

type V = { user: AuthUser };
export const settingsRouter = new Hono<{ Bindings: Env; Variables: V }>();

// ── 金额舍入配置：所有登录用户可读（店员记账本地预览需同口径）；写入仅老板（下方 use 之后） ──
settingsRouter.get('/rounding', authMiddleware(), async (c) => {
  const cfg = await getRoundingConfig(c.env.DB);
  return c.json({ carry: cfg.carry, digits: cfg.digits });
});

// ── 主题配置：按用户隔离（每个账号自己的配色/图案/背景/明暗，本人各端间同步） ──
// 此前是全局一份且仅老板可读写：店员在「我的 → 主题设置」保存被 403 静默吞掉，
// 且换号后仍沿用老板主题。现在所有登录用户可读写自己的配置。
const KEY_THEME = 'theme_config';
const themeKeyOf = (uid: string) => `theme_config:${uid}`;

async function readThemeRaw(db: D1Database, me: AuthUser): Promise<string | null> {
  const own = await getSetting(db, themeKeyOf(me.id));
  if (own) return own;
  // 老数据只有全局一份（历史上由老板设置）：仅老板本人继承；店员不套用老板主题
  if (me.role === 'admin') return getSetting(db, KEY_THEME);
  return null;
}

settingsRouter.get('/theme_config', authMiddleware(), async (c) => {
  const me = c.get('user');
  const raw = await readThemeRaw(c.env.DB, me);
  let cfg: Record<string, string> = {};
  if (raw) { try { cfg = JSON.parse(raw) as Record<string, string>; } catch (_) {} }
  // bg_enabled 仅在配置里确实存在时返回：否则"未配置过"会返回 false，客户端把它当"显式关闭"
  // 覆盖本地默认（店员首次拉取被关掉背景图案）
  const out: Record<string, unknown> = {
    preset_id: cfg.preset_id ?? '',
    skin_id: cfg.skin_id ?? '',
    theme_mode: cfg.theme_mode ?? '',
  };
  if (cfg.bg_enabled !== undefined) out.bg_enabled = cfg.bg_enabled === '1' || cfg.bg_enabled === 'true';
  return c.json(out);
});

settingsRouter.put('/theme_config', authMiddleware(), async (c) => {
  const me = c.get('user');
  const body = (await c.req.json().catch(() => null)) as
    { preset_id?: string; skin_id?: string; bg_enabled?: boolean; theme_mode?: string } | null;
  if (!body) return c.json({ error: '参数错误' }, 400);
  // 合并写入：部分端只改单项（如只改明暗只传 theme_mode），不能把其余项清空
  const raw = await readThemeRaw(c.env.DB, me);
  let cur: Record<string, string> = {};
  if (raw) { try { cur = JSON.parse(raw) as Record<string, string>; } catch (_) {} }
  const next = {
    preset_id: body.preset_id ?? cur.preset_id ?? '',
    skin_id: body.skin_id ?? cur.skin_id ?? '',
    bg_enabled: body.bg_enabled !== undefined ? (body.bg_enabled ? '1' : '0') : (cur.bg_enabled ?? '0'),
    theme_mode: body.theme_mode ?? cur.theme_mode ?? '',
  };
  await upsertSetting(c.env.DB, themeKeyOf(me.id), JSON.stringify(next));
  // 广播 theme_config：带 user_id，只有该账号自己的在线端应用（其他账号端忽略）
  await notifyClients('theme_config', {
    preset_id: next.preset_id,
    skin_id: next.skin_id,
    bg_enabled: next.bg_enabled === '1' || next.bg_enabled === 'true',
    theme_mode: next.theme_mode,
    user_id: me.id,
  });
  return c.json({ ok: true });
});

settingsRouter.use('*', authMiddleware(), adminOnly());

const KEY_PROVIDERS = 'ai_providers';
const KEY_BINDING = 'ai_binding';

async function getSetting(db: D1Database, key: string): Promise<string | null> {
  const row = await db.prepare('SELECT value FROM settings WHERE key = ?').bind(key).first<{ value: string }>();
  return row?.value ?? null;
}

async function upsertSetting(db: D1Database, key: string, value: string) {
  await db.prepare('INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value')
    .bind(key, value).run();
}

/** 合并后台配置与默认值（多服务商 + 能力绑定；无配置时细粒度列表语义：services 全部默认智谱内置） */
export async function getAiConfig(db: D1Database): Promise<AiConfig> {
  const raw = await getSetting(db, KEY_PROVIDERS);
  let providers: AiProviderConfig[] = [];
  if (raw) {
    try {
      const parsed = JSON.parse(raw);
      if (Array.isArray(parsed)) providers = parsed as AiProviderConfig[];
    } catch {
      /* 损坏配置忽略，走默认 */
    }
  }
  // 兼容旧版单 Provider 字段（ai_api_key / ai_base_url / ai_model / ai_text_model / ai_audio_model）
  if (providers.length === 0) {
    const [apiKey, baseUrl, model, textModel, audioModel] = await Promise.all([
      getSetting(db, 'ai_api_key'),
      getSetting(db, 'ai_base_url'),
      getSetting(db, 'ai_model'),
      getSetting(db, 'ai_text_model'),
      getSetting(db, 'ai_audio_model'),
    ]);
    if (apiKey) {
      providers = [{
        ...ZHIPU_PROVIDER,
        apiKey,
        baseUrl: baseUrl?.trim() || ZHIPU_PROVIDER.baseUrl,
        textModel: textModel?.trim() || ZHIPU_PROVIDER.textModel,
        visionModel: model?.trim() || ZHIPU_PROVIDER.visionModel,
        audioModel: audioModel?.trim() || ZHIPU_PROVIDER.audioModel,
      }];
    }
  }
  // 智谱内置必须在列表首位（对齐参考项目：不可删除、始终存在）；避免重复
  if (!providers.some((p) => p.id === 'zhipu_glm')) {
    providers = [{ ...ZHIPU_PROVIDER }, ...providers];
  }
  const bindRaw = await getSetting(db, KEY_BINDING);
  let binding: AiBinding = { ...DEFAULT_BINDING };
  if (bindRaw) {
    try {
      const parsed = JSON.parse(bindRaw) as Partial<AiBinding>;
      binding = {
        textProviderId: parsed.textProviderId || DEFAULT_BINDING.textProviderId,
        visionProviderId: parsed.visionProviderId || DEFAULT_BINDING.visionProviderId,
        speechProviderId: parsed.speechProviderId || DEFAULT_BINDING.speechProviderId,
      };
    } catch {
      /* 损坏配置忽略，走默认 */
    }
  }
  // 绑定指向不存在的服务商 → 回退智谱（对齐参考项目 deleteProvider 重置逻辑）
  const ids = new Set(providers.map((p) => p.id));
  binding = {
    textProviderId: ids.has(binding.textProviderId) ? binding.textProviderId : 'zhipu_glm',
    visionProviderId: ids.has(binding.visionProviderId) ? binding.visionProviderId : 'zhipu_glm',
    speechProviderId: ids.has(binding.speechProviderId) ? binding.speechProviderId : 'zhipu_glm',
  };
  return { providers, binding };
}

/** AI 配置输出（同步下发用：配置含 Key，由同步流程拉到各端本地后本地直连；
 *  页面不直连本端点——本地优先铁律"同步通过同步状态获取，不直接连接服务器"） */
export function sanitizeAiConfig(cfg: AiConfig) {
  return {
    providers: cfg.providers.map((p) => ({
      id: p.id,
      name: p.name,
      is_built_in: Boolean(p.isBuiltIn),
      has_key: Boolean(p.apiKey),
      api_key: p.apiKey,
      base_url: p.baseUrl,
      text_model: p.textModel,
      vision_model: p.visionModel,
      audio_model: p.audioModel,
    })),
    binding: cfg.binding,
  };
}

// GET /api/v1/settings/ai — 配置状态；?include_key=1 时含 Key 明文（仅同步流程拉取用；
// 默认脱敏=页面/测试不回显 Key 明文）
settingsRouter.get('/ai', async (c) => {
  const cfg = await getAiConfig(c.env.DB);
  const withKey = c.req.query('include_key') === '1';
  if (!withKey) {
    return c.json({
      providers: cfg.providers.map((p) => ({
        id: p.id,
        name: p.name,
        is_built_in: Boolean(p.isBuiltIn),
        has_key: Boolean(p.apiKey),
        base_url: p.baseUrl,
        text_model: p.textModel,
        vision_model: p.visionModel,
        audio_model: p.audioModel,
      })),
      binding: cfg.binding,
    });
  }
  return c.json(sanitizeAiConfig(cfg));
});

// PUT /api/v1/settings/ai — 保存（body: { providers?, binding? }；api_key 空字符串=保留原值/置空）
settingsRouter.put('/ai', async (c) => {
  const body = await c.req.json().catch(() => null) as {
    providers?: Array<{ id: string; name?: string; is_built_in?: boolean; api_key?: string; base_url?: string; text_model?: string; vision_model?: string; audio_model?: string }>;
    binding?: Partial<AiBinding>;
  } | null;
  if (!body) return c.json({ error: '请求体为空' }, 400);

  if (Array.isArray(body.providers)) {
    // 合并保留原 Key：列表内 api_key 未传或为空串时沿用旧值（避免前端必须持有明文）
    const prev = await getAiConfig(c.env.DB);
    const prevById = new Map(prev.providers.map((p) => [p.id, p]));
    const merged = body.providers.map((p) => {
      const old = prevById.get(p.id);
      // api_key: undefined=保留旧值；''=清空；非空=覆盖（前端不持有明文，未编辑过的服务商不带该字段）
      const apiKey = p.api_key === undefined ? (old?.apiKey ?? '') : p.api_key.trim();
      // 模型/地址同语义：undefined=保留旧值；''=显式清空（App 端删掉模型后不再被旧值兜底复活——
      // 用户"App 去掉模型再次打开又显示"根因）；非空=覆盖
      return {
        id: p.id,
        name: (p.name ?? '').trim() || old?.name || p.id,
        isBuiltIn: Boolean(p.is_built_in ?? old?.isBuiltIn ?? false),
        apiKey,
        baseUrl: p.base_url === undefined ? (old?.baseUrl ?? ZHIPU_PROVIDER.baseUrl) : p.base_url.trim(),
        textModel: p.text_model === undefined ? (old?.textModel ?? ZHIPU_PROVIDER.textModel) : p.text_model.trim(),
        visionModel: p.vision_model === undefined ? (old?.visionModel ?? ZHIPU_PROVIDER.visionModel) : p.vision_model.trim(),
        audioModel: p.audio_model === undefined ? (old?.audioModel ?? ZHIPU_PROVIDER.audioModel) : p.audio_model.trim(),
      };
    });
    // 智谱内置不可删除（对齐参考项目）：始终保底在列表（置顶）
    const finalProviders = merged.some((p) => p.id === 'zhipu_glm')
      ? merged
      : [{ ...ZHIPU_PROVIDER }, ...merged];
    await upsertSetting(c.env.DB, KEY_PROVIDERS, JSON.stringify(finalProviders));
  }
  if (body.binding) {
    const cfg = await getAiConfig(c.env.DB);
    const ids = new Set(cfg.providers.map((p) => p.id));
    const safe = (id?: string) => (id && ids.has(id) ? id : 'zhipu_glm');
    await upsertSetting(c.env.DB, KEY_BINDING, JSON.stringify({
      textProviderId: safe(body.binding.textProviderId),
      visionProviderId: safe(body.binding.visionProviderId),
      speechProviderId: safe(body.binding.speechProviderId),
    }));
  }
  const cfg = await getAiConfig(c.env.DB);
  // 广播 ai_config：其他端（App/Web）收到后重新拉取 AI 配置（不触发业务数据同步）
  await notifyClients('ai_config');
  return c.json(sanitizeAiConfig(cfg));
});

// ── 金额舍入配置（仅老板）：进位临界 carry（0.5=四舍五入、0.6=5舍6入，0~1 可自定义）+ 精度 digits（0/1/2=元/角/分） ──
const KEY_ROUND_CARRY = 'round_carry';
const KEY_ROUND_DIGITS = 'round_digits';

settingsRouter.put('/rounding', async (c) => {
  const body = (await c.req.json().catch(() => null)) as { carry?: number; digits?: number } | null;
  if (!body) return c.json({ error: '参数错误' }, 400);
  const carry = Number(body.carry);
  const digitsRaw = Number(body.digits);
  if (!Number.isFinite(carry) || carry <= 0 || carry > 1) return c.json({ error: '进位临界需在 0~1 之间' }, 400);
  if (![0, 1, 2].includes(digitsRaw)) return c.json({ error: '精度需为 0（元）/1（角）/2（分）' }, 400);
  await upsertSetting(c.env.DB, KEY_ROUND_CARRY, String(carry));
  await upsertSetting(c.env.DB, KEY_ROUND_DIGITS, String(digitsRaw));
  // 广播 rounding：其他端收到后直接应用 payload 里的 carry/digits（ws 也是推送，不再 GET 回读兜底）
  await notifyClients('rounding', { carry, digits: digitsRaw });
  return c.json({ carry, digits: digitsRaw, ok: true });
});