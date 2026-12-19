/**
 * 心动模式 · 全网候选池
 *
 * 分工（这是整个设计的关键）：
 *   **画像只用本地**：播放历史 / 收藏 / 本地曲库的元数据，见 HeartRadio.collectInterest
 *   **候选池来自全网**：这里的目录层四入口（榜单 / 推荐歌单 / 艺人作品 / 搜索），
 *   与 heartbeat_ondevice 的 pool.py 是同一套结构 —— 全量曲库只当目录，推荐只在
 *   这个几百首的池子里做。
 *
 * 为什么不能只用本地：本地曲库是用户「已经有的」，推荐本来就该推他没有的；
 * 只从本地挑，本质是个本地随机播放器，不叫心动模式。
 *
 * 所有入口都各自 try/catch：某一个平台接口挂了不影响其它入口，能拿多少算多少。
 */

import { relatedArtists } from './HeartArtistLinks';
import { CollectedPlaylists } from '../sync/CollectedPlaylists';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { getBoardSongs, getBoards, getPlaylistDetail, getRecommendPlaylists, sortListOf,
  LxBoardItem, LxListDetail, LxPlaylistItem, LxSortItem } from '../music/MusicList';
import { LxMusicInfo, searchMusicAll } from '../music/MusicSearch';
import { DismissedSongs } from '../music/DismissedSongs';
import { LocalLibrary } from '../sync/LocalLibrary';
import { cachedFavCount, fetchFavCounts } from '../music/QqFavCount';
import { normalizeText } from './HeartEncoder';
import { searchPlaylistsAll } from '../music/PlaylistSearch';
import { findArtistByName, getArtistSongs } from '../music/MusicArtist';
import { fetchTxDaily, fetchTxGuess, fetchTxRadar, fetchTxRadioStream, isTxLoggedIn } from '../music/TxRecommend';
import { PlaySession, songFromSearch, SongItem } from '../player/PlaySession';
import { HeartDoc, coverPenalty } from './HeartTypes';
import { dedupeKeywords } from './KeywordDims';
import { RecommendSettings } from '../settings/RecommendSettings';
import { songKeyOfItem } from './HeartIdentity';

/** 榜单入口：挑几张榜、每张多少首 */
const BOARD_COUNT: number = 5;
const BOARD_LIMIT: number = 50;
/** 每张榜取几页：第 2 页与第 1 页重合度很低，是「扩池」最便宜的一招 */
const BOARD_PAGES: number = 2;
/** 推荐歌单入口：取几个歌单（每个只取第一页） */
const PLAYLIST_COUNT: number = 4;
/** 每个歌单取几页 */
const PLAYLIST_PAGES: number = 2;
/**
 * 艺人作品入口：从画像里取几个高频艺人、每人多少首
 *
 * 池子扩大后从 2 人 × 20 首放宽到 3 人 × 24 首：常听艺人的作品天然是旧歌，
 * 但只取 2 人会让「翻来覆去就那几首」——旧歌多一点，不如候选面太窄。
 */
const ARTIST_COUNT: number = 3;
const ARTIST_LIMIT: number = 24;
/** 每个种子艺人取几个相似艺人（用内置关系表，不额外发请求） */
const ARTIST_NEIGHBORS: number = 2;
/** 关键词搜索：用画像里几个词、每次取多少首 */
const SEARCH_KEYWORDS: number = 3;
const SEARCH_PLAYLISTS: number = 2;
const SEARCH_LIMIT: number = 30;
/**
 * 池子上限
 *
 * 多页 + 搜索之后单轮能召回两三千首；上限留 2500，既给长尾空间，又不至于让
 * 打分（每批要对全池做粗筛）慢到卡顿。粗筛窗口同时提到 800（见 HeartEngine）。
 */
const POOL_LIMIT: number = 2500;
/** 第一步只召回这么多首：先让界面转起来，其余在后台按批补 */
export const QUICK_POOL: number = 300;
/**
 * 账号推荐入口：每个来源取多少首
 *
 * 这条只在登录了 QQ 音乐时才有，但它是**真正个性化**的那一路 ——
 * 日推 / 猜你喜欢 / 雷达 与榜单歌单的重合度很低，是解决「翻来覆去」最有效的一招。
 */
const ACCOUNT_DAILY: number = 30;
const ACCOUNT_GUESS: number = 10;
const ACCOUNT_RADAR: number = 10;
/** 账号入口单路超时：私人雷达实测 5 秒，超时直接放弃这一路，别拖住整轮 */
const ACCOUNT_TIMEOUT_MS: number = 9000;

/** 日志域沿用工程的 0x0001（ListenLog 同域），不新开 DOMAIN */
const DOMAIN: number = 0x0001;
const TAG: string = 'HeartPool';

// ------------------------------------------------------------------ 新鲜度

/** 榜单名关键词：新歌 / 飙升 / 短视频热歌这类榜整体偏新 */
const FRESH_HIGH: string[] = ['新歌', '飙升', '抖音热歌', '网络歌曲', '抖快', '流行指数'];
/** 次一级：热歌 / 综合大榜，新旧混排 */
const FRESH_MID: string[] = ['热歌', 'TOP500', '音乐风向'];
/** 明确偏旧：经典 / 怀旧 / 金曲 / 老歌类榜，最后才考虑 */
const FRESH_STALE: string[] = ['经典', '怀旧', '金曲', '老歌'];
const FRESH_HIGH_SCORE: number = 0.9;
const FRESH_MID_SCORE: number = 0.65;
const FRESH_STALE_SCORE: number = 0.1;
/** 名字里没有任何线索的榜：给个中间值，不好也不坏 */
const FRESH_UNKNOWN_SCORE: number = 0.3;
/** 歌单 / 艺人作品入口的固定新鲜度：这两条入口本身偏老歌，只给一点曝光补偿 */
const LOW_FRESH: number = 0.15;
/** 账号推荐入口的新鲜度：日推/猜你喜欢/雷达都是「当下推给你的」，按中等偏高算 */
const ACCOUNT_FRESH: number = 0.55;

/**
 * 歌单名里的「旧」信号
 *
 * 真机实测：歌单入口即使用了「最新」分类，仍然会拿到「豆瓣2018年最高评分专辑Top 10」
 * 这种 **歌单是新的、里面全是老歌** 的专辑盘 —— 分类只描述歌单的建单时间，不描述内容。
 * 拿不到歌曲发行年份，只能再退一步：按歌单**名字**里的年份/关键词把它挑出去。
 * 这是启发式，认不出来的一律当「新」保留（宁可留、不可错杀）。
 */
const OLD_PLAYLIST_WORDS: string[] = ['经典', '怀旧', '老歌', '金曲', '珍藏', '回忆', '年代'];

/** 歌单名是否明显在讲老歌（含旧年份，或含经典/怀旧一类词） */
export function playlistLooksOld(name: string): boolean {
  for (let i = 0; i < OLD_PLAYLIST_WORDS.length; i++) {
    if (name.includes(OLD_PLAYLIST_WORDS[i])) {
      return true;
    }
  }
  // 名字里的四位年份：早于「今年 - 2」就当老内容（2026 年时 2023 及更早）
  const limitYear: number = new Date().getFullYear() - 2;
  const re: RegExp = /(19|20)\d{2}/g;
  let match: RegExpExecArray | null = re.exec(name);
  while (match !== null) {
    const year: number = parseInt(match[0], 10);
    if (year <= limitYear) {
      return true;
    }
    match = re.exec(name);
  }
  return false;
}

