import { LxMusicInfo, decodeName } from './MusicSearch';
import { LxRequestOptions, LxResponse, lxRequest } from '../source/LxHttp';
import { asNumber, asObjectArray, asRecord, asString, httpGetJson, httpGetText, httpPostForm,
  httpPostJson } from './PlatformHttp';
import { bytesToUtf8, fromBase64, utf8Bytes } from './PlatformCrypto';
import { inflateZlib } from './Inflate';

/**
 * 内置平台歌词
 *
 * 为什么不能靠自定义源：洛雪的源协议里，平台源的 action 白名单只有 `musicUrl`
 * （见 lx_preload.js 的 supportActions / 官方 user-api-preload.js），
 * 也就是说「给 musicInfo 拿歌词」这件事本来就不属于源规则。洛雪自己是用内置的
 * 平台 SDK 取词的（`musicSdk[source].getLyric`），所以这里把 kw / kg / tx / mg / wy
 * 五个平台的内置歌词移植过来，与源无关、开箱即有词。
 *
 * 五个平台的接口都用真实请求验证过：
 *   - 酷我：mlyric 返回 zlib 流，解压后是 base64，再 XOR 'yeelion'（照抄 kw/decodeLyric.js）
 *   - 酷狗：lyrics.kugou.com 搜索 + download(fmt=lrc)，content 是 base64 的明文 LRC
 *   - QQ ：fcg_query_lyric_new.fcg?nobase64=1 直接返回明文 LRC（HTML 实体需解码）
 *   - 咪咕：resourceinfo 拿 lrcUrl，再取明文 LRC
 *   - 网易：/api/song/lyric 公开 GET，明文 LRC 在 lrc.lyric，翻译在 tlyric.lyric
 */

/** 平台歌词结果：两段 LRC 文本，交给 parseLyric 解析 */
export interface PlatformLyric {
  lyric: string;
  tlyric: string;
}

const EMPTY_LYRIC: PlatformLyric = { lyric: '', tlyric: '' };

const KG_HEADERS: Record<string, string> = {
  'KG-RC': '1',
  'KG-THash': 'expand_search_manager.cpp:852736169:451',
  'User-Agent': 'KuGou2012-9020-ExpandSearchManager',
};
const TX_HEADERS: Record<string, string> = {
  'Referer': 'https://y.qq.com/portal/player.html',
  'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
};

/** QQ 搜索候选（用于同平台找 TV / Instrumental 等同曲异版歌词） */
export interface QqSongCandidate {
  songmid: string;
  name: string;
  singer: string;
  /** 秒 */
  interval: number;
}

/**
 * QQ 网页搜索：只用来找同一首歌的其他版本
 *
 * 主搜索（musicu）有时对同曲异版返回不全；这个公开 GET 接口稳定，
 * 能拿到 `99.9 (Instrumental)` 这类条目，用时长 + 歌手核对后借它的歌词 / 译文。
 */
export async function searchQqCandidates(keyword: string): Promise<QqSongCandidate[]> {
  if (keyword.length === 0) {
    return [];
  }
  const url: string =
    `https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp?p=1&n=30&w=${encodeURIComponent(keyword)}&format=json`;
  const body: Record<string, Object> = await httpGetJson(url, TX_HEADERS);
  const list: Object[] = asObjectArray(asRecord(asRecord(body['data'])['song'])['list']);
  const out: QqSongCandidate[] = [];
  for (const raw of list) {
    const song: Record<string, Object> = asRecord(raw);
    const songmid: string = asString(song['songmid']);
    const name: string = asString(song['songname']);
    const singers: string[] = [];
    for (const artist of asObjectArray(song['singer'])) {
      const artistName: string = asString(asRecord(artist)['name']);
      if (artistName.length > 0) {
        singers.push(artistName);
      }
    }
    const interval: number = asNumber(song['interval']);
    if (songmid.length > 0 && name.length > 0 && singers.length > 0 && interval > 0) {
      out.push({ songmid: songmid, name: name, singer: singers.join('/'), interval: interval });
    }
  }
  return out;
}

