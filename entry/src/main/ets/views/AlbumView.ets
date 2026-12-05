import { ALBUM_PAGE_LIMIT, LxAlbumSongs, getAlbumSongs, platformName } from '../core/music/MusicList';
import { PlaySession, SongItem, songFromSearch } from '../core/player/PlaySession';
import { K_PLAY_QUALITY } from '../core/settings/PlaySettings';
import { C_BG, C_DIVIDER, C_ON_ACCENT, C_RED, C_TEXT, C_TEXT_SUB, C_TEXT_WEAK, F_SECTION, F_SUB,
  platformColor, platformTint } from '../ui/Theme';
import { CoverArt, EmptyState, SingerLink } from '../ui/Widgets';
import { I_PLAY, IconGlyph } from '../ui/Icons';
import { SongListPane } from './SongListPane';
import { MiniBarHost } from './MiniBarHost';
import { HDS_BAR_HEIGHT } from '../ui/Hds';
import { CONTENT_MAX_WIDTH, K_WINDOW_WIDTH, LAYOUT_UNBOUNDED, contentColumnsFor } from '../ui/Layout';

/**
 * 专辑封面边长（vp）
 *
 * 与歌手页的头像同尺寸（96）：播放页点专辑名进来时，这一页的头像就是「这张专辑」，
 * 比列表行的封面大一整档才站得住。专辑封面是方的，所以不画成圆（圆的是歌手头像）。
 */
const ALBUM_COVER: number = 96;

/**
 * 专辑页 —— 「按专辑聚合」的结果页（2026-12-05 新增）
 *
 * 播放页第三行点专辑名进来的就是这一页：头部是专辑（封面 / 名字 / 歌手 / 曲目数），
 * 下面就是这张专辑里的全部歌曲，滚到底自动接下一页。
 *
 * 为什么要有这一页：洛雪原本没有「专辑详情」，回响页点专辑只播那一首最常听的
 * （见 docs/ECHO_MONTHLY.md）。播放页要显示可点的专辑，就必须有一个能落到「这张专辑里
 * 还有哪些歌」的页面，否则那个链接只能带人去一次没用的跳转。
 *
 * 数据只有一处：`core/music/MusicList.getAlbumSongs`（五个平台各一条专辑接口，
 * 统一成同一个 `LxAlbumSongs`）。页头不单独请求专辑详情 —— 专辑名 / 歌手 / 封面
 * 都是播放页带过来的（路由参数），少一次请求、也少一处可能对不上的名字。
 *
 * 结构与歌手页（views/ArtistView.ets）保持一致：HdsNavDestination 自带返回键与标题栏
 * （见 pages/Index.ets 的 PAGE_ALBUM 分支），页内挂一条迷你播放条（MiniBarHost），
 * 歌曲行用 SongListPane —— 所以行上的收藏 / 更多 / 当前播放记号与其它列表完全一样。
 */
@Component
export struct AlbumView {
  /** 专辑所属平台（kw / kg / mg / tx / wy） */
  @Prop source: string = '';
  /** 平台专辑 id（QQ 是专辑 mid） */
  @Prop albumId: string = '';
  @Prop albumName: string = '';
  /** 专辑歌手那一行（播放页那行原文，可能多位） */
  @Prop artistName: string = '';
  /** 封面（播放页正在显示的那张；酷我专辑接口不带封面时也用它） */
  @Prop coverUrl: string = '';
  /** 让出标题栏那一段（壳层传来的「状态栏 + 标题栏」） */
  @Prop topInset: number = 0;
  /** 列表底部要留出的空间（手势条），由壳层给；页内那条迷你条的高度在这页自己补 */
  @Prop bottomInset: number = 0;
  @Prop currentId: string = '';
  /** 点迷你播放条 → 打开播放页 / 播放列表（与其它页同一个壳层回调） */
  onOpenPlayer: () => void = () => {
  };
  onOpenQueue: () => void = () => {
  };

  @State songs: SongItem[] = [];
  @State loading: boolean = true;
  @State loadingMore: boolean = false;
  @State page: number = 0;
  @State maxPage: number = 0;
  @State status: string = '';

  /**
   * 曲目自带的音质字段来自设置里的那一份（设置 - 播放设置 - 播放音质）
   *
   * 与歌手页 / 搜索页同一口径：专辑接口多数不在列表里报音质档，此时
   * `Quality.pickQuality` 会回到这一档，所以这里必须跟着设置走，不能写死。
   */
  @StorageLink(K_PLAY_QUALITY) quality: string = '128k';
  /** 窗口宽度（vp）：宽屏下歌曲列表一屏多列（0 = 还没量到，按手机一列） */
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;

