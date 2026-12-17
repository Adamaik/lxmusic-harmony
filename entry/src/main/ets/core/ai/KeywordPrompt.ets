/**
 * 建池关键词：画像统计 + 受控提示词 + 输出校验（纯函数，不碰 IO）
 *
 * 2026-12 修订要点：
 *   1. 长期 = 全部历史上「听满 30 秒」的播放次数；近期 = 最近 N 次播放，
 *      近期严格是长期记录的子集，同一个单位、同一个口径，重复播放会自然计频；
 *   2. 统计按维度分开、维度内用 IDF + 频次平方根降权，并标出维度覆盖率，
 *      语种/年代/场景等稀缺维度不再被「流行/伤感」挤出提示词；
 *   3. 常听艺人带次数、近期次数、代表标签；最近重复播放的歌名按题目归并计频，
 *      这些歌的标签已经计入近期标签统计；
 *   4. 自述单独标为「元偏好」，并为「自述提到但行为很少」的词生成冲突说明；
 *   5. 模型只从受控维度词表选**单维度词**，逐词输出 dimension/source/weight；
 *      不再让模型造「粤语情歌 / 伤感慢歌」之类的检索短语，组合交给下游；
 *   6. 解析后校验受控词表、本地命中、同词根、泛词上限、负向排除与配额；
 *      不合格的词丢弃，缺项用画像 Top 单维度词补齐，不需要二次问模型。
 *
 * 这里不依赖 @kit.*，Node 回归测试可直接转译运行。
 */

/** 维度词总数目标区间 */
export const KEYWORD_MIN_DIM_WORDS: number = 6;
export const KEYWORD_MAX_DIM_WORDS: number = 10;
const KEYWORD_DIM_WORD_MAX: number = 2;
const CHANGE_THRESHOLD: number = 0.05;
const DESC_CONFLICT_SHARE: number = 0.05;
const GENERIC_WORDS: string[] = ['流行', '华语'];
const KEYWORD_SOURCES: string[] = ['长期', '近期', '自述'];

/** 一次有效播放（由 HeartRadio 从 ListenLog + TagStore 组装） */
export class KeywordPlay {
  startedAt: number = 0;
  name: string = '';
  singer: string = '';
  tags: string[] = [];

  constructor(startedAt: number, name: string, singer: string, tags: string[]) {
    this.startedAt = startedAt;
    this.name = name;
    this.singer = singer;
    this.tags = tags;
  }
}

/** 受控维度：模型只能从这里选词，解析时也按这份词表校验 */
export class KeywordDimSpec {
  key: string = '';
  words: string[] = [];

  constructor(key: string, words: string[]) {
    this.key = key;
    this.words = words;
  }
}

export const KEYWORD_DIM_SPECS: KeywordDimSpec[] = [
  new KeywordDimSpec('语种/地域',
    ['粤语', '港乐', '华语', '日语', '韩语', '欧美', '闽南语', '纯音乐', '其他']),
  new KeywordDimSpec('风格',
    ['古风', '流行', '民谣', '摇滚', '电子', '说唱', '爵士', 'R&B', '抒情', 'ACG', '戏曲', '民族', '影视原声', '儿歌']),
  new KeywordDimSpec('情绪',
    ['伤感', '怀旧', '思念', '柔情', '治愈', '燃', '安静', '快乐', '孤独', '浪漫', '励志']),
  new KeywordDimSpec('场景',
    ['夜晚', '通勤', '运动', '睡前', '咖啡', '旅行', '独处', '开车', '雨天', '聚会', '清晨']),
  new KeywordDimSpec('速度', ['慢歌', '中速', '快歌']),
  new KeywordDimSpec('年代',
    ['50年代', '60年代', '70年代', '80年代', '90年代', '00年代', '10年代', '20年代'])
];

/** 画像统计里出现的标签维度顺序 */
const PROFILE_DIM_ORDER: string[] = ['语种', '风格', '情绪', '场景', '速度', '年代'];

export class DimWordStat {
  dim: string = '';
  word: string = '';
  count: number = 0;
  weight: number = 0;
  share: number = 0;

  constructor(dim: string, word: string, count: number, weight: number, share: number) {
    this.dim = dim;
    this.word = word;
    this.count = count;
    this.weight = weight;
    this.share = share;
  }
}

export class DimProfile {
  dim: string = '';
  longTagged: number = 0;
  recentTagged: number = 0;
  longWords: DimWordStat[] = [];
  recentWords: DimWordStat[] = [];

  constructor(dim: string) {
    this.dim = dim;
  }
}

export class ArtistRoleStat {
  name: string = '';
  plays: number = 0;
  recentPlays: number = 0;
  role: string = '';

  constructor(name: string, plays: number, recentPlays: number, role: string) {
    this.name = name;
    this.plays = plays;
    this.recentPlays = recentPlays;
    this.role = role;
  }
}

export class TitlePlayStat {
  name: string = '';
  count: number = 0;
  singer: string = '';

  constructor(name: string, count: number, singer: string = '') {
    this.name = name;
    this.count = count;
    this.singer = singer;
  }
}

export class DescConflict {
  term: string = '';
  dim: string = '';
  word: string = '';
  count: number = 0;
  share: number = 0;
  text: string = '';

  constructor(term: string, dim: string, word: string, count: number, share: number, text: string) {
    this.term = term;
    this.dim = dim;
    this.word = word;
    this.count = count;
    this.share = share;
    this.text = text;
  }
}

export class KeywordProfileSummary {
  unit: string = '播放次数';
  longPlays: number = 0;
  recentPlays: number = 0;
  recentWindow: number = 0;
  dims: DimProfile[] = [];
  artists: ArtistRoleStat[] = [];
  titles: TitlePlayStat[] = [];
  /** 长期代表曲目（仅辅助推断用，最多 10 首） */
  longTracks: TitlePlayStat[] = [];
  desc: string = '';
  conflicts: DescConflict[] = [];
  /** 用户明确排除的标签（NegativeTags 的 `维度:词` 形式） */
  avoidTags: string[] = [];

  constructor(unit: string, longPlays: number, recentPlays: number, recentWindow: number) {
    this.unit = unit;
    this.longPlays = longPlays;
    this.recentPlays = recentPlays;
    this.recentWindow = recentWindow;
  }
}

/** 一个可选中的建池关键词（单词 + 维度 + 来源 + 建议权重） */
export class KeywordItem {
  word: string = '';
  dimension: string = '';
  source: string = '';
  weight: number = 0;

  constructor(word: string, dimension: string, source: string, weight: number) {
    this.word = word;
    this.dimension = dimension;
    this.source = source;
    this.weight = weight;
  }
}

export class KeywordSelection {
  dimensions: Record<string, string[]> = {};
  /** 单维度词列表：下游检索直接搜这些词，组合与配额由下游决定 */
  keywords: string[] = [];
  items: KeywordItem[] = [];
}

