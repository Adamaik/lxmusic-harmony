/**
 * 心动模式 · 反馈分档
 *
 * 这是「移植过来反而升级」的地方：heartbeat_ondevice 的数据只有 user/track/timestamp
 * 三列，**没有跳过 / 听完标签**，它自己在 HANDOFF 里把这条列为 P0 硬伤，只能拿算术
 * 记账去补。而「聆听」的 ListenLog 已经记了 playedMs（真的在出声的时长）与 AVPlayer
 * 报的真实 durationMs —— 真实标签是现成的。
 *
 * 分档口径与 ListenLog 保持一致：
 *   < 30 秒 或 < 20%   → 跳过（强负）
 *   20% ~ 85%          → 播放（弱正）
 *   >= 85%             → 听完（正，85% 即 ListenLog 的 COMPLETE_RATIO）
 *   收藏               → 收藏（强正，用户的显式信号优先于时长）
 *   近期重复播放       → 重复（最强正）
 *
 * 注意：这里刻意**不**用「切歌」当跳过信号。切歌只能说明离开，不能说明不喜欢
 * （可能是接电话、可能是主动找另一首），所以只看真正听了多久。
 */

import {
  FB_COMPLETE,
  FB_LIKE,
  FB_PLAY,
  FB_REPEAT,
  FB_SKIP,
  HEART_COMPLETE_RATIO,
  HEART_DEFAULT_DURATION_MS,
  HEART_PLAY_MS
} from './HeartTypes';

/** 完播率（0~1）；时长未知按兜底值算，保证永远算得出来而不是「算不出」 */
export function completionRatio(playedMs: number, durationMs: number): number {
  const duration: number = durationMs > 0 ? durationMs : HEART_DEFAULT_DURATION_MS;
  if (playedMs <= 0) {
    return 0;
  }
  const ratio: number = playedMs / duration;
  return ratio > 1 ? 1 : ratio;
}

/**
 * 纯时长分档（不知道收藏/重复时的兜底）
 *
 * @param playedMs 这一次真的出声的时长（毫秒）
 * @param durationMs 歌曲总时长（毫秒），未知传 0
 */
export function feedbackOf(playedMs: number, durationMs: number): number {
  const ratio: number = completionRatio(playedMs, durationMs);
  if (playedMs < HEART_PLAY_MS || ratio < 0.2) {
    return FB_SKIP;
  }
  if (ratio >= HEART_COMPLETE_RATIO) {
    return FB_COMPLETE;
  }
  return FB_PLAY;
}

/**
 * 带上下文的分档（推荐用这个）
 *
 * @param playedMs 这次出声时长
 * @param durationMs 总时长，未知 0
 * @param liked 是否已收藏
 * @param recentPlays 这首歌最近（比如近 7 天）已被播放的次数，含本次
 */
export function feedbackWithContext(playedMs: number, durationMs: number, liked: boolean,
  recentPlays: number): number {
  // 显式信号优先：收藏了就不因为这次只听了 10 秒而判成跳过
  if (liked) {
    return FB_LIKE;
  }
  if (recentPlays >= 3) {
    return FB_REPEAT;
  }
  return feedbackOf(playedMs, durationMs);
}

/**
 * 一次收听的「结束」如何记账（全局口径）
 *
 * 与 {@link feedbackWithContext} 的区别：
 *   - 不再因为「已收藏」就把整次收听吞掉：收藏是显式的正反馈，但「听完/重复」同样是
 *     有效信号；只在**短播**时让收藏压过跳过（不喜欢的人不会收藏）。
 *   - `FB_REPEAT` 真正接上：近 7 天第 3 次听满同一首 → 重复（最强正）。
 *   - 返回 -1 表示这次不足以形成反馈（3 秒内点开就切走 / 收藏歌的短播），
 *     调用方直接丢弃。
 *
 * @param playedMs    这一次实际出声的时长
 * @param durationMs  歌曲真实时长（0 = 未知，按兜底值算完播率）
 * @param recentPlays 近 7 天这首歌听满 30 秒的次数（含本次）
 * @param liked       是否已收藏
 */
export function classifyListen(playedMs: number, durationMs: number, recentPlays: number,
  liked: boolean): number {
  // 3 秒内点开就切走：不算「不喜欢」，只当误触
  if (playedMs < 3000) {
    return -1;
  }
  const ratio: number = completionRatio(playedMs, durationMs);
  const shortListen: boolean = playedMs < HEART_PLAY_MS || ratio < 0.2;
  if (shortListen) {
    // 收藏过的歌短播不判跳过：显式喜欢优先，避免「接个电话就拉黑」
    return liked ? -1 : FB_SKIP;
  }
  if (recentPlays >= 3) {
    return FB_REPEAT;
  }
  if (ratio >= HEART_COMPLETE_RATIO) {
    return FB_COMPLETE;
  }
  return FB_PLAY;
}

/**
 * 反馈强度：跳过给固定 0.3（能扣亲和但不至于一次误滑就压死），
 * 重复给 1（最强正），其余按完播率连续折算。
 */
export function listenWeight(kind: number, playedMs: number, durationMs: number): number {
  if (kind === FB_SKIP) {
    return 0.3;
  }
  if (kind === FB_REPEAT) {
    return 1;
  }
  return feedbackWeight(playedMs, durationMs);
}

/**
 * 反馈强度（0~1，连续）—— 分档之后的「有多强」
 *
 * 为什么要它：分档只有三档，**听 20% 和听 80% 都算 FB_PLAY**，对画像的贡献一模一样。
 * 而完播率本身是连续信号，应该按比例给学习率。
 *
 * 映射：
 *   ratio ≤ 0.2  → 0.3（够到「算一次播放」的门槛，但几乎不动口味）；出声 < 30 秒 → 0.08
 *   0.2 ~ 0.85   → 0.3 → 1.0 线性
 *   ≥ 0.85       → 1.0（与「听完」同强）
 *
 * @param playedMs 这次真的出声的时长（毫秒）
 * @param durationMs 总时长（毫秒），未知传 0
 */
export function feedbackWeight(playedMs: number, durationMs: number): number {
  const ratio: number = completionRatio(playedMs, durationMs);
  if (playedMs < HEART_PLAY_MS) {
    // 连 30 秒都没到：算跳过，强度也最弱（避免接电话误伤）
    return 0.08;
  }
  if (ratio >= HEART_COMPLETE_RATIO) {
    return 1;
  }
  if (ratio <= 0.2) {
    return 0.3;
  }
  return 0.3 + ((ratio - 0.2) / (HEART_COMPLETE_RATIO - 0.2)) * 0.7;
}
