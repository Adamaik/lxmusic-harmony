import { hilog } from '@kit.PerformanceAnalysisKit';

import { BookEngine } from '../core/book/BookEngine';
import { BookShelf, ShelvedBook } from '../core/book/BookShelf';
import { BookPlaySettings, BOOK_SKIP_MAX_SEC, BOOK_SPEED_CHOICES, bookSpeedText,
  K_BOOK_SKIP_INTRO, K_BOOK_SKIP_OUTRO, K_BOOK_SPEED } from '../core/book/BookPlaySettings';
import { BookChapter, BookDetail, BookHit, BookPlayPayload, BOOK_QUALITY, BOOK_SOURCE,
  parseBookPayload } from '../core/book/BookTypes';
import { DownloadManager, DownloadItem } from '../core/download/DownloadManager';
import { PlaySession, SongItem } from '../core/player/PlaySession';
import { C_BG, C_CARD, C_DIVIDER, C_FILL_SOFT, C_ICON, C_RED, C_RED_TINT, C_TEXT, C_TEXT_SUB,
  C_TEXT_WEAK, F_ITEM, F_SECTION, F_SUB, R_CARD, R_COVER, R_PILL } from '../ui/Theme';
import { I_CLOCK, I_DOC, I_DOWNLOAD, I_HEART, I_HEART_FILLED, I_PLAY, I_REFRESH, I_SORT,
  I_VOLUME, IconGlyph } from '../ui/Icons';
import { CoverArt, EmptyState, SectionTitle } from '../ui/Widgets';
import { contentColumnsFor } from '../ui/Layout';

const DOMAIN: number = 0x0001;
const TAG: string = 'BookDetailView';

/** 长书分段选集：每段最多 100 集 */
const CHUNK_SIZE: number = 100;

/** 跳过片头 / 片尾常用快捷秒数 */
const SKIP_PRESETS: number[] = [0, 15, 30, 45, 60];

/**
 * 书籍详情页（听书）
 *
 * 现代化改造：
 * - 沉浸式柔光氛围头图 + 主次分明的操作区（唯一主 CTA 播放 + 书架/下载/刷新圆形按钮）
 * - 可展开/收起的简介卡片 + 跳过片头/片尾快捷秒数预设
 * - 目录正/倒序切换、千集长书 100 集分段选集、定位当前集
 */
@Component
export struct BookDetailView {
  @Prop book: BookHit;
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @Prop windowWidth: number = 0;
  onOpenPlayer: () => void = () => {
  };
  onOpenQueue: () => void = () => {
  };

  @StorageLink('ps_current_id') @Watch('onCurrentChanged') currentId: string = '';

  onCurrentChanged(): void {
    this.syncPlaying();
  }

  @State detail: BookDetail | null = null;
  @State chapters: BookChapter[] = [];
  @State loading: boolean = true;
  @State status: string = '';
  @State onShelf: boolean = false;
  @State lastChapter: number = 0;
  @State playingIndex: number = -1;

  /** 简介展开/收起 & 目录正倒序 & 分段选集 */
  @State introExpanded: boolean = false;
  @State reversed: boolean = false;
  @State chunkIndex: number = 0;

  @StorageLink(K_BOOK_SPEED) speed: number = 1;
  @StorageLink(K_BOOK_SKIP_INTRO) skipIntro: number = 0;
  @StorageLink(K_BOOK_SKIP_OUTRO) skipOutro: number = 0;
  @State speedOpen: boolean = false;
  @State @Watch('onSkipOpenChanged') skipOpen: boolean = false;
  @State introSecText: string = '';
  @State outroSecText: string = '';

  private listScroller: Scroller = new Scroller();

  onSkipOpenChanged(): void {
    if (!this.skipOpen) {
      this.commitIntro();
      this.commitOutro();
    }
  }

