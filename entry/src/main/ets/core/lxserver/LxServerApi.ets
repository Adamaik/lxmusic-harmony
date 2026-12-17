/**
 * lxserver 播放模式（服务器端解析 + 服务器端转发）
 *
 * lxserver（XCQ0607/lxserver，LX Music Sync Server 增强版）在 9527 上提供了一组
 * HTTP 接口，可以把「用服务器上的自定义源解析播放地址」这件事整个放到服务端：
 *
 *   1. POST /api/user/login      { username, password }          → { token }
 *   2. POST /api/music/cache/select  { songs: [...], quality }   → 服务器已有缓存
 *   3. POST /api/music/url       { songInfo, quality }          → 服务端自定义源解析
 *   4. GET  /api/music/download  ?url=...&inline=1&token=...     → 服务器转发音频流
 *
 * 本模块只负责协议：不碰页面、不碰播放器。入口在 PlaySession.resolveWithSourceFailover：
 * 设置里开了「lxserver 播放模式」就先走这里，拿不到再走原来的本机音源逻辑。
 *
 * 返回的 url 都是「服务器上的地址」：走 /api/music/download 时手机只连 lxserver；
 * 也可以把 serverProxy 关掉，直接拿 /api/music/url 给的上游直链。
 */

import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'LxServerApi';

/** 单次请求的超时：服务端要现调自定义源（可能再串几个 HTTP），给 15 秒 */
const REQUEST_TIMEOUT_MS: number = 15000;
/** 登录 token 本地缓存 10 分钟；过期 / 401 时下次重新登录 */
const TOKEN_TTL_MS: number = 10 * 60 * 1000;

/** 一次解析的结果（与 PlaySession 的 FailoverOutcome 同形，由调用方转换） */
export interface LxServerResolveResult {
  url: string;
  quality: string;
  sourceName: string;
}

/** 送给 lxserver 的歌曲标识（缓存查询最多 8 首） */
export interface LxServerSongKey {
  source: string;
  songmid: string;
  name: string;
  singer: string;
  interval: string;
}

/** 规范化用户填的 lxserver 地址：去空白、去尾部斜杠；不是 http(s) 返回空串 */
export function normalizeLxServerBase(raw: string): string {
  let s: string = raw.trim();
  while (s.length > 0 && s.charAt(s.length - 1) === '/') {
    s = s.substring(0, s.length - 1);
  }
  if (!/^https?:\/\//i.test(s)) {
    return '';
  }
  return s;
}

/** 把 lxserver 给的相对地址拼成绝对地址，并把 token 拼到 query（文件路由认 ?token=） */
export function buildLxServerCacheFileUrl(baseUrl: string, path: string, token: string): string {
  const base: string = normalizeLxServerBase(baseUrl);
  const separator: string = path.indexOf('?') >= 0 ? '&' : '?';
  return `${base}${path}${separator}token=${encodeURIComponent(token)}`;
}

/** 服务器音频代理地址：把 /api/music/url 给的上游 url 交给 /api/music/download 转发 */
export function buildLxServerDownloadUrl(baseUrl: string, upstreamUrl: string, token: string): string {
  const base: string = normalizeLxServerBase(baseUrl);
  return `${base}/api/music/download?url=${encodeURIComponent(upstreamUrl)}&inline=1&token=${encodeURIComponent(token)}`;
}

function stringOf(record: Record<string, Object>, key: string): string {
  const value: Object | undefined = record[key];
  return typeof value === 'string' ? value as string : '';
}

/**
 * 从 musicInfoJson（洛雪旧版 musicInfo）里取一首歌给 /api/music/cache/select 用的标识。
 *
 * 服务端 `normalizeSongInfo` 认 `songmid / songId / id`，优先订单的 songmid；
 * 都没有时退到条目 id（形如 kw_12345，剥掉 source_ 前缀）。名字/歌手/时长也一起带上：
 * 缓存查询在 id 对不上时还会按「歌名+歌手+时长」做一次同录音匹配。
 */
export function buildLxServerSongKey(musicInfoJson: string, source: string, name: string,
  singer: string, interval: string, fallbackId: string = ''): LxServerSongKey | null {
  let parsed: Record<string, Object> | null = null;
  try {
    parsed = JSON.parse(musicInfoJson) as Record<string, Object>;
  } catch (e) {
    return null;
  }
  if (parsed === null || parsed === undefined) {
    return null;
  }
  let songmid: string = stringOf(parsed, 'songmid');
  if (songmid.length === 0) {
    songmid = stringOf(parsed, 'songId');
  }
  if (songmid.length === 0) {
    songmid = stringOf(parsed, 'id');
  }
  if (songmid.length === 0) {
    const prefix: string = source.length > 0 ? `${source}_` : '';
    songmid = prefix.length > 0 && fallbackId.startsWith(prefix)
      ? fallbackId.substring(prefix.length) : fallbackId;
  }
  if (songmid.length === 0) {
    return null;
  }
  let songName: string = stringOf(parsed, 'name');
  if (songName.length === 0) {
    songName = name;
  }
  let singerName: string = stringOf(parsed, 'singer');
  if (singerName.length === 0) {
    singerName = singer;
  }
  let songInterval: string = stringOf(parsed, 'interval');
  if (songInterval.length === 0) {
    songInterval = interval;
  }
  return { source: source, songmid: songmid, name: songName, singer: singerName, interval: songInterval };
}

