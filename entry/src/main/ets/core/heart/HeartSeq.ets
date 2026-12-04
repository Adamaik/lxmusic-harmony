/**
 * 心动模式 · 会话序列嵌入（P2 / item2vec）
 *
 * 为什么需要：P0/P1 用的是「元数据哈希 + 余弦」——它只能看到「歌名/艺人/专辑/流派
 * 长得像」，看不到「这两首歌总被连着听」。后者才是推荐里最值钱的信号。
 *
 * 做法：把 ListenLog 的播放记录按「同一会话」切成句子（相邻两首间隔 < 30 分钟算同一句），
 * 用 skip-gram 把每首歌学成一个 24 维向量 —— 共现得越多，向量越近。这就是 item2vec
 * （Mikolov 2013 的 word2vec 直接套到 item 序列上），**单用户也能训**。
 *
 * 约束：
 *   - 纯算法文件，不 import 任何 @kit.*（与 HeartTypes 的约定一致）；
 *   - 数据量小（几百~几千条记录），维度 24、3 个 epoch 就够，全量训练 ~几十毫秒；
 *   - 随机数用固定种子的 mulberry32，保证同样数据训出同样结果（可复现、可单测）。
 */

/** 嵌入维度：24 是「够表达邻近关系、又不至于在几百条记录上过拟合」的折中 */
export const SEQ_DIM: number = 24;
/** 上下文窗口：前后各 2 首 */
export const SEQ_WINDOW: number = 2;
/** 负采样个数 */
export const SEQ_NEGATIVES: number = 3;
/** 训练轮数 */
export const SEQ_EPOCHS: number = 3;
/** 学习率（小数据，宁小勿大） */
export const SEQ_LR: number = 0.05;
/** 会话切分阈值：相邻两首间隔超过它就算新会话 */
export const SEQ_GAP_MS: number = 30 * 60 * 1000;

