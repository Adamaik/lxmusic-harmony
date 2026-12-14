import { SourceAutoUpdater } from '../core/source/SourceAutoUpdater';
import { errorManager } from '@kit.AbilityKit';
import { DiagnosticLog } from '../core/diagnostics/DiagnosticLog';
import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { resourceManager } from '@kit.LocalizationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { PlaybackService } from '../core/player/PlaybackService';
import { PlaySession } from '../core/player/PlaySession';
import { LocalMusic } from '../core/local/LocalMusic';
import { WebDavLibrary } from '../core/webdav/WebDavLibrary';
import { WebDavSettings } from '../core/webdav/WebDavSettings';
import { WebDavConfigSync } from '../core/webdav/WebDavConfigSync';
import { AudioCache } from '../core/music/AudioCache';
import { MediaCache } from '../core/music/MediaCache';
import { SearchHistory } from '../core/music/SearchHistory';
import { initArtistCache } from '../core/music/MusicArtist';
import { applyImageByteCache, applyImageUiCache } from '../core/music/ImageCache';
import { RecognitionHistory } from '../core/recognize/RecognitionHistory';
import { ListenLog } from '../core/history/ListenLog';
import { TasteCheckup } from '../core/history/TasteCheckup';
import { ListenTracker } from '../core/history/ListenTracker';
import { SyncManager } from '../core/sync/SyncManager';
import { CollectedPlaylists } from '../core/sync/CollectedPlaylists';
import { PlaySettings } from '../core/settings/PlaySettings';
import { AudioEffectSettings } from '../core/settings/AudioEffectSettings';
import { EqPresetStore } from '../core/settings/EqPresetStore';
import { PlatformPush } from '../core/sync/PlatformPush';
import { AudioEffectProcessor } from '../core/player/AudioEffectProcessor';
import { SleepTimer } from '../core/player/SleepTimer';
import { AppearanceSettings } from '../core/settings/AppearanceSettings';
// 歌曲列表「别名 + 出处」那一个开关：同样要早于界面创建（列表用 @StorageLink 订阅）
import { SongMetaSettings } from '../core/settings/SongMetaSettings';
// 别名 / 关联出处的本地侧表：收藏、自建歌单里要显示它们，启动时得先读回来
import { SongMetaStore } from '../core/music/SongMetaStore';
import { RecommendSettings } from '../core/settings/RecommendSettings';
import { ListenSettings } from '../core/settings/ListenSettings';
import { RecognizeSettings } from '../core/settings/RecognizeSettings';
import { DownloadSettings } from '../core/download/DownloadSettings';
import { DownloadManager, K_APP_FOREGROUND } from '../core/download/DownloadManager';
import { musicAccount } from '../core/music/MusicAccount';
import { DismissedSongs } from '../core/music/DismissedSongs';
import { HeartCache } from '../core/heart/HeartCache';
import { HeartPoolLog } from '../core/heart/HeartPoolLog';
import { CloudRequestStats } from '../core/ai/CloudRequestStats';
import { ProfileStore } from '../core/heart/ProfileStore';
import { ProfileService } from '../core/heart/ProfileService';
import { HeartSeen } from '../core/heart/HeartSeen';
import { HeartShown } from '../core/heart/HeartShown';
import { PlayProgress } from '../core/player/PlayProgress';
import { HeartImpr } from '../core/heart/HeartImpr';
import { TagStore } from '../core/tag/TagStore';
import { LyricProbe } from '../core/tag/LyricProbe';
import { TagAliasStore } from '../core/tag/TagLibrary';
import { NegativeTags } from '../core/tag/NegativeTags';
import { sharedHeartRadio } from '../core/heart/HeartRadio';

const DOMAIN = 0x0000;