/**
 * 把 songInfo 里的 source 补齐。
 *
 * /api/music/url 的 `normalizeSongInfo` 要求 `songInfo.source` 存在。musicInfoJson 里
 * 通常是有的，但旧数据 / 本地导入的一些条目没有，这时用 SongItem.source 补上。
 * 返回 null 表示这段 musicInfoJson 不是可解析的对象——调用方应退回原来的本机音源。
 */
export function buildLxServerSongInfo(musicInfoJson: string, source: string,
  name: string, singer: string, interval: string): Record<string, Object> | null {
  let parsed: Record<string, Object> | null = null;
  try {
    parsed = JSON.parse(musicInfoJson) as Record<string, Object>;
  } catch (e) {
    return null;
  }
  if (parsed === null || parsed === undefined) {
    return null;
  }
  if (stringOf(parsed, 'source').length === 0) {
    parsed['source'] = source;
  }
  if (stringOf(parsed, 'name').length === 0) {
    parsed['name'] = name;
  }
  if (stringOf(parsed, 'singer').length === 0) {
    parsed['singer'] = singer;
  }
  if (stringOf(parsed, 'interval').length === 0) {
    parsed['interval'] = interval;
  }
  return parsed;
}

/** 登录请求体（POST /api/user/login） */
interface LxServerLoginBody {
  username: string;
  password: string;
}

/** /api/music/cache/select 的歌曲项 */
interface LxServerSelectSong {
  source: string;
  songmid: string;
  name: string;
  singer: string;
  interval: string;
}

/** /api/music/cache/select 的请求体 */
interface LxServerSelectBody {
  songs: LxServerSelectSong[];
  quality: string;
  exactQuality: boolean;
  allowCrossSource: boolean;
}

/** /api/music/url 的请求体 */
interface LxServerUrlBody {
  songInfo: Record<string, Object>;
  quality: string;
}

export class LxServerApi {
  private static instance: LxServerApi | null = null;

  static getInstance(): LxServerApi {
    if (LxServerApi.instance === null) {
      LxServerApi.instance = new LxServerApi();
    }
    return LxServerApi.instance;
  }

  private token: string = '';
  private tokenKey: string = '';
  private tokenAt: number = 0;

