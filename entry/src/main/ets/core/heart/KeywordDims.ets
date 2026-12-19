/**
 * 关键词维度化（纯函数，不碰 IO）
 *
 * 把「粤语经典 / 港乐情歌 / 怀旧金曲」这类平铺关键词拆成
 * 语言 / 年代 / 风格 / 情绪 / 速度 / 场景，并在匹配时按维度去重：
 * 同一维度只计一次，避免粤语、港乐、怀旧互相重复加权。
 */

export const KEYWORD_DIM_LANGUAGE: string = '语种';
export const KEYWORD_DIM_ERA: string = '年代';
export const KEYWORD_DIM_STYLE: string = '风格';
export const KEYWORD_DIM_MOOD: string = '情绪';
export const KEYWORD_DIM_TEMPO: string = '速度';
export const KEYWORD_DIM_SCENE: string = '场景';

export interface KeywordDim {
  dim: string;
  value: string;
}

const DIM_WEIGHT: Record<string, number> = {
  '语种': 1.0,
  '风格': 1.0,
  '年代': 0.6,
  '情绪': 0.6,
  '速度': 0.4,
  '场景': 0.5,
};

const ALIASES: Record<string, Record<string, string[]>> = {
  '语种': {
    '粤语': ['粤语', '广东话', '港乐', '粤语歌'],
    '华语': ['华语', '国语', '普通话', '中文'],
    '欧美': ['欧美', '英语', '英文'],
    '日语': ['日语', '日文'],
    '韩语': ['韩语', '韩文'],
    '纯音乐': ['纯音乐', '器乐'],
  },
  '年代': {
    '70年代': ['70年代', '70s', '七十年代'],
    '80年代': ['80年代', '80s', '八十年代'],
    '90年代': ['90年代', '90s', '九十年代'],
    '00年代': ['00年代', '00s', '2000年代', '2000s'],
    '10年代': ['10年代', '10s', '2010年代', '2010s'],
    '经典': ['经典', '老歌'],
  },
  '风格': {
    '古风': ['古风', '国风', '古韵', '中国风'],
    '戏曲': ['戏曲', '戏腔', '京剧', '越剧', '昆曲'],
    '港乐': ['港乐', '港台'],
    '抒情': ['抒情', '抒情歌'],
    '流行': ['流行', 'pop'],
    '摇滚': ['摇滚', 'rock', '乐队'],
    '民谣': ['民谣', 'folk'],
    '民乐': ['民乐', '民族', '古筝', '琵琶', '二胡'],
    '影视原声': ['影视原声', '影视', 'ost'],
    '情歌': ['情歌'],
    '纯音乐': ['纯音乐', '轻音乐', 'bgm'],
    '电子': ['电子', 'edm', '电音'],
    '说唱': ['说唱', 'rap'],
    '爵士': ['爵士', 'jazz'],
    'ACG': ['acg', '动漫', '二次元'],
    '儿歌': ['儿歌', '童谣'],
  },
  '情绪': {
    '伤感': ['伤感', '悲伤', '难过', '伤心', '失恋', '忧郁'],
    '柔情': ['柔情', '温柔', '抒情', '情歌'],
    '怀旧': ['怀旧', '复古', '回忆', '老歌'],
    '治愈': ['治愈', '温暖', '轻松', '舒缓'],
    '安静': ['安静', '宁静', '静谧'],
    '空灵': ['空灵', '唯美', '仙气'],
    '清冷': ['清冷', '冷清'],
    '燃': ['燃', '热血', '激情'],
    '快乐': ['快乐', '欢快', '开心'],
    '孤独': ['孤独', '寂寞'],
    '思念': ['思念', '想念'],
  },
  '速度': {
    '慢': ['慢歌', '慢板', '慢节奏', '抒情慢歌', '舒缓'],
    '快': ['快歌', '快节奏', '舞曲', '动感'],
  },
  '场景': {
    '夜晚': ['夜晚', '深夜', '夜里', '晚安', '晚上'],
    '清晨': ['清晨', '早晨', '早上'],
    '通勤': ['通勤', '开车', '上班', '路上'],
    '运动': ['运动', '跑步', '健身'],
    '睡前': ['睡前', '助眠', '睡觉'],
    '雨天': ['雨天', '下雨'],
    '咖啡': ['咖啡', '午后'],
    '旅行': ['旅行', '旅途'],
    '独处': ['独处', '独白', '一个人'],
  },
};

function hasDimension(dim: string): boolean {
  return ALIASES[dim] !== undefined;
}

