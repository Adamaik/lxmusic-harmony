import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'SongMetaStore';
const FILE_NAME: string = 'song_meta_cache.json';
const VERSION: number = 1;
/** 缓存条目上限：一首歌一条，5000 首足够覆盖普通人的曲库；超了按先进先出丢最老的 */
const MAX_ITEMS: number = 5000;
/** 攒一会儿再落盘：一次搜索回来几十首，逐条写文件太费 */
const SAVE_DELAY_MS: number = 1500;

/** 一首歌缓存下来的两段字 */
export interface CachedSongMeta {
  alias: string;
  subtitle: string;
}

interface CachedRecord {
  /** 别名 / 译名 */
  a?: string;
  /** 关联出处 */
  s?: string;
}

interface StoreData {
  version?: number;
  items?: Record<string, CachedRecord>;
}

/**
 * 「别名 / 关联出处」的本地侧表
 *
 * ## 为什么需要它
 * 收藏、自建歌单、重启后的播放队列存的都是洛雪那套 `LxMusicInfoNew`（要按它算同步快照
 * md5），里面只有歌名 / 歌手 / 专辑 —— 别名与出处在这里会被丢掉。于是同一个歌单，
 * 从在线接口现取时看得见「TV动画《…》片头曲」，存进收藏再打开就只剩歌名了。
 *
 * 这一张表就是补这个口子：**每次从平台解析出一首歌**（`PlaySession.songFromSearch`）
 * 就把别名 / 出处记到本地，显示时（`SongMeta`）在 musicInfo 里读不到就回这里查。
 * 键用 `source + songmid`（酷狗再加 hash），与收藏 / 队列里存的那份 musicInfo 对得上。
 *
 * ## 为什么不动同步格式
 * 往 `LxMusicMeta` 里加字段会改掉同步快照的 md5，和官方洛雪客户端来回同步时可能反复判
 * 「两边不一致」。侧表只在本机生效，官方客户端读不到也不受影响。
 *
 * 存法：`filesDir/song_meta_cache.json`，内存里是 Map，改动后延迟 1.5s 合并落盘。
 */
export class SongMetaStore {
  private static instance: SongMetaStore | null = null;

