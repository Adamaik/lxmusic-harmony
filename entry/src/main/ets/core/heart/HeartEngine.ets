/**
 * 心动模式 · 推荐引擎
 *
 * 一条闭环：
 *
 *   全库编码 → 组装查询（K 个长期兴趣 + 1 个短期向量）→ 对每首候选取 max 余弦
 *   → 加记账分（口味 / 亲和 / 新歌 / UCB）→ ε 探索 → 播出
 *   → observe() 用 ListenLog 的真实时长回写画像 → 下一首
 *
 * 刻意**没有**的东西（都是 heartbeat_ondevice 实测否决的）：
 *   - 序列模型（GRU4Rec）：真实行为上负收益，权重置 0；
 *   - DIN 排序器：与零成本「最近一首余弦」打平，端到端 R@10 还被召回上限压住；
 *   - 端侧梯度更新：全参微调灾难性遗忘，从零训练长不起来。
 * 于是整条链路是纯算术，没有推理框架、没有模型文件、没有 NAPI。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  FB_SKIP,
  HeartDoc,
  HeartItem,
  HeartOptions,
  HeartPick,
  HeartWeights,
  HEART_DIM,
  coverPenalty
} from './HeartTypes';
import { cosine, HeartEncoder, normalizeText } from './HeartEncoder';
import { artistLinks } from './HeartArtistLinks';
import { EmptyProfileView, ProfileSink, ProfileView } from './ProfileTypes';
import {
  bestCosine,
  bestQueryIndex,
  longTermQueries,
  shortTermVector,
  HeartQueries,
  seedQueries
} from './HeartInterest';
import { RecentSample, RecentVectorResult, sampleOfFeedback, weightedRecentVector } from './RecentInterest';
import { DiversityQuota, newSongTarget } from './HeartDiversity';

const MS_PER_DAY: number = 86400000;
/** recentIds 的记忆长度：只用来做「最近 N 首 / N 个艺人」的排除，不需要很长 */
const RECENT_MAX: number = 200;
/**
 * 每编码多少首让一次事件循环
 *
 * 真机上出现过 ppfreeze THREAD_BLOCK_3S：进探索页时同步编码一千多首向量，
 * 主线程被占满三秒以上，系统直接判定「应用无响应」。切成小片、每片之间让出
 * 一次事件循环，界面就能保持响应（编码总量不变，只是摊开）。
 */
const ENCODE_SLICE: number = 8;

/** 粗筛窗口：候选数超过它就先按多兴趣余弦筛一遍，再只对这批精排 */
const SHORTLIST: number = 800;
/** MMR 多样性惩罚系数：0.35 = 「宁可比最高分低 0.35，也别和已选的太像」 */
const MMR_LAMBDA: number = 0.35;
/** MMR 候选窗口：只在分数最高的这么多首里做多样性挑选（全量做太贵） */
const MMR_WINDOW: number = 150;

/** 粗筛中间结果（ArkTS 的对象字面量要显式类，不能用匿名结构） */
function titleScript(name: string): string {
  if (/[ぁ-ヿ]/.test(name)) { return 'kana'; }
  if (/[가-힣]/.test(name)) { return 'hangul'; }
  if (/[一-鿿]/.test(name)) { return 'han'; }
  if (/[a-zA-Z]/.test(name)) { return 'latin'; }
  return '';
}

function scriptDistribution(values: string[]): Map<string, number> {
  const shares = new Map<string, number>();
  for (const value of values) {
    const script = titleScript(value);
    if (script.length > 0) {
      shares.set(script, (shares.get(script) ?? 0) + 1 / values.length);
    }
  }
  return shares;
}

class DotPair {
  item: HeartItem;
  dot: number;

  constructor(item: HeartItem, dot: number) {
    this.item = item;
    this.dot = dot;
  }
}

export class HeartEngine {
  private options: HeartOptions;
  private encoder: HeartEncoder;
  /**
   * 画像只读视图（画像的唯一写者是 ProfileService，这里永远拿不到写方法）
   *
   * 默认是空视图：单测里 `new HeartEngine()` 不依赖沙箱、也不改任何画像。
   */
  private profileView: ProfileView = new EmptyProfileView();
  /** 画像写入通道；null = 纯会话模式（单测 / 画像服务尚未就绪） */
  private profileSink: ProfileSink | null = null;
  private weights: HeartWeights;
  private items: HeartItem[] = [];
  private byId: Map<string, HeartItem> = new Map<string, HeartItem>();
  /** 会话历史向量（只进不打分的「听过的」；跳过的歌不进，免得污染兴趣） */
  private history: Float32Array[] = [];
  private historyIds: string[] = [];
  /** 最近的条目 id（新 → 旧方向追加） */
  private recentIds: string[] = [];
  /** 冷启动种子向量 */
  private seedVectors: Float32Array[] = [];
  private rngState: number = 20261026;
  /** 会话序列打分钩子（P2：item2vec 嵌入相似度；没训练时为 null，整项按 0 处理） */
  private seqScorer: ((doc: HeartDoc) => number) | null = null;
  /** 情境偏好打分钩子（由 HeartRadio 注入 ProfileService.contextBonus；只读） */
  private contextScorer: ((doc: HeartDoc) => number) | null = null;
  /** 独立风味软种子层打分钩子（由 HeartRadio 注入 FlavorSeeds 匹配；只读） */
  private flavorScorer: ((doc: HeartDoc) => number) | null = null;
  /**
   * 近期兴趣：与 history 分开保存的「向量 + 时间戳 + 行为权重」
   *
   * history 仍是长期兴趣（KMeans 的底）；这里只用于合成「近期在听」查询。
   */
  private recentVectors: Float32Array[] = [];
  private recentSamples: RecentSample[] = [];
  /** 最近一次构建用户表示时的近期兴趣诊断（不含用户内容） */
  private lastRecentConfidence: number = 0;
  private lastRecentUsed: number = 0;
  private lastRecentFallback: boolean = true;
  /** 打分榜缓存（成批出歌时复用；画像/库/历史一变就作废） */
  private cachedBoard: HeartPick[] | null = null;


