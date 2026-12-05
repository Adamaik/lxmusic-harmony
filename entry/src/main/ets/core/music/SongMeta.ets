/**
 * 歌曲的「别名」与「关联出处」文案
 *
 * 参考截图里，一行是两行字：
 *   第一行：歌名 + 别名（「ミギヒダリ (左右右右)」）
 *   第二行：歌手 - 关联出处（「tuki. - TV动画《最后可以再拜托您一件事吗》片头曲」）
 *
 * 两种说明分开存、分开显示：
 *   - alias    别名 / 译名：网易 `tns`（「左右右右」这种中文名）→ 接在**歌名**后面
 *   - subtitle 关联出处：网易 `alia`、QQ `subtitle`（「TV动画《…》片头曲」这种）
 *              → 接在**第二行的歌手名**后面（见 ui/SongByline.ets）
 *
 * 数据从哪儿来：解析时写进 musicInfo 的可选字段（见 MusicSearch.parseTxSongs /
 * parseWySongs、MusicList 的 wyFilterSongs / txFilterSongs）。老数据没有这些字段时，
 * 从歌名末尾的括号里拆一层（「歌名 (中文名)」），拆出来的只用于显示，不改原文。
 *
 * 为什么放在 core：解析侧与显示侧都要用这几个读取函数，不能写在 views 里。
 */

import { CachedSongMeta, SongMetaStore } from './SongMetaStore';

/** 一首歌的几段文案 */
export interface SongMetaText {
  /** 歌名主体（不带括号说明） */
  title: string;
  /** 别名 / 译名（可能为空串） */
  alias: string;
  /** 出处：TV动画《…》片头曲 这一类（可能为空串） */
  subtitle: string;
  /** 第一行实际显示的文本 */
  display: string;
}

/** 一首歌从 musicInfo 里能读出来的那两段（与歌名无关，按 musicInfoJson 缓存） */
interface MusicInfoMeta {
  alias: string;
  subtitle: string;
}

/** 缓存上限：一屏十几行，256 条足够覆盖来回滚动时反复重建的那些行 */
const CACHE_LIMIT: number = 256;
const cache: Map<string, MusicInfoMeta> = new Map<string, MusicInfoMeta>();

/** 去掉空白、括号与常见标点后的比较用文本（判断「歌名里是不是已经有这段字了」） */
function looseKey(text: string): string {
  let out: string = '';
  for (let i = 0; i < text.length; i++) {
    const ch: string = text.charAt(i);
    // 全角 / 半角都算同一类：歌名里常见「絶対称賛！」，平台别名给的是「絶対称賛!」
    if (ch === ' ' || ch === '\u3000' || ch === '\t' || ch === '(' || ch === ')'
      || ch === '（' || ch === '）' || ch === '!' || ch === '！' || ch === '?' || ch === '？'
      || ch === ':' || ch === '：' || ch === ',' || ch === '，' || ch === '、'
      || ch === '·' || ch === '-' || ch === '—' || ch === '_') {
      continue;
    }
    out += ch.toLowerCase();
  }
  return out;
}

/**
 * 数组 / 字符串两种形态都读成一句
 *
 * 网易的 `tns` / `alia` 是数组，QQ 的 `subtitle` 是字符串，源脚本回来的 musicInfo 里
 * 还可能是空数组 —— 统一在这里收口，调用方不用各写一份判断。
 */
function firstText(value: Object | undefined): string {
  if (value === undefined || value === null) {
    return '';
  }
  if (typeof value === 'string') {
    return (value as string).trim();
  }
  if (Array.isArray(value)) {
    const list: Object[] = value as Object[];
    for (const one of list) {
      if (typeof one === 'string') {
        const text: string = (one as string).trim();
        if (text.length > 0) {
          return text;
        }
      }
    }
  }
  return '';
}

/**
 * 别名 / 译名
 *
 * 网易 `tns` 是译名数组（「左右右右」），最接近截图里那种括注；没有就用我们写进
 * musicInfo 的 `alias`（老版本存下的、或第三方源给的）。QQ 没有这个字段，返回空串。
 */
export function aliasOfMusicInfo(info: Record<string, Object>): string {
  const tns: string = firstText(info['tns']);
  if (tns.length > 0) {
    return tns;
  }
  return firstText(info['alias']);
}

/**
 * 出处：TV动画《…》片头曲 / 电影《…》主题曲 这一类
 *
 * 网易放在 `alia`（别名数组，多为这种影视动画说明），QQ 放在 `subtitle`。
 * 酷狗 / 酷我 / 咪咕 / 汽水没有可靠字段，返回空串。
 */
export function subtitleOfMusicInfo(info: Record<string, Object>): string {
  const alia: string = firstText(info['alia']);
  if (alia.length > 0) {
    return alia;
  }
  return firstText(info['subtitle']);
}

/** musicInfo JSON 解析成 Record；空串、半截 JSON、数组都当「没有」 */
function readMusicInfo(json: string): Record<string, Object> | null {
  if (json.length === 0) {
    return null;
  }
  try {
    const parsed: Object = JSON.parse(json) as Object;
    if (parsed !== null && typeof parsed === 'object' && !Array.isArray(parsed)) {
      return parsed as Record<string, Object>;
    }
  } catch (e) {
    // 旧版本可能写坏过存档，这里当没有就行，别让一行歌词把整页列表带崩
  }
  return null;
}

interface NameParts {
  title: string;
  alias: string;
}

