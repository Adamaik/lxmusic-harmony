/**
 * 云端模型配置（设置 - 心动模式与画像 - 云端模型）
 *
 * 为什么单独一页：三个输入框直接铺在「心动模式」页里，一是太长，
 * 二是「怎么拿 key、花不花钱、数据发到哪」这些必须说清楚，塞在卡片里放不下。
 *
 * 这里只做三件事：填地址 / 填 key / 选模型，然后保存。
 * 真正的调用在 core/ai/CloudKeywords.ets。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  DEFAULT_CLOUD_BASE,
  K_AI_CLOUD_BASE,
  K_AI_CLOUD_KEY,
  K_AI_CLOUD_MODEL,
  K_AI_KEYWORD_MODE
} from '../core/settings/RecommendSettings';
import { HeartSettings } from '../core/heart/HeartSettings';
import { CloudRequestStats, CloudFeatureStat, CloudStatsSnapshot } from '../core/ai/CloudRequestStats';
import { HintText } from '../ui/SettingWidgets';
import { C_BG, C_CARD, C_DIVIDER, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { K_WINDOW_WIDTH } from '../ui/Layout';

const DOMAIN: number = 0x0001;

@Component
export struct AiCloudView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /** 壳层给的跳转回调（「云端请求记录」下级页） */
  onNavigate: (action: string) => void = (_action: string) => {};
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink(K_AI_KEYWORD_MODE) kwMode: string = 'off';
  @StorageLink(K_AI_CLOUD_BASE) cloudBase: string = '';
  @StorageLink(K_AI_CLOUD_KEY) cloudKey: string = '';
  @StorageLink(K_AI_CLOUD_MODEL) cloudModel: string = '';

  @State baseEdit: string = '';
  @State keyEdit: string = '';
  @State modelEdit: string = '';
  @State message: string = '';
  /** 是否把 Key 一起同步到网盘（默认关：网盘配置文件是明文的） */
  @State syncKeyToCloud: boolean = false;
  /** 云端请求统计快照（每次进页面/点刷新重新取） */
  @State stats: CloudStatsSnapshot = new CloudStatsSnapshot();

  aboutToAppear(): void {
    this.baseEdit = this.cloudBase.length > 0 ? this.cloudBase : DEFAULT_CLOUD_BASE;
    this.keyEdit = this.cloudKey;
    this.modelEdit = this.cloudModel.length > 0 ? this.cloudModel : 'deepseek-chat';
    this.syncKeyToCloud = HeartSettings.getInstance().syncCloudKey();
    this.loadStats();
  }

  private loadStats(): void {
    this.stats = CloudRequestStats.getInstance().snapshot();
  }

  private featureLabel(name: string): string {
    if (name === 'keywords-build') {
      return '建池关键词';
    }
    if (name === 'keywords-refresh') {
      return '关键词自动重算';
    }
    if (name === 'tagging') {
      return '智能打标';
    }
    if (name === 'playlist-analysis') {
      return '歌单分析';
    }
    return name.length > 0 ? name : '其他';
  }

  private timeText(ms: number): string {
    if (ms <= 0) {
      return '—';
    }
    const date: Date = new Date(ms);
    const hour: string = date.getHours() < 10 ? '0' + String(date.getHours()) : String(date.getHours());
    const minute: string = date.getMinutes() < 10 ? '0' + String(date.getMinutes()) : String(date.getMinutes());
    return `${date.getMonth() + 1}-${date.getDate()} ${hour}:${minute}`;
  }

  /** 离开页面时把没保存的改动落盘：比「必须点按钮」可靠 */
  aboutToDisappear(): void {
    if (this.baseEdit !== this.cloudBase || this.keyEdit !== this.cloudKey
      || this.modelEdit !== this.cloudModel) {
      this.save(true);
    }
  }

  private save(silent: boolean = false): void {
    HeartSettings.getInstance().setCloud(this.baseEdit, this.keyEdit, this.modelEdit);
    hilog.info(DOMAIN, 'AiCloudView', '保存云端配置：base=%{public}s，key 长度=%{public}d，model=%{public}s',
      this.baseEdit, this.keyEdit.length, this.modelEdit);
    if (!silent) {
      this.message = this.keyEdit.trim().length === 0
        ? '已保存地址与模型，但 key 还是空的 —— 没有 key 不会发起请求'
        : '已保存。回到「心动模式」把关键词来源切到「云端」，下次建池生效。';
    }
  }

  @Builder
  statCell(label: string, value: string, sub: string) {
    Column({ space: 2 }) {
      Text(value)
        .fontSize(16)
        .fontColor(C_TEXT)
        .maxLines(1)
        .textAlign(TextAlign.Start)
      Text(label)
        .fontSize(10.5)
        .fontColor(C_TEXT_WEAK)
        .textAlign(TextAlign.Start)
      Text(sub)
        .fontSize(10)
        .fontColor(C_TEXT_WEAK)
        .maxLines(1)
        .textAlign(TextAlign.Start)
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
    .backgroundColor(C_BG)
    .borderRadius(10)
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 14 }) {
          Column().height(this.topInset + 6).width('100%')

          // ---- 三个输入框 ----
          Column({ space: 10 }) {
            Text('服务地址（base_url）')
              .fontSize(13)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            TextInput({ placeholder: DEFAULT_CLOUD_BASE, text: this.baseEdit })
              .height(44)
              .fontSize(14)
              .borderRadius(10)
              .backgroundColor(C_BG)
              .onChange((value: string) => {
                this.baseEdit = value;
              })
            Text('API Key')
              .fontSize(13)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            TextInput({ placeholder: 'sk-...', text: this.keyEdit })
              .type(InputType.Password)
              .height(44)
              .fontSize(14)
              .borderRadius(10)
              .backgroundColor(C_BG)
              .onChange((value: string) => {
                this.keyEdit = value;
              })
            Text('模型名（model）')
              .fontSize(13)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            TextInput({ placeholder: 'deepseek-chat', text: this.modelEdit })
              .height(44)
              .fontSize(14)
              .borderRadius(10)
              .backgroundColor(C_BG)
              .onChange((value: string) => {
                this.modelEdit = value;
              })
            Row({ space: 8 }) {
              Toggle({ type: ToggleType.Switch, isOn: this.syncKeyToCloud })
                .selectedColor(C_RED)
                .onChange((on: boolean) => {
                  this.syncKeyToCloud = on;
                  HeartSettings.getInstance().setSyncCloudKey(on);
                })
              Column({ space: 2 }) {
                Text('把 API Key 一起同步到网盘')
                  .fontSize(14)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                Text(this.syncKeyToCloud
                  ? '已开启：换手机后不用重填，但网盘配置文件里是明文 Key'
                  : '已关闭：Key 只留在这台设备，换手机要重新填一次')
                  .fontSize(11.5)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
              .layoutWeight(1)
            }
            .width('100%')
            Button('保存')
              .width('100%')
              .height(42)
              .fontSize(15)
              .fontColor(Color.White)
              .backgroundColor(C_RED)
              .borderRadius(10)
              .onClick(() => {
                this.save(false);
              })
            if (this.message.length > 0) {
              Text(this.message)
                .fontSize(12)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 请求统计 ----
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              Text('请求统计')
                .fontSize(15)
                .fontColor(C_TEXT)
                .layoutWeight(1)
                .textAlign(TextAlign.Start)
              Text(this.stats.day.length > 0 ? ('今天 ' + this.stats.day) : '今天')
                .fontSize(11)
                .fontColor(C_TEXT_WEAK)
            }
            .width('100%')

            Row({ space: 8 }) {
              this.statCell('累计请求', String(this.stats.total), '成功 ' + this.stats.ok)
              this.statCell('失败', String(this.stats.fail), '空回答 ' + this.stats.empty)
              this.statCell('今日', String(this.stats.todayTotal), '失败 ' + this.stats.todayFail)
            }
            .width('100%')

            Row({ space: 8 }) {
              this.statCell('平均耗时', this.stats.avgMs + 'ms', '最近 ' + this.stats.lastMs + 'ms')
              this.statCell('未配置跳过', String(this.stats.skip), '合计尝试 ' + (this.stats.total + this.stats.skip))
              this.statCell('最近请求', this.timeText(this.stats.lastAt), this.featureLabel(this.stats.lastFeature))
            }
            .width('100%')

            if (this.stats.lastError.length > 0) {
              Text('最近错误：' + this.stats.lastStatus + ' / ' + this.stats.lastError)
                .fontSize(11)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
                .maxLines(3)
            }

            if (this.stats.features.length > 0) {
              Divider().color(C_DIVIDER).width('100%')
              ForEach(this.stats.features, (item: CloudFeatureStat) => {
                Row({ space: 8 }) {
                  Text(this.featureLabel(item.name))
                    .fontSize(12)
                    .fontColor(C_TEXT)
                    .width(110)
                    .textAlign(TextAlign.Start)
                  Text(`${item.total} 次`)
                    .fontSize(12)
                    .fontColor(C_TEXT)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Start)
                  Text(`成${item.ok} 败${item.fail} 空${item.empty}`)
                    .fontSize(11)
                    .fontColor(C_TEXT_WEAK)
                  Text(item.total > item.skip ? Math.round(item.ms / (item.total - item.skip)) + 'ms' : '—')
                    .fontSize(11)
                    .fontColor(C_TEXT_WEAK)
                    .width(52)
                    .textAlign(TextAlign.End)
                }
                .width('100%')
              }, (item: CloudFeatureStat) => item.name)
            }

            Row({ space: 8 }) {
              Button('刷新统计')
                .layoutWeight(1)
                .height(38)
                .fontSize(13)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .onClick(() => {
                  this.loadStats();
                })
              Button('清空统计')
                .layoutWeight(1)
                .height(38)
                .fontSize(13)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .onClick(() => {
                  CloudRequestStats.getInstance().clear();
                  this.loadStats();
                  this.message = '请求统计已清空（Key 与配置不受影响）';
                })
            }
            .width('100%')

            Button('查看请求记录（含提示词与模型回答）›')
              .width('100%')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.onNavigate('cloud_request_log');
              })

            HintText({
              text: '统计只记次数、耗时、HTTP 状态与脱敏后的错误；「请求记录」页另存最近 20 条的提示词与'
                + '模型回答（各截断到 4000 字，仅本机、不上传、不记 API Key）。'
                + '没填地址/Key 时不会发请求，只记一次「未配置跳过」。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 使用方法 ----
          Column({ space: 10 }) {
            Text('怎么用')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            HintText({
              text: '1. 去服务商控制台建一个 API Key（DeepSeek 在 platform.deepseek.com → API keys）。'
                + '\n2. 地址填 https://api.deepseek.com/v1（硅基流动是 https://api.siliconflow.cn/v1）。'
                + '\n3. 模型填服务商给的模型 ID：DeepSeek 是 deepseek-chat，硅基流动是 deepseek-ai/DeepSeek-V3。'
                + '\n4. 保存后回到上一页，把「召回关键词来源」切成「云端」。'
                + '\n5. 之后每次建池（进探索页读缓存不算，点「换新」才算）会先调一次模型，'
                + '它会读你的画像（长期/近期标签维度、常听艺人、重复播放、自述），'
                + '输出受控维度的单词 JSON（每词带维度/来源/建议权重），本地校验命中后交给下游组合检索。',
            })
            HintText({
              text: '费用：一次调用约 200~500 字输入 + 几十字输出，量级在千分之一元。'
                + '\n隐私：请求里只有画像摘要（标签维度统计、艺人名、重复播放歌名与你的自述），'
                + '不含账号、不含播放地址。'
                + '\nKey 只存在本机设置文件里，不上传、不硬编码；清空这个输入框再保存就等于删除。'
                + '\n失败会自动回退到本地切词，不会导致出不了歌。',
            })
            Text('当前关键词来源：' + this.modeLabel())
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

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

  private modeLabel(): string {
    if (this.kwMode === 'cloud') {
      return '云端';
    }
    if (this.kwMode === 'local') {
      return '本地词';
    }
    if (this.kwMode === 'device') {
      return '端侧模型';
    }
    return '关闭';
  }
}
