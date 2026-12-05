/**
 * 本地规则打标
 *
 * 输入歌名/歌手/专辑/时长，输出「维度:词」形式的标签（如 `风格:古风`）。
 * 纯函数，1000 首实测 < 5ms，可在建池时对整池跑一遍。
 *
 * 已知边界（实测过）：
 *   - 版本（伴奏/Live/翻唱）、语种、时长：准确率高，可用
 *   - 风格/情绪：覆盖率约 35%，且单字命中容易误判（如「趁早」被「早」判成清晨）
 */
import { MOOD_WORDS, SCENE_WORDS, STYLE_WORDS, VERSION_WORDS } from './TagDict';

export const DIM_VERSION: string = '版本';
export const DIM_STYLE: string = '风格';
export const DIM_MOOD: string = '情绪';
export const DIM_SCENE: string = '场景';
export const DIM_LANG: string = '语种';
export const DIM_LEN: string = '时长';

/** 规则能确定的「客观」标签：这些不需要再花钱问模型 */
export function isObjectiveTag(tag: string): boolean {
  return tag.startsWith(DIM_VERSION) || tag.startsWith(DIM_LANG) || tag.startsWith(DIM_LEN);
}

export function hasTag(tags: string[], dim: string, word: string): boolean {
  return tags.indexOf(dim + ':' + word) >= 0;
}

/** 主入口：返回带维度前缀的标签数组 */
export function tagsOf(name: string, singer: string, album: string, interval: string): string[] {
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  const push = (tag: string): void => {
    if (seen.has(tag)) {
      return;
    }
    seen.add(tag);
    out.push(tag);
  };
  const text: string = (name + ' ' + singer + ' ' + album).toLowerCase();

  // 版本
  for (const word of VERSION_WORDS) {
    if (text.indexOf(word) >= 0) {
      push(DIM_VERSION + ':' + versionLabelOf(word));
      break;
    }
  }
  // 风格 / 情绪 / 场景：每个维度只取第一个命中
  pushFirst(STYLE_WORDS, text, DIM_STYLE, push);
  pushFirst(MOOD_WORDS, text, DIM_MOOD, push);
  pushFirst(SCENE_WORDS, text, DIM_SCENE, push);
  // 语种 / 时长
  push(DIM_LANG + ':' + langOf(name, singer, album, out));
  const ms: number = durationMsOf(interval);
  if (ms >= 6 * 60 * 1000) {
    push(DIM_LEN + ':长曲');
  } else if (ms > 0 && ms <= 100 * 1000) {
    push(DIM_LEN + ':短曲');
  }
  return out;
}

function pushFirst(dict: Record<string, string[]>, text: string, dim: string,
  push: (tag: string) => void): void {
  for (const tag of Object.keys(dict)) {
    const words: string[] = dict[tag];
    for (const word of words) {
      if (text.indexOf(word) >= 0) {
        push(dim + ':' + tag);
        return;
      }
    }
  }
}

function versionLabelOf(word: string): string {
  if (word.indexOf('伴奏') >= 0 || word.indexOf('instrumental') >= 0 || word.indexOf('karaoke') >= 0) {
    return '伴奏';
  }
  if (word.indexOf('live') >= 0 || word.indexOf('现场') >= 0 || word.indexOf('演唱会') >= 0) {
    return '现场';
  }
  if (word.indexOf('翻唱') >= 0 || word.indexOf('cover') >= 0 || word.indexOf('翻自') >= 0) {
    return '翻唱';
  }
  if (word.indexOf('remix') >= 0 || word.indexOf('dj') >= 0 || word.indexOf('混音') >= 0) {
    return 'Remix';
  }
  return '片段';
}

function langOf(name: string, singer: string, album: string, tags: string[]): string {
  if (hasTag(tags, DIM_STYLE, '纯音乐') || hasTag(tags, DIM_VERSION, '伴奏')) {
    return '纯音乐';
  }
  const text: string = name + singer + album;
  if (/[\u3040-\u30ff]/.test(text)) {
    return '日语';
  }
  if (/[\uac00-\ud7af]/.test(text)) {
    return '韩语';
  }
  if (/[\u4e00-\u9fa5]/.test(text)) {
    return '华语';
  }
  if (/[a-zA-Z]/.test(text)) {
    return '欧美';
  }
  return '未知';
}

export function durationMsOf(interval: string): number {
  const parts: string[] = interval.split(':');
  if (parts.length !== 2) {
    return 0;
  }
  const m: number = Number(parts[0]);
  const s: number = Number(parts[1]);
  if (isNaN(m) || isNaN(s)) {
    return 0;
  }
  return (m * 60 + s) * 1000;
}

/** 从 musicInfoJson 里挖专辑名（SongItem 只留了原文） */
export function albumOfJson(json: string): string {
  if (json.length === 0) {
    return '';
  }
  try {
    const info: Record<string, Object> = JSON.parse(json) as Record<string, Object>;
    const a: Object | undefined = info['albumName'];
    if (a !== undefined && a !== null) {
      return String(a);
    }
  } catch (e) {
    return '';
  }
  return '';
}
