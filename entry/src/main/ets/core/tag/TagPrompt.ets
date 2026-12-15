/**
 * 智能打标：提示词构造与响应规整（纯函数，不碰 IO）
 *
 * 2026-12 提示词修订的四个约束：
 *   1. 按维度给配额并要求每个维度都必须填，不能用「不确定就不给」把标签压成一个扁平列表；
 *   2. 输出按维度分字段（{"i":0,"风格":[...],"语种":[...]}），从结构上保证每个维度都有值；
 *   3. 词表去重：国语/普通话→华语、驾车/自驾→开车、热血→燃、纯音乐只放在语种，
 *      同义词不再挤占配额或让同一含义重复计数；
 *   4. 解析后检查缺失维度，交给调用方补一次；仍缺时用「未知」兜底，但维度不省略。
 *
 * 这里不依赖 @kit.* 和标签库，Node 回归测试可以直接转译运行。
 */

/** 一个维度的提示词配额与词表 */
export class PromptDimRule {
  dim: string;
  min: number;
  max: number;
  words: string[];

  constructor(dim: string, min: number, max: number, words: string[]) {
    this.dim = dim;
    this.min = min;
    this.max = max;
    this.words = words;
  }
}

/**
 * 核心维度词表
 *
 * 每维只留一种说法；同义词在 canonicalPromptWord 里归一到这里的规范词。
 * 风格不再放「纯音乐」（只放语种），情绪不放「热血」「清新」（分别归一到燃/安静）。
 */
const CORE_RULES: PromptDimRule[] = [
  new PromptDimRule('风格', 1, 2,
    ['古风', '流行', '港乐', '民谣', '摇滚', '电子', '说唱', '爵士', 'ACG', '戏曲', '民族', 'R&B', '抒情']),
  new PromptDimRule('情绪', 2, 2,
    ['治愈', '伤感', '燃', '安静', '思念', '怀旧', '励志', '快乐', '孤独', '浪漫']),
  new PromptDimRule('语种', 1, 1,
    ['华语', '粤语', '闽南语', '日语', '韩语', '欧美', '纯音乐', '其他']),
  new PromptDimRule('年代', 1, 1,
    ['50年代', '60年代', '70年代', '80年代', '90年代', '00年代', '10年代', '20年代', '未知']),
  new PromptDimRule('场景', 2, 2,
    ['夜晚', '清晨', '雨天', '通勤', '运动', '睡前', '咖啡', '旅行', '独处', '开车', '聚会']),
  new PromptDimRule('主题', 1, 1,
    ['爱情', '友情', '思乡', '人生', '励志', '叙事', '未知']),
  new PromptDimRule('速度', 1, 1,
    ['慢歌', '中速', '快歌', '未知'])
];

/**
 * 满配示例：覆盖所有核心维度、按配额给满，不能只演示 2 个词
 *
 * 示例是模型最强烈的格式信号；示例少，输出就会跟着少。
 */
const EXAMPLE_WORDS: Record<string, string[]> = {
  '风格': ['流行', '港乐'],
  '情绪': ['伤感', '怀旧'],
  '语种': ['粤语'],
  '年代': ['00年代'],
  '场景': ['夜晚', '独处'],
  '主题': ['爱情'],
  '速度': ['慢歌']
};

/** 某维度的配额；非核心维度默认至少 1 个、最多 1 个 */
export function promptRuleOf(dim: string): PromptDimRule {
  for (const rule of CORE_RULES) {
    if (rule.dim === dim) {
      return new PromptDimRule(rule.dim, rule.min, rule.max, rule.words.slice());
    }
  }
  return new PromptDimRule(dim, 1, 1, []);
}

/** 核心维度的提示词词表；非核心维度返回空数组，由调用方用标签库补 */
export function promptWordsOf(dim: string): string[] {
  for (const rule of CORE_RULES) {
    if (rule.dim === dim) {
      return rule.words.slice();
    }
  }
  return [];
}

