/**
 * 心动模式 · 画像服务（画像的唯一写者）
 *
 * 为什么要有这一层：
 *   旧实现里画像散在三处 —— HeartEngine 持有 HeartProfile、HeartStore 负责落盘、
 *   关键词和自述又在 RecommendSettings 里。于是「谁最后写谁赢」：云端重算会盖掉用户
 *   手改的词，恢复配置会把画像与设置恢复成不同版本，重建与自动刷新能并发跑出两份快照。
 *
 * 现在的边界（见 docs/心动模式与画像-重构方案）：
 *
 *   UI ─────────────► ProfileService（唯一写者：口味 / 亲和 / 黑名单 / 关键词 / 自述）
 *                        │  内部：HeartProfile（算）+ ProfileStore（原子落盘 + 防抖）
 *   引擎 ──只读──────► ProfileView（effectiveTaste / affinityBonus / isBlacklisted / ucbBonus）
 *   反馈 ──单入口────► FeedbackService ──► ProfileService.apply(...)
 *
 * 硬规则：
 *   1. 只有本文件能调 HeartProfile 的写方法；其它模块拿到的都是 ProfileView。
 *   2. 写画像一律走 {@link persist}（带版本号 + 快照），配置恢复走 {@link importJson}
 *      并先比 `savedAt` 与网盘 `exportedAt`，不拿旧配置盖新画像。
 *   3. 关键词与自述跟画像同文件、同 savedAt：恢复之后不会出现「词是新的、向量是旧的」。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';

import { FB_LIKE, HEART_DIM, HeartDoc } from './HeartTypes';
import { HeartProfile, HeartProfileSnapshot } from './HeartProfile';
import { ProfileStore } from './ProfileStore';
import {
  buildProfileData,
  HeartKeywordState,
  KeywordMetaItem,
  KeywordPolicy,
  KeywordResolution,
  ProfileStats,
  ProfileStoreData,
  ProfileView,
  parseProfileData,
  resolveKeywords
} from './ProfileTypes';
import { RecommendSettings } from '../settings/RecommendSettings';

const DOMAIN: number = 0x0001;
const TAG: string = 'ProfileService';

/** 云端自动重算的硬下限：一天最多一次（失败不占额度，见 markAutoRefreshFailed） */
const AUTO_REFRESH_MIN_MS: number = 24 * 60 * 60 * 1000;

/** 反馈强度的合法区间：调用方可以传更小，但不会超过 1（超过就是双重打折的温床） */
function clampWeight(weight: number): number {
  if (!(weight > 0)) {
    return 0;
  }
  return weight > 1 ? 1 : weight;
}

export class ProfileService implements ProfileView {
  private static instance: ProfileService | null = null;

  static getInstance(): ProfileService {
    if (ProfileService.instance === null) {
      ProfileService.instance = new ProfileService();
    }
    return ProfileService.instance;
  }

  private store: ProfileStore = ProfileStore.getInstance();
  private profile: HeartProfile = new HeartProfile(HEART_DIM);
  private keywords: HeartKeywordState = new HeartKeywordState();
  private stats: ProfileStats = new ProfileStats();
  private desc: string = '';
  private booted: boolean = false;
  /** 最近一次「登记落盘」的时间：导出配置时当 savedAt（稳定，不随每次导出变化） */
  private lastPersistedAt: number = 0;

