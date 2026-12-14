/**
 * 声学 POC 统计页（只做测量，不进入推荐/画像打分）
 *
 * 这里只验证：seek 成功率、3×10s 耗时、并发/RSS、缓存优先、覆盖落表。
 * 不引入 ONNX/YAMNet，也不改变播放链路。
 */

import { AcousticPoc, AcousticPocMode, AcousticPocRecord, AcousticPocSummary } from '../core/acoustic/AcousticPoc';
import { PlaySession, SongItem } from '../core/player/PlaySession';
import { HintText } from '../ui/SettingWidgets';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_SUB, C_TEXT_WEAK, R_CARD } from '../ui/Theme';

@Component
export struct AcousticPocView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;

  @State busy: boolean = false;
  @State status: string = '';
  @State records: AcousticPocRecord[] = [];
  @State summaryLines: string[] = [];

  aboutToAppear(): void {
    this.refresh();
  }

  private refresh(): void {
    const svc: AcousticPoc = AcousticPoc.getInstance();
    this.records = svc.list();
    const s: AcousticPocSummary = svc.summary();
    this.summaryLines = [
      `记录 ${s.total} 条；完整 ${(s.completeRate * 100).toFixed(1)}%；片段成功 ${(s.segmentOkRate * 100).toFixed(1)}%；seek 成功 ${(s.seekOkRate * 100).toFixed(1)}%（${s.segmentTotal} 段）`,
      `本地缓存 记录 ${s.localTotal}/完整 ${s.localComplete}/段 ${s.localSegOk}/${s.localSegTotal}/seek ${s.localSeekOk}/${s.localSegTotal}`,
      `直连 URL 记录 ${s.urlTotal}/完整 ${s.urlComplete}/段 ${s.urlSegOk}/${s.urlSegTotal}/seek ${s.urlSeekOk}/${s.urlSegTotal}`,
      `代理 URL 记录 ${s.proxyTotal}/完整 ${s.proxyComplete}/段 ${s.proxySegOk}/${s.proxySegTotal}/seek ${s.proxySeekOk}/${s.proxySegTotal}`,
      `本地 p50/p95 = ${s.localP50Ms}/${s.localP95Ms}ms；直连 ${s.urlP50Ms}/${s.urlP95Ms}ms；代理 ${s.proxyP50Ms}/${s.proxyP95Ms}ms`,
      `fallback 段 ${s.fallbackSegments}；并发峰值 ${s.peakActive}；峰值 RSS ${(s.peakRssKb / 1024).toFixed(1)} MB`,
      `代理上游请求合计 ${s.proxyRequests}；cache 命中却走网络 ${s.cacheNetworkViolations} 条`,
    ];
  }

  private modeLabel(mode: AcousticPocMode): string {
    if (mode === 'cache') {
      return '本地缓存';
    }
    if (mode === 'proxy') {
      return '回环代理 URL';
    }
    return '直连 URL';
  }

  private recordText(rec: AcousticPocRecord): string {
    const covered: string = rec.covered.length > 0 ? rec.covered.join('/') : '-';
    const failed: string = rec.failed.length > 0 ? rec.failed.join('/') : '-';
    const segLines: string[] = [];
    for (const seg of rec.segments) {
      segLines.push(
        `  ${seg.positionPercent}% target=${seg.targetMs}ms firstPts=${seg.firstPtsMs}ms `
          + `pre=${seg.preRollMs}ms decoded=${seg.decodedAudioMs}ms decW=${seg.decodeWallMs}ms `
          + `feat=${seg.featureMs}ms ${seg.ok ? 'OK' : 'FAIL'}${seg.fallback ? ' FALLBACK' : ''}`
          + `${seg.timeout ? ' TIMEOUT' : ''}${seg.truncated ? ' TRUNC' : ''}`
          + ` bpm=${seg.bpm.toFixed(1)} e=${seg.energy.toFixed(3)} c=${seg.spectralCentroidHz.toFixed(0)} zcr=${seg.zcr.toFixed(3)}`
          + `${seg.error.length > 0 ? ' err=' + seg.error : ''}`);
    }
    const seen: string = rec.usedNetwork ? '网络' : '本地文件';
    const extra: string = rec.extraRequests >= 0 ? String(rec.extraRequests) : '未知(系统解封装器)';
    return `${rec.name} - ${rec.singer}\n`
      + `${this.modeLabel(rec.mode)} / ${seen} / covered=${covered} / complete=${rec.complete} / failed=${failed}\n`
      + `wall=${rec.wallMs}ms setup=${rec.setupMs}ms queued=${rec.queuedMs}ms active=${rec.activeAtStart}/${rec.peakActive} `
      + `rss=${rec.rssBeforeKb}->${rec.rssAfterKb} peak=${rec.rssPeakKb}KB extraReq=${extra} proxyBytes=${rec.proxyBytes}\n`
      + `${rec.durationMs}ms ${rec.sampleRate}Hz ${rec.channels}ch bits=${rec.bits} ${rec.message}\n`
      + segLines.join('\n');
  }

  private async runCache(parallel: number): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.status = parallel > 1 ? '正在并发跑缓存文件（4 个，native 上限 2 路）…' : '正在串行跑缓存文件（最多 20 个）…';
    try {
      const svc: AcousticPoc = AcousticPoc.getInstance();
      const out: AcousticPocRecord[] = await svc.runCacheFileBatch(parallel > 1 ? 4 : 20, parallel);
      this.status = out.length > 0 ? `完成 ${out.length} 条缓存记录` : '当前队列里没有命中本地缓存的歌';
    } catch (e) {
      this.status = '运行失败：' + String(e);
    }
    this.busy = false;
    this.refresh();
  }

  private async runUrlSamples(mode: AcousticPocMode): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.status = mode === 'proxy' ? '正在跑 URL 批量（代理 10 首）…' : '正在跑 URL 批量（直连 10 首）…';
    try {
      const out: AcousticPocRecord[] = await AcousticPoc.getInstance()
        .runUrlBatch(10, mode, 1);
      this.status = out.length > 0 ? `完成 ${out.length} 条 URL 记录` : '地址缓存里没有可用 URL';
    } catch (e) {
      this.status = '运行失败：' + String(e);
    }
    this.busy = false;
    this.refresh();
  }

  private async runCurrent(mode: AcousticPocMode): Promise<void> {
    if (this.busy) {
      return;
    }
    const item: SongItem | null = PlaySession.getInstance().current;
    if (item === null) {
      this.status = '当前没有正在播放的歌';
      return;
    }
    this.busy = true;
    this.status = mode === 'proxy' ? '正在跑当前播放地址（回环代理）…' : '正在跑当前播放地址（直连）…';
    try {
      const rec: AcousticPocRecord = await AcousticPoc.getInstance().runSong(item, mode);
      this.status = rec.ok ? '完成 1 条记录' : '完成但未通过：' + rec.message;
    } catch (e) {
      this.status = '运行失败：' + String(e);
    }
    this.busy = false;
    this.refresh();
  }

  private clearAll(): void {
    if (this.busy) {
      return;
    }
    AcousticPoc.getInstance().clear();
    this.status = '已清空 POC 记录';
    this.refresh();
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 14 }) {
          Column().height(this.topInset + 6).width('100%')

          Column({ space: 8 }) {
            Text('声学 POC（只做测量，不改推荐）')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            HintText({
              text: '每首解码 0 / 45% / 尾 3 段 × 10s，只算 BPM / 能量 / 频谱质心 / 过零率；'
                + '记录 seek 成败、fallback、耗时、RSS、并发、缓存是否优先。不引入 ONNX/YAMNet。',
            })
            Button(this.busy ? '运行中…' : '跑缓存文件（串行 20 个）')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.runCache(1);
              })
            Button('跑缓存文件（并发 4 个，native 上限 2）')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.runCache(4);
              })
            Button('跑当前播放 URL（直连）')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.runCurrent('url');
              })
            Button('跑当前播放 URL（回环代理，可数请求）')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.runCurrent('proxy');
              })
            Button('跑 URL 批量（直连 10 首）')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.runUrlSamples('url');
              })
            Button('跑 URL 批量（代理 10 首）')
              .width('100%')
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.runUrlSamples('proxy');
              })
            Row({ space: 8 }) {
              Button('刷新')
                .layoutWeight(1)
                .height(36)
                .fontSize(13)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .onClick(() => {
                  this.refresh();
                })
              Button('清空记录')
                .layoutWeight(1)
                .height(36)
                .fontSize(13)
                .fontColor(C_RED)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .onClick(() => {
                  this.clearAll();
                })
            }
            if (this.status.length > 0) {
              Text(this.status)
                .fontSize(12)
                .fontColor(C_TEXT_SUB)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          Column({ space: 6 }) {
            Text('汇总')
              .fontSize(15)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
            ForEach(this.summaryLines, (line: string) => {
              Text(line)
                .fontSize(12)
                .fontColor(C_TEXT_SUB)
                .width('100%')
                .textAlign(TextAlign.Start)
            }, (line: string) => line)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          if (this.records.length === 0) {
            Text('还没有记录。先播放一首歌，再点上面的按钮。')
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
              .padding({ left: 4, right: 4 })
          } else {
            ForEach(this.records, (rec: AcousticPocRecord) => {
              Column({ space: 6 }) {
                Text(this.recordText(rec))
                  .fontSize(11.5)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
              .width('100%')
              .padding({ left: 14, right: 14, top: 12, bottom: 12 })
              .borderRadius(R_CARD)
              .backgroundColor(C_CARD)
            }, (rec: AcousticPocRecord) => `${rec.songKey}|${rec.mode}|${rec.updatedAt}`)
          }

          Column().height(this.bottomInset + 20).width('100%')
        }
        .width('100%')
        .padding({ left: 12, right: 12 })
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.None)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
