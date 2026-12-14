/**
 * 语种词表：歌手先验 + 名称显式标记
 *
 * 为什么需要歌手先验：
 *   「光辉岁月」「海阔天空」「富士山下」的歌词是**书面粤语**（“钟声响起归家的讯号”），
 *   一个「嘅/咗/唔」都没有 —— 靠歌词用字永远判不出粤语。
 *   但歌手的语种是稳定的：Beyond、陈奕迅（粤语作品为主）基本可以按歌手定。
 *
 * 优先级（见 TagService）：
 *   ① 歌名/专辑里**显式写明**：粤语 / 国语 / 日语 / 韩语 / 英文 / 纯音乐
 *   ② 平台语种字段（QQ 的 language，最准）
 *   ③ 歌词用字（嘅/咗/唔、假名、韩文）
 *   ④ 歌手先验（本文件）
 *   ⑤ 都没有 → 不标（宁可不标，也不瞎标）
 */

/** 歌名/专辑里出现这些词，直接按它定（用户要求：显式写明的优先） */
export const EXPLICIT_LANG_WORDS: string[] = [
  '粤语', '粤语版', '广东话',
  '国语', '国语版', '普通话', '华语',
  '日语', '日文版', '日语版',
  '韩语', '韩文版', '韩语版',
  '英文版', '英语版',
  '闽南语', '台语',
  '纯音乐', '纯伴奏'
];

/** 显式词 → 语种标签（顺序敏感：先匹配更具体的） */
export function explicitLangOf(text: string): string {
  const lower: string = text.toLowerCase();
  if (lower.indexOf('粤语') >= 0 || lower.indexOf('广东话') >= 0) {
    return '粤语';
  }
  if (lower.indexOf('闽南语') >= 0 || lower.indexOf('台语') >= 0) {
    return '闽南语';
  }
  if (lower.indexOf('日语') >= 0 || lower.indexOf('日文') >= 0) {
    return '日语';
  }
  if (lower.indexOf('韩语') >= 0 || lower.indexOf('韩文') >= 0) {
    return '韩语';
  }
  if (lower.indexOf('英语') >= 0 || lower.indexOf('英文') >= 0) {
    return '欧美';
  }
  if (lower.indexOf('国语') >= 0 || lower.indexOf('普通话') >= 0) {
    return '华语';
  }
  if (lower.indexOf('纯音乐') >= 0 || lower.indexOf('纯伴奏') >= 0) {
    return '纯音乐';
  }
  return '';
}

/**
 * 粤语歌手（以粤语作品为主的香港歌手）
 *
 * 只收「绝大多数作品是粤语」的，避免误判：
 *   - 陈奕迅：粤语为主，也有大量国语歌 → 收录（平台字段通常能给准，这里只兜底）
 *   - 王菲：国语为主 → **不收**
 *   - 邓紫棋：国语为主 → **不收**
 *   - 林忆莲、叶蒨文：粤语国语都多 → 不收，交给平台字段
 */
export const CANTONESE_SINGERS: string[] = [
  'beyond', '黄家驹', '黄贯中', '黄家强', '叶世荣',
  '陈奕迅', 'eason', '张国荣', 'leslie', '谭咏麟', '梅艳芳',
  '张学友', '刘德华', '黎明', '郭富城', '李克勤',
  '陈慧娴', '杨千嬅', '容祖儿', '谢安琪', '郑秀文',
  '古巨基', '陈小春', '许冠杰', '罗文', '甄妮', '徐小凤',
  '陈百强', '关淑怡', '彭羚', '李蕙敏', '何韵诗',
  'twins', '蔡卓妍', '钟欣潼', '周柏豪', '陈柏宇', '卫兰',
  '侧田', '张敬轩', '许廷铿', '吴雨霏', '薛凯琪', '关心妍',
  '谢霆锋', '陈冠希', '林海峰', '麦浚龙', '方力申',
  '汪明荃', '郑少秋', '叶丽仪', '周慧敏', '梁咏琪', '陈慧琳',
  '林子祥', '关正杰', '吕方', '苏永康', '许志安', '张智霖',
  '郑伊健', '莫文蔚'  // 莫文蔚粤语作品不少，但国语更多 —— 保守起见留给平台字段
];

/** 日语歌手 */
export const JAPANESE_SINGERS: string[] = [
  '宇多田ヒカル', '滨崎步', '安室奈美恵', '倖田來未', 'misia',
  '米津玄師', 'yoasobi', 'ado', 'aimer', 'lisa', 'liSA', 'yuuri',
  'official髭男dism', 'king gnu', 'back number', 'サザンオールスターズ',
  '中島美嘉', '大塚愛', '西野カナ', 'aiko', 'いきものがかり',
  '初音ミク', '鏡音リン', '鏡音レン', '巡音ルカ', 'gumi', 'ia',
  '久石让', '久石譲', '坂本龍一', '喜多郎'
];

/** 韩语歌手 */
export const KOREAN_SINGERS: string[] = [
  'bts', '방탄소년단', 'blackpink', 'twice', 'exo', 'nct',
  'red velvet', 'itzy', 'aespa', '(g)i-dle', 'seventeen', 'stray kids',
  'iu', '아이유', 'taeyeon', '태연', 'psy', 'bigbang', '2ne1',
  'girls generation', '소녀시대', 'super junior', 'shinee', 'got7',
  'mamamoo', 'apink', 'oh my girl', 'txt', 'tomorrow x together'
];

/** 英语歌手（只收几乎只唱英文的，避免误判） */
export const ENGLISH_SINGERS: string[] = [
  'taylor swift', 'ed sheeran', 'adele', 'bruno mars', 'billie eilish',
  'coldplay', 'maroon 5', 'justin bieber', 'ariana grande', 'rihanna',
  'eminem', 'post malone', 'the weeknd', 'dua lipa', 'shawn mendes',
  'imagine dragons', 'one direction', 'backstreet boys', 'linkin park',
  'queen', 'the beatles', 'rolling stones', 'pink floyd', 'nirvana',
  'lady gaga', 'katy perry', 'beyonce', 'sia', 'avicii', 'alan walker'
];

function containsAny(text: string, list: string[]): boolean {
  const lower: string = text.toLowerCase();
  for (const name of list) {
    if (lower.indexOf(name.toLowerCase()) >= 0) {
      return true;
    }
  }
  return false;
}

/**
 * 按歌手猜语种
 *
 * @returns 语种名；判不出返回空串
 */
export function singerLangOf(singer: string): string {
  if (singer.length === 0) {
    return '';
  }
  if (containsAny(singer, CANTONESE_SINGERS)) {
    return '粤语';
  }
  if (containsAny(singer, JAPANESE_SINGERS)) {
    return '日语';
  }
  if (containsAny(singer, KOREAN_SINGERS)) {
    return '韩语';
  }
  if (containsAny(singer, ENGLISH_SINGERS)) {
    return '欧美';
  }
  return '';
}
