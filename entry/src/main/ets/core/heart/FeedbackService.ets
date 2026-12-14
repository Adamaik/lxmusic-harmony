/**
 * 心动模式 · 反馈单入口（FeedbackService）
 *
 * 以前「一次播放」到「画像变化」之间有三条路：HeartRadio.finishListen 直接 observe、
 * 探索页的 like/unlike、导入歌单的 absorbDoc，每条都自己算强度。结果：
 *
 *   - 种子模式 ×0.5 与 EMA α=0.1 叠乘，实际变成 0.05，探索几乎被压死；
 *   - 同一个「取消收藏 + 重新收藏」会被记两次正反馈；
 *   - 想加一档「来源权重」得改三个地方，漏一个就静默不一致。
 *
 * 现在只有这里能改画像的口味/亲和/黑名单：
 *
 *   引擎 observe ─┐
 *   like / unlike ─┼─► FeedbackService ──(权重只乘一次)──► ProfileService.apply
 *   absorb / seed ─┘
 *
 * 权重口径：`baseWeight`（完播率折算）→ 乘一次源系数 → 交给 ProfileService，后者
 * **不再打折**（它只做 0~1 截断）。种子模式的 0.5 就是这里的 `SEED_FEEDBACK_FACTOR`。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';

import { HeartDoc } from './HeartTypes';
import { ProfileSink } from './ProfileTypes';
import { ProfileService } from './ProfileService';

const DOMAIN: number = 0x0001;
const TAG: string = 'FeedbackService';

/**
 * 种子模式（以歌找歌 / 手动选种子）的反馈系数
 *
 * 0.5：种子模式是「尝鲜」，一次「来点电音」不该把画像拽过去；但也不能像旧实现那样
 * 与 EMA 再叠乘一次（0.05 就等于不学）。只在这里乘一次。
 */
const SEED_FEEDBACK_FACTOR: number = 0.5;

/** 种子会话的有效期：6 小时内从种子池出来的反馈都按 0.5 记 */
const SEED_SESSION_MS: number = 6 * 60 * 60 * 1000;

export class FeedbackService implements ProfileSink {
  private static instance: FeedbackService | null = null;

  static getInstance(): FeedbackService {
    if (FeedbackService.instance === null) {
      FeedbackService.instance = new FeedbackService();
    }
    return FeedbackService.instance;
  }

  private profile: ProfileService = ProfileService.getInstance();
  /** 种子会话截止时间（0 = 不在种子模式） */
  private seedUntil: number = 0;
  /** 本次种子会话已经打过折的反馈条数（日志用） */
  private seedDiscounted: number = 0;
  // ---- 诊断计数（只用于 HeartDiag，不参与任何排序）----
  private appliedTotal: number = 0;
  private seedAppliedTotal: number = 0;
  private absorbedTotal: number = 0;
  private exposureTotal: number = 0;
  private unlikeTotal: number = 0;

  /** 进入种子模式：从这一刻起 6 小时内的反馈按 ×0.5 记 */
  beginSeedSession(now: number = Date.now()): void {
    this.seedUntil = now + SEED_SESSION_MS;
    this.seedDiscounted = 0;
    hilog.info(DOMAIN, TAG, '进入种子模式：%{public}d 分钟内的反馈 ×%{public}s',
      Math.round(SEED_SESSION_MS / 60000), SEED_FEEDBACK_FACTOR.toFixed(2));
  }

  /** 退出种子模式（连续跳过 / 换种子失败时） */
  endSeedSession(): void {
    if (this.seedUntil === 0) {
      return;
    }
    this.seedUntil = 0;
    hilog.info(DOMAIN, TAG, '退出种子模式（本次按种子折扣记了 %{public}d 条）', this.seedDiscounted);
  }

  /** 当前是否在种子会话内 */
  inSeedSession(now: number = Date.now()): boolean {
    return this.seedUntil > 0 && now < this.seedUntil;
  }

  /**
   * 实际交给画像的强度：源系数只在这里乘一次
   *
   * @param baseWeight 完播率折算出来的强度（0~1）
   */
  effectiveWeight(baseWeight: number, now: number = Date.now(),
    seedSource: boolean = false): number {
    let w: number = baseWeight;
    if (!(w > 0)) {
      return 0;
    }
    if (w > 1) {
      w = 1;
    }
    /*
     * 只对**来自种子池**的反馈打折（按 recallOrigin 归因），而且要在种子会话内。
     * 旧写法只看时间窗：点了「发现相似」之后的 6 小时里，正常听画像推荐的歌也打五折。
     */
    if (seedSource && this.inSeedSession(now)) {
      this.seedDiscounted += 1;
      return w * SEED_FEEDBACK_FACTOR;
    }
    return w;
  }

  /**
   * 只读：这条反馈会吃到的种子会话系数（1 或 0.5）
   *
   * 近期兴趣（引擎的近期样本 / ListenLog 行为快照）也该遵循同一个源系数，
   * 否则种子会话里的反馈在画像侧打了折、在「最近在听」里却按原值记。
   * 这里不增加 seedDiscounted 诊断计数；真正的打折仍由 effectiveWeight 做一次。
   */
  seedFactorFor(doc: HeartDoc, now: number = Date.now()): number {
    const seedSource: boolean = doc.recallOrigin !== undefined && doc.recallOrigin.startsWith('seed-');
    return seedSource && this.inSeedSession(now) ? SEED_FEEDBACK_FACTOR : 1;
  }

  // ------------------------------------------------------------------ ProfileSink

  onSeeds(vecs: Float32Array[]): void {
    this.profile.seedVectors(vecs);
  }

  onFeedback(doc: HeartDoc, vec: Float32Array | null, kind: number, weight: number): void {
    const seedSource: boolean = doc.recallOrigin !== undefined && doc.recallOrigin.startsWith('seed-');
    const effective: number = this.effectiveWeight(weight, Date.now(), seedSource);
    if (effective <= 0) {
      return;
    }
    this.appliedTotal += 1;
    if (seedSource) {
      this.seedAppliedTotal += 1;
    }
    this.profile.apply(doc, vec, kind, effective);
  }

  onAbsorb(doc: HeartDoc, vec: Float32Array | null, weight: number): void {
    // 导入歌单不是「种子模式的一次播放」，不乘种子系数：调用方给的 weight 就是它想要的量
    this.absorbedTotal += 1;
    this.profile.absorb(doc, vec, weight);
  }

  onExposure(id: string): void {
    this.exposureTotal += 1;
    this.profile.recordExposure(id);
  }

  onUnlike(doc: HeartDoc): void {
    this.unlikeTotal += 1;
    this.profile.unlike(doc);
  }

  /** 诊断用：一行反馈计数（不含任何用户内容） */
  diagLine(now: number = Date.now()): string {
    return 'applied=' + this.appliedTotal + ' seedApplied=' + this.seedAppliedTotal
      + ' absorbed=' + this.absorbedTotal + ' exposure=' + this.exposureTotal
      + ' unlike=' + this.unlikeTotal + ' seedDiscounted=' + this.seedDiscounted
      + ' seedUntil=' + this.seedUntil + ' inSeedSession=' + (this.inSeedSession(now) ? 1 : 0);
  }}