/** 模型常见的冗余说法 → 提示词规范词；返回空串表示该词不应出现在这个维度 */
export function canonicalPromptWord(dim: string, raw: string): string {
  const word: string = raw.trim();
  if (word.length === 0) {
    return '';
  }
  if (dim === '语种') {
    if (word === '国语' || word === '普通话' || word === '中文' || word === '国语歌') {
      return '华语';
    }
    if (word === '粤语歌' || word === '广东话' || word === '港乐') {
      return '粤语';
    }
    if (word === '英文' || word === '英语') {
      return '欧美';
    }
    if (word === '日语歌') {
      return '日语';
    }
    if (word === '韩语歌') {
      return '韩语';
    }
    if (word === '闽南话' || word === '台语') {
      return '闽南语';
    }
    if (word === '器乐') {
      return '纯音乐';
    }
    return word;
  }
  if (dim === '场景') {
    if (word === '驾车' || word === '自驾' || word === '驾驶' || word === '开车听') {
      return '开车';
    }
    if (word === '深夜') {
      return '夜晚';
    }
    if (word === '咖啡馆' || word === '咖啡店') {
      return '咖啡';
    }
    if (word === '助眠') {
      return '睡前';
    }
    if (word === '跑步' || word === '健身') {
      return '运动';
    }
    if (word === '派对') {
      return '聚会';
    }
    if (word === '旅途') {
      return '旅行';
    }
    return word;
  }
  if (dim === '情绪') {
    if (word === '热血' || word === '激情') {
      return '燃';
    }
    if (word === '清新') {
      return '安静';
    }
    if (word === '悲伤' || word === '伤心' || word === '难过' || word === '忧郁') {
      return '伤感';
    }
    if (word === '开心' || word === '欢快' || word === '愉悦') {
      return '快乐';
    }
    if (word === '温暖' || word === '治愈系') {
      return '治愈';
    }
    if (word === '放松' || word === '舒缓') {
      return '安静';
    }
    if (word === '想念') {
      return '思念';
    }
    return word;
  }
  if (dim === '风格') {
    if (word === '国风' || word === '中国风') {
      return '古风';
    }
    if (word === '港风') {
      return '港乐';
    }
    if (word === '嘻哈') {
      return '说唱';
    }
    // 纯音乐只放在语种，风格里不再重复出现
    if (word === '纯音乐' || word === '轻音乐' || word === '器乐') {
      return '';
    }
    return word;
  }
  if (dim === '年代') {
    if (word === '50s') { return '50年代'; }
    if (word === '60s') { return '60年代'; }
    if (word === '70s') { return '70年代'; }
    if (word === '80s') { return '80年代'; }
    if (word === '90s') { return '90年代'; }
    if (word === '00s' || word === '2000s' || word === '2000年代') { return '00年代'; }
    if (word === '10s' || word === '2010s' || word === '2010年代') { return '10年代'; }
    if (word === '20s' || word === '2020s' || word === '2020年代') { return '20年代'; }
    return word;
  }
  if (dim === '主题') {
    if (word === '友谊') { return '友情'; }
    if (word === '故乡') { return '思乡'; }
    if (word === '人生感悟') { return '人生'; }
    if (word === '故事') { return '叙事'; }
    return word;
  }
  if (dim === '速度') {
    if (word === '慢' || word === '慢板' || word === '慢节奏') { return '慢歌'; }
    if (word === '中板' || word === '中速歌') { return '中速'; }
    if (word === '快' || word === '快板' || word === '快节奏') { return '快歌'; }
    return word;
  }
  return word;
}

function wordsOf(dim: string, vocab: Record<string, string[]>): string[] {
  const passed: string[] | undefined = vocab[dim];
  if (passed !== undefined && passed.length > 0) {
    return passed;
  }
  return promptWordsOf(dim);
}

