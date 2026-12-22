/**
 * 标签词表与匹配表
 *
 * 两个用途：
 *   1. **枚举**所有支持的标签（打标、筛选 UI、统计都靠它，避免各处各写一份）
 *   2. **快速匹配**：把标签规范成「裸词」后建 Map，用一次查表代替字符串拼接/包含判断
 *
 * 为什么需要表：
 *   标签在存储里是 `风格:古风` 这种带维度前缀的形式，匹配时又要按裸词比较。
 *   如果每次都 split + 拼串，3000 首 × 5 个标签就是一万多次字符串操作；
 *   建一张 Map 之后，判断「这个标签在不在画像里」只是一次哈希查找。
 */

/** 维度前缀 */
export const DIMENSION_PREFIXES: string[] = ['风格', '情绪', '场景', '语种', '方言',
  '主题', '年代', '速度', '演唱', '音色', '乐器', '强度', 'BGM', '地区', '版本', '时长'];

/** 把一个标签拆成 [维度, 裸词]；没有前缀时维度为空串 */
export function splitTag(tag: string): string[] {
  const cut: number = tag.indexOf(':');
  if (cut <= 0) {
    return ['', tag];
  }
  return [tag.substring(0, cut), tag.substring(cut + 1)];
}

/** 裸词（去掉维度前缀） */
export function bareTag(tag: string): string {
  return splitTag(tag)[1];
}

/** 维度名（没有前缀返回空串） */
export function dimensionOf(tag: string): string {
  const dim: string = splitTag(tag)[0];
  // 只认已知维度，避免把 `某某:xxx` 这种脏数据当成维度
  return DIMENSION_PREFIXES.indexOf(dim) >= 0 ? dim : '';
}

/**
 * 标签匹配表
 *
 * `weights` 是「画像标签 → 权重（0~1）」，`maxWeight` 用来归一化：
 * 候选歌的 boost = 命中权重之和 / 画像最大权重，再封顶 1。
 */
export class TagMatcher {
  private weights: Map<string, number> = new Map<string, number>();
  private maxWeight: number = 0;
  private size: number = 0;

  /** 用「标签 → 计数」建表（计数会自动归一化成 0~1 的权重） */
  static fromCounts(counts: Map<string, number>): TagMatcher {
    const matcher: TagMatcher = new TagMatcher();
    let max: number = 0;
    counts.forEach((n: number) => {
      if (n > max) {
        max = n;
      }
    });
    counts.forEach((n: number, tag: string) => {
      const word: string = bareTag(tag);
      if (word.length === 0) {
        return;
      }
      const w: number = max > 0 ? n / max : 0;
      matcher.weights.set(word, w);
      if (w > matcher.maxWeight) {
        matcher.maxWeight = w;
      }
      matcher.size += 1;
    });
    return matcher;
  }

  isEmpty(): boolean {
    return this.size === 0;
  }

  count(): number {
    return this.size;
  }

  /** 画像里权重最高的几个标签（日志用） */
  top(limit: number): string[] {
    const list: string[] = [];
    this.weights.forEach((w: number, tag: string) => {
      list.push(`${tag}(${w.toFixed(2)})`);
    });
    list.sort((a: string, b: string) => {
      const wa: number = Number(a.substring(a.indexOf('(') + 1, a.length - 1));
      const wb: number = Number(b.substring(b.indexOf('(') + 1, b.length - 1));
      return wb - wa;
    });
    return list.slice(0, limit);
  }

  /**
   * 一首歌的标签 → 加权（0~1）
   *
   * 纯查表：每个标签一次 Map.get，不再做子串匹配。
   * 命中权重之和 / 画像最大权重，封顶 1 —— 命中一个高权重标签就接近满分，
   * 避免「标签多的歌占便宜」。
   */
  boostOf(tags: string[]): number {
    if (this.size === 0 || this.maxWeight <= 0 || tags.length === 0) {
      return 0;
    }
    let sum: number = 0;
    for (const tag of tags) {
      const w: number | undefined = this.weights.get(bareTag(tag));
      if (w !== undefined) {
        sum += w;
      }
    }
    if (sum <= 0) {
      return 0;
    }
    const ratio: number = sum / this.maxWeight;
    return ratio > 1 ? 1 : ratio;
  }
}
