/**
 * 心动模式 · 近期兴趣模型（纯函数，可宿主机单测）
 *
 * 旧实现里「短期向量」只是最近 M 首按固定序位衰减（decay^(M-1-i)）：
 *   - 不知道每条记录发生在什么时候，十天前听的和十分钟前听的权重一样；
 *   - 不知道这一次是「收藏 / 听完 / 跳过」，只按顺序算；
 *   - 也没有置信度，记录很少时短期向量照样和长期兴趣平权。
 *
 * 这里给出完整口径：
 *   1. 每条流水都有时间戳与行为权重（收藏 / 重复 / 听完 / 播放 / 跳过，可正可负）；
 *   2. 权重按「距现在多久」做半衰期衰减，超过最大记忆窗口直接忽略；
 *   3. 正向有效权重不足时返回 fallback=true，让引擎退回长期兴趣，
 *      避免一两条短播放就把近期查询带偏。
 *
 * 本文件不 import 任何 @kit.*，也不碰文件系统。
 */

import {
  FB_COMPLETE,
  FB_LIKE,
  FB_PLAY,
  FB_REPEAT,
  FB_SKIP,
  HEART_COMPLETE_RATIO,
  HEART_DEFAULT_DURATION_MS,
  HEART_PLAY_MS
} from './HeartTypes';
import { l2normalize } from './HeartEncoder';

/** 近期兴趣的半衰期：3 天前的行为权重减半 */
export const RECENT_HALF_LIFE_MS: number = 3 * 24 * 60 * 60 * 1000;
/** 近期兴趣最多回看多久 */
export const RECENT_MAX_AGE_MS: number = 30 * 24 * 60 * 60 * 1000;
/**
 * 置信度回退阈值
 *
 * 置信度 = 正向有效权重 / (正向有效权重 + 先验权重)。
 * 单次收藏（有效权重约 1.0）≈ 0.40，能过线；一次半首播放（约 0.3）≈ 0.17，
 * 低于阈值就退回长期兴趣，不让噪声主导「最近在听」。
 */
export const RECENT_MIN_CONFIDENCE: number = 0.25;
/** 置信度先验：相当于「至少要攒到这么多有效权重才敢信」 */
export const RECENT_CONFIDENCE_PRIOR: number = 1.5;
/** 3 秒内点开就切走：只是误触，给一个很小的负权重 */
const ACCIDENT_MS: number = 3000;

/** 一条近期信号：时间戳 + 已带符号的行为权重 + 反馈分档（诊断用） */
export interface RecentSample {
  at: number;
  /** 正 = 喜欢/听完/播放，负 = 跳过 */
  weight: number;
  kind: number;
}

/** 与 ListenRecord 结构兼容的最小形状（ListenLog 不能反向依赖这里） */
export interface ListenBehaviorLike {
  startedAt: number;
  playedMs: number;
  durationMs: number;
  liked?: boolean;
  skipped?: boolean;
  feedbackKind?: number;
  behaviorFactor?: number;
}

/** 近期向量计算结果 */
export class RecentVectorResult {
  /** 归一化后的近期向量；置信度不足时为 null（fallback=true） */
  vec: Float32Array | null = null;
  confidence: number = 0;
  positiveWeight: number = 0;
  negativeWeight: number = 0;
  used: number = 0;
  fallback: boolean = true;
}

/**
 * 反馈 → 行为权重（可正可负）
 *
 * @param weight 调用方给的强度 0~1（完播率 / 种子系数后的结果），不会二次打折
 */
export function behaviorWeightOf(kind: number, weight: number): number {
  let w: number = weight;
  if (!(w > 0)) {
    return 0;
  }
  if (w > 1) {
    w = 1;
  }
  if (kind === FB_SKIP) {
    return -0.35 * w;
  }
  if (kind === FB_REPEAT) {
    return 1.2 * w;
  }
  if (kind === FB_LIKE) {
    return 1.0 * w;
  }
  if (kind === FB_COMPLETE) {
    return 0.85 * w;
  }
  if (kind === FB_PLAY) {
    return 0.45 * w;
  }
  return 0;
}

/** 置信度：正向有效权重 / (正向 + 先验)，0~1 */
export function recentConfidence(positiveWeight: number, prior: number = RECENT_CONFIDENCE_PRIOR): number {
  if (!(positiveWeight > 0)) {
    return 0;
  }
  const p: number = prior < 0 ? 0 : prior;
  return positiveWeight / (positiveWeight + p);
}

