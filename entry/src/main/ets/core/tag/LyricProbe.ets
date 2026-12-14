/**
 * 歌词探测：纯音乐 / 语种 / 片段
 *
 * 依据（实测）：
 *   纯音乐在 QQ 的歌词里是一句占位词 —— `[00:00:00]此歌曲为没有填词的纯音乐，请您欣赏`；
 *   有人声的歌是真正的 LRC（带 [ti:] [ar:] 与逐句时间轴）。
 *
 * 判据分三态，宁可「不知道」也不乱标：
 *   - 占位词命中            → instrumental（高置信）
 *   - 正文 ≥ 12 字          → vocal（高置信）
 *   - 正文 < 12 字 / 空     → unknown（可能是新歌没传词，不当纯音乐）
 *
 * 顺带产出两个信号：
 *   - 语种：粤语用字（嘅/咗/唔/啲/佢/係/冇）比按歌名猜准得多
 *   - 片段：vocal 且正文 < 40 字（短歌词多半是片段/铃声版）
 *
 * 平台覆盖（都是免登录接口，实测可用）：
 *   tx  QQ      musicu.fcg → lyric（base64）
 *   wy  网易云   api/song/lyric → lrc.lyric（明文）
 *   kw  酷我     newh5/singles/songinfoandlrc → data.lrclist[].lineLyric
 *   kg  酷狗     krcs.kugou.com/search → lyrics.kugou.com/download（base64）
 *   mg  咪咕     接口返回的是 HTML（需要额外签名头），暂不接，保持 unknown
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { SongItem } from '../player/PlaySession';

const DOMAIN: number = 0x0001;
const TAG: string = 'LyricProbe';
/*
 * 缓存文件名带版本号：解码器修好后，旧缓存（150 条把 UTF-8 按单字节解出来的
 * 错误结果）必须作废，否则 hasProbe() 会把它们当成「已探过」永远跳过。
 * 换文件名比写迁移逻辑简单，且这些结果本来就是一次性的。
 */
const FILE_NAME: string = 'lyric_probe_v5.json';
const TIMEOUT_MS: number = 8000;

/** 三态 */
export const LYRIC_INSTRUMENTAL: string = 'instrumental';
export const LYRIC_VOCAL: string = 'vocal';
export const LYRIC_UNKNOWN: string = 'unknown';

/** 占位词：命中即认定纯音乐（QQ 的固定文案 + 常见变体） */
const PLACEHOLDER_WORDS: string[] = [
  '纯音乐', '没有填词', '请您欣赏', '此歌曲为', '暂无歌词', '无歌词',
  '纯音乐请欣赏', 'instrumental', 'no lyric'
];
/**
 * 制作名单行前缀
 *
 * 酷我/网易云的歌词前后常带一段「词：/曲：/编曲：/制作人：/吉他：…」，
 * 每首 5~15 行。这些行如果不排除，会被算进「正文字数」，
 * 于是纯音乐（只有制作名单、没有正文）会被误判成「有词」。
 *
 * 只排除「前缀 + 冒号」这种明确的署名行，正文里出现「词」字不受影响。
 */
const CREDIT_PREFIX: RegExp = /^\s*(作词|词|作曲|曲|编曲|制作人|监制|出品|发行|混音|母带|录音|录音室|和声|合声|吉他|贝斯|鼓|键盘|弦乐|钢琴|口琴|打击乐|人声|统筹|企划|策划|宣发|文案|设计|OP|SP|lyricist|composer|arranger|producer|mixing|mastering|vocals?|guitars?|bass|drums|piano|strings)\s*[:：]/i;

/** 粤语用字（出现两个以上基本可定） */
const CANTONESE_CHARS: string[] = ['嘅', '咗', '唔', '啲', '佢', '係', '冇', '咁', '嚟', '哋', '睇', '嘢'];

/** 一条探测结果 */
class ProbeRow {
  cls: string = LYRIC_UNKNOWN;
  len: number = 0;
  lang: string = '';
  /** 平台语种字段判出的语种（QQ 的 language，空串=没查过） */
  plat: string = '';
  at: number = 0;
}

