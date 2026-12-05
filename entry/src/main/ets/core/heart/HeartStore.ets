/**
 * 心动模式 · 画像落盘（P0）
 *
 * 背景：`HeartProfile` 的口味向量、亲和、黑名单、曝光本来**全在内存**，杀进程就归零 ——
 * 用户在探索页划走的「不感兴趣」、听出来的偏好，重启后等于没发生过。
 * 这个 Store 只做一件事：把画像快照定期写进沙箱，启动时读回来。
 *
 * 为什么单独一个文件而不是塞进 HeartProfile：画像要能跑在纯逻辑环境里（单测不 import
 * 任何 @kit.*），落盘是宿主侧的事，分开才不把 fs 拖进算法层。
 *
 * 写入策略：**1.5 秒防抖**。一次播放会触发若干次 observe（播放/跳过/收藏），
 * 每次都写文件既费 IO 又没必要；退出前调 `flush()` 保证最后一次一定落盘。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { HeartProfileSnapshot } from './HeartProfile';

const DOMAIN: number = 0x0001;
const TAG: string = 'HeartStore';
const FILE_NAME: string = 'heart_profile.json';
/** 写盘防抖：这段时间内的多次改动只落一次 */
const SAVE_DELAY_MS: number = 1500;

export class HeartStore {
  private static instance: HeartStore | null = null;

  static getInstance(): HeartStore {
    if (HeartStore.instance === null) {
      HeartStore.instance = new HeartStore();
    }
    return HeartStore.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  /** 启动时读到的快照（引擎构造时取走一次） */
  private boot: HeartProfileSnapshot | null = null;
  /** 当前最新的快照（供「配置同步」导出用；save/flush/init 时更新） */
  private latest: HeartProfileSnapshot | null = null;
  private pending: HeartProfileSnapshot | null = null;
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

  /** 引擎构造时取一次启动快照（取完即空，避免重复恢复） */
  takeBootSnapshot(): HeartProfileSnapshot | null {
    const snap: HeartProfileSnapshot | null = this.boot;
    this.boot = null;
    return snap;
  }

  /** 保存一份快照（防抖）；退出前可再调 flush 立即写 */
  save(snapshot: HeartProfileSnapshot): void {
    if (!this.inited) {
      return;
    }
    this.pending = snapshot;
    this.latest = snapshot;
    if (this.timer >= 0) {
      clearTimeout(this.timer);
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.flush();
    }, SAVE_DELAY_MS);
  }

  /** 立即把待写的快照落盘 */
  flush(): void {
    if (!this.inited || this.pending === null) {
      return;
    }
    const snapshot: HeartProfileSnapshot = this.pending;
    this.pending = null;
    try {
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(snapshot));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to write profile: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 当前最新画像（给「配置同步」导出用）
   *
   * 返回的是内存里的引用，调用方只读不要改。没跑过引擎时可能是启动时读到的旧快照。
   */
  currentSnapshot(): HeartProfileSnapshot | null {
    return this.latest;
  }

  /**
   * 从网盘配置恢复画像（换设备迁移用）
   *
   * **只写文件 + 更新 latest，不动正在运行的引擎**：HeartEngine 在构造时读一次快照，
   * 这里改内存里的画像会与引擎内部状态打架。界面提示「下次启动生效」，
   * 用户重进应用时 `init()` 就会读到这份。
   */
  restoreFromBackup(snapshot: HeartProfileSnapshot): boolean {
    if (!this.inited || snapshot === null || snapshot === undefined) {
      return false;
    }
    this.latest = snapshot;
    this.pending = null;
    try {
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(snapshot));
      } finally {
        fs.closeSync(handle);
      }
      hilog.info(DOMAIN, TAG, 'restored profile from config: steps=%{public}d',
        snapshot.steps === undefined ? 0 : snapshot.steps);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'restore failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  private read(): HeartProfileSnapshot | null {    try {
      if (!fs.accessSync(this.file)) {
        return null;
      }
      const text: string = fs.readTextSync(this.file);
      if (text.length === 0) {
        return null;
      }
      return JSON.parse(text) as HeartProfileSnapshot;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to read profile: %{public}s', JSON.stringify(e));
      return null;
    }
  }
}