function canonicalValue(dim: string, value: string): string {
  const map: Record<string, string[]> | undefined = ALIASES[dim];
  if (map === undefined) {
    return value;
  }
  const lower: string = value.toLowerCase();
  const canonical: string[] = Object.keys(map);
  for (const key of canonical) {
    const words: string[] = map[key];
    if (lower === key.toLowerCase()) {
      return key;
    }
    for (const word of words) {
      if (lower === word.toLowerCase()) {
        return key;
      }
    }
  }
  return value;
}

/** 把一段原文（关键词或标签值）映射到某维度的规范值；没命中返回空串 */
function matchValue(dim: string, text: string): string {
  const map: Record<string, string[]> | undefined = ALIASES[dim];
  if (map === undefined || text.length === 0) {
    return '';
  }
  const lower: string = text.toLowerCase();
  const keys: string[] = Object.keys(map);
  for (const key of keys) {
    const words: string[] = map[key];
    if (lower.indexOf(key.toLowerCase()) >= 0) {
      return key;
    }
    for (const word of words) {
      if (lower.indexOf(word.toLowerCase()) >= 0) {
        return key;
      }
    }
  }
  return '';
}

/** 一个关键词可能落到多个维度（例如「国风戏腔」= 古风 + 戏曲） */
export function parseKeywordDims(words: string[]): KeywordDim[] {
  const out: KeywordDim[] = [];
  const seen: Set<string> = new Set<string>();
  const dims: string[] = Object.keys(ALIASES);
  for (const word of words) {
    if (word.length === 0) {
      continue;
    }
    for (const dim of dims) {
      const value: string = matchValue(dim, word);
      if (value.length === 0) {
        continue;
      }
      const key: string = dim + ':' + value;
      if (seen.has(key)) {
        continue;
      }
      seen.add(key);
      out.push({ dim: dim, value: value });
    }
  }
  return out;
}

/**
 * 标签规范化：旧缓存里既有「风格:古风」，也有模型返的无前缀「古风」。
 * 能识别的统一成「维度:值」，识别不了的保留原样。
 */
export function normalizeTag(tag: string): string {
  const raw: string = tag.trim();
  const colon: number = raw.indexOf(':');
  if (colon > 0) {
    const dim: string = raw.substring(0, colon);
    const value: string = raw.substring(colon + 1);
    if (hasDimension(dim)) {
      return dim + ':' + canonicalValue(dim, value);
    }
    return raw;
  }
  const dims: string[] = Object.keys(ALIASES);
  for (const dim of dims) {
    const value: string = matchValue(dim, raw);
    if (value.length > 0) {
      return dim + ':' + value;
    }
  }
  return raw;
}

/**
 * 用一个已知维度给字段值打标签（字段本身可能没前缀，也可能是别名写法）
 *
 * 例：tagOfField('语种', '国语') → '语种:华语'；识别不了的词保留原值，
 * 不让「R&B」「J-Pop」这类库外词因为不认识就被丢掉。
 */
export function tagOfField(dim: string, value: string): string {
  const raw: string = value.trim();
  if (raw.length === 0) {
    return '';
  }
  const colon: number = raw.indexOf(':');
  if (colon > 0 && raw.substring(0, colon) === dim) {
    return dim + ':' + canonicalValue(dim, raw.substring(colon + 1));
  }
  const matched: string = matchValue(dim, raw);
  if (matched.length > 0) {
    return dim + ':' + matched;
  }
  return dim + ':' + raw;
}

/** 发行年份（可带日期）→ 年代规范值，如 1995 → 90年代；识别不了返回空串 */
export function eraOfYear(year: string): string {
  const raw: string = year.trim();
  if (raw.length < 4) {
    return '';
  }
  const n: number = parseInt(raw.substring(0, 4), 10);
  if (isNaN(n) || n < 1900 || n > 2100) {
    return '';
  }
  const mod: number = Math.floor(n / 10) * 10 % 100;
  return (mod < 10 ? '0' : '') + mod + '年代';
}

/**
 * 曲目内容字段 → 维度标签列表
 *
 * 只给平台拿得到的字段（风格 / 语种 / 年份）；没有的字段不产出标签，不猜。
 * 负向偏好的自动来源、情境模型、风味锚点都共用这一份映射。
 */
