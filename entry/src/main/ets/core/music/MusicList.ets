import { LxRequestOptions, lxRequest } from '../source/LxHttp';
import {
  aes128EcbPkcs7EncryptBytes,
  fromBase64,
  md5Hex,
  toBase64,
  utf8Bytes,
} from './LxCrypto';
import { decodeAes128EcbPkcs7Text } from './PlatformCrypto';
import { wyCsrfFromCookie, wyWeapiForm } from './WyWeapi';
import {
  LxMusicInfo,
  LxQualityItem,
  QS_APP_HEADERS,
  appendWyExtendQualities,
  decodeName,
  formatPlayTime,
  formatSingerName,
  mgImageUrl,
  qsCoverOf,
  qsDeviceQuery,
  qsTrackToInfo,
  sizeFormate,
} from './MusicSearch';
import { musicIdOf } from './MusicId';
import { musicCookieHeader } from './MusicAccount';
import { aliasOfMusicInfo, subtitleOfMusicInfo } from './SongMeta';

/**
 * 内置「歌单广场 / 排行榜」（宿主侧）
 *
 * 为什么需要它：与搜索同理，洛雪自定义源的协议里只有 musicUrl / lyric / pic，
 * 歌单与排行榜来自洛雪 App 内置的平台 SDK（src/utils/musicSdk/{kw,kg,tx,wy,mg}/
 * songList.js 与 leaderboard.js），所以这里把那部分逻辑移植到 ArkTS。
 *
 * 与搜索的关系：这边只负责「拿到一份 musicInfo 列表」，播放链接照旧交给导入的源规则解析。
 * 榜单列表（getBoards）在洛雪里就是各平台写死的数组，这里一并照搬（只保留有名字的前若干条）。
 *
 * ⚠️ 网易(wy)：洛雪走 weapi（AES-CBC 双层 + RSA）与 linuxapi，本工程没有移植这套
 * 签名（RSA 未实现），且洛雪那边的 wy 端点已被标记为过期。这里改用网易的明文 web 接口
 * （/api/playlist/list、/api/v6/playlist/detail、/api/song/detail）做「尽力而为」的实现，
 * 可能失效；失效时界面会显示该平台的错误信息，不影响其它来源。
 *
 * 明文接口有两个坑，细节见 wyHeaders 与 wyPlaylistDetail 的注释：请求必须带
 * `Cookie: os=pc`，且取歌要以 `trackIds` 为准（`tracks` 会被砍成开头的试听预览）。
 */

// ------------------------------------------------------------------ 类型

/** 歌单页的排序页签（对应洛雪 sortList） */
export interface LxSortItem {
  name: string;
  tid: string;
  id: string;
}

/** 歌单广场/推荐里的一条歌单 */
export interface LxPlaylistItem {
  id: string;
  name: string;
  author: string;
  img: string;
  desc: string;
  playCount: string;
  total: number;
  time: string;
  source: string;
}

/** 排行榜里的一张榜 */
export interface LxBoardItem {
  id: string;
  name: string;
  bangid: string;
  source: string;
}

/** 歌单/榜单的附加信息 */
export interface LxListInfo {
  name: string;
  img: string;
  desc: string;
  author: string;
  playCount: string;
}

/** 歌单/榜单的歌曲页 */
export interface LxListDetail {
  list: LxMusicInfo[];
  total: number;
  info: LxListInfo;
}

/** 「在线歌单 / 在线榜单」详情页的路由参数 */
export interface OnlineRoute {
  /** 'playlist' = 歌单，'board' = 榜单 */
  kind: string;
  source: string;
  id: string;
  name: string;
  cover: string;
}

/** 支持歌单广场与排行榜的平台（与内置搜索保持一致） */
export const LIST_PLATFORMS: string[] = ['kw', 'kg', 'mg', 'tx', 'wy', 'qs'];

export const PLATFORM_NAMES: Record<string, string> = {
  'kw': '酷我',
  'kg': '酷狗',
  'mg': '咪咕',
  'tx': 'QQ',
  'wy': '网易',
  // 汽水音乐：只有内置搜索与播放（见 MusicSearch 的 qs 分支），歌单广场 / 榜单没接
  'qs': '汽水',
};

export function platformName(id: string): string {
  const name: string = PLATFORM_NAMES[id];
  return name !== undefined ? name : id;
}

export function isListSupported(source: string): boolean {
  return LIST_PLATFORMS.includes(source);
}

// ------------------------------------------------------------------ 取值工具

function asString(v: Object | undefined): string {
  if (v === undefined || v === null) {
    return '';
  }
  if (typeof v === 'string') {
    return v as string;
  }
  if (typeof v === 'number' || typeof v === 'boolean') {
    return JSON.stringify(v);
  }
  return '';
}

function asNumber(v: Object | undefined): number {
  if (typeof v === 'number') {
    return v as number;
  }
  const n: number = Number.parseInt(asString(v), 10);
  return Number.isNaN(n) ? 0 : n;
}

function asObjectArray(v: Object | undefined): Object[] {
  return Array.isArray(v) ? v as Object[] : [];
}

function asRecord(v: Object | undefined): Record<string, Object> {
  if (v === undefined || v === null) {
    return {};
  }
  if (typeof v === 'object' && !Array.isArray(v)) {
    return v as Record<string, Object>;
  }
  return {};
}

/**
 * 歌单简介的展示文本
 *
 * 各平台回的简介都是 HTML 片段：酷我直接用 `<br><br>` 分段，酷狗整段带标签，
 * QQ 是 `<br>`，网易偶尔夹实体。直接塞给 Text 会把 `<br>` 当文字画出来，
 * 所以统一在这里洗成纯文本：换行标签还原成真换行、其余标签去掉、实体解码、
 * 连续空行压成一行、行内空白压成单个空格。
 *
 * 顺序是「先剥标签、后解实体」：反过来的话原文里写着的 `&lt;br&gt;`（本意是字面量）
 * 会被解码成 `<br>` 再当成换行，而且解码出的 `<` 与后面的 `>` 会被当成一个标签整段吃掉。
 */
export function descText(raw: string): string {
  if (raw.length === 0) {
    return '';
  }
  // 换行标签先还原成真的换行：<br> / <br/> / <br /> 三种写法，外加块级结束标签
  let text: string = raw.replace(/<br\s*\/?>/gi, '\n');
  text = text.replace(/<\/(p|div|li|h[1-6])>/gi, '\n');
  // 剩下的标签整段丢掉，只留标签之间的文字
  let stripped: string = '';
  let depth: number = 0;
  for (let i = 0; i < text.length; i++) {
    const ch: string = text.charAt(i);
    if (ch === '<') {
      depth++;
      continue;
    }
    if (ch === '>') {
      if (depth > 0) {
        depth--;
      }
      continue;
    }
    if (depth === 0) {
      stripped += ch;
    }
  }
  const kept: string[] = [];
  for (const line of decodeName(stripped).split('\n')) {
    const trimmed: string = line.replace(/\s+/g, ' ').trim();
    // 连续空行只保留一行
    if (trimmed.length === 0 && (kept.length === 0 || kept[kept.length - 1].length === 0)) {
      continue;
    }
    kept.push(trimmed);
  }
  while (kept.length > 0 && kept[kept.length - 1].length === 0) {
    kept.pop();
  }
  return kept.join('\n');
}

/** 洛雪的 formatPlayCount：播放量 -> 「1.2万 / 3.4亿」 */
function formatPlayCount(num: number): string {
  if (!num) {
    return '';
  }
  if (num > 100000000) {
    return `${Math.trunc(num / 10000000) / 10}亿`;
  }
  if (num > 10000) {
    return `${Math.trunc(num / 1000) / 10}万`;
  }
  return `${num}`;
}

/** 毫秒时间戳 -> YYYY-MM-DD（洛雪的 dateFormat(x, 'Y-M-D')） */
function dateFormat(ms: number): string {
  if (!ms || ms <= 0) {
    return '';
  }
  const date = new Date(ms);
  const year: number = date.getFullYear();
  const month: number = date.getMonth() + 1;
  const day: number = date.getDate();
  return `${year}-${month < 10 ? '0' : ''}${month}-${day < 10 ? '0' : ''}${day}`;
}

/**
 * 歌手数组按字段名拼接（洛雪的 formatSingerName(singers, key)）。
 * 内置搜索里的 formatSingerName 固定取 name 字段，酷狗榜单的字段叫 author_name，
 * 所以这里单独来一个带字段名的版本。
 */
function joinSingerField(list: Object | undefined, key: string): string {
  if (Array.isArray(list)) {
    const names: string[] = [];
    for (const raw of list as Object[]) {
      if (typeof raw === 'string') {
        const text: string = raw as string;
        if (text.length > 0) {
          names.push(text);
        }
        continue;
      }
      const name: string = asString(asRecord(raw)[key]);
      if (name.length > 0) {
        names.push(name);
      }
    }
    return decodeName(names.join('、'));
  }
  return decodeName(asString(list));
}

// ------------------------------------------------------------------ HTTP

interface FetchOptions {
  method?: string;
  headers?: Record<string, string>;
  body?: Object;
  form?: Record<string, string>;
  rawText?: boolean;
  timeout?: number;
}

interface FetchResult {
  status: number;
  body: Object | string;
}

/** 发起一次请求；响应可 JSON 解析时 body 是对象，否则是原始文本 */
function httpFetch(url: string, options?: FetchOptions): Promise<FetchResult> {
  return new Promise<FetchResult>((resolve, reject) => {
    const opts: LxRequestOptions = {
      method: options !== undefined && options.method !== undefined ? options.method : 'get',
      timeout: options !== undefined && options.timeout !== undefined ? options.timeout : 15000,
    };
    if (options !== undefined) {
      if (options.headers !== undefined) {
        opts.headers = options.headers;
      }
      if (options.body !== undefined) {
        opts.body = options.body;
      }
      if (options.form !== undefined) {
        opts.form = options.form;
      }
      if (options.rawText !== undefined) {
        opts.rawText = options.rawText;
      }
    }
    lxRequest(url, opts, (resp) => {
      resolve({ status: resp.statusCode, body: resp.body });
    }, (message: string) => {
      reject(new Error(`请求失败：${message}`));
    });
  });
}

/** 要求响应是 JSON 对象 */
function resultRecord(result: FetchResult, label: string): Record<string, Object> {
  const body = result.body;
  if (body !== null && typeof body === 'object' && !Array.isArray(body)) {
    return body as Record<string, Object>;
  }
  if (typeof body === 'string') {
    // 少数接口返回非标准 JSON，再兜底解析一次
    try {
      const parsed = JSON.parse(body as string) as Object;
      if (parsed !== null && typeof parsed === 'object' && !Array.isArray(parsed)) {
        return parsed as Record<string, Object>;
      }
    } catch (e) {
      // 落到下面统一报错
    }
    // 解析不了就把响应开头带上：接口改成返回 HTML / 加密串时，日志里能直接看到原因
    const text: string = body as string;
    const head: string = text.length > 200 ? text.substring(0, 200) : text;
    throw new Error(`${label}返回格式异常（HTTP ${result.status}）：${head}`);
  }
  throw new Error(`${label}返回格式异常（HTTP ${result.status}）`);
}

/** 要求响应是文本 */
function resultText(result: FetchResult, label: string): string {
  const body = result.body;
  if (typeof body === 'string') {
    return body as string;
  }
  throw new Error(`${label}返回格式异常（HTTP ${result.status}）`);
}

async function fetchRecord(url: string, options: FetchOptions | undefined, label: string,
  ): Promise<Record<string, Object>> {
  return resultRecord(await httpFetch(url, options), label);
}

// ------------------------------------------------------------------ 歌曲构造

/** 构造一首歌需要的字段（各平台解析函数填这个，由 createSong 统一产出 LxMusicInfo） */
interface SongSeed {
  singer: string;
  name: string;
  albumName: string;
  albumId: string;
  songmid: string;
  source: string;
  interval: string;
  img: string;
  types: LxQualityItem[];
  _types: Record<string, LxQualityItem>;
  hash?: string;
  songId?: string;
  albumMid?: string;
  strMediaMid?: string;
  copyrightId?: string;
  /** 别名（平台给的译名），没有就不传；见 MusicSearch 的 LxMusicInfo.alias */
  alias?: string;
  /** 出处（「TV动画《…》片头曲」这类），没有就不传；见 MusicSearch 的 LxMusicInfo.subtitle */
  subtitle?: string;
}

function createSong(seed: SongSeed): LxMusicInfo {
  const info: LxMusicInfo = {
    name: seed.name,
    singer: seed.singer,
    source: seed.source,
    songmid: seed.songmid,
    albumName: seed.albumName,
    albumId: seed.albumId,
    interval: seed.interval,
    img: seed.img,
    types: seed.types,
    _types: seed._types,
    typeUrl: {},
    lrc: null,
    otherSource: null,
  };
  // 这些字段各平台不一样，为空的必须「不写」：源脚本普遍写 `musicInfo.hash ?? musicInfo.songmid`，
  // 写空串会让 ?? 不回退，取流参数就变成空的了。
  if (seed.hash !== undefined && seed.hash.length > 0) {
    info.hash = seed.hash;
  }
  if (seed.songId !== undefined && seed.songId.length > 0) {
    info.songId = seed.songId;
  }
  if (seed.albumMid !== undefined && seed.albumMid.length > 0) {
    info.albumMid = seed.albumMid;
  }
  if (seed.strMediaMid !== undefined && seed.strMediaMid.length > 0) {
    info.strMediaMid = seed.strMediaMid;
  }
  if (seed.copyrightId !== undefined && seed.copyrightId.length > 0) {
    info.copyrightId = seed.copyrightId;
  }
  if (seed.alias !== undefined && seed.alias.length > 0) {
    info.alias = seed.alias;
  }
  if (seed.subtitle !== undefined && seed.subtitle.length > 0) {
    info.subtitle = seed.subtitle;
  }
  return info;
}

/** 追加一档音质（同音质只留第一条） */
function addType(types: LxQualityItem[], map: Record<string, LxQualityItem>,
  quality: string, size: string, hash: string): void {
  if (Object.keys(map).includes(quality)) {
    return;
  }
  const item: LxQualityItem = { type: quality, size: size };
  if (hash.length > 0) {
    item.hash = hash;
  }
  types.push(item);
  map[quality] = item;
}

/** 空的歌词/额外信息占位 */
function emptyListInfo(name: string): LxListInfo {
  return { name: name, img: '', desc: '', author: '', playCount: '' };
}

// ------------------------------------------------------------------ 分派

export function sortListOf(source: string): LxSortItem[] {
  if (source === 'kw') {
    return KW_SORTS;
  }
  if (source === 'kg') {
    return KG_SORTS;
  }
  if (source === 'mg') {
    return MG_SORTS;
  }
  if (source === 'tx') {
    return TX_SORTS;
  }
  if (source === 'wy') {
    return WY_SORTS;
  }
  if (source === 'qs') {
    // 汽水只有一条「推荐」流（发现页），没有分类页签
    return QS_SORTS;
  }
  return [];
}

/** 歌单广场/推荐歌单 */
export async function getRecommendPlaylists(source: string, sortId: string, page: number,
  ): Promise<LxPlaylistItem[]> {
  if (source === 'kw') {
    return await kwPlaylists(sortId, page);
  }
  if (source === 'kg') {
    return await kgPlaylists(sortId, page);
  }
  if (source === 'mg') {
    return await mgPlaylists(sortId, page);
  }
  if (source === 'tx') {
    return await txPlaylists(sortId, page);
  }
  if (source === 'wy') {
    return await wyPlaylists(page);
  }
  if (source === 'qs') {
    return await qsPlaylists(page);
  }
  throw new Error(`暂不支持该平台的推荐歌单：${source}`);
}

/**
 * 从「歌单链接」里抠 id 的规则（与 PlaylistLink 的 listDetailLink 同一口径，这里只做兜底解析）
 *
 * 每个平台给一组正则，按顺序试：网易既有 `playlist?id=` 也有 `/playlist/<id>/<x>/` 两种分享形态，
 * 只写第一种的话，老数据里那种没有查询串的链接就还原不出 id。
 */
const LIST_LINK_PATTERNS: Record<string, RegExp[]> = {
  'wy': [/[?&]id=(\d+)/, /\/playlist\/(\d+)/],
  'tx': [/\/playlist\/(\d+)/, /[?&](?:disstid|id)=(\d+)/],
  'kw': [/\/playlist(?:_detail)?\/(\d+)/, /[?&](?:pid|id)=(\d+)/],
  'mg': [/\/playlist\/(\d+)/, /[?&](?:playlistId|id)=(\d+)/],
  'kg': [/\/(\d+)\.html/, /[?&](?:specialid|id)=(\d+)/, /\/songlist\/(gcid_[0-9A-Za-z]+)/],
};

/**
 * 平台自己给歌单 id 加的**编码前缀**（不是垃圾，是接口口径的一部分）
 *
 * 目前只有酷狗有：歌单广场（kgPlaylists）把精选集 id 写成 `id_${specialid}`，
 * 而详情接口只认 `id_` 后面那串数字。
 *
 * 刻意**不动**的两种：
 *   - 酷狗的 `gcid_xxx`：那是用户歌单（global_collection_id）的**真实 id 形态**，
 *     剥掉就没有 id 了，由 kgPlaylistDetail 拿它去换 specialid；
 *   - 酷我的 `digest-<digest>__<pid>`：`digest` 决定要不要先查 sourceid（digest 5 那条路），
 *     剥掉会少一次解析，由 kwPlaylistDetail 自己拆。
 *
 * 放在入口做，是为了让「从歌单广场导入 / 从收藏打开 / 从原歌单更新」三条路
 * 拿到的 id 形态完全一致 —— 此前只有广场那条路会剥 `id_`，另外两条会把
 * `id_123` 原样拼进详情 URL。
 */
