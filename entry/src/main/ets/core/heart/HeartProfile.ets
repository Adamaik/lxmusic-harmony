/**
 * 心动模式 · 记账层（运行时画像）
 *
 * 这里**没有任何梯度**：全部是加法、指数滑动平均和计数。这也是仓库的结论 ——
 * 端侧全参微调会灾难性遗忘（59.68% → 53.69%），从零训练在几百~几千样本上长不起来
 * （参数比数据多 20~200 倍）。所以端上做的是「记账」，不是「学习」。
 *
 * 四样东西：
 *   taste        口味向量（指数滑动平均，并固定保留一半种子锚点，防止被几条反馈带跑）
 *   affinity     艺人 / 专辑亲和计数（喜欢加分、跳过减分）
 *   blacklist    连续跳过的歌拉黑，不再出现
 *   exposure     曝光计数，给没怎么推过的歌一点 UCB 补偿
 *
 * 状态全部可序列化（ProfileStore 负责落盘（本文件不碰 fs）），这里只管算。
 */

import {
  HEART_BLACKLIST_SKIPS,
  FB_COMPLETE,
  FB_LIKE,
  FB_PLAY,
  FB_REPEAT,
  FB_SKIP,
  HeartDoc
} from './HeartTypes';
import { cosine, l2normalize, normalizeText } from './HeartEncoder';
import { ContextModel, ContextSnapshot } from './ContextModel';

/** 反馈对「口味向量」的学习率 */
const TASTE_ALPHA: number = 0.1;
/** 种子锚点比例：每次更新后把口味往种子均值拽回这么多，避免冷启动后立刻跑偏 */
const ANCHOR_BLEND: number = 0.5;
/** 跳过时口味反向推的量（仓库同款：不是「不学」，而是「往反方向轻推」） */
const SKIP_PUSH: number = 0.08;
/** 亲和的上下限，防止长会话里无限累积 */
const AFFINITY_CAP: number = 3.0;
/**
 * 落盘时每一类最多保留多少条（按绝对值取 top-N）
 *
 * 不设上限的话，长期用户画像文件会无界增长（亲和/曝光只增不减），
 * 每次保存都要 JSON.stringify 更大的一份。取绝对值是为了把「强负反馈」也留下。
 */
const AFFINITY_MAX: number = 400;
const SKIPS_MAX: number = 500;
const EXPOSURE_MAX: number = 800;
/** 长期亲和（艺人/专辑）的半衰期：90 天。与近期兴趣的 3 天半衰期双速分离 */
const AFFINITY_HALF_LIFE_DAYS: number = 90;
/** 跳过计数（负向）的半衰期：14 天，按周/月重估后会自然解封 */
const SKIP_HALF_LIFE_DAYS: number = 14;
/** 跳过记录最长保留 30 天：超过就认为当时的不喜欢已经过去 */
const SKIP_STALE_DAYS: number = 30;
/** 时间衰减的最小间隔：1 小时内不重复算（避免每次反馈都乘一个接近 1 的系数） */
const DECAY_MIN_INTERVAL_MS: number = 60 * 60 * 1000;

/** 拷贝向量（不用 Float32Array.slice，避免不同 ArkTS 版本支持差异） */
function copyVec(src: Float32Array): Float32Array {
  const out: Float32Array = new Float32Array(src.length);
  for (let i = 0; i < src.length; i++) {
    out[i] = src[i];
  }
  return out;
}

/** 键值对：Map 的序列化形态（ArkTS 不支持元组数组，用对象） */
export interface HeartPair {
  k: string;
  v: number;
}