  aboutToAppear(): void {
    const shelved: ShelvedBook | null = BookShelf.getInstance().find(this.book.id);
    if (shelved !== null) {
      this.onShelf = true;
      this.lastChapter = shelved.lastChapter;
      this.detail = {
        name: shelved.book.name,
        author: shelved.book.author,
        coverUrl: shelved.book.coverUrl,
        intro: shelved.book.intro,
        kind: shelved.book.kind,
        status: shelved.book.status,
        wordCount: shelved.book.wordCount,
        tocUrl: '',
      };
      if (shelved.chapters.length > 0) {
        this.chapters = shelved.chapters;
        this.loading = false;
        this.status = `共 ${shelved.chapters.length} 集`;
        this.syncPlaying();
        this.focusChunkFor(this.targetFocusIndex());
        return;
      }
    }
    void this.load();
  }

  private async load(): Promise<void> {
    this.loading = true;
    this.status = '正在读取目录…';
    try {
      const info: BookDetail = await BookEngine.getInstance().bookInfo(this.book.sourceId, this.book);
      this.detail = info;
      const list: BookChapter[] = await BookEngine.getInstance().toc(this.book.sourceId, this.book, info.tocUrl);
      this.chapters = list;
      if (list.length === 0) {
        this.status = '没有读到目录（规则可能失效或需要登录）';
      } else {
        this.status = `共 ${list.length} 集`;
      }
      if (this.onShelf) {
        BookShelf.getInstance().updateToc(this.book.id, list);
      }
      this.syncPlaying();
      this.focusChunkFor(this.targetFocusIndex());
    } catch (e) {
      this.status = `打开失败：${(e as Error).message}`;
      hilog.error(DOMAIN, TAG, 'open book failed: %{public}s', (e as Error).message);
    } finally {
      this.loading = false;
    }
  }