function platformIdOf(source: string, id: string): string {
  if (source === 'kg' && id.startsWith('id_')) {
    return id.substring('id_'.length);
  }
  return id;
}

/** 只做「剥平台前缀 + 从分享链接抠 id」这两步，平台内编码交给 platformIdOf */
function rawListIdOf(source: string, raw: string): string {
  let id: string = raw.trim();
  if (id.length === 0) {
    return id;
  }
  const prefix: string = `${source}__`;
  if (id.startsWith(prefix)) {
    id = id.substring(prefix.length).trim();
  }
  if (id.length === 0) {
    return id;
  }
  if (id.startsWith('http://') || id.startsWith('https://')) {
    const patterns: RegExp[] | undefined = LIST_LINK_PATTERNS[source];
    if (patterns !== undefined) {
      for (const pattern of patterns) {
        const matched: RegExpMatchArray | null = id.match(pattern);
        if (matched !== null && matched[1] !== undefined && matched[1].length > 0) {
          return matched[1];
        }
      }
    }
    // 认不出链接里的 id 就原样往下传：让接口把真实错误报出来，别在这里编一个 id
    return id;
  }
  return id;
}

/**
 * 把调用方给的「歌单标识」收敛成平台侧**裸 id**（各平台详情函数的唯一入口口径）
 *
 * 为什么必须有这一层（群反馈 2026-11-21 02:11，Rote Sonne 截图「更新失败：网易歌单详情接口返回异常」）：
 * `PlaylistDetailView.updateFromSource` 回源时传的是本地歌单里存的 `sourceListId`，
 * 而它的形态是**洛雪列表标识** `${平台}__${歌单id}`（`LocalLibrary.sourceListIdOf`），
 * 老数据里还可能是 `${平台}__https://…?id=…`（整条分享链接，见 normalizeSourceListId）。
 * 这些字符串直接拼进接口 URL 就是 `id=wy__2102211118` —— 实测 2026-11-23 逐平台复核：
 *   wy `{"code":400,"message":"请求参数错误"}`
 *   kw `{"result":"ok","total":0}`（**不报错**，只是回一张空歌单 —— 最隐蔽的一家）
 *   kg 错误页（无 `global.data`）
 *   mg `{"code":"299999"}`
 *   tx `{"code":-1}`
 * 也就是说「带前缀就当裸 id 用」在**五个平台全都会坏**，只是网易先被用户撞上。
 * 首次导入走的是解析出来的 `link.id`（已经是裸 id），所以这个坑只在「从原歌单更新」上炸。
 *
 * 这里只在**入口**收敛一次，各平台解析函数拿到的永远是裸 id：
 *   `wy__2102211118`                    -> `2102211118`
 *   `wy__https://music.163.com/playlist?id=2102211118&uct2=…` -> `2102211118`
 *   `kg__id_3339907`                    -> `3339907`
 *   `kg__gcid_3z18r5q99zaz0b6`          -> `gcid_3z18r5q99zaz0b6`（酷狗用户歌单的真实 id）
 *   `kw__digest-5__3676839501`          -> `digest-5__3676839501`（酷我要靠 digest 判断口径）
 */
function bareListIdOf(source: string, raw: string): string {
  return platformIdOf(source, rawListIdOf(source, raw));
}

/** 歌单里的歌曲 */
export async function getPlaylistDetail(source: string, id: string, page: number,
  ): Promise<LxListDetail> {
  // 入口统一收敛成裸 id：调用方可能给 `wy__123` / 整条分享链接 / `id_123`（见 bareListIdOf）
  const listId: string = bareListIdOf(source, id);
  if (source === 'kw') {
    return await kwPlaylistDetail(listId, page);
  }
  if (source === 'kg') {
    return await kgPlaylistDetail(listId);
  }
  if (source === 'mg') {
    return await mgPlaylistDetail(listId, page);
  }
  if (source === 'tx') {
    return await txPlaylistDetail(listId, page);
  }
  if (source === 'wy') {
    return await wyPlaylistDetail(listId, page, '');
  }
  if (source === 'qs') {
    return await qsPlaylistDetail(listId, page);
  }
  throw new Error(`暂不支持该平台的歌单：${source}`);
}

/** 拉全量歌单时的进度（导入面板用来显示「正在获取 x/y」） */
export interface PlaylistDetailProgress {
  page: number;
  loaded: number;
  total: number;
}

/** 翻页上限：咪咕一页 30 首，40 页 ≈ 1200 首，够覆盖常见歌单又不会无限翻 */
const MAX_DETAIL_PAGES: number = 40;

/**
 * 歌单的全部歌曲（对应洛雪的 getListDetailAll）
 *
 * 各平台一页给多少差别很大：酷我一次 1000 首、网易一次最多 1000 首、酷狗与 QQ
 * 不分页（一次给全），只有咪咕是一页 30 首。所以这里统一翻页，并且以
 * 「这一页没带来新歌」作为终止条件 —— 不分页的平台第二页会原样再给一份，
 * 靠这个判断停住，不会空转。
 */
export async function getPlaylistDetailAll(source: string, id: string,
  onProgress?: (progress: PlaylistDetailProgress) => void): Promise<LxListDetail> {
  const listId: string = bareListIdOf(source, id);
  const merged: LxMusicInfo[] = [];
  /**
   * **之前页**里已经出现过的歌曲 id（只用于判断「这一页有没有新内容」）。
   *
   * 为什么不是「收进来的所有 id」：一张歌单里同一首歌出现两次是**合法**的，
   * 而按 id 全量去重会把第二次出现的那条吃掉 —— 群反馈 2026-11-20 15:19
   * （CharlotteZero「歌单导入永远少一首歌」）就是这种：那张歌单里有一条重复曲目，
   * 于是每次导入都比线上少一首。现在**同一页内的重复条目原样保留**，
   * 重复要不要清理由歌单菜单里的「检查重复歌曲」决定，导入不替用户做决定。
   */
  const seen: Set<string> = new Set<string>();
  let info: LxListInfo = emptyListInfo('');
  let total: number = 0;
  let page: number = 1;
  while (page <= MAX_DETAIL_PAGES) {
    const detail: LxListDetail = await getPlaylistDetail(source, listId, page);
    if (detail.info.name.length > 0 && info.name.length === 0) {
      info = detail.info;
    } else if (info.name.length > 0 && info.img.length === 0 && detail.info.img.length > 0) {
      // 咪咕的歌曲列表接口不带封面，歌单信息接口才带；第一页没补上就在这里补
      info = detail.info;
    }
    if (detail.total > total) {
      total = detail.total;
    }
    /**
     * added = 这一页带来了几首**前几页没有**的歌（终止条件用）。
     * 同一页内重复出现的条目仍然收进 merged（`added` 只算一次，避免把
     * 「整页都是重复」误判成「有新内容」而无限翻页）。
     */
    let added: number = 0;
    const pageKeys: string[] = [];
    for (const song of detail.list) {
      const key: string = musicIdOf(song);
      if (seen.has(key)) {
        continue;
      }
      if (!pageKeys.includes(key)) {
        pageKeys.push(key);
        added++;
      }
      merged.push(song);
    }
    for (const key of pageKeys) {
      seen.add(key);
    }
    if (onProgress !== undefined) {
      onProgress({ page: page, loaded: merged.length, total: total });
    }
    if (added === 0 || detail.list.length === 0) {
      break;
    }
    /**
     * 用 `seen.size`（**去重后**的条数）跟 total 比，不能用 `merged.length`：
     * merged 现在保留了重复条目，拿它比会在还有下一页时就提前收工 ——
     * 那正是「少歌」本身。total 各平台都是「歌单有几首（去重口径）」。
     */
    if (total > 0 && seen.size >= total) {
      break;
    }
    page++;
  }
  return {
    list: merged,
    total: total > merged.length ? total : merged.length,
    info: info,
  };
}

/**
 * 少几首以内算「平台自己就少了这几首」，不算没拉全
 *
 * 为什么需要（2026-11-23 实测）：QQ 那张 1919 首的歌单，`total_song_num=1919`，
 * 但接口三页合计只回 1915 首 —— 差的 4 首已下架 / 无版权，**无论怎么翻都拿不到**。
 * 网易同理：`trackIds` 5317 条里有下架曲目时 `/api/song/detail` 也补不回来。
 * 旧口径 `list.length < total` 会把这种 0.2% 的差额判成「没拉全」，
 * 于是这张歌单**每次**「从原歌单更新」都被静默放弃（用户只看到「已保留本地内容」，
 * 永远更新不了），而且永远修不好。
 *
 * 容忍额度取「绝对 5 首」与「总数的 2%」里较大的那个：
 *   - 小歌单（20 首）少 1~5 首不拦，少 6 首才拦；
 *   - 大歌单（1919 首）少 38 首以内不拦，少 39 首以上才拦。
 * 真正的「接口只回半张」（酷狗曾被砍到 999/1919、网易 tracks 只回 1000/5317）
 * 差额都是几十个百分点，仍然会被拦下。
 */
const TRUNCATE_MIN_SHORTFALL: number = 5;
const TRUNCATE_SHORTFALL_RATE: number = 0.02;

/**
 * 判「单页是不是回满了上限」用的页大小
 *
 * 几个平台的真实页大小：酷我 `rn=1000`、网易 `limit=1000`、酷狗请求 `-5-9999` 实际一次
 * 也只给一千条上下、QQ 新版一页 500 上下。接口被砍时返回的条数往往正好卡在整数上
 * （酷狗 999 / 1919 的现场），所以「回满一页 + 平台自己没给可信的 total」要按
 * 「可能没拉全」处理。
 */
const DETAIL_PAGE_CAP: number = 1000;
/**
 * 「回满一页」的判定余量
 *
 * 被砍过的响应往往不是正好 1000 条，而是 999 / 998（服务端会先剔掉下架曲目再截断），
 * 所以留 8 条余量。代价是「本来就有 992~999 首的酷狗歌单」会被判成可能没拉全 ——
 * 那只会让**删除**这次不做（新增照做，手动更新照常），不会误删，方向是安全的。
 */
const DETAIL_CAP_FUZZ: number = 8;

/**
 * 这个平台的歌单详情接口**不返回可信的曲目总数**
 *
 * 酷狗与 QQ 老接口都是 `total: songs.length`（拿到几首就报几首），于是
 * `total - list.length` 恒为 0，上面那套差额判据对它们**完全失效**：
 * 源歌单真被砍到 999/1919 也会被当成「拉全了」，接着按 999 条去删本地几十首。
 */
function totalUntrustworthyOf(source: string): boolean {
  return source === 'kg' || source === 'tx';
}

/**
 * 这份「全量歌单」看起来是不是**没拉全**（接口被限流 / 翻页中途被截断）
 *
 * 给「跟随源歌单自动同步」当删除闸门用：拿半份源歌单去对齐，等于把用户歌单删掉一大半。
 * 判定口径：
 *   - `total` 是平台声明的曲目数（去重口径，各平台一致），`list.length` 是我们收到的条目数
 *     （可能大于 total：同一首歌在源歌单里出现两次是合法的，见 getPlaylistDetailAll）；
 *   - 只有 `total > 0`（平台确实给了数）**且**少掉的条数超过容忍额度才算没拉全 ——
 *     total 为 0 表示平台没给这个数（咪咕翻过最后一页时 `totalCount` 就没了），不猜；
 *   - 反过来 `list.length > total` 是正常的重复条目，不算截断；
 *   - **total 不可信的平台**（酷狗 / QQ 老接口，见 totalUntrustworthyOf）另有一条保守判据：
 *     单页条数接近页上限（≥ DETAIL_PAGE_CAP - DETAIL_CAP_FUZZ）就按「可能没拉全」处理 ——
 *     宁可这次不同步删除，也不能拿一份被砍过的源去删本地歌。
 *
 * 容忍额度见 TRUNCATE_MIN_SHORTFALL / TRUNCATE_SHORTFALL_RATE：平台把下架曲目
 * 从 total 里算、却给不出歌，这属于「本来就拉不到」，不该让整次同步作废。
 *
 * 宁可漏判（某平台 total 报得不准）也不能误判：误判只会让这次同步不做，误删却是不可逆的。
 *
 * @param source 平台（kw/kg/mg/tx/wy/qs）；空串表示调用方不知道，只按 total 判
 */
export function playlistDetailTruncated(detail: LxListDetail, source: string = ''): boolean {
  if (detail === null || detail === undefined) {
    return true;
  }
  // 单页回满 + 平台不报可信 total：很可能被砍在整页上限上（999/1919 那种现场）
  if (totalUntrustworthyOf(source)
    && detail.list.length >= DETAIL_PAGE_CAP - DETAIL_CAP_FUZZ
    && detail.list.length >= detail.total) {
    return true;
  }
  if (detail.total <= 0) {
    return false;
  }
  const shortfall: number = detail.total - detail.list.length;
  if (shortfall <= 0) {
    return false;
  }
  const tolerance: number = Math.max(TRUNCATE_MIN_SHORTFALL,
    Math.ceil(detail.total * TRUNCATE_SHORTFALL_RATE));
  return shortfall > tolerance;
}

/** 排行榜列表 */
export function getBoards(source: string): LxBoardItem[] {  if (source === 'kw') {
    return KW_BOARDS;
  }
  if (source === 'kg') {
    return KG_BOARDS;
  }
  if (source === 'mg') {
    return MG_BOARDS;
  }
  if (source === 'tx') {
    return TX_BOARDS;
  }
  if (source === 'wy') {
    return WY_BOARDS;
  }
  if (source === 'qs') {
    return QS_BOARDS;
  }
  return [];
}

/**
 * 榜单里的歌曲
 *
 * `limit > 0` 时**只取前 limit 首**（首页那几行只要前几首）：各平台的榜单接口一次回的
 * 量差得很远 —— 酷我 rn=100（实测 35 万字符加密响应 / 25 万字节 JSON）、酷狗 100、
 * QQ 300、**网易 n=1000**，首页为了三行歌把整张榜拉回来既慢又占内存。
 * `limit = 0`（默认）就是整页，给「榜单页」用。
 */
export async function getBoardSongs(source: string, bangid: string, page: number, name: string,
  limit: number = 0): Promise<LxListDetail> {
  if (source === 'kw') {
    return await kwBoardSongs(bangid, page, name, limit);
  }
  if (source === 'kg') {
    return await kgBoardSongs(bangid, page, name, limit);
  }
  if (source === 'mg') {
    // 咪咕这个接口没有每页条数参数（needAll=0 已经是不取全量），忽略 limit
    return await mgBoardSongs(bangid, name);
  }
  if (source === 'tx') {
    return await txBoardSongs(bangid, name, limit);
  }
  if (source === 'wy') {
    return await wyPlaylistDetail(bangid, page, name, limit);
  }
  if (source === 'qs') {
    return await qsBoardSongs(bangid, page, name, limit);
  }
  throw new Error(`暂不支持该平台的排行榜：${source}`);
}

// ================================================================== 汽水 qs

/** 汽水 App 侧 Luna 主机（搜索 / 发现页 / 歌单详情 / 评论都在它下面，见 MusicSearch 顶部说明） */
const QS_LUNA: string = 'https://beta-luna.douyin.com';
const QS_SORTS: LxSortItem[] = [{ name: '推荐', tid: 'recommend', id: 'recommend' }];
/**
 * 汽水的三张榜（都在发现页的 discover_top_song_list 块里，各 50 首，每周四更新）
 *
 * bangid 用我们自己的短标识（hot/new/west），取歌时按它对到块的标题 —— 不写死
 * inner_block_id：那是服务端下发的，换版本 / 换区域可能变。
 */
const QS_BOARDS: LxBoardItem[] = [
  { id: 'qs_hot', name: '热歌榜', bangid: 'hot', source: 'qs' },
  { id: 'qs_new', name: '新歌榜', bangid: 'new', source: 'qs' },
  { id: 'qs_west', name: '欧美榜', bangid: 'west', source: 'qs' },
];

/** 汽水各接口的请求体（ArkTS 不允许「无类型对象字面量」，所以逐个声明） */
interface QsMixPayload {
  count: number;
}

interface QsDetailPayload {
  playlist_id: string;
  count: number;
  cursor?: string;
  session_id?: string;
}

interface QsDiscoverPayload {
  first_request?: boolean;
}

async function qsPost(path: string, payload: Object,
  label: string): Promise<Record<string, Object>> {
  return await fetchRecord(`${QS_LUNA}${path}?${qsDeviceQuery()}`, {
    method: 'post',
    headers: QS_APP_HEADERS,
    body: payload,
  }, label);
}

/** 汽水歌单的作者（发现页多数歌单不带 owner，带的时候是 nickname / name） */
function qsOwnerName(pl: Record<string, Object>): string {
  const owner: Record<string, Object> = asRecord(pl['owner']);
  let name: string = asString(owner['nickname']);
  if (name.length === 0) {
    name = asString(owner['name']);
  }
  if (name.length === 0) {
    name = asString(asRecord(pl['owner_info'])['nickname']);
  }
  return name;
}

function qsPlaylistTitle(pl: Record<string, Object>): string {
  const title: string = asString(pl['title']);
  return title.length > 0 ? title : asString(pl['name']);
}

