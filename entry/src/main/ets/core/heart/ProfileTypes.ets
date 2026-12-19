/**
 * 心动模式 · 画像的数据形状与纯策略
 *
 * 这个文件**不 import 任何 @kit.\***，可以被 `entry/src/test` 的宿主单测直接跑；
 * 画像的落盘（ProfileStore）与编排（ProfileService）在另外两个文件里。
 *
 * 边界（与 docs/心动模式与画像-重构方案 一致）：
 *   - 画像 = 状态：口味向量 / 亲和 / 黑名单 / 曝光 / 关键词 / 自述 / 统计；
 *   - 引擎只拿 {@link ProfileView} 只读视图，永远不持有可写画像；
 *   - 写画像只有一个入口：ProfileService。
 */

import { HeartDoc } from './HeartTypes';
import { HeartProfileSnapshot } from './HeartProfile';

/**
 * 引擎可见的画像视图（只读）
 *
 * 只暴露打分真正要用的四个查询：没有「设置口味」「加亲和」这类写方法，
 * 编译期就堵住「引擎顺手改画像」这条路。
 */
export interface ProfileView {
  /** 有效口味向量（EMA 混锚点后归一化）；画像为空时 null */
  effectiveTaste(): Float32Array | null;
  /** 艺人 / 专辑亲和加成，0~1 */
  affinityBonus(doc: HeartDoc): number;
  /** 是否已拉黑（跳过次数达到阈值也算） */
  isBlacklisted(id: string): boolean;
  /** UCB 探索补偿，0~1 */
  ucbBonus(id: string): number;
}

/** 空画像视图：单测 / 引擎在画像服务就绪前使用，所有信号按 0 处理 */export class EmptyProfileView implements ProfileView {
  effectiveTaste(): Float32Array | null {
    return null;
  }

  affinityBonus(doc: HeartDoc): number {
    return 0;
  }

  isBlacklisted(id: string): boolean {
    return false;
  }

  ucbBonus(id: string): number {
    return 0;
  }
}

/**
 * 引擎 → 画像的唯一通道
 *
 * 引擎内部只维护会话状态（历史向量 / 最近听过 / 曝光前的候选缓存）；凡是要改画像的
 * 动作都从这里出去，由 FeedbackService 决定「乘不乘源系数」，再交给 ProfileService 落账。
 * 单测里不挂 sink 就是纯会话模式，不会碰文件系统。
 */
export interface ProfileSink {
  /** 种子锚点（引擎编码后的向量，保证与打分同一套 IDF） */
  onSeeds(vecs: Float32Array[]): void;
  /** 一条播放/跳过/收藏反馈；weight 是「已按完播率折算」的强度，源系数由 sink 决定 */
  onFeedback(doc: HeartDoc, vec: Float32Array | null, kind: number, weight: number): void;
  /** 外部灌入（导入歌单 / 收藏） */
  onAbsorb(doc: HeartDoc, vec: Float32Array | null, weight: number): void;
  /** 曝光 +1 */
  onExposure(id: string): void;
  /** 取消喜欢 */
  onUnlike(doc: HeartDoc): void;
}

/** 关键词来源：用户导入 / 手改 */
export const KEYWORD_USER: string = 'user';
/** 关键词来源：云端（或端侧模型）生成 */
export const KEYWORD_CLOUD: string = 'cloud';

/** 每个建池关键词的元数据（单词、维度、来源、建议权重） */
export interface KeywordMetaItem {
  word?: string;
  dimension?: string;
  source?: string;
  weight?: number;
}

/**
 * 画像里的关键词状态
 *
 * 三套来源互相覆盖是旧实现的坑：`settings.importedKeywords` 一个数组同时装
 * 「导入歌单分析出来的词」「云端自动重算的词」「用户手改的词」，谁后写谁赢。
 * 现在按来源分开存，合并规则是纯函数 {@link resolveKeywords}，单测可验证。
 */
export class HeartKeywordState {
  /** 用户导入 / 手改的词（A/B/C 策略作用在它身上） */
  user: string[] = [];
  /** 用户最后一次建立/手改的时间（A 的有效期从这里算） */
  userAt: number = 0;
  /** 云端 / 端侧模型生成的词 */
  cloud: string[] = [];
  /** 云端 / 端侧模型生成的受控维度（按维度分组的词；用于追溯与后续按维度控制） */
  cloudDims: Record<string, string[]> = {};
  /** 云端 / 端侧模型生成的逐词元数据（维度/来源/建议权重） */
  cloudItems: KeywordMetaItem[] = [];
  /** 云端词生成时间（超过 TTL 视为过期） */
  cloudAt: number = 0;
  /** 生成这批 cloud 时的长期播放数、描述与协议版本：用于触发式重算 */
  cloudProfilePlays: number = 0;
  cloudProfileDesc: string = '';
  cloudProfileVersion: string = '';
}

