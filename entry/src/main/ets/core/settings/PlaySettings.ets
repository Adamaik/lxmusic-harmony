import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PlaySettings';
const FILE_NAME: string = 'play_settings.json';
/**
 * 落盘结构变了就 +1，读到更新的版本按默认值处理
 *
 * v2：桌面歌词默认由「开」改成「关」（见 desktopLyric 的说明），
 * 因此 v1 存档里的 desktopLyric 不再可信、按新默认处理（见 apply）。
 * v3：新增「默认渠道」字段；老存档里没有这一项，按「自动（不指定）」处理 ——
 * 也就是行为与加这一项之前完全一致，不替用户改既有习惯。
 * v4：新增「播放页动效」字段；默认开，老存档里没有这一项时按开处理，
 * 因此升级后观感与加这一项之前一致（多出来的只是播放页那点视觉，且用户随时可关）。
 * v5：「播放页动效」由布尔改成三档字符串（off / light / immersive，见 K_PLAYER_MOTION）。
 * v4 及更早的存档里它是 `true` / `false`，apply 里按 `true -> light`、`false -> off` 迁移，
 * 迁移完立刻按 v5 结构回写一次（用户不必等到下次改设置才落成新格式）。
 * v6：新增「上下滑动切歌」（见 K_SWIPE_SWITCH_SONG）。老存档里没有这一项、
 * 新装也是同一个默认值（关），所以**不需要迁移**；版本号照旧递增，
 * 只是为了让「比本版更新的存档整份按默认处理」这条规则认得它。
 * v7：新增「显示歌词译文」（见 K_LYRIC_TRANSLATION）。旧存档里没有这一项，
 * 按新默认（开）处理 —— 在此之前有平台译文时本来就一直显示，升级不该把它藏起来。
 * v8：新增「lxserver 播放模式」（见 K_LXSERVER_ENABLED 等）。默认关 ——
 * 老存档里没有这一项就是继续走原来的本机音源，行为不变。
 */
const SETTINGS_VERSION: number = 8;

/**
 * 播放设置（设置 - 播放设置）
 *
 * 对应界面上这几项：
 *   默认渠道（歌手页等没有渠道选择项的页面先走哪个平台）/
 *   播放音质 / 拓展音质（含 Hi-Res、全景声、全景声+、母带）/ 与其他应用同时播放 /
 *   被打断结束后自动重新播放
 *   播放页显示小歌词 / 歌词页模糊效果 / 歌词居中显示 / 显示歌词译文 / 歌词字号 /
 *   歌词页不熄屏 / 桌面歌词 / 车载蓝牙歌词 / 本地与云端自动匹配歌词 /
 *   播放页动效（三档：关闭 / 轻量 = 封面呼吸 + 主色氛围底 + 边缘光带 / 沉浸 = 再加 3D 倾斜 + 波纹 + 浮光 + 流动背景）/
 *   上下滑动切歌（默认关，见 K_SWIPE_SWITCH_SONG）
 *
 * 存法：一份 JSON 落在应用沙箱（filesDir/play_settings.json），同时把每个值写进
 * AppStorage——界面用 @StorageLink 订阅即可实时响应，播放器侧直接读本单例。
 * 改动立即落盘，不做节流：这些都是用户点一下才变一次的低频操作，不存在写放大。
 *
 * 说明：洛雪本体把播放设置存在它的设置对象里（player.playQuality /
 * player.isHandleAudioFocus / playDetail.style.* 等）；本移植版原先只有缓存上限
 * 一项是真的，其余播放/歌词设置页还没接，这里把它们补齐并落盘，重启不丢。
 */

/** 播放音质四档（界面：128K / 320K / FLAC / 24Bit），顺序与界面一致 */
export const MAIN_QUALITYS: string[] = ['128k', '320k', 'flac', 'flac24bit'];
export const MAIN_QUALITY_LABELS: string[] = ['128K', '320K', 'FLAC', '24Bit'];
/**
 * 拓展音质四档（界面：Hi-Res / 全景声 / 全景声+ / 母带），顺序与界面一致（低 -> 高）
 *
 * 这四档不是所有平台都给：拿不到时播放会退回「播放音质」里选的那档，
 * 所以打开它不会把能放的歌变成放不了。
 */
export const EXTEND_QUALITYS: string[] = ['hires', 'atmos', 'atmos_plus', 'master'];
export const EXTEND_QUALITY_LABELS: string[] = ['Hi-Res', '全景声', '全景声+', '母带'];

/** 主音质从高到低：用户选的那档不可用时按这个顺序往下退 */
const MAIN_QUALITY_ORDER: string[] = ['flac24bit', 'flac', '320k', '128k'];
/** 拓展音质从高到低，同上 */
const EXTEND_QUALITY_ORDER: string[] = ['master', 'atmos_plus', 'atmos', 'hires'];

/** 歌词字号范围（vp）与默认值：歌词页与封面页小歌词共用同一档字号 */
export const LYRIC_FONT_MIN: number = 13;
export const LYRIC_FONT_MAX: number = 30;
export const LYRIC_FONT_DEFAULT: number = 19;

/** 界面订阅这些 key 就能拿到最新设置（@StorageLink） */
export const K_PLAY_QUALITY: string = 'cfg_play_quality';
export const K_EXTEND_QUALITY: string = 'cfg_extend_quality';
export const K_EXTEND_QUALITY_TYPE: string = 'cfg_extend_quality_type';
export const K_PLAY_WITH_OTHERS: string = 'cfg_play_with_others';
export const K_SHOW_MINI_LYRIC: string = 'cfg_show_mini_lyric';
export const K_LYRIC_BLUR: string = 'cfg_lyric_blur';
export const K_LYRIC_CENTERED: string = 'cfg_lyric_centered';
export const K_LYRIC_FONT_SIZE: string = 'cfg_lyric_font_size';
export const K_LYRIC_KEEP_SCREEN: string = 'cfg_lyric_keep_screen';
/**
 * 显示歌词译文（设置 - 播放设置，也由播放页歌词页右下角的「译」按钮直接切换）
 *
 * 默认开：加这个开关之前，只要平台 / 源给了 `tlyric`，歌词页就会把译文显示在原文下方；
 * 默认关会把老用户已经在看的东西藏掉。关掉之后只画原文，播放页的「译」按钮变成空心。
 *
 * 注意它只管「显不显示」，不管「有没有」：没有译文时打开它会触发一次按需查找
 * （见 PlaySession.ensureLyricTranslation），查不到就保持关闭态并给一句提示。
 */