/**
 * QQ「精简版客户端」匿名身份
 *
 * 补译文必须用这一组：普通网页身份（ct=24/cv=0）或带登录的安卓身份都会让
 * `GetPlayLyricInfo` 的 `trans` 返回空；精简版客户端（ct=11/cv=1003006）匿名
 * 就能拿到 TME 官方译文，且不需要登录。参数照 Listen1 / qq-music-api 的
 * `playLyricTranslation` 实现。
 */
interface TxLiteComm {
  ct: number;
  cv: string;
  v: string;
  tmeAppID: string;
  nettype: string;
  udid: string;
  uid: string;
}

interface TxPlayLyricParam {
  songMID: string;
  songName: string;
  singerName: string;
  albumName: string;
  interval: number;
  crypt: number;
  ct: number;
  cv: number;
  lrc_t: number;
  qrc: number;
  qrc_t: number;
  roma: number;
  roma_t: number;
  trans: number;
  trans_t: number;
  type: number;
}

interface TxPlayLyricReq {
  module: string;
  method: string;
  param: TxPlayLyricParam;
}

interface TxPlayLyricBody {
  comm: TxLiteComm;
  req_0: TxPlayLyricReq;
}
const MG_HEADERS: Record<string, string> = {
  'Referer': 'https://app.c.nf.migu.cn/',
  'User-Agent': 'Mozilla/5.0 (Linux; Android 5.1.1; Nexus 6 Build/LYZ28E) AppleWebKit/537.36 ' +
    '(KHTML, like Gecko) Chrome/59.0.3071.115 Mobile Safari/537.36',
  'channel': '0146921',
};
/** 酷我歌词的逐字时间标签，如 `<1022,-1022>`，展示前要剥掉 */
const KW_WORD_TAG: RegExp = /<(-?\d+),(-?\d+)(?:,-?\d+)?>/g;
const KW_XOR_KEY: string = 'yeelion';

// ------------------------------------------------------------------ 小工具

function toBytes(values: number[]): Uint8Array {
  const out = new Uint8Array(values.length);
  for (let i = 0; i < values.length; i++) {
    out[i] = values[i] & 0xFF;
  }
  return out;
}

/** 'mm:ss' -> 秒（酷狗歌词搜索要传时长） */
function durationSeconds(interval: string): number {
  const parts: string[] = interval.split(':');
  if (parts.length !== 2) {
    return 0;
  }
  const minutes: number = parseInt(parts[0], 10);
  const seconds: number = parseInt(parts[1], 10);
  return isNaN(minutes) || isNaN(seconds) ? 0 : minutes * 60 + seconds;
}

// ------------------------------------------------------------------ HTTP

/** 二进制 GET（酷我歌词的 zlib 流走这条；JSON / 文本请求见 PlatformHttp.ets） */
function httpGetBinary(url: string): Promise<number[]> {
  return new Promise<number[]>((resolve, reject) => {
    const options: LxRequestOptions = { method: 'get', timeout: 15000, binary: true };
    lxRequest(url, options, (resp: LxResponse) => {
      const body = resp.body;
      resolve(Array.isArray(body) ? body as number[] : []);
    }, (message: string) => {
      reject(new Error(`请求失败：${message}`));
    });
  });
}

// ------------------------------------------------------------------ LRC 文本处理

interface RawLrcLine {
  /** 原样的时间标签，如 00:06.650 */
  time: string;
  text: string;
}

function toLrcText(lines: RawLrcLine[]): string {
  const parts: string[] = [];
  for (const line of lines) {
    parts.push(`[${line.time}]${line.text}`);
  }
  return parts.join('\n');
}

/** 解析 `[时间]文本`；只保留时间标签是数字的行（`[ti:..]`/`[kuwo:..]` 这类元信息会被跳过） */
function parseRawLrc(text: string, stripWordTags: boolean): RawLrcLine[] {
  const out: RawLrcLine[] = [];
  const rows: string[] = text.split(/\r?\n/);
  for (const row of rows) {
    const match = /^\[([\d:.]*)\](.*)$/.exec(row.trim());
    if (match === null) {
      continue;
    }
    let content: string = match[2];
    if (stripWordTags) {
      content = content.replace(KW_WORD_TAG, '');
    }
    content = content.trim();
    if (content.length === 0) {
      continue;
    }
    out.push({ time: match[1], text: content });
  }
  return out;
}