  constructor(options?: HeartOptions) {
    this.options = options === undefined ? new HeartOptions() : options;
    this.encoder = new HeartEncoder(this.options.dim);
    this.weights = new HeartWeights();
    this.weights.eps = this.options.eps;
    this.rngState = this.options.seed >>> 0;
  }

  /**
   * 注入画像视图（只读）与写入通道
   *
   * HeartRadio 在构造时注入：view = ProfileService.view()，sink = FeedbackService。
   * 两个都不注入时引擎仍然能跑（纯内容相似 + 热度兜底），单测就是这么用的。
   */
  setProfileAccess(view: ProfileView, sink: ProfileSink | null): void {
    this.profileView = view;
    this.profileSink = sink;
    this.invalidateBoard();
  }

  // ------------------------------------------------------------------ 装载

  get librarySize(): number {
    return this.items.length;
  }

  get historyLength(): number {
    return this.history.length;
  }

  get seedSize(): number {
    return this.seedVectors.length;
  }

  /** 换权重（调试面板 / 单测用；线上权重暂时固定） */
  weightsRef(): HeartWeights {
    return this.weights;
  }

  /**
   * 外部灌入一条偏好（导入的 QQ 歌单 / 收藏）
   *
   * 与 `observe(FB_LIKE)` 的区别：强度可控、不进历史队列、不影响「最近听过」的排除，
   * 因为它表达的是「我喜欢这类」，不是「我刚听了这首」。
   */
  absorbDoc(doc: HeartDoc, weight: number): void {
    const vec: Float32Array = this.encoder.encode(doc);
    const sink: ProfileSink | null = this.profileSink;
    if (sink !== null) {
      sink.onAbsorb(doc, vec, weight);
    }
    this.invalidateBoard();
  }

  /**
   * 挂上「会话序列相似度」打分器（P2）
   *
   * 传 null 表示没有序列模型（记录太少 / 还没训），打分时整项按 0 处理，
   * 排序退化成 P1 的内容相似 —— 不会因为缺模型把推荐搞崩。
   */
  setSeqScorer(scorer: ((doc: HeartDoc) => number) | null): void {
    this.seqScorer = scorer;
    // 序列项参与打分：换了打分器，旧榜上的 score 已经不对
    this.invalidateBoard();
  }

  /** 注入情境偏好打分钩子（只读；传 null 关闭） */
  setContextScorer(scorer: ((doc: HeartDoc) => number) | null): void {
    this.contextScorer = scorer;
    this.invalidateBoard();
  }

  /** 注入风味软种子打分钩子（只读；传 null 关闭） */
  setFlavorScorer(scorer: ((doc: HeartDoc) => number) | null): void {
    this.flavorScorer = scorer;
    this.invalidateBoard();
  }

  /** 探索 / 保守护栏：新歌比例、年代/专辑占比上限（传 0 关闭对应限制） */
  setBatchPolicy(newSongRatio: number, eraMaxShare: number, albumMaxShare: number): void {
    this.options.newSongRatio = newSongRatio > 0 ? Math.min(1, newSongRatio) : 0;
    this.options.eraMaxShare = eraMaxShare > 0 ? Math.min(1, eraMaxShare) : 0;
    this.options.albumMaxShare = albumMaxShare > 0 ? Math.min(1, albumMaxShare) : 0;
  }

  /** 诊断：最近一次用户表示的近期兴趣置信度 / 条数 / 是否回退 */
  recentDiagnostics(): string {
    return 'confidence=' + this.lastRecentConfidence.toFixed(3) + ' used=' + this.lastRecentUsed
      + ' fallback=' + (this.lastRecentFallback ? 1 : 0);
  }

  dimension(): number {
    return this.options.dim;
  }

  /** 装载全库：一次 fit IDF + 逐曲编码。库里几千首时整体 < 100ms */
  setLibrary(docs: HeartDoc[]): void {
    this.encoder.fit(docs);
    const items: HeartItem[] = [];
    const map: Map<string, HeartItem> = new Map<string, HeartItem>();
    for (let i = 0; i < docs.length; i++) {
      const doc: HeartDoc = docs[i];
      const item: HeartItem = new HeartItem(doc, this.encoder.encode(doc));
      items.push(item);
      map.set(doc.id, item);
    }
    this.items = items;
    this.byId = map;
    // 种子如果正好在库里，用新编码覆盖旧向量
    if (this.seedVectors.length > 0 && this.seedDocs.length > 0) {
      this.encodeSeeds(this.seedDocs);
    }
    this.invalidateBoard();
  }

  /**
   * 增量入库（刷新候选池时用）
   *
   * 只给「库里没有的歌」编码，老歌只更新元信息（新鲜度 / 收藏 / 播放次数）——
   * 刷新时八成的候选是重复的，全量重编码一千多首要一秒，正好卡在用户翻页那一下。
   *
   * 注意：**不重拟合 IDF**。新词按老 IDF 加权，略不精确，但换来「刷新不卡」；
   * 池子整个换掉（库太大时 HeartRadio 会强制全量）再重新拟合。
   *
   * @returns 真正新增的条数
   */
  syncLibrary(docs: HeartDoc[]): number {
    if (this.items.length === 0) {
      this.setLibrary(docs);
      return docs.length;
    }
    let added: number = 0;
    for (let i = 0; i < docs.length; i++) {
      const doc: HeartDoc = docs[i];
      const existing: HeartItem | undefined = this.byId.get(doc.id);
      if (existing !== undefined) {
        existing.doc.freshBoost = doc.freshBoost;
        existing.doc.fromCollectedPlaylist = doc.fromCollectedPlaylist;
        existing.doc.recallOrigin = doc.recallOrigin;
        existing.doc.liked = doc.liked;
        existing.doc.plays = doc.plays;
        continue;
      }
      const item: HeartItem = new HeartItem(doc, this.encoder.encode(doc));
      this.items.push(item);
      this.byId.set(doc.id, item);
      added += 1;
    }
    // 元信息变了（新鲜度/收藏），旧的打分榜不能再用
    this.invalidateBoard();
    return added;
  }