export const K_LYRIC_TRANSLATION: string = 'cfg_lyric_translation';
/** 桌面歌词（系统歌词悬浮窗）开关 */
export const K_DESKTOP_LYRIC: string = 'cfg_desktop_lyric';
/**
 * 车载蓝牙歌词
 *
 * 把「当前这一句」写进 AVMetadata.singleLyricText：系统蓝牙模块读这个字段，
 * 把它送到已连接的蓝牙设备（车机、蓝牙音箱）显示。
 * 跟桌面歌词不是一回事：那个是手机上的悬浮窗，读的是 AVMetadata.lyric。
 */
export const K_BLUETOOTH_LYRIC: string = 'cfg_bluetooth_lyric';
/**
 * 本地音乐自动匹配歌词
 *
 * 本地歌没有平台身份，只能拿「歌名 + 歌手 + 时长」去平台搜一首对应的在线歌再取词，
 * 也就是要联网。默认开着（大多数人希望本地歌也有滚动歌词），但它会发网络请求，
 * 所以给一个开关；关掉之后仍然可以在播放页手动匹配。
 */
export const K_AUTO_MATCH_LYRIC: string = 'cfg_auto_match_lyric';
/**
 * 被打断结束后自动重新播放
 *
 * 焦点被别的应用抢走时，系统会把我们的音频流暂停（强制类型 + INTERRUPT_HINT_PAUSE），
 * 打断结束（电话挂断、闹铃停、视频看完）只会再发一个 INTERRUPT_HINT_RESUME ——
 * 这个提示**一定是共享类型**：系统不替应用恢复播放，必须应用自己再 play() 一次
 * （见《音频焦点介绍》的典型场景表：音乐 + 来电铃声 → 挂断后收到 RESUME、重新启动播放）。
 * 所以「挂断之后接不接着放」只能由应用决定，这里给它一个开关。
 *
 * 默认开：这是官方推荐的适配方式，也是用户在音乐应用上的预期（来电挂断接着听）。
 * 「与其他应用同时播放」开着时走的是混音音频会话、别的应用压不住我们，这一项也就不起作用。
 */
export const K_AUTO_RESUME_AFTER_INTERRUPT: string = 'cfg_auto_resume_after_interrupt';
/**
 * 记住播放进度（默认开）
 *
 * 关掉之后：切回一首听过的歌 / 重开 App 都从 0 开始，不续播。
 * 打开时只续「听到一半」的位置（< 15 秒或快到结尾都按从头处理）。
 */
export const K_RESUME_PROGRESS: string = 'cfg_resume_progress';

/**
 * 摘下耳机 / 断开蓝牙耳机后自动暂停（设置 - 播放设置）
 *
 * 群反馈（2026-11-16 16:01，小冰）：「感觉可以加个摘掉耳机暂停的」。
 * 默认开：这是绝大多数音乐 App 的行为（拔耳机后音乐突然外放很尴尬）。
 * 落点在 LxPlayer 的音频路由设备变化监听：断开的是耳机类设备、且正在播放时暂停。
 */
export const K_AUTO_PAUSE_HEADSET_OFF: string = 'cfg_auto_pause_headset_off';

/**
 * 播放页动效（设置 - 播放设置 - 播放页动效）
 *
 * 管的是播放页那几处「活的」视觉，分三档（`PLAYER_MOTION_LEVELS`）：
 *
 *   - `off`       全静态。不跑任何动画，连 HDS 那圈流光都不挂，
 *                 封面主色的氛围底留着（静态渐变，不产生持续功耗）。
 *   - `light`     轻量档（默认）：封面轻微呼吸缩放、背后主色光晕明暗、边缘光带。
 *                 这一档**零 JS 定时器**，全靠声明式动画（animateTo 无限循环 /
 *                 着色器自己的循环），停下来就是真的没东西在跑。
 *   - `immersive` 沉浸档：在轻量档之上再加封面 3D 倾斜漂浮、封面后的扩散波纹、
 *                 低密度上浮光点、氛围底缓慢流动。这一档多出来的代价是
 *                 5 条 30fps 上限的声明式动画（2 条倾斜相位 + 3 圈波纹）+ 1 条
 *                 氛围底流动 + 一层 ≤12 个粒子的 Particle，**仍然零 JS 帧回调**。
 *
 * 为什么要有这个开关：这几处动效本身就是**耗电**的（哪怕量很小），而且用户群明确
 * 提过「如果会增加功耗，不弄也算了」。所以默认停在轻量档，但必须留出口 ——
 * 续航优先的人关掉它，播放页就与加这个功能之前一模一样。
 *
 * 早先这里是布尔值（`true` / `false`）。改成三档后旧存档照样读得懂：
 * `true -> light`、`false -> off`（见 apply 里的迁移与 SETTINGS_VERSION 的说明）。
 */
export const K_PLAYER_MOTION: string = 'cfg_player_motion';

/** 关：最省电，播放页完全静态 */
export const PLAYER_MOTION_OFF: string = 'off';
/** 轻量：呼吸 + 柔光（零 JS 定时器的声明式动画） */
export const PLAYER_MOTION_LIGHT: string = 'light';
/** 沉浸：轻量档 + 3D 倾斜 / 扩散波纹 / 上浮光点 / 氛围底流动 */
export const PLAYER_MOTION_IMMERSIVE: string = 'immersive';

/** 三档取值，顺序与界面上的胶囊一致（也是校验存档用的白名单） */
export const PLAYER_MOTION_LEVELS: string[] = [
  PLAYER_MOTION_OFF, PLAYER_MOTION_LIGHT, PLAYER_MOTION_IMMERSIVE
];
/** 三档的界面文案，与 PLAYER_MOTION_LEVELS 一一对应 */
export const PLAYER_MOTION_LABELS: string[] = ['关闭', '轻量', '沉浸'];

/**
 * 播放页动效默认**轻量**：新功能默认让人看到，又不必一上来就付沉浸档的代价；
 * 觉得费电的往下拨到「关闭」，喜欢观感的往上拨到「沉浸」。
 */
export const PLAYER_MOTION_DEFAULT: string = PLAYER_MOTION_LIGHT;

