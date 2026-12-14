/**
 * 心动模式 · 共享类型与调参常量
 *
 * 算法移植自 heartbeat_ondevice（端侧「心动模式」研究仓库），只保留它**实测有效**的
 * 那条链路：
 *
 *   元数据哈希编码 → 多兴趣表示（K 个长期兴趣 + 1 个短期向量，打分取 max）
 *   → 记账式重排（口味 EMA / 亲和 / 黑名单 / UCB / ε 探索）→ 播放 → 反馈回写
 *
 * 序列模型（GRU4Rec）与 DIN 排序器在该仓库的真实行为上都**负收益**（线上权重置 0），
 * 所以这里不移植，也就不需要任何推理框架。
 *
 * 约束：**纯算法文件**（本文件 / HeartEncoder / HeartInterest / HeartProfile /
 * HeartEngine / HeartFeedback / HeartIdentity）不 import 任何 @kit.\*，因此可以被
 * `entry/src/test` 下的主机单测直接跑（项目约定见 docs/UI_REPLICA.md）。
 * 带网络与文件 IO 的 HeartPool / HeartRadio / HeartCache 不在此列。
 */

/** 曲目向量维度。128 是仓库实测的饱和点：64→128 只涨 0.6 点，128→256 只涨 0.3 点却翻倍存储 */
export const HEART_DIM: number = 128;
/** 长期兴趣簇数。仓库实测 K=1~2 准确率最好，K 越大只换多样性；取 2 是折中 */
export const HEART_K: number = 2;
/** 短期窗口「最近 M 首」 */
export const HEART_SHORT_M: number = 10;
/** 短期权重衰减：0.5 明显好于等权（1.0）与 0.7/0.9 */
export const HEART_SHORT_DECAY: number = 0.5;
/** 兴趣聚类迭代次数 */
export const HEART_KMEANS_ITERS: number = 10;
/** ε-greedy 探索比例，防止「越听越窄」 */
export const HEART_EPS: number = 0.15;
/** 打分抖动：只用来打散并列，量级必须远小于真实分差 */
export const HEART_NOISE: number = 0.02;
/** 最近 N 个艺人不进候选（去窄化，仓库实测有效） */
export const HEART_EXCLUDE_ARTISTS: number = 3;
/** 最近 N 首不进候选（不连续重复） */
export const HEART_EXCLUDE_RECENT: number = 6;
/** 同一首歌被跳过的次数达到该值就拉黑 */
export const HEART_BLACKLIST_SKIPS: number = 1;
/**
 * 新歌窗口（天）：**入库时间**在这之内算 fresh，给曝光加成
 *
 * 只对拿得到 addedAt 的条目（本地歌 / 播放历史）有效；平台候选没有入库时间，
 * 走 HeartDoc.freshBoost 那套按来源与位次推断的新鲜度。
 */
export const HEART_FRESH_DAYS: number = 30;
/** 历史向量的记忆上限：超过就丢最旧的，避免内存无界增长 */
export const HEART_HISTORY_MAX: number = 500;
/** 歌曲时长未知时的兜底值（毫秒），只用于算完播率 */
export const HEART_DEFAULT_DURATION_MS: number = 210000;
/** 计入「一次播放」的最短时长（毫秒），与 ListenLog 的 30 秒口径保持一致 */
export const HEART_PLAY_MS: number = 30000;
/** 完播线：与 ListenLog.COMPLETE_RATIO 同一口径（85%） */
export const HEART_COMPLETE_RATIO: number = 0.85;

/** 反馈分档（数值越小越负） */
export const FB_SKIP: number = 0;export const FB_PLAY: number = 1;
export const FB_COMPLETE: number = 2;
export const FB_LIKE: number = 3;
export const FB_REPEAT: number = 4;

/** 反馈分档的中文名，调试面板与日志用 */
export function feedbackName(kind: number): string {
  if (kind === FB_SKIP) {
    return '跳过';
  }
  if (kind === FB_PLAY) {
    return '播放';
  }
  if (kind === FB_COMPLETE) {
    return '听完';
  }
  if (kind === FB_LIKE) {
    return '收藏';
  }
  if (kind === FB_REPEAT) {
    return '重复';
  }
  return '未知';
}

/**
 * 非原唱嫌疑词
 *
 * 没有「原唱」字段可用，只能从标题/歌手里认这些标记。命中的不直接丢掉 ——
 * 有些正版现场版确实好听 —— 而是降权（见 coverPenalty），由打分决定要不要留。
 */
