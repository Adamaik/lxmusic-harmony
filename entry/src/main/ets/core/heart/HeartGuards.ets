/**
 * 心动模式 · 防固化护栏（纯函数，可宿主机单测）
 *
 * 定稿 §5 的三条护栏里，有两条是「算术」：
 *   - 种子候选占池子的上限（默认 40%）：算出池子目标大小，差额由画像候选补；
 *   - 同艺人每批上限（默认 2 首）：按批过滤，超出的记进 shown 等下一批。
 *
 * 放在这个文件里而不是 HeartRadio 里，是为了让它们能被 `entry/src/test` 与
 * `tests/*.cjs` 直接测，不必拖进网络与文件系统。
 */

/** 种子占比的允许区间（%）：低于 20 种子几乎无效，高于 90 等于没护栏 */
export const SEED_SHARE_MIN: number = 20;
export const SEED_SHARE_MAX: number = 90;

/**
 * 种子占比反算：种子 N 首、上限 pct% 时，池子目标应该多大（向上取整）
 *
 * 40% 意味着「每 10 首里最多 4 首来自种子方向」，剩下 6 首要按画像补回来。
 */
export function seedShareTarget(seedCount: number, pct: number): number {
  if (seedCount <= 0) {
    return 0;
  }
  const safe: number = pct < SEED_SHARE_MIN ? SEED_SHARE_MIN
    : (pct > SEED_SHARE_MAX ? SEED_SHARE_MAX : pct);
  return Math.ceil(seedCount * 100 / safe);
}

/**
 * 同艺人每批允许的下一首是否还能放行
 *
 * @param used 本批已放进来的这位艺人的数量
 * @param cap 上限（≥1）
 */
export function artistCapAllows(used: number, cap: number): boolean {
  const safeCap: number = cap < 1 ? 1 : cap;
  return used < safeCap;
}
