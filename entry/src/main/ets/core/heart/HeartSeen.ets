/**
 * 「已经出现过的歌」记忆
 *
 * 为什么需要它：心动模式的 `shownIds/shownKeys` 只在**内存里**、只活一个会话。
 * 于是「重新加载候选池」或杀掉重开之后，之前推过的歌又会被召回一遍 ——
 * 用户看到的就是「以前出现过的歌又重新出现」。
 *
 * 这里把出过的歌（身份键 = 歌名+歌手）落到 `heart_seen.json`，跨会话保留，
 * 建池时当作排除表传给 HeartPool。表有上限（FIFO 淘汰最老的），
 * 否则用久了会把整个池子排除干净、一首歌都推不出来。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { writeTextAtomic } from './HeartFile';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'HeartSeen';
const FILE_NAME: string = 'heart_seen.json';
/** 最多记这么多首；超出按「最早进来的先丢」淘汰 */
const MAX_KEYS: number = 4000;

export class HeartSeen {
  private static instance: HeartSeen | null = null;

  static getInstance(): HeartSeen {
    if (HeartSeen.instance === null) {
      HeartSeen.instance = new HeartSeen();
    }
    return HeartSeen.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  /** 键 -> 过期时间；0 表示长期（只有「不喜欢/永不推荐」才用，听过的走冷却期） */
  private keys: Map<string, number> = new Map<string, number>();
  /** 听过标记：这些歌冷却结束回到候选池时，会给一点点加权（不是长期排除） */
  private listened: Set<string> = new Set<string>();
  /** 键 -> 进入时间（FIFO 淘汰用） */
  private addedAt: Map<string, number> = new Map<string, number>();
  private dirty: boolean = false;
  private saveTimer: number = -1;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
  }

  /** 这首歌是不是还在排除期（临时条目过期后就返回 false，但记录本身留到淘汰时再清） */
  has(key: string): boolean {
    const until: number | undefined = this.keys.get(key);
    if (until === undefined) {
      return false;
    }
    if (until > 0 && until <= Date.now()) {
      return false;
    }
    return true;
  }

  /** 当前过期时间（0=长期，-1=没有记录；诊断/测试用） */
  untilOf(key: string): number {
    const until: number | undefined = this.keys.get(key);
    return until === undefined ? -1 : until;
  }

  /**
   * 记一批「排除」
   *
   * @param keys 身份键（歌名+歌手）
   * @param ttlMs 0 = 长期（听过 / 推过）；>0 = 临时排除（挑了但没听），到点自动失效
   */
  add(keys: string[], ttlMs: number = 0): void {
    if (keys.length === 0) {
      return;
    }
    const now: number = Date.now();
    const until: number = ttlMs > 0 ? now + ttlMs : 0;
    for (const key of keys) {
      if (key.length === 0) {
        continue;
      }
      // 已经是长期条目就别被临时条目降级
      const old: number | undefined = this.keys.get(key);
      if (old === 0) {
        this.addedAt.set(key, now);
        continue;
      }
      /*
       * 已经「听过」且还在冷却期：不能被“看到/开始播”的临时排除降级。
       * 否则听了 30 秒的歌会被随后的 markSeen/markShown 改回“挑了没听”的短时长。
       */
      if (old !== undefined && old > now && this.listened.has(key)) {
        this.addedAt.set(key, now);
        continue;
      }
      this.keys.set(key, until);
      this.addedAt.set(key, now);
    }
    this.evict();
    this.dirty = true;
    this.scheduleSave();
  }

  /**
   * 真的听了（开始播放 / 完整播完）
   *
   * **不是永久排除**：只是进入一段冷却期（默认 72 小时），这段时间内不再出现在
   * 播放列表里；冷却结束它照样回到候选池，而且回来时带一点加权
   * （见 `returningListened`）—— 听过说明至少不讨厌，稍微靠前一点合理，
   * 但权重不能高，否则会变成「反复推同一批」。
   *
   * @param keys 身份键
   * @param cooldownMs 冷却时长（毫秒）
   */
  markListened(keys: string[], cooldownMs: number): void {
    if (keys.length === 0) {
      return;
    }
    const now: number = Date.now();
    const until: number = now + (cooldownMs > 0 ? cooldownMs : 0);
    for (const key of keys) {
      if (key.length === 0) {
        continue;
      }
      this.keys.set(key, until);
      this.addedAt.set(key, now);
      this.listened.add(key);
    }
    this.dirty = true;
    this.scheduleSave();
  }