function pushUnique(list: string[], value: string): void {
  if (value.length > 0 && list.indexOf(value) < 0) {
    list.push(value);
  }
}

/** 某个维度的配额描述，如「风格（1-2个）」 */
export function quotaLabel(dim: string): string {
  const rule: PromptDimRule = promptRuleOf(dim);
  if (rule.min === rule.max) {
    return rule.min + '个';
  }
  return rule.min + '-' + rule.max + '个';
}

/** 某个维度在提示词里使用的词表 */
export function promptVocabOf(dim: string, vocab: Record<string, string[]>): string[] {
  return wordsOf(dim, vocab);
}

/**
 * 规整某维度模型返回的裸词：同义词归一、按词表过滤、去重、截断到配额上限
 *
 * @param vocab 该维度的候选词表；空数组表示不按词表过滤（兼容老调用）
 */
export function normalizeDimWords(dim: string, words: string[], max: number, vocab: string[]): string[] {
  const out: string[] = [];
  for (const raw of words) {
    const word: string = canonicalPromptWord(dim, raw);
    if (word.length === 0) {
      continue;
    }
    if (vocab.length > 0 && vocab.indexOf(word) < 0) {
      continue;
    }
    if (out.indexOf(word) >= 0) {
      continue;
    }
    if (out.length >= max) {
      break;
    }
    out.push(word);
  }
  return out;
}

/** 示例里某个维度的满配词 */
function exampleWordsOf(dim: string, vocab: Record<string, string[]>): string[] {
  const rule: PromptDimRule = promptRuleOf(dim);
  const candidates: string[] = wordsOf(dim, vocab);
  const preferred: string[] | undefined = EXAMPLE_WORDS[dim];
  const out: string[] = [];
  if (preferred !== undefined) {
    for (const raw of preferred) {
      const word: string = canonicalPromptWord(dim, raw);
      if (word.length > 0 && candidates.indexOf(word) >= 0) {
        pushUnique(out, word);
      }
    }
  }
  for (const raw of candidates) {
    if (out.length >= rule.max) {
      break;
    }
    pushUnique(out, raw);
  }
  return out.slice(0, rule.max);
}

/** 构造示例 JSON（一个满配对象，字段顺序与维度顺序一致） */
export function exampleJsonOf(dims: string[], vocab: Record<string, string[]>): string {
  let text: string = '[{"i":0';
  for (const dim of dims) {
    const rule: PromptDimRule = promptRuleOf(dim);
    const words: string[] = exampleWordsOf(dim, vocab);
    if (words.length === 0) {
      continue;
    }
    const wanted: number = rule.min;
    const list: string[] = words.length >= wanted ? words.slice(0, rule.max) : words;
    text += ',"' + dim + '":' + JSON.stringify(list);
  }
  text += '}]';
  return text;
}

/** 主打标提示词（不含歌曲列表；调用方在末尾追加歌曲行） */
export function buildTagInstructions(dimsIn: string[], vocab: Record<string, string[]>): string {
  const dims: string[] = [];
  for (const dim of dimsIn) {
    if (wordsOf(dim, vocab).length > 0) {
      dims.push(dim);
    }
  }
  let totalMin: number = 0;
  let totalMax: number = 0;
  let spec: string = '';
  for (const dim of dims) {
    const rule: PromptDimRule = promptRuleOf(dim);
    totalMin += rule.min;
    totalMax += rule.max;
    spec += '- ' + dim + '（' + quotaLabel(dim) + '）：' + wordsOf(dim, vocab).join('/') + '\n';
  }
  let text: string = '你是音乐标签标注器。请为下面每首歌按维度输出完整标签，不得省略任何维度。\n';
  text += '每首歌输出 ' + totalMin + '-' + totalMax + ' 个标签（不少于 ' + totalMin + ' 个）；各维度数量要求：\n';
  text += spec;
  text += '规则：\n';
  text += '1. 每个维度必须给出标签，不得留空；事实不确定时按歌手、歌名、发行常识推断最可能项，实在无法判断填「未知」，但不得省略维度。\n';
  text += '2. 场景和情绪是「推荐适用」标签，可按配额给出常见适配项，不要求是歌曲事实。\n';
  text += '3. 每首歌独立判断；不同歌曲命中相同标签是正常的，禁止的是机械整组复用；不得为了区分而编造标签。\n';
  text += '4. 每个维度只从该维度词表里选词，同一维度不要堆同义词；歌曲行里的已有标签只作参考。\n';
  text += '5. 只输出 JSON 数组，不要解释、不要代码块；各项字段必须齐全：\n';
  text += exampleJsonOf(dims, vocab);
  return text;
}