  aboutToAppear(): void {
    void this.loadFirstPage();
  }

  /** 一屏几列（宽屏多列，窄屏 1 列，见 ui/Layout.ets） */
  private columns(): number {
    return contentColumnsFor(this.windowWidth);
  }

  private toItems(result: LxAlbumSongs): SongItem[] {
    const items: SongItem[] = [];
    for (const info of result.list) {
      items.push(songFromSearch(info, this.quality));
    }
    return items;
  }

  private async loadFirstPage(): Promise<void> {
    this.loading = true;
    this.status = '';
    try {
      const result: LxAlbumSongs =
        await getAlbumSongs(this.source, this.albumId, 1, this.coverUrl, ALBUM_PAGE_LIMIT);
      this.songs = this.toItems(result);
      this.page = 1;
      this.maxPage = result.maxPage;
      this.status = this.footerStatus();
    } catch (e) {
      this.songs = [];
      this.page = 0;
      this.maxPage = 0;
      this.status = `专辑歌曲加载失败：${(e as Error).message}`;
    } finally {
      this.loading = false;
    }
  }

  /** 列表滚到底 / 点尾部那一行：再拉一页（与歌手页同一套） */
  private async loadMore(): Promise<void> {
    if (this.loading || this.loadingMore || !this.hasMore()) {
      return;
    }
    this.loadingMore = true;
    try {
      const result: LxAlbumSongs = await getAlbumSongs(this.source, this.albumId, this.page + 1,
        this.coverUrl, ALBUM_PAGE_LIMIT);
      this.songs = this.songs.concat(this.toItems(result));
      this.page = this.page + 1;
      this.maxPage = result.maxPage;
    } catch (e) {
      // 拉下一页失败不该把已经看到的那几页清掉：只把原因挂在状态行上
      this.status = `加载更多失败：${(e as Error).message}`;
    } finally {
      this.loadingMore = false;
      this.status = this.footerStatus();
    }
  }

  private hasMore(): boolean {
    return this.page > 0 && this.page < this.maxPage;
  }

  private footerStatus(): string {
    if (this.loadingMore) {
      return '正在加载更多…';
    }
    if (this.hasMore()) {
      return '上拉加载更多';
    }
    return this.songs.length > 0 ? `共 ${this.songs.length} 首` : '';
  }

