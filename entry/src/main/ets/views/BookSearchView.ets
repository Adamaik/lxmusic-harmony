import { hilog } from '@kit.PerformanceAnalysisKit';

import { BookEngine, K_BOOK_SOURCES_VERSION } from '../core/book/BookEngine';
import { BookHit, BookSourceInfo } from '../core/book/BookTypes';
import { C_BG, C_CARD, C_FILL_SOFT, C_RED, C_RED_TINT, C_TEXT, C_TEXT_SUB,
  C_TEXT_WEAK, F_SUB, R_PILL } from '../ui/Theme';
import { glassLight, immersiveMaterialFor, thinGlass } from '../ui/Glass';
import { K_MATERIAL_LEVEL } from '../core/settings/AppearanceSettings';
import { I_BOOK, I_CLOSE, I_SEARCH, I_TRASH, IconGlyph } from '../ui/Icons';
import { CoverArt, EmptyState, SectionTitle } from '../ui/Widgets';
import { CONTENT_MAX_WIDTH, contentColumnsFor, K_WINDOW_WIDTH, LAYOUT_UNBOUNDED } from '../ui/Layout';

const DOMAIN: number = 0x0001;
const TAG: string = 'BookSearchView';
const FILTER_ALL: string = '';

/**
 * 听书搜索页（独立二级页）
 *
 * 现代搜索体验：
 * - 毛玻璃搜索框 + 横向书源筛选胶囊条
 * - 清晰分态：未搜索态（搜索历史 / 空态引导）、搜索中态（竖版横卡骨架屏）、结果态（3:4 竖版书封横卡）
 */
