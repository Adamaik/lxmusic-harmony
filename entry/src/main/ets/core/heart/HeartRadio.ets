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

import { PlaySession, SongItem } from '../player/PlaySession';
import { LocalMusic } from '../local/LocalMusic';
import { ListenLog, ListenRecord, ListenSong } from '../history/ListenLog';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RecommendSettings } from '../settings/RecommendSettings';
import {
  FB_COMPLETE,
  FB_PLAY,
  FB_LIKE,
  FB_SKIP,
  HEART_PLAY_MS,
  HeartDoc,
  HeartOptions,
  HeartPick
} from './HeartTypes';
import { completionRatio, feedbackWeight } from './HeartFeedback';
import { HeartEngine } from './HeartEngine';
import { HeartPool, HeartPoolResult, PoolCtx } from './HeartPool';
import { HeartCache } from './HeartCache';
import { songKeyOf, songKeyOfItem } from './HeartIdentity';
import { HeartSeqModel, SEQ_GAP_MS } from './HeartSeq';
import { cosine } from './HeartEncoder';

/** 一次从历史里取多少首建画像 */
const INTEREST_HISTORY: number = 200;
/** 最近听过的这几首不放进候选 */
const EXCLUDE_RECENT: number = 6;
/** 种子（锚点）最多几个 */
const SEED_MAX: number = 8;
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

  private engine: HeartEngine = new HeartEngine(new HeartOptions());
  private docsById: Map<string, HeartDoc> = new Map<string, HeartDoc>();
  private docsByKey: Map<string, HeartDoc> = new Map<string, HeartDoc>();
  private songs: Map<string, SongItem> = new Map<string, SongItem>();
  private interestDocs: HeartDoc[] = [];
  private sessionSeed: HeartDoc | null = null;
  private consecutiveSkips: number = 0;
  /** P2：会话序列嵌入（item2vec），随播放历史增长重训 */
  private seq: HeartSeqModel = new HeartSeqModel();
  /** 刷新流水线单飞标记（两阶段都跑完才释放） */
  private refreshing: boolean = false;
  /** 上次重建画像的时刻（配合 INTEREST_TTL_MS 做缓存） */
  private interestAt: number = 0;
  /** 上次写缓存时刻（节流用） */
  private lastCacheSaveAt: number = 0;

  setSessionSeed(item: SongItem): void {
    this.sessionSeed = docOfItem(item, this.isLiked(item), 0);
    this.consecutiveSkips = 0;
    if (this.ready) { this.engine.setSeeds([this.sessionSeed]); }
  }

  finishListen(item: SongItem, playedMs: number, durationMs: number, swiped: boolean): void {
    if (playedMs <= 0 || this.isLiked(item)) { return; }
    const doc = this.docsById.get(item.id) ?? docOfItem(item, false, 0);
    const duration = durationMs > 0 ? durationMs : doc.durationMs;
    const ratio = completionRatio(playedMs, duration);
    /*
     * 强度按完播率连续给：听 30% 和听 80% 都是「一次播放」，但后者更能说明喜欢。
     * 以前两者对画像的贡献完全一样（FB_PLAY 甚至不动口味向量），这条信号白白丢了。
     */
    const weight: number = feedbackWeight(playedMs, duration);
    if (duration > 0 && ratio >= 0.85) {
      this.engine.observe(doc, FB_COMPLETE, 1);
    } else if (playedMs >= 30000 || (duration > 0 && ratio >= 0.2)) {
      this.engine.observe(doc, FB_PLAY, weight);
    } else if (swiped) {
      this.engine.observe(doc, FB_SKIP, 1);
      this.consecutiveSkips++;
      if (this.consecutiveSkips >= 2 && this.sessionSeed !== null) {
        this.sessionSeed = null;
        this.engine.setSeeds(this.seeds);
      }
      return;
    } else {
      return;
    }
    this.consecutiveSkips = 0;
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
    let count: number = 0;
    for (const item of items) {
      const doc: HeartDoc = docOfItem(item, true, 0);
      this.engine.absorbDoc(doc, weight);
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
    const cached = await HeartCache.getInstance().load(RecommendSettings.getInstance().getSource(), fresh, collected, origins);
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
  async refresh(): Promise<number> {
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
    const source: string = RecommendSettings.getInstance().getSource();
    const heartEnabled: boolean = RecommendSettings.getInstance().getHeartEnabled();
    const preferOriginal: boolean = RecommendSettings.getInstance().getPreferOriginal() && heartEnabled;
    /*
     * 心动模式总开关：关着时把实验项权重清零（原唱降权 / 会话序列 / 播放熟悉度都不参与），
     * 并走「原版建池」——不再拆 300 首批 + 后台五步，也不写首屏快照。
     */
    const weights = this.engine.weightsRef();
    weights.cover = preferOriginal ? 0.45 : 0;
    weights.seq = heartEnabled ? 0.25 : 0;
    weights.plays = heartEnabled ? 0.3 : 0;
    weights.pop = heartEnabled ? 0.25 : 0;
    if (!heartEnabled) {
      return await this.refreshClassic(source);
    }
    /*
     * 分步加载：先跑「快入口」（账号推荐 + 榜单首页 + 一个关键词的歌单 + 收藏歌单），
     * 拿到几百首就入库出歌；剩下的入口后台继续往同一个 ctx 里加，加完再增量入库。
     *
     * 进探索页的等待从「七个入口全跑完（10 秒左右）」变成「最快那批（2~3 秒）」。
     */
    const startedAt: number = Date.now();
    const ctx: PoolCtx = HeartPool.createContext(source, this.interestDocs,
      this.recentKeys(), this.recentIds(), preferOriginal);
    const quick: HeartPoolResult = await HeartPool.quickPhase(ctx, startedAt);
    if (quick.songs.length === 0) {
      // 下面两条早退分支自己放锁（正常分支由 finishRest 放）
      // 快入口全军覆没（没登录 + 榜单挂了）：退回完整构建
      const full: HeartPoolResult = await HeartPool.build(source, this.interestDocs,
        this.recentKeys(), this.recentIds(), preferOriginal);
      if (full.songs.length === 0) {
        this.refreshing = false;
        return 0;
      }
      void HeartCache.getInstance().save(source, full.songs, full.fresh, full.collectedKeys, full.origins);
      await this.applyLibrary(full.songs, full.fresh, full.collectedKeys, full.origins, full.pop);
      return full.songs.length;
    }

    await this.applyLibrary(quick.songs, quick.fresh, quick.collectedKeys, quick.origins, quick.pop);
    this.saveCacheThrottled(source);
    // 后台补齐其余入口；失败不影响已经出的歌
    void this.finishRest(ctx, source);
    return quick.songs.length;
  }

  /**
   * 原版建池（心动模式总开关关着时走这条路）
   *
   * 与分步加载的区别：不拆阶段、不做后台补齐、不写首屏快照 —— 建完直接入库，
   * 就是这些实验功能加进来之前的行为。
   */
  private async refreshClassic(source: string): Promise<number> {
    try {
      const full: HeartPoolResult = await HeartPool.build(source, this.interestDocs,
        this.recentKeys(), this.recentIds(), false, false);
      if (full.songs.length === 0) {
        return 0;
      }
      await this.applyLibrary(full.songs, full.fresh, full.collectedKeys, full.origins, full.pop);
      this.saveCacheThrottled(source);
      return full.songs.length;
    } finally {
      this.refreshing = false;
    }
  }

  /**
   * 卸载候选池（设置页手动操作用）
   *
   * 清掉引擎里的候选库、歌单映射与已展示记录，并删掉落盘缓存。
   * **画像不动**（口味向量、亲和、黑名单都在 HeartStore 里），所以重建之后
   * 排序依据还是你原来的口味。
   */
  unloadPool(): void {
    this.engine.clearLibrary();
    this.songs = new Map<string, SongItem>();
    this.docsById = new Map<string, HeartDoc>();
    this.docsByKey = new Map<string, HeartDoc>();
    this.shownKeys = new Set<string>();
    this.shownIds = new Set<string>();
    this.ready = false;
    this.poolSize = 0;
    HeartCache.getInstance().clear();
    hilog.info(0x0001, 'HeartRadio', '候选池已卸载');
  }

  /** 重新加载候选池：跳过单飞与写盘节流，强制重建一次 */
  async reloadPool(): Promise<number> {
    this.refreshing = false;
    this.lastCacheSaveAt = 0;
    hilog.info(0x0001, 'HeartRadio', '手动重新加载候选池…');
    return await this.refresh();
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
        const part: HeartPoolResult = HeartPool.assemble(ctx);
        if (part.songs.length === 0) {
          continue;
        }
        /*
         * 每一步都写盘是之前忽略的大坑：s.writeSync 是**同步**文件 IO，
         * 一次写几百首（含 musicInfoJson，约 1~2MB）会把 JS 线程整个卡住几秒，
         * 探针日志里那几条 Probe: main thread stalled 4200ms 就是它。
         * 现在只在整轮补完之后写一次，且 30 秒内不重复写。
         */
        await this.applyLibrary(part.songs, part.fresh, part.collectedKeys, part.origins, part.pop);
        // 每批之间歇一下，把主线程让给渲染
        await new Promise<void>((resolve: () => void) => {
          setTimeout(() => {
            resolve();
          }, 2000);
        });
      }
      // 整轮补完写一次盘
      this.saveCacheThrottled(source);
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
      void HeartCache.getInstance().save(source, songs, fresh, collected, origins);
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
    origins?: Map<string, string>, pop?: Map<string, number>): Promise<void> {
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
    if (this.sessionSeed !== null) {
      this.engine.setSeeds([this.sessionSeed]);
    } else if (this.seeds.length > 0) {
      this.engine.setSeeds(this.seeds);
    }
    this.poolSize = items.length;
    this.ready = true;
    hilog.info(0x0001, 'HeartRadio', 'applyLibrary %{public}d 首，用时 %{public}dms',
      items.length, Date.now() - applyAt);
    // P2：库装好之后再训会话嵌入（它要的是播放历史，与候选池无关，但放在这里能保证
    // 只有一次训练，而且赶在第一批出歌之前）
    // 总开关关着时不训序列模型（权重本来就 0，训了也是白花 80ms）
    if (RecommendSettings.getInstance().getHeartEnabled()) {
      this.trainSeq();
    }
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
  batch(count: number): ExploreCard[] {
    if (!this.ready) {
      return [];
    }
    const picks: HeartPick[] = this.engine.nextBatch(count, this.shownIds);
    const out: ExploreCard[] = [];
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
      this.shownIds.add(song.id);
      this.shownKeys.add(key);
      out.push(new ExploreCard(song, pick));
    }
    return out;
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
    if (!this.isLiked(item)) {
      PlaySession.getInstance().addFavorite(item);
    }
    this.likedKeys.add(key);
    this.setSessionSeed(item);
    const doc: HeartDoc | undefined = this.docsByKey.get(key);
    if (doc !== undefined) {
      doc.liked = true;
      this.engine.observe(doc, FB_LIKE);
    }
  }

  /** 取消喜欢：把同一身份的所有收藏都摘掉 + 扣回画像那一笔 */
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
    this.likedKeys.delete(key);
    const doc: HeartDoc | undefined = this.docsByKey.get(key);
    if (doc !== undefined) {
      doc.liked = false;
      this.engine.unlike(doc);
    }
  }

  /**
   * 和真实收藏对账（播放器里收藏/取消收藏都会走到这里）
   *
   * 事实源是 PlaySession 的收藏；这里只同步画像，不改收藏本身。
   */
  syncLikes(): void {
    const favKeys: Set<string> = this.favoriteKeys();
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
      if (doc !== undefined) {
        doc.liked = false;
        this.engine.unlike(doc);
      }
    }
    favKeys.forEach((key: string) => {
      if (this.likedKeys.has(key)) {
        return;
      }
      const doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc !== undefined && !doc.liked) {
        doc.liked = true;
        this.likedKeys.add(key);
        this.engine.observe(doc, FB_LIKE);
      }
    });
  }

  /** 用户点了「不想听」/ 下滑跳过 */
  dislike(id: string): void {
    const doc: HeartDoc | undefined = this.docsById.get(id);
    if (doc !== undefined) {
      this.engine.observe(doc, FB_SKIP);
    }
  }

  /** 用户真的把这首播了 */
  played(id: string): void {
    const doc: HeartDoc | undefined = this.docsById.get(id);
    if (doc !== undefined) {
      this.engine.recordStart(doc.id);
    }
  }

  /** 这首自然播完了（不算跳过，中等正反馈） */
  completed(id: string): void {
    const doc: HeartDoc | undefined = this.docsById.get(id);
    if (doc !== undefined) {
      this.engine.observe(doc, FB_COMPLETE);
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
}
