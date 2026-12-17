import { DiagnosticLog } from '../diagnostics/DiagnosticLog';
import { fetchPluginLyric } from '../plugin/PluginLyrics';
import { LxPlayer, LxPlayerBufferListener, LxPlayerStateListener, LxPlayerTimeListener,
  LxPlayerCompletionListener, LxPlayerStatus } from './LxPlayer';
import { PlaybackCommand, PlaybackMediaInfo, PlaybackService } from './PlaybackService';
import { SourceEngine } from '../source/SourceEngine';
import { LxMusicInfo, SEARCH_PLATFORMS, SINGER_SEPARATORS, fetchMusicPic, isSearchSupported,
  searchMusic } from '../music/MusicSearch';
import { CoverStore } from '../music/CoverStore';
import { AudioCache } from '../music/AudioCache';
import { CachedLyricInfo, MediaCache, mediaKeyOf } from '../music/MediaCache';
import { hasTranslatedLines, LyricLine, lyricNeedsAutoTranslation, parseLyric,
  translationMatchesLyric } from '../music/Lyric';
import { musicIdOf } from '../music/MusicId';
import { SongMetaStore } from '../music/SongMetaStore';
import { SongPlayerMeta, songPlayerMetaOf, songTitleText } from '../music/SongMeta';
import { fetchPlatformLyric, fetchQqLyricById, fetchTxTranslation, fetchWyLyricById,
  fetchWyTranslation, PlatformLyric, QqSongCandidate, searchQqCandidates,
  searchWyTranslationCandidates, WyTranslationCandidate } from '../music/PlatformLyric';
import { BridgeResult, LxQuality, SupportedSource, SourceInfo } from '../source/LxTypes';
import { SourceRouter } from '../source/SourceRouter';
import { FailoverOutcome, resolveUrlWithSourceFailover } from '../source/SourceFailover';
import { PlayStateStore } from './PlayStateStore';
import { ShuffleBag } from './ShuffleBag';
import { StartupTiming } from './StartupTiming';
import { PlatformHealth } from './PlatformHealth';
import { PlaySettings } from '../settings/PlaySettings';
import { PlayProgress } from './PlayProgress';
import { AudioEffectSettings } from '../settings/AudioEffectSettings';
import { fallbackQuality, isExtendedQuality, K_ACTUAL_QUALITY,
  lowerQuality, pickQuality, qualityLabel } from '../music/Quality';
import { AutoDownloadSong, downloadedFile, removeDownloadedFile,
  requestAutoDownload } from '../download/DownloadIndex';
import { LocalMusic, LOCAL_SOURCE, isLocalSong } from '../local/LocalMusic';
import { LocalAccess } from '../local/LocalAccess';
import { AutoMatchResult, autoMatchLyric } from '../local/LyricMatch';
import { WebDavLibrary, isWebDavSong } from '../webdav/WebDavLibrary';
import { WebDavClient } from '../webdav/WebDavClient';
import { WebDavSettings } from '../webdav/WebDavSettings';
import { emitFavoriteEvent } from '../sync/FavoriteEventBus';
import { WEBDAV_QUALITY } from '../webdav/WebDavTypes';
import { BookEngine } from '../book/BookEngine';
import { BookAudio, BookPlayPayload, BOOK_QUALITY, BOOK_SOURCE, bookShelfId, parseBookPayload } from '../book/BookTypes';
import { BookShelf } from '../book/BookShelf';
import { BookPlaySettings } from '../book/BookPlaySettings';
import { publishFavoriteIds } from './FavoriteIndex';
import { intervalMs, ListenLog, ListenSong } from '../history/ListenLog';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PlaySession';

/** 后台预取的单次预算：比前台宽一点，但同样不许它一直占着沙箱（换源/超时规则见 SourceFailover） */
const SOURCE_PREFETCH_TIMEOUT_MS: number = 8000;

/**
 * 音效改完到真正重播之间的等待（毫秒）
 *
 * 音效是烘进 WAV 的，改了就得重播一遍才听得到（见 AudioEffectSettings.onChanged）。
 * 但用户调音时是连着操作的：点完预设可能又拖滑块，一个动作一个动作地重播会变成
 * 「一直在从头起播、什么都听不到」。攒一小会儿再动，只放最后一次的结果。
 */
const EQ_REPLAY_DEBOUNCE_MS: number = 500;

/**
 * 「正在加载」时重播最多重排几次
 *
 * 改音效后若这一首还在 loading（EQ 重烘整首约 7 秒 / 还在取地址），这次改动不能丢：
 * 每 500ms 再看一次，最多重排这么多次。不做无限重排，是为了防止「一直在加载 → 一直重排」
 * 把播放链路拖住；超了就放弃，下次起播自然按新配置处理。
 */
const EQ_REPLAY_RETRY_MAX: number = 20;

/**
 * 改音效后「值得续播」的位置门槛（毫秒）
 *
 * 续播的代价和位置无关：EQ 是整首重烘，顺序数据源又不能定位，必须等 WAV 落全才起播
 * （4 分钟的曲子约 7 秒）。所以只有已经听了一段（超过这个门槛）才值得为它等；
 * 刚开头的十几秒，从头播用户几乎察觉不到，还省掉一次等待。
 */
const EQ_RESUME_MIN_MS: number = 10000;

/**
 * 听书「跳过片头」的判定窗口（毫秒）
 *
 * 只有播放头还在开头这么一小段里，才算「这一集刚起播」，才允许跳片头。
 * 否则「暂停 5 分钟后接着播」也会被当成新起播、把进度拽回片头 —— 那是灾难。
 */
const BOOK_INTRO_HEAD_MS: number = 2500;

/**
 * 播放会话 / 播放队列
 *
 * 界面层（各视图）通过 AppStorage 里的这几个 key 订阅「当前播放」的状态，
 * 这样底部导航、迷你播放器、全屏播放器不用互相传参就能保持一致。
 *
 * 播放历史不在这里：它与「回响」共用 core/history/ListenLog 那唯一一份流水
 * （原来 PlaySession 自己还存一份去重历史，同一件事写两处、还会与回响对不上）。
 *
 * 播放链路：条目里的 musicInfo（内置搜索得到）-> 导入的音源解析出播放链接 -> AVPlayer。
 * 拿到手的条目可能没有 musicInfo（比如它来自当前音源脚本不支持的平台），所以这里补了一步：
 * 遇到没有 musicInfo 的条目，先按「歌名 + 歌手」在当前音源支持的平台上搜一次，
 * 拿到真实 musicInfo 再走源规则解析。少了这一步，表现出来就是「点了播放没有声音」。
 */

export const K_QUEUE_COUNT: string = 'ps_queue_count';
export const K_CURRENT_ID: string = 'ps_current_id';
export const K_CURRENT_NAME: string = 'ps_current_name';
export const K_CURRENT_SINGER: string = 'ps_current_singer';
/**
 * 当前这首的来源平台
 *
 * 播放页点歌手名要进歌手聚合页，而「去哪个平台认这位歌手」得知道这首歌是从哪儿搜来的 ——
 * 歌手那一行字本身不带平台信息（`SongItem.singer` 只是一串名字）。
 */
export const K_CURRENT_SOURCE: string = 'ps_current_source';
export const K_CURRENT_COVER: string = 'ps_current_cover';
export const K_CURRENT_ART: string = 'ps_current_art';
export const K_CURRENT_QUALITY: string = 'ps_current_quality';
/**
 * 当前这首的「关联出处」（「TV动画《最后可以再拜托您一件事吗》片头曲」这类）
 *
 * 播放页第二行只画这一段，与歌名、专辑分开。取值走 core/music/SongMeta 的
 * `songPlayerMetaOf`（musicInfo 的 alia / subtitle + 本地侧表），所以列表行上那半句
 * 与播放页这里是同一份数据。读不到就是空串，播放页整行不画。
 */
export const K_CURRENT_CREDIT: string = 'ps_current_credit';
/**
 * 播放页第一行要显示的文本：`歌名 (别名)`
 *
 * 与列表行第一行同一套规则（`SongMeta.songTitleText`，别名接在歌名后面的括号里）。
 * 播放页只负责决定「显不显示」（开关），拼法只有一处，免得列表与播放页各拼一套、
 * 别名一会儿有一会儿没有。空串 = 还没换过歌。
 */
export const K_CURRENT_TITLE: string = 'ps_current_title';
/** 当前这首的专辑名（音乐卡片里那套 musicInfo 的 albumName；空串 = 认不出） */
export const K_CURRENT_ALBUM: string = 'ps_current_album';
/**
 * 当前这首的专辑 id（点专辑进专辑页要按它取歌；空串 = 认不出，界面不把专辑做成可点的）
 *
 * 与 K_CURRENT_ALBUM 分开而不是拼成一个「专辑」对象：AppStorage 里只放基本类型，
 * 订阅方（播放页）拿到的是值本身，不必再判断对象身份。
 */
export const K_CURRENT_ALBUM_ID: string = 'ps_current_album_id';
export const K_PLAYER_STATUS: string = 'ps_player_status';
export const K_PROGRESS: string = 'ps_progress';
export const K_DURATION: string = 'ps_duration';
export const K_PLAY_MODE: string = 'ps_play_mode';
export const K_STATUS_TEXT: string = 'ps_status_text';
/**
 * 播放器是不是正在等数据（弱网缓冲）
 *
 * 与 K_PLAYER_STATUS 分开：缓冲时状态仍然是 playing（AVPlayer 自己会暂停又续上），
 * 界面需要一个单独的信号来把它显示成「转圈」而不是「暂停」。
 */
export const K_BUFFERING: string = 'ps_buffering';
/**
 * 已缓冲到哪个位置（秒），给进度条上那条更长的灰色缓冲段用
 *
 * 注意是**位置**不是时长：AVPlayer 的 CACHED_DURATION 给的是「已缓冲数据还能播多久」，
 * 加上当前播放位置才是「已经能播到哪儿」（见 PlaySession.pushBuffered）。
 * 本地播放（下载的 / 播放缓存里的）没有缓冲事件，整首都在本地，直接按整首算。
 */
export const K_BUFFERED_SECONDS: string = 'ps_buffered_seconds';
// 播放历史原来有自己的版本号（K_HISTORY_VERSION），随 history 字段一起搬进了
// core/history/ListenLog —— 历史页与「我的」计数现在订阅的是那边的 K_ECHO_VERSION。
/**
 * 底部迷你栏是展开还是折叠。
 * HdsTabs 的 MiniBar 由 HDS 自己管宽度与动效，内容只能通过它给的
 * onBarStyleChange 回调知道当前是哪种形态，所以把结果放到 AppStorage 里，
 * 让 MiniBar 的内容组件自己订阅（不依赖 builder 是否被重新调用）。
 */
export const K_MINI_EXPANDED: string = 'ps_mini_expanded';
// 曾经给「迷你栏封面 ↔ 播放页封面」的共享元素转场用过两个常量（配对 id `K_PLAYER_GEO`
// 与时长 `PLAYER_MORPH_MS`），已随那套转场一起撤掉：播放页是 bindContentCover 的模态
// （独立渲染根），geometryTransition 跨不过去，实机表现是「屏幕左上角闪一张封面」。
// 现在播放页的进入/退出走系统标准的 `ModalTransition.DEFAULT`（上升 / 下降），
// 见 pages/Index.ets 里 bindContentCover 上那段说明。
/** 当前这首歌的歌词（LyricLine[]，由源的 lyric action 解析而来） */
export const K_LYRIC_LINES: string = 'ps_lyric_lines';
/** 歌词状态：none（没有/音源不支持）/ loading / ready */
export const K_LYRIC_STATUS: string = 'ps_lyric_status';
/**
 * 歌词译文状态：idle（还没找过）/ loading / ready / none（找过但没有）
 *
 * 与歌词本身的状态分开：原文早就显示出来了，用户点「译」才去找译文；
 * 播放页据此把按钮画成转圈 / 高亮 / 空心，而不是等整首歌词重新加载。
 */
export const K_LYRIC_TRANSLATION_STATUS: string = 'ps_lyric_translation_status';
/**
 * 音乐库版本号
 *
 * 歌单/收藏/播放队列被同步服务端改动后，会把队列、收藏、歌单整个换掉（见
 * adoptLibraryState），此时订阅这个 key 的列表页需要重新读一次数据。
 */
export const K_LIBRARY_VERSION: string = 'ps_library_version';

/**
 * 音乐库变更的接收方
 *
 * 同步模块（LocalLibrary）实现它：界面上对歌单/收藏/播放队列的本地改动会经由它
 * 转成洛雪的同步动作上行到服务端。PlaySession 本身不依赖同步模块，避免循环引用。
 */
export interface LibrarySink {
  onLocalListsChanged(): void;
}

/** 队列 / 列表里的一首歌 */
export interface SongItem {
  id: string;
  name: string;
  singer: string;
  coverUrl: string;
  /** 无真实封面时是否使用洛雪内置的黑心占位封面 */
  art: boolean;
  /** 平台：kw / kg / mg / tx / wy；本地歌与云端歌带自己的 source（见 LOCAL_SOURCE） */
  source: string;
  quality: string;
  /** mm:ss，列表里展示的时长 */
  interval: string;
  /** 真实搜索结果的 musicInfo JSON；没有 musicInfo 的条目为空串（走 resolveItem 再补） */
  musicInfoJson: string;
}

/** 歌单列表项 */
export interface PlaylistSummary {
  id: string;
  name: string;
  count: number;
}

/** 音质协商与下载链路共用一份实现，见 core/music/Quality.ets */

/** 落盘的播放现场；字段/含义变了就改版本号，读到不认识的版本当没有 */
interface PersistedPlayState {
  version: number;
  queue?: SongItem[];
  /** 退出时正在播放的那首歌（整条存下来，队列里找不到也能显示/播放） */
  current?: SongItem | null;
  /** 退出时的播放进度（秒） */
  position?: number;
  playMode?: string;
  /**
   * 退出时它是队列里的第几个（0 起）
   *
   * 为什么需要：重启时队列是从同步数据恢复的，如果那首歌**恰好没被同步回来**
   * （缺 musicInfo 的条目会被过滤掉，见 LocalLibrary.onLocalListsChanged），
   * 只按 id 找不到它。以前这时会把它塞到队首，于是「当前歌播完 → 下一首 = 列表第一首」
   * （群反馈 2026-11-17 11:06，StarFlame）。有这个下标就能把它插回原来的位置。
   */
  index?: number;
  /** 旧版本存档里的播放历史（只读，见 applyPersistedState 的一次性迁移） */
  history?: SongItem[];
}

const PLAY_STATE_VERSION: number = 1;

/** 进度条那条灰段多久打一条诊断日志（毫秒） */
const BUFFER_LOG_INTERVAL_MS: number = 5000;

/** 系统媒体卡用的歌曲标识：有条目 id 就用 id，没有就退回「歌名 + 歌手」 */
function assetIdOf(item: SongItem): string {
  return item.id.length > 0 ? item.id : `${item.name}\u0001${item.singer}`;
}

function parseDuration(interval: string): number {
  const parts: string[] = interval.split(':');
  if (parts.length !== 2) {
    return 0;
  }
  const minutes: number = parseInt(parts[0], 10);
  const seconds: number = parseInt(parts[1], 10);
  if (isNaN(minutes) || isNaN(seconds)) {
    return 0;
  }
  return minutes * 60 + seconds;
}

function formatTime(seconds: number): string {
  const total: number = Math.max(0, Math.floor(seconds));
  const m: number = Math.floor(total / 60);
  const s: number = total % 60;
  return `${m < 10 ? '0' : ''}${m}:${s < 10 ? '0' : ''}${s}`;
}

/** 歌词是否带时间轴（`[00:12.34]`）：没有时间轴就没法跟着进度滚 */
function hasTimeTag(lyric: string): boolean {
  return /\[\d{1,2}:.*\d{1,4}\]/.test(lyric);
}

/** 歌名归一化：去掉空白与括号类修饰，只用于「哪条搜索结果更像这首歌」的判断 */
function normalizeName(name: string): string {  let out: string = '';
  for (let i = 0; i < name.length; i++) {
    const ch: string = name.charAt(i).toLowerCase();
    if (ch === ' ' || ch === '\t' || ch === '（' || ch === '）' || ch === '(' || ch === ')') {
      continue;
    }
    out += ch;
  }
  return out;
}

/**
 * 两条记录是不是同一首歌
 *
 * 不能用 id 直接比：队列落库再读回来时，条目 id 会变成洛雪新格式的
 * `${source}_${songmid}`（见 SyncConvert.fromLxMusicInfo），跟缺 songmid 的条目
 * 在界面上那个 `search_...` 兜底 id 对不上。
 * 所以按 musicInfo 里的「平台 + 歌曲 id（+ 酷狗的 hash）」比，这才是一首歌的真正身份；
 * 没有 musicInfo 的条目退回「歌名 + 歌手」。
 */
function sameSong(a: SongItem, b: SongItem): boolean {
  const keyA: string = mediaKeyOf(a.musicInfoJson);
  const keyB: string = mediaKeyOf(b.musicInfoJson);
  if (keyA.length > 0 && keyB.length > 0) {
    return keyA === keyB;
  }
  return a.name.length > 0 && a.name === b.name && a.singer === b.singer;
}

/**
 * 是不是早期版本铺的演示条目（id 以 demo_ 开头）
 *
 * 只用于恢复播放现场时把它们丢掉：老版本的存档里可能还留着这种假歌。发布版不再产生
 * 这种条目，所以新装的机器上这个判断永远为假。
 */
function isDemoEntry(item: SongItem): boolean {
  return item.id.startsWith('demo_');
}

/**
 * 从 musicInfo JSON 里读专辑名（迁移旧播放历史用）
 *
 * 队列条目（SongItem）本身没有专辑字段，但真实搜索结果转成的 musicInfo 里有
 * （洛雪那套 `albumName`）；旧历史里的条目也是同一个结构。读不到就给空串 ——
 * 回响的专辑榜会跳过空专辑名的歌，不影响其它统计。
 */
function albumNameOf(musicInfoJson: string): string {
  if (musicInfoJson.length === 0) {
    return '';
  }
  try {
    const info: Record<string, Object> = JSON.parse(musicInfoJson) as Record<string, Object>;
    const albumName: Object = info['albumName'];
    return typeof albumName === 'string' ? albumName : '';
  } catch (e) {
    return '';
  }
}

/** 由真实搜索结果转成队列条目 */
export function songFromSearch(info: LxMusicInfo, quality: string): SongItem {
  const json: string = JSON.stringify(info);
  // 把别名 / 关联出处记进本地侧表：收藏、自建歌单、重启后的队列走的是洛雪的同步结构，
  // 那里面没有这两项，只有这里记一份，那些列表才显示得出来（见 core/music/SongMetaStore）
  SongMetaStore.getInstance().remember(json,
    info.alias !== undefined ? info.alias : '',
    info.subtitle !== undefined ? info.subtitle : '');
  // id 用「平台 + songmid（+ 酷狗 hash）」这种稳定标识，不用序号：
  // 收藏 / 歌单里的歌是从同步结构还原出来的，那边就是按这个规则算 id 的
  // （见 core/music/MusicId），两边不一致会出现「收藏了却查不到」（爱心不亮、重复收藏）。
  const songmid: string =
    info.songmid !== undefined && info.songmid !== null ? String(info.songmid) : '';
  return {
    // 缺 songmid 的条目同步不出去（SyncConvert 判它不可同步），也就不会出现在收藏/歌单里；
    // 这里退回「平台 + 歌名 + 歌手」——必须是**同一份 musicInfo 每次算出同一个 id**，
    // 早先退回递增序号，而搜索页翻页 / 切平台筛选都会重新转换一遍，同一首歌的 id
    // 每转一次就变一个，在播高亮和爱心会跟着飘。
    id: songmid.length > 0 ? musicIdOf(info) : `search_${info.source}_${info.name}_${info.singer}`,
    name: info.name,
    singer: info.singer,
    coverUrl: info.img,
    art: false,
    source: info.source,
    quality: quality,
    interval: info.interval,
    musicInfoJson: json,
  };
}

// ------------------------------------------------------------ 跨平台换源（降级）

/**
 * 换源时依次尝试的平台：网易 → 酷我 → 酷狗
 *
 * 顺序照「哪家最容易直接给出可播地址」排：网易的取流接口最稳，酷我次之。
 * 只在这里出现的平台才可能被换过去，QQ（tx）不放进候选 —— 它正是最常失败的那家，
 * 换回它等于原地打转。
 */
const FALLBACK_PLATFORM_ORDER: string[] = ['wy', 'kw', 'kg'];
/**
 * 歌词跨平台兜底时去问的平台（顺序 = 优先度）
 *
 * 歌词是**公开资源**，跟你在哪个平台听没关系：酷狗的歌词搜索按「歌名 + hash + 时长」
 * 匹配，老歌 / 冷门版本经常一条候选都没有（群里周杰伦《发如雪》就是这样），
 * 但同一首在 QQ 音乐 / 网易上都有词。所以本平台取不到就换个平台按歌名+歌手严格匹配再取词。
 * 汽水（qs）没有内置歌词通道，不放进来。
 */
const LYRIC_FALLBACK_PLATFORMS: string[] = ['tx', 'wy', 'kw', 'kg', 'mg'];
/**
 * 按需找译文时去问的平台（顺序 = 优先度）
 *
 * 网易的 `tlyric` 覆盖最全（尤其日文 / 英文歌的中文翻译），所以排第一；
 * 其余平台只在它没有译文时再问。五家都列上：有些歌只有 QQ / 酷狗 / 咪咕收了译文，
 * 只问前三家会漏掉。实际命中网易就停，不会每次五家全跑一遍。
 * 与上面「借歌词」不是一回事：那条路只在本平台连原文都没有时才走，
 * 这里换的是**译文**，原文不动。
 */
const LYRIC_TRANSLATION_PLATFORMS: string[] = ['wy', 'tx', 'kw', 'kg', 'mg'];
/** 平台展示名（提示语里用，`QQ 音乐源不可用，已自动换源播放`） */
const SOURCE_LABELS: Record<string, string> = {
  'kw': '酷我音乐',
  'kg': '酷狗音乐',
  'mg': '咪咕音乐',
  'tx': 'QQ 音乐',
  'wy': '网易云音乐',
  'qs': '汽水音乐',
};

/** 换源解析成功的结果（ArkTS 不允许拿匿名对象字面量当类型，显式声明一个） */
interface AltPlayback {
  /** 换源后解析出的播放地址 */
  url: string;
  /** 换源后协商出来的音质档（新平台未必支持原来那一档） */
  quality: string;
  /** 换源后的缓存键：媒体键里带平台，换源就必须跟着换（见 MediaCache.mediaKeyOf） */
  cacheKey: string;
}

function labelOf(source: string): string {
  const label: string | undefined = SOURCE_LABELS[source];
  return label !== undefined ? label : source;
}

/**
 * 源报错 → 提示语里的短原因
 *
 * 用户看到的那句 toast 以前只有「X源不可用，已自动换源播放」，看不出到底为什么。
 * 音源后端拒绝时常见三类：要人机验证、要卡密/认证、别的原因。这里只取一个短语接在
 * 源名后面，保持提示条一句话能读完（详细原文仍在引擎日志里）。
 */
function switchReasonText(message: string): string {
  // 平台还在冷却（见 PlatformHealth）：这句是我们自己传进 switchSourceAndResolve 的，
  // 用「冷却」这个词认，不跟源后端文案耦合
  if (message.includes('冷却')) {
    return '（该平台暂时不可用）';
  }
  const lower: string = message.toLowerCase();
  if (message.includes('人机验证') || lower.includes('captcha') || lower.includes('verify')) {
    return '（需要人机验证或卡密）';
  }
  if (message.includes('卡密') || message.includes('认证') || lower.includes('license') ||
    lower.includes('unauthorized') || message.includes('403')) {
    return '（需要卡密或授权）';
  }
  return '';
}

/**
 * 歌名的「主标题」规范化（严格匹配用）
 *
 * 小写 + 去空白 + 去**末尾**的括号后缀：`晴天 (Live)`、`晴天【伴奏】` -> `晴天`。
 * 主标题相同只是第一关；末尾括号里的**版本信息**必须再由
 * `versionTagsCompatible` 核对，不能像以前那样把 (Live) / (伴奏) / (Instrumental)
 * 一并丢掉，否则跨平台换源会把伴奏或现场版当原版放出来。
 */
function strictKey(text: string): string {
  let out: string = text.toLowerCase();
  out = out.replace(/[\s\u3000]/g, '');
  let open: number = trailingBracketStart(out);
  while (open >= 0) {
    out = out.substring(0, open);
    open = trailingBracketStart(out);
  }
  return out;
}

/** 结尾是不是一个括号组：是就返回它的左括号下标，否则 -1 */
function trailingBracketStart(text: string): number {
  const pairs: string[][] = [['(', ')'], ['（', '）'], ['[', ']'], ['【', '】']];
  for (const pair of pairs) {
    if (text.endsWith(pair[1])) {
      const open: number = text.lastIndexOf(pair[0]);
      if (open >= 0) {
        return open;
      }
    }
  }
  return -1;
}

/**
 * 歌手集合的规范化：拆开、各自规范化、排序后再拼
 *
 * 拆歌手的口径直接用 MusicSearch 导出的 `SINGER_SEPARATORS`，与全应用的去重 / 打分
 * 保持一致：`周杰伦、方文山` 与 `方文山/周杰伦` 是同一组人，不该因为书写顺序被拒。
 * 成员变了一个（合唱换人）仍然会被拒 —— 这仍然是「严格匹配」。
 */
function strictSingerKey(singer: string): string {
  if (singer.length === 0) {
    return '';
  }
  if (!SINGER_SEPARATORS.test(singer)) {
    return strictKey(singer);
  }
  const parts: string[] = singer.split(SINGER_SEPARATORS);
  const cleaned: string[] = [];
  for (const part of parts) {
    const one: string = strictKey(part);
    if (one.length > 0) {
      cleaned.push(one);
    }
  }
  cleaned.sort((a: string, b: string) => a.localeCompare(b));
  return cleaned.join('、');
}

/**
 * 歌名末尾括号里出现这些词，说明它是另一个「版本」而不是主标题的修饰
 *
 * 只检查末尾括号内容，不去扫主标题本身：像「Live Forever」这种歌名不能被
 * 当成 Live 版。中文 / 英文 / 日文常见写法都列在这里。
 */
const VERSION_MARKER_WORDS: string[] = [
  'instrumental', 'inst.', 'offvocal', 'karaoke', '卡拉ok', '伴奏', '伴唱', '消音', '纯音乐',
  'cover', '翻唱', '翻自', 'live', '现场', '演唱会',
  'remix', '混音', 'dj', 'acoustic', 'unplugged', 'piano', '钢琴',
  'tvsize', 'tvversion', 'tvver', 'tvedit', 'shortversion', 'shortver', '片段', '铃声', 'ringtone',
  'englishversion', '中文版', '日文版', '英文版', '日语版', '国语版', '粤语版',
  'singleversion', 'radioedit',
  // 日文写法（常见于 QQ / 网易的动漫歌）
  'サイズ', 'オフボーカル', 'インスト', 'ライブ', 'カバー', 'リミックス', 'ピアノ', 'カラオケ',
];

/** 取歌名末尾连续括号组里的内容（小写、去空白），用于比对版本标记 */
function trailingVersionTagText(name: string): string {
  let text: string = name.toLowerCase();
  let tags: string = '';
  let open: number = trailingBracketStart(text);
  while (open >= 0) {
    tags += ' ' + text.substring(open + 1, text.length - 1);
    text = text.substring(0, open);
    open = trailingBracketStart(text);
  }
  return tags.replace(/[\s\u3000]+/g, '');
}

function hasVersionMarker(tags: string): boolean {
  if (tags.length === 0) {
    return false;
  }
  for (const marker of VERSION_MARKER_WORDS) {
    if (tags.indexOf(marker) >= 0) {
      return true;
    }
  }
  return false;
}

/**
 * 两个歌名的版本标记是否兼容
 *
 * - 双方都没有版本标记：只是别名 / Remastered 这类修饰，放行；
 * - 任何一方带版本标记（Live / 伴奏 / Instrumental / TV Size / 翻唱 …）：
 *   两边的末尾括号内容必须**完全一致**，防止「原版 -> Live」「原版 -> 伴奏」，
 *   也防止「Live -> Live at Budokan」这种同名不同场的替换。
 */
function versionTagsCompatible(candidateName: string, itemName: string): boolean {
  const candidateTags: string = trailingVersionTagText(candidateName);
  const itemTags: string = trailingVersionTagText(itemName);
  if (!hasVersionMarker(candidateTags) && !hasVersionMarker(itemTags)) {
    return true;
  }
  return candidateTags === itemTags;
}

/**
 * 候选是不是**同一首歌**：主标题与歌手规范化后相等、版本标记兼容、时长相近
 *
 * 任何一边为空都算「没法核对」，直接判否 —— 空歌手匹配等于按歌名乱撞，
 * 同名不同人的情况（《后来》就有好几个版本）太多，宁可放弃。
 *
 * 时长核对是最后一道保险：即使版本标记没写出来，时长相距过大的候选也不采用。
 */
