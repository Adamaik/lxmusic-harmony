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
import { RecommendSettings } from '../core/settings/RecommendSettings';
import { HeartSettings } from '../core/heart/HeartSettings';
import { TagService } from '../core/tag/TagService';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { TagAudit, TagDimStat, TagStore } from '../core/tag/TagStore';
import { TagSync } from '../core/tag/TagSync';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HintText } from '../ui/SettingWidgets';

const TAG_COUNTS: number[] = [2, 3, 4, 5, 6];

@Component
export struct TagSettingsView {
  /** 壳层给的跳转回调（标签维度说明页） */
  onNavigate: (action: string) => void = () => {};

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
  /** 打标最短间隔（秒） */
  @StorageLink('recommend_tag_interval') tagInterval: number = 180;
  /** 实验：歌词判语种 */
  @StorageLink('recommend_lyric_lang') lyricLang: boolean = true;
  /** 云端打标是否开思考 */
  @StorageLink('recommend_ai_thinking') aiThinking: boolean = false;
  /** 库外标签是否走云端归一 */
  @StorageLink('recommend_tag_cloud_norm') cloudNorm: boolean = false;

  aboutToAppear(): void {
    const rs: RecommendSettings = RecommendSettings.getInstance();
    const hs: HeartSettings = HeartSettings.getInstance();
    this.tagMode = rs.isTagMode();
    this.tagCount = rs.getTagCount();
    this.tagInterval = hs.tagIntervalSec();
    this.lyricLang = hs.lyricLang();
    this.aiThinking = hs.aiThinking();
    this.cloudNorm = hs.tagCloudNorm();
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

  private intervalLabel(sec: number): string {
    if (sec < 60) {
      return `${sec} 秒`;
    }
    const min: number = Math.floor(sec / 60);
    return `${min} 分钟`;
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

          // ---- 实验功能：歌词判语种 ----
          Row({ space: 8 }) {
            Toggle({ type: ToggleType.Switch, isOn: this.lyricLang })
              .selectedColor(C_RED)
              .onChange((on: boolean) => {
                this.lyricLang = on;
      HeartSettings.getInstance().setLyricLang(on);
                this.status = on
                  ? '已开启：用歌词判语种（下次打标生效）'
                  : '已关闭：语种仍按歌名/模型判断';
              })
            Column({ space: 2 }) {
              Text('歌词判语种（实验）')
                .fontSize(14)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.lyricLang ? '开：粤语/日语/韩语按歌词用字判，比看歌名准' : '关：不改语种标签')
                .fontSize(11.5)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .layoutWeight(1)
          }
          .width('100%')
          HintText({
            text: '为什么算实验：判据是「歌词里有没有某些用字」——'
              + '粤语看「嘅/咗/唔/啲」、日语看假名、韩语看韩文、纯拉丁算欧美。\n'
              + '歌名里全是汉字时（如《純愛エンドレス》《불꽃》），只有歌词能分出语种；'
              + '但纯音乐、无人声说唱、歌词没上传的歌会判不出来，所以默认开、可关。\n'
              + '关掉后：语种仍由歌名文字与模型判断，纯音乐/片段这些客观标签不受影响。',
          })

          // ---- 打标最短间隔（标题与选项各占一行）----
          Column({ space: 8 }) {
            Text('打标最短间隔')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 6 }) {
              ForEach([60, 180, 360, 720], (sec: number) => {
                Text(this.intervalLabel(sec))
                  .fontSize(12.5)
                  .fontColor(this.tagInterval === sec ? Color.White : C_TEXT)
                  .backgroundColor(this.tagInterval === sec ? C_RED : C_BG)
                  .borderRadius(8)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.tagInterval = sec;
      HeartSettings.getInstance().setTagIntervalSec(sec);
                    this.status = `打标最短间隔：${this.intervalLabel(sec)}`;
                  })
              }, (sec: number) => 'iv_' + sec + '_' + this.tagInterval)
            }
            .width('100%')
          }
          .width('100%')
          HintText({
            text: '一次建池会分 5 步增量入库，每步都可能触发打标。间隔就是「两次打标之间至少隔多久」，'
              + '防止一轮建池连跑 5 轮模型。\n'
              + '60 秒：频繁换新时更及时，但更费 token；180 秒（默认）够覆盖一轮建池；'
              + '360/720 秒更省，代价是新歌的标签要晚点才生效。',
          })

          // ---- 标签维度入口 ----
          Button('标签维度说明与选择 ›')
            .width('100%')
            .height(40)
            .fontSize(13)
            .fontColor(C_TEXT)
            .backgroundColor(C_BG)
            .borderRadius(10)
            .onClick(() => {
              this.onNavigate('tag_dims');
            })

          // ---- 云端思考模式（默认关）----
          Row({ space: 8 }) {
            Toggle({ type: ToggleType.Switch, isOn: this.aiThinking })
              .selectedColor(C_RED)
              .onChange((on: boolean) => {
                this.aiThinking = on;
      HeartSettings.getInstance().setAiThinking(on);
                this.status = on
                  ? '已开启思考：标签更细，但费用约 5 倍、耗时约 6 倍'
                  : '已关闭思考：打标快且便宜（推荐）';
              })
            Column({ space: 2 }) {
              Text('云端思考模式')
                .fontSize(14)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.aiThinking ? '开：多 1~2 个泛标签，费用约 5 倍' : '关：直接出标签（默认）')
                .fontSize(11.5)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .layoutWeight(1)
          }
          .width('100%')
          HintText({
            text: '实测同一批 20 首：关思考 1045ms / 输出 307 tokens；开思考 6705ms / 1638 tokens。\n'
              + '标签内容只有 3/20 完全一致，差异几乎都是「多给一两个泛标签」（流行/热血/思念），'
              + '信息量提升有限。所以默认关；想要更细的标签再打开。',
          })

          HintText({
            text: '本地先按词表标版本/语种/时长（免费、准），伴奏类直接过滤；'
              + '剩下的风格/情绪/场景批量交给云端模型（100 首一次），回来后按标签加权重排。'
              + '3000 首全量约 ¥0.2（空闲时段），有缓存后只打新歌。',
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

          // ---- 云端归一（库外标签映射，默认关）----
          Row({ space: 8 }) {
            Toggle({ type: ToggleType.Switch, isOn: this.cloudNorm })
              .selectedColor(C_RED)
              .onChange((on: boolean) => {
                this.cloudNorm = on;
      HeartSettings.getInstance().setTagCloudNorm(on);
                this.status = on
                  ? '已开启：库外标签会问云端映射并入库（下次直接命中）'
                  : '已关闭：库外标签原样保留';
              })
            Column({ space: 2 }) {
              Text('库外标签云端归一')
                .fontSize(14)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.cloudNorm ? '开：模型吐出「华语流行」这类词会映射成标准标签' : '关：原样保留，不额外花钱')
                .fontSize(11.5)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .layoutWeight(1)
          }
          .width('100%')
          HintText({
            text: '标签库是固定枚举（风格 16 / 情绪 11 / 场景 10 / 语种 8 / 版本 6 …）。'
              + '模型返回的词不在库里时：先查人工别名表（如「华语流行→流行」「国风→古风」），'
              + '仍查不到的，开启本项后批量问一次云端「映射到最接近的标准词」，'
              + '结果存进 tag_alias.json，之后直接命中、不再花钱。\n'
              + '建议：先点「校验标签库」看库外词数量 —— 个位数就别开（人工补别名即可），'
              + '超过 20 个再开一次，映射完可以关掉。',
          })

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
