import { LengthMetrics } from '@kit.ArkUI';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { HintText, ToggleSetting } from '../ui/SettingWidgets';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { SongItem } from '../core/player/PlaySession';
import { TagService } from '../core/tag/TagService';
import { TagStore } from '../core/tag/TagStore';
import { TagSync } from '../core/tag/TagSync';
import { DEFAULT_CLOUD_BASE, HEART_POOL_MAX, HEART_POOL_MIN, HEART_POOL_STEP, K_HEART_ENABLED, K_HEART_POOL_LIMIT, K_PREFER_ORIGINAL, K_AI_CLOUD_BASE, K_AI_CLOUD_KEY, K_AI_CLOUD_MODEL, K_AI_KEYWORD_MODE, K_STARTUP_POOL,
  K_PLAYED_COOLDOWN_HOURS, K_TEMP_EXCLUDE_HOURS, TEMP_EXCLUDE_CHOICES, K_AI_KEYWORDS_ENABLED, K_SHUANGE_ENABLED,
  K_SEED_ENABLED, K_SEED_CHANNELS, K_SEED_PLAYLISTS, K_SEED_SHARE, K_SEED_SHARE_PERCENT, K_SEED_FEEDBACK,
  K_ARTIST_CAP, K_ARTIST_CAP_PER_BATCH, K_SIMILAR_RECALL, K_SIMILAR_SEEDS } from '../core/settings/RecommendSettings';
import { HeartSettings } from '../core/heart/HeartSettings';
import { HeartDiag } from '../core/heart/HeartDiag';

/**
 * 候选池（设置 - 心动模式与画像 - 候选池）
 *
 * 从心动模式主页拆出来的下级页：召回关键词来源、两种冷却、候选池大小、
 * 种子模式（以歌找歌 + 三条护栏）、候选池维护、心动诊断。
 * 主页只留总开关、说明与下级页入口；画像/打标是另外两个下级页。
 */