/** 汽水歌单 -> 歌单卡（发现页的一批与歌单搜索共用这一个映射） */
function qsPlaylistItemOf(pl: Record<string, Object>): LxPlaylistItem | null {
  const id: string = asString(pl['id']);
  if (id.length === 0) {
    return null;
  }
  return {
    id: id,
    name: qsPlaylistTitle(pl),
    author: qsOwnerName(pl),
    img: qsCoverOf(asRecord(pl['url_cover'])),
    desc: descText(asString(pl['desc'])),
    // 汽水给的是收藏数（stats.count_collected），不是播放量：不拿它冒充播放量，卡片退成显示作者
    playCount: '',
    total: asNumber(pl['count_tracks']),
    time: '',
    source: 'qs',
  };
}

function qsListInfoOf(pl: Record<string, Object>): LxListInfo {
  return {
    name: qsPlaylistTitle(pl),
    img: qsCoverOf(asRecord(pl['url_cover'])),
    desc: descText(asString(pl['desc'])),
    author: qsOwnerName(pl),
    playCount: '',
  };
}

/**
 * 汽水的推荐歌单（广场）
 *
 * 走 `/luna/discover/mix`：一次 count=30 能回 30 张左右的歌单块。它虽然报 has_more，
 * 但**顶层没有可用的 next_cursor / session_id**（实测都是空），所以只出第一页；
 * 广场滚到底就自然停住，不装作还能翻。
 */
async function qsPlaylists(page: number): Promise<LxPlaylistItem[]> {
  if (page > 1) {
    return [];
  }
  const mixPayload: QsMixPayload = { count: 30 };
  const body: Record<string, Object> = await qsPost('/luna/discover/mix', mixPayload, '汽水推荐歌单');
  const out: LxPlaylistItem[] = [];
  const seen: Set<string> = new Set<string>();
  for (const blockRaw of asObjectArray(body['inner_block'])) {
    for (const resRaw of asObjectArray(asRecord(blockRaw)['resources'])) {
      const entity: Record<string, Object> = asRecord(asRecord(resRaw)['entity']);
      const item: LxPlaylistItem | null = qsPlaylistItemOf(asRecord(entity['playlist']));
      if (item !== null && !seen.has(item.id)) {
        seen.add(item.id);
        out.push(item);
      }
    }
  }
  return out;
}

/** 歌单详情的翻页现场：cursor / session_id 都由上一页的响应带出来（汽水是游标分页） */
let qsDetailKey: string = '';
let qsDetailCursor: string = '';
let qsDetailSession: string = '';

/**
 * 汽水歌单详情（`/luna/playlist/detail`）
 *
 * 分页是「响应给下一跳的 cursor + session_id」，不是页码：第一页拿到的 next_cursor
 * 就是第二页的入参。游标按歌单 id 记在模块里（getPlaylistDetailAll 是顺序翻页的）；
 * 换了歌单或回到第一页就重置。
 */
async function qsPlaylistDetail(id: string, page: number): Promise<LxListDetail> {
  if (page <= 1 || id !== qsDetailKey) {
    qsDetailKey = id;
    qsDetailCursor = '';
    qsDetailSession = '';
  }
  const payload: QsDetailPayload = {
    playlist_id: id,
    count: 50,
  };
  if (qsDetailCursor.length > 0) {
    payload.cursor = qsDetailCursor;
  }
  if (qsDetailSession.length > 0) {
    payload.session_id = qsDetailSession;
  }
  const body: Record<string, Object> = await qsPost('/luna/playlist/detail', payload, '汽水歌单详情');
  const pl: Record<string, Object> = asRecord(body['playlist']);
  qsDetailCursor = asString(body['next_cursor']);
  qsDetailSession = asString(body['session_id']);
  const songs: LxMusicInfo[] = [];
  for (const resRaw of asObjectArray(body['media_resources'])) {
    const entity: Record<string, Object> = asRecord(asRecord(resRaw)['entity']);
    const info: LxMusicInfo | null = qsTrackToInfo(asRecord(entity['track']));
    if (info !== null) {
      songs.push(info);
    }
  }
  const total: number = asNumber(pl['count_tracks']);
  return { list: songs, total: total > 0 ? total : songs.length, info: qsListInfoOf(pl) };
}

function qsBoardTitle(bangid: string): string {
  if (bangid === 'hot') {
    return '热歌榜';
  }
  if (bangid === 'new') {
    return '新歌榜';
  }
  if (bangid === 'west') {
    return '欧美榜';
  }
  return '';
}

/** 从发现页响应里取出全部榜单块（discover_top_song_list 的 inner_block） */
function qsChartBlocks(body: Record<string, Object>): Object[] {
  const out: Object[] = [];
  for (const blockRaw of asObjectArray(body['blocks'])) {
    const block: Record<string, Object> = asRecord(blockRaw);
    if (asString(block['type']) !== 'discover_top_song_list') {
      continue;
    }
    for (const chartRaw of asObjectArray(block['inner_block'])) {
      out.push(chartRaw);
    }
  }
  return out;
}

/**
 * 汽水榜单里的歌
 *
 * 汽水没有「按榜取歌」的独立接口：三张榜整块塞在发现页的 discover_top_song_list 里，
 * 每张 50 首一次给全。所以这里拉一次发现页、按标题挑出那张榜；page>1 直接空（没有下一页）。
 */
/**
 * 发现页响应的短缓存
 *
 * 汽水三张榜整块塞在同一个发现页响应里（约 1.6MB），推荐页是「一栏一栏懒加载」的，
 * 不缓存就会为三张榜连拉三次；缓存 60 秒足够一次进页面的三栏共用，也不至于让榜单太旧。
 */
let qsDiscoverCacheAt: number = 0;
let qsDiscoverCache: Record<string, Object> = {};

async function qsDiscoverBody(label: string): Promise<Record<string, Object>> {
  const now: number = Date.now();
  if (qsDiscoverCacheAt > 0 && now - qsDiscoverCacheAt < 60000
    && Object.keys(qsDiscoverCache).length > 0) {
    return qsDiscoverCache;
  }
  const firstPayload: QsDiscoverPayload = { first_request: true };
  let body: Record<string, Object> = await qsPost('/luna/discover', firstPayload, label);
  if (qsChartBlocks(body).length === 0) {
    // 发现页偶发空响应（限流）：再问一次，别让榜单页直接报错
    const retryPayload: QsDiscoverPayload = {};
    body = await qsPost('/luna/discover', retryPayload, label);
  }
  if (Object.keys(body).length > 0) {
    qsDiscoverCache = body;
    qsDiscoverCacheAt = now;
  }
  return body;
}

async function qsBoardSongs(bangid: string, page: number, name: string,
  limit: number): Promise<LxListDetail> {
  if (page > 1) {
    return { list: [], total: 0, info: emptyListInfo(name) };
  }
  const body: Record<string, Object> = await qsDiscoverBody('汽水榜单');
  const charts: Object[] = qsChartBlocks(body);
  const wanted: string = qsBoardTitle(bangid);
  let chart: Record<string, Object> = {};
  for (const chartRaw of charts) {
    const one: Record<string, Object> = asRecord(chartRaw);
    const title: string = asString(one['title']);
    if ((wanted.length > 0 && title === wanted)
      || (wanted.length === 0 && name.length > 0 && title === name)) {
      chart = one;
      break;
    }
  }
  if (Object.keys(chart).length === 0) {
    throw new Error('汽水榜单没有这张榜了（接口可能改版）');
  }
  const songs: LxMusicInfo[] = [];
  for (const resRaw of asObjectArray(chart['resources'])) {
    const ranked: Record<string, Object> = asRecord(asRecord(asRecord(resRaw)['entity'])['ranked_track']);
    const info: LxMusicInfo | null = qsTrackToInfo(asRecord(ranked['track']));
    if (info !== null) {
      songs.push(info);
    }
  }
  const list: LxMusicInfo[] = limit > 0 && songs.length > limit ? songs.slice(0, limit) : songs;
  const info: LxListInfo = {
    name: asString(chart['title']),
    img: '',
    desc: descText(asString(chart['desc'])),
    author: '',
    playCount: '',
  };
  return { list: list, total: songs.length, info: info };
}

// ================================================================== 酷我 kw

const KW_SORTS: LxSortItem[] = [
  { name: '最新', tid: 'new', id: 'new' },
  { name: '最热', tid: 'hot', id: 'hot' },
];
const KW_MINFO = /level:(\w+),bitrate:(\d+),format:(\w+),size:([\w.]+)/;
/** 酷我榜单接口的 AES-ECB 密钥（base64，16 字节）与 appId，照抄 kw/util.js 的 wbdCrypto */
const KW_WBD_KEY: string = 'cFcnPcf6Kb85RC1y3V6M5A==';
const KW_WBD_APP_ID: string = 'y67sprxhhpws';

async function kwPlaylists(sortId: string, page: number): Promise<LxPlaylistItem[]> {
  const url: string = 'http://wapi.kuwo.cn/api/pc/classify/playlist/getRcmPlayList' +
    `?loginUid=0&loginSid=0&appUid=76039576&pn=${page}&rn=36&order=${encodeURIComponent(sortId)}`;
  const body: Record<string, Object> = await fetchRecord(url, undefined, '酷我歌单');
  if (asNumber(body['code']) !== 200) {
    throw new Error('酷我歌单接口返回异常');
  }
  return kwFilterPlaylists(asObjectArray(asRecord(body['data'])['data']));
}

function kwFilterPlaylists(rawList: Object[]): LxPlaylistItem[] {
  const list: LxPlaylistItem[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const playlist: LxPlaylistItem = {
      id: `digest-${asString(item['digest'])}__${asString(item['id'])}`,
      name: asString(item['name']),
      author: asString(item['uname']),
      img: asString(item['img']),
      desc: descText(asString(item['desc'])),
      playCount: formatPlayCount(asNumber(item['listencnt'])),
      total: asNumber(item['total']),
      time: '',
      source: 'kw',
    };
    list.push(playlist);
  }
  return list;
}

async function kwPlaylistDetail(id: string, page: number): Promise<LxListDetail> {
  let digest: string = '';
  let pid: string = id;
  if (id.startsWith('digest-')) {
    const parts: string[] = id.split('__');
    digest = parts[0].substring('digest-'.length);
    pid = parts.length > 1 ? parts[1] : '';
  }
  if (digest === '5') {
    // digest 5 是「歌单」，先拿它的 sourceid 再取歌曲
    const resolved: string = await kwResolveDigest5(pid);
    if (resolved.length > 0) {
      pid = resolved;
    }
  }
  const url: string = 'http://nplserver.kuwo.cn/pl.svc?op=getlistinfo' +
    `&pid=${encodeURIComponent(pid)}&pn=${page - 1}&rn=1000&encode=utf8&keyset=pl2012&identity=kuwo` +
    '&pcmp4=1&vipver=MUSIC_9.0.5.0_W1&newver=1';
  const body: Record<string, Object> = await fetchRecord(url, undefined, '酷我歌单详情');
  const result: string = asString(body['result']);
  if (result !== 'ok') {
    throw detailErrorOf('kw', result, asString(body['info']), pid);
  }
  /**
   * 酷我对**不存在**的 pid 不报错：`result` 仍是 `ok`、`total=0`、`musiclist` 为空，
   * 只是把响应里的 `id` 换成另一张默认歌单。2026-11-23 实测：
   *   pid=999999999999 -> 回 `id=3567587327`「我喜欢听」
   *   pid=1            -> 回 `id=1`「默认列表」（这条是**真实存在的空歌单**）
   * 所以判别口径是「回显的 id 与请求的 pid 是否一致」，而不是「列表是不是空的」：
   * 正常歌单（包含合法的空歌单）两者一定相同。
   *
   * 不认这一步的话，用户点「从原歌单更新」只会看到
   * 「原歌单现在是空的，已保留本地内容」，完全不知道这张歌单已经没了。
   */
  const echoId: string = asString(body['id']);
  // 数字 id 按数值比：接口可能把前导 0 吃掉（`000123` -> `123`），字面比会误报
  const sameId: boolean = echoId === pid
    || (/^\d+$/.test(echoId) && /^\d+$/.test(pid) && asNumber(echoId) === asNumber(pid));
  if (page <= 1 && echoId.length > 0 && !sameId
    && asObjectArray(body['musiclist']).length === 0) {
    const echoTitle: string = asString(body['title']);
    const echoHint: string = echoTitle.length > 0
      ? `（接口回了另一张歌单「${echoTitle}」）` : '';
    throw new Error(`酷我找不到歌单 id「${pid}」${echoHint}：`
      + '原歌单可能已删除或设为私密；也可以重新从分享链接导入一次');
  }
  const info: LxListInfo = {
    name: asString(body['title']),
    img: asString(body['pic']),
    desc: descText(asString(body['info'])),
    author: asString(body['uname']),
    playCount: formatPlayCount(asNumber(body['playnum'])),
  };
  return {
    list: kwFilterSongs(asObjectArray(body['musiclist'])),
    total: asNumber(body['total']),
    info: info,
  };
}

async function kwResolveDigest5(id: string): Promise<string> {
  const url: string = 'http://qukudata.kuwo.cn/q.k?op=query&cont=ninfo' +
    `&node=${encodeURIComponent(id)}&pn=0&rn=1&fmt=json&src=mbox&level=2`;
  const body: Record<string, Object> = await fetchRecord(url, undefined, '酷我歌单信息');
  const children: Object[] = asObjectArray(body['child']);
  if (children.length === 0) {
    return '';
  }
  return asString(asRecord(children[0])['sourceid']);
}

/** 酷我歌曲（歌单详情与榜单共用；字段来源分别是 musiclist / bang 的 musiclist） */
function kwFilterSongs(rawList: Object[]): LxMusicInfo[] {
  const list: LxMusicInfo[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const types: LxQualityItem[] = [];
    const map: Record<string, LxQualityItem> = {};
    // 音质列表字段各接口不一样：榜单/歌单详情页叫 minfo / MINFO，
    // 另有 n_minfo / N_MINFO 一路（里面是 mmp4 / mgg 这些本站放不了的封装格式），
    // 所以必须优先取 minfo / MINFO，否则会解析不出一档音质。
    let minfo: string = asString(item['minfo']);
    if (minfo.length === 0) {
      minfo = asString(item['MINFO']);
    }
    if (minfo.length === 0) {
      minfo = asString(item['n_minfo']);
    }
    if (minfo.length === 0) {
      minfo = asString(item['N_MINFO']);
    }
    const segments: string[] = minfo.split(';');
    for (const segment of segments) {
      const matched: RegExpMatchArray | null = segment.match(KW_MINFO);
      if (matched === null) {
        continue;
      }
      const size: string = matched[4].toUpperCase();
      // 4000 / 2000 / 320 / 128 对应 flac24bit / flac / 320k / 128k，
      // 按下标从高到低追加，顺序天然就是「从高音质到低音质」
      if (matched[2] === '4000') {
        addType(types, map, 'flac24bit', size, '');
      } else if (matched[2] === '2000') {
        addType(types, map, 'flac', size, '');
      } else if (matched[2] === '320') {
        addType(types, map, '320k', size, '');
      } else if (matched[2] === '128') {
        addType(types, map, '128k', size, '');
      }
    }
    const seed: SongSeed = {
      singer: joinSingerField(item['artist'], 'name').split('&').join('、'),
      name: decodeName(asString(item['name'])),
      albumName: decodeName(asString(item['album'])),
      albumId: asString(item['albumid'] !== undefined ? item['albumid'] : item['albumId']),
      songmid: asString(item['id']),
      source: 'kw',
      interval: formatPlayTime(Number.parseInt(asString(item['duration']), 10)),
      img: asString(item['pic']),
      types: types,
      _types: map,
    };
    list.push(createSong(seed));
  }
  return list;
}

/** 酷我榜单：请求体按 wbdCrypto 的规则加密（JSON 原文 -> AES-128-ECB -> base64 + md5 签名） */
function kwBuildWbdParam(requestBody: Record<string, Object>): string {
  const keyBytes: number[] = fromBase64(KW_WBD_KEY);
  // 明文必须是 JSON 原文字节。洛雪那行 `Buffer.from(JSON.stringify(x)).toString('base64')`
  // 看着是先把 JSON 变成 base64 再加密，但它的 aesEncryptSync 入参本身按 base64 解码，
  // 两步抵消后加密的就是 JSON 原文；照字面喂 base64 文本，服务端会回 DECRYPT_ERROR。
  const plainBytes: number[] = utf8Bytes(JSON.stringify(requestBody));
  const cipher: string = toBase64(aes128EcbPkcs7EncryptBytes(keyBytes, plainBytes));
  const time: number = Date.now();
  const sign: string = md5Hex(`${KW_WBD_APP_ID}${cipher}${time}`).toUpperCase();
  return `data=${encodeURIComponent(cipher)}&time=${time}&appId=${KW_WBD_APP_ID}&sign=${sign}`;
}

/**
 * 解出榜单响应（服务端回的是加密过的 base64 文本）
 *
 * **解密走 `PlatformCrypto` 的原生实现**：这份响应实测 35 万字符、解出 25 万字节 JSON，
 * 纯 ArkTS 手写 AES 要跑一万多个块、主线程卡好几秒（2026-10-13 实机反馈）。
 * 请求侧那几个字节的加密（`kwBuildWbdParam`）留在 `LxCrypto` 的纯实现里，
 * 由主机单测跟 node:crypto 的向量对齐。
 */
function kwDecodeWbd(text: string): Record<string, Object> {
  const keyBytes: number[] = fromBase64(KW_WBD_KEY);
  const plain: string = decodeAes128EcbPkcs7Text(keyBytes, decodeURIComponent(text.trim()));
  return JSON.parse(plain) as Record<string, Object>;
}