/** 规则候选：每维最多 3 个、全局最多 18 个；weight 为维度内归一化值 */
export class KeywordCandidate {
  word: string = '';
  dimension: string = '';
  weight: number = 0;
  count: number = 0;

  constructor(word: string, dimension: string, weight: number, count: number) {
    this.word = word;
    this.dimension = dimension;
    this.weight = weight;
    this.count = count;
  }
}

/** 每维候选数 */
export const KEYWORD_CANDIDATE_PER_DIM: number = 3;
/** 全局候选上限 */
export const KEYWORD_CANDIDATE_MAX: number = 18;

/** 维度内按 IDF + 频次平方根排序：既看命中多少，也压一压压倒性的泛标签 */
function statWeight(count: number, total: number): number {
  if (count <= 0 || total <= 0) {
    return 0;
  }
  return Math.sqrt(count) * (Math.log((total + 1) / (count + 1)) + 1);
}

function queryDimOfWord(word: string): string {
  for (const spec of KEYWORD_DIM_SPECS) {
    if (spec.words.indexOf(word) >= 0) {
      return spec.key;
    }
  }
  return '';
}

/** 模型/画像里常见的别名 → 受控词表里的规范词；返回空串表示不属于该维度 */
export function canonicalQueryWord(dimKey: string, raw: string): string {
  const word: string = raw.trim();
  if (word.length === 0) {
    return '';
  }
  if (dimKey === '语种/地域') {
    if (word === '国语' || word === '普通话' || word === '中文' || word === '国语歌') {
      return '华语';
    }
    if (word === '粤语歌' || word === '广东话') {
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
    if (word === '器乐' || word === '轻音乐') {
      return '纯音乐';
    }
    return word;
  }
  if (dimKey === '风格') {
    if (word === '国风' || word === '中国风') {
      return '古风';
    }
    if (word === '嘻哈') {
      return '说唱';
    }
    return word;
  }
  if (dimKey === '情绪') {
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
    if (word === '温柔') {
      return '柔情';
    }
    return word;
  }
  if (dimKey === '场景') {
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
  if (dimKey === '速度') {
    if (word === '慢' || word === '慢板' || word === '慢节奏') {
      return '慢歌';
    }
    if (word === '中板' || word === '中速歌') {
      return '中速';
    }
    if (word === '快' || word === '快板' || word === '快节奏') {
      return '快歌';
    }
    return word;
  }
  if (dimKey === '年代') {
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
  return word;
}

/** 任意维度的词 → 受控规范词（找不到返回空串） */
function canonicalBaseWord(raw: string): string {
  for (const spec of KEYWORD_DIM_SPECS) {
    const word: string = canonicalQueryWord(spec.key, raw);
    if (word.length > 0 && spec.words.indexOf(word) >= 0) {
      return word;
    }
  }
  return '';
}

/** 受控词 → 对应标签键（用于检查本地画像命中） */
function tagKeysOfQueryWord(queryDim: string, word: string): string[] {
  if (queryDim === '语种/地域') {
    if (word === '港乐') {
      return ['风格:港乐'];
    }
    if (word === '纯音乐') {
      return ['语种:纯音乐', '风格:纯音乐'];
    }
    return ['语种:' + word];
  }
  if (queryDim === '情绪') {
    if (word === '柔情') {
      return ['情绪:柔情', '情绪:思念', '情绪:伤感', '情绪:治愈', '情绪:浪漫', '情绪:安静', '情绪:温柔'];
    }
    return ['情绪:' + word];
  }
  if (queryDim === '风格') {
    return ['风格:' + word];
  }
  if (queryDim === '场景') {
    return ['场景:' + word];
  }
  if (queryDim === '速度') {
    return ['速度:' + word];
  }
  if (queryDim === '年代') {
    return ['年代:' + word];
  }
  return [];
}

function tagKeysOfQueryWordUnambiguous(word: string): string[] {
  const dim: string = queryDimOfWord(word);
  return dim.length > 0 ? tagKeysOfQueryWord(dim, word) : [];
}

function tagCountInProfile(summary: KeywordProfileSummary, tagKey: string): number {
  const cut: number = tagKey.indexOf(':');
  if (cut <= 0) {
    return 0;
  }
  const dim: string = tagKey.substring(0, cut);
  const word: string = tagKey.substring(cut + 1);
  for (const dp of summary.dims) {
    if (dp.dim !== dim) {
      continue;
    }
    for (const st of dp.longWords) {
      if (st.word === word) {
        return st.count;
      }
    }
  }
  return 0;
}

function tagWeightInProfile(summary: KeywordProfileSummary, tagKey: string): number {
  const cut: number = tagKey.indexOf(':');
  if (cut <= 0) {
    return 0;
  }
  const dim: string = tagKey.substring(0, cut);
  const word: string = tagKey.substring(cut + 1);
  for (const dp of summary.dims) {
    if (dp.dim !== dim) {
      continue;
    }
    for (const st of dp.longWords) {
      if (st.word === word) {
        return st.weight;
      }
    }
  }
  return 0;
}

function wordHitCount(summary: KeywordProfileSummary, word: string): number {
  const keys: string[] = tagKeysOfQueryWordUnambiguous(word);
  let max: number = 0;
  for (const key of keys) {
    const n: number = tagCountInProfile(summary, key);
    if (n > max) {
      max = n;
    }
  }
  return max;
}

function wordWeight(summary: KeywordProfileSummary, word: string): number {
  const keys: string[] = tagKeysOfQueryWordUnambiguous(word);
  let max: number = 0;
  for (const key of keys) {
    const w: number = tagWeightInProfile(summary, key);
    if (w > max) {
      max = w;
    }
  }
  return max;
}

function wordRecentHitCount(summary: KeywordProfileSummary, word: string): number {
  const keys: string[] = tagKeysOfQueryWordUnambiguous(word);
  let max: number = 0;
  for (const key of keys) {
    const cut: number = key.indexOf(':');
    if (cut <= 0) {
      continue;
    }
    const dim: string = key.substring(0, cut);
    const tagWord: string = key.substring(cut + 1);
    for (const dp of summary.dims) {
      if (dp.dim !== dim) {
        continue;
      }
      for (const st of dp.recentWords) {
        if (st.word === tagWord && st.count > max) {
          max = st.count;
        }
      }
    }
  }
  return max;
}

function descMentionsWord(summary: KeywordProfileSummary, word: string): boolean {
  if (summary.desc.trim().length === 0) {
    return false;
  }
  for (const item of descTerms()) {
    if (item.word === word && summary.desc.indexOf(item.term) >= 0) {
      return true;
    }
  }
  return false;
}

/** NegativeTags 的 `维度:词` → 本模块的受控查询词 */
function avoidQueryWords(tags: string[]): string[] {
  const out: string[] = [];
  for (const raw of tags) {
    const cut: number = raw.indexOf(':');
    if (cut <= 0) {
      continue;
    }
    const dim: string = raw.substring(0, cut);
    const word: string = raw.substring(cut + 1);
    let queryDim: string = '';
    if (dim === '语种') {
      queryDim = '语种/地域';
    } else if (dim === '风格' || dim === '情绪' || dim === '场景' || dim === '速度' || dim === '年代') {
      queryDim = dim;
    }
    if (queryDim.length === 0) {
      continue;
    }
    if (dim === '风格' && word === '港乐') {
      if (out.indexOf('港乐') < 0) {
        out.push('港乐');
      }
      continue;
    }
    let canonical: string = canonicalQueryWord(queryDim, word);
    if (canonical.length > 0 && queryDimOfWord(canonical) === queryDim && out.indexOf(canonical) < 0) {
      out.push(canonical);
    }
  }
  return out;
}

function hasTagEvidence(summary: KeywordProfileSummary): boolean {
  for (const dp of summary.dims) {
    if (dp.longWords.length > 0) {
      return true;
    }
  }
  return false;
}

/** 某维度在一批播放里的标签词统计 */
function tagStatsOf(plays: KeywordPlay[], dim: string, total: number): DimWordStat[] {
  const counts: Map<string, number> = new Map<string, number>();
  const prefix: string = dim + ':';
  for (const play of plays) {
    const seen: Set<string> = new Set<string>();
    for (const tag of play.tags) {
      if (tag.indexOf(prefix) !== 0) {
        continue;
      }
      const word: string = tag.substring(prefix.length).trim();
      if (word.length === 0 || seen.has(word)) {
        continue;
      }
      seen.add(word);
      counts.set(word, (counts.get(word) ?? 0) + 1);
    }
  }
  const out: DimWordStat[] = [];
  counts.forEach((count: number, word: string) => {
    out.push(new DimWordStat(dim, word, count, statWeight(count, total), total > 0 ? count / total : 0));
  });
  out.sort((a: DimWordStat, b: DimWordStat) => {
    if (b.weight !== a.weight) {
      return b.weight - a.weight;
    }
    if (b.count !== a.count) {
      return b.count - a.count;
    }
    return a.word < b.word ? -1 : (a.word > b.word ? 1 : 0);
  });
  return out;
}

function taggedPlayCount(plays: KeywordPlay[], dim: string): number {
  const prefix: string = dim + ':';
  let n: number = 0;
  for (const play of plays) {
    for (const tag of play.tags) {
      if (tag.indexOf(prefix) === 0 && tag.length > prefix.length) {
        n += 1;
        break;
      }
    }
  }
  return n;
}

function splitSinger(singer: string): string[] {
  const out: string[] = [];
  const parts: string[] = singer.split(/[、,，\/&]/);
  for (const raw of parts) {
    const name: string = raw.trim();
    if (name.length > 0 && out.indexOf(name) < 0) {
      out.push(name);
    }
  }
  return out;
}

class ArtistAccum {
  name: string = '';
  plays: number = 0;
  recentPlays: number = 0;
  tags: Map<string, number> = new Map<string, number>();

  constructor(name: string) {
    this.name = name;
  }
}

function roleOfArtist(acc: ArtistAccum): string {
  const roleDims: string[] = ['语种', '风格', '情绪', '年代'];
  const parts: string[] = [];
  for (const dim of roleDims) {
    const prefix: string = dim + ':';
    let bestWord: string = '';
    let bestCount: number = 0;
    acc.tags.forEach((count: number, tag: string) => {
      if (tag.indexOf(prefix) !== 0) {
        return;
      }
      if (count > bestCount) {
        bestCount = count;
        bestWord = tag.substring(prefix.length);
      }
    });
    if (bestWord.length > 0 && acc.plays > 0 && bestCount / acc.plays >= 0.25) {
      parts.push(dim + ':' + bestWord);
      if (parts.length >= 2) {
        break;
      }
    }
  }
  return parts.join('、');
}

function buildArtists(plays: KeywordPlay[], recentCount: number): ArtistRoleStat[] {
  const map: Map<string, ArtistAccum> = new Map<string, ArtistAccum>();
  for (let i = 0; i < plays.length; i++) {
    const play: KeywordPlay = plays[i];
    const recent: boolean = i < recentCount;
    for (const name of splitSinger(play.singer)) {
      let acc: ArtistAccum | undefined = map.get(name);
      if (acc === undefined) {
        acc = new ArtistAccum(name);
        map.set(name, acc);
      }
      acc.plays += 1;
      if (recent) {
        acc.recentPlays += 1;
      }
      for (const tag of play.tags) {
        acc.tags.set(tag, (acc.tags.get(tag) ?? 0) + 1);
      }
    }
  }
  const list: ArtistRoleStat[] = [];
  map.forEach((acc: ArtistAccum) => {
    list.push(new ArtistRoleStat(acc.name, acc.plays, acc.recentPlays, roleOfArtist(acc)));
  });
  list.sort((a: ArtistRoleStat, b: ArtistRoleStat) => {
    if (b.plays !== a.plays) {
      return b.plays - a.plays;
    }
    if (b.recentPlays !== a.recentPlays) {
      return b.recentPlays - a.recentPlays;
    }
    return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
  });
  return list.slice(0, 6);
}

function looseTitleKey(name: string): string {
  return name.toLowerCase()
    .replace(/[（(\[【][^）)\]】]*[）)\]】]/g, ' ')
    .replace(/[\s\-_.·]/g, '');
}

function buildRecentTitles(plays: KeywordPlay[], recentCount: number, limit: number = 8): TitlePlayStat[] {
  const map: Map<string, TitlePlayStat> = new Map<string, TitlePlayStat>();
  for (let i = 0; i < recentCount && i < plays.length; i++) {
    const play: KeywordPlay = plays[i];
    const key: string = looseTitleKey(play.name);
    if (key.length === 0) {
      continue;
    }
    const existing: TitlePlayStat | undefined = map.get(key);
    if (existing === undefined) {
      map.set(key, new TitlePlayStat(play.name, 1, play.singer));
    } else {
      existing.count += 1;
      if (existing.singer.length === 0) {
        existing.singer = play.singer;
      }
      // 版本名尽量取更短的原名（去掉 (Live)/(伴奏) 这类长写法）
      if (play.name.length > 0 && play.name.length < existing.name.length) {
        existing.name = play.name;
      }
    }
  }
  const list: TitlePlayStat[] = [];
  map.forEach((stat: TitlePlayStat) => {
    list.push(stat);
  });
  list.sort((a: TitlePlayStat, b: TitlePlayStat) => {
    if (b.count !== a.count) {
      return b.count - a.count;
    }
    return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
  });
  return list.slice(0, limit);
}

class DescTerm {
  term: string = '';
  dim: string = '';
  word: string = '';

  constructor(term: string, dim: string, word: string) {
    this.term = term;
    this.dim = dim;
    this.word = word;
  }
}

const DESC_ALIASES: string[][] = [
  ['国语', '华语', '语种/地域'], ['普通话', '华语', '语种/地域'], ['中文', '华语', '语种/地域'],
  ['粤语歌', '粤语', '语种/地域'], ['广东话', '粤语', '语种/地域'],
  ['英语', '欧美', '语种/地域'], ['英文', '欧美', '语种/地域'],
  ['日语歌', '日语', '语种/地域'], ['韩语歌', '韩语', '语种/地域'],
  ['国风', '古风', '风格'], ['中国风', '古风', '风格'], ['嘻哈', '说唱', '风格'],
  ['驾车', '开车', '场景'], ['自驾', '开车', '场景'], ['驾驶', '开车', '场景'],
  ['深夜', '夜晚', '场景'], ['咖啡馆', '咖啡', '场景'], ['咖啡店', '咖啡', '场景'],
  ['助眠', '睡前', '场景'], ['跑步', '运动', '场景'], ['健身', '运动', '场景'],
  ['热血', '燃', '情绪'], ['清新', '安静', '情绪'], ['悲伤', '伤感', '情绪'],
  ['伤心', '伤感', '情绪'], ['难过', '伤感', '情绪'], ['开心', '快乐', '情绪'],
  ['欢快', '快乐', '情绪'], ['温暖', '治愈', '情绪'], ['温柔', '柔情', '情绪'],
  ['慢板', '慢歌', '速度'], ['快板', '快歌', '速度']
];

function descTerms(): DescTerm[] {
  const out: DescTerm[] = [];
  for (const spec of KEYWORD_DIM_SPECS) {
    for (const word of spec.words) {
      out.push(new DescTerm(word, spec.key, word));
    }
  }
  for (const alias of DESC_ALIASES) {
    out.push(new DescTerm(alias[0], alias[2], alias[1]));
  }
  // 长词先匹配，避免「国语歌」被「国语」截出重复项
  out.sort((a: DescTerm, b: DescTerm) => b.term.length - a.term.length);
  return out;
}

function buildDescConflicts(summary: KeywordProfileSummary): DescConflict[] {
  const out: DescConflict[] = [];
  const seen: Set<string> = new Set<string>();
  const desc: string = summary.desc;
  if (desc.trim().length === 0 || summary.longPlays <= 0) {
    return out;
  }
  if (!hasTagEvidence(summary)) {
    return out;
  }
  for (const item of descTerms()) {
    if (desc.indexOf(item.term) < 0) {
      continue;
    }
    const key: string = item.dim + ':' + item.word;
    if (seen.has(key)) {
      continue;
    }
    const hits: number = wordHitCount(summary, item.word);
    const share: number = hits / summary.longPlays;
    if (hits > 0 && share >= DESC_CONFLICT_SHARE) {
      continue;
    }
    seen.add(key);
    const pct: string = (share * 100).toFixed(1) + '%';
    const text: string = hits === 0
      ? '自述提到「' + item.term + '」，但行为数据里没有对应标签；不要据此扩写多个词，最多在可检索范围内保留 1 个'
      : '自述提到「' + item.term + '」，但行为中仅 ' + hits + ' 次（' + pct + '，低于 5%）；最多保留 1 个相关词，其余以行为高频为主';
    out.push(new DescConflict(item.term, item.dim, item.word, hits, share, text));
  }
  return out;
}

/** 汇总画像统计（plays 需按新→旧排序；近期取前 recentWindow 条） */
export function summarizeKeywordProfile(plays: KeywordPlay[], recentWindow: number,
  desc: string, unit: string = '播放次数', avoidTags: string[] = []): KeywordProfileSummary {
  const recentCount: number = recentWindow > 0 ? Math.min(plays.length, recentWindow) : 0;
  const recentPlays: KeywordPlay[] = plays.slice(0, recentCount);
  const summary: KeywordProfileSummary = new KeywordProfileSummary(unit, plays.length, recentCount, recentWindow);
  for (const dim of PROFILE_DIM_ORDER) {
    const dp: DimProfile = new DimProfile(dim);
    dp.longTagged = taggedPlayCount(plays, dim);
    dp.recentTagged = taggedPlayCount(recentPlays, dim);
    dp.longWords = tagStatsOf(plays, dim, plays.length);
    dp.recentWords = recentCount > 0 ? tagStatsOf(recentPlays, dim, recentCount) : [];
    summary.dims.push(dp);
  }
  summary.artists = buildArtists(plays, recentCount);
  summary.titles = buildRecentTitles(plays, recentCount);
  summary.longTracks = buildRecentTitles(plays, plays.length, 10);
  summary.desc = desc;
  summary.avoidTags = avoidTags.slice();
  summary.conflicts = buildDescConflicts(summary);
  return summary;
}

function formatStats(stats: DimWordStat[], limit: number): string {
  const parts: string[] = [];
  for (let i = 0; i < stats.length && i < limit; i++) {
    parts.push(stats[i].word + '×' + stats[i].count);
  }
  return parts.join('、');
}

function shareOf(stats: DimWordStat[], word: string): number {
  for (const st of stats) {
    if (st.word === word) {
      return st.share;
    }
  }
  return 0;
}

/** 计算长期/近期占比差，>=5 个百分点才写进提示词，给模型一个可执行的阈值 */
function describeRecentChanges(summary: KeywordProfileSummary): string[] {
  const out: string[] = [];
  if (summary.longPlays <= 0 || summary.recentPlays <= 0) {
    return out;
  }
  for (const dp of summary.dims) {
    const words: string[] = [];
    for (const st of dp.longWords) {
      if (words.indexOf(st.word) < 0) {
        words.push(st.word);
      }
    }
    for (const st of dp.recentWords) {
      if (words.indexOf(st.word) < 0) {
        words.push(st.word);
      }
    }
    const changes: string[] = [];
    for (const word of words) {
      const delta: number = shareOf(dp.recentWords, word) - shareOf(dp.longWords, word);
      if (Math.abs(delta) < CHANGE_THRESHOLD) {
        continue;
      }
      const sign: string = delta > 0 ? '+' : '';
      changes.push(word + ' ' + sign + Math.round(delta * 100) + '%');
    }
    if (changes.length > 0) {
      out.push(dp.dim + '：' + changes.join('、'));
    }
  }
  return out;
}

function formatDimLines(summary: KeywordProfileSummary, recent: boolean): string {
  let text: string = '';
  for (const dp of summary.dims) {
    const stats: DimWordStat[] = recent ? dp.recentWords : dp.longWords;
    if (stats.length === 0) {
      continue;
    }
    const tagged: number = recent ? dp.recentTagged : dp.longTagged;
    const total: number = recent ? summary.recentPlays : summary.longPlays;
    const coverage: number = total > 0 ? tagged / total : 0;
    const low: string = coverage < 0.5 ? '，覆盖偏低' : '';
    text += '- ' + dp.dim + '（覆盖 ' + tagged + '/' + total + low + '）：' + formatStats(stats, 6) + '\n';
  }
  return text;
}

function hasLowCoverage(summary: KeywordProfileSummary): boolean {
  if (summary.longPlays <= 0) {
    return false;
  }
  for (const dp of summary.dims) {
    if (dp.longTagged / summary.longPlays < 0.5) {
      return true;
    }
  }
  return false;
}

/** 输出给模型看的维度名（内部用 语种/地域，词表里写 语种） */
function dimLabelOf(key: string): string {
  return key === '语种/地域' ? '语种' : key;
}

/** 艺人角色 `语种:华语、风格:古风` → `华语/古风` */
function compactRole(role: string): string {
  if (role.length === 0) {
    return '';
  }
  const words: string[] = [];
  for (const part of role.split('、')) {
    const cut: number = part.indexOf(':');
    const word: string = cut > 0 ? part.substring(cut + 1) : part;
    if (word.length > 0 && words.indexOf(word) < 0) {
      words.push(word);
    }
  }
  return words.join('/');
}

function profileWordLine(summary: KeywordProfileSummary, recent: boolean): string {
  const parts: string[] = [];
  for (const dp of summary.dims) {
    const list: DimWordStat[] = (recent ? dp.recentWords : dp.longWords).slice();
    if (list.length === 0) {
      continue;
    }
    list.sort((a: DimWordStat, b: DimWordStat) => {
      if (b.count !== a.count) {
        return b.count - a.count;
      }
      return a.word < b.word ? -1 : (a.word > b.word ? 1 : 0);
    });
    const words: string[] = [];
    for (let i = 0; i < list.length && i < 6; i++) {
      words.push(list[i].word + list[i].count);
    }
    parts.push(dp.dim + ' ' + words.join('/'));
  }
  return parts.join('；');
}

function candidateLines(candidates: KeywordCandidate[]): string {
  let text: string = '';
  for (const spec of KEYWORD_DIM_SPECS) {
    const parts: string[] = [];
    for (const c of candidates) {
      if (c.dimension === spec.key) {
        parts.push(c.word + ':' + c.weight.toFixed(2));
      }
    }
    text += dimLabelOf(spec.key) + ':' + (parts.length > 0 ? parts.join('|') : '（无）') + '\n';
  }
  return text;
}

/** 长期/近期统计里的候选：dim 内按 sqrt(次数)*IDF 排序，权重在维度内归一化 */
class CandidateDimStat {
  word: string = '';
  count: number = 0;
  weight: number = 0;

  constructor(word: string, count: number, weight: number) {
    this.word = word;
    this.count = count;
    this.weight = weight;
  }
}

/** 按规则生成本次可交给模型的候选词（每维 ≤3、全局 ≤18） */
export function buildKeywordCandidates(summary: KeywordProfileSummary): KeywordCandidate[] {
  const avoid: string[] = avoidQueryWords(summary.avoidTags);
  const perDim: KeywordCandidate[] = [];
  for (const spec of KEYWORD_DIM_SPECS) {
    const acc: Map<string, CandidateDimStat> = new Map<string, CandidateDimStat>();
    for (const dp of summary.dims) {
      for (const st of dp.longWords) {
        const word: string = canonicalBaseWord(st.word);
        if (word.length === 0 || queryDimOfWord(word) !== spec.key) {
          continue;
        }
        if (isAvoided(avoid, word)) {
          continue;
        }
        const old: CandidateDimStat | undefined = acc.get(word);
        if (old === undefined || st.weight > old.weight) {
          acc.set(word, new CandidateDimStat(word, st.count, st.weight));
        }
      }
    }
    const list: CandidateDimStat[] = [];
    acc.forEach((st: CandidateDimStat) => {
      list.push(st);
    });
    if (list.length === 0) {
      continue;
    }
    list.sort((a: CandidateDimStat, b: CandidateDimStat) => {
      if (b.weight !== a.weight) {
        return b.weight - a.weight;
      }
      if (b.count !== a.count) {
        return b.count - a.count;
      }
      return a.word < b.word ? -1 : (a.word > b.word ? 1 : 0);
    });
    const n: number = Math.min(KEYWORD_CANDIDATE_PER_DIM, list.length);
    for (let i = 0; i < n; i++) {
      perDim.push(new KeywordCandidate(list[i].word, spec.key, list[i].weight, list[i].count));
    }
  }
  // 泛词整组最多 1 个：同时出现时保留权重高的
  let popIdx: number = -1;
  let huaIdx: number = -1;
  for (let i = 0; i < perDim.length; i++) {
    if (perDim[i].word === '流行') {
      popIdx = i;
    } else if (perDim[i].word === '华语') {
      huaIdx = i;
    }
  }
  if (popIdx >= 0 && huaIdx >= 0) {
    if (perDim[popIdx].weight >= perDim[huaIdx].weight) {
      perDim.splice(huaIdx, 1);
    } else {
      perDim.splice(popIdx, 1);
    }
  }
  // 全局上限 18：超了去掉权重最低的
  while (perDim.length > KEYWORD_CANDIDATE_MAX) {
    let lowest: number = 0;
    for (let i = 1; i < perDim.length; i++) {
      if (perDim[i].weight < perDim[lowest].weight ||
        (perDim[i].weight === perDim[lowest].weight && perDim[i].count < perDim[lowest].count)) {
        lowest = i;
      }
    }
    perDim.splice(lowest, 1);
  }
  // 维度内归一化到 0~1
  for (const spec of KEYWORD_DIM_SPECS) {
    let max: number = 0;
    for (const c of perDim) {
      if (c.dimension === spec.key && c.weight > max) {
        max = c.weight;
      }
    }
    for (const c of perDim) {
      if (c.dimension === spec.key) {
        c.weight = max > 0 ? Math.round(c.weight / max * 100) / 100 : 0.5;
      }
    }
  }
  return perDim;
}

/** 纯规则成型：每维先取 1 个，再按权重补到 10 个（每维 ≤2、泛词已限制） */
export function composeKeywordSelection(summary: KeywordProfileSummary,
  candidates: KeywordCandidate[]): KeywordSelection {
  const sorted: KeywordCandidate[] = candidates.slice();
  sorted.sort((a: KeywordCandidate, b: KeywordCandidate) => {
    if (b.weight !== a.weight) {
      return b.weight - a.weight;
    }
    if (b.count !== a.count) {
      return b.count - a.count;
    }
    return a.word < b.word ? -1 : (a.word > b.word ? 1 : 0);
  });
  const picked: KeywordCandidate[] = [];
  const dimCount: Map<string, number> = new Map<string, number>();
  const seen: Set<string> = new Set<string>();
  const add = (c: KeywordCandidate): boolean => {
    if (seen.has(c.word) || (dimCount.get(c.dimension) ?? 0) >= KEYWORD_DIM_WORD_MAX) {
      return false;
    }
    seen.add(c.word);
    dimCount.set(c.dimension, (dimCount.get(c.dimension) ?? 0) + 1);
    picked.push(c);
    return true;
  };
  for (const spec of KEYWORD_DIM_SPECS) {
    for (const c of sorted) {
      if (c.dimension === spec.key) {
        add(c);
        break;
      }
    }
  }
  for (const c of sorted) {
    if (picked.length >= KEYWORD_MAX_DIM_WORDS) {
      break;
    }
    add(c);
  }
  const selection: KeywordSelection = new KeywordSelection();
  for (const spec of KEYWORD_DIM_SPECS) {
    selection.dimensions[spec.key] = [];
  }
  const ordered: KeywordCandidate[] = [];
  for (const spec of KEYWORD_DIM_SPECS) {
    const group: KeywordCandidate[] = picked.filter((c: KeywordCandidate) => c.dimension === spec.key);
    group.sort((a: KeywordCandidate, b: KeywordCandidate) => b.weight - a.weight);
    for (const c of group) {
      ordered.push(c);
    }
  }
  for (const c of ordered) {
    const source: string = '长期';
    selection.dimensions[c.dimension].push(c.word);
    selection.keywords.push(c.word);
    selection.items.push(new KeywordItem(c.word, c.dimension, source, c.weight));
  }
  return selection;
}

function sourceRuleOf(summary: KeywordProfileSummary): string {
  const hasRecent: boolean = summary.recentPlays > 0 && summary.recentWindow > 0;
  const hasDesc: boolean = summary.desc.trim().length > 0;
  if (!hasRecent && !hasDesc) {
    return '4.本次仅有长期数据，source固定为"长期"；weight为0~1建议权重。\n';
  }
  return '4.source按证据填"长期"/"近期"/"自述"（近期=近期占比比长期高≥5个百分点；'
    + '自述=自述提到但行为占比<5%）；weight为0~1建议权重。\n';
}

/**
 * 拼建池关键词提示词（长期优先；近期/自述有数据时才自动追加）
 *
 * @param extraContext 歌单分析时放少量曲目样本；画像建池时留空
 * @param candidates 规则候选；不传时按长期画像自动生成
 */
export function buildKeywordPrompt(summary: KeywordProfileSummary, extraContext: string = '',
  candidatesIn?: KeywordCandidate[]): string {
  const candidates: KeywordCandidate[] = candidatesIn === undefined
    ? buildKeywordCandidates(summary) : candidatesIn;
  const hasRecent: boolean = summary.recentPlays > 0 && summary.recentWindow > 0;
  const hasDesc: boolean = summary.desc.trim().length > 0;
  const longOnly: boolean = !hasRecent && !hasDesc;
  let text: string = '你是音乐检索词规划器。仅依据下方' + (longOnly ? '长期画像' : '画像')
    + '，从受控词表输出「建池关键词」，禁止自由创作、解释、代码块或输出歌名歌手。\n\n';
  text += '受控词表（只能选单词，禁止拼接短语）：\n';
  for (const spec of KEYWORD_DIM_SPECS) {
    text += dimLabelOf(spec.key) + ':' + spec.words.join('|') + '\n';
  }
  text += '\n规则：\n';
  text += '1.共6-10个词，每维≤2个；泛词「流行」「华语」最多1个；同根/同义去重。\n';
  text += '2.只能选词表单维度词，禁止“古风流行”“华语怀旧”等拼接短语。\n';
  text += '3.低覆盖≠无偏好；缺证据的维度不硬补，不编造歌手/歌名类信息。\n';
  text += sourceRuleOf(summary);
  text += '5.只从下方候选词中选并排序；某维度无候选时，才可依据少量代表样本从词表补词。\n';
  text += '6.只输出一个JSON对象，无空格/换行，格式：\n';
  text += '{"k":[["古风","风格","长期",0.9]]}\n';
  text += '\n画像：\n';
  const unitShort: string = summary.unit.indexOf('首') >= 0 ? '首' : '条';
  const longLine: string = profileWordLine(summary, false);
  text += '长期' + summary.longPlays + unitShort + '（低覆盖≠无偏好）：'
    + (longLine.length > 0 ? longLine : '无标签') + '\n';
  if (hasRecent) {
    const recentLine: string = profileWordLine(summary, true);
    text += '近期' + summary.recentPlays + unitShort + '：'
      + (recentLine.length > 0 ? recentLine : '无标签') + '\n';
  }
  if (hasDesc) {
    text += '自述（元偏好）：' + summary.desc.trim() + '\n';
    if (summary.conflicts.length > 0) {
      const conflictTexts: string[] = [];
      for (const conflict of summary.conflicts) {
        conflictTexts.push(conflict.text);
      }
      text += '自述冲突：' + conflictTexts.join('；') + '\n';
    }
  }
  if (summary.artists.length > 0) {
    const parts: string[] = [];
    for (const artist of summary.artists) {
      const role: string = compactRole(artist.role);
      parts.push(artist.name + artist.plays + (role.length > 0 ? '(' + role + ')' : ''));
    }
    text += '高频艺人及代表标签：' + parts.join('；') + '\n';
  }
  if (summary.longTracks.length > 0) {
    const parts: string[] = [];
    for (const title of summary.longTracks) {
      parts.push(title.name + (title.singer.length > 0 ? '-' + title.singer : ''));
    }
    text += '代表曲目(仅辅助推断，禁输出)：' + parts.join('；') + '\n';
  }
  if (extraContext.trim().length > 0) {
    text += extraContext.trim() + '\n';
  }
  if (candidates.length > 0) {
    text += '\n候选词（规则Top3，权重维度内归一化，只能从中选；无候选维度可依少量样本补词）：\n';
    text += candidateLines(candidates);
  }
  return text;
}

function splitModelWords(text: string): string[] {
  const out: string[] = [];
  for (const part of text.split(/[、,，\/|]/)) {
    const word: string = part.trim();
    if (word.length > 0 && out.indexOf(word) < 0) {
      out.push(word);
    }
  }
  return out;
}

function readWords(value: Object | undefined): string[] {
  if (value === undefined || value === null) {
    return [];
  }
  const out: string[] = [];
  if (Array.isArray(value)) {
    for (const item of value as Object[]) {
      for (const word of splitModelWords(String(item))) {
        if (out.indexOf(word) < 0) {
          out.push(word);
        }
      }
    }
  } else {
    for (const word of splitModelWords(String(value))) {
      if (out.indexOf(word) < 0) {
        out.push(word);
      }
    }
  }
  return out;
}

function parseRawJson(text: string): Record<string, Object> | null {
  const start: number = text.indexOf('{');
  const end: number = text.lastIndexOf('}');
  if (start < 0 || end <= start) {
    return null;
  }
  const body: string = text.substring(start, end + 1);
  try {
    const raw: Object = JSON.parse(body) as Object;
    if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
      return null;
    }
    return raw as Record<string, Object>;
  } catch (e) {
    return null;
  }
}

