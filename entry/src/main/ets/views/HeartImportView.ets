import { LengthMetrics } from '@kit.ArkUI';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { HintText, ToggleSetting } from '../ui/SettingWidgets';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fetchTxPlaylistSongs } from '../core/music/TxRecommend';
import { LxMusicInfo } from '../core/music/MusicSearch';
import { PlaySession, SongItem, songFromSearch } from '../core/player/PlaySession';
import { getPlaylistDetail, LxListDetail, PLATFORM_NAMES } from '../core/music/MusicList';
import { cloudChat, CloudKeywordConfig } from '../core/ai/CloudKeywords';
import { parseKeywords } from '../core/ai/AiKeywords';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { TagService } from '../core/tag/TagService';
import { TagStore } from '../core/tag/TagStore';
import { TagSync } from '../core/tag/TagSync';
import { DEFAULT_CLOUD_BASE, HEART_POOL_MAX, HEART_POOL_MIN, HEART_POOL_STEP, K_HEART_ENABLED, K_HEART_POOL_LIMIT, K_PREFER_ORIGINAL, K_AI_CLOUD_BASE, K_AI_CLOUD_KEY, K_AI_CLOUD_MODEL, K_AI_KEYWORD_MODE, K_STARTUP_POOL,
  K_PLAYED_COOLDOWN_HOURS, K_TEMP_EXCLUDE_HOURS, TEMP_EXCLUDE_CHOICES, K_AI_KEYWORDS_ENABLED, K_SHUANGE_ENABLED, RecommendSettings } from '../core/settings/RecommendSettings';

/**
 * 建立用户画像（设置 - 心动模式）
 *
 * 用途：把一张 QQ 音乐歌单里的歌当作「我喜欢」灌进心动模式的画像。
 * 适合冷启动——刚装上、还没在探索页听过几首，先拿一张熟悉的歌单把口味垫起来。
 *
 * 权重故意给小（0.3）：一张歌单几十上百首，单首给满会把之后真实听出来的偏好冲掉。
 *
 * 为什么放在设置里：心动模式只有一个入口（探索页），导入是一次性动作，
 * 塞进探索页会干扰「一屏一首」的沉浸感。
 */