/** 可复现的伪随机数（mulberry32） */
function makeRng(seed: number): () => number {
  let state: number = seed >>> 0;
  return (): number => {
    state = (state + 0x6D2B79F5) >>> 0;
    let t: number = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function sigmoid(x: number): number {
  if (x > 30) {
    return 1;
  }
  if (x < -30) {
    return 0;
  }
  return 1 / (1 + Math.exp(-x));
}

export class HeartSeqModel {
  private dim: number = SEQ_DIM;
  private vecs: Map<string, Float32Array> = new Map<string, Float32Array>();
  private keys: string[] = [];
  private trained: boolean = false;
  private seed: number;

  constructor(seed: number = 20261203) {
    this.seed = seed;
  }

  get isTrained(): boolean {
    return this.trained;
  }

  get size(): number {
    return this.keys.length;
  }

  /**
   * 训练：`sequences` 里每个数组是一个会话的 key 序列
   *
   * 同一条 key 在句子里的每次出现都会拿它的上下文更新，效果等价于「共现计数」，
   * 但能把「A 常和 B、C 一起出现」压成一个稠密向量。
   */
  train(sequences: string[][]): void {
    this.vecs = new Map<string, Float32Array>();
    this.keys = [];
    const indexOf: Map<string, number> = new Map<string, number>();
    for (const seq of sequences) {
      for (const key of seq) {
        if (key.length === 0) {
          continue;
        }
        if (!indexOf.has(key)) {
          indexOf.set(key, this.keys.length);
          this.keys.push(key);
        }
      }
    }
    // 少于 3 首歌训不出东西（窗口都放不下），直接放弃，调用方按「没有信号」处理
    if (this.keys.length < 3) {
      this.trained = false;
      return;
    }
    const rng: () => number = makeRng(this.seed);
    const vectors: Float32Array[] = [];
    for (let i = 0; i < this.keys.length; i++) {
      const vec: Float32Array = new Float32Array(this.dim);
      for (let d = 0; d < this.dim; d++) {
        vec[d] = (rng() - 0.5) / this.dim;
      }
      vectors.push(vec);
    }

    const vocabSize: number = this.keys.length;
    for (let epoch = 0; epoch < SEQ_EPOCHS; epoch++) {
      for (const seq of sequences) {
        const ids: number[] = [];
        for (const key of seq) {
          const id: number | undefined = indexOf.get(key);
          if (id !== undefined) {
            ids.push(id);
          }
        }
        for (let i = 0; i < ids.length; i++) {
          const center: number = ids[i];
          const from: number = Math.max(0, i - SEQ_WINDOW);
          const to: number = Math.min(ids.length - 1, i + SEQ_WINDOW);
          for (let j = from; j <= to; j++) {
            if (j === i) {
              continue;
            }
            const context: number = ids[j];
            // 正样本
            this.update(vectors, center, context, 1);
            // 负样本
            for (let k = 0; k < SEQ_NEGATIVES; k++) {
              const negative: number = Math.floor(rng() * vocabSize);
              if (negative === context) {
                continue;
              }
              this.update(vectors, center, negative, 0);
            }
          }
        }
      }
    }

    for (let i = 0; i < this.keys.length; i++) {
      this.vecs.set(this.keys[i], vectors[i]);
    }
    this.trained = true;
  }

  /** 一对中心词/上下文词的 SGD 更新（label=1 为正样本，0 为负样本） */
  private update(vectors: Float32Array[], center: number, context: number, label: number): void {
    const v: Float32Array = vectors[center];
    const u: Float32Array = vectors[context];
    let dot: number = 0;
    for (let d = 0; d < this.dim; d++) {
      dot += v[d] * u[d];
    }
    const grad: number = (label - sigmoid(dot)) * SEQ_LR;
    for (let d = 0; d < this.dim; d++) {
      const vd: number = v[d];
      const ud: number = u[d];
      v[d] = vd + grad * ud;
      u[d] = ud + grad * vd;
    }
  }

  /** 取某首歌的嵌入；没训到就回 null */
  vectorOf(key: string): Float32Array | null {
    const vec: Float32Array | undefined = this.vecs.get(key);
    return vec === undefined ? null : vec;
  }

  /**
   * 会话中心向量：把最近听过的若干首的嵌入平均
   *
   * 用它和候选的嵌入算余弦 = 「这首像不像我最近在听的」。
   */
  centroidOf(keys: string[]): Float32Array | null {
    const sum: Float32Array = new Float32Array(this.dim);
    let count: number = 0;
    for (const key of keys) {
      const vec: Float32Array | null = this.vectorOf(key);
      if (vec === null) {
        continue;
      }
      for (let d = 0; d < this.dim; d++) {
        sum[d] += vec[d];
      }
      count += 1;
    }
    if (count === 0) {
      return null;
    }
    let norm: number = 0;
    for (let d = 0; d < this.dim; d++) {
      sum[d] /= count;
      norm += sum[d] * sum[d];
    }
    if (norm <= 1e-12) {
      return null;
    }
    const inv: number = 1 / Math.sqrt(norm);
    for (let d = 0; d < this.dim; d++) {
      sum[d] *= inv;
    }
    return sum;
  }

  /** 两个 key 的余弦（任一没训到就回 0） */
  similarity(a: string, b: string): number {
    const va: Float32Array | null = this.vectorOf(a);
    const vb: Float32Array | null = this.vectorOf(b);
    if (va === null || vb === null) {
      return 0;
    }
    let dot: number = 0;
    let na: number = 0;
    let nb: number = 0;
    for (let d = 0; d < this.dim; d++) {
      dot += va[d] * vb[d];
      na += va[d] * va[d];
      nb += vb[d] * vb[d];
    }
    const denom: number = Math.sqrt(na) * Math.sqrt(nb);
    return denom <= 1e-12 ? 0 : dot / denom;
  }
}
