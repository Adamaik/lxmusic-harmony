/**
 * P0 埋点：曝光 + 来源归因
 *
 * 为什么需要：
 *   - 现在的反馈只有「播了 / 跳了」，分不清「不喜欢」和「根本没看到」；
 *   - `recallOrigin` 记了却没人用，不知道该砍哪个召回渠道。
 *
 * 这里只做两件最小的事：
 *   1. 曝光：一批歌被推到用户面前时记一次（按歌 + 按来源）
 *   2. 归因：听完 / 跳过时，把结果记到「这首歌的来源」头上
 *
 * 数据规模可控（只保留最近 5000 条曝光），落盘 `heart_impr.json`。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const FILE_NAME: string = 'heart_impr.json';
const MAX_ENTRIES: number = 5000;

class ImprRow {
  key: string = '';
  origin: string = '';
  at: number = 0;
  playedMs: number = 0;
  complete: boolean = false;
  skipped: boolean = false;
}

interface ImprJson {
  key?: string;
  origin?: string;
  at?: number;
  playedMs?: number;
  complete?: boolean;
  skipped?: boolean;
}

/** 来源统计（界面/日志用） */
export class OriginStat {
  origin: string = '';
  shown: number = 0;
  played: number = 0;
  completed: number = 0;
  skipped: number = 0;
}

export class HeartImpr {
  private static instance: HeartImpr | null = null;

  static getInstance(): HeartImpr {
    if (HeartImpr.instance === null) {
      HeartImpr.instance = new HeartImpr();
    }
    return HeartImpr.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private rows: Map<string, ImprRow> = new Map<string, ImprRow>();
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

  keyOf(name: string, singer: string): string {
    return name.trim().toLowerCase() + '|' + singer.trim().toLowerCase();
  }

  /** 曝光：一批歌推到用户面前 */
  see(name: string, singer: string, origin: string): void {
    const key: string = this.keyOf(name, singer);
    const row: ImprRow | undefined = this.rows.get(key);
    if (row !== undefined) {
      // 已经记过：只更新来源与时间，不重复计数
      row.origin = origin.length > 0 ? origin : row.origin;
      row.at = Date.now();
      return;
    }
    const next: ImprRow = new ImprRow();
    next.key = key;
    next.origin = origin;
    next.at = Date.now();
    this.rows.set(key, next);
    this.dirty = true;
    this.evict();
  }

  /** 反馈：听完 / 跳过 / 播了一部分，记到来源头上 */
  noteListen(name: string, singer: string, origin: string, playedMs: number, completed: boolean): void {
    const key: string = this.keyOf(name, singer);
    let row: ImprRow | undefined = this.rows.get(key);
    if (row === undefined) {
      row = new ImprRow();
      row.key = key;
      row.origin = origin;
      row.at = Date.now();
      this.rows.set(key, row);
    }
    row.playedMs = playedMs;
    if (completed) {
      row.complete = true;
    } else if (playedMs < 30000) {
      row.skipped = true;
    }
    this.dirty = true;
    this.scheduleSave();
  }

  /** 按来源汇总 */
  stats(): OriginStat[] {
    const map: Map<string, OriginStat> = new Map<string, OriginStat>();
    this.rows.forEach((row: ImprRow) => {
      const origin: string = row.origin.length > 0 ? row.origin : 'unknown';
      let stat: OriginStat | undefined = map.get(origin);
      if (stat === undefined) {
        stat = new OriginStat();
        stat.origin = origin;
        map.set(origin, stat);
      }
      stat.shown += 1;
      if (row.playedMs > 0) {
        stat.played += 1;
      }
      if (row.complete) {
        stat.completed += 1;
      }
      if (row.skipped) {
        stat.skipped += 1;
      }
    });
    const list: OriginStat[] = [];
    map.forEach((stat: OriginStat) => {
      list.push(stat);
    });
    list.sort((a: OriginStat, b: OriginStat) => b.shown - a.shown);
    return list;
  }

  /** 一行摘要，建池结束时打日志 */
  summary(): string {
    const list: OriginStat[] = this.stats();
    const parts: string[] = [];
    for (let i = 0; i < list.length && i < 6; i++) {
      const s: OriginStat = list[i];
      const rate: number = s.shown > 0 ? Math.round(s.completed / s.shown * 100) : 0;
      parts.push(`${s.origin} ${s.shown}(完播${rate}%)`);
    }
    return parts.length === 0 ? '（还没有曝光数据）' : parts.join('｜');
  }

  private evict(): void {
    if (this.rows.size <= MAX_ENTRIES) {
      return;
    }
    const list: ImprRow[] = [];
    this.rows.forEach((row: ImprRow) => {
      list.push(row);
    });
    list.sort((a: ImprRow, b: ImprRow) => a.at - b.at);
    const drop: number = this.rows.size - MAX_ENTRIES;
    for (let i = 0; i < drop; i++) {
      this.rows.delete(list[i].key);
    }
  }

  private load(): void {
    try {
      if (this.file.length === 0 || !fs.accessSync(this.file)) {
        return;
      }
      const text: string = fs.readTextSync(this.file) as string;
      const arr: ImprJson[] = JSON.parse(text) as ImprJson[];
      for (const item of arr) {
        if (item.key === undefined) {
          continue;
        }
        const row: ImprRow = new ImprRow();
        row.key = item.key;
        row.origin = item.origin === undefined ? '' : item.origin;
        row.at = item.at === undefined ? 0 : item.at;
        row.playedMs = item.playedMs === undefined ? 0 : item.playedMs;
        row.complete = item.complete === true;
        row.skipped = item.skipped === true;
        this.rows.set(row.key, row);
      }
      hilog.info(0x0001, 'HeartImpr', '载入 %{public}d 条曝光记录', this.rows.size);
    } catch (e) {
      hilog.warn(0x0001, 'HeartImpr', '读取失败（当作空表）');
    }
  }

  private scheduleSave(): void {
    if (this.timer >= 0) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.saveNow();
    }, 2000);
  }

  private saveNow(): void {
    if (!this.dirty || this.file.length === 0) {
      return;
    }
    this.dirty = false;
    try {
      const arr: ImprJson[] = [];
      this.rows.forEach((row: ImprRow) => {
        arr.push({
          key: row.key, origin: row.origin, at: row.at, playedMs: row.playedMs,
          complete: row.complete, skipped: row.skipped
        });
      });
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(arr));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.warn(0x0001, 'HeartImpr', '写入失败');
    }
  }
}