/**
 * 歌名末尾的括号：「ミギヒダリ (左右右右)」→ title=ミギヒダリ、alias=左右右右
 *
 * 只认**末尾**一整段括号，且括号外还得有内容（「(Live)」这种没有主标题的不拆）。
 * 中文括号 / 英文括号都认，嵌套括号不拆（拆不干净还不如不拆）。
 */
function splitTrailingAlias(name: string): NameParts {
  const text: string = name.trim();
  const match: RegExpMatchArray | null = text.match(/^(.+?)[（(]([^（()）]{1,60})[)）]$/);
  if (match === null) {
    return { title: text, alias: '' };
  }
  const head: string = match[1].trim();
  const inner: string = match[2].trim();
  if (head.length === 0 || inner.length === 0) {
    return { title: text, alias: '' };
  }
  return { title: head, alias: inner };
}

/**
 * 读（并缓存）musicInfo 里的别名与出处
 *
 * 只按 JSON 缓存：同一首歌的这两段与它在列表里显示的歌名无关，而「歌名」和「搜索文本」
 * 都要各取一次 —— 只解析一遍 JSON 就够了。
 */
function metaOfMusicInfo(musicInfoJson: string): MusicInfoMeta {
  const hit: MusicInfoMeta | undefined = cache.get(musicInfoJson);
  if (hit !== undefined) {
    return hit;
  }
  const info: Record<string, Object> | null = readMusicInfo(musicInfoJson);
  let alias: string = info !== null ? aliasOfMusicInfo(info) : '';
  let subtitle: string = info !== null ? subtitleOfMusicInfo(info) : '';
  // musicInfo 里没有（收藏 / 自建歌单 / 重启后的队列都走洛雪的同步结构，里面没有这两项）：
  // 回本地侧表查一次 —— 那首歌第一次从平台解析出来时记下的
  if (alias.length === 0 || subtitle.length === 0) {
    const cached: CachedSongMeta | null = SongMetaStore.getInstance().lookup(musicInfoJson);
    if (cached !== null) {
      if (alias.length === 0) {
        alias = cached.alias;
      }
      if (subtitle.length === 0) {
        subtitle = cached.subtitle;
      }
    }
  }
  const meta: MusicInfoMeta = { alias: alias, subtitle: subtitle };
  if (cache.size >= CACHE_LIMIT) {
    cache.clear();
  }
  cache.set(musicInfoJson, meta);
  return meta;
}

/** 取一首歌的几段文案 */
export function songMetaOf(name: string, musicInfoJson: string): SongMetaText {
  const meta: MusicInfoMeta = metaOfMusicInfo(musicInfoJson);
  const text: string = name.trim();
  if (text.length === 0) {
    // 平台偶尔回一条没歌名的坏数据：别拼出「 (别名)」这种一行怪字
    return { title: '', alias: meta.alias, subtitle: meta.subtitle, display: '' };
  }
  const parts: NameParts = splitTrailingAlias(name);
  let alias: string = meta.alias;
  let subtitle: string = meta.subtitle;
  let display: string = text;
  // 歌名自己已经带了括号说明：先把那一段认成 alias（或 subtitle），不再重复加
  const nameKey: string = looseKey(text);
  if (alias.length === 0 && parts.alias.length > 0) {
    alias = parts.alias;
  }
  if (alias.length > 0 && nameKey.indexOf(looseKey(alias)) < 0) {
    display = `${text} (${alias})`;
  }
  // 关联出处不进第一行（它是第二行歌手名后面的那半句，见 songCreditText）
  return { title: parts.title, alias: alias, subtitle: subtitle, display: display };
}

/**
 * 第一行显示的文本：`歌名 (别名)`
 *
 * `enabled` 是设置里那一项；关掉时**返回原文**，列表与改动前一模一样。
 */
export function songTitleText(name: string, musicInfoJson: string, enabled: boolean): string {
  if (!enabled) {
    return name;
  }
  return songMetaOf(name, musicInfoJson).display;
}

/**
 * 第二行接在歌手后面的「关联出处」（`TV动画《…》片头曲` 这种）；没有就返回空串
 *
 * 空串表示调用方按原来的样子只画歌手 —— 本地歌、旧数据、关掉开关时都是这一种。
 */
export function songCreditText(musicInfoJson: string, enabled: boolean): string {
  if (!enabled) {
    return '';
  }
  return metaOfMusicInfo(musicInfoJson).subtitle;
}

/**
 * 这一行是否命中搜索关键词（歌名 / 歌手 / 别名 / 出处，大小写不敏感）
 *
 * 歌单详情那个搜索框用它：截图里能看见「TV动画《最后可以再拜托您一件事吗》片头曲」，
 * 敲「最后再拜托」或「TV动画」都该把这行筛出来 —— 这些字在歌名里是没有的。
 * `key` 由调用方先 trim + 转小写。
 */
export function songMatchesKeyword(name: string, singer: string, musicInfoJson: string,
  key: string): boolean {
  if (key.length === 0) {
    return true;
  }
  if (name.toLowerCase().includes(key) || singer.toLowerCase().includes(key)) {
    return true;
  }
  const meta: MusicInfoMeta = metaOfMusicInfo(musicInfoJson);
  if (meta.alias.length > 0 && meta.alias.toLowerCase().includes(key)) {
    return true;
  }
  return meta.subtitle.length > 0 && meta.subtitle.toLowerCase().includes(key);
}