function strictlySameSong(candidate: LxMusicInfo, item: SongItem): boolean {
  const name: string = strictKey(candidate.name);
  const singer: string = strictSingerKey(candidate.singer);
  const targetName: string = strictKey(item.name);
  const targetSinger: string = strictSingerKey(item.singer);
  if (name.length === 0 || singer.length === 0 || targetName.length === 0 || targetSinger.length === 0) {
    return false;
  }
  if (name !== targetName || singer !== targetSinger) {
    return false;
  }
  if (!versionTagsCompatible(candidate.name, item.name)) {
    return false;
  }
  const targetDuration: number = intervalMs(item.interval);
  const candidateDuration: number = intervalMs(candidate.interval);
  if (targetDuration > 0 && candidateDuration > 0 &&
    !durationsClose(targetDuration, candidateDuration)) {
    return false;
  }
  return true;
}

/**
 * 在搜索结果里挑出**严格匹配**的那一条（挑不到就返回 null）
 *
 * 这里刻意不做「相似度最高」「取第一条」那种模糊匹配：换源是为了让用户听到原来那首歌，
 * 不是随便给点什么声音。搜不到同名同歌手，就宁可让它按原来的错误文案报错。
 */
function strictMatch(results: LxMusicInfo[], item: SongItem): LxMusicInfo | null {
  for (const info of results) {
    if (strictlySameSong(info, item)) {
      return info;
    }
  }
  return null;
}

/**
 * 借译文时的歌名规范化：小写 + 去空白，但**保留**括号后缀
 *
 * 不能直接用 `strictKey`：它会把 `(Live)` / `(Remix)` 这类后缀整段丢掉，
 * 于是「Shoot Shoot Shoot」与「Shoot Shoot Shoot (GROTESQQQUE Remix)」会被当成同一首，
 * 借来一份时间轴完全不同的译文。译文必须贴同一版录音，这里宁可比换源更严。
 */
function translationNameKey(text: string): string {
  return text.toLowerCase().replace(/[\s\u3000]/g, '');
}

/** 取条目里的平台 songmid（解析失败返回空串） */
function songmidOfItem(item: SongItem): string {
  if (item.musicInfoJson.length === 0) {
    return '';
  }
  try {
    return (JSON.parse(item.musicInfoJson) as LxMusicInfo).songmid;
  } catch (e) {
    return '';
  }
}

/** 借译文时允许的时长误差（毫秒）：同一版录音在不同平台的时长通常只差 1~2 秒 */
const TRANSLATION_DURATION_TOLERANCE_MS: number = 3000;

/**
 * 两个时长是不是同一版录音
 *
 * 有些平台的歌名是罗马音 / 译名（如「Kienai Riyuu」与「消えない理由」），
 * 只按歌名永远对不上。歌手相同、时长又在 3 秒内，基本可以认定是同一版；
 * 取回译文后还会做一次时间轴对齐，真正错版仍然会被挡掉。
 */
function durationsClose(aMs: number, bMs: number): boolean {
  if (aMs <= 0 || bMs <= 0) {
    return false;
  }
  return Math.abs(aMs - bMs) <= TRANSLATION_DURATION_TOLERANCE_MS;
}

/** 两组歌手规范化后有没有交集（合唱里换了一位、顺序不同、平台写法略有差别都算） */
function singerSetsIntersect(a: string, b: string): boolean {
  const left: string[] = a.split('、');
  const right: string[] = b.split('、');
  for (const one of left) {
    if (one.length === 0) {
      continue;
    }
    for (const other of right) {
      if (other.length === 0) {
        continue;
      }
      if (one === other) {
        return true;
      }
      // 平台偶尔把「周杰伦」写成「周杰伦 Jay Chou」，规范化后只差后缀；
      // 要求至少 2 个字，避免单字歌手名（如「K」）匹配到一大片。
      if (one.length >= 2 && other.length >= 2 &&
        (one.indexOf(other) >= 0 || other.indexOf(one) >= 0)) {
        return true;
      }
    }
  }
  return false;
}

/**
 * 网易搜索候选是不是同一首歌
 *
 * 歌名仍要求规范化后完全相等；歌手从「整串完全相等」放宽到「至少一位歌手相同」——
 * 跨平台最常见的差异是多位歌手的顺序 / 分隔符 / 其中一位没收录，歌曲本身并没有变。
 * 只拿歌名撞、没有任何歌手交集的候选一律拒绝。
 */
function wyCandidateMatches(candidate: WyTranslationCandidate, item: SongItem): boolean {
  const targetName: string = translationNameKey(item.name);
  const targetSinger: string = strictSingerKey(item.singer);
  const candidateSinger: string = strictSingerKey(candidate.singer);
  if (targetName.length === 0 || targetSinger.length === 0 || candidateSinger.length === 0) {
    return false;
  }
  const singerMatches: boolean = targetSinger === candidateSinger ||
    singerSetsIntersect(targetSinger, candidateSinger);
  if (!singerMatches) {
    return false;
  }
  // 歌手对上后，歌名完全一致，或「同一歌手 + 时长在 3 秒内」都算同一版录音
  if (translationNameKey(candidate.name) === targetName) {
    return true;
  }
  return durationsClose(intervalMs(item.interval), candidate.durationMs);
}

/** 其他平台搜索结果里挑「同一版录音」的那条（规则与 wyCandidateMatches 一致） */
function translationMatch(results: LxMusicInfo[], item: SongItem): LxMusicInfo | null {
  const targetName: string = translationNameKey(item.name);
  const targetSinger: string = strictSingerKey(item.singer);
  if (targetName.length === 0 || targetSinger.length === 0) {
    return null;
  }
  const targetDuration: number = intervalMs(item.interval);
  for (const info of results) {
    const candidateSinger: string = strictSingerKey(info.singer);
    if (candidateSinger.length === 0) {
      continue;
    }
    const singerMatches: boolean = candidateSinger === targetSinger ||
      singerSetsIntersect(targetSinger, candidateSinger);
    if (!singerMatches) {
      continue;
    }
    if (translationNameKey(info.name) === targetName ||
      durationsClose(targetDuration, intervalMs(info.interval))) {
      return info;
    }
  }
  return null;
}

/**
 * 播放器报的这个错，是不是「取流链路出了问题」（换一个源给的链就有救）
 *
 * 典型是群里那张图：`播放错误：IO Resource Not Found: IO error, IO resource not found,
 * requestError: true, errorType: server error, errorCode: 404`。
 *
 * **判据要宽**：用户反馈「有些报 IO 的错误就直接卡在那了，没有自动换源」—— AVPlayer 的原话
 * 有好几种变体（IO error / IO resource not found / requestError / errorType: server error /
 * errorCode: 4xx-5xx / stream error），少认一种就少一次自愈机会。这里只要沾到「网络 / IO /
 * 服务端」就认；解码失败、音频焦点被抢这类换源没用的才不认（见下面排除项）。
 */
function isDeadUrlError(message: string): boolean {
  const lower: string = message.toLowerCase();
  // 明确属于「链上取不到东西」的措辞
  if (lower.indexOf('io error') >= 0 || lower.indexOf('io resource') >= 0) {
    return true;
  }
  if (lower.indexOf('requesterror') >= 0 || lower.indexOf('server error') >= 0) {
    return true;
  }
  if (lower.indexOf('stream error') >= 0 || lower.indexOf('network') >= 0) {
    return true;
  }
  // errorCode 4xx / 5xx：地址过期、被拒、服务端抽风，换源都能再试一次
  const code: RegExp = /errorcode:\s*(\d{3})/;
  const matched: RegExpMatchArray | null = lower.match(code);
  if (matched !== null) {
    const value: number = parseInt(matched[1], 10);
    if (!isNaN(value) && value >= 400) {
      return true;
    }
  }
  // 本地解码 / 能力问题：换源解决不了，别白等
  if (lower.indexOf('decode') >= 0 || lower.indexOf('unsupported') >= 0) {
    return false;
  }
  return false;
}

/**
 * 把播放器的系统报错翻成人话
 *
 * `IO Resource Not Found: IO error, IO resource not found, requestError: true,
 * errorType: server error, errorCode: 404, …` 这种原文糊到界面上，用户只会觉得软件坏了。
 * 认得的错误给一句能看懂、且告诉他下一步的；认不得的原样返回（排障还要靠它）。
 */
function friendlyPlayError(message: string): string {
  const lower: string = message.toLowerCase();
  // 音源侧明确要求人机验证 / 要卡密：这不是「地址坏了」，但同样只能换源
  if (lower.indexOf('人机验证') >= 0 || lower.indexOf('captcha') >= 0 || lower.indexOf('verify') >= 0) {
    return '这个音源需要人机验证，已尝试换源';
  }
  // 容器/编码解不了（真机实测原文：Unsupported Format: CONTAINER_ERR …）：降档后仍失败才会看到这句
  if (lower.indexOf('container_err') >= 0
    || (lower.indexOf('unsupported format') >= 0)
    || (lower.indexOf('unsupport container') >= 0)) {
    return '播放器解不了这个音频格式，已尝试降档 / 换源';
  }
  if (isDeadUrlError(message)) {
    return '音频地址已失效（音源返回 404），已尝试自动换源';
  }
  if (lower.indexOf('errorcode: 401') >= 0 || lower.indexOf('errorcode: 403') >= 0) {
    return '音源拒绝了这次取流（可能需要会员或卡密）';
  }
  if (lower.indexOf('104003') >= 0) {
    return '这首歌需要登录账号或会员才能取流';
  }
  if (lower.indexOf('timeout') >= 0 || lower.indexOf('timed out') >= 0) {
    return '取流超时，请检查网络后重试';
  }
  if (lower.indexOf('unsupported') >= 0 || lower.indexOf('not supported') >= 0) {
    return '播放器不支持这个音频格式';
  }
  return message;
}

export class PlaySession {
  private static instance: PlaySession | null = null;

  static getInstance(): PlaySession {
    if (PlaySession.instance === null) {
      PlaySession.instance = new PlaySession();
    }
    return PlaySession.instance;
  }

  /** 播放队列（对应洛雪的「播放列表」） */
  queue: SongItem[] = [];
  currentIndex: number = -1;
  /** 收藏（我的 -> 收藏） */
  favorites: SongItem[] = [];
  /**
   * 当前选中的音质
   *
   * 读写都转给 PlaySettings（设置 - 播放设置里的「播放音质」）：搜索结果、在线歌单
   * 往条目里塞音质，用的都应该是同一份用户设置，不能各存一个默认值
   * （搜索页那个音质选择器已经撤掉，只留设置页一个入口）。
   */
  get quality(): string {
    return PlaySettings.getInstance().getQuality();
  }

  set quality(value: string) {
    PlaySettings.getInstance().setQuality(value);
  }
  /**
   * 播放模式，四种：
   *   list    列表循环（放完最后一首回到第一首）
   *   order   顺序播放（放完最后一首就停）
   *   single  单曲循环（一首反复放；手动按上一首/下一首仍然换歌）
   *   shuffle 随机播放
   */
  playMode: string = 'list';

  private bootstrapped: boolean = false;
  /**
   * 音乐库是否已经把真实数据镜像进来
   *
   * 是则队列 / 收藏都已经是库里的数据，启动时不许再动它们；否说明是空库（首次安装、
   * 没连同步、还没新建过歌单），界面就是空的。
   */
  private libraryLoaded: boolean = false;
  private playerWired: boolean = false;
  /** 歌名 -> 已经解析出真实 musicInfo 的条目，避免每次播放都重新搜索 */
  private resolveCache: Map<string, SongItem> = new Map();
  /**
   * 正在飞着的云端歌匹配（key -> Promise）
   *
   * 封面与歌词都要用同一次平台匹配的结果，而两者是各自异步进来的（loadCover 先、
   * loadLyric 后）。没有这张表的话第二条路会看到「已经在搜了」就放弃，
   * 结果是「封面有了、歌词没了」。留着 Promise 让后来者等同一个结果。
   */
  private webdavMatches: Map<string, Promise<LxMusicInfo | null>> = new Map();
  /**
   * 正在飞着的本地歌匹配（key -> Promise）
   *
   * 同一首歌可能有两条路同时来问：歌词（`matchLocalLyric`）与评论
   * （`platformIdentityOf`，本地歌带 `.lrc` 时歌词不会来问、评论却一定会）。
   * 与云端歌同一套去重，避免为同一首歌连搜两轮平台。
   */
  private localMatches: Map<string, Promise<LxMusicInfo | null>> = new Map();
  /** 正在等歌词的那首歌（切歌后旧歌词回来要丢掉） */
  private lyricToken: string = '';
  /**
   * 当前歌词的原文 / 译文 LRC
   *
   * 留一份原始文本，是因为「按需找译文」只换译文那一路，不该把已经显示出来的原文
   * 再解析一遍、更不该重新走一次取词。切歌时与歌词一起清空（见 clearLyric）。
   */
  private lyricText: string = '';
  /** 当前歌词里至少有一句译文（由 parseLyric 的结果算出来，供按钮判断） */
  private lyricHasTranslation: boolean = false;
  /**
   * 正在飞着的译文查找（用户可能连点两下「译」）
   *
   * 留同一个 Promise 给后来者等，避免同一首歌同时发好几轮平台请求。
   */
  private lyricTranslationTask: Promise<boolean> | null = null;
  /** 本次会话内已确认找不到译文的歌曲 id（防止切歌自动沿用时反复打多平台接口） */
  private lyricTranslationMisses: Set<string> = new Set();
  /** 切歌序号：只在最后一次切歌的链路里继续往下走 */
  private playToken: number = 0;
  /**
   * 队列版本号：整体换队列 / 增删歌都 +1。
   * 随机播放的一轮记录挂在它上面 —— 队列一换，之前的「放过哪些」就作废。
   */
  private queueVersion: number = 0;
  /** 随机播放：这一轮走过的顺序（「上一首」按它往回退） */
  private shuffleHistory: number[] = [];
  /** 随机播放的抽签袋：本轮的「已放」记录由它管（见 ShuffleBag） */
  private shuffleBag: ShuffleBag = new ShuffleBag();
  /** 上一次打「灰段诊断日志」的时刻（节流用） */
  private bufferLogAt: number = 0;
  /**
   * 预取时「预订」的随机下一首
   *
   * 随机的下一首是抽签抽出来的，预取必须先抽一次；预订下来之后真正切歌时就用这一首，
   * 否则预取的和实际播的不是同一首，白下。三个字段一起校验预订还算不算数：
   * 队列没换过、当前这首没变过。
   */
  private reservedNext: number = -1;
  private reservedNextVersion: number = -1;
  private reservedFrom: number = -1;
  /** 界面提示（播放失败、缺音源等），由 UI 层挂一个 toast */
  private noticeListener: ((text: string) => void) | null = null;
  /** 同步模块挂上来的音乐库出口（未启用同步时为 null） */
  private librarySink: LibrarySink | null = null;
  /** 正在接受同步模块写入数据：此时不把自己的改动当作「本地改动」回传 */
  private adoptingLibrary: boolean = false;
  /**
   * 这一轮播放的缓存现场
   *
   * 平台给的播放地址带时效，缓存里的地址可能已经过期。命中缓存却放不出来时，
   * 丢掉这条缓存重新解析一次（洛雪 isRefresh 的等价做法），别让用户干看着失败。
   */
  private currentCacheKey: string = '';
  private currentCacheQuality: string = '';
  private currentUrlFromCache: boolean = false;
  /** 这一轮真正交给播放器的地址（EQ 说「打不开」时用它按原声兜底） */
  private currentPlayUrl: string = '';
  /**
   * 「EQ 预处理说这条地址打不开」已经为哪首歌触发过一次「丢缓存 + 重解析」。
   *
   * 用歌曲 id 记账而不是用重试计数：重解析走的是 playAt（会重置 urlRetried），
   * 用计数会无限重试；按歌记账就是「同一首歌最多为这件事重解析一次」。
   */
  private eqDeadUrlRetriedId: string = '';
  /** 这一轮是读本地缓存文件播的（文件坏了要删掉重来，别一直卡在这首） */
  private currentLocalPath: string = '';
  private urlRetried: boolean = false;
  /**
   * 这一轮播放的地址是**哪个音源**给的
   *
   * 解析成功 ≠ 地址能用：有的源给的链接当场就 404（群里报的
   * 「IO Resource Not Found … errorCode: 404」就是这种）。要换源重来，就得知道
   * 刚才那条链是谁给的，才排得掉它（见 onPlayerState → retryAfterPlayFailure）。
   */
  private resolvedSourceId: string = '';
  /**
   * 播放失败记账：同一首最多换源重来 3 次；换到别的歌就清零
   *
   * 判据是「最终没放出声音」，不挑错误类型 —— 用户说得对：不管什么原因，
   * 只要没放出来就说明这个源在这个平台不行，该换下一个。
   */
  private failSongId: string = '';
  private failRetry: number = 0;
  private qualityFailRetry: number = 0;
  /** 这次解析要排除的音源（已经证明放不出来的那些，可累计多个） */
  private skipSourceIds: string[] = [];
  private skipSourcePlatform: string = '';
  private playbackRouteToken: number = -1;
  private playbackFailureToken: number = -1;
  /**
   * 连续「放不出来就自动跳下一首」的次数
   *
   * 群反馈 2026-11-23 17:29「播放不了的歌曲不会自动跳过」：一首歌彻底失败时
   * 以前就停在报错上，用户得自己按下一首。现在自动跳，但必须防「整张歌单全坏时
   * 无限空转」：跳满一圈（queue.length - 1 首）还没出声，就停手把控制权交回用户。
   *
   * 任何一次真的放出声音都会清零（见 playAt 里 playUrl 成功那一段）。
   */
  private autoSkipCount: number = 0;
  /** 播放现场落盘 */
  private stateStore: PlayStateStore = new PlayStateStore();
  private stateInited: boolean = false;
  /**
   * 已经读过上次的播放现场。
   * 读之前一律不许回写：启动过程中音乐库镜像、bootstrap() 都会调 pushQueueState，
   * 那时 currentIndex 还是 -1，回写就把存着的「正在播放」冲成空的了。
   */
  private stateRestored: boolean = false;
  private lastPersistAt: number = 0;
  private lastPersistQueueVersion: number = -1;
  /** 恢复现场后要接着放的位置（秒）+ 对应下标：等真正出声时再 seek */
  /** 本次进程启动时间：用来区分「本次会话内的进度」与「上次留下的进度」 */
  private readonly sessionStartedAt: number = Date.now();
  private resumePosition: number = 0;
  private resumeIndex: number = -1;
  /**
   * 上面那次「接着放」原本是暂停态（切音质时用户按着暂停）
   *
   * 重新解析出来的音频一定会先响一下，所以出声那一刻要立刻按回去。
   * 只在同一次切档里有效：resumeIndex 一变（用户又切了别的歌）就作废，见 applyResumePaused。
   */
  private resumePaused: boolean = false;
  /**
   * 「这一次播放」指定要用哪一档音质（播放页切档用），空串 = 按设置协商
   *
   * 为什么需要这么个口子：协商是从设置那一档往下挑，而「拓展音质」开着时拓展档排在
   * 普通档前面 —— 用户在播放页明明点了 320K，协商却可能给他母带。用户点了哪一档就放
   * 哪一档，这里给一次性的指定；设置本身照改（下一次播放、下载链路都用新的那一档），
   * 而协商出来的档仍然是「源与曲目都支持」的那一档（列表只列支持的）。
   * 在 playAt 开头读走并清掉，避免漏给下一首。
   */
  private playQualityOverride: string = '';

  /**
   * 听书「跳过片头」这次已经跳过的条目 id
   *
   * 为什么需要它：状态回调 `playing` 在「暂停后接着播」时也会来一次，进度回调更是每秒都来、
   * 拖一下进度条还会连着来。没有这个记账，用户把进度条拖回 40 秒，下一拍就会被拽去片头。
   * 记的是「哪一集已经跳过了」，换集 / 重新起播（playAt）时清零。
   */
  private bookIntroSkippedId: string = '';
  /**
   * 听书「跳过片尾」已经触发过的条目 id
   *
   * 与下面的 bookPlayingId 配合：进度回调在**切章的那一刻**还会带着上一集的进度进来一次，
   * 那时 currentIndex 已经指向新一集 —— 只看「当前条目」会拿上一集的进度去判新一集，
   * 表现为「一连跳好几集」。所以还要求「这一集真的开始播了」（bookPlayingId）。
   */
  private bookOutroFiredId: string = '';
  /** 真正开始播的那一集 id（playing 回调里写，playAt 开头清空；空串 = 还在切章/解析） */
  private bookPlayingId: string = '';

  /**
   * 音效改动后的重播定时器（-1 = 没有排着的）
   * 见 EQ_REPLAY_DEBOUNCE_MS 与 requestEqReplay。
   */
  private eqReplayTimer: number = -1;
  /** 已经因为音效改动重播过的那次「音效配置指纹」，避免同一套配置反复重播 */
  private eqReplaySignature: string = '';
  /** 重播在等「loading 结束」时已经重排过几次（见 replayForEq） */
  private eqReplayRetries: number = 0;

  /**
   * 绑定沙箱目录（播放现场落盘用）。
   * EntryAbility.onCreate 里调一次，必须早于 bootstrap()（它末尾会读现场）。
   */
  init(context: common.Context): void {
    if (this.stateInited) {
      return;
    }
    this.stateInited = true;
    this.stateStore.init(context);
    // 音效改了要能「切完就听到」：EQ 烘在 WAV 里，只能重新起播一次（见 requestEqReplay）
    AudioEffectSettings.getInstance().onChanged((reason: string) => {
      this.requestEqReplay(reason);
    });
    /**
     * 音效没能生效（回退原声）时告诉用户一句
     *
     * 音效是所有渠道共用的同一条链路（在线流 / 沙箱缓存 / 已下载 / 本地导入 / WebDAV / 听书），
     * 但**不是每个文件都能过**：系统解码器不认这个编码、或者带请求头的长音频（听书、云端大文件）
     * 没能在一趟预缓冲里下完，都会静默回退成原声。以前这种回退只有日志，用户只看到
     * 「EQ · 流行」却听不出差别，会以为音效坏了。这里每次起播最多提醒一次
     * （去重与「是否真的开着音效」都由 LxPlayer.noteEqSkipped 负责）。
     */
    LxPlayer.getInstance().onEqSkipped = (reason: string) => {
      hilog.warn(DOMAIN, TAG, 'eq not applied: %{public}s', reason);
      this.notify('这首暂时没能应用音效，已按原声播放');
    };
  }

  /**
   * 音效配置改了：安排一次「重新处理当前曲目并从原位置接着放」
   *
   * 为什么非要重播：AVPlayer 不收 PCM，10 段 EQ 是先把音频处理成 WAV 再交给它播的
   * （见 AudioEffectProcessor 类注释）。改增益对**已经在响的那份 WAV** 没有任何作用，
   * 想立刻听到差别，只能拿新增益重新生成一份再播。
   *
   * 位置要保住：以前的实现是从 0 重播，用户「听着觉得低音不够、拉一下再听」的典型场景
   * 每次都被打回开头，非常打断。现在的做法是把当前位置交给播放器（见 LxPlayer.setStartSeekMs）：
   * EQ 是顺序数据源、不能定位，所以先等整首重新烘完（真机约 32 倍速，4 分钟的曲子约 7 秒，
   * 有 9 秒上限），再从原位置起播 —— 代价是这几秒的「加载中」，换来的是不丢进度。
   * 超过上限就退回原来的「从头流式起播」，不会让人一直对着转圈。
   *
   * 只在「正在放东西」时才做；暂停/空闲时只是记下配置，下次起播自然生效。
   */
  private requestEqReplay(reason: string): void {
    const settings: AudioEffectSettings = AudioEffectSettings.getInstance();
    // 用统一指纹：EQ 增益 + 三个空间模块的参数都算进去，否则只改空间效果时
    // 会被当成「配置没变」而不重播，用户听到的还是旧的那份 WAV。
    const signature: string = settings.effectSignature();
    if (signature === this.eqReplaySignature) {
      return;   // 同一套配置（比如点了和当前一样的那一档），不必重播
    }
    /**
     * 注意：指纹**不在这里提交**。
     *
     * 以前在这里就写 eqReplaySignature，可 500ms 后 replayForEq 遇到 loading
     * （EQ 重烘整首的那几秒状态就是 loading）会直接返回，指纹却已经消费掉：
     * 这次改动被静默吞掉，再点同一预设还会被上面的去重挡住 —— 耳朵听到旧预设，
     * 播放页却已经显示新预设。改成真正开始重播时再提交（见 replayForEq）。
     */
    const status: string = AppStorage.get<string>(K_PLAYER_STATUS) ?? 'idle';
    if (status !== 'playing' && status !== 'buffering' && status !== 'paused' && status !== 'loading') {
      return;   // 没在放：不用打断谁
    }
    if (this.currentIndex < 0 || this.currentIndex >= this.queue.length) {
      return;
    }
    if (this.eqReplayTimer >= 0) {
      clearTimeout(this.eqReplayTimer);
    }
    this.eqReplayRetries = 0;
    this.eqReplayTimer = setTimeout(() => {
      this.eqReplayTimer = -1;
      void this.replayForEq(reason, signature);
    }, EQ_REPLAY_DEBOUNCE_MS);
  }

  /** 真正重播（见 requestEqReplay）：音效改完调一次，按新配置重新处理并回到原位置 */
  private async replayForEq(reason: string, signature: string): Promise<void> {
    const status: string = AppStorage.get<string>(K_PLAYER_STATUS) ?? 'idle';
    /**
     * 这一首正在加载（EQ 重烘 / 取地址）：这次改动不能丢。
     * 等它落地再重播，最多重排 EQ_REPLAY_RETRY_MAX 次；超了放弃，下次起播自然生效。
     */
    if (status === 'loading' && this.eqReplayRetries < EQ_REPLAY_RETRY_MAX) {
      this.eqReplayRetries++;
      this.eqReplayTimer = setTimeout(() => {
        this.eqReplayTimer = -1;
        void this.replayForEq(reason, signature);
      }, EQ_REPLAY_DEBOUNCE_MS);
      return;
    }
    if (status !== 'playing' && status !== 'buffering' && status !== 'paused') {
      return;   // 这一小会儿里用户停了 / 切走了
    }
    const index: number = this.currentIndex;
    if (index < 0 || index >= this.queue.length) {
      return;
    }
    // 听书不重播：一集动辄几十分钟，为了调音效把这一集打回 0 分是不合理的
    // （下次起播自然按新配置处理）
    if (this.queue[index].source === BOOK_SOURCE) {
      hilog.info(DOMAIN, TAG, 'eq changed while playing a book, ignored (books bypass eq)');
      return;
    }
    // 真正要重播了才提交指纹：被 loading / 状态挡掉的那几次不算「已经播过新配置」
    this.eqReplayRetries = 0;
    this.eqReplaySignature = signature;
    const wasPaused: boolean = status === 'paused';
    /**
     * 续播位置
     *
     * 只有「已经听了一段」才值得续：重新烘一遍要等整首落全（约 7 秒，与位置无关），
     * 位置在 10 秒以内时为它静默 7 秒明显不划算 —— 直接从头上播，用户几乎察觉不到损失。
     *
     * 位置从播放器取（毫秒），同时兜一份秒级的 resumePosition：万一这趟 EQ 失败回退
     * 原声，applyResumeSeek 还能把位置补回来。
     */
    const positionMs: number = Math.max(0, LxPlayer.getInstance().getCurrentMs());
    const resumeMs: number = positionMs > EQ_RESUME_MIN_MS ? positionMs : 0;
    hilog.info(DOMAIN, TAG, 'eq changed (%{public}s), replay at %{public}dms: %{public}s',
      reason, resumeMs, this.queue[index].name);
    // 预设/开关这类「一下一档」的操作给个提示，滑块拖动不提示（否则一直弹）
    if (reason !== 'band') {
      this.notify(resumeMs > 0 ? '音效已切换，回到原位置继续' : '音效已切换，从头播放');
    }
    // 交给播放器：下一次起播落到这个位置（一次性，消费即清）
    LxPlayer.getInstance().setStartSeekMs(resumeMs);
    this.resumePosition = resumeMs > 0 ? Math.floor(resumeMs / 1000) : 0;
    this.resumeIndex = index;
    // 原本是暂停态的话，用切音质那套 resumePaused 机制在真正出声时按回暂停
    // （见 applyResumePaused）—— 别因为改了个音效就自己响起来。
    this.resumePaused = wasPaused;
    await this.playAt(index);
  }