interface ProbeJson {
  cls?: string;
  len?: number;
  lang?: string;
  plat?: string;
  at?: number;
}

/** 探测结果（给 TagService 用） */
export class LyricInfo {
  cls: string = LYRIC_UNKNOWN;
  len: number = 0;
  lang: string = '';
  /** 是否命中缓存 */
  cached: boolean = false;
}

export class LyricProbe {
  private static instance: LyricProbe | null = null;

  static getInstance(): LyricProbe {
    if (LyricProbe.instance === null) {
      LyricProbe.instance = new LyricProbe();
    }
    return LyricProbe.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private rows: Map<string, ProbeRow> = new Map<string, ProbeRow>();
  private dirty: boolean = false;
  private timer: number = -1;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    hilog.info(DOMAIN, TAG, '解码器=手写UTF-8（v3），缓存=%{public}s', FILE_NAME);
    this.load();
  }

  private keyOf(item: SongItem): string {
    return item.name.trim().toLowerCase() + '|' + item.singer.trim().toLowerCase();
  }

  /**
   * 探测一首歌
   *
   * 命中缓存直接返回（歌词不会变，永久缓存）；否则请求一次歌词接口。
   * 只处理 QQ 源：其它平台的歌词接口签名各不相同，先不接（返回 unknown）。
   */
  async probe(item: SongItem): Promise<LyricInfo> {
    const info: LyricInfo = new LyricInfo();
    const key: string = this.keyOf(item);
    const row: ProbeRow | undefined = this.rows.get(key);
    if (row !== undefined && row.cls !== LYRIC_UNKNOWN) {
      info.cls = row.cls;
      info.len = row.len;
      info.lang = row.lang;
      info.cached = true;
      return info;
    }
    const mid: string = this.midOf(item);
    if (mid.length === 0) {
      // 没有可用的平台 id：不猜，保持 unknown
      info.cls = row === undefined ? LYRIC_UNKNOWN : row.cls;
      return info;
    }
    const text: string = await this.fetchLrc(item.source, mid, item);
    if (text.length === 0) {
      this.bump(this.failBySource, item.source);
      return info;
    }
    this.bump(this.okBySource, item.source);
    const classified: LyricInfo = this.classify(text);
    info.cls = classified.cls;
    info.len = classified.len;
    info.lang = classified.lang;
    this.bump(this.classes, info.cls);
    if (this.samples.length < 5) {
      this.samples.push(`${item.name}[${item.source}] ${info.cls}/${info.len}字/${info.lang}`);
    }
    this.rows.set(key, { cls: info.cls, len: info.len, lang: info.lang, plat: '', at: Date.now() });
    this.dirty = true;
    this.scheduleSave();
    return info;
  }

  /**
   * 从 `平台_mid` 里取 mid
   *
   * tx / wy / kw / kg 的 id 都遵循 `${source}_${songmid}`（酷狗那边 songmid 就是 hash），
   * mg 暂不接，直接返回空。
   */
  /**
   * 平台语种（QQ 的 language 字段）
   *
   * 为什么优先用它：语种是平台自己标的，免费且准。实测「光辉岁月」「海阔天空」
   * 「富士山下」「浮夸」都是 language=1（粤语），而它们的歌词是书面粤语，
   * 一个「嘅/咗/唔」都不会出现 —— 靠歌词字符永远判不出来。
   *
   * 实测映射（2026-12-05 逐首核对）：
   *   0 国语（七里香/红豆）｜1 粤语（光辉岁月/富士山下/浮夸）
   *   2 闽南语（伤心酒店）｜3 日语（千本桜）｜4 韩语（FAKE LOVE）
   *   5 英语（Love Story/Dynamite）｜9 纯音乐（十面埋伏）｜16 其他（Despacito）
   */
  async platformLangOf(item: SongItem): Promise<string> {
    const key: string = this.keyOf(item);
    const row: ProbeRow | undefined = this.rows.get(key);
    if (row !== undefined && row.plat.length > 0) {
      return row.plat;
    }
    if (item.source !== 'tx') {
      return '';
    }
    const mid: string = this.midOf(item);
    if (mid.length === 0) {
      return '';
    }
    const payload: string = '{"comm":{"ct":24,"cv":0},"req":{"module":"music.pf_song_detail_svr",'
      + '"method":"get_song_detail","param":{"song_mid":"' + mid + '"}}}';
    const url: string = 'https://u.y.qq.com/cgi-bin/musicu.fcg?data=' + encodeURIComponent(payload);
    const body: string = await this.getText(url, 'https://y.qq.com/');
    if (body.length === 0) {
      return '';
    }
    let code: number = -1;
    try {
      const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>;
      const req: Record<string, Object> = parsed['req'] as Record<string, Object>;
      if (req === undefined) {
        return '';
      }
      const data: Record<string, Object> = req['data'] as Record<string, Object>;
      if (data === undefined) {
        return '';
      }
      const track: Record<string, Object> = data['track_info'] as Record<string, Object>;
      if (track === undefined) {
        return '';
      }
      const lang: Object | undefined = track['language'];
      code = lang === undefined || lang === null ? -1 : Number(lang);
    } catch (e) {
      return '';
    }
    const name: string = this.langNameOf(code);
    if (name.length === 0) {
      return '';
    }
    const target: ProbeRow = row === undefined ? new ProbeRow() : row;
    target.plat = name;
    target.at = Date.now();
    this.rows.set(key, target);
    this.dirty = true;
    this.scheduleSave();
    return name;
  }

