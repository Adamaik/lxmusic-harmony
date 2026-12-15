import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { BookEngine, K_BOOK_SOURCES_VERSION } from '../core/book/BookEngine';
import { BookShelf, K_BOOK_SHELF_VERSION, ShelvedBook } from '../core/book/BookShelf';
import { BookChapter, BookExploreCategory, BookHit, BookPlayPayload, BookSourceInfo,
  BOOK_QUALITY, BOOK_SOURCE } from '../core/book/BookTypes';
import { PlaySession, SongItem } from '../core/player/PlaySession';
import { C_BG, C_CARD, C_FILL_SOFT, C_RED, C_RED_TINT, C_TEXT, C_TEXT_SUB,
  F_SUB, R_PILL } from '../ui/Theme';
import { glassLight, immersiveMaterialFor, thinGlass } from '../ui/Glass';
import { K_MATERIAL_LEVEL } from '../core/settings/AppearanceSettings';
import { CapsuleSegment } from '../ui/CapsuleSegment';
import { I_BOOK, I_BOOKSHELF, I_CHEVRON_DOWN, I_PLAY, IconGlyph } from '../ui/Icons';
import { CoverArt, EmptyState, SectionTitle } from '../ui/Widgets';
import { TileCard } from '../ui/TileCard';
import { K_WINDOW_WIDTH, LAYOUT_UNBOUNDED } from '../ui/Layout';

const DOMAIN: number = 0x0001;
const TAG: string = 'ListenView';

/** 顶栏双段式最大宽度 */
const SEGMENT_MAX_WIDTH: number = 320;

/** 两个核心分页：书架 / 发现（搜索与书源已拆为独立二级页面） */
const PANE_SHELF: number = 0;
const PANE_DISCOVER: number = 1;

/** 分类卡片的高度 */
const CAT_CARD_H: number = 84;

/**
 * 听书主页（画报级书架 + 分类发现）
 *
 * 顶栏保持纯粹统一的双段胶囊「书架 / 发现」，搜索与书源管理由导航栏原生圆钮进入独立页面。
 */