class RawKeywordEntry {
  word: string = '';
  dimension: string = '';
  source: string = '';
  weight: number = 0;

  constructor(word: string, dimension: string, source: string, weight: number) {
    this.word = word;
    this.dimension = dimension;
    this.source = source;
    this.weight = weight;
  }
}

class RawKeywordResult {
  entries: RawKeywordEntry[] = [];
}

function asText(value: Object | undefined): string {
  if (value === undefined || value === null) {
    return '';
  }
  return String(value).trim();
}

function readRawResult(text: string): RawKeywordResult | null {
  const obj: Record<string, Object> | null = parseRawJson(text);
  if (obj === null) {
    return null;
  }
  const result: RawKeywordResult = new RawKeywordResult();
  // 新紧凑格式：{"k":[["古风","风格","长期",0.9]]}，固定索引 word/dim/source/weight
  const compactList: Object | undefined = obj['k'];
  if (Array.isArray(compactList)) {
    for (const row of compactList as Object[]) {
      if (!Array.isArray(row)) {
        continue;
      }
      const cells: Object[] = row as Object[];
      const word: string = cells.length > 0 ? asText(cells[0]) : '';
      if (word.length === 0) {
        continue;
      }
      const dimension: string = cells.length > 1 ? asText(cells[1]) : '';
      const source: string = cells.length > 2 ? asText(cells[2]) : '';
      let weight: number = 0;
      if (cells.length > 3) {
        const parsed: number = Number(cells[3]);
        if (!isNaN(parsed)) {
          weight = parsed;
        }
      }
      result.entries.push(new RawKeywordEntry(word, dimension, source, weight));
    }
  }
  const rawList: Object | undefined = obj['keywords'];
  if (result.entries.length === 0 && Array.isArray(rawList)) {
    for (const raw of rawList as Object[]) {
      if (raw === null || raw === undefined) {
        continue;
      }
      if (typeof raw === 'string') {
        result.entries.push(new RawKeywordEntry(String(raw).trim(), '', '', 0));
        continue;
      }
      if (typeof raw !== 'object') {
        continue;
      }
      const item: Record<string, Object> = raw as Record<string, Object>;
      let word: string = asText(item['word']);
      if (word.length === 0) {
        word = asText(item['关键词']);
      }
      if (word.length === 0) {
        word = asText(item['tag']);
      }
      if (word.length === 0) {
        continue;
      }
      const dimension: string = asText(item['dimension']).length > 0
        ? asText(item['dimension']) : asText(item['dim']);
      const source: string = asText(item['source']);
      let weight: number = 0;
      const weightRaw: Object | undefined = item['weight'];
      if (weightRaw !== undefined && weightRaw !== null) {
        const parsed: number = Number(weightRaw);
        if (!isNaN(parsed)) {
          weight = parsed;
        }
      }
      result.entries.push(new RawKeywordEntry(word, dimension, source, weight));
    }
  }
  // 兼容只给维度对象的老格式（没有来源/权重时按画像补）
  if (result.entries.length === 0) {
    const rawDims: Object | undefined = obj['dimensions'];
    if (rawDims !== undefined && rawDims !== null && typeof rawDims === 'object' && !Array.isArray(rawDims)) {
      const dimsObj: Record<string, Object> = rawDims as Record<string, Object>;
      for (const key of Object.keys(dimsObj)) {
        let target: string = '';
        for (const spec of KEYWORD_DIM_SPECS) {
          if (spec.key === key || (key === '语种' && spec.key === '语种/地域') ||
            (key === '地域' && spec.key === '语种/地域') || (key === '流派' && spec.key === '风格')) {
            target = spec.key;
            break;
          }
        }
        if (target.length === 0) {
          continue;
        }
        const words: string[] = readWords(dimsObj[key]);
        for (const word of words) {
          result.entries.push(new RawKeywordEntry(word, target, '', 0));
        }
      }
    }
  }
  return result;
}