  /**
   * 用平台语种直接定性，**不拉歌词**
   *
   * 省一次请求：QQ 的 language 字段已经说明「这首歌是哪种语言」，
   * 纯音乐（9）也直接标了 —— 那就不需要再花一趟歌词请求去猜「有没有词」。
   *
   * 代价：拿不到歌词字数，「片段」（短歌词）这个标签会缺失。
   * 换来的是探测请求数减半、单轮覆盖翻倍。
   */
  fromPlatform(item: SongItem, platLang: string): LyricInfo {
    const info: LyricInfo = new LyricInfo();
    const key: string = this.keyOf(item);
    const row: ProbeRow | undefined = this.rows.get(key);
    const target: ProbeRow = row === undefined ? new ProbeRow() : row;
    target.plat = platLang;
    target.lang = platLang;
    target.cls = platLang === '纯音乐' ? LYRIC_INSTRUMENTAL : LYRIC_VOCAL;
    target.at = Date.now();
    this.rows.set(key, target);
    this.dirty = true;
    this.scheduleSave();
    info.cls = target.cls;
    info.len = 0;
    info.lang = platLang;
    this.bump(this.classes, info.cls);
    if (this.samples.length < 5) {
      this.samples.push(`${item.name}[${item.source}] ${info.cls}/平台:${platLang}`);
    }
    return info;
  }

  /** language 数值 → 语种名（未知返回空串，不瞎猜） */
  private langNameOf(code: number): string {
    if (code === 0) {
      return '华语';
    }
    if (code === 1) {
      return '粤语';
    }
    if (code === 2) {
      return '闽南语';
    }
    if (code === 3) {
      return '日语';
    }
    if (code === 4) {
      return '韩语';
    }
    if (code === 5) {
      return '欧美';
    }
    if (code === 9) {
      return '纯音乐';
    }
    if (code === 16) {
      return '其他';
    }
    return '';
  }

  private midOf(item: SongItem): string {
    const source: string = item.source;
    if (source !== 'tx' && source !== 'wy' && source !== 'kw' && source !== 'kg') {
      return '';
    }
    const id: string = item.id;
    const cut: number = id.indexOf('_');
    if (cut <= 0 || cut >= id.length - 1) {
      return '';
    }
    return id.substring(cut + 1);
  }