  /**
   * 初始化（幂等）
   *
   * 依赖 ProfileStore.init(context) 已经跑过；没有跑过时按「空画像」继续 ——
   * 宁可这一次记不下来，也不要因为初始化顺序把启动搞崩（真机上的顺序由
   * EntryAbility 保证：ProfileStore → RecommendSettings → ProfileService）。
   */
  init(): void {
    if (this.booted) {
      return;
    }
    if (!this.store.ready) {
      // 沙箱还没就绪（EntryAbility 里 ProfileStore 先 init）：先不取快照、不标记已初始化，
      // 等下一次调用再来 —— 否则会把「还没读到历史画像」当成「没有画像」。
      return;
    }
    if (!RecommendSettings.getInstance().ready) {
      // 设置还没读盘：现在取 legacy 会拿到空值，等于把旧关键词/自述丢掉。等设置就绪再来。
      return;
    }
    this.booted = true;
    const data: ProfileStoreData | null = this.store.takeBootSnapshot();
    let hasStoredProfile: boolean = false;
    if (data !== null) {
      this.applyStored(data, false);
      hasStoredProfile = data.profile !== undefined;
    }
    // 旧版本把关键词 / 自述 / 统计放在 recommend_settings.json 里：读到就搬进画像并落盘一次
    const legacy = RecommendSettings.getInstance().takeLegacyProfileFields();
    if (legacy !== null) {
      let changed: boolean = false;
      if (this.keywords.user.length === 0 && legacy.importedKeywords.length > 0) {
        this.keywords.user = legacy.importedKeywords.slice();
        this.keywords.userAt = legacy.importedAt;
        changed = true;
      }
      if (this.desc.length === 0 && legacy.profileDesc.length > 0) {
        this.desc = legacy.profileDesc;
        changed = true;
      }
      if (this.stats.plays === 0 && legacy.importedPlays > 0) {
        this.stats.plays = legacy.importedPlays;
        changed = true;
      }
      if (this.stats.buildsUsed === 0 && legacy.importedUsed > 0) {
        this.stats.buildsUsed = legacy.importedUsed;
        changed = true;
      }
      if (this.stats.lastAutoRefreshAt === 0 && legacy.lastAutoRefreshAt > 0) {
        this.stats.lastAutoRefreshAt = legacy.lastAutoRefreshAt;
        changed = true;
      }
      if (changed) {
        hilog.info(DOMAIN, TAG, '已把旧设置里的画像字段搬进 heart_profile.json（词 %{public}d 个）',
          this.keywords.user.length);
        this.persist();
      }
    }
    // 时间衰减 / 周月负向重估：启动时补算一次（长期亲和 90 天、跳过 14 天、陈旧跳过 30 天）
    if (hasStoredProfile && this.profile.applyTimeDecay(Date.now())) {
      this.persist();
    }
    hilog.info(DOMAIN, TAG, 'init: steps=%{public}d 词=%{public}d 自述=%{public}d 字',
      this.profile.step, this.keywords.user.length, this.desc.length);
  }

  /** 诊断用：当前画像快照（副本；只读，不触发落盘） */
  profileSnapshot(): HeartProfileSnapshot {
    this.init();
    return this.profile.snapshot();
  }

  /** 引擎 / 界面拿只读视图（返回 this，但静态类型只有读方法） */
  view(): ProfileView {
    this.init();
    return this;
  }

  // ------------------------------------------------------------------ 只读信号（ProfileView）

  effectiveTaste(): Float32Array | null {
    return this.profile.effectiveTaste();
  }

  affinityBonus(doc: HeartDoc): number {
    return this.profile.affinityBonus(doc);
  }

  isBlacklisted(id: string): boolean {
    return this.profile.isBlacklisted(id);
  }

  ucbBonus(id: string): number {
    return this.profile.ucbBonus(id);
  }

  /** 情境偏好（只读查询，供 HeartRadio 注入引擎打分钩子；不经过 ProfileView 四个查询） */
  contextBonus(doc: HeartDoc, now: number = Date.now()): number {
    return this.profile.contextBonus(doc, now);
  }

  /** 诊断：情境偏好非零特征条数 */
  contextSize(): number {
    return this.profile.contextSize();
  }

  // ------------------------------------------------------------------ 写（只有 FeedbackService 调）

  /**
   * 回写一条反馈
   *
   * @param weight 已经「只乘过一次」的强度：调用方负责把源系数（例如种子模式 ×0.5）
   *   折进 weight，这里不再二次打折（旧实现里种子反馈 ×0.5 又乘 EMA α=0.1，
   *   实际衰减成 0.05，把探索压得几乎不动）。
   */
  apply(doc: HeartDoc, vec: Float32Array | null, kind: number, weight: number): void {
    this.init();
    const w: number = clampWeight(weight);
    if (w <= 0) {
      return;
    }
    if (kind === FB_LIKE) {
      // 「喜欢」比「跳过」强：先跳过、后来收藏的歌不该永远进不来
      this.profile.clearSkip(doc.id);
    }
    const now: number = Date.now();
    this.profile.applyTimeDecay(now);
    this.profile.update(doc, kind, vec, w, now);
    this.persist();
  }

  /** 外部灌入偏好（导入歌单 / 收藏）：强度可控，不参与跳过计数 */
  absorb(doc: HeartDoc, vec: Float32Array | null, weight: number): void {
    this.init();
    const w: number = clampWeight(weight);
    if (w <= 0) {
      return;
    }
    this.profile.applyTimeDecay(Date.now());
    this.profile.absorb(doc, vec, w);
    this.persist();
  }

  /** 种子锚点：用编码后的种子向量（由引擎给，保证与打分同一套 IDF） */
  seedVectors(vecs: Float32Array[]): void {
    this.init();
    if (vecs.length === 0) {
      return;
    }
    this.profile.seed(vecs);
    this.persist();
  }

