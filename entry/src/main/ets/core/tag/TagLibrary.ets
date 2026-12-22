/**
 * 标签库：枚举所有「标准标签」+ 别名归一
 *
 * 为什么要有库：
 *   1. 模型返回的词五花八门（「华语流行」「粤语歌」「伤感情歌」），不归一的话
 *      标签表会膨胀成上千种，筛选 UI 也没法枚举；
 *   2. 归一之后匹配才是查表（见 TagMatcher），不是字符串包含判断；
 *   3. 库外的词可以走「云端算相似度」映射进来，映射结果记成别名，下次直接命中。
 *
 * 三层：
 *   TAG_LIBRARY  标准标签（枚举，UI 和统计都读它）
 *   ALIASES      人工维护的常见别名（0 成本、立刻生效）
 *   alias.json   云端学到的别名（运行时增长，见 TagAliasStore）
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { MOOD_WORDS, SCENE_WORDS, STYLE_WORDS, VERSION_WORDS } from './TagDict';

const DOMAIN: number = 0x0001;
const TAG: string = 'TagLibrary';
const FILE_NAME: string = 'tag_alias.json';

/** 一条标准标签 */
export class TagEntry {
  /** 完整形式：`风格:古风` */
  tag: string = '';
  /** 维度 */
  dim: string = '';
  /** 裸词 */
  word: string = '';

  constructor(tag: string) {
    this.tag = tag;
    const cut: number = tag.indexOf(':');
    this.dim = cut > 0 ? tag.substring(0, cut) : '';
    this.word = cut > 0 ? tag.substring(cut + 1) : tag;
  }
}

/** 附加维度（不是从词典来的固定枚举，但同样标准化） */
const EXTRA_TAGS: string[] = [
  '风格:流行', '风格:R&B', '风格:嘻哈', '风格:影视原声', '风格:民乐',
  '情绪:怀旧', '情绪:励志', '情绪:悬疑', '情绪:热血', '情绪:快乐', '情绪:孤独',
  '场景:通勤', '场景:运动', '场景:睡前', '场景:咖啡', '场景:旅行', '场景:独处', '场景:开车',
  '语种:华语', '语种:粤语', '语种:闽南语', '语种:日语', '语种:韩语', '语种:欧美', '语种:纯音乐', '语种:其他',
  '版本:原唱', '版本:伴奏', '版本:现场', '版本:翻唱', '版本:Remix', '版本:片段',
  '时长:长曲', '时长:短曲'
];


/**
 * ---- 完整标签枚举（按维度）----
 *
 * 这份清单比「标准词表」宽得多：标准词表是**打标时让模型选的**（维持在几十个，
 * 保证输出集中、匹配简单）；这里是**识别用的全集**——别人/别的模型吐出来的
 * 长尾说法，只要在这份清单里，就当作合法标签保留，不走云端归一。
 *
 * 来源：语种与方言、音乐流派（含二级曲风）、情绪、场景、主题、年代、演唱形式、
 * 音色、乐器、强度、BGM 属性、地区。
 */
