/**
 * 心动模式 · 数据门面（画像来自本地，候选来自全网，带缓存）
 *
 * 分工是硬边界：
 *   画像（本地）  ListenLog 播放历史 + 收藏 + 本地曲库元数据 → 编码成「当前兴趣」
 *   候选（全网）  HeartPool 的目录层入口 → 候选池 → 池内打分
 *
 * 进页面不用等：上次拉到的候选池落盘（HeartCache），`prepareCached()` 同步读出来
 * 立刻出歌，`refresh()` 在后台再拉一批新的替换。第一次没缓存时才需要等。
 *
 * 歌曲身份统一用「歌名 + 歌手」（HeartIdentity）：同一首不同音源视为同一首，
 * 候选池去重、收藏状态、已推荐排除都按它走。
 */

import { LxPlayer } from '../player/LxPlayer';
import { PlaySession, SongItem, songFromSearch } from '../player/PlaySession';
import { LocalMusic } from '../local/LocalMusic';
import { COUNTED_MS, ListenLog, ListenRecord, ListenSong } from '../history/ListenLog';
import { ListenTracker } from '../history/ListenTracker';
import { addFavoriteListener } from '../player/FavoriteIndex';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HeartSettings } from './HeartSettings';
import {
  FB_LIKE,
  FB_SKIP,
  HEART_PLAY_MS,
  HeartDoc,
  HeartOptions,
  HeartPick
} from './HeartTypes';
import { classifyListen, listenWeight } from './HeartFeedback';
import { HeartEngine } from './HeartEngine';
import { HeartPool, HeartPoolResult, PoolCtx } from './HeartPool';
import { artistCapAllows, balanceIndices, BalanceOptions, seedShareTarget } from './HeartGuards';
import { DiversityQuota } from './HeartDiversity';
import { aiKeywordsService, AI_MAX_KEYWORDS } from '../ai/AiKeywords';
import { KeywordPlay, KeywordProfileSummary, KeywordSelection, summarizeKeywordProfile,
  buildKeywordPrompt, parseKeywordResponse, buildKeywordCandidates, composeKeywordSelection,
  KeywordCandidate, buildKeywordSystemPrompt } from '../ai/KeywordPrompt';
import { extractTags, localKeywords } from '../ai/KeywordSource';
import { cloudChat, CloudKeywordConfig } from '../ai/CloudKeywords';
import { HeartCache } from './HeartCache';
import { HeartPoolLog } from './HeartPoolLog';
import { HeartSeen } from './HeartSeen';
import { HeartShown } from './HeartShown';
import { HeartTrace } from './HeartTrace';
import { HeartImpr } from './HeartImpr';
import { TagService } from '../tag/TagService';
import { TagStore } from '../tag/TagStore';
import { NegativeTags } from '../tag/NegativeTags';
import { TagMatcher } from '../tag/TagVocab';
import { LocalLibrary } from '../sync/LocalLibrary';
import { normalizeTag } from '../tag/TagLibrary';
import { TAG_ID_VOCAB_VERSION } from '../tag/TagIdVocab';
import { docDimTags, tagBoostByDims, tagPenaltyByDims } from './KeywordDims';
import { conditionAdjust, descFallbackMetaWords, parseDescConditions, DescCondition } from './DescConditions';
import { describeFlavorAnchors, extractFlavorAnchors, flavorScoreOfDoc, FlavorAnchor } from './FlavorSeeds';
import { ListenBehaviorLike, RecentSample, sampleOfListen } from './RecentInterest';
import { songKeyOf, songKeyOfItem } from './HeartIdentity';
import { HeartSeqModel, SEQ_GAP_MS } from './HeartSeq';
import { cosine } from './HeartEncoder';
import { fetchTxSimilarSongs } from '../music/TxRecommend';
import { LxMusicInfo } from '../music/MusicSearch';
import { ProfileService } from './ProfileService';
import { FeedbackService } from './FeedbackService';
import { KeywordMetaItem, KeywordPolicy, KeywordResolution } from './ProfileTypes';

/** 把 JSON 里的字段当字符串取（数字/字符串都兼容） */
function asStringOf(value: Object): string {
  if (value === undefined || value === null) {
    return '';
  }
  return String(value);
}

/** 一次从历史里取多少首建画像 */
const INTEREST_HISTORY: number = 200;
/** 最近听过的这几首不放进候选 */
const EXCLUDE_RECENT: number = 6;
/** 种子（锚点）最多几个 */
const SEED_MAX: number = 8;
/** 重复收听的统计窗口：7 天内听满 3 次算「重复」 */
const REPEAT_WINDOW_MS: number = 7 * 86400000;
/** 一次收藏变更超过这个数按「批量导入/恢复」处理：不逐首灌画像 */
const BULK_LIKE_LIMIT: number = 12;
/**
 * 缓存命中时的近似新鲜度：缓存不落盘 freshBoost（HeartCache 的格式不在这次改动范围内），
 * 但缓存里存的是上次**按新鲜度排好序**的池子，所以用位次还原相对新旧：池子前 25%
 * 从 CACHE_FRESH_TOP 线性衰减到 0，之后的都当不新。
 */
const CACHE_FRESH_TOP: number = 0.9;
const CACHE_FRESH_SPAN: number = 0.25;

/** 缓存池里第 index 首的近似新鲜度（见 CACHE_FRESH_TOP 的注释） */
function cacheFreshOfRank(index: number, total: number): number {
  if (total <= 0) {
    return 0;
  }
  const span: number = Math.max(1, Math.floor(total * CACHE_FRESH_SPAN));
  if (index >= span) {
    return 0;
  }
  return CACHE_FRESH_TOP * (1 - index / span);
}

/** Map 取值带缺省（ArkTS 里 Map.get 是 T | undefined，这里收口一次） */
function boostOf(map: Map<string, number>, key: string): number {
  const value: number | undefined = map.get(key);
  return value === undefined ? 0 : value;
}

/** 探索页一张卡：歌 + 推荐理由（分项来自引擎真实打分） */
export class ExploreCard {
  item: SongItem;
  pick: HeartPick;

  constructor(item: SongItem, pick: HeartPick) {
    this.item = item;
    this.pick = pick;
  }

  /** 推荐依据：给卡片底部那行小字用 */
  reason(): string {
    const parts: string[] = [];
    if (this.pick.item !== null && this.pick.item.doc.fromCollectedPlaylist) {
      parts.push('来自你收藏的歌单');
    }
    if (this.pick.artistLink > 0) {
      parts.push('与你常听的艺人出现在相同歌单');
    }
    if (this.pick.dot > 0.5) {
      parts.push('和你常听的很像');
    }
    if (this.pick.taste > 0.5) {
      parts.push('合你的口味');
    }
    if (this.pick.affinity > 0) {
      parts.push('熟悉的艺人/专辑');
    }
    if (this.pick.plays > 0.35 && this.pick.item !== null) {
      // 熟悉度：直接报真实播放次数，比「你可能喜欢」有说服力得多
      parts.push(`你听过 ${this.pick.item.doc.plays} 次`);
    }
    if (this.pick.explore) {
      parts.push('换个口味试试');
    }
    if (parts.length === 0) {
      parts.push('你可能没听过');
    }
    return parts.join(' · ');
  }
}

/** "mm:ss" → 毫秒；解析不了给 0（不编造） */
export function intervalToMs(interval: string): number {
  if (interval.length === 0) {
    return 0;
  }
  const parts: string[] = interval.split(':');
  if (parts.length !== 2) {
    return 0;
  }
  const min: number = parseInt(parts[0], 10);
  const sec: number = parseInt(parts[1], 10);
  if (Number.isNaN(min) || Number.isNaN(sec)) {
    return 0;
  }
  return (min * 60 + sec) * 1000;
}

/** 从 musicInfoJson 里尽量取专辑名：取不到就是空串（不编造） */
function albumOf(item: SongItem): string {
  if (item.musicInfoJson.length === 0) {
    return '';
  }
  try {
    const parsed: Record<string, Object> = JSON.parse(item.musicInfoJson) as Record<string, Object>;
    const value: Object | undefined = parsed.albumName;
    return typeof value === 'string' ? value as string : '';
  } catch (e) {
    return '';
  }
}

/**
 * SongItem → 算法侧的 HeartDoc
 *
 * freshBoost 必须由调用方给：平台歌没有 addedAt，新鲜度只能来自候选来源与榜内位置
 * （见 HeartPool）。画像侧的本地歌不属于候选，传 0 即可。
 */
/** SongItem.musicInfoJson 里我们关心的那几个内容特征（其它平台没有，字段可缺） */
interface SongContentMeta {
  genre?: string;
  lang?: string;
  year?: string;
}

/** 从 musicInfoJson 里抠出流派 / 语种 / 年份；抠不到就保持空串 */
function fillContentMeta(doc: HeartDoc, musicInfoJson: string): void {
  if (musicInfoJson.length === 0) {
    return;
  }
  try {
    const meta: SongContentMeta = JSON.parse(musicInfoJson) as SongContentMeta;
    if (meta.genre !== undefined) {
      doc.genre = meta.genre;
    }
    if (meta.lang !== undefined) {
      doc.lang = meta.lang;
    }
    if (meta.year !== undefined) {
      doc.year = meta.year;
    }
  } catch (e) {
    // 解析不出来就当没有：内容特征是可选项，不能因为它让整条链路失败
  }
}

function docOfItem(item: SongItem, liked: boolean, freshBoost: number): HeartDoc {
  const doc: HeartDoc = new HeartDoc();
  doc.id = item.id;
  doc.name = item.name;
  doc.singer = item.singer;
  doc.album = albumOf(item);
  doc.durationMs = intervalToMs(item.interval);
  doc.addedAt = 0;
  doc.freshBoost = freshBoost;
  doc.liked = liked;
  fillContentMeta(doc, item.musicInfoJson);
  return doc;
}

function docOfListen(song: ListenSong, liked: boolean): HeartDoc {
  const doc: HeartDoc = new HeartDoc();
  doc.id = song.id;
  doc.name = song.name;
  doc.singer = song.singer;
  doc.album = song.albumName;
  doc.durationMs = song.durationMs;
  doc.liked = liked;
  return doc;
}

/**
 * 引擎库的软上限
 *
 * 增量入库只增不删，刷一晚上会越积越多（每条 128 维向量）。超过这个数就退回全量
 * 重建：一次性付 1 秒的代价，把「已经不在候选池里的老歌」清掉。
 */
const LIBRARY_SOFT_LIMIT: number = 3000;
/** 分片粒度：每多少首让出一次事件循环（与 HeartEngine 的编码分片同量级） */
const DOC_SLICE: number = 8;
/** 画像缓存有效期：本地曲库扫描一次要几秒，10 分钟内不重复扫（切页签时会命中） */
const INTEREST_TTL_MS: number = 600000;

/**
 * 探索页的数据门面
 *
 * 使用顺序：`prepareCached()`（同步，能有多快有多快）→ `batch(n)`；
 * 同时 `refresh()` 在后台更新候选池与缓存。用户动作走 like/unlike/dislike/played。
 */