/**
 * 上下滑动切歌（设置 - 播放设置）
 *
 * 群反馈（2026-11-18 16:31，曹华）：「这个界面能设置，上下滑动切歌不」。
 * 当时群里对「要不要这种交互」有分歧（有人直接说没用），而它确实会和播放页
 * 既有的「下滑收起播放页」抢同一个方向的拖动。所以：功能做，但**默认关**，
 * 愿意用的人自己去设置里打开 —— 不替所有人改掉他们习惯的手势。
 *
 * 打开之后播放页正文区：上滑 = 下一首、下滑 = 上一首；顶栏那一段的下滑
 * 仍然是「收起播放页」（靠拖动起点所在的区域区分，见 PlayerView 的 onVerticalPanEnd）。
 * 关着时播放页的手势与加这一项之前逐字一致。
 */
export const K_SWIPE_SWITCH_SONG: string = 'cfg_swipe_switch_song';

/**
 * 默认渠道（默认平台）
 *
 * 有些页面没有「选渠道」的入口，只能替用户猜一个平台：
 *   - 点歌手名进的歌手页（`MusicArtist.resolveArtistByName`）：认人时要先问一个平台；
 *   - 本地 / 云端音乐的自动歌词匹配（`LyricMatch.autoMatchLyric`）：没有平台身份，
 *     只能按顺序去平台搜。
 * 以前这两处都是「看内容从哪来 / 写死一个平台顺序」，这一项让用户自己指定：
 * 设了就从它开始，这个平台没有对应内容时再按原来的顺序回退，不影响能打开、能配上。
 *
 * 空串 = 「自动」（不指定）：保持原来的取数顺序，行为与加这一项之前一致 ——
 * 用户没主动选之前不该悄悄改变他的使用习惯。
 *
 * 注意它**不是**推荐来源：首页标题栏那颗胶囊（`RecommendSettings`）与搜索页的平台
 * 筛选各管各的，用户在那里明确选了平台，就不该被这一项盖掉。
 */
export const K_DEFAULT_SOURCE: string = 'cfg_default_source';
/**
 * 多音源自动切换（取不到播放地址时换别的音源再试）
 *
 * 默认开：多数人配了好几个源，本来就是为了「这个不行换那个」。
 * 关掉之后退回老行为：只用当前加载的那一个源，失败就换平台或报错。
 */
export const K_AUTO_SOURCE_SWITCH: string = 'cfg_auto_source_switch';

/**
 * 放不出来时自动换到**别的平台**的同名歌（跨平台换源）
 *
 * 和上面那一项不是一回事：
 *   - `K_AUTO_SOURCE_SWITCH`：同一首歌、同一个平台，换**别的音源脚本**再取一次地址；
 *   - 本项：当前平台怎么都取不到，去**另一个平台**搜同名同歌手的歌来顶上
 *     （实现见 `PlaySession.switchSourceAndResolve`，严格匹配歌名 + 歌手）。
 *
 * **默认关**。群里反馈（11-23 17:35 / 11-19 14:06 等）：自动换平台之后，
 * 有些歌「本来能播」反而变成播不出来或播成别的版本，还伴随「已自动换源播放」的提示，
 * 用户不知道发生了什么。跨平台替歌本身有风险 —— 各平台曲库、版本、时长都不一样，
 * 同名歌可能是 Live、翻唱、加速版，所以交给用户自己决定，并明确告知风险。
 *
 * 关着时：取地址失败就照常报错（与加这一项之前一致），不会悄悄放成别的歌。
 */
export const K_SWITCH_PLATFORM_SAME_SONG: string = 'cfg_switch_platform_same_song';

/**
 * lxserver 播放模式（设置 - 播放设置）
 *
 * 打开后，播放地址不再由本机的音源脚本解析，而是交给自建的 lxserver
 * （XCQ0607/lxserver，默认 9527）：
 *   - POST /api/music/cache/select 先看服务器 music/cache 里有没有现成的音频；
 *   - 没有再 POST /api/music/url 让服务器用它自己加载的自定义源解析；
 *   - 默认再经 GET /api/music/download 由服务器转发音频流。
 * 成功时手机只连 lxserver，音源脚本全留在服务器上。
 *
 * 需要填 lxserver 的地址、用户名和密码（用 /api/user/login 换 token）。
 * 默认关：不开时行为与原来完全一致。
 */
export const K_LXSERVER_ENABLED: string = 'cfg_lxserver_enabled';
export const K_LXSERVER_URL: string = 'cfg_lxserver_url';
export const K_LXSERVER_USER: string = 'cfg_lxserver_user';
export const K_LXSERVER_PASSWORD: string = 'cfg_lxserver_password';
/** 是否让服务器转发音频流（GET /api/music/download）；默认开 */
export const K_LXSERVER_PROXY: string = 'cfg_lxserver_proxy';

/** 默认渠道的取值（第一项是空串 = 自动 = 不指定），顺序与界面上的胶囊一致 */
export const DEFAULT_SOURCE_VALUES: string[] = ['', 'kw', 'kg', 'mg', 'tx', 'wy'];
/**
 * 默认渠道的界面文案，与 DEFAULT_SOURCE_VALUES 一一对应
 *
 * 平台只列内置接口真正支持的五家（歌手搜索 / 歌词匹配的平台范围，见
 * `MusicArtist.ARTIST_PLATFORMS`、`LyricMatch.MATCH_PLATFORMS`）；汽水（qs）没有歌手
 * 搜索接口，放进默认渠道会出现「选了它，歌手页却永远回退」的空档，所以不列。
 * 文案与 `MusicList.PLATFORM_NAMES` 保持一致（这里是设置层，不反向依赖平台层）。
 */
export const DEFAULT_SOURCE_LABELS: string[] = ['自动', '酷我', '酷狗', '咪咕', 'QQ', '网易'];