const LANGS: string[] = [
  '国语', '普通话', '华语', '粤语', '英语', '日语', '韩语', '法语', '德语', '西班牙语',
  '意大利语', '葡萄牙语', '俄语', '泰语', '越南语', '阿拉伯语', '印地语', '土耳其语',
  '荷兰语', '波兰语', '瑞典语', '希腊语', '希伯来语', '马来语', '印尼语', '闽南语', '其他'
];
const DIALECTS: string[] = [
  '官话', '东北话', '四川话', '河南话', '陕西话', '晋语', '吴语', '上海话', '苏州话',
  '徽语', '赣语', '江西话', '湘语', '湖南话', '客家话', '台语', '闽东语', '福州话',
  '闽中语', '闽北语', '莆仙语', '潮汕话', '海丰话', '平话', '瓦乡话', '儋州话', '琼雷话',
  '藏语', '蒙古语', '维吾尔语', '哈萨克语', '满语', '壮语', '彝语', '苗语',
  '拉丁语', '梵语', '世界语', '凯尔特语', '北欧语', '非洲语'
];
const STYLES: string[] = [
  '流行', '港乐', '抒情', '国语流行', '粤语流行', '欧美流行', '日本流行', 'J-Pop', '韩国流行', 'K-Pop',
  '流行舞曲', '成人时代', '独立流行', '艺术流行', '青少年流行', '梦幻流行', '迷幻流行',
  '氛围流行', '阳光流行', '噪音流行', '前卫流行', '传统流行', '噪响流行', '标准歌曲',
  '童稚流行', '巴洛克流行', '室内流行', '文雅流行', '凯尔特流行', '古典流行', '致幻流行',
  '法国流行', '意大利流行', '非洲流行', '阿拉伯流行', '弗拉明戈流行', '印度流行',
  '土耳其流行', '拉丁流行', '网络流行', '网络歌曲',
  '摇滚', '经典摇滚', '独立摇滚', '另类摇滚', '朋克', '后朋克', '硬摇滚', '垃圾摇滚',
  '后摇', '数学摇滚', '情绪摇滚', 'Emo', '英伦摇滚', '噪音摇滚', '摇滚比利', '果酱乐队',
  '前卫摇滚',
  '金属', '重金属', '死亡金属', '黑金属', '交响金属', '末日金属', '速度金属', '极端金属',
  '电子', '浩室', 'Deep House', 'Acid House', '科技舞曲', '迷幻舞曲', '鼓打贝斯',
  '回响贝斯', '氛围音乐', '缓拍', '神游舞曲', '电子舞曲', 'EDM', '合成器浪潮', '故障艺术',
  '大节拍', '丛林',
  '说唱', '嘻哈', '老学校', '陷阱说唱', '帮匪说唱', '爵士说唱', '云说唱', '实验嘻哈',
  '德国嘻哈', '法国嘻哈',
  'R&B', '当代R&B', '另类R&B', '新灵魂乐', '放克', '灵魂乐',
  '民谣', '传统民谣', '当代民谣', '独立民谣', '城市民谣', '新民谣', '乡村民谣', '凯尔特民谣',
  '爵士', '传统爵士', '冷爵士', '波普', '融合爵士', '酸爵士', '平滑爵士', '波萨诺瓦',
  '古典', '古典音乐', '新古典主义', '室内乐', '管弦乐', '电影原声', '舞台与银幕',
  '钢琴独奏', '纯音乐', '器乐', '轻音乐', '新世纪',
  '中国传统民乐', '民乐', '古风', '国风', '戏曲', '京剧', '昆曲', '越剧', '山歌',
  '世界音乐', '雷鬼', '拉丁', '萨尔萨', '雷击顿', '非洲节奏', '凯尔特音乐', '乡村音乐',
  '儿歌', '儿童音乐', '铜管与军乐', '迪斯科', '福音音乐', '布鲁斯', '蓝调', '工业音乐',
  '噪音', '实验音乐', '无伴奏合唱', '歌剧', '非音乐', 'ACG', '影视原声', '民族'
];
const MOODS: string[] = [
  '怀旧', '清新', '浪漫', '忧郁', '治愈', '放松', '孤独', '感人', '兴奋', '愉悦', '平静',
  '思念', '惬意', '舒心', '欣喜', '畅快', '雀跃', '欢腾', '狂喜', '幸福', '愤怒', '不满',
  '烦躁', '挑衅', '激烈', '伤感', '悲伤', '寂寞', '遗憾', '心碎', '压抑', '致郁', '麻木',
  '悲痛', '温柔', '焦虑', '不安', '紧张', '恐惧', '神秘', '黑暗', '舒缓', '空灵', '梦幻',
  '氛围感', '史诗感', '虔诚', '灵性', '燃', '热血', '励志', '快乐', '安静', '悬疑'
];
const SCENES: string[] = [
  '通勤', '驾车', '自驾', '运动', '健身', '跑步', '学习', '专注', '工作', '阅读',
  '洗澡', '做家务', '做饭', '购物', '游戏', '直播', '睡前', '助眠', '解压', '发呆',
  '散步', '瑜伽', '冥想', '咖啡店', '居家', '小憩', '泡吧', '独处', '派对', '聚会',
  '婚礼', '节日', '旅行', '背景音乐', '清晨', '午后', '夜晚', '深夜', '雨天', '夏日',
  '冬日', '圣诞', '熬夜', '开车', '咖啡'
];
const THEMES: string[] = [
  '爱情', '暗恋', '失恋', '友情', '亲情', '分手', '复合', '单恋', '背叛', '成长',
  '青春', '梦想', '坚持', '人生感悟', '社会议题', '战争与和平', '环保', '江湖', '武侠',
  '经典', '校园', '都市', '自然', '山水', '宗教', '庆典', '爱国', '主旋律', '故事',
  '叙事', '自传', '致敬', '翻唱', '献给歌迷', '思乡', '人生', '未知'
];
const ERAS: string[] = [
  '50年代', '60年代', '70年代', '80年代', '90年代', '00年代', '10年代', '20年代',
  '早期', '中期', '近期', '未知'
];
/** 速度：提示词用「X歌」，KeywordDims 会把它们归一成 慢/快 */
const TEMPOS: string[] = ['慢歌', '中速', '快歌', '未知'];
const VOCALS: string[] = [
  '独唱', '对唱', '男声对唱', '女声对唱', '男女声对唱', '重唱', '齐唱', '轮唱', '合唱',
  '男声合唱', '女声合唱', '混声合唱', '童声合唱', '表演唱', '念白', '说唱段落'
];
const TIMBRES: string[] = [
  '气声', '假声', '沙哑', '高音', '低音', '喊叫', '人声和声', '情感化', '强烈', '攻击性'
];
const INSTRUMENTS: string[] = [
  '钢琴', '电子琴', '管风琴', '手风琴', '吉他', '木吉他', '原声吉他', '电吉他', '古典吉他',
  '滑棒吉他', '小提琴', '大提琴', '贝司', '电贝司', '竖琴', '班卓琴', '曼陀铃',
  '萨克斯', '笛子', '长笛', '单簧管', '小号', '唢呐', '葫芦丝', '箫', '口琴', '风笛', '陶笛',
  '古筝', '二胡', '琵琶', '京韵大鼓', '凤阳花鼓', '爵士鼓', '打击乐', '电子合成器', '鼓机',
  '合成主音', '管弦乐团', '合奏', '纯器乐', '不插电'
];
const ENERGIES: string[] = ['高能量', '中能量', '低能量', '激烈', '爆发', '舒缓'];
const BGM_TAGS: string[] = ['纯背景音乐', '人声背景音乐', '无人声优先'];
const REGIONS: string[] = ['华语', '欧美', '日韩', '港台', '内地', '大陆', '东南亚', '拉丁美洲'];

