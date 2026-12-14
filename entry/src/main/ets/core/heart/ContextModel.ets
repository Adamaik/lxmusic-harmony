/**
 * 心动模式 · 情境 / 场景模型（纯函数，可宿主机单测）
 *
 * 最初画像规划里「按小时 / 星期 / 场景」的情境偏好一直没有落地：
 * 引擎只有一张全局口味向量，于是深夜适合听的歌和通勤路上适合听的歌被混在一起。
 *
 * 这里按 **小时槽（24）** 与 **星期槽（7）** 分别记账：
 *   - 每次反馈把曲目的内容特征（语种 / 风格 / 年代）写进当下的小时槽与星期槽，
 *     正向加权、跳过减权；
 *   - 打分时用「现在的小时 + 星期」去查候选的同一组特征，返回 -1~1 的情境分；
 *   - 数据是稀疏计数，按槽只保留绝对值最大的若干项，避免画像文件无界增长。
 *
 * 说明：平台曲目没有「场景」字段，这里用「时段 + 内容特征」作为情境代理；
 * 标签（情绪 / 场景）如果后续进入 HeartDoc，也能直接作为特征复用。
 * 本文件不 import 任何 @kit.*，也不碰文件系统。
 */

import { HeartDoc } from './HeartTypes';
import { docDimTags } from './KeywordDims';

const HOURS: number = 24;
/** 每个小时 / 星期槽最多保留多少特征（按绝对值） */
const MAX_KEYS_PER_SLOT: number = 32;
/** 归一化的平滑先验：反馈很少时不要给出满值 */
const SCORE_PRIOR: number = 1.5;
/** 小时 / 星期两部分的权重 */
const HOUR_WEIGHT: number = 0.6;
const DAY_WEIGHT: number = 0.4;

/** 落盘的一条情境计数 */
export interface ContextEntry {
  /** 槽下标：小时 0~23 或星期 0~6 */
  s: number;
  /** 特征键：`语种:xx` / `风格:xx` / `年代:xx` */
  k: string;
  v: number;
}

/** 画像快照里的情境部分（字段可缺省，老画像按空处理） */
export interface ContextSnapshot {
  hour?: ContextEntry[];
  day?: ContextEntry[];
}

/** 曲目 → 情境特征（只使用真实存在的字段，没有就不产出） */
export function contextFeaturesOfDoc(doc: HeartDoc): string[] {
  const genre: string = typeof doc.genre === 'string' ? doc.genre : '';
  const lang: string = typeof doc.lang === 'string' ? doc.lang : '';
  const year: string = typeof doc.year === 'string' ? doc.year : '';
  return docDimTags(genre, lang, year);
}

function clampUnit(value: number): number {
  if (value > 1) {
    return 1;
  }
  if (value < -1) {
    return -1;
  }
  return value;
}

/** 槽内加减一个特征，并在超出上限时按绝对值裁剪 */
function bumpSlot(map: Map<number, Map<string, number>>, slot: number, keys: string[],
  weight: number): void {
  let inner: Map<string, number> | undefined = map.get(slot);
  if (inner === undefined) {
    inner = new Map<string, number>();
    map.set(slot, inner);
  }
  for (const key of keys) {
    const old: number | undefined = inner.get(key);
    inner.set(key, (old === undefined ? 0 : old) + weight);
  }
  if (inner.size > MAX_KEYS_PER_SLOT) {
    const target: Map<string, number> = inner;
    const keysAll: string[] = [];
    target.forEach((_value: number, key: string) => {
      keysAll.push(key);
    });
    keysAll.sort((a: string, b: string): number => {
      const va: number | undefined = target.get(a);
      const vb: number | undefined = target.get(b);
      return Math.abs(vb ?? 0) - Math.abs(va ?? 0);
    });
    const trimmed: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < MAX_KEYS_PER_SLOT && i < keysAll.length; i++) {
      const key: string = keysAll[i];
      const value: number | undefined = target.get(key);
      if (value !== undefined) {
        trimmed.set(key, value);
      }
    }
    map.set(slot, trimmed);
  }
}

/** 某槽对一组特征的匹配分（-1~1） */
function scoreSlot(inner: Map<string, number> | undefined, features: string[]): number {
  if (inner === undefined || features.length === 0) {
    return 0;
  }
  let total: number = 0;
  inner.forEach((value: number) => {
    total += Math.abs(value);
  });
  if (total <= 0) {
    return 0;
  }
  let matched: number = 0;
  for (const feature of features) {
    const value: number | undefined = inner.get(feature);
    if (value !== undefined) {
      matched += value;
    }
  }
  if (matched === 0) {
    return 0;
  }
  return clampUnit(matched / (total + SCORE_PRIOR));
}

