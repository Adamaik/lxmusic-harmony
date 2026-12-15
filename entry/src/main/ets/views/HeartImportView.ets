import { LengthMetrics } from '@kit.ArkUI';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { HintText, ToggleSetting } from '../ui/SettingWidgets';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HeartSettings } from '../core/heart/HeartSettings';
import { HEART_POOL_MAX, HEART_POOL_MIN, HEART_POOL_STEP, K_HEART_ENABLED, K_HEART_POOL_LIMIT,
  K_AI_KEYWORD_MODE, K_PLAYED_COOLDOWN_HOURS, K_TEMP_EXCLUDE_HOURS, TEMP_EXCLUDE_CHOICES } from '../core/settings/RecommendSettings';

/**
 * 心动模式（设置 → 心动模式与画像）
 *
 * 只放**基础设置**：总开关、使用说明、池子大小、两种冷却、召回关键词来源，
 * 再加三个入口：建立画像与关键词、智能打标、高级设置。
 * 高级设置（种子模式 / 护栏 / 关键词更新策略 / 打标实验项 / 池维护 / 诊断 /
 * 只读视图与云端模型）都收在「高级设置」下级页，不动就按默认值跑。
 */
@Component
export struct HeartImportView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /** 壳层给的跳转回调（建立画像 / 智能打标 / 高级设置 / 使用说明） */
  onNavigate: (action: string) => void = (_action: string) => {};
  /** 窗口宽度（vp）：宽屏下卡片宽度跟其它设置页一致 */
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  /** 心动模式总开关（默认关；关着走原版行为） */
  @StorageLink(K_HEART_ENABLED) heartEnabled: boolean = false;
  /** 候选池上限（默认 3000，按 500 一档增减） */
  @StorageLink(K_HEART_POOL_LIMIT) poolLimit: number = 3000;
  /** 「挑了没听」的临时排除时长（小时） */
  @StorageLink(K_TEMP_EXCLUDE_HOURS) tempExcludeHours: number = 24;
  /** 听过的歌冷却时长（小时） */
  @StorageLink(K_PLAYED_COOLDOWN_HOURS) playedCooldownHours: number = 72;
  /** 关键词来源：off / local / device / cloud */
  @StorageLink(K_AI_KEYWORD_MODE) kwMode: string = 'off';
  /** 智能打标开关（开关本体在「智能打标」下级页，这里只展示状态） */
  @StorageLink('recommend_tag_mode') tagMode: boolean = false;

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
      return '从「歌单名 / 榜单名 / 艺人名」里抽风格与场景词，拿来搜歌单和单曲。'
        + '不联网、不花钱；词表是上一轮召回时记下来的，所以第一次建池只按艺人名补，第二轮起才用上标签。';
    }
    if (this.kwMode === 'device') {
      return '把画像交给系统自带的端侧问答模型，让它输出受控维度的单词（每词带维度/来源/权重）。'
        + '不联网、不花钱、数据不出设备；需要设备装有端侧模型，没有时会自动回退到本地切词。';
    }
    if (this.kwMode === 'cloud') {
      return '把画像发给 OpenAI 兼容的云端接口（DeepSeek / 硅基流动 / 盘古都行），'
        + '由模型输出受控维度的单词（每词带维度/来源/权重），本地校验后参与召回。'
        + '效果最好，但需要联网、按量计费；Key 只存在本机设置里，随时可以清空。';
    }
    return '关闭：用原来的本地切词（从听过的歌名里切双字词），最省事但词质量一般。';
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
                HeartSettings.getInstance().setEnabled(next);
              },
            })
            HintText({
              text: this.heartEnabled
                ? '已开启：探索页使用实验版推荐（多入口召回 / 序列嵌入 / 原唱优先 / 可用歌单补充画像）。改动在下一次建池生效。'
                : '关闭时走原版行为：只按内容相似度、亲和与新精度排序；下面的实验项都不生效。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 使用说明 ----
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
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 基础设置 ----
          Column({ space: 10 }) {
            Text('基础设置')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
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
                + '默认 3000 首，范围 ' + HEART_POOL_MIN + '~' + HEART_POOL_MAX + '，下一次建池生效。',
            })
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
              text: '一次会挑出一屏歌：没听的进临时排除池，这段时间内不再出现；'
                + '听了的升级成长期排除；点了喜欢的会从排除池里拿出来。',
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
              text: '听过的歌不是永久排除：冷却这段时间内不再出现，'
                + '冷却结束会回到候选池，并带一点点加权（+0.12/1，只让它稍微靠前）。',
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
                    HeartSettings.getInstance().setKeywordMode(mode);
                  })
              }, (mode: string) => 'kwmode_' + mode)
            }
            .width('100%')
            .justifyContent(FlexAlign.Start)
            HintText({ text: this.modeHint() })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 建立画像与关键词（下级页）----
          Column({ space: 8 }) {
            Button('建立画像与关键词（歌单导入 / 自述 / 关键词管理）›')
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
              text: '用 QQ / 网易云 / 酷我 / 酷狗歌单建立画像，写一句「我喜欢什么」，'
                + '查看与删除当前画像关键词；关键词的更新策略在「高级设置」里。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 智能打标（下级页）----
          Column({ space: 8 }) {
            Button(this.tagMode ? '智能打标（已开启）›' : '智能打标（已关闭）›')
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
              text: '给池子里的歌打上风格/情绪/场景等标签，回来参与排序与筛选；'
                + '标签库可整库备份到网盘。默认关，打开后建池时自动跑。实验开关在「高级设置」里。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 高级设置（下级页）----
          Column({ space: 8 }) {
            Button('高级设置（种子 / 护栏 / 关键词策略 / 实验 / 维护）›')
              .width('100%')
              .height(44)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('heart_advanced');
              })
            HintText({
              text: '原唱优先、种子模式与防固化护栏、探索/保守、收藏歌与展示冷却、'
                + '关键词 A/B/C 更新策略、打标实验项、候选池维护与诊断都收在这里；'
                + '全部按默认值运行，一般不需要动。',
            })
          }
          .width(cardWidthOf(this.windowWidth))
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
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