const COVER_WORDS: string[] = [
  '翻唱', 'cover', '伴奏', '纯音乐', '铃声', 'dj', 'remix', '混音',
  '现场', 'live', '女声版', '男声版', '合唱版', '抖音', '升调', '降调',
  '片段', '试听', '翻自', 'remake', 'mashup', '女版', '男版'
];

/**
 * 非原唱嫌疑度（0~1）
 *
 * 纯启发式：命中标记词越多越高。0 = 看起来是原唱，1 = 明显是翻唱/伴奏/片段。
 * 打分时按 {@link HeartWeights.cover} 扣除，池子里同一个歌名有多个版本时也按它挑。
 */
export function coverPenalty(name: string, singer: string): number {
  const text: string = `${name} ${singer}`.toLowerCase();
  let hits: number = 0;
  for (let i = 0; i < COVER_WORDS.length; i++) {
    if (text.includes(COVER_WORDS[i])) {
      hits += 1;
    }
  }
  if (hits === 0) {
    return 0;
  }
  // 一个词就 0.55，两个词 0.8，三个及以上封顶 0.95
  const penalty: number = hits === 1 ? 0.55 : (hits === 2 ? 0.8 : 0.95);
  return penalty;
}

/**
 * 曲目元数据（算法侧的输入）
 *
 * 只收「应用里真的拿得到」的字段：本地歌来自 AVMetadataExtractor（name/singer/album/
 * duration），平台歌来自 musicInfo/interval。**没有流派、年份、artistId** —— 整个
 * 项目都不存在这三样，所以内容相似度只能靠歌名 / 歌手 / 专辑字符串。
 */
export class HeartDoc {
  /** 稳定 id（与播放队列的条目 id 同一口径） */
  id: string = '';
  name: string = '';
  singer: string = '';
  /** 专辑名；平台歌可能为空串 */
  album: string = '';
  /** 毫秒；未知为 0 */
  durationMs: number = 0;
  /** 入库时刻（毫秒）；平台歌可为 0（拿不到发行/入库时间时不算新歌） */
  addedAt: number = 0;
  /**
   * 候选新鲜度，0~1（1 = 最新）
   *
   * **不是真实发行时间**：平台歌（洛雪榜单/歌单/艺人作品）拿不到发行或入库时间，
   * addedAt 恒为 0，真实新歌窗口对它们永远不命中。所以这个值由**候选来源 + 榜内
   * 位置**推断：新歌榜/飙升榜靠前的歌接近 1，经典榜靠后的歌接近 0，老歌单与艺人
   * 作品只给低值。生成逻辑见 HeartPool.boardFreshness / freshOfRank。
   */
  recallOrigin: string = '';
  fromCollectedPlaylist: boolean = false;
  freshBoost: number = 0;
  /** 本地累计播放次数（热度兜底与 UCB 初值用） */
  plays: number = 0;
  /** 是否已收藏 */
  liked: boolean = false;
  /**
   * 热度（0~1）
   *
   * 平台不提供歌曲级播放/收藏数，这里用「所在歌单的播放量」当代理，
   * 由 HeartPool 在召回时算好带进来（见 HeartPoolResult.pop）。
   */
  popularity: number = 0;
  /**
   * 内容特征（P1）：流派 / 语种 / 发行年份
   *
   * 只有 QQ 来源的歌带得回来（`CgiGetDiss` 的 track 里有 genre / language / time_public，
   * 见 `MusicSearch.parseTxSongs`）；本地歌与其它平台是空串 —— 空串就不产出 token，
   * 不会污染向量。
   */
  genre: string = '';
  lang: string = '';
  year: string = '';
  /**
   * 标签加权（0~1），由 TagService 在打标完成后回填
   *
   * 含义：这首歌的标签与「画像关键词」的重叠度。0 = 无关或还没打标。
   */
  tagBoost: number = 0;
}

/** 曲目 + 向量：引擎内部用，构造后向量不变 */
/** 字种判定（与 HeartEngine 里那份同义，挪到这里让 HeartItem 构造时只算一次） */
function scriptOf(text: string): string {
  if (/[ぁ-ヿ]/.test(text)) { return 'kana'; }
  if (/[가-힣]/.test(text)) { return 'hangul'; }
  if (/[一-鿿]/.test(text)) { return 'han'; }
  if (/[a-zA-Z]/.test(text)) { return 'latin'; }
  return '';
}

