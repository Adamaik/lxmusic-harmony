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

/** 口味拉平参数：同艺人最多 N 首 / 单一风格最多占比 */
export class BalanceOptions {
  /** 同艺人池内上限（默认按池大小算，见 balanceIndices） */
  maxPerArtist: number = 0;
  /** 单一风格上限占比（0~1），默认 40% */
  maxStyleShare: number = 0.4;
}

/** 口味拉平结果：keep[i] 为 false 的条目要丢掉 */
export class BalanceResult {
  keep: boolean[] = [];
  droppedArtist: number = 0;
  droppedStyle: number = 0;
}

/**
 * 口味拉平：同艺人限量 + 单一风格占比封顶
 *
 * 以歌找歌很容易把「一个歌手 / 一种风格」捞满（实测 40 个种子能把同一类古风
 * 堆到半池）。这里按池子大小推一个同艺人上限（3%，至少 2 首），再给单一风格
 * 40% 的硬顶，超出的按原顺序丢掉 —— 保持可复现，不做随机。
 *
 * @param names 歌名（只用于日志/未来扩展，当前不参与判定）
 * @param singers 歌手
 * @param styles 每首的主风格（没有风格传空串，不参与风格上限）
 */
export function balanceIndices(names: string[], singers: string[], styles: string[],
  opts: BalanceOptions): BalanceResult {
  const result: BalanceResult = new BalanceResult();
  const total: number = singers.length;
  const artistCap: number = opts.maxPerArtist > 0
    ? opts.maxPerArtist : Math.max(2, Math.ceil(total * 0.03));
  const styleCap: number = Math.max(1, Math.ceil(total * (opts.maxStyleShare > 0 ? opts.maxStyleShare : 0.4)));
  const artistUsed: Map<string, number> = new Map<string, number>();
  const styleUsed: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < total; i++) {
    const singer: string = singers[i].trim();
    const style: string = styles[i].trim();
    if (singer.length > 0) {
      const used: number = artistUsed.get(singer) ?? 0;
      if (used >= artistCap) {
        result.keep.push(false);
        result.droppedArtist += 1;
        continue;
      }
    }
    if (style.length > 0) {
      const used: number = styleUsed.get(style) ?? 0;
      if (used >= styleCap) {
        result.keep.push(false);
        result.droppedStyle += 1;
        continue;
      }
      styleUsed.set(style, used + 1);
    }
    if (singer.length > 0) {
      artistUsed.set(singer, (artistUsed.get(singer) ?? 0) + 1);
    }
    result.keep.push(true);
  }
  return result;
}
