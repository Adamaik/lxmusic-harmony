/**
 * 「出过但没看到」的短冷却
 *
 * 与「挑了没听」区分开：
 *   · 挑了没听（HeartSeen + tempExclude）—— 用户**真的看到**了某首歌（翻卡片 / 滑列表），
 *     于是按设置的小时数（默认 24h）不再出现；
 *   · 本文件（HeartShown）—— 只是**出过歌**（进了播放列表），用户没看到。
 *     不该按 24 小时算，但也不该立刻又冒出来，所以给一个更短的「别马上重复」窗口
 *     （默认 2 小时，可关可调）。
 *
 * 为什么单独一份：混进 HeartSeen 会把「挑了没听」的统计和冷却时长搅乱
 * （那边是按小时算的强排除，这边只是防重复）。
 */
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { readTextOrEmpty, writeTextAtomic } from './HeartFile';

const DOMAIN: number = 0x0001;
const TAG: string = 'HeartShown';
const FILE_NAME: string = 'heart_shown.json';
/** 最多记多少条（防止无限涨） */
const MAX_KEYS: number = 6000;

export class HeartShown {
  private static instance: HeartShown | null = null;

  static getInstance(): HeartShown {
    if (HeartShown.instance === null) {
      HeartShown.instance = new HeartShown();
    }
    return HeartShown.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  /** songKey → 过期时间戳 */
  private keys: Map<string, number> = new Map<string, number>();
  private dirty: boolean = false;
  private timer: number = -1;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
  }

  /** 记一批「出过但没看到」的歌 */
  add(keys: string[], ttlMs: number): void {
    if (keys.length === 0 || ttlMs <= 0) {
      return;
    }
    const expireAt: number = Date.now() + ttlMs;
    for (const key of keys) {
      this.keys.set(key, expireAt);
    }
    while (this.keys.size > MAX_KEYS) {
      const first: string | undefined = this.keys.keys().next().value;
      if (first === undefined) {
        break;
      }
      this.keys.delete(first);
    }
    this.dirty = true;
    this.scheduleSave();
  }

  /** 当前仍在冷却期内的 key（最多 limit 条） */
  exportValid(limit: number): string[] {
    const now: number = Date.now();
    const out: string[] = [];
    const dead: string[] = [];
    this.keys.forEach((expireAt: number, key: string) => {
      if (expireAt <= now) {
        dead.push(key);
        return;
      }
      if (out.length < limit) {
        out.push(key);
      }
    });
    if (dead.length > 0) {
      for (const key of dead) {
        this.keys.delete(key);
      }
      this.dirty = true;
      this.scheduleSave();
    }
    return out;
  }

  size(): number {
    return this.keys.size;
  }

  clear(): void {
    this.keys.clear();
    this.dirty = true;
    this.saveNow();
  }

  private load(): void {
    try {
      const text: string = readTextOrEmpty(this.file);
      if (text.length === 0) {
        return;
      }
      const obj: Record<string, number> = JSON.parse(text) as Record<string, number>;
      const now: number = Date.now();
      for (const key of Object.keys(obj)) {
        const expireAt: number = Number(obj[key]);
        if (expireAt > now) {
          this.keys.set(key, expireAt);
        }
      }
      hilog.info(DOMAIN, TAG, '载入 %{public}d 条短冷却', this.keys.size);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '短冷却读取失败');
    }
  }

  private scheduleSave(): void {
    if (this.timer >= 0) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.saveNow();
    }, 1500);
  }

  private saveNow(): void {
    if (!this.dirty || this.file.length === 0) {
      return;
    }
    this.dirty = false;
    try {
      const obj: Record<string, number> = {};
      this.keys.forEach((expireAt: number, key: string) => {
        obj[key] = expireAt;
      });
      if (!writeTextAtomic(this.file, JSON.stringify(obj))) {
        hilog.warn(DOMAIN, TAG, '短冷却写入失败');
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '短冷却写入失败');
    }
  }
}
