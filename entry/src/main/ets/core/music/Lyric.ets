/**
 * LRC 歌词解析
 *
 * 洛雪源脚本的 `lyric` action 返回 `{ lyric, tlyric, rlyric, lxlyric }`，
 * 其中 `lyric` / `tlyric` 是标准 LRC 文本（`[mm:ss.xx]歌词`）。
 * 这里只做「有时间轴的行」：解析出时间与文本，可选的翻译按时间对齐到原文行。
 *
 * 没有时间标签的歌词（少数源只给纯文本）会保留成 time = -1 的行，界面上不跟随进度高亮。
 */

/** 一行歌词 */
export interface LyricLine {
  /** 秒；-1 表示没有时间轴 */
  time: number;
  text: string;
  /** 翻译（tlyric 里同一时间点的那句），没有就是空串 */
  translation: string;
}

interface RawLine {
  time: number;
  text: string;
}

/** `[mm:ss]`、`[mm:ss.xx]`、`[mm:ss:xx]` 都接受 */
function parseTimeTag(tag: string): number {
  const match = /^(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?$/.exec(tag);
  if (match === null) {
    return -1;
  }
  const minutes: number = parseInt(match[1], 10);
  const seconds: number = parseInt(match[2], 10);
  if (isNaN(minutes) || isNaN(seconds)) {
    return -1;
  }
  let fraction: number = 0;
  const frac: string | undefined = match[3];
  if (frac !== undefined && frac.length > 0) {
    fraction = parseInt(frac, 10) / Math.pow(10, frac.length);
  }
  return minutes * 60 + seconds + fraction;
}

/** 解析带时间标签的 LRC 文本（一行多个标签会产生多行） */
function parseTimed(text: string): RawLine[] {
  const out: RawLine[] = [];
  if (text.length === 0) {
    return out;
  }
  let offsetSeconds: number = 0;
  const rows: string[] = text.split(/\r?\n/);
  for (const row of rows) {
    let rest: string = row;
    const times: number[] = [];
    // 一行开头可能连着好几个标签：`[00:01.00][00:05.00]副歌`
    while (true) {
      const match = /^\s*\[([^\]]+)\]/.exec(rest);
      if (match === null) {
        break;
      }
      const tag: string = match[1].trim();
      rest = rest.substring(match[0].length);
      if (tag.startsWith('offset:')) {
        const value: number = parseInt(tag.substring('offset:'.length), 10);
        if (!isNaN(value)) {
          offsetSeconds = value / 1000;
        }
        continue;
      }
      const time: number = parseTimeTag(tag);
      if (time >= 0) {
        times.push(time);
      }
    }
    const content: string = rest.trim();
    for (const time of times) {
      out.push({ time: time, text: content });
    }
  }
  if (offsetSeconds !== 0) {
    for (const item of out) {
      item.time = item.time + offsetSeconds;
    }
  }
  return out;
}

/** 没有时间轴时，退化成逐行纯文本 */
function plainLines(text: string): LyricLine[] {
  const out: LyricLine[] = [];
  const rows: string[] = text.split(/\r?\n/);
  for (const row of rows) {
    const line: string = row.trim();
    if (line.length > 0) {
      out.push({ time: -1, text: line, translation: '' });
    }
  }
  return out;
}

/**
 * 时间轴对齐的容差（秒）
 *
 * 不同平台给同一首歌的 LRC 时间并不总是逐字一致：小数位精度、前奏长度、
 * 是否带 `[offset:]` 都可能差一点。原先只认同一个 0.1s 刻度，跨平台借来的译文
 * 经常整段对不上、界面看着像「没有译文」。放宽到这个范围，同时又远小于正常
 * 两句歌词的间隔，不会把上一句的译文挂到下一句上。
 */
const TRANSLATION_TIME_TOLERANCE: number = 0.35;

function findTranslation(trans: RawLine[], time: number): string {
  let best: string = '';
  let bestDiff: number = TRANSLATION_TIME_TOLERANCE;
  for (const item of trans) {
    if (item.text.length === 0) {
      continue;
    }
    // TME 译文用 `//` 占住「词 / 曲 / 编曲」这类没有翻译的行，不该显示出来
    if (/^\/+$/.test(item.text)) {
      continue;
    }
    const diff: number = Math.abs(item.time - time);
    if (diff <= bestDiff) {
      best = item.text;
      bestDiff = diff;
    }
  }
  return best;
}