/** 画像快照（落盘用；字段全部可缺省，老文件按默认值处理） */
export interface HeartProfileSnapshot {
  version?: number;
  /** 锚点混合权重（0~0.5）：种子只有一两首时不该占一半口味 */
  anchorW?: number;
  dim: number;
  hasTaste: boolean;
  taste: number[];
  anchor: number[] | null;
  steps: number;
  artistAff: HeartPair[];
  albumAff: HeartPair[];
  skips: HeartPair[];
  exposure: HeartPair[];
  blacklist: string[];
  /** 上次时间衰减的时刻（双速衰减 / 周月负向重估的游标） */
  lastDecayAt?: number;
  /** 每首歌最后一次被跳过的时间（月级负向重估时用来清掉陈旧跳过） */
  skipAt?: HeartPair[];
  /** 情境偏好（小时 / 星期槽） */
  context?: ContextSnapshot;
  /** 上次周级负向重估的时刻（跳过计数只在完整周后衰减） */
  lastSkipRerateAt?: number;
}

/** 快照结构版本：字段含义变了就 +1，读到不认识的版本按空画像处理 */
export const HEART_PROFILE_VERSION: number = 1;

/** Map → 可落盘的键值数组 */
function pairsOf(map: Map<string, number>): HeartPair[] {
  const out: HeartPair[] = [];
  map.forEach((value: number, key: string) => {
    out.push({ k: key, v: value });
  });
  return out;
}

/** 取绝对值最大的前 limit 条（落盘上限，防止画像文件无界增长） */
function topPairs(map: Map<string, number>, limit: number): HeartPair[] {
  const pairs: HeartPair[] = pairsOf(map);
  if (pairs.length <= limit) {
    return pairs;
  }
  pairs.sort((a: HeartPair, b: HeartPair): number => Math.abs(b.v) - Math.abs(a.v));
  return pairs.slice(0, limit);
}

/** 键值数组 → Map */
function mapOf(pairs: HeartPair[] | undefined): Map<string, number> {
  const map: Map<string, number> = new Map<string, number>();
  if (pairs === undefined) {
    return map;
  }
  for (const pair of pairs) {
    map.set(pair.k, pair.v);
  }
  return map;
}

/** 反馈 → 亲和增量 */
export function affinityDelta(kind: number): number {
  if (kind === FB_REPEAT) {
    return 1.0;
  }
  if (kind === FB_LIKE) {
    return 0.8;
  }
  if (kind === FB_COMPLETE) {
    return 0.3;
  }
  if (kind === FB_PLAY) {
    return 0.1;
  }
  if (kind === FB_SKIP) {
    return -0.6;
  }
  return 0;
}

/** 反馈 → 口味向量是否更新（弱反馈不动向量，否则噪声会把兴趣抹平） */
export function movesTaste(kind: number): boolean {
  return kind === FB_REPEAT || kind === FB_LIKE || kind === FB_COMPLETE || kind === FB_SKIP;
}

export class HeartProfile {
  private dim: number;
  private taste: Float32Array;
  private hasTaste: boolean = false;
  /** 种子均值：锚点 */
  private anchor: Float32Array | null = null;
  /** 锚点混合权重：种子集合越大越可信（见 seed()） */
  private anchorW: number = ANCHOR_BLEND;
  private artistAff: Map<string, number> = new Map<string, number>();
  private albumAff: Map<string, number> = new Map<string, number>();
  private blacklist: Set<string> = new Set<string>();
  private skips: Map<string, number> = new Map<string, number>();
  private exposure: Map<string, number> = new Map<string, number>();
  /** 跳过发生时间：用于月级重估（过期的跳过不再算黑名单） */
  private skipAt: Map<string, number> = new Map<string, number>();
  /** 情境偏好：按小时 / 星期记的语种 / 风格 / 年代权重 */
  private context: ContextModel = new ContextModel();
  /** 上次时间衰减时刻；0 = 还没记过 */
  private lastDecayAt: number = 0;
  /** 上次周级负向重估时刻：跳过计数按完整周重估，避免单次跳过被每小时衰减立刻解封 */
  private lastSkipRerateAt: number = 0;
  private steps: number = 0;

  private blacklistSkips: number;

  constructor(dim: number, blacklistSkips: number = HEART_BLACKLIST_SKIPS) {
    this.blacklistSkips = blacklistSkips;
    this.dim = dim;
    this.taste = new Float32Array(dim);
  }