  /** 曝光 +1（真正推出去时记） */
  recordExposure(id: string): void {
    this.init();
    this.profile.recordExposure(id);
    this.persist();
  }

  /** 取消喜欢：扣回当时加给艺人/专辑的亲和，不拉黑 */
  unlike(doc: HeartDoc): void {
    this.init();
    this.profile.unlike(doc);
    this.persist();
  }

  /** 清空画像（用户点「重新开始」） */
  reset(): void {
    this.profile.reset();
    /*
     * 只删画像文件是不够的：旧版本的关键词 / 自述还躺在 recommend_settings.json 里，
     * 下次启动的「老字段迁移」会把它们原样搬回来 —— 用户看到的是「清空之后词又回来了」。
     * 这里顺手把设置里的遗留字段清掉并落盘一次。
     */
    RecommendSettings.getInstance().clearLegacyProfileFields();
    this.keywords = new HeartKeywordState();
    this.stats = new ProfileStats();
    this.desc = '';
    this.store.clear();
  }

  /** 立即落盘（退到后台 / 退出前） */
  flush(): void {
    this.store.flush();
  }

  // ------------------------------------------------------------------ 关键词与自述

  /** 关键词状态（副本：外部改不到内部，避免绕过落盘） */
  keywordState(): HeartKeywordState {
    this.init();
    const copy: HeartKeywordState = new HeartKeywordState();
    copy.user = this.keywords.user.slice();
    copy.userAt = this.keywords.userAt;
    copy.cloud = this.keywords.cloud.slice();
    copy.cloudDims = this.copyDims(this.keywords.cloudDims);
    copy.cloudItems = this.keywords.cloudItems.slice();
    copy.cloudAt = this.keywords.cloudAt;
    copy.cloudProfilePlays = this.keywords.cloudProfilePlays;
    copy.cloudProfileDesc = this.keywords.cloudProfileDesc;
    copy.cloudProfileVersion = this.keywords.cloudProfileVersion;
    return copy;
  }

  private copyDims(dims: Record<string, string[]>): Record<string, string[]> {
    const out: Record<string, string[]> = {};
    for (const key of Object.keys(dims)) {
      out[key] = dims[key].slice();
    }
    return out;
  }

  /** 用户导入 / 手改的词（覆盖式写入；`at` 是 A 的有效期起点） */
  setUserKeywords(words: string[], at: number): void {
    this.init();
    // 整批替换时留一份旧词：界面上能回答「自动重算把哪 8 个词换成了什么」
    if (this.keywords.user.length > 0 && words.length > 0) {
      this.stats.lastReplacedWords = this.keywords.user.slice();
      this.stats.lastReplaceAt = at;
    }
    this.keywords.user = words.slice();
    this.keywords.userAt = at;
    this.persist();
  }

  clearUserKeywords(): void {
    this.setUserKeywords([], 0);
  }

  /** 云端 / 端侧模型生成的词与受控维度（落盘，重启后不用再花一次钱） */
  setCloudKeywords(words: string[], at: number, dims: Record<string, string[]> = {},
    items: KeywordMetaItem[] = [], profilePlays: number = 0, profileDesc: string = '',
    profileVersion: string = ''): void {
    this.init();
    this.keywords.cloud = words.slice();
    this.keywords.cloudDims = this.copyDims(dims);
    this.keywords.cloudItems = items.slice();
    this.keywords.cloudAt = at;
    this.keywords.cloudProfilePlays = profilePlays;
    this.keywords.cloudProfileDesc = profileDesc;
    this.keywords.cloudProfileVersion = profileVersion;
    this.persist();
  }

  /** 画像没有变化时续期云端关键词缓存，避免 TTL 到期后无谓再问一次模型 */
  touchCloudKeywords(at: number): void {
    if (this.keywords.cloud.length === 0) {
      return;
    }
    this.keywords.cloudAt = at;
    this.persist();
  }

  clearCloudKeywords(): void {
    this.setCloudKeywords([], 0, {}, []);
  }

  description(): string {
    this.init();
    return this.desc;
  }

  /** 用户自述（截到 200 字：再长模型也不会更准，反而把提示词挤爆） */
  setDescription(text: string): void {
    this.init();
    const next: string = text.length > 200 ? text.substring(0, 200) : text;
    if (next === this.desc) {
      return;
    }
    this.desc = next;
    this.persist();
  }

