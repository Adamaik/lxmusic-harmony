import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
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
  shuangeEnabled?: boolean;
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
  private preloadHeart: boolean = true;
  /**
   * 心动模式候选池上限
   *
   * 池子越大召回越宽（长尾越多），但建池时间、内存、评分成本线上升。默认 3000 是
   * 实测「够翻一晚上、又不至于慢」的位置；界面按 500 一档增减。
   */
  private poolLimit: number = 3000;
  /** 心动模式总开关：默认关（关着走原版逻辑） */
  private heartEnabled: boolean = false;
  /** 推荐页「刷歌」栏目是否显示（默认显示） */
  private shuangeEnabled: boolean = true;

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
      shuangeEnabled: this.shuangeEnabled,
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
    if (data.shuangeEnabled !== undefined) {
      this.shuangeEnabled = data.shuangeEnabled;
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
    return this.preloadHeart;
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

}