async function kwBoardSongs(bangid: string, page: number, name: string,
  limit: number = 0): Promise<LxListDetail> {
  const requestBody: Record<string, Object> = {
    'uid': '',
    'devId': '',
    'sFrom': 'kuwo_sdk',
    'user_type': 'AP',
    'carSource': 'kwplayercar_ar_6.0.1.0_apk_keluze.apk',
    'id': bangid,
    'pn': page - 1,
    'rn': limit > 0 ? limit : 100,
  };
  const url: string = `https://wbd.kuwo.cn/api/bd/bang/bang_info?${kwBuildWbdParam(requestBody)}`;
  const result: FetchResult = await httpFetch(url, undefined);
  // 正常时响应体是加密过的 base64 文本；参数不对时（如签名过期）回的是明文 JSON
  const decoded: Record<string, Object> = typeof result.body === 'string'
    ? kwDecodeWbd(result.body as string)
    : asRecord(result.body);
  const code: number = asNumber(decoded['code']);
  if (code !== 200) {
    const message: string = asString(decoded['msg']);
    throw new Error(message.length > 0 ? `酷我榜单：${message}` : '酷我榜单接口返回异常');
  }
  const data: Record<string, Object> = asRecord(decoded['data']);
  if (data['musiclist'] === undefined) {
    throw new Error('酷我榜单接口返回异常');
  }
  const apiName: string = asString(data['name']);
  const info: LxListInfo = {
    name: apiName.length > 0 ? apiName : name,
    img: asString(data['pic']),
    desc: descText(asString(data['info'])),
    author: '',
    playCount: '',
  };
  return {
    list: kwFilterSongs(asObjectArray(data['musiclist'])),
    total: asNumber(data['total']),
    info: info,
  };
}

// ================================================================== 酷狗 kg

const KG_SORTS: LxSortItem[] = [
  { name: '推荐', tid: 'recommend', id: '5' },
  { name: '最热', tid: 'hot', id: '6' },
  { name: '最新', tid: 'new', id: '7' },
  { name: '热藏', tid: 'hot_collect', id: '3' },
  { name: '飙升', tid: 'rise', id: '8' },
];
const KG_SPECIAL_LIST = /global\.data = (\[.+\]);/;
const KG_SPECIAL_INFO = /global = {[\s\S]+?name: "(.+)"[\s\S]+?pic: "(.+)"[\s\S]+?};/;
const KG_DESC = /id="specailIntroduceWrap">([\s\S]*?)<\/div>/;
/** 酷狗 gateway 的固定 key（照抄 kg/songList.js 的 createTask） */
const KG_GATEWAY_KEY: string = 'OIlwieks28dk2k092lksi2UIkp';
/**
 * 酷狗 App 的 UA
 *
 * 歌单页（/songlist/gcid_xxx/）按 UA 给两套完全不同的页面：桌面 UA 给的是老的
 * 服务端渲染页（里面没有 window.$output），移动/App UA 才是那套带 $output 的 H5。
 * 所以取用户歌单信息时必须带上它 —— 不然后果就是「页面里找不到歌单数据」。
 */
const KG_APP_UA: string = 'Android712-AndroidPhone-11451-376-0-FeeCacheUpdate-wifi';

/**
 * 酷狗歌曲封面：接口给的是带 `{size}` 占位的模板，替换成实际档位
 *
 * 群反馈（2026-11-19 15:28，佐手牵佑手）：「歌单广场里的歌好多都没有封面」。
 * 真因是**映射里从来没读过封面字段**（`img: ''` 写死），所以歌单详情里整列都是首字占位
 * 图。酷狗两套接口的字段名还不一样：
 *   - 歌单详情走 gateway `/v2/album_audio/audio` → `album_info.sizable_cover`
 *   - 榜单走 `mobilecdn/api/v3/rank/song` → `album_sizable_cover`
 * 模板形如 `http://imge.kugou.com/stdmusic/{size}/20220507/xxx.jpg`，400 档实测可取
 * （http / https 都通，统一升成 https 免得明文被系统拦）。
 */
function kgCoverUrl(template: string): string {
  if (template.length === 0) {
    return '';
  }
  const sized: string = template.replace('{size}', '400');
  return sized.startsWith('http://') ? `https://${sized.substring('http://'.length)}` : sized;
}

async function kgPlaylists(sortId: string, page: number): Promise<LxPlaylistItem[]> {
  const url: string = 'http://www2.kugou.kugou.com/yueku/v9/special/getSpecial' +
    `?is_ajax=1&cdn=cdn&t=${encodeURIComponent(sortId)}&c=&p=${page}`;
  const body: Record<string, Object> = await fetchRecord(url, undefined, '酷狗歌单');
  if (asNumber(body['status']) !== 1) {
    throw new Error('酷狗歌单接口返回异常');
  }
  return kgFilterPlaylists(asObjectArray(body['special_db']));
}

function kgFilterPlaylists(rawList: Object[]): LxPlaylistItem[] {
  const list: LxPlaylistItem[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const totalPlay: string = asString(item['total_play_count']);
    // publish_time 有时是 '2020-12-07' 这样的字符串，有时是毫秒时间戳
    const publishRaw: Object | undefined =
      item['publish_time'] !== undefined ? item['publish_time'] : item['publishtime'];
    const time: string = typeof publishRaw === 'string'
      ? publishRaw as string : dateFormat(asNumber(publishRaw));
    const img: string = asString(item['img']).length > 0 ? asString(item['img']) : asString(item['imgurl']);
    const playlist: LxPlaylistItem = {
      id: `id_${asString(item['specialid'])}`,
      name: asString(item['specialname']),
      author: asString(item['nickname']),
      img: img,
      desc: descText(asString(item['intro'])),
      playCount: totalPlay.length > 0 ? totalPlay : formatPlayCount(asNumber(item['play_count'])),
      total: asNumber(item['song_count']),
      time: time,
      source: 'kg',
    };
    list.push(playlist);
  }
  return list;
}

/** 酷狗用户歌单（gcid）解析出来的东西：specialid + 歌单页上那份元信息 */
interface KgGcidInfo {
  specialId: string;
  name: string;
  img: string;
  desc: string;
  author: string;
}

/**
 * 酷狗用户歌单（gcid_xxx）-> 精选集 specialid
 *
 * 酷狗有两套歌单：精选集（specialid，网页 /yy/special/single/<id>.html 那条路）与
 * **用户歌单**（global_collection_id，即 gcid_xxx，App 里「我的歌单」分享出来的就是它）。
 * 用户歌单没有直接的歌曲接口，但它的歌单页里藏着 window.$output：
 *   info.listinfo = { name, pic, intro, count, specialid }
 * 也就是说每张用户歌单背后都对应一个 specialid，拿到它就能回到精选集那条路取全部歌
 * （实测 52 首的用户歌单：specialid 页面 52/52，名字封面也都在）。
 *
 * 页面里的 $output.songs 只有前 10 首（那是给首屏用的预览），不能当全量用。
 */
async function kgGcidInfo(gcid: string): Promise<KgGcidInfo> {
  const url: string = `https://m.kugou.com/songlist/${encodeURIComponent(gcid)}/`;
  const headers: Record<string, string> = { 'User-Agent': KG_APP_UA };
  const result: FetchResult = await httpFetch(url, { rawText: true, headers: headers });
  const html: string = resultText(result, '酷狗歌单页');
  const output: Record<string, Object> | null = kgPageOutput(html);
  if (output === null) {
    throw new Error('酷狗用户歌单解析失败（页面结构可能已变）');
  }
  const listinfo: Record<string, Object> = asRecord(asRecord(output['info'])['listinfo']);
  // 封面地址里带 {size} 占位符，必须换掉才是个能用的 URL
  const pic: string = asString(listinfo['pic']).split('{size}').join('400');
  return {
    specialId: asString(listinfo['specialid']),
    name: decodeName(asString(listinfo['name'])),
    img: pic,
    desc: descText(asString(listinfo['intro'])),
    author: decodeName(asString(listinfo['list_create_username'])),
  };
}

/** 从歌单页 HTML 里取出 window.$output 那段 JSON；取不到返回 null */
function kgPageOutput(html: string): Record<string, Object> | null {
  const marker: string = 'window.$output = ';
  const at: number = html.indexOf(marker);
  if (at < 0) {
    return null;
  }
  const start: number = at + marker.length;
  const end: number = html.indexOf('</script>', start);
  if (end < 0) {
    return null;
  }
  let json: string = html.substring(start, end).trim();
  if (json.endsWith(';')) {
    json = json.substring(0, json.length - 1).trim();
  }
  try {
    const parsed: Object = JSON.parse(json) as Object;
    const record: Record<string, Object> = asRecord(parsed);
    return Object.keys(record).length > 0 ? record : null;
  } catch (e) {
    return null;
  }
}

async function kgPlaylistDetail(rawId: string): Promise<LxListDetail> {
  let id: string = rawId;
  // `id_` 前缀在入口（platformIdOf）已经剥过一次，这里留着是为了让直接调用本函数
  // 的路径（例如测试）也拿得到同样的口径
  if (id.startsWith('id_')) {
    id = id.substring('id_'.length);
  }
  // 用户歌单先换成 specialid；顺手把歌单页上的元信息留作兜底（精选集页面有时缺名字/简介）
  let gcid: KgGcidInfo | null = null;
  if (id.startsWith('gcid_')) {
    gcid = await kgGcidInfo(id);
    if (gcid.specialId.length === 0) {
      throw new Error(`酷狗用户歌单「${id}」解析失败：可能是私密歌单，或歌单页结构已变`);
    }
    id = gcid.specialId;
  }
  const url: string = `http://www2.kugou.kugou.com/yueku/v9/special/single/${encodeURIComponent(id)}-5-9999.html`;
  const result: FetchResult = await httpFetch(url, undefined);
  const html: string = resultText(result, '酷狗歌单详情');
  const dataMatch: RegExpMatchArray | null = html.match(KG_SPECIAL_LIST);
  if (dataMatch === null) {
    /**
     * 没有 `global.data` 有**两种**完全不同的原因，必须分开说：
     *   1. 歌单不存在 / 已删除 / 私密：酷狗回一个几百字节的错误页，
     *      body 里就一个 `<div class="error">` + `/yueku/v9/static/images/error.jpg`
     *      （2026-11-23 实测 id=999999999999 的页面 3548 字节）；
     *   2. 页面结构真的变了：正常页面一百多 KB、带 `global.data`。
     * 旧实现一律报「页面结构可能已变」，用户会当成 App 坏了反复重试。
     */
    if (html.indexOf('error.jpg') >= 0 || html.indexOf('class="error"') >= 0) {
      throw new Error(`酷狗歌单详情接口返回异常：歌单「${rawId}」不存在、已删除或已设为私密`);
    }
    throw new Error('酷狗歌单详情解析失败（页面结构可能已变），请稍后重试；'
      + '如果一直这样，请在「关于」里反馈');
  }
  const hashes: Object[] = JSON.parse(dataMatch[1]) as Object[];
  const songs: LxMusicInfo[] = await kgSongsByHash(hashes);
  const infoMatch: RegExpMatchArray | null = html.match(KG_SPECIAL_INFO);
  const descMatch: RegExpMatchArray | null = html.match(KG_DESC);
  let fallbackName: string = '';
  let fallbackImg: string = '';
  let fallbackDesc: string = '';
  let fallbackAuthor: string = '';
  if (gcid !== null) {
    fallbackName = gcid.name;
    fallbackImg = gcid.img;
    fallbackDesc = gcid.desc;
    fallbackAuthor = gcid.author;
  }
  const info: LxListInfo = {
    name: infoMatch !== null && infoMatch[1].length > 0 ? infoMatch[1] : fallbackName,
    img: infoMatch !== null && infoMatch[2].length > 0 ? infoMatch[2] : fallbackImg,
    desc: descMatch !== null ? descText(descMatch[1]) : fallbackDesc,
    author: fallbackAuthor,
    playCount: '',
  };
  return { list: songs, total: songs.length, info: info };
}

/** 用 hash 批量换歌曲信息：gateway 一次最多 100 条 */
async function kgSongsByHash(hashes: Object[]): Promise<LxMusicInfo[]> {
  const unique: string[] = [];
  const seen: string[] = [];
  for (const raw of hashes) {
    const hash: string = asString(asRecord(raw)['hash']);
    if (hash.length === 0 || seen.includes(hash)) {
      continue;
    }
    seen.push(hash);
    unique.push(hash);
  }
  if (unique.length === 0) {
    return [];
  }
  const records: Object[] = [];
  let offset: number = 0;
  while (offset < unique.length) {
    const batch: Record<string, Object>[] = [];
    const end: number = Math.min(offset + 100, unique.length);
    for (let i = offset; i < end; i++) {
      batch.push({ 'hash': unique[i] });
    }
    const body: Record<string, Object> = {
      'data': batch,
      'area_code': '1',
      'show_privilege': 1,
      'show_album_info': '1',
      'is_publish': '',
      'appid': 1005,
      'clientver': 11451,
      'mid': '1',
      'dfid': '-',
      'clienttime': Date.now(),
      'key': KG_GATEWAY_KEY,
      'fields': 'album_info,author_name,audio_info,ori_audio_name,base,songname',
    };
    const headers: Record<string, string> = {
      'KG-THash': '13a3164',
      'KG-RC': '1',
      'KG-Fake': '0',
      'KG-RF': '00869891',
      'User-Agent': KG_APP_UA,
      'x-router': 'kmr.service.kugou.com',
    };
    const resp: Record<string, Object> = await fetchRecord(
      'http://gateway.kugou.com/v2/album_audio/audio',
      { method: 'post', headers: headers, body: body }, '酷狗歌曲信息');
    // 响应是 data: [ [ {歌曲} ], ... ]，每项取第 0 个
    for (const outer of asObjectArray(resp['data'])) {
      const group: Object[] = asObjectArray(outer);
      if (group.length > 0) {
        records.push(group[0]);
      }
    }
    offset = end;
  }
  return kgFilterGatewaySongs(records);
}

function kgFilterGatewaySongs(rawList: Object[]): LxMusicInfo[] {
  const list: LxMusicInfo[] = [];
  const seen: string[] = [];
  for (const raw of rawList) {
    if (raw === null || raw === undefined) {
      continue;
    }
    const item: Record<string, Object> = asRecord(raw);
    const audio: Record<string, Object> = asRecord(item['audio_info']);
    const audioId: string = asString(audio['audio_id']);
    if (audioId.length === 0 || seen.includes(audioId)) {
      continue;
    }
    seen.push(audioId);
    const types: LxQualityItem[] = [];
    const map: Record<string, LxQualityItem> = {};
    const hash: string = asString(audio['hash']);
    const size128: string = asString(audio['filesize']);
    if (size128 !== '0' && size128.length > 0) {
      addType(types, map, '128k', sizeFormate(Number.parseInt(size128, 10)), hash);
    }
    const size320: string = asString(audio['filesize_320']);
    if (size320 !== '0' && size320.length > 0) {
      addType(types, map, '320k', sizeFormate(Number.parseInt(size320, 10)),
        asString(audio['hash_320']));
    }
    const sizeFlac: string = asString(audio['filesize_flac']);
    if (sizeFlac !== '0' && sizeFlac.length > 0) {
      addType(types, map, 'flac', sizeFormate(Number.parseInt(sizeFlac, 10)),
        asString(audio['hash_flac']));
    }
    const sizeHigh: string = asString(audio['filesize_high']);
    if (sizeHigh !== '0' && sizeHigh.length > 0) {
      addType(types, map, 'flac24bit', sizeFormate(Number.parseInt(sizeHigh, 10)),
        asString(audio['hash_high']));
    }
    const album: Record<string, Object> = asRecord(item['album_info']);
    // 封面：album_info.sizable_cover 为主，trans_param.union_cover 兜底（见 kgCoverUrl 的说明）
    const albumCover: string = kgCoverUrl(asString(album['sizable_cover']));
    const unionCover: string = kgCoverUrl(asString(asRecord(item['trans_param'])['union_cover']));
    const seed: SongSeed = {
      singer: decodeName(asString(item['author_name'])),
      name: decodeName(asString(item['songname'])),
      albumName: decodeName(asString(album['album_name'])),
      albumId: asString(album['album_id']),
      songmid: audioId,
      source: 'kg',
      interval: formatPlayTime(Number.parseInt(asString(audio['timelength']), 10) / 1000),
      img: albumCover.length > 0 ? albumCover : unionCover,
      types: types,
      _types: map,
      hash: hash,
    };
    list.push(createSong(seed));
  }
  return list;
}

async function kgBoardSongs(bangid: string, page: number, name: string,
  limit: number = 0): Promise<LxListDetail> {
  const url: string = 'http://mobilecdnbj.kugou.com/api/v3/rank/song' +
    `?version=9108&ranktype=1&plat=0&pagesize=${limit > 0 ? limit : 100}&area_code=1&page=${page}` +
    `&rankid=${encodeURIComponent(bangid)}&with_res_tag=0&show_portrait_mv=1`;
  const body: Record<string, Object> = await fetchRecord(url, undefined, '酷狗榜单');
  if (asNumber(body['errcode']) !== 0) {
    throw new Error('酷狗榜单接口返回异常');
  }
  const data: Record<string, Object> = asRecord(body['data']);
  return {
    list: kgFilterBoardSongs(asObjectArray(data['info'])),
    total: asNumber(data['total']),
    info: emptyListInfo(name),
  };
}