  statsRef(): ProfileStats {
    this.init();
    const copy: ProfileStats = new ProfileStats();
    copy.buildsUsed = this.stats.buildsUsed;
    copy.plays = this.stats.plays;
    copy.lastAutoRefreshAt = this.stats.lastAutoRefreshAt;
    copy.lastReplaceAt = this.stats.lastReplaceAt;
    copy.lastReplacedWords = this.stats.lastReplacedWords.slice();
    return copy;
  }

  /**
   * 解析本次建池要用的关键词
   *
   * 纯函数 {@link resolveKeywords} 做合并，这里只负责「用了就记一次」：
   * B 的淡出按 buildsUsed 推进，所以要落盘（否则重启后淡出从头开始）。
   */
  resolveKeywords(policy: KeywordPolicy, computed: string[], now: number): KeywordResolution {
    this.init();
    const resolution: KeywordResolution = resolveKeywords(this.keywords, this.stats.buildsUsed,
      policy, computed, now);
    // 只有在真的把用户词用进本次建池时才推进 B 的淡出计数；
    // 已过期 / 已淡出到 0 的建池不该继续消耗「使用次数」
    if (resolution.userKept > 0) {
      this.stats.buildsUsed += 1;
      this.persist();
    }
    return resolution;
  }

  /**
   * 同步「听满 30 秒的播放总数」
   *
   * 以前这里是 `notePlayed()` 在探索页收尾时 +1，导致统计只覆盖心动页、
   * 已收藏的歌还被跳过。现在事实源是 ListenLog（全 App 流水），
   * 由 HeartRadio 在每次收听收尾时把总数推进来，画像只存这个镜像值。
   */
  /** 记一次「听满 30 秒」的播放（全 App 收尾时调用，累计值） */
  addPlay(): void {
    this.init();
    if (!this.booted) {
      return;
    }
    this.stats.plays += 1;
    this.persist();
  }

  /**
   * 用历史流水做一次性基线（升级/首次接入时把已有播放补上）
   *
   * 只升不降：ListenLog 只保留最近 1000 条，counted 是滚动值，
   * 不能让画像里的累计播放数跟着回落；重置过画像（plays=0）也不回填。
   */
  raisePlaysTo(count: number): void {
    this.init();
    if (!this.booted || this.stats.plays <= 0) {
      return;
    }
    if (count > this.stats.plays) {
      this.stats.plays = count;
      this.persist();
    }
  }

  /** 自动重算的限流：距上次成功 ≥ 24 小时才允许 */
  canAutoRefreshNow(now: number): boolean {
    this.init();
    return this.stats.lastAutoRefreshAt === 0
      || now - this.stats.lastAutoRefreshAt >= AUTO_REFRESH_MIN_MS;
  }

  markAutoRefreshDone(now: number): void {
    this.init();
    this.stats.lastAutoRefreshAt = now;
    this.persist();
  }

  // ------------------------------------------------------------------ 配置同步

