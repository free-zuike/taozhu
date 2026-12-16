/** 附件存储抽象：统一管理交易凭证图片，支持多驱动（R2 / 未来 WebDAV 等）。
 *  路由层只依赖 AttachmentStorage 接口；新增存储端只需实现接口并接入 createStorage。 */
import type { Env } from '../types';

export interface AttachmentObject {
  key: string;
  size: number;
  uploaded?: Date;
}

/** 分页列结果（R2 list 单次上限 1000，truncated=true 时用 cursor 继续取） */
export interface AttachmentListResult {
  objects: AttachmentObject[];
  truncated: boolean;
  cursor?: string;
}

export type StorageValue = string | ArrayBuffer | ArrayBufferView | ReadableStream | Blob;

export interface AttachmentStorage {
  /** 写入对象（contentType 如 image/jpeg） */
  put(key: string, value: StorageValue, contentType?: string): Promise<void>;
  /** 读取对象；不存在返回 null（size 供 zip 流式解包等场景使用） */
  get(key: string): Promise<{ body: ReadableStream; contentType?: string; size: number } | null>;
  /** 按字节范围读取（zip 随机访问；不把整个对象读进内存） */
  getRange(key: string, offset: number, length: number): Promise<{ body: ReadableStream } | null>;
  /** 按前缀列出对象（可分页） */
  list(prefix: string, cursor?: string): Promise<AttachmentListResult>;
  /** 删除对象 */
  delete(key: string): Promise<void>;
}

/** Cloudflare R2 实现 */
export class R2Storage implements AttachmentStorage {
  constructor(private bucket: R2Bucket) {}

  async put(key: string, value: StorageValue, contentType?: string): Promise<void> {
    await this.bucket.put(key, value, {
      httpMetadata: contentType ? { contentType } : undefined,
    });
  }

  async get(key: string): Promise<{ body: ReadableStream; contentType?: string; size: number } | null> {
    const obj = await this.bucket.get(key);
    if (!obj) return null;
    const headers = new Headers();
    obj.writeHttpMetadata(headers);
    return { body: obj.body, contentType: headers.get('content-type') ?? undefined, size: obj.size };
  }

  async getRange(key: string, offset: number, length: number): Promise<{ body: ReadableStream } | null> {
    const obj = await this.bucket.get(key, { range: { offset, length } });
    if (!obj) return null;
    return { body: obj.body };
  }

  async list(prefix: string, cursor?: string): Promise<AttachmentListResult> {
    const r = await this.bucket.list({ prefix, cursor: cursor as string | undefined });
    return {
      objects: r.objects.map((o) => ({
        key: o.key,
        size: o.size,
        uploaded: o.uploaded ? new Date(o.uploaded) : undefined,
      })),
      truncated: r.truncated,
      cursor: r.truncated ? (r.cursor ?? undefined) : undefined,
    };
  }

  async delete(key: string): Promise<void> {
    await this.bucket.delete(key);
  }
}

/**
 * 存储工厂：按环境变量 STORAGE_DRIVER 选择驱动（默认 r2）。
 * 新增存储端（如 webdav）时：实现 AttachmentStorage → 在 createStorage 加一个 branch。
 */
export function createStorage(env: Env): AttachmentStorage {
  const driver = (env.STORAGE_DRIVER || 'r2').trim().toLowerCase();
  switch (driver) {
    case 'r2':
      return new R2Storage(env.BUCKET);
    default:
      throw new Error(`不支持的存储驱动: ${driver}（可选 r2）`);
  }
}