/** 落盘结构（字段全部可选：老文件里可能缺字段，缺的用默认值） */
interface PlaySettingsData {
  version?: number;
  quality?: string;
  extendQuality?: boolean;
  extendQualityType?: string;
  playWithOthers?: boolean;
  showMiniLyric?: boolean;
  lyricBlur?: boolean;
  lyricCentered?: boolean;
  lyricFontSize?: number;
  lyricKeepScreenOn?: boolean;
  /** 歌词页是否在原文下方显示译文（见 K_LYRIC_TRANSLATION，默认开） */
  lyricTranslation?: boolean;
  desktopLyric?: boolean;
  autoMatchLyric?: boolean;
  bluetoothLyric?: boolean;
  autoResumeAfterInterrupt?: boolean;
  resumeProgress?: boolean;
  /** 摘下耳机 / 断开蓝牙后自动暂停（见 K_AUTO_PAUSE_HEADSET_OFF） */
  autoPauseHeadsetOff?: boolean;
  /**
   * 播放页动效（见 K_PLAYER_MOTION）
   *
   * 类型写成 `string | boolean` 是为了兼容：v4 及更早的存档里它是布尔值，
   * v5 起是三档字符串。读的时候按 typeof 分流，不猜。
   */
  playerMotion?: string | boolean;
  /** '' = 自动（不指定默认渠道），见 K_DEFAULT_SOURCE */
  defaultSource?: string;
  /** 多音源自动切换，见 K_AUTO_SOURCE_SWITCH */
  autoSourceSwitch?: boolean;
  /** 上下滑动切歌，见 K_SWIPE_SWITCH_SONG（默认关） */
  swipeSwitchSong?: boolean;
  /** 放不出来时自动换别的平台的同名歌，见 K_SWITCH_PLATFORM_SAME_SONG（默认关） */
  switchPlatformSameSong?: boolean;
  /** lxserver 播放模式（见 K_LXSERVER_ENABLED 等，默认关） */
  lxServerEnabled?: boolean;
  lxServerUrl?: string;
  lxServerUser?: string;
  lxServerPassword?: string;
  lxServerProxy?: boolean;
}

function clampFontSize(value: number): number {
  if (Number.isNaN(value)) {
    return LYRIC_FONT_DEFAULT;
  }
  if (value < LYRIC_FONT_MIN) {
    return LYRIC_FONT_MIN;
  }
  if (value > LYRIC_FONT_MAX) {
    return LYRIC_FONT_MAX;
  }
  return Math.round(value);
}

export class PlaySettings {
  private static instance: PlaySettings | null = null;

  static getInstance(): PlaySettings {
    if (PlaySettings.instance === null) {
      PlaySettings.instance = new PlaySettings();
    }
    return PlaySettings.instance;
  }

  private file: string = '';
  private inited: boolean = false;

  // ---------------------------------------------------------------- 默认值
  /** 播放音质：洛雪默认也是 128k */
  private quality: string = '128k';
  /**
   * 拓展音质默认关：这几档多数平台要会员，拿不到链接时表现为「点了不出声」，
   * 让用户自己开更合适（开了也能自动退回普通音质）。
   */
  private extendQuality: boolean = false;
  private extendQualityType: string = 'hires';
  /** 与其他应用同时播放默认关（独占音频焦点，与洛雪 isHandleAudioFocus=true 一致） */
  private playWithOthers: boolean = false;
  private showMiniLyric: boolean = false;
  private lyricBlur: boolean = true;
  private lyricCentered: boolean = true;
  private lyricFontSize: number = LYRIC_FONT_DEFAULT;
  private lyricKeepScreenOn: boolean = true;
  /** 歌词页显示译文（默认开，见 K_LYRIC_TRANSLATION） */
  private lyricTranslation: boolean = true;
  /**
   * 桌面歌词（系统歌词悬浮窗）默认关。
   *
   * 它是压在别的应用（甚至桌面）之上的悬浮窗，还可能要用户授权悬浮窗权限 ——
   * 这种「盖住别人、还要授权」的能力不该默认替用户打开，想用去设置里自己开。
   * 关着时 PlaybackService 不会去 enableDesktopLyric（见那边 setupDesktopLyric 的说明）；
   * 播控中心里的歌词显示不受影响，只是不弹那个悬浮窗。
   */
  private desktopLyric: boolean = false;
  /** 本地歌自动匹配歌词默认开，见 K_AUTO_MATCH_LYRIC 的说明 */
  private autoMatchLyric: boolean = true;
  /**
   * 车载蓝牙歌词默认关。
   *
   * 每换一句就要重推一次元数据、触发一次蓝牙侧的更新，华为官方明确提醒过
   * 「开启蓝牙歌词同步后可能导致车载播放音乐卡顿」——不在车里就不该付这个代价，
   * 所以跟洛雪上游（player.isShowBluetoothLyric）一样默认关，要用时自己开。
   */
  private bluetoothLyric: boolean = false;
  /**
   * 被打断结束后自动重新播放，默认开。
   *
   * 落点是 LxPlayer 的 audioInterrupt 监听：收到 RESUME 时若这一项开着就接着放
   * （见 K_AUTO_RESUME_AFTER_INTERRUPT 的说明）。
   */
  private autoResumeAfterInterrupt: boolean = true;
  /** 记住播放进度：默认开 */
  private resumeProgress: boolean = true;
  /** 摘下耳机 / 断开蓝牙后自动暂停：默认开（见 K_AUTO_PAUSE_HEADSET_OFF） */
  private autoPauseHeadsetOff: boolean = true;
  /**
   * 播放页动效档位，默认「轻量」（见 K_PLAYER_MOTION）
   *
   * 读取方是播放页：它订阅 AppStorage 里的同一个 key，改一下立刻生效，
   * 不用重启播放页、也不用重进设置。
   */
  private playerMotion: string = PLAYER_MOTION_DEFAULT;
  /**
   * 刚才那份存档是不是旧的布尔值（需要按 v5 结构回写一次）
   *
   * 只在 init 里用一次：迁移完立刻落盘，之后这个标记就没意义了。
   */
  private playerMotionMigrated: boolean = false;
  /**
   * 默认渠道，默认「自动」（空串 = 不指定）。
   *
   * 为什么默认不指定：这一项会改「点歌手名进哪个平台的歌手页」这种既有行为，
   * 而它只是偏好、不是必需 —— 用户没选之前，让他看到和以前一样的结果更稳妥。
   * 想固定一个平台的用户自己来设置里选（见 K_DEFAULT_SOURCE）。
   */
  private defaultSource: string = '';
  /** 多音源自动切换默认开，见 K_AUTO_SOURCE_SWITCH 的说明 */
  private autoSourceSwitch: boolean = true;
  /**
   * 上下滑动切歌，默认**关**
   *
   * 见 K_SWIPE_SWITCH_SONG：它会和播放页既有的「下滑收起播放页」抢同一个方向的拖动，
   * 属于「有人很想要、有人觉得多余」的交互，所以默认关、让用户自己开。
   * 关着时播放页的手势与加这一项之前完全一致。
   */
  private swipeSwitchSong: boolean = false;
  /**
   * 放不出来时自动换到别的平台的同名歌，默认**关**
   *
   * 见 K_SWITCH_PLATFORM_SAME_SONG：跨平台替歌可能放成别的版本（Live / 翻唱 / 加速版），
   * 属于「宁可不放也不能放错」的一条线，所以默认关、由用户在设置里显式打开。
   */
  private switchPlatformSameSong: boolean = false;