@Component
export struct PoolSettingsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /** 壳层给的跳转回调（「云端模型配置」下级页） */
  onNavigate: (action: string) => void = (_action: string) => {};
  /** 窗口宽度（vp）：宽屏下卡片宽度跟其它设置页一致 */
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @State busy: boolean = false;
  @State message: string = '';
  /** 智能打标开关（卡片在下级页） */
  @StorageLink('recommend_tag_mode') tagMode: boolean = false;
  @State tagCount: number = 3;
  @State tagStatus: string = '';
  @State tagBusy: boolean = false;
  @State tagSyncStatus: string = '';
  @State tagSyncBusy: boolean = false;
  /** 原唱优先开关（实验功能，与推荐设置同一份落盘） */
  @StorageLink(K_PREFER_ORIGINAL) preferOriginal: boolean = true;
  /** 启动时预加载心动模式列表（默认关） */
  /** 候选池上限（默认 3000，按 500 一档增减） */
  @StorageLink(K_HEART_POOL_LIMIT) poolLimit: number = 3000;
  /** 心动模式总开关（默认关；关着走原版行为） */
  @StorageLink(K_HEART_ENABLED) heartEnabled: boolean = false;
  /** 推荐页「刷歌」栏目是否显示（默认显示；歌来自 QQ 音乐推荐流） */
  @StorageLink(K_SHUANGE_ENABLED) shuangeEnabled: boolean = true;
  /** AI 推荐词：用端侧模型把画像翻成搜索词（默认关） */
  @StorageLink(K_AI_KEYWORDS_ENABLED) aiKeywordsEnabled: boolean = false;
  /** 关键词来源：off / local / device / cloud */
  @StorageLink(K_AI_KEYWORD_MODE) kwMode: string = 'off';
  /** 启动时预拉候选池并填播放队列（默认关） */
  @StorageLink(K_STARTUP_POOL) startupPool: boolean = false;
  /** 「挑了没听」的临时排除时长（小时） */
  @StorageLink(K_TEMP_EXCLUDE_HOURS) tempExcludeHours: number = 24;
  /** 听过的歌冷却时长（小时） */
  @StorageLink(K_PLAYED_COOLDOWN_HOURS) playedCooldownHours: number = 72;
  /** 种子模式（以歌找歌）与防固化护栏 */
  @StorageLink(K_SEED_ENABLED) seedEnabled: boolean = true;
  @StorageLink(K_SEED_CHANNELS) seedChannels: boolean = true;
  @StorageLink(K_SEED_PLAYLISTS) seedPlaylists: boolean = true;
  @StorageLink(K_SEED_SHARE) seedShare: boolean = true;
  @StorageLink(K_SEED_SHARE_PERCENT) seedSharePercent: number = 40;
  @StorageLink(K_SEED_FEEDBACK) seedFeedback: boolean = true;
  @StorageLink(K_ARTIST_CAP) artistCap: boolean = true;
  @StorageLink(K_ARTIST_CAP_PER_BATCH) artistCapPerBatch: number = 2;
  /** 相似歌曲补充召回（QQ 非官方接口）与种子数 */
  @StorageLink(K_SIMILAR_RECALL) similarRecall: boolean = false;
  @StorageLink(K_SIMILAR_SEEDS) similarSeeds: number = 40;
  @State likedDropPercent: number = 100;
  @State likedSpread: boolean = true;
  @State collectedChannel: boolean = false;
  @State shownCooldown: boolean = true;
  @State shownMinutes: number = 120;
  @State kwRefreshOnReload: boolean = true;
  @State tasteCheckup: boolean = true;
  @State explorePercent: number = 15;
  @State newSongPercent: number = 0;
  @State eraDiversity: boolean = false;
  @State albumDiversity: boolean = false;
  /** 诊断按钮的结果提示 */
  @State diagStatus: string = '';
  @StorageLink(K_AI_CLOUD_BASE) cloudBase: string = '';
  @StorageLink(K_AI_CLOUD_KEY) cloudKey: string = '';
  @StorageLink(K_AI_CLOUD_MODEL) cloudModel: string = 'deepseek-chat';
  /** 云端配置的本地编辑态（点保存才写回设置） */
  @State cloudBaseEdit: string = '';
  @State cloudKeyEdit: string = '';
  @State cloudModelEdit: string = '';

  /** 小时数 → 文案：6h / 1 天 / 3 天 / 7 天 */
  private hoursLabel(hours: number): string {
    if (hours < 24) {
      return hours + ' 小时';
    }
    return String(Math.round(hours / 24)) + ' 天';
  }

  /** 模式的中文名 */
  private modeLabel(mode: string): string {
    if (mode === 'local') {
      return '本地词';
    }
    if (mode === 'device') {
      return '端侧模型';
    }
    if (mode === 'cloud') {
      return '云端';
    }
    return '关闭';
  }

  /** 每种模式的说明：写清楚用的是什么、花不花钱、数据出不出设备 */
  private modeHint(): string {
    if (this.kwMode === 'local') {
      return '从「歌单名 / 榜单名 / 艺人名」里抽风格与场景词（如「古风爱恋」「电子梦境」），'
        + '拿来搜歌单和单曲。不联网、不花钱；词表是上一轮召回时记下来的，'
        + '所以第一次建池只按艺人名补，第二轮起才用上标签。';
    }
    if (this.kwMode === 'device') {
      return '把画像交给系统自带的端侧问答模型，让它输出 8 个搜索词。不联网、不花钱、'
        + '数据不出设备；但**需要设备装有端侧模型**，没有时会自动回退到本地切词。';
    }
    if (this.kwMode === 'cloud') {
      return '把画像发给 OpenAI 兼容的云端接口（DeepSeek / 硅基流动 / 盘古都行），'
        + '由模型生成 8 个搜索词。效果最好，但需要联网、按量计费；'
        + 'Key 只存在本机设置里，随时可以清空。';
    }
    return '关闭：用原来的本地切词（从听过的歌名里切双字词），最省事但词质量一般。';
  }

  /** 上传 / 恢复标签库（分片走 WebDAV） */
  private syncTagLib(up: boolean): void {
    if (this.tagSyncBusy) {
      return;
    }
    if (up && TagStore.getInstance().size() === 0) {
      this.tagSyncStatus = '标签库是空的：先打标再上传';
      return;
    }
    this.tagSyncBusy = true;
    this.tagSyncStatus = up ? '上传中…' : '恢复中…';
    const job = up ? TagSync.getInstance().upload() : TagSync.getInstance().download();
    void job.then((r) => {
      this.tagSyncBusy = false;
      this.tagSyncStatus = r.message;
    }).catch((e: Object) => {
      this.tagSyncBusy = false;
      this.tagSyncStatus = '失败：' + String(e);
    });
  }

  private runTaggingNow(): void {
    if (this.tagBusy) {
      return;
    }
    if (!HeartSettings.getInstance().tagMode()) {
      this.tagStatus = '先打开上面的开关';
      return;
    }
    if (HeartSettings.getInstance().cloudKey().trim().length === 0) {
      this.tagStatus = '没配云端 Key：去「云端模型配置」填一下';
      return;
    }
    const items: SongItem[] = sharedHeartRadio().allPool;
    if (items.length === 0) {
      this.tagStatus = '候选池是空的：先去探索页「换新」建池';
      return;
    }
    this.tagBusy = true;
    this.tagStatus = '打标中…（' + items.length + ' 首）';
    const startedAt: number = Date.now();
void TagService.getInstance().run(items, null, () => {
      this.tagBusy = false;
      this.tagStatus = '完成：' + TagService.getInstance().status()
        + '（总 ' + (Date.now() - startedAt) + 'ms）';
    });
  }

  aboutToAppear(): void {
    const hs = HeartSettings.getInstance();
    this.likedDropPercent = hs.likedDropPercent();
    this.likedSpread = hs.likedSpread();
    this.collectedChannel = hs.collectedChannel();
    this.shownCooldown = hs.shownCooldownEnabled();
    this.shownMinutes = hs.shownCooldownMinutes();
    this.kwRefreshOnReload = hs.kwRefreshOnReload();
    this.tasteCheckup = hs.tasteCheckupEnabled();
    this.explorePercent = hs.explorePercent();
    this.newSongPercent = hs.newSongPercent();
    this.eraDiversity = hs.eraDiversity();
    this.albumDiversity = hs.albumDiversity();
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

          // ---- 候选池维护（手动卸载 / 重新加载）----
          Column({ space: 10 }) {
            Text('候选池')
              .fontSize(13)
              .fontColor(C_TEXT_WEAK)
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
          }
          .width('100%')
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
          .width('100%')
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
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .borderRadius(R_CARD)
            .backgroundColor(C_CARD)

            // ---- 探索 / 保守（可配置护栏） ----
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
                  + '两项默认关闭。与下方「同艺人每批上限」一起构成探索护栏。',
              })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .borderRadius(R_CARD)
            .backgroundColor(C_CARD)

            // ---- 实验功能 ----
            Column({ space: 8 }) {
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              Text('召回关键词来源')
                .fontSize(15)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Row({ space: 8 }) {
                ForEach(['off', 'local', 'device', 'cloud'], (mode: string) => {
                  Text(this.modeLabel(mode))
                    .fontSize(13)
                    .fontColor(this.kwMode === mode ? Color.White : C_TEXT)
                    .backgroundColor(this.kwMode === mode ? C_RED : C_BG)
                    .borderRadius(14)
                    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                    .onClick(() => {
                      this.kwMode = mode;
                      HeartSettings.getInstance().setKeywordMode(mode);
                    })
                }, (mode: string) => 'kwmode_' + mode)
              }
              .width('100%')
              .justifyContent(FlexAlign.Start)
              HintText({ text: this.modeHint() })
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              Text('「挑了没听」多久不再出现')
                .fontSize(15)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Row({ space: 8 }) {
                ForEach(TEMP_EXCLUDE_CHOICES, (hours: number) => {
                  Text(this.hoursLabel(hours))
                    .fontSize(13)
                    .fontColor(this.tempExcludeHours === hours ? Color.White : C_TEXT)
                    .backgroundColor(this.tempExcludeHours === hours ? C_RED : C_BG)
                    .borderRadius(14)
                    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                    .onClick(() => {
                      this.tempExcludeHours = hours;
                      HeartSettings.getInstance().setTempExcludeHours(hours);
                    })
                }, (hours: number) => 'temph_' + hours)
              }
              .width('100%')
              .justifyContent(FlexAlign.Start)
              HintText({
                text: '心动模式一次会挑出一屏歌：**没听**的进临时排除池，这段时间内不再出现在播放列表；'
                  + '**听了**的升级成长期排除；点了**喜欢**的会从排除池里拿出来，之后还能再被推荐。',
              })
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              Text('听过的歌多久再出现')
                .fontSize(15)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Row({ space: 8 }) {
                ForEach(TEMP_EXCLUDE_CHOICES, (hours: number) => {
                  Text(this.hoursLabel(hours))
                    .fontSize(13)
                    .fontColor(this.playedCooldownHours === hours ? Color.White : C_TEXT)
                    .backgroundColor(this.playedCooldownHours === hours ? C_RED : C_BG)
                    .borderRadius(14)
                    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                    .onClick(() => {
                      this.playedCooldownHours = hours;
                      HeartSettings.getInstance().setPlayedCooldownHours(hours);
                    })
                }, (hours: number) => 'playedh_' + hours)
              }
              .width('100%')
              .justifyContent(FlexAlign.Start)
              HintText({
                text: '听过的歌**不是永久排除**：冷却这段时间内不再出现在播放列表，'
                  + '冷却结束会回到候选池，并带一点点加权（+0.12/1，只让它稍微靠前，不会反复推同一批）。',
              })
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              // ---- 候选池大小 ----
              Row({ space: 10 }) {
                Text('候选池大小')
                  .fontSize(15)
                  .fontColor(C_TEXT)
                  .layoutWeight(1)
                  .textAlign(TextAlign.Start)
                Button('−')
                  .width(36)
                  .height(32)
                  .fontSize(18)
                  .fontColor(C_TEXT)
                  .backgroundColor(C_BG)
                  .borderRadius(8)
                  .enabled(this.poolLimit > HEART_POOL_MIN)
                  .onClick(() => {
                    this.poolLimit = HeartSettings.clampPool(this.poolLimit - HEART_POOL_STEP);
                    HeartSettings.getInstance().setPoolLimit(this.poolLimit);
                  })
                Text(this.poolLimit + ' 首')
                  .fontSize(14)
                  .fontColor(C_TEXT)
                  .width(78)
                  .textAlign(TextAlign.Center)
                Button('+')
                  .width(36)
                  .height(32)
                  .fontSize(18)
                  .fontColor(C_TEXT)
                  .backgroundColor(C_BG)
                  .borderRadius(8)
                  .enabled(this.poolLimit < HEART_POOL_MAX)
                  .onClick(() => {
                    this.poolLimit = HeartSettings.clampPool(this.poolLimit + HEART_POOL_STEP);
                    HeartSettings.getInstance().setPoolLimit(this.poolLimit);
                  })
              }
              .width('100%')
              .height(44)
              HintText({
                text: '候选池越大召回越宽（长尾越多），但首次建池更慢、内存占用更高。'
                  + '默认 3000 首，范围 ' + HEART_POOL_MIN + '~' + HEART_POOL_MAX + '，按 ' + HEART_POOL_STEP + ' 一档。下一次建池生效。',
              })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .borderRadius(R_CARD)
            .backgroundColor(C_CARD)
          .width(cardWidthOf(this.windowWidth))
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: this.bottomInset + 16 })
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