  /** 用种子曲目的均值做锚点（只在启动/换种子时调一次） */
  seed(seedVectors: Float32Array[]): void {
    if (seedVectors.length === 0) {
      return;
    }
    const sum: Float32Array = new Float32Array(this.dim);
    for (let i = 0; i < seedVectors.length; i++) {
      const v: Float32Array = seedVectors[i];
      for (let d = 0; d < this.dim && d < v.length; d++) {
        sum[d] += v[d];
      }
    }
    this.anchor = l2normalize(sum);
    /*
     * 锚点权重要看种子有多少首：
     *   冷启动（还没有口味）/ 种子 ≥3 首 → 0.5（定稿里的锚点）
     *   只有 1 首且已有口味 → 0.15：点一次喜欢不该把半个口味拽过去
     */
    this.anchorW = (!this.hasTaste || seedVectors.length >= 3) ? ANCHOR_BLEND : 0.15;
    if (!this.hasTaste) {
      this.taste = l2normalize(copyVec(sum));
      this.hasTaste = true;
    }
  }

  get step(): number {
    return this.steps;
  }

  /** 向量维度（ProfileService / Store 校验快照时用） */
  get dimension(): number {
    return this.dim;
  }

  get has(): boolean {
    return this.hasTaste;
  }

  /** 原始口味向量（未混锚点）；没有就是 null */
  rawTaste(): Float32Array | null {
    return this.hasTaste ? this.taste : null;
  }

  /**
   * 有效口味 = 0.5 × 口味 EMA + 0.5 × 种子锚点
   *
   * 没有锚点时（比如用户根本没给种子、全靠历史）就返回原始 EMA。
   */
  effectiveTaste(): Float32Array | null {
    if (!this.hasTaste) {
      return null;
    }
    if (this.anchor === null) {
      return this.taste;
    }
    const out: Float32Array = new Float32Array(this.dim);
    for (let d = 0; d < this.dim; d++) {
      out[d] = (1 - this.anchorW) * this.taste[d] + this.anchorW * this.anchor[d];
    }
    return l2normalize(out);
  }

  tasteSimilarity(vec: Float32Array | null): number {
    if (vec === null) {
      return 0;
    }
    const eff: Float32Array | null = this.effectiveTaste();
    if (eff === null) {
      return 0;
    }
    return cosine(eff, vec);
  }

  /**
   * 反馈回写：口味、亲和、黑名单、计数
   *
   * @param weight 反馈强度 0~1（默认 1 = 老行为）。由完播率换算而来（见 HeartFeedback.feedbackWeight）：
   *   听 30% 和听 80% 都是 FB_PLAY，但前者对画像的影响应该明显更小。
   */
  update(doc: HeartDoc, kind: number, vec: Float32Array | null, weight: number = 1,
    now: number = Date.now()): void {
    this.steps += 1;
    let w: number = weight;
    if (!(w > 0)) {
      return;
    }
    if (w > 1) {
      w = 1;
    }
    // 1. 黑名单：跳过次数到阈值就拉黑（只拉黑这一首，不是整个艺人）
    if (kind === FB_SKIP) {
      const key: string = doc.id;
      const cur: number | undefined = this.skips.get(key);
      const next: number = (cur === undefined ? 0 : cur) + 1;
      this.skips.set(key, next);
      this.skipAt.set(key, now);
    }
    // 2. 亲和：艺人 / 专辑各记一笔（按强度折算）
    const delta: number = affinityDelta(kind) * w;
    if (delta !== 0) {
      this.bump(this.artistAff, normalizeText(doc.singer), delta);
      this.bump(this.albumAff, normalizeText(doc.album), delta);
    }
    // 3. 口味 EMA：强反馈按满学习率，弱播放按比例给一点
    if (vec !== null) {
      this.updateTaste(vec, kind, w);
    }
    // 4. 情境偏好：按当前小时/星期记这次反馈的内容特征（跳过为负）
    this.updateContext(doc, kind, w, now);
  }

