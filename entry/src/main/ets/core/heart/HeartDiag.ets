/**
 * 心动模式 · 诊断快照（给「体检按钮」用）
 *
 * 真机上调推荐，只看散落的 hilog 很难判断「现在画像是什么状态、池子是哪一版、
 * 种子会话还在不在、反馈到底记了几条」。这里把关键状态收成一段**结构化、可 grep、
 * 脱敏**的文本：
 *
 *   - 只输出数字 / 计数 / 开关，不输出关键词原文、自述原文、云端 Key；
 *   - 同时写 hilog（Tag=HeartDiag，一行一项，方便 hdc 抓）与 DiagnosticLog
 *     （App 内「上报日志」能一起导出）；
 *   - 失败不影响任何业务：诊断是只读的。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';

import { DiagnosticLog } from '../diagnostics/DiagnosticLog';
import { ProfileService } from './ProfileService';
import { ProfileStore } from './ProfileStore';
import { FeedbackService } from './FeedbackService';
import { HeartCache } from './HeartCache';
import { HeartPoolLog } from './HeartPoolLog';
import { HeartSettings } from './HeartSettings';
import { HeartProfileSnapshot } from './HeartProfile';
import { sharedHeartRadio } from './HeartRadio';

const DOMAIN: number = 0x0002;
const TAG: string = 'HeartDiag';

export class HeartDiag {
  /**
   * 生成诊断报告（多行）
   *
   * @param now 当前时间（毫秒），单测可注入固定值
   */
  static build(now: number = Date.now()): string[] {
    const lines: string[] = [];
    const stamp: string = new Date(now).toISOString();
    lines.push(`== 心动诊断 ${stamp} ==`);

    // ---- 画像 ----
    try {
      const profile: ProfileService = ProfileService.getInstance();
      const snap: HeartProfileSnapshot = profile.profileSnapshot();
      let tasteNorm: number = 0;
      for (const v of snap.taste) {
        tasteNorm += v * v;
      }
      const kw = profile.keywordState();
      const stats = profile.statsRef();
      lines.push(`profile steps=${snap.steps} hasTaste=${snap.hasTaste} dim=${snap.dim}`
        + ` tasteNorm=${Math.sqrt(tasteNorm).toFixed(4)} anchor=${snap.anchor === null ? 0 : 1}`);
      lines.push(`profile artistAff=${snap.artistAff.length} albumAff=${snap.albumAff.length}`
        + ` skips=${snap.skips.length} exposure=${snap.exposure.length} blacklist=${snap.blacklist.length}`);
      lines.push(`profile keywords user=${kw.user.length} userAt=${kw.userAt}`
        + ` cloud=${kw.cloud.length} cloudAt=${kw.cloudAt} descLen=${profile.description().length}`);
      lines.push(`profile stats builds=${stats.buildsUsed} plays=${stats.plays}`
        + ` lastAutoRefresh=${stats.lastAutoRefreshAt} canRefresh=${profile.canAutoRefreshNow(now) ? 1 : 0}`);
      lines.push(`profile store savedAt=${profile.savedAt()} schema=2`);
      lines.push(`profile context=${profile.contextSize()} decayAt=${snap.lastDecayAt === undefined ? 0 : snap.lastDecayAt}`);
    } catch (e) {
      lines.push(`profile <error ${JSON.stringify(e)}>`);
    }

    // ---- 候选池 / 种子 ----
    try {
      const radio = sharedHeartRadio();
      const settings: HeartSettings = HeartSettings.getInstance();
      const store = ProfileStore.getInstance();
      lines.push(`pool pooled=${radio.pooled} library=${radio.librarySize}`
        + ` interest=${radio.interestSize} shown=${radio.shownCount} exhausted=${radio.exhausted ? 1 : 0}`
        + ` ready=${radio.isReady ? 1 : 0}`);
      lines.push(`cache savedAt=${HeartCache.getInstance().savedAt()}`);
      lines.push(`poollog ${HeartPoolLog.getInstance().summary()}`);
      const feedback = FeedbackService.getInstance();
      lines.push(`seed enabled=${settings.seedEnabled() ? 1 : 0}`
        + ` channels=${settings.seedUseChannels() ? 1 : 0}`
        + ` playlists=${settings.seedUsePlaylists() ? 1 : 0}`
        + ` share=${settings.seedShareEnabled() ? settings.seedSharePercent() : 0}%`
        + ` feedbackDiscount=${settings.seedFeedbackDiscount() ? 1 : 0}`
        + ` session=${feedback.inSeedSession(now) ? 1 : 0}`);
      lines.push(`guards artistCap=${settings.artistCapEnabled() ? settings.artistCapPerBatch() : 0}`
        + ` tempExcludeH=${settings.tempExcludeHours()} playedCooldownH=${settings.playedCooldownHours()}`);
      lines.push(`explore eps=${settings.explorePercent()}% newSong=${settings.newSongPercent()}%`
        + ` eraDiversity=${settings.eraDiversity() ? 1 : 0} albumDiversity=${settings.albumDiversity() ? 1 : 0}`);
      lines.push(`feedback ${feedback.diagLine(now)}`);
      lines.push(`similar ${radio.similarStatsLine()}`);
      lines.push(radio.recentDiagLine());
      lines.push(`settings heart=${settings.enabled() ? 1 : 0} keywordMode=${settings.keywordMode()}`
        + ` poolLimit=${settings.poolLimit()} storeInit=${store.ready ? 1 : 0}`);
    } catch (e) {
      lines.push(`pool <error ${JSON.stringify(e)}>`);
    }
    return lines;
  }

  /**
   * 写日志：hilog 一行一项 + DiagnosticLog 一条事件
   *
   * @returns 写了几行（界面提示用）
   */
  static emit(): number {
    const lines: string[] = HeartDiag.build();
    for (const line of lines) {
      hilog.info(DOMAIN, TAG, '%{public}s', line);
    }
    DiagnosticLog.getInstance().event('info', 'heart', 'diag', {
      'lines': String(lines.length),
      'report': lines.join('\n'),
    });
    DiagnosticLog.getInstance().flush();
    return lines.length;
  }

  /** 给界面看的一行摘要 */
  static summary(): string {
    const lines: string[] = HeartDiag.build();
    if (lines.length < 4) {
      return lines.join(' / ');
    }
    return lines[1] + '；' + lines[3] + '；' + lines[5];
  }
}
