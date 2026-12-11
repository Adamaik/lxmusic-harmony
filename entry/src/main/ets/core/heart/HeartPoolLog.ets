/**
 * 心动模式 · 候选池变动日志
 *
 * 目的：候选池每次「重建 / 换池 / 卸载」都写一条记录，回答重复性问题：
 *   这次池子多大？比上次多了几首、少了几首、重合多少？指纹是不是与上次完全相同？
 *
 * 为什么单独一个文件：`heart_cache.ndjson` 只存「当前这一版池子」，被覆盖后上一版就没了；
 * 想把几天的重建串起来看，必须有追加式的历史。诊断日志（DiagnosticLog）是按事件轮转的，
 * 也不适合放几百条池子记录。
 *
 * 文件：filesDir/heart_pool_log.ndjson，一行一条 JSON。
 *   - 只保留最近 240 条 / 320KB（超出裁掉最老的），重跑几天也不会无限涨；
 *   - 走 HeartFile 的原子写（tmp → fsync → rename），强杀不会留下半行坏文件；
 *   - 记录都是计数与指纹，不含画像向量、关键词原文、Cookie。
 *
 * 指纹：把本池的身份键排序后做 FNV-1a。两次重建指纹相同 = 池子完全相同（顺序不同也算相同）。
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { SongItem } from '../player/PlaySession';
import { songKeyOfItem } from './HeartIdentity';
import { readTextOrEmpty, writeTextAtomic } from './HeartFile';

const DOMAIN: number = 0x0001;
const TAG: string = 'HeartPoolLog';
const FILE_NAME: string = 'heart_pool_log.ndjson';
/** 结构变了就 +1；读到不认识的版本按「跳过这条」处理 */
const LOG_VERSION: number = 1;
/** 最多留多少条 */
const MAX_RECORDS: number = 240;
/** 文件最大字节数（到顶后按条数裁一半） */
const MAX_BYTES: number = 320 * 1024;
/** 头部/新增示例各留几首 */
const SAMPLE_COUNT: number = 12;

export interface PoolLogInput {
  /** 触发原因：heart / classic / seed / unload / heart-empty … */
  trigger: string;
  source: string;
  /** 这次装进池子的歌 */
  items: SongItem[];
  /** 换池前的池子（用来算 kept/added/removed） */
  prev: SongItem[];
  /** 身份键 → 召回渠道（来自 HeartPoolResult.origins；缓存恢复时可能为空） */
  origins?: Map<string, string>;
  /** 额外口径，形如 ['exclude=400', 'interest=212'] */
  extras?: string[];
}

export interface PoolLogRecord {
  v: number;
  at: number;
  trigger: string;
  source: string;
  size: number;
  prevSize: number;
  kept: number;
  added: number;
  removed: number;
  /** kept / prevSize（上次的歌还在的比例；prevSize=0 时记 0） */
  overlap: number;
  /** kept / (size + prevSize - kept) */
  jaccard: number;
  /** 本池身份键集合的 32 位指纹（8 位 hex） */
  fp: string;
  /** 各召回渠道首数，形如 board=216|splaylist=986 */
  channels: string;
  /** 池内前 12 首，便于肉眼对版 */
  head: string[];
  /** 相对上一池新增的前 12 首 */
  newSample: string[];
  extras: string;
}

function fnv1a(text: string): number {
  let h: number = 2166136261;
  for (let i = 0; i < text.length; i++) {
    h = Math.imul(h ^ text.charCodeAt(i), 16777619);
  }
  return h >>> 0;
}

function hex8(value: number): string {
  let out: string = value.toString(16);
  while (out.length < 8) {
    out = '0' + out;
  }
  return out;
}

function labelOf(item: SongItem): string {
  return `${item.name} - ${item.singer}`;
}

/** 解析一行；坏行/版本不对返回 null */
function parseLine(line: string): PoolLogRecord | null {
  const text: string = line.trim();
  if (text.length === 0) {
    return null;
  }
  try {
    const record: PoolLogRecord = JSON.parse(text) as PoolLogRecord;
    if (record === null || record.v !== LOG_VERSION) {
      return null;
    }
    return record;
  } catch (e) {
    return null;
  }
}

export class HeartPoolLog {
  private static instance: HeartPoolLog | null = null;

  static getInstance(): HeartPoolLog {
    if (HeartPoolLog.instance === null) {
      HeartPoolLog.instance = new HeartPoolLog();
    }
    return HeartPoolLog.instance;
  }

  private file: string = '';

  /** EntryAbility.onCreate 里调一次（要 filesDir） */
  init(context: common.Context): void {
    this.file = `${context.filesDir}/${FILE_NAME}`;
  }

  get ready(): boolean {
    return this.file.length > 0;
  }

  /**
   * 记一条池子变动
   *
   * 同步写：一次重建就是一次（不是每首歌一次），200KB 左右的整文件重写只在
   * 建池结束时发生一次，不会像候选池落盘那样分片占住主线程。
   *
   * @returns 写入的记录（未 init 时返回 null，不影响业务）
   */
  record(input: PoolLogInput): PoolLogRecord | null {
    if (this.file.length === 0) {
      return null;
    }
    const size: number = input.items.length;
    const prevSize: number = input.prev.length;
    const keys: string[] = [];
    const keySet: Set<string> = new Set<string>();
    for (let i = 0; i < input.items.length; i++) {
      const key: string = songKeyOfItem(input.items[i]);
      keys.push(key);
      keySet.add(key);
    }
    const prevKeys: Set<string> = new Set<string>();
    for (let i = 0; i < input.prev.length; i++) {
      prevKeys.add(songKeyOfItem(input.prev[i]));
    }
    let kept: number = 0;
    for (const key of keySet) {
      if (prevKeys.has(key)) {
        kept += 1;
      }
    }
    const union: number = size + prevSize - kept;
    const overlap: number = prevSize > 0 ? kept / prevSize : 0;
    const jaccard: number = union > 0 ? kept / union : 0;

