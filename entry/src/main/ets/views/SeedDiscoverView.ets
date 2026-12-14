/**
 * 发现此歌类似的歌曲（以歌找歌 / 种子模式）
 *
 * 从**听歌历史**里随机抽一批歌当入口，点一首就以它为种子重建候选池：
 *   · 同歌手作品
 *   · 种子的风格 / 情绪关键词单曲
 *   · 关键词歌单（可关）
 *
 * 平台继承「设置 → 推荐 → 平台」那一项（qq / 网易 / 酷我 / 酷狗），不再单独选。
 * 三条护栏（种子占比 ≤40%、同艺人每批 ≤2、种子反馈 ×0.5）在
 * HeartRadio / HeartPool / FeedbackService 里执行；这一页只负责选种子与展示结果。
 */

import { ListenLog, ListenSong } from '../core/history/ListenLog';
import { PlaySession } from '../core/player/PlaySession';
import { HeartSettings } from '../core/heart/HeartSettings';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { CoverStore } from '../core/music/CoverStore';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HintText } from '../ui/SettingWidgets';

/** 一次抽几张入口 */
const SEED_COUNT: number = 12;
/** 从多少条历史里抽 */
const HISTORY_POOL: number = 80;

@Component
export struct SeedDiscoverView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;

  @State seeds: ListenSong[] = [];
  /** 正在用哪一首找（显示「找…」） */
  @State busyName: string = '';
  /** 上一次的结果 */
  @State resultText: string = '';
  /** 当前正在播放的那首（单独一栏入口，不依赖历史里有没有它） */
  @State hasNow: boolean = false;
  @State nowName: string = '';
  @State nowSinger: string = '';
  @State nowCover: string = '';
  @State nowInfo: string = '';

  aboutToAppear(): void {
    this.shuffle();
    this.readNowPlaying();
  }

  /** 读当前播放：它可能是一条刚点开、还没进历史的新歌 */
  private readNowPlaying(): void {
    const current = PlaySession.getInstance().current;
    if (current === null) {
      this.hasNow = false;
      return;
    }
    this.hasNow = true;
    this.nowName = current.name;
    this.nowSinger = current.singer;
    this.nowCover = current.coverUrl;
    this.nowInfo = current.musicInfoJson;
  }

  /** 随机抽一批历史歌当入口 */
  private shuffle(): void {
    const pool: ListenSong[] = ListenLog.getInstance().recentSongs(HISTORY_POOL);
    for (let i = pool.length - 1; i > 0; i--) {
      const j: number = Math.floor(Math.random() * (i + 1));
      const tmp: ListenSong = pool[i];
      pool[i] = pool[j];
      pool[j] = tmp;
    }
    this.seeds = pool.slice(0, SEED_COUNT);
    this.resultText = '';
  }

  private async useSeed(song: ListenSong): Promise<void> {
    if (this.busyName.length > 0) {
      return;
    }
    if (!HeartSettings.getInstance().seedEnabled()) {
      this.resultText = '种子模式关着：先到「心动模式与画像」打开「种子模式」。';
      return;
    }
    this.busyName = song.name;
    try {
      const n: number = await sharedHeartRadio().buildSeedPoolFrom(song.name, song.singer);
      if (n <= 0) {
        this.resultText = `「${song.name}」没找到相似候选，换一首试试。`;
        return;
      }
      this.resultText = `已按《${song.name}》重建候选池：${n} 首。回到探索页就能刷。`;
    } finally {
      this.busyName = '';
    }
  }

  /** 用「正在播放」这首找相似（与历史入口同一条链路） */
  private async useNowPlaying(): Promise<void> {
    if (this.busyName.length > 0 || !this.hasNow) {
      return;
    }
    if (!HeartSettings.getInstance().seedEnabled()) {
      this.resultText = '种子模式关着：先到「心动模式与画像 → 候选池」打开「种子模式」。';
      return;
    }
    this.busyName = this.nowName;
    try {
      const n: number = await sharedHeartRadio().buildSeedPoolFrom(this.nowName, this.nowSinger);
      this.resultText = n <= 0
        ? `「${this.nowName}」没找到相似候选，换一首试试。`
        : `已按《${this.nowName}》重建候选池：${n} 首。回到探索页就能刷。`;
    } finally {
      this.busyName = '';
    }
  }

  private sourceLabel(): string {
    const src: string = HeartSettings.getInstance().source();
    if (src === 'tx') {
      return 'QQ 音乐';
    }
    if (src === 'wy') {
      return '网易云';
    }
    if (src === 'kw') {
      return '酷我';
    }
    if (src === 'kg') {
      return '酷狗';
    }
    return src;
  }

  @Builder
  seedCard(song: ListenSong) {
    Row({ space: 12 }) {
      Stack() {
        if (song.coverUrl.length > 0) {
          Image(CoverStore.getInstance().coverFor(song.musicInfoJson, song.coverUrl))
            .width(44)
            .height(44)
            .borderRadius(8)
            .objectFit(ImageFit.Cover)
        } else {
          Column()
            .width(44)
            .height(44)
            .borderRadius(8)
            .backgroundColor('#22FFFFFF')
        }
      }
      .width(44)
      .height(44)

      Column({ space: 3 }) {
        Text(song.name)
          .fontSize(14)
          .fontColor(C_TEXT)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .textAlign(TextAlign.Start)
        Text(song.singer.length > 0 ? song.singer : '未知歌手')
          .fontSize(11.5)
          .fontColor(C_TEXT_WEAK)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .textAlign(TextAlign.Start)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Text(this.busyName === song.name ? '找…' : '找相似')
        .fontSize(12)
        .fontColor(this.busyName === song.name ? C_TEXT_WEAK : C_RED)
        .padding({ left: 8, right: 8, top: 5, bottom: 5 })
        .borderRadius(12)
        .border({ width: 0.8, color: this.busyName === song.name ? C_TEXT_WEAK : C_RED })
    }
    .width('100%')
    .padding({ left: 14, right: 12, top: 10, bottom: 10 })
    .borderRadius(R_CARD)
    .backgroundColor(C_CARD)
    .onClick(() => {
      void this.useSeed(song);
    })
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        Column().height(this.topInset + 6).width('100%')

        // 说明
        Column({ space: 6 }) {
          Text('发现此歌类似的歌曲')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(`从最近听过的歌里随机抽 ${SEED_COUNT} 首，点一首就以它为准重建候选池。`
            + `平台跟随「推荐」页面的选择（当前：${this.sourceLabel()}）。`)
            .fontSize(12.5)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
            .lineHeight(18)
          if (this.resultText.length > 0) {
            Text(this.resultText)
              .fontSize(12.5)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
              .lineHeight(18)
          }
          Row({ space: 10 }) {
            Text('换一批')
              .fontSize(12.5)
              .fontColor(C_TEXT)
              .padding({ left: 14, right: 14, top: 7, bottom: 7 })
              .backgroundColor(C_BG)
              .borderRadius(16)
              .onClick(() => {
                this.shuffle();
              })
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // 正在播放：单独一栏，正在放什么就拿什么当种子
        if (this.hasNow) {
          Column({ space: 8 }) {
            Text('正在播放')
              .fontSize(13)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 12 }) {
              Stack() {
                if (this.nowCover.length > 0) {
                  Image(CoverStore.getInstance().coverFor(this.nowInfo, this.nowCover))
                    .width(44)
                    .height(44)
                    .borderRadius(8)
                    .objectFit(ImageFit.Cover)
                } else {
                  Column()
                    .width(44)
                    .height(44)
                    .borderRadius(8)
                    .backgroundColor('#22FFFFFF')
                }
              }
              .width(44)
              .height(44)
              Column({ space: 3 }) {
                Text(this.nowName)
                  .fontSize(14)
                  .fontColor(C_TEXT)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
                  .textAlign(TextAlign.Start)
                Text(this.nowSinger.length > 0 ? this.nowSinger : '未知歌手')
                  .fontSize(11.5)
                  .fontColor(C_TEXT_WEAK)
                  .maxLines(1)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              Text(this.busyName === this.nowName ? '找…' : '用这首找相似')
                .fontSize(12)
                .fontColor(this.busyName === this.nowName ? C_TEXT_WEAK : C_RED)
                .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                .borderRadius(12)
                .border({ width: 0.8, color: this.busyName === this.nowName ? C_TEXT_WEAK : C_RED })
                .onClick(() => {
                  void this.useNowPlaying();
                })
            }
            .width('100%')
            .padding({ left: 14, right: 12, top: 10, bottom: 10 })
            .borderRadius(R_CARD)
            .backgroundColor(C_CARD)
          }
          .width(cardWidthOf(this.windowWidth))
        }

        // 入口列表
        if (this.seeds.length === 0) {
          Column({ space: 6 }) {
            Text('还没有听歌记录')
              .fontSize(13)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            HintText({
              text: '先随便听几首，这里就会从历史里随机抽歌给你当入口。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)
        } else {
          Column({ space: 8 }) {
            ForEach(this.seeds, (song: ListenSong) => {
              this.seedCard(song)
            }, (song: ListenSong) => 'seedcard_' + song.name + '_' + song.singer + '_' + this.busyName)
          }
          .width(cardWidthOf(this.windowWidth))
        }

        Column().height(this.bottomInset + 20).width('100%')
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    .backgroundColor(C_BG)
  }
}