  /** 让出一次事件循环（分片编码用） */
  private static yieldToUi(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, 0);
    });
  }

  /**
   * 分片全量建库（异步版 setLibrary）
   *
   * 语义与 setLibrary 一致，只是把编码拆成 {@link ENCODE_SLICE} 首一片，
   * 片与片之间让出事件循环 —— 避免一次阻塞主线程 3 秒触发 appfreeze。
   */
  async setLibraryAsync(docs: HeartDoc[]): Promise<void> {
    this.encoder.fit(docs);
    this.items = [];
    this.byId = new Map<string, HeartItem>();
    for (let i = 0; i < docs.length; i++) {
      const doc: HeartDoc = docs[i];
      const item: HeartItem = new HeartItem(doc, this.encoder.encode(doc));
      this.items.push(item);
      this.byId.set(doc.id, item);
      if ((i + 1) % ENCODE_SLICE === 0) {
        await HeartEngine.yieldToUi();
      }
    }
    if (this.seedVectors.length > 0 && this.seedDocs.length > 0) {
      this.encodeSeeds(this.seedDocs);
    }
    this.invalidateBoard();
  }

  /** 分片增量入库（异步版 syncLibrary） */
  async syncLibraryAsync(docs: HeartDoc[]): Promise<number> {
    if (this.items.length === 0) {
      await this.setLibraryAsync(docs);
      return docs.length;
    }
    let added: number = 0;
    let encoded: number = 0;
    for (let i = 0; i < docs.length; i++) {
      const doc: HeartDoc = docs[i];
      const existing: HeartItem | undefined = this.byId.get(doc.id);
      if (existing !== undefined) {
        existing.doc.freshBoost = doc.freshBoost;
        existing.doc.fromCollectedPlaylist = doc.fromCollectedPlaylist;
        existing.doc.recallOrigin = doc.recallOrigin;
        existing.doc.liked = doc.liked;
        existing.doc.plays = doc.plays;
        continue;
      }
      const item: HeartItem = new HeartItem(doc, this.encoder.encode(doc));
      this.items.push(item);
      this.byId.set(doc.id, item);
      added += 1;
      encoded += 1;
      if (encoded % ENCODE_SLICE === 0) {
        await HeartEngine.yieldToUi();
      }
    }
    this.invalidateBoard();
    return added;
  }

  /** 冷启动种子（收藏前 N 首 / 最近听过的几首 / 用户手选） */
  private artistScriptShare: Map<string, number> = new Map<string, number>();
  private albumScriptShare: Map<string, number> = new Map<string, number>();
  private scriptShare: Map<string, number> = new Map<string, number>();
  private linkedArtists: Map<string, number> = new Map<string, number>();
  private seedDocs: HeartDoc[] = [];

  setSeeds(docs: HeartDoc[]): void {
    this.scriptShare = scriptDistribution(docs.map((doc: HeartDoc): string => doc.name));
    this.artistScriptShare = scriptDistribution(docs.map((doc: HeartDoc): string => doc.singer));
    this.albumScriptShare = scriptDistribution(docs.map((doc: HeartDoc): string => doc.album));
    this.linkedArtists = artistLinks(docs.map((doc: HeartDoc): string => doc.singer));
    this.seedDocs = docs;
    this.encodeSeeds(docs);
    this.invalidateBoard();
  }

  private encodeSeeds(docs: HeartDoc[]): void {
    const vecs: Float32Array[] = [];
    for (let i = 0; i < docs.length; i++) {
      const item: HeartItem | undefined = this.byId.get(docs[i].id);
      vecs.push(item === undefined ? this.encoder.encode(docs[i]) : item.vec);
    }
    this.seedVectors = vecs;
    // 种子锚点属于画像：交给 sink（FeedbackService → ProfileService），引擎只留会话副本
    const sink: ProfileSink | null = this.profileSink;
    if (sink !== null) {
      sink.onSeeds(vecs);
    }
  }

  /**
   * 用本地历史初始化「当前兴趣」
   *
   * 这是画像的唯一入口：ListenLog 的最近播放 / 收藏 / 本地曲库元数据，编码成向量后
   * 直接构成会话历史，供多兴趣（K 类 + 短期）使用。候选池里的歌不参与画像 ——
   * 候选池只用来打分。
   */
  setHistory(docs: HeartDoc[]): void {
    this.history = [];
    this.historyIds = [];
    for (let i = 0; i < docs.length; i++) {
      const doc: HeartDoc = docs[i];
      const item: HeartItem | undefined = this.byId.get(doc.id);
      const vec: Float32Array = item === undefined ? this.encoder.encode(doc) : item.vec;
      this.history.push(vec);
      this.historyIds.push(doc.id);
    }
    if (this.history.length > this.options.historyMax) {
      this.history = this.history.slice(this.history.length - this.options.historyMax);
      this.historyIds = this.historyIds.slice(this.historyIds.length - this.options.historyMax);
    }
    this.invalidateBoard();
  }

  /**
   * 装近期兴趣（带时间戳与行为权重的逐次收听）
   *
   * 与 setHistory 的区别：history 是「长期兴趣」的 KMeans 底料（去重后的歌），
   * 这里保留每一次收听的时间与行为权重，用于合成「最近在听」查询。
   * 两条序列的索引一一对应，按旧 → 新传入。
   */
  setRecentHistory(docs: HeartDoc[], samples: RecentSample[]): void {
    this.recentVectors = [];
    this.recentSamples = [];
    const count: number = Math.min(docs.length, samples.length);
    for (let i = 0; i < count; i++) {
      const doc: HeartDoc = docs[i];
      const item: HeartItem | undefined = this.byId.get(doc.id);
      const vec: Float32Array = item === undefined ? this.encoder.encode(doc) : item.vec;
      this.recentVectors.push(vec);
      this.recentSamples.push(samples[i]);
    }
    this.lastRecentConfidence = 0;
    this.lastRecentUsed = 0;
    this.lastRecentFallback = true;
    this.invalidateBoard();
  }

  // ------------------------------------------------------------------ 推荐

  /** 下一首；库里没有可推的就返回 null（调用方决定兜底） */
  nextTrack(excludeIds?: Set<string>, excludeArtists?: Set<string>): HeartPick | null {
    if (this.items.length === 0) {
      return null;
    }
    const queries: HeartQueries = this.buildUserQueries();
    if (queries.isEmpty()) {
      return this.popularityPick(excludeIds, excludeArtists);
    }
    const board: HeartPick[] = this.scoreBoard(queries, excludeIds, excludeArtists);
    if (board.length === 0) {
      return this.popularityPick(excludeIds, excludeArtists);
    }
    let pick: HeartPick = board[0];
    // ε-greedy：给一点随机，防止越听越窄。只在榜单靠前的几十首里挑，
    // 不是全库乱抽 —— 随机也要有点道理。
    if (this.nextRandom() < this.weights.eps) {
      const idx: number = Math.floor(this.nextRandom() * Math.min(board.length, 30));
      pick = board[idx];
      pick.explore = true;
    }
    return pick;
  }

  /**
   * 打分榜：候选 → 分项 → 按总分降序
   *
   * 两段式（与研究仓库同构）：候选超过 {@link SHORTLIST} 时先用「多兴趣最大余弦」
   * 粗筛，再只对粗筛出来的这批复算全部特征。
   *
   * 池子扩到两千多首后粗筛窗口从 400 提到 800：粗筛本身是 O(池 × 兴趣数) 的纯点积，
   * 比精排便宜一个量级，放宽一倍只是多几百次乘加，却能让长尾歌真的有机会进精排。
   */
  private scoreBoard(queries: HeartQueries, excludeIds?: Set<string>,
    excludeArtists?: Set<string>): HeartPick[] {
    let pool: HeartItem[] = this.candidates(excludeIds, excludeArtists);
    if (pool.length === 0) {
      return [];
    }
    if (pool.length > SHORTLIST) {
      const coarse: DotPair[] = [];
      for (let i = 0; i < pool.length; i++) {
        coarse.push(new DotPair(pool[i], bestCosine(queries.queries, pool[i].vec)));
      }
      coarse.sort((a: DotPair, b: DotPair) => b.dot - a.dot);
      pool = [];
      for (let i = 0; i < coarse.length && i < SHORTLIST; i++) {
        pool.push(coarse[i].item);
      }
    }
    // 有效口味向量整轮只算一次（混锚点 + 归一化，逐候选重算就是几千次分配）
    const tasteVec: Float32Array | null = this.profileView.effectiveTaste();
    const board: HeartPick[] = [];
    for (let i = 0; i < pool.length; i++) {
      board.push(this.scoreOf(pool[i], queries, false, tasteVec));
    }
    board.sort((a: HeartPick, b: HeartPick) => b.score - a.score);
    return board;
  }

  /**
   * 带缓存的打分榜（成批出歌用）
   *
   * 一批出 4 首、连滑几屏，画像没变时分项得分完全一样 —— 每批都重算一遍全池纯属浪费。
   * 缓存**不含 excludeIds**（每次出的歌不同，排除集一直在变），由选批逻辑在 `used`
   * 里过滤；画像/库/历史一变就整体作废（见 invalidateBoard）。
   */
  private cachedScoredBoard(queries: HeartQueries): HeartPick[] {
    if (this.cachedBoard === null) {
      this.cachedBoard = this.scoreBoard(queries);
    }
    return this.cachedBoard;
  }

  /**
   * 画像或候选库变了：缓存的打分榜作废
   *
   * 公开给 HeartRadio：标签回填后也要作废一次，否则下一批还是旧权重。
   */
  invalidateBoard(): void {
    this.cachedBoard = null;
  }

  /** 用户表示：有历史就用历史；没有就用种子分簇；再没有返回空（走热度兜底） */
  private buildUserQueries(): HeartQueries {
    if (this.history.length > 0) {
      const out: HeartQueries = longTermQueries(this.history, this.options.dim, this.options.k);
      this.appendRecentQuery(out);
      if (this.recentVectors.length === 0) {
        // 没有带时间戳的流水（老数据 / 单测）：退回旧的按序位衰减，保证有近期查询
        const shortVec: Float32Array | null = shortTermVector(this.history, this.options.shortWindow,
          this.options.shortDecay, this.options.dim);
        if (shortVec !== null) {
          out.queries.push(shortVec);
          out.labels.push('最近在听');
        }
      }
      if (!out.isEmpty()) {
        return out;
      }
    }
    if (this.recentVectors.length > 0) {
      // 长期历史为空但近期有记录：用近期向量做长期兜底，再附近期查询
      const out: HeartQueries = longTermQueries(this.recentVectors, this.options.dim, this.options.k);
      this.appendRecentQuery(out);
      if (!out.isEmpty()) {
        return out;
      }
    }
    if (this.seedVectors.length > 0) {
      return seedQueries(this.seedVectors, this.options.dim, this.options.k);
    }
    return new HeartQueries();
  }

  /**
   * 把带时间戳/行为权重的近期查询附到长期兴趣后面
   *
   * 置信度不足时记 fallback 并**不加**这条查询：宁可只用长期兴趣，
   * 也不让一两条短播放把「最近在听」带偏（见 RecentInterest）。
   */
  private appendRecentQuery(out: HeartQueries): void {
    if (this.recentVectors.length === 0) {
      this.lastRecentConfidence = 0;
      this.lastRecentUsed = 0;
      this.lastRecentFallback = true;
      return;
    }
    const result: RecentVectorResult = weightedRecentVector(this.recentVectors, this.recentSamples,
      this.options.dim, Date.now(), this.options.recentHalfLifeMs,
      this.options.recentMinConfidence, this.options.recentMaxAgeMs);
    this.lastRecentConfidence = result.confidence;
    this.lastRecentUsed = result.used;
    this.lastRecentFallback = result.fallback;
    if (result.vec !== null && !result.fallback) {
      out.queries.push(result.vec);
      out.labels.push('近期在听');
    }
  }

  /**
   * 成批出歌（探索页一屏一批用）
   *
   * 一次性给 N 首，批内不重复、不连推同一艺人。「批」本身不写画像 ——
   * 只有真正播过（observe）才算一次收听，否则刷几下就把历史污染了。
   */
  nextBatch(count: number, excludeIds?: Set<string>): HeartPick[] {
    const t0: number = Date.now();
    const picks: HeartPick[] = [];
    if (this.items.length === 0) {
      return picks;
    }
    // 用户表示与打分榜一整个批次只算一次：一批里画像不变，逐首重算是纯浪费
    const queries: HeartQueries = this.buildUserQueries();
    if (queries.isEmpty()) {
      // 没有任何用户表示（连种子都没有）：按热度兜底，但同样要保证批内不重复
      const originCounts = new Map<string, number>();
      const usedIds: Set<string> = new Set<string>();
      excludeIds?.forEach((id: string) => { usedIds.add(id); });
      const usedArtists: Set<string> = new Set<string>();
      for (let i = 0; i < count; i++) {
        const pick: HeartPick | null = this.popularityPick(usedIds, usedArtists, i % 2 === 0, originCounts);
        if (pick === null || pick.item === null) {
          break;
        }
        picks.push(pick);
        const origin = pick.item.doc.recallOrigin;
        originCounts.set(origin, (originCounts.get(origin) ?? 0) + 1);
        usedIds.add(pick.item.doc.id);
        usedArtists.add(pick.item.artistKey);
      }
      return picks;
    }
    const board: HeartPick[] = this.cachedScoredBoard(queries);
    const used: Set<string> = new Set<string>();
    const usedArtists: Set<string> = new Set<string>();
    if (excludeIds !== undefined) {
      excludeIds.forEach((id: string) => {
        used.add(id);
      });
    }
    /*
     * P3：MMR 重排
     *
     * 原来只是「分数降序 + 一位艺人一首」，同一类歌（同流派/同年代/强相似的翻唱）
     * 仍会挨在一起。MMR 在「分高」和「和已选的不像」之间折中：
     *   mmr = score − λ · max(与已选歌的余弦)
     * 第一轮还保持「一位艺人最多一首」；凑不满一批（库里艺人少）时第二轮放宽艺人限制。
     */
    const pickedVecs: Float32Array[] = [];
    const quota: DiversityQuota = new DiversityQuota(count, this.options.eraMaxShare,
      this.options.albumMaxShare);
    this.fillPicksMMR(board, picks, count, used, pickedVecs, true, MMR_WINDOW, quota);
    if (picks.length < count) {
      this.fillPicksMMR(board, picks, count, used, pickedVecs, false, MMR_WINDOW, quota);
    }
    /*
     * 窗口耗尽：MMR 只在前 MMR_WINDOW 名里挑，推出去的歌一多（实测 153 首左右），
     * 那个窗口里的候选全被 `used` 挡掉，于是每批都返回 0 —— 用户看到的就是
     * 「列表到 153 就刷不出来」。
     * 这里退到**全量候选**再挑一次（不再限制艺人），保证池子里还有歌就能继续出。
     */
    if (picks.length < count) {
      const before: number = picks.length;
      // 兜底：把年代 / 专辑配额一起放宽，保证池子里还有歌就能出
      this.fillPicksMMR(board, picks, count, used, pickedVecs, false, board.length, null);
      if (picks.length > before) {
        hilog.info(0x0001, 'HeartEngine', 'MMR 窗口耗尽，改从全量 %{public}d 首里补 %{public}d 首',
          board.length, picks.length - before);
      }
    }
    // ε-greedy：按设置比例把部分卡片换成榜单靠前范围内的随机候选。
    // 旧实现只在未被调用的 nextTrack() 里用 ε，探索页的 nextBatch() 实际永不探索。
    this.applyExploration(picks, board, used, quota);
    // 新歌比例下限：不足时用分数最高的新歌替换批尾的非新歌
    this.enforceNewSongFloor(picks, board, count, used);
    if (quota !== null) {
      const dropped: number = quota.droppedEraCount() + quota.droppedAlbumCount();
      if (dropped > 0) {
        hilog.info(0x0001, 'HeartEngine',
          '探索护栏：年代上限 %{public}d 首/批，专辑上限 %{public}d 首/批',
          quota.eraCapValue(), quota.albumCapValue());
      }
    }
    return picks;
  }

  /**
   * ε 探索：每张卡按 eps 概率换成随机候选（旧 nextTrack 的行为搬到批次路径）
   *
   * 只在榜单前 30 名里随机（与 old nextTrack 一致：随机也要有点道理），
   * 优先避开已在批次里的歌；若前 30 名都被占用则退到全榜找一首。
   * 被换下的歌保留在 used 里，避免同一批又把它挑回来。
   */
  private applyExploration(picks: HeartPick[], board: HeartPick[], used: Set<string>,
    quota: DiversityQuota | null): void {
    const eps: number = this.weights.eps;
    if (!(eps > 0) || picks.length === 0 || board.length === 0) {
      return;
    }
    const topWindow: number = Math.min(board.length, 30);
    for (let i = 0; i < picks.length; i++) {
      if (this.nextRandom() >= eps) {
        continue;
      }
      let chosen: HeartPick | null = this.pickRandomCandidate(board, topWindow, used, quota);
      if (chosen === null && topWindow < board.length) {
        chosen = this.pickRandomCandidate(board, board.length, used, quota);
      }
      if (chosen === null || chosen.item === null) {
        continue;
      }
      used.add(chosen.item.doc.id);
      chosen.explore = true;
      picks[i] = chosen;
    }
  }

  private pickRandomCandidate(board: HeartPick[], window: number, used: Set<string>,
    quota: DiversityQuota | null): HeartPick | null {
    if (window <= 0) {
      return null;
    }
    for (let attempt = 0; attempt < 32; attempt++) {
      const idx: number = Math.floor(this.nextRandom() * window);
      const cand: HeartPick = board[idx];
      if (cand.item === null || used.has(cand.item.doc.id)) {
        continue;
      }
      if (quota !== null && !quota.allows(cand.item.doc)) {
        continue;
      }
      return cand;
    }
    return null;
  }

  /** 新歌判定（与打分一致：新鲜度不低于 0.5 或入库时间在窗口内） */
  private isFreshPick(pick: HeartPick): boolean {
    if (pick.item === null) {
      return false;
    }
    return pick.fresh >= 0.5 || this.isFresh(pick.item.doc);
  }

  /**
   * 新歌比例下限：每批至少 N% 首来自新歌 / 新来源
   *
   * 只替换批尾的非新歌（保持靠前的高分不变），从高分到低分找未使用的新歌补位；
   * 找不到就维持原批次，不为了凑比例把歌库翻空。
   */
  private enforceNewSongFloor(picks: HeartPick[], board: HeartPick[], count: number,
    used: Set<string>): void {
    const target: number = newSongTarget(count, this.options.newSongRatio);
    if (target <= 0) {
      return;
    }
    let freshCount: number = 0;
    for (const pick of picks) {
      if (this.isFreshPick(pick)) {
        freshCount += 1;
      }
    }
    let need: number = target - freshCount;
    if (need <= 0) {
      return;
    }
    for (let i = 0; i < board.length && need > 0; i++) {
      const cand: HeartPick = board[i];
      if (cand.item === null || used.has(cand.item.doc.id) || !this.isFreshPick(cand)) {
        continue;
      }
      let replaceAt: number = -1;
      for (let j = picks.length - 1; j >= 0; j--) {
        if (!this.isFreshPick(picks[j])) {
          replaceAt = j;
          break;
        }
      }
      if (replaceAt < 0) {
        break;
      }
      picks[replaceAt] = cand;
      used.add(cand.item.doc.id);
      need -= 1;
    }
  }

  /**
   * 快速取批：**不做 MMR**，只按打分降序 + 一位艺人一首
   *
   * 用途：启动预热要 30 首填队列，用 MMR 取批实测要 1.5 秒（30 次 × 窗口内逐首算余弦），
   * 而启动时用户体验是「先有歌」，多样性可以让后面的批次去补。正常刷歌仍走 MMR。
   */
  nextBatchFast(count: number, excludeIds?: Set<string>): HeartPick[] {
    const picks: HeartPick[] = [];
    if (this.items.length === 0) {
      return picks;
    }
    const queries: HeartQueries = this.buildUserQueries();
    const board: HeartPick[] = this.cachedScoredBoard(queries);
    const used: Set<string> = new Set<string>();
    if (excludeIds !== undefined) {
      excludeIds.forEach((id: string) => {
        used.add(id);
      });
    }
    const usedArtists: Set<string> = new Set<string>();
    for (let i = 0; i < board.length && picks.length < count; i++) {
      const pick: HeartPick = board[i];
      if (pick.item === null || used.has(pick.item.doc.id)) {
        continue;
      }
      if (usedArtists.has(pick.item.artistKey)) {
        continue;
      }
      usedArtists.add(pick.item.artistKey);
      used.add(pick.item.doc.id);
      picks.push(pick);
    }
    // 凑不满就放宽艺人限制
    for (let i = 0; i < board.length && picks.length < count; i++) {
      const pick: HeartPick = board[i];
      if (pick.item === null || used.has(pick.item.doc.id)) {
        continue;
      }
      used.add(pick.item.doc.id);
      picks.push(pick);
    }
    return picks;
  }

  /** MMR 贪心选批：每次挑 `score − λ·maxSim` 最大的一首 */
  private fillPicksMMR(board: HeartPick[], picks: HeartPick[], count: number,
    used: Set<string>, pickedVecs: Float32Array[], capArtist: boolean,
    window: number = MMR_WINDOW, quota: DiversityQuota | null = null): void {
    const usedArtists: Set<string> = new Set<string>();
    for (const picked of picks) {
      if (picked.item !== null) {
        usedArtists.add(picked.item.artistKey);
      }
    }
    while (picks.length < count) {
      let best: HeartPick | null = null;
      let bestScore: number = -Infinity;
      for (let i = 0; i < board.length && i < window; i++) {
        const pick: HeartPick = board[i];
        if (pick.item === null || used.has(pick.item.doc.id)) {
          continue;
        }
        const artist: string = pick.item.artistKey;
        if (capArtist && usedArtists.has(artist)) {
          continue;
        }
        if (quota !== null && !quota.allows(pick.item.doc)) {
          continue;
        }
        let maxSim: number = 0;
        for (let v = 0; v < pickedVecs.length; v++) {
          const sim: number = cosine(pick.item.vec, pickedVecs[v]);
          if (sim > maxSim) {
            maxSim = sim;
          }
        }
        const mmr: number = pick.score - MMR_LAMBDA * maxSim;
        if (mmr > bestScore) {
          bestScore = mmr;
          best = pick;
        }
      }
      if (best === null || best.item === null) {
        return;
      }
      picks.push(best);
      used.add(best.item.doc.id);
      usedArtists.add(best.item.artistKey);
      pickedVecs.push(best.item.vec);
      if (quota !== null) {
        quota.add(best.item.doc);
      }
    }
  }

  /**
   * 候选过滤：最近听过的、拉黑的、最近几个艺人的都不进
   *
   * 分「严格」和「放宽」两档：如果严格档被筛空了（比如库里只有 5 个艺人），
   * 退回只排除最近艺人的一档；再空就只排除拉黑 —— 保证永远有得推。
   */
  private candidates(excludeIds?: Set<string>, excludeArtists?: Set<string>): HeartItem[] {
    const recent: Set<string> = new Set<string>();
    const recentStart: number = Math.max(0, this.recentIds.length - this.options.excludeRecent);
    for (let i = recentStart; i < this.recentIds.length; i++) {
      recent.add(this.recentIds[i]);
    }
    const artists: Set<string> = new Set<string>();
    const artistStart: number = Math.max(0, this.recentIds.length - this.options.excludeArtists);
    for (let i = artistStart; i < this.recentIds.length; i++) {
      const item: HeartItem | undefined = this.byId.get(this.recentIds[i]);
      if (item !== undefined) {
        artists.add(item.artistKey);
      }
    }
    if (excludeIds !== undefined) {
      excludeIds.forEach((id: string) => {
        recent.add(id);
      });
    }
    if (excludeArtists !== undefined) {
      excludeArtists.forEach((artist: string) => {
        artists.add(artist);
      });
    }
    const strict: HeartItem[] = [];
    const relaxed: HeartItem[] = [];
    for (let i = 0; i < this.items.length; i++) {
      const item: HeartItem = this.items[i];
      if (recent.has(item.doc.id)) {
        continue;
      }
      if (this.profileView.isBlacklisted(item.doc.id)) {
        continue;
      }
      if (artists.has(item.artistKey)) {
        relaxed.push(item);
        continue;
      }
      strict.push(item);
    }
    if (strict.length > 0) {
      return strict;
    }
    if (relaxed.length > 0) {
      return relaxed;
    }
    const all: HeartItem[] = [];
    for (let i = 0; i < this.items.length; i++) {
      const item: HeartItem = this.items[i];
      if (!this.profileView.isBlacklisted(item.doc.id) && !excludeIds?.has(item.doc.id)) {
        all.push(item);
      }
    }
    return all;
  }

  /** 单曲打分明细（每一项都真的参与求和，不存在「算了没用」的静默项） */
  private scoreOf(item: HeartItem, queries: HeartQueries, explore: boolean,
    tasteVec: Float32Array | null): HeartPick {
    const pick: HeartPick = new HeartPick();
    pick.item = item;
    pick.explore = explore;
    pick.dot = Math.max(-1, Math.min(1, bestCosine(queries.queries, item.vec)));
    pick.interest = bestQueryIndex(queries.queries, item.vec);
    pick.taste = tasteVec === null ? 0 : cosine(tasteVec, item.vec);
    pick.affinity = this.profileView.affinityBonus(item.doc);
    // 新歌曝光：真实入库时间命中窗口就记满 1，否则用候选来源/榜内位次推断的
    // freshBoost 兜底。平台歌 addedAt 恒为 0，没有这层兜底时整项恒为 0，
    // weights.fresh 对全网候选等于白给。
    pick.fresh = Math.max(this.isFresh(item.doc) ? 1 : 0, item.doc.freshBoost);
    pick.ucb = this.profileView.ucbBonus(item.doc.id);
    pick.seq = this.seqScorer === null ? 0 : this.seqScorer(item.doc);
    pick.context = this.contextScorer === null ? 0 : Math.max(-1, Math.min(1, this.contextScorer(item.doc)));
    pick.flavor = this.flavorScorer === null ? 0 : Math.max(0, Math.min(1, this.flavorScorer(item.doc)));
    /*
     * 播放次数 → 熟悉度：log 压缩后归一到 0~1（50 次封顶）。
     * 直接用次数会失控（听 300 遍的老歌会把所有新歌压死），log 让「1 次 vs 5 次」
     * 的差比「50 次 vs 100 次」明显得多，这也更接近人的感受。
     */
    pick.plays = Math.min(1, Math.log(item.doc.plays + 1) / Math.log(51));
    // 非原唱嫌疑：标题/歌手里的「翻唱/伴奏/Live/DJ版」等标记
    pick.cover = coverPenalty(item.doc.name, item.doc.singer);
    // 热度：QQ 歌曲收藏数 / 歌单播放量 / 榜单名次，统一在对数刻度上
    pick.popularity = item.doc.popularity;
    pick.noise = (this.nextRandom() * 2 - 1) * this.weights.noise;
    pick.artistLink = (this.linkedArtists.get(item.artistKey) ?? 0) * this.weights.artistLink;
    pick.script = (this.scriptShare.get(item.scriptName) ?? 0) * this.weights.script;
    const artistScript = this.artistScriptShare.get(item.scriptSinger) ?? 0;
    const albumScript = this.albumScriptShare.get(item.scriptAlbum) ?? 0;
    pick.contextScript = this.weights.contextScript * (artistScript + albumScript) / 2;
    pick.score = pick.contextScript + pick.script + pick.artistLink + this.weights.dot * pick.dot
      + this.weights.taste * pick.taste
      + this.weights.affinity * pick.affinity
      + (item.doc.fromCollectedPlaylist ? 0.35 : 0)
      + this.weights.fresh * pick.fresh
      + this.weights.ucb * pick.ucb
      + this.weights.seq * pick.seq
      + this.weights.plays * pick.plays
      - this.weights.cover * pick.cover
      + this.weights.pop * pick.popularity
      + this.weights.tag * item.doc.tagBoost
      + this.weights.context * pick.context
      + this.weights.flavor * pick.flavor
      + pick.noise;
    return pick;
  }

  /** 新歌：入库时间在窗口内。拿不到入库时间（0）的一律不算新歌，不编造 */
  private isFresh(doc: HeartDoc): boolean {
    if (doc.addedAt <= 0) {
      return false;
    }
    const age: number = Date.now() - doc.addedAt;
    return age >= 0 && age <= this.options.freshDays * MS_PER_DAY;
  }

  /** 无历史 / 无种子时的兜底：按本地播放次数取最热的一首（排除最近与拉黑） */
  private popularityPick(excludeIds?: Set<string>, excludeArtists?: Set<string>, preferCollected: boolean = true, originCounts?: Map<string, number>): HeartPick | null {
    if (this.items.length === 0) {
      return null;
    }
    const candidates: HeartItem[] = this.candidates(excludeIds, excludeArtists);
    if (candidates.length === 0) {
      return null;
    }
    let best: HeartItem = candidates[0];
    for (let i = 1; i < candidates.length; i++) {
      const currentCount = originCounts?.get(candidates[i].doc.recallOrigin) ?? 0;
      const bestCount = originCounts?.get(best.doc.recallOrigin) ?? 0;
      if ((candidates[i].doc.fromCollectedPlaylist === preferCollected && best.doc.fromCollectedPlaylist !== preferCollected) ||
        (candidates[i].doc.fromCollectedPlaylist === best.doc.fromCollectedPlaylist && (currentCount < bestCount ||
          (currentCount === bestCount && candidates[i].doc.plays > best.doc.plays)))) {
        best = candidates[i];
      }
    }
    const pick: HeartPick = new HeartPick();
    pick.item = best;
    pick.score = best.doc.fromCollectedPlaylist ? 0.35 : 0;
    pick.explore = false;
    return pick;
  }

  // ------------------------------------------------------------------ 反馈（会话侧记账）

  /**
   * 记录一次曝光
   *
   * 曝光计数是「推没推过」的画像状态，交给 FeedbackService 落账；引擎自己不留。
   */
  recordStart(id: string): void {
    const sink: ProfileSink | null = this.profileSink;
    if (sink !== null) {
      sink.onExposure(id);
    }
  }

  /**
   * 会话侧回写一次收听
   *
   * 这里**只动会话状态**：历史向量、最近听过、播放计数。画像（口味 / 亲和 / 黑名单）
   * 统一从这里转出去给 FeedbackService，由它乘完源系数再交给 ProfileService ——
   * 引擎不持有任何可写画像，也就不可能出现「两处各改一半」。
   *
   * 单测里没注入 sink：本方法退化成纯会话模式（用于断言历史与排队行为）。
   */
  observe(doc: HeartDoc, kind: number, weight: number = 1, recentFactor: number = 1): void {
    const item: HeartItem | undefined = this.byId.get(doc.id);
    /*
     * 不在候选库里的歌（播放器点播、队列恢复、池子被卸载后）也要能参与画像：
     * 以前 vec=null，反馈只记亲和、口味完全不动。编码本身是纯哈希，按需编一次很便宜。
     */
    const vec: Float32Array | null = item === undefined ? this.encoder.encode(doc) : item.vec;
    // 跳过的歌不进历史：否则「我不想听」会被当成「我在听这一类」
    // 太弱的播放（只听了十几秒）也不进 —— 它不足以说明用户想听这类歌
    if (vec !== null && kind !== FB_SKIP && weight >= 0.5) {
      this.history.push(vec);
      this.historyIds.push(doc.id);
      if (this.history.length > this.options.historyMax) {
        this.history.shift();
        this.historyIds.shift();
      }
      if (item !== undefined) {
        item.doc.plays += 1;
      }
    }
    this.recentIds.push(doc.id);
    if (this.recentIds.length > RECENT_MAX) {
      this.recentIds.shift();
    }
    if (vec !== null) {
      // 近期兴趣的会话侧增量：保留这一次的时间与行为权重（跳过为负）
      this.recentVectors.push(vec);
      // 近期的行为权重也要遵守源系数（如种子会话 ×0.5），但画像侧折扣仍由 FeedbackService 做
      const factor: number = recentFactor > 0 ? Math.min(1, recentFactor) : 1;
      this.recentSamples.push(sampleOfFeedback(kind, weight * factor, Date.now()));
      if (this.recentVectors.length > this.options.historyMax) {
        this.recentVectors.shift();
        this.recentSamples.shift();
      }
    }
    // 会话变了：缓存打分榜里的相似度与排除集都不再准确
    this.invalidateBoard();
    const sink: ProfileSink | null = this.profileSink;
    if (sink !== null) {
      sink.onFeedback(doc, vec, kind, weight);
    }
  }

  /** 取消喜欢（播放器里取消收藏时同步回写，不拉黑、不算跳过） */
  unlike(doc: HeartDoc): void {
    const sink: ProfileSink | null = this.profileSink;
    if (sink !== null) {
      sink.onUnlike(doc);
    }
    this.invalidateBoard();
  }

  /** 清空会话运行时状态（换种子 / 用户点「重来」）；画像由 ProfileService 独立管理，不在这里清 */
  reset(): void {
    this.history = [];
    this.historyIds = [];
    this.recentIds = [];
    this.linkedArtists.clear();
    this.scriptShare.clear();
    this.artistScriptShare.clear();
    this.albumScriptShare.clear();
    this.recentVectors = [];
    this.recentSamples = [];
    this.rngState = this.options.seed >>> 0;
    this.invalidateBoard();
  }

  // ------------------------------------------------------------------ 工具

  /** 线性同余随机：固定种子后整条链路可复现（单测依赖它，不用 Math.random） */
  private nextRandom(): number {
    this.rngState = (Math.imul(this.rngState, 1664525) + 1013904223) >>> 0;
    return this.rngState / 4294967296;
  }

  /** 供调试：当前历史里各曲 id */
  historyIdList(): string[] {
    return this.historyIds.slice();
  }

  /** 供调试：某首歌的向量（不存在返回 null） */
  vectorOf(id: string): Float32Array | null {
    const item: HeartItem | undefined = this.byId.get(id);
    return item === undefined ? null : item.vec;
  }

  /** 默认维度（供界面显示） */
  static defaultDim(): number {
    return HEART_DIM;
  }
  /** 清空候选库（画像/历史保留）：手动「卸载候选池」用 */
  clearLibrary(): void {
    this.items = [];
    this.byId = new Map<string, HeartItem>();
    this.invalidateBoard();
  }

}
