import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HeartSeen } from '../heart/HeartSeen';
import { writeTextAtomic } from '../heart/HeartFile';
import { LIST_PLATFORMS } from '../music/MusicList';

const DOMAIN: number = 0x0001;
const TAG: string = 'RecommendSettings';
const FILE_NAME: string = 'recommend_settings.json';
/**
 * 落盘结构版本
 *
 * v2：画像字段（importedKeywords / profileDesc / importedAt / importedUsed /
 * importedPlays / kwLastAutoRefreshAt）移出设置、搬进 heart_profile.json；
 * 新增种子模式与护栏 8 项。旧的 v1 文件照样能读：未知键忽略、缺的字段走默认值。
 */
const SETTINGS_VERSION: number = 2;

/**
 * 推荐设置（首页「推荐」）
 *
 * 目前只有一项：推荐来源（酷我 / 酷狗 / 咪咕 / QQ / 网易云）。
 * 这颗胶囊在标题栏里，改它的是壳层（见 pages/Index.ets 的 sourceMenu），
 * 推荐页订阅同一个值重新取数。以前这个值只写在 AppStorage 里 —— 切页签回来还在，
 * 但**杀进程重进就回到默认的酷我**；落到沙箱之后下次进页面还是上次选的那个来源。
 *
 * 存法：一份 JSON 落在应用沙箱（filesDir/recommend_settings.json），同时把值写进
 * AppStorage —— 界面用 @StorageLink 订阅即可实时响应，改一次立即落盘（低频操作，
 * 不做节流）。
 */

/** 界面订阅这个 key 就能拿到最新来源（@StorageLink） */
export const K_RECOMMEND_SOURCE: string = 'recommend_source';
/** 心动模式「原唱优先」开关（实验功能，界面用 @StorageLink 订阅） */
export const K_PREFER_ORIGINAL: string = 'heart_prefer_original';
/** 启动时预加载心动模式列表（默认关：首屏要多花十几秒网络） */
export const K_PRELOAD_HEART: string = 'heart_preload';
/** 心动模式候选池大小（默认 3000，界面用 @StorageLink 订阅） */
export const K_HEART_POOL_LIMIT: string = 'heart_pool_limit';
/**
 * 心动模式总开关（默认关）
 *
 * 关着的时候整页保持「原版」行为：不预加载、不导入画像、不做序列/多样性/原唱这些实验项，
 * 候选池也只取原版那几条入口。打开后才启用下面那些子功能。
 */
export const K_HEART_ENABLED: string = 'heart_enabled';
/**
 * 推荐页「刷歌」栏目开关（默认开）
 *
 * 刷歌栏目的歌全部来自 **QQ 音乐账号的推荐流**（music.radioProxy.MbTrackRadioSvr /
 * get_radio_track，即「猜你喜欢」），一次调用回 5 首、每次都不一样；
 * 不登录 QQ 音乐时接口直接回 1000，所以这个栏目本身也只在登录后出现。
 * 不想看可以在「设置 - 心动模式 → 实验功能」里关掉。
 */
export const K_SHUANGE_ENABLED: string = 'recommend_shuange_enabled';
/**
 * AI 推荐词开关（默认关）
 *
 * 打开后，心动模式建池前会先用**端侧问答模型**把画像翻成 8 个搜索关键词
 * （风格 / 场景 / 情绪），再拿这些词去搜歌单和单曲；模型不可用时自动回退
 * 到本地切词。模型是系统自带的 localChatModel，免费、离线、数据不出设备。
 */
export const K_AI_KEYWORDS_ENABLED: string = 'recommend_ai_keywords_enabled';
/** 关键词来源模式：off / local / device / cloud（界面用这个 key 订阅） */
export const K_AI_KEYWORD_MODE: string = 'recommend_ai_keyword_mode';
/** 关键词生成方式：auto / rule / llm（规则候选在前，模型只做校验/排序/权重微调） */
export const K_KEYWORD_GEN_MODE: string = 'recommend_keyword_gen_mode';
export const KEYWORD_GEN_MODES: string[] = ['auto', 'rule', 'llm'];
/**
 * 启动时预拉候选池并填入播放队列（默认关）
 *
 * 打开后：应用启动后台请求一轮候选 → 清洗 → 取前 N 首直接填进播放队列（不自动播）。
 * 好处是进探索页时队列已经就绪；代价是启动后有几秒在跑网络，且**不落缓存**
 * （每次启动都重新拉，见 HeartRadio 的 USE_POOL_CACHE）。
 */
export const K_STARTUP_POOL: string = 'recommend_startup_pool';
/**
 * 「挑了但没听」的临时排除时长（小时）
 *
 * 心动模式一次会挑出一屏歌；如果用户没听，这些歌先放进临时排除池，
 * 在设定的时长内不再出现在播放列表里。真的播过则升级成长期排除。
 */
export const K_TEMP_EXCLUDE_HOURS: string = 'recommend_temp_exclude_hours';
/** 可选的临时排除时长（小时） */
export const TEMP_EXCLUDE_CHOICES: number[] = [6, 12, 24, 72, 168];
/**
 * 「听过的歌」冷却多久（小时）
 *
 * 听过不等于永久排除：冷却结束后它照常回到候选池，只是回来时带一点加权
 * （见 HeartRadio 里的 RETURNING_BOOST）。默认 72 小时（3 天）。
 */
export const K_PLAYED_COOLDOWN_HOURS: string = 'recommend_played_cooldown_hours';
/** 云端默认地址：只填 key 也能直接用 DeepSeek */
export const DEFAULT_CLOUD_BASE: string = 'https://api.deepseek.com/v1';
export const K_AI_CLOUD_BASE: string = 'recommend_ai_cloud_base';
export const K_AI_CLOUD_KEY: string = 'recommend_ai_cloud_key';
export const K_AI_CLOUD_MODEL: string = 'recommend_ai_cloud_model';
/** 种子模式（以歌找歌）总开关：发现相似页 / 种子召回用 */
export const K_SEED_ENABLED: string = 'heart_seed_enabled';
/** 种子召回是否用「同歌手 / 关键词单曲」两路 */
export const K_SEED_CHANNELS: string = 'heart_seed_channels';
/** 种子召回是否用「关键词歌单」这一路 */
export const K_SEED_PLAYLISTS: string = 'heart_seed_playlists';
/** 种子候选占池子的比例上限：防止「越听越窄」 */
export const K_SEED_SHARE: string = 'heart_seed_share_enabled';
/** 种子候选占比上限（%） */
export const K_SEED_SHARE_PERCENT: string = 'heart_seed_share_percent';
/** 种子会话里的反馈是否打折（×0.5） */
export const K_SEED_FEEDBACK: string = 'heart_seed_feedback_discount';
/** 同艺人每批上限开关 */
export const K_ARTIST_CAP: string = 'heart_artist_cap_enabled';
/** 同艺人每批最多几首 */
export const K_ARTIST_CAP_PER_BATCH: string = 'heart_artist_cap_per_batch';
/** 相似歌曲接口（QQ 非官方）：「以歌找歌」补充召回，默认关 */
export const K_SIMILAR_RECALL: string = 'heart_similar_recall';
/** 相似召回用最近多少首历史当种子（20 / 30 / 40） */
export const K_SIMILAR_SEEDS: string = 'heart_similar_seeds';
/** ε 探索比例（%，0~40，默认 15）：越大越愿意试新方向，越小越保守 */
export const K_EXPLORE_PERCENT: string = 'heart_explore_percent';
/** 每批新歌比例下限（%，0~50，默认 0 = 不要求） */
export const K_NEW_SONG_PERCENT: string = 'heart_new_song_percent';
/** 年代多样性护栏：同一批里同一年代占比不超过 50% */
export const K_ERA_DIVERSITY: string = 'heart_era_diversity';
/** 专辑多样性护栏：同一批里同一张专辑占比不超过 25% */
export const K_ALBUM_DIVERSITY: string = 'heart_album_diversity';