function clampWeight(value: number): number {
  if (isNaN(value) || value <= 0) {
    return 0;
  }
  const clamped: number = value > 1 ? 1 : value;
  return Math.round(clamped * 100) / 100;
}

function isAvoided(avoid: string[], word: string): boolean {
  return avoid.indexOf(word) >= 0;
}

class ProfileCandidate {
  word: string = '';
  weight: number = 0;

  constructor(word: string, weight: number) {
    this.word = word;
    this.weight = weight;
  }
}

/** 从画像 Top 标签里取可补入受控维度的候选词 */
function profileCandidates(summary: KeywordProfileSummary): ProfileCandidate[] {
  const out: ProfileCandidate[] = [];
  const seen: Set<string> = new Set<string>();
  for (const dp of summary.dims) {
    for (const st of dp.longWords) {
      const word: string = canonicalBaseWord(st.word);
      if (word.length === 0 || seen.has(word)) {
        continue;
      }
      seen.add(word);
      const w: number = wordWeight(summary, word);
      out.push(new ProfileCandidate(word, w > 0 ? w : st.weight));
    }
  }
  out.sort((a: ProfileCandidate, b: ProfileCandidate) => b.weight - a.weight);
  return out;
}

/** 根据画像证据确定来源；模型声称的来源只作最后兜底 */
function resolveKeywordSource(summary: KeywordProfileSummary, word: string, claimed: string): string {
  const mentioned: boolean = descMentionsWord(summary, word);
  const longHit: number = wordHitCount(summary, word);
  const recentHit: number = wordRecentHitCount(summary, word);
  const longShare: number = summary.longPlays > 0 ? longHit / summary.longPlays : 0;
  const recentShare: number = summary.recentPlays > 0 ? recentHit / summary.recentPlays : 0;
  if (mentioned && (longHit === 0 || longShare < DESC_CONFLICT_SHARE)) {
    return '自述';
  }
  if (recentHit > 0 && summary.recentPlays > 0 && summary.longPlays > 0 &&
    recentShare - longShare >= CHANGE_THRESHOLD) {
    return '近期';
  }
  if (longHit > 0) {
    return '长期';
  }
  if (mentioned) {
    return '自述';
  }
  if (KEYWORD_SOURCES.indexOf(claimed) >= 0) {
    if (claimed === '近期' && !(summary.recentPlays > 0 && summary.recentWindow > 0)) {
      return '长期';
    }
    if (claimed === '自述' && summary.desc.trim().length === 0) {
      return '长期';
    }
    return claimed;
  }
  return '长期';
}