function kgFilterBoardSongs(rawList: Object[]): LxMusicInfo[] {
  const list: LxMusicInfo[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const types: LxQualityItem[] = [];
    const map: Record<string, LxQualityItem> = {};
    const hash: string = asString(item['hash']);
    const size128: number = asNumber(item['filesize']);
    if (size128 !== 0) {
      addType(types, map, '128k', sizeFormate(size128), hash);
    }
    const size320: number = asNumber(item['320filesize']);
    if (size320 !== 0) {
      addType(types, map, '320k', sizeFormate(size320), asString(item['320hash']));
    }
    const sizeFlac: number = asNumber(item['sqfilesize']);
    if (sizeFlac !== 0) {
      addType(types, map, 'flac', sizeFormate(sizeFlac), asString(item['sqhash']));
    }
    const sizeHigh: number = asNumber(item['filesize_high']);
    if (sizeHigh !== 0) {
      addType(types, map, 'flac24bit', sizeFormate(sizeHigh), asString(item['hash_high']));
    }
    const seed: SongSeed = {
      singer: joinSingerField(item['authors'], 'author_name'),
      name: decodeName(asString(item['songname'])),
      albumName: decodeName(asString(item['remark'])),
      albumId: asString(item['album_id']),
      songmid: asString(item['audio_id']),
      source: 'kg',
      interval: formatPlayTime(asNumber(item['duration'])),
      // 榜单接口的封面字段与歌单详情不同（album_sizable_cover），见 kgCoverUrl
      img: kgCoverUrl(asString(item['album_sizable_cover'])),
      types: types,
      _types: map,
      hash: hash,
    };
    list.push(createSong(seed));
  }
  return list;
}

// ================================================================== 咪咕 mg

const MG_SORTS: LxSortItem[] = [
  { name: '推荐', tid: 'recommend', id: '15127315' },
];
const MG_HEADERS: Record<string, string> = {
  'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 13_2_3 like Mac OS X) AppleWebKit/605.1.15 ' +
    '(KHTML, like Gecko) Version/13.0.3 Mobile/15E148 Safari/604.1',
  'Referer': 'https://m.music.migu.cn/',
};
const MG_SUCCESS: string = '000000';

async function mgPlaylists(sortId: string, page: number): Promise<LxPlaylistItem[]> {
  // 咪咕目前只有「推荐」一个页签，sortId 留着是为了和其它平台保持同一个调用形状
  void sortId;
  const url: string = 'https://app.c.nf.migu.cn/pc/bmw/page-data/playlist-square-recommend/v1.0' +
    `?templateVersion=2&pageNo=${page}`;
  const body: Record<string, Object> = await fetchRecord(url, { headers: MG_HEADERS }, '咪咕歌单');
  if (asString(body['code']) !== MG_SUCCESS) {
    throw new Error('咪咕歌单接口返回异常');
  }
  const data: Record<string, Object> = asRecord(body['data']);
  if (data['contents'] !== undefined) {
    return mgFilterPlaylistsByContents(asObjectArray(data['contents']));
  }
  const groups: Object[] = asObjectArray(data['contentItemList']);
  if (groups.length > 1) {
    return mgFilterPlaylists(asObjectArray(asRecord(groups[1])['itemList']));
  }
  return [];
}

/** 推荐位的数据是嵌套的 contents，只有 resType=2021 才是歌单 */
function mgFilterPlaylistsByContents(rawList: Object[]): LxPlaylistItem[] {
  const list: LxPlaylistItem[] = [];
  const seen: string[] = [];
  const stack: Object[] = rawList.slice();
  while (stack.length > 0) {
    const raw: Object | undefined = stack.shift();
    if (raw === undefined) {
      break;
    }
    const item: Record<string, Object> = asRecord(raw);
    const children: Object[] = asObjectArray(item['contents']);
    if (children.length > 0) {
      for (const child of children) {
        stack.push(child);
      }
      continue;
    }
    const resId: string = asString(item['resId']);
    if (asString(item['resType']) !== '2021' || resId.length === 0 || seen.includes(resId)) {
      continue;
    }
    seen.push(resId);
    const playlist: LxPlaylistItem = {
      id: resId,
      name: asString(item['txt']),
      author: '',
      img: asString(item['img']),
      desc: descText(asString(item['txt2'])),
      playCount: '',
      total: 0,
      time: '',
      source: 'mg',
    };
    list.push(playlist);
  }
  return list;
}

function mgFilterPlaylists(rawList: Object[]): LxPlaylistItem[] {
  const list: LxPlaylistItem[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const bars: Object[] = asObjectArray(item['barList']);
    const playlist: LxPlaylistItem = {
      id: asString(asRecord(item['logEvent'])['contentId']),
      name: asString(item['title']),
      author: '',
      img: asString(item['imageUrl']),
      desc: '',
      playCount: bars.length > 0 ? asString(asRecord(bars[0])['title']) : '',
      total: 0,
      time: '',
      source: 'mg',
    };
    list.push(playlist);
  }
  return list;
}

async function mgPlaylistDetail(id: string, page: number): Promise<LxListDetail> {
  const listUrl: string = `https://app.c.nf.migu.cn/MIGUM3.0/resource/playlist/song/v2.0` +
    `?pageNo=${page}&pageSize=30&playlistId=${encodeURIComponent(id)}`;
  const infoUrl: string = `https://c.musicapp.migu.cn/MIGUM3.0/resource/playlist/v2.0` +
    `?playlistId=${encodeURIComponent(id)}`;
  const body: Record<string, Object> = await fetchRecord(listUrl, { headers: MG_HEADERS }, '咪咕歌单详情');
  const code: string = asString(body['code']);
  if (code !== MG_SUCCESS) {
    // 咪咕会明确说原因（实测不存在的歌单：code=200002、info=「歌单不存在」），
    // 别把这两条信息丢成一句「接口返回异常」
    let message: string = asString(body['info']);
    if (message.length === 0) {
      message = asString(body['msg']);
    }
    throw detailErrorOf('mg', code, message, id);
  }
  const data: Record<string, Object> = asRecord(body['data']);
  let info: LxListInfo = emptyListInfo('');
  try {
    const infoBody: Record<string, Object> =
      await fetchRecord(infoUrl, { headers: MG_HEADERS }, '咪咕歌单信息');
    const infoData: Record<string, Object> = asRecord(infoBody['data']);
    info = {
      name: asString(infoData['title']),
      img: asString(asRecord(infoData['imgItem'])['img']),
      desc: descText(asString(infoData['summary'])),
      author: asString(infoData['ownerName']),
      playCount: formatPlayCount(asNumber(asRecord(infoData['opNumItem'])['playNum'])),
    };
  } catch (e) {
    // 歌单信息拿不到不影响听歌，歌曲列表照常返回
  }
  return {
    list: mgFilterSongsV5(asObjectArray(data['songList'])),
    total: asNumber(data['totalCount']),
    info: info,
  };
}

/**
 * 咪咕的格式代号 -> 本工程的音质档位
 *
 * **24bit 的代号是 `ZQ24`，不是 `ZQ`**（接口实测：`PQ` / `HQ` / `SQ` / `ZQ24`）。
 * 这里原先只认 `ZQ`，于是在线歌单 / 榜单 / 歌单导入这些走 MusicList 的路径全都拿不到
 * `flac24bit` 这一档（搜索结果与歌手页走的是 MusicSearch / MusicArtist，那边是对的）。
 * `ZQ` 一并留着只是兜底，防止哪天接口真的改回这个写法。
 */
function mgFormatToQuality(formatType: string): string {
  if (formatType === 'PQ') {
    return '128k';
  }
  if (formatType === 'HQ') {
    return '320k';
  }
  if (formatType === 'SQ') {
    return 'flac';
  }
  if (formatType === 'ZQ24' || formatType === 'ZQ') {
    return 'flac24bit';
  }
  // AV3A 是咪咕自己的环绕声封装，本站放不了，不当成一档音质
  return '';
}

/**
 * 咪咕的音质条目里，文件大小字段名有两套：
 * 详情接口（audioFormats）用 isize/asize，榜单接口（newRateFormats）用 size，
 * 洛雪那边只写 size/androidSize，实际会取到 0，界面上显示成 0 B。
 */
function mgSizeOf(format: Record<string, Object>): string {
  const candidates: string[] = ['size', 'androidSize', 'isize', 'asize'];
  for (const key of candidates) {
    const size: number = asNumber(format[key]);
    if (size > 0) {
      return sizeFormate(size);
    }
  }
  return '';
}

/** V5 结构的歌曲（歌单详情）：audioFormats / singerList / img3 */
function mgFilterSongsV5(rawList: Object[]): LxMusicInfo[] {
  const list: LxMusicInfo[] = [];
  const seen: string[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const songId: string = asString(item['songId']);
    if (songId.length === 0 || seen.includes(songId)) {
      continue;
    }
    seen.push(songId);
    const types: LxQualityItem[] = [];
    const map: Record<string, LxQualityItem> = {};
    for (const formatRaw of asObjectArray(item['audioFormats'])) {
      const format: Record<string, Object> = asRecord(formatRaw);
      const quality: string = mgFormatToQuality(asString(format['formatType']));
      if (quality.length === 0) {
        continue;
      }
      addType(types, map, quality, mgSizeOf(format), '');
    }
    // img1/img2/img3 是相对路径（/data/oss/...），要补上宿主才能当封面用
    const img: string = mgImageUrl(asString(item['img3']).length > 0 ? asString(item['img3'])
      : (asString(item['img2']).length > 0 ? asString(item['img2']) : asString(item['img1'])));
    const seed: SongSeed = {
      singer: formatSingerName(item['singerList']),
      name: asString(item['songName']),
      albumName: asString(item['album']),
      albumId: asString(item['albumId']),
      songmid: songId,
      source: 'mg',
      interval: formatPlayTime(asNumber(item['duration'])),
      img: img,
      types: types,
      _types: map,
      copyrightId: asString(item['copyrightId']),
    };
    list.push(createSong(seed));
  }
  return list;
}

/** 旧结构的歌曲（榜单）：newRateFormats / artists / albumImgs / length(mm:ss) */
function mgFilterSongs(rawList: Object[]): LxMusicInfo[] {
  const list: LxMusicInfo[] = [];
  const seen: string[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const songId: string = asString(item['songId']);
    if (songId.length === 0 || seen.includes(songId)) {
      continue;
    }
    seen.push(songId);
    const types: LxQualityItem[] = [];
    const map: Record<string, LxQualityItem> = {};
    const formats: Object[] = asObjectArray(item['newRateFormats']).length > 0
      ? asObjectArray(item['newRateFormats']) : asObjectArray(item['audioFormats']);
    for (const formatRaw of formats) {
      const format: Record<string, Object> = asRecord(formatRaw);
      const quality: string = mgFormatToQuality(asString(format['formatType']));
      if (quality.length === 0) {
        continue;
      }
      addType(types, map, quality, mgSizeOf(format), '');
    }
    const length: string = asString(item['length']);
    const lengthMatch: RegExpMatchArray | null = length.match(/(\d\d:\d\d)$/);
    const albums: Object[] = asObjectArray(item['albumImgs']);
    // 同 V5：榜单给的也是相对路径，补上宿主
    const img: string = mgImageUrl(albums.length > 0 ? asString(asRecord(albums[0])['img']) : '');
    const seed: SongSeed = {
      singer: formatSingerName(item['artists']),
      name: asString(item['songName']),
      albumName: asString(item['album']),
      albumId: asString(item['albumId']),
      songmid: songId,
      source: 'mg',
      interval: lengthMatch !== null ? lengthMatch[1] : '',
      img: img,
      types: types,
      _types: map,
      copyrightId: asString(item['copyrightId']),
    };
    list.push(createSong(seed));
  }
  return list;
}

async function mgBoardSongs(bangid: string, name: string): Promise<LxListDetail> {
  const url: string = 'https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/querycontentbyId.do' +
    `?columnId=${encodeURIComponent(bangid)}&needAll=0`;
  const body: Record<string, Object> = await fetchRecord(url, { headers: MG_HEADERS }, '咪咕榜单');
  if (asString(body['code']) !== MG_SUCCESS) {
    throw new Error('咪咕榜单接口返回异常');
  }
  const contents: Object[] = asObjectArray(asRecord(body['columnInfo'])['contents']);
  const objects: Object[] = [];
  for (const raw of contents) {
    objects.push(asRecord(raw)['objectInfo']);
  }
  const songs: LxMusicInfo[] = mgFilterSongs(objects);
  return { list: songs, total: songs.length, info: emptyListInfo(name) };
}

// ================================================================== QQ 音乐 tx

const TX_SORTS: LxSortItem[] = [
  { name: '最热', tid: 'hot', id: '5' },
  { name: '最新', tid: 'new', id: '2' },
];
const TX_MUSICU: string = 'https://u.y.qq.com/cgi-bin/musicu.fcg' +
  '?loginUin=0&hostUin=0&format=json&inCharset=utf-8&outCharset=utf-8&notice=0' +
  '&platform=wk_v15.json&needNewCode=0';
/** POST 用的 musicu 端点：新版歌单详情把参数放在请求体里，query 那些参数不需要 */
const TX_MUSICU_BARE: string = 'https://u.y.qq.com/cgi-bin/musicu.fcg';
/** 新版歌单详情一次取多少首（洛雪 getListDetail2 的 song_num） */
const TX_DISS_SONG_NUM: number = 1000;

/** 新版歌单详情（musicu）的请求体，字段照抄洛雪 tx/songList.js 的 getListDetail2 */
interface TxDissInfoParam {
  /**
   * disstid **必须按数字传**（2026-11-23 实测）：传字符串时 musicu 回
   * `param error`，歌单详情取不到。歌单 id 目前 10~11 位，2^53 精度足够。
   */
  disstid: number;
  userinfo: number;
  tag: number;
  orderlist: number;
  song_begin: number;
  song_num: number;
  onlysonglist: number;
  enc_host_uin: string;
}

interface TxDissInfoModule {
  module: string;
  method: string;
  param: TxDissInfoParam;
}

interface TxDissInfoComm {
  cv: number;
  ct: number;
  format: string;
  inCharset: string;
  outCharset: string;
  platform: string;
  needNewCode: number;
  uin: number;
}

interface TxDissInfoPayload {
  comm: TxDissInfoComm;
  req_1: TxDissInfoModule;
}
/** 榜单页里每一行的原始片段（只用来切分） */
const TX_PERIOD_LIST = /data-listname="(.+?)" data-tid=".*?\/(.+?)" data-date="(.+?)" .+?<\/i>/g;
/** 从单行里取出「榜单 id -> 周期」；不能带 g，需要分组 */
const TX_PERIOD_ROW = /data-listname="(.+?)" data-tid=".*?\/(.+?)" data-date="(.+?)" .+?<\/i>/;

/** QQ 音乐请求体的固定结构（musicu.fcg 的 data 字段） */
interface TxComm {
  cv: number;
  ct: number;
}

interface TxPlaylistParam {
  id: number;
  sin: number;
  size: number;
  order: number;
  cur_page: number;
}

interface TxPlaylistModule {
  method: string;
  param: TxPlaylistParam;
  module: string;
}

interface TxPlaylistPayload {
  comm: TxComm;
  playlist: TxPlaylistModule;
}

interface TxToplistParam {
  topid: number;
  num: number;
  period?: string;
}

interface TxBoardComm {
  uin: number;
  format: string;
  ct: number;
  cv: number;
}

interface TxToplistModule {
  module: string;
  method: string;
  param: TxToplistParam;
}

interface TxBoardPayload {
  toplist: TxToplistModule;
  comm: TxBoardComm;
}

async function txPlaylists(sortId: string, page: number): Promise<LxPlaylistItem[]> {
  const param: TxPlaylistParam = {
    id: 10000000,
    sin: 36 * (page - 1),
    size: 36,
    order: Number.parseInt(sortId, 10),
    cur_page: page,
  };
  const module: TxPlaylistModule = {
    method: 'get_playlist_by_tag',
    param: param,
    module: 'playlist.PlayListPlazaServer',
  };
  const comm: TxComm = { cv: 1602, ct: 20 };
  const payload: TxPlaylistPayload = { comm: comm, playlist: module };
  const url: string = `${TX_MUSICU}&data=${encodeURIComponent(JSON.stringify(payload))}`;
  const body: Record<string, Object> = await fetchRecord(url, undefined, 'QQ 歌单');
  if (asNumber(body['code']) !== 0) {
    throw new Error('QQ 歌单接口返回异常');
  }
  const data: Record<string, Object> = asRecord(asRecord(body['playlist'])['data']);
  return txFilterPlaylists(asObjectArray(data['v_playlist']));
}

function txFilterPlaylists(rawList: Object[]): LxPlaylistItem[] {
  const list: LxPlaylistItem[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const ids: Object[] = asObjectArray(item['song_ids']);
    const modify: number = asNumber(item['modify_time']);
    const playlist: LxPlaylistItem = {
      id: asString(item['tid']),
      name: asString(item['title']),
      author: asString(asRecord(item['creator_info'])['nick']),
      img: asString(item['cover_url_medium']),
      desc: descText(asString(item['desc'])),
      playCount: formatPlayCount(asNumber(item['access_num'])),
      total: ids.length,
      time: modify > 0 ? dateFormat(modify * 1000) : '',
      source: 'tx',
    };
    list.push(playlist);
  }
  return list;
}

/**
 * QQ 歌单详情
 *
 * 两条路都留着，但顺序与洛雪相反：洛雪先打老的 fcg_ucc_getcdinfo_byids_cp、
 * 失败再走新版 musicu；实测老接口已经下线（code=-1，见 tools/live_list_probe.js），
 * 所以这里新版优先、老接口兜底。两条路的 songlist 是同一套字段，共用 txFilterSongs。
 *
 * **必须真翻页**：新版接口一次最多给 song_num 首（实测传 1000 只回 999 首），而 QQ 上
 * 上千首的歌单并不少见（实测过一张 1919 首的）。早先这里把整张歌单当成一页取、
 * page 参数直接丢掉，getPlaylistDetailAll 第二页拿到的还是同一批歌，判定「没有新歌」
 * 就停了 —— 于是超过 1000 首的部分被**静默丢掉**（不报错、歌单名也对，只是少了）。
 * 现在按 song_begin = (page-1) * 每页条数 真翻页。
 */
