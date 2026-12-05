import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HeartSeen } from '../heart/HeartSeen';
import { LIST_PLATFORMS } from '../music/MusicList';

const DOMAIN: number = 0x0001;
const TAG: string = 'RecommendSettings';
const FILE_NAME: string = 'recommend_settings.json';
/** 落盘结构变了就 +1，读到不认识的版本按默认值处理 */
const SETTINGS_VERSION: number = 1;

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
/** 池子大小的可选范围与步进 */
export const HEART_POOL_MIN: number = 500;
export const HEART_POOL_MAX: number = 8000;
export const HEART_POOL_STEP: number = 500;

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
  startupPoolEnabled?: boolean;
  tempExcludeHours?: number;
  playedCooldownHours?: number;
  importedKeywords?: string[];
  /** 探索页首次进入的说明页是否看过 */
  seenExploreIntro?: boolean;
  /** 是否把云端模型的 API Key 一起同步到网盘（默认关） */
  syncCloudKey?: boolean;
  /** 智能打标总开关（本地标记 + 初筛 + 云端打标 + 重排） */
  tagMode?: boolean;
  /** 每首歌要几个标签（2~6） */
  tagCount?: number;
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
  /** 启动时预拉候选池并填队列：默认关 */
  private startupPoolEnabled: boolean = false;
  /** 临时排除时长（小时），默认 24 */
  private tempExcludeHours: number = 24;
  /** 听过的歌冷却时长（小时），默认 72 */
  private playedCooldownHours: number = 72;
  /** 歌单分析（本地或云端模型）得出的画像关键词：下一次建池直接用 */
  private importedKeywords: string[] = [];
  /** 探索页说明页：看过就不再弹 */
  private seenExploreIntro: boolean = false;
  /** 云端 Key 是否随配置同步到网盘：默认关（网盘文件是明文的） */
  private syncCloudKey: boolean = false;
  /** 智能打标总开关：默认关（关着时整条链路都不跑） */
  private tagMode: boolean = false;
  /** 每首歌的标签个数 */
  private tagCount: number = 3;
  /** 自定义画像描述：用户手写「我喜欢什么」，为空时只用行为数据 */
  private profileDesc: string = '';
  /** 什么时候建立的（A 的有效期从这一刻算） */
  private importedAt: number = 0;
  /** 建立之后被建池用过几次（B 的衰减按它算） */
  private importedUsed: number = 0;
  /** 建立之后又听了多少首（C 的自动重算按它算） */
  private importedPlays: number = 0;
  /** A：导入词有有效期 */
  private kwExpireEnabled: boolean = false;
  private kwExpireDays: number = 14;
  /** B：导入词按建池次数渐进淡出 */
  private kwDecayEnabled: boolean = true;
  private kwDecayBuilds: number = 8;
  /** C：听够了自动用云端重算一次画像 */
  private kwAutoRefreshEnabled: boolean = false;
  private kwAutoRefreshPlays: number = 60;
  /** C 策略上次自动重算的时间：用来限制「每天最多 N 次」 */
  private kwLastAutoRefreshAt: number = 0;
  /** 定期重算：每隔 N 天自动重算一次（0 = 关闭，改按播放量触发） */
  private kwPeriodicDays: number = 0;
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
      startupPoolEnabled: this.startupPoolEnabled,
      tempExcludeHours: this.tempExcludeHours,
      playedCooldownHours: this.playedCooldownHours,
      importedKeywords: this.importedKeywords,
      seenExploreIntro: this.seenExploreIntro,
      syncCloudKey: this.syncCloudKey,
      tagMode: this.tagMode,
      tagCount: this.tagCount,
      profileDesc: this.profileDesc,
      importedAt: this.importedAt,
      importedUsed: this.importedUsed,
      importedPlays: this.importedPlays,
      kwExpireEnabled: this.kwExpireEnabled,
      kwExpireDays: this.kwExpireDays,
      kwDecayEnabled: this.kwDecayEnabled,
      kwDecayBuilds: this.kwDecayBuilds,
      kwAutoRefreshEnabled: this.kwAutoRefreshEnabled,
      kwAutoRefreshPlays: this.kwAutoRefreshPlays,
      kwLastAutoRefreshAt: this.kwLastAutoRefreshAt,
      kwPeriodicDays: this.kwPeriodicDays,
      aiCloudBase: this.aiCloudBase,
      aiCloudKey: this.aiCloudKey,
      aiCloudModel: this.aiCloudModel,
    };
    try {
      const file = fs.openSync(this.file, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(data));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to write recommend settings: %{public}s', JSON.stringify(e));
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
    if (data.startupPoolEnabled !== undefined) {
      this.startupPoolEnabled = data.startupPoolEnabled;
    }
    if (data.tempExcludeHours !== undefined && data.tempExcludeHours > 0) {
      this.tempExcludeHours = data.tempExcludeHours;
    }
    if (data.playedCooldownHours !== undefined && data.playedCooldownHours > 0) {
      this.playedCooldownHours = data.playedCooldownHours;
    }
    if (data.importedKeywords !== undefined) {
      this.importedKeywords = data.importedKeywords;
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
    if (data.profileDesc !== undefined) {
      this.profileDesc = data.profileDesc;
    }
    if (data.importedAt !== undefined) {
      this.importedAt = data.importedAt;
    }
    if (data.importedUsed !== undefined) {
      this.importedUsed = data.importedUsed;
    }
    if (data.importedPlays !== undefined) {
      this.importedPlays = data.importedPlays;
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
      this.kwLastAutoRefreshAt = data.kwLastAutoRefreshAt;
    }
    if (data.kwPeriodicDays !== undefined && data.kwPeriodicDays >= 0) {
      this.kwPeriodicDays = data.kwPeriodicDays;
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
      AppStorage.setOrCreate(K_STARTUP_POOL, this.startupPoolEnabled);
      AppStorage.setOrCreate(K_TEMP_EXCLUDE_HOURS, this.tempExcludeHours);
      AppStorage.setOrCreate(K_PLAYED_COOLDOWN_HOURS, this.playedCooldownHours);
      AppStorage.setOrCreate(K_AI_CLOUD_BASE, this.aiCloudBase);
      AppStorage.setOrCreate(K_AI_CLOUD_KEY, this.aiCloudKey);
      AppStorage.setOrCreate(K_AI_CLOUD_MODEL, this.aiCloudModel);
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

  /** 歌单分析得出的画像关键词 */
  getImportedKeywords(): string[] {
    return this.importedKeywords;
  }

  /** 写入画像关键词（下一次建池生效；空数组 = 清掉） */
  setImportedKeywords(words: string[]): void {
    // 统一走「带时间戳」的版本：A 的有效期、B 的衰减计数都要从这一刻重新算
    this.setImportedKeywordsWithStamp(words);
  }

  // ---------------------------------------------------------------- 画像关键词：三组更新策略
  getImportedAt(): number { return this.importedAt; }
  getImportedUsed(): number { return this.importedUsed; }
  getImportedPlays(): number { return this.importedPlays; }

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

  /** 建池用掉一次导入词（B 的衰减计数） */
  bumpImportedUsed(): void {
    this.importedUsed += 1;
    this.write();
  }

  /** 又听了一首（C 的触发计数） */
  bumpImportedPlays(): void {
    this.importedPlays += 1;
    this.write();
  }

  /** 写入新的画像关键词（建立画像 / C 自动重算都用它，计数归零） */
  setImportedKeywordsWithStamp(words: string[]): void {
    this.importedKeywords = words;
    this.importedAt = words.length > 0 ? Date.now() : 0;
    this.importedUsed = 0;
    this.importedPlays = 0;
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

  /** 上次自动重算距今是否已超过 24 小时（超过才允许再来一次） */
  canAutoRefreshNow(): boolean {
    const gap: number = Date.now() - this.kwLastAutoRefreshAt;
    return this.kwLastAutoRefreshAt === 0 || gap >= 24 * 60 * 60 * 1000;
  }

  /** 记一次自动重算（成功后才调用） */
  markAutoRefreshDone(): void {
    this.kwLastAutoRefreshAt = Date.now();
    this.write();
  }

  getKwLastAutoRefreshAt(): number {
    return this.kwLastAutoRefreshAt;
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

  /** 用户手写的画像描述（空串 = 没写） */
  getProfileDesc(): string {
    return this.profileDesc;
  }

  /**
   * 保存手写画像描述
   *
   * 用途有两个：给云端生成召回词时当额外上下文；建池失败/冷启动时当兜底兴趣。
   * 长度截到 200 字：再长模型也不会更准，反而把提示词挤爆。
   */
  setProfileDesc(text: string): void {
    const next: string = text.length > 200 ? text.substring(0, 200) : text;
    if (next === this.profileDesc) {
      return;
    }
    this.profileDesc = next;
    this.write();
  }

}