export function docDimTags(genre: string, lang: string, year: string): string[] {
  const out: string[] = [];
  const g: string = tagOfField('风格', genre);
  if (g.length > 0) {
    out.push(g);
  }
  const l: string = tagOfField('语种', lang);
  if (l.length > 0 && !out.includes(l)) {
    out.push(l);
  }
  const era: string = eraOfYear(year);
  if (era.length > 0) {
    const t: string = '年代:' + era;
    if (!out.includes(t)) {
      out.push(t);
    }
  }
  return out;
}

/** 去重：一个词如果只带来已经出现过的 维度:值，就丢掉；没有维度信息的词保留 */
export function dedupeKeywords(words: string[], count: number = 1000): string[] {
  const out: string[] = [];
  const rawSeen: Set<string> = new Set<string>();
  const dimSeen: Set<string> = new Set<string>();
  for (const word of words) {
    if (word.length === 0 || rawSeen.has(word)) {
      continue;
    }
    rawSeen.add(word);
    const dims: KeywordDim[] = parseKeywordDims([word]);
    let adds: boolean = dims.length === 0;
    for (const d of dims) {
      if (!dimSeen.has(d.dim + ':' + d.value)) {
        adds = true;
      }
    }
    if (!adds) {
      continue;
    }
    for (const d of dims) {
      dimSeen.add(d.dim + ':' + d.value);
    }
    out.push(word);
    if (out.length >= count) {
      break;
    }
  }
  return out;
}

/**
 * 供标签加权用：命中一个维度只计一次，返回 0~0.9（两位维度即可满值）。
 * metaWords 是用户自述：只补关键词没有覆盖到的维度，权重减半；同一维度不重复计。
 */
export function tagBoostByDims(tags: string[], profileWords: string[],
  metaWords: string[] = []): number {
  if ((profileWords.length === 0 && metaWords.length === 0) || tags.length === 0) {
    return 0;
  }
  const mainDims: KeywordDim[] = parseKeywordDims(profileWords);
  const metaAll: KeywordDim[] = parseKeywordDims(metaWords);
  const metaDims: KeywordDim[] = [];
  for (const m of metaAll) {
    if (!mainDims.some((d: KeywordDim): boolean => d.dim === m.dim)) {
      metaDims.push(m);
    }
  }
  if (mainDims.length === 0 && metaDims.length === 0) {
    return 0;
  }
  const matchedWeight: Map<string, number> = new Map<string, number>();
  for (const raw of tags) {
    const tag: string = normalizeTag(raw);
    const colon: number = tag.indexOf(':');
    if (colon <= 0) {
      for (const word of profileWords) {
        if (word.length >= 2 && (word.indexOf(tag) >= 0 || tag.indexOf(word) >= 0)) {
          matchedWeight.set('其他', 0.5);
          break;
        }
      }
      continue;
    }
    const dim: string = tag.substring(0, colon);
    const value: string = tag.substring(colon + 1);
    const tryMatch = (list: KeywordDim[], scale: number): boolean => {
      for (const d of list) {
        if (d.dim === dim &&
          (value === d.value || value.indexOf(d.value) >= 0 || d.value.indexOf(value) >= 0)) {
          const weight: number = (DIM_WEIGHT[dim] ?? 0.5) * scale;
          const old: number | undefined = matchedWeight.get(dim);
          if (old === undefined || weight > old) {
            matchedWeight.set(dim, weight);
          }
          return true;
        }
      }
      return false;
    };
    if (!tryMatch(mainDims, 1.0)) {
      tryMatch(metaDims, 0.5);
    }
  }
  let score: number = 0;
  matchedWeight.forEach((weight: number) => {
    score += weight;
  });
  return Math.min(1, score / 2.0) * 0.9;
}

/** 负向标签匹配：每命中一个维度计一次，返回 0~0.9，供 tagBoost 做减法 */
export function tagPenaltyByDims(tags: string[], negativeTags: string[]): number {
  if (tags.length === 0 || negativeTags.length === 0) {
    return 0;
  }
  const negatives: Set<string> = new Set<string>();
  for (const raw of negativeTags) {
    const tag: string = normalizeTag(raw);
    if (tag.length > 0) {
      negatives.add(tag);
    }
  }
  const matched: Set<string> = new Set<string>();
  for (const raw of tags) {
    const tag: string = normalizeTag(raw);
    if (!negatives.has(tag)) {
      continue;
    }
    const colon: number = tag.indexOf(':');
    if (colon > 0) {
      matched.add(tag.substring(0, colon));
    }
  }
  let score: number = 0;
  matched.forEach((dim: string) => {
    score += DIM_WEIGHT[dim] ?? 0.5;
  });
  return Math.min(1, score / 2.0) * 0.9;
}