/** 情境偏好（按小时 + 星期） */
export class ContextModel {
  private hour: Map<number, Map<string, number>> = new Map<number, Map<string, number>>();
  private day: Map<number, Map<string, number>> = new Map<number, Map<string, number>>();

  /** 记一次反馈（weight 可负，代表跳过） */
  add(doc: HeartDoc, now: number, weight: number): void {
    if (!(weight !== 0) || !Number.isFinite(weight)) {
      return;
    }
    const features: string[] = contextFeaturesOfDoc(doc);
    if (features.length === 0) {
      return;
    }
    const date: Date = new Date(now);
    const hour: number = date.getHours();
    const day: number = date.getDay();
    if (hour < 0 || hour >= HOURS || day < 0 || day > 6) {
      return;
    }
    bumpSlot(this.hour, hour, features, weight);
    bumpSlot(this.day, day, features, weight);
  }

  /** 当前时刻对这首候选的情境加成（-1~1；没有数据时为 0） */
  score(doc: HeartDoc, now: number): number {
    const features: string[] = contextFeaturesOfDoc(doc);
    if (features.length === 0) {
      return 0;
    }
    const date: Date = new Date(now);
    const hour: number = date.getHours();
    const day: number = date.getDay();
    const h: number = scoreSlot(this.hour.get(hour), features);
    const d: number = scoreSlot(this.day.get(day), features);
    return HOUR_WEIGHT * h + DAY_WEIGHT * d;
  }

  /** 序列化（只保留非零项；最多 24 + 7 个槽 × 32 项） */
  snapshot(): ContextSnapshot {
    const out: ContextSnapshot = { hour: [], day: [] };
    const hours: ContextEntry[] = [];
    this.hour.forEach((inner: Map<string, number>, slot: number) => {
      inner.forEach((value: number, key: string) => {
        if (value !== 0) {
          hours.push({ s: slot, k: key, v: value });
        }
      });
    });
    const days: ContextEntry[] = [];
    this.day.forEach((inner: Map<string, number>, slot: number) => {
      inner.forEach((value: number, key: string) => {
        if (value !== 0) {
          days.push({ s: slot, k: key, v: value });
        }
      });
    });
    out.hour = hours;
    out.day = days;
    return out;
  }

  /** 从画像快照恢复（坏数据忽略，不抛） */
  restore(snap: ContextSnapshot | undefined): void {
    this.reset();
    if (snap === undefined || snap === null) {
      return;
    }
    const hours: ContextEntry[] | undefined = snap.hour;
    if (Array.isArray(hours)) {
      for (const entry of hours) {
        if (entry === null || entry === undefined) {
          continue;
        }
        if (typeof entry.s !== 'number' || typeof entry.k !== 'string' || typeof entry.v !== 'number') {
          continue;
        }
        if (entry.s < 0 || entry.s >= HOURS || entry.k.length === 0 || !Number.isFinite(entry.v)) {
          continue;
        }
        let inner: Map<string, number> | undefined = this.hour.get(entry.s);
        if (inner === undefined) {
          inner = new Map<string, number>();
          this.hour.set(entry.s, inner);
        }
        inner.set(entry.k, entry.v);
      }
    }
    const days: ContextEntry[] | undefined = snap.day;
    if (Array.isArray(days)) {
      for (const entry of days) {
        if (entry === null || entry === undefined) {
          continue;
        }
        if (typeof entry.s !== 'number' || typeof entry.k !== 'string' || typeof entry.v !== 'number') {
          continue;
        }
        if (entry.s < 0 || entry.s > 6 || entry.k.length === 0 || !Number.isFinite(entry.v)) {
          continue;
        }
        let inner: Map<string, number> | undefined = this.day.get(entry.s);
        if (inner === undefined) {
          inner = new Map<string, number>();
          this.day.set(entry.s, inner);
        }
        inner.set(entry.k, entry.v);
      }
    }
  }

  /** 清空 */
  reset(): void {
    this.hour = new Map<number, Map<string, number>>();
    this.day = new Map<number, Map<string, number>>();
  }

  /** 诊断：非零特征条数 */
  size(): number {
    let n: number = 0;
    this.hour.forEach((inner: Map<string, number>) => {
      inner.forEach((value: number) => {
        if (value !== 0) {
          n += 1;
        }
      });
    });
    this.day.forEach((inner: Map<string, number>) => {
      inner.forEach((value: number) => {
        if (value !== 0) {
          n += 1;
        }
      });
    });
    return n;
  }
}