/**
 * 歌名归一（用于「同一首歌多版本」归组）
 *
 * 去掉括号里的版本说明（「（Live）」「[伴奏]」），压掉空格与标点，统一小写。
 * 目的只是把「晴天」「晴天 (Live)」「晴天（翻唱）」归到同一组，再由原唱嫌疑度决定留谁。
 */
export function titleKeyOf(name: string): string {
  let text: string = name;
  text = text.replace(/[（(\[【][^）)\]】]*[）)\]】]/g, ' ');
  text = text.toLowerCase();
  text = text.replace(/[\s\-_.·]/g, '');
  return text;
}

/**
 * 榜单名 → 基础新鲜度权重（0~1，纯函数，便于单测）
 *
 * 洛雪给各平台的榜单顺序是写死的，也不保证「越靠前的榜越新」（酷我第一张是飙升榜，
 * 酷狗第一张是 TOP500，咪咕第一张才是新歌榜），所以先按名字打分再挑榜。
 * 判定顺序必须高优先在前：「抖音热歌榜」同时含「热歌」，但它属于短视频热歌，
 * 明显比普通热歌榜新。
 */
export function boardFreshness(name: string): number {
  const text: string = name.toUpperCase();
  for (let i = 0; i < FRESH_HIGH.length; i++) {
    if (text.includes(FRESH_HIGH[i])) {
      return FRESH_HIGH_SCORE;
    }
  }
  for (let i = 0; i < FRESH_MID.length; i++) {
    if (text.includes(FRESH_MID[i])) {
      return FRESH_MID_SCORE;
    }
  }
  for (let i = 0; i < FRESH_STALE.length; i++) {
    if (text.includes(FRESH_STALE[i])) {
      return FRESH_STALE_SCORE;
    }
  }
  return FRESH_UNKNOWN_SCORE;
}

/**
 * 榜内排名 → 新鲜度：freshBoost = boardWeight * (1 - rank / total)
 *
 * rank 从 1 开始，整体单调递减：榜首 ≈ boardWeight，榜尾 ≈ 0。拿不到发行时间时，
 * 「新歌榜第 10 首比第 30 首新」是唯一稳定成立的假设，所以用它替代发行日期。
 */
export function freshOfRank(boardWeight: number, rank: number, total: number): number {
  if (total <= 0) {
    return 0;
  }
  const decay: number = 1 - rank / total;
  if (decay <= 0) {
    return 0;
  }
  return boardWeight * decay;
}

/** 带权重与原始下标的榜单：排序用，ArkTS 不允许匿名结构 */
class BoardWeight {
  board: LxBoardItem;
  weight: number;
  /** 平台原有顺序，同权重时靠它保持稳定 */
  index: number;

  constructor(board: LxBoardItem, weight: number, index: number) {
    this.board = board;
    this.weight = weight;
    this.index = index;
  }
}

/**
 * 从平台榜单目录里挑出最像「新歌」的 count 张（纯函数，便于单测）
 *
 * 权重降序、同权保持原有顺序。这样酷我/网易会挑到「飙升榜 + 新歌榜 + 抖音热歌榜」，
 * 而不是原来那三张不知道含义的榜。
 */
export function pickBoards(boards: LxBoardItem[], count: number): LxBoardItem[] {
  const weighted: BoardWeight[] = [];
  for (let i = 0; i < boards.length; i++) {
    weighted.push(new BoardWeight(boards[i], boardFreshness(boards[i].name), i));
  }
  weighted.sort((a: BoardWeight, b: BoardWeight) => {
    if (b.weight !== a.weight) {
      return b.weight - a.weight;
    }
    return a.index - b.index;
  });
  /*
   * 在「靠前的 2 倍名额」里随机取：只按新鲜度取前 N 张的话，每次刷新的榜单组合
   * 完全一样，池子里的歌自然也是同一批 —— 这是「翻来覆去就那几首」的直接原因之一。
   * 限制在 2 倍窗口内，既保证整体偏新，又保证每次刷新换一批。
   */
  const window: LxBoardItem[] = [];
  const limit: number = Math.min(count, weighted.length);
  for (let i = 0; i < weighted.length && i < limit * 2; i++) {
    window.push(weighted[i].board);
  }
  shuffleInPlace(window);
  return window.slice(0, limit);
}

/** 原地洗牌（只用于挑榜 / 挑歌单，不需要可复现） */
function shuffleInPlace<T>(items: T[]): void {
  for (let i = items.length - 1; i > 0; i--) {
    const j: number = Math.floor(Math.random() * (i + 1));
    const tmp: T = items[i];
    items[i] = items[j];
    items[j] = tmp;
  }
}

/** 歌单分类里挑最像「新歌」的一个：最新 → 新歌 → 热歌，都没有才退回第一个 */
function pickSortIndex(sorts: LxSortItem[]): number {
  const wants: string[] = ['最新', '新歌', '热歌'];
  for (let w = 0; w < wants.length; w++) {
    const hits: number[] = [];
    for (let i = 0; i < sorts.length; i++) {
      if (sorts[i].name.includes(wants[w])) {
        hits.push(i);
      }
    }
    if (hits.length > 0) {
      // 同一档里随机挑：让每轮刷新的分类不完全相同（各分类的内容差异很大）
      return hits[Math.floor(Math.random() * hits.length)];
    }
  }
  return sorts.length > 0 ? 0 : -1;
}

/**
 * 建池结果
 *
 * 新鲜度挂不到 SongItem 上（那是播放队列的形状接口，动它会波及播放与落盘），
 * 所以随结果一起带出来，由 HeartRadio 生成 HeartDoc 时写进 doc.freshBoost。
 */
export class HeartPoolResult {
  /** 候选歌，已按新鲜度稳定排序（同分保持入口原有顺序） */
  songs: SongItem[];
  /** 身份键（歌名+歌手）→ 新鲜度 */
  fresh: Map<string, number>;

  origins: Map<string, string> = new Map<string, string>();
  collectedKeys: Set<string> = new Set<string>();
  /**
   * 身份键 → 热度（0~1）
   *
   * 基础是歌单播放量 / 榜单名次；对 QQ 歌曲再补匿名收藏数（见 QqFavCount），
   * 两者取较大值，交给 HeartEngine 的 weights.pop。
   */
  pop: Map<string, number> = new Map<string, number>();
  /** 本轮召回见过的歌单名 / 榜单名（给下一轮当关键词） */
  tags: string[] = [];

  constructor(songs: SongItem[], fresh: Map<string, number>) {
    this.songs = songs;
    this.fresh = fresh;
  }
}

/** 把「1.2万 / 3.4亿 / 12000」这类文本解析成数值 */
export function parsePlayCountText(text: string): number {
  const raw: string = text.trim();
  if (raw.length === 0) {
    return 0;
  }
  let unit: number = 1;
  let body: string = raw;
  if (raw.endsWith('亿')) {
    unit = 100000000;
    body = raw.substring(0, raw.length - 1);
  } else if (raw.endsWith('万')) {
    unit = 10000;
    body = raw.substring(0, raw.length - 1);
  }
  const value: number = parseFloat(body);
  if (isNaN(value)) {
    return 0;
  }
  return value * unit;
}

/** 播放量 → 0~1 热度（对数刻度：1 亿封顶） */
export function popularityOf(text: string): number {
  const n: number = parsePlayCountText(text);
  if (n <= 0) {
    return 0;
  }
  const score: number = Math.log10(n) / 8;
  return score > 1 ? 1 : (score < 0 ? 0 : score);
}

/** 歌曲收藏数 → 0~1 热度（与歌单播放量同一套对数刻度，1000 万左右封顶） */
function popularityOfFavCount(count: number): number {
  if (count <= 0) {
    return 0;
  }
  const score: number = Math.log10(count) / 8;
  return score > 1 ? 1 : score;
}