/** 补缺失维度的提示词（不含歌曲列表） */
export function buildFillInstructions(missingIn: string[], vocab: Record<string, string[]>): string {
  const dims: string[] = [];
  for (const dim of missingIn) {
    if (wordsOf(dim, vocab).length > 0) {
      dims.push(dim);
    }
  }
  let spec: string = '';
  for (const dim of dims) {
    spec += '- ' + dim + '（' + quotaLabel(dim) + '）：' + wordsOf(dim, vocab).join('/') + '\n';
  }
  let text: string = '下面这些歌曲只缺少部分维度。请只补齐缺失的维度，已有维度不要重复输出。\n';
  text += '缺失维度与可选词：\n';
  text += spec;
  text += '规则：\n';
  text += '1. 每个缺失维度都必须给出标签，不得留空；无法判断填「未知」。\n';
  text += '2. 只从该维度词表里选词，同一维度不要堆同义词。\n';
  text += '3. 只输出 JSON 数组，不要解释、不要代码块；每一项只包含该歌曲缺少的维度字段：\n';
  text += exampleJsonOf(dims, vocab);
  return text;
}

interface ParsedDims {
  dims: Record<string, string[]>;
}

/**
 * 解析模型返回
 *
 * 新格式：`[{"i":0,"风格":["流行"],"情绪":["伤感"],...}]`
 * 兼容旧格式 `[{"i":0,"tags":["古风","伤感"]}]`（旧缓存/旧模型回退）。
 * 返回每个索引展开后的 `维度:词` 列表；解析不了的索引保持空数组。
 */