  /** 按平台取歌词，统一返回 LRC 文本（失败返回空串） */
  private async fetchLrc(source: string, mid: string, item: SongItem): Promise<string> {
    if (source === 'tx') {
      /*
       * 注意：接口返回的是**整个 JSON**（{"code":0,...,"req":{"data":{"lyric":"base64..."}}}），
       * base64 只是里面 lyric 字段的值。早前这里直接把整个响应体丢给解码器，
       * 解码当然失败，而失败兜底又把 JSON 原文当歌词返回 —— 于是「字数 4278 / 欧美」
       * 其实是那段 JSON 的长度和它的拉丁字符。
       */
      const body: string = await this.getText(this.txUrl(mid), 'https://y.qq.com/');
      return this.parseTx(body);
    }
    if (source === 'wy') {
      const url: string = 'https://music.163.com/api/song/lyric?id=' + mid + '&lv=1&kv=1&tv=-1';
      const body: string = await this.getText(url, 'https://music.163.com/');
      return this.parseNetease(body);
    }
    if (source === 'kw') {
      const url: string = 'https://m.kuwo.cn/newh5/singles/songinfoandlrc?musicId=' + mid;
      const body: string = await this.getText(url, 'https://m.kuwo.cn/');
      return this.parseKuwo(body);
    }
    if (source === 'kg') {
      return await this.fetchKugou(mid, item);
    }
    return '';
  }