/** 这批歌词里有没有至少一句译文（界面上的「译」按钮由此决定亮不亮） */
export function hasTranslatedLines(lines: LyricLine[]): boolean {
  for (const line of lines) {
    if (line.translation.length > 0) {
      return true;
    }
  }
  return false;
}

/**
 * 校验一份译文是否真的属于当前原文（防止仅在 `[00:00]`/`[00:01]` 碰撞 1 行就错贴）
 */
export function translationMatchesLyric(lyric: string, tlyric: string): boolean {
  if (lyric.length === 0 || tlyric.length === 0) {
    return false;
  }
  const lines: LyricLine[] = parseLyric(lyric, tlyric);
  let total: number = 0;
  let matched: number = 0;
  for (const line of lines) {
    if (line.text.trim().length === 0) {
      continue;
    }
    total++;
    if (line.translation.trim().length > 0) {
      matched++;
    }
  }
  if (total === 0 || matched === 0) {
    return false;
  }
  if (total >= 6) {
    return matched >= 3 && matched / total >= 0.25;
  }
  return matched >= Math.min(2, total);
}

/**
 * 判断歌词是否需要自动联网找译文（中文歌跳过自动盲搜，但手动点「译」仍可搜）
 */
export function lyricNeedsAutoTranslation(lyric: string): boolean {
  if (lyric.length === 0) {
    return false;
  }
  const bodyLines: string[] = lyric.split(/\r?\n/);
  let cjkCount: number = 0;
  let otherAlphaCount: number = 0;
  for (const rawLine of bodyLines) {
    const stripped: string = rawLine.replace(/\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\]/g, '').trim();
    if (stripped.length === 0) {
      continue;
    }
    if (/^(作词|作曲|编曲|制作人|词|曲|混音|母带|和声|吉他|贝斯|鼓|录音)\s*[:：]/.test(stripped)) {
      continue;
    }
    if (/[\u3040-\u30ff\uac00-\ud7af]/.test(stripped)) {
      return true;
    }
    const cjkMatches = stripped.match(/[\u4e00-\u9fff]/g);
    const alphaMatches = stripped.match(/[A-Za-z\u00c0-\u024f\u0400-\u04ff]/g);
    if (cjkMatches !== null) {
      cjkCount += cjkMatches.length;
    }
    if (alphaMatches !== null) {
      otherAlphaCount += alphaMatches.length;
    }
  }
  const total: number = cjkCount + otherAlphaCount;
  if (total > 0 && cjkCount / total >= 0.6) {
    return false;
  }
  return true;
}

/**
 * 解析歌词。
 * @param lyric  原文 LRC
 * @param tlyric 翻译 LRC（可选）
 */
export function parseLyric(lyric: string, tlyric: string = ''): LyricLine[] {
  const raw: RawLine[] = parseTimed(lyric);
  if (raw.length === 0) {
    return plainLines(lyric);
  }
  const trans: RawLine[] = parseTimed(tlyric);
  const lines: LyricLine[] = [];
  for (const item of raw) {
    if (item.text.length === 0) {
      continue;
    }
    lines.push({ time: item.time, text: item.text, translation: findTranslation(trans, item.time) });
  }
  lines.sort((a: LyricLine, b: LyricLine) => a.time - b.time);
  return lines;
}

/**
 * 当前唱到的行号（二分找最后一个 time <= seconds 的行）。
 * 没有时间轴时返回 -1，界面就不做高亮与滚动。
 */
export function activeLyricIndex(lines: LyricLine[], seconds: number): number {
  if (lines.length === 0 || lines[0].time < 0) {
    return -1;
  }
  let low: number = 0;
  let high: number = lines.length - 1;
  let found: number = -1;
  while (low <= high) {
    const mid: number = Math.floor((low + high) / 2);
    if (lines[mid].time <= seconds) {
      found = mid;
      low = mid + 1;
    } else {
      high = mid - 1;
    }
  }
  return found;
}
