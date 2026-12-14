/**
 * 标签维度说明与选择
 *
 * 为什么单独一页：标签有 13 个维度、430 个标准词，但**并不是每个都对推荐有用**。
 *   - 风格/情绪/场景：直接影响「推什么歌」，默认开启
 *   - 语种/版本：客观维度，规则或平台字段就能给，不占模型额度
 *   - 主题/年代/演唱/音色/乐器/强度/地区：信息细，但让模型同时输出会显著变贵
 *
 * 所以这里做成「自由勾选」：勾上的维度会写进打标提示词；不勾的维度仍然**能被识别**
 * （标签合法、能存能筛），只是不主动让模型去产出。
 */
import { RecommendSettings } from '../core/settings/RecommendSettings';
import { HeartSettings } from '../core/heart/HeartSettings';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HintText } from '../ui/SettingWidgets';

/** 一个维度的说明 */
class DimInfo {
  dim: string = '';
  title: string = '';
  desc: string = '';
  /** 是否默认开启 */
  fallback: boolean = false;

  constructor(dim: string, title: string, desc: string, fallback: boolean) {
    this.dim = dim;
    this.title = title;
    this.desc = desc;
    this.fallback = fallback;
  }
}

const DIMS: DimInfo[] = [
  new DimInfo('风格', '风格 / 流派', '流行、古风、摇滚、电子、说唱…最影响「推什么」的维度，建议常开。', true),
  new DimInfo('情绪', '情绪', '治愈、伤感、燃、安静、怀旧…决定「此刻想听什么感觉」。', true),
  new DimInfo('场景', '场景', '夜晚、通勤、运动、睡前…决定「什么时候听」。', true),
  new DimInfo('语种', '语种', '华语/粤语/日语/韩语/欧美。多数由平台字段与歌词判定，不强制模型输出。', false),
  new DimInfo('方言', '方言', '东北话、四川话、吴语、客家话、闽南语…细分方言，冷门但准确。', false),
  new DimInfo('主题', '主题 / 内容', '爱情、失恋、成长、江湖、武侠、校园…叙事主题。', false),
  new DimInfo('年代', '年代', '80年代、90年代、00年代…老歌新歌的时间标签。', false),
  new DimInfo('演唱', '演唱形式', '独唱、对唱、合唱、童声合唱、念白…人声编制。', false),
  new DimInfo('音色', '人声音色', '气声、假声、沙哑、高音…描述嗓音特质。', false),
  new DimInfo('乐器', '乐器', '钢琴、吉他、古筝、二胡、萨克斯…主打器乐。', false),
  new DimInfo('强度', '强度 / 能量', '高能量、中能量、低能量、激烈、舒缓…', false),
  new DimInfo('BGM', '背景音乐属性', '纯背景音乐 / 人声背景音乐 / 无人声优先。', false),
  new DimInfo('地区', '地区 / 国籍', '华语、欧美、日韩、港台、内地…', false),
  new DimInfo('版本', '版本', '伴奏 / 现场 / 翻唱 / Remix / 片段。由规则判定，不占模型额度。', false)
];

@Component
export struct TagDimsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink('recommend_tag_dims') dimsCsv: string = '风格,情绪,场景';

  @State status: string = '';

  aboutToAppear(): void {
    this.dimsCsv = HeartSettings.getInstance().tagDims().join(',');
  }

  private isOn(dim: string): boolean {
    return this.dimsCsv.split(',').indexOf(dim) >= 0;
  }

  private toggle(dim: string, on: boolean): void {
    const list: string[] = this.dimsCsv.split(',').filter((d: string) => d.length > 0);
    const idx: number = list.indexOf(dim);
    if (on && idx < 0) {
      list.push(dim);
    } else if (!on && idx >= 0) {
      list.splice(idx, 1);
    }
    if (list.length === 0) {
      this.status = '至少保留一个维度';
      return;
    }
    this.dimsCsv = list.join(',');
      HeartSettings.getInstance().setTagDims(list);
    this.status = `已启用 ${list.length} 个维度：${list.join('、')}`;
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(this.topInset + 6).width('100%')

        // ---- 说明 ----
        Column({ space: 8 }) {
          Text('标签维度说明')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text('勾选的维度会写进打标提示词；不勾的维度仍然能被识别（标签合法、能存能筛），'
            + '只是不主动让模型去产出。')
            .fontSize(13)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
            .lineHeight(19)
          HintText({
            text: '维度越多，每首歌的标签越多、模型调用越贵（输出 token 是主要成本）。\n'
              + '实测：只开「风格+情绪+场景」时，100 首/批约 4 秒、输出约 3000 字；\n'
              + '全开 13 个维度大约会翻倍。建议按需开，别一次全勾。',
          })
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

        // ---- 维度列表 ----
        Column({ space: 0 }) {
          ForEach(DIMS, (info: DimInfo, index: number) => {
            Row({ space: 8 }) {
              Column({ space: 3 }) {
                Row({ space: 6 }) {
                  Text(info.title)
                    .fontSize(15)
                    .fontColor(C_TEXT)
                  if (info.fallback) {
                    Text('推荐')
                      .fontSize(10)
                      .fontColor(Color.White)
                      .backgroundColor(C_RED)
                      .borderRadius(6)
                      .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                  }
                }
                Text(info.desc)
                  .fontSize(11.5)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.isOn(info.dim) })
                .selectedColor(C_RED)
                .onChange((on: boolean) => {
                  this.toggle(info.dim, on);
                })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 12, bottom: 12 })
            if (index < DIMS.length - 1) {
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25).margin({ left: 16, right: 16 })
            }
          }, (info: DimInfo) => 'dim_' + info.dim + '_' + String(this.isOn(info.dim)))
        }
        .width(cardWidthOf(this.windowWidth))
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
