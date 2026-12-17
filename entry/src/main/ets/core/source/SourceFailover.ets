import { DiagnosticLog } from '../diagnostics/DiagnosticLog';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PlaySettings } from '../settings/PlaySettings';
import { PlatformHealth } from '../player/PlatformHealth';
import { SEARCH_PLATFORMS } from '../music/MusicSearch';
import { pickQuality } from '../music/Quality';
import { SourceEngine } from './SourceEngine';
import { SourceRouter } from './SourceRouter';
import { LxQuality, SourceInfo } from './LxTypes';

const DOMAIN: number = 0x0001;
const TAG: string = 'SourceFailover';

/**
 * 单次解析的预算（毫秒）
 *
 * 多候选时第一个源给 7 秒、之后每个 5 秒：用户能忍的「点了没声音」大概十秒上下，
 * 到点就中止、换下一个（以前要等满 SourceEngine 的 60 秒上限）。
 * 只有**一个**候选时给 25 秒：这时候没有「换人」的余地，慢不等于坏 ——
 * 很多音源是代理型的，脚本里还要再串几个请求。
 */
const FIRST_TIMEOUT_MS: number = 7000;
const NEXT_TIMEOUT_MS: number = 5000;
const SINGLE_TIMEOUT_MS: number = 25000;
const BUDGET_MS: number = 15000;

/**
 * 「最后兜底」那一次请求的预算（毫秒）
 *
 * 为什么要单独给一个：关掉「自动切换音源」时走的是 `single()` 那条路，
 * 它用的是引擎自己的上限（几十秒），慢一点的代理型音源最终是能出地址的；
 * 开着自动切换时，每个源只给 5~7 秒，慢源会被当成坏源杀掉。
 * 于是出现群里反馈的那句 ——「点了自动切换，反而放不了了」（2026-11-19 14:06）、
 * 「能用的源他也要转一会，是不是自动切源认为它不能播放，直接换源了」（同日 14:10）。
 *
 * 兜底这一次的语义是：**保证「开着自动切换」的成功率不低于「关着」**。
 * 所以给它和 `SINGLE_TIMEOUT_MS` 同量级的时间，且只跑一次、只在所有候选都失败后跑。
 */
const LAST_CHANCE_TIMEOUT_MS: number = 25000;

/**
 * 这个错算不算「慢」，而不是「坏」
 *
 * 我们自己是按预算中断请求的（超时），音源脚本内部的网络请求也会抛 timeout / abort。
 * 这类错误只能说明「这次没赶上」，不能说明「这个源不能用」—— 所以：
 *   - **不记** PlatformHealth 的冷却（那条记下去是 5 分钟，会把一个只是慢的源
 *     在整张歌单上晾五分钟，正是「开着自动切换反而全放不了」的成因之一）；
 *   - 仍然记 SourceRouter 的降级（让它在**本次**平台内排到后面去）。
 */
function isSlowFailure(message: string): boolean {
  const lower: string = message.toLowerCase();
  const words: string[] = ['timeout', 'timed out', '超时', 'abort', 'aborted', 'cancel', '取消'];
  for (const word of words) {
    if (lower.includes(word)) {
      return true;
    }
  }
  return false;
}

/**
 * 音频 URL 属于哪个平台（只认该平台自有 CDN；第三方代理 / 中转域名返回空串）
 *
 * 背景：QQ 歌单的 tx 歌曲，音源脚本内部常会自己搜关键词并兜底到酷我 / 网易，
 * 返回的 URL 直接指向别的平台 CDN。脚本只回 URL、不回歌曲信息，App 无法核对
 * 版本，结果 UI 显示原版、实际放伴奏 / 翻唱。这里识别出自有 CDN 时拒绝，
 * 让 App 自己的严格跨平台换源（会核对版本标记 + 时长）接手。
 */
