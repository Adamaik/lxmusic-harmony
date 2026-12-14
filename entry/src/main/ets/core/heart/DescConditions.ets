/**
 * 心动模式 · 自述条件化（纯函数，可宿主机单测）
 *
 * 旧版把整段自述当成「几个维度词」平铺送进 tagBoostByDims：只能表达
 * 「我喜欢古风」，表达不了「古风偏柔情」「粤语快歌兴趣低」「晚上想听安静的歌」。
 *
 * 这里把自述切成一条条结构化条件：
 *   { when: 条件维度, want: 想要的维度, avoid: 不要的维度 }
 * 形如：
 *   古风偏柔情          → when=风格:古风, want=[情绪:柔情]
 *   粤语快歌兴趣低      → when=null, avoid=[语种:粤语, 速度:快]（多个条件同时满足才扣）
 *   晚上跑步时喜欢听说唱 → when=场景:运动, want=[风格:说唱]
 *   不喜欢电音          → when=null, avoid=[风格:电子]
 *
 * 打分时：
 *   - 正向条件要求候选命中 when（如有）且命中 want 的任意维度，给 +0.35~0.5；
 *   - 负向条件要求候选同时命中所有 avoid 维度，给 -0.35~-0.5；
 *   - 最终夹在 [-0.5, 0.5]，只作为修正项，不盖过关键词与标签主信号。
 *
 * 本文件不 import 任何 @kit.*。
 */

import { KeywordDim, normalizeTag, parseKeywordDims } from './KeywordDims';

/** 一条条件化偏好 */
export class DescCondition {
  /** 只在某个情境/维度下生效；null = 无条件 */
  when: KeywordDim | null = null;
  /** 想要的维度（命中任意一个即可） */
  want: KeywordDim[] = [];
  /** 不想要的维度（多个同时命中才扣） */
  avoid: KeywordDim[] = [];
  /** 原始分句（界面展示 / 诊断用） */
  raw: string = '';
}

const NEGATIVE_WORDS: RegExp = /不喜欢|不太喜欢|不想听|不爱听|不要|别推|少听|讨厌|反感|兴趣低|兴趣不高|不听/;
/** 句子里的连接词：拆成多个分句后分别解析 */
const CLAUSE_SPLIT: RegExp = /[，,。；;\n\r]+|但是|不过|但/;

/** 同一维度值的宽松相等（值可能带修饰词） */
function dimMatches(a: KeywordDim, b: KeywordDim): boolean {
  if (a.dim !== b.dim) {
    return false;
  }
  if (a.value === b.value) {
    return true;
  }
  return a.value.indexOf(b.value) >= 0 || b.value.indexOf(a.value) >= 0;
}

function hasDim(list: KeywordDim[], target: KeywordDim): boolean {
  for (const item of list) {
    if (dimMatches(item, target)) {
      return true;
    }
  }
  return false;
}

function allDimsMatch(list: KeywordDim[], targets: KeywordDim[]): boolean {
  if (targets.length === 0) {
    return false;
  }
  for (const target of targets) {
    if (!hasDim(list, target)) {
      return false;
    }
  }
  return true;
}

/** 把一段文字里的负向词去掉，剩下的才是被否定的内容 */
function stripNegative(text: string): string {
  return text.replace(/不喜欢|不太喜欢|不想听|不爱听|不要|别推|少听|讨厌|反感|兴趣低|兴趣不高|不听/g, '');
}

/** 解析单个分句 */
function parseClause(clause: string): DescCondition | null {
  let text: string = clause.trim();
  if (text.length === 0) {
    return null;
  }
  const negative: boolean = NEGATIVE_WORDS.test(text);
  let whenText: string = '';
  let body: string = text;
  // 先拆「A 的时候 / A 时 B」；注意不要误伤「暂时」这类词
  const markers: string[] = ['的时候', '时'];
  for (const marker of markers) {
    const at: number = text.indexOf(marker);
    if (at > 0 && at <= text.length - marker.length) {
      whenText = text.substring(0, at);
      body = text.substring(at + marker.length);
      break;
    }
  }
  // 「A 偏 B / A 倾向 B」：前面的 A 是条件
  if (whenText.length === 0) {
    const pian: number = text.indexOf('偏');
    const qing: number = text.indexOf('倾向');
    const cut: number = pian > 0 ? pian : qing;
    if (cut > 0) {
      whenText = text.substring(0, cut).replace(/^在/, '');
      body = text.substring(cut + (pian > 0 ? 1 : 2));
    }
  }
  whenText = whenText.replace(/^在/, '').replace(/的$/, '').trim();
  body = body.trim();
  // 去掉句首的喜好词 / 否定词，剩下的内容再拆维度
  const bodyClean: string = stripNegative(body).replace(/^(喜欢|想听|爱听|适合|偏好|倾向|偏爱|听|爱)/, '').trim();
  const whenDims: KeywordDim[] = whenText.length > 0 ? parseKeywordDims([whenText]) : [];
  const bodyDims: KeywordDim[] = bodyClean.length > 0 ? parseKeywordDims([bodyClean]) : [];
  const cond: DescCondition = new DescCondition();
  cond.raw = clause.trim();
  cond.when = whenDims.length > 0 ? whenDims[0] : null;
  if (bodyDims.length === 0) {
    // 只有「粤语快歌兴趣低」这种没有 when 的否定句：把句子的维度当 avoid
    if (negative) {
      const all: KeywordDim[] = parseKeywordDims([text]);
      cond.avoid = all;
      return all.length > 0 ? cond : null;
    }
    return null;
  }
  if (negative) {
    cond.avoid = bodyDims;
  } else {
    cond.want = bodyDims;
  }
  return cond;
}