/** QQ 音乐歌曲的匿名搜索/列表里 musicInfo.songId 才是数字 songid */
function qqSongIdOf(song: SongItem): number {
  if (song.source !== 'tx' || song.musicInfoJson.length === 0) {
    return 0;
  }
  try {
    const info: Record<string, Object> = JSON.parse(song.musicInfoJson) as Record<string, Object>;
    const raw: Object | undefined = info['songId'];
    if (raw === undefined || raw === null) {
      return 0;
    }
    const id: number = Number(raw);
    return Number.isInteger(id) && id > 0 ? id : 0;
  } catch (e) {
    return 0;
  }
}

class FavRequestItem {
  key: string = '';
  songId: number = 0;
  fresh: number = 0;

  constructor(key: string, songId: number, fresh: number) {
    this.key = key;
    this.songId = songId;
    this.fresh = fresh;
  }
}

/** Map 取值带缺省（ArkTS 里 Map.get 是 T | undefined，这里收口一次） */
function countOf(map: Map<string, number>, key: string): number {
  const value: number | undefined = map.get(key);
  return value === undefined ? 0 : value;
}

/** 同上，新鲜度表用 */
function boostOf(map: Map<string, number>, key: string): number {
  const value: number | undefined = map.get(key);
  return value === undefined ? 0 : value;
}

/** 单个入口的耗时与产出：用来回答「哪个入口最有效率」 */
class PoolStat {
  private ms: Map<string, number> = new Map<string, number>();
  private added: Map<string, number> = new Map<string, number>();


  /** 入池成功一次就记一笔：并行时按「谁真的加进来了」算，不能用长度差 */
  bump(channel: string, count: number): void {
    this.added.set(channel, (this.added.get(channel) ?? 0) + count);
  }

  record(name: string, costMs: number): void {
    this.ms.set(name, (this.ms.get(name) ?? 0) + costMs);
  }

  /** 形如 `board 200首/1200ms(6ms/首)｜search 90首/3000ms(33ms/首)` */
  summary(): string {
    const names: string[] = ['board', 'playlist', 'artist', 'search', 'splaylist', 'account', 'collected'];
    const parts: string[] = [];
    for (const name of names) {
      const count: number = this.added.get(name) ?? 0;
      const cost: number = this.ms.get(name) ?? 0;
      if (count === 0 && cost === 0) {
        continue;
      }
      const per: number = count > 0 ? Math.round(cost / count) : 0;
      parts.push(`${name} ${count}首/${cost}ms(${per}ms/首)`);
    }
    return parts.join('｜');
  }
}

/** 关键词里没信息量的双字词，别拿去搜歌 */
const KEYWORD_STOP: string[] = [
  '的歌', '我们', '你们', '他们', '一个', '什么', '怎么', '没有', '就是', '可以',
  '这个', '那个', '不是', '时候', '因为', '所以', '如果', '还是', '真的', '一样'
];

/**
 * 从画像里提取「搜索关键词」
 *
 * 取歌名里的高频 CJK 二字词（音乐平台搜索对二字词最敏感）。这不是语义理解，
 * 只是「你常听的歌名里反复出现的词」—— 用来把搜索入口接到你的口味上，
 * 而不是随便搜个热门词。
 */
/**
 * 搜索用的关键词：**AI 词优先**，不够再用本地切词补齐
 *
 * 本地 profileKeywords() 切出来的是歌名碎片（「以后」「我们」），搜到的还是老歌；
 * AI 词是「风格 / 场景 / 情绪」，能搜到画像之外的新歌。所以顺序是 AI 在前。
 * 模型不可用时 aiKeywords 为空，这里自然退化成原来的行为。
 */
function mergedKeywords(ctx: PoolCtx, count: number): string[] {
  const raw: string[] = [];
  const seen: Set<string> = new Set<string>();
  for (const word of ctx.aiKeywords) {
    if (word.length === 0 || seen.has(word)) {
      continue;
    }
    seen.add(word);
    raw.push(word);
  }
  for (const word of profileKeywords(ctx.interest, Math.max(count * 4, 8))) {
    if (seen.has(word)) {
      continue;
    }
    seen.add(word);
    raw.push(word);
  }
  // 同维度同值只留一个：避免「粤语经典 / 港乐情歌 / 怀旧金曲」占满两个搜索名额。
  return dedupeKeywords(raw, count);
}

export function profileKeywords(interest: HeartDoc[], count: number): string[] {
  /*
   * 按「出现在多少首不同的歌里」计数，而不是总出现次数：
   * 单曲里重复多遍的词（副歌）不代表口味，跨多首歌反复出现的词才像主题。
   * 真机日志里「你的」「探故」「故知」就是阈值太松招来的噪声。
   */
  const tally: Map<string, number> = new Map<string, number>();
  for (const doc of interest) {
    const text: string = doc.name;
    const inSong: Set<string> = new Set<string>();
    for (let i = 0; i + 1 < text.length; i++) {
      const a: number = text.charCodeAt(i);
      const b: number = text.charCodeAt(i + 1);
      if (a >= 0x4E00 && a <= 0x9FFF && b >= 0x4E00 && b <= 0x9FFF) {
        const word: string = text.substring(i, i + 2);
        if (KEYWORD_STOP.includes(word) || inSong.has(word)) {
          continue;
        }
        inSong.add(word);
        tally.set(word, (tally.get(word) ?? 0) + 1);
      }
    }
  }
  const words: string[] = [];
  tally.forEach((value: number, key: string) => {
    // 至少出现在三首不同的歌里，才算真的「主题词」
    if (value >= 3) {
      words.push(key);
    }
  });
  words.sort((a: string, b: string): number => (tally.get(b) ?? 0) - (tally.get(a) ?? 0));
  return words.slice(0, count);
}

/** 建池上下文：并行入口共享的可变状态 */
export class PoolCtx {
  source: string = '';
  quality: string = '';
  preferOriginal: boolean = true;
  interest: HeartDoc[] = [];
  excludeKeys: Set<string> = new Set<string>();
  excludeIds: Set<string> = new Set<string>();
  /** 候选（顺序 = 入池顺序，最后统一重排） */
  out: SongItem[] = [];
  fresh: Map<string, number> = new Map<string, number>();
  origin: Map<string, string> = new Map<string, string>();
  seen: Set<string> = new Set<string>();
  /** 同一歌名的版本归组：歌名 → out 里的下标 */
  titleIndex: Map<string, number> = new Map<string, number>();
  result: HeartPoolResult;
  stat: PoolStat = new PoolStat();
  /** 身份键 → 热度（取多个来源里的最大值） */
  pop: Map<string, number> = new Map<string, number>();
  /** 本池已经查过/在查收藏数的歌，避免分步加载时重复请求 */
  favRequested: Set<string> = new Set<string>();
  /** 每池最多补多少首 QQ 歌曲的收藏数（20 首一批，控制请求数） */
  favBudget: number = 600;
  /** 端侧模型 / 本地词表给的搜索词（画像 → 关键词）：搜索入口会优先用它们 */
  aiKeywords: string[] = [];
  /**
   * 本轮召回见过的歌单名 / 榜单名
   *
   * 它们是现成的「风格 / 场景」标签（「影视剧里的中国风对唱」「电子梦境」），
   * 下一轮召回时当地的关键词用 —— 比从歌名切双字词强得多。
   */
  tags: string[] = [];
  /** 标签去重（tags 只保留前若干个，避免无限长） */
  private tagSeen: Set<string> = new Set<string>();

