/**
 * 实时频谱总线（native EQ 管线 → 播放页）
 *
 * native 在对正在播放的 PCM 做 FFT，每 ~33ms 回调一次 16 段能量（0~1）。
 * 这里用最轻的「单订阅者回调」模型（与 core/sync/FavoriteEventBus 同款），
 * 不走 AppStorage：频谱是每帧变化的高频数据，写 AppStorage 会唤醒所有监听它的组件，
 * 而这个数据只有一个消费者（PlayerView 的频谱条），直接回调最小开销。
 *
 * 只有开 EQ 且管线在跑时才有数据；不开 EQ / 暂停时 native 不回调，
 * PlayerView 的频谱条按「静止/律动」降级（见 ui/PlayerStage 的 PlayerSpectrum）。
 */
export type SpectrumHandler = (levels: number[]) => void;

let handler: SpectrumHandler | null = null;

/** 播放页订阅（同一时刻只有一个订阅者） */
export function setSpectrumHandler(h: SpectrumHandler | null): void {
  handler = h;
}

/** native 回调入口：把 16 段能量交给当前订阅者 */
export function emitSpectrum(levels: number[]): void {
  if (handler !== null) {
    handler(levels);
  }
}