async function txPlaylistDetail(id: string, page: number): Promise<LxListDetail> {
  // 老接口不分页（一次给全），只有第一页才值得退回它：后面的页退回会把整张歌单再给一遍
  if (page > 1) {
    return await txPlaylistDetailMusicu(id, page);
  }
  let primary: Error | null = null;
  try {
    return await txPlaylistDetailMusicu(id, page);
  } catch (e) {
    primary = e as Error;
  }
  try {
    return await txPlaylistDetailLegacy(id);
  } catch (legacyFailure) {
    /**
     * 两条路都失败：抛**新版**那个错误。它带 data.code / msg（例如
     * `data.code=-100006, msg=get diss info from tmem error` 就是「歌单不存在」），
     * 而老接口永远只有一句「接口返回异常」—— 让兜底把它盖掉的话，
     * 用户看到的还是那句毫无信息量的话。
     */
    const legacy: Error = legacyFailure as Error;
    throw (primary !== null ? primary : legacy);
  }
}

/** 新版：music.srfDissInfo.aiDissInfo / uniform_get_Dissinfo（洛雪 tx/songList.js 的 getListDetail2） */
async function txPlaylistDetailMusicu(id: string, page: number): Promise<LxListDetail> {
  const param: TxDissInfoParam = {
    disstid: asNumber(id),
    userinfo: 1,
    tag: 1,
    orderlist: 1,
    song_begin: (page > 0 ? page - 1 : 0) * TX_DISS_SONG_NUM,
    song_num: TX_DISS_SONG_NUM,
    onlysonglist: 0,
    enc_host_uin: '',
  };
  const module: TxDissInfoModule = {
    module: 'music.srfDissInfo.aiDissInfo',
    method: 'uniform_get_Dissinfo',
    param: param,
  };
  const comm: TxDissInfoComm = {
    cv: 4747474,
    ct: 24,
    format: 'json',
    inCharset: 'utf-8',
    outCharset: 'utf-8',
    platform: 'yqq.json',
    needNewCode: 1,
    uin: 0,
  };
  const payload: TxDissInfoPayload = { comm: comm, req_1: module };
  const headers: Record<string, string> = {
    'Origin': 'https://y.qq.com',
    'Referer': `https://y.qq.com/n/yqq/playsquare/${id}.html`,
  };
  const body: Record<string, Object> =
    await fetchRecord(TX_MUSICU_BARE, { method: 'post', headers: headers, body: payload },
      'QQ 歌单详情');
  if (asNumber(body['code']) !== 0) {
    throw detailErrorOf('tx', asString(body['code']), '', id);
  }
  const req: Record<string, Object> = asRecord(body['req_1']);
  const data: Record<string, Object> = asRecord(req['data']);
  const songs: Object[] = asObjectArray(data['songlist']);
  if (asNumber(req['code']) !== 0) {
    throw detailErrorOf('tx', asString(req['code']), asString(req['msg']), id);
  }
  /**
   * 歌单不存在时 QQ 不回非 0 的 code，而是 `code=0` + `data.code=-100006`
   * + `msg="get diss info from tmem error"`（2026-11-23 实测 disstid=999999999999）。
   * 之前这里只按「songlist 为空」判失败，用户只看到「没取到歌曲」，
   * 既不知道歌单没了、也不知道是不是接口抽风。
   */
  const dataCode: string = asString(data['code']);
  if (dataCode.length > 0 && dataCode !== '0' && songs.length === 0) {
    throw detailErrorOf('tx', dataCode, asString(data['msg']), id);
  }
  if (songs.length === 0 && page <= 1) {
    throw new Error(`QQ 歌单详情接口没取到歌曲（disstid=${id}）`);
  }
  // 翻到最后一页之后（歌单被改短、或 total 与页数对不齐时）接口仍回 code=0、songlist 为空：
  // 这是「没有下一页」，不是失败 —— 交给 getPlaylistDetailAll 的「没有新歌」判定收尾
  const dir: Record<string, Object> = asRecord(data['dirinfo']);
  const total: number = asNumber(data['total_song_num']);
  const info: LxListInfo = {
    name: asString(dir['title']),
    img: asString(dir['picurl']),
    desc: descText(asString(dir['desc'])),
    author: asString(dir['host_nick']),
    playCount: formatPlayCount(asNumber(dir['listennum'])),
  };
  return { list: txFilterSongs(songs), total: total > 0 ? total : songs.length, info: info };
}

/** 老接口（cdlist）：QQ 已下线，只作为兜底留着 */
async function txPlaylistDetailLegacy(id: string): Promise<LxListDetail> {
  const url: string = 'https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg' +
    `?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=${encodeURIComponent(id)}` +
    '&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0' +
    '&platform=yqq.json&needNewCode=0';
  const headers: Record<string, string> = {
    'Origin': 'https://y.qq.com',
    'Referer': `https://y.qq.com/n/yqq/playsquare/${id}.html`,
  };
  const body: Record<string, Object> = await fetchRecord(url, { headers: headers }, 'QQ 歌单详情');
  const cdlist: Object[] = asObjectArray(body['cdlist']);
  if (asNumber(body['code']) !== 0 || cdlist.length === 0) {
    throw detailErrorOf('tx', asString(body['code']), '', id);
  }
  const cd: Record<string, Object> = asRecord(cdlist[0]);
  const songs: Object[] = asObjectArray(cd['songlist']);
  const info: LxListInfo = {
    name: asString(cd['dissname']),
    img: asString(cd['logo']),
    desc: descText(asString(cd['desc'])),
    author: asString(cd['nickname']),
    playCount: formatPlayCount(asNumber(cd['visitnum'])),
  };
  return { list: txFilterSongs(songs), total: songs.length, info: info };
}

function txFilterSongs(rawList: Object[]): LxMusicInfo[] {
  const list: LxMusicInfo[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const file: Record<string, Object> = asRecord(item['file']);
    const album: Record<string, Object> = asRecord(item['album']);
    const types: LxQualityItem[] = [];
    const map: Record<string, LxQualityItem> = {};
    const size128: number = asNumber(file['size_128mp3']);
    if (size128 !== 0) {
      addType(types, map, '128k', sizeFormate(size128), '');
    }
    const size320: number = asNumber(file['size_320mp3']);
    if (size320 !== 0) {
      addType(types, map, '320k', sizeFormate(size320), '');
    }
    const sizeFlac: number = asNumber(file['size_flac']);
    if (sizeFlac !== 0) {
      addType(types, map, 'flac', sizeFormate(sizeFlac), '');
    }
    const sizeHires: number = asNumber(file['size_hires']);
    if (sizeHires !== 0) {
      addType(types, map, 'flac24bit', sizeFormate(sizeHires), '');
    }
    const albumName: string = asString(album['name']);
    const albumMid: string = asString(album['mid']);
    const singers: Object[] = asObjectArray(item['singer']);
    let img: string = '';
    if (albumName.length === 0 || albumName === '空') {
      if (singers.length > 0) {
        img = `https://y.gtimg.cn/music/photo_new/T001R500x500M000${asString(asRecord(singers[0])['mid'])}.jpg`;
      }
    } else {
      img = `https://y.gtimg.cn/music/photo_new/T002R500x500M000${albumMid}.jpg`;
    }
    const seed: SongSeed = {
      singer: formatSingerName(item['singer']),
      name: asString(item['title']),
      albumName: albumName,
      albumId: albumMid,
      songmid: asString(item['mid']),
      source: 'tx',
      interval: formatPlayTime(asNumber(item['interval'])),
      img: img,
      types: types,
      _types: map,
      songId: asString(item['id']),
      albumMid: albumMid,
      strMediaMid: asString(file['media_mid']),
      // 别名 / 出处：QQ 的 subtitle（「TV动画《…》片头曲」这类，外文歌也常把中文译名放这里）
      alias: aliasOfMusicInfo(item),
      subtitle: subtitleOfMusicInfo(item),
    };
    list.push(createSong(seed));
  }
  return list;
}

/** 榜单的周期（period）要从榜单页抓，抓不到就留空让服务端用当前周期 */
async function txBoardPeriod(bangid: string): Promise<string> {
  try {
    const result: FetchResult = await httpFetch('https://c.y.qq.com/node/pc/wk_v15/top.html',
      { rawText: true, timeout: 12000 });
    const html: string = resultText(result, 'QQ 榜单页');
    const rows: RegExpMatchArray | null = html.match(TX_PERIOD_LIST);
    if (rows === null) {
      return '';
    }
    for (const row of rows) {
      const matched: RegExpMatchArray | null = row.match(TX_PERIOD_ROW);
      if (matched === null) {
        continue;
      }
      if (matched[2] === bangid) {
        return matched[3];
      }
    }
    return '';
  } catch (e) {
    return '';
  }
}

async function txBoardSongs(bangid: string, name: string,
  limit: number = 0): Promise<LxListDetail> {
  const period: string = await txBoardPeriod(bangid);
  const param: TxToplistParam = {
    topid: Number.parseInt(bangid, 10),
    num: limit > 0 ? limit : 300,
  };
  if (period.length > 0) {
    param.period = period;
  }
  const module: TxToplistModule = {
    module: 'musicToplist.ToplistInfoServer',
    method: 'GetDetail',
    param: param,
  };
  const comm: TxBoardComm = { uin: 0, format: 'json', ct: 20, cv: 1859 };
  const payload: TxBoardPayload = { toplist: module, comm: comm };
  const headers: Record<string, string> = {
    'User-Agent': 'Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)',
  };
  const body: Record<string, Object> = await fetchRecord(TX_MUSICU,
    { method: 'post', headers: headers, body: payload }, 'QQ 榜单');
  if (asNumber(body['code']) !== 0) {
    throw new Error('QQ 榜单接口返回异常');
  }
  const songs: Object[] = asObjectArray(asRecord(asRecord(body['toplist'])['data'])['songInfoList']);
  return { list: txFilterSongs(songs), total: songs.length, info: emptyListInfo(name) };
}

// ================================================================== 网易 wy

const WY_SORTS: LxSortItem[] = [
  { name: '最热', tid: 'hot', id: 'hot' },
];
/**
 * 网易明文接口（歌单广场 /api/playlist/list、歌单详情 /api/v6/playlist/detail、
 * 歌曲详情 /api/song/detail）的公共请求头。
 *
 * `Cookie: os=pc` 这一行是必需的，不是可有可无的装饰：不带它，歌单详情返回的
 * `playlist.tracks` 会被砍成开头若干首的「试听预览」——实测普通用户歌单恒 10 首、
 * 「我喜欢的音乐」6 首（同一次请求里 `playlist.trackIds` 却是完整的一整份）。
 * 这个 cookie 只声明客户端形态，不需要登录态 —— 但**不能把 `MUSIC_U` 写空串**。
 *
 * 2026-10-21：改成函数，Cookie 由 `musicCookieHeader('wy')` 决定 —— 用户在
 * 「设置 - 登录音乐」登录网易后，这里会带上 `MUSIC_U`，接口才会把母带 / 沉浸声 /
 * 杜比全景声（`jymaster / sky / dolby`）这类**账号权益档**报进 `privilege.maxBrLevel`
 * （匿名请求实测最高只到 `hires`，见 core/music/MusicAccount.ets 的说明）。
 */
function wyHeaders(): Record<string, string> {
  return {
    'User-Agent': 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      'Chrome/60.0.3112.90 Safari/537.36',
    'Referer': 'https://music.163.com/',
    'Origin': 'https://music.163.com',
    'Cookie': musicCookieHeader('wy'),
  };
}

/**
 * 网易推荐歌单。
 * 洛雪走 weapi 加密，这里用明文 /api 接口（不加密、不登录），能通就通，不通会抛错。
 */
async function wyPlaylists(page: number): Promise<LxPlaylistItem[]> {
  const offset: number = 30 * (page - 1);
  const form: Record<string, string> = {
    'cat': '全部',
    'order': 'hot',
    'limit': '30',
    'offset': `${offset}`,
    'total': 'true',
  };
  const body: Record<string, Object> = await fetchRecord('https://music.163.com/api/playlist/list',
    { method: 'post', headers: wyHeaders(), form: form }, '网易歌单');
  if (asNumber(body['code']) !== 200) {
    throw new Error('网易歌单接口返回异常');
  }
  return wyFilterPlaylists(asObjectArray(body['playlists']));
}

function wyFilterPlaylists(rawList: Object[]): LxPlaylistItem[] {
  const list: LxPlaylistItem[] = [];
  for (const raw of rawList) {
    const item: Record<string, Object> = asRecord(raw);
    const createTime: number = asNumber(item['createTime']);
    const playlist: LxPlaylistItem = {
      id: asString(item['id']),
      name: asString(item['name']),
      author: asString(asRecord(item['creator'])['nickname']),
      img: asString(item['coverImgUrl']),
      desc: descText(asString(item['description'])),
      playCount: formatPlayCount(asNumber(item['playCount'])),
      total: asNumber(item['trackCount']),
      time: createTime > 0 ? dateFormat(createTime) : '',
      source: 'wy',
    };
    list.push(playlist);
  }
  return list;
}

/**
 * 网易「私人推荐」歌单（每日推荐 / 私人雷达那一类）
 *
 * 走 **weapi**（不是明文）：公认实现 NeteaseCloudMusicApi 的 recommend_resource 模块就是
 * `createOption(query, 'weapi')`，其 request 会把路径改写成
 * `/weapi/v1/discovery/recommend/resource`，参数做成 `params` + `encSecKey`，
 * 并把 Cookie 里的 `__csrf` 作为 `csrf_token` 一起加密进去。
 *
 * 之前这里用明文空 form POST `/api/...`：匿名请求能拿到 `code:301`（说明路径存在、缺登录），
 * 但真登录后依然取不到 —— 因为缺了这层加密与 csrf。登录态用 `musicCookieHeader('wy')`
 * 现拼（含 `MUSIC_U` / `__csrf`），调用方（推荐页）自己按登录态决定要不要调。
 *
 * 返回歌单卡片要的那几项：id / 名字 / 封面 / 播放量 / 曲目数 / 作者。
 * 注意这个接口的播放量字段是小写 `playcount`（歌单广场用的是 `playCount`），两边都认。
 */
export const WY_DAILY_PLAYLIST_ID: string = 'wy_daily';

export async function getWyPersonalizedPlaylists(): Promise<LxPlaylistItem[]> {
  const cookie: string = musicCookieHeader('wy');
  const form: Record<string, string> = wyWeapiForm({ 'csrf_token': wyCsrfFromCookie(cookie) });
  const emptyDaily: LxMusicInfo[] = [];
  const results = await Promise.all([
    fetchRecord('https://music.163.com/weapi/v1/discovery/recommend/resource',
      { method: 'post', headers: wyHeaders(), form: form }, '网易私人推荐'),
    getWyDailySongs().catch((): LxMusicInfo[] => emptyDaily),
  ]);
  const body: Record<string, Object> = results[0];
  const dailySongs: LxMusicInfo[] = results[1];
  const code: number = asNumber(body['code']);
  if (code !== 200) {
    throw new Error(`网易私人推荐接口返回 code ${code}（需要登录，或登录已过期）`);
  }
  const out: LxPlaylistItem[] = [];
  for (const raw of asObjectArray(body['recommend'])) {
    const item: Record<string, Object> = asRecord(raw);
    const play: number = asNumber(item['playcount']) > 0
      ? asNumber(item['playcount']) : asNumber(item['playCount']);
    // 网易这个接口的字段名与歌单广场那套不完全一样：copywriter 当简介、creator 可能没有
    const playlist: LxPlaylistItem = {
      id: asString(item['id']),
      name: asString(item['name']),
      author: asString(asRecord(item['creator'])['nickname']),
      img: asString(item['picUrl']),
      desc: descText(asString(item['copywriter'])),
      playCount: formatPlayCount(play),
      total: asNumber(item['trackCount']),
      time: '',
      source: 'wy',
    };
    out.push(playlist);
  }
  if (dailySongs.length > 0 && !out.some((p: LxPlaylistItem) => p.id === WY_DAILY_PLAYLIST_ID || p.name === '每日推荐')) {
    out.unshift({
      id: WY_DAILY_PLAYLIST_ID,
      name: '每日推荐',
      author: '网易云音乐',
      img: dailySongs[0].img,
      desc: '根据你的音乐口味生成，每天更新',
      playCount: '',
      total: dailySongs.length,
      time: '',
      source: 'wy',
    });
  }
  return out;
}

/**
 * 网易每日推荐歌曲（weapi `/weapi/v3/discovery/recommend/songs`）
 *
 * 与 `getWyPersonalizedPlaylists()` 同一套 weapi 加密与 cookie 逻辑；
 * 返回 `data.dailySongs`，并尽量收集顶层 `privileges` 或每首歌自带的 `privilege` 对象。
 */