/** 池子大小的可选范围与步进 */
export const HEART_POOL_MIN: number = 500;
export const HEART_POOL_MAX: number = 8000;
export const HEART_POOL_STEP: number = 500;

/**
 * 旧设置文件里的画像字段（只读一次，随后搬进 heart_profile.json）
 *
 * 这些字段以前跟着 28 项心动设置一起同步：`importedKeywords` 同时装「导入歌单分析词」
 * 「云端自动重算词」「用户手改词」，谁后写谁赢；`profileDesc` 与画像快照不同文件，
 * 恢复顺序一变就出现「词是新的、向量是旧的」。v2 起画像数据只有一份（ProfileStore），
 * 这里保留结构只为把老用户的词 / 自述 / 计数搬过去，搬完就从设置文件里消失。
 */
export class LegacyProfileFields {
  importedKeywords: string[] = [];
  profileDesc: string = '';
  importedAt: number = 0;
  importedUsed: number = 0;
  importedPlays: number = 0;
  lastAutoRefreshAt: number = 0;
}

/** 落盘结构（字段全部可选：老文件里可能缺字段，缺的用默认值） */
interface RecommendSettingsData {
  version?: number;
  source?: string;
  /** 原唱优先：默认开（实验功能，可关掉对比效果） */
  preferOriginal?: boolean;
  /** 启动时预加载心动模式列表：默认关 */
  preloadHeart?: boolean;
  /** 心动模式候选池上限：默认 3000 */
  poolLimit?: number;
  /** 心动模式总开关：默认关 */
  heartEnabled?: boolean;
  /** 上次导入的口味歌单（QQ 音乐歌单 ID）与规模，用来预填输入框 */
  lastImportTid?: number;
  lastImportCount?: number;
  lastImportAt?: number;
  shuangeEnabled?: boolean;
  aiKeywordsEnabled?: boolean;
  aiKeywordMode?: string;
  /** auto=有模型就用、失败降级规则；rule=纯规则；llm=优先模型（失败仍降级规则） */
  keywordGenMode?: string;
  startupPoolEnabled?: boolean;
  tempExcludeHours?: number;
  playedCooldownHours?: number;
  /** 收藏的歌在每批里均匀打散 */
  likedSpread?: boolean;
  /** 候选池里的收藏歌被过滤掉的概率（0~100） */
  likedDropPercent?: number;
  /** 是否让「收藏的在线歌单」参与召回 */
  collectedChannel?: boolean;
  /** 「出过但没看到」是否要短冷却 */
  shownCooldownEnabled?: boolean;
  /** 短冷却分钟数 */
  shownCooldownMinutes?: number;
  importedKeywords?: string[];
  /** 探索页首次进入的说明页是否看过 */
  seenExploreIntro?: boolean;
  /** 是否把云端模型的 API Key 一起同步到网盘（默认关） */
  syncCloudKey?: boolean;
  /** 智能打标总开关（本地标记 + 初筛 + 云端打标 + 重排） */
  tagMode?: boolean;
  /** 旧设置项：每首歌的标签个数（新提示词由维度配额决定，仅保留兼容） */
  tagCount?: number;
  /** 歌词探测（语种/纯音乐/片段） */
  lyricProbe?: boolean;
  /** 用歌词用字判语种 */
  lyricLang?: boolean;
  /** 平台语种字段（QQ language） */
  platformLang?: boolean;
  /** 云端打标思考模式 */
  aiThinking?: boolean;
  /** 库外标签云端归一 */
  tagCloudNorm?: boolean;
  /** 启用的标签维度（逗号分隔） */
  tagDims?: string;
  /** 标签维度默认值版本（1 = 2026-12 起包含主题/速度的完整默认维度） */
  tagDimsVersion?: number;
  /** 现算关键词缓存 */
  aiWordsText?: string;
  aiWordsAt?: number;
  /** 打标最短间隔（秒）/ 上次结束时间 */
  tagIntervalSec?: number;
  tagLastRunAt?: number;
  /** 候选池重新加载时是否清关键词缓存 */
  kwRefreshOnReload?: boolean;
  /** 关键词近期窗口 / 双窗口 / 体检入口 */
  kwRecentWindow?: number;
  kwDualWindow?: boolean;
  tasteCheckupEnabled?: boolean;
  exploreIntroVersion?: number;
  /** 用户自己写的画像描述（可选，会带进云端关键词提示词） */
  profileDesc?: string;
  importedAt?: number;
  importedUsed?: number;
  importedPlays?: number;
  kwExpireEnabled?: boolean;
  kwExpireDays?: number;
  kwDecayEnabled?: boolean;
  kwDecayBuilds?: number;
  kwAutoRefreshEnabled?: boolean;
  kwAutoRefreshPlays?: number;
  kwLastAutoRefreshAt?: number;
  kwPeriodicDays?: number;
  // ---- 种子模式（以歌找歌）与防固化护栏（旧文件缺省走默认值）
  seedEnabled?: boolean;
  seedUseChannels?: boolean;
  seedUsePlaylists?: boolean;
  seedShareEnabled?: boolean;
  seedSharePercent?: number;
  seedFeedbackDiscount?: boolean;
  artistCapEnabled?: boolean;
  artistCapPerBatch?: number;
  similarRecallEnabled?: boolean;
  similarSeedCount?: number;
  explorePercent?: number;
  newSongPercent?: number;
  eraDiversity?: boolean;
  albumDiversity?: boolean;
  aiCloudBase?: string;
  aiCloudKey?: string;
  aiCloudModel?: string;
}

export class RecommendSettings {
  private static instance: RecommendSettings | null = null;

  static getInstance(): RecommendSettings {
    if (RecommendSettings.instance === null) {
      RecommendSettings.instance = new RecommendSettings();
    }
    return RecommendSettings.instance;
  }

  private file: string = '';
  private inited: boolean = false;

  /** 是否已经 init（读过设置文件）：ProfileService 迁移旧画像字段前要确认它是 true */
  get ready(): boolean {
    return this.inited;
  }

