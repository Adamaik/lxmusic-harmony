/**
 * 心动模式 · 独立风味维度软种子层（纯函数，可宿主机单测）
 *
 * 原有「软种子」是种子锚点向量（权重 0.15）与邻接艺人：它们都在「向量/艺人」层面，
 * 没有把「粤语 / 80–90 年代 / 港乐情歌」这类**由几个维度组合而成的风味**单独建模。
 * 于是用户说一句「喜欢港乐情歌」，要么被拆成互不相关的几个词，要么直接落在某首歌的
 * 向量上，换一批歌就丢了。
 *
 * 这里建一层独立的风味锚点：
 *   - 来源分层：关键词（hard，1.0） > 自述（soft，0.6~0.7） > 近期标签（flavor，0.35）；
 *   - 锚点可组合多个维度（如 语种:粤语 + 风格:港乐 + 情绪:柔情）；
 *   - 打分时对候选的内容字段 + 标签做维度匹配：全中给满强度，只中一部分按比例打折。
 *
 * 它只产出 0~1 的修正分，由引擎按 weights.flavor 加到总分上，不替代主相似度。
 * 本文件不 import 任何 @kit.*。
 */

import { HeartDoc } from './HeartTypes';
import { KeywordDim, docDimTags, normalizeTag, parseKeywordDims } from './KeywordDims';
import { DescCondition, descFallbackMetaWords } from './DescConditions';

export const FLAVOR_TIER_HARD: number = 1.0;
export const FLAVOR_TIER_SOFT: number = 0.65;
export const FLAVOR_TIER_FLAVOR: number = 0.35;

/** 一个风味锚点 */
export class FlavorAnchor {
  /** 给人看的标签：各维度用 · 连接 */
  label: string = '';
  dims: KeywordDim[] = [];
  /** 满匹配时的强度（分层） */
  strength: number = 0;
  tier: number = 0;
}

function dimKey(d: KeywordDim): string {
  return d.dim + ':' + d.value;
}

function signatureOf(dims: KeywordDim[]): string {
  const keys: string[] = [];
  for (const d of dims) {
    keys.push(dimKey(d));
  }
  keys.sort();
  return keys.join('|');
}

function addAnchor(map: Map<string, FlavorAnchor>, dims: KeywordDim[], strength: number, tier: number): void {
  if (dims.length === 0) {
    return;
  }
  const sig: string = signatureOf(dims);
  const existing: FlavorAnchor | undefined = map.get(sig);
  if (existing !== undefined) {
    if (strength > existing.strength) {
      existing.strength = strength;
      existing.tier = tier;
    }
    return;
  }
  const anchor: FlavorAnchor = new FlavorAnchor();
  const labels: string[] = [];
  for (const d of dims) {
    labels.push(dimKey(d));
  }
  anchor.label = labels.join('·');
  anchor.dims = dims;
  anchor.strength = strength;
  anchor.tier = tier;
  map.set(sig, anchor);
}

function dimsOfText(text: string): KeywordDim[] {
  return parseKeywordDims([text]);
}

/**
 * 从画像词、自述条件、近期标签三层提取风味锚点
 *
 * @param profileWords 用户导入/手改/云端关键词
 * @param desc 用户自述原文
 * @param conditions 已解析好的自述条件（传空数组时从 desc 现解析）
 * @param tagWords 近期正向标签（`风格:古风` 这类）
 */