/**
 * 同一时间点出现两句时，后一句其实是翻译（酷我歌词的排法）。
 * 这一条照抄洛雪 kw/lyric.js 的 sortLrcArr：把重复时间的后一句挪成
 * 「上一句时间的翻译」，避免界面上出现两条一样的词。
 */
function splitTranslation(lines: RawLrcLine[]): PlatformLyric {
  const indexOf: Map<string, number> = new Map();
  const lrc: RawLrcLine[] = [];
  const lrcT: RawLrcLine[] = [];
  for (const line of lines) {
    if (indexOf.get(line.time) !== undefined) {
      if (lrc.length < 2) {
        continue;
      }
      const moved: RawLrcLine | undefined = lrc.pop();
      if (moved === undefined) {
        continue;
      }
      moved.time = lrc[lrc.length - 1].time;
      lrcT.push(moved);
      lrc.push(line);
      indexOf.set(line.time, lrc.length - 1);
    } else {
      lrc.push(line);
      indexOf.set(line.time, lrc.length - 1);
    }
  }
  return { lyric: toLrcText(lrc), tlyric: lrcT.length > 0 ? toLrcText(lrcT) : '' };
}

// ------------------------------------------------------------------ 酷我

/**
 * 酷我：`mlyric.kuwo.cn/mobi.s?...&lrcx=1`
 * 响应是 `TP=content\r\nlrcx=1\r\n\r\n` + zlib 流；解压出来是 base64 文本，
 * 再按 'yeelion' 循环 XOR 得到 LRC（照抄 kw/decodeLyric.js）。
 */
async function kwLyric(songmid: string): Promise<PlatformLyric> {
  if (songmid.length === 0) {
    return EMPTY_LYRIC;
  }
  const url: string =
    `http://mlyric.kuwo.cn/mobi.s?f=web&type=lyric&lrcx=1&rid=${encodeURIComponent(songmid)}&encode=utf8`;
  const bytes: number[] = await httpGetBinary(url);
  if (bytes.length < 16 || bytesToUtf8(bytes.slice(0, 10)).toLowerCase().indexOf('tp=content') !== 0) {
    return EMPTY_LYRIC;
  }
  // 头与正文之间是空行
  let bodyStart: number = -1;
  for (let i = 0; i + 3 < bytes.length; i++) {
    if (bytes[i] === 13 && bytes[i + 1] === 10 && bytes[i + 2] === 13 && bytes[i + 3] === 10) {
      bodyStart = i + 4;
      break;
    }
  }
  if (bodyStart < 0) {
    return EMPTY_LYRIC;
  }
  const inflated: number[] = inflateZlib(toBytes(bytes), bodyStart);
  const xorSource: number[] = fromBase64(bytesToUtf8(inflated));
  if (xorSource.length === 0) {
    return EMPTY_LYRIC;
  }
  const key: number[] = utf8Bytes(KW_XOR_KEY);
  const decoded: number[] = [];
  for (let i = 0; i < xorSource.length; i++) {
    decoded.push((xorSource[i] ^ key[i % key.length]) & 0xFF);
  }
  return splitTranslation(parseRawLrc(bytesToUtf8(decoded), true));
}

// ------------------------------------------------------------------ 酷狗

/**
 * 酷狗：先按「歌名 + hash + 时长」搜歌词，再按 id/accesskey 下载。
 * `fmt=lrc` 时 content 是 base64 的明文 LRC；只有 krc（加密格式）时放弃。
 */