export async function getWyDailySongs(): Promise<LxMusicInfo[]> {
  const cookie: string = musicCookieHeader('wy');
  const form: Record<string, string> = wyWeapiForm({ 'csrf_token': wyCsrfFromCookie(cookie) });
  const body: Record<string, Object> = await fetchRecord(
    'https://music.163.com/weapi/v3/discovery/recommend/songs',
    { method: 'post', headers: wyHeaders(), form: form }, '网易每日推荐');
  const code: number = asNumber(body['code']);
  if (code !== 200) {
    throw new Error(`网易每日推荐接口返回 code ${code}（需要登录，或登录已过期）`);
  }
  const data: Record<string, Object> = asRecord(body['data']);
  const rawSongs: Object[] = asObjectArray(data['dailySongs']);
  let privileges: Object[] = asObjectArray(body['privileges']);
  if (privileges.length === 0 && rawSongs.length > 0) {
    const collected: Object[] = [];
    for (const raw of rawSongs) {
      const item: Record<string, Object> = asRecord(raw);
      const priv: Record<string, Object> = asRecord(item['privilege']);
      if (Object.keys(priv).length > 0) {
        collected.push(priv);
      }
    }
    privileges = collected;
  }
  return wyFilterSongs(rawSongs, privileges);
}

/** 网易歌曲详情（/api/song/detail）一批最多塞多少 id（照洛雪与同工作区 RzdMusic 的做法按 100 批） */
const WY_SONG_BATCH: number = 100;

/**
 * 网易歌单/榜单歌曲：明文 /api/v6/playlist/detail（榜单就是一个特殊歌单）。
 * 响应里有 playlist.tracks 与顶层 privileges，正好配成一份带音质的歌曲列表。
 *
 * ⚠️ 这里必须按 `trackIds` 取歌，不能只信 `tracks`：网易对「非官方歌单」会把
 * `tracks` 砍成开头若干首（**2026-11-23 复核：带 `Cookie: os=pc` 也仍然是砍的** ——
 * 实测 30 首的用户歌单 `tracks` 只回 10 首、`trackIds` 是完整的 30 条；只有官方榜单
 * 才给全量。所以「带 cookie 就是全量」这句话不成立，补齐这一步才是主力）。
 * 完整曲目 id 一直在同响应的 `playlist.trackIds` 里 —— 原实现只拿它算了 `total`，
 * 于是出现「共 27 首」却只有 10 行、导入只落 10 首这种事。
 */
async function wyPlaylistDetail(id: string, page: number, name: string,
  limit: number = 0): Promise<LxListDetail> {
  if (id === WY_DAILY_PLAYLIST_ID) {
    const title: string = name.length > 0 ? name : '每日推荐';
    if (page > 1) {
      return { list: [], total: 0, info: emptyListInfo(title) };
    }
    const songs: LxMusicInfo[] = await getWyDailySongs();
    const info: LxListInfo = {
      name: title,
      img: songs.length > 0 ? songs[0].img : '',
      desc: '根据你的音乐口味生成，每天更新',
      author: '网易云音乐',
      playCount: '',
    };
    return { list: songs, total: songs.length, info: info };
  }
  // 这个接口一次最多给 1000 首，够一屏歌单用，不做分页
  void page;
  const size: number = limit > 0 ? limit : 1000;
  const url: string =
    `https://music.163.com/api/v6/playlist/detail?id=${encodeURIComponent(id)}&n=${size}&s=8`;
  const body: Record<string, Object> = await fetchRecord(url, { headers: wyHeaders() }, '网易歌单详情');
  const code: number = asNumber(body['code']);
  if (code !== 200) {
    throw wyDetailError(code, asString(body['message']).length > 0
      ? asString(body['message']) : asString(body['msg']), id);
  }
  const playlist: Record<string, Object> = asRecord(body['playlist']);
  const songs: LxMusicInfo[] = wyFilterSongs(asObjectArray(playlist['tracks']),
    asObjectArray(body['privileges']));
  const trackIds: string[] = wyTrackIdsOf(playlist['trackIds']);
  /**
   * 限量取（首页那几行）时**不要按 trackIds 补齐**：榜单的 trackIds 是完整的几百首，
   * 补齐会把整张榜用 `/api/song/detail` 一批批拉回来 —— 越限越慢。
   */
  const missing: string[] = limit > 0 ? []
    : wyMissingTrackIds(wyTrackIdSequenceOf(playlist['trackIds']), songs);
  if (missing.length > 0) {
    const rest: LxMusicInfo[] = await wySongsByIds(missing);
    for (const song of rest) {
      songs.push(song);
    }
  }
  let infoName: string = asString(playlist['name']);
  if (infoName.length === 0) {
    infoName = name;
  }
  const info: LxListInfo = {
    name: infoName,
    img: asString(playlist['coverImgUrl']),
    desc: descText(asString(playlist['description'])),
    author: asString(asRecord(playlist['creator'])['nickname']),
    playCount: formatPlayCount(asNumber(playlist['playCount'])),
  };
  const total: number = trackIds.length > 0 ? trackIds.length : songs.length;
  return { list: songs, total: total, info: info };
}

/**
 * 歌单详情失败时的**可读**错误（五个平台共用）
 *
 * 群反馈要的是「具体为什么失败」，而不是笼统一句「接口返回异常」
 * （2026-11-21 02:11 Rote Sonne 的截图就是这句话，用户完全无从下手）。
 * 2026-11-23 逐平台实测到的真实返回（都是 HTTP 200、错在 body 里的 code）：
 *   - wy：`code=400`「请求参数错误」（id 不是裸数字 / 歌单不存在）、`404`（已删除或私密）、
 *     `301 / 403 / 250`（未登录或登录过期）；
 *   - mg：`code=200002`「歌单不存在」；
 *   - tx：`code=0` + `data.code=-100006`「get diss info from tmem error」（歌单不存在）、
 *     老接口 `code=-1`（已下线）；
 *   - kw：`result=ok` 但回显的 id 换了另一张歌单（见 kwPlaylistDetail 的 echo 判定），
 *     真正的 `result` 非 ok 时把原值带出来；
 *   - kg：没有 code，只有「错误页」这一种信号（见 kgPlaylistDetail）。
 *
 * 文案里都带「怎么办」，因为它会原样出现在 Toast 里（`更新失败：${message}`）。
 *
 * @param source 平台（wy / mg / tx / kw / kg）
 * @param code 平台原样给的 code / result（字符串形式，不做类型假设）
 * @param message 平台给的附加说明（可为空）
 * @param id 这次请求的歌单 id（写进文案方便用户核对 / 反馈）
 */
function detailErrorOf(source: string, code: string, message: string, id: string): Error {
  const name: string = platformName(source);
  const tail: string = message.length > 0 ? `，${message}` : '';
  if (source === 'wy') {
    if (code === '400') {
      return new Error(`网易歌单详情接口返回异常（code=400${tail}）：`
        + `歌单 id「${id}」不被接口接受，可能不是纯数字 id 或歌单已不存在`);
    }
    if (code === '404') {
      return new Error(`网易歌单详情接口返回异常（code=404${tail}）：`
        + `歌单「${id}」不存在、已删除或已设为私密`);
    }
    if (code === '301' || code === '403' || code === '250') {
      return new Error(`网易歌单详情接口返回异常（code=${code}${tail}）：`
        + '需要登录或登录已过期，请到「设置 - 登录音乐」重新登录网易云后再试');
    }
  }
  if (source === 'mg') {
    if (code === '200002') {
      return new Error(`咪咕歌单详情接口返回异常（code=200002${tail}）：`
        + `歌单「${id}」不存在、已删除或已设为私密`);
    }
    return new Error(`咪咕歌单详情接口返回异常（code=${code}${tail}）：`
      + `没能取到歌单「${id}」，可以稍后重试；一直失败就从分享链接重新导入一次`);
  }
  if (source === 'tx') {
    if (code === '-100006') {
      return new Error(`QQ 歌单详情接口返回异常（code=-100006${tail}）：`
        + `歌单「${id}」不存在、已删除或已设为私密`);
    }
    if (code === '-1') {
      return new Error(`QQ 歌单详情接口返回异常（code=-1${tail}）：`
        + `没能取到歌单「${id}」，可能接口已变更，可以稍后重试或换个歌单试试`);
    }
    return new Error(`QQ 歌单详情接口返回异常（code=${code}${tail}）：`
      + `没能取到歌单「${id}」，可以稍后重试`);
  }
  if (source === 'kw') {
    return new Error(`酷我歌单详情接口返回异常（result=${code}${tail}）：`
      + `没能取到歌单「${id}」，可以稍后重试；一直失败就从分享链接重新导入一次`);
  }
  if (source === 'kg') {
    return new Error(`酷狗歌单详情接口返回异常（${code}${tail}）：`
      + `没能取到歌单「${id}」，可以稍后重试；一直失败就从分享链接重新导入一次`);
  }
  return new Error(`${name}歌单详情接口返回异常（code=${code}${tail}）`);
}

/** 网易歌单详情失败时的可读错误（保留这个名字：调用点在 wyPlaylistDetail 里读起来更直白） */
function wyDetailError(code: number, message: string, id: string): Error {
  return detailErrorOf('wy', `${code}`, message, id);
}

/** `trackIds` 是一串 `{id}`，按原顺序取出字符串 id（丢空、去重） */
function wyTrackIdsOf(raw: Object | undefined): string[] {
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  for (const item of asObjectArray(raw)) {
    const id: string = asString(asRecord(item)['id']);
    if (id.length > 0 && !seen.has(id)) {
      seen.add(id);
      out.push(id);
    }
  }
  return out;
}

/**
 * `trackIds` 的**完整序列**（保留重复条目）
 *
 * 与 `wyTrackIdsOf` 的区别只有一个：这里的长度/重复次数与歌单里实际列出的条目一致。
 * 补齐缺歌时要用它 —— 同一首歌在歌单里出现两次，`trackIds` 里就是两条，
 * 按去重后的表去补只会补回一条，导入结果就比线上少一首（群反馈 11-20 15:19）。
 * 算「共 N 首」时仍用去重后的 `wyTrackIdsOf`（与 `playlist.trackCount` 同口径）。
 */
function wyTrackIdSequenceOf(raw: Object | undefined): string[] {
  const out: string[] = [];
  for (const item of asObjectArray(raw)) {
    const id: string = asString(asRecord(item)['id']);
    if (id.length > 0) {
      out.push(id);
    }
  }
  return out;
}

/**
 * `trackIds` 里还没出现在 `songs` 里的那些 id —— 接口截断时就是要补的这批。
 *
 * 按**多重集**比：`songs` 里已经有一份的 id 只抵扣一次，歌单里同一首歌出现两次时
 * 第二次仍然算「缺」，会被补回来（见 `wyTrackIdSequenceOf` 的说明）。
 * 旧实现在 `trackIds.length <= songs.length` 时直接返回空 —— 那个判断是错的：
 * `tracks` 里可能混进了不在 `trackIds` 里的条目，长度相等不代表没有缺口。
 */
function wyMissingTrackIds(trackIds: string[], songs: LxMusicInfo[]): string[] {
  if (trackIds.length === 0) {
    return [];
  }
  const inSongs: Map<string, number> = new Map<string, number>();
  for (const song of songs) {
    const id: string = song.songmid;
    const count: number | undefined = inSongs.get(id);
    inSongs.set(id, count === undefined ? 1 : count + 1);
  }
  const used: Map<string, number> = new Map<string, number>();
  const missing: string[] = [];
  for (const id of trackIds) {
    const availableCount: number | undefined = inSongs.get(id);
    const available: number = availableCount === undefined ? 0 : availableCount;
    const takenCount: number | undefined = used.get(id);
    const taken: number = takenCount === undefined ? 0 : takenCount;
    if (taken < available) {
      used.set(id, taken + 1);
      continue;
    }
    missing.push(id);
  }
  return missing;
}

/**
 * 老格式歌曲折成 v6 详情那套字段名。
 *
 * 同一首歌，两颗接口给的字段名不一样：
 *   /api/v6/playlist/detail 的 tracks：`ar` / `al` / `dt` / `l` / `m` / `h` / `sq` / `hr`
 *   /api/song/detail 的 songs ：`artists` / `album` / `duration` / `lMusic` / `mMusic` / `hMusic` / `sqMusic` / `hrMusic`
 * 折过去之后就能跟 tracks 一样丢给 wyFilterSongs，不必再维护第二套组歌逻辑。
 * 两边字段都在时以 v6 的写法为准，那时这层等于透明（接口哪天统一了也不用改这里）。
 */
function wyNormalizeSong(raw: Object): Record<string, Object> {
  const item: Record<string, Object> = asRecord(raw);
  const out: Record<string, Object> = {};
  for (const key of Object.keys(item)) {
    out[key] = item[key];
  }
  const aliases: string[][] = [
    ['ar', 'artists'], ['al', 'album'], ['dt', 'duration'],
    ['l', 'lMusic'], ['m', 'mMusic'], ['h', 'hMusic'], ['sq', 'sqMusic'], ['hr', 'hrMusic'],
  ];
  for (const pair of aliases) {
    if (out[pair[0]] === undefined && item[pair[1]] !== undefined) {
      out[pair[0]] = item[pair[1]];
    }
  }
  return out;
}

/**
 * 由老格式的 lMusic/mMusic/hMusic/sqMusic/hrMusic 反推一个 v6 那样的 privilege（音质档位）。
 *
 * `/api/song/detail` 不返回 privileges，而 wyFilterSongs 是靠 privilege 决定列哪几档音质的，
 * 不给的话补回来的歌会缺音质标记（能播，但列表上看不出有 320k / 无损）。
 * 有哪一档就报到哪一档；这只是一个上限，真正能不能放还是播放时由源规则按 id 去问。
 */
function wyPrivilegeOf(song: Record<string, Object>): Record<string, Object> {
  const hires: number = wyBitrateOf(song, 'hr');
  const lossless: number = wyBitrateOf(song, 'sq');
  let maxbr: number = 0;
  if (hires > 0 || lossless > 0) {
    maxbr = 999000;
  } else if (wyBitrateOf(song, 'h') > 0) {
    maxbr = 320000;
  } else if (wyBitrateOf(song, 'm') > 0) {
    maxbr = 192000;
  } else if (wyBitrateOf(song, 'l') > 0) {
    maxbr = 128000;
  }
  return {
    'id': asString(song['id']),
    'maxbr': maxbr,
    'maxBrLevel': hires > 0 ? 'hires' : '',
  };
}

/** 某一档音频对象的码率（0 = 这档没有） */
function wyBitrateOf(song: Record<string, Object>, key: string): number {
  return asNumber(asRecord(song[key])['bitrate']);
}

/**
 * 按 id 批量取歌（明文 /api/song/detail），补 tracks 被截断时缺的那些。
 *
 * 这个接口回的是老 schema（见 wyNormalizeSong），且不带 privileges（音质档位自己推）。
 * 单批失败只跳过这一批：能补多少补多少，不因为补歌失败把整张歌单变成错误。
 */
export async function wySongsByIds(ids: string[]): Promise<LxMusicInfo[]> {
  const out: LxMusicInfo[] = [];
  for (let start = 0; start < ids.length; start += WY_SONG_BATCH) {
    const batch: string[] = ids.slice(start, start + WY_SONG_BATCH);
    const queries: string[] = [];
    for (const id of batch) {
      queries.push(`{"id":${id}}`);
    }
    const url: string = `https://music.163.com/api/song/detail?ids=` +
      `${encodeURIComponent(JSON.stringify(batch))}&c=${encodeURIComponent(`[${queries.join(',')}]`)}`;
    try {
      const body: Record<string, Object> = await fetchRecord(url, { headers: wyHeaders() }, '网易歌曲详情');
      const songs: Object[] = [];
      const privileges: Object[] = [];
      const given: Object[] = asObjectArray(body['privileges']);
      for (const one of asObjectArray(body['songs'])) {
        const song: Record<string, Object> = wyNormalizeSong(one);
        songs.push(song);
        privileges.push(given.length > 0 ? wyFindPrivilege(given, asString(song['id'])) : wyPrivilegeOf(song));
      }
      for (const song of wyFilterSongs(songs, privileges)) {
        out.push(song);
      }
    } catch (e) {
      // 这一批没补到就算了，剩下的还能用
    }
  }
  return out;
}

function wyFilterSongs(rawList: Object[], privileges: Object[]): LxMusicInfo[] {
  const list: LxMusicInfo[] = [];
  for (let index = 0; index < rawList.length; index++) {
    const item: Record<string, Object> = asRecord(rawList[index]);
    const songId: string = asString(item['id']);
    const privilege: Record<string, Object> = wyFindPrivilege(privileges, songId);
    // 没有对应权限信息时也照样列出来（音质未知，播放时按源声明的音质协商）
    const types: LxQualityItem[] = [];
    const map: Record<string, LxQualityItem> = {};
    const maxBr: number = asNumber(privilege['maxbr']);
    if (asString(privilege['maxBrLevel']) === 'hires') {
      addType(types, map, 'flac24bit',
        asString(privilege['maxBrLevel']).length > 0 ? wySizeOf(item, 'hr') : '', '');
    }
    if (maxBr === 999000) {
      addType(types, map, 'flac', wySizeOf(item, 'sq'), '');
    }
    if (maxBr === 999000 || maxBr === 320000) {
      addType(types, map, '320k', wySizeOf(item, 'h'), '');
    }
    if (maxBr === 999000 || maxBr === 320000 || maxBr === 192000 || maxBr === 128000) {
      addType(types, map, '128k', wySizeOf(item, 'l'), '');
    }
    // 拓展档（母带 / 沉浸声 / 杜比全景声）与搜索那条路用同一套规则补进 _types：
    // 设置里没开「拓展音质」时它们不参与协商，开了才会出现在播放页的音质面板里
    appendWyExtendQualities(privilege, item, types, map);
    const album: Record<string, Object> = asRecord(item['al']);
    const pc: Record<string, Object> = asRecord(item['pc']);
    const hasPc: boolean = Object.keys(pc).length > 0;
    const seed: SongSeed = {
      singer: hasPc ? asString(pc['ar']) : formatSingerName(item['ar']),
      name: hasPc ? asString(pc['sn']) : asString(item['name']),
      albumName: hasPc ? asString(pc['alb']) : asString(album['name']),
      albumId: asString(album['id']),
      songmid: songId,
      source: 'wy',
      interval: formatPlayTime(asNumber(item['dt']) / 1000),
      img: asString(album['picUrl']),
      types: types,
      _types: map,
      // 别名 / 出处：歌单 / 榜单这条路走的是 eapi，字段与搜索那条一样
      // （tns 译名、alia 是「TV动画《…》片头曲」这类说明）。
      // 有 pc（云盘歌匹配到的正式条目）时与上面的 name / singer / album 一样以 pc 为准，
      // 免得把原条目的译名挂到另一首歌上
      alias: aliasOfMusicInfo(hasPc ? pc : item),
      subtitle: subtitleOfMusicInfo(hasPc ? pc : item),
    };
    list.push(createSong(seed));
  }
  return list;
}