  // ---------------------------------------------------------------- 默认值
  /** 推荐来源默认酷我，与改动前一致 */
  private source: string = 'kw';
  /**
   * 原唱优先（实验）：默认开
   *
   * 关掉后：池子里不再按「原唱嫌疑」替换同名版本，打分也不再扣 cover 分 ——
   * 同一个歌名的翻唱、Live、伴奏会和原唱平等竞争。留着开关是为了让你能 A/B 对比。
   */
  private preferOriginal: boolean = true;
  /**
   * 启动时预加载心动模式列表：默认关
   *
   * 开：应用启动后后台先把候选池建好并落盘，第一次点「探索」直接用缓存出歌（秒开），
   *     代价是启动那十几秒会有一轮网络请求。
   * 关：第一次进探索页现拉（实测 20 秒左右），之后再进就走缓存。
   */
  /**
   * 启动预加载（**已停用**，默认关）
   *
   * 现在心动模式的取数时机只有两个：设置页手动「重新加载」、探索页「换新」，
   * 以及池子刷完后的自动补池。启动时不再预热，所以这个开关在界面上已经隐藏；
   * 字段保留是为了兼容旧设置文件（读到也强制按 false 处理）。
   */
  private preloadHeart: boolean = false;
  /**
   * 心动模式候选池上限
   *
   * 池子越大召回越宽（长尾越多），但建池时间、内存、评分成本线上升。默认 3000 是
   * 实测「够翻一晚上、又不至于慢」的位置；界面按 500 一档增减。
   */
  private poolLimit: number = 3000;
  /** 心动模式总开关：默认关（关着走原版逻辑） */
  private heartEnabled: boolean = false;
  /** 上次成功导入的歌单 ID（0 = 没导入过） */
  private lastImportTid: number = 0;
  /** 上次导入的歌数 */
  private lastImportCount: number = 0;
  /** 上次导入时间戳 */
  private lastImportAt: number = 0;
  /** 推荐页「刷歌」栏目是否显示（默认显示） */
  private shuangeEnabled: boolean = true;
  /** AI 推荐词（端侧模型把画像翻成搜索词）：默认关 */
  private aiKeywordsEnabled: boolean = false;
  /** 关键词来源：'off' | 'local' | 'device' | 'cloud'，默认 off */
  private aiKeywordMode: string = 'off';
  /** 关键词生成方式：'auto' | 'rule' | 'llm'，默认 auto */
  private keywordGenMode: string = 'auto';
  /** 启动时预拉候选池并填队列：默认关 */
  private startupPoolEnabled: boolean = false;
  /** 临时排除时长（小时），默认 24 */
  private tempExcludeHours: number = 24;
  /** 听过的歌冷却时长（小时），默认 72 */
  private playedCooldownHours: number = 72;
  private likedSpread: boolean = true;
  private likedDropPercent: number = 100;
  private collectedChannel: boolean = false;
  private shownCooldownEnabled: boolean = true;
  private shownCooldownMinutes: number = 120;
  /** 旧设置里的画像字段：读到就暂存，等 ProfileService 取走（不再写回） */
  private legacyProfile: LegacyProfileFields | null = null;
  /** 设置文件里是否还物理存在旧画像键（迁移取走内存值之后仍可能留在盘上） */
  private legacyOnDisk: boolean = false;
  /** 探索页说明页：看过就不再弹 */
  private seenExploreIntro: boolean = false;
  /** 云端 Key 是否随配置同步到网盘：默认关（网盘文件是明文的） */
  private syncCloudKey: boolean = false;
  /** 智能打标总开关：默认关（关着时整条链路都不跑） */
  private tagMode: boolean = false;
  /** 旧设置项：每首歌的标签个数（新提示词由维度配额决定，保留兼容） */
  private tagCount: number = 3;
  private lyricProbe: boolean = true;
  private lyricLang: boolean = true;
  private platformLang: boolean = true;
  private aiThinking: boolean = false;
  private tagCloudNorm: boolean = false;
  /** 默认启用风格/情绪/语种/年代/场景/主题/速度；每维配额合计 9–10 个标签 */
  private tagDims: string = '风格,情绪,语种,年代,场景,主题,速度';
  private tagDimsVersion: number = 1;
  private aiWordsText: string = '';
  private aiWordsAt: number = 0;
  private tagIntervalSec: number = 180;
  private tagLastRunAt: number = 0;
  private kwRefreshOnReload: boolean = true;
  private kwRecentWindow: number = 300;
  private kwDualWindow: boolean = true;
  private tasteCheckupEnabled: boolean = true;
  private exploreIntroVersion: number = 0;

  /** A：导入词有有效期 */
  private kwExpireEnabled: boolean = false;
  private kwExpireDays: number = 14;
  /** B：导入词按建池次数渐进淡出 */
  private kwDecayEnabled: boolean = true;
  private kwDecayBuilds: number = 8;
  /** C：听够了自动用云端重算一次画像 */
  private kwAutoRefreshEnabled: boolean = false;
  private kwAutoRefreshPlays: number = 60;
  /** 定期重算：每隔 N 天自动重算一次（0 = 关闭，改按播放量触发） */
  private kwPeriodicDays: number = 0;
  // ---------------------------------------------------------------- 种子模式与护栏
  /** 种子模式（以歌找歌）：默认开，但只有用户点「发现相似」才会用到 */
  private seedEnabled: boolean = true;
  /** 种子召回的「同歌手 / 关键词单曲」两路：默认开 */
  private seedUseChannels: boolean = true;
  /** 种子召回的「关键词歌单」一路：默认开 */
  private seedUsePlaylists: boolean = true;
  /** 种子候选占池子的比例上限：默认开、40%（定稿 §5 的护栏） */
  private seedShareEnabled: boolean = true;
  private seedSharePercent: number = 40;
  /** 种子会话里的反馈 ×0.5（定稿 §5） */
  private seedFeedbackDiscount: boolean = true;
  /** 同艺人每批上限：默认开、2 首（定稿 §5） */
  private artistCapEnabled: boolean = true;
  private artistCapPerBatch: number = 2;
  /**
   * 相似歌曲接口（QQ 非官方 rcmusic.similarSongRadioServer/get_simsongs）
   *
   * 默认关：接口随时可能失效，只在「以歌找歌」里作为补充召回（一次最多 5 首/种子）。
   */
  private similarRecallEnabled: boolean = false;
  /** 相似召回用最近多少首历史当种子（实测 40 首一跳过滤后约 130 首） */
  private similarSeedCount: number = 40;
  // ---------------------------------------------------------------- 探索 / 保守（可配置护栏）
  /** ε 探索比例（%）：默认 15，与旧的 HEART_EPS 一致 */
  private explorePercent: number = 15;
  /** 每批新歌比例下限（%）：默认 0（不强制），可在候选池页调高 */
  private newSongPercent: number = 0;
  /** 年代多样性：默认关，打开后同年年代每批最多一半 */
  private eraDiversity: boolean = false;
  /** 专辑多样性：默认关，打开后同专辑每批最多四分之一 */
  private albumDiversity: boolean = false;

  private aiCloudBase: string = DEFAULT_CLOUD_BASE;
  private aiCloudKey: string = '';
  private aiCloudModel: string = 'deepseek-chat';

