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
import { HintText } from '../ui/SettingWidgets';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { K_WINDOW_WIDTH } from '../ui/Layout';

const DOMAIN: number = 0x0001;

@Component
export struct AiCloudView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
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

  aboutToAppear(): void {
    this.baseEdit = this.cloudBase.length > 0 ? this.cloudBase : DEFAULT_CLOUD_BASE;
    this.keyEdit = this.cloudKey;
    this.modelEdit = this.cloudModel.length > 0 ? this.cloudModel : 'deepseek-chat';
    this.syncKeyToCloud = HeartSettings.getInstance().syncCloudKey();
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
                + '它会读你的画像（常听艺人 / 流派 / 歌名样本），输出 8 个搜索词，再拿去搜歌单和单曲。',
            })
            HintText({
              text: '费用：一次调用约 200~500 字输入 + 几十字输出，量级在千分之一元。'
                + '\n隐私：请求里只有画像摘要（艺人名、流派、歌名），不含账号、不含播放地址。'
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