  /**
   * 冷却期已过、且是「听过」的歌 —— 这些回到池子时给一点加权
   *
   * 只返回最近一批（调用后会清掉标记），避免同一首歌被反复加权。
   *
   * @param withinMs 只认这么久之内冷却结束的（更早的就不加权了，早就该重新认识）
   */
  takeReturningListened(withinMs: number): string[] {
    if (this.listened.size === 0) {
      return [];
    }
    const now: number = Date.now();
    const out: string[] = [];
    this.listened.forEach((key: string) => {
      const until: number | undefined = this.keys.get(key);
      if (until === undefined) {
        this.listened.delete(key);
        return;
      }
      if (until > now) {
        return;   // 还在冷却期
      }
      // 冷却结束：太久之前结束的不再加权
      if (now - until <= withinMs) {
        out.push(key);
      }
    });
    for (const key of out) {
      this.listened.delete(key);
    }
    if (out.length > 0) {
      this.dirty = true;
      this.scheduleSave();
    }
    return out;
  }

  /** 听过标记的数量（日志用） */
  listenedCount(): number {
    return this.listened.size;
  }

  /** 移出排除池（用户点了「喜欢」：这首歌值得再被推荐） */
  remove(keys: string[]): void {
    if (keys.length === 0) {
      return;
    }
    let removed: number = 0;
    for (const key of keys) {
      if (this.keys.delete(key)) {
        removed += 1;
      }
      this.addedAt.delete(key);
      this.listened.delete(key);
    }
    if (removed > 0) {
      this.dirty = true;
      this.scheduleSave();
      hilog.info(DOMAIN, TAG, '因「喜欢」移出排除池 %{public}d 首（剩 %{public}d 首）', removed, this.keys.size);
    }
  }

  /**
   * 设置里改了时长后，**把已有条目按新时长重算**（实时生效）
   *
   * 只动「还在排除期」的条目：把过期时间改成 now + 新时长；已经过期的不管。
   * 这样用户改完设置不用等旧条目自然过期，也不会把老记录一次性全放出来。
   *
   * @param cooldownMs 新时长
   * @param listened true = 只重算「听过」的条目；false = 只重算「挑了没听」的
   */
  reapplyCooldown(cooldownMs: number, listened: boolean): number {
    if (cooldownMs <= 0) {
      return 0;
    }
    const now: number = Date.now();
    const until: number = now + cooldownMs;
    let touched: number = 0;
    this.keys.forEach((old: number, key: string) => {
      if (old === 0) {
        return;                                  // 长期条目不参与
      }
      if (old <= now) {
        return;                                  // 已经过期，交给淘汰
      }
      const isListened: boolean = this.listened.has(key);
      if (isListened !== listened) {
        return;                                  // 只改同一类
      }
      this.keys.set(key, until);
      touched += 1;
    });
    if (touched > 0) {
      this.dirty = true;
      this.scheduleSave();
      hilog.info(DOMAIN, TAG, '按新时长重算 %{public}s 条目 %{public}d 首（%.1f 小时）',
        listened ? '听过' : '没听', touched, cooldownMs / 3600000);
    }
    return touched;
  }

  /** 当前临时排除、长期排除各多少（日志用） */
  /** [冷却中, 长期, 已过期但还没被淘汰] */
  counts(): number[] {
    const now: number = Date.now();
    let temp: number = 0;
    let permanent: number = 0;
    let expired: number = 0;
    this.keys.forEach((until: number) => {
      if (until === 0) {
        permanent += 1;
      } else if (until > now) {
        temp += 1;
      } else {
        expired += 1;
      }
    });
    return [temp, permanent, expired];
  }

  /** 当前记住多少首（日志用） */
  size(): number {
    return this.keys.size;
  }

  /** 把所有键导成数组（建池时当排除表用） */
  exportKeys(): string[] {
    const out: string[] = [];
    const now: number = Date.now();
    this.keys.forEach((until: number, key: string) => {
      if (until > 0 && until <= now) {
        return;
      }
      out.push(key);
    });
    return out;
  }

  /**
   * 只导出最近 N 条（按进入时间倒序）
   *
   * 为什么要限量：排除池会一直涨（792 条时实测把 1102 首召回砍到只剩 310 首进池），
   * 池子太小 → 出歌很快见底、又回到「总是那几首」。这里只取最近的，
   * 老的交给 FIFO 自然淘汰。
   */
  exportRecent(limit: number): string[] {
    const keys: string[] = this.exportKeys();
    if (keys.length <= limit) {
      return keys;
    }
    const entries: string[] = [];
    const times: number[] = [];
    for (const key of keys) {
      entries.push(key);
      times.push(this.addedAt.get(key) ?? 0);
    }
    const order: number[] = [];
    for (let i = 0; i < entries.length; i++) {
      order.push(i);
    }
    order.sort((a: number, b: number) => times[b] - times[a]);
    const out: string[] = [];
    for (let i = 0; i < limit && i < order.length; i++) {
      out.push(entries[order[i]]);
    }
    return out;
  }