  /** 记一个来源名（歌单名 / 榜单名），供下一轮当搜索词 */
  noteTag(name: string): void {
    const key: string = name.trim();
    if (key.length === 0 || this.tagSeen.has(key)) {
      return;
    }
    if (this.tags.length >= 120) {
      return;
    }
    this.tagSeen.add(key);
    this.tags.push(key);
  }
  /** 本次建池上限（来自设置，默认 3000） */
  limit: number = 3000;

  constructor(result: HeartPoolResult) {
    this.result = result;
  }

  get full(): boolean {
    return this.out.length >= this.limit;
  }

  /**
   * 入池（去重 + 同名版本择优 + 新鲜度折扣）
   *
   * 并行之后多个入口会同时调它：JS 单线程，这里不会真的并发写，只是交错执行，
   * 所以「先到先得」的语义仍然成立（同名归组另有原唱嫌疑度兜底）。
   */
  add(info: LxMusicInfo, boost: number, channel: string, pop: number = 0): boolean {
    const item: SongItem = songFromSearch(info, this.quality);
    const key: string = songKeyOfItem(item);
    if (item.id.length === 0 || this.excludeKeys.has(key) || this.excludeIds.has(item.id)) {
      return false;
    }
    const penalty: number = this.preferOriginal ? coverPenalty(item.name, item.singer) : 0;
    // 非原唱整体沉下去：新鲜度按嫌疑度打折（榜单里的翻唱不该占前排）
    const freshValue: number = boost * (1 - 0.5 * penalty);
    const title: string = titleKeyOf(item.name);
    const existing: number | undefined = this.preferOriginal ? this.titleIndex.get(title) : undefined;
    if (existing !== undefined) {
      const oldItem: SongItem = this.out[existing];
      const oldPenalty: number = coverPenalty(oldItem.name, oldItem.singer);
      if (penalty + 0.1 < oldPenalty) {
        // 新的这版更像原唱：顶掉旧的
        const oldKey: string = songKeyOfItem(oldItem);
        this.seen.delete(oldKey);
        this.origin.delete(oldKey);
        this.out[existing] = item;
        this.seen.add(key);
        this.origin.set(key, channel);
        this.fresh.set(key, freshValue);
        if (pop > (this.pop.get(key) ?? 0)) {
          this.pop.set(key, pop);
        }
        this.stat.bump(channel, 1);
        return true;
      }
      if (freshValue > boostOf(this.fresh, key)) {
        this.fresh.set(key, freshValue);
      }
      return false;
    }
    if (this.seen.has(key)) {
      if (freshValue > boostOf(this.fresh, key)) {
        this.fresh.set(key, freshValue);
      }
      return false;
    }
    this.origin.set(key, channel);
    this.seen.add(key);
    this.fresh.set(key, freshValue);
    this.titleIndex.set(title, this.out.length);
    this.out.push(item);
    if (pop > (this.pop.get(key) ?? 0)) {
      this.pop.set(key, pop);
    }
    this.stat.bump(channel, 1);
    return true;
  }
}

/**
 * 给一个任务加超时
 *
 * 账号入口里「私人雷达」实测能拖 5 秒；串行时它一个人就决定整轮耗时。
 * 超时直接返回 null，调用方按「这一路没结果」处理。
 */
async function withTimeout<T>(task: Promise<T>, ms: number): Promise<T | null> {
  let timer: number = -1;
  const timeout: Promise<T | null> = new Promise<T | null>((resolve: (value: T | null) => void) => {
    timer = setTimeout(() => {
      resolve(null);
    }, ms);
  });
  const winner: T | null = await Promise.race<T | null>([task, timeout]);
  if (timer >= 0) {
    clearTimeout(timer);
  }
  return winner;
}

export class HeartPool {

  /**
   * 补 QQ 歌曲级收藏数（匿名 fav-count）
   *
   * 只补已召回的 QQ 歌曲，按新鲜度优先、每池最多 600 首；批量 20 首/请求。
   * 歌单播放量/榜单名次仍是热度底，收藏数只把对应歌曲的热度取大，不会清零代理值。
   */
  static async enrichFavCounts(ctx: PoolCtx): Promise<void> {
    if (ctx.favBudget <= 0 || ctx.out.length === 0) {
      return;
    }
    const reqs: FavRequestItem[] = [];
    for (const song of ctx.out) {
      if (song.source !== 'tx') {
        continue;
      }
      const key: string = songKeyOfItem(song);
      if (ctx.favRequested.has(key)) {
        continue;
      }
      const songId: number = qqSongIdOf(song);
      if (songId <= 0) {
        continue;
      }
      reqs.push(new FavRequestItem(key, songId, boostOf(ctx.fresh, key)));
    }
    reqs.sort((a: FavRequestItem, b: FavRequestItem) => b.fresh - a.fresh);
    const take: number = Math.min(reqs.length, ctx.favBudget);
    if (take <= 0) {
      return;
    }
    const selected: FavRequestItem[] = reqs.slice(0, take);
    const ids: number[] = [];
    for (const r of selected) {
      ctx.favRequested.add(r.key);
      if (ids.indexOf(r.songId) < 0) {
        ids.push(r.songId);
      }
    }
    ctx.favBudget -= take;
    const counts: Map<number, number> = await fetchFavCounts(ids);
    let hit: number = 0;
    for (const r of selected) {
      const count: number | undefined = counts.get(r.songId);
      if (count === undefined) {
        continue;
      }
      hit += 1;
      const heat: number = popularityOfFavCount(count);
      const had: boolean = ctx.pop.has(r.key);
      const old: number = ctx.pop.get(r.key) ?? 0;
      if (!had || heat > old) {
        ctx.pop.set(r.key, heat);
      }
    }
    if (hit > 0) {
      hilog.info(DOMAIN, TAG, '歌曲收藏数：%{public}d 首已补热度', hit);
    }
  }