/** 维度 → 词表（新增维度都在这里，buildLibrary 统一展开） */
const EXTRA_DIMENSIONS: Record<string, string[]> = {
  '语种': LANGS,
  '方言': DIALECTS,
  '风格': STYLES,
  '情绪': MOODS,
  '场景': SCENES,
  '主题': THEMES,
  '年代': ERAS,
  '速度': TEMPOS,
  '演唱': VOCALS,
  '音色': TIMBRES,
  '乐器': INSTRUMENTS,
  '强度': ENERGIES,
  'BGM': BGM_TAGS,
  '地区': REGIONS
};

function buildLibrary(): TagEntry[] {
  const tags: string[] = [];
  for (const style of Object.keys(STYLE_WORDS)) {
    tags.push('风格:' + style);
  }
  for (const mood of Object.keys(MOOD_WORDS)) {
    tags.push('情绪:' + mood);
  }
  for (const scene of Object.keys(SCENE_WORDS)) {
    tags.push('场景:' + scene);
  }
  // 版本词表是「标记词」，不是标签本身，只保留标准化的几个
  tags.push('版本:伴奏', '版本:现场', '版本:翻唱', '版本:Remix', '版本:片段');
  for (const extra of EXTRA_TAGS) {
    tags.push(extra);
  }
  // 完整枚举（语种/方言/流派/情绪/场景/主题/年代/演唱/音色/乐器/强度/BGM/地区）
  for (const dim of Object.keys(EXTRA_DIMENSIONS)) {
    for (const word of EXTRA_DIMENSIONS[dim]) {
      tags.push(dim + ':' + word);
    }
  }
  const list: TagEntry[] = [];
  const seen: Set<string> = new Set<string>();
  for (const tag of tags) {
    if (seen.has(tag)) {
      continue;
    }
    seen.add(tag);
    list.push(new TagEntry(tag));
  }
  return list;
}

/** 全部标准标签（枚举） */
export const TAG_LIBRARY: TagEntry[] = buildLibrary();

/** 标准标签的裸词集合（快速判「在不在库里」） */
export const LIBRARY_WORDS: Set<string> = (() => {
  const set: Set<string> = new Set<string>();
  for (const entry of TAG_LIBRARY) {
    set.add(entry.word);
  }
  return set;
})();

/**
 * 人工维护的别名：模型/平台常见的说法 → 标准裸词
 *
 * 只收「含义明确、不会误伤」的；拿不准的交给云端算相似度（见 TagNormalizer）。
 */