  /** 情境偏好的一步：正向按行为强度、跳过按负向计入 */
  private updateContext(doc: HeartDoc, kind: number, weight: number, now: number): void {
    let cw: number = 0;
    if (kind === FB_SKIP) {
      cw = -0.35 * weight;
    } else if (kind === FB_REPEAT) {
      cw = 1.0 * weight;
    } else if (kind === FB_LIKE) {
      cw = 0.9 * weight;
    } else if (kind === FB_COMPLETE) {
      cw = 0.75 * weight;
    } else if (kind === FB_PLAY) {
      cw = 0.4 * weight;
    }
    if (cw === 0) {
      return;
    }
    this.context.add(doc, now, cw);
  }

  /**
   * 取消喜欢
   *
   * 用户在播放器里取消了收藏，画像不能还留着这一笔正反馈：把当时加给艺人/专辑的
   * 亲和扣回去。**不加 skip 计数**（取消收藏不是「不想听」，别把它拉黑）。
   */
  unlike(doc: HeartDoc): void {
    this.bump(this.artistAff, normalizeText(doc.singer), -0.8);
    this.bump(this.albumAff, normalizeText(doc.album), -0.8);
  }

  /**
   * 双速衰减 + 周/月负向重估
   *
   * - 长期：艺人/专辑亲和半衰期 90 天（慢）；
   * - 负向：跳过计数半衰期 14 天（快），每月再清掉超过 30 天的陈旧跳过，
   *   跳过的歌一旦计数衰减到阈值以下，黑名单自动解除；
   * - 近期兴趣不在这里：它由带时间戳的 RecentInterest 按 3 天半衰期实时计算。
   *
   * @returns 是否真的改了状态（调用方据此决定要不要落盘）
   */
  applyTimeDecay(now: number): boolean {
    if (!(now > 0)) {
      return false;
    }
    if (this.lastDecayAt <= 0) {
      this.lastDecayAt = now;
      if (this.lastSkipRerateAt <= 0) {
        this.lastSkipRerateAt = now;
      }
      return true;
    }
    const elapsed: number = now - this.lastDecayAt;
    if (elapsed < DECAY_MIN_INTERVAL_MS) {
      return false;
    }
    const day: number = 24 * 60 * 60 * 1000;
    const affFactor: number = Math.pow(0.5, elapsed / (AFFINITY_HALF_LIFE_DAYS * day));
    let changed: boolean = false;
    if (this.decayMap(this.artistAff, affFactor, 0.01)) {
      changed = true;
    }
    if (this.decayMap(this.albumAff, affFactor, 0.01)) {
      changed = true;
    }
    // 周级负向重估：跳过计数只在完整周后衰减（半衰期 14 天）
    if (this.lastSkipRerateAt <= 0) {
      this.lastSkipRerateAt = now;
    }
    const week: number = 7 * day;
    const skipElapsed: number = now - this.lastSkipRerateAt;
    if (skipElapsed >= week) {
      const weeks: number = Math.floor(skipElapsed / week);
      const skipFactor: number = Math.pow(0.5, weeks / (SKIP_HALF_LIFE_DAYS / 7));
      const expiredSkips: string[] = [];
      this.skips.forEach((value: number, id: string) => {
        let next: number = value * skipFactor;
        // 月级负向重估：最后一次跳过超过 30 天就清掉
        const at: number | undefined = this.skipAt.get(id);
        if (at !== undefined && now - at > SKIP_STALE_DAYS * day) {
          next = 0;
        }
        if (next < 0.2) {
          expiredSkips.push(id);
        } else {
          if (next !== value) {
            this.skips.set(id, next);
          }
        }
      });
      for (const id of expiredSkips) {
        this.skips.delete(id);
        this.skipAt.delete(id);
        this.blacklist.delete(id);
        changed = true;
      }
      this.lastSkipRerateAt = now;
    }
    // 黑名单里没有对应跳过计数的陈旧项也清掉
    const staleBlacklist: string[] = [];
    this.blacklist.forEach((id: string) => {
      if (!this.skips.has(id)) {
        staleBlacklist.push(id);
      }
    });
    for (const id of staleBlacklist) {
      this.blacklist.delete(id);
      changed = true;
    }
    if (affFactor < 1) {
      changed = true;
    }
    this.lastDecayAt = now;
    return changed;
  }