export function parseTagResponse(text: string, count: number, dims: string[],
  vocab: Record<string, string[]>): string[][] {
  const out: string[][] = [];
  for (let i = 0; i < count; i++) {
    out.push([]);
  }
  const start: number = text.indexOf('[');
  const end: number = text.lastIndexOf(']');
  const body: string = start >= 0 && end > start ? text.substring(start, end + 1) : text;
  let arr: Object[];
  try {
    arr = JSON.parse(body) as Object[];
  } catch (e) {
    return out;
  }
  if (!Array.isArray(arr)) {
    return out;
  }
  for (const raw of arr) {
    if (raw === null || typeof raw !== 'object') {
      continue;
    }
    const item: Record<string, Object> = raw as Record<string, Object>;
    const idxObj: Object | undefined = item['i'];
    if (idxObj === undefined) {
      continue;
    }
    const idx: number = Number(idxObj);
    if (!(idx >= 0 && idx < count)) {
      continue;
    }
    const result: string[] = [];
    const perDim: ParsedDims = { dims: {} };
    for (const dim of dims) {
      const value: Object | undefined = item[dim];
      if (value === undefined) {
        continue;
      }
      const rawWords: string[] = [];
      if (Array.isArray(value)) {
        for (const v of value as Object[]) {
          rawWords.push(String(v));
        }
      } else {
        rawWords.push(String(value));
      }
      const rule: PromptDimRule = promptRuleOf(dim);
      const words: string[] = normalizeDimWords(dim, rawWords, rule.max, wordsOf(dim, vocab));
      perDim.dims[dim] = words;
    }
    // 模型可能按旧示例把主题和速度合在一个字段里：按词表拆回两个维度
    const combined: Object | undefined = item['主题/速度'];
    if (combined !== undefined) {
      const rawWords: string[] = [];
      if (Array.isArray(combined)) {
        for (const v of combined as Object[]) {
          rawWords.push(String(v));
        }
      } else {
        rawWords.push(String(combined));
      }
      for (const rawWord of rawWords) {
        const word: string = canonicalPromptWord('主题', rawWord);
        let target: string = '';
        if (dims.indexOf('速度') >= 0 && wordsOf('速度', vocab).indexOf(canonicalPromptWord('速度', rawWord)) >= 0) {
          target = '速度';
        } else if (dims.indexOf('主题') >= 0 && wordsOf('主题', vocab).indexOf(word) >= 0) {
          target = '主题';
        }
        if (target.length === 0) {
          continue;
        }
        const canonical: string = canonicalPromptWord(target, rawWord);
        const existing: string[] | undefined = perDim.dims[target];
        const list: string[] = existing === undefined ? [] : existing;
        const max: number = promptRuleOf(target).max;
        if (list.indexOf(canonical) < 0 && list.length < max) {
          list.push(canonical);
        }
        perDim.dims[target] = list;
      }
    }
    for (const dim of dims) {
      const words: string[] | undefined = perDim.dims[dim];
      if (words === undefined) {
        continue;
      }
      for (const word of words) {
        pushUnique(result, dim + ':' + word);
      }
    }
    // 旧格式兼容：没有结构化字段时读扁平 tags
    if (result.length === 0) {
      const flat: Object | undefined = item['tags'];
      if (flat !== undefined && Array.isArray(flat)) {
        for (const v of flat as Object[]) {
          const tag: string = String(v).trim();
          if (tag.length === 0) {
            continue;
          }
          const cut: number = tag.indexOf(':');
          if (cut > 0) {
            const dim: string = tag.substring(0, cut);
            if (dims.indexOf(dim) < 0) {
              continue;
            }
            const rule: PromptDimRule = promptRuleOf(dim);
            const list: string[] = normalizeDimWords(dim, [tag.substring(cut + 1)], rule.max, wordsOf(dim, vocab));
            for (const word of list) {
              pushUnique(result, dim + ':' + word);
            }
            continue;
          }
          let matchedDim: string = '';
          let matchedWord: string = '';
          for (const dim of dims) {
            const word: string = canonicalPromptWord(dim, tag);
            if (word.length > 0 && wordsOf(dim, vocab).indexOf(word) >= 0) {
              matchedDim = dim;
              matchedWord = word;
              break;
            }
          }
          if (matchedDim.length > 0) {
            pushUnique(result, matchedDim + ':' + matchedWord);
          } else {
            // 词表外的旧词原样保留，交给 TagService 的标签库/别名继续处理
            pushUnique(result, tag);
          }
        }
      }
    }
    out[idx] = result;
  }
  return out;
}

/** 还缺哪些维度（任一标签带 `维度:` 前缀即算该维度已给） */
export function missingDimsOf(tags: string[], dims: string[]): string[] {
  const out: string[] = [];
  for (const dim of dims) {
    const prefix: string = dim + ':';
    let found: boolean = false;
    for (const tag of tags) {
      if (tag.indexOf(prefix) === 0 && tag.length > prefix.length) {
        found = true;
        break;
      }
    }
    if (!found) {
      out.push(dim);
    }
  }
  return out;
}

/** 仍缺的维度用「未知」填上，保证返回结构与配额完整 */
export function fillMissingWithUnknown(tags: string[], dims: string[]): string[] {
  const out: string[] = tags.slice();
  for (const dim of missingDimsOf(tags, dims)) {
    pushUnique(out, dim + ':未知');
  }
  return out;
}
