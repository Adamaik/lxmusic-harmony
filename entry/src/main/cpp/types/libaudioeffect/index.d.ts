export interface ProcessAudioResult {
  ok: boolean;
  code: number;
  message: string;
  outBytes: number;
  /** 自检指标：输出/输入的「低频/高频能量比」之商。≈1.0 表示 EQ 未改变频谱；
   *  >1 相对增强低频；<1 相对增强高频。对滤波延迟不敏感。 */
  delta: number;
  /** 容器报的时长（微秒） */
  durationUs: number;
  /** 解码器实际输出的采样率 / 声道数 */
  sampleRate: number;
  channels: number;
  /** 实际输出的帧数（每声道样本数）；÷ sampleRate 就是真实时长（秒） */
  outFrames: number;
  /**
   * 前级衰减（dB，≤0）。为避免音效把母带推爆，进音效链之前先减掉的量。
   * 数值由「EQ 最大正增益 + 每个空间音效节点预留 3 dB + 1 dB 安全余量」算出。
   */
  preampDb: number;
  /** 上面那个预算的原始值（dB，≥0）：后级最大可能增益 */
  gainBudgetDb: number;
  /** 实际串上的空间音效节点数（互斥之后，0~1） */
  fxNodeCount: number;
  /** 写出的样本总数（交错，两个声道都计入） */
  totalSamples: number;
  /** 限幅介入前的 |x| > 0.9 样本数 —— 这些样本被软限幅动过 */
  overKneeSamples: number;
  /** 限幅介入前的 |x| > 1.0 样本数 —— 不做处理就会削顶的那部分 */
  overFullSamples: number;
  /** 限幅前的峰值（线性，1.0 = 满刻度；>1 表示链路确实推爆了） */
  peakBefore: number;
  /** 整帧对齐时挪到下一块的样本数；非 0 说明数据源在给非整帧长度（以前会直接写成左右错位） */
  misalignSamples: number;
  /** 高频增量（dB，已按前级归一化）：明显为正表示音效链在生成高频成分（混叠/内部削波/错位） */
  hfGainDb: number;
  /** 解码输出位深：容器/描述声明的值 */
  bitsDeclared: number;
  /** 实际用来解释 PCM 的位深（OH_BitsPerSample 取值） */
  bitsUsed: number;
  /** 是否由位深自检改判过（声明值与实际数据不符 —— 不改判就是整首白噪声） */
  bitsAutoCorrected: boolean;
  /** 解码器中途改了声道数/采样率（本管线处理不了，已按失败回退原声） */
  streamLayoutChanged: boolean;
  /**
   * 输出 WAV 的位深（16 或 24）。跟随音源：16bit 源照旧 16bit，
   * 24/32bit 与 F32 源输出 24bit —— 开音效不再等于降一档音质。
   */
  outBits: number;
}

/**
 * 空间音效参数（可选，长度 10）。顺序见 AudioEffectSettings.toNativeArray()：
 *   [0] 声场 0..4  [1] 环境音 0..4  [2] 空间渲染模式 0..3
 *   [3..5] 位置 x/y/z（米，[-5,5]）
 *   [6] 环绕周期（秒，[2,40]）  [7] 环绕方向 0/1
 *   [8] 扩散半径（米，[1,5]）   [9] 扩散角度（度，[1,359]）
 *   [10] 自动防破音余量 1/0（缺省 = 1）
 * 不传或全 0 时管线与「只做 EQ」完全一致。
 */
export type FxParams = number[];

/** 把本地音频过 10 段 EQ（可叠加空间音效）后另存为 WAV。taskId 用于取消。 */
export function processAudio(
  inputPath: string,
  outputPath: string,
  gains: number[],
  taskId: number,
  fx?: FxParams
): Promise<ProcessAudioResult>;

/** 直接处理网络音频地址（http/https，渐进式格式），省掉整份下载。taskId 用于取消。 */
export function processAudioUrl(
  url: string,
  outputPath: string,
  gains: number[],
  taskId: number,
  fx?: FxParams
): Promise<ProcessAudioResult>;

/**
 * 处理调用方**已打开的 fd**（文件选择器导入的 `file://` URI 走这条）。
 *
 * fd 的所有权仍归调用方：本函数不关闭它，但调用方必须保持它在 Promise 结算前有效
 * （系统解封装器一直在用它读数据）。
 */
export function processAudioFd(
  fd: number,
  outputPath: string,
  gains: number[],
  taskId: number,
  fx?: FxParams
): Promise<ProcessAudioResult>;

/** 取消指定任务（切歌时调用）。 */
export function cancel(taskId: number): void;

/** Native 模块版本，用于自检加载是否成功。 */
export function version(): string;

/**
 * 声学 POC：对本地文件或 URL 解码 0 / 45% / 尾部 3 段各 snippetMs，
 * 只算 BPM / 能量 / 频谱质心 / 过零率，返回完整 JSON 指标（含 seek/耗时/RSS/并发）。
 * `durationHintMs` 只在容器拿不到时长时兜底。
 */
export function extractSnippets(
  input: string,
  isUrl: boolean,
  snippetMs: number,
  durationHintMs: number,
  taskId: number
): Promise<string>;