export function extractFlavorAnchors(profileWords: string[], desc: string,
  conditions: DescCondition[], tagWords: string[]): FlavorAnchor[] {
  const map: Map<string, FlavorAnchor> = new Map<string, FlavorAnchor>();
  // 1. 关键词：hard 层，整词保留组合（「港乐情歌」= 港乐 + 柔情）
  for (const word of profileWords) {
    const dims: KeywordDim[] = dimsOfText(word);
    if (dims.length > 0) {
      addAnchor(map, dims, FLAVOR_TIER_HARD, FLAVOR_TIER_HARD);
    }
  }
  // 2. 自述：条件化后的组合与单纯偏好
  for (const cond of conditions) {
    const combo: KeywordDim[] = [];
    if (cond.when !== null) {
      combo.push(cond.when);
    }
    for (const want of cond.want) {
      combo.push(want);
    }
    if (combo.length > 0) {
      addAnchor(map, combo, FLAVOR_TIER_SOFT, FLAVOR_TIER_SOFT);
    }
    if (cond.want.length > 0) {
      addAnchor(map, cond.want, FLAVOR_TIER_SOFT * 0.8, FLAVOR_TIER_SOFT);
    }
  }
  // 自述里没被条件解析器识别的片段也按低强度软锚点保留
  if (desc.length > 0) {
    const parts: string[] = descFallbackMetaWords(desc);
    for (const part of parts) {
      const dims: KeywordDim[] = dimsOfText(part);
      if (dims.length > 0) {
        addAnchor(map, dims, FLAVOR_TIER_SOFT * 0.7, FLAVOR_TIER_SOFT);
      }
    }
  }
  // 3. 近期正向标签：flavor 层（最弱，只补前面没覆盖的维度组合）
  for (const raw of tagWords) {
    const tag: string = normalizeTag(raw);
    const cut: number = tag.indexOf(':');
    if (cut <= 0) {
      continue;
    }
    const dim: string = tag.substring(0, cut);
    const value: string = tag.substring(cut + 1);
    addAnchor(map, [{ dim: dim, value: value }], FLAVOR_TIER_FLAVOR, FLAVOR_TIER_FLAVOR);
  }
  const out: FlavorAnchor[] = [];
  map.forEach((anchor: FlavorAnchor) => {
    out.push(anchor);
  });
  out.sort((a: FlavorAnchor, b: FlavorAnchor): number => {
    if (b.strength !== a.strength) {
      return b.strength - a.strength;
    }
    if (b.dims.length !== a.dims.length) {
      return b.dims.length - a.dims.length;
    }
    return a.label.localeCompare(b.label);
  });
  return out;
}

function dimsOfTags(tags: string[]): KeywordDim[] {
  const out: KeywordDim[] = [];
  for (const raw of tags) {
    const tag: string = normalizeTag(raw);
    const cut: number = tag.indexOf(':');
    if (cut <= 0) {
      continue;
    }
    out.push({ dim: tag.substring(0, cut), value: tag.substring(cut + 1) });
  }
  return out;
}

function hasDim(list: KeywordDim[], target: KeywordDim): boolean {
  for (const item of list) {
    if (item.dim !== target.dim) {
      continue;
    }
    if (item.value === target.value || item.value.indexOf(target.value) >= 0 ||
      target.value.indexOf(item.value) >= 0) {
      return true;
    }
  }
  return false;
}

/**
 * 候选的「风味匹配分」（0~1）
 *
 * 内容字段（语种 / 风格 / 年代）+ 标签一起作为候选维度；锚点维度全中给满强度，
 * 只中一部分按命中比例 × 0.5 折算。多个锚点取和并截断到 1。
 */
export function flavorMatchScore(genre: string, lang: string, year: string, tags: string[],
  anchors: FlavorAnchor[]): number {
  if (anchors.length === 0) {
    return 0;
  }
  const cand: KeywordDim[] = [];
  const contentTags: string[] = docDimTags(genre, lang, year);
  for (const raw of contentTags) {
    const cut: number = raw.indexOf(':');
    if (cut > 0) {
      cand.push({ dim: raw.substring(0, cut), value: raw.substring(cut + 1) });
    }
  }
  const fromTags: KeywordDim[] = dimsOfTags(tags);
  for (const d of fromTags) {
    cand.push(d);
  }
  if (cand.length === 0) {
    return 0;
  }
  let score: number = 0;
  for (const anchor of anchors) {
    if (anchor.dims.length === 0 || anchor.strength <= 0) {
      continue;
    }
    let matched: number = 0;
    for (const d of anchor.dims) {
      if (hasDim(cand, d)) {
        matched += 1;
      }
    }
    if (matched === 0) {
      continue;
    }
    if (matched >= anchor.dims.length) {
      score += anchor.strength;
    } else {
      score += anchor.strength * (matched / anchor.dims.length) * 0.5;
    }
  }
  return score > 1 ? 1 : score;
}

/** 便利重载：直接用 HeartDoc 的内容字段 + 外部标签 */
export function flavorScoreOfDoc(doc: HeartDoc, tags: string[], anchors: FlavorAnchor[]): number {
  const genre: string = typeof doc.genre === 'string' ? doc.genre : '';
  const lang: string = typeof doc.lang === 'string' ? doc.lang : '';
  const year: string = typeof doc.year === 'string' ? doc.year : '';
  return flavorMatchScore(genre, lang, year, tags, anchors);
}

/** 界面 / 诊断用的分层摘要（最多展示 limit 条） */
export function describeFlavorAnchors(anchors: FlavorAnchor[], limit: number = 8): string[] {
  const out: string[] = [];
  for (let i = 0; i < anchors.length && i < limit; i++) {
    const a: FlavorAnchor = anchors[i];
    out.push(`${a.label}×${a.strength.toFixed(2)}`);
  }
  return out;
}