function wyFindPrivilege(privileges: Object[], songId: string): Record<string, Object> {
  for (const raw of privileges) {
    const privilege: Record<string, Object> = asRecord(raw);
    if (asString(privilege['id']) === songId) {
      return privilege;
    }
  }
  return {};
}

/** 取某档音质的文件大小（item.h / item.l / item.sq / item.hr 的 size） */
function wySizeOf(item: Record<string, Object>, key: string): string {
  const detail: Record<string, Object> = asRecord(item[key]);
  const size: number = asNumber(detail['size']);
  return size > 0 ? sizeFormate(size) : '';
}

// ================================================================== 榜单数据
//
// 洛雪各平台的榜单列表就是写死的数组（上游的 getBoards 也是返回这个数组），
// 这里只保留有名字的前若干张榜 —— 排在后面的多是「XX 地区榜 / 语种榜」这类长尾。

function boardsOf(source: string, pairs: string[][]): LxBoardItem[] {
  const list: LxBoardItem[] = [];
  for (const pair of pairs) {
    const board: LxBoardItem = {
      id: `${source}__${pair[0]}`,
      name: pair[1],
      bangid: pair[0],
      source: source,
    };
    list.push(board);
  }
  return list;
}

const KW_BOARDS: LxBoardItem[] = boardsOf('kw', [
  ['93', '飙升榜'], ['17', '新歌榜'], ['16', '热歌榜'], ['158', '抖音热歌榜'],
  ['292', '铃声榜'], ['284', '热评榜'], ['290', 'ACG新歌榜'], ['286', '台湾KKBOX榜'],
  ['279', '冬日暖心榜'], ['281', '巴士随身听榜'], ['255', 'KTV点唱榜'], ['280', '家务进行曲榜'],
  ['282', '熬夜修仙榜'], ['283', '枕边轻音乐榜'], ['278', '古风音乐榜'], ['264', '华语榜'],
]);

const KG_BOARDS: LxBoardItem[] = boardsOf('kg', [
  ['8888', 'TOP500'], ['6666', '飙升榜'], ['59703', '蜂鸟流行音乐榜'], ['52144', '抖音热歌榜'],
  ['52767', '快手热歌榜'], ['24971', 'DJ热歌榜'], ['23784', '网络红歌榜'], ['44412', '说唱先锋榜'],
  ['31308', '内地榜'], ['33160', '电音榜'], ['31313', '香港地区榜'], ['51341', '民谣榜'],
  ['54848', '台湾地区榜'], ['31310', '欧美榜'], ['33162', 'ACG新歌榜'], ['31311', '韩国榜'],
]);

const MG_BOARDS: LxBoardItem[] = boardsOf('mg', [
  ['27553319', '新歌榜'], ['27186466', '热歌榜'], ['27553408', '原创榜'],
  ['75959118', '音乐风向榜'], ['76557036', '彩铃分贝榜'], ['76557745', '会员臻爱榜'],
  ['23189800', '港台榜'], ['23189399', '内地榜'], ['19190036', '欧美榜'], ['83176390', '国风金曲榜'],
]);

const TX_BOARDS: LxBoardItem[] = boardsOf('tx', [
  ['4', '流行指数榜'], ['26', '热歌榜'], ['27', '新歌榜'], ['62', '飙升榜'],
  ['58', '说唱榜'], ['57', '喜力电音榜'], ['28', '网络歌曲榜'], ['5', '内地榜'],
  ['3', '欧美榜'], ['59', '香港地区榜'], ['16', '韩国榜'], ['60', '抖快榜'],
  ['29', '影视金曲榜'], ['17', '日本榜'], ['52', '腾讯音乐人原创榜'], ['36', 'K歌金曲榜'],
]);

const WY_BOARDS: LxBoardItem[] = boardsOf('wy', [
  ['19723756', '飙升榜'], ['3779629', '新歌榜'], ['2884035', '原创榜'], ['3778678', '热歌榜'],
  ['991319590', '说唱榜'], ['71384707', '古典榜'], ['1978921795', '电音榜'], ['5453912201', '黑胶VIP爱听榜'],
  ['71385702', 'ACG榜'], ['745956260', '韩语榜'], ['10520166', '国电榜'], ['180106', 'UK排行榜周榜'],
  ['60198', '美国Billboard榜'], ['3812895', 'Beatport全球电子舞曲榜'], ['21845217', 'KTV唛榜'],
  ['60131', '日本Oricon榜'],
]);

// ================================================================== 专辑
//
// 播放页第三行的专辑名点进去就是这一页：一张专辑里的全部歌曲。
//
// 与歌单详情**不是**同一条接口（各平台的专辑接口与歌单接口是两套），所以这里单列一段。
// 只取歌，不取专辑详情：播放页已经把专辑名 / 歌手 / 封面带过来了（路由参数），
// 那一页的头部直接用它们，不必再为一个「简介」多打一次请求 —— 专辑简介在手机上也读不下去。
//
// 翻页口径与 getPlaylistDetail 一致：page 从 1 开始，返回 page / maxPage 交给列表页
// 「滚到底再拉」。网易的专辑接口一次回全，所以它永远是 maxPage = 1。

/** 专辑歌曲页 */
export interface LxAlbumSongs {
  list: LxMusicInfo[];
  total: number;
  page: number;
  maxPage: number;
}

/**
 * 一页取多少首
 *
 * 专辑通常十几首、最多几十首，50 首一页对五个平台都够，免得多翻一次。
 * 酷狗 / QQ 的专辑接口本身也按这个粒度分页。
 */
export const ALBUM_PAGE_LIMIT: number = 50;

/** 这个平台能不能打开专辑页（与内置搜索支持的平台保持一致） */
export function isAlbumSupported(source: string): boolean {
  return source === 'kw' || source === 'kg' || source === 'mg' || source === 'tx' || source === 'wy';
}

/**
 * 一张专辑里的歌
 *
 * @param source  这首歌的来源平台（专辑 id 只在该平台有效）
 * @param albumId 平台专辑 id（QQ 是专辑 mid）
 * @param page    第几页（从 1 开始）
 * @param cover   封面兜底（酷我专辑歌曲接口不带封面，用播放页带过来的那张）
 * @param limit   一页多少首
 */
export async function getAlbumSongs(source: string, albumId: string, page: number,
  cover: string = '', limit: number = ALBUM_PAGE_LIMIT): Promise<LxAlbumSongs> {
  const id: string = albumId.trim();
  if (id.length === 0) {
    throw new Error('这一条没有专辑 id（本地文件 / 云端音乐 / 旧数据都可能没有），认不出是哪张专辑');
  }
  if (!isAlbumSupported(source)) {
    throw new Error(`暂不支持这个平台的专辑页：${platformName(source)}`);
  }
  const safePage: number = page > 0 ? page : 1;
  const safeLimit: number = limit > 0 ? limit : ALBUM_PAGE_LIMIT;
  if (source === 'kw') {
    return await kwAlbumSongs(id, safePage, safeLimit, cover);
  }
  if (source === 'kg') {
    return await kgAlbumSongs(id, safePage, safeLimit);
  }
  if (source === 'mg') {
    return await mgAlbumSongs(id, safePage, safeLimit);
  }
  if (source === 'tx') {
    return await txAlbumSongs(id, safePage, safeLimit);
  }
  return await wyAlbumSongs(id, safePage, safeLimit);
}

/** 由总数与页大小算出总页数；总数没给（0）就认为只有这一页 */
function albumMaxPageOf(total: number, limit: number, page: number): number {
  if (total <= 0) {
    return page;
  }
  const pages: number = Math.ceil(total / limit);
  return pages > 0 ? pages : 1;
}

/**
 * 酷我专辑
 *
 * 用酷我自己的老索引 `search.kuwo.cn/r.s?stype=album`：一条请求同时给歌与总数，
 * 不需要 www api 那套 csrf token（专辑页是个「点开看一眼」的轻量页面，不值得为它
 * 先握手一次）。返回的 `abslist` 字段名与搜歌那条不一样（大写、MUSICRID 带前缀），
 * 所以先按 `kwFilterSongs` 认得的形状铺一遍再交给它 —— 音质解析、歌手拼接都只有那一份实现。
 */
async function kwAlbumSongs(albumId: string, page: number, limit: number,
  cover: string): Promise<LxAlbumSongs> {
  const url: string = 'http://search.kuwo.cn/r.s?stype=album' +
    `&albumid=${encodeURIComponent(albumId)}&pn=${page - 1}&rn=${limit}` +
    '&encoding=utf8&rformat=json&mobi=1&vipver=MUSIC_9.0.5.0_W1&newver=1';
  const body: Record<string, Object> = await fetchRecord(url, undefined, '酷我专辑');
  const rows: Record<string, Object>[] = [];
  for (const raw of asObjectArray(body['abslist'])) {
    const item: Record<string, Object> = asRecord(raw);
    // MUSICRID 是 'MUSIC_228908' 这种形式，与搜歌时 songmid 的口径一致（只留数字）
    const rid: string = asString(item['MUSICRID']).split('MUSIC_').join('');
    if (rid.length === 0) {
      continue;
    }
    const name: string = asString(item['NAME']).length > 0
      ? asString(item['NAME']) : asString(item['SONGNAME']);
    rows.push({
      'id': rid,
      'name': name,
      'artist': asString(item['ARTIST']).split('&').join('、'),
      'album': asString(item['ALBUM']),
      'albumid': asString(item['ALBUMID']),
      'duration': item['DURATION'],
      // 这条接口不带封面：用播放页那张专辑封面兜底（同一张专辑，图本来就一样）
      'pic': cover,
      'MINFO': asString(item['MINFO']),
      'n_minfo': asString(item['N_MINFO']),
    });
  }
  const songs: LxMusicInfo[] = kwFilterSongs(rows);
  const total: number = asNumber(body['TOTAL']);
  return {
    list: songs,
    total: total > songs.length ? total : songs.length,
    page: page,
    maxPage: albumMaxPageOf(total, limit, page),
  };
}

/**
 * 酷狗专辑
 *
 * 两步：`/api/v3/album/song` 只回 hash 列表（不带歌名 / 歌手），再走与歌单详情同一个
 * `kgSongsByHash` 换回完整歌曲信息 —— 那条路已经处理了 gateway 的签名与字段口径。
 */
async function kgAlbumSongs(albumId: string, page: number, limit: number): Promise<LxAlbumSongs> {
  const url: string = 'http://mobilecdn.kugou.com/api/v3/album/song' +
    `?albumid=${encodeURIComponent(albumId)}&page=${page}&pagesize=${limit}&version=9108`;
  const body: Record<string, Object> = await fetchRecord(url, undefined, '酷狗专辑');
  if (asNumber(body['status']) !== 1) {
    throw new Error(`酷狗专辑接口返回异常（albumid=${albumId}）`);
  }
  const data: Record<string, Object> = asRecord(body['data']);
  const songs: LxMusicInfo[] = await kgSongsByHash(asObjectArray(data['info']));
  const total: number = asNumber(data['total']);
  return {
    list: songs,
    total: total > songs.length ? total : songs.length,
    page: page,
    maxPage: albumMaxPageOf(total, limit, page),
  };
}

/**
 * 咪咕专辑
 *
 * `queryAlbumSong` 回的 songList 是「榜单那套旧结构」：歌手是一个字符串、音质在
 * `newRateFormats` 里。所以先补一个 `artists` 数组再交给 `mgFilterSongs`
 * （歌手拼接、音质映射、封面补宿主都复用它）。
 */
async function mgAlbumSongs(albumId: string, page: number, limit: number): Promise<LxAlbumSongs> {
  const url: string = 'https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/queryAlbumSong' +
    `?albumId=${encodeURIComponent(albumId)}&pageNo=${page}&pageSize=${limit}`;
  const body: Record<string, Object> =
    await fetchRecord(url, { headers: MG_HEADERS }, '咪咕专辑');
  if (asString(body['code']) !== MG_SUCCESS) {
    throw new Error(`咪咕专辑接口返回异常（albumId=${albumId}）`);
  }
  const data: Record<string, Object> = asRecord(body['data']);
  const rows: Record<string, Object>[] = [];
  for (const raw of asObjectArray(data['songList'])) {
    const item: Record<string, Object> = asRecord(raw);
    // 旧结构里歌手是一个字符串（「周杰伦、方文山」也在里面），mgFilterSongs 要的是 artists 数组
    const artists: Record<string, Object>[] = [];
    artists.push({ 'name': asString(item['singer']) });
    rows.push({
      'songId': item['songId'],
      'songName': item['songName'],
      'album': item['album'],
      'albumId': item['albumId'],
      'copyrightId': item['copyrightId'],
      'length': item['length'],
      'newRateFormats': item['newRateFormats'],
      'albumImgs': item['albumImgs'],
      'artists': artists,
    });
  }
  const songs: LxMusicInfo[] = mgFilterSongs(rows);
  const total: number = asNumber(data['totalCount']);
  return {
    list: songs,
    total: total > songs.length ? total : songs.length,
    page: page,
    maxPage: albumMaxPageOf(total, limit, page),
  };
}

/**
 * QQ 音乐专辑
 *
 * 专辑 id 就是专辑 mid（musicInfo 里的 albumId 存的就是它）。走 musicu 的
 * `GetAlbumSongList`：songList 每项外面包了一层 `songInfo`，剥出来之后与歌单里的条目
 * 是同一个形状，直接交给 `txFilterSongs`（音质、歌手、专辑 mid 都在那一份里处理）。
 */
async function txAlbumSongs(albumMid: string, page: number, limit: number): Promise<LxAlbumSongs> {
  const param: Record<string, Object> = {
    'albumMid': albumMid,
    'begin': (page - 1) * limit,
    'num': limit,
    'order': 2,
  };
  const albumModule: Record<string, Object> = {
    'module': 'music.musichallAlbum.AlbumSongList',
    'method': 'GetAlbumSongList',
    'param': param,
  };
  const payload: Record<string, Object> = { 'req_0': albumModule };
  const headers: Record<string, string> = {
    'Origin': 'https://y.qq.com',
    'Referer': `https://y.qq.com/n/ryqq/albumDetail/${albumMid}`,
  };
  const body: Record<string, Object> = await fetchRecord(TX_MUSICU_BARE,
    { method: 'post', headers: headers, body: payload }, 'QQ 专辑');
  const req: Record<string, Object> = asRecord(body['req_0']);
  const code: number = asNumber(req['code']);
  if (code !== 0) {
    throw new Error(`QQ 专辑接口返回 code ${code}（albumMid=${albumMid}）`);
  }
  const data: Record<string, Object> = asRecord(req['data']);
  const infos: Object[] = [];
  for (const raw of asObjectArray(data['songList'])) {
    const info: Record<string, Object> = asRecord(asRecord(raw)['songInfo']);
    if (Object.keys(info).length > 0) {
      infos.push(info);
    }
  }
  const songs: LxMusicInfo[] = txFilterSongs(infos);
  const total: number = asNumber(data['totalNum']);
  return {
    list: songs,
    total: total > songs.length ? total : songs.length,
    page: page,
    maxPage: albumMaxPageOf(total, limit, page),
  };
}

/**
 * 网易云专辑
 *
 * 用明文 `/api/v1/album/<id>`（新版 schema，带 `al` / `ar` / `dt`），一次就回全专辑的歌。
 * 这条接口不带 privileges，所以按每首歌自己的 `h` / `sq` / `hr` 反推一份
 * （`wyPrivilegeOf`，与补歌那条路同一套），否则列表上看不出有 320k / 无损。
 */
async function wyAlbumSongs(albumId: string, page: number, limit: number): Promise<LxAlbumSongs> {
  const url: string = `https://music.163.com/api/v1/album/${encodeURIComponent(albumId)}`;
  const body: Record<string, Object> = await fetchRecord(url, { headers: wyHeaders() }, '网易专辑');
  const rawSongs: Object[] = asObjectArray(body['songs']);
  if (rawSongs.length === 0) {
    throw new Error(`网易专辑里没有歌（albumId=${albumId}，可能已下架或只有部分版权）`);
  }
  const normalized: Object[] = [];
  const privileges: Object[] = [];
  for (const raw of rawSongs) {
    const song: Record<string, Object> = wyNormalizeSong(raw);
    normalized.push(song);
    privileges.push(wyPrivilegeOf(song));
  }
  const songs: LxMusicInfo[] = wyFilterSongs(normalized, privileges);
  // 一次回全，没有下一页（total 只用于显示「共 N 首」）
  return { list: songs, total: songs.length, page: 1, maxPage: 1 };
}