  /** 对一张计数表整体乘衰减系数，顺手删掉接近 0 的项 */
  private decayMap(map: Map<string, number>, factor: number, floor: number): boolean {
    if (!(factor > 0) || factor >= 1) {
      return false;
    }
    const drop: string[] = [];
    map.forEach((value: number, key: string) => {
      const next: number = value * factor;
      if (Math.abs(next) < floor) {
        drop.push(key);
      } else {
        map.set(key, next);
      }
    });
    for (const key of drop) {
      map.delete(key);
    }
    return map.size > 0 || drop.length > 0;
  }

  private bump(map: Map<string, number>, key: string, delta: number): void {
    if (key.length === 0) {
      return;
    }
    const cur: number | undefined = map.get(key);
    let next: number = (cur === undefined ? 0 : cur) + delta;
    if (next > AFFINITY_CAP) {
      next = AFFINITY_CAP;
    }
    if (next < -AFFINITY_CAP) {
      next = -AFFINITY_CAP;
    }
    map.set(key, next);
  }

  /**
   * 口味 EMA 的一步
   *
   * @param weight 反馈强度：跳过的反向推、强反馈的满学习率、弱播放的轻推都按它缩放
   */
  private updateTaste(vec: Float32Array, kind: number, weight: number = 1): void {
    if (!this.hasTaste) {
      if (kind === FB_SKIP) {
        return;
      }
      this.taste = l2normalize(copyVec(vec));
      this.hasTaste = true;
      return;
    }
    if (kind === FB_SKIP) {
      // 跳过：往反方向轻推（不是「不学」），强度按比例
      const push: number = SKIP_PUSH * weight;
      for (let d = 0; d < this.dim && d < vec.length; d++) {
        this.taste[d] -= push * vec[d];
      }
    } else if (movesTaste(kind)) {
      // 完播用半学习率，收藏/重复用满学习率
      const base: number = kind === FB_COMPLETE ? TASTE_ALPHA * 0.5 : TASTE_ALPHA;
      const alpha: number = base * weight;
      for (let d = 0; d < this.dim && d < vec.length; d++) {
        this.taste[d] = (1 - alpha) * this.taste[d] + alpha * vec[d];
      }
    } else {
      /*
       * FB_PLAY：以前完全不动向量（「弱反馈不动，否则噪声会把兴趣抹平」）。
       * 现在按强度给一点点：听 80% 的歌必然是「不讨厌」，一点不学太浪费；
       * 系数 0.25 让它的影响始终明显小于「听完」（0.5），不会盖过强信号。
       */
      const alpha: number = TASTE_ALPHA * 0.25 * weight;
      for (let d = 0; d < this.dim && d < vec.length; d++) {
        this.taste[d] = (1 - alpha) * this.taste[d] + alpha * vec[d];
      }
    }
    this.taste = l2normalize(this.taste);
  }

  /** 艺人 / 专辑亲和加成：艺人权重 1，专辑权重 0.5，截断到 [0, 1] */
  affinityBonus(doc: HeartDoc): number {
    const artist: number = this.lookup(this.artistAff, normalizeText(doc.singer));
    const album: number = this.lookup(this.albumAff, normalizeText(doc.album));
    let raw: number = artist + album * 0.5;
    if (raw > 1) {
      raw = 1;
    }
    if (raw < 0) {
      raw = 0;
    }
    return raw;
  }