  /**
   * 建池子（多入口**并行**召回 + 逐入口计时）
   *
   * 入口：收藏歌单 / 榜单（多页） / 推荐歌单（多页） / 艺人作品（含相似艺人） /
   * 关键词搜索（歌单） / 关键词搜索（歌） / 账号推荐。
   *
   * 并行是这里最重要的一刀：真机实测七个入口串行要 20.2 秒（榜单 4.9s、账号 8.1s 各自
   * 都是纯网络等待），并行之后总耗时取决于最慢的那一个，而不是它们的和。
   * 入口之间只共享 `PoolCtx` 里的去重表，没有先后依赖，所以可以安全并发。
   */
  static async build(source: string, interest: HeartDoc[], excludeKeys: Set<string>,
    excludeIds: Set<string>, preferOriginal: boolean = true, extras: boolean = true,
    aiKeywords: string[] = []): Promise<HeartPoolResult> {
    const startedAt: number = Date.now();
    const result: HeartPoolResult = new HeartPoolResult([], new Map<string, number>());
    const ctx: PoolCtx = new PoolCtx(result);
    ctx.source = source;
    ctx.quality = PlaySession.getInstance().quality;
    ctx.preferOriginal = preferOriginal;
    ctx.aiKeywords = aiKeywords;
    ctx.interest = interest;
    ctx.excludeKeys = excludeKeys;
    ctx.excludeIds = excludeIds;
    // 原版模式（心动模式总开关关着）：池子按原版量级（400 首）
    ctx.limit = extras ? RecommendSettings.getInstance().getPoolLimit()
      : Math.min(400, RecommendSettings.getInstance().getPoolLimit());
    ctx.aiKeywords = aiKeywords;

    // 七个入口一起跑；每个入口自己 try/catch，谁挂了都不影响别人
    const tasks: Promise<void>[] = [
      HeartPool.poolBoards(ctx, 1, extras ? BOARD_PAGES : 1),
      HeartPool.poolPlaylists(ctx),
      HeartPool.poolArtists(ctx),
      HeartPool.poolCollected(ctx),
    ];
    if (extras) {
      tasks.push(HeartPool.poolSearchedPlaylists(ctx));
      tasks.push(HeartPool.poolSearchedSongs(ctx));
      tasks.push(HeartPool.poolAccount(ctx));
    }
    await Promise.all(tasks);
    await HeartPool.enrichFavCounts(ctx);

    // ---------------------------------------------------------------- 排序与出口
    const out: SongItem[] = ctx.out;
    const fresh: Map<string, number> = ctx.fresh;
    const order: number[] = [];
    for (let i = 0; i < out.length; i++) {
      order.push(i);
    }
    order.sort((a: number, b: number) => {
      const diff: number = boostOf(fresh, songKeyOfItem(out[b])) -
        boostOf(fresh, songKeyOfItem(out[a]));
      if (diff !== 0) {
        return diff;
      }
      const popDiff: number = countOf(ctx.pop, songKeyOfItem(out[b])) -
        countOf(ctx.pop, songKeyOfItem(out[a]));
      if (popDiff !== 0) {
        return popDiff;
      }
      return a - b;
    });
    // 冷启动时使用池内顺序破同分。先轮取各入口，各入口内部保留原排名。
    const channels = new Map<string, SongItem[]>();
    for (const index of order) {
      const song = out[index];
      const channel = ctx.origin.get(songKeyOfItem(song)) ?? '';
      const group = channels.get(channel);
      if (group === undefined) { channels.set(channel, [song]); } else { group.push(song); }
    }
    const songs: SongItem[] = [];
    const names: string[] = ['collected', 'account', 'board', 'search', 'splaylist', 'playlist', 'related', 'artist'];
    for (let rank = 0; songs.length < out.length && songs.length < ctx.limit; rank++) {
      for (const name of names) {
        const group = channels.get(name);
        if (group !== undefined && rank < group.length && songs.length < ctx.limit) {
          songs.push(group[rank]);
        }
      }
    }
    hilog.info(DOMAIN, TAG, '候选 %{public}d｜总耗时 %{public}dms｜%{public}s',
      songs.length, Date.now() - startedAt, ctx.stat.summary());
    result.songs = songs;
    result.fresh = fresh;
    result.origins = ctx.origin;
    result.pop = ctx.pop;
    result.tags = ctx.tags;
    return result;
  }