export class HeartItem {
  doc: HeartDoc;
  vec: Float32Array;
  /**
   * 构造时算好的派生字段
   *
   * 打分/选批是「每个候选都要过一遍」的热路径：以前在循环里反复调
   * 
ormalizeText(singer)（正则 + 小写）和 	itleScript(...)，1400 首 × 20 批
   * 就是几万次正则 —— 真机上一次切页签能因此卡 4 秒（日志 Explore active 4170ms）。
   * 这些都是纯函数，只跟 doc 有关，构造时算一次即可。
   */
  artistKey: string;
  scriptName: string;
  scriptSinger: string;
  scriptAlbum: string;

  constructor(doc: HeartDoc, vec: Float32Array) {
    this.doc = doc;
    this.vec = vec;
    this.artistKey = doc.singer.trim().toLowerCase();
    this.scriptName = scriptOf(doc.name);
    this.scriptSinger = scriptOf(doc.singer);
    this.scriptAlbum = scriptOf(doc.album);
  }
}

/** 权重表：与仓库 DEFAULT_WEIGHTS 对齐（seq/din 权重恒为 0，不设） */
export class HeartWeights {
  contextScript: number = 0.18;
  script: number = 0.18;
  artistLink: number = 1;
  /** 多兴趣最大余弦（召回分 / 主信号） */
  dot: number = 1.0;
  /** 与口味 EMA 的余弦 */
  taste: number = 0.6;
  /** 艺人 / 专辑亲和计数 */
  affinity: number = 0.3;
  /**
   * 新歌曝光
   *
   * 从仓库默认的 0.3 提到 0.45：平台候选的 addedAt 恒为 0，真实新歌窗口几乎命中
   * 不了，旧值等于「新歌信号对全网候选恒为 0」，此时只剩 相似度 1.0 + 口味 0.6 +
   * 亲和 0.3 在把越像历史（老歌）的候选往前顶。0.45 让「明确来自新歌榜/飙升榜」
   * 的候选能与一条满值亲和打平，但仍低于相似度主信号，不至于把推荐变成随机新歌。
   */
  fresh: number = 0.45;
  /** 非参数探索（曝光少的给一点补偿） */
  ucb: number = 0.05;
  /**
   * 会话序列嵌入（P2 / item2vec）
   *
   * 权重 0.25：比主信号（相似度 1.0）低，比亲和（0.3）略低 —— 它的作用是
   * 「在相似的候选里，优先挑最近真的一起听的那一类」，属于修正项，不该主导排序。
   */
  seq: number = 0.25;
  /**
   * 播放次数（熟悉度）
   *
   * 0.3 = 与艺人亲和同量级：一首歌你听过 20 遍，比「歌手刚好和你常听的重合」更能说明问题；
   * 但它仍然低于相似度主信号，不至于让推荐退化成「只推听过的」——听过的歌本来就会被
   * recentIds / 已听排除挡掉大半，能进候选的通常是久未播放的老熟悉曲。
   */
  plays: number = 0.3;
  /**
   * 非原唱降权
   *
   * 0.45：一个「翻唱/Live/伴奏」标记能把中等相似的歌压到后面，但不至于让它永远出不来
   * （有些现场版确实更好听）。池子里同一歌名有多个版本时，选谁另有一套（见 HeartPool）。
   */
  cover: number = 0.45;
  /** 热度（所在歌单播放量代理） */
  pop: number = 0.25;
  /**
   * 标签加权（「智能打标」）
   *
   * 0.35：与亲和同量级。标签是粗粒度的群体先验（实测 40 首里 23 首都是「流行」），
   * 只该做修正项，不该主导排序。开关关着时它恒为 0。
   */
  tag: number = 0.35;
  /**
   * 情境加成（小时 / 星期偏好）
   *
   * 0.18：比标签、亲和都轻，只在「同样的歌里优先当前时段更常听的那类」，
   * 不会让白天/深夜的口味彻底分裂。
   */
  context: number = 0.18;
  /**
   * 独立风味软种子层（关键词 / 自述 / 近期标签组合出的维度锚点）
   *
   * 0.22：比主相似度低一个量级，但足以在相似候选里把「粤语 + 港乐情歌」这类组合
   * 往前推。没有锚点时恒为 0。
   */
  flavor: number = 0.22;
  /** ε-greedy 比例 */
  eps: number = HEART_EPS;
  /** 打散并列的抖动 */
  noise: number = HEART_NOISE;

  copy(): HeartWeights {
    const w = new HeartWeights();
    w.dot = this.dot;
    w.taste = this.taste;
    w.affinity = this.affinity;
    w.contextScript = this.contextScript;
    w.script = this.script;
    w.artistLink = this.artistLink;
    w.fresh = this.fresh;
    w.ucb = this.ucb;
    w.seq = this.seq;
    w.plays = this.plays;
    w.cover = this.cover;
    w.pop = this.pop;
    w.tag = this.tag;
    w.context = this.context;
    w.flavor = this.flavor;
    w.eps = this.eps;
    w.noise = this.noise;
    return w;
  }
}