export class HeartRadio {
  /** 让出一次事件循环（分片时用） */
  private static yieldToUi(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, 0);
    });
  }

  /**
   * 引擎只读画像、经 FeedbackService 写反馈
   *
   * `buildEngine()` 在字段初始化时把 ProfileService 的只读视图与 FeedbackService 注入进去：
   * 引擎从此看不到任何写方法，反馈也只有一条出口。
   */
  private engine: HeartEngine = this.buildEngine();
  private profile: ProfileService = ProfileService.getInstance();
  private feedback: FeedbackService = FeedbackService.getInstance();

  private buildEngine(): HeartEngine {
    const engine: HeartEngine = new HeartEngine(new HeartOptions());
    engine.setProfileAccess(ProfileService.getInstance().view(), FeedbackService.getInstance());
    engine.setContextScorer((doc: HeartDoc): number =>
      this.profile.contextBonus(doc, Date.now()));
    engine.setFlavorScorer((doc: HeartDoc): number => this.flavorScoreOf(doc));
    return engine;
  }
  private docsById: Map<string, HeartDoc> = new Map<string, HeartDoc>();
  private docsByKey: Map<string, HeartDoc> = new Map<string, HeartDoc>();
  private songs: Map<string, SongItem> = new Map<string, SongItem>();
  private interestDocs: HeartDoc[] = [];
  /** 独立风味软种子层（关键词 / 自述 / 近期标签分层的维度锚点） */
  private flavorAnchors: FlavorAnchor[] = [];
  /** 风味锚点对应的画像签名（关键词 / 自述变化时在下一批前重建） */
  private flavorSignature: string = '';
  /** 上次构建打分榜时的小时/星期槽；跨时段后让情境分重新计算 */
  private lastContextSlot: string = '';
  private sessionSeed: HeartDoc | null = null;
  private consecutiveSkips: number = 0;
  /** P2：会话序列嵌入（item2vec），随播放历史增长重训 */
  private seq: HeartSeqModel = new HeartSeqModel();
  /** 刷新流水线单飞标记（两阶段都跑完才释放） */
  private refreshing: boolean = false;
  /** 全局收听/收藏事件是否已接入（initFeedback 幂等） */
  private feedbackWired: boolean = false;
  /** 上次重建画像的时刻（配合 INTEREST_TTL_MS 做缓存） */
  private interestAt: number = 0;
  /** 上次写缓存时刻（节流用） */
  private lastCacheSaveAt: number = 0;

  /**
   * 换种子（当前播放的歌 / 发现相似）
   *
   * @param seedSession 是否开启「种子会话」折扣。只有显式的「以歌找歌」才开：
   *   喜欢一首歌也会顺带换种子，但那次是正常收听，不该让后面 6 小时的反馈都打五折。
   */
  setSessionSeed(item: SongItem, seedSession: boolean = true): void {
    this.sessionSeed = docOfItem(item, this.isLiked(item), 0);
    this.consecutiveSkips = 0;
    if (this.ready) { this.engine.setSeeds([this.sessionSeed]); }
    if (seedSession) {
      // 种子会话：6 小时内从这批种子周边出来的反馈按 ×0.5 记（见 FeedbackService）
      this.feedback.beginSeedSession();
    }
  }

  /**
   * 接上全局收听与收藏事件（EntryAbility.onCreate 里调一次）
   *
   * 以前画像只统计探索页卡片：从搜索 / 歌单 / 本地播的歌不进画像，
   * 已收藏的歌还会被 finishListen 开头直接 return。现在事实源是 ListenTracker
   * 的全 App 流水 + PlaySession 的收藏变更，画像不再依赖某个页面是否在前台。
   */
  initFeedback(): void {
    if (this.feedbackWired) {
      return;
    }
    this.feedbackWired = true;
    // 现有收藏当作「已经知道」的基线：不补发喜欢反馈，只跟踪之后的变化
    this.likedKeys = this.favoriteKeys();
    ListenTracker.getInstance().addSettleListener((record: ListenRecord): void => {
      this.onListenSettled(record);
    });
    addFavoriteListener((): void => {
      this.syncLikes();
    });
    this.profile.raisePlaysTo(ListenLog.getInstance().countedCount());
    hilog.info(0x0001, 'HeartRadio', '全局反馈已接入：收听收尾 + 收藏变更');
  }

  /**
   * 一次收听结束（切歌 / 播完 / 停止）的画像记账
   *
   * 口径见 HeartFeedback.classifyListen：3 秒内切走不算；短播算跳过；
   * 近 7 天第 3 次听满算重复；收藏不再吞掉整次收听（只压过短播的跳过）。
   */
  private onListenSettled(record: ListenRecord): void {
    const log: ListenLog = ListenLog.getInstance();
    const song: ListenSong | undefined = log.songByKey(record.songKey);
    if (song === undefined) {
      return;
    }
    const liked: boolean = this.favoriteKeys().has(record.songKey);
    const doc: HeartDoc = this.docsById.get(song.id) ?? docOfListen(song, liked);
    const duration: number = record.durationMs > 0 ? record.durationMs : doc.durationMs;
    const recent: number = log.recentPlayCount(record.songKey, Date.now() - REPEAT_WINDOW_MS);
    const kind: number = classifyListen(record.playedMs, duration, recent, liked);
    /*
     * 逐次收听的「行为快照」：把这次是收藏 / 跳过 / 听完写进流水，
     * 近期兴趣模型（RecentInterest）下次按时间戳 + 行为权重重建时才有依据。
     */
    const seedFactor: number = this.feedback.seedFactorFor(doc);
    log.noteBehavior(record, kind, liked, kind === FB_SKIP, seedFactor);
    // 播放次数：与 ListenLog 同口径（听满 30 秒才算一次），累计值由收尾事件 +1
    if (record.playedMs >= HEART_PLAY_MS) {
      this.profile.addPlay();
    }
    if (kind < 0) {
      return;
    }
    /*
     * 负向偏好的自动来源：真实跳过（≥3 秒）才推导，3 秒内误触不算；
     * 用内容字段（语种/风格/年代）+ 已有标签，累计到阈值后才会扣分。
     */
    if (kind === FB_SKIP && record.playedMs >= 3000) {
      this.noteSkipNegatives(doc);
    }
    const weight: number = listenWeight(kind, record.playedMs, duration);
    const ratio: number = duration > 0 ? record.playedMs / duration : 0;
    // P0 归因：把这次结果记到「这首歌来自哪个渠道」头上（池外歌为 unknown）
    HeartImpr.getInstance().noteListen(doc.name, doc.singer, doc.recallOrigin,
      record.playedMs, ratio >= 0.85);
    if (record.playedMs >= HEART_PLAY_MS) {
      // 全 App 听过的歌都进冷却：下次建池不该再推同一首
      HeartSeen.getInstance().markListened([record.songKey], HeartSettings.getInstance().playedCooldownMs());
    }
    void this.maybeAutoRefreshKeywords();
    this.engine.observe(doc, kind, weight, seedFactor);
    if (kind === FB_SKIP) {
      this.consecutiveSkips++;
      if (this.consecutiveSkips >= 2 && this.sessionSeed !== null) {
        this.sessionSeed = null;
        this.feedback.endSeedSession();
        this.engine.setSeeds(this.seeds);
      }
      return;
    }
    this.consecutiveSkips = 0;
  }

  /** 自动负向偏好的来源：一次真实跳过带来的维度计数（见 NegativeTags.addAutoTags） */
  private noteSkipNegatives(doc: HeartDoc): void {
    const tags: string[] = docDimTags(
      typeof doc.genre === 'string' ? doc.genre : '',
      typeof doc.lang === 'string' ? doc.lang : '',
      typeof doc.year === 'string' ? doc.year : '');
    const stored: string[] = TagStore.getInstance().getLoose(doc.name, doc.singer);
    for (const tag of stored) {
      if (!tags.includes(tag)) {
        tags.push(tag);
      }
    }
    if (tags.length === 0) {
      return;
    }
    const negatives: NegativeTags = NegativeTags.getInstance();
    negatives.reevaluate(Date.now());
    negatives.addAutoTags(tags, 1);
  }

  /**
   * 外部灌入口味（导入的 QQ 歌单 / 收藏歌单）
   *
   * 每首按「收藏」级别折算，但单首权重默认 0.35：一张歌单几十上百首，
   * 单首给满权重会一次把历史口味冲掉，反而变差。调用方可以按歌单规模自己调。
   *
   * 返回实际灌入的条数（调用方可据此提示「已导入 N 首」）。
   */
  ingestTaste(items: SongItem[], weight: number = 0.35): number {
    /*
     * 弱先验：已有口味时导入只做轻推（≤0.1），避免一张几百首的歌单把历史口味冲掉；
     * 冷启动（还没有口味）才按调用方给的 0.3 建底。
     */
    const hasTaste: boolean = this.profile.profileSnapshot().hasTaste;
    const effective: number = hasTaste ? Math.min(weight, 0.1) : weight;
    let count: number = 0;
    for (const item of items) {
      const doc: HeartDoc = docOfItem(item, true, 0);
      this.engine.absorbDoc(doc, effective);
      count += 1;
    }
    return count;
  }

  private seeds: HeartDoc[] = [];
  /** 本会话已给过的卡（id 给引擎做排除，key 做跨音源去重） */
  private shownIds: Set<string> = new Set<string>();
  private shownKeys: Set<string> = new Set<string>();
  /** 本会话里标过喜欢的身份键（与真实收藏对账） */
  private likedKeys: Set<string> = new Set<string>();
  private ready: boolean = false;
  private poolSize: number = 0;
  /** 建池的顺序化结果（allPool 用） */
  private poolOrder: SongItem[] = [];
  // ---------------------------------------------------------------- AI 推荐词
  /** C 策略：正在后台重算画像词 */
  private aiRefreshing: boolean = false;
  /** 最近一次相似召回的统计（诊断用） */
  private lastSimilarSeeds: number = 0;
  private lastSimilarFetched: number = 0;
  private lastSimilarKept: number = 0;
  /** 上一次口味拉平挡掉的条数 */
  private lastBalanceDropped: number = 0;
  /** 上一轮召回见过的歌单名 / 榜单名：local 模式拿它们当关键词 */
  private poolTags: string[] = [];
  /** 历史补录只做一次 */
  private seenSeeded: boolean = false;

  get interestSize(): number {
    return this.interestDocs.length;
  }

  get librarySize(): number {
    return this.poolSize;
  }

  get isReady(): boolean {
    return this.ready;
  }

  get exhausted(): boolean {
    for (const key of this.docsByKey.keys()) {
      if (!this.shownKeys.has(key)) { return false; }
    }
    return true;
  }

  get shownCount(): number {
    return this.shownKeys.size;
  }

  /**
   * 同步出缓存：有缓存就立刻能出歌（返回候选数，0 = 没缓存）
   *
   * 这里只做「读本地画像 + 读缓存 + 建索引」，不联网，毫秒级。
   */
  async prepareCached(): Promise<number> {
    this.collectInterest();
    const fresh = new Map<string, number>();
    const collected = new Set<string>();
    const origins = new Map<string, string>();
    const cached: SongItem[] = USE_POOL_CACHE
      ? await HeartCache.getInstance().load(HeartSettings.getInstance().source(), fresh, collected, origins)
      : [];
    if (cached.length === 0) {
      return 0;
    }
    await this.applyLibrary(cached, fresh.size > 0 ? fresh : undefined, collected, origins);
    return cached.length;
  }

  /**
   * 后台刷新：重新拉全网候选，成功就替换池子并落盘
   *
   * 失败（没网/接口挂）返回 0，调用方保持现有缓存继续用。
   */
  async refresh(prevOverride: SongItem[] | null = null, reason: string = 'auto'): Promise<number> {
    /*
     * 单飞：同一时间只允许一条刷新流水线。
     *
     * 之前进探索页会连着触发好几次（warmUp / 预加载 / 候选池耗尽 / 滑到底补货），
     * 每次都是「召回 1400 首 + 建库 + 写缓存」，四条叠在一起：内存暴涨、GC 长停顿、
     * 主线程被反复打断 —— 真机上就是 THREAD_BLOCK_3S。
     */
    if (this.refreshing) {
      return 0;
    }
    this.refreshing = true;
    if (this.interestDocs.length === 0) {
      this.collectInterest();
    }
    // 播放数口径来自 ListenLog：每次建池顺手对一次，避免画像文件里的镜像值落后
    this.profile.raisePlaysTo(ListenLog.getInstance().countedCount());
    const source: string = HeartSettings.getInstance().source();
    const heartEnabled: boolean = HeartSettings.getInstance().enabled();
    const preferOriginal: boolean = HeartSettings.getInstance().preferOriginal() && heartEnabled;
    // 换池前的池子：池日志要算「这次保留/新增/移除了多少」
    // （手动重载会先 unload 再 refresh，所以兄弟路径由调用方把 prev 传进来）
    const prevPoolForLog: SongItem[] = prevOverride !== null ? prevOverride : this.poolOrder.slice();
    /*
     * 心动模式总开关：关着时把实验项权重清零（原唱降权 / 会话序列 / 播放熟悉度都不参与），
     * 并走「原版建池」——不再拆 300 首批 + 后台五步，也不写首屏快照。
     */
    const weights = this.engine.weightsRef();
    weights.cover = preferOriginal ? 0.45 : 0;
    weights.seq = heartEnabled ? 0.25 : 0;
    weights.plays = heartEnabled ? 0.3 : 0;
    weights.pop = heartEnabled ? 0.25 : 0;
    this.applyExploreSettings();
    if (!heartEnabled) {
      return await this.refreshClassic(source, prevPoolForLog, reason);
    }
    /*
     * 分步加载：先跑「快入口」（账号推荐 + 榜单首页 + 一个关键词的歌单 + 收藏歌单），
     * 拿到几百首就入库出歌；剩下的入口后台继续往同一个 ctx 里加，加完再增量入库。
     *
     * 进探索页的等待从「七个入口全跑完（10 秒左右）」变成「最快那批（2~3 秒）」。
     */
    const startedAt: number = Date.now();
    // AI 词：只在开关打开时跑，失败返回空数组（HeartPool 会自动用本地切词补齐）
    const trace: HeartTrace = HeartTrace.begin('建池');
    const ownsTrace: boolean = trace.created;
    const aiWords: string[] = await this.ensureAiKeywords();
    trace.mark('关键词');
    this.seedSeenFromHistory();
    /*
     * 排除表 = 排除池（挑了没听 + 听过冷却中）− 已喜欢的
     *
     * 这里**刻意不再叠加 recentKeys（最近听过）**：那套是硬排除、没有时效，
     * 会和「听过只是冷却 N 小时」自相矛盾 —— 冷却到了、最近听过却还不放行，
     * 于是同一首歌永远回不来。现在「听过的歌」只有一套机制：HeartSeen 的冷却期。
     *
     * 「喜欢」是显式的强正反馈：用户明确说了这首好，就该把它从排除池里拿出来。
     */
    const exclude: Set<string> = new Set<string>();
    for (const key of HeartSeen.getInstance().exportRecent(EXCLUDE_LIMIT)) {
      exclude.add(key);
    }
    for (const key of HeartShown.getInstance().exportValid(EXCLUDE_LIMIT)) {
      exclude.add(key);
    }
    const favKeys: Set<string> = this.favoriteKeys();
    let released: number = 0;
    favKeys.forEach((key: string) => {
      if (exclude.delete(key)) {
        released += 1;
      }
    });
    HeartSeen.getInstance().remove(Array.from(favKeys));
    const counts: number[] = HeartSeen.getInstance().counts();
    hilog.info(0x0001, 'HeartRadio',
      '排除表：冷却中 %{public}d / 长期 %{public}d / 已过期 %{public}d − 已喜欢 %{public}d = 生效 %{public}d',
      counts[0], counts[1], counts[2], released, exclude.size);
    trace.mark('排除表');
    const full: HeartPoolResult = await HeartPool.build(source, this.interestDocs,
      exclude, this.recentIds(), preferOriginal, true, aiWords);
    trace.mark('召回');
    trace.note('候选 ' + String(full.songs.length) + ' 首');
    if (full.songs.length === 0) {
      this.refreshing = false;
      trace.end('召回为空');
      HeartPoolLog.getInstance().record({
        trigger: 'heart-empty',
        source: source,
        items: [],
        prev: prevPoolForLog,
        extras: [`exclude=${exclude.size}`, `interest=${this.interestDocs.length}`],
      });
      return 0;
    }
    /*
     * 冷却期结束、回到池子的「听过」的歌：小幅加权（权重刻意压得很低）
     * 必须放在 applyLibrary 之前 —— 那时候 fresh 还是这一轮召回的结果。
     */
    const returning: string[] = HeartSeen.getInstance().takeReturningListened(30 * 24 * 60 * 60 * 1000);
    let boosted: number = 0;
    for (const key of returning) {
      const old: number | undefined = full.fresh.get(key);
      if (old === undefined) {
        continue;
      }
      full.fresh.set(key, Math.min(1, old + RETURNING_BOOST));
      boosted += 1;
    }
    if (boosted > 0) {
      hilog.info(0x0001, 'HeartRadio', '听过的歌冷却结束 %{public}d 首，回到池子并加权 +%{public}s',
        boosted, String(RETURNING_BOOST));
    }
    if (USE_POOL_CACHE) {
      void HeartCache.getInstance().save(source, full.songs, full.fresh, full.collectedKeys, full.origins);
    }
    await this.applyLibrary(full.songs, full.fresh, full.collectedKeys, full.origins, full.pop, full.tags);
    HeartPoolLog.getInstance().record({
      trigger: 'heart',
      source: source,
      items: full.songs,
      prev: prevPoolForLog,
      origins: full.origins,
      extras: [`exclude=${exclude.size}`, `interest=${this.interestDocs.length}`,
        `returning=${boosted}`, `preferOriginal=${preferOriginal ? 1 : 0}`, `reason=${reason}`],
    });
    hilog.info(0x0001, 'HeartRadio',
      '推荐阶段：召回 %{public}d → 排除表 %{public}d → 进池 %{public}d → 建库 %{public}d 首',
      full.songs.length + exclude.size, exclude.size, full.songs.length, this.engine.librarySize);
    trace.mark('建库');
    if (ownsTrace) {
      trace.end();
    }
    this.refreshing = false;
    return full.songs.length;
  }

  /**
   * 画像 → 端侧模型 → 搜索关键词
   *
   * 只在「心动模式开 + AI 词开」时跑；模型不可用、超时、或输出解析不出词都返回空数组，
   * 调用方会自动回退到本地 `profileKeywords()`（见 HeartPool.mergedKeywords）。
   *
   * 结果缓存 6 小时：模型冷启动要拉起模型管理应用，每次建池都跑一遍不值当。
   */
  /**
   * 第一次建池时，把「最近听过的歌」补进跨会话出现记录
   *
   * 为什么需要：HeartSeen 是这次才加的，历史播放记录却早就在 ListenLog 里。
   * 不补的话，装上新版之后第一批推出来的歌里仍然夹着刚听过的那些，
   * 用户看到的就是「清洗没生效」。补一次之后，记录会继续由 batch/markShown 累积。
   */
  private seedSeenFromHistory(): void {
    if (this.seenSeeded) {
      return;
    }
    this.seenSeeded = true;
    /*
     * 历史记录只按「真正听过」（>=30 秒且不是跳过）补冷却，且冷却按当时的 startedAt
     * 计算剩余时间——不能在每次启动时把最近的歌重新按 now+冷却 重置一遍。
     * 这样重启 App 不会把旧歌的冷却延长、也不会把 5 秒跳过的歌误当“听过”。
     */
    const now: number = Date.now();
    const cooldown: number = HeartSettings.getInstance().playedCooldownMs();
    const records: ListenRecord[] = ListenLog.getInstance().allRecords();
    const seen: Set<string> = new Set<string>();
    let seeded: number = 0;
    for (const record of records) {
      if (record.playedMs < HEART_PLAY_MS || record.skipped === true || record.feedbackKind === FB_SKIP) {
        continue;
      }
      const key: string = record.songKey;
      if (key.length === 0 || seen.has(key)) {
        continue;
      }
      seen.add(key);
      if (seen.size > 200) {
        break;
      }
      const remaining: number = cooldown - (now - record.startedAt);
      if (remaining <= 0 || HeartSeen.getInstance().has(key)) {
        continue;
      }
      HeartSeen.getInstance().markListened([key], remaining);
      seeded += 1;
    }
    if (seeded > 0) {
      hilog.info(0x0001, 'HeartRadio', '按历史 startedAt 补回 %{public}d 首「听过」冷却（现有 %{public}d 首）',
        seeded, HeartSeen.getInstance().size());
    }
  }

  /**
   * C 策略：听够 N 首后，后台用云端重新分析一次画像
   *
   * 命中就请求一次云端，成功后**替换**用户导入词（C 的语义就是「换掉」），并记一次
   * 自动重算时间；失败保留旧词，等下一次播放再试。限流（24h）与计数都在 ProfileService 里，
   * 不再依赖推荐设置里的三个散字段。
   */
  private async maybeAutoRefreshKeywords(): Promise<void> {
    const settings = HeartSettings.getInstance();
    const state = this.profile.keywordState();
    if (!settings.kwAutoRefreshEnabled() || state.user.length === 0) {
      return;
    }
    const stats = this.profile.statsRef();
    const now: number = Date.now();
    const days: number = settings.kwPeriodicDays();
    if (days > 0) {
      const dueMs: number = days * 86400000;
      if (stats.lastAutoRefreshAt > 0 && now - stats.lastAutoRefreshAt < dueMs) {
        return;
      }
      if (stats.lastAutoRefreshAt === 0 && stats.plays === 0) {
        // 刚建立画像还没听过：先不重算，等有播放数据再说
        return;
      }
    } else {
      if (stats.plays < settings.kwAutoRefreshPlays()) {
        return;
      }
      // 按播放量模式下仍保留「一天最多一次」的硬上限
      if (!this.profile.canAutoRefreshNow(now)) {
        return;
      }
    }
    if (this.aiRefreshing) {
      return;
    }
    const config: CloudKeywordConfig = new CloudKeywordConfig();
    config.baseUrl = settings.cloudBase();
    config.apiKey = settings.cloudKey();
    config.model = settings.cloudModel();
    const genMode: string = settings.keywordGenMode();
    this.aiRefreshing = true;
    try {
      const profile: KeywordProfileSummary = this.keywordProfile();
      const candidates: KeywordCandidate[] = buildKeywordCandidates(profile);
      const ruleSelection: KeywordSelection = composeKeywordSelection(profile, candidates);
      let selection: KeywordSelection = ruleSelection;
      if (genMode !== 'rule' && config.apiKey.trim().length > 0) {
        try {
          const prompt: string = buildKeywordPrompt(profile, '', candidates);
          const systemPrompt: string = buildKeywordSystemPrompt();
          hilog.info(0x0001, 'HeartRadio', '画像自动重算：已听 %{public}d 首，请求云端…', stats.plays);
          const text: string = await cloudChat(config, prompt, 'keywords-refresh', '替换用户词', systemPrompt);
          const modelSel: KeywordSelection = parseKeywordResponse(text, profile, true, candidates);
          if (modelSel.keywords.length > 0) {
            selection = modelSel;
          }
        } catch (e) {
          hilog.warn(0x0001, 'HeartRadio', '画像自动重算模型失败，降级规则候选');
        }
      }
      const words: string[] = selection.keywords;
      if (words.length > 0) {
        // C 是「换掉导入词」：写成新的用户词（有效期从这一刻重新算）
        this.profile.setUserKeywords(words, now);
        this.profile.markAutoRefreshDone(now);
        hilog.info(0x0001, 'HeartRadio',
          '画像自动重算完成：%{public}d 个短语（下次自动重算最快 24 小时后）', words.length);
      }
    } catch (e) {
      hilog.warn(0x0001, 'HeartRadio', '画像自动重算失败，保留原词');
    } finally {
      this.aiRefreshing = false;
    }
  }

  /** 设置里的关键词策略 → 纯策略对象（画像侧只认这份策略，不直接读设置） */
  private keywordPolicy(settings: HeartSettings): KeywordPolicy {
    const policy: KeywordPolicy = new KeywordPolicy();
    policy.max = AI_MAX_KEYWORDS;
    policy.expireEnabled = settings.kwExpireEnabled();
    policy.expireDays = settings.kwExpireDays();
    policy.decayEnabled = settings.kwDecayEnabled();
    policy.decayBuilds = settings.kwDecayBuilds();
    return policy;
  }

  /**
   * 建池前确定这次用哪些搜索词
   *
   * 三类来源各归各位（见 ProfileTypes.resolveKeywords）：
   *   用户导入 / 手改（A 有效期、B 淡出） → 云端生成（6 小时 TTL） → 现算（口味 + 标签）
   *
   * 云端 / 端侧模型的产物落进画像（heart_profile.json），重启后不用再花一次钱；
   * 合并与截断是纯函数，单测可复现「这次为什么只用了 3 个导入词」。
   */
  private async ensureAiKeywords(): Promise<string[]> {
    const settings = HeartSettings.getInstance();
    const mode: string = settings.keywordMode();
    if (mode === 'off') {
      return [];
    }
    const policy: KeywordPolicy = this.keywordPolicy(settings);
    const now: number = Date.now();
    const state = this.profile.keywordState();
    const computedLocal: string[] = localKeywords(this.topArtists(5), this.topGenres(4),
      extractTags(this.poolTags, 40), AI_MAX_KEYWORDS);
    const profile: KeywordProfileSummary = this.keywordProfile();
    const candidates: KeywordCandidate[] = buildKeywordCandidates(profile);
    const ruleSelection: KeywordSelection = composeKeywordSelection(profile, candidates);
    const computed: string[] = mode === 'local'
      ? (ruleSelection.keywords.length > 0 ? ruleSelection.keywords : computedLocal)
      : computedLocal;
    const genMode: string = settings.keywordGenMode();
    /*
     * 云端 / 端侧模型：只在没有未过期的词时才生成一次。
     * 规则候选先生成；模型中不命中/失败时由 parseKeywordResponse 用候选补足。
     * local 模式不调模型，规则候选直接进合并，不落盘。
     */
    if (mode === 'cloud' || mode === 'device') {
      const descNow: string = profile.desc.trim();
      const threshold: number = Math.max(1, settings.kwAutoRefreshPlays());
      const hasCloud: boolean = state.cloud.length > 0 && state.cloudAt > 0;
      const profileChanged: boolean = state.cloudProfileVersion !== TAG_ID_VOCAB_VERSION
        || state.cloudProfileDesc !== descNow
        || profile.longPlays - state.cloudProfilePlays >= threshold;
      // 画像没变/增量未到阈值：即使 6h TTL 过期也只续期，不再问模型
      if (hasCloud && !profileChanged && now - state.cloudAt > policy.cloudTtlMs) {
        this.profile.touchCloudKeywords(now);
      }
      const fresh: boolean = hasCloud && !profileChanged;
      if (!fresh && (this.topArtists(5).length > 0 || this.poolTags.length > 0)) {
        if (profile.longPlays > 0 || this.poolTags.length > 0) {
          const startedAt: number = Date.now();
          let selection: KeywordSelection = ruleSelection;
          const modelAllowed: boolean = genMode !== 'rule'
            && (mode === 'device' || settings.cloudKey().trim().length > 0);
          let prompt: string = '';
          let systemPrompt: string = '';
          if (modelAllowed) {
            prompt = buildKeywordPrompt(profile, '', candidates);
            systemPrompt = buildKeywordSystemPrompt();
            try {
              let text: string = '';
              if (mode === 'cloud') {
                const config: CloudKeywordConfig = new CloudKeywordConfig();
                config.baseUrl = settings.cloudBase();
                config.apiKey = settings.cloudKey();
                config.model = settings.cloudModel();
                hilog.info(0x0001, 'HeartRadio', '关键词（cloud）：请求 %{public}s（model=%{public}s）',
                  config.baseUrl, config.model);
                text = await cloudChat(config, prompt, 'keywords-build', '', systemPrompt);
              } else {
                hilog.info(0x0001, 'HeartRadio', '关键词（device）：开始生成（长期 %{public}d / 近期 %{public}d）',
                  profile.longPlays, profile.recentPlays);
                text = await aiKeywordsService().generateRaw(systemPrompt + '\n\n' + prompt);
              }
              const modelSel: KeywordSelection = parseKeywordResponse(text, profile, true, candidates);
              if (modelSel.keywords.length > 0) {
                selection = modelSel;
              }
            } catch (e) {
              hilog.warn(0x0001, 'HeartRadio', '关键词模型失败（%{public}s），降级规则候选', mode);
            }
          }
          const words: string[] = selection.keywords;
          hilog.info(0x0001, 'HeartRadio', '关键词（%{public}s/%{public}s）：prompt %{public}d 字，产出 %{public}d 个维度词',
            mode, modelAllowed ? 'llm' : 'rule', prompt.length, words.length);
          if (words.length > 0) {
            const meta: KeywordMetaItem[] = [];
            for (const item of selection.items) {
              meta.push({
                word: item.word, dimension: item.dimension, source: item.source, weight: item.weight,
              });
            }
            this.profile.setCloudKeywords(words, Date.now(), selection.dimensions, meta,
              profile.longPlays, descNow, TAG_ID_VOCAB_VERSION);
            hilog.info(0x0001, 'HeartRadio', '关键词（%{public}s）%{public}d 个（%{public}dms）',
              mode, words.length, Date.now() - startedAt);
          } else {
            hilog.warn(0x0001, 'HeartRadio', '关键词为空（%{public}s 失败），回退现算词', mode);
          }
        }
      }
    }
    const resolution: KeywordResolution = this.profile.resolveKeywords(policy, computed, now);
    if (resolution.words.length === 0) {
      hilog.info(0x0001, 'HeartRadio', '关键词：画像与标签都为空，跳过');
      return [];
    }
    // 只打数量与来源，不打词本身：关键词是用户画像内容，日志不该带原文
    hilog.info(0x0001, 'HeartRadio',
      '关键词：用户 %{public}d / 云端 %{public}d / 现算 %{public}d%{public}s（共 %{public}d 个）',
      resolution.userKept, resolution.cloudKept, resolution.computedKept,
      resolution.dropped.length === 0 ? '' : '，用户词已' + resolution.dropped,
      resolution.words.length);
    return resolution.words;
  }

  /** 画像里最常出现的艺人（按出现次数，去重） */
  /**
   * 用自然语言描述当前画像（设置页展示用）
   *
   * 只读、不调用模型：把「常听艺人 / 风格 / 最近在听 / 收藏数 / 标签分布」拼成两句话，
   * 让用户能一眼看出「系统现在认为我喜欢什么」——比看一堆权重数字直观。
   */
  describeProfile(): string {
    // 读数直接取 ListenLog 的实时流水，不走 interestDocs 的 10 分钟本地库 TTL 缓存
    const artists: string[] = this.liveTopArtists(4);
    const genres: string[] = this.liveTopGenres(4);
    const favs: string[] = this.liveRecentTitles(3);
    const parts: string[] = [];
    if (artists.length > 0) {
      parts.push('常听 ' + artists.join('、'));
    }
    if (genres.length > 0) {
      parts.push('偏好风格 ' + genres.join('、'));
    }
    if (favs.length > 0) {
      parts.push('最近在听 ' + favs.join('、'));
    }
    const state = this.profile.keywordState();
    if (state.user.length > 0) {
      parts.push('导入关键词 ' + state.user.slice(0, 6).join('、'));
    }
    const desc: string = this.profile.description();
    if (desc.length > 0) {
      parts.push('你的自述「' + desc + '」');
    }
    if (this.flavorProfileSig() !== this.flavorSignature) {
      this.rebuildFlavorAnchors();
    }
    const flavors: string[] = describeFlavorAnchors(this.flavorAnchors, 4);
    if (flavors.length > 0) {
      parts.push('风味锚点 ' + flavors.join('、'));
    }
    if (parts.length === 0) {
      return '还没有足够的收听数据：听几首歌，或在下面写一段你喜欢的风格，画像会更快成形。';
    }
    return parts.join('；') + '。';
  }

  /**
   * 描述读数用的实时「常听艺人」
   *
   * 旧实现读 interestDocs：它是进探索页时重建的缓存（TTL 10 分钟），还会把本地曲库
   * 和收藏一起算进去，听完新歌再点「刷新读数」看到的仍是旧名单。这里直接按
   * ListenLog 的听满 30 秒记录计数，最近真的在听的艺人排前面；
   * 没有任何收听记录时才回退到旧的画像文档统计。
   */
  private liveTopArtists(count: number): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    const log: ListenLog = ListenLog.getInstance();
    const records: ListenRecord[] = log.allRecords();
    for (const record of records) {
      if (record.playedMs < HEART_PLAY_MS || record.skipped === true || record.feedbackKind === FB_SKIP) {
        continue;
      }
      const song: ListenSong | undefined = log.songByKey(record.songKey);
      if (song === undefined) {
        continue;
      }
      const key: string = song.singer.trim();
      if (key.length > 0) {
        counter.set(key, (counter.get(key) ?? 0) + 1);
      }
    }
    const live: string[] = HeartRadio.topKeys(counter, count);
    return live.length > 0 ? live : this.topArtists(count);
  }

  /** 描述读数用的实时「偏好风格」（同样来自 ListenLog，不从缓存快照取） */
  private liveTopGenres(count: number): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    const log: ListenLog = ListenLog.getInstance();
    const records: ListenRecord[] = log.allRecords();
    const seen: Set<string> = new Set<string>();
    let used: number = 0;
    for (const record of records) {
      if (used >= 200) {
        break;
      }
      if (record.playedMs < HEART_PLAY_MS || record.skipped === true || record.feedbackKind === FB_SKIP) {
        continue;
      }
      const song: ListenSong | undefined = log.songByKey(record.songKey);
      if (song === undefined) {
        continue;
      }
      const key: string = songKeyOf(song.name, song.singer);
      if (seen.has(key)) {
        continue;
      }
      seen.add(key);
      used += 1;
      const doc: HeartDoc = docOfListen(song, false);
      fillContentMeta(doc, song.musicInfoJson);
      const genre: string = doc.genre.trim();
      if (genre.length > 0) {
        counter.set(genre, (counter.get(genre) ?? 0) + 1);
      }
    }
    const live: string[] = HeartRadio.topKeys(counter, count);
    return live.length > 0 ? live : this.topGenres(count);
  }

  /** 描述读数用的实时「最近在听」：最近听过的歌名（新的在前） */
  private liveRecentTitles(count: number): string[] {
    const songs: ListenSong[] = ListenLog.getInstance().recentSongs(count);
    const out: string[] = [];
    for (const song of songs) {
      if (song.name.length > 0) {
        out.push(song.name);
      }
    }
    return out.length > 0 ? out : this.topTitles(count);
  }

  /**
   * 探索 / 保守设置 → 引擎
   *
   * 每次取批前同步一次：ε 比例、新歌比例下限、年代/专辑上限。
   * 心动模式总开关关着时不启用情境 / 风味加成（与其它实验项权重归零一致）。
   */
  private applyExploreSettings(): void {
    const hs: HeartSettings = HeartSettings.getInstance();
    const weights = this.engine.weightsRef();
    weights.eps = hs.explorePercent() / 100;
    const heartOn: boolean = hs.enabled();
    weights.context = heartOn ? 0.18 : 0;
    weights.flavor = heartOn ? 0.22 : 0;
    this.engine.setBatchPolicy(hs.newSongPercent() / 100,
      hs.eraDiversity() ? 0.5 : 0, hs.albumDiversity() ? 0.25 : 0);
    // 情境分按当前小时/星期计算：跨时段后作废旧榜，下一批按新时段重排
    const now: Date = new Date();
    const slot: string = `${now.getDay()}_${now.getHours()}`;
    if (slot !== this.lastContextSlot) {
      this.lastContextSlot = slot;
      this.engine.invalidateBoard();
    }
  }

  /** 关键词 + 自述的签名：只用来判断风味锚点是否需要重建 */
  private flavorProfileSig(): string {
    const kw = this.profile.keywordState();
    return kw.user.join('\u0001') + '|' + kw.cloud.join('\u0001') + '|' + this.profile.description();
  }

  /**
   * 重建独立风味软种子层
   *
   * 来源分层：用户/云端关键词（hard） > 自述（soft） > 近期正向标签（flavor）。
   * 自述先按条件解析，再连同原句的低强度锚点一起保留。
   */
  private rebuildFlavorAnchors(): void {
    const kw = this.profile.keywordState();
    const words: string[] = kw.user.slice();
    for (const word of kw.cloud) {
      if (!words.includes(word)) {
        words.push(word);
      }
    }
    const desc: string = this.profile.description();
    const conditions: DescCondition[] = parseDescConditions(desc);
    const tagWords: string[] = this.recentPositiveTagWords(24);
    this.flavorAnchors = extractFlavorAnchors(words, desc, conditions, tagWords);
    this.flavorSignature = this.flavorProfileSig();
    this.engine.invalidateBoard();
  }

  /** 最近正向收听里的标签词（给风味锚点的 flavor 层用） */
  private recentPositiveTagWords(limit: number): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    const log: ListenLog = ListenLog.getInstance();
    const records: ListenRecord[] = log.allRecords();
    let considered: number = 0;
    for (let i = 0; i < records.length && considered < 120; i++) {
      const record: ListenRecord = records[i];
      if (record.skipped === true || record.feedbackKind === FB_SKIP) {
        continue;
      }
      if ((record.feedbackKind === undefined || record.feedbackKind < 0) &&
        record.playedMs < HEART_PLAY_MS) {
        continue;
      }
      const song: ListenSong | undefined = log.songByKey(record.songKey);
      if (song === undefined) {
        continue;
      }
      considered += 1;
      const tags: string[] = TagStore.getInstance().getLoose(song.name, song.singer);
      for (const tag of tags) {
        counter.set(tag, (counter.get(tag) ?? 0) + 1);
      }
    }
    return HeartRadio.topKeys(counter, limit);
  }

  /** 风味打分钩子：候选内容字段 + 标签与当前锚点层的匹配（0~1） */
  private flavorScoreOf(doc: HeartDoc): number {
    if (this.flavorAnchors.length === 0) {
      return 0;
    }
    const tags: string[] = TagStore.getInstance().getLoose(doc.name, doc.singer);
    return flavorScoreOfDoc(doc, tags, this.flavorAnchors);
  }

  /** 把近期流水（时间戳 + 行为权重）装进引擎的近期兴趣层 */
  private applyRecentHistory(favKeys: Set<string>): void {
    const log: ListenLog = ListenLog.getInstance();
    const records: ListenRecord[] = log.allRecords().slice();
    records.sort((a: ListenRecord, b: ListenRecord): number => a.startedAt - b.startedAt);
    const start: number = Math.max(0, records.length - 160);
    const docs: HeartDoc[] = [];
    const samples: RecentSample[] = [];
    for (let i = start; i < records.length; i++) {
      const record: ListenRecord = records[i];
      if (record.startedAt <= 0 || record.playedMs <= 0) {
        continue;
      }
      const song: ListenSong | undefined = log.songByKey(record.songKey);
      if (song === undefined) {
        continue;
      }
      docs.push(docOfListen(song, favKeys.has(songKeyOf(song.name, song.singer))));
      const behavior: ListenBehaviorLike = {
        startedAt: record.startedAt,
        playedMs: record.playedMs,
        durationMs: record.durationMs,
        liked: record.liked,
        skipped: record.skipped,
        feedbackKind: record.feedbackKind,
      };
      samples.push(sampleOfListen(behavior));
    }
    this.engine.setRecentHistory(docs, samples);
  }

  /** 诊断：近期兴趣 / 情境 / 风味层的数字摘要（不含用户内容） */
  recentDiagLine(): string {
    return 'recent ' + this.engine.recentDiagnostics()
      + ' context=' + this.profile.contextSize()
      + ' flavor=' + this.flavorAnchors.length;
  }

  /**
   * 建池关键词用的本机画像
   *
   * 长期 = 全部历史上「听满 30 秒」的播放次数；近期 = 最近 kwRecentWindow 次播放
   * （同一个计数单位，近期严格是长期记录的子集）。重复播放会自然按次数计入；
   * 没有有效播放流水时退回收藏/本地曲库的歌曲数，并在提示词里标注单位，
   * 不再出现「全部历史 200 首，近期最近 300 首」导致近期频次比长期还大的矛盾。
   */
  private keywordProfile(): KeywordProfileSummary {
    const log: ListenLog = ListenLog.getInstance();
    const records: ListenRecord[] = log.allRecords();
    const tagCache: Map<string, string[]> = new Map<string, string[]>();
    const plays: KeywordPlay[] = [];
    let taggedPlays: number = 0;
    for (const record of records) {
      if (record.playedMs < COUNTED_MS || record.skipped === true || record.feedbackKind === FB_SKIP) {
        continue;
      }
      const song: ListenSong | undefined = log.songByKey(record.songKey);
      if (song === undefined) {
        continue;
      }
      let tags: string[] | undefined = tagCache.get(record.songKey);
      if (tags === undefined) {
        tags = TagStore.getInstance().getLoose(song.name, song.singer);
        tagCache.set(record.songKey, tags);
      }
      if (tags.length > 0) {
        taggedPlays += 1;
      }
      plays.push(new KeywordPlay(record.startedAt, song.name, song.singer, tags));
    }
    const desc: string = this.profile.description();
    const window: number = HeartSettings.getInstance().kwRecentWindow();
    const avoid: string[] = NegativeTags.getInstance().explicitList();
    if (plays.length > 0 && taggedPlays > 0) {
      return summarizeKeywordProfile(plays, window, desc, '播放次数', avoid);
    }
    // 没有带标签的播放流水：退回收藏/本地曲库（每个 doc 是一首歌，单位明确写成「首」）
    const fallback: KeywordPlay[] = [];
    const seen: Set<string> = new Set<string>();
    for (const doc of this.interestDocs) {
      if (seen.has(doc.id)) {
        continue;
      }
      seen.add(doc.id);
      const tags: string[] = TagStore.getInstance().getLoose(doc.name, doc.singer);
      fallback.push(new KeywordPlay(0, doc.name, doc.singer, tags));
    }
    return summarizeKeywordProfile(fallback, 0, desc, '首（收藏/本地曲库）', avoid);
  }

  private topArtists(count: number): string[] {
    return this.countField(count, true);
  }

  /** 画像里最常见的流派标签 */
  private topGenres(count: number): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    for (const doc of this.interestDocs) {
      const key: string = doc.genre.trim();
      if (key.length === 0) {
        continue;
      }
      counter.set(key, (counter.get(key) ?? 0) + 1);
    }
    return HeartRadio.topKeys(counter, count);
  }

  /** 画像里的歌名样本（给模型看「他最近在听什么」，不要求它照抄） */
  private topTitles(count: number): string[] {
    const out: string[] = [];
    for (const doc of this.interestDocs) {
      if (doc.name.length === 0) {
        continue;
      }
      out.push(doc.name);
      if (out.length >= count) {
        break;
      }
    }
    return out;
  }

  /** 按艺人字段计数取前 N（artists=true） */
  private countField(count: number, artists: boolean): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    for (const doc of this.interestDocs) {
      const key: string = doc.singer.trim();
      if (key.length === 0) {
        continue;
      }
      counter.set(key, (counter.get(key) ?? 0) + 1);
    }
    return HeartRadio.topKeys(counter, count);
  }

  /** Map 按值降序取前 N 个 key */
  private static topKeys(counter: Map<string, number>, count: number): string[] {
    const keys: string[] = [];
    counter.forEach((_value: number, key: string) => {
      keys.push(key);
    });
    keys.sort((a: string, b: string): number => {
      const va: number = counter.get(a) ?? 0;
      const vb: number = counter.get(b) ?? 0;
      return vb - va;
    });
    return keys.slice(0, count);
  }

  /**
   * 启动预热（设置里「启动时预拉候选池并填队列」打开时才走）
   *
   * 流程就是用户要的那条：**请求池子 → 清洗 → 取一批 → 直接填进播放队列**，不缓存、不自动播。
   * 每一步都打埋点，最后汇总成一行 `HeartTrace`，方便看时间和消耗花在哪：
   *
   *   HeartTrace: 启动预热 总 5820ms｜画像 12ms｜召回 5120ms｜取批 8ms｜填队列 20 首
   */
  async startupWarmup(): Promise<number> {
    if (!HeartSettings.getInstance().startupPoolEnabled()) {
      return 0;
    }
    const trace: HeartTrace = HeartTrace.begin('启动预热');
    try {
      // 1) 画像（没缓存，每次现扫：历史 + 收藏 + 本地曲库）
      this.collectInterest();
      trace.mark('画像');
      trace.note('画像 ' + String(this.interestDocs.length) + ' 首');

      // 2) 召回（分步加载的第一批就够填队列，不等后台补齐）
      const fresh: number = await this.refresh();
      trace.mark('召回');
      trace.note('池子 ' + String(this.poolSize) + ' 首');
      if (fresh === 0) {
        trace.end('召回为空，跳过填队列');
        return 0;
      }

      // 3) 取一批（走 batch：会同时写「已推过」记录，避免下次又推同样的一批）
      const cards: ExploreCard[] = this.batchFast(STARTUP_QUEUE_SIZE);
      trace.mark('取批');
      if (cards.length === 0) {
        trace.end('取批为空');
        return 0;
      }

      // 4) 填队列（只填不播）
      const songs: SongItem[] = [];
      for (const card of cards) {
        songs.push(card.item);
      }
      const filled: number = PlaySession.getInstance().prefillQueue(songs);
      // 首屏样本：以后换大模型做召回时，直接对比这几首就能看出推荐风格变了没有
      const sample: string[] = [];
      for (let i = 0; i < songs.length && i < 10; i++) {
        sample.push(songs[i].name + ' - ' + songs[i].singer);
      }
      hilog.info(0x0001, 'HeartRadio', '首屏样本（前 10 首）：%{public}s', sample.join('；'));
      trace.mark('填队列');
      trace.note('填队列 ' + String(filled) + ' 首');
      trace.end();
      return filled;
    } catch (e) {
      const text: string = e instanceof Error ? e.message : JSON.stringify(e);
      trace.end('失败：' + text);
      return 0;
    }
  }

  /**
   * 原版建池（心动模式总开关关着时走这条路）
   *
   * 与分步加载的区别：不拆阶段、不做后台补齐、不写首屏快照 —— 建完直接入库，
   * 就是这些实验功能加进来之前的行为。
   */
  private async refreshClassic(source: string, prevOverride: SongItem[] | null = null,
    reason: string = 'auto'): Promise<number> {
    const prevPoolForLog: SongItem[] = prevOverride !== null ? prevOverride : this.poolOrder.slice();
    try {
      const full: HeartPoolResult = await HeartPool.build(source, this.interestDocs,
        this.recentKeys(), this.recentIds(), false, false);
      if (full.songs.length === 0) {
        HeartPoolLog.getInstance().record({
          trigger: 'classic-empty',
          source: source,
          items: [],
          prev: prevPoolForLog,
          extras: [`interest=${this.interestDocs.length}`],
        });
        return 0;
      }
      await this.applyLibrary(full.songs, full.fresh, full.collectedKeys, full.origins, full.pop, full.tags);
      HeartPoolLog.getInstance().record({
        trigger: 'classic',
        source: source,
        items: full.songs,
        prev: prevPoolForLog,
        origins: full.origins,
        extras: [`interest=${this.interestDocs.length}`, `reason=${reason}`],
      });
      if (USE_POOL_CACHE) {
      this.saveCacheThrottled(source);
    }
      return full.songs.length;
    } finally {
      this.refreshing = false;
    }
  }

  /**
   * 卸载候选池（设置页手动操作用）
   *
   * 清掉引擎里的候选库、歌单映射与已展示记录，并删掉落盘缓存。
   * **画像不动**（口味向量、亲和、黑名单、关键词、自述都在 heart_profile.json 里），
   * 所以重建之后排序依据还是你原来的口味。
   */
  unloadPool(logEvent: boolean = true): void {
    const prevPoolForLog: SongItem[] = this.poolOrder.slice();
    this.engine.clearLibrary();
    this.songs = new Map<string, SongItem>();
    this.docsById = new Map<string, HeartDoc>();
    this.docsByKey = new Map<string, HeartDoc>();
    this.shownKeys = new Set<string>();
    this.shownIds = new Set<string>();
    this.ready = false;
    this.poolSize = 0;
    // 关键词跟着画像走（不随候选池清空），只清掉上一轮召回记下来的歌单名
    this.poolTags = [];
    HeartCache.getInstance().clear();
    if (logEvent && prevPoolForLog.length > 0) {
      HeartPoolLog.getInstance().record({
        trigger: 'unload',
        source: HeartSettings.getInstance().source(),
        items: [],
        prev: prevPoolForLog,
        extras: ['manual'],
      });
    }
    hilog.info(0x0001, 'HeartRadio', '候选池已卸载');
  }

  /**
   * 以歌找歌：用一首种子歌重建候选池（发现相似页调用）
   *
   * 三路召回在 HeartPool.buildSeed 里；这里负责三件「策略」的事：
   *   1. 种子候选占比上限（默认 40%），剩下的从上一版池子随机补 —— 防越听越窄；
   *   2. 种子会话标记：6 小时内的反馈 ×0.5（FeedbackService）；
   *   3. 换池：停播 → 清队列 → 卸载旧池 → 应用新库 → 广播 heart_reload_at 让探索页重铺。
   */
  async buildSeedPoolFrom(seedName: string, seedSinger: string): Promise<number> {
    const hs: HeartSettings = HeartSettings.getInstance();
    if (!hs.seedEnabled()) {
      hilog.info(0x0001, 'HeartRadio', '以歌找歌：种子模式关着，忽略');
      return 0;
    }
    if (this.refreshing) {
      hilog.info(0x0001, 'HeartRadio', '以歌找歌：正在刷新，稍后重试');
      return 0;
    }
    this.refreshing = true;
    try {
      /*
       * 近期出现过的歌一律不再进池：HeartSeen（挑过/听过/冷却）+ 本会话已出过的卡 + 喜欢。
       * 以歌找歌最容易把「刚推过的同一批」又捞回来，这一步是去重的第一道闸。
       */
      const exclude: Set<string> = new Set<string>();
      for (const key of HeartSeen.getInstance().exportRecent(400)) {
        exclude.add(key);
      }
      for (const key of HeartShown.getInstance().exportValid(400)) {
        exclude.add(key);
      }
      this.shownKeys.forEach((key: string) => {
        exclude.add(key);
      });
      for (const key of this.likedKeys) {
        exclude.add(key);
      }
      const quality: string = PlaySession.getInstance().quality;
      const keywords: string[] = this.seedKeywordsOf(seedName, seedSinger);
      hilog.info(0x0001, 'HeartRadio', '以歌找歌：种子「%{public}s - %{public}s」，关键词 %{public}s',
        seedName, seedSinger, keywords.length === 0 ? '（无标签）' : keywords.join('/'));
      const prevPool: SongItem[] = this.poolOrder.slice();
      const poolResult: HeartPoolResult = await HeartPool.buildSeed(hs.source(), seedName, seedSinger,
        keywords, Math.max(200, hs.poolLimit()), hs.seedUseChannels(), hs.seedUsePlaylists(),
        hs.preferOriginal());

      const gathered: SongItem[] = [];
      const seen: Set<string> = new Set<string>();
      const push = (item: SongItem): void => {
        const key: string = songKeyOfItem(item);
        if (seen.has(key) || item.name.trim().length === 0 || exclude.has(key)) {
          return;
        }
        seen.add(key);
        gathered.push(item);
      };
      for (const item of poolResult.songs) {
        push(item);
      }
      /*
       * 相似歌曲补充召回（可选、仅 QQ 源）：
       *   用最近 N 首有数字 songId 的历史当种子，一跳扩散，每次最多 5 首；
       *   非官方接口，失败/版权受限返回空就跳过，不影响「同歌手 + 关键词」那三路。
       */
      this.lastSimilarSeeds = 0;
      this.lastSimilarFetched = 0;
      this.lastSimilarKept = 0;
      if (hs.similarRecallEnabled() && hs.source() === 'tx') {
        const seedIds: number[] = this.similarSeedIds(hs.similarSeedCount());
        this.lastSimilarSeeds = seedIds.length;
        const chunk: number = 6;
        for (let i = 0; i < seedIds.length; i += chunk) {
          const jobs: Promise<LxMusicInfo[]>[] = [];
          for (let j = i; j < seedIds.length && j < i + chunk; j++) {
            jobs.push(fetchTxSimilarSongs(seedIds[j], 5));
          }
          const pages: LxMusicInfo[][] = await Promise.all(jobs);
          for (const list of pages) {
            this.lastSimilarFetched += list.length;
            for (const info of list) {
              const item: SongItem = songFromSearch(info, quality);
              const before: number = gathered.length;
              push(item);
              if (gathered.length > before) {
                this.lastSimilarKept += 1;
                const key: string = songKeyOfItem(item);
                poolResult.fresh.set(key, 0.1);
                poolResult.origins.set(key, 'seed-similar');
              }
            }
          }
        }
        hilog.info(0x0001, 'HeartRadio',
          '相似召回：种子 %{public}d / 返回 %{public}d / 入池 %{public}d（已排除近期 %{public}d 首）',
          this.lastSimilarSeeds, this.lastSimilarFetched, this.lastSimilarKept, exclude.size);
      }

      const seedCount: number = gathered.length;
      if (seedCount === 0) {
        hilog.warn(0x0001, 'HeartRadio', '以歌找歌：一首都没召回');
        HeartPoolLog.getInstance().record({
          trigger: 'seed-empty',
          source: hs.source(),
          items: [],
          prev: prevPool,
          extras: [`seed=${seedName} - ${seedSinger}`],
        });
        return 0;
      }
      // 种子占比上限：不够的部分从上一版池子随机补
      if (hs.seedShareEnabled()) {
        const pct: number = Math.max(20, Math.min(90, hs.seedSharePercent()));
        const targetTotal: number = seedShareTarget(seedCount, pct);
        const need: number = Math.max(0, targetTotal - seedCount);
        const shuffled: SongItem[] = prevPool.slice();
        for (let i = shuffled.length - 1; i > 0; i--) {
          const j: number = Math.floor(Math.random() * (i + 1));
          const tmp: SongItem = shuffled[i];
          shuffled[i] = shuffled[j];
          shuffled[j] = tmp;
        }
        let added: number = 0;
        for (const item of shuffled) {
          if (added >= need) {
            break;
          }
          const before: number = gathered.length;
          push(item);
          if (gathered.length > before) {
            added += 1;
          }
        }
        hilog.info(0x0001, 'HeartRadio',
          '以歌找歌：种子 %{public}d 首 + 画像回落 %{public}d 首（种子占比 ' + pct + '%）',
          seedCount, added);
      }
      /*
       * 口味拉平：同艺人池内上限（3%，至少 2 首）+ 单一风格 ≤40%。
       * 相似召回会把同一类歌堆起来，这里按原顺序丢掉超出部分，保证池子不被一种风格占满。
       */
      {
        const names: string[] = [];
        const singers: string[] = [];
        const styles: string[] = [];
        for (const item of gathered) {
          names.push(item.name);
          singers.push(item.singer);
          styles.push(this.primaryStyleOf(item));
        }
        const balance = balanceIndices(names, singers, styles, new BalanceOptions());
        const kept: SongItem[] = [];
        for (let i = 0; i < gathered.length; i++) {
          if (balance.keep[i]) {
            kept.push(gathered[i]);
          }
        }
        this.lastBalanceDropped = balance.droppedArtist + balance.droppedStyle;
        if (this.lastBalanceDropped > 0) {
          hilog.info(0x0001, 'HeartRadio',
            '口味拉平：保留 %{public}d/%{public}d（同艺人挡 %{public}d / 单一风格挡 %{public}d）',
            kept.length, gathered.length, balance.droppedArtist, balance.droppedStyle);
        }
        gathered.length = 0;
        for (const item of kept) {
          gathered.push(item);
        }
      }

      // 种子会话：反馈 ×0.5（可在设置里关）
      if (hs.seedFeedbackDiscount()) {
        this.feedback.beginSeedSession();
      } else {
        this.feedback.endSeedSession();
      }
      // 换池：与「重新加载」同一套收尾（停播 / 清队列 / 广播），避免「歌没变、卡片变了」
      const wasPlaying: boolean =
        (AppStorage.get<string>('ps_player_status') ?? 'idle') === 'playing';
      AppStorage.setOrCreate('heart_reload_play', wasPlaying ? 1 : 0);
      void LxPlayer.getInstance().stop();
      PlaySession.getInstance().clearAllQueue();
      this.unloadPool(false);
      await this.applyLibrary(gathered, poolResult.fresh, new Set<string>(), poolResult.origins,
        poolResult.pop, poolResult.tags);
      HeartPoolLog.getInstance().record({
        trigger: 'seed',
        source: hs.source(),
        items: gathered,
        prev: prevPool,
        origins: poolResult.origins,
        extras: [`seed=${seedName} - ${seedSinger}`,
          `similarSeeds=${this.lastSimilarSeeds}`, `similarKept=${this.lastSimilarKept}`,
          `balanceDropped=${this.lastBalanceDropped}`],
      });
      AppStorage.setOrCreate('heart_reload_at', Date.now());
      hilog.info(0x0001, 'HeartRadio', '以歌找歌：召回 %{public}d 首，已换池', gathered.length);
      return gathered.length;
    } finally {
      this.refreshing = false;
    }
  }

  /** 最近 N 首有 QQ 数字 songId 的历史（相似召回当种子用） */
  private similarSeedIds(count: number): number[] {
    const out: number[] = [];
    const seen: Set<number> = new Set<number>();
    const songs: ListenSong[] = ListenLog.getInstance().recentSongs(160);
    for (const song of songs) {
      if (out.length >= count) {
        break;
      }
      const raw: string = song.musicInfoJson;
      if (raw.length === 0) {
        continue;
      }
      try {
        const info: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
        if (asStringOf(info['source']) !== 'tx') {
          continue;
        }
        const id: number = Number(asStringOf(info['songId']));
        if (Number.isFinite(id) && id > 0 && !seen.has(id)) {
          seen.add(id);
          out.push(id);
        }
      } catch (e) {
        // 坏 JSON 跳过：种子少一首不影响整体
      }
    }
    return out;
  }

  /** 一首歌的主风格（标签里的「风格:xx」）；没有就空串，不参与风格上限 */
  private primaryStyleOf(item: SongItem): string {
    const tags: string[] = TagStore.getInstance().get(item.name, item.singer);
    for (const tag of tags) {
      if (tag.startsWith('风格:')) {
        return tag.substring(3).trim();
      }
    }
    return '';
  }

  /** 诊断用：相似召回与拉平统计 */
  similarStatsLine(): string {
    return 'similar seeds=' + this.lastSimilarSeeds + ' fetched=' + this.lastSimilarFetched
      + ' kept=' + this.lastSimilarKept + ' balanceDropped=' + this.lastBalanceDropped;
  }

  /** 种子歌的标签 → 关键词（风格 / 情绪 / 场景，最多 2 个） */
  private seedKeywordsOf(name: string, singer: string): string[] {
    const tags: string[] = TagStore.getInstance().get(name, singer);
    const out: string[] = [];
    for (const tag of tags) {
      const cut: number = tag.indexOf(':');
      if (cut <= 0) {
        continue;
      }
      const dim: string = tag.substring(0, cut);
      const word: string = tag.substring(cut + 1).trim();
      if ((dim === '风格' || dim === '情绪' || dim === '场景') && word.length > 0
        && out.indexOf(word) < 0) {
        out.push(word);
      }
    }
    return out.slice(0, 2);
  }

  /** 重新加载候选池：跳过单飞与写盘节流，强制重建一次 */
  async reloadPool(): Promise<number> {
    /*
     * 等当前刷新跑完再重来，**不能**直接把 refreshing 置 false。
     *
     * 之前那样做会和新一轮 warmUp/后台补池叠成两条流水线：日志里能看到两组
     * 「候选 310 / 414 / 308…」交错出现，同一次换新还把模型调了两遍。
     * 现在最多等 10 秒，等不到就放弃这次重载（总比双倍网络好）。
     */
    let waited: number = 0;
    while (this.refreshing && waited < 10000) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 200);
      });
      waited += 200;
    }
    this.lastCacheSaveAt = 0;
    /*
     * 手动重载是「重新开始」：把当前播放队列、引擎候选库、落盘缓存全清掉，
     * 然后按画像 + 出现记录重新召回一遍。
     *
     * 注意**不清** HeartSeen —— 那份记录正是用来避免「推过的歌又回来」的。
     */
    /*
     * 先记下「原来在不在播」：重新加载后要不要自动起播，取决于这个。
     * 原来没在播（比如只是打开了 App 在看列表），重载后自动出声会很突兀。
     */
    const wasPlaying: boolean =
      (AppStorage.get<string>('ps_player_status') ?? 'idle') === 'playing';
    AppStorage.setOrCreate('heart_reload_play', wasPlaying ? 1 : 0);
    // 先停播放：用户点「重新加载」的意图是「重新开始」，不是让旧队列继续响
    void LxPlayer.getInstance().stop();
    PlaySession.getInstance().clearAllQueue();
    const prevPoolForLog: SongItem[] = this.poolOrder.slice();
    this.unloadPool(false);
    if (HeartSettings.getInstance().kwRefreshOnReload()) {
      this.profile.clearCloudKeywords();
    }
    hilog.info(0x0001, 'HeartRadio', '手动重新加载候选池（队列与候选库已清空，已排除 %{public}d 首推过的歌）',
      HeartSeen.getInstance().size());
    const fresh: number = await this.refresh(prevPoolForLog, 'manual');
    // 通知界面：卡片要重铺、队列要重挂（探索页订阅这个 key）
    AppStorage.setOrCreate('heart_reload_at', Date.now());
    return fresh;
  }

  /** 分步加载的第二步：补齐剩余入口，再增量入库并刷新缓存 */
  private async finishRest(ctx: PoolCtx, source: string): Promise<void> {
    /*
     * 后台按「五小批」补池：每批跑完就 assemble → 增量入库 → 让出 80ms。
     *
     * 不一次补完的理由：一口气补齐要同时 hold 住所有入口的返回结果并重建索引，
     * 真机上就是那一两秒的顿挫。分批之后每批只加几十~几百首，界面始终在响应，
     * 用户在刷的时候候选池已经在悄悄长大。
     */
    const steps: (() => Promise<void>)[] = [
      (): Promise<void> => HeartPool.stepBoards(ctx),
      (): Promise<void> => HeartPool.stepPlaylists(ctx),
      (): Promise<void> => HeartPool.stepArtists(ctx),
      (): Promise<void> => HeartPool.stepSearchedPlaylists(ctx),
      (): Promise<void> => HeartPool.stepSearchedSongs(ctx),
    ];
    try {
      let stepIndex: number = 0;
      for (const step of steps) {
        stepIndex += 1;
        const stepAt: number = Date.now();
        await step();
        hilog.info(0x0001, 'HeartRadio', '补池第 %{public}d 步完成：%{public}dms',
          stepIndex, Date.now() - stepAt);
        const part: HeartPoolResult = await HeartPool.assemble(ctx);
        if (part.songs.length === 0) {
          continue;
        }
        /*
         * 每一步都写盘是之前忽略的大坑：s.writeSync 是**同步**文件 IO，
         * 一次写几百首（含 musicInfoJson，约 1~2MB）会把 JS 线程整个卡住几秒，
         * 探针日志里那几条 Probe: main thread stalled 4200ms 就是它。
         * 现在只在整轮补完之后写一次，且 30 秒内不重复写。
         */
        await this.applyLibrary(part.songs, part.fresh, part.collectedKeys, part.origins, part.pop, part.tags);
        // 每批之间歇一下，把主线程让给渲染
        await new Promise<void>((resolve: () => void) => {
          setTimeout(() => {
            resolve();
          }, 2000);
        });
      }
      // 整轮补完写一次盘
      if (USE_POOL_CACHE) {
      this.saveCacheThrottled(source);
    }
    } catch (e) {
      hilog.warn(0x0001, 'HeartRadio', '补齐候选池失败：%{public}s', JSON.stringify(e));
    } finally {
      this.refreshing = false;
    }
  }

  /** 节流写盘：30 秒内只写一次，且不在调用栈里同步写（延后到空闲） */
  private saveCacheThrottled(source: string): void {
    const now: number = Date.now();
    if (now - this.lastCacheSaveAt < 30000) {
      return;
    }
    this.lastCacheSaveAt = now;
    if (!this.ready) {
      return;
    }
    const songs: SongItem[] = [];
    this.songs.forEach((song: SongItem) => {
      songs.push(song);
    });
    const fresh: Map<string, number> = new Map<string, number>();
    const collected: Set<string> = new Set<string>();
    const origins: Map<string, string> = new Map<string, string>();
    this.docsByKey.forEach((doc: HeartDoc, key: string) => {
      fresh.set(key, doc.freshBoost);
      if (doc.fromCollectedPlaylist) {
        collected.add(key);
      }
      origins.set(key, doc.recallOrigin);
    });
    setTimeout(() => {
      if (USE_POOL_CACHE) {
        void HeartCache.getInstance().save(source, songs, fresh, collected, origins);
      }
    }, 0);
  }

  /**
   * 读本地画像：播放历史 + 收藏 + 本地曲库（去重）
   *
   * 真机上这一步能吃掉 3.6 秒 —— 日志 explore: prepareCached 670 songs in 3690ms
   * 里，applyLibrary 只占 47ms，剩下的时间全在这里，主要是 LocalMusic.songsForUi()
   * 扫本地曲库。所以加两条：结果按 TTL 缓存（默认 60 秒），并且每一步都打耗时。
   */
  private collectInterest(): void {
    const now: number = Date.now();
    if (this.interestDocs.length > 0 && now - this.interestAt < INTEREST_TTL_MS) {
      return;
    }
    this.interestAt = now;
    const t0: number = now;
    const docs: HeartDoc[] = [];
    const seen: Set<string> = new Set<string>();
    const favKeys: Set<string> = this.favoriteKeys();
    const push = (doc: HeartDoc): void => {
      if (doc.id.length === 0 || seen.has(doc.id)) {
        return;
      }
      seen.add(doc.id);
      docs.push(doc);
    };
    const tListen: number = Date.now();
    const recent: ListenSong[] = ListenLog.getInstance().recentSongs(INTEREST_HISTORY);
    const listenCost: number = Date.now() - tListen;
    for (let i = 0; i < recent.length; i++) {
      const song: ListenSong = recent[i];
      push(docOfListen(song, favKeys.has(songKeyOf(song.name, song.singer))));
    }
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    for (let i = 0; i < favs.length; i++) {
      // 画像不是候选池，新鲜度无意义，传 0
      push(docOfItem(favs[i], true, 0));
    }
    const tLocal: number = Date.now();
    const locals: SongItem[] = LocalMusic.getInstance().songsForUi();
    const localCost: number = Date.now() - tLocal;
    for (let i = 0; i < locals.length; i++) {
      push(docOfItem(locals[i], favKeys.has(songKeyOfItem(locals[i])), 0));
    }
    hilog.info(0x0001, 'HeartRadio',
      'collectInterest: %{public}d 首（历史 %{public}dms / 本地 %{public}dms / 共 %{public}dms，本地 %{public}d 首）',
      docs.length, listenCost, localCost, Date.now() - t0, locals.length);
    this.interestDocs = docs;
    this.seeds = this.pickSeeds(favKeys);
    // 收藏本身也进喜欢的账（跨音源按 key）
    this.likedKeys = new Set<string>();
    favKeys.forEach((key: string) => {
      this.likedKeys.add(key);
    });
  }

  /** 种子（口味锚点）：优先收藏；不足 3 个用最近的补 */
  private pickSeeds(favKeys: Set<string>): HeartDoc[] {
    const seeds: HeartDoc[] = [];
    for (let i = 0; i < this.interestDocs.length && seeds.length < SEED_MAX; i++) {
      if (favKeys.has(songKeyOf(this.interestDocs[i].name, this.interestDocs[i].singer))) {
        seeds.push(this.interestDocs[i]);
      }
    }
    if (seeds.length < 3) {
      for (let i = 0; i < this.interestDocs.length && seeds.length < SEED_MAX; i++) {
        if (!seeds.includes(this.interestDocs[i])) {
          seeds.push(this.interestDocs[i]);
        }
      }
    }
    return seeds;
  }

  /** 收藏的身份键集合（唯一事实源：PlaySession 的收藏） */
  private favoriteKeys(): Set<string> {
    const out: Set<string> = new Set<string>();
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    for (let i = 0; i < favs.length; i++) {
      out.add(songKeyOfItem(favs[i]));
    }
    return out;
  }

  /** 最近听过的 id（不放进候选池） */
  private recentIds(): Set<string> {
    const out: Set<string> = new Set<string>();
    const recent: ListenSong[] = ListenLog.getInstance().recentSongs(EXCLUDE_RECENT);
    for (let i = 0; i < recent.length; i++) {
      if (recent[i].id.length > 0) {
        out.add(recent[i].id);
      }
    }
    return out;
  }

  /** 最近听过的身份键（跨音源也不推荐刚听过的） */
  private recentKeys(): Set<string> {
    const out: Set<string> = new Set<string>();
    const recent: ListenSong[] = ListenLog.getInstance().recentSongs(EXCLUDE_RECENT);
    for (let i = 0; i < recent.length; i++) {
      out.add(songKeyOf(recent[i].name, recent[i].singer));
    }
    return out;
  }

  /**
   * 候选池 → 引擎全库（候选只用来打分，不参与画像）
   *
   * @param fresh 身份键 → 新鲜度（来自 HeartPool）；不传表示这是缓存池，
   *              按池内位次近似还原（缓存存的是上次按新鲜度排好的顺序）
   */
  private async applyLibrary(items: SongItem[], fresh?: Map<string, number>, collectedKeys?: Set<string>,
    origins?: Map<string, string>, pop?: Map<string, number>, tags?: string[]): Promise<void> {
    if (tags !== undefined && tags.length > 0) {
      // 记下这轮见过的歌单名/榜单名，下一轮 local 模式拿来当关键词
      this.poolTags = tags;
    }
    const applyAt: number = Date.now();
    /*
     * 不整体清空三张表：增量入库之后，引擎里可能还留着上一轮池子里的歌
     * （syncLibrary 只增不删），这里要是清掉，那些歌就再也找不到 SongItem 了。
     */
    const previousSongs: Map<string, SongItem> = this.songs;
    const previousDocsById: Map<string, HeartDoc> = this.docsById;
    const previousDocsByKey: Map<string, HeartDoc> = this.docsByKey;
    this.docsById = new Map<string, HeartDoc>(previousDocsById);
    this.docsByKey = new Map<string, HeartDoc>(previousDocsByKey);
    this.songs = new Map<string, SongItem>(previousSongs);
    if (items.length === 0) {
      return;
    }
    const favKeys: Set<string> = this.favoriteKeys();
    const docs: HeartDoc[] = [];
    /*
     * 分片构建：docOfItem 每首都得 JSON.parse 一次 musicInfoJson，一千多首连着做
     * 会连续占住主线程一两秒（真机上就是 THREAD_BLOCK_3S 的一部分）。每 120 首
     * 让出一次事件循环，界面就能喘口气。
     */
    for (let i = 0; i < items.length; i++) {
      const item: SongItem = items[i];
      const key: string = songKeyOfItem(item);
      const boost: number = fresh === undefined
        ? cacheFreshOfRank(i, items.length)
        : boostOf(fresh, key);
      const doc: HeartDoc = docOfItem(item, favKeys.has(key), boost);
      doc.recallOrigin = origins?.get(key) ?? '';
      doc.fromCollectedPlaylist = collectedKeys !== undefined && collectedKeys.has(key);
      docs.push(doc);
      this.docsById.set(doc.id, doc);
      this.docsByKey.set(key, doc);
      this.songs.set(item.id, item);
      if ((i + 1) % DOC_SLICE === 0) {
        await HeartRadio.yieldToUi();
      }
    }
    // 播放次数：从 ListenLog 的真实流水统计（听满 30 秒才算一次，和「回响」同口径），
    // 挂到 doc 上作为「熟悉度」信号 —— 引擎打分里有一项专门吃它
    const plays: Map<string, number> = this.playCounts();
    for (let i = 0; i < docs.length; i++) {
      const count: number | undefined = plays.get(songKeyOf(docs[i].name, docs[i].singer));
      if (count !== undefined) {
        docs[i].plays = count;
      }
      if (pop !== undefined) {
        const heat: number | undefined = pop.get(songKeyOf(docs[i].name, docs[i].singer));
        if (heat !== undefined) {
          docs[i].popularity = heat;
        }
      }
    }
    /*
     * 首次建库 / 库长得太大时才全量重编码（全量会重拟合 IDF、并顺手裁掉老旧候选）；
     * 平时刷新走增量 —— 这是「刷完一轮池子不再卡一秒」的关键。
     */
    if (this.engine.librarySize === 0 || this.engine.librarySize > LIBRARY_SOFT_LIMIT) {
      await this.engine.setLibraryAsync(docs);
    } else {
      await this.engine.syncLibraryAsync(docs);
    }
    const recent = ListenLog.getInstance().recentSongs(INTEREST_HISTORY).reverse();
    this.engine.setHistory(recent.map((song: ListenSong): HeartDoc =>
      docOfListen(song, favKeys.has(songKeyOf(song.name, song.singer)))));
    this.applyRecentHistory(favKeys);
    this.rebuildFlavorAnchors();
    if (this.sessionSeed !== null) {
      this.engine.setSeeds([this.sessionSeed]);
    } else if (this.seeds.length > 0) {
      this.engine.setSeeds(this.seeds);
    }
    this.poolSize = items.length;
    this.poolOrder = items.slice();
    this.ready = true;
    hilog.info(0x0001, 'HeartRadio', 'applyLibrary %{public}d 首，用时 %{public}dms',
      items.length, Date.now() - applyAt);
    // P2：库装好之后再训会话嵌入（它要的是播放历史，与候选池无关，但放在这里能保证
    // 只有一次训练，而且赶在第一批出歌之前）
    // 总开关关着时不训序列模型（权重本来就 0，训了也是白花 80ms）
    if (HeartSettings.getInstance().enabled()) {
      this.trainSeq();
    }
    // P0 埋点：把「各召回渠道的曝光/完播」打一行，用来判断该砍哪个渠道
    /*
     * 池子是从缓存文件恢复时，origins 可能是空的（老缓存没存来源），
     * 这时归因全是 unknown —— 不是埋点没工作，是数据源没有来源字段。
     * 打一行提示，避免把「unknown 100%」误读成埋点失效。
     */
    if (origins === undefined || origins.size === 0) {
      hilog.info(0x0001, 'HeartImpr', '来源归因：本次池子没有来源信息（缓存恢复），点一次「换新」重建池即可');
    } else {
      // 先按「本次池子的来源分布」打一行，证明召回渠道真的有记下来
      const dist: Map<string, number> = new Map<string, number>();
      origins.forEach((channel: string) => {
        const name: string = channel.length > 0 ? channel : 'unknown';
        dist.set(name, (dist.get(name) ?? 0) + 1);
      });
      const parts: string[] = [];
      dist.forEach((count: number, name: string) => {
        parts.push(`${name}=${count}`);
      });
      hilog.info(0x0001, 'HeartImpr', '本次池子来源：%{public}s', parts.join('｜'));
      hilog.info(0x0001, 'HeartImpr', '来源归因（历史累计）：%{public}s', HeartImpr.getInstance().summary());
    }
    // 智能打标：开关关着时这里什么都不做
    this.maybeRunTagging();
  }

  /**
   * 智能打标（受设置里的总开关控制）
   *
   * 建池结束就异步跑，不阻塞出歌：先按规则标注 + 初筛，剩下的批量问模型，
   * 回来后把标签加权回填到 doc.tagBoost，并让打分板失效 —— 下一批按新权重排。
   */
  private maybeRunTagging(): void {
    if (!HeartSettings.getInstance().tagMode()) {
      hilog.info(0x0001, 'HeartRadio', '打标跳过：总开关未开启');
      return;
    }
    if (TagService.getInstance().isRunning()) {
      hilog.info(0x0001, 'HeartRadio', '打标跳过：上一轮还在跑');
      return;
    }
    const throttle: string = TagService.getInstance().throttleReason();
    if (throttle.length > 0) {
      hilog.info(0x0001, 'HeartRadio', '打标跳过：%{public}s', throttle);
      return;
    }
    const items: SongItem[] = this.poolOrder.slice();
    if (items.length === 0) {
      return;
    }
    // 收藏歌曲的标签分布是真实偏好的直接反映，比关键词更准。
    const counts: Map<string, number> = new Map<string, number>();
    const favs: Set<string> = this.favoriteKeys();
    favs.forEach((key: string) => {
      const doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc === undefined) {
        return;
      }
      const tags: string[] = TagStore.getInstance().getLoose(doc.name, doc.singer);
      for (const tag of tags) {
        const canonical: string = normalizeTag(tag);
        counts.set(canonical, (counts.get(canonical) ?? 0) + 1);
      }
    });
    const profile: TagMatcher = TagMatcher.fromCounts(counts);
    hilog.info(0x0001, 'HeartRadio', '画像标签：收藏 %{public}d 首，贡献 %{public}d 个标签',
      favs.size, profile.count());
    const trace: HeartTrace = HeartTrace.begin('打标');
    void TagService.getInstance().run(items, profile, (boosts: Map<string, number>) => {
      let applied: number = 0;
      const negativeStore: NegativeTags = NegativeTags.getInstance();
      negativeStore.reevaluate(Date.now());
      const explicitNegatives: string[] = negativeStore.explicitList();
      const autoNegatives: string[] = negativeStore.autoList();
      const kwState = this.profile.keywordState();
      const metaWords: string[] = descFallbackMetaWords(this.profile.description());
      const conditions: DescCondition[] = parseDescConditions(this.profile.description());
      // 用当前库内的 doc 重算，避免 TagService 的旧快照/键不一致。
      this.docsByKey.forEach((doc: HeartDoc, _key: string) => {
        const tags: string[] = TagStore.getInstance().getLoose(doc.name, doc.singer);
        if (tags.length === 0) {
          return;
        }
        let boost: number = profile.boostOf(tags);
        const kwBoost: number = tagBoostByDims(tags, kwState.user, metaWords);
        if (kwBoost > boost) {
          boost = kwBoost;
        }
        // 自述条件化：如「古风偏柔情 / 粤语快歌兴趣低」
        const condBoost: number = conditionAdjust(tags, conditions);
        if (condBoost !== 0) {
          boost = Math.max(0, boost + condBoost);
        }
        // 负向偏好：显式「不感兴趣」满额扣分，自动来源（跳过/内容字段）只扣一半
        let penalty: number = 0;
        if (explicitNegatives.length > 0) {
          penalty += tagPenaltyByDims(tags, explicitNegatives);
        }
        if (autoNegatives.length > 0) {
          penalty += 0.5 * tagPenaltyByDims(tags, autoNegatives);
        }
        if (penalty > 0) {
          boost = Math.max(0, boost - penalty);
        }
        doc.tagBoost = boost;
        if (boost > 0) {
          applied += 1;
        }
      });
      this.engine.invalidateBoard();
      trace.mark('回填');
      trace.note(`回填 ${applied} 首`);
      trace.end('打标完成');
      hilog.info(0x0001, 'HeartRadio', '标签重排：回填 %{public}d 首，下一批按新权重排', applied);
    });
  }
  /**
   * P2：用播放历史训 item2vec，并把「最近在听的中心向量」挂成打分器
   *
   * 数据来自 ListenLog 的原始记录（带 startedAt）：按 30 分钟切会话，再喂给 skip-gram。
   * 记录太少（< 5 条）或者训不出来时，把打分器置空 —— 排序退回内容相似，不会崩。
   */
  private trainSeq(): void {
    try {
      const log = ListenLog.getInstance();
      const records = log.allRecords();
      if (records.length < 5) {
        this.engine.setSeqScorer(null);
        return;
      }
      const sorted: ListenRecord[] = records.slice()
        .sort((a: ListenRecord, b: ListenRecord) => a.startedAt - b.startedAt);
      const sequences: string[][] = [];
      let current: string[] = [];
      let lastTs: number = 0;
      for (const record of sorted) {
        if (record.startedAt <= 0) {
          continue;
        }
        const song: ListenSong | undefined = log.songByKey(record.songKey);
        if (song === undefined) {
          continue;
        }
        if (lastTs > 0 && record.startedAt - lastTs > SEQ_GAP_MS && current.length > 0) {
          sequences.push(current);
          current = [];
        }
        current.push(songKeyOf(song.name, song.singer));
        lastTs = record.startedAt;
      }
      if (current.length > 0) {
        sequences.push(current);
      }
      this.seq.train(sequences);
      if (!this.seq.isTrained) {
        this.engine.setSeqScorer(null);
        return;
      }
      // 中心向量取「最近 50 首」：越近越能代表这个阶段在听什么
      const recentKeys: string[] = [];
      for (let i = sequences.length - 1; i >= 0 && recentKeys.length < 50; i--) {
        const seq: string[] = sequences[i];
        for (let j = seq.length - 1; j >= 0 && recentKeys.length < 50; j--) {
          recentKeys.push(seq[j]);
        }
      }
      const centroid: Float32Array | null = this.seq.centroidOf(recentKeys);
      if (centroid === null) {
        this.engine.setSeqScorer(null);
        return;
      }
      this.engine.setSeqScorer((doc: HeartDoc): number => {
        const vec: Float32Array | null = this.seq.vectorOf(songKeyOf(doc.name, doc.singer));
        if (vec === null) {
          return 0;
        }
        return cosine(vec, centroid);
      });
      console.info(`heart seq: ${this.seq.size} 首嵌入 / ${sequences.length} 个会话`);
    } catch (e) {
      // 序列特征是加分项：训失败就退回内容相似，不能让整页推荐挂掉
      this.engine.setSeqScorer(null);
    }
  }

  /** 每首歌的真实播放次数（按「歌名+歌手」认歌，跨音源合并） */
  private playCounts(): Map<string, number> {
    const counts: Map<string, number> = new Map<string, number>();
    try {
      const log = ListenLog.getInstance();
      const records: ListenRecord[] = log.allRecords();
      for (const record of records) {
        // 30 秒以下不算一次播放：与 ListenLog 的计数口径保持一致
        if (record.playedMs < HEART_PLAY_MS) {
          continue;
        }
        const song: ListenSong | undefined = log.songByKey(record.songKey);
        if (song === undefined) {
          continue;
        }
        const key: string = songKeyOf(song.name, song.singer);
        counts.set(key, (counts.get(key) ?? 0) + 1);
      }
    } catch (e) {
      // 统计失败不影响出歌：所有 doc 的 plays 保持 0，热度项自然为 0
    }
    return counts;
  }

  /** 成批出歌（同一池子里换一批；按身份跨音源去重） */
  /**
   * 把一批歌标记成「已经出过」
   *
   * 场景：冷启动时首屏用的是**上次队列**（resumeCards），那些歌并没有经过
   * `batch()`，所以 `shownIds/shownKeys` 里没有它们。之后补歌时引擎认为它们
   * 「没出过」，又把它们排进来 —— 表现就是每批 10 首里有 2~3 首是队列里已有的，
   * 被 appendToQueue 判重丢掉，用户看到的就是「补了但只多了几首」。
   */
  markShown(items: SongItem[]): void {
    const keys: string[] = [];
    for (const item of items) {
      const key: string = songKeyOfItem(item);
      this.shownIds.add(item.id);
      this.shownKeys.add(key);
      keys.push(key);
    }
    if (keys.length > 0) {
      // 也写进跨会话记录：这批是「上次队列」，先按临时排除记
      HeartSeen.getInstance().add(keys, HeartSettings.getInstance().tempExcludeMs());
    }
    // P0 曝光：这批歌已经推到用户面前（含来源，便于后续归因）
    for (const item of items) {
      const doc: HeartDoc | undefined = this.docsById.get(item.id);
      HeartImpr.getInstance().see(item.name, item.singer,
        doc === undefined ? '' : doc.recallOrigin);
    }
  }

  /**
   * 这些歌真的被用户看到了 → 才进「挑了没听」的排除池（HeartSeen）。
   * 出歌时只进本会话去重 + HeartShown 短冷却，未看到的歌不再被顺手排除 24 小时。
   */
  markSeen(items: SongItem[]): void {
    if (items.length === 0) {
      return;
    }
    const keys: string[] = [];
    for (const item of items) {
      keys.push(songKeyOfItem(item));
    }
    HeartSeen.getInstance().add(keys, HeartSettings.getInstance().tempExcludeMs());
  }

  /** 快速取批（无 MMR）：启动预热专用，见 HeartEngine.nextBatchFast */
  batchFast(count: number): ExploreCard[] {
    if (!this.ready) {
      return [];
    }
    this.applyExploreSettings();
    if (this.flavorProfileSig() !== this.flavorSignature) {
      this.rebuildFlavorAnchors();
    }
    const seenKeys: string[] = [];
    const picks: HeartPick[] = this.engine.nextBatchFast(count, this.shownIds);
    const out: ExploreCard[] = [];
    for (const pick of picks) {
      if (pick.item === null) {
        continue;
      }
      const song: SongItem | undefined = this.songs.get(pick.item.doc.id);
      if (song === undefined) {
        continue;
      }
      const key: string = songKeyOfItem(song);
      this.shownIds.add(song.id);
      this.shownKeys.add(key);
      seenKeys.push(key);
      out.push(new ExploreCard(song, pick));
    }
    return out;
  }

  /** 把收藏过的歌在屏幕上均匀隔开（探索感不被连续收藏歌吃掉） */
  private spreadLiked(cards: ExploreCard[]): ExploreCard[] {
    if (cards.length < 3) {
      return cards;
    }
    const liked: ExploreCard[] = [];
    const rest: ExploreCard[] = [];
    for (const card of cards) {
      if (this.isLiked(card.item)) {
        liked.push(card);
      } else {
        rest.push(card);
      }
    }
    if (liked.length === 0 || rest.length === 0) {
      return cards;
    }
    const out: ExploreCard[] = [];
    if (liked.length >= rest.length) {
      let i: number = 0;
      let j: number = 0;
      while (i < rest.length || j < liked.length) {
        if (i < rest.length) {
          out.push(rest[i]);
          i += 1;
        }
        if (j < liked.length) {
          out.push(liked[j]);
          j += 1;
        }
      }
      return out;
    }
    for (const card of rest) {
      out.push(card);
    }
    const gap: number = rest.length + 1;
    for (let k = liked.length - 1; k >= 0; k--) {
      const pos: number = Math.min(out.length - 1,
        Math.round((k + 1) * gap / (liked.length + 1)) + k);
      out.splice(Math.max(0, pos), 0, liked[k]);
    }
    return out;
  }

  batch(count: number): ExploreCard[] {
    const seenKeys: string[] = [];
    if (!this.ready) {
      return [];
    }
    this.applyExploreSettings();
    if (this.flavorProfileSig() !== this.flavorSignature) {
      this.rebuildFlavorAnchors();
    }
    const out: ExploreCard[] = [];
    /*
     * 同艺人每批上限（定稿 §5 的护栏之二）：以歌找歌很容易把同一个人的歌全捞进来，
     * 一屏 20 首里 8 首同一个人，观感像「只推一个歌手」。被挡掉的记进 shown，
     * 不然引擎下一批还会继续挑它。
     */
    let seedPicks: number = 0;
    const capOn: boolean = HeartSettings.getInstance().artistCapEnabled();
    const cap: number = HeartSettings.getInstance().artistCapPerBatch();
    const singerUsed: Map<string, number> = new Map<string, number>();
    let artistDropped: number = 0;
    let likedDropped: number = 0;
    let diversityDropped: number = 0;
    let rounds: number = 0;
    const likedDropPercent: number = HeartSettings.getInstance().likedDropPercent();
    // 最终批次也要守住年代/专辑上限：引擎每轮各自算配额，跨补问轮次时由这里兜底
    const batchQuota: DiversityQuota = new DiversityQuota(count,
      HeartSettings.getInstance().eraDiversity() ? 0.5 : 0,
      HeartSettings.getInstance().albumDiversity() ? 0.25 : 0);
    /*
     * 收藏歌过滤 / 同艺人上限 / 已出过都会吃掉配额；不够就最多补问 3 轮。
     * 收藏歌按设置概率筛掉（默认 100% = 不参与探索），收藏歌只可能来自召回，
     * 不再主动塞进推荐屏。
     */
    while (out.length < count && rounds < 3) {
      rounds += 1;
      const picks: HeartPick[] = this.engine.nextBatch(count - out.length, this.shownIds);
      if (picks.length === 0) {
        break;
      }
      for (let i = 0; i < picks.length; i++) {
        const pick: HeartPick = picks[i];
        if (pick.item === null) {
          continue;
        }
        const song: SongItem | undefined = this.songs.get(pick.item.doc.id);
        if (song === undefined) {
          continue;
        }
        const key: string = songKeyOfItem(song);
        if (this.shownKeys.has(key)) {
          continue;
        }
        if (this.isLiked(song) && Math.random() * 100 < likedDropPercent) {
          likedDropped += 1;
          this.shownIds.add(song.id);
          this.shownKeys.add(key);
          continue;
        }
        if (capOn) {
          const singerKey: string = song.singer.length > 0 ? song.singer : song.name;
          const used: number = singerUsed.get(singerKey) ?? 0;
          if (!artistCapAllows(used, cap)) {
            artistDropped += 1;
            this.shownIds.add(song.id);
            this.shownKeys.add(key);
            continue;
          }
          singerUsed.set(singerKey, used + 1);
        }
        if (!batchQuota.allows(pick.item.doc)) {
          diversityDropped += 1;
          this.shownIds.add(song.id);
          this.shownKeys.add(key);
          continue;
        }
        batchQuota.add(pick.item.doc);
        this.shownIds.add(song.id);
        this.shownKeys.add(key);
        seenKeys.push(key);
        const origin: string = pick.item.doc.recallOrigin;
        if (origin.startsWith('seed-')) {
          seedPicks += 1;
        }
        out.push(new ExploreCard(song, pick));
      }
    }
    if (seenKeys.length > 0) {
      // 出过 ≠ 看到：只进短冷却；真正看到时由 markSeen() 进「挑了没听」的 24h 排除池。
      if (HeartSettings.getInstance().shownCooldownEnabled()) {
        HeartShown.getInstance().add(seenKeys, HeartSettings.getInstance().shownCooldownMs());
      }
    }
    if (likedDropped > 0) {
      hilog.info(0x0001, 'HeartRadio', '过滤收藏歌：%{public}d 首（概率 %{public}d%%）',
        likedDropped, likedDropPercent);
    }
    if (artistDropped > 0) {
      hilog.info(0x0001, 'HeartRadio', '同艺人上限：挡掉 %{public}d 首（每批每人最多 %{public}d 首）',
        artistDropped, cap);
    }
    if (diversityDropped > 0) {
      hilog.info(0x0001, 'HeartRadio', '年代/专辑多样性：挡掉 %{public}d 首（年代≤%{public}d%%，专辑≤%{public}d%%）',
        diversityDropped, HeartSettings.getInstance().eraDiversity() ? 50 : 0,
        HeartSettings.getInstance().albumDiversity() ? 25 : 0);
    }
    if (seedPicks > 0) {
      hilog.info(0x0001, 'HeartRadio', '本批种子来源 %{public}d/%{public}d 首（占比 %{public}d%%）',
        seedPicks, out.length, Math.round(seedPicks * 100 / (out.length === 0 ? 1 : out.length)));
    }
    return HeartSettings.getInstance().likedSpread() ? this.spreadLiked(out) : out;
  }

  /**
   * 换一批：再取一屏新歌（**已经出过的不会再出现**）
   *
   * 为什么用户会觉得「总是那几首」：首页那 20 张会一直摆着，只有滑到底才补；
   * 而补的新歌虽然是未展示过的，但如果一直不换屏，看到的永远是同一屏。
   * 这里把「当前这批」直接丢掉、按未展示集合重新取一屏，才叫真的换一批。
   *
   * 池子取空了（不足 count）会自动补一轮候选再取，所以连点也不会空屏。
   */
  /** 池子全量（按建池时的排序）。换新后直接拿它填播放队列。 */
  get allPool(): SongItem[] {
    return this.poolOrder;
  }

  /** 当前池子里有多少首（0 = 还没建过池） */
  get pooled(): number {
    return this.poolSize;
  }

  async reshuffle(count: number): Promise<ExploreCard[]> {
    let cards: ExploreCard[] = this.batch(count);
    if (cards.length >= count) {
      return cards;
    }
    // 池子见底：补一轮再取剩下的一半；补池也失败就返回手上这些
    const fresh: number = await this.refresh();
    if (fresh > 0) {
      cards = cards.concat(this.batch(count - cards.length));
    }
    return cards;
  }

  rerankUpcoming(cards: ExploreCard[]): ExploreCard[] {
    for (const card of cards) {
      this.shownIds.delete(card.item.id);
      this.shownKeys.delete(songKeyOfItem(card.item));
    }
    const ranked = this.batch(cards.length);
    for (const card of cards) {
      const key = songKeyOfItem(card.item);
      if (ranked.length < cards.length && !this.shownKeys.has(key)) {
        ranked.push(card);
        this.shownIds.add(card.item.id);
        this.shownKeys.add(key);
      }
    }
    return ranked;
  }

  /** 这首是否已收藏（按歌名+歌手，不分音源） */
  isLiked(item: SongItem): boolean {
    const key: string = songKeyOfItem(item);
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    for (let i = 0; i < favs.length; i++) {
      if (songKeyOfItem(favs[i]) === key) {
        return true;
      }
    }
    return false;
  }

  /** 喜欢：收藏（已在别的音源收藏过就不重复加）+ 回写正反馈 */
  like(item: SongItem): void {
    const key: string = songKeyOfItem(item);
    /*
     * 先记进 likedKeys 再动收藏：addFavorite 会同步发布收藏变更，
     * 全局 syncLikes 若在 likedKeys 更新前跑，会把这一笔当「外部新增」再记一次。
     */
    this.likedKeys.add(key);
    if (!this.isLiked(item)) {
      PlaySession.getInstance().addFavorite(item);
    }
    ListenLog.getInstance().noteLiked(key, true);
    // 喜欢会顺带换种子（画像锚点跟上），但不开种子折扣：这是正常收听，不是「以歌找歌」
    this.setSessionSeed(item, false);
    const doc: HeartDoc | undefined = this.docsByKey.get(key);
    if (doc !== undefined && !doc.liked) {
      doc.liked = true;
      this.engine.observe(doc, FB_LIKE, 1, this.feedback.seedFactorFor(doc));
    }
  }

  /**
   * 取消喜欢：把同一身份的所有收藏都摘掉
   *
   * 画像那一笔由全局 syncLikes 在收藏变更回调里扣（保证来自播放器/系统媒体键的
   * 取消收藏也会扣），这里不再重复调 engine.unlike，避免一次取消扣两遍。
   */
  unlike(item: SongItem): void {
    const key: string = songKeyOfItem(item);
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    const ids: string[] = [];
    for (let i = 0; i < favs.length; i++) {
      if (songKeyOfItem(favs[i]) === key) {
        ids.push(favs[i].id);
      }
    }
    for (let i = 0; i < ids.length; i++) {
      PlaySession.getInstance().removeFavorite(ids[i]);
    }
  }

  /**
   * 和真实收藏对账（播放器里收藏/取消收藏都会走到这里）
   *
   * 事实源是 PlaySession 的收藏；这里只同步画像，不改收藏本身。
   */
  syncLikes(): void {
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    const favKeys: Set<string> = this.favoriteKeys();
    // 1. 取消的：扣回那一笔亲和（只对当前候选池里的歌；池外的没有 doc 可扣）
    const removed: string[] = [];
    this.likedKeys.forEach((key: string) => {
      if (!favKeys.has(key)) {
        removed.push(key);
      }
    });
    for (let i = 0; i < removed.length; i++) {
      const key: string = removed[i];
      this.likedKeys.delete(key);
      const doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc !== undefined && doc.liked) {
        doc.liked = false;
        this.engine.unlike(doc);
      }
      ListenLog.getInstance().noteLiked(key, false);
    }
    // 2. 新增的：池内歌直接记；池外歌按需编码（批量导入/恢复不灌，避免一次冲掉画像）
    const added: string[] = [];
    favKeys.forEach((key: string) => {
      if (!this.likedKeys.has(key)) {
        added.push(key);
      }
    });
    const bulk: boolean = added.length > BULK_LIKE_LIMIT;
    for (let i = 0; i < added.length; i++) {
      const key: string = added[i];
      this.likedKeys.add(key);
      ListenLog.getInstance().noteLiked(key, true);
      let doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc === undefined) {
        if (bulk) {
          continue;
        }
        for (let j = 0; j < favs.length; j++) {
          if (songKeyOfItem(favs[j]) === key) {
            doc = docOfItem(favs[j], true, 0);
            break;
          }
        }
      }
      if (doc !== undefined && !doc.liked) {
        doc.liked = true;
        this.engine.observe(doc, FB_LIKE, 1, this.feedback.seedFactorFor(doc));
      }
    }
  }

  /**
   * 用户点了「不感兴趣」（队列菜单 / 长按）
   *
   * 除了写进「不喜欢的歌曲」过滤候选池，还要进画像：一次 FB_SKIP（负亲和 + 跳过计数）。
   * 池外的歌也能记：按需建 doc、引擎按需编码。
   */
  dislikeItem(item: SongItem): void {
    const key: string = songKeyOfItem(item);
    // 不喜欢的歌曲名单也写进同步用的 LocalLibrary（候选池/推荐页都会按它过滤）
    LocalLibrary.getInstance().addDislike(item.name, item.singer);
    const doc: HeartDoc = this.docsByKey.get(key) ?? docOfItem(item, this.isLiked(item), 0);
    this.engine.observe(doc, FB_SKIP, 1, this.feedback.seedFactorFor(doc));
    const tags: string[] = TagStore.getInstance().get(item.name, item.singer);
    if (tags.length > 0) {
      NegativeTags.getInstance().addTags(tags);
    }
  }

  /** 用户真的把这首播了 */
  played(id: string): void {
    const doc: HeartDoc | undefined = this.docsById.get(id);
    if (doc !== undefined) {
      this.engine.recordStart(doc.id);
      /*
       * 开始播了，但还没听满 30 秒：先按「挑了没听」的临时排除记。
       * 真正听满 30 秒时，onListenRecord 会升级成「听过」的 playedCooldown。
       * 以前这里直接写 playedCooldown，导致刚点开就切的歌也被当成听过。
       */
      HeartSeen.getInstance().add([songKeyOf(doc.name, doc.singer)],
        HeartSettings.getInstance().tempExcludeMs());
    }
  }

  /** 清空运行时状态 */
  reset(): void {
    this.engine.reset();
    this.shownIds = new Set<string>();
    this.shownKeys = new Set<string>();
  }
}