  private syncPlaying(): void {
    const payload: BookPlayPayload | null = parseBookPayload(this.currentId);
    if (payload === null || payload.sourceId !== this.book.sourceId || payload.bookUrl !== this.book.bookUrl) {
      this.playingIndex = -1;
      return;
    }
    this.playingIndex = payload.chapterIndex;
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  private displayName(): string {
    const detail = this.detail;
    if (detail !== null && detail.name.length > 0) {
      return detail.name;
    }
    return this.book.name;
  }

  private coverImageUrl(): string {
    const detail = this.detail;
    if (detail !== null && detail.coverUrl.length > 0) {
      return detail.coverUrl;
    }
    return this.book.coverUrl;
  }

  private authorLine(): string {
    const detail = this.detail;
    const parts: string[] = [];
    const author: string = detail !== null && detail.author.length > 0 ? detail.author : this.book.author;
    if (author.length > 0) {
      parts.push(author);
    }
    const kind: string = detail !== null && detail.kind.length > 0 ? detail.kind : this.book.kind;
    if (kind.length > 0) {
      parts.push(kind);
    }
    const status: string = detail !== null && detail.status.length > 0 ? detail.status : this.book.status;
    if (status.length > 0) {
      parts.push(status);
    }
    parts.push(this.book.sourceName);
    return parts.join(' · ');
  }

  private introText(): string {
    const detail = this.detail;
    return detail !== null && detail.intro.length > 0 ? detail.intro : this.book.intro;
  }

  private toggleShelf(): void {
    if (this.onShelf) {
      BookShelf.getInstance().remove(this.book.id);
      this.onShelf = false;
      this.toast('已移出书架');
      return;
    }
    BookShelf.getInstance().add(this.book, this.chapters);
    this.onShelf = true;
    this.toast(`已加入书架（${this.chapters.length} 集）`);
  }

  private playFrom(index: number): void {
    if (index < 0 || index >= this.chapters.length) {
      return;
    }
    const items: SongItem[] = [];
    for (let i = 0; i < this.chapters.length; i++) {
      items.push(this.toSongItem(this.chapters[i]));
    }
    this.playingIndex = index;
    if (this.onShelf) {
      BookShelf.getInstance().updateProgress(this.book.id, index);
      this.lastChapter = index;
    }
    const chapter: BookChapter = this.chapters[index];
    this.toast(`正在解析：${chapter.name}`);
    void PlaySession.getInstance().setQueueAndPlay(items, index);
  }

  private toSongItem(chapter: BookChapter): SongItem {
    const payload: BookPlayPayload = {
      sourceId: this.book.sourceId,
      bookName: this.displayName(),
      bookUrl: this.book.bookUrl,
      chapterIndex: chapter.index,
      chapterName: chapter.name,
      chapterUrl: chapter.url,
      coverUrl: this.coverImageUrl(),
    };
    return {
      id: `${BOOK_SOURCE}_${this.book.id}_${chapter.index}`,
      name: chapter.name,
      singer: this.displayName(),
      coverUrl: this.coverImageUrl(),
      art: false,
      source: BOOK_SOURCE,
      quality: BOOK_QUALITY,
      interval: chapter.duration.length > 0 ? chapter.duration : '--:--',
      musicInfoJson: JSON.stringify(payload),
    };
  }

  // ------------------------------------------------------------ 目录分段与定位

  private orderedChapters(): BookChapter[] {
    return this.reversed ? this.chapters.slice().reverse() : this.chapters;
  }

  private chunkCount(): number {
    if (this.chapters.length <= CHUNK_SIZE) {
      return 1;
    }
    return Math.ceil(this.chapters.length / CHUNK_SIZE);
  }

  private visibleChapters(): BookChapter[] {
    const all: BookChapter[] = this.orderedChapters();
    if (all.length <= CHUNK_SIZE) {
      return all;
    }
    const safeChunk: number = Math.min(Math.max(0, this.chunkIndex), this.chunkCount() - 1);
    const start: number = safeChunk * CHUNK_SIZE;
    return all.slice(start, start + CHUNK_SIZE);
  }

  private chunkLabel(idx: number): string {
    const total: number = this.chapters.length;
    const startOffset: number = idx * CHUNK_SIZE;
    const endOffset: number = Math.min(total - 1, startOffset + CHUNK_SIZE - 1);
    if (!this.reversed) {
      return `${startOffset + 1}-${endOffset + 1}`;
    }
    const high: number = total - startOffset;
    const low: number = total - endOffset;
    return `${high}-${low}`;
  }

  private targetFocusIndex(): number {
    if (this.playingIndex >= 0 && this.playingIndex < this.chapters.length) {
      return this.playingIndex;
    }
    if (this.lastChapter > 0 && this.lastChapter < this.chapters.length) {
      return this.lastChapter;
    }
    return -1;
  }

  private focusChunkFor(chapterIdx: number): void {
    if (chapterIdx < 0 || this.chapters.length <= CHUNK_SIZE) {
      this.chunkIndex = 0;
      return;
    }
    const posInOrdered: number = this.reversed
      ? (this.chapters.length - 1 - chapterIdx)
      : chapterIdx;
    this.chunkIndex = Math.floor(posInOrdered / CHUNK_SIZE);
  }

  private locateCurrentChapter(): void {
    const target: number = this.targetFocusIndex();
    if (target < 0) {
      return;
    }
    this.focusChunkFor(target);
    const visible: BookChapter[] = this.visibleChapters();
    const localIdx: number = visible.findIndex((c: BookChapter) => c.index === target);
    if (localIdx >= 0) {
      this.listScroller.scrollToIndex(localIdx, true, ScrollAlign.CENTER);
    }
  }

  private toggleOrder(): void {
    this.reversed = !this.reversed;
    const target: number = this.targetFocusIndex();
    if (target >= 0) {
      this.focusChunkFor(target);
    } else {
      this.chunkIndex = 0;
    }
  }

  // ------------------------------------------------------------ 下载

  private downloadChapter(chapter: BookChapter): void {
    const manager = DownloadManager.getInstance();
    if (!manager.isReady()) {
      this.toast('下载管理还没准备好，稍后再试');
      return;
    }
    const item: SongItem = this.toSongItem(chapter);
    const state: DownloadItem | null = manager.stateOf(item.id);
    if (state !== null && state.status === 'done') {
      this.toast(`「${chapter.name}」已经下载过了`);
      return;
    }
    if (state !== null && (state.status === 'waiting' || state.status === 'downloading')) {
      this.toast(`「${chapter.name}」正在下载中`);
      return;
    }
    this.toast(manager.enqueue(item) !== null
      ? `已加入下载：${chapter.name}`
      : `「${chapter.name}」没法下载（缺书籍信息）`);
  }

  private removeDownload(chapter: BookChapter): void {
    DownloadManager.getInstance().remove(this.toSongItem(chapter).id);
    this.toast(`已删除下载：${chapter.name}`);
  }

  private downloadAll(): void {
    if (this.chapters.length === 0) {
      this.toast('目录还没读到，稍后再试');
      return;
    }
    const count: number = this.chapters.length;
    this.getUIContext().showAlertDialog({
      title: '下载整本',
      message: `确定要下载《${this.displayName()}》的全部 ${count} 集吗？` +
        `有声书是一集一集解析的，会慢一些；进度在「我的 - 下载管理」里看。`,
      autoCancel: true,
      buttons: [
        { value: '取消', action: () => { } },
        {
          value: '下载',
          fontColor: C_RED,
          action: () => {
            this.enqueueAllChapters();
          },
        },
      ],
    });
  }

  private enqueueAllChapters(): void {
    const songs: SongItem[] = [];
    for (const chapter of this.chapters) {
      songs.push(this.toSongItem(chapter));
    }
    const added: number = DownloadManager.getInstance().enqueueMany(songs);
    this.toast(added > 0
      ? `已加入下载 ${added} 集（共 ${this.chapters.length} 集）`
      : '整本都已经在下载列表里了');
  }

  @Builder
  chapterMenu(chapter: BookChapter) {
    Menu() {
      MenuItem({ content: '下载本集' })
        .onClick(() => {
          this.downloadChapter(chapter);
        })
      if (this.isDownloaded(chapter)) {
        MenuItem({ content: '删除下载' })
          .onClick(() => {
            this.removeDownload(chapter);
          })
      }
    }
  }

  private isDownloaded(chapter: BookChapter): boolean {
    const state: DownloadItem | null =
      DownloadManager.getInstance().stateOf(this.toSongItem(chapter).id);
    return state !== null && state.status === 'done';
  }

  // ------------------------------------------------------------ 倍速与跳过片头片尾

  private pickSpeed(rate: number): void {
    PlaySession.getInstance().setBookPlaybackSpeed(rate);
    this.speedOpen = false;
  }

  private skipSummary(): string {
    if (this.skipIntro <= 0 && this.skipOutro <= 0) {
      return '跳过片头片尾';
    }
    const parts: string[] = [];
    if (this.skipIntro > 0) {
      parts.push(`片头 ${this.skipIntro}s`);
    }
    if (this.skipOutro > 0) {
      parts.push(`片尾 ${this.skipOutro}s`);
    }
    return parts.join(' · ');
  }

  private openSkipSheet(): void {
    this.introSecText = `${this.skipIntro}`;
    this.outroSecText = `${this.skipOutro}`;
    this.skipOpen = true;
  }

  private secondsOf(text: string): number {
    const trimmed: string = text.trim();
    if (trimmed.length === 0) {
      return 0;
    }
    const value: number = Number.parseInt(trimmed, 10);
    if (Number.isNaN(value) || value <= 0) {
      return 0;
    }
    return value > BOOK_SKIP_MAX_SEC ? BOOK_SKIP_MAX_SEC : value;
  }

  private onIntroInput(value: string): void {
    this.introSecText = value;
  }

  private onOutroInput(value: string): void {
    this.outroSecText = value;
  }

  private commitIntro(): void {
    const sec: number = this.secondsOf(this.introSecText);
    BookPlaySettings.getInstance().setSkipIntroSec(sec);
    this.introSecText = `${sec}`;
  }

  private commitOutro(): void {
    const sec: number = this.secondsOf(this.outroSecText);
    BookPlaySettings.getInstance().setSkipOutroSec(sec);
    this.outroSecText = `${sec}`;
  }

  private applyIntroPreset(sec: number): void {
    BookPlaySettings.getInstance().setSkipIntroSec(sec);
    this.introSecText = `${sec}`;
  }

  private applyOutroPreset(sec: number): void {
    BookPlaySettings.getInstance().setSkipOutroSec(sec);
    this.outroSecText = `${sec}`;
  }

  @Builder
  playOptionsRow() {
    Row({ space: 8 }) {
      Text(`倍速 ${bookSpeedText(this.speed)}`)
        .fontSize(F_SUB)
        .fontWeight(FontWeight.Medium)
        .fontColor(C_RED)
        .padding({ left: 13, right: 13, top: 7, bottom: 7 })
        .backgroundColor(C_RED_TINT)
        .borderRadius(R_PILL)
        .onClick(() => {
          this.speedOpen = true;
        })
        .accessibilityText(`听书倍速，当前 ${bookSpeedText(this.speed)}`)

      Text(this.skipSummary())
        .fontSize(F_SUB)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.skipIntro > 0 || this.skipOutro > 0 ? C_RED : C_TEXT_SUB)
        .padding({ left: 13, right: 13, top: 7, bottom: 7 })
        .backgroundColor(this.skipIntro > 0 || this.skipOutro > 0 ? C_RED_TINT : C_CARD)
        .borderRadius(R_PILL)
        .onClick(() => {
          this.openSkipSheet();
        })
        .accessibilityText(`跳过片头片尾，当前 ${this.skipSummary()}`)
    }
    .width('100%')
  }

