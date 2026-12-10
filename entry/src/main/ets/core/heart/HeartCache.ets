/**
 * 心动模式 · 候选池缓存
 *
 * 目的：进「探索」页不要每次都先等几秒拉全网。上次拉到的那批候选落盘，下次进来先
 * 用缓存立刻出歌、立刻自动播，随后后台再拉一批新的替换（用户完全无感）。
 *
 * 只缓存**候选池**，不缓存画像：画像来自本地历史/收藏，读一次只要几毫秒，
 * 缓存它反而容易和真实数据不一致（收藏改了、历史删了都会不同步）。
 *
 * 落盘位置：应用沙箱 filesDir/heart_cache.json，与 listen_log.json 同一层。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { songKeyOfItem } from './HeartIdentity';
import { SongItem } from '../player/PlaySession';
import { HeartWriteGate, removeFileIfExists, tmpPathOf } from './HeartFile';

const FILE_NAME: string = 'heart_cache.ndjson';
/** 首屏快照：挑好的前 N 首，进页面直接显示，不碰引擎 */
/** NDJSON 每行一首：每处理这么多行让出一次事件循环 */
const LOAD_SLICE: number = 100;
/** 结构变了就 +1，读到不认识的版本当没有缓存（不硬扛） */
const CACHE_VERSION: number = 3;
/** 候选池最长能用几天：周末没打开、回来还拿两周前的池子推，等于没有新鲜度 */
const MAX_AGE_MS: number = 7 * 86400000;

/** 落盘的一条歌：只存播放/展示/编码都需要的字段（SongItem 的完整形状） */
interface CachedSong {
  id: string;
  name: string;
  singer: string;
  coverUrl: string;
  art: boolean;
  source: string;
  quality: string;
  interval: string;
  musicInfoJson: string;
  fresh?: number;
  collected?: boolean;
  origin?: string;
}

interface CachedPool {
  version: number;
  savedAt: number;
  /** 这批候选来自哪个平台（换平台后缓存可能不适用，但先出歌总比干等好） */
  source: string;
  songs: CachedSong[];
}

function toCached(item: SongItem): CachedSong {
  const song: CachedSong = {
    id: item.id,
    name: item.name,
    singer: item.singer,
    coverUrl: item.coverUrl,
    art: item.art,
    source: item.source,
    quality: item.quality,
    interval: item.interval,
    musicInfoJson: item.musicInfoJson,
  };
  return song;
}

function toSongItem(song: CachedSong): SongItem {
  const item: SongItem = {
    id: song.id,
    name: song.name,
    singer: song.singer,
    coverUrl: song.coverUrl,
    art: song.art,
    source: song.source,
    quality: song.quality,
    interval: song.interval,
    musicInfoJson: song.musicInfoJson,
  };
  return item;
}

export class HeartCache {
  private static instance: HeartCache | null = null;

  static getInstance(): HeartCache {
    if (HeartCache.instance === null) {
      HeartCache.instance = new HeartCache();
    }
    return HeartCache.instance;
  }

  private file: string = '';
  /**
   * 写锁：候选池落盘是分片的（每 100 首让出一次事件循环），「换新」与「后台补池」
   * 同时跑时两份写会交错在同一份文件里。串行化之后语义是「后一次写覆盖前一次」。
   */
  private gate: HeartWriteGate = new HeartWriteGate();

  /** EntryAbility.onCreate 里调一次（要 filesDir） */
  init(context: common.Context): void {
    this.file = `${context.filesDir}/${FILE_NAME}`;
    // 上次强杀留下的半截临时文件：清掉，否则 rename 之后的空间一直占着
    removeFileIfExists(tmpPathOf(this.file));
  }