async function kgLyric(info: LxMusicInfo): Promise<PlatformLyric> {
  const hash: string = info.hash !== undefined ? info.hash : '';
  if (hash.length === 0) {
    return EMPTY_LYRIC;
  }
  const searchUrl: string =
    `http://lyrics.kugou.com/search?ver=1&man=yes&client=pc&keyword=${encodeURIComponent(info.name)}` +
    `&hash=${hash}&timelength=${durationSeconds(info.interval)}&lrctxt=1`;
  const search: Record<string, Object> = await httpGetJson(searchUrl, KG_HEADERS);
  const candidates: Object[] = asObjectArray(search['candidates']);
  if (candidates.length === 0) {
    return EMPTY_LYRIC;
  }
  const first: Record<string, Object> = asRecord(candidates[0]);
  const id: string = asString(first['id']);
  const accessKey: string = asString(first['accesskey']);
  if (id.length === 0 || accessKey.length === 0) {
    return EMPTY_LYRIC;
  }
  const downloadUrl: string =
    `http://lyrics.kugou.com/download?ver=1&client=pc&id=${id}&accesskey=${accessKey}&fmt=lrc&charset=utf8`;
  const download: Record<string, Object> = await httpGetJson(downloadUrl, KG_HEADERS);
  if (asString(download['fmt']) !== 'lrc') {
    return EMPTY_LYRIC;
  }
  const content: string = asString(download['content']);
  if (content.length === 0) {
    return EMPTY_LYRIC;
  }
  return { lyric: bytesToUtf8(fromBase64(content)), tlyric: '' };
}

// ------------------------------------------------------------------ QQ 音乐

/**
 * QQ：老的 fcg 歌词接口，`nobase64=1` 直接给明文 LRC（UTF-8）。
 * 这条只负责原文；TME 译文由 `fetchTxTranslation` 单独按需取。
 */
async function txLyric(songmid: string): Promise<PlatformLyric> {
  if (songmid.length === 0) {
    return EMPTY_LYRIC;
  }
  const url: string =
    'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=' + encodeURIComponent(songmid) +
    '&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&platform=yqq&nobase64=1';
  const body: Record<string, Object> = await httpGetJson(url, TX_HEADERS);
  return {
    lyric: decodeName(asString(body['lyric'])),
    tlyric: decodeName(asString(body['trans'])),
  };
}

/** 按 QQ songmid 取原文（同平台找同曲异版歌词时用；不带上译文请求，保持快速） */
export async function fetchQqLyricById(songmid: string): Promise<PlatformLyric> {
  return await txLyric(songmid);
}

/**
 * 按需取 QQ 的 TME 官方译文（播放页点「译」/ 自动补译文时才调用）
 *
 * 不放在 `txLyric` 的常规取词链路里：musicu 那一步网络慢时会拖住原文歌词的显示。
 * 原文先快速出来，用户真的需要译文时再走这里。
 */
export async function fetchTxTranslation(songmid: string): Promise<string> {
  if (songmid.length === 0) {
    return '';
  }
  return await txTranslationFromMusicu(songmid);
}

