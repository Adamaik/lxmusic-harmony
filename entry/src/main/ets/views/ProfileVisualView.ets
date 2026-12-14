/**
 * 画像可视化
 *
 * 只读页面：把 heart_profile.json 里的东西摊开给人看 —— 口味向量（128 维色块）、
 * 艺人/专辑亲和、跳过与曝光、关键词与自述、画像统计。
 *
 * 刻意不做编辑：画像是 ProfileService 的唯一写者，这里只拿快照；
 * 想改口味去「画像与关键词」页导入歌单/写关键词，想重置去那边。
 */

import { ProfileService } from '../core/heart/ProfileService';
import { HeartPair, HeartProfileSnapshot } from '../core/heart/HeartProfile';
import { HeartKeywordState, ProfileStats } from '../core/heart/ProfileTypes';
import { HintText } from '../ui/SettingWidgets';
import { C_BG, C_CARD, C_DIVIDER, C_TEXT, C_TEXT_SUB, C_TEXT_WEAK, R_CARD } from '../ui/Theme';

/** 色块图例：正红 / 负蓝 / 近零灰（数据可视化用，不参与深浅主题的语义色） */
const TASTE_POS: string = '216,64,64';
const TASTE_NEG: string = '58,110,214';
const TASTE_ZERO: string = '#E8E8ED';

