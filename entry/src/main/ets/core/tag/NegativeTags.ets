/**
 * 负向偏好（显式「不感兴趣」的标签沉淀）
 *
 * 只从用户明确点过「不感兴趣」的歌里学；不做全量 skip 推断，避免误伤。
 * 存储为「维度:值」的计数，由 TagService 在打分时按维度扣分。
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { readTextOrEmpty, writeTextAtomic } from '../heart/HeartFile';
import { normalizeTag } from '../heart/KeywordDims';

const DOMAIN: number = 0x0001;
const TAG: string = 'NegativeTags';
const FILE_NAME: string = 'negative_tags.json';
const VERSION: number = 1;
const MAX_TAGS: number = 120;
const MAX_COUNT: number = 20;
/** 自动来源的负向标签至少累计多少次才生效（避免单次误切就扣分） */
const AUTO_MIN_COUNT: number = 3;
/** 负向偏好的半衰期：每周减半；周 / 月重估时调用 reevaluate */
const NEGATIVE_HALF_LIFE_MS: number = 7 * 24 * 60 * 60 * 1000;
const REEVALUATE_MIN_INTERVAL_MS: number = 12 * 60 * 60 * 1000;
const NEGATIVE_DIMS: string[] = ['语种', '年代', '风格', '情绪', '速度', '场景'];

interface NegativeData {
  version?: number;
  counts?: Record<string, number>;
  /** 自动推导（跳过 / 内容字段）的负向计数，单独存放、阈值更高 */
  autoCounts?: Record<string, number>;
  /** 上次周/月重估的时间 */
  lastDecayAt?: number;
}

export class NegativeTags {
  private static instance: NegativeTags | null = null;

  static getInstance(): NegativeTags {
    if (NegativeTags.instance === null) {
      NegativeTags.instance = new NegativeTags();
    }
    return NegativeTags.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private counts: Record<string, number> = {};
  private auto: Record<string, number> = {};
  private lastDecayAt: number = 0;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    const raw: string = readTextOrEmpty(this.file);
    if (raw.length === 0) {
      return;
    }
    try {
      const data: NegativeData = JSON.parse(raw) as NegativeData;
      if (data.counts !== undefined) {
        this.counts = data.counts;
      }
      if (data.autoCounts !== undefined) {
        this.auto = data.autoCounts;
      }
      if (typeof data.lastDecayAt === 'number' && data.lastDecayAt > 0) {
        this.lastDecayAt = data.lastDecayAt;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'parse failed: %{public}s', String(e));
    }
  }

  private save(): void {
    if (this.file.length === 0) {
      return;
    }
    const data: NegativeData = {
      version: VERSION,
      counts: this.counts,
      autoCounts: this.auto,
      lastDecayAt: this.lastDecayAt,
    };
    if (!writeTextAtomic(this.file, JSON.stringify(data))) {
      hilog.warn(DOMAIN, TAG, 'save failed');
    }
  }

  /** 把一首被明确「不感兴趣」的歌的标签累加进负向偏好 */
  addTags(tags: string[]): void {
    let changed: boolean = false;
    for (const raw of tags) {
      const tag: string = normalizeTag(raw);
      const colon: number = tag.indexOf(':');
      if (colon <= 0) {
        continue;
      }
      const dim: string = tag.substring(0, colon);
      if (!NEGATIVE_DIMS.includes(dim)) {
        continue;
      }
      const old: number = this.counts[tag] ?? 0;
      if (old >= MAX_COUNT) {
        continue;
      }
      this.counts[tag] = old + 1;
      changed = true;
    }
    if (changed) {
      this.trim();
      this.save();
    }
  }