  /**
   * 绑定沙箱目录并读回上次的选择。
   * EntryAbility.onCreate 里调一次，且必须早于界面创建（界面用 @StorageLink 订阅）。
   */
  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.inited = true;
    const text: string = this.read();
    if (text.length > 0) {
      try {
        this.apply(JSON.parse(text) as RecommendSettingsData);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'failed to parse recommend settings: %{public}s', JSON.stringify(e));
      }
    }
    this.publish();
  }

  private read(): string {
    try {
      if (!fs.accessSync(this.file)) {
        return '';
      }
      return fs.readTextSync(this.file);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to read recommend settings: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  private write(): void {
    if (!this.inited) {
      return;
    }
    const data: RecommendSettingsData = {
      version: SETTINGS_VERSION,
      source: this.source,
      preferOriginal: this.preferOriginal,
      preloadHeart: this.preloadHeart,
      poolLimit: this.poolLimit,
      heartEnabled: this.heartEnabled,
      lastImportTid: this.lastImportTid,
      lastImportCount: this.lastImportCount,
      lastImportAt: this.lastImportAt,
      shuangeEnabled: this.shuangeEnabled,
      aiKeywordsEnabled: this.aiKeywordsEnabled,
      aiKeywordMode: this.aiKeywordMode,
      keywordGenMode: this.keywordGenMode,
      startupPoolEnabled: this.startupPoolEnabled,
      tempExcludeHours: this.tempExcludeHours,
      playedCooldownHours: this.playedCooldownHours,
      likedSpread: this.likedSpread,
      likedDropPercent: this.likedDropPercent,
      collectedChannel: this.collectedChannel,
      shownCooldownEnabled: this.shownCooldownEnabled,
      shownCooldownMinutes: this.shownCooldownMinutes,
      seenExploreIntro: this.seenExploreIntro,
      syncCloudKey: this.syncCloudKey,
      tagMode: this.tagMode,
      tagCount: this.tagCount,
      lyricProbe: this.lyricProbe,
      lyricLang: this.lyricLang,
      platformLang: this.platformLang,
      aiThinking: this.aiThinking,
      tagCloudNorm: this.tagCloudNorm,
      tagDims: this.tagDims,
      tagDimsVersion: this.tagDimsVersion,
      aiWordsText: this.aiWordsText,
      aiWordsAt: this.aiWordsAt,
      tagIntervalSec: this.tagIntervalSec,
      tagLastRunAt: this.tagLastRunAt,
      kwRefreshOnReload: this.kwRefreshOnReload,
      kwRecentWindow: this.kwRecentWindow,
      kwDualWindow: this.kwDualWindow,
      tasteCheckupEnabled: this.tasteCheckupEnabled,
      exploreIntroVersion: this.exploreIntroVersion,
      kwExpireEnabled: this.kwExpireEnabled,
      kwExpireDays: this.kwExpireDays,
      kwDecayEnabled: this.kwDecayEnabled,
      kwDecayBuilds: this.kwDecayBuilds,
      kwAutoRefreshEnabled: this.kwAutoRefreshEnabled,
      kwAutoRefreshPlays: this.kwAutoRefreshPlays,
      kwPeriodicDays: this.kwPeriodicDays,
      seedEnabled: this.seedEnabled,
      seedUseChannels: this.seedUseChannels,
      seedUsePlaylists: this.seedUsePlaylists,
      seedShareEnabled: this.seedShareEnabled,
      seedSharePercent: this.seedSharePercent,
      seedFeedbackDiscount: this.seedFeedbackDiscount,
      artistCapEnabled: this.artistCapEnabled,
      artistCapPerBatch: this.artistCapPerBatch,
      similarRecallEnabled: this.similarRecallEnabled,
      similarSeedCount: this.similarSeedCount,
      explorePercent: this.explorePercent,
      newSongPercent: this.newSongPercent,
      eraDiversity: this.eraDiversity,
      albumDiversity: this.albumDiversity,
      aiCloudBase: this.aiCloudBase,
      aiCloudKey: this.aiCloudKey,
      aiCloudModel: this.aiCloudModel,
    };
    // 与画像一样走 tmp+rename：强杀不会把 recommend_settings.json 截成空文件
    if (!writeTextAtomic(this.file, JSON.stringify(data))) {
      hilog.warn(DOMAIN, TAG, 'failed to write recommend settings');
    } else {
      this.legacyOnDisk = false;
    }
  }

  private apply(data: RecommendSettingsData): void {
    if (data.version !== SETTINGS_VERSION) {
      return;
    }
    const source: string | undefined = data.source;
    if (source !== undefined && LIST_PLATFORMS.includes(source)) {
      this.source = source;
    }
    if (data.preferOriginal !== undefined) {
      this.preferOriginal = data.preferOriginal;
    }
    if (data.preloadHeart !== undefined) {
      this.preloadHeart = data.preloadHeart;
    }
    if (data.poolLimit !== undefined) {
      this.poolLimit = RecommendSettings.clampPool(data.poolLimit);
    }
    if (data.heartEnabled !== undefined) {
      this.heartEnabled = data.heartEnabled;
    }
    if (data.lastImportTid !== undefined) {
      this.lastImportTid = data.lastImportTid;
    }
    if (data.lastImportCount !== undefined) {
      this.lastImportCount = data.lastImportCount;
    }
    if (data.lastImportAt !== undefined) {
      this.lastImportAt = data.lastImportAt;
    }
    if (data.shuangeEnabled !== undefined) {
      this.shuangeEnabled = data.shuangeEnabled;
    }
    if (data.aiKeywordsEnabled !== undefined) {
      this.aiKeywordsEnabled = data.aiKeywordsEnabled;
      // 老版本的布尔开关：迁移成 local / off
      if (this.aiKeywordMode === 'off' && data.aiKeywordsEnabled) {
        this.aiKeywordMode = 'local';
      }
    }
    if (data.aiKeywordMode !== undefined) {
      this.aiKeywordMode = data.aiKeywordMode;
    }
    if (data.keywordGenMode !== undefined && KEYWORD_GEN_MODES.indexOf(data.keywordGenMode) >= 0) {
      this.keywordGenMode = data.keywordGenMode;
    }
    if (data.startupPoolEnabled !== undefined) {
      this.startupPoolEnabled = data.startupPoolEnabled;
    }
    if (data.tempExcludeHours !== undefined && data.tempExcludeHours > 0) {
      this.tempExcludeHours = data.tempExcludeHours;
    }
    if (data.playedCooldownHours !== undefined && data.playedCooldownHours > 0) {
      this.playedCooldownHours = data.playedCooldownHours;
    }
    if (data.likedSpread !== undefined) {
      this.likedSpread = data.likedSpread;
    }
    if (data.likedDropPercent !== undefined) {
      this.likedDropPercent = Math.max(0, Math.min(100, Math.round(data.likedDropPercent)));
    }
    if (data.collectedChannel !== undefined) {
      this.collectedChannel = data.collectedChannel;
    }
    if (data.shownCooldownEnabled !== undefined) {
      this.shownCooldownEnabled = data.shownCooldownEnabled;
    }
    if (data.shownCooldownMinutes !== undefined && data.shownCooldownMinutes > 0) {
      this.shownCooldownMinutes = data.shownCooldownMinutes;
    }
    // ---- 旧画像字段：只收集，不落到设置的内存状态里（等 ProfileService 取走）----
    let legacy: LegacyProfileFields | null = null;
    if (data.importedKeywords !== undefined) {
      legacy = legacy === null ? new LegacyProfileFields() : legacy;
      legacy.importedKeywords = data.importedKeywords;
    }
    if (data.seenExploreIntro !== undefined) {
      this.seenExploreIntro = data.seenExploreIntro;
    }
    if (data.syncCloudKey !== undefined) {
      this.syncCloudKey = data.syncCloudKey;
    }
    if (data.tagMode !== undefined) {
      this.tagMode = data.tagMode;
    }
    if (data.tagCount !== undefined && data.tagCount >= 2) {
      this.tagCount = data.tagCount;
    }
    if (data.lyricProbe !== undefined) {
      this.lyricProbe = data.lyricProbe;
    }
    if (data.lyricLang !== undefined) {
      this.lyricLang = data.lyricLang;
    }
    if (data.platformLang !== undefined) {
      this.platformLang = data.platformLang;
    }
    if (data.aiThinking !== undefined) {
      this.aiThinking = data.aiThinking;
    }
    if (data.tagCloudNorm !== undefined) {
      this.tagCloudNorm = data.tagCloudNorm;
    }
    if (data.tagDims !== undefined && data.tagDims.length > 0) {
      this.tagDims = data.tagDims;
    }
    if (data.tagDimsVersion === undefined || data.tagDimsVersion < 1) {
      // 旧版本的默认维度（还没出现过主题/速度满配）：升级到完整默认值；
      // 用户手动改过的维度保持不动。
      if (this.tagDims === '风格,情绪,语种,年代,速度,场景' || this.tagDims === '风格,情绪,场景') {
        this.tagDims = '风格,情绪,语种,年代,场景,主题,速度';
      }
      this.tagDimsVersion = 1;
    }
    if (data.aiWordsText !== undefined) {
      this.aiWordsText = data.aiWordsText;
    }
    if (data.aiWordsAt !== undefined) {
      this.aiWordsAt = data.aiWordsAt;
    }
    if (data.tagIntervalSec !== undefined && data.tagIntervalSec > 0) {
      this.tagIntervalSec = data.tagIntervalSec;
    }
    if (data.tagLastRunAt !== undefined) {
      this.tagLastRunAt = data.tagLastRunAt;
    }
    if (data.kwRefreshOnReload !== undefined) {
      this.kwRefreshOnReload = data.kwRefreshOnReload;
    }
    if (data.kwRecentWindow !== undefined && data.kwRecentWindow > 0) {
      this.kwRecentWindow = data.kwRecentWindow;
    }
    if (data.kwDualWindow !== undefined) {
      this.kwDualWindow = data.kwDualWindow;
    }
    if (data.tasteCheckupEnabled !== undefined) {
      this.tasteCheckupEnabled = data.tasteCheckupEnabled;
    }
    if (data.exploreIntroVersion !== undefined) {
      this.exploreIntroVersion = data.exploreIntroVersion;
    }
    if (data.profileDesc !== undefined) {
      legacy = legacy === null ? new LegacyProfileFields() : legacy;
      legacy.profileDesc = data.profileDesc;
    }
    if (data.importedAt !== undefined) {
      legacy = legacy === null ? new LegacyProfileFields() : legacy;
      legacy.importedAt = data.importedAt;
    }
    if (data.importedUsed !== undefined) {
      legacy = legacy === null ? new LegacyProfileFields() : legacy;
      legacy.importedUsed = data.importedUsed;
    }
    if (data.importedPlays !== undefined) {
      legacy = legacy === null ? new LegacyProfileFields() : legacy;
      legacy.importedPlays = data.importedPlays;
    }
    if (data.kwExpireEnabled !== undefined) {
      this.kwExpireEnabled = data.kwExpireEnabled;
    }
    if (data.kwExpireDays !== undefined && data.kwExpireDays > 0) {
      this.kwExpireDays = data.kwExpireDays;
    }
    if (data.kwDecayEnabled !== undefined) {
      this.kwDecayEnabled = data.kwDecayEnabled;
    }
    if (data.kwDecayBuilds !== undefined && data.kwDecayBuilds > 0) {
      this.kwDecayBuilds = data.kwDecayBuilds;
    }
    if (data.kwAutoRefreshEnabled !== undefined) {
      this.kwAutoRefreshEnabled = data.kwAutoRefreshEnabled;
    }
    if (data.kwAutoRefreshPlays !== undefined && data.kwAutoRefreshPlays > 0) {
      this.kwAutoRefreshPlays = data.kwAutoRefreshPlays;
    }
    if (data.kwLastAutoRefreshAt !== undefined) {
      legacy = legacy === null ? new LegacyProfileFields() : legacy;
      legacy.lastAutoRefreshAt = data.kwLastAutoRefreshAt;
    }
    if (legacy !== null) {
      this.legacyProfile = legacy;
      this.legacyOnDisk = true;
    }
    if (data.kwPeriodicDays !== undefined && data.kwPeriodicDays >= 0) {
      this.kwPeriodicDays = data.kwPeriodicDays;
    }
    if (data.seedEnabled !== undefined) {
      this.seedEnabled = data.seedEnabled;
    }
    if (data.seedUseChannels !== undefined) {
      this.seedUseChannels = data.seedUseChannels;
    }
    if (data.seedUsePlaylists !== undefined) {
      this.seedUsePlaylists = data.seedUsePlaylists;
    }
    if (data.seedShareEnabled !== undefined) {
      this.seedShareEnabled = data.seedShareEnabled;
    }
    if (data.seedSharePercent !== undefined && data.seedSharePercent >= 20 && data.seedSharePercent <= 90) {
      this.seedSharePercent = data.seedSharePercent;
    }
    if (data.seedFeedbackDiscount !== undefined) {
      this.seedFeedbackDiscount = data.seedFeedbackDiscount;
    }
    if (data.artistCapEnabled !== undefined) {
      this.artistCapEnabled = data.artistCapEnabled;
    }
    if (data.artistCapPerBatch !== undefined && data.artistCapPerBatch >= 1 && data.artistCapPerBatch <= 5) {
      this.artistCapPerBatch = data.artistCapPerBatch;
    }
    if (data.similarRecallEnabled !== undefined) {
      this.similarRecallEnabled = data.similarRecallEnabled;
    }
    if (data.similarSeedCount !== undefined && data.similarSeedCount >= 10 && data.similarSeedCount <= 60) {
      this.similarSeedCount = data.similarSeedCount;
    }
    if (data.explorePercent !== undefined) {
      this.explorePercent = Math.max(0, Math.min(40, Math.round(data.explorePercent)));
    }
    if (data.newSongPercent !== undefined) {
      this.newSongPercent = Math.max(0, Math.min(50, Math.round(data.newSongPercent)));
    }
    if (data.eraDiversity !== undefined) {
      this.eraDiversity = data.eraDiversity;
    }
    if (data.albumDiversity !== undefined) {
      this.albumDiversity = data.albumDiversity;
    }
    if (data.aiCloudBase !== undefined) {
      this.aiCloudBase = data.aiCloudBase;
    }
    if (data.aiCloudKey !== undefined) {
      this.aiCloudKey = data.aiCloudKey;
    }
    if (data.aiCloudModel !== undefined) {
      this.aiCloudModel = data.aiCloudModel;
    }
  }

  /** 把内存里的值同步到 AppStorage，界面据此实时刷新 */
  private publish(): void {
    try {
      AppStorage.setOrCreate(K_RECOMMEND_SOURCE, this.source);
      AppStorage.setOrCreate(K_PREFER_ORIGINAL, this.preferOriginal);
      AppStorage.setOrCreate(K_PRELOAD_HEART, this.preloadHeart);
      AppStorage.setOrCreate(K_HEART_POOL_LIMIT, this.poolLimit);
      AppStorage.setOrCreate(K_HEART_ENABLED, this.heartEnabled);
      AppStorage.setOrCreate(K_SHUANGE_ENABLED, this.shuangeEnabled);
      AppStorage.setOrCreate(K_AI_KEYWORDS_ENABLED, this.aiKeywordsEnabled);
      AppStorage.setOrCreate(K_AI_KEYWORD_MODE, this.aiKeywordMode);
      AppStorage.setOrCreate(K_KEYWORD_GEN_MODE, this.keywordGenMode);
      AppStorage.setOrCreate(K_STARTUP_POOL, this.startupPoolEnabled);
      AppStorage.setOrCreate(K_TEMP_EXCLUDE_HOURS, this.tempExcludeHours);
      AppStorage.setOrCreate(K_PLAYED_COOLDOWN_HOURS, this.playedCooldownHours);
      AppStorage.setOrCreate(K_AI_CLOUD_BASE, this.aiCloudBase);
      AppStorage.setOrCreate(K_AI_CLOUD_KEY, this.aiCloudKey);
      AppStorage.setOrCreate(K_AI_CLOUD_MODEL, this.aiCloudModel);
      AppStorage.setOrCreate(K_SEED_ENABLED, this.seedEnabled);
      AppStorage.setOrCreate(K_SEED_CHANNELS, this.seedUseChannels);
      AppStorage.setOrCreate(K_SEED_PLAYLISTS, this.seedUsePlaylists);
      AppStorage.setOrCreate(K_SEED_SHARE, this.seedShareEnabled);
      AppStorage.setOrCreate(K_SEED_SHARE_PERCENT, this.seedSharePercent);
      AppStorage.setOrCreate(K_SEED_FEEDBACK, this.seedFeedbackDiscount);
      AppStorage.setOrCreate(K_ARTIST_CAP, this.artistCapEnabled);
      AppStorage.setOrCreate(K_ARTIST_CAP_PER_BATCH, this.artistCapPerBatch);
      AppStorage.setOrCreate(K_SIMILAR_RECALL, this.similarRecallEnabled);
      AppStorage.setOrCreate(K_SIMILAR_SEEDS, this.similarSeedCount);
      AppStorage.setOrCreate(K_EXPLORE_PERCENT, this.explorePercent);
      AppStorage.setOrCreate(K_NEW_SONG_PERCENT, this.newSongPercent);
      AppStorage.setOrCreate(K_ERA_DIVERSITY, this.eraDiversity);
      AppStorage.setOrCreate(K_ALBUM_DIVERSITY, this.albumDiversity);
    } catch (e) {
      // AppStorage 在 Ability 生命周期里通常可用；环境不支持时界面自己会用
      // @StorageLink 的默认值，设置仍能改、能落盘。
      hilog.warn(DOMAIN, TAG, 'failed to publish recommend settings: %{public}s', JSON.stringify(e));
    }
  }

  // ---------------------------------------------------------------- 读取

  getSource(): string {
    return this.source;
  }

  /** 原唱优先是否开启（实验功能） */
  getPreferOriginal(): boolean {
    return this.preferOriginal;
  }

  /** 启动时是否预加载心动模式列表（默认 false） */
  getPreloadHeart(): boolean {
    // 启动预加载已停用：无论设置文件里是什么，一律返回 false
    return false;
  }

  /** 候选池上限（当前值） */
  getPoolLimit(): number {
    return this.poolLimit;
  }

  /** 心动模式总开关是否打开（关着 = 原版行为） */
  getHeartEnabled(): boolean {
    return this.heartEnabled;
  }

  /** 把任意输入夹到合法范围并对齐到步进 */
  static clampPool(value: number): number {
    let v: number = Math.round(value / HEART_POOL_STEP) * HEART_POOL_STEP;
    if (v < HEART_POOL_MIN) {
      v = HEART_POOL_MIN;
    }
    if (v > HEART_POOL_MAX) {
      v = HEART_POOL_MAX;
    }
    return v;
  }

  // ---------------------------------------------------------------- 写入

  /** 切换推荐来源（标题栏那颗来源胶囊点选时调），改完落盘、下次进页面还是它 */
  setSource(value: string): void {
    if (!LIST_PLATFORMS.includes(value) || value === this.source) {
      return;
    }
    this.source = value;
    AppStorage.setOrCreate(K_RECOMMEND_SOURCE, value);
    this.write();
  }

  /** 开关心动模式总开关：关掉后所有实验功能立即失效（下次建池生效） */
  setHeartEnabled(value: boolean): void {
    if (value === this.heartEnabled) {
      return;
    }
    this.heartEnabled = value;
    AppStorage.setOrCreate(K_HEART_ENABLED, value);
    this.write();
  }

  /** 设置候选池上限（下一次建池生效） */
  setPoolLimit(value: number): void {
    const next: number = RecommendSettings.clampPool(value);
    if (next === this.poolLimit) {
      return;
    }
    this.poolLimit = next;
    AppStorage.setOrCreate(K_HEART_POOL_LIMIT, next);
    this.write();
  }

  /** 开关「启动时预加载心动模式」：只影响下次启动，不改当前会话 */
  setPreloadHeart(value: boolean): void {
    if (value === this.preloadHeart) {
      return;
    }
    this.preloadHeart = value;
    AppStorage.setOrCreate(K_PRELOAD_HEART, value);
    this.write();
  }

  /** 开关「原唱优先」：改完落盘，心动模式下一次刷新候选池时生效 */
  setPreferOriginal(value: boolean): void {
    if (value === this.preferOriginal) {
      return;
    }
    this.preferOriginal = value;
    AppStorage.setOrCreate(K_PREFER_ORIGINAL, value);
    this.write();
  }
  /**
   * 同步恢复（WebDAV 配置同步）时写入推荐来源
   *
   * 合法值只有 LIST_PLATFORMS 里那几个平台键（见 core/music/MusicList.ets）：
   * 空串 / 未知来源一律忽略，保持本机原值 —— 推荐页的取数分支只认这些键，
   * 写进野值只会让首页取不到数据。合法时只写内存 + 落盘 + publish 到 AppStorage，
   * 不弹窗、不打断播放。未 init 时只更新内存与 AppStorage，write() 自己会跳过落盘。
   */
  applySynced(source: string): void {
    if (!LIST_PLATFORMS.includes(source)) {
      return;
    }
    this.source = source;
    this.write();
    this.publish();
  }

  /** 推荐页「刷歌」栏目是否显示 */
  isShuangeEnabled(): boolean {
    return this.shuangeEnabled;
  }

  /** 开关「刷歌」栏目：改完落盘，推荐页下一次渲染生效 */
  setShuangeEnabled(value: boolean): void {
    if (value === this.shuangeEnabled) {
      return;
    }
    this.shuangeEnabled = value;
    AppStorage.setOrCreate(K_SHUANGE_ENABLED, value);
    this.write();
  }

  /** 是否用端侧模型生成搜索关键词 */
  isAiKeywordsEnabled(): boolean {
    return this.aiKeywordsEnabled;
  }

  /** 开关「AI 推荐词」：下次建池生效 */
  setAiKeywordsEnabled(value: boolean): void {
    if (value === this.aiKeywordsEnabled) {
      return;
    }
    this.aiKeywordsEnabled = value;
    AppStorage.setOrCreate(K_AI_KEYWORDS_ENABLED, value);
    this.write();
  }

  /** 上次导入的歌单 ID（0 = 没导入过） */
  getLastImportTid(): number {
    return this.lastImportTid;
  }

  /** 上次导入的歌数（用于界面提示） */
  getLastImportCount(): number {
    return this.lastImportCount;
  }

  /** 上次导入时间戳（毫秒） */
  getLastImportAt(): number {
    return this.lastImportAt;
  }

  /** 记下这次导入：下次进设置页会把 ID 预填回输入框 */
  setLastImport(tid: number, count: number): void {
    this.lastImportTid = tid;
    this.lastImportCount = count;
    this.lastImportAt = Date.now();
    this.write();
  }

  /** 关键词来源模式：off / local / device / cloud */
  getAiKeywordMode(): string {
    return this.aiKeywordMode;
  }

  /** 切换关键词来源：off 就是完全用原来的本地切词 */
  setAiKeywordMode(mode: string): void {
    if (mode === this.aiKeywordMode) {
      return;
    }
    this.aiKeywordMode = mode;
    AppStorage.setOrCreate(K_AI_KEYWORD_MODE, mode);
    this.write();
  }

  /** 关键词生成方式：auto / rule / llm */
  getKeywordGenMode(): string {
    return this.keywordGenMode;
  }

  setKeywordGenMode(mode: string): void {
    if (mode === this.keywordGenMode || KEYWORD_GEN_MODES.indexOf(mode) < 0) {
      return;
    }
    this.keywordGenMode = mode;
    AppStorage.setOrCreate(K_KEYWORD_GEN_MODE, mode);
    this.write();
  }

  getAiCloudBase(): string {
    return this.aiCloudBase;
  }

  getAiCloudKey(): string {
    return this.aiCloudKey;
  }

  getAiCloudModel(): string {
    return this.aiCloudModel;
  }

  /** 云端配置：base_url 形如 https://api.deepseek.com/v1 */
  setAiCloud(base: string, key: string, model: string): void {
    // 地址留空就用默认（多数人只填 key，不该因为漏填地址而静默失败）
    this.aiCloudBase = base.trim().length > 0 ? base.trim() : DEFAULT_CLOUD_BASE;
    this.aiCloudKey = key.trim();
    this.aiCloudModel = model.trim().length > 0 ? model.trim() : 'deepseek-chat';
    // key 只打长度，不打内容：日志可能被贴到别处
    hilog.info(0x0001, 'RecommendSettings', '云端配置已写入：base=%{public}s，key 长度=%{public}d，model=%{public}s，当前模式=%{public}s',
      this.aiCloudBase, this.aiCloudKey.length, this.aiCloudModel, this.aiKeywordMode);
    AppStorage.setOrCreate(K_AI_CLOUD_BASE, this.aiCloudBase);
    AppStorage.setOrCreate(K_AI_CLOUD_KEY, this.aiCloudKey);
    AppStorage.setOrCreate(K_AI_CLOUD_MODEL, this.aiCloudModel);
    this.write();
  }

  /** 启动时是否预拉候选池并填队列 */
  isStartupPoolEnabled(): boolean {
    return this.startupPoolEnabled;
  }

  /** 开关「启动预填队列」：重启后生效 */
  setStartupPoolEnabled(value: boolean): void {
    if (value === this.startupPoolEnabled) {
      return;
    }
    this.startupPoolEnabled = value;
    AppStorage.setOrCreate(K_STARTUP_POOL, value);
    this.write();
  }

  /** 临时排除时长（毫秒）：挑了但没听的歌，这段时间内不再出现 */
  getTempExcludeMs(): number {
    return this.tempExcludeHours * 60 * 60 * 1000;
  }

  getTempExcludeHours(): number {
    return this.tempExcludeHours;
  }

  setTempExcludeHours(hours: number): void {
    if (hours <= 0 || hours === this.tempExcludeHours) {
      return;
    }
    this.tempExcludeHours = hours;
    AppStorage.setOrCreate(K_TEMP_EXCLUDE_HOURS, hours);
    this.write();
    // 实时生效：把还在排除期的「挑了没听」条目按新时长重算
    HeartSeen.getInstance().reapplyCooldown(this.getTempExcludeMs(), false);
  }

  /** 听过的歌冷却时长（毫秒） */
  getPlayedCooldownMs(): number {
    return this.playedCooldownHours * 60 * 60 * 1000;
  }

  getPlayedCooldownHours(): number {
    return this.playedCooldownHours;
  }

  setPlayedCooldownHours(hours: number): void {
    if (hours <= 0 || hours === this.playedCooldownHours) {
      return;
    }
    this.playedCooldownHours = hours;
    AppStorage.setOrCreate(K_PLAYED_COOLDOWN_HOURS, hours);
    this.write();
    // 实时生效：把还在冷却期的「听过」条目按新时长重算
    HeartSeen.getInstance().reapplyCooldown(this.getPlayedCooldownMs(), true);
  }

  /** 收藏歌是否在每批里均匀打散 */
  isLikedSpread(): boolean {
    return this.likedSpread;
  }

  setLikedSpread(on: boolean): void {
    if (on === this.likedSpread) {
      return;
    }
    this.likedSpread = on;
    this.write();
  }

  /** 收藏歌被过滤的概率（0~100） */
  getLikedDropPercent(): number {
    return this.likedDropPercent;
  }

  setLikedDropPercent(pct: number): void {
    const v: number = Math.max(0, Math.min(100, Math.round(pct)));
    if (v === this.likedDropPercent) {
      return;
    }
    this.likedDropPercent = v;
    this.write();
  }

  /** 收藏的在线歌单是否参与召回 */
  isCollectedChannel(): boolean {
    return this.collectedChannel;
  }

  setCollectedChannel(on: boolean): void {
    if (on === this.collectedChannel) {
      return;
    }
    this.collectedChannel = on;
    this.write();
  }

  isShownCooldownEnabled(): boolean {
    return this.shownCooldownEnabled;
  }

  setShownCooldownEnabled(on: boolean): void {
    if (on === this.shownCooldownEnabled) {
      return;
    }
    this.shownCooldownEnabled = on;
    this.write();
  }

  getShownCooldownMinutes(): number {
    return this.shownCooldownMinutes;
  }

  getShownCooldownMs(): number {
    return this.shownCooldownMinutes * 60 * 1000;
  }

  setShownCooldownMinutes(minutes: number): void {
    if (minutes <= 0 || minutes === this.shownCooldownMinutes) {
      return;
    }
    this.shownCooldownMinutes = minutes;
    this.write();
  }

  // ---------------------------------------------------------------- 画像关键词：三组更新策略
  /**
   * 关键词的「词」与画像统计已经搬到 heart_profile.json（ProfileService 读写）；
   * 这里只留策略：用不用有效期 / 淡出 / 自动重算，以及阈值。设置与画像各有各的版本号，
   * 恢复时先设置、再画像，不会互相覆盖。
   */

  /** A：有效期 */
  isKwExpireEnabled(): boolean { return this.kwExpireEnabled; }
  getKwExpireDays(): number { return this.kwExpireDays; }
  setKwExpire(enabled: boolean, days: number): void {
    this.kwExpireEnabled = enabled;
    if (days > 0) { this.kwExpireDays = days; }
    this.write();
  }

  /** B：渐进淡出 */
  isKwDecayEnabled(): boolean { return this.kwDecayEnabled; }
  getKwDecayBuilds(): number { return this.kwDecayBuilds; }
  setKwDecay(enabled: boolean, builds: number): void {
    this.kwDecayEnabled = enabled;
    if (builds > 0) { this.kwDecayBuilds = builds; }
    this.write();
  }

  /** C：听够自动重算 */
  isKwAutoRefreshEnabled(): boolean { return this.kwAutoRefreshEnabled; }
  getKwAutoRefreshPlays(): number { return this.kwAutoRefreshPlays; }
  setKwAutoRefresh(enabled: boolean, plays: number): void {
    this.kwAutoRefreshEnabled = enabled;
    if (plays > 0) { this.kwAutoRefreshPlays = plays; }
    this.write();
  }

  /**
   * C 策略每天最多重算几次（硬上限）
   *
   * 为什么要有它：C 是**会自动花钱**的策略。阈值按「听了多少首」算，
   * 一天听两三百首就会连续触发好几次，用户很难察觉。这里按 24 小时硬压成 1 次。
   */
  getKwAutoRefreshPerDay(): number {
    return 1;
  }

  /** 探索页说明页是否已经看过 */
  isExploreIntroSeen(): boolean {
    return this.seenExploreIntro;
  }

  /** 重置「说明页已看过」标记：下次进探索页会再弹一次（测试用） */
  resetExploreIntroSeen(): void {
    this.seenExploreIntro = false;
    this.write();
  }

  /** 标记说明页已看过（不再自动弹） */
  markExploreIntroSeen(): void {
    if (this.seenExploreIntro) {
      return;
    }
    this.seenExploreIntro = true;
    this.write();
  }

  /** API Key 是否随配置同步到网盘 */
  isSyncCloudKey(): boolean {
    return this.syncCloudKey;
  }

  /**
   * 开关「同步 API Key 到网盘」
   *
   * 默认关：网盘上的配置文件是**明文 JSON**，谁拿到那个目录谁就能看到 key。
   * 打开后换手机不用重填，但要自己承担这个风险（建议只在自己的私有网盘开）。
   */
  setSyncCloudKey(value: boolean): void {
    if (value === this.syncCloudKey) {
      return;
    }
    this.syncCloudKey = value;
    this.write();
  }

  /** 定期重算的间隔（天）；0 = 不按天、改按播放量触发 */
  getKwPeriodicDays(): number {
    return this.kwPeriodicDays;
  }

  setKwPeriodicDays(days: number): void {
    if (days < 0 || days === this.kwPeriodicDays) {
      return;
    }
    this.kwPeriodicDays = days;
    this.write();
  }

  // ---------------------------------------------------------------- 种子模式与护栏

  isSeedEnabled(): boolean { return this.seedEnabled; }
  setSeedEnabled(on: boolean): void {
    if (on === this.seedEnabled) { return; }
    this.seedEnabled = on;
    this.write();
  }

  isSeedUseChannels(): boolean { return this.seedUseChannels; }
  setSeedUseChannels(on: boolean): void {
    if (on === this.seedUseChannels) { return; }
    this.seedUseChannels = on;
    this.write();
  }

  isSeedUsePlaylists(): boolean { return this.seedUsePlaylists; }
  setSeedUsePlaylists(on: boolean): void {
    if (on === this.seedUsePlaylists) { return; }
    this.seedUsePlaylists = on;
    this.write();
  }

  isSeedShareEnabled(): boolean { return this.seedShareEnabled; }
  getSeedSharePercent(): number { return this.seedSharePercent; }
  setSeedShare(enabled: boolean, percent: number): void {
    let pct: number = percent;
    if (pct < 20) { pct = 20; }
    if (pct > 90) { pct = 90; }
    if (enabled === this.seedShareEnabled && pct === this.seedSharePercent) { return; }
    this.seedShareEnabled = enabled;
    this.seedSharePercent = pct;
    this.write();
  }

  isSeedFeedbackDiscount(): boolean { return this.seedFeedbackDiscount; }
  setSeedFeedbackDiscount(on: boolean): void {
    if (on === this.seedFeedbackDiscount) { return; }
    this.seedFeedbackDiscount = on;
    this.write();
  }

  isSimilarRecallEnabled(): boolean { return this.similarRecallEnabled; }
  setSimilarRecall(on: boolean): void {
    if (on === this.similarRecallEnabled) { return; }
    this.similarRecallEnabled = on;
    this.write();
  }

  getSimilarSeedCount(): number { return this.similarSeedCount; }
  setSimilarSeedCount(count: number): void {
    let n: number = count;
    if (n < 10) { n = 10; }
    if (n > 60) { n = 60; }
    if (n === this.similarSeedCount) { return; }
    this.similarSeedCount = n;
    this.write();
  }

  // ---------------------------------------------------------------- 探索 / 保守

  getExplorePercent(): number { return this.explorePercent; }
  setExplorePercent(pct: number): void {
    const next: number = Math.max(0, Math.min(40, Math.round(pct)));
    if (next === this.explorePercent) { return; }
    this.explorePercent = next;
    this.write();
  }

  getNewSongPercent(): number { return this.newSongPercent; }
  setNewSongPercent(pct: number): void {
    const next: number = Math.max(0, Math.min(50, Math.round(pct)));
    if (next === this.newSongPercent) { return; }
    this.newSongPercent = next;
    this.write();
  }

  isEraDiversity(): boolean { return this.eraDiversity; }
  setEraDiversity(on: boolean): void {
    if (on === this.eraDiversity) { return; }
    this.eraDiversity = on;
    this.write();
  }

  isAlbumDiversity(): boolean { return this.albumDiversity; }
  setAlbumDiversity(on: boolean): void {
    if (on === this.albumDiversity) { return; }
    this.albumDiversity = on;
    this.write();
  }

  isArtistCapEnabled(): boolean { return this.artistCapEnabled; }
  getArtistCapPerBatch(): number { return this.artistCapPerBatch; }
  setArtistCap(enabled: boolean, perBatch: number): void {
    let cap: number = perBatch;
    if (cap < 1) { cap = 1; }
    if (cap > 5) { cap = 5; }
    if (enabled === this.artistCapEnabled && cap === this.artistCapPerBatch) { return; }
    this.artistCapEnabled = enabled;
    this.artistCapPerBatch = cap;
    this.write();
  }

  /**
   * 取走旧设置里的画像字段（只成功一次）
   *
   * 调用方是 ProfileService.init：取走之后这些字段不再参与设置的内存状态与落盘，
   * 下一次 write() 就会把老键从 recommend_settings.json 里彻底去掉。
   */
  takeLegacyProfileFields(): LegacyProfileFields | null {
    const legacy: LegacyProfileFields | null = this.legacyProfile;
    this.legacyProfile = null;
    return legacy;
  }

  /**
   * 清掉设置文件里的旧画像键（「重新开始」时用）
   *
   * 迁移只把值搬进画像、并没有立刻改写设置文件；如果用户紧接着清空画像，
   * 下次启动的迁移会把文件里残留的旧词再搬回来。这里强制落盘一次即可。
   */
  clearLegacyProfileFields(): void {
    this.legacyProfile = null;
    if (!this.legacyOnDisk) {
      return;
    }
    this.legacyOnDisk = false;
    this.write();
  }

  /** 智能打标是否开启 */
  isTagMode(): boolean {
    return this.tagMode;
  }

  setTagMode(value: boolean): void {
    if (value === this.tagMode) {
      return;
    }
    this.tagMode = value;
    this.write();
  }

  /** 每首歌的标签个数 */
  getTagCount(): number {
    return this.tagCount;
  }

  setTagCount(value: number): void {
    const next: number = value < 2 ? 2 : (value > 6 ? 6 : value);
    if (next === this.tagCount) {
      return;
    }
    this.tagCount = next;
    this.write();
  }

  isLyricProbe(): boolean { return this.lyricProbe; }
  setLyricProbe(value: boolean): void {
    if (value === this.lyricProbe) { return; }
    this.lyricProbe = value;
    this.write();
  }

  isLyricLang(): boolean { return this.lyricLang; }
  setLyricLang(value: boolean): void {
    if (value === this.lyricLang) { return; }
    this.lyricLang = value;
    this.write();
  }

  isPlatformLang(): boolean { return this.platformLang; }
  setPlatformLang(value: boolean): void {
    if (value === this.platformLang) { return; }
    this.platformLang = value;
    this.write();
  }

  isAiThinking(): boolean { return this.aiThinking; }
  setAiThinking(value: boolean): void {
    if (value === this.aiThinking) { return; }
    this.aiThinking = value;
    this.write();
  }

  isTagCloudNorm(): boolean { return this.tagCloudNorm; }
  setTagCloudNorm(value: boolean): void {
    if (value === this.tagCloudNorm) { return; }
    this.tagCloudNorm = value;
    this.write();
  }

  getTagDims(): string[] {
    return this.tagDims.split(',').filter((d: string) => d.length > 0);
  }

  hasTagDim(dim: string): boolean {
    return this.getTagDims().indexOf(dim) >= 0;
  }

  setTagDims(dims: string[]): void {
    const next: string = dims.join(',');
    if (next === this.tagDims) { return; }
    this.tagDims = next;
    this.write();
  }

  getAiWords(): string[] {
    if (this.aiWordsText.length === 0) { return []; }
    return this.aiWordsText.split(',').filter((w: string) => w.length > 0);
  }

  getAiWordsAt(): number { return this.aiWordsAt; }

  setAiWords(words: string[]): void {
    this.aiWordsText = words.join(',');
    this.aiWordsAt = Date.now();
    this.write();
  }

  clearAiWords(): void {
    if (this.aiWordsText.length === 0) { return; }
    this.aiWordsText = '';
    this.aiWordsAt = 0;
    this.write();
  }

  getTagIntervalSec(): number { return this.tagIntervalSec; }
  setTagIntervalSec(value: number): void {
    if (value === this.tagIntervalSec) { return; }
    this.tagIntervalSec = value;
    this.write();
  }

  getTagLastRunAt(): number { return this.tagLastRunAt; }
  setTagLastRunAt(at: number): void {
    this.tagLastRunAt = at;
    this.write();
  }

  isKwRefreshOnReload(): boolean { return this.kwRefreshOnReload; }
  setKwRefreshOnReload(on: boolean): void {
    if (on === this.kwRefreshOnReload) { return; }
    this.kwRefreshOnReload = on;
    this.write();
  }

  getKwRecentWindow(): number { return this.kwRecentWindow; }
  setKwRecentWindow(n: number): void {
    if (n <= 0 || n === this.kwRecentWindow) { return; }
    this.kwRecentWindow = n;
    this.write();
  }

  isKwDualWindow(): boolean { return this.kwDualWindow; }
  setKwDualWindow(on: boolean): void {
    if (on === this.kwDualWindow) { return; }
    this.kwDualWindow = on;
    this.write();
  }

  isTasteCheckupEnabled(): boolean { return this.tasteCheckupEnabled; }
  setTasteCheckupEnabled(on: boolean): void {
    if (on === this.tasteCheckupEnabled) { return; }
    this.tasteCheckupEnabled = on;
    this.write();
  }

  getExploreIntroVersion(): number { return this.exploreIntroVersion; }
  setExploreIntroVersion(v: number): void {
    if (v === this.exploreIntroVersion) { return; }
    this.exploreIntroVersion = v;
    this.write();
  }

}
