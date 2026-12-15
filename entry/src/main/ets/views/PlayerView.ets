import { PlaySession, PlaylistSummary, SongItem } from '../core/player/PlaySession';
import { K_BUFFERED_SECONDS, K_BUFFERING, K_CURRENT_ART,
  K_CURRENT_COVER, K_CURRENT_CREDIT, K_CURRENT_ID, K_CURRENT_NAME,
  K_CURRENT_QUALITY, K_CURRENT_SINGER, K_CURRENT_SOURCE, K_CURRENT_TITLE, K_DURATION, K_LYRIC_LINES,
  K_LYRIC_STATUS, K_LYRIC_TRANSLATION_STATUS, K_PLAYER_STATUS, K_PLAY_MODE,
  K_PROGRESS } from '../core/player/PlaySession';
import { LyricLine, activeLyricIndex, hasTranslatedLines } from '../core/music/Lyric';
import { K_LYRIC_BLUR, K_LYRIC_CENTERED, K_LYRIC_FONT_SIZE, K_LYRIC_KEEP_SCREEN, K_LYRIC_TRANSLATION,
  K_PLAYER_MOTION, K_SHOW_MINI_LYRIC, K_SWIPE_SWITCH_SONG, PLAYER_MOTION_IMMERSIVE, PLAYER_MOTION_LIGHT,
  PLAYER_MOTION_OFF } from '../core/settings/PlaySettings';
import { I_CAST, I_CHECK_CIRCLE, I_CHEVRON_DOWN, I_COMMENT, I_DOWNLOAD, I_MORE_CIRCLE,
  I_NEXT, I_ORDER_PLAY, I_PAUSE, I_PLAY, I_PREV, I_QUEUE, I_REPEAT, I_REPEAT_ONE, I_SHARE, I_SHUFFLE,
  IconGlyph } from '../ui/Icons';
import { CoverArt, FavoriteHeart, SingerLink } from '../ui/Widgets';
import { MarqueeText } from '../ui/MarqueeText';
import { AVCastPicker, AVCastPickerStyle } from '@kit.AVSessionKit';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { DownloadItem, DownloadManager, downloadKeyOf, K_APP_FOREGROUND } from '../core/download/DownloadManager';
import { isLocalSong, LocalMusic } from '../core/local/LocalMusic';
import { isWebDavSong, WebDavLibrary } from '../core/webdav/WebDavLibrary';
import { LxMusicInfo } from '../core/music/MusicSearch';
import { C_BG, C_ICON_GREEN, C_RED } from '../ui/Theme';
import { AudioEffectSettings, defaultFx, EQ_PRESETS, EqPreset, K_EQ_ACTIVE, K_EQ_DIRTY,
  K_EQ_ENABLED, K_EQ_PRESET, K_FX_STATE, K_SPECTRUM_ENABLED, K_SPECTRUM_STYLE,
  K_SPECTRUM_PALETTE, SpaceFxState } from '../core/settings/AudioEffectSettings';
import { HdsEdgeFlowLight } from '../ui/Hds';
import { BREATH_CYCLE_MS, BREATH_SCALE_MAX, BREATH_SCALE_REST, BREATH_SETTLE_MS, CoverTint,
  HALO_GLOW_MAX, HALO_GLOW_REST, MOTION_FPS_30, PlayerAtmosphere, PlayerHalo, PlayerLightBand,
  PlayerRipple, PlayerSpectrum, PlayerSparks, swayOf, TILT_FLOAT_MAX, TILT_SETTLE_MS, TILT_X_CYCLE_MS, TILT_X_MAX,
  TILT_Y_CYCLE_MS, TILT_Y_MAX } from '../ui/PlayerStage';
import { COVER_RADIUS_DEFAULT, K_COVER_RADIUS } from '../core/settings/AppearanceSettings';
import { setSpectrumHandler } from '../core/player/SpectrumBus';
import { LyricMatchSheet } from './LyricMatchSheet';
import { CommentSheet } from './CommentSheet';
import { AddToPlaylistSheet } from './AddToPlaylistSheet';
import { SyncManager } from '../core/sync/SyncManager';
import { AddMusicResult } from '../core/sync/LocalLibrary';
import { displayQuality, K_ACTUAL_QUALITY, LOCAL_QUALITY_MARK, isExtendedQuality, isFileQuality,
  qualityFallbackNote, qualityLabel, switchableQualitys, targetQuality } from '../core/music/Quality';
import { PlaySettings } from '../core/settings/PlaySettings';
import { K_SONG_META_PLAYER, SONG_META_PLAYER_DEFAULT } from '../core/settings/SongMetaSettings';
import { isCompactSquareWindow, isShortWindow, isWideWindow, K_WINDOW_HEIGHT } from '../ui/Layout';

function formatTime(seconds: number): string {
  const total: number = Math.max(0, Math.floor(seconds));
  const m: number = Math.floor(total / 60);
  const s: number = total % 60;
  return `${m < 10 ? '0' : ''}${m}:${s < 10 ? '0' : ''}${s}`;
}

/** 值 / 总长 -> 百分比（0~100），总长还不知道（0）时给 0 */
function percentOf(value: number, total: number): number {
  if (total <= 0) {
    return 0;
  }
  const percent: number = (value / total) * 100;
  if (percent < 0) {
    return 0;
  }
  return percent > 100 ? 100 : percent;
}

/** 进度条几何：自绘的缓冲条要让出半个滑块，才能和 Slider 的轨道对齐 */
const TRACK_THICKNESS: number = 3;
const BLOCK_SIZE: number = 9;
const TRACK_INSET: number = BLOCK_SIZE / 2;
/** 进度条宽度变化的过渡时长：缓冲是分块长出来的，加个短过渡看着才像连续走 */
const TRACK_ANIM_MS: number = 260;

/** 窄屏封面边长（vp）：手机上试出来的尺寸，要能塞进一屏还能露出歌名与控件 */
const COVER_SIZE_PHONE: number = 252;
/** 封面边长的下限：窗口再矮也留一个还认得出是封面的尺寸 */
const COVER_SIZE_MIN: number = 120;
/** 宽屏（平板 / 折叠屏展开）封面边长的上限 */
const COVER_SIZE_MAX: number = 300;
/**
 * 封面块里除封面本身占掉的高度（vp）—— **只有歌名 + 歌手两行**时
 *
 * 那两行字（歌名 22 / 歌手 13.5，约 58）+ 封面与它之间的间距 26。算「这个高度放得下
 * 多大的封面」时要先把它刨掉，否则封面会把这几行挤出去。
 */
const COVER_BLOCK_CHROME: number = 84;
/**
 * 多一行字（第二行的关联出处）要额外让出的高度（vp）
 *
 * 12.5 的字加上行间距约 24；专辑与歌手同占第三行，不额外加高。
 * 开关关掉时这一项不算，封面尺寸与加这个功能之前**完全一样**。
 */
const COVER_BLOCK_EXTRA_LINE: number = 24;
/** 封面左右的留白（coverBlock 的 padding，宽屏算半栏能放多宽时要用） */
const COVER_SIDE_PADDING: number = 60;

/**
 * 顶栏内容区高度（vp，不含状态栏留白）
 *
 * 顶栏实际高度是它 + topInset（见 build 里顶栏的 height）。
 * 「上下滑动切歌」要按拖动**起点**分区域，边界就是这条线，所以抽成常量，
 * 免得以后改了顶栏高度、手势的命中区域却没跟着动。
 */
const TOP_BAR_HEIGHT: number = 56;

/**
 * 上下滑动切歌：位移阈值（vp）
 *
 * 72 是「明确的一划」而不是「手指蹭了一下」：播放页上单手滑动的常见幅度在 100vp 上下，
 * 而误触（点按钮时手指带出的一点纵向位移）一般不超过 30vp。低于它时再看速度。
 */
const SWIPE_SONG_DISTANCE: number = 72;
/**
 * 上下滑动切歌：速度阈值（vp/s）
 *
 * 位移不够但甩得够快也算 —— 快速轻扫是这类手势最常见的用法（与位移阈值取「或」关系）。
 * 800vp/s 大概是「一划而过」的下限：正常慢速拖动通常只有两三百。
 */
const SWIPE_SONG_VELOCITY: number = 800;
/**
 * 纵向拖动被判定为切歌时，纵向位移至少要是横向的多少倍
 *
 * PanGesture 已经限定 Vertical 了，这一道是**第二层保险**：斜着划、或者某个版本把
 * 横向手势也带进来时，不至于把一次左右滑动（比如在 Swiper 上翻页）认成切歌。
 */
const SWIPE_SONG_DIRECTION_RATIO: number = 1.5;

/**
 * 全屏播放器
 *
 * 洛雪的播放页是一张「封面 / 歌词」双页可横滑的深色页：背景是当前封面的高斯模糊，
 * 顶部只有下拉箭头、页码指示和分享；底部是进度条 + 播放控制 + 一排功能入口。
 *
 * **宽屏（平板 / 折叠屏展开态）不分页**：改成左右并排 —— 左边是封面、歌名与全部控件，
 * 右边是歌词（照华为音乐的平板播放页）。宽屏上两边本来就看得全，再让人左右翻页是多余的，
 * 所以页码指示在宽屏下也不显示。窄屏一切照旧（Swiper 双页 + 页码点）。
 */
