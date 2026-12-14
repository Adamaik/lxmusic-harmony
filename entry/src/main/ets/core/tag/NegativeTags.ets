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
const NEGATIVE_DIMS: string[] = ['语种', '年代', '风格', '情绪', '速度', '场景'];

interface NegativeData {
  version?: number;
  counts?: Record<string, number>;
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
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'parse failed: %{public}s', String(e));
    }
  }

  private save(): void {
    if (this.file.length === 0) {
      return;
    }
    const data: NegativeData = { version: VERSION, counts: this.counts };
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

  list(): string[] {
    const keys: string[] = Object.keys(this.counts);
    keys.sort((a: string, b: string): number => this.counts[b] - this.counts[a]);
    return keys;
  }

  clear(): void {
    this.counts = {};
    this.save();
  }
}