  @Builder
  speedSheet() {
    Column({ space: 14 }) {
      Text('只影响听书，音乐播放始终保持原速。')
        .fontSize(F_SUB)
        .fontColor(C_TEXT_SUB)
        .width('100%')
        .textAlign(TextAlign.Start)

      Row({ space: 10 }) {
        this.speedChip(BOOK_SPEED_CHOICES[0])
        this.speedChip(BOOK_SPEED_CHOICES[1])
        this.speedChip(BOOK_SPEED_CHOICES[2])
      }
      .width('100%')

      Row({ space: 10 }) {
        this.speedChip(BOOK_SPEED_CHOICES[3])
        this.speedChip(BOOK_SPEED_CHOICES[4])
        this.speedChip(BOOK_SPEED_CHOICES[5])
      }
      .width('100%')

      Text('选好立刻生效，下次进来还是这一档。')
        .fontSize(F_SUB - 1)
        .fontColor(C_TEXT_WEAK)
        .width('100%')
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 16 })
  }

  @Builder
  speedChip(rate: number) {
    Text(bookSpeedText(rate))
      .fontSize(F_ITEM)
      .fontColor(this.speed === rate ? C_RED : C_TEXT)
      .height(44)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.speed === rate ? C_RED_TINT : C_FILL_SOFT)
      .borderRadius(R_PILL)
      .onClick(() => {
        this.pickSpeed(rate);
      })
  }

  @Builder
  skipSheet() {
    Column({ space: 14 }) {
      Text('每集自动跳过片头；播到「总时长 − 片尾」时自动接下一集。')
        .fontSize(F_SUB)
        .fontColor(C_TEXT_SUB)
        .width('100%')
        .textAlign(TextAlign.Start)

      Column({ space: 8 }) {
        Row({ space: 10 }) {
          Text('跳过片头')
            .fontSize(F_ITEM)
            .fontColor(C_TEXT)
            .width(72)
            .textAlign(TextAlign.Start)
          TextInput({ text: this.introSecText, placeholder: '0' })
            .type(InputType.Number)
            .fontSize(F_ITEM)
            .height(40)
            .layoutWeight(1)
            .backgroundColor(C_FILL_SOFT)
            .borderRadius(10)
            .placeholderColor(C_TEXT_WEAK)
            .onChange((value: string) => {
              this.onIntroInput(value);
            })
            .onBlur(() => {
              this.commitIntro();
            })
            .onSubmit(() => {
              this.commitIntro();
            })
          Text('秒')
            .fontSize(F_SUB)
            .fontColor(C_TEXT_SUB)
        }
        .width('100%')

        Row({ space: 8 }) {
          ForEach(SKIP_PRESETS, (sec: number) => {
            Text(sec === 0 ? '关闭' : `${sec}s`)
              .fontSize(12.5)
              .fontColor(this.skipIntro === sec ? C_RED : C_TEXT_SUB)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .backgroundColor(this.skipIntro === sec ? C_RED_TINT : C_FILL_SOFT)
              .borderRadius(R_PILL)
              .onClick(() => {
                this.applyIntroPreset(sec);
              })
          }, (sec: number) => `intro_${sec}`)
        }
        .width('100%')
      }

      Column({ space: 8 }) {
        Row({ space: 10 }) {
          Text('跳过片尾')
            .fontSize(F_ITEM)
            .fontColor(C_TEXT)
            .width(72)
            .textAlign(TextAlign.Start)
          TextInput({ text: this.outroSecText, placeholder: '0' })
            .type(InputType.Number)
            .fontSize(F_ITEM)
            .height(40)
            .layoutWeight(1)
            .backgroundColor(C_FILL_SOFT)
            .borderRadius(10)
            .placeholderColor(C_TEXT_WEAK)
            .onChange((value: string) => {
              this.onOutroInput(value);
            })
            .onBlur(() => {
              this.commitOutro();
            })
            .onSubmit(() => {
              this.commitOutro();
            })
          Text('秒')
            .fontSize(F_SUB)
            .fontColor(C_TEXT_SUB)
        }
        .width('100%')

        Row({ space: 8 }) {
          ForEach(SKIP_PRESETS, (sec: number) => {
            Text(sec === 0 ? '关闭' : `${sec}s`)
              .fontSize(12.5)
              .fontColor(this.skipOutro === sec ? C_RED : C_TEXT_SUB)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .backgroundColor(this.skipOutro === sec ? C_RED_TINT : C_FILL_SOFT)
              .borderRadius(R_PILL)
              .onClick(() => {
                this.applyOutroPreset(sec);
              })
          }, (sec: number) => `outro_${sec}`)
        }
        .width('100%')
      }

      Text('只对听书生效，最后一集不会被「跳过片尾」掐掉。')
        .fontSize(F_SUB - 1)
        .fontColor(C_TEXT_WEAK)
        .width('100%')
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 16 })
  }

  // ------------------------------------------------------------ 沉浸式头图与目录

  @Builder
  headerCard() {
    Stack({ alignContent: Alignment.Top }) {
      if (this.coverImageUrl().length > 0) {
        Image(this.coverImageUrl())
          .width('100%')
          .height(210)
          .objectFit(ImageFit.Cover)
          .blur(60)
          .opacity(0.16)
        Column()
          .width('100%')
          .height(210)
          .linearGradient({ angle: 180, colors: [['#00000000', 0.0], [C_BG, 1.0]] })
      }

      Column({ space: 14 }) {
        Row({ space: 14 }) {
          Stack() {
            CoverArt({
              url: this.coverImageUrl(),
              name: this.displayName(),
              boxSize: 102,
              radius: R_COVER,
              fill: true,
            })
          }
          .width(102)
          .height(136)
          .borderRadius(R_COVER)
          .clip(true)
          Column({ space: 7 }) {
            Text(this.displayName())
              .fontSize(F_SECTION + 2)
              .fontWeight(FontWeight.Bold)
              .fontColor(C_TEXT)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .textAlign(TextAlign.Start)
            Text(this.authorLine())
              .fontSize(F_SUB)
              .fontColor(C_TEXT_SUB)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .textAlign(TextAlign.Start)
            if (this.chapters.length > 0) {
              Row({ space: 5 }) {
                IconGlyph({ symbol: I_CLOCK, iconSize: 13, color: C_TEXT_WEAK })
                  .accessibilityLevel('no')
                Text(this.lastChapter > 0 && this.lastChapter < this.chapters.length
                  ? `共 ${this.chapters.length} 集 · 上次听到第 ${this.lastChapter + 1} 集`
                  : `共 ${this.chapters.length} 集`)
                  .fontSize(F_SUB)
                  .fontColor(C_TEXT_WEAK)
              }
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')

        Row({ space: 10 }) {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 6 }) {
              IconGlyph({ symbol: I_PLAY, iconSize: 17, color: Color.White })
                .accessibilityLevel('no')
              Text(this.lastChapter > 0 && this.lastChapter < this.chapters.length
                ? `继续听第 ${this.lastChapter + 1} 集`
                : '从头开始听')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor(Color.White)
            }
          }
          .height(42)
          .layoutWeight(1)
          .backgroundColor(C_RED)
          .enabled(this.chapters.length > 0)
          .onClick(() => {
            const start: number = this.lastChapter > 0 && this.lastChapter < this.chapters.length
              ? this.lastChapter
              : 0;
            this.playFrom(start);
          })

          Stack({ alignContent: Alignment.Center }) {
            IconGlyph({
              symbol: this.onShelf ? I_HEART_FILLED : I_HEART,
              iconSize: 20,
              color: this.onShelf ? C_RED : C_TEXT,
              replaceEffect: true,
            })
              .accessibilityLevel('no')
          }
          .width(42)
          .height(42)
          .borderRadius(21)
          .backgroundColor(C_CARD)
          .onClick(() => {
            this.toggleShelf();
          })
          .accessibilityText(this.onShelf ? '移出书架' : '加入书架')
          .accessibilityLevel('yes')

          Stack({ alignContent: Alignment.Center }) {
            IconGlyph({ symbol: I_DOWNLOAD, iconSize: 19, color: C_ICON })
              .accessibilityLevel('no')
          }
          .width(42)
          .height(42)
          .borderRadius(21)
          .backgroundColor(C_CARD)
          .onClick(() => {
            this.downloadAll();
          })
          .accessibilityText('下载整本')
          .accessibilityLevel('yes')

          Stack({ alignContent: Alignment.Center }) {
            IconGlyph({ symbol: I_REFRESH, iconSize: 19, color: C_ICON })
              .accessibilityLevel('no')
          }
          .width(42)
          .height(42)
          .borderRadius(21)
          .backgroundColor(C_CARD)
          .onClick(() => {
            void this.load();
          })
          .accessibilityText('刷新目录')
          .accessibilityLevel('yes')
        }
        .width('100%')

        this.playOptionsRow()

        if (this.introText().length > 0) {
          Column({ space: 4 }) {
            Text(this.introText())
              .fontSize(13.5)
              .lineHeight(20)
              .fontColor(C_TEXT_SUB)
              .maxLines(this.introExpanded ? 20 : 3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .textAlign(TextAlign.Start)
            Text(this.introExpanded ? '收起简介' : '展开全部')
              .fontSize(12.5)
              .fontColor(C_RED)
              .alignSelf(ItemAlign.End)
          }
          .width('100%')
          .padding(12)
          .backgroundColor(C_CARD)
          .borderRadius(R_CARD)
          .onClick(() => {
            this.introExpanded = !this.introExpanded;
          })
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 14 })
    }
    .width('100%')
  }

  @Builder
  chapterRow(chapter: BookChapter) {
    Row({ space: 12 }) {
      Text(`${chapter.index + 1}`)
        .fontSize(13)
        .fontWeight(this.playingIndex === chapter.index ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.playingIndex === chapter.index ? C_RED : C_TEXT_WEAK)
        .width(36)
        .textAlign(TextAlign.Center)

      Column({ space: 3 }) {
        Text(chapter.name)
          .fontSize(F_ITEM - 0.5)
          .fontWeight(this.playingIndex === chapter.index ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.playingIndex === chapter.index ? C_RED : C_TEXT)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .textAlign(TextAlign.Start)

        if (chapter.duration.length > 0 || this.isDownloaded(chapter) ||
          (this.lastChapter === chapter.index && this.lastChapter > 0 && this.playingIndex !== chapter.index)) {
          Row({ space: 8 }) {
            if (chapter.duration.length > 0) {
              Text(chapter.duration)
                .fontSize(F_SUB - 1)
                .fontColor(C_TEXT_WEAK)
            }
            if (this.lastChapter === chapter.index && this.lastChapter > 0 && this.playingIndex !== chapter.index) {
              Text('上次听到')
                .fontSize(F_SUB - 1)
                .fontColor(C_RED)
            }
            if (this.isDownloaded(chapter)) {
              Text('已下载')
                .fontSize(F_SUB - 1)
                .fontColor(C_TEXT_SUB)
            }
          }
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.playingIndex === chapter.index) {
        IconGlyph({ symbol: I_VOLUME, iconSize: 18, color: C_RED })
          .accessibilityLevel('no')
      } else {
        IconGlyph({ symbol: I_PLAY, iconSize: 15, color: C_TEXT_WEAK })
          .accessibilityLevel('no')
      }
    }
    .width('100%')
    .padding({ left: 10, right: 16, top: 11, bottom: 11 })
    .backgroundColor(this.playingIndex === chapter.index ? C_RED_TINT : Color.Transparent)
    .borderRadius(this.playingIndex === chapter.index ? 12 : 0)
    .onClick(() => {
      this.playFrom(chapter.index);
    })
    .bindContextMenu(this.chapterMenu(chapter), ResponseType.LongPress)
    .accessibilityGroup(true)
    .accessibilityText(`第 ${chapter.index + 1} 集，${chapter.name}`)
    .accessibilityLevel('yes')
  }

  build() {
    Column() {
      List({ scroller: this.listScroller }) {
        ListItemGroup({ header: this.listHeader(), footer: this.listFooter() }) {
          ForEach(this.visibleChapters(), (chapter: BookChapter) => {
            ListItem() {
              this.chapterRow(chapter)
            }
            .padding({ left: 6, right: 6 })
          }, (chapter: BookChapter) => `${chapter.index}_${chapter.url}_${this.playingIndex === chapter.index ? 'p' : 'n'}`)
        }
      }
      .lanes(contentColumnsFor(this.windowWidth))
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .divider({ strokeWidth: 0.6, color: C_DIVIDER, startMargin: 52, endMargin: 16 })
      .padding({ top: this.topInset })

      Column()
        .width(1)
        .height(1)
        .position({ x: 0, y: 0 })
        .bindSheet($$this.skipOpen, this.skipSheet(), {
          preferType: SheetType.BOTTOM,
          detents: [SheetSize.MEDIUM],
          dragBar: true,
          showClose: true,
          title: { title: '跳过片头 / 片尾' },
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
    .bindSheet($$this.speedOpen, this.speedSheet(), {
      preferType: SheetType.BOTTOM,
      detents: [SheetSize.MEDIUM],
      dragBar: true,
      showClose: true,
      title: { title: '听书倍速' },
    })
  }

  @Builder
  listHeader() {
    Column({ space: 8 }) {
      this.headerCard()

      Row({ space: 10 }) {
        SectionTitle({ text: this.chapters.length > 0 ? `目录（${this.chapters.length}）` : '目录' })
        Blank()

        if (this.targetFocusIndex() >= 0) {
          Text('定位当前')
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_RED)
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .backgroundColor(C_RED_TINT)
            .borderRadius(R_PILL)
            .onClick(() => {
              this.locateCurrentChapter();
            })
        }

        if (this.chapters.length > 1) {
          Row({ space: 4 }) {
            IconGlyph({ symbol: I_SORT, iconSize: 13, color: C_TEXT_SUB })
              .accessibilityLevel('no')
            Text(this.reversed ? '倒序' : '正序')
              .fontSize(12.5)
              .fontWeight(FontWeight.Medium)
              .fontColor(C_TEXT_SUB)
          }
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .backgroundColor(C_CARD)
          .borderRadius(R_PILL)
          .onClick(() => {
            this.toggleOrder();
          })
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 2, bottom: 4 })

      if (this.chapters.length > CHUNK_SIZE) {
        List({ space: 8 }) {
          ForEach(Array.from({ length: this.chunkCount() }, (_v: Object, i: number) => i), (idx: number) => {
            ListItem() {
              Text(this.chunkLabel(idx))
                .fontSize(12.5)
                .fontWeight(this.chunkIndex === idx ? FontWeight.Medium : FontWeight.Normal)
                .fontColor(this.chunkIndex === idx ? C_RED : C_TEXT_SUB)
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .backgroundColor(this.chunkIndex === idx ? C_RED_TINT : C_CARD)
                .borderRadius(R_PILL)
                .onClick(() => {
                  this.chunkIndex = idx;
                })
            }
          }, (idx: number) => `chunk_${idx}_${this.reversed ? 'r' : 'f'}`)
        }
        .listDirection(Axis.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
        .height(34)
        .padding({ left: 16, right: 16 })
      }
    }
    .width('100%')
  }

  @Builder
  listFooter() {
    Column() {
      if (this.loading) {
        Column() {
          LoadingProgress().width(38).height(38).color(C_RED)
        }
        .width('100%')
        .padding({ top: 40 })
      } else if (this.chapters.length === 0) {
        EmptyState({
          icon: I_DOC,
          text: '没有读到目录',
          hint: this.status.length > 0 ? this.status : '这本书的书源规则可能已经失效，换一个书源试试。',
          topPadding: 32,
        })
      }

      Column().height(this.bottomInset + 96).width('100%')
    }
    .width('100%')
  }
}