@Component
export struct BookSearchView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  onOpenBook: (hit: BookHit) => void = () => {
  };
  onOpenSources: () => void = () => {
  };

  @StorageLink(K_MATERIAL_LEVEL) materialLevel: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink(K_BOOK_SOURCES_VERSION) @Watch('refreshSources') sourcesVersion: number = 0;

  @State sources: BookSourceInfo[] = [];
  @State keyword: string = '';
  @State searching: boolean = false;
  @State results: BookHit[] = [];
  @State searched: boolean = false;
  @State status: string = '';
  @State filter: string = FILTER_ALL;
  @State searchHistory: string[] = [];

  aboutToAppear(): void {
    this.refreshSources();
  }

  private refreshSources(): void {
    this.sources = BookEngine.getInstance().listSources();
  }

  private columns(): number {
    return contentColumnsFor(this.windowWidth);
  }

  private formMaxWidth(): number {
    return this.columns() > 1 ? CONTENT_MAX_WIDTH : LAYOUT_UNBOUNDED;
  }

  private searchableSources(): BookSourceInfo[] {
    return this.sources.filter((s: BookSourceInfo) => s.canSearch);
  }

  private filterSourceIds(): string[] {
    if (this.filter !== FILTER_ALL) {
      return [this.filter];
    }
    const ids: string[] = [];
    for (const s of this.searchableSources()) {
      ids.push(s.id);
    }
    return ids;
  }

  private recordSearchHistory(word: string): void {
    const next: string[] = [word];
    for (const item of this.searchHistory) {
      if (item !== word && next.length < 8) {
        next.push(item);
      }
    }
    this.searchHistory = next;
  }

  private async doSearch(): Promise<void> {
    const word: string = this.keyword.trim();
    if (word.length === 0) {
      this.status = '先输入书名或主播名';
      return;
    }
    const ids: string[] = this.filterSourceIds();
    if (ids.length === 0) {
      this.status = '还没有可用的书源，请先导入听书书源';
      return;
    }
    this.recordSearchHistory(word);
    this.searching = true;
    this.searched = true;
    this.results = [];
    const merged: BookHit[] = [];
    const failures: string[] = [];
    let done: number = 0;
    for (const id of ids) {
      const info: BookSourceInfo | null = BookEngine.getInstance().getSource(id);
      this.status = `正在搜「${word}」…（${done + 1}/${ids.length}）`;
      try {
        const hits: BookHit[] = await BookEngine.getInstance().search(id, word, 1);
        for (const hit of hits) {
          merged.push(hit);
        }
      } catch (e) {
        const name: string = info !== null ? info.name : id;
        failures.push(`${name}：${(e as Error).message}`);
        hilog.warn(DOMAIN, TAG, 'search failed on %{public}s: %{public}s', id, (e as Error).message);
      }
      done++;
    }
    this.results = merged;
    this.searching = false;
    if (merged.length === 0 && failures.length > 0) {
      this.status = `都没搜到。${failures[0]}`;
    } else if (merged.length === 0) {
      this.status = '没有搜到结果，换个关键词试试';
    } else if (failures.length > 0) {
      this.status = `共 ${merged.length} 条结果（${failures.length} 个书源未响应）`;
    } else {
      this.status = `共 ${merged.length} 条结果`;
    }
  }

  private resetSearch(): void {
    this.keyword = '';
    this.results = [];
    this.searched = false;
    this.status = '';
  }

  private metaLine(hit: BookHit): string {
    return [hit.author, hit.kind, hit.sourceName]
      .filter((s: string) => s.length > 0)
      .join(' · ');
  }

  @Builder
  searchField() {
    Row({ space: 8 }) {
      IconGlyph({ symbol: I_SEARCH, iconSize: 18, color: C_TEXT_SUB })
        .accessibilityLevel('no')
      TextInput({ text: this.keyword, placeholder: '书名 / 主播' })
        .placeholderColor(C_TEXT_WEAK)
        .placeholderFont({ size: 15 })
        .fontSize(15)
        .backgroundColor(Color.Transparent)
        .padding(0)
        .height(28)
        .layoutWeight(1)
        .enterKeyType(EnterKeyType.Search)
        .onChange((value: string) => {
          this.keyword = value;
          if (value.trim().length === 0) {
            this.searched = false;
            this.status = '';
          }
        })
        .onSubmit(() => {
          void this.doSearch();
        })
      if (this.keyword.length > 0) {
        IconGlyph({ symbol: I_CLOSE, iconSize: 16, color: C_TEXT_WEAK })
          .onClick(() => {
            this.resetSearch();
          })
          .accessibilityText('清空关键词')
          .accessibilityLevel('yes')
      }
    }
    .layoutWeight(1)
    .height(44)
    .padding({ left: 14, right: 12 })
    .attributeModifier(thinGlass(23, false, '', this.materialLevel))
    .systemMaterial(immersiveMaterialFor(this.materialLevel))
    .visualEffect(glassLight())
  }

  @Builder
  sourceFilterStrip() {
    List({ space: 8 }) {
      ListItem() {
        Text(`全部 (${this.searchableSources().length})`)
          .fontSize(12.5)
          .fontWeight(this.filter === FILTER_ALL ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.filter === FILTER_ALL ? C_RED : C_TEXT_SUB)
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .backgroundColor(this.filter === FILTER_ALL ? C_RED_TINT : C_CARD)
          .borderRadius(R_PILL)
          .onClick(() => {
            this.filter = FILTER_ALL;
          })
      }
      ForEach(this.searchableSources(), (info: BookSourceInfo) => {
        ListItem() {
          Text(info.name)
            .fontSize(12.5)
            .fontWeight(this.filter === info.id ? FontWeight.Medium : FontWeight.Normal)
            .fontColor(this.filter === info.id ? C_RED : C_TEXT_SUB)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor(this.filter === info.id ? C_RED_TINT : C_CARD)
            .borderRadius(R_PILL)
            .onClick(() => {
              this.filter = info.id;
            })
        }
      }, (info: BookSourceInfo) => `${info.id}_${this.filter === info.id ? 'on' : 'off'}`)
    }
    .listDirection(Axis.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
    .height(32)
    .padding({ left: 16, right: 16 })
  }

  @Builder
  resultSkeletonList() {
    Column({ space: 12 }) {
      ForEach([0, 1, 2, 3], (idx: number) => {
        Row({ space: 12 }) {
          Column()
            .width(72)
            .height(96)
            .borderRadius(10)
            .backgroundColor(C_FILL_SOFT)
          Column({ space: 8 }) {
            Column()
              .width('64%')
              .height(16)
              .borderRadius(4)
              .backgroundColor(C_FILL_SOFT)
            Column()
              .width('42%')
              .height(12)
              .borderRadius(4)
              .backgroundColor(C_FILL_SOFT)
            Column()
              .width('90%')
              .height(12)
              .borderRadius(4)
              .backgroundColor(C_FILL_SOFT)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding(12)
        .backgroundColor(C_CARD)
        .borderRadius(18)
      }, (idx: number) => `bs_skel_${idx}`)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 6 })
  }

  @Builder
  bookResultCard(hit: BookHit) {
    Row({ space: 12 }) {
      Stack() {
        CoverArt({
          url: hit.coverUrl,
          name: hit.name,
          boxSize: 72,
          radius: 10,
          fill: true,
        })
      }
      .width(72)
      .height(96)
      .borderRadius(10)
      .clip(true)

      Column({ space: 6 }) {
        Text(hit.name)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .textAlign(TextAlign.Start)

        if (this.metaLine(hit).length > 0) {
          Text(this.metaLine(hit))
            .fontSize(12.5)
            .fontColor(C_TEXT_SUB)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)
        }

        if (hit.intro.length > 0) {
          Text(hit.intro)
            .fontSize(12.5)
            .lineHeight(18)
            .fontColor(C_TEXT_WEAK)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .textAlign(TextAlign.Start)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding(12)
    .backgroundColor(C_CARD)
    .borderRadius(18)
    .onClick(() => {
      this.onOpenBook(hit);
    })
  }

  build() {
    Column() {
      Row({ space: 10 }) {
        this.searchField()
        Text(this.searching ? '搜索中' : '搜索')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.searching ? C_TEXT_WEAK : C_RED)
          .onClick(() => {
            void this.doSearch();
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: this.formMaxWidth() })
      .padding({ left: 16, right: 16, top: 8, bottom: 10 })

      if (this.searchableSources().length > 1) {
        this.sourceFilterStrip()
      }

      if (this.searching) {
        if (this.status.length > 0) {
          Text(this.status)
            .fontSize(F_SUB)
            .fontColor(C_TEXT_SUB)
            .width('100%')
            .padding({ left: 16, right: 16, top: 8, bottom: 4 })
            .textAlign(TextAlign.Start)
        }
        this.resultSkeletonList()
      } else if (!this.searched) {
        if (this.searchableSources().length === 0) {
          Column({ space: 16 }) {
            EmptyState({
              icon: I_BOOK,
              text: '还没有可用的听书书源',
              hint: '先导入至少一个带搜索规则的阅读（Legado）书源，即可在这里找书。',
              topPadding: 56,
            })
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
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        } else if (this.searchHistory.length > 0) {
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              SectionTitle({ text: '搜索历史' })
              Blank()
              IconGlyph({ symbol: I_TRASH, iconSize: 17, color: C_TEXT_WEAK })
                .onClick(() => {
                  this.searchHistory = [];
                })
                .accessibilityText('清空搜索历史')
                .accessibilityLevel('yes')
            }
            .width('100%')

            Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
              ForEach(this.searchHistory, (word: string) => {
                Text(word)
                  .fontSize(13)
                  .fontColor(C_TEXT)
                  .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                  .backgroundColor(C_CARD)
                  .borderRadius(R_PILL)
                  .margin({ right: 8, bottom: 8 })
                  .onClick(() => {
                    this.keyword = word;
                    void this.doSearch();
                  })
              }, (word: string) => word)
            }
            .width('100%')
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14 })
        } else {
          EmptyState({
            icon: I_SEARCH,
            text: '搜一本书试试',
            hint: '输入书名或主播名，一次检索所有已导入书源。',
            topPadding: 56,
          })
        }
      } else {
        if (this.status.length > 0) {
          Text(this.status)
            .fontSize(F_SUB)
            .fontColor(C_TEXT_SUB)
            .width('100%')
            .padding({ left: 16, right: 16, top: 8, bottom: 6 })
            .textAlign(TextAlign.Start)
        }
        if (this.results.length === 0) {
          EmptyState({
            icon: I_SEARCH,
            text: '没有搜到结果',
            hint: '换个书名或主播名，或者切换上方的书源筛选范围。',
            topPadding: 48,
          })
        } else {
          List({ space: 12 }) {
            ForEach(this.results, (hit: BookHit) => {
              ListItem() {
                this.bookResultCard(hit)
              }
              .padding({ left: 16, right: 16 })
            }, (hit: BookHit) => hit.id)
            ListItem() {
              Column().height(this.bottomInset + 48)
            }
          }
          .lanes(this.columns())
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
        }
      }
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ top: this.topInset })
    .backgroundColor(C_BG)
  }
}