  private lookup(map: Map<string, number>, key: string): number {
    if (key.length === 0) {
      return 0;
    }
    const v: number | undefined = map.get(key);
    return v === undefined ? 0 : v;
  }

  isBlacklisted(id: string): boolean {
    if (this.blacklist.has(id)) {
      return true;
    }
    const cur: number | undefined = this.skips.get(id);
    return cur !== undefined && cur >= this.blacklistSkips;
  }

  /** 已拉黑的 id 列表（持久化用） */
  blacklistIds(): string[] {
    const out: string[] = [];
    this.blacklist.forEach((id: string) => {
      out.push(id);
    });
    this.skips.forEach((count: number, id: string) => {
      if (count >= this.blacklistSkips && !this.blacklist.has(id)) {
        out.push(id);
      }
    });
    return out;
  }

  /**
   * 解除单曲黑名单
   *
   * 「喜欢」比「跳过」更强的信号：先跳过、后来又收藏的歌不该永远进不来。
   * 只清这一首的跳过计数与黑名单，不影响艺人/专辑亲和。
   */
  clearSkip(id: string): void {
    this.skips.delete(id);
    this.blacklist.delete(id);
    this.skipAt.delete(id);
  }

  /** 曝光 +1（每次真正推出去就记一次） */
  recordExposure(id: string): void {
    const cur: number | undefined = this.exposure.get(id);
    this.exposure.set(id, (cur === undefined ? 0 : cur) + 1);
  }

  /**
   * UCB 探索补偿：曝光越少给得越多
   *
   * 这是「非参数」的：不需要知道分数分布，只按 ln(总步数)/该曲曝光数 走。
   */
  ucbBonus(id: string): number {
    const count: number | undefined = this.exposure.get(id);
    const n: number = count === undefined ? 0 : count;
    const bonus: number = Math.sqrt((2 * Math.log(this.steps + 2)) / (n + 1));
    // 归一化到 0~1，避免盖过相似度这种 1 分量级的主信号
    const scaled: number = bonus / Math.sqrt(2 * Math.log(this.steps + 2));
    return scaled;
  }

  /**
   * 外部灌入一条偏好（收藏 / 导入的歌单）
   *
   * 与 `update(FB_LIKE)` 的区别：强度由 `weight` 控制（导入整张歌单时单首权重给小，
   * 免得一次导入把历史口味冲掉），而且**不参与黑名单/跳过计数** —— 这是「我喜欢」，
   * 不是「我听了一遍」。
   */
  absorb(doc: HeartDoc, vec: Float32Array | null, weight: number): void {
    let w: number = weight;
    if (w <= 0) {
      return;
    }
    if (w > 1) {
      w = 1;
    }
    this.steps += 1;
    // 亲和按「收藏」的 0.8 折算
    const delta: number = 0.8 * w;
    this.bump(this.artistAff, normalizeText(doc.singer), delta);
    this.bump(this.albumAff, normalizeText(doc.album), delta);
    // 导入/收藏也带一点情境信号（权重压低，避免一次导入盖掉真实收听）
    this.context.add(doc, Date.now(), 0.3 * w);
    if (vec === null || vec.length === 0) {
      return;
    }
    if (!this.hasTaste) {
      this.taste = l2normalize(copyVec(vec));
      this.hasTaste = true;
      return;
    }
    const alpha: number = TASTE_ALPHA * w;
    for (let d = 0; d < this.dim && d < vec.length; d++) {
      this.taste[d] = (1 - alpha) * this.taste[d] + alpha * vec[d];
    }
    this.taste = l2normalize(this.taste);
  }

  /** 情境加成：当前小时/星期对这首候选的偏好（-1~1，无数据为 0） */
  contextBonus(doc: HeartDoc, now: number): number {
    return this.context.score(doc, now);
  }

  /** 诊断：情境偏好非零特征条数 */
  contextSize(): number {
    return this.context.size();
  }