/**
 * 一条 ListenLog 流水 → 近期信号
 *
 * 旧流水没有 liked/skipped/feedbackKind 字段时，按 playedMs 与 durationMs
 * 回退到与 HeartFeedback.classifyListen 相同的分档口径，不编造字段。
 */
export function sampleOfListen(record: ListenBehaviorLike): RecentSample {
  const duration: number = record.durationMs > 0 ? record.durationMs : HEART_DEFAULT_DURATION_MS;
  const ratio: number = record.playedMs > 0 ? Math.min(1, record.playedMs / duration) : 0;
  let kind: number = -1;
  const hasKind: boolean = record.feedbackKind !== undefined && record.feedbackKind >= 0;
  if (hasKind) {
    kind = record.feedbackKind as number;
  } else if (record.liked === true) {
    kind = FB_LIKE;
  } else if (record.skipped === true || record.playedMs < HEART_PLAY_MS || ratio < 0.2) {
    kind = FB_SKIP;
  } else if (ratio >= HEART_COMPLETE_RATIO) {
    kind = FB_COMPLETE;
  } else {
    kind = FB_PLAY;
  }
  // 显式快照优先于推断结果
  if (record.skipped === true) {
    kind = FB_SKIP;
  } else if (record.liked === true && kind !== FB_SKIP) {
    if (kind !== FB_REPEAT && kind !== FB_COMPLETE) {
      kind = FB_LIKE;
    }
  }
  let strength: number = 1;
  if (kind === FB_SKIP) {
    // 误触（3 秒内）只给很小的负权重；正常短播按听完比例在 0.6~1 之间
    strength = record.playedMs < ACCIDENT_MS ? 0.15 : Math.min(1, 0.6 + ratio);
  } else if (kind === FB_PLAY) {
    strength = Math.max(0.3, ratio);
  }
  const factor: number = record.behaviorFactor !== undefined && record.behaviorFactor > 0
    ? Math.min(1, record.behaviorFactor) : 1;
  return {
    at: record.startedAt,
    weight: behaviorWeightOf(kind, strength) * factor,
    kind: kind,
  };
}

/** 单次会话反馈 → 近期信号（引擎 observe 时直接用） */
export function sampleOfFeedback(kind: number, weight: number, at: number): RecentSample {
  return { at: at, weight: behaviorWeightOf(kind, weight), kind: kind };
}

/**
 * 按「时间戳 + 行为权重」合成近期向量
 *
 * @param vectors 与 samples 一一对应的历史向量（旧 → 新）
 * @param samples 每条向量的时间与行为权重
 * @param now 当前时间
 * @param halfLifeMs 半衰期
 * @param minConfidence 置信度回退阈值
 * @param maxAgeMs 最大回看窗口
 */
export function weightedRecentVector(vectors: Float32Array[], samples: RecentSample[], dim: number,
  now: number, halfLifeMs: number = RECENT_HALF_LIFE_MS,
  minConfidence: number = RECENT_MIN_CONFIDENCE, maxAgeMs: number = RECENT_MAX_AGE_MS): RecentVectorResult {
  const result: RecentVectorResult = new RecentVectorResult();
  const sum: Float32Array = new Float32Array(dim);
  const count: number = Math.min(vectors.length, samples.length);
  const halfLife: number = halfLifeMs > 0 ? halfLifeMs : RECENT_HALF_LIFE_MS;
  for (let i = 0; i < count; i++) {
    const sample: RecentSample = samples[i];
    if (sample.at <= 0) {
      continue;
    }
    let age: number = now - sample.at;
    if (age < 0) {
      age = 0;
    }
    if (age > maxAgeMs) {
      continue;
    }
    const decay: number = Math.pow(0.5, age / halfLife);
    const effective: number = sample.weight * decay;
    if (effective === 0) {
      continue;
    }
    result.used += 1;
    if (effective > 0) {
      result.positiveWeight += effective;
    } else {
      result.negativeWeight += -effective;
    }
    const vec: Float32Array = vectors[i];
    for (let d = 0; d < dim && d < vec.length; d++) {
      sum[d] += vec[d] * effective;
    }
  }
  result.confidence = recentConfidence(result.positiveWeight);
  if (result.positiveWeight <= 0 || result.confidence < minConfidence) {
    result.fallback = true;
    result.vec = null;
    return result;
  }
  const norm: Float32Array = l2normalize(sum);
  let zero: boolean = true;
  for (let d = 0; d < dim; d++) {
    if (norm[d] !== 0) {
      zero = false;
      break;
    }
  }
  if (zero) {
    result.fallback = true;
    result.vec = null;
    return result;
  }
  result.vec = norm;
  result.fallback = false;
  return result;
}
