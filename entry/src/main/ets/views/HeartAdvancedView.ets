/**
 * 心动模式 · 高级设置
 *
 * 从「候选池 / 画像与关键词 / 智能打标」三页里把**引擎参数、护栏与实验开关**收进来：
 * 基础页只留总开关、池子大小、两种冷却、关键词来源与三个入口。
 *
 * 本页所有开关都有默认值（RecommendSettings / HeartSettings 里的默认），
 * 用户不动它们就按默认跑；改动只写回设置，不改变任何默认。
 */
import { LengthMetrics } from '@kit.ArkUI';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { HintText, ToggleSetting } from '../ui/SettingWidgets';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { HeartSettings } from '../core/heart/HeartSettings';
import { ProfileService } from '../core/heart/ProfileService';
import { HeartDiag } from '../core/heart/HeartDiag';

/**
 * 高级设置（设置 → 心动模式与画像 → 高级设置）
 *
 * 卡片顺序与原来三页一致：原唱优先 → 种子模式与召回护栏 → 探索/保守 →
 * 收藏歌与展示冷却 → 关键词更新策略 → 智能打标实验项 → 候选池维护与诊断 →
 * 只读视图与云端模型入口。
 */
@Component
export struct HeartAdvancedView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /** 壳层给的跳转回调（发现相似 / 标签维度 / 画像可视化 / 云端模型配置） */
  onNavigate: (action: string) => void = (_action: string) => {};
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;

  // ---- 原唱优先 ----
  @State preferOriginal: boolean = true;
  // ---- 种子模式与召回护栏 ----
  @State seedEnabled: boolean = true;
  @State seedChannels: boolean = true;
  @State seedPlaylists: boolean = true;
  @State seedShare: boolean = true;
  @State seedSharePercent: number = 40;
  @State seedFeedback: boolean = true;
  @State similarRecall: boolean = false;
  @State similarSeeds: number = 40;
  @State artistCap: boolean = true;
  @State artistCapPerBatch: number = 2;
  // ---- 探索 / 保守 ----
  @State explorePercent: number = 15;
  @State newSongPercent: number = 0;
  @State eraDiversity: boolean = false;
  @State albumDiversity: boolean = false;
  // ---- 收藏歌与展示冷却 ----
  @State likedSpread: boolean = true;
  @State likedDropPercent: number = 100;
  @State collectedChannel: boolean = false;
  @State shownCooldown: boolean = true;
  @State shownMinutes: number = 120;
  @State kwRefreshOnReload: boolean = true;
  @State tasteCheckup: boolean = true;
  // ---- 关键词更新策略（A/B/C）----
  @State kwExpire: boolean = false;
  @State kwExpireDays: number = 14;
  @State kwDecay: boolean = true;
  @State kwDecayBuilds: number = 8;
  @State kwAuto: boolean = false;
  @State kwAutoPlays: number = 60;
  @State kwPeriodicDays: number = 0;
  @State kwWindow: number = 300;
  /** 关键词生成方式：auto / rule / llm */
  @State keywordGenMode: string = 'auto';
  // ---- 智能打标实验项 ----
  @State lyricLang: boolean = true;
  @State aiThinking: boolean = false;
  @State cloudNorm: boolean = false;
  @State tagInterval: number = 180;
  // ---- 候选池维护与诊断 ----
  @State busy: boolean = false;
  @State message: string = '';
  @State diagStatus: string = '';

  aboutToAppear(): void {
    const hs = HeartSettings.getInstance();
    this.preferOriginal = hs.preferOriginal();
    this.seedEnabled = hs.seedEnabled();
    this.seedChannels = hs.seedUseChannels();
    this.seedPlaylists = hs.seedUsePlaylists();
    this.seedShare = hs.seedShareEnabled();
    this.seedSharePercent = hs.seedSharePercent();
    this.seedFeedback = hs.seedFeedbackDiscount();
    this.similarRecall = hs.similarRecallEnabled();
    this.similarSeeds = hs.similarSeedCount();
    this.artistCap = hs.artistCapEnabled();
    this.artistCapPerBatch = hs.artistCapPerBatch();
    this.explorePercent = hs.explorePercent();
    this.newSongPercent = hs.newSongPercent();
    this.eraDiversity = hs.eraDiversity();
    this.albumDiversity = hs.albumDiversity();
    this.likedSpread = hs.likedSpread();
    this.likedDropPercent = hs.likedDropPercent();
    this.collectedChannel = hs.collectedChannel();
    this.shownCooldown = hs.shownCooldownEnabled();
    this.shownMinutes = hs.shownCooldownMinutes();
    this.kwRefreshOnReload = hs.kwRefreshOnReload();
    this.tasteCheckup = hs.tasteCheckupEnabled();
    this.kwExpire = hs.kwExpireEnabled();
    this.kwExpireDays = hs.kwExpireDays();
    this.kwDecay = hs.kwDecayEnabled();
    this.kwDecayBuilds = hs.kwDecayBuilds();
    this.kwAuto = hs.kwAutoRefreshEnabled();
    this.kwAutoPlays = hs.kwAutoRefreshPlays();
    this.kwPeriodicDays = hs.kwPeriodicDays();
    this.kwWindow = hs.kwRecentWindow();
    this.keywordGenMode = hs.keywordGenMode();
    this.lyricLang = hs.lyricLang();
    this.aiThinking = hs.aiThinking();
    this.cloudNorm = hs.tagCloudNorm();
    this.tagInterval = hs.tagIntervalSec();
  }

  /** 打标间隔（秒）→ 文案 */
  private intervalLabel(sec: number): string {
    if (sec < 60) {
      return `${sec} 秒`;
    }
    return `${Math.floor(sec / 60)} 分钟`;
  }

  /** 定期重算的天数文案 */
  private periodicDaysLabel(days: number): string {
    return days === 0 ? '关闭' : (days + ' 天');
  }

  /** 手动重新加载候选池（走 HeartRadio.reloadPool，跳过单飞与写盘节流） */
  private async reloadPool(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.message = '正在重新加载候选池…';
    try {
      const n: number = await sharedHeartRadio().reloadPool();
      this.message = n > 0 ? ('候选池已重建：' + n + ' 首')
        : '重建失败：没有召回到候选（检查网络或登录态）';
    } catch (e) {
      this.message = '重建失败：' + (e instanceof Error ? e.message : String(e));
    } finally {
      this.busy = false;
    }
  }

  build() {
    Column() {
      Scroll() {
        Flex({
          direction: FlexDirection.Column,
          alignItems: ItemAlign.Start,
          space: { main: LengthMetrics.vp(14), cross: LengthMetrics.vp(14) },
        }) {
          Column().height(this.topInset + 6).width('100%')

          // ---- 原唱优先 ----
          Column({ space: 8 }) {
            ToggleSetting({
              label: '原唱优先（实验）',
              value: this.preferOriginal,
              onPick: (next: boolean) => {
                this.preferOriginal = next;
                HeartSettings.getInstance().setPreferOriginal(next);
              },
            })
            HintText({
              text: '开启后：同名歌曲优先保留原唱，翻唱 / Live / 伴奏 / 片段在推荐里降权；'
                + '关掉则所有版本平等竞争。改动在心动模式下一次刷新候选池时生效。默认开。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 种子模式（以歌找歌）与防固化护栏 ----
          Column({ space: 10 }) {
            Text('种子模式（以歌找歌）')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            ToggleSetting({
              label: '启用种子模式',
              value: this.seedEnabled,
              onPick: (next: boolean) => {
                this.seedEnabled = next;
                HeartSettings.getInstance().setSeedEnabled(next);
              },
            })
            ToggleSetting({
              label: '同歌手 / 关键词单曲召回',
              value: this.seedChannels,
              onPick: (next: boolean) => {
                this.seedChannels = next;
                HeartSettings.getInstance().setSeedUseChannels(next);
              },
            })
            ToggleSetting({
              label: '关键词歌单召回',
              value: this.seedPlaylists,
              onPick: (next: boolean) => {
                this.seedPlaylists = next;
                HeartSettings.getInstance().setSeedUsePlaylists(next);
              },
            })
            Row({ space: 8 }) {
              Text('种子占比上限')
                .fontSize(13)
                .fontColor(C_TEXT)
              Blank()
              ForEach([20, 40, 60, 80], (pct: number) => {
                Text(`${pct}%`)
                  .fontSize(12)
                  .fontColor(this.seedShare && this.seedSharePercent === pct ? Color.White : C_TEXT)
                  .backgroundColor(this.seedShare && this.seedSharePercent === pct ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.seedShare = true;
                    this.seedSharePercent = pct;
                    HeartSettings.getInstance().setSeedShare(true, pct);
                  })
              }, (pct: number) => 'seedpct_' + pct)
            }
            .width('100%')
            HintText({
              text: '防「越听越窄」：种子候选最多占池子这么多，其余仍按画像召回。',
            })
            ToggleSetting({
              label: '种子会话反馈 ×0.5',
              value: this.seedFeedback,
              onPick: (next: boolean) => {
                this.seedFeedback = next;
                HeartSettings.getInstance().setSeedFeedbackDiscount(next);
              },
            })
            ToggleSetting({
              label: '相似歌曲补充召回（QQ，非官方）',
              value: this.similarRecall,
              onPick: (next: boolean) => {
                this.similarRecall = next;
                HeartSettings.getInstance().setSimilarRecall(next);
              },
            })
            Row({ space: 8 }) {
              Text('相似种子数')
                .fontSize(13)
                .fontColor(C_TEXT)
              Blank()
              ForEach([20, 30, 40], (n: number) => {
                Text(`${n} 首`)
                  .fontSize(12)
                  .fontColor(this.similarRecall && this.similarSeeds === n ? Color.White : C_TEXT)
                  .backgroundColor(this.similarRecall && this.similarSeeds === n ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.similarRecall = true;
                    this.similarSeeds = n;
                    HeartSettings.getInstance().setSimilarRecall(true);
                    HeartSettings.getInstance().setSimilarSeedCount(n);
                  })
              }, (n: number) => 'similarseeds_' + n)
            }
            .width('100%')
            HintText({
              text: '用最近 N 首历史做种子，调 QQ「相似歌曲」接口一跳扩散（每次最多 5 首/种子），'
                + '与同歌手、关键词召回合并去重。匿名可用，但属非官方接口、随时可能失效；'
                + '失败或版权受限会自动跳过，不影响其它召回。默认关。',
            })
            Row({ space: 8 }) {
              Text('同艺人每批上限')
                .fontSize(13)
                .fontColor(C_TEXT)
              Blank()
              Toggle({ type: ToggleType.Switch, isOn: this.artistCap })
                .onChange((on: boolean) => {
                  this.artistCap = on;
                  HeartSettings.getInstance().setArtistCap(on, this.artistCapPerBatch);
                })
              ForEach([1, 2, 3], (cap: number) => {
                Text(`${cap} 首`)
                  .fontSize(12)
                  .fontColor(this.artistCap && this.artistCapPerBatch === cap ? Color.White : C_TEXT)
                  .backgroundColor(this.artistCap && this.artistCapPerBatch === cap ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.artistCap = true;
                    this.artistCapPerBatch = cap;
                    HeartSettings.getInstance().setArtistCap(true, cap);
                  })
              }, (cap: number) => 'artistcap_' + cap)
            }
            .width('100%')
            Button('发现相似（选一首歌当种子）›')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('seed_discover');
              })
            HintText({
              text: '从最近听过的歌里选一首，按「同歌手 + 风格关键词 + 关键词歌单」三路重建候选池。'
                + '三条护栏（种子占比、同艺人上限、反馈折扣）都在出歌时生效。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 探索 / 保守 ----
          Column({ space: 10 }) {
            Text('探索 / 保守')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Column({ space: 8 }) {
              Text('探索比例（ε）')
                .fontSize(13)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach([0, 5, 10, 15, 20, 30, 40], (pct: number) => {
                  Text(`${pct}%`)
                    .fontSize(12)
                    .fontColor(this.explorePercent === pct ? Color.White : C_TEXT)
                    .backgroundColor(this.explorePercent === pct ? C_RED : C_BG)
                    .borderRadius(12)
                    .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                    .margin({ right: 8, bottom: 8 })
                    .onClick(() => {
                      this.explorePercent = pct;
                      HeartSettings.getInstance().setExplorePercent(pct);
                    })
                }, (pct: number) => 'explore_' + pct)
              }
              .width('100%')
            }
            .width('100%')
            HintText({
              text: '每批里有这么大概率故意挑榜单靠后的歌（ε-greedy）。'
                + '0% 最保守；15% 默认；越高越愿意尝试新方向。',
            })
            Column({ space: 8 }) {
              Text('每批新歌比例下限')
                .fontSize(13)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach([0, 10, 20, 30, 50], (pct: number) => {
                  Text(`${pct}%`)
                    .fontSize(12)
                    .fontColor(this.newSongPercent === pct ? Color.White : C_TEXT)
                    .backgroundColor(this.newSongPercent === pct ? C_RED : C_BG)
                    .borderRadius(12)
                    .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                    .margin({ right: 8, bottom: 8 })
                    .onClick(() => {
                      this.newSongPercent = pct;
                      HeartSettings.getInstance().setNewSongPercent(pct);
                    })
                }, (pct: number) => 'newsong_' + pct)
              }
              .width('100%')
            }
            .width('100%')
            HintText({
              text: '不足时用分数最高的新歌 / 新来源歌替换批尾的非新歌；'
                + '0%（默认）不强制，完全按打分。',
            })
            ToggleSetting({
              label: '年代多样性（同年代每批最多一半）',
              value: this.eraDiversity,
              onPick: (next: boolean) => {
                this.eraDiversity = next;
                HeartSettings.getInstance().setEraDiversity(next);
              },
            })
            ToggleSetting({
              label: '专辑多样性（同专辑每批最多四分之一）',
              value: this.albumDiversity,
              onPick: (next: boolean) => {
                this.albumDiversity = next;
                HeartSettings.getInstance().setAlbumDiversity(next);
              },
            })
            HintText({
              text: '年代 / 专辑字段只有平台给了才生效，没有字段的歌不参与上限；'
                + '两项默认关闭。与上方「同艺人每批上限」一起构成探索护栏。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 收藏歌与展示冷却 ----
          Column({ space: 10 }) {
            Text('收藏歌与展示冷却')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            ToggleSetting({
              label: '收藏的歌均匀打散',
              value: this.likedSpread,
              onPick: (next: boolean) => {
                this.likedSpread = next;
                HeartSettings.getInstance().setLikedSpread(next);
              },
            })
            Row({ space: 8 }) {
              Text('收藏过的歌怎么处理')
                .fontSize(13)
                .fontColor(C_TEXT)
              Blank()
              ForEach([0, 50, 100], (pct: number) => {
                Text(`${pct}%`)
                  .fontSize(12)
                  .fontColor(this.likedDropPercent === pct ? Color.White : C_TEXT)
                  .backgroundColor(this.likedDropPercent === pct ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.likedDropPercent = pct;
                    HeartSettings.getInstance().setLikedDropPercent(pct);
                  })
              }, (pct: number) => 'likeddrop_' + pct)
            }
            .width('100%')
            HintText({
              text: '100%：收藏过的歌完全不参与探索屏；50%：一半按概率筛掉；0%：全部保留。'
                + '被筛掉的收藏歌会同时进入本会话去重，避免反复抽到同一批。',
            })
            ToggleSetting({
              label: '收藏的在线歌单参与召回',
              value: this.collectedChannel,
              onPick: (next: boolean) => {
                this.collectedChannel = next;
                HeartSettings.getInstance().setCollectedChannel(next);
              },
            })
            ToggleSetting({
              label: '出过但没看到的歌：短冷却',
              value: this.shownCooldown,
              onPick: (next: boolean) => {
                this.shownCooldown = next;
                HeartSettings.getInstance().setShownCooldown(next, this.shownMinutes);
              },
            })
            Row({ space: 8 }) {
              Text('短冷却时长')
                .fontSize(13)
                .fontColor(C_TEXT)
              Blank()
              ForEach([60, 120, 240], (min: number) => {
                Text(`${min} 分钟`)
                  .fontSize(12)
                  .fontColor(this.shownCooldown && this.shownMinutes === min ? Color.White : C_TEXT)
                  .backgroundColor(this.shownCooldown && this.shownMinutes === min ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.shownCooldown = true;
                    this.shownMinutes = min;
                    HeartSettings.getInstance().setShownCooldown(true, min);
                  })
              }, (min: number) => 'shownmin_' + min)
            }
            .width('100%')
            HintText({
              text: '出歌只进本会话去重；真正被看到的歌才进「挑了没听」的长冷却。'
                + '这里的短冷却只防止「出过但没看到」的歌马上重复出现。',
            })
            ToggleSetting({
              label: '重新加载候选池时重算关键词',
              value: this.kwRefreshOnReload,
              onPick: (next: boolean) => {
                this.kwRefreshOnReload = next;
                HeartSettings.getInstance().setKwRefreshOnReload(next);
              },
            })
            ToggleSetting({
              label: '允许口味体检',
              value: this.tasteCheckup,
              onPick: (next: boolean) => {
                this.tasteCheckup = next;
                HeartSettings.getInstance().setTasteCheckupEnabled(next);
              },
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 关键词更新策略 ----
          Column({ space: 10 }) {
            Text('画像关键词的更新方式（可多选组合）')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 8 }) {
              Text('生成方式')
                .fontSize(13)
                .fontColor(C_TEXT)
              Blank()
              ForEach(['auto', 'rule', 'llm'], (mode: string) => {
                Text(mode === 'auto' ? '自动' : (mode === 'rule' ? '仅规则' : '仅模型'))
                  .fontSize(12)
                  .fontColor(this.keywordGenMode === mode ? Color.White : C_TEXT)
                  .backgroundColor(this.keywordGenMode === mode ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.keywordGenMode = mode;
                    HeartSettings.getInstance().setKeywordGenMode(mode);
                  })
              }, (mode: string) => 'kggen_' + mode)
            }
            .width('100%')
            HintText({
              text: '自动：有模型就校验排序，失败/无 Key 自动降级规则；仅规则：不调模型；'
                + '仅模型：优先模型，失败仍回退规则。规则候选每维最多 3 个、最多 18 个。',
            })
            ToggleSetting({
              label: 'A 有效期：过期后改用现算画像词',
              value: this.kwExpire,
              onPick: (next: boolean) => {
                this.kwExpire = next;
                HeartSettings.getInstance().setKwExpire(next, this.kwExpireDays);
              },
            })
            Row({ space: 8 }) {
              ForEach([7, 14, 30], (days: number) => {
                Text(String(days) + ' 天')
                  .fontSize(12)
                  .fontColor(this.kwExpireDays === days ? Color.White : C_TEXT)
                  .backgroundColor(this.kwExpireDays === days ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.kwExpireDays = days;
                    HeartSettings.getInstance().setKwExpire(this.kwExpire, days);
                  })
              }, (days: number) => 'kwA_' + days)
            }
            .width('100%')
            .opacity(this.kwExpire ? 1 : 0.45)

            ToggleSetting({
              label: 'B 渐进淡出：建池几次后让位给现算词',
              value: this.kwDecay,
              onPick: (next: boolean) => {
                this.kwDecay = next;
                HeartSettings.getInstance().setKwDecay(next, this.kwDecayBuilds);
              },
            })
            Row({ space: 8 }) {
              ForEach([5, 8, 15], (times: number) => {
                Text(String(times) + ' 次')
                  .fontSize(12)
                  .fontColor(this.kwDecayBuilds === times ? Color.White : C_TEXT)
                  .backgroundColor(this.kwDecayBuilds === times ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.kwDecayBuilds = times;
                    HeartSettings.getInstance().setKwDecay(this.kwDecay, times);
                  })
              }, (times: number) => 'kwB_' + times)
            }
            .width('100%')
            .opacity(this.kwDecay ? 1 : 0.45)

            ToggleSetting({
              label: 'C 自动重算：听够若干首后用云端重新分析（每天最多 1 次）',
              value: this.kwAuto,
              onPick: (next: boolean) => {
                this.kwAuto = next;
                HeartSettings.getInstance().setKwAutoRefresh(next, this.kwAutoPlays);
              },
            })
            Row({ space: 8 }) {
              ForEach([30, 60, 100], (plays: number) => {
                Text(String(plays) + ' 首')
                  .fontSize(12)
                  .fontColor(this.kwAutoPlays === plays ? Color.White : C_TEXT)
                  .backgroundColor(this.kwAutoPlays === plays ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.kwAutoPlays = plays;
                    HeartSettings.getInstance().setKwAutoRefresh(this.kwAuto, plays);
                  })
              }, (plays: number) => 'kwC_' + plays)
            }
            .width('100%')
            .opacity(this.kwAuto ? 1 : 0.45)
            Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
            Text('C 的触发方式：按天重算')
              .fontSize(14)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 8 }) {
              ForEach([0, 1, 2, 3, 7], (days: number) => {
                Text(this.periodicDaysLabel(days))
                  .fontSize(12)
                  .fontColor(this.kwPeriodicDays === days ? Color.White : C_TEXT)
                  .backgroundColor(this.kwPeriodicDays === days ? C_RED : C_BG)
                  .borderRadius(12)
                  .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                  .onClick(() => {
                    this.kwPeriodicDays = days;
                    HeartSettings.getInstance().setKwPeriodicDays(days);
                  })
              }, (days: number) => 'kwD_' + days)
            }
            .width('100%')
            .justifyContent(FlexAlign.Start)
            HintText({
              text: this.kwPeriodicDays === 0
                ? '当前按「听了多少首」触发（上面的 30 / 60 / 100 首，且一天最多一次）。'
                : ('当前按天触发：距上次重算满 ' + this.kwPeriodicDays + ' 天就重算一次，不看听了多少首。'
                  + '适合每天听歌量不固定的情况；上面的「听够多少首」在这种模式下不生效。'),
            })

            HintText({
              text: 'A / B / C 互相独立，可任意组合：\n'
                + 'A 到期整批作废（风格会突变一下）；\n'
                + 'B 每次建池让出一个名额给现算词（平滑）；\n'
                + 'C 听够 N 首后请云端重算一次（会产生一次模型调用，每天最多 1 次）。\n'
                + '三个都关 = 导入词永远原样生效（不推荐）。',
            })
            Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
            Text('生成关键词时统计最近多少次播放')
              .fontSize(14)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 8 }) {
              ForEach([100, 300, 500], (n: number) => {
                Text(n + ' 次')
                  .fontSize(13)
                  .fontColor(this.kwWindow === n ? Color.White : C_TEXT)
                  .backgroundColor(this.kwWindow === n ? C_RED : C_BG)
                  .borderRadius(14)
                  .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                  .onClick(() => {
                    this.kwWindow = n;
                    HeartSettings.getInstance().setKwRecentWindow(n);
                  })
              }, (n: number) => 'kwv_' + n + '_' + this.kwWindow)
            }
            .width('100%')
            .justifyContent(FlexAlign.Start)
            HintText({
              text: '以「听满 30 秒的播放次数」为单位：长期取全部历史，近期取最近 N 次，'
                + '近期是长期的子集，重复播放按次数计入。100 次反应快；300 次（推荐）约两三周；'
                + '500 次更稳但反应慢。',
            })
            Button('清空画像关键词')
              .width('100%')
              .height(36)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(8)
              .onClick(() => {
                ProfileService.getInstance().clearUserKeywords();
                this.message = '画像关键词已清空，之后只用现算词';
              })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 智能打标实验项 ----
          Column({ space: 10 }) {
            Text('智能打标 · 实验项')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            ToggleSetting({
              label: '歌词判语种（实验）',
              value: this.lyricLang,
              onPick: (next: boolean) => {
                this.lyricLang = next;
                HeartSettings.getInstance().setLyricLang(next);
              },
            })
            HintText({
              text: '判据是「歌词里有没有某些用字」——粤语看「嘅/咗/唔/啲」、日语看假名、'
                + '韩语看韩文、纯拉丁算欧美。歌名里全是汉字时只有歌词能分出语种；'
                + '纯音乐、无人声说唱、歌词没上传的歌会判不出来，所以默认开、可关。',
            })
            Column({ space: 8 }) {
              Text('打标最短间隔')
                .fontSize(14)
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
                    })
                }, (sec: number) => 'iv_' + sec + '_' + this.tagInterval)
              }
              .width('100%')
            }
            .width('100%')
            HintText({
              text: '一次建池会分 5 步增量入库，每步都可能触发打标。间隔就是「两次打标之间至少隔多久」，'
                + '防止一轮建池连跑 5 轮模型。180 秒（默认）够覆盖一轮建池。',
            })
            ToggleSetting({
              label: '云端思考模式',
              value: this.aiThinking,
              onPick: (next: boolean) => {
                this.aiThinking = next;
                HeartSettings.getInstance().setAiThinking(next);
              },
            })
            HintText({
              text: '关思考 1045ms / 307 tokens；开思考约 5~6 倍耗时与费用，'
                + '信息量提升有限。默认关；想要更细的标签再打开。',
            })
            ToggleSetting({
              label: '库外标签云端归一',
              value: this.cloudNorm,
              onPick: (next: boolean) => {
                this.cloudNorm = next;
                HeartSettings.getInstance().setTagCloudNorm(next);
              },
            })
            HintText({
              text: '模型返回的词不在标签库时：先查人工别名表（如「华语流行→流行」「国风→古风」），'
                + '仍查不到的，开启本项后批量问一次云端「映射到最接近的标准词」，'
                + '结果存进 tag_alias.json，之后直接命中。默认关；个位数库外词没必要开。',
            })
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
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 候选池维护与诊断 ----
          Column({ space: 10 }) {
            Text('候选池维护与诊断')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 10 }) {
              Button(this.busy ? '处理中…' : '卸载候选池')
                .layoutWeight(1)
                .height(40)
                .fontSize(14)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .enabled(!this.busy)
                .onClick(() => {
                  sharedHeartRadio().unloadPool();
                  this.message = '候选池已卸载（画像保留）。点「重新加载」可立即重建。';
                })
              Button('重新加载')
                .layoutWeight(1)
                .height(40)
                .fontSize(14)
                .fontColor(Color.White)
                .backgroundColor(C_RED)
                .borderRadius(10)
                .enabled(!this.busy)
                .onClick(() => {
                  void this.reloadPool();
                })
            }
            .width('100%')
            if (this.message.length > 0) {
              Text(this.message)
                .fontSize(12)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            HintText({
              text: '「卸载」只清候选歌单，不动口味画像；「重新加载」重新从榜单 / 歌单 / 账号推荐召回一批。',
            })
            Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
            Button('写入心动诊断日志')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                const lines: number = HeartDiag.emit();
                this.diagStatus = `已写入 ${lines} 行：hilog 搜 HeartDiag，或在「设置 - 上报日志」里导出`;
              })
            if (this.diagStatus.length > 0) {
              Text(this.diagStatus)
                .fontSize(12)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            HintText({
              text: '诊断只输出数字与开关（画像步数 / 亲和条数 / 关键词个数 / 池子大小 / 种子会话 / 反馈计数），'
                + '不包含关键词原文、自述或云端 Key。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 只读视图与云端模型 ----
          Column({ space: 10 }) {
            Text('只读视图与云端模型')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Button('画像可视化（口味向量 / 亲和 / 跳过 / 曝光）›')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('profile_visual');
              })
            Button('云端模型配置（地址 / Key / 模型）›')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('ai_cloud');
              })
            HintText({
              text: '关键词来源为「云端」、智能打标、歌单导入分析都会用这里的模型；'
                + 'Key 只存在本机设置文件里，不上传。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          Column().height(this.bottomInset + 20).width('100%')
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8 })
      }
      .scrollBar(BarState.Off)
      .layoutWeight(1)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
