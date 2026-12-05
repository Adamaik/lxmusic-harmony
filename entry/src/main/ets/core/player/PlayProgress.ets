/**
 * 每首歌的播放进度记忆
 *
 * 用途：切到别的歌 / 退出 App 之后再回来，接着上次的位置播，而不是从头开始。
 * 只记「听了一半」的歌：太靠前（< 15 秒）说明只是点开看了一眼，太靠后（尾部 15 秒）
 * 说明基本听完了 —— 这两种都按「从头播」处理，免得回来只剩两秒。
 *
 * 存储：`play_progress.json`，{ 歌id: 毫秒 }。上限 500 首，超出按写入时间淘汰最旧。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PlayProgress';
const FILE_NAME: string = 'play_progress.json';
/** 最多记多少首 */
const MAX_ENTRIES: number = 500;
/** 太靠前不算「听过」 */
const MIN_MS: number = 15000;
/** 距离结尾这么近就算听完，不再续播 */
const TAIL_MS: number = 15000;

interface ProgressRow {
  id: string;
  ms: number;
  at: number;
}

export class PlayProgress {
  private static instance: PlayProgress | null = null;

  static getInstance(): PlayProgress {
    if (PlayProgress.instance === null) {
      PlayProgress.instance = new PlayProgress();
    }
    return PlayProgress.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private rows: Map<string, ProgressRow> = new Map<string, ProgressRow>();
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

  /**
   * 取这首歌该从哪开始（毫秒）；0 = 从头播
   *
   * @param durationMs 总时长（未知传 0）：用来判断「是不是快听完了」
   */
  positionFor(id: string, durationMs: number): number {
    if (id.length === 0) {
      return 0;
    }
    const row: ProgressRow | undefined = this.rows.get(id);
    if (row === undefined) {
      return 0;
    }
    if (row.ms < MIN_MS) {
      return 0;
    }
    if (durationMs > 0 && row.ms > durationMs - TAIL_MS) {
      return 0;
    }
    return row.ms;
  }

  /**
   * 只在**跨会话**时给续播位置（本次启动之前记下的才算）
   *
   * 为什么：同一会话里「切到别的歌再切回来」应该是从头播 —— 这是用户明确要的。
   * 进度记忆只为「退出 App 之后重新进来接着听」服务。
   *
   * @param sessionStartedAt 本次进程启动时间（PlaySession 初始化时记的）
   */
  positionForSession(id: string, durationMs: number, sessionStartedAt: number): number {
    if (id.length === 0) {
      return 0;
    }
    const row: ProgressRow | undefined = this.rows.get(id);
    if (row === undefined) {
      return 0;
    }
    // 本次会话内记下的：不续播，从头开始
    if (row.at >= sessionStartedAt) {
      return 0;
    }
    return this.positionFor(id, durationMs);
  }

  /** 记一次进度（暂停 / 切歌 / 退出时调用） */
  remember(id: string, ms: number, durationMs: number): void {
    if (id.length === 0 || ms < MIN_MS) {
      return;
    }
    if (durationMs > 0 && ms > durationMs - TAIL_MS) {
      // 已经听到尾巴：删掉记录，下次从头
      if (this.rows.delete(id)) {
        this.dirty = true;
        this.scheduleSave();
      }
      return;
    }
    this.rows.set(id, { id: id, ms: Math.floor(ms), at: Date.now() });
    this.evict();
    this.dirty = true;
    this.scheduleSave();
  }

  /** 清掉某首（比如用户手动从头播） */
  forget(id: string): void {
    if (this.rows.delete(id)) {
      this.dirty = true;
      this.scheduleSave();
    }
  }

  private evict(): void {
    if (this.rows.size <= MAX_ENTRIES) {
      return;
    }
    const list: ProgressRow[] = [];
    this.rows.forEach((row: ProgressRow) => {
      list.push(row);
    });
    list.sort((a: ProgressRow, b: ProgressRow) => a.at - b.at);
    const drop: number = this.rows.size - MAX_ENTRIES;
    for (let i = 0; i < drop; i++) {
      this.rows.delete(list[i].id);
    }
  }

  private load(): void {
    try {
      if (this.file.length === 0 || !fs.accessSync(this.file)) {
        return;
      }
      const text: string = fs.readTextSync(this.file) as string;
      const rows: ProgressRow[] = JSON.parse(text) as ProgressRow[];
      for (const row of rows) {
        if (row !== undefined && row.id !== undefined && row.ms > 0) {
          this.rows.set(row.id, row);
        }
      }
      hilog.info(DOMAIN, TAG, '恢复 %{public}d 首的播放进度', this.rows.size);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '读取失败（当作空表）');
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
      const list: ProgressRow[] = [];
      this.rows.forEach((row: ProgressRow) => {
        list.push(row);
      });
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(list));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '写入失败');
    }
  }
}

/** 共享单例 */
export function playProgress(): PlayProgress {
  return PlayProgress.getInstance();
}