@Component
export struct ListenView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @Prop safeTop: number = 0;
  @Prop safeBottom: number = 0;
  onOpenBook: (hit: BookHit) => void = () => {
  };
  onOpenSources: () => void = () => {
  };
  onOpenSearch: () => void = () => {
  };

  @StorageLink(K_MATERIAL_LEVEL) materialLevel: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink(K_BOOK_SHELF_VERSION) @Watch('onShelfVersionChanged') shelfVersion: number = 0;
  @StorageLink(K_BOOK_SOURCES_VERSION) @Watch('onSourcesVersionChanged') sourcesVersion: number = 0;

  @State pane: number = PANE_SHELF;
  @State sources: BookSourceInfo[] = [];
  @State shelf: ShelvedBook[] = [];

  /** 发现 */
  @State discoverSources: BookSourceInfo[] = [];
  @State categorySourceId: string = '';
  @State cats: BookExploreCategory[] = [];
  @State catIndex: number = -1;
  @State discoverBooks: BookHit[] = [];
  @State discoverLoading: boolean = false;
  @State discoverStatus: string = '';
  @State discoverError: string = '';
  @State discoverPage: number = 1;
  @State discoverMore: boolean = false;

  onShelfVersionChanged(): void {
    this.shelf = BookShelf.getInstance().list();
  }

  onSourcesVersionChanged(): void {
    this.refresh();
    if (this.pane === PANE_DISCOVER) {
      this.onDiscoverEnter();
    }
  }

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.Context;
    BookShelf.getInstance().init(context);
    this.refresh();
  }

  private refresh(): void {
    this.sources = BookEngine.getInstance().listSources();
    this.shelf = BookShelf.getInstance().list();
  }

  private gridColumns(): number {
    if (this.windowWidth >= 900) {
      return 6;
    }
    if (this.windowWidth >= 600) {
      return 4;
    }
    return 3;
  }

  private posterWidth(): number {
    const cols: number = this.gridColumns();
    const w: number = this.windowWidth > 0 ? this.windowWidth : 390;
    const totalPad: number = 32 + (cols - 1) * 12;
    return Math.max(88, Math.floor((w - totalPad) / cols));
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  // ------------------------------------------------------------ 续播与书架操作

  private playShelvedBook(item: ShelvedBook): void {
    if (item.chapters.length === 0) {
      this.onOpenBook(item.book);
      return;
    }
    const startIdx: number = item.lastChapter >= 0 && item.lastChapter < item.chapters.length
      ? item.lastChapter
      : 0;
    const songs: SongItem[] = [];
    for (let i = 0; i < item.chapters.length; i++) {
      const ch: BookChapter = item.chapters[i];
      const payload: BookPlayPayload = {
        sourceId: item.book.sourceId,
        bookName: item.book.name,
        bookUrl: item.book.bookUrl,
        chapterIndex: ch.index,
        chapterName: ch.name,
        chapterUrl: ch.url,
        coverUrl: item.book.coverUrl,
      };
      songs.push({
        id: `${BOOK_SOURCE}_${item.book.id}_${ch.index}`,
        name: ch.name,
        singer: item.book.name,
        coverUrl: item.book.coverUrl,
        art: false,
        source: BOOK_SOURCE,
        quality: BOOK_QUALITY,
        interval: ch.duration.length > 0 ? ch.duration : '--:--',
        musicInfoJson: JSON.stringify(payload),
      });
    }
    BookShelf.getInstance().updateProgress(item.book.id, startIdx);
    this.toast(`继续播放：${item.chapters[startIdx].name}`);
    void PlaySession.getInstance().setQueueAndPlay(songs, startIdx);
  }

  private confirmRemoveFromShelf(item: ShelvedBook): void {
    this.getUIContext().showAlertDialog({
      title: '移出书架',
      message: `确定将《${item.book.name}》从书架移出吗？`,
      autoCancel: true,
      buttons: [
        { value: '取消', action: () => { } },
        {
          value: '移出',
          fontColor: C_RED,
          action: () => {
            BookShelf.getInstance().remove(item.book.id);
            this.refresh();
            this.toast(`已移出《${item.book.name}》`);
          },
        },
      ],
    });
  }

  @Builder
  shelfItemMenu(item: ShelvedBook) {
    Menu() {
      MenuItem({ content: item.chapters.length > 0 ? '继续播放' : '打开详情' })
        .onClick(() => {
          this.playShelvedBook(item);
        })
      MenuItem({ content: '查看详情' })
        .onClick(() => {
          this.onOpenBook(item.book);
        })
      MenuItem({ content: '移出书架' })
        .onClick(() => {
          this.confirmRemoveFromShelf(item);
        })
    }
  }

  private shelfProgressRatio(item: ShelvedBook): number {
    if (item.chapters.length <= 0) {
      return 0;
    }
    const idx: number = item.lastChapter >= 0 && item.lastChapter < item.chapters.length
      ? item.lastChapter
      : 0;
    return (idx + 1) / item.chapters.length;
  }

  private shelfProgressLabel(item: ShelvedBook): string {
    if (item.chapters.length > 0) {
      return item.lastChapter > 0
        ? `第 ${item.lastChapter + 1}/${item.chapters.length} 集`
        : `共 ${item.chapters.length} 集`;
    }
    return item.book.author.length > 0 ? item.book.author : item.book.sourceName;
  }

  private heroSubtitle(item: ShelvedBook): string {
    const parts: string[] = [];
    if (item.book.author.length > 0) {
      parts.push(item.book.author);
    }
    parts.push(this.shelfProgressLabel(item));
    return parts.join(' · ');
  }

  // ------------------------------------------------------------ 发现

  private explorableSources(): BookSourceInfo[] {
    return this.sources.filter((s: BookSourceInfo) => s.canExplore);
  }

  private onDiscoverEnter(): void {
    this.discoverSources = this.explorableSources();
    if (this.discoverSources.length === 0) {
      this.categorySourceId = '';
      this.cats = [];
      this.catIndex = -1;
      this.discoverBooks = [];
      this.discoverStatus = '';
      this.discoverError = '';
      return;
    }
    let keep: boolean = false;
    for (const s of this.discoverSources) {
      if (s.id === this.categorySourceId && this.cats.length > 0) {
        keep = true;
        break;
      }
    }
    if (keep) {
      return;
    }
    this.switchSource(this.discoverSources[0].id);
  }

  private switchSource(sourceId: string): void {
    this.categorySourceId = sourceId;
    this.catIndex = -1;
    this.cats = [];
    this.discoverBooks = [];
    this.discoverPage = 1;
    this.discoverMore = false;
    this.discoverStatus = '';
    this.discoverError = '';
    try {
      this.cats = BookEngine.getInstance().exploreCategories(sourceId);
    } catch (e) {
      this.discoverError = `读不到这个书源的发现分类：${(e as Error).message}`;
      return;
    }
    if (this.cats.length === 0) {
      this.discoverError = '这个书源的发现规则不是静态分类表（可能是 @js 动态生成的），发现页暂时用不了它。';
      return;
    }
    void this.loadCategory(0, 1);
  }

  private async loadCategory(index: number, page: number): Promise<void> {
    if (index < 0 || index >= this.cats.length) {
      return;
    }
    const cat: BookExploreCategory = this.cats[index];
    const first: boolean = page <= 1;
    this.catIndex = index;
    this.discoverLoading = true;
    this.discoverError = '';
    if (first) {
      this.discoverBooks = [];
      this.discoverPage = 1;
    }
    this.discoverStatus = `正在加载「${cat.title}」…`;
    try {
      const hits: BookHit[] =
        await BookEngine.getInstance().explore(this.categorySourceId, cat.url, page);
      const fresh: BookHit[] = this.dedupe(hits, first ? [] : this.discoverBooks);
      this.discoverBooks = first ? fresh : this.discoverBooks.concat(fresh);
      this.discoverPage = page;
      this.discoverMore = fresh.length > 0 && cat.url.indexOf('{{page}}') >= 0;
      if (this.discoverBooks.length === 0) {
        this.discoverStatus = '';
      } else if (!first && fresh.length === 0) {
        this.discoverStatus = `已加载全部 ${this.discoverBooks.length} 本`;
      } else {
        this.discoverStatus = this.discoverMore
          ? `共 ${this.discoverBooks.length} 本`
          : `共 ${this.discoverBooks.length} 本（已全部加载）`;
      }
    } catch (e) {
      this.discoverError = `「${cat.title}」没加载出来：${(e as Error).message}`;
      this.discoverMore = false;
      this.discoverStatus = '';
      hilog.warn(DOMAIN, TAG, 'explore failed on %{public}s: %{public}s',
        this.categorySourceId, (e as Error).message);
    } finally {
      this.discoverLoading = false;
    }
  }

  private dedupe(incoming: BookHit[], existing: BookHit[]): BookHit[] {
    const seen: Set<string> = new Set();
    for (const hit of existing) {
      seen.add(hit.id);
    }
    const out: BookHit[] = [];
    for (const hit of incoming) {
      if (seen.has(hit.id)) {
        continue;
      }
      seen.add(hit.id);
      out.push(hit);
    }
    return out;
  }

  // ------------------------------------------------------------ 书架画报卡与网格

  @Builder
  continueHeroCard(item: ShelvedBook) {
    Stack({ alignContent: Alignment.Center }) {
      if (item.book.coverUrl.length > 0) {
        Image(item.book.coverUrl)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .blur(50)
      }
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({ angle: 180, colors: [['#88000000', 0.0], ['#CC000000', 1.0]] })

      Row({ space: 14 }) {
        Stack() {
          CoverArt({
            url: item.book.coverUrl,
            name: item.book.name,
            boxSize: 86,
            radius: 12,
            fill: true,
          })
        }
        .width(86)
        .height(114)
        .borderRadius(12)
        .clip(true)

        Column({ space: 6 }) {
          Text('继续收听')
            .fontSize(11.5)
            .fontWeight(FontWeight.Medium)
            .fontColor('#B3FFFFFF')
            .width('100%')
            .textAlign(TextAlign.Start)

          Text(item.book.name)
            .fontSize(17.5)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)

          Text(this.heroSubtitle(item))
            .fontSize(12.5)
            .fontColor('#CCFFFFFF')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)

          if (item.chapters.length > 0) {
            Row() {
              Column()
                .width(`${Math.min(100, Math.max(4, Math.round(this.shelfProgressRatio(item) * 100)))}%`)
                .height(3)
                .borderRadius(1.5)
                .backgroundColor(Color.White)
            }
            .width('100%')
            .height(3)
            .borderRadius(1.5)
            .backgroundColor('#33FFFFFF')
            .margin({ top: 2 })
          }

          Row({ space: 6 }) {
            IconGlyph({ symbol: I_PLAY, iconSize: 13, color: Color.Black })
              .accessibilityLevel('no')
            Text(item.chapters.length > 0 ? '继续播放' : '打开详情')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.Black)
          }
          .padding({ left: 14, right: 16, top: 7, bottom: 7 })
          .backgroundColor(Color.White)
          .borderRadius(R_PILL)
          .margin({ top: 4 })
          .onClick(() => {
            this.playShelvedBook(item);
          })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding(14)
    }
    .width('100%')
    .height(146)
    .borderRadius(20)
    .clip(true)
    .backgroundColor('#1C1C1E')
    .onClick(() => {
      this.onOpenBook(item.book);
    })
    .bindContextMenu(this.shelfItemMenu(item), ResponseType.LongPress)
  }

  @Builder
  shelfPosterCard(item: ShelvedBook) {
    Column({ space: 6 }) {
      Stack({ alignContent: Alignment.Bottom }) {
        CoverArt({
          url: item.book.coverUrl,
          name: item.book.name,
          boxSize: this.posterWidth(),
          radius: 12,
          fill: true,
        })
        if (item.chapters.length > 0) {
          Column()
            .width('100%')
            .height(28)
            .linearGradient({ angle: 180, colors: [['#00000000', 0.0], ['#99000000', 1.0]] })
          Row() {
            Column()
              .width(`${Math.min(100, Math.max(4, Math.round(this.shelfProgressRatio(item) * 100)))}%`)
              .height(3)
              .borderRadius(1.5)
              .backgroundColor(C_RED)
          }
          .width('100%')
          .height(3)
          .backgroundColor('#4DFFFFFF')
        }
      }
      .width('100%')
      .aspectRatio(0.75)
      .borderRadius(12)
      .clip(true)

      Text(item.book.name)
        .fontSize(13.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(C_TEXT)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .textAlign(TextAlign.Start)

      Text(this.shelfProgressLabel(item))
        .fontSize(11.5)
        .fontColor(C_TEXT_SUB)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .onClick(() => {
      this.onOpenBook(item.book);
    })
    .bindContextMenu(this.shelfItemMenu(item), ResponseType.LongPress)
  }

  @Builder
  shelfPane() {
    if (this.shelf.length === 0) {
      Column({ space: 18 }) {
        EmptyState({
          icon: I_BOOKSHELF,
          text: '书架还是空的',
          hint: this.sources.length === 0
            ? '点右上角导入按钮添加阅读（Legado）书源，即可浏览分类、搜索并加入书架。'
            : '去「发现」逛逛分类，或点右上角搜索喜欢的有声书加入书架。',
          topPadding: 56,
        })
        if (this.sources.length === 0) {
          Button('导入书源')
            .type(ButtonType.Capsule)
            .height(40)
            .padding({ left: 24, right: 24 })
            .backgroundColor(C_RED)
            .fontColor(Color.White)
            .fontSize(14.5)
            .onClick(() => {
              this.onOpenSources();
            })
        } else {
          Row({ space: 12 }) {
            Button('去发现')
              .type(ButtonType.Capsule)
              .height(38)
              .padding({ left: 20, right: 20 })
              .backgroundColor(C_RED)
              .fontColor(Color.White)
              .fontSize(14)
              .onClick(() => {
                this.pane = PANE_DISCOVER;
                this.onDiscoverEnter();
              })
            Button('去搜索')
              .type(ButtonType.Capsule)
              .height(38)
              .padding({ left: 20, right: 20 })
              .backgroundColor(C_CARD)
              .fontColor(C_TEXT)
              .fontSize(14)
              .onClick(() => {
                this.onOpenSearch();
              })
          }
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
    } else {
      Scroll() {
        Column({ space: 16 }) {
          this.continueHeroCard(this.shelf[0])

          if (this.shelf.length > 1) {
            SectionTitle({ text: `全部书架（${this.shelf.length}）` })

            Grid() {
              ForEach(this.shelf.slice(1), (item: ShelvedBook) => {
                GridItem() {
                  this.shelfPosterCard(item)
                }
              }, (item: ShelvedBook) => `${item.book.id}_${item.lastChapter}_${item.chapters.length}`)
            }
            .columnsTemplate(Array.from<number, string>({ length: this.gridColumns() }, () => '1fr').join(' '))
            .columnsGap(12)
            .rowsGap(16)
            .width('100%')
          }

          Column().height(this.bottomInset + 96)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
    }
  }

  // ------------------------------------------------------------ 发现画报网格

  @Builder
  posterSkeletonGrid() {
    Row({ space: 12 }) {
      ForEach([0, 1, 2], (idx: number) => {
        Column({ space: 6 }) {
          Column()
            .width('100%')
            .aspectRatio(0.75)
            .borderRadius(12)
            .backgroundColor(C_FILL_SOFT)
          Column()
            .width('82%')
            .height(13)
            .borderRadius(4)
            .backgroundColor(C_FILL_SOFT)
          Column()
            .width('56%')
            .height(11)
            .borderRadius(4)
            .backgroundColor(C_FILL_SOFT)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }, (idx: number) => `disc_skel_${idx}`)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 4 })
  }

  @Builder
  discoverPane() {
    if (this.discoverSources.length === 0) {
      Column({ space: 18 }) {
        EmptyState({
          icon: I_BOOK,
          text: '没有可发现的分类',
          hint: this.sources.length === 0
            ? '先导入一个听书书源，这里就会按分类推书。'
            : '已导入的书源都没有发现（exploreUrl）规则，可以点右上角放大镜按书名搜索。',
          topPadding: 56,
        })
        if (this.sources.length === 0) {
          Button('导入书源')
            .type(ButtonType.Capsule)
            .height(40)
            .padding({ left: 24, right: 24 })
            .backgroundColor(C_RED)
            .fontColor(Color.White)
            .fontSize(14.5)
            .onClick(() => {
              this.onOpenSources();
            })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
    } else {
      Column() {
        Row({ space: 8 }) {
          SectionTitle({ text: '分类' })
          Blank()
          if (this.discoverSources.length > 1) {
            this.discoverSourcePill()
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 10 })

        if (this.cats.length > 0) {
          List({ space: 10 }) {
            ForEach(this.cats, (cat: BookExploreCategory, index: number) => {
              ListItem() {
                TileCard({
                  title: cat.title,
                  coverUrl: '',
                  cardWidth: this.catCardWidth(),
                  cardHeight: CAT_CARD_H,
                  radius: 18,
                  selected: this.catIndex === index,
                  onTap: () => {
                    void this.loadCategory(index, 1);
                  },
                })
              }
            }, (cat: BookExploreCategory, index: number) =>
              `${index}_${cat.title}_${this.catIndex === index ? 'on' : 'off'}`)
          }
          .scrollBar(BarState.Off)
          .listDirection(Axis.Horizontal)
          .width('100%')
          .height(CAT_CARD_H)
          .padding({ left: 16, right: 16 })
        }

        Row({ space: 8 }) {
          SectionTitle({ text: '书单' })
          Blank()
          if (this.discoverStatus.length > 0) {
            Text(this.discoverStatus)
              .fontSize(F_SUB)
              .fontColor(C_TEXT_SUB)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: this.cats.length > 0 ? 18 : 4, bottom: 8 })

        if (this.cats.length === 0) {
          EmptyState({
            icon: I_BOOK,
            text: '这个书源没有可用的分类',
            hint: this.discoverError.length > 0 ? this.discoverError : '换个书源看看。',
            topPadding: 40,
          })
        } else if (this.discoverLoading && this.discoverBooks.length === 0) {
          this.posterSkeletonGrid()
        } else if (this.discoverBooks.length === 0 && this.discoverError.length > 0) {
          Column({ space: 10 }) {
            Text(this.discoverError)
              .fontSize(13.5)
              .fontColor(C_TEXT_SUB)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.Center)
              .padding({ left: 26, right: 26 })
            Text('点击重试')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(C_RED)
              .padding({ left: 18, right: 18, top: 8, bottom: 8 })
              .borderRadius(18)
              .backgroundColor(C_RED_TINT)
              .onClick(() => {
                void this.loadCategory(this.catIndex, 1);
              })
          }
          .width('100%')
          .padding({ top: 36, bottom: 20 })
        } else if (this.discoverBooks.length === 0) {
          EmptyState({
            icon: I_BOOK,
            text: '这个分类没有书',
            hint: '换个分类看看，或者点右上角放大镜按书名搜索。',
            topPadding: 40,
          })
        } else {
          Grid() {
            ForEach(this.discoverBooks, (hit: BookHit) => {
              GridItem() {
                Column({ space: 6 }) {
                  Stack() {
                    CoverArt({
                      url: hit.coverUrl,
                      name: hit.name,
                      boxSize: this.posterWidth(),
                      radius: 12,
                      fill: true,
                    })
                  }
                  .width('100%')
                  .aspectRatio(0.75)
                  .borderRadius(12)
                  .clip(true)

                  Text(hit.name)
                    .fontSize(13.5)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(C_TEXT)
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                    .textAlign(TextAlign.Start)

                  Text(hit.author.length > 0 ? hit.author : hit.sourceName)
                    .fontSize(11.5)
                    .fontColor(C_TEXT_SUB)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                    .textAlign(TextAlign.Start)
                }
                .width('100%')
                .onClick(() => {
                  this.onOpenBook(hit);
                })
              }
            }, (hit: BookHit) => hit.id)

            if (this.discoverLoading) {
              GridItem() {
                Row({ space: 8 }) {
                  LoadingProgress().width(20).height(20).color(C_RED)
                  Text('正在加载更多…')
                    .fontSize(F_SUB)
                    .fontColor(C_TEXT_SUB)
                }
                .width('100%')
                .justifyContent(FlexAlign.Center)
                .padding({ top: 10, bottom: 10 })
              }
            }

            GridItem() {
              Column().height(this.bottomInset + 96)
            }
          }
          .columnsTemplate(Array.from<number, string>({ length: this.gridColumns() }, () => '1fr').join(' '))
          .columnsGap(12)
          .rowsGap(16)
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .padding({ left: 16, right: 16 })
          .onReachEnd(() => {
            if (this.discoverMore && !this.discoverLoading) {
              void this.loadCategory(this.catIndex, this.discoverPage + 1);
            }
          })
        }
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
  }

  @Builder
  discoverSourcePill() {
    Row({ space: 3 }) {
      Text(this.discoverSourceName())
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(C_TEXT)
        .maxLines(1)
      IconGlyph({ symbol: I_CHEVRON_DOWN, iconSize: 13, color: C_TEXT_SUB })
        .accessibilityLevel('no')
    }
    .height(30)
    .padding({ left: 12, right: 8 })
    .attributeModifier(thinGlass(15, false, '', this.materialLevel))
    .systemMaterial(immersiveMaterialFor(this.materialLevel))
    .visualEffect(glassLight())
    .bindMenu(this.discoverSourceMenu())
    .accessibilityText(`发现来源：${this.discoverSourceName()}，点按切换`)
    .accessibilityLevel('yes')
  }

  private discoverSourceName(): string {
    for (const s of this.discoverSources) {
      if (s.id === this.categorySourceId) {
        return s.name;
      }
    }
    return this.discoverSources.length > 0 ? this.discoverSources[0].name : '';
  }

  @Builder
  discoverSourceMenu() {
    Menu() {
      ForEach(this.discoverSources, (info: BookSourceInfo) => {
        MenuItem({ content: info.name })
          .onClick(() => {
            if (info.id !== this.categorySourceId) {
              this.switchSource(info.id);
            }
          })
      }, (info: BookSourceInfo) => info.id)
    }
  }

  private catCardWidth(): number {
    return this.gridColumns() > 3 ? 132 : 118;
  }

  build() {
    Column() {
      Row() {
        CapsuleSegment({
          labels: ['书架', '发现'],
          selectedIndex: this.pane,
          compact: false,
          onSelect: (index: number) => {
            this.pane = index;
            if (index === PANE_SHELF) {
              this.refresh();
            } else if (index === PANE_DISCOVER) {
              this.refresh();
              this.onDiscoverEnter();
            }
          },
        })
      }
      .width('100%')
      .constraintSize({ maxWidth: this.gridColumns() > 3 ? SEGMENT_MAX_WIDTH : LAYOUT_UNBOUNDED })
      .padding({ left: 16, right: 16, top: 6, bottom: 10 })

      if (this.pane === PANE_SHELF) {
        this.shelfPane()
      } else {
        this.discoverPane()
      }
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ top: this.topInset })
    .backgroundColor(C_BG)
  }
}
