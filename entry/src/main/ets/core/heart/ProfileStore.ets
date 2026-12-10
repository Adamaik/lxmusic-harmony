/**
 * 心动模式 · 画像落盘（ProfileStore）
 *
 * 只做三件事：读文件、解析成 {@link ProfileStoreData}、原子写回。
 * 画像的「算什么」在 HeartProfile / ProfileService，落盘不掺业务。
 *
 * 与候选池的关系：
 *   heart_profile.json   画像（本文件）      —— 小、少写、必须原子
 *   heart_cache.ndjson   候选池（HeartCache）—— 大、常写、必须原子
 * 两个文件各有版本号与写锁，互不干扰：强杀时最多坏一个，不会「池在、画像空」。
 *
 * 旧版本这个类叫 HeartStore，文件里**只有**一个 profile 快照，没有关键词 / 自述 / 统计；
 * 这些以前存在 recommend_settings.json 里，恢复顺序一变就与画像错位。v2 起统一进画像文件，
 * 旧文件由 {@link parseProfileData} 原样识别并升级（不丢口味向量）。
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { readTextOrEmpty, writeTextAtomic, removeFileIfExists } from './HeartFile';
import { ProfileStoreData, parseProfileData } from './ProfileTypes';

const DOMAIN: number = 0x0001;
const TAG: string = 'ProfileStore';
const FILE_NAME: string = 'heart_profile.json';
/** 写盘防抖：一次播放会连着触发几次反馈，1.5 秒内的改动只落一次 */
const SAVE_DELAY_MS: number = 1500;

export class ProfileStore {
  private static instance: ProfileStore | null = null;

  static getInstance(): ProfileStore {
    if (ProfileStore.instance === null) {
      ProfileStore.instance = new ProfileStore();
    }
    return ProfileStore.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  /** 启动时解析出来的内容（ProfileService.init 取走一次） */
  private boot: ProfileStoreData | null = null;
  /** 当前最新的落盘内容（配置同步导出用） */
  private latest: ProfileStoreData | null = null;
  /** 待写的快照（防抖） */
  private pending: ProfileStoreData | null = null;
  /**
   * 惰性快照：反馈只标脏，真正 flush 时才生成快照
   *
   * 一次播放可能连着来好几条反馈，每条都 snapshot（128 维 + 三个 Map 转数组）没必要；
   * 1.5 秒后的那次才需要一份完整数据。
   */
  private pendingProvider: (() => ProfileStoreData) | null = null;
  private timer: number = -1;

  /** EntryAbility.onCreate 里调一次（早于界面，也早于 HeartEngine 构造） */
  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.inited = true;
    this.boot = this.read();
    this.latest = this.boot;
    hilog.info(DOMAIN, TAG, 'init: %{public}s',
      this.boot === null ? '没有历史画像' : '已恢复历史画像');
  }

  get ready(): boolean {
    return this.inited;
  }

  /**
   * 取启动快照（取完即空，避免重复恢复）
   *
   * 兼容旧调用方（HeartStore.takeBootSnapshot）。
   */
  takeBootSnapshot(): ProfileStoreData | null {
    const snap: ProfileStoreData | null = this.boot;
    this.boot = null;
    return snap;
  }

  /** 当前最新内容（只读；配置同步导出用） */
  currentSnapshot(): ProfileStoreData | null {
    return this.latest;
  }

  /** 从网盘配置恢复：立即落盘，并作废还在防抖队列里的旧快照 */
  restoreFromBackup(data: ProfileStoreData): boolean {
    if (!this.inited) {
      return false;
    }
    this.pending = null;
    this.pendingProvider = null;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    this.latest = data;
    const ok: boolean = this.writeNow(data);
    hilog.info(DOMAIN, TAG, 'restore from config: %{public}s', ok ? 'ok' : 'write failed');
    return ok;
  }

  /** 保存一份内容（防抖）；退出前调 flush 立即写 */
  save(data: ProfileStoreData): void {
    if (!this.inited) {
      return;
    }
    this.pending = data;
    this.latest = data;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.flush();
    }, SAVE_DELAY_MS);
  }

  /** 惰性保存：只登记「怎么生成快照」，防抖结束后才真正生成并写盘 */
  saveDeferred(provider: () => ProfileStoreData): void {
    if (!this.inited) {
      return;
    }
    this.pendingProvider = provider;
    this.pending = null;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.flush();
    }, SAVE_DELAY_MS);
  }

  /** 立即把待写内容落盘 */
  flush(): void {
    if (!this.inited) {
      return;
    }
    let data: ProfileStoreData | null = null;
    const provider: (() => ProfileStoreData) | null = this.pendingProvider;
    this.pendingProvider = null;
    if (provider !== null) {
      data = provider();
    } else if (this.pending !== null) {
      data = this.pending;
    }
    this.pending = null;
    if (data === null) {
      return;
    }
    this.latest = data;
    this.writeNow(data);
  }

  /** 有没有还没落盘的改动 */
  get hasPending(): boolean {
    return this.pending !== null || this.pendingProvider !== null;
  }

  /** 导出成一段 JSON（配置同步用；失败返回空串） */
  exportText(): string {
    const data: ProfileStoreData | null = this.latest;
    if (data === null) {
      return '';
    }
    try {
      return JSON.stringify(data);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'export failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  /** 导入一段 JSON（配置同步用）：解析成功就原子写回 */
  importText(text: string): boolean {
    const data: ProfileStoreData | null = parseProfileData(text);
    if (data === null) {
      return false;
    }
    return this.restoreFromBackup(data);
  }

  /** 卸载画像（用户点「重新开始」时用；文件与内存一起清） */
  clear(): void {
    this.pending = null;
    this.pendingProvider = null;
    this.latest = null;
    this.boot = null;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    if (this.file.length > 0) {
      removeFileIfExists(this.file);
    }
  }

  private writeNow(data: ProfileStoreData): boolean {
    if (this.file.length === 0) {
      return false;
    }
    const text: string = JSON.stringify(data);
    return writeTextAtomic(this.file, text);
  }

  private read(): ProfileStoreData | null {
    if (this.file.length === 0) {
      return null;
    }
    const text: string = readTextOrEmpty(this.file);
    if (text.length === 0) {
      return null;
    }
    const parsed: ProfileStoreData | null = parseProfileData(text);
    if (parsed === null) {
      hilog.warn(DOMAIN, TAG, '画像文件无法解析，按「没有画像」处理');
    }
    return parsed;
  }
}