export const ALIASES: Record<string, string> = {
  '华语流行': '流行', '粤语流行': '流行', '国语流行': '流行', '华语歌': '华语',
  '粤语歌': '粤语', '国风': '古风', '中国风': '古风', '古风流行': '古风',
  '电子音乐': '电子', '电音': '电子', '说唱音乐': '说唱', '嘻哈': '说唱',
  'rap': '说唱', '民谣音乐': '民谣', '摇滚乐': '摇滚', '轻音乐': '纯音乐',
  '器乐': '纯音乐', '伴奏版': '伴奏', '纯伴奏': '伴奏', 'live版': '现场',
  '现场版': '现场', '翻唱版': '翻唱', '吉他版': '翻唱', 'dj版': 'Remix',
  '混音': 'Remix', '治愈系': '治愈', '伤感情歌': '伤感',
  '抒情慢歌': '安静', '热血': '燃', '励志歌曲': '励志', '夜晚听': '夜晚',
  '睡前听': '睡前', '跑步': '运动', '通勤路上': '通勤', 'acg': 'ACG',
  '二次元': 'ACG', '动画': 'ACG', '儿歌童谣': '儿歌', '戏曲': '戏曲',
  '民乐': '民乐', '民族音乐': '民族', '青春': '怀旧', '甜蜜': '快乐',
  '离别': '伤感', '深情': '思念', '国风摇滚': '摇滚', '后摇': '摇滚',
  '朋克摇滚': '摇滚', '重低音': '电子', '电子舞曲': '电子', 'future bass': '电子',
  'house': '电子', '赛博朋克': '电子', '合成器': '电子', 'lo-fi': '电子',
  'lofi': '电子', '独立摇滚': '摇滚', '独立音乐': '民谣', 'indie': '民谣',
  '小清新': '民谣', '古筝': '民乐', '琵琶': '民乐', '二胡': '民乐',
  '笛子': '民乐', '唢呐': '民乐', '钢琴曲': '纯音乐', '吉他曲': '纯音乐',
  '大提琴': '纯音乐', '小提琴': '纯音乐', '轻快': '快乐', '欢快': '快乐',
  '愉悦': '快乐', '伤心': '伤感', '悲伤': '伤感', '忧郁': '伤感',
  '破碎感': '伤感', 'emo': '伤感', 'emo情歌': '伤感', '安静治愈': '治愈',
  '温暖治愈': '治愈', '放松': '安静', '舒缓': '安静', '助眠': '睡前',
  '催眠': '睡前', '深夜': '夜晚', '午夜': '夜晚', '凌晨': '夜晚',
  '开车听': '开车', '驾驶': '开车', '健身': '运动', '跑步听': '运动',
  '咖啡馆': '咖啡', '午后': '咖啡', '旅途': '旅行', 'road trip': '旅行',
  '粤语金曲': '粤语', '港风': '粤语', '台湾流行': '闽南语',
  '日语歌': '日语', '韩流': '韩语', 'k-pop': '韩语', 'j-pop': '日语',
  'jpop': '日语', 'kpop': '韩语', '英文歌': '欧美', '欧美流行': '欧美',
  'ost': '影视原声', '原声带': '影视原声', '影视音乐': '影视原声', '游戏音乐': '影视原声',
  '国风女声': '古风',
  '古风女声': '古风',
  '古风男声': '古风',
  '华语抒情': '安静',
  '伤感慢歌': '伤感',
  '伤感抒情': '伤感',
  '怀旧金曲': '怀旧',
  '治愈系女声': '治愈',
  '流行女声': '流行',
  '流行男声': '流行',
}

/** 别名 → 标准裸词（人工表优先，其次运行时学到的表） */
export function resolveAlias(word: string): string {
  const lower: string = word.trim().toLowerCase();
  if (LIBRARY_WORDS.has(word)) {
    return word;
  }
  const direct: string | undefined = ALIASES[lower] ?? ALIASES[word];
  if (direct !== undefined) {
    return direct;
  }
  return '';
}

/**
 * 裸词 → 所属维度
 *
 * 一个词可能出现在多个维度里（「纯音乐」既是风格也是语种），按下面的优先级取第一个：
 *   风格 > 情绪 > 场景 > 主题 > 语种 > 版本 > 时长
 * 这样「纯音乐」会归到风格（和打标里 `风格:纯音乐` 的口径一致）。
 */
const WORD_DIM_PRIORITY: string[] = ['风格', '情绪', '场景', '主题', '方言', '语种', '版本', '时长',
  '年代', '演唱', '音色', '乐器', '强度', 'BGM', '地区'];

let wordDimCache: Map<string, string> | null = null;

function wordDimMap(): Map<string, string> {
  if (wordDimCache !== null) {
    return wordDimCache;
  }
  const map: Map<string, string> = new Map<string, string>();
  for (const dim of WORD_DIM_PRIORITY) {
    for (const entry of TAG_LIBRARY) {
      if (entry.dim !== dim) {
        continue;
      }
      if (!map.has(entry.word)) {
        map.set(entry.word, dim);
      }
    }
  }
  wordDimCache = map;
  return map;
}

