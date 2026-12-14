/**
 * 智能打标（心动模式的独立下级页）
 *
 * 从「心动模式与画像」页点进来。页面上三块：
 *   1. 总开关 + 标签个数
 *   2. 手动触发 / 清空缓存
 *   3. 标签库备份到 WebDAV（整库单文件）
 *
 * 为什么单独成页：这一套（本地标记 → 初筛 → 云端打标 → 回填重排 → 备份）
 * 有 4 个开关和 4 个按钮，塞在「心动模式与画像」里会把主线（开关/画像/召回）
 * 挤到看不见。
 */
import { SongItem } from '../core/player/PlaySession';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { HeartSettings } from '../core/heart/HeartSettings';
import { TagService } from '../core/tag/TagService';
import { TagStore } from '../core/tag/TagStore';
import { TagSync } from '../core/tag/TagSync';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HintText } from '../ui/SettingWidgets';

/** 语义层至少要 风格/情绪/语种/年代/速度 五个维度 */
const TAG_COUNTS: number[] = [5, 6];

@Component
export struct TagSettingsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink('recommend_tag_mode') tagMode: boolean = false;

  @State tagCount: number = 3;
  @State status: string = '';
  @State busy: boolean = false;
  @State syncBusy: boolean = false;
  @State syncStatus: string = '';
  @State storeCount: number = 0;
  @State llmCount: number = 0;

  aboutToAppear(): void {
    const hs: HeartSettings = HeartSettings.getInstance();
    this.tagMode = hs.tagMode();
    this.tagCount = hs.tagCount();
    if (this.tagCount < 5) {
      this.tagCount = 5;
      hs.setTagCount(5);
    }
    this.refreshCounts();
    if (this.tagStoreSize() > 0) {
      this.status = `已有 ${this.tagStoreSize()} 首标签（模型打过 ${this.tagLlmCount()} 首）`;
    }
  }

  private tagStoreSize(): number {
    return TagStore.getInstance().size();
  }

  private tagLlmCount(): number {
    return TagStore.getInstance().llmCount();
  }

  private refreshCounts(): void {
    this.storeCount = this.tagStoreSize();
    this.llmCount = this.tagLlmCount();
  }

  private runTaggingNow(): void {
    if (this.busy) {
      return;
    }
    if (!HeartSettings.getInstance().tagMode()) {
      this.status = '先打开上面的开关';
      return;
    }
    if (HeartSettings.getInstance().cloudKey().trim().length === 0) {
      this.status = '没配云端 Key：去「云端模型配置」填一下（不填也能跑规则标签）';
    }
    const items: SongItem[] = sharedHeartRadio().allPool;
    if (items.length === 0) {
      this.status = '候选池是空的：先去探索页「换新」建池';
      return;
    }
    this.busy = true;
    this.status = `打标中…（池子 ${items.length} 首）`;
    const startedAt: number = Date.now();
    void TagService.getInstance().run(items, () => {
      this.busy = false;
      this.refreshCounts();
      this.status = `完成：${TagService.getInstance().status()}（总 ${Date.now() - startedAt}ms）`;
    });
  }

  private syncTagLib(up: boolean): void {
    if (this.syncBusy) {
      return;
    }
    if (up && this.tagStoreSize() === 0) {
      this.syncStatus = '标签库是空的：先打标再备份';
      return;
    }
    this.syncBusy = true;
    this.syncStatus = up ? '备份中…' : '恢复中…';
    const job = up ? TagSync.getInstance().upload() : TagSync.getInstance().download();
    void job.then((r) => {
      this.syncBusy = false;
      this.syncStatus = r.message;
      this.refreshCounts();
    }).catch((e: Object) => {
      this.syncBusy = false;
      this.syncStatus = '失败：' + String(e);
    });
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(this.topInset + 6).width('100%')

        // ---- 开关与标签个数 ----
        Column({ space: 10 }) {
          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text('智能打标')
                .fontSize(15)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.tagMode ? '开：规则标注 + 初筛 + 云端打标 + 回填重排' : '关：整条链路都不跑')
                .fontSize(12)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.tagMode })
              .selectedColor(C_RED)
              .onChange((on: boolean) => {
                this.tagMode = on;
                HeartSettings.getInstance().setTagMode(on);
                this.status = on ? '已开启：下次建池会对候选池打标' : '已关闭：不再打标，排序回到原样';
              })
          }
          .width('100%')

          Row({ space: 8 }) {
            Text('标签个数')
              .fontSize(13)
              .fontColor(C_TEXT)
            ForEach(TAG_COUNTS, (n: number) => {
              Text(String(n))
                .fontSize(12)
                .fontColor(this.tagCount === n ? Color.White : C_TEXT)
                .backgroundColor(this.tagCount === n ? C_RED : C_BG)
                .borderRadius(12)
                .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                .onClick(() => {
                  this.tagCount = n;
                  HeartSettings.getInstance().setTagCount(n);
                })
            }, (n: number) => 'tagc_' + n)
            Blank()
          }
          .width('100%')

          HintText({
            text: '本地先按词表标版本/语种/时长（免费、准），伴奏类直接过滤；'
              + '云端模型再补 风格/情绪/语种/年代/速度（场景可选），至少 5 个标签。'
              + '旧版 llm 缓存会一次性重问扩维；有缓存后只打新歌。',
          })
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 手动操作 ----
        Column({ space: 10 }) {
          Text(`标签缓存 ${this.storeCount} 首（其中模型打过 ${this.llmCount} 首）`)
            .fontSize(13)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 8 }) {
            Button(this.busy ? '打标中…' : '给当前池打标')
              .height(38)
              .fontSize(13)
              .fontColor(Color.White)
              .backgroundColor(C_RED)
              .borderRadius(10)
              .enabled(!this.busy)
              .onClick(() => {
                this.runTaggingNow();
              })
            Button('清空标签缓存')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                TagStore.getInstance().clear();
                this.refreshCounts();
                this.status = '标签缓存已清空';
              })
            Blank()
          }
          .width('100%')
          if (this.status.length > 0) {
            Text(this.status)
              .fontSize(12)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 备份 ----
        Column({ space: 10 }) {
          Text('标签库备份')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          HintText({
            text: '整库备份成网盘上的一个文件（listen-config/tags/song_tags.json）。'
              + '实测 946 首约 67KB，PUT 一次 1 秒。数据涨到 8MB（约 12 万首）时会提示切换到分片上传。',
          })
          Row({ space: 8 }) {
            Button(this.syncBusy ? '同步中…' : '备份到网盘')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .enabled(!this.syncBusy)
              .onClick(() => {
                this.syncTagLib(true);
              })
            Button('从网盘恢复')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .enabled(!this.syncBusy)
              .onClick(() => {
                this.syncTagLib(false);
              })
            Blank()
          }
          .width('100%')
          if (this.syncStatus.length > 0) {
            Text(this.syncStatus)
              .fontSize(12)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        Column().height(this.bottomInset + 20).width('100%')
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    .backgroundColor('#F4F4F6')
  }
}