/**
 * 全局共享的心动实例
 *
 * 探索页与「设置 - 导入口味」共用同一个实例：画像只有一份，导入完往回走，
 * 探索页下一批立刻按新口味排，不需要重启也不需要跨组件传引用。
 */
let sharedRadio: HeartRadio | null = null;

export function sharedHeartRadio(): HeartRadio {
  if (sharedRadio === null) {
    sharedRadio = new HeartRadio();
  }
  return sharedRadio;
}/**
 * 候选池缓存开关（实验）
 *
 * 关掉之后每次建池都现拉一遍，不读也不写 `heart_cache.ndjson`：
 *   - 好处：池子永远是「这一次召回的结果」，不会把上一次的残留（已拉黑的、
 *     已经听腻的、来源已经下线）带进来；
 *   - 代价：冷启动进探索页要等一轮召回（日志里约 5 秒首批），而且离线时没歌可放。
 *
 * 现在先关掉，验证「池子干净」这件事对推荐质量的影响。
 */
/** 启动预热时填进播放队列的条数（够放半小时，多了启动慢） */
/** 听过的歌冷却结束、回到池子时的加权（刻意很小：只让它稍微靠前，不能盖过相似度） */
const RETURNING_BOOST: number = 0.12;

/** 建池时最多用多少条排除记录（792 条时曾把 1102 首召回砍到只剩 310 首） */
const EXCLUDE_LIMIT: number = 400;

const STARTUP_QUEUE_SIZE: number = 30;

/**
 * 候选池缓存开关
 *
 * 打开（当前）：建池结果写 `heart_cache.ndjson`，下次启动/进探索页直接从文件恢复，
 * 不联网。用户手动「换新」时才重新召回并覆盖文件。
 * 关掉：每次进探索页都要重新拉一轮网络（5 秒左右）。
 */
const USE_POOL_CACHE: boolean = true;
