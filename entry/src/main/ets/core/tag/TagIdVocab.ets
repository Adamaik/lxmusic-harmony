/**
 * 固定的标签 ID 词表（纯函数/常量，不碰 IO）
 *
 * 模型不再逐首重复发送中文词表和中文标签，只用数字 ID 交流；ID 必须稳定，
 * 所以每个维度有固定区间、区间内按固定顺序编号。**改词表或顺序必须同时改
 * TAG_ID_VOCAB_VERSION，并让旧的 llm 标签缓存失效**（TagService）。
 *
 * 这里也包含建池关键词用到的几个补充词（影视原声、儿歌、柔情、港乐语言），
 * 让打标与关键词可以共用同一张 ID 表。
 */

export const TAG_ID_VOCAB_VERSION: string = 'tagid-v1';

export class TagIdRange {
  dim: string;
  start: number;
  end: number;
  words: string[];

  constructor(dim: string, start: number, end: number, words: string[]) {
    this.dim = dim;
    this.start = start;
    this.end = end;
    this.words = words;
  }
}

export class TagIdEntry {
  id: number;
  dim: string;
  word: string;

  constructor(id: number, dim: string, word: string) {
    this.id = id;
    this.dim = dim;
    this.word = word;
  }
}

const TAG_ID_RANGES: TagIdRange[] = [
  new TagIdRange('风格', 1, 29, ['古风', '流行', '港乐', '民谣', '摇滚', '电子', '说唱', '爵士',
    'ACG', '戏曲', '民族', 'R&B', '抒情', '影视原声', '儿歌']),
  new TagIdRange('情绪', 30, 59, ['治愈', '伤感', '燃', '安静', '思念', '怀旧', '励志', '快乐',
    '孤独', '浪漫', '柔情']),
  new TagIdRange('语种', 60, 89, ['华语', '粤语', '闽南语', '日语', '韩语', '欧美', '纯音乐', '其他', '港乐']),
  new TagIdRange('年代', 90, 119, ['50年代', '60年代', '70年代', '80年代', '90年代', '00年代',
    '10年代', '20年代', '未知']),
  new TagIdRange('场景', 120, 149, ['夜晚', '清晨', '雨天', '通勤', '运动', '睡前', '咖啡', '旅行',
    '独处', '开车', '聚会']),
  new TagIdRange('主题', 150, 179, ['爱情', '友情', '思乡', '人生', '励志', '叙事', '未知']),
  new TagIdRange('速度', 180, 209, ['慢歌', '中速', '快歌', '未知']),
  new TagIdRange('方言', 210, 259, ['官话', '东北话', '四川话', '河南话', '陕西话', '晋语', '吴语',
    '上海话', '苏州话', '徽语', '赣语', '江西话']),
  new TagIdRange('演唱', 260, 309, ['独唱', '对唱', '男声对唱', '女声对唱', '男女声对唱', '重唱',
    '齐唱', '轮唱', '合唱', '男声合唱', '女声合唱', '混声合唱']),
  new TagIdRange('音色', 310, 359, ['气声', '假声', '沙哑', '高音', '低音', '喊叫', '人声和声',
    '情感化', '强烈', '攻击性']),
  new TagIdRange('乐器', 360, 419, ['钢琴', '电子琴', '管风琴', '手风琴', '吉他', '木吉他', '原声吉他',
    '电吉他', '古典吉他', '滑棒吉他', '小提琴', '大提琴']),
  new TagIdRange('强度', 420, 469, ['高能量', '中能量', '低能量', '激烈', '爆发', '舒缓']),
  new TagIdRange('BGM', 470, 519, ['纯背景音乐', '人声背景音乐', '无人声优先']),
  new TagIdRange('地区', 520, 569, ['华语', '欧美', '日韩', '港台', '内地', '大陆', '东南亚', '拉丁美洲']),
  new TagIdRange('版本', 570, 619, ['伴奏', '现场', '翻唱', 'Remix', '片段', '原唱']),
  new TagIdRange('时长', 620, 649, ['长曲', '短曲'])
];

function buildEntries(): TagIdEntry[] {
  const out: TagIdEntry[] = [];
  for (const range of TAG_ID_RANGES) {
    for (let i = 0; i < range.words.length; i++) {
      out.push(new TagIdEntry(range.start + i, range.dim, range.words[i]));
    }
  }
  return out;
}

const TAG_ID_ENTRIES: TagIdEntry[] = buildEntries();

/** 某维度固定的词表（顺序即 ID 顺序） */
export function tagIdWordsOf(dim: string): string[] {
  for (const range of TAG_ID_RANGES) {
    if (range.dim === dim) {
      return range.words.slice();
    }
  }
  return [];
}

/** (维度, 裸词) → ID；没有这条固定映射时返回 0 */
export function tagIdOf(dim: string, word: string): number {
  for (const range of TAG_ID_RANGES) {
    if (range.dim !== dim) {
      continue;
    }
    const pos: number = range.words.indexOf(word);
    if (pos >= 0) {
      return range.start + pos;
    }
  }
  return 0;
}

/** ID → {维度, 裸词}；不认识返回 null */
export function tagIdEntryOf(id: number): TagIdEntry | null {
  if (!(id > 0) || !Number.isInteger(id)) {
    return null;
  }
  for (const entry of TAG_ID_ENTRIES) {
    if (entry.id === id) {
      return entry;
    }
  }
  return null;
}

/** 标签 ID 所在维度；不认识返回空串 */
export function tagIdDimOf(id: number): string {
  const entry: TagIdEntry | null = tagIdEntryOf(id);
  return entry === null ? '' : entry.dim;
}

/** 标签 ID 对应的裸词；不认识返回空串 */
export function tagIdWordOf(id: number): string {
  const entry: TagIdEntry | null = tagIdEntryOf(id);
  return entry === null ? '' : entry.word;
}

/** 映射表里的一对：`1古风`；词以数字开头时加冒号（如 `90:50年代`）避免数字连读歧义 */
export function tagIdPairText(id: number, word: string): string {
  return /^\d/.test(word) ? id + ':' + word : String(id) + word;
}

/**
 * 紧凑映射表：`风格 1古风 2流行 …`
 *
 * 只输出传入的维度与词，顺序按传入词表；ID 仍由固定表决定。
 */
export function tagIdMappingText(dims: string[], vocab: Record<string, string[]>): string {
  let text: string = '';
  for (const dim of dims) {
    const words: string[] | undefined = vocab[dim];
    if (words === undefined || words.length === 0) {
      continue;
    }
    let line: string = dim;
    for (const word of words) {
      const id: number = tagIdOf(dim, word);
      if (id > 0) {
        line += ' ' + tagIdPairText(id, word);
      }
    }
    if (line.length > dim.length) {
      text += line + '\n';
    }
  }
  return text.trimEnd();
}

/** 标签（`维度:词`）→ ID；有前缀且映射存在时返回 ID，否则 0 */
export function tagIdOfTag(tag: string): number {
  const cut: number = tag.indexOf(':');
  if (cut <= 0) {
    return 0;
  }
  return tagIdOf(tag.substring(0, cut), tag.substring(cut + 1));
}