/** 画像自带的统计：以前散在推荐设置里，跟着设置同步会与画像错位 */
export class ProfileStats {
  /** 建立画像后又被建池用过几次（B 的淡出按它算） */
  buildsUsed: number = 0;
  /** 建立画像后又听了多少首（C 的自动重算按它算） */
  plays: number = 0;
  /** 上次自动重算时间（限制「每天最多一次」） */
  lastAutoRefreshAt: number = 0;
  /** 最近一次关键词被整批替换的时间与旧词（给界面「换了哪些词」记录用） */
  lastReplaceAt: number = 0;
  lastReplacedWords: string[] = [];
}

/** 关键词策略（设置侧只留这些开关，词本身在画像里） */
export class KeywordPolicy {
  /** 一次最多给几个词 */
  max: number = 8;
  /** A：导入词有有效期 */
  expireEnabled: boolean = false;
  expireDays: number = 14;
  /** B：导入词按建池次数渐进淡出 */
  decayEnabled: boolean = true;
  decayBuilds: number = 8;
  /** 云端词的有效期（毫秒）：过期就不再用，避免拿半年前的画像词搜歌 */
  cloudTtlMs: number = 6 * 60 * 60 * 1000;
}

/** 关键词解析结果（带原因，日志直接打） */
export class KeywordResolution {
  words: string[] = [];
  /** 实际保留的用户词个数 */
  userKept: number = 0;
  /** 实际保留的云端词个数 */
  cloudKept: number = 0;
  /** 实际补进来的现算词个数 */
  computedKept: number = 0;
  /** 用户词被丢掉的原因：'' / 'expired' / 'decayed' */
  dropped: string = '';
}

/**
 * 合并三类关键词（纯函数）
 *
 * 顺序：用户词（受 A 有效期 + B 淡出约束）→ 云端词（未过 TTL）→ 现算词（画像现算/标签）。
 * 去重、截断到 max，并给出每一类实际保留的个数，便于日志回答「这次为什么只用了 2 个导入词」。
 *
 * @param state 画像里的关键词状态
 * @param used 用户词已经被用过几次（B 的分子）
 * @param policy 策略
 * @param computed 现算词（艺人口味 + 标签）
 * @param now 当前时间（毫秒）
 */
