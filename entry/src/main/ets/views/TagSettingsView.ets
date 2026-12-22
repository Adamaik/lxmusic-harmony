/**
 * 智能打标（心动模式的独立下级页 · 基础部分）
 *
 * 页面上三块：
 *   1. 总开关 + 维度配额说明
 *   2. 手动触发 / 校验 / 清空缓存
 *   3. 标签库备份到 WebDAV（整库单文件）
 *
 * 实验开关（歌词判语种 / 打标最短间隔 / 云端思考 / 云端归一 / 标签维度选择）
 * 已挪到「心动模式与画像 → 高级设置」；不动它们就按默认值跑。
 */
import { SongItem } from '../core/player/PlaySession';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { RecommendSettings } from '../core/settings/RecommendSettings';
import { HeartSettings } from '../core/heart/HeartSettings';
import { TagService } from '../core/tag/TagService';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { TagAudit, TagDimStat, TagStore } from '../core/tag/TagStore';
import { TagSync } from '../core/tag/TagSync';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HintText } from '../ui/SettingWidgets';

@Component
export struct TagSettingsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink('recommend_tag_mode') tagMode: boolean = false;

  @State status: string = '';
  @State busy: boolean = false;
  @State syncBusy: boolean = false;
  @State syncStatus: string = '';
  @State storeCount: number = 0;
  @State llmCount: number = 0;

  aboutToAppear(): void {
    const rs: RecommendSettings = RecommendSettings.getInstance();
    this.tagMode = rs.isTagMode();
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

  /**
   * 校验标签库：统计库内 / 别名可修 / 库外，并把能按别名修的**就地改写**
   *
   * 为什么需要：模型/历史数据里会混进「古风流行」「国风女声」这类组合词，
   * 它们会让画像表里同一个意思占多个坑。校验一次能看清覆盖率，顺手把能修的修掉。
   */
  private auditTags(): void {
    const audit: TagAudit = TagStore.getInstance().audit();
    // 先把能按别名修的修掉，再给裸词补维度前缀（顺序不能反：别名可能映射成别的词）
    const fixed: number = TagStore.getInstance().normalizeAll();
    const prefixed: number = TagStore.getInstance().prefixAllDimensions();
    this.refreshCounts();
    const coverage: string = audit.words > 0
      ? (audit.known * 100 / audit.words).toFixed(2) + '%'
      : '—';
    this.status = `校验完成：${audit.songs} 首 / ${audit.words} 个标签`
      + `｜库内 ${audit.known}（${coverage}）`
      + `｜别名可修 ${audit.fixable}（已修 ${fixed} 首）`
      + `｜补维度前缀 ${prefixed} 首`
      + `｜库外 ${audit.unknown}`
      + (audit.top.length > 0 ? `\n库外 Top：${audit.top.join('、')}` : '');
    hilog.info(0x0001, 'TagSettings', '校验完成：%{public}s', this.status);
    hilog.info(0x0001, 'TagSettings', '补维度前缀：%{public}d 首', prefixed);
    /*
     * 维度分布：回答「这一库标签到底覆盖了哪些维度、每个维度主要是哪几个词」。
     * 维度多但不均衡时，画像会被某一个维度主导（比如全是风格），值得看一眼。
     */
    const stats: TagDimStat[] = TagStore.getInstance().dimensionStats();
    let total: number = 0;
    for (const st of stats) {
      total += st.count;
    }
    let dist: string = '';
    for (const st of stats) {
      const pct: string = total > 0 ? (st.count * 100 / total).toFixed(1) + '%' : '—';
      dist += `\n· ${st.dim}：${st.count} 个（${pct}，${st.words} 种）`
        + (st.top.length > 0 ? `\n    ${st.top.slice(0, 5).join('、')}` : '');
      hilog.info(0x0001, 'TagSettings', '维度 %{public}s：%{public}d 个（%{public}s，%{public}d 种）Top %{public}s',
        st.dim, st.count, pct, st.words, st.top.slice(0, 5).join('、'));
    }
    this.status += `\n\n各维度分布：${dist}`;
  }

  private runTaggingNow(): void {
    if (this.busy) {
      return;
    }
    if (!RecommendSettings.getInstance().isTagMode()) {
      this.status = '先打开上面的开关';
      return;
    }
    if (RecommendSettings.getInstance().getAiCloudKey().trim().length === 0) {
      this.status = '没配云端 Key：去「高级设置 - 云端模型配置」填一下（不填也能跑规则标签）';
    }
    const items: SongItem[] = sharedHeartRadio().allPool;
    if (items.length === 0) {
      this.status = '候选池是空的：先去探索页「换新」建池';
      return;
    }
    this.busy = true;
    this.status = `打标中…（池子 ${items.length} 首）`;
    const startedAt: number = Date.now();
    void TagService.getInstance().run(items, null, () => {
      this.busy = false;
      this.refreshCounts();
      this.status = `完成：${TagService.getInstance().status()}（总 ${Date.now() - startedAt}ms）`;
    });
  }

  /** 合并：本地 ∪ 网盘（同 key 取较新），合完回写网盘 */
  private mergeTagLib(): void {
    if (this.syncBusy) {
      return;
    }
    this.syncBusy = true;
    this.syncStatus = '合并中…';
    void TagSync.getInstance().mergeWithCloud().then((r) => {
      this.syncBusy = false;
      this.syncStatus = r.message;
      this.refreshCounts();
    }).catch((e: Object) => {
      this.syncBusy = false;
      this.syncStatus = '合并失败：' + String(e);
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

        // ---- 总开关与维度配额 ----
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

          HintText({
            text: '每首歌的标签由维度配额决定（默认 风格 1-2 + 情绪 2 + 语种 1 + 年代 1 + 场景 2'
              + ' + 主题 1 + 速度 1，共 9–10 个），不再用「标签个数」限制总数。\n'
              + '模型返回缺维度会自动补问一次；仍缺的维度填「未知」，但维度不省略。',
          })
          HintText({
            text: '本地先按词表标版本/语种/时长（免费、准），伴奏类直接过滤；'
              + '其余歌曲按启用维度批量交给云端模型（100 首一次，按维度分字段输出），'
              + '缺维度自动补问，回来后按标签加权重排。实验开关在「高级设置」里。',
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
            Button('校验标签库')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.auditTags();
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
            Button(this.syncBusy ? '合并中…' : '合并网盘标签')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .enabled(!this.syncBusy)
              .onClick(() => {
                this.mergeTagLib();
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