/**
 * 一次推荐的结果
 *
 * components 是**真实打分明细**（不是事后解释）：界面上的「为什么推这首」直接读它，
 * 调试时也能一眼看出是哪个信号在起作用 —— 这是仓库里反复强调的「不许静默降级」。
 */
export class HeartPick {
  contextScript: number = 0;
  script: number = 0;
  artistLink: number = 0;
  item: HeartItem | null = null;
  /** 总分（含抖动） */
  score: number = 0;
  /** 分项得分 */
  dot: number = 0;
  taste: number = 0;
  affinity: number = 0;
  fresh: number = 0;
  ucb: number = 0;
  /** 会话序列嵌入相似度（P2；没有序列模型时恒为 0） */
  seq: number = 0;
  /** 播放次数归一化后的熟悉度（0~1，log 压缩） */
  plays: number = 0;
  /** 非原唱嫌疑度（0~1，见 coverPenalty） */
  cover: number = 0;
  /** 热度（0~1，所在歌单播放量的对数刻度） */
  popularity: number = 0;
  /** 情境偏好匹配（-1~1；无数据为 0） */
  context: number = 0;
  /** 风味维度匹配（0~1） */
  flavor: number = 0;
  noise: number = 0;
  /** 命中的兴趣簇下标（queries 的下标） */
  interest: number = 0;
  /** 本首是否走了 ε 探索 */
  explore: boolean = false;

  /** 给人看的分项文本，界面/日志直接用 */
  explain(): string {
    const name: string = this.item === null ? '空' : `${this.item.doc.name} - ${this.item.doc.singer}`;
    const parts: string[] = [
      `相似 ${this.dot.toFixed(3)}`,
      `口味 ${this.taste.toFixed(3)}`,
      `亲和 ${this.affinity.toFixed(3)}`,
      `艺人及专辑文字 ${this.contextScript.toFixed(3)}`,
      `标题文字 ${this.script.toFixed(3)}`,
      `关联艺人 ${this.artistLink.toFixed(3)}`,
      `收藏歌单 ${this.item !== null && this.item.doc.fromCollectedPlaylist ? 0.35 : 0}`,
      `新歌 ${this.fresh.toFixed(3)}`,
      `序列 ${this.seq.toFixed(3)}`,
      `熟悉 ${this.plays.toFixed(3)}`,
      `原唱 ${(1 - this.cover).toFixed(3)}`,
      `热度 ${this.popularity.toFixed(3)}`,
      `情境 ${this.context.toFixed(3)}`,
      `风味 ${this.flavor.toFixed(3)}`,
      `探索 ${this.ucb.toFixed(3)}`
    ];
    const tag: string = this.explore ? '（ε 探索）' : `（兴趣 ${this.interest}）`;
    return `${name}${tag}：${parts.join(' / ')} = ${this.score.toFixed(3)}`;
  }
}

/** 引擎可调的参数集合（构造时传一次） */
export class HeartOptions {
  dim: number = HEART_DIM;
  k: number = HEART_K;
  shortWindow: number = HEART_SHORT_M;
  shortDecay: number = HEART_SHORT_DECAY;
  excludeArtists: number = HEART_EXCLUDE_ARTISTS;
  excludeRecent: number = HEART_EXCLUDE_RECENT;
  blacklistSkips: number = HEART_BLACKLIST_SKIPS;
  freshDays: number = HEART_FRESH_DAYS;
  historyMax: number = HEART_HISTORY_MAX;
  /** 随机种子：固定后整条链路可复现（单测依赖这一点） */
  seed: number = 20261026;
  /** ε-greedy 比例（关掉探索传 0，单测靠它做确定性断言） */
  eps: number = HEART_EPS;
  /** 近期兴趣半衰期 / 置信度回退阈值 / 最长回看窗口（见 RecentInterest） */
  recentHalfLifeMs: number = 3 * 24 * 60 * 60 * 1000;
  recentMinConfidence: number = 0.25;
  recentMaxAgeMs: number = 30 * 24 * 60 * 60 * 1000;
  /** 每批新歌比例下限（0~1，0 = 不要求） */
  newSongRatio: number = 0;
  /** 同一年代 / 同一专辑在批次里的最大占比（0 = 不限制） */
  eraMaxShare: number = 0;
  albumMaxShare: number = 0;
}