  /**
   * 把播放现场落盘
   *
   * 触发点都是低频的（切歌、增删队列、换播放模式、退到后台），
   * 再加 2 秒节流：pushQueueState 在一次切歌里会被调用好几次，不节流就是反复写文件。
   */
  persistPlayState(force: boolean = false): void {
    if (!this.stateInited || !this.stateRestored) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.lastPersistAt < 2000
      && this.lastPersistQueueVersion === this.queueVersion) {
      return;
    }
    this.lastPersistAt = now;
    const state: PersistedPlayState = {
      version: PLAY_STATE_VERSION,
      current: this.current,
      position: AppStorage.get<number>(K_PROGRESS) ?? 0,
      playMode: this.playMode,
      index: this.currentIndex,
    };
    try {
      if (this.lastPersistQueueVersion !== this.queueVersion) {
        this.stateStore.writeQueue(JSON.stringify({ version: PLAY_STATE_VERSION, queue: this.queue } as PersistedPlayState));
        this.lastPersistQueueVersion = this.queueVersion;
      }
      this.stateStore.write(JSON.stringify(state));
      this.lastPersistQueueVersion = this.queueVersion;
      DiagnosticLog.getInstance().event('info', 'PlaySession', 'state.saved', { 'queueLength': String(this.queue.length) });
    } catch (e) {
      DiagnosticLog.getInstance().event('error', 'PlaySession', 'state.save.failed', {});
      hilog.warn(DOMAIN, TAG, 'failed to persist play state: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 恢复上次的播放现场（bootstrap() 末尾调用一次）
   *
   * 不自动出声：只把「正在播的这首歌」摆回队列的当前项、进度条停在退出时的位置，
   * 用户按播放时再从那里接着放（见 applyResumeSeek）。
   */
  private restorePlayState(): void {
    if (this.stateInited) {
      const text: string = this.stateStore.read() || JSON.stringify({ version: PLAY_STATE_VERSION } as PersistedPlayState);
      if (text.length > 0) {
        try {
          this.applyPersistedState(text);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'failed to restore play state: %{public}s', JSON.stringify(e));
        }
      }
    }
    // 从这里开始才允许回写
    this.stateRestored = true;
    this.pushQueueState();
  }

  private applyPersistedState(text: string): void {
    const state: PersistedPlayState = JSON.parse(text) as PersistedPlayState;
    if (state.version !== PLAY_STATE_VERSION) {
      return;
    }
    // 旧版本存档里带着当时的播放历史：现在历史由 ListenLog 统一记账，只能在这一刻搬一次
    // （新存档不再写 history，所以升级后的第一次启动跑过之后就再也不会进来）
    this.adoptLegacyHistory(state.history);
    let snapshot: PersistedPlayState | null = null;
    try {
      const queueText: string = this.stateStore.readQueue();
      if (queueText.length > 0) {
        const parsed: PersistedPlayState = JSON.parse(queueText) as PersistedPlayState;
        if (parsed.version === PLAY_STATE_VERSION && Array.isArray(parsed.queue)) { snapshot = parsed; }
      }
    } catch (_) { /* Legacy inline queue remains available if the snapshot is damaged. */ }
    if (snapshot !== null) { state.queue = snapshot.queue; }
    if (Array.isArray(state.queue)) {
      this.queue = state.queue.filter((item: SongItem) => item !== null && item !== undefined
        && typeof item.id === 'string' && item.id.length > 0
        && typeof item.name === 'string' && typeof item.source === 'string'
        && typeof item.musicInfoJson === 'string' && !isDemoEntry(item));
      this.setQueueExtend(null);
      this.bumpQueueVersion();
      DiagnosticLog.getInstance().event('info', 'PlaySession', 'state.restored', {
        'queueLength': String(this.queue.length), 'filtered': String(state.queue.length - this.queue.length)
      });
    }
    for (const item of (Array.isArray(state.queue) ? this.queue : [])) {
      item.singer = typeof item.singer === 'string' ? item.singer : '';
      item.interval = typeof item.interval === 'string' ? item.interval : '';
      item.coverUrl = typeof item.coverUrl === 'string' ? item.coverUrl : '';
      item.quality = typeof item.quality === 'string' ? item.quality : '128k';
      item.art = item.art === true;
    }
    const current: SongItem | null | undefined = state.current;
    if (current === undefined || current === null
      || typeof current.id !== 'string' || current.id.length === 0
      || typeof current.name !== 'string' || typeof current.singer !== 'string'
      || typeof current.interval !== 'string' || typeof current.musicInfoJson !== 'string'
      || isDemoEntry(current)) {
      return;
    }
    if (state.playMode !== undefined && state.playMode.length > 0) {
      this.playMode = state.playMode;
    }
    let index: number = -1;
    for (let i = 0; i < this.queue.length; i++) {
      if (sameSong(current, this.queue[i])) {
        index = i;
        break;
      }
    }
    if (index < 0 && snapshot !== null) {
      this.currentIndex = this.queue.length > 0 ? 0 : -1;
      return;
    }
    if (index < 0) {
      /**
       * 队列里没有这首 —— 两种常见原因：没配同步（队列没恢复），或者这首**没被同步回来**
       * （缺 musicInfo 的条目会被 LocalLibrary.onLocalListsChanged 过滤掉）。
       *
       * 以前一律塞到队首，于是「当前这首播完后，下一首 = 列表第一首」，用户看到的就是
       * 「播放列表被刷新了、播完从第一首开始」（群反馈 2026-11-17 11:06）。
       * 现在优先按存档里的下标插回原位置，只有下标也没有时才退回队首。
       */
      const savedIndex: number = state.index !== undefined ? state.index : -1;
      if (this.queue.length === 0) {
        this.setQueueExtend(null);
        this.queue = [current];
        index = 0;
      } else {
        const at: number = savedIndex >= 0 && savedIndex <= this.queue.length
          ? savedIndex : 0;
        const nextQueue: SongItem[] = this.queue.slice();
        nextQueue.splice(at, 0, current);
        this.setQueueExtend(null);
        this.queue = nextQueue;
        index = at;
      }
      hilog.info(DOMAIN, TAG,
        'restore: current not in queue, inserted at %{public}d (saved=%{public}d, queue=%{public}d)',
        index, savedIndex, this.queue.length);
      this.bumpQueueVersion();
    }
    this.currentIndex = index;
    // 存档里可能本来就带着重复（旧版本 addToQueue 裸 push 留下的）：恢复时顺手清一次
    this.dedupeQueueAfterRestore();
    hilog.info(DOMAIN, TAG, 'restore play state: queue=%{public}d index=%{public}d',
      this.queue.length, this.currentIndex);
    const position: number = state.position !== undefined ? state.position : 0;
    if (position > 0) {
      this.resumePosition = position;
      this.resumeIndex = index;
      AppStorage.setOrCreate(K_PROGRESS, position);
    }
  }

  /**
   * 把旧版本存档里的播放历史搬进 ListenLog（一次性迁移）
   *
   * v1 时播放历史存在播放现场里（只留 100 条、没有时长）；现在历史与回响共用
   * ListenLog 那一份流水，旧数据只能趁读存档这一刻搬过去。`adoptLegacySongs` 会把
   * 这些歌记成 playedMs=0、startedAt=0：所以它们只出现在「最近播放」里，
   * 不进回响的月度账（回响只算听满 30 秒的记录），也不会混进听歌时长。
   */
  private adoptLegacyHistory(legacy: SongItem[] | undefined): void {
    if (legacy === undefined || legacy.length === 0) {
      return;
    }
    const songs: ListenSong[] = [];
    for (const item of legacy) {
      // 演示条目一并丢掉：那是早期版本铺的假歌，不该跟着现场恢复回来
      if (isDemoEntry(item)) {
        continue;
      }
      const song: ListenSong = {
        id: item.id,
        name: item.name,
        singer: item.singer,
        coverUrl: item.coverUrl,
        art: item.art,
        source: item.source,
        quality: item.quality,
        interval: item.interval,
        musicInfoJson: item.musicInfoJson,
        albumName: albumNameOf(item.musicInfoJson),
        durationMs: intervalMs(item.interval),
      };
      songs.push(song);
    }
    if (songs.length > 0) {
      ListenLog.getInstance().adoptLegacySongs(songs);
    }
  }

  /**
   * 恢复现场后第一次真正出声时跳到退出时的位置。
   * 不能在 playAt 里直接 seek：那时 AVPlayer 还在 prepare，seek 会被丢掉。
   */
  private applyResumeSeek(): void {
    if (this.resumePosition <= 0 || this.resumeIndex !== this.currentIndex) {
      return;
    }
    const position: number = this.resumePosition;
    this.resumePosition = 0;
    this.resumeIndex = -1;
    // 这趟起播已经用毫秒级的 pendingSeekMs 精确落过位置了（EQ 续播），别再按秒级跳一次
    if (LxPlayer.getInstance().wasStartSeekApplied()) {
      hilog.info(DOMAIN, TAG, 'resume seek already applied precisely, skip second seek');
      return;
    }
    hilog.info(DOMAIN, TAG, 'resume playback at %{public}d s', position);
    LxPlayer.getInstance().seek(position * 1000);
  }

  /**
   * 切音质时若原本是暂停态，重新出声后立刻按回去
   *
   * **必须在 applyResumeSeek 之前调**：那个方法一成功就把 resumeIndex 清成 -1，
   * 之后这里就分不清「这次出声属于同一次切档」还是「用户已经切了别的歌」了。
   */
  private applyResumePaused(): void {
    if (!this.resumePaused) {
      return;
    }
    this.resumePaused = false;
    if (this.resumeIndex !== this.currentIndex) {
      return;
    }
    void LxPlayer.getInstance().pause();
  }

  setNoticeListener(listener: ((text: string) => void) | null): void {
    this.noticeListener = listener;
  }

  // ------------------------------------------------------------ 听书：倍速 / 跳过片头片尾

  /**
   * 听书倍速：落盘 + 立刻作用到当前这一集
   *
   * 只认听书条目：LxPlayer 的速率是实例级的，音乐不该因为听书设过 2x 而跟着变快
   * （换到音乐条目时 playAt 会显式把速率归位到 1.0，见那里的注释）。
   * 界面（书籍详情页）调它，不用关心播放器在哪一层。
   */
  setBookPlaybackSpeed(rate: number): void {
    const settings: BookPlaySettings = BookPlaySettings.getInstance();
    settings.setSpeed(rate);
    const item: SongItem | null = this.current;
    if (item === null || item.source !== BOOK_SOURCE) {
      return;
    }
    LxPlayer.getInstance().setSpeed(settings.getSpeed());
  }

  /**
   * 听书「跳过片头」：每一集**第一次真正出声**时跳到第 N 秒
   *
   * 三个要点（也是「拖动进度条不反复跳」的全部实现）：
   *   1. 触发点是**状态回调**（playing），不是进度回调 —— 进度每秒都来、拖动也算，
   *      挂在那里就是「拖到 30 秒又被拽回片头」；
   *   2. 播放头必须还在开头（BOOK_INTRO_HEAD_MS 之内）：暂停后接着播、拖完再播都不算新起播；
   *   3. 这一集已经跳过一次就不再跳（bookIntroSkippedId）—— 暂停/继续来回按也只跳一次。
   *
   * 片头比整集还长（或长到只剩几秒）时不跳：那不是「跳过片头」，是「直接播完」。
   */
  private applyBookSkipIntro(): void {
    if (this.currentIndex < 0 || this.currentIndex >= this.queue.length) {
      return;
    }
    const item: SongItem = this.queue[this.currentIndex];
    if (item.source !== BOOK_SOURCE) {
      return;
    }
    const intro: number = BookPlaySettings.getInstance().getSkipIntroSec();
    if (intro <= 0) {
      return;
    }
    if (this.bookIntroSkippedId === item.id) {
      return;
    }
    const player: LxPlayer = LxPlayer.getInstance();
    if (player.getCurrentMs() > BOOK_INTRO_HEAD_MS) {
      return;
    }
    const durationMs: number = player.getDurationMs();
    if (durationMs > 0 && intro * 1000 >= durationMs - 1000) {
      return;
    }
    this.bookIntroSkippedId = item.id;
    hilog.info(DOMAIN, TAG, 'book skip intro %{public}ds: %{public}s', intro, item.name);
    this.seek(intro);
  }

  /**
   * 听书「跳过片尾」：播到「总时长 - M 秒」自动切下一集
   *
   * - 挂在进度回调上，但只按「这一集是否已经跳过」去重（bookOutroFiredId），
   *   所以一集里反复来的进度事件最多触发一次、不会连跳好几集；
   * - 还要求「这一集真的开始播了」（bookPlayingId）：切章那一拍旧进度不许算到新一集头上；
   * - **只在实际播放中才跳**（isPlaying）：暂停后把进度拖到片尾区间，timeUpdate 照样会来，
   *   不判状态就等于「暂停中自动播下一集」；
   * - 总时长还不知道（durationMs <= 0）时不动，避免按 0 算成「已经到片尾」；
   * - **单曲循环不跳**：那一档的语义是「本章反复播」，跳片尾再 next() 会离开本章；
   *   本章会自然播完并被单曲循环接回来，跳过片尾在这里没有意义；
   * - **最后一集不跳**：让它自然播完（列表循环下 next() 会绕回第一集，那不是「正常结束」）。
   */
  private checkBookSkipOutro(currentMs: number, durationMs: number): void {
    if (this.currentIndex < 0 || this.currentIndex >= this.queue.length) {
      return;
    }
    const item: SongItem = this.queue[this.currentIndex];
    if (item.source !== BOOK_SOURCE) {
      return;
    }
    if (this.bookPlayingId !== item.id) {
      return;
    }
    // 暂停 / 缓冲停住时才不会真的「播到片尾」：状态不是 playing 就一律不算
    if (!LxPlayer.getInstance().isPlaying()) {
      return;
    }
    if (this.playMode === 'single') {
      return;
    }
    const outro: number = BookPlaySettings.getInstance().getSkipOutroSec();
    if (outro <= 0 || durationMs <= 0) {
      return;
    }
    const cutMs: number = durationMs - outro * 1000;
    if (cutMs <= 0 || currentMs < cutMs) {
      return;
    }
    if (this.bookOutroFiredId === item.id) {
      return;
    }
    if (this.currentIndex >= this.queue.length - 1) {
      return;
    }
    this.bookOutroFiredId = item.id;
    hilog.info(DOMAIN, TAG, 'book skip outro %{public}ds at %{public}dms/%{public}dms: %{public}s',
      outro, currentMs, durationMs, item.name);
    void this.next();
  }

  setLibrarySink(sink: LibrarySink | null): void {
    this.librarySink = sink;
  }

  /** 通知同步模块「歌单/收藏/播放队列有本地改动」（需要上行到服务端） */
  private notifyLibrary(): void {
    if (this.librarySink !== null && !this.adoptingLibrary) {
      this.librarySink.onLocalListsChanged();
    }
  }

  /**
   * 用同步模块的数据整体替换界面状态（服务端推来 list_data_overwrite 或刚完成合并时）
   *
   * 走这里而不是直接赋值，是为了：1) 抑制上行（这些数据本来就来自服务端）；
   * 2) 一并更新队列状态与版本号，让各列表页刷新。
   */
  adoptLibraryState(queue: SongItem[], favorites: SongItem[]): void {
    // 正在播的那首如果还在新队列里就保持「当前」指向它，否则清掉当前项：
    // 队列被换掉后还指着一首没在播的歌，迷你播放器显示的歌名会跟实际出声的对不上。
    let nextIndex: number = -1;
    const current: SongItem | null = this.current;
    if (current !== null) {
      for (let i = 0; i < queue.length; i++) {
        if (queue[i].id === current.id) {
          nextIndex = i;
          break;
        }
      }
    }
    this.adoptingLibrary = true;
    this.libraryLoaded = true;
    try {
      this.setQueueExtend(null);
      this.queue = queue;
      this.favorites = favorites;
      this.currentIndex = nextIndex;
      this.bumpQueueVersion();
      this.pushQueueState();
      this.publishFavorites();
    } finally {
      this.adoptingLibrary = false;
    }
    const version: number = AppStorage.get<number>(K_LIBRARY_VERSION) ?? 0;
    AppStorage.setOrCreate(K_LIBRARY_VERSION, version + 1);
  }

  private notify(text: string): void {
    const listener = this.noticeListener;
    if (listener !== null && text.length > 0) {
      listener(text);
    }
  }

  /**
   * 接上播放器、把上次退出时的播放现场恢复回来（`pages/Index` 的 aboutToAppear 里调一次）
   *
   * **不铺任何数据**：空库就是空界面 —— 队列、收藏、歌单都为空，等用户自己搜、自己导入。
   * （早期版本这里铺过一套与参考截图一致的演示歌单 / 演示队列，发布版不该再有这种东西：
   * 用户会把它当成自己库里的数据，点进去还什么都没有。）
   *
   * 关键顺序：SyncManager 在 EntryAbility.onCreate 里就会把落过盘的库镜像进来
   * （真实队列 / 收藏），Index 的 aboutToAppear 比它晚 —— 库已经镜像过就一个字都不能动，
   * 否则既冲掉真实数据，又会让下一次本地改动把空收藏当成本地改动上行、清空云端收藏。
   */
  bootstrap(): void {
    if (this.bootstrapped) {
      return;
    }
    this.bootstrapped = true;
    this.wirePlayer();

    if (this.libraryLoaded) {
      // 队列 / 收藏已经是音乐库里的真实数据，保持原样
      this.restorePlayState();
      return;
    }

    // 空库：只把「空」发布出去（界面上的爱心、队列计数要有个确定的初值）
    this.favorites = [];
    this.publishFavorites();
    this.setQueueExtend(null);
    this.queue = [];
    this.currentIndex = -1;
    this.restorePlayState();
  }

  // ------------------------------------------------------------ 播放器接线

  /**
   * 播放状态与进度的唯一来源是 AVPlayer：
   * 界面上的「正在播放」、进度条、播完自动下一首，都从这里回写，不再自己造。
   */
  private wirePlayer(): void {
    if (this.playerWired) {
      return;
    }
    this.playerWired = true;
    const player = LxPlayer.getInstance();

    const onState: LxPlayerStateListener = (status: LxPlayerStatus, message: string) => {
      this.onPlayerState(status, message);
    };
    const onTime: LxPlayerTimeListener = (currentMs: number, durationMs: number) => {
      AppStorage.setOrCreate(K_PROGRESS, Math.floor(currentMs / 1000));
      if (durationMs > 0) {
        AppStorage.setOrCreate(K_DURATION, Math.floor(durationMs / 1000));
      }
      // 缓冲段跟着往前走（缓冲事件只在数据变化时来，中间几秒要靠这里推）
      this.pushBuffered();
      // 听书「跳过片尾」：播到「总时长 - M 秒」就切下一集（最后一章不跳，让它正常结束）
      this.checkBookSkipOutro(currentMs, durationMs);
    };
    const onCompleted: LxPlayerCompletionListener = () => {
      this.onTrackCompleted();
    };
    const onBuffer: LxPlayerBufferListener = (buffering: boolean, bufferedEndMs: number) => {
      this.onPlayerBuffer(buffering, bufferedEndMs);
    };
    player.addStateListener(onState);
    player.addTimeListener(onTime);
    player.addCompletionListener(onCompleted);
    player.addBufferListener(onBuffer);

    // 系统媒体控制（锁屏 / 控制中心 / 耳机）的指令回到这里，走的还是本会话自己的那套操作
    const service = PlaybackService.getInstance();
    service.setCommandListener((command: PlaybackCommand, positionMs: number) => {
      this.onSystemCommand(command, positionMs);
    });
    // 播控中心的「收藏」与「循环模式」带参数，各自走一个监听
    service.setFavoriteListener((assetId: string) => {
      this.toggleFavoriteByAssetId(assetId);
    });
    service.setLoopModeListener((mode: string) => {
      this.applyLoopMode(mode);
    });
  }

  /**
   * 播控中心点了「收藏」：按 assetId 找到那首歌，切换收藏状态
   *
   * assetId 是推给系统时的标识（见 assetIdOf），队列里没有（队列被换过、系统还拿着
   * 旧的 assetId）就到收藏里找；两边都没有就忽略，不做无中生有的收藏。
   * 收藏本身是参与同步的数据，所以这里走 addFavorite/removeFavorite，
   * 改动会照常上行到同步服务端。
   */
  private toggleFavoriteByAssetId(assetId: string): void {
    const item: SongItem | null = this.findByAssetId(assetId);
    if (item === null) {
      return;
    }
    if (this.isFavorite(item.id)) {
      this.removeFavorite(item.id);
      return;
    }
    this.addFavorite(item);
  }

  private findByAssetId(assetId: string): SongItem | null {
    for (const item of this.queue) {
      if (assetIdOf(item) === assetId) {
        return item;
      }
    }
    for (const item of this.favorites) {
      if (assetIdOf(item) === assetId) {
        return item;
      }
    }
    return null;
  }

  /**
   * 播控中心要求切循环模式
   *
   * 系统给的可能是「目标模式」（setTargetLoopMode，文档语义就是切到它），
   * 也可能是「当前模式」——官方 FAQ 说这种情况下由应用自己决定下一个模式。
   * 两种语义都照顾到：给的模式跟当前不同就直接切，相同就当成「按了一下」往下轮一个。
   * 无论如何都要把结果回推给播控中心，那颗按钮的图标就靠这个确认。
   */
  private applyLoopMode(mode: string): void {
    if (mode !== 'list' && mode !== 'order' && mode !== 'single' && mode !== 'shuffle') {
      return;
    }
    if (mode === this.playMode) {
      this.cyclePlayMode();
      return;
    }
    this.playMode = mode;
    AppStorage.setOrCreate(K_PLAY_MODE, this.playMode);
    PlaybackService.getInstance().updateLoopMode(this.playMode);
    this.persistPlayState(true);
  }

  /** 把「当前这首歌是否收藏」推给播控中心（心形实心/空心） */
  private pushFavoriteStateToSystem(): void {
    const item: SongItem | null = this.current;
    PlaybackService.getInstance().updateFavorite(item !== null && this.isFavorite(item.id));
  }

  /** 系统音乐服务的控制指令 -> 本会话的操作 */
  private onSystemCommand(command: PlaybackCommand, positionMs: number): void {
    if (command === 'play') {
      this.systemPlay();
      return;
    }
    if (command === 'pause') {
      LxPlayer.getInstance().pause().catch((err: Error) => {
        hilog.warn(DOMAIN, TAG, 'system pause failed: %{public}s', err.message);
      });
      return;
    }
    if (command === 'next') {
      this.next();
      return;
    }
    if (command === 'prev') {
      this.prev();
      return;
    }
    if (command === 'seek') {
      this.seek(positionMs / 1000);
      return;
    }
    // stop：暂停并把长时任务收掉（锁屏的停止键 / 耳机长按）
    LxPlayer.getInstance().pause().catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'system stop failed: %{public}s', err.message);
    });
    PlaybackService.getInstance().stopPlayback();
  }

  /** 系统「播放」：暂停态直接续播（不重新解析链接），否则按当前条目重新加载 */
  private async systemPlay(): Promise<void> {
    const player = LxPlayer.getInstance();
    const status: string = AppStorage.get<string>(K_PLAYER_STATUS) ?? 'idle';
    if (status === 'loading' || status === 'playing') {
      return;
    }
    if (status === 'paused' && player.getStatus() === 'paused') {
      await player.resume();
      return;
    }
    if (this.currentIndex >= 0) {
      await this.playAt(this.currentIndex);
      return;
    }
    if (this.queue.length > 0) {
      await this.playAt(0);
    }
  }

  /**
   * 缓冲状态变化（弱网下「声音断了 → 续上」）
   *
   * 三件事：
   *   1. 透给界面：播放中一旦开始等数据，播放钮转圈，用户知道是网络在拖而不是卡死了；
   *   2. 刷新进度条上的缓冲段（缓冲到哪儿了）；
   *   3. 叫一下播放缓存：缓冲结束意味着「可以让路了」，排队等带宽的缓存下载可以开工。
   *      （反过来的方向由 AudioCache 自己判断：让路时它就不发下一块，见 canUseBandwidthForCache）
   */
  private onPlayerBuffer(buffering: boolean, _bufferedEndMs: number): void {
    AppStorage.setOrCreate(K_BUFFERING, buffering);
    this.pushBuffered();
    if (!buffering) {
      AudioCache.getInstance().resumeWaiting();
    }
  }

  /**
   * 刷新「已经能播到哪儿」（进度条上那条灰段）
   *
   * 口径与业界一致：画**播放器本地已加载**到哪儿（`LxPlayer.getBufferedEndMs()` →
   * `getLoadedTimeRanges()`），也就是 iOS 的 `loadedTimeRanges`、web 的 `buffered`、
   * ExoPlayer 的 `getBufferedPosition()` —— 各家进度条上那条浅色段都是这个。
   * 本地播放整首都在本地，直接整条画满。
   *
   * 注意**不要**拿我们自己的整首缓存下载进度来画：那是同一首歌的**另一条连接**下的副本，
   * 正在播的这一轮播放器看不到它，拿它画等于告诉用户「能播到这儿」，是假的
   * （早前版本这么画过，见 docs/PLAYBACK_BUFFER.md）。
   */
  private pushBuffered(): void {
    const player = LxPlayer.getInstance();
    const durationMs: number = player.getDurationMs();
    let bufferedMs: number = this.currentLocalPath.length > 0
      ? durationMs
      : player.getBufferedEndMs();
    if (durationMs > 0 && bufferedMs > durationMs) {
      bufferedMs = durationMs;
    }
    AppStorage.setOrCreate(K_BUFFERED_SECONDS, Math.floor(bufferedMs / 1000));
    this.logBufferBar(durationMs, bufferedMs);
  }

  /**
   * 每 5 秒记一条「灰段是按什么画出来的」
   *
   * 缓冲条这事来回猜了好几轮，索性把输入全打出来：总时长、写进 AppStorage 的值、
   * 播放进度、播放器报的缓冲终点、我们整首缓存下到百分之几、是不是在放本地文件。
   * 出问题时 `hdc shell hilog | grep "buffer bar"` 一眼就能看出是哪一路没动。
   */
  private logBufferBar(durationMs: number, bufferedMs: number): void {
    const now: number = Date.now();
    if (now - this.bufferLogAt < BUFFER_LOG_INTERVAL_MS) {
      return;
    }
    this.bufferLogAt = now;
    const player = LxPlayer.getInstance();
    const fraction: number = this.currentCacheKey.length === 0 ? 0
      : AudioCache.getInstance().cachedFraction(this.currentCacheKey, this.currentCacheQuality);
    hilog.info(DOMAIN, TAG,
      'buffer bar: buffered %{public}ds / total %{public}ds (progress %{public}ds, player end %{public}ds, cache %{public}d%%, local %{public}s)',
      Math.floor(bufferedMs / 1000), Math.floor(durationMs / 1000),
      Math.floor(player.getCurrentMs() / 1000), Math.floor(player.getBufferedEndMs() / 1000),
      Math.round(fraction * 100), this.currentLocalPath.length > 0 ? 'yes' : 'no');
  }

  private onPlayerState(status: LxPlayerStatus, message: string): void {
    if (status === 'playing') {
      if (this.playbackRouteToken !== this.playToken && this.resolvedSourceId.length > 0 &&
        !this.currentUrlFromCache && this.currentLocalPath.length === 0 && this.current !== null) {
        this.playbackRouteToken = this.playToken;
        SourceRouter.getInstance().markPlaybackSuccess(this.resolvedSourceId, this.current.source);
        DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.confirmed', { 'requestId': String(this.playToken), 'sourceId': this.resolvedSourceId, 'platform': this.current.source, 'songId': this.current.id, 'quality': this.currentCacheQuality });
      }
      this.setStatus('playing', '正在播放');
      // 这一集真的开始出声了：给「跳过片尾」挂上武装标记（切章期间它一直是空的，
      // 那份旧进度就不会被算到新一集头上，见 checkBookSkipOutro）
      this.bookPlayingId = this.currentIndex >= 0 && this.currentIndex < this.queue.length
        ? this.queue[this.currentIndex].id : '';
      // 切音质后接着放：先判暂停态（它要读 resumeIndex，applyResumeSeek 会把它清掉），
      // 再跳到原来的位置
      this.applyResumePaused();
      // 这一次出声是不是「接着上次的进度放」：要在 applyResumeSeek 把它清掉之前判
      const resuming: boolean = this.resumePosition > 0 && this.resumeIndex === this.currentIndex;
      // 重启恢复后第一次出声：跳到退出时的位置接着放
      this.applyResumeSeek();
      // 听书「跳过片头」：只在真正开始播一集时跳（续播已经跳走的位置不能被片头冲掉）
      if (!resuming) {
        this.applyBookSkipIntro();
      }
      return;
    }
    if (status === 'paused') {
      this.setStatus('paused', '已暂停');
      // 主动暂停往往就是「要离开了」：把现场连同当前进度一起落盘
      this.persistPlayState(true);
      return;
    }
    if (status === 'loading') {
      this.setStatus('loading', message);
      return;
    }
    if (status === 'error') {
      if (this.playbackFailureToken !== this.playToken && this.resolvedSourceId.length > 0 &&
        !this.currentUrlFromCache && this.currentLocalPath.length === 0 && this.current !== null) {
        this.playbackFailureToken = this.playToken;
        SourceRouter.getInstance().markPlaybackFailure(this.resolvedSourceId, this.current.source, message);
        DiagnosticLog.getInstance().event('warn', 'PlaySession', 'play.failed', { 'requestId': String(this.playToken), 'sourceId': this.resolvedSourceId, 'platform': this.current.source, 'songId': this.current.id, 'quality': this.currentCacheQuality, 'message': message });
      }
      this.setStatus('error', message);
      // 缓存出了问题才重试一次（源本身有问题时来回重试没有意义）：
      //   - 本地缓存文件放不出来（截断 / 内容不对）：删掉它，改成联网播；
      //   - 缓存的播放地址过期了：丢掉这条地址，重新解析。
      //
      // 提示条要等重试也失败之后才弹：这两种错误都是**缓存自己的问题**，丢掉重来一次
      // 基本都能出声。以前是先提示再重试，于是「啪一下提示播放失败，紧接着音乐响了」——
      // 用户只看见失败，还会以为是自己点错了。
      if (!this.urlRetried) {
        if (this.currentLocalPath.length > 0) {
          this.urlRetried = true;
          hilog.warn(DOMAIN, TAG, 'cached file failed, drop it: %{public}s', message);
          AudioCache.getInstance().dropPath(this.currentLocalPath);
          this.currentLocalPath = '';
          void this.playAt(this.currentIndex);
          return;
        }
        if (this.currentUrlFromCache && this.currentCacheKey.length > 0) {
          this.urlRetried = true;
          MediaCache.getInstance().dropMusicUrl(this.currentCacheKey, this.currentCacheQuality);
          hilog.warn(DOMAIN, TAG, 'cached url failed, refresh: %{public}s', message);
          void this.playAt(this.currentIndex);
          return;
        }
      }
      if (this.retryAfterPlayFailure(message)) {
        return;
      }
      const friendly: string = friendlyPlayError(message);
      this.setStatus('error', friendly);
      this.notify(friendly);
      return;
    }
    // idle / stopped 由会话自己管（切歌、清空队列），这里不覆盖
  }

  /**
   * 播放失败（最终没放出声音）→ 判定这个源在这个平台不行，记账并换源重来
   *
   * 判据刻意放得很宽：**不看错误类型，只看结果**。用户的原话是「不管什么原因，只要没放出来
   * 就说明这个源有问题，该往下换源」—— 404 / IO 是明面上的，但有些源是「给了地址、拉流
   * 拉到一半断」或「返回 500」，报错措辞各不相同；以前只认 404，于是那些情况就卡在原地不动了。
   *
   * 做法：
   *   1. 把失败记到**给这条链的源**头上（`SourceRouter.markFailure` 按平台降级 +
   *      `PlatformHealth` 冷却），这样「每个平台绑定一个源」的排序会自动修正 ——
   *      同一个源在 A 平台能用、在 D 平台不能用，就是靠这张按平台的表记住的；
   *   2. 丢掉地址缓存（不丢的话重放还是同一条废链）；
   *   3. 解析时把这些源排掉（`skipSources`），换下一个源重新取流；
   *   4. 同一首最多 3 次 —— 3 个源都放不出就该报错了，别无限重试。
   *
   * @returns true = 已经安排重试，调用方不要再弹错误提示
   */
  private retryAfterPlayFailure(message: string): boolean {
    if (this.currentIndex < 0 || this.currentIndex >= this.queue.length) {
      hilog.warn(DOMAIN, TAG, 'play failure: no retry left (%{public}d): %{public}s',
        this.failRetry, message);
      return false;
    }
    const item: SongItem = this.queue[this.currentIndex];
    DiagnosticLog.getInstance().event('warn', 'PlaySession', 'retry.evaluate', { 'requestId': String(this.playToken), 'songId': item.id, 'platform': item.source, 'sourceId': this.resolvedSourceId, 'quality': item.quality, 'message': message, 'sourceRetries': String(this.failRetry), 'qualityRetries': String(this.qualityFailRetry), 'skipSources': JSON.stringify(this.skipSourceIds) });

    /**
     * 第一步：**先降一档**，再考虑换源。
     *
     * 真机反馈（2026-11-19）里有这么一类失败：链接拿到了、但播放器解不了这个容器 ——
     * `Unsupported Format: CONTAINER_ERR …`。同一个源后端转码出来的格式往往一致，
     * 换个源很可能还是同一种格式；而「降一档」大概率换成另一种容器，才是有效的下一步。
     * 用户的自行诊断也是这句：「不会自动降音质，所以无法播放」「这个回退没成功」。
     *
     * 降档不受「自动切换音源」开关影响：单源用户同样需要这条路。
     */
    const used: string = item.quality.length > 0 ? item.quality : this.currentCacheQuality;
    const lower: string = used.length > 0
      ? lowerQuality(item.musicInfoJson, item.source, used) : '';
    if (lower.length > 0 && lower !== used && this.qualityFailRetry < 7) {
      // 音质协商可能再次返回高档，独立限七次（八档阶梯），避免循环。
      this.qualityFailRetry += 1;
      this.urlRetried = true;
      if (this.currentCacheKey.length > 0) {
        MediaCache.getInstance().dropMusicUrl(this.currentCacheKey, this.currentCacheQuality);
        this.currentUrlFromCache = false;
      }
      // 这一次播放按降下来的档走（playAt 开头会把它读走并清空）
      DiagnosticLog.getInstance().event('info', 'PlaySession', 'retry.quality', { 'requestId': String(this.playToken), 'from': used, 'to': lower, 'attempt': String(this.qualityFailRetry) });
      this.playQualityOverride = lower;
      item.quality = lower;
      hilog.warn(DOMAIN, TAG, 'play failed (%{public}s) at %{public}s, drop to %{public}s (#%{public}d)',
        isDeadUrlError(message) ? 'dead url' : 'format/other', used, lower, this.failRetry);
      StartupTiming.getInstance().note(`失败降档${used}->${lower}`);
      this.notify(`「${item.name}」这个档位放不出来，已降到 ${qualityLabel(lower)} 重试`);
      void this.playAt(this.currentIndex);
      return true;
    }

    // 已经是最低档（或没有可降的档）：换源才有意义 —— 单源用户到这一步只能报错
    if (!PlaySettings.getInstance().isAutoSourceSwitch() || this.failRetry >= 3) {
      return false;
    }
    const bad: string = this.resolvedSourceId.length > 0
      ? this.resolvedSourceId : SourceEngine.getInstance().getLoadedSourceId();
    this.failRetry += 1;
    this.urlRetried = true;
    if (bad.length > 0) {
      if (this.skipSourcePlatform !== item.source) {
        this.skipSourceIds = [];
        this.skipSourcePlatform = item.source;
      }
      if (!this.skipSourceIds.includes(bad)) {
        this.skipSourceIds.push(bad);
      }
      const reason: string = isDeadUrlError(message) ? '播放地址失效' : '播放失败（未出声）';
      // onPlayerState 已按本轮实际返回地址的音源记录播放失败，避免重复计数。
      PlatformHealth.getInstance().markFailure(bad, item.source, reason);
    }
    // 地址缓存必须丢掉：playAt 会先查它，留着就又拿到同一条废链
    if (this.currentCacheKey.length > 0) {
      MediaCache.getInstance().dropMusicUrl(this.currentCacheKey, this.currentCacheQuality);
      this.currentUrlFromCache = false;
    }
    hilog.warn(DOMAIN, TAG, 'play failed on %{public}s from %{public}s (%{public}s), retry #%{public}d',
      item.source, bad.length > 0 ? bad : '(unknown)',
      isDeadUrlError(message) ? 'dead url' : 'no sound', this.failRetry);
    StartupTiming.getInstance().note(`播放失败换源#${this.failRetry}`);
    this.notify('这个音源放不出来，正在自动换源…');
    void this.playAt(this.currentIndex);
    return true;
  }

  // ------------------------------------------------------------ 状态同步

  /**
   * 写「本次实际生效的音质档」
   *
   * 与 `K_CURRENT_QUALITY` 的区别见 Quality.ets 里 `K_ACTUAL_QUALITY` 的说明：
   * 那个是「这一次要按哪一档去要地址」（解析前就写、可能被换源 / 降档改写），
   * 这个是「地址真的拿到了、真的要放出声」的那一档。只在落定时刻调用，
   * 界面据此显示实际档位，避免「设置母带、其实在放 FLAC」。
   */
  private setActualQuality(quality: string): void {
    AppStorage.setOrCreate(K_ACTUAL_QUALITY, quality);
  }

  private pushQueueState(): void {
    AppStorage.setOrCreate(K_QUEUE_COUNT, this.queue.length);
    AppStorage.setOrCreate(K_PLAY_MODE, this.playMode);
    if (this.currentIndex >= 0 && this.currentIndex < this.queue.length) {
      const item: SongItem = this.queue[this.currentIndex];
      AppStorage.setOrCreate(K_CURRENT_ID, item.id);
      AppStorage.setOrCreate(K_CURRENT_NAME, item.name);
      AppStorage.setOrCreate(K_CURRENT_SINGER, item.singer);
      AppStorage.setOrCreate(K_CURRENT_SOURCE, item.source);
      AppStorage.setOrCreate(K_CURRENT_COVER, item.coverUrl);
      AppStorage.setOrCreate(K_CURRENT_ART, item.art);
      AppStorage.setOrCreate(K_CURRENT_QUALITY, item.quality);
      // 播放页第二、三行：出处 / 专辑 / 专辑 id（都在 musicInfoJson 里，一次解析取齐）
      const playerMeta: SongPlayerMeta = songPlayerMetaOf(item.musicInfoJson);
      AppStorage.setOrCreate(K_CURRENT_CREDIT, playerMeta.credit);
      AppStorage.setOrCreate(K_CURRENT_ALBUM, playerMeta.album);
      AppStorage.setOrCreate(K_CURRENT_ALBUM_ID, playerMeta.albumId);
      // 第一行的「歌名 (别名)」：别名只有列表与播放页共用这一处拼法
      AppStorage.setOrCreate(K_CURRENT_TITLE, songTitleText(item.name, item.musicInfoJson, true));
      AppStorage.setOrCreate(K_DURATION, parseDuration(item.interval));
      this.syncMediaInfo(item);
    } else {
      AppStorage.setOrCreate(K_CURRENT_ID, '');
      AppStorage.setOrCreate(K_CURRENT_NAME, '');
      AppStorage.setOrCreate(K_CURRENT_SINGER, '');
      AppStorage.setOrCreate(K_CURRENT_SOURCE, '');
      AppStorage.setOrCreate(K_CURRENT_COVER, '');
      AppStorage.setOrCreate(K_CURRENT_ART, false);
      AppStorage.setOrCreate(K_CURRENT_QUALITY, '128k');
      AppStorage.setOrCreate(K_CURRENT_CREDIT, '');
      AppStorage.setOrCreate(K_CURRENT_ALBUM, '');
      AppStorage.setOrCreate(K_CURRENT_ALBUM_ID, '');
      AppStorage.setOrCreate(K_CURRENT_TITLE, '');
      // 没有在播的歌了：实际档位一并清空，别让界面停在上一次播放的档位上
      this.setActualQuality('');
      AppStorage.setOrCreate(K_DURATION, 0);
      AppStorage.setOrCreate(K_PROGRESS, 0);
    }
    // 队列 / 当前曲目 / 播放模式都变了，顺手把播放现场落盘（内部有节流）
    this.persistPlayState();
  }

  /**
   * 把当前歌曲推给系统媒体卡（锁屏 / 控制中心 / 车机）
   *
   * assetId 必须唯一标识一首歌：系统靠它判断是「换歌」还是「同一首更新信息」。
   * 上一首 / 下一首按队列给（列表循环，所以首尾相接），系统的媒体卡据此
   * 决定上一首/下一首按钮是否可用。
   * 封面是异步解析的，解析出来后 pushQueueState/loadCover 会再调一次这里。
   */
  private syncMediaInfo(item: SongItem): void {
    const count: number = this.queue.length;
    const index: number = this.currentIndex;
    let previousAssetId: string = '';
    let nextAssetId: string = '';
    if (count > 1 && index >= 0 && index < count) {
      previousAssetId = assetIdOf(this.queue[index === 0 ? count - 1 : index - 1]);
      nextAssetId = assetIdOf(this.queue[index === count - 1 ? 0 : index + 1]);
      // 顺序播放的两个头尾没有「上一首 / 下一首」，别让播控中心那两颗按钮亮着
      if (this.playMode === 'order') {
        if (index === 0) {
          previousAssetId = '';
        }
        if (index === count - 1) {
          nextAssetId = '';
        }
      }
    }
    const info: PlaybackMediaInfo = {
      assetId: assetIdOf(item),
      title: item.name,
      artist: item.singer,
      album: '',
      durationMs: parseDuration(item.interval) * 1000,
      coverUrl: item.coverUrl,
      previousAssetId: previousAssetId,
      nextAssetId: nextAssetId,
      isFavorite: this.isFavorite(item.id),
    };
    PlaybackService.getInstance().updateMedia(info);
  }

  private setStatus(status: string, text: string = ''): void {
    AppStorage.setOrCreate(K_PLAYER_STATUS, status);
    AppStorage.setOrCreate(K_STATUS_TEXT, text);
  }

  // ------------------------------------------------------------ 解析真实播放条目

  /** 从当前音源声明的平台里挑一个「既能搜、又能取播放链接」的 */
  private pickSearchPlatform(): string {
    const map: Record<string, SupportedSource> = SourceEngine.getInstance().getSupportedSources();
    for (const key of Object.keys(map)) {
      const source: SupportedSource = map[key];
      if (isSearchSupported(key) && source.actions.includes('musicUrl')) {
        return key;
      }
    }
    return '';
  }

  private bestMatch(results: LxMusicInfo[], item: SongItem): LxMusicInfo {
    const target: string = normalizeName(item.name);
    for (const info of results) {
      if (normalizeName(info.name) === target) {
        return info;
      }
    }
    for (const info of results) {
      const name: string = normalizeName(info.name);
      if (name.includes(target) || target.includes(name)) {
        return info;
      }
    }
    return results[0];
  }

  /** 给没有 musicInfo 的条目（音源脚本不支持的平台）搜一个真实 musicInfo */
  private async resolveItem(item: SongItem): Promise<SongItem> {
    const key: string = `${item.name}\u0001${item.singer}`;
    const cached: SongItem | undefined = this.resolveCache.get(key);
    if (cached !== undefined) {
      return cached;
    }
    const engine = SourceEngine.getInstance();
    const platform: string = this.pickSearchPlatform();
    if (platform.length === 0) {
      throw new Error('当前音源没有可搜索的平台，无法为这首歌找资源');
    }
    const keyword: string = item.singer.length > 0 ? `${item.name} ${item.singer}` : item.name;
    const results: LxMusicInfo[] = await searchMusic(keyword, platform, 1, 15);
    if (results.length === 0) {
      throw new Error(`没有搜到「${item.name}」的可播放资源`);
    }
    const info: LxMusicInfo = this.bestMatch(results, item);
    const resolved: SongItem = songFromSearch(info, item.quality);
    // 展示层字段沿用原条目，避免列表里的封面/歌名跳来跳去
    resolved.id = item.id;
    resolved.name = item.name.length > 0 ? item.name : resolved.name;
    resolved.singer = item.singer.length > 0 ? item.singer : resolved.singer;
    if (resolved.coverUrl.length === 0) {
      resolved.art = item.art;
    }
    if (engine.isInited()) {
      resolved.quality = pickQuality(resolved.musicInfoJson, resolved.source, resolved.quality);
    }
    this.resolveCache.set(key, resolved);
    return resolved;
  }

  /** 条目要么带上源支持的 musicInfo，要么能被搜出来；两者都没有就抛错 */
  private async ensurePlayable(item: SongItem): Promise<SongItem> {
    const map: Record<string, SupportedSource> = SourceEngine.getInstance().getSupportedSources();
    if (item.musicInfoJson.length > 0) {
      const source: SupportedSource | undefined = map[item.source];
      if (source !== undefined && source.actions.includes('musicUrl')) {
        return item;
      }
    }
    return await this.resolveItem(item);
  }

  // 音质协商见 core/music/Quality.ets：播放与下载共用同一套规则（pickQuality /
  // fallbackQuality），这里不再重复实现，免得两边挑出的档不一致。

  /**
   * 解析播放地址（多音源时按路由表逐个试）
   *
   * 实现在 `core/source/SourceFailover.ets` —— **播放与下载共用那一份**：
   * 取流能力同源，能放的源当然也能下，没必要两套逻辑各写一遍（写两遍迟早不一致）。
   * 这里只把播放特有的东西挂上去：切歌取消（playToken）与状态行。
   *
   * `wantQuality` 是**用户想要的那一档**（开了拓展音质时就是设置里选的 Hi-Res / 母带等）：
   * 当前加载的源给不了这一档时，解析器会优先换到「声明了这一档」的源上去试 ——
   * 否则「换了个源」就只是换了个能放 320K 的源，母带永远不会被请求。
   */
  private async resolveWithSourceFailover(item: SongItem, quality: string, token: number, qualityCeiling: string = ''): Promise<FailoverOutcome> {
    const diagnosticStart: number = Date.now();
    const diagnosticId: string = DiagnosticLog.getInstance().newId('resolve');
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'url.resolve.begin', { 'opId': diagnosticId, 'requestId': String(token) });
    try {
    const settings = PlaySettings.getInstance();
    const wantQuality: string = settings.isExtendQuality() ? settings.getExtendQualityType() : '';
    const outcome: FailoverOutcome = await resolveUrlWithSourceFailover(
      item.musicInfoJson, item.source, quality, {
        isPlayback: true,
        isCancelled: (): boolean => this.playToken !== token,
        // 上一次给的地址放不出来（任何原因）：这次解析把这些源都排除掉，换个人给链
        // QQ 取流失败不代表同一音源的网易接口也失败。
        skipSources: item.source === this.skipSourcePlatform ? this.skipSourceIds : [],
        onSwitch: (sourceId: string, name: string): void => {
          this.setStatus('loading', name.length > 0 ? `正在切换到音源「${name}」…` : '正在切换音源…');
        },
        onAttemptFailed: (sourceId: string, index: number, message: string): void => {
          StartupTiming.getInstance().note(`源${index + 1}失败`);
        },
      }, wantQuality, diagnosticId, qualityCeiling);
    return outcome;
    } finally {
      DiagnosticLog.getInstance().event('info', 'PlaySession', 'url.resolve.end', { 'opId': diagnosticId, 'requestId': String(token), 'elapsedMs': String(Date.now() - diagnosticStart), 'cancelled': String(this.playToken !== token) });
    }
  }

  /**
   * 平台源取不到播放地址时的换源兜底（**只换一次，不递归**）
   *
   * 背景：有一批歌在某个平台就是取不到流（QQ 音乐最典型 —— 取流接口要么要会员票据、
   * 要么直接回空），用户看到的就是一句「播放失败」。而这些歌在别的平台上往往能正常播，
   * 于是这里在「取地址最终失败」之后，去备选平台找**同一首歌**顶上。
   *
   * 三道保险，任何一道不满足就放弃（宁可报错，也不能放错歌）：
   *   1. 只对**平台源**生效：`item.source` 必须是 SEARCH_PLATFORMS 里的平台 id。
   *      本地音乐（LOCAL_SOURCE）、WebDAV、听书（BOOK_SOURCE）各自有自己的解析链路，
   *      而且 BOOK_SOURCE 的 musicInfoJson 装的是书籍载荷，拿去搜歌只会搜出别的歌；
   *   2. 备选平台必须「当前音源声明了 musicUrl」且「有内置搜索」（见 isSearchSupported）——
   *      否则搜到了也解析不出来；
   *   3. 严格匹配：规范化后歌名与歌手都要与原条目**完全相等**（见 strictlySameSong）。
   *
   * 换源成功才改条目（source / musicInfoJson / quality + 时长封面），失败不动它 ——
   * 半途改掉身份再抛错，队列里就会留着一首「来源已经变了但没播成」的歌。
   *
   * @param quality 当前已经降过档的音质（新平台未必支持，这里会重新协商）
   * @param token   本次播放的号：中途用户切了歌就直接放弃，别把新歌顶掉
   * @returns 换源后的地址 / 音质 / 缓存键；换不成返回 null
   */
  private async switchSourceAndResolve(item: SongItem, quality: string,
    token: number, failReason: string, qualityCeiling: string = ''): Promise<AltPlayback | null> {
    if (!SEARCH_PLATFORMS.includes(item.source)) {
      return null;
    }
    const engine = SourceEngine.getInstance();
    const map: Record<string, SupportedSource> = engine.getSupportedSources();
    const failedLabel: string = labelOf(item.source);
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'platform.fallback.start', { 'requestId': String(token), 'platform': item.source, 'songId': item.id, 'reason': failReason, 'quality': quality, 'ceiling': qualityCeiling });
    for (const platform of FALLBACK_PLATFORM_ORDER) {
      if (this.playToken !== token) { return null; }
      if (platform === item.source) {
        continue;
      }
      // 没声明 musicUrl（或根本没声明这个平台）就跳过去：搜到了也取不到流
      const supported: SupportedSource | undefined = map[platform];
      const currentSupports: boolean = supported !== undefined && supported.actions.includes('musicUrl');
      const anotherSupports: boolean = PlaySettings.getInstance().isAutoSourceSwitch() && engine.listSources().some((source: SourceInfo): boolean => SourceRouter.getInstance().platformsOf(source.id).includes(platform));
      if (!currentSupports && !anotherSupports) {
        DiagnosticLog.getInstance().event('info', 'PlaySession', 'platform.fallback.skip', { 'requestId': String(token), 'platform': platform, 'reason': 'unsupported' });
        continue;
      }
      if (!isSearchSupported(platform)) {
        continue;
      }
      const keyword: string = item.singer.length > 0 ? `${item.name} ${item.singer}` : item.name;
      let results: LxMusicInfo[] = [];
      try {
        DiagnosticLog.getInstance().event('info', 'PlaySession', 'platform.search.start', { 'requestId': String(token), 'platform': platform, 'keyword': keyword });
        results = await searchMusic(keyword, platform, 1, 15);
      } catch (e) {
        DiagnosticLog.getInstance().event('warn', 'PlaySession', 'platform.search.error', { 'requestId': String(token), 'platform': platform, 'message': (e as Error).message, 'stack': (e as Error).stack ?? '' });
        // 这个平台搜不通（接口报错 / 网络）：换下一个，别让换源本身变成新的失败点
        hilog.warn(DOMAIN, TAG, 'switch source search %{public}s failed: %{public}s',
          platform, (e as Error).message);
        continue;
      }
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return null;
      }
      const matched: LxMusicInfo | null = strictMatch(results, item);
      DiagnosticLog.getInstance().event('info', 'PlaySession', 'platform.search.result', { 'requestId': String(token), 'platform': platform, 'count': String(results.length), 'matched': matched === null ? '' : JSON.stringify(matched) });
      if (matched === null) {
        hilog.info(DOMAIN, TAG, 'switch source %{public}s: no strict match for %{public}s',
          platform, item.name);
        continue;
      }
      // 换源后的那条「候选条目」：先不写回 item，等地址真取到了再写，
      // 免得新平台也解析不了时把原条目的身份改坏
      const candidate: SongItem = songFromSearch(matched, quality);
      const nextQuality: string = pickQuality(candidate.musicInfoJson, platform, quality, qualityCeiling);
      candidate.quality = nextQuality;
      let nextUrl: string = '';
      try {
        // 换到另一个平台之后，这一平台上同样有「哪个源能取到流」的问题：
        // 走同一套多源切换（见 resolveWithSourceFailover），别在换平台时退回单源
        const swapped: FailoverOutcome = await this.resolveWithSourceFailover(candidate, nextQuality, token, qualityCeiling);
        nextUrl = swapped.url;
        candidate.quality = swapped.quality;
      } catch (e) {
        DiagnosticLog.getInstance().event('warn', 'PlaySession', 'platform.resolve.error', { 'requestId': String(token), 'platform': platform, 'message': (e as Error).message, 'stack': (e as Error).stack ?? '' });
        hilog.warn(DOMAIN, TAG, 'switch source %{public}s resolve failed: %{public}s',
          platform, (e as Error).message);
        continue;
      }
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return null;
      }
      if (nextUrl.length === 0) {
        continue;
      }
      const from: string = item.source;
      // 身份字段原地写回：队列 / 推荐 / 收藏里是同一个对象（与 applyResolved 同一做法）
      this.applyResolved(item, candidate);
      DiagnosticLog.getInstance().event('info', 'PlaySession', 'platform.fallback.resolved', { 'requestId': String(token), 'from': from, 'to': platform, 'quality': candidate.quality, 'url': nextUrl });
      // 注意写回的是 candidate.quality —— resolveWithSourceFailover 已经按**新源**
      // 重新协商过并写回真正用的那一档（见它返回的 FailoverOutcome.quality）。
      // 以前这里用的是换源**之前**算出来的 nextQuality：源声明了母带却只给得出 FLAC 时，
      // 条目和界面就会一直显示母带（11-20 报告里「界面与实际不符」的根因之一）。
      item.quality = candidate.quality;
      hilog.info(DOMAIN, TAG, 'switch source %{public}s -> %{public}s: %{public}s / %{public}s',
        from, platform, item.name, item.singer);
      StartupTiming.getInstance().note(`换源${from}->${platform}`);
      // 只换一次：这条提示同时告诉用户「为什么歌名下面那个平台变了」
      // 「冷却」那一档的短语本身就带「不可用」，套下面那句会念成「（该平台暂时不可用）不可用」，
      // 所以这一档换一种语序：「QQ 音乐源不可用（该平台暂时不可用），已自动换源播放」；
      // 其余两档（要人机验证 / 要卡密）的文案与改动前逐字一致。
      const reasonText: string = switchReasonText(failReason);
      const tip: string = reasonText.includes('不可用')
        ? `${failedLabel}源不可用${reasonText}，已自动换源播放`
        : `${failedLabel}源${reasonText}不可用，已自动换源播放`;
      this.notify(tip);
      const result: AltPlayback = {
        url: nextUrl,
        // 同上：交给调用方的是**实际生效**的那一档，不是换源前协商出来的目标档
        quality: candidate.quality,
        cacheKey: mediaKeyOf(item.musicInfoJson),
      };
      return result;
    }
    return null;
  }

  // ------------------------------------------------------------ 播放控制

  get current(): SongItem | null {
    if (this.currentIndex < 0 || this.currentIndex >= this.queue.length) {
      return null;
    }
    return this.queue[this.currentIndex];
  }

  /** 用一批歌曲替换播放队列并从 startIndex 开始播 */
  async setQueueAndPlay(items: SongItem[], startIndex: number): Promise<void> {
    // 换队列：补歌加载器作废，避免把上一个队列的歌追加到新队列尾巴上
    this.setQueueExtend(null);
    this.queue = items.slice();
    this.currentIndex = -1;
    this.bumpQueueVersion();
    this.pushQueueState();
    // 播放队列即洛雪的「试听列表」，换队列要同步出去
    this.notifyLibrary();
    await this.playAt(startIndex);
  }

  /**
   * 切换当前这首歌的音质（播放页那颗音质钮点出来的面板）
   *
   * 音质在这套实现里是**一份全局设置**（设置 - 播放设置 - 播放音质）：协商从它开始
   * 往下退（见 Quality.pickQuality），下载链路读的也是同一份。所以这里「切档」= 改设置 +
   * 用新档把这个位置重新解析一遍，而不是给这一首挂一个临时的档 —— 后者下一首就会跳回
   * 原来的档，用户会觉得「切了没用」。
   *
   * 位置尽量不动：记下当前进度与暂停态，新音频第一次出声时会跳回原位置并恢复暂停态
   * （与「重启后接着放」共用同一套机制，见 applyResumeSeek / applyResumePaused）。
   * 切档必然要重新取一次播放地址，中间会有一次重新缓冲，这一点避免不了。
   *
   * @returns 是否处理了这次切换（false = 当前没有正在播的歌）
   */
  async switchQuality(quality: string): Promise<boolean> {
    const index: number = this.currentIndex;
    if (index < 0 || index >= this.queue.length) {
      return false;
    }
    const settings = PlaySettings.getInstance();
    if (isExtendedQuality(quality)) {
      // 拓展档只有开着「拓展音质」时才会被协商到（见 PlaySettings.qualityCandidates）
      settings.setExtendQuality(true);
      settings.setExtendQualityType(quality);
    } else {
      settings.setQuality(quality);
    }
    const item: SongItem = this.queue[index];
    if (item.quality === quality) {
      // 已经在放这一档：设置记下来就够了，不必把正在响的音频打断重来
      return true;
    }
    this.resumePosition = AppStorage.get<number>(K_PROGRESS) ?? 0;
    this.resumeIndex = index;
    this.resumePaused = (AppStorage.get<string>(K_PLAYER_STATUS) ?? 'idle') === 'paused';
    // 这一次就用用户点的那一档（设置照改，见 playQualityOverride 的说明）
    this.playQualityOverride = quality;
    await this.playAt(index);
    return true;
  }

  /**
   * 播放一首本地音乐（导入到沙箱的音频文件）
   *
   * 与在线歌的区别：没有音源解析、没有音质协商、没有播放缓存与整首下载 —— 文件本来就在本地，
   * 这些环节一律跳过。文件找不到时（用户清过应用数据、或手动删掉了副本）要明确说出来，
   * 不能静默失败或者卡在 loading。
   */
  private async playLocalItem(item: SongItem, index: number, token: number): Promise<void> {
    const music = LocalMusic.getInstance();
    const key: string = music.keyOfId(item.id);
    const path: string = key.length > 0 ? music.pathOf(key) : '';
    if (path.length === 0) {
      const message: string = `「${item.name}」的文件已经不在了，请重新导入本地音乐`;
      this.setStatus('error', message);
      this.notify(message);
      return;
    }
    /**
     * 引用式条目给的是设备里的原文件 URI：冷启动后要先激活持久化授权才能读
     * （见 core/local/LocalAccess.ets）。这里按需 ensure 一次，已激活时只是一次内存查表。
     * 失败基本只有一种原因：用户在文件管理里把原文件删了 / 改名 / 移动了。
     */
    if (!(await LocalAccess.ensure(path))) {
      const message: string = `「${item.name}」的原文件已经被移动或删除，请重新导入这首`;
      hilog.warn(DOMAIN, TAG, 'local uri inaccessible: %{public}s', item.name);
      this.setStatus('error', message);
      this.notify(message);
      return;
    }
    if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
      return;
    }
    // 这几个现场变量是给「在线歌失败要重来」用的，本地歌一律清空
    this.currentCacheKey = '';
    this.currentCacheQuality = '';
    this.currentUrlFromCache = false;
    this.currentLocalPath = path;
    this.setStatus('loading', '正在读取本地文件…');
    // 封面与歌词：本地歌的封面在导入时就从内嵌标签里取好了（在 item.coverUrl 里），
    // 歌词没有平台来源，两个调用都会自己早退
    this.loadCover(item);
    this.loadLyric(item);
    this.pushQueueState();
    try {
      await LxPlayer.getInstance().playLocal(path);
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return;
      }
      // 本地歌没有音质档可协商：实际生效的就是这个文件本身（local 标记由条目带着）
      this.setActualQuality(item.quality);
      // 队列里下一首可能是在线歌，预取照旧（本地歌自己会早退）
      void this.prefetchNext(token, index);
    } catch (e) {
      const message: string = `「${item.name}」播放失败：${(e as Error).message}`;
      hilog.error(DOMAIN, TAG, 'play local failed: %{public}s', (e as Error).message);
      this.setStatus('error', message);
      this.notify(message);
    }
  }

  /**
   * 播放一首云端音乐（自己 WebDAV 服务器上的音频）
   *
   * 与本地歌的区别：音频不在本机，要带上 Authorization 头去流播（见
   * LxPlayer.playUrlWithHeaders）；与在线歌的区别：不问音源、不做音质协商
   * （服务器上是什么码率就是什么码率）。
   *
   * 边听边下照旧交给 AudioCache（键就是条目 id，即 `webdav_<key>`），所以听过一遍的歌
   * 下次直接读本地文件，预取下一首也一样 —— 与在线歌共用同一条缓存链路，
   * 只是下载请求要自己带头（见 AudioCache 里 DownloadTask.headers）。
   */
  private async playWebDavItem(item: SongItem, index: number, token: number): Promise<void> {
    const lib = WebDavLibrary.getInstance();
    const key: string = lib.keyOfId(item.id);
    const url: string = key.length > 0 ? lib.urlOf(key) : '';
    if (url.length === 0) {
      const message: string = `「${item.name}」已经不在云端曲库里了，请到「我的 - 云端音乐」重新添加`;
      this.setStatus('error', message);
      this.notify(message);
      return;
    }
    const config = WebDavSettings.getInstance().config();
    if (config.url.length === 0) {
      const message: string = '请先在「设置 - WebDAV 云端音乐」里填好服务器地址';
      this.setStatus('error', message);
      this.notify(message);
      return;
    }
    const headers: Record<string, string> = WebDavClient.getInstance().authHeaders(config);
    // 条目 id 就是 mediaKeyOf(musicInfoJson)（都是 `webdav_<key>`），下载索引按它找文件
    const cacheKey: string = item.id;
    this.currentCacheKey = cacheKey;
    this.currentCacheQuality = WEBDAV_QUALITY;
    this.currentUrlFromCache = false;
    this.currentLocalPath = '';
    // 封面与歌词都不挡住出声（与在线歌一致）：封面在加入曲库/匹配时就取好了，
    // 歌词先看同目录的 .lrc，其次平台匹配
    this.loadCover(item);
    this.loadLyric(item);
    this.pushQueueState();

    const audioCache = AudioCache.getInstance();
    // 1) 已经缓存到本机：直接读本地文件，不联网
    const local: string = audioCache.localPath(cacheKey, WEBDAV_QUALITY);
    if (local.length > 0) {
      audioCache.setPlayingPath(local);
      this.currentLocalPath = local;
      this.setStatus('loading', '正在读取缓存…');
      try {
        await LxPlayer.getInstance().playLocal(local);
        if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
          return;
        }
        // 云端文件的音质由文件本身决定：实际生效档位就是 webdav 标记
        this.setActualQuality(item.quality);
        void this.prefetchNext(token, index);
        return;
      } catch (e) {
        // 缓存文件坏了（截断 / 上次下到一半的残留）：丢掉它，改走网络
        hilog.warn(DOMAIN, TAG, 'webdav cache file failed, drop it: %{public}s', (e as Error).message);
        audioCache.dropPath(local);
        this.currentLocalPath = '';
      }
    }
    audioCache.setPlayingPath('');

    // 2) 带认证头流播
    this.setStatus('loading', '正在连接云服务器…');
    try {
      await LxPlayer.getInstance().playUrlWithHeaders(url, headers);
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return;
      }
      // 云端流播：音质由服务器上的文件本身决定（webdav 标记）
      this.setActualQuality(item.quality);
      // 3) 边听边下：下完整首，下次播放就走上面的本地分支
      audioCache.cacheSong(cacheKey, WEBDAV_QUALITY, url, headers);
      // 4) 预取下一首
      void this.prefetchNext(token, index);
    } catch (e) {
      const message: string = `播放「${item.name}」失败：${friendlyPlayError((e as Error).message)}`;
      hilog.error(DOMAIN, TAG, 'play webdav failed: %{public}s', (e as Error).message);
      this.setStatus('error', message);
      this.notify(message);
    }
  }

  /**
   * 播放一集有声书
   *
   * 与云端歌（WebDAV）是同一条思路的第三条链路：音频地址不在条目里，要现场解析，
   * 但解析方式不是「问音源」也不是「拼服务器地址」，而是「拿这一章的地址去问书源规则」
   * （`ruleContent` 从章节页里挖出 mp3/m4a 直链）。
   *
   * 三个要点：
   *   1. **要带书源的请求头**：有声书的音频 CDN 普遍校验 Referer（悦听、六月都是），
   *      不带就是 403 —— 所以走 playUrlWithHeaders；
   *   2. 有声书**没有歌词**，所以不调 loadLyric（否则会去平台接口白搜一轮）；
   *      封面在加入书架/入队时就拿到了，也不重新解析；
   *   3. 解析要几秒（书源规则可能还要再抓一两次网络），期间状态是 loading，
   *      与在线歌一致由 AVPlayer 的 stateChange 决定何时真正显示「播放中」。
   */
  private async playBookItem(item: SongItem, index: number, token: number): Promise<void> {
    const payload: BookPlayPayload | null = parseBookPayload(item.musicInfoJson);
    if (payload === null) {
      const message: string = `「${item.name}」缺听书信息，请回到书籍页重新点一次`;
      this.setStatus('error', message);
      this.notify(message);
      return;
    }

    this.currentCacheKey = item.id;
    this.currentCacheQuality = BOOK_QUALITY;
    this.currentUrlFromCache = false;
    this.currentLocalPath = '';
    this.loadCover(item);
    this.pushQueueState();
    // 听书记一下「听到第几集」，下次打开这本书直接续播
    BookShelf.getInstance().updateProgress(bookShelfId(payload), payload.chapterIndex);

    // 0) 用户主动下载过的这一集：优先放本地文件。
    //    下载是明确的用户意图，比「现解析」更该被优先使用：不联网、也不用再跑一遍
    //    书源规则，所以**书源被删掉、站点改版、断网都照样能听**（这与在线歌那条
    //    「已下载优先」是同一个道理，见 playOnlineItem）。放在书源检查之前，
    //    就是因为「书源没了」不该影响下载过的内容。
    const downloaded: string = downloadedFile(item.id);
    if (downloaded.length > 0) {
      try {
        this.currentLocalPath = downloaded;
        this.setStatus('loading', '正在读取已下载文件…');
        await LxPlayer.getInstance().playLocal(downloaded, false);
        return;
      } catch (e) {
        // 打不开就往下走（联网重解析）：下载到用户目录的文件是「会话级」授权，
        // 重启后可能已经读不到，不该让整集直接失败
        this.currentLocalPath = '';
        hilog.warn(DOMAIN, TAG, 'play downloaded book failed, fallback to source: %{public}s',
          (e as Error).message);
      }
    }

    const audioCache = AudioCache.getInstance();
    const cached: string = audioCache.localPath(item.id, BOOK_QUALITY);
    if (cached.length > 0) {
      audioCache.setPlayingPath(cached);
      this.currentLocalPath = cached;
      this.setStatus('loading', '正在读取缓存…');
      try {
        await LxPlayer.getInstance().playLocal(cached, false);
        return;
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'book cache file failed, drop it: %{public}s', (e as Error).message);
        audioCache.dropPath(cached);
        this.currentLocalPath = '';
      }
    }
    audioCache.setPlayingPath('');

    const source = BookEngine.getInstance().getSource(payload.sourceId);
    if (source === null) {
      const message: string = `这本书用的书源（${payload.sourceId}）已经被删掉了，请重新导入后再听`;
      this.setStatus('error', message);
      this.notify(message);
      return;
    }

    this.setStatus('loading', `正在解析「${item.name}」…`);
    try {
      const audio: BookAudio = await BookEngine.getInstance().resolveAudioOf(
        payload.sourceId,
        payload.bookUrl,
        payload.bookName,
        payload.chapterUrl,
        payload.chapterName,
        payload.chapterIndex
      );
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return;
      }
      if (audio.url.length === 0) {
        const message: string = `「${item.name}」没解析出音频地址（书源规则可能已失效，或这一集需要登录）`;
        this.setStatus('error', message);
        this.notify(message);
        return;
      }
      const headers: Record<string, string> = BookEngine.getInstance().audioHeaders(payload.sourceId);
      this.setStatus('loading', '正在缓冲…');
      await LxPlayer.getInstance().playUrlWithHeaders(audio.url, headers, false);
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return;
      }
      audioCache.cacheSong(item.id, BOOK_QUALITY, audio.url, headers);
      hilog.info(DOMAIN, TAG, 'book chapter %{public}d playing: %{public}s (from %{public}s)',
        index, item.name, audio.from);
    } catch (e) {
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return;
      }
      const message: string = `播放「${item.name}」失败：${friendlyPlayError((e as Error).message)}`;
      hilog.error(DOMAIN, TAG, 'play book failed: %{public}s', (e as Error).message);
      this.setStatus('error', message);
      this.notify(message);
    }
  }

  /**
   * 把当前这首的播放位置记下来（切歌 / 暂停 / 退到后台时调用）
   *
   * 关掉「记住播放进度」时什么都不做，并且顺手清掉这条记录，
   * 免得开关来回切之后又续上一个旧位置。
   */
  private rememberCurrentProgress(): void {
    const song: SongItem | null =
      this.currentIndex >= 0 && this.currentIndex < this.queue.length
        ? this.queue[this.currentIndex] : null;
    if (song === null) {
      return;
    }
    if (!PlaySettings.getInstance().isResumeProgress()) {
      PlayProgress.getInstance().forget(song.id);
      return;
    }
    const ms: number = LxPlayer.getInstance().getCurrentMs();
    const liveMs: number = LxPlayer.getInstance().getDurationMs();
    const duration: number = liveMs > 0 ? liveMs : intervalMs(song.interval);
    PlayProgress.getInstance().remember(song.id, ms, duration);
  }

  async playAt(index: number): Promise<void> {
    if (index < 0 || index >= this.queue.length) {
      return;
    }
    // 播放页指定的音质：只作用于这一次播放，读完即清（下面几条早退路径也不会漏给下一首）
    const forcedQuality: string = this.playQualityOverride;
    this.playQualityOverride = '';
    // 每次切歌领一个号：解析/取链接要几秒，期间用户又点了别的歌的话，
    // 旧的那次必须丢掉，不能等它回来把新歌覆盖掉
    const token: number = ++this.playToken;
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.request', { 'requestId': String(token), 'index': String(index), 'queueLength': String(this.queue.length), 'autoSourceSwitch': String(PlaySettings.getInstance().isAutoSourceSwitch()), 'forcedQuality': forcedQuality });
    /**
     * 切歌了：上一首排着的「音效改动重播」作废。
     *
     * 那个定时器是在触发时才读 currentIndex 的，500ms 内切了歌的话，
     * 它会把刚切过去的这首打断重起（缓存命中时起播很快，状态已经是 playing）。
     */
    if (this.eqReplayTimer >= 0) {
      clearTimeout(this.eqReplayTimer);
      this.eqReplayTimer = -1;
    }
    this.eqReplayRetries = 0;
    // 切歌前先把上一首听到哪儿记下来（下一首回来还能续上）
    this.rememberCurrentProgress();
    // 放的是另一首歌：上次退出时记下的续播位置作废
    if (index !== this.resumeIndex) {
      this.resumePosition = 0;
      this.resumeIndex = -1;
    }
    this.currentIndex = index;
    /*
     * 续播：如果这首歌上次听到一半，就从那个位置开始。
     *
     * 用现有的 resumePosition / resumeIndex 一套机制（见 applyResumeSeek）：
     * 它会在**第一次真正出声**时 seek，避免在 prepare 阶段 seek 被丢掉。
     */
    if (PlaySettings.getInstance().isResumeProgress()) {
      const song: SongItem = this.queue[index];
      // 只有**上次会话**留下的进度才续播：本次会话里切走再切回来，从头播
      const remembered: number = PlayProgress.getInstance()
        .positionForSession(song.id, intervalMs(song.interval), this.sessionStartedAt);
      if (remembered > 0 && this.resumePosition <= 0) {
        this.resumePosition = Math.floor(remembered / 1000);
        this.resumeIndex = index;
        hilog.info(DOMAIN, TAG, '续播：%{public}s 从 %{public}d s 开始', song.name, this.resumePosition);
      }
    }
    // 换了歌：预取时给随机播放预订的那一签作废（下一首重新抽）
    this.clearReservedNext();
    this.urlRetried = false;
    this.resolvedSourceId = '';
    // 换了歌：播放失败的重试记账清零（同一首之内的重试才累计，见 onPlayerState）
    if (this.failSongId !== this.queue[index].id) {
      this.failSongId = this.queue[index].id;
      this.failRetry = 0;
      this.qualityFailRetry = 0;
      this.skipSourceIds = [];
      this.skipSourcePlatform = '';
      // 换歌了：上一首为「EQ 打不开地址」做过的那次重解析记账作废
      this.eqDeadUrlRetriedId = '';
    }
    this.currentLocalPath = '';
    // 换歌 / 重新解析：上一首的「实际档位」立刻作废，别让音质钮在解析期间显示上一首的档
    // （清成空串 = 界面退回 K_CURRENT_QUALITY 显示，等这里解析出结果再覆盖）
    this.setActualQuality('');
    this.pushQueueState();

    // 新的一次起播（换章 / 重试 / 切档）：听书「跳过片头片尾」的记账清零。
    // 不清的话，同一集重播时片头就不再跳了（用户会以为设置没生效）。
    // bookPlayingId 一起清空：在下一集真正出声之前，任何进度回调都不许触发「跳过片尾」。
    this.bookIntroSkippedId = '';
    this.bookOutroFiredId = '';
    this.bookPlayingId = '';

    // 先把上一首停掉再解析：解析要几秒，期间旧歌还在响的话，界面上的进度条
    // 会先走一段再被新歌重置回去——「先变后执行」就是这么来的。
    await LxPlayer.getInstance().release();
    if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
      return;
    }
    AppStorage.setOrCreate(K_PROGRESS, 0);
    // 换了歌：缓冲段清零，别把上一首的水位留在进度条上（LxPlayer 换实例时也已清零）
    AppStorage.setOrCreate(K_BUFFERED_SECONDS, 0);
    this.clearLyric();

    // 播放历史不在这里记：ListenTracker 盯着播放器，开播时把这首写进 ListenLog
    // （历史与回响共用那份流水，不到 30 秒的也进历史），切歌只管换歌。
    let item: SongItem = this.queue[index];

    // 速率按条目归位：听书用用户设的倍速，其余（本地 / 云端 / 在线歌）一律 1.0x。
    // LxPlayer 的速率是实例级设置，不显式归位的话「听书设了 2x，接着放音乐也变 2x」。
    LxPlayer.getInstance().setSpeed(item.source === BOOK_SOURCE
      ? BookPlaySettings.getInstance().getSpeed() : 1);

    // 本地音乐（设备里导入进来的音频）：直接读沙箱文件，不联网、不看音源脸色。
    // 位置必须在音源检查之前 —— 没导入音源的用户也要能听自己手机里的歌。
    if (item.source === LOCAL_SOURCE) {
      await this.playLocalItem(item, index, token);
      return;
    }

    // 云端音乐（自己 WebDAV 服务器上的音频）：带 Authorization 头直接流播，
    // 同样不看音源脸色，所以也排在音源检查之前。
    if (isWebDavSong(item)) {
      await this.playWebDavItem(item, index, token);
      return;
    }

    // 听书（阅读书源里的有声书）：章节地址 -> 书源规则解析出音频直链再播。
    // 与云端歌同一个道理：它自己会去抓直链，不依赖「当前加载的音源」。
    if (item.source === BOOK_SOURCE) {
      await this.playBookItem(item, index, token);
      return;
    }

    const engine = SourceEngine.getInstance();
    if (!engine.isInited()) {
      const message: string = '请先在「设置 - 音源设置」导入并加载一个音源，才可以播放';
      this.setStatus('error', message);
      this.notify(message);
      return;
    }

    // 起播耗时第一段从这里开始：补 musicInfo、协商音质、取播放地址都算「取地址」。
    // 音质这里先记条目自带的，真正的档位协商完再由 beginBuffer 覆盖（见 StartupTiming）。
    StartupTiming.getInstance().begin(item.source, item.quality, item.name);
    this.setStatus('loading', `正在解析「${item.name}」…`);
    try {
      const resolved: SongItem = await this.ensurePlayable(item);
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return;
      }
      if (resolved !== item) {
        // 原地补齐 musicInfo/封面/时长：队列是列表数组的浅拷贝，同一个对象
        // 也躺在推荐/历史/收藏里，原地改它们才会一起显示封面与真实时长
        this.applyResolved(item, resolved);
        this.pushQueueState();
      }
      // 封面与歌词都不挡住出声：解析好了再各自回填
      this.loadCover(item);
      this.loadLyric(item);

      // 有指定档就用指定档（播放页切档），否则按设置协商（见 playQualityOverride 的说明）
      let quality: string = forcedQuality.length > 0
        ? forcedQuality
        : pickQuality(item.musicInfoJson, item.source, item.quality);
      /**
       * 拓展音质：把「用户想要的那一档」提前到**查缓存之前**
       *
       * pickQuality 只按**当前加载的那个源**协商：那个源不声明母带时会退回 flac，
       * 而 flac 的地址几乎一定有缓存 —— 于是直接命中缓存开始播，解析链路（也就是
       * 唯一会「为母带换源」的地方）根本不会被执行，母带永远拿不到。
       * 所以只要还有别的源声明了这一档，就先按这一档去找缓存/解析；
       * 换了源之后真正的档位由解析器按新源重新协商，失败照旧降档。
       */
      const settingsNow = PlaySettings.getInstance();
      if (forcedQuality.length === 0 && settingsNow.isExtendQuality()) {
        const want: string = settingsNow.getExtendQualityType();
        if (isExtendedQuality(want) && SourceRouter.getInstance().declaredByAny(item.source, want)) {
          quality = want;
        }
      }
      item.quality = quality;
      AppStorage.setOrCreate(K_CURRENT_QUALITY, quality);

      // ---------------------------------------------------------- 缓存 / 本地文件
      // 不是 const：换源成功之后这首歌的平台变了，媒体键（含平台）得跟着换
      let cacheKey: string = mediaKeyOf(item.musicInfoJson);
      const audioCache = AudioCache.getInstance();
      // 这一轮的缓存状态：出错时据此决定要不要丢掉缓存重来
      this.currentCacheKey = cacheKey;
      this.currentCacheQuality = quality;
      this.currentUrlFromCache = false;
      this.currentLocalPath = '';

      // ---------------------------------------------------------- 自动下载（缓存时）
      // 必须在「已下载 / 沙箱缓存」这两条早退**之前**排队：那两条会直接 return 去读本地
      // 文件，而以前排队放在下面「联网播成功之后」，于是「以前听过、沙箱里已经有缓存」
      // 的歌再听一遍也永远进不了下载文件夹 —— 用户看到的就是「有的歌就是不下」。
      // 已经下载过的 / 已在队列里的由 DownloadManager.enqueue 自己去重（返回原记录，
      // 不会重复下一份）；下载失败过、或文件已经不在了的，也会在这里被重新排队（自愈）。
      if (audioCache.isAutoDownload()) {
        this.queueAutoDownload(item, quality);
      }

      // 0) 用户主动下载到本地的：优先放它。
      // 下载是明确的用户意图、文件是长期保留的，比 LRU 播放缓存更该被优先使用：
      // 离线能放、也不看音源脸色（音源失效时下载过的歌照样能听）。
      //
      // 打不开就往下走（联网重放）：下载到用户目录（Download/、或手选的目录）的文件，
      // 系统给的是「会话级」访问授权，重启后可能已经读不到（要长期授权得申请受限 ACL
      // 权限 FILE_ACCESS_PERSIST，见 module.json5 里的说明）。这种情况不该让整首歌
      // 直接失败，能联网就照常放。
      const downloaded: string = downloadedFile(cacheKey.length > 0 ? cacheKey : item.id);
      if (downloaded.length > 0) {
        try {
          audioCache.setPlayingPath('');
          this.currentLocalPath = downloaded;
          this.setStatus('loading', '正在读取已下载文件…');
          // 已下载文件也是「零解析、零缓冲」的一种起播：不结算这一段的话，
          // 复播永远不出耗时日志，排障时会把「缓存救回来了」误读成「没触发」。
          StartupTiming.getInstance().beginBuffer(item.source, quality, true);
          await LxPlayer.getInstance().playLocal(downloaded);
          // 放的是已下载到本机的那一份：实际生效的就是这一轮协商到的档（文件按它下的）
          if (this.playToken === token) {
            this.setActualQuality(quality);
          }
          void this.prefetchNext(token, index);
          return;
        } catch (e) {
          this.currentLocalPath = '';
          hilog.warn(DOMAIN, TAG, 'play downloaded file failed, fallback to online: %{public}s',
            (e as Error).message);
          // 这条「已下载」记录对应的文件打不开了（用户删了 / 目录授权失效 / 文件损坏）：
          // 把内存里这条映射去掉，下一次播这首时 DownloadManager.enqueue 就会把它当作
          // 「已下载但读不到」重新下一遍（续上目录授权），而不是永远拿一个打不开的路径。
          removeDownloadedFile(cacheKey.length > 0 ? cacheKey : item.id);
        }
      }

      // 1) 本地音频缓存命中：直接读沙箱文件，不联网、也不看源脚本的脸色
      const local: string = audioCache.localPath(cacheKey, quality);
      if (local.length > 0) {
        audioCache.setPlayingPath(local);
        this.currentLocalPath = local;
        this.setStatus('loading', '正在读取缓存…');
        // 同上：缓存命中同样要出一条 resolve=0ms / 命中缓存=true 的日志，
        // 否则「第二次播放快了多少」在数据上是空白
        StartupTiming.getInstance().beginBuffer(item.source, quality, true);
        await LxPlayer.getInstance().playLocal(local);
        // 沙箱里这份缓存就是按 quality 存的：实际生效档位即 quality（不是用户设置的目标档）
        if (this.playToken === token) {
          this.setActualQuality(quality);
        }
        void this.prefetchNext(token, index);
        return;
      }
      audioCache.setPlayingPath('');

      // 2) 播放地址缓存（洛雪的 @music_url__<id>_<quality>）
      const mediaCacheRef = MediaCache.getInstance();
      let url: string = mediaCacheRef.getMusicUrl(cacheKey, quality);
      const fromCache: boolean = url.length > 0;
      if (!fromCache) {
        // 刚启动时音源可能还在自动恢复（见 SourceEngine.restoreLastSource）：
        // 等它一下再解析，别让「开了应用马上点播放」直接报「音源未加载」。
        if (engine.isRestoring() && !engine.isInited()) {
          this.setStatus('loading', '正在准备音源…');
          await engine.whenInited(10000);
          if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
            return;
          }
        }
        // ---------------------------------------------------------- 平台失败冷却
        // 星海那类音源对 tx 是「整个平台直接 403」，而原链路的每一首歌都要先请求一次原平台、
        // 失败、再换源 —— 一张全 tx 的旧歌单就是几百次注定失败的请求，每次切歌都被它拖一段。
        // 这里先问一句冷却表：命中就**不发那个必败的请求**，直接走换源（见 PlatformHealth）。
        const loadedId: string = engine.getLoadedSourceId();
        const health: PlatformHealth = PlatformHealth.getInstance();
        let altFromCooling: AltPlayback | null = null;
        if (SEARCH_PLATFORMS.includes(item.source) && health.isCooling(loadedId, item.source)) {
          hilog.info(DOMAIN, TAG,
            'platform cooling, skip resolve: %{public}s (%{public}s) 剩余=%{public}ds',
            item.source, loadedId, health.coolingSecondsLeft(loadedId, item.source));
          // 起播耗时日志里也记一笔：真机上直接对比「跳过冷却平台」前后的 resolve 差多少
          StartupTiming.getInstance().note(`跳过冷却平台${item.source}`);
          // 失败原因传我们自己的那句话（switchReasonText 会翻成「（该平台暂时不可用）」），
          // 不去假装是源后端刚报的错
          altFromCooling = await this.switchSourceAndResolve(item, quality, token,
            '该平台暂时不可用（冷却中）', forcedQuality);
          if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
            return;
          }
        }
        if (altFromCooling !== null) {
          // 换源成功：身份字段已由 switchSourceAndResolve 写回条目，这里接上这一轮的现场
          url = altFromCooling.url;
          quality = altFromCooling.quality;
          cacheKey = altFromCooling.cacheKey;
          this.currentCacheKey = cacheKey;
          this.currentCacheQuality = quality;
          // 冷却期换源成功：地址是「现在加载着的那个源」给的
          this.resolvedSourceId = SourceEngine.getInstance().getLoadedSourceId();
          AppStorage.setOrCreate(K_CURRENT_QUALITY, quality);
          this.pushQueueState();
        } else {
          // 没在冷却，或者冷却期换源没成（备选平台也严格匹配不到这首歌）：退回原来的正常流程，
          // 照旧请求原平台 —— 宁可多试一次，也不能因为一张冷却表把本来能放的歌判死。
          try {
            const resolved: FailoverOutcome = await this.resolveWithSourceFailover(item, quality, token, forcedQuality);
            url = resolved.url;
            this.resolvedSourceId = resolved.sourceId;
            // 换源之后按新源重新协商过档位：实际用的那一档要回写，
            // 否则界面显示 320K、缓存键也按 320K 存，和真正在放的母带对不上
            if (resolved.quality !== quality) {
              quality = resolved.quality;
              item.quality = resolved.quality;
              AppStorage.setOrCreate(K_CURRENT_QUALITY, resolved.quality);
            }
          } catch (err) {
            // 拓展音质（母带 / 全景声…）多半要会员，拿不到链接是常态：
            // 退回普通音质再试一次，别让「开了拓展音质」变成有些歌直接放不了。
            const retry: string = fallbackQuality(item.musicInfoJson, item.source, quality);
            // 先把「已经确定失败」的这个错留着：换源也没成时要原样抛出去，
            // 用户看到的错误文案必须与改动前一致（换源只是多试一条路，不改报错口径）
            let lastError: Error = err as Error;
            if (retry.length > 0) {
              hilog.warn(DOMAIN, TAG, 'resolve %{public}s failed, retry with %{public}s',
                quality, retry);
              StartupTiming.getInstance().note(`降档${quality}->${retry}`);
              quality = retry;
              item.quality = retry;
              // 缓存现场也要跟着改：这条链接真放不出来时要按「实际用的那一档」丢缓存
              this.currentCacheQuality = retry;
              AppStorage.setOrCreate(K_CURRENT_QUALITY, retry);
              try {
                const retried: FailoverOutcome = await this.resolveWithSourceFailover(item, retry, token, retry);
                url = retried.url;
                this.resolvedSourceId = retried.sourceId;
                if (retried.quality !== retry) {
                  quality = retried.quality;
                  item.quality = retried.quality;
                }
              } catch (retryErr) {
                lastError = retryErr as Error;
              }
            }
            // 走到这里 = 降档也失败了（或本来就没有档可降）：这是「取地址的最终失败」。
            // 平台源换成别的平台再解析一次（见 switchSourceAndResolve 的严格匹配），
            // 换不成照旧抛原来那个错。
            if (url.length === 0) {
              // 失败即记账：下一次（以及这张旧歌单里的后面几百首）不再白撞这个平台。
              // 只在这一处记「最终失败」——首档失败但降档成功了不算平台坏掉。
              hilog.info(DOMAIN, TAG, 'platform failure recorded: %{public}s (%{public}s): %{public}s',
                item.source, loadedId, lastError.message);
              health.markFailure(loadedId, item.source, lastError.message);
              /**
               * 跨平台换源的闸门
               *
               * 默认关（见 PlaySettings.K_SWITCH_PLATFORM_SAME_SONG）：各平台曲库与版本不一致，
               * 同名歌可能是 Live / 翻唱 / 加速版，自动替上去会「放错歌」。
               *
               * 但有一个**例外**：从 QQ 歌单导入的歌曲（`item.source === 'tx'`）。
               * 群反馈 2026-11-23 17:27（CharlotteZero）：「歌单导入qq，只能用qq的音源播放，
               * 这样qq音源失效不就听不了吗」—— 这类歌单整张都是 tx 条目，一旦 QQ 取不到流，
               * 用户面对的是「一张几百首的歌单全不能听」，而且他根本没有别的办法：
               * 关掉开关时我们只报错，打开开关又得靠用户自己想起来去设置里翻。
               * 所以对 tx 条目放开这一条兜底（仍然走严格匹配：歌名+歌手完全相等才换，
               * 换完照旧弹「已自动换源播放」，不会静默换成别的歌）。
               */
              const userAllowsSwitch: boolean = PlaySettings.getInstance().isSwitchPlatformSameSong();
              const txImported: boolean = item.source === 'tx';
              if (!userAllowsSwitch && !txImported) {
                throw lastError;
              }
              const alt: AltPlayback | null =
                await this.switchSourceAndResolve(item, quality, token, lastError.message, retry.length > 0 ? retry : forcedQuality);
              if (alt === null) {
                throw lastError;
              }
              if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
                return;
              }
              url = alt.url;
              quality = alt.quality;
              cacheKey = alt.cacheKey;
              // 平台换源成功：地址由「当前真正加载着的源」给出（switchSourceAndResolve 刚换过）
              this.resolvedSourceId = engine.getLoadedSourceId();
              // 换源之后这一轮的缓存现场全都作废了：媒体键、音质档、以及「地址来自缓存」
              this.currentCacheKey = cacheKey;
              this.currentCacheQuality = quality;
              AppStorage.setOrCreate(K_CURRENT_QUALITY, quality);
              // 界面上「这首歌来自哪个平台」也跟着变（歌名下面那行小字、播放页的平台名）
              // 注意：这一轮早些时候排给下载器的自动下载用的是**换源前**的身份（见上面
              // queueAutoDownload），下载器按 id 去重、不会在这里重复排；它若失败，
              // 下一次播这首时会按换源后的新身份重新排队。
              this.pushQueueState();
            }
          }
          // 解析成功（含降档成功）= 这个平台这一档现在真的能用：立刻解除它的冷却。
          // 只认「真的问过平台并拿到了地址」——地址缓存命中时根本走不到这里（见上面的 fromCache），
          // 所以不会出现「一听缓存就把冷却清掉」的误判。
          if (url.length > 0) {
            // 可能是换源之后由另一个源解析成功的：按「现在真正加载着的那个源」记账，
            // 不能再用循环开头那个 loadedId（它可能是刚失败的那个）
            const usedId: string = engine.getLoadedSourceId();
            if (health.isCooling(usedId, item.source)) {
              hilog.info(DOMAIN, TAG, 'platform recovered, clear cooldown: %{public}s (%{public}s)',
                item.source, usedId);
            }
            health.markSuccess(usedId, item.source);
          }
        }
        if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
          return;
        }
        if (cacheKey.length > 0) {
          mediaCacheRef.saveMusicUrl(cacheKey, quality, url);
        }
      }
      this.currentUrlFromCache = fromCache;
      DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.resolved', {
        'requestId': String(token), 'platform': item.source, 'sourceId': fromCache ? '' : this.resolvedSourceId, 'songId': item.id, 'name': item.name, 'singer': item.singer, 'url': url,
        'quality': quality, 'fromCache': String(fromCache),
      });
      // 地址到手，交给播放器：起播计时从这一行进第二段（buffer），
      // 终点在 LxPlayer 的 stateChange 里（进 playing 才算出声）
      StartupTiming.getInstance().beginBuffer(item.source, quality, fromCache);
      this.setStatus('loading', '正在缓冲…');
      // 记下这一轮真正要播的地址：EQ 说「打不开」时按原声兜底要用（见 catch 里的 EQ_DEAD_URL）
      this.currentPlayUrl = url;
      // 真正的「正在播放」由 AVPlayer 的 stateChange 决定（见 onPlayerState），
      // 这里不提前改状态，避免没出声界面就先显示播放中
      await LxPlayer.getInstance().playUrl(url);
      // 这一首真的把地址交给播放器了：清掉「连续自动跳过」的计数（见那一段注释）
      this.autoSkipCount = 0;
      // 地址真的到手、播放器也接下了：negotiate / 换源 / 降档折腾完，这一档才是本次实际生效的档位。
      // 期间用户可能已经切了歌（playAt 会把实际档位清空），旧的那一次不许覆盖新歌的显示。
      if (this.playToken === token) {
        this.setActualQuality(quality);
      }
      // 3) 边播边缓存：下完整首，下次播放就走上面的本地分支。
      //    下载文件夹里那一份在开头已经排过队了（见上面「自动下载」那段），这里只管
      //    沙箱这份 —— 两份落盘的分工见 AudioCache.autoDownload。
      audioCache.cacheSong(cacheKey, quality, url);
      // 4) 预取下一首：切歌时直接读本地文件，不用现场解析 + 缓冲
      void this.prefetchNext(token, index);
    } catch (e) {
      if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
        return;
      }
      /**
       * EQ 预处理报告「这个网络地址打不开」（见 LxPlayer.eqUrlUnopenable）。
       *
       * 真机实测（2026-11-27）：地址缓存里的旧链接可能已失效。以前会先回退原声、
       * 播放器拉同一条旧链又失败，白白绕一圈还误弹「未生效」。现在：
       *   - 同一首歌第一次遇到：丢掉这条地址缓存、重新解析再播（EQ 会重新处理）；
       *   - 重解析后还打不开：直接按原声播（与改动前一致），不让用户听不到歌。
       * 只对这首歌记一次账（eqDeadUrlRetriedId），不会变成无限重试。
       */
      if ((e as Error).message === 'EQ_DEAD_URL') {
        if (this.eqDeadUrlRetriedId !== item.id) {
          this.eqDeadUrlRetriedId = item.id;
          if (this.currentCacheKey.length > 0) {
            MediaCache.getInstance().dropMusicUrl(this.currentCacheKey, this.currentCacheQuality);
          }
          hilog.warn(DOMAIN, TAG, 'eq cannot open url, drop cache and resolve again: %{public}s',
            item.name);
          this.setStatus('loading', '正在重新获取播放地址…');
          void this.playAt(this.currentIndex);
          return;
        }
        hilog.warn(DOMAIN, TAG, 'eq still cannot open url after refresh, play raw: %{public}s',
          item.name);
        try {
          await LxPlayer.getInstance().playUrlNoEq(this.currentPlayUrl);
          // 原声已经交给播放器：清掉自动跳过计数，别把这次当成「这首歌废了」
          this.autoSkipCount = 0;
          return;
        } catch (e2) {
          hilog.warn(DOMAIN, TAG, 'raw playback after eq url failure failed: %{public}s',
            (e2 as Error).message);
        }
      }
      // 起播耗时照打：buffer=未开始 说明地址都没取到（解析失败），
      // buffer 有值说明是送进播放器之后才失败的 —— 这两种在排障时完全是两件事
      StartupTiming.getInstance().markFailed('播放失败');
      const message: string = `播放「${item.name}」失败：${friendlyPlayError((e as Error).message)}`;
      /**
       * 自动跳到下一首（群反馈 2026-11-23 17:29「播放不了的歌曲不会自动跳过」）
       *
       * 判据是**这一轮彻底失败了**才走到这里：降档试过、换源试过、跨平台也试过（若开着），
       * 仍然没拿到能出声的地址。这时候继续停在这首歌上对用户没有任何用处 ——
       * 他要么手动按下一首，要么以为软件卡死了。
       *
       * 防呆上限用「队列长度 - 1」而不是写死 3 或 5：整张歌单都不行的时候
       * （音源全挂、断网）应该跳满一圈就停手报错，而不是绕回去继续空转；
       * 队列只有一首时上限为 0 —— 没得跳，保持原来的报错行为。
       * 真正放出声音会把这个计数清零（见上面 playUrl 成功那一段）。
       */
      const maxSkips: number = Math.max(0, this.queue.length - 1);
      if (this.autoSkipCount < maxSkips) {
        this.autoSkipCount += 1;
        hilog.info(DOMAIN, TAG, 'play failed, auto skip %{public}d/%{public}d: %{public}s',
          this.autoSkipCount, maxSkips, item.name);
        this.setStatus('error', message);
        this.notify(`${message}，已自动跳到下一首`);
        void this.next();
        return;
      }
      // 跳满一圈：停手，把控制权交回用户，报错口径与加这项之前一致
      hilog.warn(DOMAIN, TAG, 'play failed, auto skip exhausted (%{public}d): %{public}s',
        this.autoSkipCount, item.name);
      this.autoSkipCount = 0;
      this.setStatus('error', message);
      this.notify(message);
    }
  }

  /**
   * 「缓存时自动下载」：把这首歌排给下载器，整份下到下载文件夹
   *
   * 与沙箱里的播放缓存**并存**（调用方照旧会 cacheSong）：下载文件夹那份是用户能在
   * 「我的 - 下载管理」里看见、能单独删、不受缓存上限约束的那一份；沙箱那份随听随淘汰，
   * 负责切歌时瞬间出声。两份各管一段，所以这里不再去删沙箱那份。
   *
   * 下载器不收是正常的（本地歌、云端歌 WebDAV、没有 musicInfo 的条目、下载器还没就绪），
   * 不打扰用户：沙箱那份照样在，歌也照样能离线听。
   */
  private queueAutoDownload(item: SongItem, quality: string): void {
    const song: AutoDownloadSong = {
      id: item.id,
      name: item.name,
      singer: item.singer,
      coverUrl: item.coverUrl,
      art: item.art,
      source: item.source,
      quality: quality,
      interval: item.interval,
      musicInfoJson: item.musicInfoJson,
    };
    if (!requestAutoDownload(song)) {
      return;
    }
    hilog.info(DOMAIN, TAG, 'auto download queued: %{public}s (%{public}s)', item.name, quality);
  }

  /**
   * 预取下一首
   *
   * 切歌时的卡顿主要来自「切的这一刻才开始干活」：解析播放链接（要走音源沙箱 + 平台接口）
   * 加上首屏缓冲。这两件事都能提前到上一首还在播的时候做：
   *   1. 先把播放地址解析出来存进地址缓存（MediaCache），切歌时是命中缓存、不用等解析；
   *   2. 再把音频交给播放缓存（AudioCache）慢慢下，下完了切过去就是直接读本地文件 ——
   *      不联网、不缓冲，弱网下也能瞬间出声。
   *
   * 预取永远不抢当前这首的带宽：真正下载的时机由 AudioCache 按「播放优先」决定
   * （见 LxPlayer.canUseBandwidthForCache），这里只负责把活儿排上去。
   * 开着「缓存时自动下载」时额外再排一遍给下载器（整份进下载文件夹）—— 两条链路并存，
   * 所以这里不提前 return：地址还是要解析出来给沙箱缓存用。代价是下载器那边会自己再
   * 解析一次链接（它可能很久以后才开工，链接那时可能已经换了，不能复用我们这份）。
   *
   * 拿不到 musicInfo 的条目跳过：那要先按歌名搜一次，代价比预取本身还大，
   * 留到真正切过去时再解析（走 ensurePlayable 那条路）。
   */
  private async prefetchNext(token: number, from: number): Promise<void> {
    const index: number = this.prefetchIndex(from);
    if (index < 0 || index === from || index >= this.queue.length) {
      return;
    }
    const item: SongItem = this.queue[index];
    if (item.musicInfoJson.length === 0) {
      return;
    }
    // 本地歌不用预取：文件已经在本地了（预取是「提前把在线歌下下来」）
    if (item.source === LOCAL_SOURCE) {
      return;
    }
    // 云端歌的预取：地址就在曲库里（不用解析），只需要把请求头带上排给 AudioCache
    if (isWebDavSong(item)) {
      this.prefetchWebDav(item);
      return;
    }
    // 听书不预取：每一集都要跑一遍书源规则（可能有多次网络往返）才拿到直链，
    // 提前解析的收益比不上它抢走的带宽与站点压力，留到真正切过去时再解析
    if (item.source === BOOK_SOURCE) {
      return;
    }
    const engine = SourceEngine.getInstance();
    if (!engine.isInited()) {
      return;
    }
    try {
      const quality: string = pickQuality(item.musicInfoJson, item.source, item.quality);
      const key: string = mediaKeyOf(item.musicInfoJson);
      if (key.length === 0) {
        return;
      }
      const cache = AudioCache.getInstance();
      // 开了「缓存时自动下载」：先排一份整份下载进下载文件夹（它自己解析地址）。
      // 这一步必须在下一条「沙箱里已经有这首歌」的早退**之前** —— 沙箱有缓存不代表下载
      // 文件夹里有文件（开开关之前听过的歌、预取时就命中缓存的歌，都只有沙箱那一份），
      // 早退掉就永远补不上。已经下载过的由 DownloadManager 去重，不会重复下。
      if (cache.isAutoDownload()) {
        this.queueAutoDownload(item, quality);
      }
      if (cache.localPath(key, quality).length > 0) {
        // 已经是本地文件了，切过去本来就不用联网
        return;
      }
      // 这个平台正在冷却：预取这一发注定失败，省掉它。
      // 真切到这一首时 playAt 会直接走「换源」那条路（不经过本函数），所以这里不需要
      // 提前改成别的平台 —— 那会让还没播到的歌在列表里突然换了来源，反而更乱。
      if (PlatformHealth.getInstance().isCooling(engine.getLoadedSourceId(), item.source)) {
        hilog.info(DOMAIN, TAG, 'prefetch skipped: platform cooling %{public}s',
          item.source);
        return;
      }
      let url: string = MediaCache.getInstance().getMusicUrl(key, quality);
      if (url.length === 0) {
        // 路由表说这个平台该用别的源：预取这一发先不做。
        // 换源要重新注入脚本、会打断当前这次播放的会话，不值得为一个「还没轮的歌」冒这个险 ——
        // 等真切到这首时，playAt 的多源切换会一次性把源切好（之后就一直是它，预取照常）。
        const preferred: string = SourceRouter.getInstance().preferredFor(item.source);
        if (preferred.length > 0 && preferred !== engine.getLoadedSourceId()) {
          hilog.info(DOMAIN, TAG, 'prefetch skipped: preferred source is %{public}s', preferred);
          return;
        }
        // 预取也要有预算：源卡住时不能让它一直占着沙箱（最长 60 秒）
        url = await engine.getMusicUrl(item.musicInfoJson, quality as LxQuality, item.source,
          SOURCE_PREFETCH_TIMEOUT_MS);
        if (this.playToken !== token) {
    DiagnosticLog.getInstance().event('info', 'PlaySession', 'play.cancelled', { 'requestId': String(token), 'currentRequestId': String(this.playToken) });
          // 解析期间用户又切歌了：这一签作废，地址也别往缓存里写
          return;
        }
        MediaCache.getInstance().saveMusicUrl(key, quality, url);
        // 这一首在这个平台上真解析出来了：说明平台没坏，顺手解除它的冷却。
        // 只在这一支里做（缓存命中不算证据）——否则「地址缓存命中」会把冷却白清，
        // 下一个切歌又回去撞墙。幂等，平时是空操作。
        PlatformHealth.getInstance().markSuccess(engine.getLoadedSourceId(), item.source);
      }
      cache.prefetchSong(key, quality, url);
    } catch (e) {
      // 预取失败不打扰用户：真切到这一首时照常现场解析，只是会慢一点
      const message: string = (e as Error).message;
      // 预取正好是「悄悄试一下这个平台还活着吗」：失败就记账，真正切歌时 playAt
      // 会按冷却表直接换源，不用再等一次同样的失败（aries 那张全 tx 旧歌单就是被它拖住的）
      PlatformHealth.getInstance().markFailure(engine.getLoadedSourceId(), item.source, message);
      hilog.info(DOMAIN, TAG, 'prefetch next failed: %{public}s', message);
    }
  }

  /**
   * 预取的下一首是队列里的第几首（-1 = 这一次不预取）
   *
   * 按播放模式算：
   *   - 单曲循环：下一首还是它自己，没有可预取的；
   *   - 列表循环 / 顺序播放：就是下一首（列表循环到最后一首回到第一首，顺序播放到头则不预取）；
   *   - 随机播放：抽一签「预订」下来，切歌时就用这一签（见 takeReservedShuffle），
   *     否则预取的和真正播的不是同一首，白下。
   */
  private prefetchIndex(from: number): number {
    const total: number = this.queue.length;
    if (total === 0 || from < 0 || from >= total) {
      return -1;
    }
    const mode: string = this.playMode;
    if (mode === 'single') {
      return -1;
    }
    if (mode === 'shuffle') {
      if (this.reservedNext >= 0 && this.reservedNextVersion === this.queueVersion
        && this.reservedFrom === this.currentIndex && this.reservedNext < total) {
        return this.reservedNext;
      }
      const pick: number = this.peekShuffleIndex();
      if (pick < 0) {
        return -1;
      }
      this.reservedNext = pick;
      this.reservedNextVersion = this.queueVersion;
      this.reservedFrom = this.currentIndex;
      return pick;
    }
    if (from + 1 < total) {
      return from + 1;
    }
    return mode === 'list' ? 0 : -1;
  }

  /** 把解析出来的真实字段写回原条目（原对象被歌单/推荐/历史共用） */
  private applyResolved(target: SongItem, resolved: SongItem): void {
    target.musicInfoJson = resolved.musicInfoJson;
    target.source = resolved.source;
    target.quality = resolved.quality;
    if (resolved.interval.length > 0) {
      target.interval = resolved.interval;
    }
    if (target.coverUrl.length === 0) {
      target.coverUrl = resolved.coverUrl;
    }
    if (target.coverUrl.length > 0) {
      target.art = false;
    }
  }

  /** 当前这首歌的封面：搜索结果没有就按平台接口 / 源的 pic 解析，好了回填队列与播放栏 */
  private loadCover(item: SongItem): void {
    if (item.coverUrl.length > 0 || item.musicInfoJson.length === 0) {
      return;
    }
    // 本地歌的封面在导入时就从内嵌标签里取好了（放进 item.coverUrl）；
    // 这里再往平台接口 / 源脚本去问 source='local' 的封面只会白跑一趟
    if (item.source === LOCAL_SOURCE) {
      return;
    }
    // 云端歌：同目录封面在加入曲库时就下好了；没有的话按平台匹配补一张
    if (isWebDavSong(item)) {
      this.loadWebDavCover(item);
      return;
    }
    // 听书：封面来自书源搜索/详情，item.coverUrl 里已经有了；musicInfoJson 装的是
    // 书籍载荷而不是 musicInfo，再往平台接口问就是把书当成歌名去搜，纯属白跑
    if (item.source === BOOK_SOURCE) {
      return;
    }
    CoverStore.getInstance().request(item.musicInfoJson, (url: string) => {
      this.applyCoverUrl(item, url);
    });
  }

  /** 封面到了：回填条目，若正是当前这首就同时推给播放栏与锁屏媒体卡 */
  private applyCoverUrl(item: SongItem, url: string): void {
    if (url.length === 0) {
      return;
    }
    item.coverUrl = url;
    item.art = false;
    if (this.current === item) {
      AppStorage.setOrCreate(K_CURRENT_COVER, url);
      AppStorage.setOrCreate(K_CURRENT_ART, false);
      // 封面到了再推一次，锁屏媒体卡才有图
      this.syncMediaInfo(item);
    }
  }

  // ------------------------------------------------------------ 云端歌的匹配（封面 / 歌词）

  /**
   * 云端歌的平台匹配（歌名 + 歌手 + 时长 -> 平台歌曲）
   *
   * 与本地歌用的是同一套「宁缺勿错」的打分（core/local/LyricMatch），因为问题是同一个：
   * 云端文件同样没有平台身份，只有标签或文件名。结果落盘在曲库里（matchJson），
   * 而且**只搜一次**（matchTried）——不然每放一次就联网搜一遍。
   *
   * 封面与歌词都要用这个结果，两边可能同时进来问，所以同一首歌只留一个在飞的 Promise，
   * 后来者等同一个结果，不会出现「封面搜着、歌词因为去重被跳过」。
   */
  private webDavMatch(key: string, name: string, singer: string,
    durationMs: number): Promise<LxMusicInfo | null> {
    const inflight: Promise<LxMusicInfo | null> | undefined = this.webdavMatches.get(key);
    if (inflight !== undefined) {
      return inflight;
    }
    const pending: Promise<LxMusicInfo | null> = this.runWebDavMatch(key, name, singer, durationMs);
    this.webdavMatches.set(key, pending);
    pending.then((): void => {
      this.webdavMatches.delete(key);
    }).catch((): void => {
      this.webdavMatches.delete(key);
    });
    return pending;
  }

  private async runWebDavMatch(key: string, name: string, singer: string,
    durationMs: number): Promise<LxMusicInfo | null> {
    const lib = WebDavLibrary.getInstance();
    const existing: LxMusicInfo | null = lib.matchOf(key);
    if (existing !== null) {
      return existing;
    }
    const auto: boolean = PlaySettings.getInstance().getAutoMatchLyric();
    if (!auto || lib.matchTried(key)) {
      return null;
    }
    try {
      const found: AutoMatchResult = await autoMatchLyric(name, singer, durationMs);
      // 与本地歌同一口径：只有平台真的应答过才记「搜过了」，断网时不能记
      if (found.searched) {
        lib.markMatchTried(key);
      }
      if (found.match !== null) {
        lib.saveMatch(key, found.match.source, JSON.stringify(found.match.info));
        return found.match.info;
      }
      return null;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'webdav match failed: %{public}s', (e as Error).message);
      return null;
    }
  }

  /** 云端歌的封面：同目录图优先（加入曲库时已下好），否则用匹配到的平台封面 */
  private loadWebDavCover(item: SongItem): void {
    const lib = WebDavLibrary.getInstance();
    const key: string = lib.keyOfId(item.id);
    if (key.length === 0) {
      return;
    }
    const known: LxMusicInfo | null = lib.matchOf(key);
    if (known !== null) {
      this.applyWebDavCover(item, key, known);
      return;
    }
    this.webDavMatch(key, item.name, item.singer, lib.durationMsOf(key)).then((info: LxMusicInfo | null) => {
      if (info !== null) {
        this.applyWebDavCover(item, key, info);
      }
    }).catch((err: Error) => {
      hilog.info(DOMAIN, TAG, 'webdav cover match failed: %{public}s', err.message);
    });
  }

  private applyWebDavCover(item: SongItem, key: string, info: LxMusicInfo): void {
    const lib = WebDavLibrary.getInstance();
    const known: string = lib.coverUrlOfKey(key);
    if (known.length > 0) {
      this.applyCoverUrl(item, known);
      return;
    }
    void fetchMusicPic(info).then((url: string) => {
      if (url.length === 0) {
        return;
      }
      // 存进曲库索引：下次启动不必再查一次
      lib.saveRemoteCover(key, url);
      this.applyCoverUrl(item, url);
    }).catch((err: Error) => {
      // 取封面失败不影响听歌：列表里那一行退回占位封面
      hilog.info(DOMAIN, TAG, 'webdav cover fetch failed: %{public}s', err.message);
    });
  }

  /** 云端歌的预取：地址在曲库里现成，把带头的一并排给 AudioCache */
  private prefetchWebDav(item: SongItem): void {
    const lib = WebDavLibrary.getInstance();
    const key: string = lib.keyOfId(item.id);
    const url: string = key.length > 0 ? lib.urlOf(key) : '';
    if (url.length === 0) {
      return;
    }
    const config = WebDavSettings.getInstance().config();
    if (config.url.length === 0) {
      return;
    }
    const cache = AudioCache.getInstance();
    if (cache.localPath(item.id, WEBDAV_QUALITY).length > 0) {
      // 已经是本地文件了，切过去本来就不用联网
      return;
    }
    cache.prefetchSong(item.id, WEBDAV_QUALITY, url, WebDavClient.getInstance().authHeaders(config));
  }

  /**
   * 歌词：源脚本声明了 lyric 就先问源，拿不到（或没有时间轴）就用内置平台歌词。
   * 加载是异步的，用 lyricToken 挡住「切歌后旧歌词才回来」的情况。
   */
  private loadLyric(item: SongItem): void {
    this.lyricToken = item.id;
    this.lyricText = '';
    this.lyricHasTranslation = false;
    this.lyricTranslationTask = null;
    AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'idle');
    if (item.musicInfoJson.length === 0) {
      AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
      return;
    }
    // 本地歌的歌词：同名 .lrc 优先（精确、离线），其次在线匹配
    if (item.source === LOCAL_SOURCE) {
      this.loadLocalLyric(item);
      return;
    }
    // 云端歌同理：服务器上同目录的 .lrc 优先，其次在线匹配
    if (isWebDavSong(item)) {
      this.loadWebDavLyric(item);
      return;
    }
    // 有声书没有歌词：不往平台接口白搜一轮（载荷里也不是 musicInfo，搜不出东西）
    if (item.source === BOOK_SOURCE) {
      AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
      return;
    }
    AppStorage.setOrCreate(K_LYRIC_STATUS, 'loading');
    const token: string = item.id;
    this.fetchLyric(item).then((result: PlatformLyric) => {
      this.applyLyricResult(token, result.lyric, result.tlyric);
    }).catch(() => {
      if (this.lyricToken === token) {
        AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
        this.pushLyricToSystem('', '');
      }
    });
  }

  /** 解析并发布歌词（在线歌与本地歌共用一条出口） */
  private applyLyricResult(token: string, lyric: string, tlyric: string): void {
    if (this.lyricToken !== token) {
      return;
    }
    this.lyricText = lyric;
    const lines: LyricLine[] = parseLyric(lyric, tlyric);
    this.lyricHasTranslation = hasTranslatedLines(lines);
    AppStorage.setOrCreate(K_LYRIC_LINES, lines);
    AppStorage.setOrCreate(K_LYRIC_STATUS, lines.length > 0 ? 'ready' : 'none');
    // 歌词一回来就把译文状态归位：有译文 = ready；没有则 idle，等用户点「译」再找
    AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS,
      this.lyricHasTranslation ? 'ready' : 'idle');
    // 同一份歌词也上推系统：播控中心按时间轴滚动显示，桌面歌词悬浮窗也用它
    this.pushLyricToSystem(lyric, tlyric);
  }

  /**
   * 本地歌的歌词
   *
   * 顺序：同名 `.lrc`（导入时一起拷进来的，精确匹配、离线可用）
   *      -> 之前匹配好的平台歌词 -> 按设置自动匹配一次 -> 没有就是没有。
   *
   * 在线匹配是「猜」，所以匹配逻辑（core/local/LyricMatch）是宁缺勿错的：拿不准就
   * 不显示，让用户在播放页手动选正确的（见 views/LyricMatchSheet.ets）。
   */
  private loadLocalLyric(item: SongItem): void {
    const token: string = item.id;
    const music = LocalMusic.getInstance();
    const key: string = music.keyOfId(item.id);
    if (key.length === 0) {
      AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
      return;
    }
    const local: string = music.lrcTextOf(key);
    if (local.length > 0) {
      // 同目录 .lrc 是这首歌的原文；之前按需补到的译文可能已经缓存在同一个条目 id 下，
      // 只取译文、不拿平台原文覆盖本地文件（两者可能不是同一版歌词）
      this.applyLyricResult(token, local, this.cachedTranslationOf(item, local));
      return;
    }
    void this.matchLocalLyric(item, key, token);
  }

  /**
   * 本地歌的平台匹配：有存好的匹配就直接用，否则按设置自动搜一次（只搜一次）
   *
   * 与云端歌的 `runWebDavMatch` 是一对。取歌词与取评论都要用它 —— 区别在于歌词那条路
   * 「本地已经有 .lrc」时根本不会走到这里（见 `loadLocalLyric`），评论则一定会来问一次。
   * 异常照旧往外抛，由调用方决定怎么善后（歌词那边收尾成「暂无歌词」）。
   */
  private async runLocalMatch(item: SongItem, key: string): Promise<LxMusicInfo | null> {
    const music = LocalMusic.getInstance();
    const existing: LxMusicInfo | null = music.matchOf(key);
    if (existing !== null) {
      return existing;
    }
    const auto: boolean = PlaySettings.getInstance().getAutoMatchLyric();
    if (!auto || music.matchTried(key)) {
      return null;
    }
    const found: AutoMatchResult = await autoMatchLyric(item.name, item.singer,
      music.durationMsOf(key));
    // 只有平台真的应答过才记「搜过了」：全平台都没连上（断网）时不能记，
    // 否则第一次播放恰好没网的用户以后有网也不会再匹配，等于永久没有歌词
    if (found.searched) {
      music.markMatchTried(key);
    }
    if (found.match !== null) {
      music.saveMatch(key, found.match.source, JSON.stringify(found.match.info));
      return found.match.info;
    }
    return null;
  }

  /**
   * 本地歌匹配的去重包装（与云端歌的 `webDavMatch` 同一套）
   *
   * 歌词与评论可能同时进来问同一个 key，留一个在飞的 Promise 让后来者等同一个结果。
   */
  private localMatch(item: SongItem, key: string): Promise<LxMusicInfo | null> {
    const inflight: Promise<LxMusicInfo | null> | undefined = this.localMatches.get(key);
    if (inflight !== undefined) {
      return inflight;
    }
    const pending: Promise<LxMusicInfo | null> = this.runLocalMatch(item, key);
    this.localMatches.set(key, pending);
    pending.then((): void => {
      this.localMatches.delete(key);
    }).catch((): void => {
      this.localMatches.delete(key);
    });
    return pending;
  }

  /** 本地歌的在线歌词：有存好的匹配就直接取词，否则按设置自动搜一次 */
  private async matchLocalLyric(item: SongItem, key: string, token: string): Promise<void> {
    AppStorage.setOrCreate(K_LYRIC_STATUS, 'loading');
    try {
      const info: LxMusicInfo | null = await this.localMatch(item, key);
      if (this.lyricToken !== token) {
        return;
      }
      if (info === null) {
        AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
        return;
      }
      // 取词结果按条目 id 缓存（本地歌就是 local_<key>，与在线歌互不干扰）
      const cached: CachedLyricInfo | null = MediaCache.getInstance().getLyric(item.id);
      if (cached !== null) {
        this.applyLyricResult(token, cached.lyric, cached.tlyric);
        return;
      }
      let result: PlatformLyric = await fetchPlatformLyric(info);
      if (!hasTimeTag(result.lyric)) {
        // 本地歌匹配到的平台正式版没词时，也给同曲异版（Instrumental / TV）一次机会
        let alternate: PlatformLyric | null = await this.lyricFromAlternateVersion(item, info.source);
        if (alternate === null || !hasTimeTag(alternate.lyric)) {
          alternate = await this.lyricFromAlternateVersion(item, 'tx');
        }
        if (alternate !== null && hasTimeTag(alternate.lyric)) {
          result = alternate;
        }
      }
      if (this.lyricToken !== token) {
        return;
      }
      if (result.lyric.length > 0 && hasTimeTag(result.lyric)) {
        MediaCache.getInstance().saveLyric(item.id, { lyric: result.lyric, tlyric: result.tlyric });
      }
      this.applyLyricResult(token, result.lyric, result.tlyric);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'local lyric failed: %{public}s', (e as Error).message);
      if (this.lyricToken === token) {
        AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
        this.pushLyricToSystem('', '');
      }
    }
  }

  /**
   * 取「这首歌在平台上的身份」（评论这类功能要它）
   *
   * 三种来源各有各的来路：
   *   - **音源音乐**（在线歌）：条目自己就带着平台 musicInfo（搜索 / 歌单 / 榜单结果都是平台的）；
   *   - **本地音乐**：没有平台身份，只能靠匹配（与取歌词同一条链路、同一份结果）；
   *   - **WebDAV 云端音乐**：同上。
   *
   * 为什么这里还要再匹配一次：取歌词那条路在「本地已经有 .lrc」「服务器同目录有 .lrc」时
   * 根本不会走到匹配，而评论与歌词不一样 —— 它对本地文件毫无兴趣，**一定要平台身份**。
   * 所以打开评论时按需补一次匹配：仍受「自动匹配歌词」开关约束，`matchTried` 记过的也不再搜，
   * 不会出现「看一次评论就联网搜一轮」。
   *
   * 任何一步（解析失败 / 没有平台身份 / 匹配不到）都返回 null，
   * 由界面负责说明「为什么看不到评论」。
   */
  async platformIdentityOf(item: SongItem): Promise<LxMusicInfo | null> {
    try {
      if (isWebDavSong(item)) {
        const lib = WebDavLibrary.getInstance();
        const key: string = lib.keyOfId(item.id);
        if (key.length === 0) {
          return null;
        }
        // 云端歌的匹配自带并发去重与「只搜一次」，与封面 / 歌词共用同一个结果
        return await this.webDavMatch(key, item.name, item.singer, lib.durationMsOf(key));
      }
      if (isLocalSong(item)) {
        const music = LocalMusic.getInstance();
        const key: string = music.keyOfId(item.id);
        if (key.length === 0) {
          return null;
        }
        return await this.localMatch(item, key);
      }
      if (item.musicInfoJson.length === 0) {
        return null;
      }
      return JSON.parse(item.musicInfoJson) as LxMusicInfo;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'resolve platform identity failed: %{public}s', (e as Error).message);
      return null;
    }
  }

  /**
   * 云端歌的歌词
   *
   * 顺序与本地歌一致：服务器上同目录的 `.lrc`（加入曲库时一起取回来的，精确、离线）
   * -> 之前匹配好的平台歌词 -> 按设置自动匹配一次 -> 没有就是没有。
   */
  private loadWebDavLyric(item: SongItem): void {
    const token: string = item.id;
    const lib = WebDavLibrary.getInstance();
    const key: string = lib.keyOfId(item.id);
    if (key.length === 0) {
      AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
      return;
    }
    const local: string = lib.lrcTextOf(key);
    if (local.length > 0) {
      // 与本地歌同一条规则：服务器同目录 .lrc 是原文，只从缓存补译文
      this.applyLyricResult(token, local, this.cachedTranslationOf(item, local));
      return;
    }
    void this.matchWebDavLyric(item, key, token);
  }

  private async matchWebDavLyric(item: SongItem, key: string, token: string): Promise<void> {
    const lib = WebDavLibrary.getInstance();
    AppStorage.setOrCreate(K_LYRIC_STATUS, 'loading');
    try {
      let info: LxMusicInfo | null = lib.matchOf(key);
      if (info === null) {
        info = await this.webDavMatch(key, item.name, item.singer, lib.durationMsOf(key));
      }
      if (this.lyricToken !== token) {
        return;
      }
      if (info === null) {
        AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
        return;
      }
      // 匹配到手了，顺手把封面也补上（同一次结果，封面那条路可能已经补过了）
      this.applyWebDavCover(item, key, info);
      // 取词结果按条目 id 缓存（云端歌就是 webdav_<key>，与本地歌 / 在线歌互不干扰）
      const cached: CachedLyricInfo | null = MediaCache.getInstance().getLyric(item.id);
      if (cached !== null) {
        this.applyLyricResult(token, cached.lyric, cached.tlyric);
        return;
      }
      let result: PlatformLyric = await fetchPlatformLyric(info);
      if (!hasTimeTag(result.lyric)) {
        // 云端歌匹配到的平台正式版没词时，也给同曲异版 / QQ 直接搜索一次机会
        let alternate: PlatformLyric | null = await this.lyricFromAlternateVersion(item, info.source);
        if (alternate === null || !hasTimeTag(alternate.lyric)) {
          alternate = await this.lyricFromAlternateVersion(item, 'tx');
        }
        if (alternate !== null && hasTimeTag(alternate.lyric)) {
          result = alternate;
        }
      }
      if (this.lyricToken !== token) {
        return;
      }
      if (result.lyric.length > 0 && hasTimeTag(result.lyric)) {
        MediaCache.getInstance().saveLyric(item.id, { lyric: result.lyric, tlyric: result.tlyric });
      }
      this.applyLyricResult(token, result.lyric, result.tlyric);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'webdav lyric failed: %{public}s', (e as Error).message);
      if (this.lyricToken === token) {
        AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
        this.pushLyricToSystem('', '');
      }
    }
  }

  /** 用户手动匹配完歌词后，重新加载当前这首（见 LyricMatchSheet） */
  refreshLyric(): void {
    const item: SongItem | null = this.current;
    if (item === null) {
      return;
    }
    this.loadLyric(item);
  }

  // ------------------------------------------------------------ 歌词译文（按需）

  /**
   * 按需找当前这首的歌词译文
   *
   * 为什么是「按需」而不是取词时顺手抓：平台译文要多打一两次接口，多数时候没人看；
   * 用户点歌词页右下角的「译」才说明他想看，这时再去找，找到就写进歌词缓存。
   *
   * 三条来源，按顺序：
   *   1. 当前平台自己的 `tlyric`（网易最常见；QQ / 酷我 / 咪咕也有）；
   *   2. 同一首在别的平台的 `tlyric`（网易优先）—— 原文与译文分属两个平台也能拼；
   *   3. 本地 / 云端歌先按平台身份匹配（与取词同一条链路），再走上面两步。
   *
   * 找不到就返回 false，**不动**正在显示的原文；界面只把「译」按钮恢复成空心并提示一句。
   * 切歌后旧请求回来会被 lyricToken 挡掉，不会把上一首的译文贴到新歌上。
   */
  async ensureLyricTranslation(manual: boolean = true): Promise<boolean> {
    if (this.lyricHasTranslation) {
      AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'ready');
      return true;
    }
    if (this.lyricText.length === 0 || this.lyricToken.length === 0 || !hasTimeTag(this.lyricText)) {
      // 纯文本歌词没有时间轴，译文也无从对齐：不必白跑一轮网络
      AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'none');
      return false;
    }
    if (!manual && (this.lyricTranslationMisses.has(this.lyricToken) || !lyricNeedsAutoTranslation(this.lyricText))) {
      AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'none');
      return false;
    }
    if (this.lyricTranslationTask !== null) {
      return this.lyricTranslationTask;
    }
    const task: Promise<boolean> = this.findLyricTranslation();
    this.lyricTranslationTask = task;
    try {
      return await task;
    } finally {
      // 只清自己这一条：切歌清空后可能已经有新任务，不能把新任务抹掉
      if (this.lyricTranslationTask === task) {
        this.lyricTranslationTask = null;
      }
    }
  }

  private async findLyricTranslation(): Promise<boolean> {
    const token: string = this.lyricToken;
    const item: SongItem | null = this.current;
    if (item === null || item.id !== token) {
      AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'none');
      return false;
    }
    AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'loading');
    let tlyric: string = '';
    try {
      const info: LxMusicInfo | null = await this.platformInfoForTranslation(item);
      if (info !== null) {
        tlyric = await this.translationOfInfo(info);
        /**
         * 本平台有 tlyric、但一行都对不上原文时，同样当作「没有」去别的平台借。
         *
         * 只判 tlyric 是否为空不够：不同版本 / 不同前奏的 LRC 会让整段翻译错位，
         * 界面上看起来就是「这个平台没有译文」。先本地解析一遍再决定要不要换平台。
         */
        if (tlyric.length > 0 && !this.translationFits(tlyric)) {
          tlyric = '';
        }
        // 本平台没有（或对不上）译文时，先在**同一平台**找 TV / Instrumental 等同曲异版；
        // 正式版没词但 Instrumental 版带 TME 译文的情况并不少见（99.9 就是）。
        if (tlyric.length === 0) {
          tlyric = await this.translationFromAlternateVersion(item, info.source);
        }
        // 同曲异版也没有，再按「歌名 + 歌手」严格匹配同一首去别的平台借译文
        if (tlyric.length === 0) {
          tlyric = await this.translationFromOtherPlatform(item, info.source);
        }
      } else {
        tlyric = await this.translationFromOtherPlatform(item, '');
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'find lyric translation failed: %{public}s', (e as Error).message);
      tlyric = '';
    }
    if (this.lyricToken !== token) {
      // 已经在放别的歌：这次结果作废（也不要把状态写成当前这首的）
      return false;
    }
    if (!hasTimeTag(tlyric)) {
      this.recordTranslationMiss(token);
      AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'none');
      return false;
    }
    this.applyLyricResult(token, this.lyricText, tlyric);
    if (!this.lyricHasTranslation) {
      // 译文时间轴和原文完全对不上（不是同一版录音）：宁可当没有，也别错行
      this.recordTranslationMiss(token);
      AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'none');
      return false;
    }
    this.lyricTranslationMisses.delete(token);
    this.cacheLyricWithTranslation(item, this.lyricText, tlyric);
    return true;
  }

  private recordTranslationMiss(token: string): void {
    if (token.length === 0) {
      return;
    }
    if (this.lyricTranslationMisses.size >= 200) {
      for (const oldest of this.lyricTranslationMisses) {
        this.lyricTranslationMisses.delete(oldest);
        break;
      }
    }
    this.lyricTranslationMisses.add(token);
  }

  /**
   * 这首歌的平台身份
   *
   * 在线歌直接用条目里的 musicInfo；本地 / 云端歌没有平台身份，先走与取词 / 评论
   * 同一条匹配链路。用户主动点「译」时即便「自动匹配歌词」关着也允许搜这一次 ——
   * 那是明确的手动请求，和后台自动联网不是一回事。
   */
  private async platformInfoForTranslation(item: SongItem): Promise<LxMusicInfo | null> {
    if (item.musicInfoJson.length > 0) {
      try {
        const info: LxMusicInfo = JSON.parse(item.musicInfoJson) as LxMusicInfo;
        // 当前平台自己能给译文就先问它（kg / mg 也在内）；借译文时才只挑前三家
        if (LYRIC_FALLBACK_PLATFORMS.includes(info.source)) {
          return info;
        }
      } catch (e) {
        // 坏 JSON 当作没有平台身份，继续走下面的本地 / 云端匹配
      }
    }
    if (isLocalSong(item) || isWebDavSong(item)) {
      return await this.platformIdentityOf(item);
    }
    return null;
  }

  /** 某个平台身份自己的译文（没有就是空串） */
  private async translationOfInfo(info: LxMusicInfo): Promise<string> {
    if (info.source === 'tx') {
      // QQ 的译文可能只在登录态 / 客户端同款接口里，单独按需取，避免拖慢常规取词
      const translated: string = await fetchTxTranslation(info.songmid);
      return hasTimeTag(translated) ? translated : '';
    }
    const result: PlatformLyric = await fetchPlatformLyric(info);
    return hasTimeTag(result.tlyric) ? result.tlyric : '';
  }

  /**
   * 一段译文能不能真的贴到当前原文上
   *
   * 只看「有没有时间标签」不够：别的平台可能是另一版录音，时间轴整体错开，
   * 拿回来一行都对不上。先按同一套 parseLyric 对齐一遍，至少有一句能贴上才收。
   */
  private translationFits(tlyric: string): boolean {
    if (this.lyricText.length === 0 || !hasTimeTag(tlyric)) {
      return false;
    }
    return translationMatchesLyric(this.lyricText, tlyric);
  }

  /**
   * 去别的平台借译文
   *
   * 匹配规则与「借歌词 / 换源」一致：歌名与歌手规范化后完全相等才算同一首，
   * 宁可没有译文也不能把别的歌的翻译贴上来。只认带时间轴的 `tlyric`。
   */
  private async translationFromOtherPlatform(item: SongItem, excludeSource: string): Promise<string> {
    if (item.name.length === 0 || item.singer.length === 0) {
      return '';
    }
    const keyword: string = `${item.name} ${item.singer}`;
    for (const platform of LYRIC_TRANSLATION_PLATFORMS) {
      if (platform === excludeSource || !isSearchSupported(platform)) {
        continue;
      }
      try {
        // 网易走专门的老公开搜索接口：MusicSearch 的 eapi 搜索实测匿名不可用，
        // 拿它借译文会一直空手而归（见 PlatformLyric.searchWyTranslationCandidates）。
        if (platform === 'wy') {
          const borrowed: string = await this.wyTranslationByName(item);
          if (borrowed.length > 0) {
            return borrowed;
          }
          continue;
        }
        const results: LxMusicInfo[] = await searchMusic(keyword, platform, 1, 10);
        const hit: LxMusicInfo | null = translationMatch(results, item);
        if (hit === null) {
          continue;
        }
        const translated: string = await this.translationOfInfo(hit);
        if (this.translationFits(translated)) {
          return translated;
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'translation fallback %{public}s failed: %{public}s',
          platform, (e as Error).message);
      }
    }
    return '';
  }

  /**
   * QQ 同曲异版候选：TV / Instrumental / 其他版本
   *
   * 有些歌的正式版在 QQ 没有歌词 / 译文，但同一首的 Instrumental 版（时长相同）
   * 反而带完整歌词和 TME 译文。这里按「歌手有交集 + 歌名一致或时长 3 秒内」筛，
   * 并且跳过当前 songmid 自己。
   */
  private async qqAlternateCandidates(item: SongItem, platformSource: string): Promise<QqSongCandidate[]> {
    if (platformSource !== 'tx') {
      return [];
    }
    const keyword: string = `${item.name} ${item.singer}`;
    const candidates: QqSongCandidate[] = await searchQqCandidates(keyword);
    const currentMid: string = songmidOfItem(item);
    const targetSinger: string = strictSingerKey(item.singer);
    const targetDuration: number = intervalMs(item.interval);
    const targetName: string = translationNameKey(item.name);
    const out: QqSongCandidate[] = [];
    for (const candidate of candidates) {
      if (candidate.songmid === currentMid) {
        continue;
      }
      const candidateSinger: string = strictSingerKey(candidate.singer);
      if (candidateSinger.length === 0 || targetSinger.length === 0) {
        continue;
      }
      const singerMatches: boolean = candidateSinger === targetSinger ||
        singerSetsIntersect(targetSinger, candidateSinger);
      if (!singerMatches) {
        continue;
      }
      const sameName: boolean = translationNameKey(candidate.name) === targetName;
      const durationMatches: boolean = durationsClose(targetDuration, candidate.interval * 1000);
      if (!sameName && !durationMatches) {
        continue;
      }
      out.push(candidate);
      if (out.length >= 6) {
        break;
      }
    }
    return out;
  }

  /** 当前 QQ 歌没有原文时，借同曲异版（通常是时长相同的 Instrumental）的歌词 */
  private async lyricFromAlternateVersion(item: SongItem, platformSource: string): Promise<PlatformLyric | null> {
    const candidates: QqSongCandidate[] = await this.qqAlternateCandidates(item, platformSource);
    for (const candidate of candidates) {
      try {
        const result: PlatformLyric = await fetchQqLyricById(candidate.songmid);
        if (hasTimeTag(result.lyric)) {
          hilog.info(DOMAIN, TAG, 'lyric borrowed from QQ alternate version: %{public}s / %{public}s',
            item.name, candidate.name);
          return result;
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'QQ alternate lyric %{public}s failed: %{public}s',
          candidate.songmid, (e as Error).message);
      }
    }
    return null;
  }

  /** 当前 QQ 歌没有 TME 译文时，借同曲异版的 TME 译文（时间轴仍会二次校验） */
  private async translationFromAlternateVersion(item: SongItem, platformSource: string): Promise<string> {
    const candidates: QqSongCandidate[] = await this.qqAlternateCandidates(item, platformSource);
    for (const candidate of candidates) {
      try {
        const tlyric: string = await fetchTxTranslation(candidate.songmid);
        if (this.translationFits(tlyric)) {
          hilog.info(DOMAIN, TAG, 'translation borrowed from QQ alternate version: %{public}s / %{public}s',
            item.name, candidate.name);
          return tlyric;
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'QQ alternate translation %{public}s failed: %{public}s',
          candidate.songmid, (e as Error).message);
      }
    }
    return '';
  }

  /**
   * 从网易按「歌名 + 歌手」借译文
   *
   * 搜索用老公开接口，匹配仍按严格规则：歌名规范化后必须相等，歌手至少有一位相同。
   * 逐个候选试取 tlyric，命中就返回；单个候选失败不影响下一个。
   */
  private async wyTranslationByName(item: SongItem): Promise<string> {
    const keyword: string = `${item.name} ${item.singer}`;
    const candidates: WyTranslationCandidate[] = await searchWyTranslationCandidates(keyword);
    // 最多试 8 个候选：正确的同版录音通常就在前几条；再往后翻多半是翻唱 / 现场，
    // 每个都取一次歌词既慢又容易触发风控。
    let tried: number = 0;
    for (const candidate of candidates) {
      if (!wyCandidateMatches(candidate, item)) {
        continue;
      }
      if (tried >= 8) {
        break;
      }
      tried++;
      try {
        const tlyric: string = await fetchWyTranslation(candidate.id);
        if (this.translationFits(tlyric)) {
          return tlyric;
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'net ease translation candidate %{public}s failed: %{public}s',
          candidate.id, (e as Error).message);
      }
    }
    return '';
  }

  /**
   * 把补到译文的歌词写回缓存
   *
   * 在线歌的缓存键是 `<平台>_<songmid>`；本地 / 云端歌按条目 id 存（与各自取词时读的
   * 是同一个键，见 matchLocalLyric / matchWebDavLyric）。两个都写不冲突：在线歌不会
   * 去读条目 id，本地 / 云端歌也不会去读平台键。
   */
  private cacheLyricWithTranslation(item: SongItem, lyric: string, tlyric: string): void {
    if (lyric.length === 0 || !hasTimeTag(lyric)) {
      return;
    }
    const cache = MediaCache.getInstance();
    const mediaKey: string = mediaKeyOf(item.musicInfoJson);
    if (mediaKey.length > 0) {
      cache.saveLyric(mediaKey, { lyric: lyric, tlyric: tlyric });
    }
    if (isLocalSong(item) || isWebDavSong(item)) {
      cache.saveLyric(item.id, { lyric: lyric, tlyric: tlyric });
    }
  }

  /**
   * 本地 / 云端歌已经有同目录 `.lrc` 时，从缓存里取它当时补到的译文
   *
   * 缓存里同时存了「原文 + 译文」；只有原文与当前本地歌词**逐字相同**才认这份译文，
   * 避免拿平台那版歌词的时间轴去套本地文件。没有缓存 / 原文对不上就返回空串，
   * 下次点「译」再按需找一次。
   */
  private cachedTranslationOf(item: SongItem, localLyric: string): string {
    const cached: CachedLyricInfo | null = MediaCache.getInstance().getLyric(item.id);
    if (cached === null || cached.lyric !== localLyric) {
      return '';
    }
    return hasTimeTag(cached.tlyric) ? cached.tlyric : '';
  }

  /**
   * 取词：平台源的 source 协议里本来就没有歌词能力（action 白名单只有 musicUrl），
   * 所以内置平台歌词才是主力（kw/kg/tx，与洛雪一致）；源自带 lyric 时优先用源的。
   *
   * 取词前先查缓存（洛雪的 @lyric__<id>）：歌词是逐字不变的，没必要每次播放都重新请求、
   * 也不会因为源脚本抽风导致「上次有词这次没词」。
   */
  private async fetchLyric(item: SongItem): Promise<PlatformLyric> {
    const key: string = mediaKeyOf(item.musicInfoJson);
    const cache = MediaCache.getInstance();
    const cached: CachedLyricInfo | null = cache.getLyric(key);
    if (cached !== null) {
      return { lyric: cached.lyric, tlyric: cached.tlyric };
    }
    const result: PlatformLyric = await this.fetchLyricRemote(item);
    if (key.length > 0 && result.lyric.length > 0 && hasTimeTag(result.lyric)) {
      cache.saveLyric(key, { lyric: result.lyric, tlyric: result.tlyric });
    }
    return result;
  }

  private async fetchLyricRemote(item: SongItem): Promise<PlatformLyric> {
    const token: number = this.playToken;
    const pluginLyric: PlatformLyric = await fetchPluginLyric(item, () => token !== this.playToken);
    if (hasTimeTag(pluginLyric.lyric)) { return pluginLyric; }
    const engine = SourceEngine.getInstance();
    if (engine.supportsAction(item.source, 'lyric')) {
      try {
        const json: string = await engine.getLyric(item.musicInfoJson, item.source);
        const result = JSON.parse(json) as BridgeResult;
        const lyric: string = result.data.lyric !== undefined ? result.data.lyric : '';
        const tlyric: string = result.data.tlyric !== undefined ? result.data.tlyric : '';
        // 源给了词但没有时间轴（只有纯文本）时继续走内置，否则歌词不会跟着滚
        if (hasTimeTag(lyric)) {
          return { lyric: lyric, tlyric: tlyric };
        }
        hilog.info(DOMAIN, TAG, 'source lyric for %{public}s has no time tag, use built-in',
          item.source);
      } catch (e) {
        // 源取词失败（音源失效、源不支持等）就落到内置：歌词不该被音源死活绑架
        hilog.warn(DOMAIN, TAG, 'source lyric failed for %{public}s: %{public}s',
          item.source, (e as Error).message);
      }
    }
    try {
      const info: LxMusicInfo = JSON.parse(item.musicInfoJson) as LxMusicInfo;
      const result: PlatformLyric = await fetchPlatformLyric(info);
      if (hasTimeTag(result.lyric)) {
        return result;
      }
      // 本平台正式版没词，但同曲的 Instrumental / TV 版可能带词（时长核对过）
      const alternate: PlatformLyric | null = await this.lyricFromAlternateVersion(item, item.source);
      if (alternate !== null && hasTimeTag(alternate.lyric)) {
        return alternate;
      }
      // 本平台没词（酷狗最典型）：换别的平台按「歌名 + 歌手」严格匹配同一首再取词。
      // 纯音乐也会走到这里，多一两次搜索而已；宁可多问一句，也别让用户对着空词听歌。
      if (SEARCH_PLATFORMS.includes(item.source)) {
        const borrowed: PlatformLyric = await this.lyricFromOtherPlatform(item);
        if (hasTimeTag(borrowed.lyric)) {
          hilog.info(DOMAIN, TAG, 'lyric borrowed from another platform: %{public}s / %{public}s',
            item.name, item.singer);
          return borrowed;
        }
      }
      // 最后再按「歌手 + 时长」直接问 QQ 一次（对其他平台 / 罗马音标题也有效）
      if (item.source !== 'tx') {
        const qqFallback: PlatformLyric | null = await this.lyricFromAlternateVersion(item, 'tx');
        if (qqFallback !== null && hasTimeTag(qqFallback.lyric)) {
          hilog.info(DOMAIN, TAG, 'lyric borrowed from QQ direct search: %{public}s / %{public}s',
            item.name, item.singer);
          return qqFallback;
        }
      }
      if (result.lyric.length === 0) {
        hilog.info(DOMAIN, TAG, 'no lyric for %{public}s %{public}s', item.source, item.name);
      }
      return result;
    } catch (e) {
      return { lyric: '', tlyric: '' };
    }
  }

  /**
   * 从网易按「歌名 + 歌手」借完整歌词
   *
   * 与借译文共用同一套老公开搜索接口和严格匹配；`MusicSearch.searchWy` 的 eapi
   * 搜索匿名不可用，不能拿它做歌词兜底（否则网易明明有词也搜不到）。
   */
  private async wyLyricByName(item: SongItem): Promise<PlatformLyric | null> {
    const keyword: string = `${item.name} ${item.singer}`;
    const candidates: WyTranslationCandidate[] = await searchWyTranslationCandidates(keyword);
    let tried: number = 0;
    for (const candidate of candidates) {
      if (!wyCandidateMatches(candidate, item)) {
        continue;
      }
      if (tried >= 6) {
        break;
      }
      tried++;
      try {
        const result: PlatformLyric = await fetchWyLyricById(candidate.id);
        if (hasTimeTag(result.lyric)) {
          return result;
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'net ease lyric candidate %{public}s failed: %{public}s',
          candidate.id, (e as Error).message);
      }
    }
    return null;
  }

  /**
   * 去别的平台借歌词（见 LYRIC_FALLBACK_PLATFORMS 的说明）
   *
   * 匹配规则与换源一致：**歌名与歌手规范化后完全相等**才算同一首（见 strictlySameSong），
   * 宁可没词也不能把别的歌的词显示上来。任何一步失败都直接放弃，不影响播放。
   */
  private async lyricFromOtherPlatform(item: SongItem): Promise<PlatformLyric> {
    const keyword: string = item.singer.length > 0 ? `${item.name} ${item.singer}` : item.name;
    for (const platform of LYRIC_FALLBACK_PLATFORMS) {
      if (platform === item.source || !isSearchSupported(platform)) {
        continue;
      }
      try {
        if (platform === 'wy') {
          const borrowed: PlatformLyric | null = await this.wyLyricByName(item);
          if (borrowed !== null && hasTimeTag(borrowed.lyric)) {
            return borrowed;
          }
          continue;
        }
        const results: LxMusicInfo[] = await searchMusic(keyword, platform, 1, 10);
        const hit: LxMusicInfo | null = strictMatch(results, item);
        if (hit === null) {
          continue;
        }
        const lyric: PlatformLyric = await fetchPlatformLyric(hit);
        if (hasTimeTag(lyric.lyric)) {
          return lyric;
        }
      } catch (e) {
        // 这个平台搜不通 / 取词失败：换下一个，别让歌词兜底本身变成新的错误源
        hilog.warn(DOMAIN, TAG, 'lyric fallback %{public}s failed: %{public}s',
          platform, (e as Error).message);
      }
    }
    return { lyric: '', tlyric: '' };
  }

  /** 切歌时先把上一首的歌词清掉，别让新歌配旧词 */
  private clearLyric(): void {
    this.lyricToken = '';
    this.lyricText = '';
    this.lyricHasTranslation = false;
    this.lyricTranslationTask = null;
    AppStorage.setOrCreate(K_LYRIC_LINES, []);
    AppStorage.setOrCreate(K_LYRIC_STATUS, 'none');
    AppStorage.setOrCreate(K_LYRIC_TRANSLATION_STATUS, 'idle');
    // 播控中心 / 桌面歌词那边也一起清掉，免得停留在上一首的词上
    PlaybackService.getInstance().updateLyric('');
  }

  /**
   * 歌词上推系统（播控中心滚动歌词 + 桌面歌词悬浮窗）
   *
   * 只认带时间标签的歌词（LRC）：系统靠 [mm:ss.xx] 自己滚动，
   * 没有时间标签的纯文本系统解析不了，会显示异常 — 这种就当作没有歌词。
   * 原文没有时间轴但译文有时，用译文兜底。
   */
  private pushLyricToSystem(lyric: string, tlyric: string): void {
    let lrc: string = '';
    if (hasTimeTag(lyric)) {
      lrc = lyric;
    } else if (hasTimeTag(tlyric)) {
      lrc = tlyric;
    }
    PlaybackService.getInstance().updateLyric(lrc);
  }

  async toggle(): Promise<void> {
    const player = LxPlayer.getInstance();
    const status: string = AppStorage.get<string>(K_PLAYER_STATUS) ?? 'idle';
    // 正在解析/缓冲时按键无效，等这次操作有结果（状态由 AVPlayer 回调驱动）
    if (status === 'loading') {
      return;
    }
    if (status === 'playing') {
      // 暂停/播放态都由 AVPlayer 的 stateChange 回写，这里不提前改状态
      await player.pause();
      return;
    }
    if (status === 'paused' && this.currentIndex >= 0 && player.getStatus() === 'paused') {
      await player.resume();
      return;
    }
    if (this.currentIndex >= 0) {
      await this.playAt(this.currentIndex);
    } else if (this.queue.length > 0) {
      await this.playAt(0);
    }
  }

  /** 拖动播放页进度条（秒） */
  seek(seconds: number): void {
    const value: number = seconds > 0 ? seconds : 0;
    LxPlayer.getInstance().seek(value * 1000);
    AppStorage.setOrCreate(K_PROGRESS, value);
  }

  async next(): Promise<void> {
    if (this.queue.length === 0) {
      return;
    }
    this.resyncCurrentIndex();
    if (this.playMode === 'shuffle') {
      // 预取时如果已经抽过签，就用那一签：保证「预取的那首」就是「真正播的那首」
      const reserved: number = this.takeReservedShuffle();
      const index: number = reserved >= 0 ? reserved : this.nextShuffleIndex();
      if (index < 0) {
        return;
      }
      this.shuffleHistory.push(this.currentIndex);
      await this.playAt(index);
      return;
    }
    const candidate: number = this.currentIndex + 1;
    if (candidate >= this.queue.length) {
      // 顺序播放：最后一首到头了就不动；列表循环 / 单曲循环绕回第一首
      if (this.playMode === 'order') {
        return;
      }
      await this.playAt(0);
      return;
    }
    await this.playAt(candidate);
  }

  async prev(): Promise<void> {
    if (this.queue.length === 0) {
      return;
    }
    this.resyncCurrentIndex();
    if (this.playMode === 'shuffle') {
      await this.playAt(this.prevShuffleIndex());
      return;
    }
    const candidate: number = this.currentIndex - 1;
    if (candidate < 0) {
      // 顺序播放：第一首之前没有了；其余模式绕回最后一首
      if (this.playMode === 'order') {
        return;
      }
      await this.playAt(this.queue.length - 1);
      return;
    }
    await this.playAt(candidate);
  }

  /** 队列内容变了：随机播放的一轮记录作废（袋子按 queueVersion 自己重开），走过的顺序也作废 */
  private bumpQueueVersion(): void {
    this.queueVersion++;
    this.shuffleHistory = [];
  }

  /**
   * 当前下标丢了（-1）时，按界面上正在显示的歌曲 id 在队列里重新定位一次
   *
   * 为什么会丢：队列被同步数据整体换掉（adoptLibraryState）时，如果那首歌不在新队列里，
   * currentIndex 会被清成 -1；此时「下一首」若直接按 currentIndex+1 算，就是从第 0 首开始播 ——
   * 用户看到的是「播完回到列表第一首」。这里在切歌前兜一次，能对上就接上原来那首。
   */
  private resyncCurrentIndex(): void {
    if (this.currentIndex >= 0 && this.currentIndex < this.queue.length) {
      return;
    }
    const id: string = AppStorage.get<string>(K_CURRENT_ID) ?? '';
    if (id.length === 0) {
      return;
    }
    for (let i = 0; i < this.queue.length; i++) {
      if (this.queue[i].id === id) {
        this.currentIndex = i;
        hilog.info(DOMAIN, TAG, 'resync current index to %{public}d by id', i);
        return;
      }
    }
  }

  /**
   * 随机播放的下一首：**一轮之内不重复**
   *
   * 袋子（ShuffleBag）自己管「本轮放过哪些」：queueVersion 变过就重开一轮。
   */
  private nextShuffleIndex(): number {
    return this.shuffleBag.pick(this.queue.length, this.queueVersion, this.currentIndex, true);
  }

  /**
   * 抽一签但不记（预取用）
   *
   * 见 ShuffleBag.pick 的 mark 参数：预取的那一签随时会作废，不能占本轮的名额。
   */
  private peekShuffleIndex(): number {
    return this.shuffleBag.pick(this.queue.length, this.queueVersion, this.currentIndex, false);
  }

  /**
   * 取走预取时预订的那一签（取走即作废）
   *
   * 返回 -1 表示没有可用的预订（没预取过、队列换过、当前这首已经变了），
   * 调用方退回自己抽签。
   */
  private takeReservedShuffle(): number {
    const index: number = this.reservedNext;
    const usable: boolean = index >= 0 && index < this.queue.length
      && this.reservedNextVersion === this.queueVersion
      && this.reservedFrom === this.currentIndex;
    this.reservedNext = -1;
    this.reservedNextVersion = -1;
    this.reservedFrom = -1;
    if (!usable) {
      return -1;
    }
    // 真的要播它了：按「本轮已放」记上
    this.shuffleBag.markPlayed(index);
    return index;
  }

  /** 当前这首变了：预取预订的那一签作废（随机/顺序都一样，下一首重新算） */
  private clearReservedNext(): void {
    this.reservedNext = -1;
    this.reservedNextVersion = -1;
    this.reservedFrom = -1;
  }

  /** 随机播放的上一首：先按本轮走过的记录往回退，没记录了就再随机一首没放过的 */
  private prevShuffleIndex(): number {
    while (this.shuffleHistory.length > 0) {
      const back: number | undefined = this.shuffleHistory.pop();
      if (back !== undefined && back >= 0 && back < this.queue.length && back !== this.currentIndex) {
        // 退回的这首马上要播：记进本轮已放
        this.shuffleBag.markPlayed(back);
        return back;
      }
    }
    return this.nextShuffleIndex();
  }

  /**
   * 一首放完了，按播放模式决定下一步
   *
   *   单曲循环：重放这一首（手动按上一首/下一首才是换歌）
   *   顺序播放：最后一首放完就停住（队列和当前曲目留着，可以重新点播放）
   *   列表循环 / 随机播放：交给 next()
   */
  private onTrackCompleted(): void {
    if (this.playMode === 'single' && this.currentIndex >= 0) {
      void this.playAt(this.currentIndex);
      return;
    }
    if (this.playMode === 'order' && this.currentIndex >= this.queue.length - 1) {
      this.finishQueue();
      return;
    }
    void this.next();
  }

  /** 顺序播放到底：停住，别继续出声也不占后台任务，队列留着让用户重播 */
  private finishQueue(): void {
    LxPlayer.getInstance().release();
    PlaybackService.getInstance().stopPlayback();
    this.clearLyric();
    this.setStatus('stopped', '播放完毕');
    AppStorage.setOrCreate(K_PROGRESS, 0);
  }

  /**
   * 播放模式：列表循环 -> 顺序播放 -> 单曲循环 -> 随机播放 -> 列表循环
   *
   * 改完要推给播控中心，否则那边显示的循环图标跟实际播放行为对不上。
   */
  cyclePlayMode(): string {
    if (this.playMode === 'list') {
      this.playMode = 'order';
    } else if (this.playMode === 'order') {
      this.playMode = 'single';
    } else if (this.playMode === 'single') {
      this.playMode = 'shuffle';
    } else {
      this.playMode = 'list';
    }
    AppStorage.setOrCreate(K_PLAY_MODE, this.playMode);
    PlaybackService.getInstance().updateLoopMode(this.playMode);
    this.persistPlayState(true);
    return this.playMode;
  }

  /** 播放模式的中文名（界面提示用） */
  playModeLabel(): string {
    if (this.playMode === 'order') {
      return '顺序播放';
    }
    if (this.playMode === 'single') {
      return '单曲循环';
    }
    if (this.playMode === 'shuffle') {
      return '随机播放';
    }
    return '列表循环';
  }

  /**
   * 「设置 - 播放设置 - 与其他应用同时播放」
   *
   * 设置项由 PlaySettings 落盘；这里额外把新值作用到当前播放器上，用户改完不用
   * 切歌就能生效（下一首本来也会带上新值，见 LxPlayer.preparePlayer）。
   */
  setPlayWithOthers(value: boolean): void {
    PlaySettings.getInstance().setPlayWithOthers(value);
    LxPlayer.getInstance().setPlayWithOthers(value);
  }

  /**
   * 「设置 - 播放设置 - 桌面歌词」（系统的歌词悬浮窗）
   *
   * 设置项由 PlaySettings 落盘；这里让播控服务立刻重新同步显隐，用户改完就见效，
   * 不必等下一首或重启。
   */
  setDesktopLyric(value: boolean): void {
    PlaySettings.getInstance().setDesktopLyric(value);
    PlaybackService.getInstance().refreshDesktopLyric();
  }

  /**
   * 「设置 - 播放设置 - 车载蓝牙歌词」
   *
   * 往 AVMetadata.singleLyricText 写「当前这一句」，由系统蓝牙模块送给车机／蓝牙音箱。
   * 改完立刻重推一次：打开时不必等下一句（当句就上去），关闭时把字段清掉。
   */
  setBluetoothLyric(value: boolean): void {
    PlaySettings.getInstance().setBluetoothLyric(value);
    PlaybackService.getInstance().refreshBluetoothLyric();
  }

  /**
   * 当前这首歌解析出来的播放链接（分享用）
   *
   * 优先拿这一轮已经在用的地址（播放时写进了元数据缓存），没有就按当前音质现解析一次。
   * 拿不到（音源失效、这首歌没有 musicInfo 等）返回空串，调用方分享时不带链接即可。
   *
   * 注意：平台给的播放地址大多带时效，分享出去的链接过一阵会失效——这是平台侧的规则，
   * 我们只能分享「当前解析出来的这一条」。
   */
  async currentMusicUrl(): Promise<string> {
    const item: SongItem | null = this.current;
    if (item === null || item.musicInfoJson.length === 0) {
      return '';
    }
    const key: string = mediaKeyOf(item.musicInfoJson);
    if (key.length > 0) {
      const cached: string = MediaCache.getInstance().getMusicUrl(key, item.quality);
      if (cached.length > 0) {
        return cached;
      }
    }
    const engine = SourceEngine.getInstance();
    if (!engine.isInited()) {
      return '';
    }
    try {
      return await engine.getMusicUrl(item.musicInfoJson, item.quality as LxQuality, item.source);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'resolve url for share failed: %{public}s', (e as Error).message);
      return '';
    }
  }

  /** 把一首歌插到当前播放的下一首 */
  addToQueue(item: SongItem, asNext: boolean = false): void {
    /*
     * 去重：这条路径（「下一首播放」/「添加到播放列表」）以前是**裸 push**，
     * 同一首歌点两次就多两行；跨来源拿到同一首歌时 id 还不一样，只按 id 也挡不住。
     * 现在按「id 或 歌名+歌手」判断，已经在队列里就只把它挪到目标位置，不再新增一行。
     */
    const currentSong: SongItem | null = this.current;
    const key: string = queueKeyOf(item);
    let existing: number = -1;
    for (let i = 0; i < this.queue.length; i++) {
      if (this.queue[i].id === item.id || queueKeyOf(this.queue[i]) === key) {
        existing = i;
        break;
      }
    }
    if (existing >= 0) {
      // Re-adding the playing song must preserve both its position and metadata.
      if (existing === this.currentIndex) {
        return;
      }
      this.queue.splice(existing, 1);
      if (existing < this.currentIndex) {
        this.currentIndex--;
      }
      hilog.info(0x0001, 'PlaySession', 'addToQueue：曲目已在队列（%{public}d），改为移动位置', existing);
    }
    if (asNext && this.currentIndex >= 0 && this.currentIndex < this.queue.length) {
      this.queue.splice(this.currentIndex + 1, 0, item);
    } else {
      this.queue.push(item);
    }
    if (currentSong !== null) {
      this.currentIndex = this.queue.indexOf(currentSong);
    }
    this.bumpQueueVersion();
    this.pushQueueState();
    this.notifyLibrary();
  }

  removeAt(index: number): void {
    if (index < 0 || index >= this.queue.length) {
      return;
    }
    const wasCurrent: boolean = index === this.currentIndex;
    this.queue.splice(index, 1);
    if (index < this.currentIndex) {
      this.currentIndex--;
    } else if (wasCurrent) {
      this.currentIndex = Math.min(this.currentIndex, this.queue.length - 1);
    }
    this.bumpQueueVersion();
    this.pushQueueState();
    this.notifyLibrary();
  }

  clearQueue(): void {
    this.setQueueExtend(null);
    this.queue = [];
    this.currentIndex = -1;
    this.bumpQueueVersion();
    LxPlayer.getInstance().release();
    // 没歌了就别再占着后台播放长时任务
    PlaybackService.getInstance().stopPlayback();
    this.clearLyric();
    this.setStatus('idle');
    this.pushQueueState();
    this.notifyLibrary();
  }

  // ------------------------------------------------------------ 收藏（我的 -> 收藏）

  /** 收藏这首歌（重复收藏会被忽略） */
  addFavorite(item: SongItem): boolean {
    for (const entry of this.favorites) {
      if (entry.id === item.id) {
        return false;
      }
    }
    this.favorites.unshift(item);
    this.publishFavorites();
    this.notifyLibrary();
    this.pushFavoriteStateToSystem();
    // 平台同步（总开关打开时才会真的发请求；关着时这一句只是空调用）
    emitFavoriteChange(item, true);
    return true;
  }

  /**
   * 把收藏名单发布到 AppStorage
   *
   * 歌曲行上的爱心用 @StorageLink 直接读这份名单：它自己判断实心/空心，不依赖
   * 宿主把状态传下去（懒加载列表不会因为宿主重绘就重跑已有的行）。
   */
  private publishFavorites(): void {
    const list: string[] = [];
    for (const entry of this.favorites) {
      list.push(entry.id);
    }
    publishFavoriteIds(list);
  }

  /**
   * 批量收藏：把一批歌加进收藏（已经在收藏里的跳过），返回实际加进去的数量
   *
   * 逐首调 addFavorite 的话每首都上行一次同步（整份 love 列表覆盖），
   * 一张几百首的歌单就是几百次；所以这里一次性改完，只通知一次。
   * 新收藏的排在最前面、并保持传入顺序（与单首收藏一致：最近收藏的在最上面）。
   */
  addFavorites(items: SongItem[]): number {
    const fresh: SongItem[] = [];
    for (const item of items) {
      let exists: boolean = false;
      // 同一批里也可能有重复 id，边收边比
      for (const entry of this.favorites) {
        if (entry.id === item.id) {
          exists = true;
          break;
        }
      }
      if (!exists) {
        for (const entry of fresh) {
          if (entry.id === item.id) {
            exists = true;
            break;
          }
        }
      }
      if (exists) {
        continue;
      }
      fresh.push(item);
    }
    if (fresh.length === 0) {
      return 0;
    }
    this.favorites = fresh.concat(this.favorites);
    const added: number = fresh.length;
    this.publishFavorites();
    this.notifyLibrary();
    this.pushFavoriteStateToSystem();
    // 批量收藏同样要同步到平台：一次收藏 50 首时，逐首发事件（同步侧自己排队串行）
    for (const item of fresh) {
      emitFavoriteChange(item, true);
    }
    return added;
  }

  /** 取消收藏 */
  removeFavorite(id: string): boolean {
    const remains: SongItem[] = [];
    let removed: SongItem | null = null;
    for (const entry of this.favorites) {
      if (entry.id !== id) {
        remains.push(entry);
      } else if (removed === null) {
        removed = entry;
      }
    }
    if (remains.length === this.favorites.length) {
      return false;
    }
    this.favorites = remains;
    this.publishFavorites();
    this.notifyLibrary();
    this.pushFavoriteStateToSystem();
    // 取消收藏 = 用户的明确意图：平台同步会把平台账号里对应的「喜欢」也删掉
    if (removed !== null) {
      emitFavoriteChange(removed as SongItem, false);
    }
    return true;
  }

  /**
   * 批量取消收藏：把一批歌从收藏里摘掉，返回实际摘掉的数量
   *
   * 与 addFavorites 同一个理由：逐首调 removeFavorite 的话每首都会上行一次同步
   * （整份 love 列表覆盖），所以这里一次性改完、只通知一次。
   * 歌单详情页多选里的「取消收藏」走的就是它（内置收藏歌单里删歌 / 取消收藏）。
   */
  removeFavorites(ids: string[]): number {
    if (ids.length === 0) {
      return 0;
    }
    const remains: SongItem[] = [];
    const removedItems: SongItem[] = [];
    for (const entry of this.favorites) {
      if (ids.indexOf(entry.id) < 0) {
        remains.push(entry);
      } else {
        removedItems.push(entry);
      }
    }
    const removed: number = this.favorites.length - remains.length;
    if (removed === 0) {
      return 0;
    }
    this.favorites = remains;
    this.publishFavorites();
    this.notifyLibrary();
    this.pushFavoriteStateToSystem();
    // 批量取消收藏同样按用户的明确意图同步删除平台侧的「喜欢」
    for (const item of removedItems) {
      emitFavoriteChange(item, false);
    }
    return removed;
  }

  clearFavorites(): void {
    if (this.favorites.length === 0) {
      return;
    }
    const removedItems: SongItem[] = this.favorites;
    this.favorites = [];
    this.publishFavorites();
    this.notifyLibrary();
    this.pushFavoriteStateToSystem();
    for (const item of removedItems) {
      emitFavoriteChange(item, false);
    }
  }

  isFavorite(id: string): boolean {
    for (const entry of this.favorites) {
      if (entry.id === id) {
        return true;
      }
    }
    return false;
  }

  /**
   * 本地音乐被删掉了：把已经打不开的条目从收藏 / 历史 / 队列里一起摘掉
   *
   * 摘掉的原因很直接 —— 文件已经删了，留着就是点一下就报错的幽灵条目。
   * 正在播的那首被删掉就停住：继续放只会对着一个不存在的文件读到错误。
   *
   * @param ids      这些本地条目的 SongItem.id
   * @param songKeys 这些歌的「歌名 + 歌手」键：v1 迁移来的旧流水没有 id，
   *                 要靠它把旧记录也从播放历史里摘掉（见 ListenLog.removeSongs）
   */
  dropLocalSongs(ids: string[], songKeys: string[] = []): void {
    if (ids.length === 0) {
      return;
    }
    const currentId: string = this.current !== null ? this.current.id : '';

    const keptFavorites: SongItem[] = [];
    for (const entry of this.favorites) {
      if (!ids.includes(entry.id)) {
        keptFavorites.push(entry);
      }
    }
    const favoritesChanged: boolean = keptFavorites.length !== this.favorites.length;
    if (favoritesChanged) {
      this.favorites = keptFavorites;
      this.publishFavorites();
      this.pushFavoriteStateToSystem();
    }

    // 播放历史也摘掉：历史现在由 ListenLog 统一记，按历史行 id 删掉这些歌的全部流水
    // （只删这一首的记录，收藏 / 队列在下面各自处理；本地文件在调这里之前已经删掉了）。
    // 旧流水（v1 迁移）没有 id，所以再给一份「歌名 + 歌手」兜底。
    ListenLog.getInstance().removeSongs(ids, songKeys);

    const keptQueue: SongItem[] = [];
    let queueChanged: boolean = false;
    for (const entry of this.queue) {
      if (ids.includes(entry.id)) {
        queueChanged = true;
        continue;
      }
      keptQueue.push(entry);
    }
    if (queueChanged) {
      this.setQueueExtend(null);
      this.queue = keptQueue;
      // 当前下标要按「还在播的那首歌」重新认一遍，不能沿用旧下标
      let nextIndex: number = -1;
      if (currentId.length > 0) {
        for (let i = 0; i < keptQueue.length; i++) {
          if (keptQueue[i].id === currentId) {
            nextIndex = i;
            break;
          }
        }
      }
      const stoppedCurrent: boolean = currentId.length > 0 && nextIndex < 0;
      this.currentIndex = nextIndex;
      this.bumpQueueVersion();
      if (stoppedCurrent) {
        LxPlayer.getInstance().release();
        PlaybackService.getInstance().stopPlayback();
        this.clearLyric();
        this.setStatus('idle', '这首歌已从本地音乐移除');
      }
    } else if (ids.includes(currentId)) {
      // 队列里没有但正在播（理论上不会发生），保险起见一样停掉
      LxPlayer.getInstance().release();
      this.setStatus('idle', '这首歌已从本地音乐移除');
    }

    this.pushQueueState();
    this.persistPlayState(true);
    this.notifyLibrary();
  }

  formatProgress(seconds: number): string {
    return formatTime(seconds);
  }

  formatDuration(seconds: number): string {
    return formatTime(seconds);
  }

  // -------------------------------------------------------------- 队列补歌（心动模式）
  /** 「播放列表拉到底时补歌」的加载器 */
  private queueExtendGeneration: number = 0;

  private queueExtendLoader: ((count: number) => Promise<SongItem[]>) | null = null;

  /** 注册/注销拉到底补歌的加载器（换队列时会自动清掉） */
  setQueueExtend(loader: ((count: number) => Promise<SongItem[]>) | null): void {
    this.queueExtendGeneration++;
    this.queueExtendLoader = loader;
  }

  /** 当前队列是否支持拉到底补歌 */
  get canExtendQueue(): boolean {
    return this.queueExtendLoader !== null;
  }

  /** 让加载器再给 count 首并追加到队尾，返回真正新增的条数 */
  async requestQueueExtend(count: number): Promise<number> {
    const loader: ((count: number) => Promise<SongItem[]>) | null = this.queueExtendLoader;
    if (loader === null || count <= 0) {
      return 0;
    }
    const generation: number = this.queueExtendGeneration;
    let obtained: SongItem[] = [];
    try {
      obtained = await loader(count);
    } catch (e) {
      return 0;
    }
    if (generation !== this.queueExtendGeneration || loader !== this.queueExtendLoader || obtained.length === 0) {
      return 0;
    }
    return this.appendToQueue(obtained);
  }

  /** 追加到队尾（按 id 去重），返回新增条数 */
  /**
   * 恢复播放现场之后，把队列里的重复条目清掉
   *
   * 为什么需要：旧版本的 `addToQueue` 不做去重，存档里可能已经存进了重复；
   * 那些重复会一直跟着队列走（每次追加又只跟「新来的」比），于是用户看到的
   * 播放列表里就是同一首歌两行。这里在恢复时统一清一次。
   *
   * 清理时保住 currentIndex 指向的那一条（同名的保留**第一条**，其余删掉）。
   */
  private dedupeQueueAfterRestore(): void {
    if (this.queue.length <= 1) {
      return;
    }
    const keepIds: Set<string> = new Set<string>();
    const keepKeys: Set<string> = new Set<string>();
    const next: SongItem[] = [];
    let removed: number = 0;
    const currentSong: SongItem | null = this.currentIndex >= 0 && this.currentIndex < this.queue.length
      ? this.queue[this.currentIndex] : null;
    // 当前这首一定要留下：先它，再按原顺序补
    if (currentSong !== null) {
      next.push(currentSong);
      keepIds.add(currentSong.id);
      keepKeys.add(queueKeyOf(currentSong));
    }
    for (const song of this.queue) {
      if (currentSong !== null && song === currentSong) {
        continue;
      }
      const key: string = queueKeyOf(song);
      if (keepIds.has(song.id) || keepKeys.has(key)) {
        removed += 1;
        continue;
      }
      keepIds.add(song.id);
      keepKeys.add(key);
      next.push(song);
    }
    if (removed === 0) {
      return;
    }
    this.setQueueExtend(null);
    this.queue = next;
    this.currentIndex = 0;
    this.bumpQueueVersion();
    hilog.info(0x0001, 'PlaySession', '恢复现场：清掉 %{public}d 条重复，队列 %{public}d 首',
      removed, this.queue.length);
  }

  /**
   * 清空播放队列（设置页「重新加载候选池」用）
   *
   * 只清队列与当前位置，不动播放器：正在响的那首会继续放完，
   * 但队列里已经没有它，播完就不会再自动往下走。
   */
  /**
   * 预填队列（启动时用）：只替换队列，不切歌、不出声
   *
   * 与 `setQueueAndPlay` 的区别就是「不 playAt」——启动时用户还没点播放，
   * 不该突然出声。之后用户在探索页点播放时，`playAt(0)` 直接就能用这份队列。
   */
  prefillQueue(items: SongItem[]): number {
    if (items.length === 0) {
      return 0;
    }
    // 先按「歌名+歌手」去重，避免上游给的批次里自带重复
    const out: SongItem[] = [];
    const seen: Set<string> = new Set<string>();
    for (const item of items) {
      const key: string = queueKeyOf(item);
      if (seen.has(key)) {
        continue;
      }
      seen.add(key);
      out.push(item);
    }
    this.setQueueExtend(null);
    this.queue = out;
    this.currentIndex = 0;
    this.bumpQueueVersion();
    this.pushQueueState();
    this.notifyLibrary();
    hilog.info(0x0001, 'PlaySession', '预填队列 %{public}d 首（原始 %{public}d）', out.length, items.length);
    return out.length;
  }

  clearAllQueue(): void {
    const had: number = this.queue.length;
    this.setQueueExtend(null);
    this.queue = [];
    this.currentIndex = -1;
    this.bumpQueueVersion();
    this.pushQueueState();
    this.notifyLibrary();
    if (had > 0) {
      hilog.info(0x0001, 'PlaySession', '队列已清空（原有 %{public}d 首）', had);
    }
  }

  appendToQueue(items: SongItem[]): number {
    if (items.length === 0) {
      return 0;
    }
    /*
     * 去重按**两个键**：
     *   1. 平台 id —— 同一来源的同一首歌；
     *   2. 歌名 + 歌手 —— 不同来源拿到的同一首歌 id 不一样（一个 网易 id、一个 QQ mid），
     *      只按 id 去重时它们在队列里会各占一行，看起来就是「重复加载」。
     */
    const knownIds: Set<string> = new Set<string>();
    const knownKeys: Set<string> = new Set<string>();
    for (const queued of this.queue) {
      knownIds.add(queued.id);
      knownKeys.add(queueKeyOf(queued));
    }
    let added: number = 0;
    let skipped: number = 0;
    for (const item of items) {
      const key: string = queueKeyOf(item);
      if (knownIds.has(item.id) || knownKeys.has(key)) {
        skipped += 1;
        continue;
      }
      knownIds.add(item.id);
      knownKeys.add(key);
      this.queue.push(item);
      added += 1;
    }
    if (skipped > 0) {
      // 有重复说明上游（探索/刷歌）给了重复条目，日志里要能看见，不然只能靠肉眼发现
      hilog.info(0x0001, 'PlaySession', 'appendToQueue：新增 %{public}d，跳过重复 %{public}d，队列 %{public}d',
        added, skipped, this.queue.length);
    }
    if (added > 0) {
      this.bumpQueueVersion();
      this.pushQueueState();
      this.notifyLibrary();
    }
    return added;
  }

}

/**
 * 把一次「收藏 / 取消收藏」发给平台同步（见 core/sync/FavoriteEventBus.ets）
 *
 * 为什么不直接在 PlaySession 里调 PlatformPush：那会形成
 * PlaySession -> PlatformPush -> PlaySession 的循环依赖。事件总线是零依赖的中间层，
 * 没人订阅时（没开平台同步、或同步模块还没 init）这次调用什么都不会发生。
 *
 * 载荷只带同步需要的三样东西：条目 id（本机身份键）、来源平台、musicInfoJson
 * （平台侧数字 id / songmid / songType 都在 JSON 里）。
 */
function emitFavoriteChange(item: SongItem, add: boolean): void {
  emitFavoriteEvent({
    itemId: item.id,
    name: item.name,
    singer: item.singer,
    source: item.source,
    musicInfoJson: item.musicInfoJson,
    add: add,
  });
}

/** 队列去重键：歌名 + 歌手（去空格、转小写） */
function queueKeyOf(item: SongItem): string {
  const name: string = item.name.trim().toLowerCase();
  const singer: string = item.singer.trim().toLowerCase();
  return name + '|' + singer;
}