  /**
   * 自动来源：被跳过的歌里推导出的负向维度（语种 / 年代 / 风格 / 情绪 / 速度 / 场景）
   *
   * 与显式「不感兴趣」分开计数：自动来源要累计到 AUTO_MIN_COUNT 才进入推理，
   * 单次短播 / 误切不会立刻改变推荐；权重也更低（见 HeartRadio 的扣分调用）。
   */
  addAutoTags(tags: string[], weight: number = 1): void {
    let changed: boolean = false;
    let w: number = weight;
    if (!(w > 0)) {
      return;
    }
    if (w > 1) {
      w = 1;
    }
    for (const raw of tags) {
      const tag: string = normalizeTag(raw);
      const colon: number = tag.indexOf(':');
      if (colon <= 0) {
        continue;
      }
      const dim: string = tag.substring(0, colon);
      if (!NEGATIVE_DIMS.includes(dim)) {
        continue;
      }
      const old: number = this.auto[tag] ?? 0;
      if (old >= MAX_COUNT) {
        continue;
      }
      this.auto[tag] = Math.min(MAX_COUNT, old + w);
      changed = true;
    }
    if (changed) {
      this.trimAuto();
      this.save();
    }
  }

  private trimAuto(): void {
    const keys: string[] = Object.keys(this.auto);
    if (keys.length <= MAX_TAGS) {
      return;
    }
    keys.sort((a: string, b: string): number => this.auto[b] - this.auto[a]);
    const kept: Record<string, number> = {};
    for (let i = 0; i < MAX_TAGS; i++) {
      kept[keys[i]] = this.auto[keys[i]];
    }
    this.auto = kept;
  }

  /**
   * 周 / 月负向重估：计数按 7 天半衰期衰减，低于阈值的自动清掉
   *
   * 被跳过一次的歌不该被记恨一年；时间让负向偏好褪色，显式「不感兴趣」
   * 也会慢慢淡化，但比自动来源保留得更久（自动来源还叠加了 AUTO_MIN_COUNT 门槛）。
   */
  reevaluate(now: number): boolean {
    if (!(now > 0)) {
      return false;
    }
    if (this.lastDecayAt <= 0) {
      this.lastDecayAt = now;
      return true;
    }
    const elapsed: number = now - this.lastDecayAt;
    if (elapsed < REEVALUATE_MIN_INTERVAL_MS) {
      return false;
    }
    const factor: number = Math.pow(0.5, elapsed / NEGATIVE_HALF_LIFE_MS);
    let changed: boolean = false;
    const decay = (source: Record<string, number>): Record<string, number> => {
      const out: Record<string, number> = {};
      const keys: string[] = Object.keys(source);
      for (const key of keys) {
        const next: number = source[key] * factor;
        if (next >= 0.25) {
          out[key] = next;
        } else {
          changed = true;
        }
      }
      return out;
    };
    this.counts = decay(this.counts);
    this.auto = decay(this.auto);
    this.lastDecayAt = now;
    if (changed) {
      this.save();
    }
    return true;
  }

  private trim(): void {
    const keys: string[] = Object.keys(this.counts);
    if (keys.length <= MAX_TAGS) {
      return;
    }
    keys.sort((a: string, b: string): number => this.counts[b] - this.counts[a]);
    const kept: Record<string, number> = {};
    for (let i = 0; i < MAX_TAGS; i++) {
      kept[keys[i]] = this.counts[keys[i]];
    }
    this.counts = kept;
  }

  /** 显式「不感兴趣」沉淀的标签 */
  explicitList(): string[] {
    const keys: string[] = Object.keys(this.counts);
    keys.sort((a: string, b: string): number => this.counts[b] - this.counts[a]);
    return keys;
  }

  /** 自动来源里已达到生效门槛的标签 */
  autoList(minCount: number = AUTO_MIN_COUNT): string[] {
    const keys: string[] = Object.keys(this.auto);
    const out: string[] = [];
    for (const key of keys) {
      if (this.auto[key] >= minCount) {
        out.push(key);
      }
    }
    out.sort((a: string, b: string): number => this.auto[b] - this.auto[a]);
    return out;
  }

  /** 合并后的生效负向标签（显式 + 自动达标项；去重） */
  list(): string[] {
    const out: string[] = this.explicitList();
    for (const tag of this.autoList()) {
      if (!out.includes(tag)) {
        out.push(tag);
      }
    }
    return out;
  }

  /** 诊断：显式 / 自动达标 / 自动原始条数 */
  countsSummary(): string {
    return 'explicit=' + Object.keys(this.counts).length
      + ' auto=' + this.autoList().length + '/' + Object.keys(this.auto).length;
  }

  clear(): void {
    this.counts = {};
    this.auto = {};
    this.lastDecayAt = 0;
    this.save();
  }
}