  /** 导出快照（落盘用；`vecToArray` 把 Float32Array 转普通数组，JSON 才认识） */
  snapshot(): HeartProfileSnapshot {
    const taste: number[] = [];
    for (let i = 0; i < this.taste.length; i++) {
      taste.push(this.taste[i]);
    }
    let anchor: number[] | null = null;
    if (this.anchor !== null) {
      anchor = [];
      for (let i = 0; i < this.anchor.length; i++) {
        anchor.push(this.anchor[i]);
      }
    }
    const blacklist: string[] = [];
    this.blacklist.forEach((id: string) => {
      blacklist.push(id);
    });
    return {
      version: HEART_PROFILE_VERSION,
      anchorW: this.anchorW,
      dim: this.dim,
      hasTaste: this.hasTaste,
      taste: taste,
      anchor: anchor,
      steps: this.steps,
      artistAff: topPairs(this.artistAff, AFFINITY_MAX),
      albumAff: topPairs(this.albumAff, AFFINITY_MAX),
      skips: topPairs(this.skips, SKIPS_MAX),
      exposure: topPairs(this.exposure, EXPOSURE_MAX),
      blacklist: blacklist,
      lastDecayAt: this.lastDecayAt,
      lastSkipRerateAt: this.lastSkipRerateAt,
      skipAt: topPairs(this.skipAt, SKIPS_MAX),
      context: this.context.snapshot(),
    };
  }

  /**
   * 从快照恢复
   *
   * 维度必须一致：编码器换维度后老向量没法用，直接丢弃重来（总比拿错维度的向量算余弦强）。
   */
  restore(snap: HeartProfileSnapshot): boolean {
    if (snap === undefined || snap === null || snap.dim !== this.dim) {
      return false;
    }
    const version: number = snap.version === undefined ? 0 : snap.version;
    if (version > HEART_PROFILE_VERSION) {
      return false;
    }
    const taste: number[] = snap.taste === undefined ? [] : snap.taste;
    if (taste.length === this.dim) {
      for (let i = 0; i < this.dim; i++) {
        this.taste[i] = taste[i];
      }
    }
    this.anchorW = snap.anchorW === undefined ? ANCHOR_BLEND : snap.anchorW;
    const anchor: number[] | null = snap.anchor === undefined ? null : snap.anchor;
    if (anchor !== null && anchor.length === this.dim) {
      const vec: Float32Array = new Float32Array(this.dim);
      for (let i = 0; i < this.dim; i++) {
        vec[i] = anchor[i];
      }
      this.anchor = vec;
    }
    this.hasTaste = snap.hasTaste === true && taste.length === this.dim;
    this.steps = snap.steps === undefined ? 0 : snap.steps;
    this.artistAff = mapOf(snap.artistAff);
    this.albumAff = mapOf(snap.albumAff);
    this.skips = mapOf(snap.skips);
    this.exposure = mapOf(snap.exposure);
    const blacklist: string[] = snap.blacklist === undefined ? [] : snap.blacklist;
    this.blacklist = new Set<string>();
    for (const id of blacklist) {
      this.blacklist.add(id);
    }
    this.lastDecayAt = snap.lastDecayAt === undefined ? 0 : snap.lastDecayAt;
    this.lastSkipRerateAt = snap.lastSkipRerateAt === undefined ? 0 : snap.lastSkipRerateAt;
    this.skipAt = mapOf(snap.skipAt);
    this.context.restore(snap.context);
    return true;
  }

  /** 清空所有运行时状态（换种子 / 用户点「重新开始」时用） */
  reset(): void {
    this.taste = new Float32Array(this.dim);
    this.hasTaste = false;
    this.anchor = null;
    this.artistAff = new Map<string, number>();
    this.albumAff = new Map<string, number>();
    this.blacklist = new Set<string>();
    this.skips = new Map<string, number>();
    this.exposure = new Map<string, number>();
    this.skipAt = new Map<string, number>();
    this.context = new ContextModel();
    this.lastDecayAt = 0;
    this.lastSkipRerateAt = 0;
    this.steps = 0;
  }
}