/** 解析 TME 译文：上游给的是 base64 LRC，必须能解出 `[mm:ss` 才算数 */
function decodeTmeTranslation(text: string): string {
  if (text.length === 0) {
    return '';
  }
  try {
    const decoded: string = bytesToUtf8(fromBase64(text));
    return /\[\d{1,3}:\d{2}/.test(decoded) ? decoded : '';
  } catch (e) {
    return '';
  }
}

/**
 * QQ「精简版客户端」的 `GetPlayLyricInfo`，取 TME 官方译文
 *
 * 关键不是登录，而是**客户端身份**：普通网页身份（ct=24/cv=0）或安卓身份都拿不到
 * `trans`，精简版（ct=11/cv=1003006 + tmeLoginType=-1 + okhttp UA）匿名就能拿到。
 * 参数照 qq-music-api 的 playLyricTranslation：`crypt:0` + `trans:1` + ct=19/cv=2111。
 * 返回 base64 的 LRC；没有 / 解不出都返回空串。
 */
async function txTranslationFromMusicu(songmid: string): Promise<string> {
  try {
    const comm: TxLiteComm = {
      ct: 11,
      cv: '1003006',
      v: '1003006',
      tmeAppID: 'qqmusiclight',
      nettype: 'NETWORK_WIFI',
      udid: '0',
      uid: '0',
    };
    const param: TxPlayLyricParam = {
      songMID: songmid,
      songName: '',
      singerName: '',
      albumName: '',
      interval: 0,
      crypt: 0,
      ct: 19,
      cv: 2111,
      lrc_t: 0,
      qrc: 0,
      qrc_t: 0,
      roma: 0,
      roma_t: 0,
      trans: 1,
      trans_t: 0,
      type: 0,
    };
    const req: TxPlayLyricReq = {
      module: 'music.musichallSong.PlayLyricInfo',
      method: 'GetPlayLyricInfo',
      param: param,
    };
    const body: TxPlayLyricBody = { comm: comm, req_0: req };
    const headers: Record<string, string> = {
      'Cookie': 'tmeLoginType=-1',
      'User-Agent': 'okhttp/3.14.9',
      'Content-Type': 'application/json',
    };
    const resp: Record<string, Object> =
      await httpPostJson('https://u.y.qq.com/cgi-bin/musicu.fcg', body, headers);
    const data: Record<string, Object> = asRecord(asRecord(resp['req_0'])['data']);
    return decodeTmeTranslation(asString(data['trans']));
  } catch (e) {
    return '';
  }
}

// ------------------------------------------------------------------ 咪咕

/**
 * 咪咕：先按 songId 查资源信息拿 lrcUrl，再取明文 LRC。
 * 新歌往往只有 mrcUrl（另一套 mrc 加密）而 `lrcUrl` 为空，这种就放弃。
 */
async function mgLyric(songmid: string): Promise<PlatformLyric> {
  if (songmid.length === 0) {
    return EMPTY_LYRIC;
  }
  const infoUrl: string = 'https://c.musicapp.migu.cn/MIGUM2.0/v1.0/content/resourceinfo.do?resourceType=2';
  const form: Record<string, string> = { 'resourceId': songmid };
  const body: Record<string, Object> = await httpPostForm(infoUrl, form, MG_HEADERS);
  const resources: Object[] = asObjectArray(body['resource']);
  if (resources.length === 0) {
    return EMPTY_LYRIC;
  }
  const first: Record<string, Object> = asRecord(resources[0]);
  const lrcUrl: string = asString(first['lrcUrl']);
  if (lrcUrl.length === 0) {
    return EMPTY_LYRIC;
  }
  const lyric: string = await httpGetText(lrcUrl, MG_HEADERS);
  let tlyric: string = '';
  const trcUrl: string = asString(first['trcUrl']);
  if (trcUrl.length > 0) {
    try {
      tlyric = await httpGetText(trcUrl, MG_HEADERS);
    } catch (e) {
      tlyric = '';
    }
  }
  return { lyric: lyric, tlyric: tlyric };
}

// ------------------------------------------------------------------ 网易

const WY_HEADERS: Record<string, string> = {
  'Referer': 'https://music.163.com/',
};

/**
 * 网易搜索结果里「借译文」需要的最小字段
 *
 * 不复用 `LxMusicInfo`：这里只要 id / 歌名 / 歌手做严格匹配，构造一整份 musicInfo
 * 反而会把音质、封面这些无关字段带进来。
 */
export interface WyTranslationCandidate {
  id: string;
  name: string;
  singer: string;
  /** 时长（毫秒）：罗马音歌名与原文歌名对不上时，用它核对是不是同一版录音 */
  durationMs: number;
}

/**
 * 用网易**老的公开搜索接口**找候选，再取它的 tlyric
 *
 * 为什么不走 `MusicSearch.searchWy`：那条路是 eapi 签名的 `/api/search/song/list/page`，
 * 实测匿名请求会返回 `code 400 搜索结果空`（2026-12 验证），拿它做「跨平台借译文」
 * 会永远搜不到。这个老 GET 接口返回稳定、字段干净，专门给译文兜底用；
 * 搜到的歌仍然要按「歌名 + 歌手」严格核对，不能直接拿第一条。
 */
export async function searchWyTranslationCandidates(keyword: string): Promise<WyTranslationCandidate[]> {
  if (keyword.length === 0) {
    return [];
  }
  const url: string =
    `https://music.163.com/api/search/get?s=${encodeURIComponent(keyword)}&type=1&limit=20&offset=0`;
  const body: Record<string, Object> = await httpGetJson(url, WY_HEADERS);
  const songs: Object[] = asObjectArray(asRecord(body['result'])['songs']);
  const out: WyTranslationCandidate[] = [];
  for (const raw of songs) {
    const song: Record<string, Object> = asRecord(raw);
    const id: string = asString(song['id']);
    const name: string = asString(song['name']);
    const durationMs: number = asNumber(song['duration']);
    const artists: string[] = [];
    for (const artist of asObjectArray(song['artists'])) {
      const artistName: string = asString(asRecord(artist)['name']);
      if (artistName.length > 0) {
        artists.push(artistName);
      }
    }
    if (id.length > 0 && name.length > 0 && artists.length > 0) {
      out.push({ id: id, name: name, singer: artists.join('/'), durationMs: durationMs });
    }
  }
  return out;
}

/** 按网易歌曲 id 取原文 + 译文（补歌词兜底用） */
export async function fetchWyLyricById(songmid: string): Promise<PlatformLyric> {
  return await wyLyric(songmid);
}

/** 按网易歌曲 id 取译文（没有就是空串；时间轴校验交给调用方） */
export async function fetchWyTranslation(songmid: string): Promise<string> {
  if (songmid.length === 0) {
    return '';
  }
  const url: string =
    `https://music.163.com/api/song/lyric?id=${encodeURIComponent(songmid)}&lv=-1&kv=-1&tv=-1`;
  const body: Record<string, Object> = await httpGetJson(url, WY_HEADERS);
  // 与 fetchPlatformLyric 的出口一致：剥掉可能存在的 BOM，否则第一行时间标签解析不到
  return stripLyricBom(asString(asRecord(body['tlyric'])['lyric']));
}

/**
 * 网易：老的 web 歌词接口，明文 LRC 在 `lrc.lyric`，翻译在 `tlyric.lyric`。
 *
 * 这条路以前被记成「走不通」：当时试的是它 eapi 那套（要签名）的端点，返回 404。
 * 换这个公开 GET 就正常了（实测 code 200，中文词、英文歌的中文翻译都有）。
 * 补它的意义不只是「多一个平台」：网易的歌本来全靠音源给词，音源一失效
 * 整库都变成「暂无歌词」，内置取词才能让歌词不受音源死活影响。
 */
async function wyLyric(songmid: string): Promise<PlatformLyric> {
  if (songmid.length === 0) {
    return EMPTY_LYRIC;
  }
  const url: string =
    `https://music.163.com/api/song/lyric?id=${encodeURIComponent(songmid)}&lv=-1&kv=-1&tv=-1`;
  const body: Record<string, Object> = await httpGetJson(url, WY_HEADERS);
  const lyric: string = asString(asRecord(body['lrc'])['lyric']);
  const tlyric: string = asString(asRecord(body['tlyric'])['lyric']);
  if (lyric.length === 0) {
    return EMPTY_LYRIC;
  }
  // 纯音乐/纯文本词没有时间轴，交给调用方判空（有翻译也一起带回去）
  return { lyric: lyric, tlyric: tlyric };
}

// ------------------------------------------------------------------ 入口

/**
 * 剥掉文本开头的 BOM（\uFEFF）
 *
 * 实测：酷狗/网易部分歌词带 UTF-8 BOM。原样存进缓存、推给系统后，系统歌词窗解析失败
 * （`MDL_Lyric, lyric error: [id:$00000000]`），桌面歌词卡片显示「无歌词，请欣赏」。
 * BOM 只可能出现在最前面，剥一个字符即可。
 */
export function stripLyricBom(text: string): string {
  return text.length > 0 && text.charCodeAt(0) === 0xFEFF ? text.substring(1) : text;
}

/** 按平台取内置歌词；任何失败都返回空，界面显示「暂无歌词」 */
export async function fetchPlatformLyric(info: LxMusicInfo): Promise<PlatformLyric> {
  const raw: PlatformLyric = await fetchPlatformLyricRaw(info);
  if (raw.lyric.length === 0 && raw.tlyric.length === 0) {
    return raw;
  }
  return { lyric: stripLyricBom(raw.lyric), tlyric: stripLyricBom(raw.tlyric) };
}

async function fetchPlatformLyricRaw(info: LxMusicInfo): Promise<PlatformLyric> {
  try {
    if (info.source === 'wy') {
      return await wyLyric(info.songmid);
    }
    if (info.source === 'kw') {
      return await kwLyric(info.songmid);
    }
    if (info.source === 'kg') {
      return await kgLyric(info);
    }
    if (info.source === 'tx') {
      return await txLyric(info.songmid);
    }
    if (info.source === 'mg') {
      return await mgLyric(info.songmid);
    }
  } catch (e) {
    return EMPTY_LYRIC;
  }
  return EMPTY_LYRIC;
}