/**
 * 解析自述为条件列表
 *
 * 解析不出来的句子会被忽略（不会抛错）：自述是自由文本，宁可不生效也不要
 * 因为一句奇怪的话让整条链路失败。
 */
export function parseDescConditions(text: string): DescCondition[] {
  const out: DescCondition[] = [];
  if (text === undefined || text === null || text.trim().length === 0) {
    return out;
  }
  const parts: string[] = text.split(CLAUSE_SPLIT);
  for (const part of parts) {
    const cond: DescCondition | null = parseClause(part);
    if (cond !== null && (cond.when !== null || cond.want.length > 0 || cond.avoid.length > 0)) {
      out.push(cond);
    }
  }
  return out;
}

/**
 * 自述里「没有解析成条件」的剩余分句
 *
 * 条件化的分句已经由 conditionAdjust / 风味锚点按 when/want/avoid 处理；
 * 再拿整段原文去 tagBoostByDims 补维，会把「粤语快歌兴趣低」里的词也当成正向
 * 偏好（重复计分），也会让「古风偏柔情」失去条件性。所以旧的低权重补维只吃
 * 解析不出来的那部分，既不丢未知写法，也不和条件化重复计分。
 */
export function descFallbackMetaWords(text: string): string[] {
  const out: string[] = [];
  if (text === undefined || text === null || text.trim().length === 0) {
    return out;
  }
  const parts: string[] = text.split(CLAUSE_SPLIT);
  for (const part of parts) {
    const trimmed: string = part.trim();
    if (trimmed.length === 0) {
      continue;
    }
    const cond: DescCondition | null = parseClause(trimmed);
    if (cond === null) {
      out.push(trimmed);
    }
  }
  return out;
}

/** 标签 → 维度列表（只认「维度:值」写法的标签） */
function dimsOfTags(tags: string[]): KeywordDim[] {
  const out: KeywordDim[] = [];
  const seen: Set<string> = new Set<string>();
  for (const raw of tags) {
    const tag: string = normalizeTag(raw);
    const cut: number = tag.indexOf(':');
    if (cut <= 0) {
      continue;
    }
    const dim: string = tag.substring(0, cut);
    const value: string = tag.substring(cut + 1);
    const key: string = dim + ':' + value;
    if (seen.has(key)) {
      continue;
    }
    seen.add(key);
    out.push({ dim: dim, value: value });
  }
  return out;
}

/**
 * 按条件调整标签分（-0.5 ~ 0.5）
 *
 * 调用方把它加到 tagBoost 上，再做非负截断/负向扣分。
 */
export function conditionAdjust(tags: string[], conditions: DescCondition[]): number {
  if (tags.length === 0 || conditions.length === 0) {
    return 0;
  }
  const cand: KeywordDim[] = dimsOfTags(tags);
  if (cand.length === 0) {
    return 0;
  }
  let score: number = 0;
  for (const cond of conditions) {
    if (cond.when !== null && !hasDim(cand, cond.when)) {
      continue;
    }
    if (cond.want.length > 0) {
      let matched: number = 0;
      for (const want of cond.want) {
        if (hasDim(cand, want)) {
          matched += 1;
        }
      }
      if (matched > 0) {
        score += Math.min(0.5, 0.35 + 0.05 * (matched - 1));
      }
    }
    if (cond.avoid.length > 0 && allDimsMatch(cand, cond.avoid)) {
      score -= Math.min(0.5, 0.35 + 0.05 * (cond.avoid.length - 1));
    }
  }
  if (score > 0.5) {
    return 0.5;
  }
  if (score < -0.5) {
    return -0.5;
  }
  return score;
}

/** 给界面看的条件摘要（每条形如：当「风格:古风」时偏好「情绪:柔情」） */
export function describeConditions(conditions: DescCondition[]): string[] {
  const out: string[] = [];
  for (const cond of conditions) {
    const when: string = cond.when === null ? '' : `${cond.when.dim}:${cond.when.value}`;
    const part = (list: KeywordDim[], label: string): string => {
      if (list.length === 0) {
        return '';
      }
      const values: string[] = [];
      for (const d of list) {
        values.push(`${d.dim}:${d.value}`);
      }
      return label + values.join('、');
    };
    const want: string = part(cond.want, '偏好 ');
    const avoid: string = part(cond.avoid, '避开 ');
    const prefix: string = when.length > 0 ? `当「${when}」时 ` : '';
    const body: string = (want + ' ' + avoid).trim();
    out.push(prefix + body);
  }
  return out;
}