/** 裸词属于哪个维度；查不到返回空串 */
export function dimensionOfWord(word: string): string {
  return wordDimMap().get(word) ?? '';
}

/** 给一个标签补维度前缀（已有前缀或不认识的词原样返回） */
export function ensureDimension(tag: string): string {
  if (tag.indexOf(':') > 0) {
    return tag;
  }
  const dim: string = dimensionOfWord(tag);
  return dim.length > 0 ? dim + ':' + tag : tag;
}

/**
 * 标签归一（统一入口）
 *
 * 顺序：库内直通 → 人工别名 → 运行时学到的别名 → 原样返回（不丢词、不瞎猜）。
 * 画像统计、标签写库、筛选都该走它，避免各处各写一套判断。
 */
export function normalizeTag(tag: string): string {
  const cut: number = tag.indexOf(':');
  const dim: string = cut > 0 ? tag.substring(0, cut) : '';
  const word: string = cut > 0 ? tag.substring(cut + 1) : tag;
  if (word.length === 0) {
    return tag;
  }
  if (LIBRARY_WORDS.has(word)) {
    return tag;
  }
  const alias: string = resolveAlias(word);
  if (alias.length > 0) {
    return dim.length > 0 ? dim + ':' + alias : alias;
  }
  const learned: string = TagAliasStore.getInstance().get(word);
  if (learned.length > 0) {
    return dim.length > 0 ? dim + ':' + learned : learned;
  }
  return tag;
}

/**
 * 运行时学到的别名（云端映射结果）
 *
 * 文件很小（一行一个 `原词=标准词` 的 JSON），和标签库一起备份。
 */
export class TagAliasStore {
  private static instance: TagAliasStore | null = null;

  static getInstance(): TagAliasStore {
    if (TagAliasStore.instance === null) {
      TagAliasStore.instance = new TagAliasStore();
    }
    return TagAliasStore.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private rows: Map<string, string> = new Map<string, string>();
  private dirty: boolean = false;
  private timer: number = -1;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
  }

  /** 查学到的别名 */
  get(raw: string): string {
    return this.rows.get(raw) ?? '';
  }

  put(raw: string, standard: string): void {
    if (raw.length === 0 || standard.length === 0) {
      return;
    }
    this.rows.set(raw, standard);
    this.dirty = true;
    this.scheduleSave();
  }

  size(): number {
    return this.rows.size;
  }

  /** 导出全部别名（网盘同步用） */
  exportAll(): string {
    const obj: Record<string, string> = {};
    this.rows.forEach((v: string, k: string) => {
      obj[k] = v;
    });
    return JSON.stringify(obj);
  }

  /**
   * 合并别人的别名（多用户互补）
   *
   * 冲突策略：**本地已有的映射优先**，只补自己没有的词。
   * 理由：本地的映射是跟着自己的标签缓存长出来的，改了可能让自己已有的标签失效；
   * 别人的新词补进来就好，不影响本地稳定性。
   */
  mergeAll(text: string): number {
    if (text.length === 0) {
      return 0;
    }
    let added: number = 0;
    try {
      const obj: Record<string, string> = JSON.parse(text) as Record<string, string>;
      for (const key of Object.keys(obj)) {
        if (this.rows.has(key)) {
          continue;
        }
        const val: string = obj[key];
        if (val.length === 0) {
          continue;
        }
        this.rows.set(key, val);
        added += 1;
      }
      if (added > 0) {
        this.dirty = true;
        this.saveNow();
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '别名合并失败');
    }
    return added;
  }

  private load(): void {
    try {
      if (this.file.length === 0 || !fs.accessSync(this.file)) {
        return;
      }
      const text: string = fs.readTextSync(this.file) as string;
      const obj: Record<string, string> = JSON.parse(text) as Record<string, string>;
      for (const key of Object.keys(obj)) {
        this.rows.set(key, obj[key]);
      }
      hilog.info(DOMAIN, TAG, '载入 %{public}d 条学到的标签别名', this.rows.size);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '别名文件读取失败');
    }
  }

  private scheduleSave(): void {
    if (this.timer >= 0) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.saveNow();
    }, 1500);
  }

  private saveNow(): void {
    if (!this.dirty || this.file.length === 0) {
      return;
    }
    this.dirty = false;
    try {
      const obj: Record<string, string> = {};
      this.rows.forEach((v: string, k: string) => {
        obj[k] = v;
      });
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(obj));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '别名文件写入失败');
    }
  }
}