  /** 读缓存；没有/损坏/版本不对都返回空数组，不抛 */
  /**
   * 读缓存（NDJSON：第一行是文件头，之后一行一首）
   *
   * 为什么不用一个大 JSON：整池几 MB，`JSON.parse` 是一次不可分割的同步操作，
   * 真机上能把主线程占住一两秒（THREAD_BLOCK_3S 的一半就是它）。NDJSON 可以
   * 一行一行解析，每 LOAD_SLICE 行让出一次事件循环，界面不卡。
   */
  async load(source: string, fresh: Map<string, number>, collected: Set<string>, origins: Map<string, string>): Promise<SongItem[]> {
    if (this.file.length === 0) {
      return [];
    }
    try {
      const exists: boolean = await fs.access(this.file).then(() => true).catch(() => false);
      if (!exists) {
        return [];
      }
      const text: string = await fs.readText(this.file);
      const lines: string[] = text.split('\n');
      if (lines.length === 0) {
        return [];
      }
      const head: CachedPool = JSON.parse(lines[0]) as CachedPool;
      if (head.source !== source || head.version !== CACHE_VERSION) {
        return [];
      }
      // 过期池子直接当没有：下次进探索页会重建（比拿两周前的候选硬推强）
      if (head.savedAt > 0 && Date.now() - head.savedAt > MAX_AGE_MS) {
        hilog.info(0x0001, 'HeartCache', '缓存已过期（%{public}d 天前），丢弃',
          Math.round((Date.now() - head.savedAt) / 86400000));
        return [];
      }
      const out: SongItem[] = [];
      for (let i = 1; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.length === 0) {
          continue;
        }
        try {
          const row: CachedSong = JSON.parse(line) as CachedSong;
          const item: SongItem = toSongItem(row);
          const key: string = songKeyOfItem(item);
          if (row.fresh !== undefined) { fresh.set(key, row.fresh); }
          if (row.origin !== undefined) { origins.set(key, row.origin); }
          if (row.collected === true) { collected.add(key); }
          out.push(item);
        } catch (e) {
          // 单行坏了跳过：缓存不该因为一行脏数据整份作废
        }
        if (out.length > 0 && out.length % LOAD_SLICE === 0) {
          await HeartCache.yieldToUi();
        }
      }
    hilog.info(0x0001, 'HeartCache', 'load 完成 %{public}d 首', out.length);
      return out;
    } catch (e) {
      return [];
    }
  }

  /**
   * 写缓存（NDJSON，逐行写、分批让出事件循环）：失败只记日志不抛
   *
   * **原子写**：先写 `heart_cache.ndjson.tmp`，`fsync` 后 rename 到正式文件。
   * 旧实现直接 TRUNC 原文件再写，force-stop 之后真机上出现过 0 首的缓存，
   * 用户看到的是「没有拉取到歌曲」。现在强杀最多留下一个半截的 .tmp（init 时清掉），
   * 正式文件要么是上一版、要么是新版。
   */
  async save(source: string, songs: SongItem[], fresh: Map<string, number>, collected: Set<string>,
    origins: Map<string, string>): Promise<void> {
    if (this.file.length === 0) {
      return;
    }
    // 写锁：不让两次保存的分片交错
    await this.gate.run(async (): Promise<void> => {
      await this.writeNow(source, songs, fresh, collected, origins);
    });
  }

  private async writeNow(source: string, songs: SongItem[], fresh: Map<string, number>,
    collected: Set<string>, origins: Map<string, string>): Promise<void> {
    const head: CachedPool = {
      version: CACHE_VERSION,
      savedAt: Date.now(),
      source: source,
      songs: [],
    };
    const tmp: string = tmpPathOf(this.file);
    try {
      const handle = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(head) + '\n');
        let buffer: string = '';
        for (let i = 0; i < songs.length; i++) {
          const item: SongItem = songs[i];
          const row: CachedSong = toCached(item);
          const key: string = songKeyOfItem(item);
          row.fresh = fresh.get(key) ?? 0;
          row.origin = origins.get(key);
          row.collected = collected.has(key);
          buffer += JSON.stringify(row) + '\n';
          if ((i + 1) % LOAD_SLICE === 0) {
            fs.writeSync(handle.fd, buffer);
            buffer = '';
            await HeartCache.yieldToUi();
          }
        }
        if (buffer.length > 0) {
          fs.writeSync(handle.fd, buffer);
        }
        // 先落盘再换名：否则 rename 之后掉电仍可能留下空文件
        fs.fsyncSync(handle.fd);
      } finally {
        fs.closeSync(handle);
      }
      fs.renameSync(tmp, this.file);
    } catch (e) {
      // 缓存写失败不影响主流程（下次刷新会整体覆盖）
      hilog.warn(0x0001, 'HeartCache', 'write failed: %{public}s', JSON.stringify(e));
      removeFileIfExists(tmp);
    }
  }

  /** 让出一次事件循环（分片读写用） */
  private static yieldToUi(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, 0);
    });
  }

  /** 缓存时间（毫秒时间戳，0 = 没有） */
  savedAt(): number {
    if (this.file.length === 0) {
      return 0;
    }
    try {
      if (!fs.accessSync(this.file)) {
        return 0;
      }
      const text: string = fs.readTextSync(this.file);
      const lines: string[] = text.split('\n');
      if (lines.length === 0) {
        return 0;
      }
      const head: CachedPool = JSON.parse(lines[0]) as CachedPool;
      return head.savedAt;
    } catch (e) {
      return 0;
    }
  }
  /** 卸载候选池：删掉落盘文件（画像不在这里，不受影响） */
  clear(): void {
    try {
      if (this.file.length > 0 && fs.accessSync(this.file)) {
        fs.unlinkSync(this.file);
      }
    } catch (e) {
      // 删不掉也不影响：下次 refresh 会整体覆盖
    }
  }

}