export function resolveKeywords(state: HeartKeywordState, used: number, policy: KeywordPolicy,
  computed: string[], now: number): KeywordResolution {
  const out: KeywordResolution = new KeywordResolution();
  const seen: Set<string> = new Set<string>();
  const push = (word: string): boolean => {
    const w: string = word.trim();
    if (w.length === 0 || seen.has(w)) {
      return false;
    }
    seen.add(w);
    out.words.push(w);
    return true;
  };
  // ---- 1. 用户词：A 有效期 → B 淡出 ----
  let userWords: string[] = state.user.slice();
  if (userWords.length > 0) {
    let expired: boolean = false;
    if (policy.expireEnabled && state.userAt > 0) {
      expired = now - state.userAt > policy.expireDays * 86400000;
    }
    if (expired) {
      userWords = [];
      out.dropped = 'expired';
    } else {
      let weight: number = 1;
      if (policy.decayEnabled && policy.decayBuilds > 0) {
        weight = Math.max(0, 1 - used / policy.decayBuilds);
      }
      const keep: number = Math.round(policy.max * weight);
      if (keep <= 0) {
        userWords = [];
        out.dropped = 'decayed';
      } else {
        userWords = userWords.slice(0, keep);
      }
    }
  }
  for (const word of userWords) {
    if (out.words.length >= policy.max) {
      break;
    }
    if (push(word)) {
      out.userKept += 1;
    }
  }
  // ---- 2. 云端词：TTL 内才用 ----
  if (out.words.length < policy.max && state.cloud.length > 0) {
    const fresh: boolean = state.cloudAt > 0 && now - state.cloudAt <= policy.cloudTtlMs;
    if (fresh) {
      for (const word of state.cloud) {
        if (out.words.length >= policy.max) {
          break;
        }
        if (push(word)) {
          out.cloudKept += 1;
        }
      }
    }
  }
  // ---- 3. 现算词补位 ----
  for (const word of computed) {
    if (out.words.length >= policy.max) {
      break;
    }
    if (push(word)) {
      out.computedKept += 1;
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// 落盘形状（纯数据 + 纯解析）：放在这里而不是 ProfileStore，是为了让宿主机单测
// 不需要任何 @kit 桩就能覆盖「老文件迁移」这件最容易静默出错的事。
// ---------------------------------------------------------------------------

/** 画像文件的 schema 版本：2 = 画像 + 关键词 + 自述 + 统计；1 = 只有一个口味快照 */
export const PROFILE_SCHEMA: number = 2;

/** 关键词落盘形状 */
export interface KeywordFile {
  user?: string[];
  userAt?: number;
  cloud?: string[];
  cloudDims?: Record<string, string[]>;
  cloudItems?: KeywordMetaItem[];
  cloudAt?: number;
  cloudProfilePlays?: number;
  cloudProfileDesc?: string;
  cloudProfileVersion?: string;
}

/** 统计落盘形状 */
export interface StatsFile {
  buildsUsed?: number;
  plays?: number;
  lastAutoRefreshAt?: number;
  lastReplaceAt?: number;
  lastReplacedWords?: string[];
}

/** heart_profile.json 的完整内容 */
export interface ProfileStoreData {
  schema?: number;
  savedAt?: number;
  /** 口味向量 / 亲和 / 黑名单 / 曝光（HeartProfile.snapshot()） */
  profile?: HeartProfileSnapshot;
  keywords?: KeywordFile;
  /** 用户手写的画像自述（旧版存在推荐设置里） */
  desc?: string;
  stats?: StatsFile;
}

/** 状态 → 落盘对象（时间戳由 Store 写，这里只做结构与默认值） */
export function buildProfileData(snapshot: HeartProfileSnapshot, keywords: HeartKeywordState,
  desc: string, stats: ProfileStats, savedAt: number): ProfileStoreData {
  const dims: Record<string, string[]> = {};
  for (const key of Object.keys(keywords.cloudDims)) {
    dims[key] = keywords.cloudDims[key].slice();
  }
  const kw: KeywordFile = {
    user: keywords.user.slice(),
    userAt: keywords.userAt,
    cloud: keywords.cloud.slice(),
    cloudDims: dims,
    cloudItems: keywords.cloudItems.slice(),
    cloudAt: keywords.cloudAt,
    cloudProfilePlays: keywords.cloudProfilePlays,
    cloudProfileDesc: keywords.cloudProfileDesc,
    cloudProfileVersion: keywords.cloudProfileVersion,
  };
  const st: StatsFile = {
    buildsUsed: stats.buildsUsed,
    plays: stats.plays,
    lastAutoRefreshAt: stats.lastAutoRefreshAt,
    lastReplaceAt: stats.lastReplaceAt,
    lastReplacedWords: stats.lastReplacedWords.slice(),
  };
  const data: ProfileStoreData = {
    schema: PROFILE_SCHEMA,
    savedAt: savedAt,
    profile: snapshot,
    keywords: kw,
    desc: desc,
    stats: st,
  };
  return data;
}

/**
 * 解析画像文件，兼容两种历史格式
 *
 *   v1（旧）：整个文件就是一个 HeartProfileSnapshot（有 `dim` / `taste`，没有 `schema`）
 *   v2（新）：{ schema: 2, profile: {...}, keywords: {...}, desc, stats }
 *
 * 解析失败（空串 / 坏 JSON / 既不像 v1 也不像 v2）返回 null —— 调用方按「没有画像」
 * 处理并重建，绝不让一份坏文件把启动卡死。
 */
export function parseProfileData(text: string): ProfileStoreData | null {
  if (text.length === 0) {
    return null;
  }
  let raw: ProfileStoreData;
  try {
    raw = JSON.parse(text) as ProfileStoreData;
  } catch (e) {
    return null;
  }
  if (raw === null || raw === undefined) {
    return null;
  }
  const schema: number = raw.schema === undefined ? 0 : raw.schema;
  if (schema === PROFILE_SCHEMA) {
    return normalizeProfileData(raw);
  }
  // 老格式：把整份 JSON 当成快照再解析一次
  let legacy: HeartProfileSnapshot;
  try {
    legacy = JSON.parse(text) as HeartProfileSnapshot;
  } catch (e) {
    return null;
  }
  if (legacy === null || legacy === undefined || legacy.dim === undefined) {
    return null;
  }
  const migrated: ProfileStoreData = {
    schema: PROFILE_SCHEMA,
    savedAt: 0,
    profile: legacy,
    keywords: {},
    desc: '',
    stats: {},
  };
  return migrated;
}

/** 补齐 v2 文件里可能缺的字段（老 v2 文件、手改过的文件） */
export function normalizeProfileData(raw: ProfileStoreData): ProfileStoreData {
  const kw: KeywordFile = raw.keywords === undefined ? {} : raw.keywords;
  const st: StatsFile = raw.stats === undefined ? {} : raw.stats;
  const out: ProfileStoreData = {
    schema: PROFILE_SCHEMA,
    savedAt: raw.savedAt === undefined ? 0 : raw.savedAt,
    profile: raw.profile,
    keywords: kw,
    desc: raw.desc === undefined ? '' : raw.desc,
    stats: st,
  };
  return out;
}
