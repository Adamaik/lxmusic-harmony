/**
 * 标签库 → WebDAV（整库单文件备份）
 *
 * 布局：
 *   {服务器}/{同步目录}/tags/song_tags.json
 *
 * 为什么不再分片：实测 946 首只有 67KB，整库 PUT 一次 1 秒就完了。
 * 分片（16 个文件 + manifest）只在「几十万首、单文件几十 MB」时才有意义，
 * 现在多出来的只是维护成本 —— 一个文件更好备份、更好排查、更好恢复。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { WebDavClient } from '../webdav/WebDavClient';
import { WebDavConfig } from '../webdav/WebDavTypes';
import { WebDavSettings } from '../webdav/WebDavSettings';
import { TagStore } from './TagStore';

const DOMAIN: number = 0x0001;
const TAG: string = 'TagSync';
const FILE_NAME: string = 'song_tags.json';

/*
 * ---- 分片预留 ----
 *
 * 现在整库一个文件：实测 946 首 = 67KB，整库 PUT 一次约 1 秒，完全够用。
 *
 * 但标签库会随使用一直长。到下面这个阈值时，整库单文件就变成负担
 * （每次改一首歌都要重传整份，网盘 PUT 慢、流量也费）。
 *
 * 那时把 uploadSharded() 补完即可，其余调用方不用改：
 *   - 分片数固定 16，按 key 的稳定哈希分配（FNV-1a，见 shardIndex）
 *   - 网盘布局：tags/s-00.json … s-0f.json + tags/manifest.json
 *   - 清单里带 sizes[]，可以据此只重传变化的分片
 *   - 本地仍保留全量（300KB~2MB，读入内存几毫秒），分片只用于传输
 *
 * 阈值取 8MB ≈ 12 万首：到那个量级再切，提前切只是多维护一堆文件。
 */
const SHARD_THRESHOLD_BYTES: number = 8 * 1024 * 1024;
const SHARD_COUNT: number = 16;

/** 上传/恢复结果，给界面显示 */
export class TagSyncResult {
  ok: boolean = false;
  message: string = '';
  entries: number = 0;
  bytes: number = 0;
  ms: number = 0;
}

export class TagSync {
  private static instance: TagSync | null = null;

  static getInstance(): TagSync {
    if (TagSync.instance === null) {
      TagSync.instance = new TagSync();
    }
    return TagSync.instance;
  }

  private urlOf(config: WebDavConfig): string {
    const base: string = config.url.endsWith('/') ? config.url.substring(0, config.url.length - 1) : config.url;
    return `${base}/${WebDavSettings.getInstance().getSyncDir()}/tags/${FILE_NAME}`;
  }

  /** 整库上传（覆盖网盘那一份） */
  async upload(): Promise<TagSyncResult> {
    const result: TagSyncResult = new TagSyncResult();
    const startedAt: number = Date.now();
    const settings: WebDavSettings = WebDavSettings.getInstance();
    if (!settings.isReady() || !settings.isConfigured()) {
      result.message = '没配网盘：先到「同步设置」填地址与账号';
      return result;
    }
    const store: TagStore = TagStore.getInstance();
    if (store.size() === 0) {
      result.message = '标签库是空的：先打标再上传';
      return result;
    }
    const config: WebDavConfig = settings.config();
    try {
      const text: string = store.exportAll();
      // 预留：超过阈值时提示该切分片了（暂不实现，见文件头「分片预留」）
      if (text.length > SHARD_THRESHOLD_BYTES) {
        hilog.info(DOMAIN, TAG, '标签库 %{public}dKB 已超过分片阈值，建议启用 uploadSharded（暂未实现）',
          Math.round(text.length / 1024));
      }
      await WebDavClient.getInstance().ensureFolder(config, this.urlOf(config).substring(0, this.urlOf(config).lastIndexOf('/')));
      await WebDavClient.getInstance().writeText(config, this.urlOf(config), text);
      result.ok = true;
      result.entries = store.size();
      result.bytes = text.length;
      result.ms = Date.now() - startedAt;
      result.message = `已备份 ${result.entries} 首 / ${Math.round(result.bytes / 1024)}KB / ${result.ms}ms`;
      hilog.info(DOMAIN, TAG, '备份完成：%{public}s', result.message);
    } catch (e) {
      result.message = '备份失败：' + String(e);
      hilog.warn(DOMAIN, TAG, '备份失败：%{public}s', String(e));
    }
    return result;
  }

  /**
   * 分片上传（预留，暂未实现）
   *
   * 触发条件：exportAll().length > SHARD_THRESHOLD_BYTES（8MB ≈ 12 万首）。
   * 实现时的落点：
   *   1. 按 shardIndex(key) 把整库切成 SHARD_COUNT 份
   *   2. 只上传与上次相比变化的分片（本地存一份 hash 列表）
   *   3. 写 manifest.json（sizes / updatedAt / shardCount）
   * 调用方不需要改：upload() 里判断阈值后转调这里即可。
   */
  async uploadSharded(config: WebDavConfig): Promise<TagSyncResult> {
    const result: TagSyncResult = new TagSyncResult();
    result.message = '分片尚未实现（当前整库 ' + Math.round(TagStore.getInstance().size() * 70 / 1024) + 'KB）';
    return result;
  }

  /** key → 分片号（分片实现时用；FNV-1a，分布均匀） */
  shardIndex(key: string): number {
    let h: number = 2166136261;
    for (let i = 0; i < key.length; i++) {
      h ^= key.charCodeAt(i);
      h = Math.imul(h, 16777619) >>> 0;
    }
    return h % SHARD_COUNT;
  }

  /** 拉回整库并合并（换机用；同 key 以较新为准） */
  async download(): Promise<TagSyncResult> {
    const result: TagSyncResult = new TagSyncResult();
    const startedAt: number = Date.now();
    const settings: WebDavSettings = WebDavSettings.getInstance();
    if (!settings.isReady() || !settings.isConfigured()) {
      result.message = '没配网盘';
      return result;
    }
    const config: WebDavConfig = settings.config();
    const store: TagStore = TagStore.getInstance();
    try {
      const text: string | null = await WebDavClient.getInstance().readTextOrNull(config, this.urlOf(config));
      if (text === null || text.length === 0) {
        result.message = '网盘上没有标签库备份';
        return result;
      }
      const merged: number = store.mergeAll(text);
      result.ok = true;
      result.entries = merged;
      result.bytes = text.length;
      result.ms = Date.now() - startedAt;
      result.message = `已合并 ${merged} 首 / ${result.ms}ms（本地共 ${store.size()} 首）`;
      hilog.info(DOMAIN, TAG, '恢复完成：%{public}s', result.message);
    } catch (e) {
      result.message = '恢复失败：' + String(e);
      hilog.warn(DOMAIN, TAG, '恢复失败：%{public}s', String(e));
    }
    return result;
  }
}