@Component
export struct ProfileVisualView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;

  @State hasTaste: boolean = false;
  @State dim: number = 0;
  @State steps: number = 0;
  @State anchorW: number = 0;
  @State taste: number[] = [];
  @State topPositive: string[] = [];
  @State topNegative: string[] = [];
  @State artists: HeartPair[] = [];
  @State albums: HeartPair[] = [];
  @State skips: HeartPair[] = [];
  @State exposure: HeartPair[] = [];
  @State blacklistCount: number = 0;
  @State keywordUser: string[] = [];
  @State keywordCloud: string[] = [];
  @State desc: string = '';
  @State plays: number = 0;
  @State builds: number = 0;
  @State savedAt: number = 0;
  @State lastAutoRefreshAt: number = 0;
  @State message: string = '';

  aboutToAppear(): void {
    this.load();
  }

  private load(): void {
    const service: ProfileService = ProfileService.getInstance();
    const snap: HeartProfileSnapshot = service.profileSnapshot();
    const stats: ProfileStats = service.statsRef();
    this.hasTaste = snap.hasTaste;
    this.dim = snap.dim;
    this.steps = snap.steps;
    this.anchorW = snap.anchorW === undefined ? 0 : snap.anchorW;
    this.taste = snap.taste.slice();
    this.artists = this.topPairs(snap.artistAff, 12);
    this.albums = this.topPairs(snap.albumAff, 8);
    this.skips = this.topPairs(snap.skips, 10);
    this.exposure = this.topPairs(snap.exposure, 8);
    this.blacklistCount = snap.blacklist.length;
    const keywords: HeartKeywordState = service.keywordState();
    this.keywordUser = keywords.user.slice();
    this.keywordCloud = keywords.cloud.slice();
    this.desc = service.description();
    this.plays = stats.plays;
    this.builds = stats.buildsUsed;
    this.lastAutoRefreshAt = stats.lastAutoRefreshAt;
    this.savedAt = service.savedAt();
    this.computeTopDims();
    this.message = `快照 ${this.taste.length} 维 / ${this.artists.length} 位艺人 / ${this.skips.length} 条跳过`;
  }

  private topPairs(pairs: HeartPair[], limit: number): HeartPair[] {
    const sorted: HeartPair[] = pairs.slice();
    sorted.sort((a: HeartPair, b: HeartPair): number => Math.abs(b.v) - Math.abs(a.v));
    return sorted.slice(0, limit);
  }

  private computeTopDims(): void {
    const positive: string[] = [];
    const negative: string[] = [];
    const order: number[] = [];
    for (let i = 0; i < this.taste.length; i++) {
      order.push(i);
    }
    order.sort((a: number, b: number): number => this.taste[b] - this.taste[a]);
    for (let i = 0; i < order.length && positive.length < 5; i++) {
      if (this.taste[order[i]] > 0.005) {
        positive.push(`#${order[i]} +${this.taste[order[i]].toFixed(3)}`);
      }
    }
    for (let i = order.length - 1; i >= 0 && negative.length < 5; i--) {
      if (this.taste[order[i]] < -0.005) {
        negative.push(`#${order[i]} ${this.taste[order[i]].toFixed(3)}`);
      }
    }
    this.topPositive = positive;
    this.topNegative = negative;
  }

  /** 色块颜色：值越大越饱和；|v| < 0.01 视为零 */
  private tasteColor(value: number): string {
    const abs: number = Math.abs(value);
    if (abs < 0.01) {
      return TASTE_ZERO;
    }
    const alpha: number = 0.12 + 0.88 * Math.min(1, abs / 0.25);
    const rgb: string = value > 0 ? TASTE_POS : TASTE_NEG;
    return `rgba(${rgb},${alpha.toFixed(2)})`;
  }

  private barWidth(value: number): string {
    const pct: number = Math.min(100, Math.abs(value) / 3 * 100);
    return `${Math.max(2, Math.round(pct))}%`;
  }

  private barColor(value: number): string {
    return value >= 0 ? `rgba(${TASTE_POS},0.75)` : `rgba(${TASTE_NEG},0.75)`;
  }

  private timeText(ms: number): string {
    if (ms <= 0) {
      return '—';
    }
    const date: Date = new Date(ms);
    const pad = (n: number): string => n < 10 ? '0' + String(n) : String(n);
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} `
      + `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  }

  @Builder
  metricCell(label: string, value: string) {
    Column({ space: 2 }) {
      Text(value)
        .fontSize(17)
        .fontColor(C_TEXT)
        .maxLines(1)
        .textAlign(TextAlign.Start)
      Text(label)
        .fontSize(10.5)
        .fontColor(C_TEXT_WEAK)
        .textAlign(TextAlign.Start)
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 10, right: 10, top: 9, bottom: 9 })
    .backgroundColor(C_BG)
    .borderRadius(10)
  }

  @Builder
  sectionTitle(title: string, sub: string) {
    Column({ space: 2 }) {
      Text(title)
        .fontSize(15)
        .fontColor(C_TEXT)
        .width('100%')
        .textAlign(TextAlign.Start)
      if (sub.length > 0) {
        Text(sub)
          .fontSize(11)
          .fontColor(C_TEXT_WEAK)
          .width('100%')
          .textAlign(TextAlign.Start)
      }
    }
    .width('100%')
  }

  @Builder
  pairRow(pair: HeartPair, unit: string) {
    Row({ space: 8 }) {
      Text(pair.k.length > 0 ? pair.k : '(空)')
        .fontSize(12.5)
        .fontColor(C_TEXT)
        .width('34%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Start)
      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(8)
          .backgroundColor(C_BG)
          .borderRadius(4)
        Row()
          .width(this.barWidth(pair.v))
          .height(8)
          .backgroundColor(this.barColor(pair.v))
          .borderRadius(4)
      }
      .layoutWeight(1)
      .height(8)
      Text(pair.v.toFixed(2) + unit)
        .fontSize(11)
        .fontColor(C_TEXT_WEAK)
        .width(56)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .height(20)
  }

  @Builder
  keywordChips(words: string[], emptyText: string) {
    if (words.length === 0) {
      Text(emptyText)
        .fontSize(11.5)
        .fontColor(C_TEXT_WEAK)
        .width('100%')
        .textAlign(TextAlign.Start)
    } else {
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(words, (word: string) => {
          Text(word)
            .fontSize(12)
            .fontColor(C_TEXT)
            .padding({ left: 9, right: 9, top: 4, bottom: 4 })
            .margin({ right: 6, bottom: 6 })
            .backgroundColor(C_BG)
            .borderRadius(12)
        }, (word: string) => word)
      }
      .width('100%')
    }
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 14 }) {
          Column().height(this.topInset + 6).width('100%')

          // ---- 概览 ----
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              Column({ space: 2 }) {
                Text('画像概览')
                  .fontSize(15)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                Text('落盘 ' + this.timeText(this.savedAt))
                  .fontSize(11)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              Button('刷新')
                .height(30)
                .fontSize(12)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(8)
                .onClick(() => {
                  this.load();
                })
            }
            .width('100%')
            Row({ space: 8 }) {
              this.metricCell('更新步数', String(this.steps))
              this.metricCell('维度', this.dim > 0 ? String(this.dim) : '—')
              this.metricCell('口味', this.hasTaste ? '已建立' : '未建立')
            }
            .width('100%')
            Row({ space: 8 }) {
              this.metricCell('锚点权重', this.anchorW.toFixed(2))
              this.metricCell('播放数(30s+)', String(this.plays))
              this.metricCell('建池次数', String(this.builds))
            }
            .width('100%')
            Row({ space: 8 }) {
              this.metricCell('艺人亲和', String(this.artists.length))
              this.metricCell('跳过单曲', String(this.skips.length))
              this.metricCell('黑名单', String(this.blacklistCount))
            }
            .width('100%')
            if (this.message.length > 0) {
              Text(this.message)
                .fontSize(11)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 口味向量 ----
          Column({ space: 10 }) {
            this.sectionTitle('口味向量', '每格一维（128）；红=正、蓝=负、灰≈0，颜色越深绝对值越大')
            Row({ space: 6 }) {
              Text('红 正向').fontSize(10.5).fontColor(C_TEXT_WEAK)
              Text('蓝 负向').fontSize(10.5).fontColor(C_TEXT_WEAK)
              Text('灰 ≈0').fontSize(10.5).fontColor(C_TEXT_WEAK)
              Blank()
              Text('锚点 ' + this.anchorW.toFixed(2)).fontSize(10.5).fontColor(C_TEXT_WEAK)
            }
            .width('100%')
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.taste, (value: number) => {
                Column()
                  .width(16)
                  .height(16)
                  .margin({ right: 3, bottom: 3 })
                  .borderRadius(3)
                  .backgroundColor(this.tasteColor(value))
              }, (value: number, index: number) => `${index}:${value.toFixed(4)}`)
            }
            .width('100%')
            Divider().color(C_DIVIDER).width('100%')
            Row({ space: 12 }) {
              Column({ space: 3 }) {
                Text('正向 Top5')
                  .fontSize(11)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                ForEach(this.topPositive, (line: string) => {
                  Text(line).fontSize(11.5).fontColor(C_TEXT)
                    .width('100%').textAlign(TextAlign.Start)
                }, (line: string) => line)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              Column({ space: 3 }) {
                Text('负向 Top5')
                  .fontSize(11)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                ForEach(this.topNegative, (line: string) => {
                  Text(line).fontSize(11.5).fontColor(C_TEXT)
                    .width('100%').textAlign(TextAlign.Start)
                }, (line: string) => line)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 艺人亲和 ----
          Column({ space: 8 }) {
            this.sectionTitle('艺人亲和 Top12', '反馈累加；±3 封顶，负值来自跳过')
            if (this.artists.length === 0) {
              Text('还没有艺人亲和：听几首 / 导入一张歌单后再来')
                .fontSize(11.5).fontColor(C_TEXT_WEAK).width('100%').textAlign(TextAlign.Start)
            } else {
              ForEach(this.artists, (pair: HeartPair) => {
                this.pairRow(pair, '')
              }, (pair: HeartPair) => pair.k)
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 专辑亲和 ----
          Column({ space: 8 }) {
            this.sectionTitle('专辑亲和 Top8', '专辑按「专辑名」聚合，同名专辑会合并')
            if (this.albums.length === 0) {
              Text('还没有专辑亲和').fontSize(11.5).fontColor(C_TEXT_WEAK)
                .width('100%').textAlign(TextAlign.Start)
            } else {
              ForEach(this.albums, (pair: HeartPair) => {
                this.pairRow(pair, '')
              }, (pair: HeartPair) => pair.k)
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 跳过 / 曝光 ----
          Column({ space: 8 }) {
            this.sectionTitle('跳过与曝光', `跳过 ${this.skips.length} 首（≥1 次即进黑名单）；曝光 top8 是推出去最多的`)
            if (this.skips.length > 0) {
              ForEach(this.skips, (pair: HeartPair) => {
                Row({ space: 8 }) {
                  Text(pair.k).fontSize(12).fontColor(C_TEXT).layoutWeight(1)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(pair.v.toFixed(0) + ' 次').fontSize(11).fontColor(C_TEXT_WEAK)
                }
                .width('100%')
                .height(20)
              }, (pair: HeartPair) => pair.k)
            } else {
              Text('没有跳过记录').fontSize(11.5).fontColor(C_TEXT_WEAK)
                .width('100%').textAlign(TextAlign.Start)
            }
            if (this.exposure.length > 0) {
              Divider().color(C_DIVIDER).width('100%')
              Text('曝光最多')
                .fontSize(11).fontColor(C_TEXT_WEAK).width('100%').textAlign(TextAlign.Start)
              ForEach(this.exposure, (pair: HeartPair) => {
                Row({ space: 8 }) {
                  Text(pair.k).fontSize(12).fontColor(C_TEXT).layoutWeight(1)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(pair.v.toFixed(0) + ' 次').fontSize(11).fontColor(C_TEXT_WEAK)
                }
                .width('100%')
                .height(20)
              }, (pair: HeartPair) => pair.k)
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 关键词 / 自述 ----
          Column({ space: 8 }) {
            this.sectionTitle('关键词与自述', '用户词优先；云端词有 6h TTL')
            Text('用户词').fontSize(11).fontColor(C_TEXT_WEAK)
              .width('100%').textAlign(TextAlign.Start)
            this.keywordChips(this.keywordUser, '没有用户关键词')
            Text('云端词').fontSize(11).fontColor(C_TEXT_WEAK)
              .width('100%').textAlign(TextAlign.Start)
            this.keywordChips(this.keywordCloud, '没有云端关键词')
            Divider().color(C_DIVIDER).width('100%')
            Text(this.desc.length > 0 ? this.desc : '没有自述')
              .fontSize(12.5)
              .fontColor(this.desc.length > 0 ? C_TEXT_SUB : C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            Text('最近自动重算 ' + this.timeText(this.lastAutoRefreshAt))
              .fontSize(10.5)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          HintText({
            text: '这一页只读：口味来自本地播放/收藏反馈与导入歌单；'
              + '想改口味去「画像与关键词」，想出歌/候选池去「候选池」页。',
          })

          Column().height(this.bottomInset + 20).width('100%')
        }
        .width('100%')
        .padding({ left: 12, right: 12 })
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F4F4F6')
  }
}