  /** lxserver 播放模式，默认关（见 K_LXSERVER_ENABLED） */
  private lxServerEnabled: boolean = false;
  private lxServerUrl: string = '';
  private lxServerUser: string = '';
  private lxServerPassword: string = '';
  /** 是否经 lxserver 转发音频流（GET /api/music/download），默认开 */
  private lxServerProxy: boolean = true;

  /**
   * 绑定沙箱目录并读回上次的设置。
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
        this.apply(JSON.parse(text) as PlaySettingsData);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'failed to parse play settings: %{public}s', JSON.stringify(e));
      }
    }
    /**
     * 旧布尔存档（v4 及更早）迁移成三档之后立刻按新结构回写一次
     *
     * 为什么不等用户下次改设置：那样存档里会长期留着 `true/false`，下一次读还是走迁移
     * 分支 —— 迁移只该发生一次，落成定局比「每次启动都猜一遍」可靠。
     */
    if (this.playerMotionMigrated) {
      this.write();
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
      hilog.warn(DOMAIN, TAG, 'failed to read play settings: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  private write(): void {
    if (!this.inited) {
      return;
    }
    const data: PlaySettingsData = {
      version: SETTINGS_VERSION,
      quality: this.quality,
      extendQuality: this.extendQuality,
      extendQualityType: this.extendQualityType,
      playWithOthers: this.playWithOthers,
      showMiniLyric: this.showMiniLyric,
      lyricBlur: this.lyricBlur,
      lyricCentered: this.lyricCentered,
      lyricFontSize: this.lyricFontSize,
      lyricKeepScreenOn: this.lyricKeepScreenOn,
      lyricTranslation: this.lyricTranslation,
      desktopLyric: this.desktopLyric,
      autoMatchLyric: this.autoMatchLyric,
      bluetoothLyric: this.bluetoothLyric,
      autoResumeAfterInterrupt: this.autoResumeAfterInterrupt,
      resumeProgress: this.resumeProgress,
      autoPauseHeadsetOff: this.autoPauseHeadsetOff,
      playerMotion: this.playerMotion,
      defaultSource: this.defaultSource,
      autoSourceSwitch: this.autoSourceSwitch,
      swipeSwitchSong: this.swipeSwitchSong,
      switchPlatformSameSong: this.switchPlatformSameSong,
      lxServerEnabled: this.lxServerEnabled,
      lxServerUrl: this.lxServerUrl,
      lxServerUser: this.lxServerUser,
      lxServerPassword: this.lxServerPassword,
      lxServerProxy: this.lxServerProxy,
    };
    try {
      const file = fs.openSync(this.file, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(data));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'failed to write play settings: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 读回落盘值。
   *
   * desktopLyric 的版本迁移：v1 里它默认就是「开」，而用户只要改过任意一项播放设置
   * （哪怕没碰桌面歌词），整个文件都会被写一遍 —— 于是「默认开」也被当作用户的选择存了下来。
   * 这次默认改成「关」之后，v1 的 desktopLyric 一律丢弃、按新默认（关）处理，其余字段照旧
   * 读回；从 v2 起 desktopLyric 才真正代表用户的选择。
   */
  private apply(data: PlaySettingsData): void {
    const version: number = data.version === undefined ? 0 : data.version;
    if (version > SETTINGS_VERSION) {
      // 比本版更新：字段含义可能已经变了，整份按默认处理
      return;
    }
    const trustDesktopLyric: boolean = version >= 2;
    const quality: string | undefined = data.quality;
    if (quality !== undefined && MAIN_QUALITYS.includes(quality)) {
      this.quality = quality;
    }
    const extended: string | undefined = data.extendQualityType;
    if (extended !== undefined && EXTEND_QUALITYS.includes(extended)) {
      this.extendQualityType = extended;
    }
    if (data.extendQuality !== undefined) {
      this.extendQuality = data.extendQuality;
    }
    if (data.playWithOthers !== undefined) {
      this.playWithOthers = data.playWithOthers;
    }
    if (data.showMiniLyric !== undefined) {
      this.showMiniLyric = data.showMiniLyric;
    }
    if (data.lyricBlur !== undefined) {
      this.lyricBlur = data.lyricBlur;
    }
    if (data.lyricCentered !== undefined) {
      this.lyricCentered = data.lyricCentered;
    }
    if (data.lyricKeepScreenOn !== undefined) {
      this.lyricKeepScreenOn = data.lyricKeepScreenOn;
    }
    // 歌词译文：v6 及更早的存档里没有这一项，保持默认（开）—— 见 SETTINGS_VERSION 的 v7 说明
    if (data.lyricTranslation !== undefined) {
      this.lyricTranslation = data.lyricTranslation;
    }
    if (data.desktopLyric !== undefined && trustDesktopLyric) {
      this.desktopLyric = data.desktopLyric;
    }
    if (data.autoMatchLyric !== undefined) {
      this.autoMatchLyric = data.autoMatchLyric;
    }
    if (data.bluetoothLyric !== undefined) {
      this.bluetoothLyric = data.bluetoothLyric;
    }
    if (data.autoResumeAfterInterrupt !== undefined) {
      this.autoResumeAfterInterrupt = data.autoResumeAfterInterrupt;
    }
    if (data.resumeProgress !== undefined) {
      this.resumeProgress = data.resumeProgress;
    }
    if (data.autoPauseHeadsetOff !== undefined) {
      this.autoPauseHeadsetOff = data.autoPauseHeadsetOff;
    }
    /**
     * 播放页动效：v4 及更早的存档里是布尔值，v5 起是三档字符串
     *
     * 迁移规则（用户不必重设）：
     *   - `true`  -> `light`：旧版「开」对应的就是轻量档那三件事（呼吸 / 柔光 / 光带）；
     *     不迁到 `immersive`：沉浸档是**新增**的更重的效果，不该替用户决定多付这份功耗。
     *   - `false` -> `off`：旧版「关」就是「完全静态」，语义一一对应。
     *   - 已经是合法档位字符串：直接用。
     *   - 其它（手改坏的存档、以后删掉的档位）：保持默认（轻量），不抛错也不猜。
     *
     * 老存档里完全没有这一项时**什么都不做**：保持默认（轻量），
     * 观感与加这一项之前一致（多出来的只是播放页那点视觉，且用户随时可改）。
     */
    const motion: string | boolean | undefined = data.playerMotion;
    if (typeof motion === 'boolean') {
      this.playerMotion = motion ? PLAYER_MOTION_LIGHT : PLAYER_MOTION_OFF;
      this.playerMotionMigrated = true;
    } else if (typeof motion === 'string') {
      if (PLAYER_MOTION_LEVELS.includes(motion)) {
        this.playerMotion = motion;
      }
      // 是字符串但不是已知档位：多半是被手改过，按默认处理
    }
    // 默认渠道：只认已知平台或空串；不认识的（以后删掉的平台 / 手改坏的存档）按自动处理
    const defaultSource: string | undefined = data.defaultSource;
    if (defaultSource !== undefined && DEFAULT_SOURCE_VALUES.includes(defaultSource)) {
      this.defaultSource = defaultSource;
    }
    if (data.autoSourceSwitch !== undefined) {
      this.autoSourceSwitch = data.autoSourceSwitch;
    }
    // 上下滑动切歌：老存档（v5 及更早）里没有这一项，保持默认（关）—— 与加这一项之前一致
    if (data.swipeSwitchSong !== undefined) {
      this.swipeSwitchSong = data.swipeSwitchSong;
    }
    // 跨平台同名歌替换：老存档里没有这一项，保持默认（关），不会因为升级就悄悄换歌
    if (data.switchPlatformSameSong !== undefined) {
      this.switchPlatformSameSong = data.switchPlatformSameSong;
    }
    // lxserver 播放模式：老存档里没有这一项，保持默认（关），行为与之前一致
    if (data.lxServerEnabled !== undefined) {
      this.lxServerEnabled = data.lxServerEnabled;
    }
    if (data.lxServerUrl !== undefined) {
      this.lxServerUrl = data.lxServerUrl;
    }
    if (data.lxServerUser !== undefined) {
      this.lxServerUser = data.lxServerUser;
    }
    if (data.lxServerPassword !== undefined) {
      this.lxServerPassword = data.lxServerPassword;
    }
    if (data.lxServerProxy !== undefined) {
      this.lxServerProxy = data.lxServerProxy;
    }
    const fontSize: number | undefined = data.lyricFontSize;
    if (fontSize !== undefined) {
      this.lyricFontSize = clampFontSize(fontSize);
    }
  }

  /** 把内存里的值同步到 AppStorage，界面据此实时刷新 */
  private publish(): void {
    try {
      AppStorage.setOrCreate(K_PLAY_QUALITY, this.quality);
      AppStorage.setOrCreate(K_EXTEND_QUALITY, this.extendQuality);
      AppStorage.setOrCreate(K_EXTEND_QUALITY_TYPE, this.extendQualityType);
      AppStorage.setOrCreate(K_PLAY_WITH_OTHERS, this.playWithOthers);
      AppStorage.setOrCreate(K_SHOW_MINI_LYRIC, this.showMiniLyric);
      AppStorage.setOrCreate(K_LYRIC_BLUR, this.lyricBlur);
      AppStorage.setOrCreate(K_LYRIC_CENTERED, this.lyricCentered);
      AppStorage.setOrCreate(K_LYRIC_FONT_SIZE, this.lyricFontSize);
      AppStorage.setOrCreate(K_LYRIC_KEEP_SCREEN, this.lyricKeepScreenOn);
      AppStorage.setOrCreate(K_LYRIC_TRANSLATION, this.lyricTranslation);
      AppStorage.setOrCreate(K_DESKTOP_LYRIC, this.desktopLyric);
      AppStorage.setOrCreate(K_AUTO_MATCH_LYRIC, this.autoMatchLyric);
      AppStorage.setOrCreate(K_BLUETOOTH_LYRIC, this.bluetoothLyric);
      AppStorage.setOrCreate(K_AUTO_RESUME_AFTER_INTERRUPT, this.autoResumeAfterInterrupt);
      AppStorage.setOrCreate(K_RESUME_PROGRESS, this.resumeProgress);
      AppStorage.setOrCreate(K_AUTO_PAUSE_HEADSET_OFF, this.autoPauseHeadsetOff);
      AppStorage.setOrCreate(K_PLAYER_MOTION, this.playerMotion);
      AppStorage.setOrCreate(K_DEFAULT_SOURCE, this.defaultSource);
      AppStorage.setOrCreate(K_AUTO_SOURCE_SWITCH, this.autoSourceSwitch);
      AppStorage.setOrCreate(K_SWIPE_SWITCH_SONG, this.swipeSwitchSong);
      AppStorage.setOrCreate(K_SWITCH_PLATFORM_SAME_SONG, this.switchPlatformSameSong);
      AppStorage.setOrCreate(K_LXSERVER_ENABLED, this.lxServerEnabled);
      AppStorage.setOrCreate(K_LXSERVER_URL, this.lxServerUrl);
      AppStorage.setOrCreate(K_LXSERVER_USER, this.lxServerUser);
      AppStorage.setOrCreate(K_LXSERVER_PASSWORD, this.lxServerPassword);
      AppStorage.setOrCreate(K_LXSERVER_PROXY, this.lxServerProxy);
    } catch (e) {
      // AppStorage 在 Ability 生命周期里通常可用；万一环境不支持也不能让启动挂掉，
      // 界面自己会用 @StorageLink 的默认值，设置仍能改、能落盘。
      hilog.warn(DOMAIN, TAG, 'failed to publish play settings: %{public}s', JSON.stringify(e));
    }
  }

  // ---------------------------------------------------------------- 读取

  getQuality(): string {
    return this.quality;
  }

  isExtendQuality(): boolean {
    return this.extendQuality;
  }

  getExtendQualityType(): string {
    return this.extendQualityType;
  }

  isPlayWithOthers(): boolean {
    return this.playWithOthers;
  }

  isShowMiniLyric(): boolean {
    return this.showMiniLyric;
  }

  isLyricBlur(): boolean {
    return this.lyricBlur;
  }

  isLyricCentered(): boolean {
    return this.lyricCentered;
  }

  getLyricFontSize(): number {
    return this.lyricFontSize;
  }

  isLyricKeepScreenOn(): boolean {
    return this.lyricKeepScreenOn;
  }

  isDesktopLyric(): boolean {
    return this.desktopLyric;
  }

  /** 车载蓝牙歌词（写 AVMetadata.singleLyricText，见 K_BLUETOOTH_LYRIC） */
  isBluetoothLyric(): boolean {
    return this.bluetoothLyric;
  }

  /**
   * 候选音质（从高到低），协商播放音质时按这个顺序一个个试
   *
   * 拓展音质开着时先排拓展档：用户选的那档就是他能接受的最高档，
   * 所以从它往下排（而不是把所有拓展档都排上）——选了「全景声」却去要母带
   * 既不符合选择，也更容易因为没会员而失败。之后再接普通音质。
   */
  qualityCandidates(): string[] {
    const out: string[] = [];
    if (this.extendQuality) {
      const index: number = EXTEND_QUALITY_ORDER.indexOf(this.extendQualityType);
      for (let i = index < 0 ? 0 : index; i < EXTEND_QUALITY_ORDER.length; i++) {
        out.push(EXTEND_QUALITY_ORDER[i]);
      }
    }
    return out.concat(this.mainQualityCandidates());
  }

  /** 只含普通音质的候选（从用户选的那档往下）：拓展音质解析失败时用它回落 */
  mainQualityCandidates(): string[] {
    const out: string[] = [];
    const start: number = MAIN_QUALITY_ORDER.indexOf(this.quality);
    for (let i = start < 0 ? 0 : start; i < MAIN_QUALITY_ORDER.length; i++) {
      out.push(MAIN_QUALITY_ORDER[i]);
    }
    return out;
  }

  // ---------------------------------------------------------------- 写入

  setQuality(value: string): void {
    if (!MAIN_QUALITYS.includes(value) || value === this.quality) {
      return;
    }
    this.quality = value;
    AppStorage.setOrCreate(K_PLAY_QUALITY, value);
    this.write();
  }

  /**
   * 默认渠道（'' = 自动 / 不指定，见 K_DEFAULT_SOURCE）
   *
   * 读取方是歌手解析（`MusicArtist.resolveArtistByName`）与本地 / 云端自动歌词匹配
   * （`LyricMatch.autoMatchLyric`）—— 它们每次用之前现读，改设置立刻生效，
   * 不像播放音质那样在会话里缓存一份。
   */
  getDefaultSource(): string {
    return this.defaultSource;
  }

  /** 选默认渠道（播放设置页的胶囊点选） */
  setDefaultSource(value: string): void {
    if (!DEFAULT_SOURCE_VALUES.includes(value) || value === this.defaultSource) {
      return;
    }
    this.defaultSource = value;
    AppStorage.setOrCreate(K_DEFAULT_SOURCE, value);
    this.write();
  }

  /**
   * 多音源自动切换（见 K_AUTO_SOURCE_SWITCH）
   *
   * 由 PlaySession 解析播放地址时现读，所以改完立刻生效，不必重放当前这首歌。
   */
  isAutoSourceSwitch(): boolean {
    return this.autoSourceSwitch;
  }

  setAutoSourceSwitch(value: boolean): void {
    if (value === this.autoSourceSwitch) {
      return;
    }
    this.autoSourceSwitch = value;
    AppStorage.setOrCreate(K_AUTO_SOURCE_SWITCH, value);
    this.write();
  }

  /**
   * 放不出来时自动换别的平台的同名歌（见 K_SWITCH_PLATFORM_SAME_SONG，默认关）
   *
   * 由 PlaySession 取地址失败时现读，改完立刻生效。
   */
  isSwitchPlatformSameSong(): boolean {
    return this.switchPlatformSameSong;
  }

  setSwitchPlatformSameSong(value: boolean): void {
    if (value === this.switchPlatformSameSong) {
      return;
    }
    this.switchPlatformSameSong = value;
    AppStorage.setOrCreate(K_SWITCH_PLATFORM_SAME_SONG, value);
    this.write();
  }

  setExtendQuality(value: boolean): void {
    if (value === this.extendQuality) {
      return;
    }
    this.extendQuality = value;
    AppStorage.setOrCreate(K_EXTEND_QUALITY, value);
    this.write();
  }

  setExtendQualityType(value: string): void {
    if (!EXTEND_QUALITYS.includes(value) || value === this.extendQualityType) {
      return;
    }
    this.extendQualityType = value;
    AppStorage.setOrCreate(K_EXTEND_QUALITY_TYPE, value);
    this.write();
  }

  setPlayWithOthers(value: boolean): void {
    if (value === this.playWithOthers) {
      return;
    }
    this.playWithOthers = value;
    AppStorage.setOrCreate(K_PLAY_WITH_OTHERS, value);
    this.write();
  }

  setShowMiniLyric(value: boolean): void {
    if (value === this.showMiniLyric) {
      return;
    }
    this.showMiniLyric = value;
    AppStorage.setOrCreate(K_SHOW_MINI_LYRIC, value);
    this.write();
  }

  setLyricBlur(value: boolean): void {
    if (value === this.lyricBlur) {
      return;
    }
    this.lyricBlur = value;
    AppStorage.setOrCreate(K_LYRIC_BLUR, value);
    this.write();
  }

  setLyricCentered(value: boolean): void {
    if (value === this.lyricCentered) {
      return;
    }
    this.lyricCentered = value;
    AppStorage.setOrCreate(K_LYRIC_CENTERED, value);
    this.write();
  }

  /**
   * 拖字号滑块时每一格都会调进来：先只更新 AppStorage（歌词页立刻跟着变大），
   * 松手（mode = End）才落盘，避免一次拖动写十几个文件。
   */
  setLyricFontSize(value: number, persist: boolean = true): void {
    const next: number = clampFontSize(value);
    if (next === this.lyricFontSize) {
      return;
    }
    this.lyricFontSize = next;
    AppStorage.setOrCreate(K_LYRIC_FONT_SIZE, next);
    if (persist) {
      this.write();
    }
  }

  setLyricKeepScreenOn(value: boolean): void {
    if (value === this.lyricKeepScreenOn) {
      return;
    }
    this.lyricKeepScreenOn = value;
    AppStorage.setOrCreate(K_LYRIC_KEEP_SCREEN, value);
    this.write();
  }

  /**
   * 歌词页是否显示译文（见 K_LYRIC_TRANSLATION）
   *
   * 播放页的「译」按钮与设置页的开关都走这里；写进 AppStorage 后歌词页立刻跟着变。
   */
  isLyricTranslation(): boolean {
    return this.lyricTranslation;
  }

  setLyricTranslation(value: boolean): void {
    if (value === this.lyricTranslation) {
      return;
    }
    this.lyricTranslation = value;
    AppStorage.setOrCreate(K_LYRIC_TRANSLATION, value);
    this.write();
  }

  setDesktopLyric(value: boolean): void {
    if (value === this.desktopLyric) {
      return;
    }
    this.desktopLyric = value;
    AppStorage.setOrCreate(K_DESKTOP_LYRIC, value);
    this.write();
  }

  /** 车载蓝牙歌词开关（改完由 PlaySession.setBluetoothLyric 让播控服务立刻重推一次） */
  setBluetoothLyric(value: boolean): void {
    if (value === this.bluetoothLyric) {
      return;
    }
    this.bluetoothLyric = value;
    AppStorage.setOrCreate(K_BLUETOOTH_LYRIC, value);
    this.write();
  }

  /** 本地音乐自动匹配歌词（要联网搜一次，所以给了开关） */
  getAutoMatchLyric(): boolean {
    return this.autoMatchLyric;
  }

  setAutoMatchLyric(value: boolean): void {
    if (value === this.autoMatchLyric) {
      return;
    }
    this.autoMatchLyric = value;
    AppStorage.setOrCreate(K_AUTO_MATCH_LYRIC, value);
    this.write();
  }

  /**
   * 被打断结束后自动重新播放
   *
   * 由 LxPlayer 在处理 audioInterrupt 时读（见 K_AUTO_RESUME_AFTER_INTERRUPT）：
   * 读的是本单例的当前值、而不是缓存一份，所以用户拨了开关立刻生效。
   */
  isAutoResumeAfterInterrupt(): boolean {
    return this.autoResumeAfterInterrupt;
  }

  setAutoResumeAfterInterrupt(value: boolean): void {
    if (value === this.autoResumeAfterInterrupt) {
      return;
    }
    this.autoResumeAfterInterrupt = value;
    AppStorage.setOrCreate(K_AUTO_RESUME_AFTER_INTERRUPT, value);
    this.write();
  }

  /** 摘下耳机 / 断开蓝牙后是否自动暂停（见 K_AUTO_PAUSE_HEADSET_OFF） */
  isAutoPauseHeadsetOff(): boolean {
    return this.autoPauseHeadsetOff;
  }

  setAutoPauseHeadsetOff(value: boolean): void {
    if (value === this.autoPauseHeadsetOff) {
      return;
    }
    this.autoPauseHeadsetOff = value;
    AppStorage.setOrCreate(K_AUTO_PAUSE_HEADSET_OFF, value);
    this.write();
  }

  /** 播放页动效档位（见 K_PLAYER_MOTION）：'off' / 'light' / 'immersive' */
  getPlayerMotionLevel(): string {
    return this.playerMotion;
  }

  /** 播放页动效没有关掉：轻量与沉浸都要跑基础那三件事（呼吸 / 柔光 / 光带） */
  isPlayerMotionOn(): boolean {
    return this.playerMotion !== PLAYER_MOTION_OFF;
  }

  /** 是否沉浸档（只有这一档才挂 3D 倾斜 / 扩散波纹 / 上浮光点 / 流动背景） */
  isPlayerMotionImmersive(): boolean {
    return this.playerMotion === PLAYER_MOTION_IMMERSIVE;
  }

  /** 选播放页动效档位（播放设置页的胶囊点选）；不认识的取值直接忽略 */
  setPlayerMotionLevel(value: string): void {
    if (!PLAYER_MOTION_LEVELS.includes(value) || value === this.playerMotion) {
      return;
    }
    this.playerMotion = value;
    AppStorage.setOrCreate(K_PLAYER_MOTION, value);
    this.write();
  }

  /**
   * 上下滑动切歌（见 K_SWIPE_SWITCH_SONG）
   *
   * 开关一拨立刻生效：写入 AppStorage 后，播放页的 `@StorageLink(K_SWIPE_SWITCH_SONG)`
   * 会自己跟着变，松手时现读一次就能拿到新值，不必重进播放页 —— 与「播放页动效」同一套做法。
   * （之前这里还有一个 `isSwipeSwitchSong()` 读方法，但没有任何调用方 ——
   *  视图侧全走 StorageLink，留着只会让人以为另有生效路径，已删。）
   */
  isSwipeSwitchSong(): boolean {
    return this.swipeSwitchSong;
  }

  setSwipeSwitchSong(value: boolean): void {
    if (value === this.swipeSwitchSong) {
      return;
    }
    this.swipeSwitchSong = value;
    AppStorage.setOrCreate(K_SWIPE_SWITCH_SONG, value);
    this.write();
  }
  /** 是否记住播放进度 */
  isResumeProgress(): boolean {
    return this.resumeProgress;
  }

  /** 开关「记住播放进度」：关掉后所有歌都从头播 */
  setResumeProgress(value: boolean): void {
    if (value === this.resumeProgress) {
      return;
    }
    this.resumeProgress = value;
    AppStorage.setOrCreate(K_RESUME_PROGRESS, value);
    this.write();
  }

  // ---------------------------------------------------------------- lxserver 播放模式

  /** 是否打开 lxserver 播放模式（见 K_LXSERVER_ENABLED） */
  isLxServerEnabled(): boolean {
    return this.lxServerEnabled;
  }

  getLxServerUrl(): string {
    return this.lxServerUrl;
  }

  getLxServerUser(): string {
    return this.lxServerUser;
  }

  getLxServerPassword(): string {
    return this.lxServerPassword;
  }

  /** 是否让 lxserver 转发音频流（GET /api/music/download） */
  isLxServerProxy(): boolean {
    return this.lxServerProxy;
  }

  setLxServerEnabled(value: boolean): void {
    if (value === this.lxServerEnabled) {
      return;
    }
    this.lxServerEnabled = value;
    AppStorage.setOrCreate(K_LXSERVER_ENABLED, value);
    this.write();
  }

  setLxServerUrl(value: string): void {
    if (value === this.lxServerUrl) {
      return;
    }
    this.lxServerUrl = value;
    AppStorage.setOrCreate(K_LXSERVER_URL, value);
    this.write();
  }

  setLxServerUser(value: string): void {
    if (value === this.lxServerUser) {
      return;
    }
    this.lxServerUser = value;
    AppStorage.setOrCreate(K_LXSERVER_USER, value);
    this.write();
  }

  setLxServerPassword(value: string): void {
    if (value === this.lxServerPassword) {
      return;
    }
    this.lxServerPassword = value;
    AppStorage.setOrCreate(K_LXSERVER_PASSWORD, value);
    this.write();
  }

  setLxServerProxy(value: boolean): void {
    if (value === this.lxServerProxy) {
      return;
    }
    this.lxServerProxy = value;
    AppStorage.setOrCreate(K_LXSERVER_PROXY, value);
    this.write();
  }

}