@Component
export struct PlayerView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /**
   * 窗口宽度（vp）：决定是不是走「左封面 + 右歌词」的宽屏版式
   *
   * 由壳层传进来（pages/Index.ets 里有这个值），与 topInset / bottomInset 同一条路。
   */
  @Prop windowWidth: number = 0;
  @StorageLink(K_WINDOW_HEIGHT) windowHeight: number = 0;
  onClose: () => void = () => {
  };
  onOpenQueue: () => void = () => {
  };
  /**
   * 「歌词页不熄屏」要动的是窗口，窗口在 pages/Index.ets 手里，
   * 所以这里只报「该不该常亮」，由页面去开/关。
   */
  onKeepScreenOn: (on: boolean) => void = () => {
  };
  /**
   * 覆盖物（评论 / 更多 / 音质 / 匹配歌词）开着没有：壳层据此决定系统返回键先收哪一层
   *
   * 壳层拿不到子组件的状态，所以在下面四个 @State 上挂 @Watch，任何一个开合都上报一次。
   */
  onOverlayChange: (open: boolean) => void = () => {
  };
  /**
   * 壳层发来的「返回键」信号（每按一次 +1）
   *
   * 播放页是系统全屏模态，返回键本来是直接被壳层收掉的；壳层发现覆盖物开着时会改成
   * 把这个信号 +1 交过来，由这里把最上面那层收掉。见 pages/Index.ets 的 onWillDismiss。
   */
  @Prop @Watch('onBackRequested') backTick: number = 0;

  @StorageLink(K_SHOW_MINI_LYRIC) showMiniLyric: boolean = false;
  @StorageLink(K_LYRIC_BLUR) lyricBlur: boolean = true;
  @StorageLink(K_LYRIC_CENTERED) lyricCentered: boolean = true;
  @StorageLink(K_LYRIC_FONT_SIZE) lyricFontSize: number = 19;
  @StorageLink(K_LYRIC_KEEP_SCREEN) @Watch('syncKeepScreenOn') lyricKeepScreen: boolean = true;
  /**
   * 歌词页是否显示译文（设置 - 播放设置「显示歌词译文」，默认开）
   *
   * 这个值只管显不显示；「有没有译文」看 lyricLines 里每一行的 translation，
   * 按钮的亮暗要同时满足两者（见 translationActive）。
   */
  @StorageLink(K_LYRIC_TRANSLATION) @Watch('onTranslationVisibilityChanged') showLyricTranslation: boolean = true;
  /** 译文查找状态：idle / loading / ready / none（见 PlaySession.ensureLyricTranslation） */
  @StorageLink(K_LYRIC_TRANSLATION_STATUS) lyricTranslationStatus: string = 'idle';
  /** 当前这首歌的条目 id：传给收藏爱心（换歌时爱心跟着换状态），也在换歌时收起评论页 */
  @StorageLink(K_CURRENT_ID) @Watch('onCurrentIdChanged') currentId: string = '';
  @StorageLink(K_CURRENT_NAME) name: string = '';
  @StorageLink(K_CURRENT_SINGER) singer: string = '';
  /** 当前这首的来源平台：点歌手名时用它去对应的平台认人（见 ui/ArtistNav.ets） */
  @StorageLink(K_CURRENT_SOURCE) currentSource: string = '';
  /**
   * 当前这首的关联出处（「TV动画《…》片头曲」这类）
   *
   * 播放页第三行只画这一段：与列表行第二行那半句是同一份数据（见 core/music/SongMeta
   * 的 songPlayerMetaOf），所以两边不会一个有一个没有。空串 = 整行不画。
   */
  @StorageLink(K_CURRENT_CREDIT) credit: string = '';
  /**
   * 第一行的「歌名 (别名)」
   *
   * 拼法与列表行第一行是同一处（`SongMeta.songTitleText`）：别名接在歌名后面的括号里。
   * 这里是**已经拼好的整段**，播放页只负责决定显示它还是只显示歌名（开关）。
   */
  @StorageLink(K_CURRENT_TITLE) titleText: string = '';
  /**
   * 设置 - 外观 →「播放页显示别名与出处」
   *
   * 默认开。关掉之后第三行出处不画、第一行也不再拼别名（回到省略号截断），
   * 播放页就是原来的「歌名 + 歌手」两行。列表那一项（`K_SONG_META`）是独立开关，各管各的。
   */
  @StorageLink(K_SONG_META_PLAYER) showPlayerMeta: boolean = SONG_META_PLAYER_DEFAULT;
  @StorageLink(K_CURRENT_COVER) @Watch('onCoverChanged') cover: string = '';
  @StorageLink(K_CURRENT_ART) art: boolean = false;
  @StorageLink(K_CURRENT_QUALITY) quality: string = '128k';
  /**
   * 本次**实际生效**的音质档（见 Quality.ets 的 K_ACTUAL_QUALITY）
   *
   * 与上面那项分开：`quality` 是「这一次按哪一档去要地址」，换源 / 降档之前就写进去了；
   * 这一项只在真正出声那一刻写。界面显示音质一律走 {@link displayQuality}，
   * 以免「设置里选了母带、其实在放 FLAC」。空串 = 还没解析出来。
   */
  @StorageLink(K_ACTUAL_QUALITY) actualQuality: string = '';
  /**
   * 音效状态（顶栏那颗「EQ · 预设名」的标识用）
   *
   * 只读订阅 AudioEffectSettings 写进 AppStorage 的那两份值：开着才显示标识，
   * 名字就是当前这套预设（手动拖过滑块会变成「自定义」）。
   */
  @StorageLink(K_EQ_ENABLED) @Watch('onEqEnabledChanged') eqEnabled: boolean = false;
  /** 节拍频谱开关（音效设置里控制，默认开） */
  @StorageLink(K_SPECTRUM_ENABLED) spectrumEnabled: boolean = true;
  /** 频谱样式（音效设置里选） */
  @StorageLink(K_SPECTRUM_STYLE) spectrumStyle: number = 0;
  /** 频谱配色（音效设置里选） */
  @StorageLink(K_SPECTRUM_PALETTE) spectrumPalette: number = 0;
  @StorageLink(K_EQ_PRESET) eqPreset: string = 'off';
  /** 推子改过但还没点「应用」（见 AudioEffectSettings 的 K_EQ_DIRTY）：标识要写出「未应用」 */
  @StorageLink(K_EQ_DIRTY) eqDirty: boolean = false;
  /**
   * 这一趟播放是否**真的**过了音效（播放器写的，见 LxPlayer.markEqApplied）
   *
   * 开关开着不代表这一首就带音效：格式不被解码器支持、带请求头的长音频没在预缓冲
   * 窗口内下完，都会回退原声。标识必须能分辨，否则用户听不出差别时只会以为音效坏了。
   */
  @StorageLink(K_EQ_ACTIVE) eqActive: boolean = false;
  /** 空间音效状态：EQ 停在「原声」但开了空间模块时，标识要改说「空间」 */
  @StorageLink(K_FX_STATE) fx: SpaceFxState = defaultFx();
  @StorageLink(K_PLAYER_STATUS) @Watch('onStatusChanged') status: string = 'idle';
  /** 播放页封面圆角（外观设置里可调，默认 12） */
  @StorageLink(K_COVER_RADIUS) coverRadius: number = COVER_RADIUS_DEFAULT;
  /** 弱网下播放器在等数据：状态仍是 playing，但播放钮要显示成转圈 */
  @StorageLink(K_BUFFERING) buffering: boolean = false;
  /** 已缓冲到哪个位置（秒）：进度条上比已播更长的那一段（见 bufferTrack） */
  @StorageLink(K_BUFFERED_SECONDS) buffered: number = 0;
  @StorageLink(K_PROGRESS) @Watch('onProgressChanged') progress: number = 0;
  @StorageLink(K_DURATION) duration: number = 0;
  @StorageLink(K_LYRIC_LINES) @Watch('onLyricChanged') lyricLines: LyricLine[] = [];
  @StorageLink(K_LYRIC_STATUS) lyricStatus: string = 'none';
  @StorageLink(K_PLAY_MODE) playMode: string = 'list';
  @State pageIndex: number = 0;
  /** 右下角「更多」的底部面板是否展开（开合都上报壳层，返回键要用，见 onOverlayChange） */
  @State @Watch('syncOverlayState') moreOpen: boolean = false;
  /** 「匹配歌词」面板是否展开（本地歌专用） */
  @State @Watch('syncOverlayState') matchOpen: boolean = false;
  /** 音质面板是否展开（进度条下面那颗音质钮点出来的） */
  @State @Watch('syncOverlayState') qualityOpen: boolean = false;
  /** 评论页是否展开（铺满播放器的自绘覆盖物，见 CommentSheet 开头的说明） */
  @State @Watch('syncOverlayState') commentOpen: boolean = false;
  /**
   * 播放页「更多」里点「添加到歌单」后弹的选歌单面板（见 playlistOverlay）
   *
   * 群反馈 2026-11-23（用户提供截图）：歌曲菜单里只有「播放 / 添加到播放列表 /
   * 添加到下一个播放 / 查看评论」，缺「添加到歌单」。歌单详情、在线榜单、播放历史、
   * 本地音乐那几处的行菜单都有这一项，只有播放页漏了。
   */
  @State @Watch('syncOverlayState') playlistOpen: boolean = false;
  /** 打开面板那一刻重新读到的歌单列表（刚建的歌单马上能选到，与其它页同一做法） */
  @State playlistCandidates: PlaylistSummary[] = [];
  /** 当前唱到的歌词行；-1 = 没有时间轴/还没开始 */
  @State activeLine: number = -1;
  /** 当前这首是否至少有一句译文（歌词整批换掉时重算，见 onLyricChanged） */
  @State hasLyricTranslation: boolean = false;
  /** 正在按需找译文（按钮转圈；即使设置关着，点按钮也会先找一次再打开） */
  @State translationLoading: boolean = false;
  /**
   * 译文查找的请求序号
   *
   * 切歌时旧请求可能还没回来；没有序号的话，旧请求结束会把新歌的「正在查找」清掉，
   * 甚至让两轮查找的状态互相覆盖。每次发起 +1，回来时对不上就整轮丢弃。
   */
  private translationLookupSeq: number = 0;
  /**
   * 歌词列表的强制重建版本
   *
   * ForEach 只按 key 判断条目要不要更新：补到译文时「时间 + 原文」都没变，
   * 不换 key 的话行里的译文可能一直不出现。版本号进 key，数据更新与「译」开关
   * 都会 +1，保证每一行真的重画；列表自身的滚动位置不会因此回到顶部。
   */
  @State lyricRenderVersion: number = 0;
  /**
   * 封面的弹簧缩放（播放 1.05 / 暂停 0.95）
   *
   * 系统没有「带过冲的弹簧」这个曲线（Curve 里最接近的也是单向缓动），
   * 所以这里按 16ms 一帧做数值积分：阻尼弹簧，约 12% 过冲、0.5 秒收住。
   * 播放/暂停时封面「弹」一下，是这类播放器最容易被记住的一处细节。
   */
  @State coverSpringScale: number = 1;
  /**
   * 量到的「封面区」可用高度（vp，0 = 还没量到）
   *
   * 宽屏左栏与窄屏封面页各自把自己那块的高度报上来（见 rememberCoverArea），
   * 封面按它收缩 —— 横屏 / 折叠屏展开时窗口又宽又矮，写死 252 的封面会整个压到
   * 下面的进度条与播放钮上（见 coverBoxSize）。
   */
  @State coverAreaHeight: number = 0;

  // ------------------------------------------------------------ 播放页动效（三档，方法见下面 motionShouldRun 一段）

  /**
   * 播放页动效档位（设置 - 播放设置 - 播放页动效，三档，默认轻量）
   *
   *   - `off`       封面不呼吸、光晕不明暗、边缘光带整颗卸载 —— 整页完全静态。
   *   - `light`     呼吸 + 主色光晕 + 边缘光带。
   *   - `immersive` 再加封面 3D 倾斜漂浮、扩散波纹、上浮光点、氛围底流动。
   *
   * 三档共用同一个判定入口（见 motionShouldRun）；沉浸档独有的那几件再由它二次收口。
   * 封面主色的**氛围底在三档里都留着**：它是静态渐变，画一次就不再变，不产生持续功耗。
   */
  @StorageLink(K_PLAYER_MOTION) @Watch('syncPlayerMotion') playerMotion: string = PLAYER_MOTION_LIGHT;
  /**
   * 上下滑动切歌（设置 - 播放设置，默认关，见 PlaySettings.K_SWIPE_SWITCH_SONG）
   *
   * 这里只订阅、不缓存到别处：手势每次松手时现读，所以设置页一拨立刻生效，
   * 不用重进播放页；关着时手势分支与加这一项之前逐字一致（见 onVerticalPanEnd）。
   */
  @StorageLink(K_SWIPE_SWITCH_SONG) swipeSwitchSong: boolean = false;
  /**
   * 应用是否在前台（EntryAbility 的 onForeground / onBackground 维护，见 DownloadManager）
   *
   * 退到后台要立刻停：后台还挂着一条无限循环的动画，就是白烧电。这个 key 本来就有
   * （自动下载在用），直接订阅，不再自己起一套前后台监听。
   */
  @StorageProp(K_APP_FOREGROUND) @Watch('syncPlayerMotion') appForeground: boolean = true;
  /**
   * 播放页这一刻是否真的可见
   *
   * 用 onVisibleAreaChange 量（挂在 build 的根 Stack 上）：模态被收起、被别的浮层整个
   * 盖住时它会变成 false。播放页是全屏模态（bindContentCover），收起时组件本来就会被
   * 销毁（aboutToDisappear 兜底），这一项补的是「还在树上但看不见」的那一段。
   */
  @State stageVisible: boolean = true;
  /** 呼吸推进出来的缩放（静止态恒为 BREATH_SCALE_REST） */
  @State breathScale: number = BREATH_SCALE_REST;
  /** 光晕当前明暗（静止态恒为 HALO_GLOW_REST） */
  @State haloGlow: number = HALO_GLOW_REST;
  /**
   * 动效此刻是否在跑
   *
   * 与「该不该跑」分开存一份：build 里要靠它决定光带挂不挂、以及 scale 要不要乘呼吸值。
   * 这样即使某天框架没能打断那条无限动画，画面上依然是静止的（乘的是 1）。
   */
  @State motionRunning: boolean = false;
  /**
   * 沉浸档的重效果此刻是否在跑
   *
   * 与 motionRunning 分两个状态：`light` 档要 motionRunning 为真、沉浸档那几件为假，
   * build 里各自按自己那个值挂东西，不会出现「轻量档把波纹也挂上」。
   */
  @State immersiveRunning: boolean = false;
  /**
   * 封面 3D 倾斜的两个相位（0~1，静止恒为 0）
   *
   * 为什么不直接存「角度」：角度 = 振幅 × {@link swayOf}(相位)。相位在 0 与 1 上正弦
   * 都是 0，所以「起」与「停」都不会有一下跳变 —— 这一点在 ±3° 的倾斜上很要紧，
   * 一个 3° 的生硬跳变整页都看得见。
   */
  @State tiltPhaseX: number = 0;
  @State tiltPhaseY: number = 0;
  /**
   * 动效代数：切歌时 +1
   *
   * 只用来当波纹的 ForEach key（见 PlayerRipple 的 generation），这样切歌时三圈波纹
   * 是**重建**、从封面边缘重新开始，而不是接着上一首的进度往下跑。
   */
  @State motionGeneration: number = 0;
  /** 当前封面主色（'#RRGGBB'；空串 = 取不到，退化成「封面模糊 + 深色渐变」） */
  @State stageTint: string = '';
  /** native EQ 推来的实时频谱（16 段 0~1）；空数组 = 没开 EQ，频谱走律动降级 */
  @State spectrumLevels: number[] = [];

  private controller: SwiperController = new SwiperController();
  private lyricScroller: Scroller = new Scroller();
  /** 弹簧的目标值与速度（速度不参与渲染，不需要 @State） */
  private coverSpringTarget: number = 1;
  private coverSpringVelocity: number = 0;
  private coverSpringTimer: number = 0;
  private coverSpringLastMs: number = 0;
  /** 封面主色解析器（一首歌一次；页面收起时 cancel，不留定时器） */
  private tintProbe: CoverTint = new CoverTint();

  aboutToAppear(): void {
    // 打开播放器时可能已经唱到一半了，先把当前行对上，别等下一秒 timeUpdate
    this.activeLine = activeLyricIndex(this.lyricLines, this.progress);
    this.hasLyricTranslation = hasTranslatedLines(this.lyricLines);
    // 上次已经开着译文：进播放页时这首若还没有译文，也自动补一次，不用再点「译」
    this.maybeAutoTranslate();
    this.syncKeepScreenOn();
    // 进来时正在播就直接是放大的样子，不要从 1 弹一下（那是给「切播放状态」用的）
    this.coverSpringTarget = this.playing() ? 1.05 : 0.95;
    this.coverSpringScale = this.coverSpringTarget;
    // 歌词列表也对到当前那句（宽屏下歌词栏一开始就摆着，靠的就是这一次）
    this.alignLyricScrollSoon();
    // 进来时可能已经在放：动效该跑就直接起，别等第一次播放状态变化
    this.syncPlayerMotion();
    this.resolveStageTint();
    // 订阅 native 实时频谱：开 EQ 时每 33ms 推 16 段能量，驱动音柱真实起伏
    setSpectrumHandler((levels: number[]): void => {
      this.spectrumLevels = levels;
    });
  }

  aboutToDisappear(): void {
    // 播放器收起就把常亮还回去，别让这个窗口一直钉在亮屏上
    this.onKeepScreenOn(false);
    this.stopCoverSpring();
    // 页面没了就停呼吸（并把那条无限动画换掉）、把还在等封面位图的重试也收掉
    this.stopBreathing();
    /**
     * 沉浸档也在这里收一次
     *
     * 页面被销毁时波纹 / 光点本来会跟着一起消失，但 `stopFloating` 还会把两个相位
     * 归零、把 `immersiveRunning` 置 false —— 这样即使某天播放页不是「销毁」而是
     * 「复用同一棵树」，也不会继承到一个还在摆的角度或一层还在发射的粒子。
     */
    this.stopFloating();
    this.tintProbe.cancel();
    setSpectrumHandler(null);   // 注销频谱订阅，别让 native 回调持有已销毁的页面
  }

  // ------------------------------------------------------------ 返回键（覆盖物优先）

  /** 有没有自绘覆盖物开着（有的话返回键先收它，而不是收起整个播放页） */
  private hasOverlay(): boolean {
    return this.commentOpen || this.matchOpen || this.qualityOpen || this.moreOpen
      || this.playlistOpen;
  }

  /** 四个 @State 任何一个开合都走这里：把「有没有覆盖物」上报给壳层 */
  syncOverlayState(): void {
    this.onOverlayChange(this.hasOverlay());
  }

  /**
   * 壳层把返回键交过来了：收掉最上面那层
   *
   * 顺序与视觉层级一致：评论铺满在最上面，其次匹配歌词 / 音质面板，最后是「更多」。
   * 一层都没有时（理论上走不到：壳层只在有覆盖物时才转过来）兜底收起播放页，
   * 免得状态不同步时按返回键什么都不发生。
   */
  onBackRequested(): void {
    if (!this.hasOverlay()) {
      this.onClose();
      return;
    }
    if (this.commentOpen) {
      this.commentOpen = false;
    } else if (this.matchOpen) {
      this.matchOpen = false;
    } else if (this.qualityOpen) {
      this.qualityOpen = false;
    } else if (this.playlistOpen) {
      this.playlistOpen = false;
    } else {
      this.moreOpen = false;
    }
    // @Watch 已经会上报，这里再同步一次只是顺手，保证与壳层一致
    this.syncOverlayState();
  }

  /** 播放状态变了：让封面弹到对应的目标尺寸（弹簧过程由 startCoverSpring 推进） */
  onStatusChanged(): void {
    this.coverSpringTarget = this.playing() ? 1.05 : 0.95;
    this.startCoverSpring();
    // 播放 <-> 暂停（以及 loading / idle）直接决定呼吸该不该跑：暂停、停止一律停掉动画
    this.syncPlayerMotion();
  }

  /**
   * 推进封面的阻尼弹簧（stiffness 220 / damping 13）
   *
   * 每 16ms 积一帧：加速度 = 位移差 * 刚度 - 速度 * 阻尼；位移与速度都足够小
   * （肉眼看不出、也快过一帧的像素）时直接吸附到目标值并停表，避免定时器常驻。
   */
  private startCoverSpring(): void {
    if (this.coverSpringTimer !== 0) {
      return;
    }
    this.coverSpringLastMs = Date.now();
    this.coverSpringTimer = setInterval(() => {
      const now: number = Date.now();
      // 卡顿掉帧时限制单帧步长，否则数值积分会发散（画面直接跳飞）
      const dt: number = Math.min(32, now - this.coverSpringLastMs) / 1000;
      this.coverSpringLastMs = now;
      const acc: number = (this.coverSpringTarget - this.coverSpringScale) * 220 - this.coverSpringVelocity * 13;
      this.coverSpringVelocity += acc * dt;
      this.coverSpringScale += this.coverSpringVelocity * dt;
      if (Math.abs(this.coverSpringTarget - this.coverSpringScale) < 0.0005
        && Math.abs(this.coverSpringVelocity) < 0.0005) {
        this.coverSpringScale = this.coverSpringTarget;
        this.coverSpringVelocity = 0;
        this.stopCoverSpring();
      }
    }, 16);
  }

  private stopCoverSpring(): void {
    if (this.coverSpringTimer !== 0) {
      clearInterval(this.coverSpringTimer);
      this.coverSpringTimer = 0;
    }
  }

  // ------------------------------------------------------------ 播放页动效（三档，见 ui/PlayerStage.ets）

  /**
   * 「动效该跑吗」——**唯一**的判定入口（三档共用）
   *
   * 四个条件缺一不可：用户在设置里没选「关闭」/ 应用在前台 / 播放页可见 / 正在播。
   * 为什么把「正在播」也算进来：封面在播放时轻轻呼吸是「这首歌活着」，一旦暂停还继续
   * 动就成了干扰，而且这时候用户多半就是要放下手机了 —— 那正是该省电的时刻。
   * 切歌时的 `loading` 也不满足 `playing()`，所以切歌那一段自然就是停的。
   */
  /** 音效开关变化：关掉音效时频谱音柱立刻消失（没有 PCM 来源，不再显示律动） */
  onEqEnabledChanged(): void {
    if (!this.eqEnabled && this.spectrumLevels.length > 0) {
      this.spectrumLevels = [];
    }
  }

  private motionShouldRun(): boolean {
    return this.playerMotion !== PLAYER_MOTION_OFF
      && this.appForeground && this.stageVisible && this.playing();
  }

  /** 是否沉浸档（只有这一档才挂波纹 / 光点 / 倾斜 / 流动背景） */
  private motionImmersive(): boolean {
    return this.playerMotion === PLAYER_MOTION_IMMERSIVE;
  }

  /**
   * 按当前状态开始或停掉动效
   *
   * 四个来源（档位 / 前后台 / 可见性 / 播放状态）任何一个变化都只调这一个函数，
   * 所以不会出现两处各自起一条动画、谁也不知道对方还在跑的情况。
   * 沉浸档的重效果在同一个入口里二次收口：档位不是 immersive 就一律走停。
   */
  syncPlayerMotion(): void {
    const run: boolean = this.motionShouldRun();
    if (run) {
      this.startBreathing();
    } else {
      this.stopBreathing();
      // 停播：清掉上一首残留的频谱数据，恢复时从律动降级起步（不会停在旧频帧）
      if (this.spectrumLevels.length > 0) {
        this.spectrumLevels = [];
      }
    }
    if (run && this.motionImmersive()) {
      this.startFloating();
    } else {
      this.stopFloating();
    }
  }

  /**
   * 起封面呼吸（缩放 1.0 -> 1.03、光晕 0.15 -> 0.3）
   *
   * 用 `animateTo` 的 `iterations: -1` + `PlayMode.Alternate`：一条**声明式**无限动画，
   * 由框架在渲染侧来回推进。这是本功能功耗的关键 —— JS 侧没有 setInterval、没有每帧
   * 回调，停下来就是真的没有东西在跑。
   *
   * （为什么封面弹簧那套是逐帧自己算的：它需要「过冲」，Curve 里没有带过冲的曲线；
   * 这里只要一来一回的缓动，声明式正好够用，也就没有定时器要维护。）
   */
  private startBreathing(): void {
    if (this.motionRunning) {
      return;
    }
    this.motionRunning = true;
    animateTo({
      duration: BREATH_CYCLE_MS,
      curve: Curve.EaseInOut,
      iterations: -1,
      playMode: PlayMode.Alternate,
    }, () => {
      this.breathScale = BREATH_SCALE_MAX;
      this.haloGlow = HALO_GLOW_MAX;
    });
  }

  /**
   * 停呼吸并回到静止态
   *
   * 同一个属性上的新 animateTo 会替换掉上一次动画（包括 iterations:-1 的那条无限循环），
   * 所以这里用一次 420ms 的短动画把值拉回 1 / 0.15：画面当场定住，那条无限动画也一并
   * 被换掉。另外 `motionRunning` 置 false 之后，build 里乘的是 1（而不是 breathScale），
   * 即使某天框架没能打断，画面上也已经是静止的 —— 双保险。
   */
  private stopBreathing(): void {
    if (!this.motionRunning) {
      return;
    }
    this.motionRunning = false;
    animateTo({ duration: BREATH_SETTLE_MS, curve: Curve.EaseOut }, () => {
      this.breathScale = BREATH_SCALE_REST;
      this.haloGlow = HALO_GLOW_REST;
    });
  }

  /**
   * 起沉浸档的重效果（3D 倾斜 + 漂浮）
   *
   * 波纹 / 光点不在这里「起」—— 它们由 build 按 `immersiveRunning` 挂载，
   * 一置真就出现在树上；流动背景由 PlayerAtmosphere 自己按 `flow` 跑。
   * 这里负责的是**需要相位驱动**的那两件事：绕 X 轴、绕 Y 轴的缓慢摆动。
   *
   * 两条 animateTo 各推进一个相位，周期故意不同（8s / 10s）：两条不同周期的正弦
   * 叠起来，合成的倾倒方向会慢慢游走，看起来是「浮着」而不是「来回机械摆动」。
   * 帧率上限交给 `MOTION_FPS_30`（expectedFrameRateRange），不按满帧跑。
   */
  private startFloating(): void {
    if (this.immersiveRunning) {
      return;
    }
    this.immersiveRunning = true;
    animateTo({
      duration: TILT_X_CYCLE_MS,
      curve: Curve.EaseInOut,
      iterations: -1,
      // PlayMode 没有 Restart：「一直从头重复」= Normal + iterations:-1
      playMode: PlayMode.Normal,
      expectedFrameRateRange: MOTION_FPS_30,
    }, () => {
      this.tiltPhaseX = 1;
    });
    animateTo({
      duration: TILT_Y_CYCLE_MS,
      curve: Curve.EaseInOut,
      iterations: -1,
      playMode: PlayMode.Normal,
      expectedFrameRateRange: MOTION_FPS_30,
    }, () => {
      this.tiltPhaseY = 1;
    });
  }

  /**
   * 停沉浸档：波纹 / 光点立刻卸载，倾斜在 380ms 内回到 0°
   *
   * `immersiveRunning` 先置 false，build 下一帧就把波纹与光点整颗摘掉（连同它们的
   * 无限动画与粒子发射循环一起）；倾斜不能硬切，所以用一次短 animateTo 把两个相位
   * 拉回 0 —— 同一个属性上的新动画会替换掉那条无限循环，不会留两份。
   */
  private stopFloating(): void {
    if (!this.immersiveRunning) {
      return;
    }
    this.immersiveRunning = false;
    animateTo({ duration: TILT_SETTLE_MS, curve: Curve.EaseOut }, () => {
      this.tiltPhaseX = 0;
      this.tiltPhaseY = 0;
    });
  }

  /**
   * 切歌：把沉浸档的旧动画先停再起
   *
   * 为什么不能只靠 onStatusChanged：切歌并不总是经过 `loading`（同一首重播、
   * 换码率重连、缓存命中都可能一直停在 playing），那时状态没变、没人通知动效，
   * 上一首的摆动相位与波纹进度就会直接续到新歌上 —— 观感是「这首的波纹是上一首剩下的」。
   *
   * 这里做的是**硬重置**：相位直接归零（不走动画 —— 切歌那一下本来就该断，
   * 让旧摆动慢慢收回去反而像卡了），代数 +1 让三圈波纹按新 key 重建。
   * 只在真的在跑的时候重置；没在跑就什么都不做（不动状态就不触发重绘）。
   */
  private restartPlayerMotion(): void {
    if (!this.immersiveRunning) {
      return;
    }
    this.immersiveRunning = false;
    this.tiltPhaseX = 0;
    this.tiltPhaseY = 0;
    this.motionGeneration++;
    // 同一个更新周期里立刻重新评估：条件仍然成立就起新的一份，从头开始
    this.syncPlayerMotion();
  }

  /** 封面绕 X 轴的倾角（度）：相位 0 / 1 上都是 0，所以起停都没有跳变 */
  private tiltXAngle(): number {
    return TILT_X_MAX * swayOf(this.tiltPhaseX);
  }

  /** 封面绕 Y 轴的倾角（度） */
  private tiltYAngle(): number {
    return TILT_Y_MAX * swayOf(this.tiltPhaseY);
  }

  /** 封面的上下漂浮偏移（vp）：跟着 Y 轴那条相位走，不再多维护一个状态 */
  private floatOffset(): number {
    return TILT_FLOAT_MAX * swayOf(this.tiltPhaseY);
  }

  /**
   * 取当前封面的主色（进页面 / 换封面 / 切歌各一次）
   *
   * 主色来自 CoverStore 里已经解好的那张小位图（迷你栏本来就在用它做同步绘制），
   * 取色交给系统的 ColorPicker（原生实现），**不在 JS 里遍历像素**，一首歌只取一次。
   * 拿不到就保持空串 —— 页面退化成原来那套「封面模糊 + 深色渐变」，不硬造颜色。
   */
  private resolveStageTint(): void {
    this.tintProbe.request(this.cover, (tint: string) => {
      this.stageTint = tint;
    });
  }

  /**
   * 换封面（切歌 / 封面晚到）：重新取一次主色，氛围底淡入过去
   *
   * 顺手把沉浸档的旧动画重置一遍：这里才是「切歌」最可靠的信号
   * （封面地址变了就是真的换歌了），见 restartPlayerMotion 的说明。
   */
  onCoverChanged(): void {
    this.resolveStageTint();
    this.restartPlayerMotion();
  }

  /**
   * 歌词页不熄屏
   *
   * 只有「全屏播放器停在歌词页」时才要求常亮：翻回封面页、关掉设置、
   * 播放器收起，三种情况都要还原，所以每次页码/设置变化都重算一遍。
   * 宽屏下歌词一直摆在右边，等于「一直在歌词页」。
   */
  private syncKeepScreenOn(): void {
    this.onKeepScreenOn(this.lyricKeepScreen && (this.wide() || this.pageIndex === 1));
  }

  /** 宽屏（≥ 600vp）：播放页走「左封面 + 右歌词」的并排版式，不分页 */
  private wide(): boolean {
    return isWideWindow(this.windowWidth);
  }

  /** 矮屏（如阔折叠 440×707、阔直板 440×744、横屏或方屏） */
  private isShort(): boolean {
    return isShortWindow(this.windowWidth, this.windowHeight);
  }

  /** 紧凑方屏（如 Pura X 1:1 外屏 326×326） */
  private isCompactSquare(): boolean {
    return isCompactSquareWindow(this.windowWidth, this.windowHeight);
  }

  /**
   * 封面边长（vp）
   *
   * 窄屏 252 是手机上试出来的尺寸（要能塞进一屏还能露出歌名与控件）；
   * 宽屏左边那一栏宽度富余得多，按窗口宽度的两成放大一点（封顶 300），
   * 免得在平板上一大栏里孤零零摆一张小图。
   *
   * 但**只看宽度是不够的**：宽屏左栏是「封面区 + 控件条」上下叠，封面区的高度来自窗口
   * 高度，横屏 / 折叠屏展开这类「宽而矮」的窗口下它比封面本身还矮。封面若是个死数，
   * 就会整个压到下面的进度条与播放钮上（代码注释里原本写的「窗口矮的时候先压缩封面区」
   * 也因此没做到）。所以这里再收两次：
   *   - 按**半栏宽度**收：宽屏左右各半栏，600vp 窗口下半栏只有 300，252 加左右各 30 的
   *     留白（312）本来就比它宽；
   *   - 按**量到的封面区高度**收：刨掉歌名那行占的高度，剩下的才是封面能给的最大边长。
   */
  private coverBoxSize(): number {
    let size: number = COVER_SIZE_PHONE;
    if (this.wide()) {
      const byWidth: number = Math.round(this.windowWidth * 0.2);
      size = Math.max(COVER_SIZE_PHONE, Math.min(COVER_SIZE_MAX, byWidth));
      const paneFit: number = Math.round(this.windowWidth / 2) - COVER_SIDE_PADDING;
      if (paneFit > 0) {
        size = Math.min(size, paneFit);
      }
    }
    const area: number = this.coverAreaHeight;
    if (area > 0) {
      size = Math.min(size, Math.round(area) - this.coverChrome());
    }
    const minSize: number = (area > 0 && area < 240) || this.isCompactSquare() ? 84 : COVER_SIZE_MIN;
    return Math.max(minSize, size);
  }

  /**
   * 封面下面那几行字与额外元素占掉的高度（vp）
   *
   * 计入歌名+歌手、第三行出处、频谱以及窄屏小歌词，避免阔折叠/矮屏下封面把下方元素挤出裁切区。
   */
  private coverChrome(): number {
    const creditShown: boolean = this.showPlayerMeta && this.credit.length > 0;
    const spectrumShown: boolean = this.motionRunning && this.eqEnabled && this.spectrumEnabled;
    const miniLyricShown: boolean = !this.wide() && this.showMiniLyric && this.currentLyric() !== null;
    const baseChrome: number = this.isCompactSquare() ? 66 : (this.isShort() ? 74 : COVER_BLOCK_CHROME);
    return baseChrome
      + (creditShown ? COVER_BLOCK_EXTRA_LINE : 0)
      + (spectrumShown ? 34 : 0)
      + (miniLyricShown ? 56 : 0);
  }

  private coverBlockSpace(): number {
    if (this.isCompactSquare()) {
      return 8;
    }
    return this.isShort() ? 14 : 26;
  }

  private controlRowHeight(): number {
    if (this.isCompactSquare()) {
      return 60;
    }
    return this.isShort() ? 72 : 84;
  }

  private playBtnSize(): number {
    return this.isCompactSquare() ? 56 : 72;
  }

  /**
   * 第一行显示什么：`歌名 (别名)`
   *
   * 开关开着时用 `K_CURRENT_TITLE`（与列表行第一行同一套拼法），关着时退回原样的歌名。
   * `titleText` 为空（还没换过歌 / 老存档）时也退回歌名，绝不显示空行。
   */
  private displayTitle(): string {
    return this.showPlayerMeta && this.titleText.length > 0 ? this.titleText : this.name;
  }

  /**
   * 记下封面区的高度
   *
   * `onSizeChange` 是布局过程中同步回调的，官方文档明确提醒：在里面直接改状态会被卷进
   * 当帧的动画闭包（播放器正好一直在跑封面弹簧与翻页动画），所以推到下一个任务里再改。
   * 这里不会来回震荡：封面区的尺寸由 layoutWeight / 整页高度定死，跟封面自己多大无关。
   */
  private rememberCoverArea(area: SizeOptions): void {
    const raw = area.height;
    if (typeof raw !== 'number' || raw <= 0) {
      return;
    }
    setTimeout(() => {
      this.coverAreaHeight = raw;
    }, 0);
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  /**
   * 点收藏：走会话的收藏接口（收藏是参与同步的数据，会即时上行到服务端）。
   *
   * 爱心自己的状态由 FavoriteHeart 读 AppStorage 里的收藏名单决定，这里不用回写：
   * 收藏一变，页面上所有爱心（含这一颗）自己就重绘了。
   */
  private toggleLiked(): void {
    const session = PlaySession.getInstance();
    const item: SongItem | null = session.current;
    if (item === null) {
      return;
    }
    if (session.isFavorite(item.id)) {
      if (session.removeFavorite(item.id)) {
        this.toast(`已取消收藏「${item.name}」`);
      }
    } else if (session.addFavorite(item)) {
      this.toast(`已收藏「${item.name}」`);
    }
  }

  /**
   * 分享（右上角）
   *
   * 走系统的分享面板（ShareKit 的 systemShare），内容按「歌名-歌手-解析出来的播放链接」拼。
   * 链接优先用正在播的那一条；解析不出来（音源失效等）就只分享歌名与歌手，并提示一声。
   * 平台给的播放地址大多带时效，分享出去的链接过一阵会失效，这是平台侧规则。
   */
  private async share(): Promise<void> {
    const name: string = this.name;
    if (name.length === 0) {
      this.toast('还没有正在播放的歌');
      return;
    }
    this.toast('正在解析分享链接…');
    const url: string = await PlaySession.getInstance().currentMusicUrl();
    const title: string = this.singer.length > 0 ? `${name}-${this.singer}` : name;
    if (url.length === 0) {
      this.toast('这首歌没解析出链接（音源可能已失效），只分享歌名');
    }
    const record: systemShare.SharedRecord = {
      utd: utd.UniformDataType.PLAIN_TEXT,
      content: url.length > 0 ? `${title}-${url}` : title,
      title: title,
    };
    try {
      const data: systemShare.SharedData = new systemShare.SharedData(record);
      const options: systemShare.ShareControllerOptions = {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DETAIL,
      };
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await new systemShare.ShareController(data).show(context, options);
    } catch (err) {
      this.toast(`分享失败：${(err as BusinessError).message}`);
    }
  }

  /** 当前这首是不是本地音乐（决定要不要给「匹配歌词」入口） */
  private isCurrentLocal(): boolean {
    return LocalMusic.getInstance().hasId(this.currentId);
  }

  /** 当前这首是不是云端（WebDAV）音乐：匹配歌词的入口对它与本地歌一样需要 */
  private isCurrentWebDav(): boolean {
    return WebDavLibrary.getInstance().hasId(this.currentId);
  }

  /** 本地歌 / 云端歌的时长（毫秒，0 = 未知）：给匹配结果排序用 */
  private currentLocalDurationMs(): number {
    if (this.isCurrentWebDav()) {
      const lib = WebDavLibrary.getInstance();
      return lib.durationMsOf(lib.keyOfId(this.currentId));
    }
    const music = LocalMusic.getInstance();
    return music.durationMsOf(music.keyOfId(this.currentId));
  }

  /**
   * 用户在手动的匹配面板里选中了一条：记住它并重新取词
   *
   * 本地歌与云端歌的匹配结果各存各的库（都是非同步侧表那一套），按当前这首的来源选。
   */
  private applyLyricMatch(info: LxMusicInfo, source: string): void {
    const key: string = this.matchOwnerKey();
    if (key.length === 0) {
      this.matchOpen = false;
      return;
    }
    if (this.isCurrentWebDav()) {
      WebDavLibrary.getInstance().saveMatch(key, source, JSON.stringify(info));
    } else {
      LocalMusic.getInstance().saveMatch(key, source, JSON.stringify(info));
    }
    this.matchOpen = false;
    this.toast(`已匹配到「${info.name} - ${info.singer}」，正在取词`);
    PlaySession.getInstance().refreshLyric();
  }

  /** 当前这首在它所属库里的 key（本地 / 云端；都不是则空串） */
  private matchOwnerKey(): string {
    if (this.isCurrentWebDav()) {
      return WebDavLibrary.getInstance().keyOfId(this.currentId);
    }
    return LocalMusic.getInstance().keyOfId(this.currentId);
  }

  /**
   * 换歌了就把评论页收起来
   *
   * 洛雪遇到切歌只提示一句「这已经是「X」的评论啦」，等用户自己点刷新；
   * 这里直接收起：那一层铺满整个播放器，显示的又永远是「当前这首」的评论，
   * 换歌后留着容易让人以为是新歌的评论。下次点开自然就是新歌的。
   */
  onCurrentIdChanged(): void {
    this.commentOpen = false;
    // 上一首的译文查找可能还在飞：序号 +1 让它回来时整轮作废，并把按钮恢复成普通态。
    this.translationLookupSeq++;
    this.translationLoading = false;
    this.hasLyricTranslation = false;
  }

  /**
   * 取当前这首歌的「平台身份」（评论要它，评论只存在于音乐平台上）
   *
   * 三种来源都由 `PlaySession.platformIdentityOf` 统一解析：在线歌用它自己的 musicInfo；
   * 本地歌 / 云端歌用它匹配到的那一首 —— 与取歌词同一条匹配结果，必要时**按需补一次匹配**
   * （本地歌带 .lrc 时取词不会去匹配，但评论仍然需要平台身份）。
   */
  private async resolveCommentTarget(): Promise<string> {
    const item: SongItem | null = PlaySession.getInstance().current;
    if (item === null) {
      return '';
    }
    const info: LxMusicInfo | null = await PlaySession.getInstance().platformIdentityOf(item);
    return info !== null ? JSON.stringify(info) : '';
  }

  /** 下载当前这首歌（设置里的文件名格式 / 保存位置都生效） */
  private downloadCurrent(): void {
    const session = PlaySession.getInstance();
    const item: SongItem | null = session.current;
    if (item === null) {
      this.toast('还没有正在播放的歌');
      return;
    }
    // 本地歌已经在本机了、云端歌由播放缓存的边听边下负责，没什么可下的
    if (isLocalSong(item)) {
      this.toast(`「${item.name}」已经在本机了`);
      return;
    }
    if (isWebDavSong(item)) {
      this.toast(`「${item.name}」是云端音乐，播放时会自动缓存`);
      return;
    }
    const manager = DownloadManager.getInstance();
    const state: DownloadItem | null = manager.stateOf(downloadKeyOf(item));
    if (state !== null && state.status === 'done') {
      this.toast(`「${item.name}」已经下载过了`);
      return;
    }
    if (state !== null && (state.status === 'waiting' || state.status === 'downloading')) {
      this.toast(`「${item.name}」正在下载中`);
      return;
    }
    if (manager.enqueue(item) !== null) {
      this.toast(`已加入下载：${item.name}`);
    } else {
      this.toast('这首歌没法下载（缺少歌曲信息）');
    }
  }

  /** 「更多」面板里的「播放」：这首歌从头再放一遍 */
  private replayCurrent(): void {
    const index: number = PlaySession.getInstance().currentIndex;
    if (index >= 0) {
      void PlaySession.getInstance().playAt(index);
    }
  }

  /** 「更多」面板里的加入播放列表；asNext = 插到当前播放的下一首 */
  private addCurrentToQueue(asNext: boolean): void {
    const session = PlaySession.getInstance();
    const item: SongItem | null = session.current;
    if (item === null) {
      return;
    }
    const hasCurrent: boolean = session.currentIndex >= 0;
    session.addToQueue(item, asNext);
    this.toast(asNext
      ? (hasCurrent ? `已设为下一首播放：${item.name}` : `播放列表是空的，已加入：${item.name}`)
      : `已加入播放列表：${item.name}`);
  }

  // ------------------------------------------------------------ 添加到歌单

  /**
   * 打开「添加到歌单」面板
   *
   * 候选歌单在**打开这一刻**重新读一次：用户可能刚在别处新建了一个歌单，
   * 拿旧列表会出现在面板里找不到刚建的歌单。与 views/SongListPane.ets 同一做法。
   */
  private openPlaylistPicker(): void {
    this.playlistCandidates = SyncManager.getInstance().getLibrary().playlistSummaries();
    this.playlistOpen = true;
  }

  private addCurrentToPlaylist(playlist: PlaylistSummary): void {
    const item: SongItem | null = PlaySession.getInstance().current;
    if (item === null) {
      this.playlistOpen = false;
      return;
    }
    const result: AddMusicResult = SyncManager.getInstance().getLibrary()
      .addMusicToPlaylist(playlist.id, [item]);
    this.playlistOpen = false;
    // 这里永远只有一首：说「里已经有这首歌了」比「加 0 首」自然
    this.toast(result.added > 0
      ? `已添加到「${playlist.name}」`
      : `「${playlist.name}」里已经有这首歌了`);
  }

  private createPlaylistAndAddCurrent(name: string): void {
    const item: SongItem | null = PlaySession.getInstance().current;
    if (name.length === 0 || item === null) {
      this.playlistOpen = false;
      return;
    }
    const library = SyncManager.getInstance().getLibrary();
    const id: string = library.createPlaylist(name);
    const result: AddMusicResult = library.addMusicToPlaylist(id, [item]);
    this.playlistOpen = false;
    this.toast(result.added > 0
      ? `已新建歌单「${name}」并添加`
      : `已新建歌单「${name}」，但这首歌没能加进去`);
  }

  /** 投播按钮的外观（系统只负责交互与设备面板，图标自己画） */
  @Builder
  castPickerBuilder() {
    IconGlyph({ symbol: I_CAST, iconSize: 23, color: '#8CFFFFFF' })
  }

  // ------------------------------------------------------------ 右下角「更多」面板

  /** 面板里的一项（标签是常量、动作由外部给，用 @Builder 不会踩「按值传递不刷新」的坑） */
  @Builder
  moreItem(label: string, onTap: () => void) {
    Text(label)
      .fontSize(16)
      .fontColor('#F2FFFFFF')
      .textAlign(TextAlign.Center)
      .width('100%')
      .height(54)
      .onClick(() => {
        this.moreOpen = false;
        onTap();
      })
  }

  /**
   * 底部菜单面板
   *
   * 内容与歌单 / 在线列表行尾那个「更多」菜单一致：播放 / 添加到播放列表 /
   * 添加到下一个播放，外加一条「取消」。收藏不在这里 —— 歌曲名右边就是爱心，
   * 列表行上也是爱心，收藏不再藏在「更多」里面。
   *
   * 播放器自己就是系统的半模态，再往它上面叠一个 bindSheet 容易和系统弹窗打架，
   * 所以这里自绘一层：遮罩 + 深色圆角面板 + 上滑动效，观感与系统底部弹窗一致。
   */
  @Builder
  morePanel() {
    Column() {
      Text(this.name)
        .fontSize(13)
        .fontColor('#8CFFFFFF')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 16, bottom: 10 })

      this.moreItem('播放', () => {
        this.replayCurrent();
      })
      this.moreItem('添加到播放列表', () => {
        this.addCurrentToQueue(false);
      })
      this.moreItem('添加到下一个播放', () => {
        this.addCurrentToQueue(true);
      })
      // 与其它页的行菜单对齐：歌单详情 / 在线榜单 / 播放历史 / 本地音乐都有「添加到歌单」，
      // 只有播放页的「更多」漏了这一项（群反馈 2026-11-23，用户附菜单截图）
      this.moreItem('添加到歌单', () => {
        this.openPlaylistPicker();
      })
      // 洛雪的评论入口就在播放页的「更多」底部菜单里（Vertical/Player 的 MoreBtn），
      // 底部那排图标上的评论钮是同一条路的快捷入口
      this.moreItem('查看评论', () => {
        this.commentOpen = true;
      })

      // 本地歌 / 云端歌才有：自动匹配没把握（或没匹配上）时，让用户自己搜一次、选正确的那条
      if (this.isCurrentLocal() || this.isCurrentWebDav()) {
        this.moreItem('匹配歌词', () => {
          this.moreOpen = false;
          this.matchOpen = true;
        })
      }

      Divider()
        .strokeWidth(0.5)
        .color('#26FFFFFF')
        .margin({ top: 8 })

      Text('取消')
        .fontSize(16)
        .fontColor('#8CFFFFFF')
        .textAlign(TextAlign.Center)
        .width('100%')
        .height(54)
        .onClick(() => {
          this.moreOpen = false;
        })
    }
    .width('100%')
    .padding({ bottom: this.bottomInset + 4 })
    .borderRadius({ topLeft: 20, topRight: 20 })
    .backgroundColor('#232326')
    .transition(TransitionEffect.translate({ y: 320 }).animation({ duration: 240, curve: Curve.Friction }))
  }

  @Builder
  moreOverlay() {
    Column() {
      // 点面板以外的区域收起
      Column()
        .width('100%')
        .layoutWeight(1)
        .onClick(() => {
          this.moreOpen = false;
        })
      this.morePanel()
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#8A000000')
  }

  // ------------------------------------------------------------ 音质

  /**
   * 界面上该显示的那一档：**实际生效的优先**
   *
   * 实际档位还没解析出来（空串，刚切歌 / 正在取地址）时退回 `quality`（这一轮的目标档），
   * 免得音质钮一瞬间变成空白。实际档位偏低时也不再谎报成用户设置的那一档。
   */
  private displayedQuality(): string {
    return displayQuality(this.actualQuality, this.quality);
  }

  /**
   * 目标档位没生效时的那句说明（如「源不支持 母带」），不用说明时是空串
   *
   * 只挂在音质面板里：降档本身不弹 toast（不骚扰），用户主动点开面板时才解释一句。
   */
  private fallbackNote(): string {
    return qualityFallbackNote(this.displayedQuality(), targetQuality());
  }

  /**
   * 这首歌现在能切到哪几档（空数组 = 没得切，见 Quality.switchableQualitys）
   *
   * 读「正在播的那一首」而不是界面上的字段：音质档列表来自歌曲条目里的 musicInfo。
   * current 传实际生效的那一档：本地 / 云端文件据此直接返回空数组。
   */
  private qualityOptions(): string[] {
    const item: SongItem | null = PlaySession.getInstance().current;
    if (item === null) {
      return [];
    }
    return switchableQualitys(item.musicInfoJson, item.source, this.displayedQuality());
  }

  /** 面板顶上那行「当前：xxx（源不支持 母带）」 */
  private currentQualityText(): string {
    const label: string = qualityLabel(this.displayedQuality());
    const note: string = this.fallbackNote();
    return note.length > 0 ? `当前：${label}（${note}）` : `当前：${label}`;
  }

  /**
   * 开了拓展音质、但这首歌 / 当前音源没有任何拓展档时的一句说明（空串 = 不用显示）
   *
   * 用户反馈「设置里开了母带，播放网易云还是只有 FLAC」（2026-10-21）：拓展音质开关
   * 只是放宽协商的候选上限，最终能不能列出来还取决于两件事 ——
   *   1. 这首歌的数据里有这一档：网易把母带 / 沉浸声 / 杜比（jymaster / sky / dolby）
   *      报成**账号权益档**，匿名请求最高只到 hires；要在「设置 - 登录音乐」登录
   *      会员账号后才会返回（见 core/music/MusicAccount.ets）；
   *   2. 当前音源声明支持这一档：多数第三方音源只声明到 flac / flac24bit。
   * 不说明的话用户只会看到「开关开了却没效果」，所以这里如实说一句。
   */
  private extendHint(): string {
    if (!PlaySettings.getInstance().isExtendQuality()) {
      return '';
    }
    if (isFileQuality(this.displayedQuality()) || PlaySession.getInstance().current === null) {
      return '';
    }
    for (const quality of this.qualityOptions()) {
      if (isExtendedQuality(quality)) {
        return '';
      }
    }
    const item: SongItem | null = PlaySession.getInstance().current;
    if (item !== null && item.source === 'wy') {
      return '已开启拓展音质，但这首歌没有更高档：网易的母带 / 全景声 / 沉浸声是会员账号权益档，'
        + '未登录不会上报（去「设置 - 登录音乐」登录网易云），且当前音源要声明支持该档。';
    }
    return '已开启拓展音质，但这首歌 / 当前音源没有更高档可选（音源要声明支持 Hi-Res、母带等档）。';
  }

  /**
   * 没得切时的那句说明
   *
   * 三种情况各说各的：本地文件、云端文件（音质由文件本身决定），
   * 以及在线歌但只有一档 / 连音质列表都没给。
   */
  private noChoiceHint(): string {
    if (PlaySession.getInstance().current === null) {
      return '还没有正在播放的歌。';
    }
    if (isFileQuality(this.displayedQuality())) {
      // isFileQuality 为真时只可能是「本地」或「云端」两个标记之一，所以拿其中一个当判断
      return this.displayedQuality() === LOCAL_QUALITY_MARK
        ? '这是本机上的音频文件，音质由文件本身决定，没法切换。'
        : '这是云端服务器上的音频文件，音质由文件本身决定，没法切换。';
    }
    const options: string[] = this.qualityOptions();
    if (options.length === 1) {
      return `这首歌只有 ${qualityLabel(options[0])} 一档可选。`;
    }
    return '这首歌没有可切换的音质档（音源可能没给出这首歌的音质列表）。';
  }

  /** 面板里点某一档：收起面板，交给播放会话换档重放 */
  private pickQuality(quality: string): void {
    this.qualityOpen = false;
    void PlaySession.getInstance().switchQuality(quality);
  }

  /**
   * 音质钮（进度条下面那一行中间那颗胶囊）
   *
   * 原来它只是一段文字（当前音质），现在是个钮：点开音质面板换档。
   * 可切的档超过一档才挂右边那枚小箭头 —— 本地 / 云端文件没有档可切，
   * 标着箭头却点不出东西更让人困惑；点它仍然会开面板，那里给一句说明。
   */
  @Builder
  qualityButton() {
    Row({ space: 3 }) {
      Text(qualityLabel(this.displayedQuality()))
        .fontSize(11.5)
        .fontColor('#CCFFFFFF')
      if (this.qualityOptions().length > 1) {
        IconGlyph({ symbol: I_CHEVRON_DOWN, iconSize: 12, color: '#CCFFFFFF' })
      }
    }
    .padding({ left: 12, right: 12, top: 5, bottom: 5 })
    .borderRadius(10)
    .backgroundColor('#26FFFFFF')
    .onClick(() => {
      this.qualityOpen = true;
    })
    .accessibilityText(`音质：${qualityLabel(this.displayedQuality())}，点按切换`)
    .accessibilityLevel('yes')
  }

  /** 音质面板里的一项：正在用的那一档标主题红并带一枚勾（尺寸与「更多」那几项一致） */
  @Builder
  qualityItem(quality: string) {
    Row({ space: 6 }) {
      Text(qualityLabel(quality))
        .fontSize(16)
        .fontColor(this.displayedQuality() === quality ? C_RED : '#F2FFFFFF')
      if (this.displayedQuality() === quality) {
        IconGlyph({ symbol: I_CHECK_CIRCLE, iconSize: 15, color: C_RED })
          .accessibilityLevel('no')
      }
    }
    .width('100%')
    .height(54)
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      this.pickQuality(quality);
    })
    .accessibilityText(this.displayedQuality() === quality
      ? `${qualityLabel(quality)}，当前音质`
      : `切换到 ${qualityLabel(quality)}`)
    .accessibilityLevel('yes')
  }

  /**
   * 音质面板
   *
   * 与「更多」同一套自绘底部面板（遮罩 + 深色圆角 + 上滑动效）：播放器本身就是系统的
   * 半模态，不再往它上面叠系统弹层（原因见 morePanel 的说明）。
   *
   * 档位只有一档或没有（本地 / 云端文件）时不给列表，只给一句说明 —— 列一排点不动的档
   * 不如直接说清楚为什么不能切。
   */
  @Builder
  qualityPanel() {
    Column() {
      Text('播放音质')
        .fontSize(13)
        .fontColor('#8CFFFFFF')
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 16, bottom: 4 })
      Text(this.currentQualityText())
        .fontSize(12)
        .fontColor('#66FFFFFF')
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ bottom: 10 })

      if (this.qualityOptions().length > 1) {
        ForEach(this.qualityOptions(), (quality: string) => {
          this.qualityItem(quality)
        }, (quality: string) => quality)

        Text('换档会用新音质把这个位置重新解析一次（中间会重新缓冲一小会儿）；'
          + '选中的这一档同时成为以后播放的音质（设置 - 播放设置）。')
          .fontSize(11.5)
          .fontColor('#59FFFFFF')
          .width('100%')
          .textAlign(TextAlign.Center)
          .lineHeight(16)
          .padding({ left: 24, right: 24, top: 4, bottom: 10 })
      } else {
        Text(this.noChoiceHint())
          .fontSize(13)
          .fontColor('#8CFFFFFF')
          .width('100%')
          .textAlign(TextAlign.Center)
          .lineHeight(19)
          .padding({ left: 24, right: 24, top: 2, bottom: 16 })
      }

      // 拓展音质开着却一档都没列出来时，说清楚为什么（见 extendHint）
      if (this.extendHint().length > 0) {
        Text(this.extendHint())
          .fontSize(11.5)
          .fontColor('#66FFFFFF')
          .width('100%')
          .textAlign(TextAlign.Center)
          .lineHeight(16)
          .padding({ left: 24, right: 24, top: 6, bottom: 8 })
      }

      Divider()
        .strokeWidth(0.5)
        .color('#26FFFFFF')
        .margin({ top: 8 })

      Text('取消')
        .fontSize(16)
        .fontColor('#8CFFFFFF')
        .textAlign(TextAlign.Center)
        .width('100%')
        .height(54)
        .onClick(() => {
          this.qualityOpen = false;
        })
    }
    .width('100%')
    .padding({ bottom: this.bottomInset + 4 })
    .borderRadius({ topLeft: 20, topRight: 20 })
    .backgroundColor('#232326')
    .transition(TransitionEffect.translate({ y: 320 }).animation({ duration: 240, curve: Curve.Friction }))
  }

  /** 音质面板那一层：点面板以外收起（与 moreOverlay 同一套） */
  @Builder
  qualityOverlay() {
    Column() {
      Column()
        .width('100%')
        .layoutWeight(1)
        .onClick(() => {
          this.qualityOpen = false;
        })
      this.qualityPanel()
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#8A000000')
  }

  /**
   * 「匹配歌词」面板
   *
   * 同样自绘、不用 bindSheet：播放器本身就是系统的半模态（见本文件开头那段说明），
   * 再叠一个系统弹层容易和它打架。
   */
  @Builder
  matchOverlay() {
    Column() {
      Column()
        .width('100%')
        .layoutWeight(1)
        .onClick(() => {
          this.matchOpen = false;
        })
      Column() {
        LyricMatchSheet({
          songName: this.name,
          singer: this.singer,
          durationMs: this.currentLocalDurationMs(),
          bottomInset: this.bottomInset,
          onPick: (info: LxMusicInfo, source: string) => {
            this.applyLyricMatch(info, source);
          },
        })
      }
      .width('100%')
      .height('62%')
      .borderRadius({ topLeft: 20, topRight: 20 })
      // 面板内容用的是浅色主题的配色（与「添加到歌单」那个系统半模态一致）
      .backgroundColor(C_BG)
      .clip(true)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#8A000000')
  }

  /**
   * 「添加到歌单」面板
   *
   * 复用 views/AddToPlaylistSheet.ets（歌单详情 / 在线榜单 / 播放历史共用那一个），
   * 外面照「匹配歌词」的做法自绘一层遮罩 + 圆角底 —— 播放器本身是系统半模态，
   * 再叠系统 bindSheet 会和它打架（见本文件开头那段说明）。
   */
  @Builder
  playlistOverlay() {
    Column() {
      Column()
        .width('100%')
        .layoutWeight(1)
        .onClick(() => {
          this.playlistOpen = false;
        })
      Column() {
        AddToPlaylistSheet({
          songName: this.name,
          candidates: this.playlistCandidates,
          bottomInset: this.bottomInset,
          onPick: (playlist: PlaylistSummary) => {
            this.addCurrentToPlaylist(playlist);
          },
          onCreate: (name: string) => {
            this.createPlaylistAndAddCurrent(name);
          },
        })
      }
      .width('100%')
      .height('62%')
      .borderRadius({ topLeft: 20, topRight: 20 })
      .backgroundColor(C_BG)
      .clip(true)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#8A000000')
  }

  /**
   * 评论页
   *
   * 洛雪是 push 一个独立 screen（`navigation.pushCommentScreen`），这里和「更多」「匹配歌词」
   * 一样自绘一层铺满播放器的覆盖物 —— 播放器本身是系统半模态，不再往上叠系统弹层。
   * 页面内容与数据都在 views/CommentSheet.ets。
   */
  @Builder
  commentOverlay() {
    CommentSheet({
      songName: this.name,
      // 播放器是铺到状态栏底下的全屏模态（见本文件末尾的 expandSafeArea），
      // 评论页这一层也铺满，顶栏得自己让出状态栏那一段
      topInset: this.topInset,
      bottomInset: this.bottomInset,
      needsMatch: this.isCurrentLocal() || this.isCurrentWebDav(),
      onResolveTarget: () => this.resolveCommentTarget(),
      onClose: () => {
        this.commentOpen = false;
      },
    })
      .width('100%')
      .height('100%')
  }

  /** 播放模式按钮的图标：列表循环 / 顺序播放 / 单曲循环 / 随机播放 */
  private playModeIcon(): Resource {
    if (this.playMode === 'order') {
      return I_ORDER_PLAY;
    }
    if (this.playMode === 'single') {
      return I_REPEAT_ONE;
    }
    if (this.playMode === 'shuffle') {
      return I_SHUFFLE;
    }
    return I_REPEAT;
  }

  /** 切播放模式：图标只画得下四种模式的一种，顺带用提示条报一下切到了哪个 */
  private switchPlayMode(): void {
    const session = PlaySession.getInstance();
    session.cyclePlayMode();
    this.toast(`已切换为「${session.playModeLabel()}」`);
  }

  private playing(): boolean {
    return this.status === 'playing';
  }

  /** 播放模式的中文名（读屏要读出来；文案与 PlaySession.playModeLabel 一致） */
  private playModeLabel(): string {
    if (this.playMode === 'order') {
      return '顺序播放';
    }
    if (this.playMode === 'single') {
      return '单曲循环';
    }
    if (this.playMode === 'shuffle') {
      return '随机播放';
    }
    return '列表循环';
  }

  private loading(): boolean {
    return this.status === 'loading';
  }

  /**
   * 进度来自 AVPlayer 的 timeUpdate（每秒一次），这里只负责把当前行算出来并滚动过去。
   * 只有行号真的变了才滚，不然每秒都会触发一次滚动动画。
   */
  onProgressChanged(): void {
    const index: number = activeLyricIndex(this.lyricLines, this.progress);
    if (index === this.activeLine) {
      return;
    }
    this.activeLine = index;
    this.scrollToLine(index);
  }

  /**
   * 歌词整批换掉：换歌、手动匹配、以及「译」补到译文都会走这里
   *
   * 不能一律回到第一行：补译文时歌曲还在放，进度没变，列表一重建就跳回开头
   * 会让用户丢掉正在看的位置。这里按当前进度重新算当前行，再滚过去；
   * 换歌时进度已经被重置成 0，自然还是第一行。
   */
  onLyricChanged(): void {
    this.lyricRenderVersion++;
    this.hasLyricTranslation = hasTranslatedLines(this.lyricLines);
    // 「译」开着时切歌自动沿用：新歌没有译文就自动找一次，不必每首重新点
    this.maybeAutoTranslate();
    const index: number = activeLyricIndex(this.lyricLines, this.progress);
    this.activeLine = index;
    this.scrollToLine(index >= 0 ? index : 0);
    // 列表刚重建时第一次 scrollToIndex 可能被丢掉，下一帧再补一次（与 aboutToAppear 同一套）
    setTimeout(() => {
      this.alignLyricScroll();
    }, 80);
  }

  /**
   * 「显示歌词译文」变了：强制重建歌词行，并把当前那句重新对到中间
   *
   * 设置页与播放页的「译」按钮改的是同一个 AppStorage key，所以播放页开着时
   * 两边都能立刻看到变化。重建后行高会变，重新居中才不会让当前句跑出视口。
   */
  onTranslationVisibilityChanged(): void {
    this.lyricRenderVersion++;
    this.alignLyricScrollSoon();
    // 用户把开关拨开时，当前这首若还没有译文也立刻去找，而不是等下一次点按钮
    if (this.showLyricTranslation) {
      this.maybeAutoTranslate();
    }
  }

  private scrollToLine(index: number): void {
    if (index < 0 || index >= this.lyricLines.length) {
      return;
    }
    try {
      // 列表第一个 ListItem 是顶部占位行，所以真实歌词行要 +1
      this.lyricScroller.scrollToIndex(index + 1, true, ScrollAlign.CENTER);
    } catch (e) {
      // 列表还没挂载（歌词刚回来那一瞬间）时忽略
    }
  }

  /**
   * 把歌词列表对到「当前唱到的那一句」
   *
   * 进播放器、从封面页滑到歌词页时都要对一次。
   *
   * 为什么不能只靠 {@link onProgressChanged}：它只在**行号变化**时才滚，而列表刚挂载
   * 那一瞬间 `scrollToIndex` 还落不下去（那一滚被丢掉之后行号已经记下了，不会再补）——
   * 于是歌词页会一直停在开头那几句，当前那句在视口外，看着就像"歌词不跟着走"。
   * 这里在「页面真正可见」的时刻无条件再对一次，把这个洞补上。
   */
  private alignLyricScroll(): void {
    const index: number = activeLyricIndex(this.lyricLines, this.progress);
    if (index < 0) {
      // 没有时间轴（time 全是 -1）：对到第一句，与 onLyricChanged 一致
      this.scrollToLine(0);
      return;
    }
    this.activeLine = index;
    this.scrollToLine(index);
  }

  /**
   * 晚一帧再对一次歌词位置
   *
   * 列表刚挂载时高度还没量出来，`scrollToIndex` 会被丢掉，所以打开播放器时不能只对一次：
   * 下一帧再补一次（宽屏下歌词栏一开始就摆出来，靠的就是这一次）。
   */
  private alignLyricScrollSoon(): void {
    setTimeout(() => {
      this.alignLyricScroll();
    }, 80);
  }

  @Builder
  pageIndicator() {
    Row({ space: 5 }) {
      Column()
        .width(this.pageIndex === 0 ? 20 : 6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(this.pageIndex === 0 ? '#FFFFFF' : '#59FFFFFF')
      Column()
        .width(this.pageIndex === 1 ? 20 : 6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(this.pageIndex === 1 ? '#FFFFFF' : '#59FFFFFF')
    }
    .animation({ duration: 200, curve: Curve.EaseInOut })
    .onClick(() => {
      const next: number = this.pageIndex === 0 ? 1 : 0;
      this.pageIndex = next;
      this.syncKeepScreenOn();
      if (next === 0) {
        this.controller.showPrevious();
      } else {
        this.controller.showNext();
      }
    })
  }

  /**
   * 音效标识：顶栏右下的「● EQ · 预设名」
   *
   * 为什么要有它：EQ 是**起播前**烘焙进音频的，播放页上看不出这首歌到底过没过音效；
   * 换到别的设备 / 关了开关之后，用户只能凭听感猜。这颗小标给一个确定答案，
   * 也顺带把当前用的哪套预设写在脸上。
   *
   * 只是状态，不接点击：点开它要跳「设置 - 音效设置」，而播放页是盖在导航栈上的
   * 全屏层，从这里压一个子页会钻到它下面去（用户会以为没反应）。
   *
   * 三种状态要分得开：带着音效（绿点）、还没轮到音效的「待起播」、以及真回退了原声的
   * 「未生效」；手动调的推子没按「应用」时，名字后面再点明「未应用」。
   */
  @Builder
  eqBadge() {
    Row({ space: 5 }) {
      // 亮着的绿点 = 这一首带着音效（或用户主动选的平直）；灰点 = 还没轮到 / 回退成原声
      Column()
        .width(5)
        .height(5)
        .borderRadius(2.5)
        .backgroundColor(this.eqInEffect() ? C_ICON_GREEN : '#66FFFFFF')
      Text('EQ')
        .fontSize(9.5)
        .fontWeight(FontWeight.Bold)
        .fontColor('#E6FFFFFF')
        .letterSpacing(0.4)
      Text(this.eqBadgeLabel())
        .fontSize(10.5)
        .fontColor('#CCFFFFFF')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 96 })
    }
    .padding({ left: 8, right: 9, top: 3.5, bottom: 3.5 })
    .borderRadius(11)
    .backgroundColor('#26FFFFFF')
    .accessibilityGroup(true)
    .accessibilityText(this.eqInEffect()
      ? `音效已开启，${this.eqBadgeLabel()}`
      : `音效已开启，当前状态：${this.eqBadgeLabel()}`)
  }

  /**
   * 这一首到底有没有带上音效。
   *
   * 「原声」预设（增益全 0）本来就不做任何处理，它不算「未生效」—— 那是用户选的结果，
   * 标识写「原声」才对。自定义但十段全 0 是同一回事：平直曲线就是用户主动要的，
   * 见 AudioEffectSettings.shouldProcess（开关开着且增益不全为 0 才真的会走 EQ）。
   * 但空间模块开着时，EQ 平直也不等于「没开音效」—— 管线仍要跑一遍空间节点，
   * 这一趟没真正过完就得算未生效。
   */
  private hasSpaceFx(): boolean {
    return this.fx.soundField !== 0 || this.fx.environment !== 0 || this.fx.spaceMode !== 0;
  }

  private eqInEffect(): boolean {
    if (this.eqActive) {
      return true;
    }
    // 空间模块开着：EQ 平直也得真的过一遍管线，否则听到的只是原声
    if (this.hasSpaceFx()) {
      return false;
    }
    if (this.eqPreset === 'off') {
      return true;
    }
    if (this.eqPreset === 'custom' && !AudioEffectSettings.getInstance().shouldProcess()) {
      // 自定义但十段全 0：本来就不该处理，绿点当「用户主动平直」看
      return true;
    }
    // 手动改过推子（dirty）但还没应用时，当前这首带的仍是上一次应用过的音效：
    // 绿点由 eqActive 给出，标识只是把「未应用」写在名字后面（见 eqBadgeLabel）
    return false;
  }

  /** 现在没有歌在响（还没起播 / 已经播完）：这时「没过音效」不是回退，是还没轮到它 */
  private eqStatusIdle(): boolean {
    return this.status === 'idle' || this.status === 'stopped';
  }

  /** 标识上那个名字：预设名；手动拖过滑块就是「自定义」；没生效就说清楚没生效 */
  private eqBadgeLabel(): string {
    // 自定义的十段全 0：本来就不该处理，按「用户主动平直」写「自定义」，别误报未生效
    const flatCustom: boolean = this.eqPreset === 'custom'
      && !AudioEffectSettings.getInstance().shouldProcess();
    if (!this.eqInEffect() && !flatCustom) {
      // 还没起播（idle / 播完 stopped）时还没轮到音效，写「待起播」；
      // 真正在放 / 暂停（playing / paused / loading）却没有音效，才是回退，写「未生效」
      return this.eqStatusIdle() ? '待起播' : '未生效';
    }
    // EQ 停在原声、但空间效果开着：写「原声」会让人以为什么都没开
    if (this.eqPreset === 'off' && this.hasSpaceFx()) {
      return '空间';
    }
    if (this.eqPreset === 'custom' && this.eqDirty) {
      // 当前这首响的是上一次应用过的旧音效，新拖的值要按「应用」才生效
      return '自定义·未应用';
    }
    if (this.eqPreset === 'custom') {
      return '自定义';
    }
    const preset: EqPreset | undefined = EQ_PRESETS.find((p: EqPreset) => p.key === this.eqPreset);
    return preset === undefined ? '原声' : preset.label;
  }

  /** 当前唱到的那句歌词；还没有时间轴（activeLine = -1）就退到第一句 */
  private currentLyric(): LyricLine | null {
    if (this.lyricLines.length === 0) {
      return null;
    }
    const index: number = this.activeLine;
    if (index >= 0 && index < this.lyricLines.length) {
      return this.lyricLines[index];
    }
    return this.lyricLines[0];
  }

  private miniLyricText(): string {
    const line: LyricLine | null = this.currentLyric();
    return line === null ? '' : line.text;
  }

  private miniLyricTranslation(): string {
    if (!this.showLyricTranslation) {
      return '';
    }
    const line: LyricLine | null = this.currentLyric();
    return line === null ? '' : line.translation;
  }

  /**
   * 封面页的小歌词（设置 - 播放设置 - 播放页显示小歌词）
   *
   * 就是当前那一句 + 翻译，跟着播放进度走；没歌词时整块不占位。
   */
  @Builder
  miniLyricBlock() {
    if (this.showMiniLyric && this.currentLyric() !== null) {
      Column({ space: 3 }) {
        Text(this.miniLyricText())
          .fontSize(this.lyricFontSize)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F2FFFFFF')
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(this.lyricCentered ? TextAlign.Center : TextAlign.Start)
          .width('100%')
        if (this.miniLyricTranslation().length > 0) {
          Text(this.miniLyricTranslation())
            .fontSize(Math.max(11, this.lyricFontSize * 0.72))
            .fontColor('#99FFFFFF')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(this.lyricCentered ? TextAlign.Center : TextAlign.Start)
            .width('100%')
        }
      }
      .width('100%')
      .padding({ left: 4, right: 4 })
    }
  }

  /**
   * 封面块：封面 + 歌名/歌手/爱心（窄屏的封面页与宽屏左栏共用这一块）
   *
   * 抽出来是因为宽屏下它要跟控件一起落在左栏里，而封面页（Swiper 的第一页）里它
   * 是靠上下两个 Blank 撑在正中的 —— 两块内容必须一模一样，不能各写一份。
   */
  @Builder
  coverBlock() {
    Column({ space: this.coverBlockSpace() }) {
      Stack() {
        /**
         * 光晕：封面背后一团主色柔光
         *
         * 画在封面**之前**（也就是它下面），比封面大一圈（见 PlayerStage 的 HALO_SCALE），
         * 所以在封面四周露出薄薄一圈。播放时它的 opacity 在 0.15~0.3 之间来回（呼吸），
         * 暂停时锁在 0.15 —— 光晕不再明暗，但也没有整块消失（那是静态的，不耗电）。
         */
        PlayerHalo({
          tint: this.stageTint,
          coverSize: this.coverBoxSize(),
          glow: this.haloGlow,
          active: this.motionRunning,
        })
        /**
         * 扩散波纹（沉浸档）：2~3 圈从封面边缘往外扩、渐隐
         *
         * 同样画在封面**之前**（下面）：起始缩放 0.94 让它整圈藏在不透明的封面背后，
         * 扩出去才从边缘渗出来（见 PlayerStage 的 PlayerRipple）。
         * `generation` 进 ForEach 的 key，切歌 +1 让三圈重建，不会接着上一首的进度跑。
         */
        PlayerRipple({
          active: this.immersiveRunning,
          tint: this.stageTint,
          coverSize: this.coverBoxSize(),
          generation: this.motionGeneration,
        })
        /**
         * 封面本体（沉浸档叠加 3D 倾斜与漂浮）
         *
         * 倾斜只包住**封面本身**：光晕与光带是「光」，不该跟着纸片一起转
         * （转也看不出来，但光带会被带出一道斜边）。
         *
         * 为什么是两层 Stack 各挂一条 rotate：同一个节点上写第二次 `rotate` 会把第一次
         * 覆盖掉，所以绕 X 轴与绕 Y 轴必须嵌套着写。
         *
         * 这里与既有弹簧缩放是**叠加**关系：外面那条
         * `coverSpringScale × 呼吸` 一个字没改，倾斜只是它下面新的一层变换。
         * 停在非沉浸档时两个相位都是 0，角度恒为 0 —— 与加倾斜之前完全一样。
         */
        Stack() {
          Stack() {
            CoverArt({
              url: this.cover,
              name: this.name,
              art: this.art,
              // 没有歌 / 没有封面 / 封面失效：兜底给聆听的应用图标（见 ui/Widgets.ets 的 CoverArt）
              appIcon: true,
              boxSize: this.coverBoxSize(),
              // 圆角来自外观设置（默认 12）
              radius: this.coverRadius,
              // 还在解析/缓冲时封面可能没到：先给深色底，别闪一张默认封面
              pending: this.status === 'loading',
            })
          }
          .width('100%')
          .height('100%')
          // 绕 Y 轴：横向的摆动（振幅比 X 轴小，见 TILT_Y_MAX）
          .rotate({ x: 0, y: 1, z: 0, angle: this.tiltYAngle(), centerX: '50%', centerY: '50%' })
        }
        .width('100%')
        .height('100%')
        // 上下漂浮（vp）：与绕 Y 轴同相位，看起来是「一边侧倾一边浮」
        .translate({ y: this.floatOffset() })
        // 绕 X 轴：前后的点头式倾斜
        .rotate({ x: 1, y: 0, z: 0, angle: this.tiltXAngle(), centerX: '50%', centerY: '50%' })
        /**
         * 沿封面边缘缓慢流动的光带
         *
         * 只在「动效开着且正在跑」时挂：不挂 = HDS 着色器整个不存在，也就没有循环在跑。
         * 它内部不吃触摸（见 ui/Hds.ets 的 HdsEdgeFlowLight），不影响封面上任何交互。
         */
        PlayerLightBand({ active: this.motionRunning, radius: this.coverRadius })
      }
      .width(this.coverBoxSize())
      .height(this.coverBoxSize())
      .borderRadius(this.coverRadius)
      .shadow({ radius: 40, color: '#66000000', offsetX: 0, offsetY: 18 })
      /**
       * 缩放 = 弹簧（播放 1.05 / 暂停 0.95，见 startCoverSpring） × 呼吸（1.0~1.03）
       *
       * 两个动画叠在同一个 transform 上，互不干扰：弹簧负责「按下去弹一下」，
       * 呼吸负责「放着的时候轻轻起伏」。动效没在跑时乘 1 —— 也就是只剩弹簧，
       * 与加这个功能之前完全一致。
       */
      .scale({
        x: this.coverSpringScale * (this.motionRunning ? this.breathScale : 1),
        y: this.coverSpringScale * (this.motionRunning ? this.breathScale : 1),
        centerX: '50%',
        centerY: '50%',
      })

      // 节拍律动频谱：封面主色染色的音柱，跟着播放起伏。
      // active = 播放动效在跑 && 音效开着 && 用户没在设置里关频谱。
      // motionRunning 已收口「前台+可见+播放中+没关动效」；关音效没 PCM、关开关是用户主动。
      PlayerSpectrum({
        tint: this.stageTint,
        active: this.motionRunning && this.eqEnabled && this.spectrumEnabled,
        levels: this.spectrumLevels,
        style: this.spectrumStyle,
        palette: this.spectrumPalette,
      })

      Row({ space: 12 }) {
        Column({ space: 6 }) {
          // 第一行：歌名 (别名)；放不下时跑马灯**一直循环**（见 ui/MarqueeText.ets）
          MarqueeText({
            text: this.displayTitle(),
            fontSize: 22,
            weight: FontWeight.Bold,
            color: Color.White,
            // 开关关掉时不滚，回到原来的省略号截断
            scroll: this.showPlayerMeta,
            repeat: true,
          })
          /**
           * 第二行：只有歌手名（点了进这位歌手的聚合页）
           *
           * 2026-12-05 第二次改：**不再显示专辑**，也去掉了「歌手：」这个标签 ——
           * 只留名字本身，与列表行第二行同一个组件、同一个热区规则。
           * 挂着几位歌手时不由这里挑，交给壳层先开「选择歌手」（见 ui/ArtistNav.ets）。
           * 本地歌 / 云端歌没有平台来源，认不出人，那一行保持不可点（灰字）。
           * onDark：播放页是整块深色底，主题那几个正文色 token 在这儿看不清。
           */
          SingerLink({
            singer: this.singer,
            source: this.currentSource,
            fontSize: 13.5,
            onDark: true,
            chevronSize: 12,
          })
          /**
           * 第三行：关联出处（「TV动画《最后可以再拜托您一件事吗》片头曲」这类）
           *
           * 单独一行 —— 出处常常很长。**放不下时和第一行一样跑马灯循环**
           * （`TextOverflow.MARQUEE`），不再用省略号截断；读屏仍念完整的一句。
           * 拿不到出处（本地歌没标签、旧数据缺字段）时整行不画，页面自然回到两行；
           * 设置里关掉「播放页显示别名与出处」时也不画。
           */
          if (this.showPlayerMeta && this.credit.length > 0) {
            MarqueeText({
              text: this.credit,
              fontSize: 12.5,
              color: '#A6FFFFFF',
              // 出处只滚一遍：滚完停住，能看全整句就够了，不循环
              scroll: true,
              repeat: false,
              a11yText: `关联出处：${this.credit}`,
            })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        // 收藏：与歌曲行上是同一个组件（深色底上的颜色由这里给），点一下收藏/
        // 再点一下取消收藏，状态来自收藏名单，换歌、在别处改收藏都跟着变
        FavoriteHeart({
          songId: this.currentId,
          iconSize: 25,
          colorOn: '#FF5A5A',
          colorOff: '#CCFFFFFF',
          onToggle: () => {
            this.toggleLiked();
          },
        })
      }
      .width('100%')
      .padding({ left: 4, right: 4 })

      // 小歌词：跟着进度走的当前一句（可在「设置 - 播放设置」里关掉）。
      // 宽屏不显示 —— 右边整栏就是歌词，再在封面下面重复一句是多余的。
      if (!this.wide()) {
        this.miniLyricBlock()
      }
    }
    .width('100%')
    .padding({ left: 30, right: 30 })
  }

  @Builder
  coverPage() {
    Column({ space: 26 }) {
      Blank()
      this.coverBlock()
      Blank()
    }
    .width('100%')
    .height('100%')
    // 把这一页量到的高度报给封面：够高才放得下 252 的封面，窗口矮时封面要跟着缩，
    // 不然会溢出到下面的控件上（见 coverBoxSize）
    .onSizeChange((oldValue: SizeOptions, newValue: SizeOptions) => {
      this.rememberCoverArea(newValue);
    })
    // 兜底：万一还是比这页高，就裁掉而不是压到控件上
    .clip(true)
  }

  /**
   * 宽屏左栏：封面 + 歌名在上，进度条与全部控件在下
   *
   * 与华为音乐的平板播放页同一个版式：左边这一栏自己就是一台完整的播放器，
   * 右边那一栏专门放歌词，两边同时看得见，不需要再左右翻页。
   * 封面那一块装在 `layoutWeight(1)` 的区域里居中，并且**这一块的高度也报给封面**：
   * 窗口矮（横屏 / 折叠屏展开）时封面按量到的高度缩小，控件不会被顶出屏幕，也不会被封面压住
   * （见 coverBoxSize）；真缩不下的极端尺寸再靠 clip 裁掉，总之不越界。
   */
  @Builder
  wideLeftPane() {
    Column() {
      // 封面区占满控件以上的全部高度，封面靠上下两个 Blank 居中（与封面页同一套）
      Column({ space: 26 }) {
        Blank()
        this.coverBlock()
        Blank()
      }
      .width('100%')
      .layoutWeight(1)
      .onSizeChange((oldValue: SizeOptions, newValue: SizeOptions) => {
        this.rememberCoverArea(newValue);
      })
      // 兜底：封面区比封面块还矮时裁掉，别压到下面的控件上
      .clip(true)

      this.controlBar()
    }
    .width('100%')
    .height('100%')
  }

  /** 一行歌词：点一下跳到那一句（字号/对齐来自设置 - 播放设置） */
  @Builder
  lyricLine(line: LyricLine, index: number) {
    Column({ space: 3 }) {
      Text(line.text)
        .fontSize(this.lyricFontSize)
        .fontWeight(index === this.activeLine ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(index === this.activeLine ? '#FFFFFF' : (index < this.activeLine ? '#B3FFFFFF' : '#59FFFFFF'))
        .textAlign(this.lyricCentered ? TextAlign.Center : TextAlign.Start)
        .width('100%')
        .animation({ duration: 240, curve: Curve.EaseInOut })
      if (this.showLyricTranslation && line.translation.length > 0) {
        Text(line.translation)
          .fontSize(Math.max(11, this.lyricFontSize * 0.72))
          .fontColor(index === this.activeLine ? '#B3FFFFFF' : '#40FFFFFF')
          .textAlign(this.lyricCentered ? TextAlign.Center : TextAlign.Start)
          .width('100%')
      }
    }
    .width('100%')
    .padding({ top: 11, bottom: 11 })
    .onClick(() => {
      if (line.time >= 0) {
        PlaySession.getInstance().seek(line.time);
      }
    })
  }

  /**
   * 「译」按钮此刻是不是「亮着」
   *
   * 必须同时满足：设置开着（用户想看）且这首歌真的有译文（有东西可看）。
   * 设置开着但这首没译文时按钮是空心的 —— 用户点它才会去平台按需找一次。
   */
  private translationActive(): boolean {
    return this.showLyricTranslation && this.hasLyricTranslation;
  }

  private translationA11y(): string {
    if (this.translationLoading || this.lyricTranslationStatus === 'loading') {
      return '正在查找歌词译文';
    }
    if (this.translationActive()) {
      return '歌词译文已开启，点按隐藏译文';
    }
    if (this.hasLyricTranslation) {
      return '歌词译文已关闭，点按显示译文';
    }
    return '歌词译文，暂无译文，点按查找';
  }

  /**
   * 「译」开着时，当前这首若还没有译文就自动查一次
   *
   * 这是「开关跟着歌走」的关键：以前只有点按钮才查，所以切一首没有 tlyric 的歌
   * 就得再点一次；开关本身是全局的，没有译文的歌也应该自动沿用这个选择。
   * 自动查找失败不弹 toast（否则连着切歌会一直弹），用户想重试再点按钮即可。
   */
  private maybeAutoTranslate(): void {
    if (!this.showLyricTranslation || this.hasLyricTranslation || this.translationLoading) {
      return;
    }
    if (this.lyricTranslationStatus === 'none' || this.lyricTranslationStatus === 'loading') {
      return;
    }
    if (this.lyricLines.length === 0) {
      return;
    }
    void this.runTranslationLookup(false);
  }

  /**
   * 点「译」：有译文就开关；没有译文就先去平台找一次
   *
   * 为什么不在「没有译文」时直接什么都不做：多数歌的译文不在当前平台（源脚本只给原文，
   * 或本平台没有 tlyric），按「歌名 + 歌手」去网易等平台严格匹配通常能补到。
   * 找到后写回歌词缓存，下次打开这首歌不用再找。
   */
  private async onTranslationToggle(): Promise<void> {
    if (this.translationLoading) {
      return;
    }
    // 已经有译文：这一下就是单纯的显示 / 隐藏
    if (this.showLyricTranslation && this.hasLyricTranslation) {
      PlaySettings.getInstance().setLyricTranslation(false);
      return;
    }
    // 已经有译文：打开显示就够了
    if (this.hasLyricTranslation) {
      PlaySettings.getInstance().setLyricTranslation(true);
      return;
    }
    /**
     * 先起查找、再写开关
     *
     * 写开关会触发 @Watch，如果先写，onTranslationVisibilityChanged 里的自动查找会
     * 抢先占住 translationLoading，这一下手动点击就变成「静默查找」、失败也不提示了。
     * 先调用 runTranslationLookup：它同步把 translationLoading 置真后才走到第一个 await，
     * 随后再写开关时，Watch 里的自动查找看到「正在查」就直接跳过，提示仍由这次手动调用负责。
     */
    const pending: Promise<void> = this.runTranslationLookup(true);
    PlaySettings.getInstance().setLyricTranslation(true);
    await pending;
  }

  /**
   * 真正去会话里找当前这首的译文
   *
   * @param notifyFailure 手动点按钮时为 true（找不到 / 出错给一句提示）；
   *                      切歌自动沿用和打开开关自动查找时为 false（静默失败，
   *                      免得连着切几首没译文的歌一直弹提示）。
   */
  private async runTranslationLookup(notifyFailure: boolean): Promise<void> {
    if (this.translationLoading || this.hasLyricTranslation) {
      return;
    }
    if (this.lyricLines.length === 0) {
      return;
    }
    const songId: string = this.currentId;
    const seq: number = ++this.translationLookupSeq;
    this.translationLoading = true;
    let found: boolean = false;
    try {
      found = await PlaySession.getInstance().ensureLyricTranslation(notifyFailure);
    } catch (e) {
      found = false;
    }
    // 找的过程中切了歌 / 起了新的一轮：这一轮的结果和状态都作废，
    // 尤其不能把新歌的 translationLoading 清掉（新歌的查找可能正在转圈）。
    if (this.currentId !== songId || seq !== this.translationLookupSeq) {
      return;
    }
    this.translationLoading = false;
    // 以会话返回值为主：AppStorage 里的 lyricLines 可能要下一帧才刷新到组件，
    // 只重算 this.lyricLines 会把「刚找到」误判成「没找到」而弹错提示。
    this.hasLyricTranslation = found || hasTranslatedLines(this.lyricLines);
    if (notifyFailure && !found && !this.hasLyricTranslation) {
      this.toast('这首歌暂时没有找到译文');
    }
  }

  /** 歌词页右下角的「译」：与截图里网易云那颗同形，亮 = 译文正在显示 */
  @Builder
  translationButton() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.translationLoading || this.lyricTranslationStatus === 'loading') {
        LoadingProgress()
          .width(16)
          .height(16)
          .color(this.translationActive() ? '#CC0C0C0E' : '#E6FFFFFF')
      } else {
        Text('译')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.translationActive() ? '#0C0C0E' : '#E6FFFFFF')
      }
    }
    .width(38)
    .height(38)
    .borderRadius(10)
    .backgroundColor(this.translationActive() ? '#E6FFFFFF' : '#33000000')
    .border({
      width: 1,
      color: this.translationActive() ? '#00FFFFFF' : '#66FFFFFF',
    })
    .onClick(() => {
      void this.onTranslationToggle();
    })
    .accessibilityText(this.translationA11y())
    .accessibilityLevel('yes')
    // 贴歌词页右下角，留出与屏幕边缘、底部控件之间的距离
    .margin({ right: 16, bottom: 18 })
  }

  /**
   * 歌词页
   *
   * 用 List + Scroller：当前行由播放进度算出来，scrollToIndex(CENTER) 把它滚到中间；
   * 首尾各垫一个占位行，短歌词也能滚到正中间（否则头尾几句永远贴着边）。
   *
   * 背景**不要**写在这一页自己的 Column 上：`.backgroundColor(Color.Transparent)`
   * 在 Swiper 的页里会连成一层不透明的黑，把播放器背后那层封面模糊整个盖住 ——
   * 表现就是「歌词页是一整块黑底，别的页面正常透出封面模糊」。所以这里跟封面页
   * （coverPage，它本来就不设背景）保持同一套写法：
   *   - 「歌词页模糊效果」开着（默认）时，这一页**不设任何背景**，背后的封面模糊照常透出来；
   *   - 关掉时才额外压一层纯深色，把背后的封面模糊盖住（这才是那一项的本意）。
   */
  @Builder
  lyricPage() {
    // 右下角对齐：前两个全屏子节点不受影响，「译」按钮因此能直接钉在右下角，
    // 不需要再套一层吃触摸的全屏 Row（见下面按钮的说明）
    Stack({ alignContent: Alignment.BottomEnd }) {
      // 关掉「歌词页模糊效果」：压一层纯深色底（见上面的说明）
      if (!this.lyricBlur) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#0C0C0E')
      }

      Column() {
        if (this.lyricStatus === 'loading') {
          Column({ space: 10 }) {
            LoadingProgress().width(28).height(28).color('#8CFFFFFF')
            Text('正在加载歌词…')
              .fontSize(13)
              .fontColor('#8CFFFFFF')
          }
        } else if (this.lyricLines.length === 0) {
          Column({ space: 8 }) {
            Text('暂无歌词')
              .fontSize(16)
              .fontColor('#8CFFFFFF')
            Text(PlaySession.getInstance().current === null ? '先点一首歌' : '音源和内置平台都没取到这首的歌词')
              .fontSize(12.5)
              .fontColor('#59FFFFFF')
          }
        } else {
          List({ scroller: this.lyricScroller }) {
            ListItem() {
              Column().width('100%').height(200)
            }
            ForEach(this.lyricLines, (line: LyricLine, index: number) => {
              ListItem() {
                this.lyricLine(line, index)
              }
            }, (line: LyricLine, index: number) =>
              `${this.lyricRenderVersion}_${index}_${line.time}_${line.text}_${line.translation.length}`)
            ListItem() {
              Column().width('100%').height(200)
            }
          }
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          .width('100%')
          .height('100%')
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .padding({ left: 26, right: 26 })

      /**
       * 右下角「译」：与网易云歌词页那颗同位置、同形状
       *
       * 它是 Stack 的第三个子节点，由 alignContent(BottomEnd) 直接钉在右下角，
       * 只占按钮自己那 38×38 的触摸区；歌词列表仍占满整页，不会被一层透明容器挡住。
       */
      if (this.lyricLines.length > 0) {
        this.translationButton()
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 播放钮：圆形白色底 + 居中播放/暂停图形（和迷你播放器里那颗播放钮同一种形状） */
  @Builder
  playButton() {
    Stack({ alignContent: Alignment.Center }) {
      // 轮廓流光垫在最底下：白色主光带 + 一点品牌红副光带，低透明度，
      // 只在播放钮外缘走一圈（HDS 着色器，不吃触摸，不影响点击）
      HdsEdgeFlowLight({
        radius: this.playBtnSize() / 2,
        colorA: '#66FFFFFF',
        colorB: '#33FF6B6B',
        lightOpacity: 0.5,
      })
      // 圆底用带圆角的容器 + 系统阴影，不要用 Circle().shadow()：
      // Shape 的阴影是按「组件矩形减去图形」算的，会画出一个方块状的底，很难看
      Column()
        .width(this.playBtnSize())
        .height(this.playBtnSize())
        .borderRadius(this.playBtnSize() / 2)
        .backgroundColor('#F4F4F6')
        .shadow({ radius: 26, color: '#66FFFFFF', offsetX: 0, offsetY: 0 })
      if (this.loading() || this.buffering) {
        // 解析播放链接 / 弱网等数据期间转圈：这时没在出声，不能显示成「播放中」
        LoadingProgress()
          .width(30)
          .height(30)
          .color('#8A8A90')
      } else {
        IconGlyph({
              symbol: this.playing() ? I_PAUSE : I_PLAY,
              iconSize: 26,
              color: '#17171A',
              // 播放 <-> 暂停换图时走系统的符号替换动效（图标自己形变，不是硬切）
              replaceEffect: true,
            })
          .offset({ x: this.playing() ? 0 : 2 })
      }
    }
    .width('100%')
    .height('100%')
    .onClick(() => {
      PlaySession.getInstance().toggle();
    })
    .accessibilityText(this.playing() ? '暂停' : '播放')
    .accessibilityLevel('yes')
  }

  /**
   * 进度条底下的「缓冲条」
   *
   * 惯例（浏览器 / 各家播放器都这么做）：进度条上除了已播的那一段，还有一条更长的浅色段，
   * 表示「已经缓冲到哪儿了」—— 网络断了还能靠它撑到那一段，用户一眼就知道要不要等。
   * 系统的 Slider 只有一条轨道，画不出三段，所以这里自绘一条垫在 Slider 底下，
   * 把 Slider 自己的轨道设成透明：交互（拖动 seek）仍然归 Slider。
   *
   * 左右各让出半个滑块，才能和 Slider 的轨道两端对齐（滑块是沿轨道中心走的）。
   */
  @Builder
  bufferTrack() {
    Stack({ alignContent: Alignment.Start }) {
      // 整条底（没缓冲到的部分）
      Column()
        .width('100%')
        .height(TRACK_THICKNESS)
        .borderRadius(TRACK_THICKNESS / 2)
        .backgroundColor('#33FFFFFF')
      // 已缓冲（可以播到这里）：按块往前长，加个短动画让它看起来是连续走而不是一格一格跳
      Column()
        .width(`${this.bufferPercent()}%`)
        .height(TRACK_THICKNESS)
        .borderRadius(TRACK_THICKNESS / 2)
        .backgroundColor('#80FFFFFF')
        .animation({ duration: TRACK_ANIM_MS, curve: Curve.Linear })
      // 已播
      Column()
        .width(`${this.progressPercent()}%`)
        .height(TRACK_THICKNESS)
        .borderRadius(TRACK_THICKNESS / 2)
        .backgroundColor('#FFFFFF')
        .animation({ duration: TRACK_ANIM_MS, curve: Curve.Linear })
    }
    .width('100%')
    .height(TRACK_THICKNESS)
    .padding({ left: TRACK_INSET, right: TRACK_INSET })
  }

  /** 已播进度占总长的百分比 */
  private progressPercent(): number {
    return percentOf(this.progress, this.duration);
  }

  /** 已缓冲进度占总长的百分比（本地播放整首都在本地，直接画满） */
  private bufferPercent(): number {
    return percentOf(this.buffered, this.duration);
  }

  @Builder
  controlBar() {
    Column({ space: 0 }) {
      // 进度条 = 自己画的缓冲条（底） + 系统 Slider（交互）
      Stack() {
        this.bufferTrack()

        Slider({
          value: this.progress,
          min: 0,
          max: this.duration > 0 ? this.duration : 1,
          style: SliderStyle.OutSet,
        })
          .trackThickness(TRACK_THICKNESS)
          .blockSize({ width: BLOCK_SIZE, height: BLOCK_SIZE })
          .blockColor('#FFFFFF')
          // 轨道交给下面自绘的那条（要画三段：整条底 / 缓冲段 / 已播段），
          // Slider 只留滑块和拖动交互
          .selectedColor(Color.Transparent)
          .trackColor(Color.Transparent)
          .width('100%')
          .padding({ left: 0, right: 0 })
          // 还没真正出声（loading）时进度条不可拖，避免拖了却没反应
          .enabled(this.status === 'playing' || this.status === 'paused')
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.Begin) {
              return;
            }
            // 真正 seek 到播放器；进度条随后由 AVPlayer 的 timeUpdate 回写
            PlaySession.getInstance().seek(value);
          })
      }
      .width('100%')

      Row() {
        Text(formatTime(this.progress))
          .fontSize(11.5)
          .fontColor('#A6FFFFFF')
        Blank()
        this.qualityButton()
        Blank()
        Text(formatTime(this.duration))
          .fontSize(11.5)
          .fontColor('#A6FFFFFF')
      }
      .width('100%')
      .padding({ top: 6, bottom: 4 })

      // ------------------------------------------------ 播放控制
      // 五个等分格：播放模式 / 上一首 / 播放 / 下一首 / 播放列表，
      // 这样五个按钮的间距与洛雪一致，也不会贴到屏幕两边
      Row() {
        Stack({ alignContent: Alignment.Center }) {
          IconGlyph({
              symbol: this.playModeIcon(),
              iconSize: 23,
              color: '#CCFFFFFF',
            })
        }
        .layoutWeight(1)
        .height(this.controlRowHeight())
        .onClick(() => {
          this.switchPlayMode();
        })
        .accessibilityText(`播放模式：${this.playModeLabel()}，点按切换`)
        .accessibilityLevel('yes')

        Stack({ alignContent: Alignment.Center }) {
          IconGlyph({
              symbol: I_PREV,
              iconSize: 30,
              color: '#FFFFFF',
            })
        }
        .layoutWeight(1)
        .height(this.controlRowHeight())
        .onClick(() => {
          PlaySession.getInstance().prev();
        })
        .accessibilityText('上一首')
        .accessibilityLevel('yes')

        Stack({ alignContent: Alignment.Center }) {
          this.playButton()
        }
        .layoutWeight(1)
        .height(this.controlRowHeight())

        Stack({ alignContent: Alignment.Center }) {
          IconGlyph({
              symbol: I_NEXT,
              iconSize: 30,
              color: '#FFFFFF',
            })
        }
        .layoutWeight(1)
        .height(this.controlRowHeight())
        .onClick(() => {
          PlaySession.getInstance().next();
        })
        .accessibilityText('下一首')
        .accessibilityLevel('yes')

        Stack({ alignContent: Alignment.Center }) {
          IconGlyph({
              symbol: I_QUEUE,
              iconSize: 24,
              color: '#CCFFFFFF',
            })
        }
        .layoutWeight(1)
        .height(this.controlRowHeight())
        .onClick(() => {
          this.onOpenQueue();
        })
        .accessibilityText('播放列表')
        .accessibilityLevel('yes')
      }
      .width('100%')

      /**
       * 底部功能入口
       *
       * 这里没有用 HdsActionBar：它是按「主按钮 + 左右两组按钮」排布的，
       * 不会把 N 个图标等分铺满整行（实测四个图标会挤在左侧，还多留一块底部空白），
       * 所以这行自己排：四等分格，每个图标居中。
       * 左一是系统的投播选择器（点开是系统的设备面板），右一是「更多」底部菜单。
       */
      Row() {
        Stack({ alignContent: Alignment.Center }) {
          /**
           * 投播至：系统组件负责交互与设备面板（STYLE_PANEL = 底部面板样式），
           * 外观自己画 —— 官方说明里就建议用 customPicker，系统默认外观是运行时画的，
           * 实测在这台设备上根本没渲染出来（只有可点区域在）。
           */
          AVCastPicker({
            normalColor: '#8CFFFFFF',
            activeColor: '#FFFFFF',
            pickerStyle: AVCastPickerStyle.STYLE_PANEL,
            sessionType: 'audio',
            customPicker: () => this.castPickerBuilder(),
          })
            .width(44)
            .height(44)
        }
        .layoutWeight(1)
        .height(44)
        .accessibilityText('投播至')
        .accessibilityLevel('yes')

        /**
         * 评论（原位是那颗没接功能的铃铛）
         *
         * 洛雪的播放页把评论收在「更多」菜单里，横向布局才在工具栏上给一颗钮。
         * 这里把它放到工具栏：一来「更多」里同样有入口，二来这颗钮原本就是个占位
         * （点不动、读屏也跳过），换成评论钮之后底部这排四个入口都是能用的。
         */
        Stack({ alignContent: Alignment.Center }) {
          IconGlyph({ symbol: I_COMMENT, iconSize: 22, color: '#8CFFFFFF' })
        }
        .layoutWeight(1)
        .height(44)
        .onClick(() => {
          this.commentOpen = true;
        })
        .accessibilityText('查看评论')
        .accessibilityLevel('yes')

        Stack({ alignContent: Alignment.Center }) {
          IconGlyph({ symbol: I_DOWNLOAD, iconSize: 22, color: '#8CFFFFFF' })
        }
        .layoutWeight(1)
        .height(44)
        .onClick(() => {
          this.downloadCurrent();
        })
        .accessibilityText('下载这首歌')
        .accessibilityLevel('yes')

        Stack({ alignContent: Alignment.Center }) {
          IconGlyph({ symbol: I_MORE_CIRCLE, iconSize: 22, color: '#8CFFFFFF' })
        }
        .layoutWeight(1)
        .height(44)
        .onClick(() => {
          this.moreOpen = true;
        })
        .accessibilityText('更多')
        .accessibilityLevel('yes')
      }
      .width('100%')
      .padding({ top: 8, bottom: 6 })
    }
    .width('100%')
    .padding({ left: 24, right: 24 })
  }

  // ------------------------------------------------------------ 纵向拖动：切歌 / 收起播放页

  /**
   * 纵向拖动松手：先看「上下滑动切歌」，剩下的才走原来的「下滑收起播放页」
   *
   * **为什么两件事共用同一条 PanGesture，而不各挂一条**：
   * 播放页根节点本来就有一条纵向 Pan（下滑收起）。如果再给主体区挂第二条纵向 Pan，
   * 两条手势就在同一条命中链上抢同一次拖动 —— 谁先攒够 distance、谁被取消，
   * 取决于框架对「同方向父子手势」的仲裁细节（不同版本行为并不一致）。
   * 这里没有上真机的条件替它兜底，所以统一收进一个回调：用**同一次拖动**的
   * 位移、速度、起点位置自己分流，结果完全可预测，也不必改动既有手势的门槛。
   *
   * 分流规则：
   *   1. 四个自绘面板（更多 / 音质 / 匹配歌词 / 评论）任一个开着 → 什么都不做：
   *      在面板上拖动既不该切歌（会看不见地换歌），也不该收起播放页（与返回键同一条规则）。
   *   2. 开关关着（默认）→ 与加这个功能之前**逐字一致**：下滑超过 70vp 收起播放页，
   *      没有额外的方向判定、也没有速度判定 —— 绝不能让没开这个功能的人感到任何变化。
   *   3. 开关打开：
   *        - 纵向位移不够明显大于横向 → 不处理（斜划 / 横划不切歌）；
   *        - 下滑且起点在顶栏那一条里 → 仍然是「收起播放页」（阈值沿用原来的 70vp），
   *          这样「下拉关掉播放器」这个大家已经养成的手感还在；
   *        - 上滑 → 下一首；下滑（起点在正文区）→ 上一首；
   *          **以切歌为准**：正文区里下拉不再收起播放页，收起请点左上角箭头，
   *          或在顶栏上向下拖。为什么这样选：开关是用户主动打开的，打开它就是为了
   *          用手势切歌；如果正文区下拉还是关页面，那「下滑上一首」永远不可能触发，
   *          这个功能等于只有一半。留一条顶栏的关闭路径，比两个动作互相打断更清楚。
   *        - 位移与速度都没到阈值 → 什么都不做（蹭一下不切歌）。
   */
  private onVerticalPanEnd(event: GestureEvent): void {
    // 1. 面板开着：两件事都不做（见上面第 1 条）
    if (this.hasOverlay()) {
      return;
    }
    // 2. 开关关着：保持原样（下滑 70vp 收起播放页）
    if (!this.swipeSwitchSong) {
      if (event.offsetY > 70) {
        this.onClose();
      }
      return;
    }

    const offsetY: number = event.offsetY;
    const offsetX: number = event.offsetX;
    // 3a. 方向：纵向要明显大于横向（PanGesture 已限定 Vertical，这是第二道保险）
    if (Math.abs(offsetY) <= Math.abs(offsetX) * SWIPE_SONG_DIRECTION_RATIO) {
      return;
    }
    // 3b. 下滑且从顶栏开始：仍然是「收起播放页」，阈值与原来一致
    if (offsetY > 0 && this.panStartsInTopBar(event)) {
      if (offsetY > 70) {
        this.onClose();
      }
      return;
    }
    // 3c. 阈值：位移够 或 甩得够快（两者取或）
    const farEnough: boolean = Math.abs(offsetY) >= SWIPE_SONG_DISTANCE;
    const fastEnough: boolean = Math.abs(event.velocityY) >= SWIPE_SONG_VELOCITY;
    if (!farEnough && !fastEnough) {
      return;
    }
    // 3d. 上滑下一首、下滑上一首
    this.switchSongBySwipe(offsetY < 0);
  }

  /**
   * 这次拖动的**起点**是不是落在顶栏里
   *
   * 用 `globalY`（相对**应用窗口**左上角）而不是 `localY`：`topInset` 也是相对窗口顶边的
   * 状态栏留白，两者同一个坐标系，直接可比。窗口化（平板自由窗口）时也不会因为窗口
   * 不在屏幕顶上而错判。
   *
   * 松手时拿到的是**终点**，起点 = 终点 - 本次总位移（`offsetY` 是相对起点的累计量）。
   *
   * 拿不到手指信息时（鼠标、触控板，或框架没给 fingerList）返回 false，也就是按「正文区」处理：
   * 宁可把这一下当成切歌，也不要把正在听的播放页莫名收掉 —— 切错了还能再滑回来，关掉了得重新打开。
   */
  private panStartsInTopBar(event: GestureEvent): boolean {
    if (event.fingerList.length === 0) {
      return false;
    }
    const startY: number = event.fingerList[0].globalY - event.offsetY;
    return startY < TOP_BAR_HEIGHT + this.topInset;
  }

  /**
   * 上下滑动切歌：走 PlaySession 的 next / prev
   *
   * **不自己动队列**：播放模式（顺序 / 列表 / 单曲 / 随机）、随机播放「一轮不重复」的袋子、
   * 预取的那一签、换源、歌词刷新、播控中心的状态回推全在会话里；绕过去就会和队列逻辑打架
   * （最典型的是随机模式下自己 +1 会让同一首在一轮里放两次）。
   *
   * 队首 / 队尾：`next()` / `prev()` 在顺序播放（order）下到边界是**静默返回**的
   * （见 PlaySession.next 的注释），所以这里先判一次并给轻提示，别让用户以为手势失灵。
   * 其余三种模式（列表循环 / 单曲循环 / 随机）本来就会绕回去，不存在「到头了」。
   */
  private switchSongBySwipe(toNext: boolean): void {
    const session: PlaySession = PlaySession.getInstance();
    const total: number = session.queue.length;
    if (total === 0) {
      this.toast('播放列表是空的，先去添加歌曲');
      return;
    }
    // currentIndex / queue 是 PlaySession 的公开只读信息（不修改它，仅用于判边界）
    const index: number = session.currentIndex;
    /*
     * 还没开始播（currentIndex === -1）：队列里有歌、只是没有「当前项」。
     * 这时绝不能按边界提示「已经是第一首了」—— 那两句话是在**已经在播**的前提下才成立的，
     * 现在说了等于告诉用户一个不存在的位置。直接忽略这一下手势（点播放键才会起播）。
     */
    if (index < 0) {
      return;
    }
    if (this.playMode === 'order') {
      if (toNext && index >= total - 1) {
        this.toast('已经是最后一首了');
        return;
      }
      if (!toNext && index <= 0) {
        this.toast('已经是第一首了');
        return;
      }
    }
    if (toNext) {
      void session.next();
      return;
    }
    void session.prev();
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      // ---------------------------------------------------- 背景（封面高斯模糊 + 压暗）
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({ angle: 205, colors: [['#33333A', 0.0], ['#0C0C0E', 1.0]] })
      if (this.cover.length > 0) {
        Image(this.cover)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .blur(70)
          .opacity(0.5)
          .draggable(false)
      }
      /**
       * 氛围底：封面主色铺的一层渐变
       *
       * 位置在「封面模糊图」之上、「压暗层」之下：模糊图给形、它给色，压暗层再把整块
       * 压回去一档，保证顶栏与歌名那些白字的对比度不被主色顶掉。
       * 取不到主色时它整层不挂（`stageTint` 为空串），背景就是原来那套观感 ——
       * 这是能力位 / 取色失败时的退化路径，不硬造颜色。
       */
      PlayerAtmosphere({
        tint: this.stageTint,
        // 三档都留氛围底（它是静态的），「关闭」档只是不再做淡入与流动
        active: this.playerMotion !== PLAYER_MOTION_OFF,
        // 只有沉浸档才让主色缓慢流动（两层交叉淡入 + 轻微位移，见 PlayerAtmosphere）
        flow: this.immersiveRunning,
      })
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#40000000')
      /**
       * 上浮光点（沉浸档）
       *
       * 位置在压暗层**之上**、页面正文**之下**：它是背景里的浮尘，不该盖在歌名与控件上；
       * 压在压暗层之下的话会被那 25% 的黑压掉一半，几乎看不见。
       * 整层不吃触摸，也不参与任何交互。
       */
      PlayerSparks({ active: this.immersiveRunning, tint: this.stageTint })

      // ---------------------------------------------------- 页面主体
      Column() {
        /**
         * 顶栏
         *
         * EQ 标识不挂在这里：顶栏高度是定死的（56vp + 状态栏），标识要飘到分享钮**下方**、
         * 压在封面上，挂进来就会被这层高度裁掉。它改挂在根 Stack（见 build 末尾），
         * 那里是全屏的，能自由飘，也不参与 Column 排版 —— 有它没它封面尺寸都一样。
         */
        Stack({ alignContent: Alignment.TopEnd }) {
          Row() {
            IconGlyph({
                symbol: I_CHEVRON_DOWN,
                iconSize: 26,
                color: '#E6FFFFFF',
              })
              .onClick(() => {
                this.onClose();
              })
            Blank()
            // 页码指示只在窄屏有意义：宽屏是左右并排，没有"第几页"这回事
            if (!this.wide()) {
              this.pageIndicator()
            }
            Blank()
            Stack({ alignContent: Alignment.Center }) {
              Circle().width(36).height(36).fill('#26FFFFFF')
              IconGlyph({
                symbol: I_SHARE,
                iconSize: 20,
                color: '#E6FFFFFF',
              })
            }
            .width(36)
            .height(36)
            .onClick(() => {
              void this.share();
            })
          }
          .width('100%')
          // 高度要把状态栏的留白算进去，否则 padding 会把这 56vp 的内容区吃掉一截
          .height(TOP_BAR_HEIGHT + this.topInset)
          .padding({ left: 18, right: 18, top: this.topInset })
        }
        .width('100%')
        .height(TOP_BAR_HEIGHT + this.topInset)

        /**
         * 封面 / 歌词
         *
         * 窄屏：Swiper 双页左右翻（封面页 ↔ 歌词页），页码点由顶栏那两粒小药丸表示，
         * 一切与改之前一模一样。
         *
         * 宽屏（平板 / 折叠屏展开态）：**不分页**，左边封面与全部控件、右边整栏歌词
         * —— 照华为音乐的平板播放页。两边同时看得全，左右翻页在这里是多余的交互。
         * 歌词那一栏直接用同一个 lyricPage()：它的滚动、当前行居中、字号、对齐
         * （都来自设置）在两种版式下是同一套。
         */
        if (this.wide()) {
          Row() {
            Column() {
              this.wideLeftPane()
            }
            .layoutWeight(1)
            .height('100%')

            Column() {
              this.lyricPage()
            }
            .layoutWeight(1)
            .height('100%')
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          Swiper(this.controller) {
            this.coverPage()
            this.lyricPage()
          }
          .index(this.pageIndex)
          .loop(false)
          .indicator(false)
          .duration(280)
          .curve(Curve.Friction)
          .layoutWeight(1)
          .width('100%')
          .onChange((index: number) => {
            this.pageIndex = index;
            this.syncKeepScreenOn();
          })
          /**
           * 滑到歌词页后把列表对到当前那句
           *
           * 用 onAnimationEnd 而不是 onChange：onChange 在翻页动画一开始就回调，
           * 那一刻新页还没量好高度，滚了也会被丢掉；动画结束（页已经摆好）再滚才有效。
           */
          .onAnimationEnd((index: number) => {
            if (index === 1) {
              this.alignLyricScroll();
            }
          })

          // 控制区（窄屏时整条铺在双页下面）
          this.controlBar()
        }
      }
      .width('100%')
      .height('100%')
      .padding({ bottom: this.bottomInset + 12 })

      /**
       * 音效标识：只在开着的时候出现，名字就是当前这套预设
       *
       * 挂在根 Stack 上（不是顶栏里）才能飘到分享钮下方还不被裁：全屏 Stack 子节点按
       * 上边距落位，不参与 Column 排版，所以封面/控件的尺寸不受影响。
       * 整条 Row 不接触摸：它是状态不是按钮，压住封面上的手势就本末倒置了。
       */
      if (this.eqEnabled) {
        Row() {
          this.eqBadge()
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .padding({ right: 18 })
        .margin({ top: TOP_BAR_HEIGHT + this.topInset + 4 })
        .hitTestBehavior(HitTestMode.None)
      }

      // 右下角「更多」：盖在播放器内容之上的自绘底部面板
      if (this.moreOpen) {
        this.moreOverlay()
      }

      // 音质面板：进度条下面那颗音质钮点出来的（同一套自绘面板）
      if (this.qualityOpen) {
        this.qualityOverlay()
      }

      // 「匹配歌词」：同样是自绘面板（播放器本身是系统半模态，不再叠系统弹层）
      if (this.matchOpen) {
        this.matchOverlay()
      }

      // 评论页：与上面两层同一套做法（自绘、铺满）
      if (this.commentOpen) {
        this.commentOverlay()
      }

      // 「添加到歌单」：与「匹配歌词」同一套自绘面板
      if (this.playlistOpen) {
        this.playlistOverlay()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0C0C0E')
    /**
     * 播放页现在是全屏模态（bindContentCover，见 pages/Index.ets）：顶边就是窗口顶，
     * 不再像半模态那样自带一条让位。所以这里把背景铺到状态栏与手势条底下，
     * 内容（顶栏 / 底栏）各自按 topInset / bottomInset 让位。
     */
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    /**
     * 播放页可见性 -> 动效开关
     *
     * 挂在根节点上量整页被看见的比例。播放页是全屏模态，收起时组件本身会被销毁
     * （aboutToDisappear 里也停一次），但「还挂在树上、却已经被别的层整个盖住」这一段
     * 只有这个回调能告诉我们。不可见就立刻停 —— 看不见还在跑动画是纯浪费。
     */
    .onVisibleAreaChange([0.0, 0.1], (isVisible: boolean) => {
      if (isVisible === this.stageVisible) {
        return;
      }
      this.stageVisible = isVisible;
      this.syncPlayerMotion();
    })
    .gesture(
      PanGesture({ direction: PanDirection.Vertical, distance: 12 })
        .onActionEnd((event: GestureEvent) => {
          this.onVerticalPanEnd(event);
        })
    )
  }
}