  /**
   * 导出成一段 JSON（配置同步用）
   *
   * `savedAt` 必须用「画像最后一次真正落盘的时间」，不能每次导出都取 `Date.now()`：
   * 配置同步的指纹里包含这段 JSON，如果每次导出时间戳都变，本机指纹就永远和上次同步
   * 记下的不一致 —— 自动同步会每轮都判定「本机有改动」，没完没了地上传。
   */
  exportJson(): string {
    this.init();
    const savedAt: number = this.savedAt();
    const data: ProfileStoreData = buildProfileData(this.profile.snapshot(), this.keywords,
      this.desc, this.stats, savedAt);
    try {
      return JSON.stringify(data);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'export failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  /** 本机画像最后保存时间（0 = 没有画像） */
  savedAt(): number {
    this.init();
    const data: ProfileStoreData | null = this.store.currentSnapshot();
    const stored: number = data === null || data.savedAt === undefined ? 0 : data.savedAt;
    return stored > this.lastPersistedAt ? stored : this.lastPersistedAt;
  }

  /**
   * 配置恢复前的预校验：画像 JSON 能不能解析
   *
   * 恢复是「先设置、再画像」的两步；如果画像那份是坏的，应该在写设置之前就拒绝，
   * 否则会留下「新设置 + 旧画像」的半恢复状态。
   */
  validateImport(text: string): boolean {
    return parseProfileData(text) !== null;
  }

  /**
   * 从网盘配置恢复画像
   *
   * @param text 画像 JSON
   * @param remoteExportedAt 网盘配置的 exportedAt（毫秒）
   * @returns 是否真的恢复（本机画像更新时保留本机，返回 false）
   */
  importJson(text: string, remoteExportedAt: number): boolean {
    this.init();
    /*
     * 必须走 parseProfileData：v3 及更老的备份里 `heartProfile` 是一份**裸快照**
     * （{dim, taste, ...}，没有 schema），直接当成 v2 用会出现「文件写进去了、画像没恢复」。
     */
    const data: ProfileStoreData | null = parseProfileData(text);
    if (data === null) {
      hilog.warn(DOMAIN, TAG, 'import failed: bad json');
      return false;
    }
    const localSavedAt: number = this.savedAt();
    /*
     * 新旧判定：比的是**画像自己的 savedAt**，不是网盘配置的 exportedAt。
     *
     * 反例（旧写法）：另一台设备三天没听，今天刚上传过一次配置 —— exportedAt 很新，
     * 但里面的画像是三天前的。只看 exportedAt 会把它当成「更新的」，把本机今天
     * 听出来的口味盖掉。exprotedAt 只作为老文件缺 savedAt 时的兜底。
     */
    const remoteSavedAt: number = data.savedAt === undefined ? 0 : data.savedAt;
    const remoteBasis: number = remoteSavedAt > 0 ? remoteSavedAt : remoteExportedAt;
    if (localSavedAt > 0 && remoteBasis > 0 && localSavedAt > remoteBasis) {
      hilog.info(DOMAIN, TAG, '本机画像比网盘新（local %{public}d > remote %{public}d），保留本机',
        localSavedAt, remoteBasis);
      return false;
    }
    const ok: boolean = this.store.restoreFromBackup(data);
    if (ok) {
      this.applyStored(data, false);
    }
    return ok;
  }

  // ------------------------------------------------------------------ 内部

  /** 把落盘对象灌进内存（不触发落盘） */
  private applyStored(data: ProfileStoreData, persist: boolean): void {
    const snapshot: HeartProfileSnapshot | null = data.profile === undefined ? null : data.profile;
    if (snapshot !== null && snapshot.dim === this.profile.dimension) {
      this.profile.restore(snapshot);
    }
    const kw = data.keywords;
    this.keywords = new HeartKeywordState();
    if (kw !== undefined) {
      this.keywords.user = kw.user === undefined ? [] : kw.user.slice();
      this.keywords.userAt = kw.userAt === undefined ? 0 : kw.userAt;
      this.keywords.cloud = kw.cloud === undefined ? [] : kw.cloud.slice();
      this.keywords.cloudDims = {};
      if (kw.cloudDims !== undefined) {
        for (const key of Object.keys(kw.cloudDims)) {
          if (Array.isArray(kw.cloudDims[key])) {
            this.keywords.cloudDims[key] = kw.cloudDims[key].slice();
          }
        }
      }
      this.keywords.cloudItems = kw.cloudItems === undefined || !Array.isArray(kw.cloudItems)
        ? [] : kw.cloudItems.slice();
      this.keywords.cloudAt = kw.cloudAt === undefined ? 0 : kw.cloudAt;
      this.keywords.cloudProfilePlays = kw.cloudProfilePlays === undefined ? 0 : kw.cloudProfilePlays;
      this.keywords.cloudProfileDesc = kw.cloudProfileDesc === undefined ? '' : kw.cloudProfileDesc;
      this.keywords.cloudProfileVersion = kw.cloudProfileVersion === undefined ? ''
        : kw.cloudProfileVersion;
    }
    const st = data.stats;
    this.stats = new ProfileStats();
    if (st !== undefined) {
      this.stats.buildsUsed = st.buildsUsed === undefined ? 0 : st.buildsUsed;
      this.stats.plays = st.plays === undefined ? 0 : st.plays;
      this.stats.lastAutoRefreshAt = st.lastAutoRefreshAt === undefined ? 0 : st.lastAutoRefreshAt;
      this.stats.lastReplaceAt = st.lastReplaceAt === undefined ? 0 : st.lastReplaceAt;
      this.stats.lastReplacedWords = st.lastReplacedWords === undefined ? [] : st.lastReplacedWords.slice();
    }
    this.desc = data.desc === undefined ? '' : data.desc;
    if (persist) {
      this.persist();
    }
  }

  /** 画像变了：只标脏，1.5 秒后由 Store 生成快照并原子写（见 ProfileStore.saveDeferred） */
  private persist(): void {
    if (!this.store.ready) {
      return;
    }
    this.lastPersistedAt = Date.now();
    this.store.saveDeferred((): ProfileStoreData => buildProfileData(this.profile.snapshot(),
      this.keywords, this.desc, this.stats, this.lastPersistedAt));
  }
}