@Component
export struct HeartImportView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /** 壳层给的跳转回调（「云端模型配置」下级页） */
  onNavigate: (action: string) => void = (_action: string) => {};
  /** 窗口宽度（vp）：宽屏下卡片宽度跟其它设置页一致 */
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  /** 用户填的歌单 ID（QQ 音乐分享链接里那串数字） */
  /** 歌单来自哪个平台：tx / wy / kw / kg（都用同一个 getPlaylistDetail） */
  @State importPlatform: string = 'tx';
  /** 是否把这张歌单交给云端模型分析出画像关键词 */
  @State useCloudAnalyze: boolean = false;
  @State tidText: string = '';
  @State busy: boolean = false;
  /** 上次成功导入的歌单 ID（0 = 没导入过），用来预填输入框 */
  @State lastImportText: string = '';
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
  /** A/B/C 三组画像关键词更新策略 */
  @State kwExpire: boolean = false;
  @State kwExpireDays: number = 14;
  @State kwDecay: boolean = true;
  @State kwDecayBuilds: number = 8;
  @State kwAuto: boolean = false;
  @State kwAutoPlays: number = 60;
  @StorageLink(K_AI_CLOUD_BASE) cloudBase: string = '';
  @StorageLink(K_AI_CLOUD_KEY) cloudKey: string = '';
  @StorageLink(K_AI_CLOUD_MODEL) cloudModel: string = 'deepseek-chat';
  /** 云端配置的本地编辑态（点保存才写回设置） */
  @State cloudBaseEdit: string = '';
  @State cloudKeyEdit: string = '';
  @State cloudModelEdit: string = '';

  /** 拉歌单 → 转 SongItem → 灌进画像 */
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
    if (!RecommendSettings.getInstance().isTagMode()) {
      this.tagStatus = '先打开上面的开关';
      return;
    }
    if (RecommendSettings.getInstance().getAiCloudKey().trim().length === 0) {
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
    void TagService.getInstance().run(items, () => {
      this.tagBusy = false;
      this.tagStatus = '完成：' + TagService.getInstance().status()
        + '（总 ' + (Date.now() - startedAt) + 'ms）';
    });
  }

  aboutToAppear(): void {
    const last: number = RecommendSettings.getInstance().getLastImportTid();
    const rs = RecommendSettings.getInstance();
    this.kwExpire = rs.isKwExpireEnabled();
    this.kwExpireDays = rs.getKwExpireDays();
    this.kwDecay = rs.isKwDecayEnabled();
    this.kwDecayBuilds = rs.getKwDecayBuilds();
    this.kwAuto = rs.isKwAutoRefreshEnabled();
    this.kwAutoPlays = rs.getKwAutoRefreshPlays();
    this.cloudBaseEdit = this.cloudBase.length > 0 ? this.cloudBase : DEFAULT_CLOUD_BASE;
    this.cloudKeyEdit = this.cloudKey;
    this.cloudModelEdit = this.cloudModel;
    if (last > 0) {
      // 预填：上次导入的歌单还在，多数时候用户是想再导一次或换个 ID
      this.tidText = String(last);
      const count: number = RecommendSettings.getInstance().getLastImportCount();
      this.lastImportText = '上次导入：' + last + '（' + count + ' 首）';
    }
  }

  private async importPlaylist(): Promise<void> {
    if (this.busy) {
      return;
    }
    const rawId: string = this.tidText.trim();
    if (rawId.length === 0) {
      this.message = '先填一个歌单 ID / 歌单链接';
      return;
    }
    this.busy = true;
    this.message = '正在拉取歌单，用来建立画像…';
    try {
      /*
       * 四个平台共用同一个入口：`getPlaylistDetail(source, id, page)`。
       * 它内部会按 source 分派到 kw/kg/mg/tx/wy 各自的实现，
       * 并且会把「整条分享链接 / id_xxx / wy__xxx」收敛成裸 id（见 bareListIdOf）。
       */
      const detail: LxListDetail = await getPlaylistDetail(this.importPlatform, rawId, 1);
      const infos: LxMusicInfo[] = detail.list;
      if (infos.length === 0) {
        this.message = '这个歌单没拉到歌：ID 不对、歌单是私密的，或者该平台需要登录';
        return;
      }
      const quality: string = PlaySession.getInstance().quality;
      const items: SongItem[] = [];
      for (const info of infos) {
        items.push(songFromSearch(info, quality));
      }
      const count: number = sharedHeartRadio().ingestTaste(items, 0.3);
      RecommendSettings.getInstance().setLastImport(Number(rawId.replace(/\D/g, '')) || 0, count);
      this.lastImportText = '上次导入：' + PLATFORM_NAMES[this.importPlatform] + ' ' + rawId
        + '（' + count + ' 首）';
      this.message = '画像已更新：吸收 ' + count + ' 首（单首权重 0.3）';
      // 可选：把这张歌单交给云端模型，分析成 8 个召回关键词
      if (this.useCloudAnalyze) {
        const words: string[] = await this.analyzeWithCloud(infos);
        if (words.length > 0) {
          RecommendSettings.getInstance().setImportedKeywords(words);
          this.message += '；云端分析出 ' + words.length + ' 个关键词（下次建池生效）';
        }
      }
    } catch (e) {
      const text: string = e instanceof Error ? e.message : JSON.stringify(e);
      this.message = '导入失败：' + text;
    } finally {
      this.busy = false;
    }
  }

  /**
   * 把歌单里的歌名/歌手发给云端模型，让它总结出「这个人口味是什么」
   *
   * 与「召回关键词来源=云端」的区别：
   *   那条路每次建池都把**当前画像**发一次模型，词会随画像漂移；
   *   这里只在你主动建画像时跑一次，产出的是**这张歌单**的风格词，
   *   写进 settings.importedKeywords 后优先级最高（见 HeartRadio.ensureAiKeywords）。
   */
  private async analyzeWithCloud(infos: LxMusicInfo[]): Promise<string[]> {
    const cfg: CloudKeywordConfig = new CloudKeywordConfig();
    cfg.baseUrl = RecommendSettings.getInstance().getAiCloudBase();
    cfg.apiKey = RecommendSettings.getInstance().getAiCloudKey();
    cfg.model = RecommendSettings.getInstance().getAiCloudModel();
    if (cfg.baseUrl.trim().length === 0 || cfg.apiKey.trim().length === 0) {
      this.message += '；云端未配置（去「云端模型配置」填 Key）';
      return [];
    }
    const sample: string[] = [];
    for (let i = 0; i < infos.length && i < 30; i++) {
      sample.push(infos[i].name + ' - ' + infos[i].singer);
    }
    let prompt: string = '下面是一个用户收藏的一张歌单（前 30 首）：\n';
    prompt += sample.join('\n');
    prompt += '\n\n请总结这个人的音乐口味，输出 8 个适合用来搜歌的中文关键词。\n';
    prompt += '要求：每个词 2 到 6 个字；不要出现歌名或歌手名；不要解释；用顿号分隔，只输出这一行词。';
    const startedAt: number = Date.now();
    const text: string = await cloudChat(cfg, prompt);
    const words: string[] = parseKeywords(text);
    hilog.info(0x0001, 'HeartImport', '歌单分析：%{public}d 首样本，%{public}dms，得到 %{public}d 个词',
      sample.length, Date.now() - startedAt, words.length);
    return words;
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

          // ---- 心动模式总开关（默认关）----
          Column({ space: 8 }) {
            ToggleSetting({
              label: '心动模式（实验）',
              value: this.heartEnabled,
              onPick: (next: boolean) => {
                this.heartEnabled = next;
                RecommendSettings.getInstance().setHeartEnabled(next);
              },
            })
            HintText({
              text: this.heartEnabled
                ? '已开启：探索页使用实验版推荐（多入口召回 / 序列嵌入 / 原唱优先 / 可用歌单补充画像）。改动在下一次建池生效。'
                : '关闭时走原版行为：只按内容相似度、亲和与新精度排序；下面的实验项都不生效。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 说明 ----
          Column({ space: 8 }) {
            Button('使用说明（探索页怎么用）›')
              .width('100%')
              .height(44)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('explore_intro');
              })
            HintText({
              text: '每个按钮做什么、推荐怎么算、什么时候自动补歌、想改去哪里 —— 都在这一页里。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)


          // ---- 画像与关键词（下级页）----
          Column({ space: 8 }) {
            Button('画像与关键词（歌单导入 / 更新策略 / 云端模型）›')
              .width('100%')
              .height(44)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('profile_settings');
              })
            HintText({
              text: '建立画像（QQ / 网易云 / 酷我 / 酷狗歌单）、画像关键词的三种更新策略、'
                + '云端模型配置都在这一页里；这边只留开关、关键词来源、池子大小与冷却时长。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 智能打标（下级页）----
          Column({ space: 8 }) {
            Button('智能打标（标签 / 初筛 / 备份）›')
              .width('100%')
              .height(44)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('tag_settings');
              })
            HintText({
              text: '给池子里的歌打上风格/情绪/场景标签，回来参与排序与筛选；'
                + '标签库可整库备份到网盘。默认关，打开后建池时自动跑。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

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


            HintText({
              text: '歌单 ID 取分享链接里那串数字，例如 '
                + 'y.qq.com/n/ryqq/playlist/9812278204 里的 9812278204。'
                + '留空不会导入任何东西（没有默认歌单）。'
                + '导入只是往口味画像里加一层偏好，之后在探索页真实听、真实划，仍会继续修正它。',
            })

            // ---- 实验功能 ----
            Column({ space: 8 }) {
              ToggleSetting({
                label: '显示「刷歌」栏目',
                value: this.shuangeEnabled,
                onPick: (next: boolean) => {
                  this.shuangeEnabled = next;
                  RecommendSettings.getInstance().setShuangeEnabled(next);
                },
              })
              HintText({
                text: '推荐页「刷歌」那一行：歌来自 QQ 音乐的推荐流（get_radio_track，每次 5 首、'
                  + '每次都不一样），需要登录 QQ 音乐。不想看就把这项关掉。',
              })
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
                      RecommendSettings.getInstance().setAiKeywordMode(mode);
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
                      RecommendSettings.getInstance().setTempExcludeHours(hours);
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
                      RecommendSettings.getInstance().setPlayedCooldownHours(hours);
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
                    this.poolLimit = RecommendSettings.clampPool(this.poolLimit - HEART_POOL_STEP);
                    RecommendSettings.getInstance().setPoolLimit(this.poolLimit);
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
                    this.poolLimit = RecommendSettings.clampPool(this.poolLimit + HEART_POOL_STEP);
                    RecommendSettings.getInstance().setPoolLimit(this.poolLimit);
                  })
              }
              .width('100%')
              .height(44)
              HintText({
                text: '候选池越大召回越宽（长尾越多），但首次建池更慢、内存占用更高。'
                  + '默认 3000 首，范围 ' + HEART_POOL_MIN + '~' + HEART_POOL_MAX + '，按 ' + HEART_POOL_STEP + ' 一档。下一次建池生效。',
              })
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              ToggleSetting({
                label: '原唱优先（实验）',
                value: this.preferOriginal,
                onPick: (next: boolean) => {
                  this.preferOriginal = next;
                  RecommendSettings.getInstance().setPreferOriginal(next);
                },
              })
              HintText({
                text: '开启后：同名歌曲优先保留原唱，翻唱 / Live / 伴奏 / 片段在推荐里降权；'
                  + '关掉则所有版本平等竞争。改动在心动模式下一次刷新候选池时生效。',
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