/**
 * 解析并校验模型输出。
 *
 * 新格式：`{"keywords":[{"word":"古风","dimension":"风格","source":"长期","weight":0.9}]}`
 * 兼容只给 `dimensions` 对象的老格式；不接收任何复合检索短语。
 *
 * @param requireHits true 时要求每个词在本机画像的标签里有命中（缺少画像数据时由调用方传 false）
 * @param candidates 规则候选：传了以后「有候选的维度」只能选候选词；
 *                   没有候选的维度才允许模型按少量样本补词
 */
export function parseKeywordResponse(text: string, summary: KeywordProfileSummary,
  requireHits: boolean = true, candidates?: KeywordCandidate[]): KeywordSelection {
  const selection: KeywordSelection = new KeywordSelection();
  const raw: RawKeywordResult | null = readRawResult(text);
  const entries: KeywordItem[] = [];
  const seen: Set<string> = new Set<string>();
  const avoid: string[] = avoidQueryWords(summary.avoidTags);
  const dimCounts: Map<string, number> = new Map<string, number>();
  const candidateList: KeywordCandidate[] = candidates === undefined ? [] : candidates;
  const candidateDims: Set<string> = new Set<string>();
  for (const c of candidateList) {
    candidateDims.add(c.dimension);
  }
  const hasCandidates: boolean = candidates !== undefined;
  const allowedByCandidates = (dim: string, word: string): boolean => {
    if (!hasCandidates) {
      return true;
    }
    let dimHasCandidates: boolean = false;
    for (const c of candidateList) {
      if (c.dimension !== dim) {
        continue;
      }
      dimHasCandidates = true;
      if (c.word === word) {
        return true;
      }
    }
    // 有候选的维度只允许候选词；无候选维度允许模型按样本从词表补词
    return !dimHasCandidates;
  };
  const candidateWeightOf = (dim: string, word: string): number => {
    for (const c of candidateList) {
      if (c.dimension === dim && c.word === word) {
        return c.weight;
      }
    }
    return 0;
  };
  let genericUsed: boolean = false;
  let selfUsed: boolean = false;

  const addWord = (rawWord: string, claimedSource: string, claimedWeight: number): void => {
    const word: string = canonicalBaseWord(rawWord);
    if (word.length === 0) {
      return;
    }
    const dim: string = queryDimOfWord(word);
    if (dim.length === 0 || seen.has(word) || isAvoided(avoid, word)) {
      return;
    }
    if (GENERIC_WORDS.indexOf(word) >= 0 && genericUsed) {
      return;
    }
    if (!allowedByCandidates(dim, word)) {
      return;
    }
    // 无候选维度允许模型按代表样本推断，不受本地命中限制；其余仍守命中校验
    const inferredUncovered: boolean = hasCandidates && !candidateDims.has(dim);
    if (requireHits && wordHitCount(summary, word) <= 0 && !inferredUncovered) {
      return;
    }
    if ((dimCounts.get(dim) ?? 0) >= KEYWORD_DIM_WORD_MAX) {
      return;
    }
    const source: string = resolveKeywordSource(summary, word, claimedSource);
    if (source === '自述' && selfUsed) {
      return;
    }
    seen.add(word);
    dimCounts.set(dim, (dimCounts.get(dim) ?? 0) + 1);
    if (GENERIC_WORDS.indexOf(word) >= 0) {
      genericUsed = true;
    }
    if (source === '自述') {
      selfUsed = true;
    }
    const fallbackWeight: number = candidateWeightOf(dim, word);
    const finalWeight: number = clampWeight(claimedWeight) > 0
      ? clampWeight(claimedWeight) : clampWeight(fallbackWeight);
    entries.push(new KeywordItem(word, dim, source, finalWeight));
  };

  if (raw !== null) {
    for (const entry of raw.entries) {
      addWord(entry.word, entry.source, entry.weight);
    }
  }
  // 模型给的词不足 6 个时，用画像 Top 标签补齐（同样经过负向/命中/配额校验）
  if (entries.length < KEYWORD_MIN_DIM_WORDS) {
    for (const cand of candidateList) {
      if (entries.length >= KEYWORD_MIN_DIM_WORDS) {
        break;
      }
      addWord(cand.word, '长期', cand.weight);
    }
    if (entries.length < KEYWORD_MIN_DIM_WORDS) {
      const fill: ProfileCandidate[] = profileCandidates(summary);
      for (const cand of fill) {
        if (entries.length >= KEYWORD_MIN_DIM_WORDS) {
          break;
        }
        if (cand.word.length === 0) {
          continue;
        }
        const source: string = resolveKeywordSource(summary, cand.word, '长期');
        addWord(cand.word, source, 0);
      }
    }
  }
  // 证据权重兜底：模型没给权重时，优先用规则候选权重，再按画像词权做维度内归一化
  let maxEvidence: number = 0;
  for (const item of entries) {
    const w: number = wordWeight(summary, item.word);
    if (w > maxEvidence) {
      maxEvidence = w;
    }
  }
  const maxByDim: Map<string, number> = new Map<string, number>();
  for (const item of entries) {
    const rawW: number = wordWeight(summary, item.word);
    if (rawW > (maxByDim.get(item.dimension) ?? 0)) {
      maxByDim.set(item.dimension, rawW);
    }
  }
  for (const item of entries) {
    if (item.weight <= 0) {
      if (maxByDim.get(item.dimension) !== undefined && (maxByDim.get(item.dimension) ?? 0) > 0) {
        item.weight = clampWeight(wordWeight(summary, item.word) / (maxByDim.get(item.dimension) ?? 1));
      } else if (maxEvidence > 0) {
        item.weight = clampWeight(wordWeight(summary, item.word) / maxEvidence);
      } else {
        item.weight = 0.5;
      }
    }
    // 自述只是元偏好：即使模型给了高权重，也只允许作为低强度偏置
    if (item.source === '自述' && item.weight > 0.3) {
      item.weight = 0.3;
    }
  }
  // 超过 10 个时去掉权重最低的（保持其余原顺序）
  while (entries.length > KEYWORD_MAX_DIM_WORDS) {
    let lowest: number = 0;
    for (let i = 1; i < entries.length; i++) {
      if (entries[i].weight < entries[lowest].weight ||
        (entries[i].weight === entries[lowest].weight && i > lowest)) {
        lowest = i;
      }
    }
    entries.splice(lowest, 1);
  }
  const dims: Record<string, string[]> = {};
  for (const spec of KEYWORD_DIM_SPECS) {
    dims[spec.key] = [];
  }
  for (const item of entries) {
    const list: string[] | undefined = dims[item.dimension];
    if (list !== undefined && list.indexOf(item.word) < 0) {
      list.push(item.word);
    }
    selection.keywords.push(item.word);
    selection.items.push(item);
  }
  selection.dimensions = dims;
  return selection;
}

/** 维度词的平铺视图（给日志/界面用） */
export function flattenKeywordSelection(selection: KeywordSelection): string[] {
  const out: string[] = [];
  for (const word of selection.keywords) {
    if (out.indexOf(word) < 0) {
      out.push(word);
    }
  }
  return out;
}