  private async postJson(url: string, body: string, headers: Record<string, string>): Promise<Record<string, Object>> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: headers,
        extraData: body,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS,
      };
      const response: http.HttpResponse = await request.request(url, options);
      const text: string = typeof response.result === 'string' ? response.result as string : '';
      if (response.responseCode < 200 || response.responseCode >= 300) {
        throw new Error(`lxserver HTTP ${response.responseCode}: ${text.substring(0, 200)}`);
      }
      try {
        return JSON.parse(text) as Record<string, Object>;
      } catch (e) {
        throw new Error(`lxserver 返回的不是 JSON：${text.substring(0, 120)}`);
      }
    } finally {
      request.destroy();
    }
  }

  /** 用 lxserver 的用户名 + 密码登录，返回 x-user-token */
  async login(baseUrl: string, username: string, password: string): Promise<string> {
    const base: string = normalizeLxServerBase(baseUrl);
    if (base.length === 0) {
      throw new Error('lxserver 地址无效（需以 http:// 或 https:// 开头）');
    }
    const loginBody: LxServerLoginBody = { username: username, password: password };
    const body: string = JSON.stringify(loginBody);
    const data: Record<string, Object> = await this.postJson(base + '/api/user/login', body,
      { 'Content-Type': 'application/json' });
    const token: string = typeof data['token'] === 'string' ? data['token'] as string : '';
    if (data['success'] !== true || token.length === 0) {
      throw new Error('lxserver 登录失败：用户名或密码不对');
    }
    return token;
  }

  private async getToken(base: string, username: string, password: string): Promise<string> {
    const key: string = `${base}\n${username}\n${password}`;
    if (this.token.length > 0 && this.tokenKey === key && Date.now() - this.tokenAt < TOKEN_TTL_MS) {
      return this.token;
    }
    const token: string = await this.login(base, username, password);
    this.token = token;
    this.tokenKey = key;
    this.tokenAt = Date.now();
    return token;
  }

  private authHeaders(username: string, token: string): Record<string, string> {
    return {
      'Content-Type': 'application/json',
      'x-user-name': username,
      'x-user-token': token,
    };
  }

  /**
   * 按「先服务器缓存，后服务器源解析」的顺序解析播放地址。
   *
   * 返回 null = 这个条目没有可用的 songInfo（调用方退回本机音源）。
   * 抛错 = 服务器请求 / 业务失败（调用方同样可以退回本机音源）。
   */
  async resolve(baseUrl: string, username: string, password: string, proxy: boolean,
    musicInfoJson: string, source: string, quality: string,
    name: string, singer: string, interval: string, fallbackId: string = ''): Promise<LxServerResolveResult | null> {
    const base: string = normalizeLxServerBase(baseUrl);
    if (base.length === 0) {
      throw new Error('lxserver 地址无效（需以 http:// 或 https:// 开头）');
    }
    const songInfo: Record<string, Object> | null = buildLxServerSongInfo(musicInfoJson, source, name, singer, interval);
    if (songInfo === null) {
      return null;
    }
    const token: string = await this.getToken(base, username, password);

    // 1) 服务器已有缓存（music 下载 + cache 播放缓存）——命中就不去调自定义源
    try {
      const key: LxServerSongKey | null = buildLxServerSongKey(musicInfoJson, source, name, singer, interval, fallbackId);
      if (key !== null) {
        const selectSong: LxServerSelectSong = {
          source: key.source, songmid: key.songmid, name: key.name, singer: key.singer, interval: key.interval,
        };
        const selectPayload: LxServerSelectBody = {
          songs: [selectSong], quality: quality, exactQuality: false, allowCrossSource: true,
        };
        const selectBody: string = JSON.stringify(selectPayload);
        const sel: Record<string, Object> = await this.postJson(base + '/api/music/cache/select', selectBody,
          this.authHeaders(username, token));
        if (sel['exists'] === true) {
          const rel: string = typeof sel['url'] === 'string' ? sel['url'] as string : '';
          if (rel.length > 0) {
            const hitQuality: string = typeof sel['quality'] === 'string' ? sel['quality'] as string : quality;
            return {
              url: buildLxServerCacheFileUrl(base, rel, token),
              quality: hitQuality,
              sourceName: 'lxserver 缓存',
            };
          }
        }
      }
    } catch (e) {
      // 缓存查询失败不影响后面的正常解析：记一笔继续
      hilog.warn(DOMAIN, TAG, 'cache/select failed: %{public}s', (e as Error).message);
    }

    // 2) 服务端自定义源解析
    const urlPayload: LxServerUrlBody = { songInfo: songInfo, quality: quality };
    const urlBody: string = JSON.stringify(urlPayload);
    const data: Record<string, Object> = await this.postJson(base + '/api/music/url', urlBody,
      this.authHeaders(username, token));
    if (data['error'] !== undefined) {
      throw new Error('lxserver 解析失败：' + String(data['error']));
    }
    const upstream: string = typeof data['url'] === 'string' ? data['url'] as string : '';
    if (upstream.length === 0) {
      throw new Error('lxserver 没有返回播放地址');
    }
    const sourceName: string = typeof data['sourceName'] === 'string' ? data['sourceName'] as string : 'lxserver';
    return {
      url: proxy ? buildLxServerDownloadUrl(base, upstream, token) : upstream,
      quality: quality,
      sourceName: sourceName,
    };
  }

  /** 设置页「测试连接」：登录成功就行；顺手看看服务器上有没有可用的自定义源 */
  async probe(baseUrl: string, username: string, password: string): Promise<string> {
    const token: string = await this.login(baseUrl, username, password);
    try {
      const request: http.HttpRequest = http.createHttp();
      try {
        const response: http.HttpResponse = await request.request(
          normalizeLxServerBase(baseUrl) + '/api/custom-source/list?username=' + encodeURIComponent(username),
          {
            method: http.RequestMethod.GET,
            header: { 'x-user-name': username, 'x-user-token': token },
            expectDataType: http.HttpDataType.STRING,
            connectTimeout: REQUEST_TIMEOUT_MS,
            readTimeout: REQUEST_TIMEOUT_MS,
          } as http.HttpRequestOptions);
        if (response.responseCode >= 200 && response.responseCode < 300) {
          try {
            const list: Object = JSON.parse(typeof response.result === 'string' ? response.result as string : '[]') as Object;
            if (Array.isArray(list)) {
              return `连接成功：lxserver 上有 ${(list as Object[]).length} 个自定义源`;
            }
          } catch (e) {
            // ignore the count, login succeeded
          }
        }
      } finally {
        request.destroy();
      }
    } catch (e) {
      // probe 的主结果是登录成功，列源自查失败不用报
    }
    return '连接成功：lxserver 登录正常';
  }
}

export const lxServerApi: LxServerApi = LxServerApi.getInstance();