  /**
   * 分步加载 · 第一步（快）：只跑「一两次请求就能出一批」的入口
   *
   * 目标是把「进页面第一屏」和「完整池子」解耦：这一步通常 2~3 秒拿到几百首
   * （账号推荐 + 榜单首页 + 一个关键词的歌单 + 收藏歌单），先入库出歌；
   * 剩下五个入口在后台继续往**同一个** ctx 里加，加完再 assemble 一次走增量入库。
   */
  /**
   * 以歌找歌：按一首种子歌重建候选池（三路召回）
   *
   *   ① 同歌手作品（关键词搜单曲，30 首）
   *   ② 种子的风格 / 情绪关键词搜单曲（最多 2 个词 × 20 首）
   *   ③ 关键词搜歌单 → 展开曲目（最多 2 个词 × 3 张）
   *
   * 与 build() 的区别：召回依据是**这一首歌**，不是画像 —— 方向由用户指定。
   * 占比上限（默认 40%）与「同艺人每批 ≤2」在 HeartRadio 里做：那两层是护栏，
   * 属于出歌策略，不属于召回。
   */
  static async buildSeed(source: string, seedName: string, seedSinger: string, keywords: string[],
    limit: number, useChannels: boolean, usePlaylists: boolean,
    preferOriginal: boolean = true): Promise<HeartPoolResult> {
    const result: HeartPoolResult = new HeartPoolResult([], new Map<string, number>());
    const ctx: PoolCtx = new PoolCtx(result);
    ctx.source = source;
    ctx.quality = PlaySession.getInstance().quality;
    ctx.preferOriginal = preferOriginal;
    ctx.limit = limit;
    const artist: string = seedSinger.split(/[、,\/&]/)[0].trim();
    // 关键词去重、去空
    const words: string[] = [];
    for (const raw of keywords) {
      const word: string = raw.trim();
      if (word.length > 0 && words.indexOf(word) < 0) {
        words.push(word);
      }
    }
    // ① 同歌手
    if (useChannels && artist.length > 0) {
      const t0: number = Date.now();
      try {
        const found = await searchMusicAll(artist, [source], 1, 30);
        let added: number = 0;
        for (const info of found.items) {
          if (ctx.full) {
            break;
          }
          if (ctx.add(info, 0.15, 'seed-artist')) {
            added += 1;
          }
        }
        hilog.info(DOMAIN, TAG, '种子·同歌手「%{public}s」%{public}d 首，新增 %{public}d',
          artist, found.items.length, added);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, '种子·同歌手失败：%{public}s', JSON.stringify(e));
      }
      ctx.stat.record('seed-artist', Date.now() - t0);
    }
    // ② 关键词搜单曲（最多 2 个词，各 20 首）
    if (useChannels) {
      for (const word of words.slice(0, 2)) {
        const t0: number = Date.now();
        try {
          const found = await searchMusicAll(word, [source], 1, 20);
          let added: number = 0;
          for (const info of found.items) {
            if (ctx.full) {
              break;
            }
            if (ctx.add(info, 0.12, 'seed-kw')) {
              added += 1;
            }
          }
          hilog.info(DOMAIN, TAG, '种子·关键词「%{public}s」%{public}d 首，新增 %{public}d',
            word, found.items.length, added);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, '种子·关键词「%{public}s」失败', word);
        }
        ctx.stat.record('seed-kw', Date.now() - t0);
      }
    }
    // ③ 关键词搜歌单 → 展开
    if (usePlaylists) {
      for (const word of words.slice(0, 2)) {
        const t0: number = Date.now();
        try {
          const found = await searchPlaylistsAll(word, [source], 1, 3);
          let added: number = 0;
          for (let i = 0; i < found.items.length && i < 3 && !ctx.full; i++) {
            const playlist = found.items[i];
            try {
              const detail = await getPlaylistDetail(source, playlist.id, 1);
              const pop: number = popularityOf(playlist.playCount);
              for (const info of detail.list) {
                if (ctx.full) {
                  break;
                }
                if (ctx.add(info, 0.1, 'seed-playlist', pop)) {
                  added += 1;
                }
              }
            } catch (e) {
              // 单张歌单失败不影响其它
            }
          }
          hilog.info(DOMAIN, TAG, '种子·歌单「%{public}s」%{public}d 张，新增 %{public}d 首',
            word, found.items.length, added);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, '种子·歌单「%{public}s」失败', word);
        }
        ctx.stat.record('seed-playlist', Date.now() - t0);
      }
    }
    await HeartPool.enrichFavCounts(ctx);
    result.songs = ctx.out;
    result.fresh = ctx.fresh;
    result.origins = ctx.origin;
    result.pop = ctx.pop;
    result.tags = ctx.tags;
    hilog.info(DOMAIN, TAG, '种子召回完成：%{public}s「%{public}s」→ %{public}d 首（上限 %{public}d）',
      seedName.length > 0 ? '歌' : '关键词', seedName, result.songs.length, limit);
    return result;
  }

  static async quickPhase(ctx: PoolCtx, startedAt: number): Promise<HeartPoolResult> {
    // 先只召回 300 首：足够铺满一屏并连续播几十首，剩下的按批补
    const full: number = ctx.limit;
    ctx.limit = Math.min(full, QUICK_POOL);
    await Promise.all([
      HeartPool.poolAccount(ctx),
      HeartPool.poolBoards(ctx, 1, 1),
      HeartPool.poolSearchedPlaylists(ctx, 1),
      HeartPool.poolCollected(ctx),
    ]);
    ctx.limit = full;
    return await HeartPool.assemble(ctx, startedAt);
  }

  /* 后台补池的五步：每步跑完就增量入库一批，界面始终在响应 */

  static async stepBoards(ctx: PoolCtx): Promise<void> {
    await HeartPool.poolBoards(ctx, 2, BOARD_PAGES);
  }

  static async stepPlaylists(ctx: PoolCtx): Promise<void> {
    await HeartPool.poolPlaylists(ctx);
  }

  static async stepArtists(ctx: PoolCtx): Promise<void> {
    await HeartPool.poolArtists(ctx);
  }

  static async stepSearchedPlaylists(ctx: PoolCtx): Promise<void> {
    await HeartPool.poolSearchedPlaylists(ctx);
  }

  static async stepSearchedSongs(ctx: PoolCtx): Promise<void> {
    await HeartPool.poolSearchedSongs(ctx);
  }

  /** 分步加载 · 第二步（慢）：补齐剩余入口（与第一步共用一个 ctx，不重复请求） */
  static async restPhase(ctx: PoolCtx): Promise<void> {
    await Promise.all([
      HeartPool.poolBoards(ctx, 2, BOARD_PAGES),
      HeartPool.poolPlaylists(ctx),
      HeartPool.poolArtists(ctx),
      HeartPool.poolSearchedPlaylists(ctx),
      HeartPool.poolSearchedSongs(ctx),
    ]);
  }

  /** 建一个空的建池上下文（两步加载共用，避免重复请求） */
  static createContext(source: string, interest: HeartDoc[], excludeKeys: Set<string>,
    excludeIds: Set<string>, preferOriginal: boolean, aiKeywords: string[] = []): PoolCtx {
    const result: HeartPoolResult = new HeartPoolResult([], new Map<string, number>());
    const ctx: PoolCtx = new PoolCtx(result);
    ctx.source = source;
    ctx.quality = PlaySession.getInstance().quality;
    ctx.preferOriginal = preferOriginal;
    ctx.interest = interest;
    ctx.excludeKeys = excludeKeys;
    ctx.excludeIds = excludeIds;
    return ctx;
  }

  /**
   * 排序与出口：把 ctx 里已召回的候选整理成最终结果
   *
   * 与 build() 结尾那段一致，抽出来给分步加载复用（第一次 assemble 出快照，
   * 第二次 assemble 出完整池子）。
   */
  static async assemble(ctx: PoolCtx, startedAt: number = 0): Promise<HeartPoolResult> {
    await HeartPool.enrichFavCounts(ctx);
    const out: SongItem[] = ctx.out;
    const fresh: Map<string, number> = ctx.fresh;
    const order: number[] = [];
    for (let i = 0; i < out.length; i++) {
      order.push(i);
    }
    order.sort((a: number, b: number) => {
      const diff: number = boostOf(fresh, songKeyOfItem(out[b])) -
        boostOf(fresh, songKeyOfItem(out[a]));
      if (diff !== 0) {
        return diff;
      }
      const popDiff: number = countOf(ctx.pop, songKeyOfItem(out[b])) -
        countOf(ctx.pop, songKeyOfItem(out[a]));
      if (popDiff !== 0) {
        return popDiff;
      }
      return a - b;
    });
    const channels = new Map<string, SongItem[]>();
    for (const index of order) {
      const song = out[index];
      const channel = ctx.origin.get(songKeyOfItem(song)) ?? '';
      const group = channels.get(channel);
      if (group === undefined) { channels.set(channel, [song]); } else { group.push(song); }
    }
    const songs: SongItem[] = [];
    const names: string[] = ['collected', 'account', 'board', 'search', 'splaylist', 'playlist', 'related', 'artist'];
    for (let rank = 0; songs.length < out.length && songs.length < ctx.limit; rank++) {
      for (const name of names) {
        const group = channels.get(name);
        if (group !== undefined && rank < group.length && songs.length < ctx.limit) {
          songs.push(group[rank]);
        }
      }
    }
    hilog.info(DOMAIN, TAG, '候选 %{public}d｜总耗时 %{public}dms｜%{public}s',
      songs.length, startedAt > 0 ? Date.now() - startedAt : 0, ctx.stat.summary());
    const result: HeartPoolResult = ctx.result;
    result.songs = HeartPool.cleanPool(songs);
    result.fresh = fresh;
    result.origins = ctx.origin;
    result.pop = ctx.pop;
    return result;
  }

  /**
   * 池子清洗（在 assemble 之后跑一次）
   *
   * 三件事，都是为了「别让同一首歌换个马甲混进来」：
   *
   *  1. **同名同曲去重**：歌名归一化后相同、且歌手有交集（或互相包含）就当作同一首，
   *     只留排在前面的那条（前面的新鲜度更高、来源更可信）。这样
   *     「晴天 - 周杰伦」和「晴天 - 周杰伦/杨瑞代」不会各占一个位置。
   *  2. **去掉「不感兴趣」**：用户在推荐页长按标记过的，不该再从别的入口漏回来。
   *  3. **去掉空字段**：没有歌名或没有歌手的条目在播放列表里就是一行空白，直接丢。
   */
  static cleanPool(songs: SongItem[]): SongItem[] {
    const out: SongItem[] = [];
    const byTitle: Map<string, SongItem[]> = new Map<string, SongItem[]>();
    let dropEmpty: number = 0;
    let dropDup: number = 0;
    let dropDismissed: number = 0;
    for (const song of songs) {
      const name: string = song.name.trim();
      const singer: string = song.singer.trim();
      if (name.length === 0 || singer.length === 0) {
        dropEmpty += 1;
        continue;
      }
      if (DismissedSongs.getInstance().isDismissed(name, singer)
        || LocalLibrary.getInstance().isDisliked(name, singer)) {
        dropDismissed += 1;
        continue;
      }
      const title: string = titleKeyOf(name);
      const sameTitle: SongItem[] | undefined = byTitle.get(title);
      let dup: boolean = false;
      if (sameTitle !== undefined) {
        for (const old of sameTitle) {
          if (sameActors(old.singer, singer)) {
            dup = true;
            break;
          }
        }
      }
      if (dup) {
        dropDup += 1;
        continue;
      }
      if (sameTitle === undefined) {
        byTitle.set(title, [song]);
      } else {
        sameTitle.push(song);
      }
      out.push(song);
    }
    hilog.info(DOMAIN, TAG, '清洗池子：%{public}d → %{public}d（同名 %{public}d / 拉黑 %{public}d / 空字段 %{public}d）',
      songs.length, out.length, dropDup, dropDismissed, dropEmpty);
    return out;
  }

  /** 入口：收藏的在线歌单（最贴口味，给满新鲜度下限） */
  private static async poolCollected(ctx: PoolCtx): Promise<void> {
    const t0: number = Date.now();
    try {
      if (!RecommendSettings.getInstance().isCollectedChannel()) {
        ctx.stat.record('collected', Date.now() - t0);
        return;
      }
      const collected = CollectedPlaylists.getInstance().list()
        .filter(p => p.source === ctx.source).slice(0, 2);
      for (const playlist of collected) {
        try {
          const detail = await getPlaylistDetail(ctx.source, playlist.id, 1);
          for (const track of detail.list.slice(0, 30)) {
            const key = songKeyOfItem(songFromSearch(track, ctx.quality));
            if (ctx.add(track, LOW_FRESH, 'collected') || ctx.seen.has(key)) {
              ctx.result.collectedKeys.add(key);
            }
          }
        } catch (e) {
          hilog.warn(DOMAIN, TAG, '收藏歌单召回失败 %{public}s', playlist.id);
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '收藏歌单入口失败：%{public}s', JSON.stringify(e));
    }
    ctx.stat.record('collected', Date.now() - t0);
  }

  /** 入口 1：榜单（多页） */
  private static async poolBoards(ctx: PoolCtx, fromPage: number, toPage: number): Promise<void> {
    const t0: number = Date.now();
    try {
      const boards: LxBoardItem[] = getBoards(ctx.source);
      const picked: LxBoardItem[] = pickBoards(boards, BOARD_COUNT);
      if (picked.length === 0) {
        hilog.warn(DOMAIN, TAG, '榜单入口：平台 %{public}s 没有可用榜（共 %{public}d 张）',
          ctx.source, boards.length);
      }
      for (let i = 0; i < picked.length && !ctx.full; i++) {
        const board: LxBoardItem = picked[i];
        const weight: number = boardFreshness(board.name);
        for (let page = fromPage; page <= toPage && !ctx.full; page++) {
          try {
            const detail: LxListDetail = await getBoardSongs(ctx.source, board.bangid, page,
              board.name, BOARD_LIMIT);
            if (detail.list.length === 0) {
              break;
            }
            // 第 2 页往后整体略旧：按页次打折，别让「第 3 页的老歌」和「榜首新歌」同权
            ctx.noteTag(`榜单:${board.name}`);
            const pageBoost: number = weight * (1 - 0.2 * (page - 1));
            let added: number = 0;
            for (let j = 0; j < Math.min(BOARD_LIMIT, detail.list.length); j++) {
              /*
               * 榜单排名 → 热度：榜内越靠前越热。第 1 名 1.0，榜尾接近 0。
               * 平台不给歌曲播放数，但「它在热歌榜排第几」本身就是热度证据。
               */
              const rankPop: number = Math.max(0, 1 - j / Math.max(1, detail.list.length));
              if (ctx.add(detail.list[j], freshOfRank(pageBoost, j + 1, detail.list.length), 'board', rankPop)) {
                added += 1;
              }
            }
            hilog.info(DOMAIN, TAG, '榜单「%{public}s」第 %{public}d 页 %{public}d 首，新增 %{public}d 首',
              board.name, page, detail.list.length, added);
          } catch (e) {
            hilog.warn(DOMAIN, TAG, '榜单入口「%{public}s」第 %{public}d 页失败：%{public}s',
              board.name, page, JSON.stringify(e));
          }
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '榜单入口失败：%{public}s', JSON.stringify(e));
    }
    ctx.stat.record('board', Date.now() - t0);
  }

  /** 入口 2：歌单广场（多页） */
  private static async poolPlaylists(ctx: PoolCtx): Promise<void> {
    const t0: number = Date.now();
    try {
      const sorts: LxSortItem[] = sortListOf(ctx.source);
      const sortIndex: number = pickSortIndex(sorts);
      if (sortIndex < 0) {
        hilog.warn(DOMAIN, TAG, '歌单入口：平台 %{public}s 没有歌单分类，跳过', ctx.source);
        ctx.stat.record('playlist', Date.now() - t0);
        return;
      }
      const sort: LxSortItem = sorts[sortIndex];
      const playlists: LxPlaylistItem[] = await getRecommendPlaylists(ctx.source, sort.id, 1);
      const shuffled: LxPlaylistItem[] = playlists.slice();
      shuffleInPlace(shuffled);
      // 优先不同编单者；年代不代表用户是否听过一首歌。
      const picked: LxPlaylistItem[] = [];
      for (const playlist of shuffled) {
        if (picked.length >= PLAYLIST_COUNT) { break; }
        if (!picked.some((other: LxPlaylistItem): boolean =>
          other.id === playlist.id || (playlist.author.length > 0 && other.author === playlist.author))) {
          picked.push(playlist);
        }
      }
      for (const playlist of shuffled) {
        if (picked.length >= PLAYLIST_COUNT) { break; }
        if (!picked.some((other: LxPlaylistItem): boolean => other.id === playlist.id)) {
          picked.push(playlist);
        }
      }
      for (let i = 0; i < picked.length && !ctx.full; i++) {
        const playlist: LxPlaylistItem = picked[i];
        for (let page = 1; page <= PLAYLIST_PAGES && !ctx.full; page++) {
          try {
            const detail: LxListDetail = await getPlaylistDetail(ctx.source, playlist.id, page);
            if (detail.list.length === 0) {
              break;
            }
            const pop: number = popularityOf(playlist.playCount);
            let added: number = 0;
            for (let j = 0; j < detail.list.length && added < 60; j++) {
              // 歌单只能从分类判断「整体偏新」，逐首无从推断，统一给低值
              if (ctx.add(detail.list[j], LOW_FRESH, 'playlist', pop)) {
                added += 1;
              }
            }
            hilog.info(DOMAIN, TAG, '歌单「%{public}s」第 %{public}d 页 %{public}d 首，新增 %{public}d 首',
              playlist.name, page, detail.list.length, added);
          } catch (e) {
            hilog.warn(DOMAIN, TAG, '歌单入口「%{public}s」第 %{public}d 页失败：%{public}s',
              playlist.name, page, JSON.stringify(e));
          }
        }
      }
      hilog.info(DOMAIN, TAG, '歌单入口分类「%{public}s」共挑 %{public}d 个歌单',
        sort.name, picked.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '歌单入口整体失败：%{public}s', JSON.stringify(e));
    }
    ctx.stat.record('playlist', Date.now() - t0);
  }

  /** 入口 3：艺人作品 + 相似艺人（关系表是内置的，不额外发请求） */
  private static async poolArtists(ctx: PoolCtx): Promise<void> {
    const t0: number = Date.now();
    try {
      const seeds: string[] = HeartPool.topArtists(ctx.interest, ARTIST_COUNT);
      const familiar = new Set<string>(seeds.map((name: string): string => name.toLowerCase()));
      const artists: string[] = seeds.slice();
      for (const seed of seeds) {
        let taken: number = 0;
        for (const neighbor of relatedArtists(seed)) {
          if (taken >= ARTIST_NEIGHBORS) {
            break;
          }
          const lower: string = neighbor.toLowerCase();
          if (familiar.has(lower)) {
            continue;
          }
          familiar.add(lower);
          artists.push(neighbor);
          taken += 1;
        }
      }
      for (let i = 0; i < artists.length && !ctx.full; i++) {
        const name: string = artists[i];
        try {
          const artist = await findArtistByName(ctx.source, name);
          if (artist === null) {
            continue;
          }
          const page = await getArtistSongs(artist, 1, ARTIST_LIMIT);
          let added: number = 0;
          for (let j = 0; j < Math.min(ARTIST_LIMIT, page.list.length); j++) {
            if (ctx.add(page.list[j], LOW_FRESH, seeds.includes(name) ? 'artist' : 'related')) {
              added += 1;
            }
          }
          hilog.info(DOMAIN, TAG, '艺人入口「%{public}s」%{public}d 首，新增 %{public}d 首',
            name, page.list.length, added);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, '艺人入口「%{public}s」失败：%{public}s', name, JSON.stringify(e));
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '艺人入口失败：%{public}s', JSON.stringify(e));
    }
    ctx.stat.record('artist', Date.now() - t0);
  }

  /**
   * 入口 4：关键词搜索（歌单）—— 实测性价比最高的一条
   *
   * 一个歌单就是几十上百首，摊到每首的成本只有「搜歌」的十分之一；
   * 而且歌单是长尾最好的载体（榜单永远只有那几百首）。
   */
  private static async poolSearchedPlaylists(ctx: PoolCtx, keywordLimit: number = SEARCH_PLAYLISTS): Promise<void> {
    const t0: number = Date.now();
    try {
      const keywords: string[] = mergedKeywords(ctx, SEARCH_PLAYLISTS);
      for (const keyword of keywords) {
        if (ctx.full) {
          break;
        }
        try {
          const found = await searchPlaylistsAll(keyword, [ctx.source], 1, 10);
          let added: number = 0;
          for (let i = 0; i < found.items.length && i < 2 && !ctx.full; i++) {
            const playlist: LxPlaylistItem = found.items[i];
            try {
              const detailAt: number = Date.now();
            const detail = await getPlaylistDetail(ctx.source, playlist.id, 1);
            hilog.info(DOMAIN, TAG, '歌单搜索详情「%{public}s」%{public}d 首，拉取 %{public}dms',
              playlist.name, detail.list.length, Date.now() - detailAt);
              const pop: number = popularityOf(playlist.playCount);
              for (let j = 0; j < detail.list.length && !ctx.full; j++) {
                if (ctx.add(detail.list[j], LOW_FRESH * 0.8, 'splaylist', pop)) {
                  added += 1;
                }
              }
            } catch (e) {
              // 单个歌单失败不影响其它
            }
          }
          hilog.info(DOMAIN, TAG, '歌单搜索「%{public}s」%{public}d 个，新增 %{public}d 首',
            keyword, found.items.length, added);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, '歌单搜索「%{public}s」失败：%{public}s', keyword, JSON.stringify(e));
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '歌单搜索入口失败：%{public}s', JSON.stringify(e));
    }
    ctx.stat.record('splaylist', Date.now() - t0);
  }

  /** 入口 5：关键词搜索（单曲）—— 保留但批量小，靠并行摊掉延迟 */
  private static async poolSearchedSongs(ctx: PoolCtx): Promise<void> {
    const t0: number = Date.now();
    try {
      const keywords: string[] = mergedKeywords(ctx, SEARCH_KEYWORDS);
      for (const keyword of keywords) {
        if (ctx.full) {
          break;
        }
        try {
          const outcome = await searchMusicAll(keyword, [ctx.source], 1, SEARCH_LIMIT);
          let added: number = 0;
          for (const info of outcome.items) {
            if (ctx.full) {
              break;
            }
            if (ctx.add(info, LOW_FRESH, 'search')) {
              added += 1;
            }
          }
          hilog.info(DOMAIN, TAG, '搜索入口「%{public}s」%{public}d 首，新增 %{public}d 首',
            keyword, outcome.items.length, added);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, '搜索入口「%{public}s」失败：%{public}s', keyword, JSON.stringify(e));
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '搜索入口失败：%{public}s', JSON.stringify(e));
    }
    ctx.stat.record('search', Date.now() - t0);
  }

  /**
   * 入口 6：账号推荐（登录 QQ 音乐才有）
   *
   * 三路并行 + 各自 4.5 秒超时：以前串行时「私人雷达」一个人就能把整轮拖到 8 秒。
   * 超时的那一路直接放弃（少几首），不阻塞其它路。
   */
  private static async poolAccount(ctx: PoolCtx): Promise<void> {
    const t0: number = Date.now();
    if (!isTxLoggedIn()) {
      ctx.stat.record('account', 0);
      return;
    }
    const jobs: Promise<void>[] = [
      HeartPool.accountDaily(ctx),
      HeartPool.accountGuess(ctx),
      HeartPool.accountRadar(ctx),
    ];
    await Promise.all(jobs);
    ctx.stat.record('account', Date.now() - t0);
  }

  private static async accountDaily(ctx: PoolCtx): Promise<void> {
    try {
      const list: LxMusicInfo[] | null = await withTimeout(fetchTxDaily(), ACCOUNT_TIMEOUT_MS);
      if (list === null) {
        hilog.warn(DOMAIN, TAG, '账号入口「daily」超时（%{public}dms）', ACCOUNT_TIMEOUT_MS);
        return;
      }
      let added: number = 0;
      for (let i = 0; i < list.length && i < ACCOUNT_DAILY; i++) {
        if (ctx.add(list[i], ACCOUNT_FRESH, 'account')) {
          added += 1;
        }
      }
      hilog.info(DOMAIN, TAG, '账号入口「daily」%{public}d 首，新增 %{public}d 首', list.length, added);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '账号入口「daily」失败：%{public}s', JSON.stringify(e));
    }
  }

  private static async accountGuess(ctx: PoolCtx): Promise<void> {
    try {
      const list: LxMusicInfo[] | null = await withTimeout(fetchTxRadioStream(2), ACCOUNT_TIMEOUT_MS);
      if (list === null) {
        hilog.warn(DOMAIN, TAG, '账号入口「guess」超时');
        return;
      }
      let added: number = 0;
      for (let i = 0; i < list.length && i < ACCOUNT_GUESS; i++) {
        if (ctx.add(list[i], ACCOUNT_FRESH, 'account')) {
          added += 1;
        }
      }
      hilog.info(DOMAIN, TAG, '账号入口「guess」%{public}d 首，新增 %{public}d 首', list.length, added);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '账号入口「guess」失败：%{public}s', JSON.stringify(e));
    }
  }

  private static async accountRadar(ctx: PoolCtx): Promise<void> {
    try {
      const list: LxMusicInfo[] | null = await withTimeout(fetchTxRadar(), ACCOUNT_TIMEOUT_MS);
      if (list === null) {
        hilog.warn(DOMAIN, TAG, '账号入口「radar」超时');
        return;
      }
      let added: number = 0;
      for (let i = 0; i < list.length && i < ACCOUNT_RADAR; i++) {
        if (ctx.add(list[i], ACCOUNT_FRESH, 'account')) {
          added += 1;
        }
      }
      hilog.info(DOMAIN, TAG, '账号入口「radar」%{public}d 首，新增 %{public}d 首', list.length, added);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '账号入口「radar」失败：%{public}s', JSON.stringify(e));
    }
  }

  /** 画像里出现次数最多的艺人（去重后按次数降序） */
  static topArtists(interest: HeartDoc[], count: number): string[] {
    const tally: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < interest.length; i++) {
      const name: string = interest[i].singer.trim();
      if (name.length === 0) {
        continue;
      }
      tally.set(name, countOf(tally, name) + 1);
    }
    const names: string[] = [];
    tally.forEach((value: number, key: string) => {
      names.push(key);
    });
    names.sort((a: string, b: string) => countOf(tally, b) - countOf(tally, a));
    return names.slice(0, count);
  }
}

/** 两个歌手串是不是「同一组人」：有交集，或一方包含另一方（合唱版 / feat. 版） */
function sameActors(a: string, b: string): boolean {
  const x: string = normalizeText(a);
  const y: string = normalizeText(b);
  if (x.length === 0 || y.length === 0) {
    return false;
  }
  if (x === y) {
    return true;
  }
  if (x.indexOf(y) >= 0 || y.indexOf(x) >= 0) {
    return true;
  }
  for (const part of x.split(/[\/、,，&;；\s]+/)) {
    if (part.length > 0 && y.indexOf(part) >= 0) {
      return true;
    }
  }
  return false;
}
