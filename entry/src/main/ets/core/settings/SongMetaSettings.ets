import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'SongMetaSettings';
const FILE_NAME: string = 'song_meta_settings.json';
/** 落盘结构变了就 +1，读到不认识的版本按默认值处理 */
const SETTINGS_VERSION: number = 1;

/**
 * 「歌曲列表显示别名与出处」这一项（设置 - 外观 → 歌曲列表）
 *
 * 管的是列表行上那两行字：
 *   第一行：歌名 + 别名（「ミギヒダリ (左右右右)」）
 *   第二行：歌手 - 关联出处（「tuki. - TV动画《最后可以再拜托您一件事吗》片头曲」）
 * 专辑不显示。
 *
 * 另外两项也在这一份文件里（同一个「歌曲信息显示」的口径，放一起省得再开一份存档）：
 *   - {@link K_SONG_META_PLAYER}：播放页要不要显示第一行的别名与第三行的出处（默认关）；
 *   - 播放页那个开关关掉时，播放页回到「歌名 + 歌手」两行。
 *
 * 为什么单开一个文件而不塞进 AppearanceSettings：那一份会被 WebDAV 配置同步整体搬来搬去
 * （applySynced 的参数表是写死的），往里加字段就得动同步那条链路；这一项只是显示开关，
 * 自己存一份 JSON 最省事，也不会影响外观那几项的存档格式。
 *
 * 存法与 AppearanceSettings 一致：一份 JSON 落在应用沙箱，同时写进 AppStorage ——
 * 列表用 @StorageLink 订阅，改完立刻重画。
 */
export const K_SONG_META: string = 'cfg_song_meta';
/** 默认**开**：别名与出处是这次新加的信息，默认就该看得见；不想要的去设置里关 */
export const SONG_META_DEFAULT: boolean = true;
/**
 * 播放页「别名 + 关联出处」那一块（设置 - 外观 → 播放页）
 *
 * 默认**关**：播放页保持原来的「歌名 + 歌手」两行（第一行不拼别名、不跑马灯，
 * 第三行出处不画）。打开之后才显示别名与出处。
 */
export const K_SONG_META_PLAYER: string = 'cfg_song_meta_player';
export const SONG_META_PLAYER_DEFAULT: boolean = false;

/** 落盘结构（字段全部可选：老文件里可能缺字段，缺的用默认值） */
interface SongMetaSettingsData {
  version?: number;
  show?: boolean;
  /** 播放页显示别名与出处（2026-12-05 加的可选字段，老文件没有 = 默认关） */
  player?: boolean;
}

export class SongMetaSettings {
  private static instance: SongMetaSettings | null = null;

  static getInstance(): SongMetaSettings {
    if (SongMetaSettings.instance === null) {
      SongMetaSettings.instance = new SongMetaSettings();
    }
    return SongMetaSettings.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private show: boolean = SONG_META_DEFAULT;
  private player: boolean = SONG_META_PLAYER_DEFAULT;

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
        this.apply(JSON.parse(text) as SongMetaSettingsData);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'failed to parse song meta settings: %{public}s', JSON.stringify(e));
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
      hilog.warn(DOMAIN, TAG, 'failed to read song meta settings: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  private write(): void {
    if (!this.inited) {
      return;
    }
    const data: SongMetaSettingsData = {
      version: SETTINGS_VERSION,
      show: this.show,
      player: this.player,
    };
    try {
      const file = fs.openSync(this.file, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(data));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to write song meta settings: %{public}s', JSON.stringify(e));
    }
  }

  private apply(data: SongMetaSettingsData): void {
    if (data.version !== SETTINGS_VERSION) {
      return;
    }
    const show: boolean | undefined = data.show;
    if (show !== undefined) {
      this.show = show;
    }
    // 老文件里没有这个字段（上一版只存了 show），读到 undefined 就保持默认关
    const player: boolean | undefined = data.player;
    if (player !== undefined) {
      this.player = player;
    }
  }

  /** 把内存里的值同步到 AppStorage，界面据此实时刷新 */
  private publish(): void {
    try {
      AppStorage.setOrCreate(K_SONG_META, this.show);
      AppStorage.setOrCreate(K_SONG_META_PLAYER, this.player);
    } catch (e) {
      // AppStorage 在 Ability 生命周期里通常可用；万一环境不支持也不能让启动挂掉，
      // 界面自己会用 @StorageLink 的默认值，设置仍能改、能落盘。
      hilog.warn(DOMAIN, TAG, 'failed to publish song meta settings: %{public}s', JSON.stringify(e));
    }
  }

  /** 当前是否显示别名与出处 */
  isShowMeta(): boolean {
    return this.show;
  }

  /** 设置里那一项（开 / 关）：改完立刻生效并落盘 */
  setShowMeta(value: boolean): void {
    if (value === this.show) {
      return;
    }
    this.show = value;
    AppStorage.setOrCreate(K_SONG_META, value);
    this.write();
  }

  /** 播放页是否显示「关联出处 / 专辑 · 歌手」那一块 */
  isShowPlayerMeta(): boolean {
    return this.player;
  }

  /** 设置里那个「播放页显示别名与出处」开关：改完立刻生效并落盘 */
  setShowPlayerMeta(value: boolean): void {
    if (value === this.player) {
      return;
    }
    this.player = value;
    AppStorage.setOrCreate(K_SONG_META_PLAYER, value);
    this.write();
  }
}