export function audioPlatformOfUrl(url: string): string {
  const matched: RegExpMatchArray | null = url.match(/^https?:\/\/([^/?#]+)/);
  if (matched === null) {
    return '';
  }
  const host: string = matched[1].toLowerCase().replace(/:\d+$/, '');
  if (host === 'music.163.com' || host === 'music.126.net' || host.endsWith('.music.126.net')) {
    return 'wy';
  }
  if (host === 'kuwo.cn' || host.endsWith('.kuwo.cn') || host === 'kuwo.com' || host.endsWith('.kuwo.com')) {
    return 'kw';
  }
  if (host === 'kugou.com' || host.endsWith('.kugou.com') || host.endsWith('.kgcdn.com')) {
    return 'kg';
  }
  if (host === 'migu.cn' || host.endsWith('.migu.cn')) {
    return 'mg';
  }
  if (host === 'qqmusic.qq.com' || host.endsWith('.qqmusic.qq.com') ||
    host.endsWith('.tc.qq.com') || host.endsWith('.ptqqmusic.gitv.tv')) {
    return 'tx';
  }
  return '';
}

/** 音源返回了别家平台的 CDN 地址：拒绝，否则会绕过 App 的版本核对 */
function assertSamePlatformAudio(url: string, platform: string): void {
  if (!SEARCH_PLATFORMS.includes(platform)) {
    return;
  }
  const actual: string = audioPlatformOfUrl(url);
  if (actual.length > 0 && actual !== platform) {
    const message: string = `音源返回了其他平台（${actual}）的播放地址，已拒绝`;
    hilog.warn(DOMAIN, TAG, '%{public}s: %{public}s', platform, message);
    DiagnosticLog.getInstance().event('warn', TAG, 'route.foreignPlatformUrl', {
      'platform': platform,
      'actualPlatform': actual,
      'url': url,
    });
    throw new Error(message);
  }
}

/** 换源过程中的回调（播放链路要更新状态行与耗时日志，下载链路只要日志） */
export interface FailoverHooks {
  /** 用户切歌/取消：返回 true 就停止换源（已失败的源不记账） */
  isCancelled?: () => boolean;
  /** 即将换到某个源（播放链路用来更新「正在切换到音源「X」…」） */
  onSwitch?: (sourceId: string, name: string) => void;
  /** 某个源失败（播放链路用来记一笔耗时节点） */
  onAttemptFailed?: (sourceId: string, index: number, message: string) => void;
  /**
   * 这次解析是不是「用户正在等的播放」
   *
   * 决定换源时谁让谁：播放不能让（用户就等这一下），下载要让（后台任务，晚点再下没关系）。
   */
  isPlayback?: boolean;
  /**
   * 这次解析要**跳过**的音源 id
   *
   * 用在「地址解析成功但放不出来」的场景：那个源给的链已经 404 了，重新解析时必须把它
   * 排除掉，否则它会立刻再给一条同样失效的地址（同一批接口出来的链接寿命一样长）。
   */
  skipSources?: string[];
}

export interface FailoverOutcome {
  url: string;
  /** 实际解析出地址的音源 id */
  sourceId: string;
  /** 实际用的音质档（换源后会按该源声明的档位重新协商，可能与调用方给的不同） */
  quality: string;
}

function cancelled(hooks: FailoverHooks): boolean {
  return hooks.isCancelled !== undefined && hooks.isCancelled();
}

/**
 * 解析播放地址：配了多个音源时按路由表逐个试
 *
 * **播放与下载共用这一个实现** —— 取流能力是同源的：能放的源当然也能下。
 * 播放只是多挂了状态行与耗时日志的回调（见 FailoverHooks）。
 *
 * 顺序与规则：
 *   1. 候选顺序来自 SourceRouter（上次在这个平台成功过的源排最前，连败两次的排到队尾）；
 *   2. 正在冷却的源直接跳过（见 PlatformHealth），省掉一次注定失败的往返；
 *   3. 每个源单独一个短预算，到点就中止它名下的网络请求、换下一个；
 *   4. 成功即记账（路由表回首位 + 解除冷却），失败则累计降级；
 *   5. 全部失败才抛最后一个错误，并尽力把原先加载的源恢复回来。
 *
 * 关掉「自动切换音源」或平台不在内置搜索范围内（本地 / WebDAV / 听书）时，
 * 退化成「只问当前加载的那个源」——与加这项功能之前完全一致。
 */
export async function resolveUrlWithSourceFailover(
  musicInfoJson: string,
  platform: string,
  quality: string,
  hooks: FailoverHooks = {},
  wantQuality: string = '',
  parentId: string = '',
  qualityCeiling: string = '',
): Promise<FailoverOutcome> {
  const engine: SourceEngine = SourceEngine.getInstance();
  const router: SourceRouter = SourceRouter.getInstance();
  const health: PlatformHealth = PlatformHealth.getInstance();

  const correlationId: string = parentId.length > 0 ? parentId : DiagnosticLog.getInstance().newId('route');
  const trace = (event: string, sourceId: string = '', picked: string = quality, budget: number = 0, reason: string = '', url: string = '', stack: string = ''): void => {
    DiagnosticLog.getInstance().event('info', TAG, event, { 'auto': String(PlaySettings.getInstance().isAutoSourceSwitch()), 'platform': platform, 'loadedId': engine.getLoadedSourceId(), 'parentId': parentId, 'opId': correlationId, 'sourceId': sourceId, 'quality': picked, 'budgetMs': String(budget), 'reason': reason, 'url': url, 'stack': stack });
  };
  trace('route.start');
  if (cancelled(hooks)) { throw new Error('已取消'); }
  const single = async (): Promise<FailoverOutcome> => {
    const loadedId: string = engine.getLoadedSourceId();
    const picked: string = pickQuality(musicInfoJson, platform, quality, qualityCeiling);
    if (hooks.skipSources !== undefined && hooks.skipSources.includes(loadedId)) { throw new Error('当前音源已被排除'); }
    trace('route.attempt', loadedId, picked, 0, 'single');
    const url: string = await engine.getMusicUrl(musicInfoJson, picked as LxQuality, platform, undefined, correlationId);
    if (cancelled(hooks) || loadedId !== engine.getLoadedSourceId()) { throw new Error('已取消或音源已变更'); }
    if (url.trim().length === 0) { throw new Error('音源返回空播放地址'); }
    assertSamePlatformAudio(url, platform);
    trace('route.success', loadedId, picked, 0, 'single', url);
    return { url: url, sourceId: loadedId, quality: picked };
  };
  if (!PlaySettings.getInstance().isAutoSourceSwitch() || !SEARCH_PLATFORMS.includes(platform)) {
    return await single();
  }

  const sources: SourceInfo[] = engine.listSources();
  const allIds: string[] = [];
  for (const info of sources) {
    allIds.push(info.id);
  }
  const loadedId: string = engine.getLoadedSourceId();
  const loadedSupports: boolean = loadedId.length > 0 && engine.supportsAction(platform, 'musicUrl');
  let candidates: string[] = router.candidates(platform, loadedId, loadedSupports, allIds, wantQuality);
  const skip: string[] = hooks.skipSources !== undefined ? hooks.skipSources : [];
  if (skip.length > 0) {
    const kept: string[] = [];
    for (const id of candidates) {
      if (!skip.includes(id)) {
        kept.push(id);
      } else {
        trace('route.skip', id, quality, 0, 'excluded');
      }
    }
    candidates = kept;
  }
  if (candidates.length === 0) {
    // 一个源都没有（或都被判定为不支持这个平台）：照老路子走，让引擎给出准确报错
    if (skip.length > 0) { throw new Error('没有可用的音源（已排除不可播放音源）'); }
    return await single();
  }
  trace('route.candidates', '', quality, 0, candidates.join(','));
  const previousId: string = loadedId;
  let ownedId: string = loadedId;
  /**
   * 第一个候选若是「当前已加载的源」，按**关闭开关时的同等耐心**给它（SINGLE_TIMEOUT_MS）。
   *
   * 慢 ≠ 坏：很多代理型音源本来就要转几秒到十几秒，关着开关时给 25 秒是能成功的；
   * 开着开关以前多源时第一个也只给 7 秒，于是「能用的源也被判死、切到别的源后放不出来」
   * （群反馈 2026-11-19 14:06/14:10）。当前源排第一时，
   * 且给它长预算 ——「开着」的成功率不低于「关着」。
   *
   * 例外：它在路由表里已连续失败 ≥2 次（真坏了）时仍给短预算，别让坏源每首歌卡 25 秒。
   */
  const firstIsLoaded: boolean = candidates[0] === loadedId;
  const loadedStreak: number = router.failStreakOf(loadedId, platform);
  const firstBudget: number = firstIsLoaded
    ? (loadedStreak >= 2 ? FIRST_TIMEOUT_MS : SINGLE_TIMEOUT_MS)
    : (candidates.length > 1 ? FIRST_TIMEOUT_MS : SINGLE_TIMEOUT_MS);
  /** 第一发已经用长预算试过当前源了：全部失败后不必再用 lastChance 对同一个源重跑 */
  let longAttempt: boolean = false;
  // 第一发可能本身就占 25 秒：总预算要把这一段让出来，否则循环会在第一发之后立刻按「预算耗尽」退出
  let deadline: number = Date.now() + BUDGET_MS;
  let lastError: Error = new Error('没有可用的音源');
  for (let i = 0; i < candidates.length; i++) {
    if (cancelled(hooks)) {
      throw lastError;
    }
    if (Date.now() >= deadline) {
      hilog.info(DOMAIN, TAG, 'failover budget exhausted, platform=%{public}s', platform);
      break;
    }
    const id: string = candidates[i];
    if (health.isCooling(id, platform)) {
      hilog.info(DOMAIN, TAG, 'skip cooling source %{public}s on %{public}s', id, platform);
      trace('route.skip', id, quality, 0, 'cooling');
      continue;
    }
    const declares: boolean = wantQuality.length > 0 && router.declaresQuality(id, platform, wantQuality);
    let budget: number = i === 0 ? firstBudget : NEXT_TIMEOUT_MS;
    let attemptQuality: string = quality;
    try {
      if (id !== engine.getLoadedSourceId() || !engine.isInited()) {
        // 换源要重新注入脚本，会打断此刻还在等回调的解析：
        //   - 播放：不能让，用户就在等这一下（打断的可能是别人的下载/预取，重来即可）；
        //   - 下载：让位，等那次解析结束再换，别把正在起播的歌打断。
        if (hooks.isPlayback !== true && engine.hasPendingResolve()) {
          trace('route.skip', id, quality, budget, 'resolve-pending');
          hilog.info(DOMAIN, TAG, 'skip switching to %{public}s: another resolve pending', id);
          continue;
        }
        if (hooks.onSwitch !== undefined) {
          hooks.onSwitch(id, router.nameOf(id));
        }
        if (cancelled(hooks)) { throw new Error('已取消'); }
        ownedId = id;
        await engine.loadSource(id);
        if (cancelled(hooks)) {
          throw lastError;
        }
      }
      if (engine.getLoadedSourceId() !== id) { throw new Error('音源已被其他请求变更'); }
      if (!engine.supportsAction(platform, 'musicUrl')) {
        throw new Error(`音源「${router.nameOf(id)}」不支持 ${platform} 平台`);
      }
      // 换完源之后重新协商一次音质：每个源声明的档位不一样，
      // 同一个 musicInfo 在这个源上能拿母带、在那个源上只能拿 320K
      attemptQuality = declares && qualityCeiling.length === 0 ? wantQuality
        : pickQuality(musicInfoJson, platform, quality, qualityCeiling);
      if (!(id === previousId && budget === SINGLE_TIMEOUT_MS)) {
        budget = Math.min(budget, Math.max(0, deadline - Date.now()));
        if (budget <= 0) { throw new Error('换源总预算超时'); }
      }
      trace('route.attempt', id, attemptQuality, budget);
      if (id === previousId && budget === SINGLE_TIMEOUT_MS) { longAttempt = true; deadline += budget; }
      const url: string = await engine.getMusicUrl(musicInfoJson, attemptQuality as LxQuality, platform, budget, correlationId);
      if (attemptQuality !== quality || !declares) {
        hilog.info(DOMAIN, TAG, 'resolved with quality %{public}s on %{public}s', attemptQuality, id);
      }
      if (cancelled(hooks) || engine.getLoadedSourceId() !== id) { throw new Error('已取消或音源已变更'); }
      if (url.trim().length === 0) { throw new Error('音源返回空播放地址'); }
      assertSamePlatformAudio(url, platform);
      trace('route.success', id, attemptQuality, budget, '', url);
      health.markSuccess(id, platform);
      router.markSuccess(id, platform);
      return { url: url, sourceId: id, quality: attemptQuality };
    } catch (e) {
      lastError = e as Error;
      if (cancelled(hooks) || engine.getLoadedSourceId() !== ownedId) {
        // 用户已经切歌：这次失败不该记到源头上
        throw lastError;
      }
      hilog.warn(DOMAIN, TAG, 'source %{public}s failed on %{public}s: %{public}s',
        id, platform, lastError.message);
      if (hooks.onAttemptFailed !== undefined) {
        hooks.onAttemptFailed(id, i, lastError.message);
      }
      if (cancelled(hooks)) { throw lastError; }
      // 「慢」和「坏」要分开记账，见 isSlowFailure 的说明：
      // 超时只让它在本次平台内排到后面，不该吃 5 分钟的平台冷却。
      if (!isSlowFailure(lastError.message)) {
        health.markFailure(id, platform, lastError.message);
      } else {
        hilog.info(DOMAIN, TAG, 'source %{public}s timed out on %{public}s (slow, not broken)',
          id, platform);
      }
      trace('route.failure', id, attemptQuality, budget, lastError.message, '', lastError.stack === undefined ? '' : lastError.stack);
      router.markFailure(id, platform, lastError.message);
    }
  }
  // 所有候选都失败了 —— 但这不等于这首歌放不出来，见 lastChance 的注释。
  // 第一发已经用长预算试过当前源的话，不必再对同一个源重跑一遍（省掉一次 25 秒）。
  if (cancelled(hooks) || engine.getLoadedSourceId() !== ownedId) { throw lastError; }
  trace('route.lastChance', previousId, quality, LAST_CHANCE_TIMEOUT_MS, skip.includes(previousId) ? 'excluded' : longAttempt ? 'already-attempted' : 'fallback');
  const last: FailoverOutcome | null = longAttempt || skip.includes(previousId)
    ? null
    : await lastChance(previousId, musicInfoJson, platform, quality, correlationId, qualityCeiling, hooks);
  if (cancelled(hooks) || (engine.getLoadedSourceId() !== ownedId && engine.getLoadedSourceId() !== previousId)) { throw lastError; }
  if (last !== null) {
    trace('route.success', last.sourceId, last.quality, LAST_CHANCE_TIMEOUT_MS, 'lastChance', last.url);
    router.markSuccess(last.sourceId, platform);
    health.markSuccess(last.sourceId, platform);
    return last;
  }
  trace('route.failure', previousId, quality, LAST_CHANCE_TIMEOUT_MS, 'lastChance did not resolve');
  if (hooks.isPlayback === true || !engine.hasPendingResolve()) { await restoreLoadedSource(previousId); }
  throw lastError;
}

/**
 * 最后兜底：用**原来加载的那个源 + 长预算**再试一次
 *
 * 这一条是为了让「开着自动切换」不比「关着」更差。关着的时候走 `single()`，
 * 拿当前源、给足时间、直接请求 —— 很多"慢但能用"的源在那条路上是成功的；
 * 开着的时候每个源只有 5~7 秒，慢源被逐个判死，最后反而放不出来。
 *
 * 三个刻意的选择：
 *   1. **忽略冷却**（不查 health.isCooling）：这是最后一次机会，宁可再撞一次墙；
 *   2. **不换源**：只用 previousId（进来时已经加载着的那个），因为换源要重新注入脚本，
 *      而这会儿用户已经等了一段时间，再折腾一次注入只会更慢；
 *   3. **失败就返回 null**，不抛错 —— 调用方照旧抛原来那个错，报错口径不变。
 */
async function lastChance(previousId: string, musicInfoJson: string, platform: string,
  quality: string, parentId: string = '', qualityCeiling: string = '', hooks: FailoverHooks = {}): Promise<FailoverOutcome | null> {
  const engine: SourceEngine = SourceEngine.getInstance();
  if (cancelled(hooks) || previousId.length === 0 || (hooks.isPlayback !== true && engine.hasPendingResolve())) {
    return null;
  }
  try {
    if (engine.getLoadedSourceId() !== previousId || !engine.isInited()) {
      if (hooks.isPlayback !== true && engine.hasPendingResolve()) { return null; }
      await engine.loadSource(previousId);
    }
    if (cancelled(hooks) || !engine.supportsAction(platform, 'musicUrl')) {
      return null;
    }
    const picked: string = pickQuality(musicInfoJson, platform, quality, qualityCeiling);
    DiagnosticLog.getInstance().event('info', TAG, 'route.lastChance.attempt', { 'opId': parentId, 'sourceId': previousId, 'platform': platform, 'quality': picked, 'budgetMs': String(LAST_CHANCE_TIMEOUT_MS) });
    const url: string = await engine.getMusicUrl(musicInfoJson, picked as LxQuality, platform,
      LAST_CHANCE_TIMEOUT_MS, parentId);
    if (cancelled(hooks) || engine.getLoadedSourceId() !== previousId || url.trim().length === 0) {
      return null;
    }
    assertSamePlatformAudio(url, platform);
    hilog.info(DOMAIN, TAG, 'last chance resolved on %{public}s (%{public}s)',
      previousId, platform);
    return { url: url, sourceId: engine.getLoadedSourceId(), quality: picked };
  } catch (e) {
    DiagnosticLog.getInstance().event('warn', TAG, 'route.lastChance.failure', { 'opId': parentId, 'sourceId': previousId, 'platform': platform, 'message': (e as Error).message, 'stack': (e as Error).stack ?? '' });
    hilog.warn(DOMAIN, TAG, 'last chance failed on %{public}s: %{public}s',
      previousId, (e as Error).message);
    return null;
  }
}

/**
 * 换源链路全部失败后，把原来那个源加载回来（best effort）
 *
 * loadSource 一进来就把引擎标成「未初始化」，中途失败（脚本报错 / 沙箱没挂）会让
 * 引擎停在半个状态：这时候连别的平台的歌都解析不了。恢复失败只记日志 ——
 * 用户还能去音源设置里手动加载，不该因为这次恢复再抛一个错。
 */
async function restoreLoadedSource(previousId: string): Promise<void> {
  const engine: SourceEngine = SourceEngine.getInstance();
  if ((engine.isInited() && engine.getLoadedSourceId() === previousId) || previousId.length === 0) {
    return;
  }
  try {
    await engine.loadSource(previousId);
    hilog.info(DOMAIN, TAG, 'restored previous source after failed failover: %{public}s', previousId);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'failed to restore previous source %{public}s: %{public}s',
      previousId, (e as Error).message);
  }
}