  static getInstance(): SongMetaStore {
    if (SongMetaStore.instance === null) {
      SongMetaStore.instance = new SongMetaStore();
    }
    return SongMetaStore.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private items: Map<string, CachedSongMeta> = new Map<string, CachedSongMeta>();
  /** 键的先后（先进先出用）：ArkTS 里不遍历 Map 的迭代器，落盘 / 裁剪都按这个数组来 */
  private order: string[] = [];
  private dirty: boolean = false;
  private timer: number = -1;

  /** 绑定沙箱目录并读回缓存。EntryAbility.onCreate 里调一次，必须早于界面创建 */
  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.inited = true;
    const text: string = this.read();
    if (text.length > 0) {
      try {
        this.apply(JSON.parse(text) as StoreData);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'failed to parse song meta cache: %{public}s', JSON.stringify(e));
      }
    }
  }

  private read(): string {
    try {
      if (!fs.accessSync(this.file)) {
        return '';
      }
      return fs.readTextSync(this.file);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to read song meta cache: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  private apply(data: StoreData): void {
    if (data.version !== VERSION) {
      return;
    }
    const items: Record<string, CachedRecord> | undefined = data.items;
    if (items === undefined || items === null) {
      return;
    }
    for (const key of Object.keys(items)) {
      const record: CachedRecord = items[key];
      if (record === null || record === undefined) {
        continue;
      }
      const alias: string = record.a !== undefined ? record.a : '';
      const subtitle: string = record.s !== undefined ? record.s : '';
      if (alias.length > 0 || subtitle.length > 0) {
        this.items.set(key, { alias: alias, subtitle: subtitle });
        this.order.push(key);
      }
    }
  }

  /**
   * 从 musicInfo 里取稳定键：`source + songmid`（酷狗带 hash）
   *
   * 与收藏 / 队列里存的那份 musicInfo 是同一套字段，所以两边算出来的键一致。
   * 取不到 songmid 时退回「歌名 + 歌手」，至少同一首歌还能对上。
   */
  static keyOf(musicInfoJson: string): string {
    if (musicInfoJson.length === 0) {
      return '';
    }
    let info: Record<string, Object> | null = null;
    try {
      const parsed: Object = JSON.parse(musicInfoJson) as Object;
      if (parsed !== null && typeof parsed === 'object' && !Array.isArray(parsed)) {
        info = parsed as Record<string, Object>;
      }
    } catch (e) {
      return '';
    }
    if (info === null) {
      return '';
    }
    const source: string = info['source'] !== undefined ? String(info['source']) : '';
    const songmid: string = info['songmid'] !== undefined ? String(info['songmid']) : '';
    const hash: string = info['hash'] !== undefined ? String(info['hash']) : '';
    if (songmid.length > 0) {
      return hash.length > 0
        ? `${source}\u0001${songmid}\u0001${hash}`
        : `${source}\u0001${songmid}`;
    }
    const name: string = info['name'] !== undefined ? String(info['name']) : '';
    const singer: string = info['singer'] !== undefined ? String(info['singer']) : '';
    return name.length > 0 ? `${source}\u0001${name}\u0001${singer}` : '';
  }

  /** 查这首歌缓存的别名 / 出处；没有返回 null */
  lookup(musicInfoJson: string): CachedSongMeta | null {
    const key: string = SongMetaStore.keyOf(musicInfoJson);
    if (key.length === 0) {
      return null;
    }
    const hit: CachedSongMeta | undefined = this.items.get(key);
    return hit === undefined ? null : hit;
  }

  /**
   * 记下这首歌的别名 / 出处（解析出平台数据时调）
   *
   * 只补不改：已有的字段不会被空值覆盖；两段都空就直接忽略（本地歌、没字段的平台）。
   */
  remember(musicInfoJson: string, alias: string, subtitle: string): void {
    const a: string = alias.trim();
    const s: string = subtitle.trim();
    if (a.length === 0 && s.length === 0) {
      return;
    }
    const key: string = SongMetaStore.keyOf(musicInfoJson);
    if (key.length === 0) {
      return;
    }
    const old: CachedSongMeta | undefined = this.items.get(key);
    const next: CachedSongMeta = {
      alias: a.length > 0 ? a : (old !== undefined ? old.alias : ''),
      subtitle: s.length > 0 ? s : (old !== undefined ? old.subtitle : ''),
    };
    if (old !== undefined && old.alias === next.alias && old.subtitle === next.subtitle) {
      return;
    }
    const at: number = this.order.indexOf(key);
    if (at >= 0) {
      this.order.splice(at, 1);
    }
    this.items.set(key, next);
    this.order.push(key);
    this.trim();
    this.dirty = true;
    this.scheduleSave();
  }

  private trim(): void {
    while (this.order.length > MAX_ITEMS) {
      const oldest: string | undefined = this.order.shift();
      if (oldest !== undefined) {
        this.items.delete(oldest);
      }
    }
  }

  private scheduleSave(): void {
    if (this.timer !== -1) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.save();
    }, SAVE_DELAY_MS);
  }

  private save(): void {
    if (!this.inited || !this.dirty) {
      return;
    }
    const items: Record<string, CachedRecord> = {};
    for (let i = 0; i < this.order.length; i++) {
      const key: string = this.order[i];
      const value: CachedSongMeta | undefined = this.items.get(key);
      if (value === undefined) {
        continue;
      }
      items[key] = { a: value.alias, s: value.subtitle };
    }
    const data: StoreData = { version: VERSION, items: items };
    try {
      const file = fs.openSync(this.file, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(data));
      } finally {
        fs.closeSync(file);
      }
      this.dirty = false;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to write song meta cache: %{public}s', JSON.stringify(e));
    }
  }
}