  /** 清空（设置里「清空播放记忆」用；重新加载候选池**不**清它） */
  clear(): void {
    this.keys = new Map<string, number>();
    this.addedAt = new Map<string, number>();
    this.listened = new Set<string>();
    this.dirty = true;
    this.saveNow();
    hilog.info(DOMAIN, TAG, '已清空出现记录');
  }

  /** 超出上限：按记录时间从老到新丢 */
  private evict(): void {
    if (this.keys.size <= MAX_KEYS) {
      return;
    }
    const entries: number[] = [];
    const keys: string[] = [];
    this.keys.forEach((_t: number, key: string) => {
      entries.push(this.addedAt.get(key) ?? 0);
      keys.push(key);
    });
    const order: number[] = [];
    for (let i = 0; i < entries.length; i++) {
      order.push(i);
    }
    order.sort((a: number, b: number) => entries[a] - entries[b]);
    const drop: number = this.keys.size - MAX_KEYS;
    for (let i = 0; i < drop; i++) {
      this.keys.delete(keys[order[i]]);
      this.addedAt.delete(keys[order[i]]);
    }
  }

  private load(): void {
    try {
      if (this.file.length === 0 || !fs.accessSync(this.file)) {
        return;
      }
      const text: string = fs.readTextSync(this.file) as string;
      /*
       * 两种格式都要认：
       *   v1：["歌名\u0001歌手", ...]           —— 旧版只存键
       *   v2：[["键", "过期时间", "是否听过"], ...]
       * 旧格式直接 JSON.parse 成 string[][] 会拿到「字符串按字符切」的假行，
       * until 变 NaN —— 于是这些键既不算临时也不算长期，却仍然被导出（之前日志里
       * 「排除池 239 但生效 518」就是这个 bug）。
       */
      const raw: Object = JSON.parse(text) as Object;
      const rows: Object[] = raw as Object[];
      const now: number = Date.now();
      const cooldown: number = 24 * 60 * 60 * 1000;
      let migrated: number = 0;
      for (let i = 0; i < rows.length; i++) {
        const row: Object = rows[i];
        if (typeof row === 'string') {
          // 旧格式：当作「听过」，进冷却期（不是永久排除）
          const key: string = row as string;
          this.keys.set(key, now + cooldown);
          this.addedAt.set(key, now - (rows.length - i));
          this.listened.add(key);
          migrated += 1;
          continue;
        }
        const cols: Object[] = row as Object[];
        if (cols.length < 2) {
          continue;
        }
        const key: string = String(cols[0]);
        let until: number = Number(cols[1]);
        if (isNaN(until)) {
          until = now + cooldown;
        }
        this.keys.set(key, until);
        this.addedAt.set(key, now - (rows.length - i));
        if (cols.length > 2 && String(cols[2]) === '1') {
          this.listened.add(key);
        }
      }
      if (migrated > 0) {
        hilog.info(DOMAIN, TAG, '迁移旧格式 %{public}d 首（按「听过」进 24h 冷却）', migrated);
      }
      hilog.info(DOMAIN, TAG, '恢复 %{public}d 首出现记录', this.keys.size);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '读取失败（当作空表）');
    }
  }

  /** 攒 2 秒再写：批量出歌时不会每次都碰磁盘 */
  private scheduleSave(): void {
    if (this.saveTimer >= 0) {
      return;
    }
    this.saveTimer = setTimeout(() => {
      this.saveTimer = -1;
      this.saveNow();
    }, 2000);
  }

  private saveNow(): void {
    if (!this.dirty || this.file.length === 0) {
      return;
    }
    this.dirty = false;
    try {
      const rows: string[][] = [];
      const now: number = Date.now();
      this.keys.forEach((until: number, key: string) => {
        if (until > 0 && until <= now) {
          return;
        }
        rows.push([key, String(until), this.listened.has(key) ? '1' : '0']);
      });
      const text: string = JSON.stringify(rows);
      // 与画像/候选池同一套原子写：强杀不会把冷却表截成 0 字节（否则所有歌立刻回到池子）
      writeTextAtomic(this.file, text);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '写入失败');
    }
  }
}