    const sorted: string[] = keys.slice();
    sorted.sort((a: string, b: string): number => a < b ? -1 : (a > b ? 1 : 0));

    const channels: Map<string, number> = new Map<string, number>();
    if (input.origins !== undefined) {
      input.origins.forEach((channel: string) => {
        const name: string = channel.length > 0 ? channel : 'unknown';
        const cur: number | undefined = channels.get(name);
        channels.set(name, (cur === undefined ? 0 : cur) + 1);
      });
    }
    const channelParts: string[] = [];
    channels.forEach((count: number, name: string) => {
      channelParts.push(`${name}=${count}`);
    });
    channelParts.sort((a: string, b: string): number => {
      const ca: number = Number(a.substring(a.lastIndexOf('=') + 1));
      const cb: number = Number(b.substring(b.lastIndexOf('=') + 1));
      return cb - ca;
    });

    const head: string[] = [];
    const newSample: string[] = [];
    for (let i = 0; i < input.items.length; i++) {
      if (head.length < SAMPLE_COUNT) {
        head.push(labelOf(input.items[i]));
      }
      if (newSample.length < SAMPLE_COUNT && !prevKeys.has(songKeyOfItem(input.items[i]))) {
        newSample.push(labelOf(input.items[i]));
      }
      if (head.length >= SAMPLE_COUNT && newSample.length >= SAMPLE_COUNT) {
        break;
      }
    }

    const extras: string[] = input.extras !== undefined ? input.extras : [];
    const record: PoolLogRecord = {
      v: LOG_VERSION,
      at: Date.now(),
      trigger: input.trigger,
      source: input.source,
      size: size,
      prevSize: prevSize,
      kept: kept,
      added: size - kept,
      removed: prevSize - kept,
      overlap: overlap,
      jaccard: jaccard,
      fp: hex8(fnv1a(sorted.join('\n'))),
      channels: channelParts.join('|'),
      head: head,
      newSample: newSample,
      extras: extras.join(';'),
    };

    this.append(record);
    hilog.info(DOMAIN, TAG,
      '池变动 %{public}s：%{public}d 首（上次 %{public}d，保留 %{public}d / 新增 %{public}d / 移除 %{public}d，'
        + '重合 %{public}s）fp=%{public}s',
      record.trigger, record.size, record.prevSize, record.kept, record.added, record.removed,
      record.overlap.toFixed(3), record.fp);
    return record;
  }

  /** 追加一行；超过上限裁掉最老的 */
  private append(record: PoolLogRecord): void {
    const text: string = readTextOrEmpty(this.file);
    const lines: string[] = [];
    for (const line of text.split('\n')) {
      if (line.trim().length > 0) {
        lines.push(line);
      }
    }
    lines.push(JSON.stringify(record));
    let start: number = 0;
    if (lines.length > MAX_RECORDS) {
      start = lines.length - MAX_RECORDS;
    }
    let out: string = lines.slice(start).join('\n') + '\n';
    if (out.length > MAX_BYTES) {
      // 太大：只留后一半，别让一次裁剪把刚写的这条也丢掉
      const keep: number = Math.max(1, Math.floor((lines.length - start) / 2));
      out = lines.slice(lines.length - keep).join('\n') + '\n';
    }
    if (!writeTextAtomic(this.file, out)) {
      hilog.warn(DOMAIN, TAG, '池日志写入失败（不影响建池）');
    }
  }

  /** 读最近 N 条（新→旧） */
  recent(count: number): PoolLogRecord[] {
    const out: PoolLogRecord[] = [];
    if (this.file.length === 0 || count <= 0) {
      return out;
    }
    const lines: string[] = readTextOrEmpty(this.file).split('\n');
    for (let i = lines.length - 1; i >= 0 && out.length < count; i--) {
      const record: PoolLogRecord | null = parseLine(lines[i]);
      if (record !== null) {
        out.push(record);
      }
    }
    return out;
  }

  /** 记录条数（界面/诊断用） */
  count(): number {
    if (this.file.length === 0) {
      return 0;
    }
    let n: number = 0;
    for (const line of readTextOrEmpty(this.file).split('\n')) {
      if (parseLine(line) !== null) {
        n += 1;
      }
    }
    return n;
  }

  /**
   * 一行摘要（HeartDiag 用）
   *
   * 例：`poollog n=12 last heart 1402←1350 kept=1180 new=222 overlap=0.87 fp=1a2b3c4d`
   */
  summary(): string {
    const recent: PoolLogRecord[] = this.recent(1);
    if (recent.length === 0) {
      return 'n=0';
    }
    const r: PoolLogRecord = recent[0];
    return `n=${this.count()} last ${r.trigger} ${r.size}←${r.prevSize}`
      + ` kept=${r.kept} new=${r.added} overlap=${r.overlap.toFixed(3)} fp=${r.fp}`;
  }

  /** 整份导出（排查/同步用，不含敏感信息） */
  exportText(): string {
    return readTextOrEmpty(this.file);
  }

  /** 清空（设置里「清空池日志」用） */
  clear(): void {
    if (this.file.length === 0) {
      return;
    }
    writeTextAtomic(this.file, '');
    hilog.info(DOMAIN, TAG, '池日志已清空');
  }
}