  /** QQ：从 musicu 响应里取 req.data.lyric（base64），再解码成 LRC */
  private parseTx(body: string): string {
    if (body.length === 0) {
      return '';
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>;
      const req: Record<string, Object> = parsed['req'] as Record<string, Object>;
      if (req === undefined) {
        return '';
      }
      const data: Record<string, Object> = req['data'] as Record<string, Object>;
      if (data === undefined) {
        return '';
      }
      const lyric: Object | undefined = data['lyric'];
      if (lyric === undefined || lyric === null) {
        return '';
      }
      const raw: string = String(lyric);
      return raw.length === 0 ? '' : this.decodeBase64(raw);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'QQ 歌词解析失败：%{public}s', String(e));
      return '';
    }
  }

  /** 网易云：lrc.lyric 是明文 LRC */
  private parseNetease(body: string): string {
    if (body.length === 0) {
      return '';
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>;
      const lrc: Record<string, Object> = parsed['lrc'] as Record<string, Object>;
      if (lrc === undefined) {
        return '';
      }
      const lyric: Object | undefined = lrc['lyric'];
      return lyric === undefined || lyric === null ? '' : String(lyric);
    } catch (e) {
      return '';
    }
  }

  /** 酷我：data.lrclist[] 每行 { lineLyric, time }，拼回 LRC 形式 */
  private parseKuwo(body: string): string {
    if (body.length === 0) {
      return '';
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>;
      const data: Record<string, Object> = parsed['data'] as Record<string, Object>;
      if (data === undefined) {
        return '';
      }
      const list: Object[] = data['lrclist'] as Object[];
      if (list === undefined || list === null) {
        return '';
      }
      let out: string = '';
      for (const raw of list) {
        const row: Record<string, Object> = raw as Record<string, Object>;
        const line: Object | undefined = row['lineLyric'];
        if (line !== undefined && line !== null) {
          out += String(line) + '\n';
        }
      }
      return out;
    } catch (e) {
      return '';
    }
  }

  /** 酷狗：先按 hash 搜歌词 id/accesskey，再下载（返回 base64 content） */
  private async fetchKugou(mid: string, item: SongItem): Promise<string> {
    const duration: number = this.durationSecOf(item.interval);
    const searchUrl: string = 'https://krcs.kugou.com/search?ver=1&man=yes&client=mobi'
      + '&keyword=' + encodeURIComponent(item.name + ' ' + item.singer)
      + '&duration=' + String(duration) + '&hash=' + mid;
    const searchBody: string = await this.getText(searchUrl, 'https://www.kugou.com/');
    if (searchBody.length === 0) {
      return '';
    }
    let id: string = '';
    let accesskey: string = '';
    try {
      const parsed: Record<string, Object> = JSON.parse(searchBody) as Record<string, Object>;
      const candidates: Object[] = parsed['candidates'] as Object[];
      if (candidates === undefined || candidates === null || candidates.length === 0) {
        return '';
      }
      const first: Record<string, Object> = candidates[0] as Record<string, Object>;
      id = first['id'] === undefined ? '' : String(first['id']);
      accesskey = first['accesskey'] === undefined ? '' : String(first['accesskey']);
    } catch (e) {
      return '';
    }
    if (id.length === 0 || accesskey.length === 0) {
      return '';
    }
    const downloadUrl: string = 'https://lyrics.kugou.com/download?ver=1&client=pc&id=' + id
      + '&accesskey=' + accesskey + '&fmt=lrc&charset=utf8';
    const body: string = await this.getText(downloadUrl, 'https://www.kugou.com/');
    if (body.length === 0) {
      return '';
    }
    try {
      const parsed: Record<string, Object> = JSON.parse(body) as Record<string, Object>;
      const content: Object | undefined = parsed['content'];
      if (content === undefined || content === null) {
        return '';
      }
      return this.decodeBase64(String(content));
    } catch (e) {
      return '';
    }
  }

  /** mm:ss → 秒（酷狗搜索要 duration） */
  private durationSecOf(interval: string): number {
    const parts: string[] = interval.split(':');
    if (parts.length !== 2) {
      return 0;
    }
    const m: number = Number(parts[0]);
    const s: number = Number(parts[1]);
    if (isNaN(m) || isNaN(s)) {
      return 0;
    }
    return m * 60 + s;
  }

  /** 通用 GET，返回响应体（失败返回空串） */
  private async getText(url: string, referer: string): Promise<string> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        header: {
          'User-Agent': 'Mozilla/5.0 (Linux; Android 12)',
          'Referer': referer
        },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: TIMEOUT_MS,
        readTimeout: TIMEOUT_MS
      });
      if (resp.responseCode !== 200) {
        return '';
      }
      return typeof resp.result === 'string' ? resp.result as string : '';
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '歌词请求失败：%{public}s', String(e));
      return '';
    } finally {
      request.destroy();
    }
  }

  /** QQ 歌词地址（musicu.fcg） */
  private txUrl(mid: string): string {
    const payload: string = '{"comm":{"ct":24,"cv":0},"req":{"module":"music.musichallSong.PlayLyricInfo",'
      + '"method":"GetPlayLyricInfo","param":{"songMID":"' + mid + '","songID":0}}}';
    return 'https://u.y.qq.com/cgi-bin/musicu.fcg?data=' + encodeURIComponent(payload);
  }

  /**
   * base64 → UTF-8 文本
   *
   * 为什么自己解 UTF-8、不用 util.TextDecoder：
   * 真机上 `TextDecoder.create('utf-8').decodeToString(bytes)` 返回的是**逐字节**
   * 转出来的拉丁字符串 —— 中文歌词一个字 3 字节，于是 1.3KB 的歌词变成 3900 个
   * 拉丁字符：字数爆炸、语种被判成「欧美」、连「纯音乐」占位词都匹配不到。
   * 手写解码器只依赖字节本身，不受平台 API 默认编码影响。
   */
  private decodeBase64(raw: string): string {
    try {
      const helper: util.Base64Helper = new util.Base64Helper();
      const bytes: Uint8Array = helper.decodeSync(raw);
      if (this.hexLogged < 1) {
        this.hexLogged += 1;
        // 头 8 字节 + base64 前 24 字符：足够判断编码（UTF-8 / UTF-16LE / 明文）
        let hex: string = '';
        for (let i = 0; i < Math.min(8, bytes.length); i++) {
          hex += bytes[i].toString(16).padStart(2, '0') + ' ';
        }
        hilog.info(DOMAIN, TAG, '诊断：base64 前24=%{public}s｜字节 %{public}d 个｜头8=%{public}s',
          raw.substring(0, 24), bytes.length, hex);
      }
      // UTF-16LE 检测：偶数位是 0（ASCII 文本时）或存在 BOM FF FE
      const utf16: boolean = bytes.length > 4
        && ((bytes[0] === 0xFF && bytes[1] === 0xFE) || (bytes[1] === 0x00 && bytes[3] === 0x00));
      const text: string = utf16 ? this.decodeUtf16le(bytes) : this.decodeUtf8(bytes);
      if (this.samples.length < 1) {
        hilog.info(DOMAIN, TAG, '解码样本（%{public}s，%{public}d 字）：%{public}s',
          utf16 ? 'utf-16le' : 'utf-8', text.length, text.substring(0, Math.min(36, text.length)));
      }
      return text;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'base64 解码失败：%{public}s，原文前 24=%{public}s',
        String(e), raw.substring(0, 24));
      /*
       * 兜底只认「看起来就是 LRC」的原文（以 [ 开头）。
       * 之前写成 indexOf('[') >= 0 —— 整个 JSON 里随便有个数组就算命中，
       * 于是把 JSON 当歌词返回，才有了「4278 字 / 欧美」那种结果。
       */
      const head: string = raw.trim();
      return head.startsWith('[') ? head : '';
    }
  }

  /** UTF-16LE 字节 → 字符串（歌词如果是 UTF-16 编码的兜底） */
  private decodeUtf16le(bytes: Uint8Array): string {
    let out: string = '';
    for (let i = 0; i + 1 < bytes.length; i += 2) {
      const code: number = bytes[i] | (bytes[i + 1] << 8);
      if (code === 0) {
        continue;
      }
      out += String.fromCharCode(code);
    }
    return out;
  }

  /** UTF-8 字节 → 字符串（不依赖 TextDecoder） */
  private decodeUtf8(bytes: Uint8Array): string {
    let out: string = '';
    let i: number = 0;
    const n: number = bytes.length;
    while (i < n) {
      const b: number = bytes[i];
      if (b < 0x80) {
        out += String.fromCharCode(b);
        i += 1;
      } else if (b >= 0xC0 && b < 0xE0 && i + 1 < n) {
        const cp: number = ((b & 0x1F) << 6) | (bytes[i + 1] & 0x3F);
        out += String.fromCharCode(cp);
        i += 2;
      } else if (b >= 0xE0 && b < 0xF0 && i + 2 < n) {
        // 中文（含标点）走这条
        const cp: number = ((b & 0x0F) << 12) | ((bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F);
        out += String.fromCharCode(cp);
        i += 3;
      } else if (b >= 0xF0 && i + 3 < n) {
        // 四字节（emoji 等）：拆成两个 UTF-16 码元
        const cp: number = ((b & 0x07) << 18) | ((bytes[i + 1] & 0x3F) << 12)
          | ((bytes[i + 2] & 0x3F) << 6) | (bytes[i + 3] & 0x3F);
        const v: number = cp - 0x10000;
        out += String.fromCharCode(0xD800 + (v >> 10));
        out += String.fromCharCode(0xDC00 + (v & 0x3FF));
        i += 4;
      } else {
        // 非法字节：跳过，避免死循环
        i += 1;
      }
    }
    return out;
  }

  /**
   * 分类：去元数据行 + 去时间戳后统计正文字数
   *
   * 这一步是判据的核心 —— 不能直接看歌词长度，`[ti:]`/`[ar:]` 这些也算长度。
   */
  private classify(lrc: string): LyricInfo {
    const info: LyricInfo = new LyricInfo();
    const lines: string[] = lrc.split('\n');
    let full: string = '';
    let body: string = '';
    for (const line of lines) {
      // 去掉所有 [xx:yy.zz] / [ti:..] 这类标签
      const stripped: string = line.replace(/\[[^\]]*\]/g, '').trim();
      if (stripped.length === 0) {
        continue;
      }
      full += stripped;
      // 制作名单不进正文（否则每首歌都凭空多出几十字）
      if (CREDIT_PREFIX.test(stripped)) {
        continue;
      }
      body += stripped;
    }
    info.len = body.length;
    /*
     * 占位词在**全文**里找，而不是只在正文里找：
     * QQ 那句「此歌曲为没有填词的纯音乐，请您欣赏」本身就可能被某条前缀规则误伤，
     * 放在全文上判断更稳。
     */
    const lower: string = full.toLowerCase();
    for (const word of PLACEHOLDER_WORDS) {
      if (lower.indexOf(word.toLowerCase()) >= 0) {
        info.cls = LYRIC_INSTRUMENTAL;
        info.lang = '纯音乐';
        return info;
      }
    }
    if (body.length >= 12) {
      info.cls = LYRIC_VOCAL;
      info.lang = this.langOf(body);
      return info;
    }
    // 太短：可能是「没传词」，不当纯音乐
    info.cls = LYRIC_UNKNOWN;
    return info;
  }

  /** 从歌词正文判语种（比按歌名猜准） */
  private langOf(body: string): string {
    let cantonese: number = 0;
    for (const ch of CANTONESE_CHARS) {
      if (body.indexOf(ch) >= 0) {
        cantonese += 1;
      }
    }
    if (cantonese >= 2) {
      return '粤语';
    }
    if (/[\u3040-\u30ff]/.test(body)) {
      return '日语';
    }
    if (/[\uac00-\ud7af]/.test(body)) {
      return '韩语';
    }
    const han: number = (body.match(/[\u4e00-\u9fa5]/g) || []).length;
    const latin: number = (body.match(/[a-zA-Z]/g) || []).length;
    if (han === 0 && latin > 0) {
      return '欧美';
    }
    if (latin > han * 2 && latin > 20) {
      return '欧美';
    }
    return '华语';
  }

  private load(): void {
    try {
      if (this.file.length === 0 || !fs.accessSync(this.file)) {
        return;
      }
      const text: string = fs.readTextSync(this.file) as string;
      const obj: Record<string, ProbeJson> = JSON.parse(text) as Record<string, ProbeJson>;
      for (const key of Object.keys(obj)) {
        const row: ProbeJson = obj[key];
        this.rows.set(key, {
          cls: row.cls === undefined ? LYRIC_UNKNOWN : row.cls,
          len: row.len === undefined ? 0 : row.len,
          lang: row.lang === undefined ? '' : row.lang,
          plat: row.plat === undefined ? '' : row.plat,
          at: row.at === undefined ? 0 : row.at
        });
      }
      hilog.info(DOMAIN, TAG, '载入 %{public}d 条歌词探测结果', this.rows.size);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '读取失败（当作空表）');
    }
  }

  private scheduleSave(): void {
    if (this.timer >= 0) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.saveNow();
    }, 1500);
  }

  private saveNow(): void {
    if (!this.dirty || this.file.length === 0) {
      return;
    }
    this.dirty = false;
    try {
      const obj: Record<string, ProbeJson> = {};
      this.rows.forEach((row: ProbeRow, key: string) => {
        obj[key] = { cls: row.cls, len: row.len, lang: row.lang, plat: row.plat, at: row.at };
      });
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(obj));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '写入失败');
    }
  }

  size(): number {
    return this.rows.size;
  }

  /** 这首是否已经探过并得到确定结论（有结论就永久复用，歌词不会变） */
  hasProbe(item: SongItem): boolean {
    const row: ProbeRow | undefined = this.rows.get(this.keyOf(item));
    return row !== undefined && row.cls !== LYRIC_UNKNOWN;
  }

  // ---------------------------------------------------------- 统计（排查用）

  /** 每平台成功取到歌词的次数 */
  private okBySource: Map<string, number> = new Map<string, number>();
  /** 每平台失败次数 */
  private failBySource: Map<string, number> = new Map<string, number>();
  /** 分类结果计数 */
  private classes: Map<string, number> = new Map<string, number>();
  /** 前几条样本，日志里打出来看判据是否生效 */
  private samples: string[] = [];
  /** 只打一次头字节诊断 */
  private hexLogged: number = 0;

  private bump(map: Map<string, number>, key: string): void {
    map.set(key, (map.get(key) ?? 0) + 1);
  }

  /** 一行统计，TagService 打完一轮打印 */
  probeStats(): string {
    const fmt = (map: Map<string, number>): string => {
      const parts: string[] = [];
      map.forEach((v: number, k: string) => {
        parts.push(`${k}=${v}`);
      });
      return parts.length === 0 ? '无' : parts.join('｜');
    };
    const sample: string = this.samples.length === 0 ? '' : ('｜样本 ' + this.samples.join('；'));
    return `取词 ${fmt(this.okBySource)}｜失败 ${fmt(this.failBySource)}｜分类 ${fmt(this.classes)}${sample}`;
  }

  /** 清空本轮统计 */
  resetStats(): void {
    this.okBySource.clear();
    this.failBySource.clear();
    this.classes.clear();
    this.samples = [];
  }
}
