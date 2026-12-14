/**
 * 云端请求记录（设置 - 心动模式 - 云端模型配置 - 请求记录）
 *
 * 统计页只回答「调了多少次 / 多快 / 失败原因」；这一页回答「这一次到底发了什么提示词、
 * 模型回了什么」。记录只保留最近 20 条、提示词和回答各截断到 4000 字，仅存本机，
 * 不放 API Key，也不随配置同步上传。
 */

import { CloudRequestRecord, CloudRequestStats, CloudStatsSnapshot } from '../core/ai/CloudRequestStats';
import { HintText } from '../ui/SettingWidgets';
import { C_BG, C_CARD, C_DIVIDER, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';

@Component
export struct CloudRequestLogView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;

  @State records: CloudRequestRecord[] = [];
  @State message: string = '';

  aboutToAppear(): void {
    this.load();
  }

  private load(): void {
    const snap: CloudStatsSnapshot = CloudRequestStats.getInstance().snapshot();
    this.records = snap.records;
  }

  private featureLabel(name: string): string {
    if (name === 'keywords-build') {
      return '建池关键词';
    }
    if (name === 'keywords-refresh') {
      return '关键词自动重算';
    }
    if (name === 'tagging' || name === '打标') {
      return '智能打标';
    }
    if (name === 'playlist-analysis') {
      return '歌单分析';
    }
    if (name === '库外归一') {
      return '库外标签归一';
    }
    return name.length > 0 ? name : '其他';
  }

  private outcomeLabel(outcome: string): string {
    if (outcome === 'ok') {
      return '成功';
    }
    if (outcome === 'empty') {
      return '空回答';
    }
    if (outcome === 'fail') {
      return '失败';
    }
    return '未配置/跳过';
  }

  private timeText(ms: number): string {
    if (ms <= 0) {
      return '—';
    }
    const date: Date = new Date(ms);
    const hour: string = date.getHours() < 10 ? '0' + String(date.getHours()) : String(date.getHours());
    const minute: string = date.getMinutes() < 10 ? '0' + String(date.getMinutes()) : String(date.getMinutes());
    const second: string = date.getSeconds() < 10 ? '0' + String(date.getSeconds()) : String(date.getSeconds());
    return `${date.getMonth() + 1}-${date.getDate()} ${hour}:${minute}:${second}`;
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 12 }) {
          Column().height(this.topInset + 6).width('100%')

          Column({ space: 8 }) {
            Text('云端请求记录')
              .fontSize(16)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            Text(`最近 ${this.records.length} 条（最多保留 20 条）`)
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 8 }) {
              Button('刷新')
                .layoutWeight(1)
                .height(38)
                .fontSize(13)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .onClick(() => {
                  this.load();
                })
              Button('清空记录')
                .layoutWeight(1)
                .height(38)
                .fontSize(13)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .onClick(() => {
                  CloudRequestStats.getInstance().clear();
                  this.load();
                  this.message = '请求记录已清空（云端配置与 Key 不受影响）';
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
              text: '记录包含提示词与模型回答（各截断到 4000 字），只存在本机，不上传；'
                + '不记录 API Key。清空统计会把这里也一起清空。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          if (this.records.length === 0) {
            Column({ space: 8 }) {
              Text('还没有云端请求记录')
                .fontSize(14)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text('在「云端模型配置」里填好地址和 Key，把关键词来源切到「云端」或开启智能打标后，'
                + '这里会出现每次请求的提示词与回答。')
                .fontSize(12)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
                .lineHeight(18)
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .borderRadius(R_CARD)
            .backgroundColor(C_CARD)
          } else {
            ForEach(this.records, (rec: CloudRequestRecord) => {
              Column({ space: 8 }) {
                Row({ space: 8 }) {
                  Text(this.featureLabel(rec.feature))
                    .fontSize(14)
                    .fontColor(C_TEXT)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Start)
                  Text(this.outcomeLabel(rec.outcome))
                    .fontSize(12)
                    .fontColor(rec.outcome === 'fail' ? C_RED : C_TEXT_WEAK)
                }
                .width('100%')
                Text(`${this.timeText(rec.at)} · ${rec.status > 0 ? ('HTTP ' + rec.status) : '未发请求'}`
                  + ` · ${rec.elapsedMs}ms${rec.model.length > 0 ? (' · ' + rec.model) : ''}`)
                  .fontSize(11)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                if (rec.error.length > 0) {
                  Text('说明/错误：' + rec.error)
                    .fontSize(12)
                    .fontColor(C_TEXT)
                    .width('100%')
                    .textAlign(TextAlign.Start)
                }
                Divider().color(C_DIVIDER).width('100%')
                Text('提示词')
                  .fontSize(12)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                Text(rec.prompt.length > 0 ? rec.prompt : '（无）')
                  .fontSize(12)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                  .lineHeight(18)
                  .copyOption(CopyOptions.LocalDevice)
                Text('模型回答')
                  .fontSize(12)
                  .fontColor(C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                Text(rec.response.length > 0 ? rec.response : '（无）')
                  .fontSize(12)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                  .lineHeight(18)
                  .copyOption(CopyOptions.LocalDevice)
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 14, bottom: 14 })
              .borderRadius(R_CARD)
              .backgroundColor(C_CARD)
            }, (rec: CloudRequestRecord) => rec.id)
          }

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
}