export default class EntryAbility extends UIAbility {
  private errorObserverId: number = -1;
  private rejectionObserver: ((reason: Error) => void) | undefined = undefined;
  private startDiagnosticObservers(): void {
    if (this.rejectionObserver || this.errorObserverId >= 0) { return; }
    try {
      this.rejectionObserver = (reason: Error): void => {
        DiagnosticLog.getInstance().event('error', 'runtime', 'unhandled_rejection', { 'message': reason instanceof Error ? reason.message : 'non-Error rejection (payload omitted)' });
        DiagnosticLog.getInstance().flush();
      };
      errorManager.on('unhandledRejection', this.rejectionObserver);
      this.errorObserverId = errorManager.on('error', {
        onUnhandledException: (message: string): void => {
          DiagnosticLog.getInstance().event('error', 'runtime', 'unhandled', { 'message': message });
          DiagnosticLog.getInstance().flush();
        },
        onException: (error: Error): void => {
          DiagnosticLog.getInstance().event('error', 'runtime', 'exception', { 'name': error.name, 'message': error.message, 'stack': error.stack || '' });
          DiagnosticLog.getInstance().flush();
        }
      });
    } catch (_) { DiagnosticLog.getInstance().event('warn', 'runtime', 'observer_unavailable'); }
  }
  private stopDiagnosticObservers(): void {
    if (this.rejectionObserver) {
      try { errorManager.off('unhandledRejection', this.rejectionObserver); } catch (_) {}
      this.rejectionObserver = undefined;
    }
    if (this.errorObserverId >= 0) {
      try { errorManager.off('error', this.errorObserverId).catch(() => {}); } catch (_) {}
      this.errorObserverId = -1;
    }
  }
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    SourceAutoUpdater.getInstance().start(this.context);
    DiagnosticLog.getInstance().init(this.context);
    this.startDiagnosticObservers();

    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
    // 系统音乐服务（AVSession + 后台播放长时任务）要一个 Ability 的 Context。
    // 这里尽早给它：长时任务必须在应用还处于前台时申请。
    PlaybackService.getInstance().init(this.context);
    // 播放现场的落盘也要沙箱目录：必须在 seed()（Index 里）之前准备好，否则读不到上次的现场
    PlaySession.getInstance().init(this.context);
    // 每首歌的播放进度（续播用）：要在 PlaySession 恢复现场之前就绪
    PlayProgress.getInstance().init(this.context);
    // P0 埋点与标签缓存：都要在心动模式建池之前就绪
    HeartImpr.getInstance().init(this.context);
    TagStore.getInstance().init(this.context);
    LyricProbe.getInstance().init(this.context);
    TagAliasStore.getInstance().init(this.context);
    NegativeTags.getInstance().init(this.context);
    // 本地音乐库：要读回导入过的索引（歌单 / 收藏里属于本地歌的那部分也挂在它上面），
    // 必须早于 SyncManager.init —— 音乐库镜像到界面时会读这份侧表
    LocalMusic.getInstance().init(this.context);
    // 心动模式（探索页）的候选池缓存：进页面先读它秒出歌，后台再刷新
    HeartCache.getInstance().init(this.context);
    // 候选池变动日志：每次重建/换池/卸载追加一条，用于跨天看重复性
    HeartPoolLog.getInstance().init(this.context);
    // 云端模型请求统计：云端模型配置页的可核对账本（只记次数/耗时/状态，不记 key 与提示词）
    CloudRequestStats.getInstance().init(this.context);
    // 心动画像（口味向量 / 亲和 / 黑名单 / 关键词 / 自述）：必须早于 HeartEngine 构造，
    // 否则第一帧读到空画像。落盘文件与候选池分开，各自原子写（见 heart/ProfileStore）。
    ProfileStore.getInstance().init(this.context);
    // 「推过的歌」跨会话记录：建池时要排除它们，否则重新加载后又会推同样的歌
    HeartSeen.getInstance().init(this.context);
    HeartShown.getInstance().init(this.context);
    // 云端音乐库（WebDAV）：同样有自己的索引与歌单侧表，也要早于 SyncManager.init
    WebDavLibrary.getInstance().init(this.context);
    // 同步模块也要 Context：读配置、落音乐库、找 gzip 的临时目录，越早准备越好
    SyncManager.getInstance().init(this.context);
    // 缓存：元数据（播放地址 / 歌词）与播放缓存都要沙箱目录，同样尽早初始化
    MediaCache.getInstance().init(this.context);
    AudioCache.getInstance().init(this.context);
    // 搜索历史：搜索页第一帧就要显示它（读一次 JSON，很快），也在这里读回来
    SearchHistory.getInstance().init(this.context);
    // 认过的歌手（含头像地址）：歌手列表页一进去就要给每位显示头像，缓存读回来就不用联网认人
    initArtistCache(this.context);
    // 图片（封面 / 头像）的字节与解码缓存：鸿蒙默认不缓存，不开的话每次滚回去都要重下重解码
    applyImageByteCache();
    // 听歌识曲的识别历史：识别页第一帧就要显示它，同样在这里读回来
    RecognitionHistory.getInstance().init(this.context);
    // 回响：收听流水要读回来（回响页第一帧就是它的月度账），记账的那一位也在这里挂上
    // 播放器 —— 越早越好，不然刚进应用听的第一首会漏记
    ListenLog.getInstance().init(this.context);
    // 口味体检的基线文件（趋势对比用；纯本地，不同步）
    TasteCheckup.getInstance().init(this.context);
    ListenTracker.getInstance().init();
    // 播放设置（音质 / 歌词 / 音频焦点）要读回上次的选择，而且必须早于界面创建：
    // 界面用 @StorageLink 订阅它发布的值，晚了第一帧会拿到默认值。
    PlaySettings.getInstance().init(this.context);
    // 音效控制台（EQ 预设 / 10 段增益）：播放入口要读它决定是否走 EQ 预处理，
    // 界面也要用 @StorageLink 订阅，所以早于界面创建。
    AudioEffectSettings.getInstance().init(this.context);
    // 自定义音效预设（用户命名的增益组合 / 导出导入）：音效设置页要订阅它的 AppStorage 值，
    // 而且必须早于界面创建，否则列表第一帧会空一下。
    EqPresetStore.getInstance().init(this.context);
    // 平台同步（实验性，默认关闭）：只读本地开关与账本；真正写平台只在用户点「立即同步」时发生。
    PlatformPush.getInstance().init(this.context);
    // 音效预处理的 WAV 缓存目录（开启音效时才会用到）
    AudioEffectProcessor.getInstance().init(this.context);
    // 定时关闭：到点要关应用，得先拿到这里的 UIAbility Context（terminateSelf 只有它有）
    SleepTimer.getInstance().init(this.context);
    // 外观设置（材质档位 / 封面圆角 / 深浅模式）：同样要早于界面创建，
    // 界面用 @StorageLink 订阅它发布的值。
    AppearanceSettings.getInstance().init(this.context);
    // 「歌曲列表显示别名与出处」：列表第一帧就要按它排（歌名后面带不带别名、第二行有没有专辑），
    // 所以和外观那几项一样早于界面创建
    SongMetaSettings.getInstance().init(this.context);
    // 别名 / 关联出处的本地缓存：列表第一帧就要用（同一首歌在收藏里也要显示），
    // 必须在界面创建前读回来
    SongMetaStore.getInstance().init(this.context);
    // 推荐设置（首页推荐来源）：要早于界面创建，标题栏的来源胶囊与推荐页
    // 用 @StorageLink 订阅它发布的值，晚了第一帧会回到默认的酷我
    RecommendSettings.getInstance().init(this.context);
    // 画像服务必须在推荐设置之后初始化：它要把旧设置文件里残留的关键词 / 自述 / 统计
    // 搬进 heart_profile.json（老用户升级不丢词），并从此刻起成为画像的唯一写者。
    ProfileService.getInstance().init();
    // 全 App 的收听收尾与收藏变更 → 心动画像。
    // 必须放在 RecommendSettings / ProfileService 初始化之后：ProfileService.init 之前
    // 任何写操作都会因为「设置还没就绪」而拿到空画像，甚至把空快照写进 heart_profile.json。
    sharedHeartRadio().initFeedback();
    // 听书设置（是否隐藏「听书」页签）：同样要早于界面创建，壳层按它决定导航栏里
    // 摆哪几栏（页签栏的序号由 TabContent 的位置决定，晚了第一帧会闪一下）
    ListenSettings.getInstance().init(this.context);
    // 听歌识曲的采集来源（周围声音 / 本机播放）：识别页的分段选择器用 @StorageLink
    // 订阅它发布的值，晚了第一帧会先画成默认那一档再跳
    RecognizeSettings.getInstance().init(this.context);
    // 下载：设置要先读回来（文件名格式 / 保存位置），管理器的索引也要在界面（我的页）
    // 建出来之前恢复好，否则列表第一帧是空的
    DownloadSettings.getInstance().init(this.context);
    // 应用此刻在前台：自动下载的「后台先别拿保存目录」那条判断要用它（见 DownloadManager）
    AppStorage.setOrCreate(K_APP_FOREGROUND, true);
    DownloadManager.getInstance().init(this.context);
    // WebDAV 连接设置（服务器地址 / 账号密码）：要早于界面创建，
    // 设置页与浏览页用 @StorageLink 订阅它发布的值
    WebDavSettings.getInstance().init(this.context);
    // 同步模块先注册生命周期，账号设置读回后再恢复周期任务。
    WebDavConfigSync.getInstance().restartPeriodicTimer();
    // 收藏歌单（歌单级的收藏，纯本地）：要早于界面创建 —— 「我的」页歌单卡那一段
    // 与歌单详情页那颗「收藏歌单」钮都订阅它发布的版本号
    CollectedPlaylists.getInstance().init(this.context);
    // 音乐平台账号（目前是网易）：要早于界面创建 —— 「设置 - 登录音乐」页与设置卡
    // 用 @StorageLink 订阅登录状态；且网易请求侧要在第一次请求之前就能读到 Cookie
    // （登录后接口才会返回母带 / 沉浸声 / 杜比这类账号权益音质档）
    musicAccount().init(this.context);
    // 「不感兴趣」名单（推荐页长按推荐歌曲 / 私人雷达标记的）：要早于界面创建 ——
    // 推荐页取回歌曲列表时就要按它过滤，晚一步就会先闪出被标记过的歌
    DismissedSongs.getInstance().init(this.context);
    // 心动模式开关关着时不预热（原版行为：第一次进探索页现拉）
    /*
     * 启动**不做任何心动模式刷新**：既不预热候选池，也不预填队列。
     *
     * 原因：启动时用户往往只是想看看列表，后台立刻发十几个请求既拖慢启动，
     * 也容易把「刚启动还没决定听什么」的队列填成一批不想听的歌。
     * 现在改成**显式触发**：探索页右上角「换新」按钮才刷新池子与队列
     * （见 ExploreView.renew / HeartRadio.reloadPool）。
     */
    hilog.info(DOMAIN, 'testTag', '心动模式：启动不刷新（等探索页「换新」触发）');
  }

  onDestroy(): void {
    SourceAutoUpdater.getInstance().stop();
    this.stopDiagnosticObservers();
    DiagnosticLog.getInstance().event('info', 'app', 'destroy');
    DiagnosticLog.getInstance().flush();
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
    // 进程要走了：正在听的那一首先把时长结清落盘（与退到后台那一刻同一个道理）
    ListenTracker.getInstance().settle();
    // 画像的防抖写也在这里结清（强杀来不及走 onDestroy，靠的是原子写 + 1.5 秒防抖）
    ProfileService.getInstance().flush();
    PlaybackService.getInstance().close();
    DiagnosticLog.getInstance().close();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');


    void this.setupAndLoad(windowStage);
  }

  private async setupAndLoad(windowStage: window.WindowStage): Promise<void> {
    // 深浅模式先定下来（界面颜色已全部迁到资源 token，见 ui/Theme.ets 与
    // resources 下的 base / dark 两份 color.json）：跟随系统，外观设置里选了
    // 「浅色 / 深色」时按存档覆盖。**必须在下面给状态栏定字色之前**，
    // 否则按「覆盖前的模式」算出来的字色会与最终界面不一致。
    try {
      AppearanceSettings.getInstance().applyColorMode(this.context);
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }

    // 洛雪移动端是「内容铺满、状态栏压在内容上」的观感，这里开全屏布局；
    // 具体的安全区留白由页面自己读 AvoidArea 处理（见 pages/Index.ets）。
    // 状态栏字色按当前深浅模式给：启动窗口的底色是深色（dark 那份
    // start_window_background = #000000）时，黑字会整条看不见。
    try {
      const mainWindow: window.Window = windowStage.getMainWindowSync();
      await mainWindow.setWindowLayoutFullScreen(true);
      const dark: boolean = this.isDarkMode();
      await mainWindow.setWindowSystemBarProperties({
        statusBarContentColor: dark ? '#FFFFFF' : '#000000',
        navigationBarContentColor: dark ? '#FFFFFF' : '#000000',
      });
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to enable full screen layout. Cause: %{public}s',
        JSON.stringify(err));
    }

    // 首帧之前发布窗口安全区，Index 不必先按零边距绘制再移动。
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      const ui = win.getUIContext();
      const system: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const indicator: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const top: number = ui.px2vp(system.topRect.height);
      const bottom: number = ui.px2vp(indicator.bottomRect.height);
      AppStorage.setOrCreate<number>('startup_top_inset', top > 5 ? top : 0);
      AppStorage.setOrCreate<number>('startup_bottom_inset', bottom > 3 ? bottom : 0);
    } catch (err) {
      hilog.warn(DOMAIN, 'testTag', 'Unable to seed window insets');
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');
      // 界面起来了才拿得到 UIContext：把图片的缓存层开上（见 core/music/ImageCache）
      try {
        applyImageUiCache(windowStage.getMainWindowSync().getUIContext());
      } catch (e) {
        hilog.warn(DOMAIN, 'testTag', 'enable image ui cache failed: %{public}s', JSON.stringify(e));
      }
    });

  }

  /** 当前是不是深色模式（读资源管理器的配置，UI 还没起来时也能用） */
  private isDarkMode(): boolean {
    try {
      return this.context.resourceManager.getConfigurationSync().colorMode === resourceManager.ColorMode.DARK;
    } catch (err) {
      return false;
    }
  }

  onWindowStageDestroy(): void {
    DiagnosticLog.getInstance().event('info', 'app', 'windowstagedestroy');
    DiagnosticLog.getInstance().flush();
    // Main window is destroyed, release UI related resources
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    SourceAutoUpdater.getInstance().trigger();
    DiagnosticLog.getInstance().event('info', 'app', 'foreground');
    DiagnosticLog.getInstance().flush();
    // Ability has brought to foreground
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
    // 回到前台：把在后台时不敢开工的自动下载接着排（保存目录那一步要在前台才拿得到）
    AppStorage.setOrCreate(K_APP_FOREGROUND, true);
    DownloadManager.getInstance().resume();
    // 同步开着但连接断了（被系统挂起 / 网络切换 / 服务端重启）时补一次连接
    void SyncManager.getInstance().ensureConnected();
  }

  onBackground(): void {
    DiagnosticLog.getInstance().event('info', 'app', 'background');
    DiagnosticLog.getInstance().flush();
    // Ability has back to background
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
    // 后台不再新开自动下载任务（保存目录拿不到，硬写会落到文件管理看不见的目录）
    AppStorage.setOrCreate(K_APP_FOREGROUND, false);
    // 退到后台是「记下停在哪儿」的最好时机：进度只在切歌/退后台时才落盘，
    // 不然每秒写一次文件。force 绕过节流，保证这次一定写上。
    PlaySession.getInstance().persistPlayState(true);
    // 收听流水同理：正在听的这一首到此结一次账（听满 30 秒的留下）。
    // 后台接着放的话，会另开一条继续记 —— 那一段也照样算进回响。
    ListenTracker.getInstance().settle();
    // 画像有 1.5 秒防抖：退到后台先把待写的那一版落盘，别等被系统冻结
    ProfileService.getInstance().flush();
  }
}