  /** 头部「播放全部」：整张专辑作为队列从第一首开始放 */
  private playAll(): void {
    if (this.songs.length === 0) {
      return;
    }
    void PlaySession.getInstance().setQueueAndPlay(this.songs, 0);
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  /**
   * 主操作：「播放全部」
   *
   * 与歌手页那颗同一个长相（红底反白 + 播放图标 + `C_ON_ACCENT`），
   * 这一页唯一的主按钮。没有歌时半透明但仍可点（点了走 playAll 的空判断）。
   */
  @Builder
  playAllButton() {
    Row({ space: 6 }) {
      IconGlyph({ symbol: I_PLAY, iconSize: 15, color: C_ON_ACCENT })
        .accessibilityLevel('no')
      Text('播放全部')
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(C_ON_ACCENT)
    }
    .height(38)
    .padding({ left: 18, right: 20 })
    .backgroundColor(C_RED)
    .borderRadius(19)
    .opacity(this.songs.length > 0 ? 1 : 0.45)
    .onClick(() => {
      this.playAll();
    })
    .accessibilityText('播放这张专辑的全部歌曲')
    .accessibilityLevel('yes')
  }

  /**
   * 头部：封面 + 专辑名 + 平台标签 / 曲目数 + 歌手 + 主操作行
   *
   * 左边缘压在同一条竖线上（封面、名字、统计、主按钮都从 16 起），
   * 与歌手页同一套版式。返回键不在这里 —— 由 HdsNavDestination 的标题栏提供。
   */
  @Builder
  header() {
    Column({ space: 12 }) {
      Row({ space: 16 }) {
        // 专辑封面是方的：给一个小圆角（与播放页封面的默认圆角同一个观感）
        CoverArt({
          url: this.coverUrl,
          name: this.albumName,
          boxSize: ALBUM_COVER,
          radius: 10,
        })
        Column({ space: 9 }) {
          Text(this.albumName.length > 0 ? this.albumName : '专辑')
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
            .fontColor(C_TEXT)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 8 }) {
            // 来源平台标签：同一张专辑在各平台的 id / 曲目都不一样，标出来才知道这批歌是谁家的
            Text(platformName(this.source))
              .fontSize(10.5)
              .fontColor(platformColor(this.source))
              .padding({ left: 5, right: 5, top: 1, bottom: 1 })
              .borderRadius(6)
              .backgroundColor(platformTint(this.source))
              .flexShrink(0)
            if (this.songs.length > 0) {
              Text(`共 ${this.songs.length} 首`)
                .fontSize(F_SUB)
                .fontColor(C_TEXT_SUB)
                .maxLines(1)
                .layoutWeight(1)
                .textAlign(TextAlign.Start)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          // 专辑歌手：点它进这位歌手的聚合页（多位的会先开「选择歌手」，与列表行同一个入口）
          if (this.artistName.length > 0) {
            SingerLink({
              singer: this.artistName,
              source: this.source,
              fontSize: 13,
              chevronSize: 11,
            })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      // 封面与右边那几块竖直居中：封面 96、右边名字最多两行，居中比顶对齐更稳
      .alignItems(VerticalAlign.Center)

      Row({ space: 10 }) {
        this.playAllButton()
        Blank()
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Divider().strokeWidth(0.6).color(C_DIVIDER)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 16, right: 16, top: this.topInset + 8, bottom: 8 })
  }

  /** 列表上方那行小标题：专辑歌曲 + 共 N 首 */
  @Builder
  sectionTitle() {
    Row({ space: 8 }) {
      Text('专辑歌曲')
        .fontSize(F_SECTION)
        .fontWeight(FontWeight.Bold)
        .fontColor(C_TEXT)
      Blank()
      Text(`共 ${this.songs.length} 首`)
        .fontSize(F_SUB)
        .fontColor(C_TEXT_WEAK)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 6 })
    .alignItems(VerticalAlign.Center)
  }

  build() {
    /**
     * 页内挂一条迷你播放条（MiniBarHost）：这一页是压在路由栈上的 NavDestination，
     * 会把壳层那条带迷你栏的 HdsTabs 整个盖住 —— 与歌手页 / 搜索页同一个外壳。
     */
    MiniBarHost({
      windowWidth: this.windowWidth,
      bottomInset: this.bottomInset,
      onOpenPlayer: this.onOpenPlayer,
      onOpenQueue: this.onOpenQueue,
    }) {
      Column() {
        this.header()

        if (!this.loading && this.songs.length > 0) {
          this.sectionTitle()
        }

        if (this.loading) {
          Column() {
            LoadingProgress().width(38).height(38).color(C_RED)
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.songs.length === 0) {
          Column() {
            EmptyState({
              text: '这张专辑没有可播放的歌',
              hint: this.status.length > 0 ? this.status : '换一个平台或换一张专辑试试。',
              topPadding: 48,
            })
          }
          .width('100%')
          .layoutWeight(1)
        } else {
          // SongListPane 自己是可滚动的懒加载列表，别再套 Scroll（嵌套滚动会打架）
          SongListPane({
            items: this.songs,
            currentId: this.currentId,
            emptyText: '',
            // 这一页的歌都来自同一张专辑，行上不必再标来源（平台已标在头部）
            showSource: false,
            showPlayingIcon: true,
            // 滚到底要停在悬浮迷你条上方：条高 + 与它的间距（与其它页同一口径）
            bottomInset: this.bottomInset + HDS_BAR_HEIGHT + 26,
            footerStatus: this.status,
            onReachEnd: () => {
              void this.loadMore();
            },
            onPick: (index: number) => {
              if (index < 0 || index >= this.songs.length) {
                return;
              }
              void PlaySession.getInstance().setQueueAndPlay(this.songs, index);
              this.toast(`已加入播放列表并开始解析：${this.songs[index].name}`);
            },
          })
            .layoutWeight(1)
            .width('100%')
        }
      }
      .width('100%')
      .height('100%')
      // 宽屏下与歌手页同口径限宽：这一页也是一列内容
      .constraintSize({ maxWidth: this.columns() > 1 ? CONTENT_MAX_WIDTH : LAYOUT_UNBOUNDED })
      .alignItems(HorizontalAlign.Start)
      .backgroundColor(C_BG)
    }
  }
}
