/**
 * AI 推荐词：把「用户画像」翻成「搜索关键词」
 *
 * ---------------------------------------------------------------- 为什么需要它
 *
 * 心动模式的召回原来用的是 `profileKeywords()` —— 从听过的歌名里切中文双字词，
 * 再按出现次数排序。它有两个毛病：
 *   1. 切出来的是**歌名碎片**（「以后」「我们」），不是「风格/场景/情绪」这类能搜到
 *      新歌的词；
 *   2. 完全靠词频，画像里「周杰伦」出现 30 次，也只会被切出一个「周杰」。
 *
 * 这里换一条路：把画像（统计维度、常听艺人、重复播放等）喂给**端侧问答模型**，
 * 由 KeywordPrompt 约束它输出结构化「维度 + 检索短语」，再拿这些短语去召回。
 *
 * ---------------------------------------------------------------- 模型从哪来
 *
 * 用的是系统自带的端侧问答模型（Data Augmentation Kit 的 `localChatModel`）：
 *   - `localChatModel.init()` 拉起模型管理应用，返回模型是否就绪；
 *   - `localChatModel.chat(info, config, callback)` 问答，非流式一次返回。
 *
 * 它**不是**「调用小艺云端大模型」：小艺没有对第三方 App 开放的对话 API，
 * 应用内能用的是这个端侧模型（免费、离线、数据不出设备）。
 * 设备上没有模型 / 初始化失败时，这里一律返回空数组，调用方回退到本地词表，
 * 推荐链路不会因为 AI 不可用而断掉。
 */

import { localChatModel } from '@kit.DataAugmentationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'AiKeywords';
/** 端侧模型冷启动慢（要先拉起模型管理应用），给足 12 秒；超时就当失败并回退 */
const AI_TIMEOUT_MS: number = 12000;
/** 下游一次最多用几个搜索词：多了会把召回预算摊薄 */
export const AI_MAX_KEYWORDS: number = 8;

export class AiKeywordsService {
  private static instance: AiKeywordsService | null = null;

  static getInstance(): AiKeywordsService {
    if (AiKeywordsService.instance === null) {
      AiKeywordsService.instance = new AiKeywordsService();
    }
    return AiKeywordsService.instance;
  }

  /** 是否已经尝试过 init（不管成功失败都只试一次） */
  private inited: boolean = false;
  /** 模型是否可用 */
  private available: boolean = false;
  /** 同时间只跑一次问答：模型是单例资源，并发调用会互相拖慢 */
  private busy: boolean = false;

  /** 初始化端侧模型；失败不抛异常，只把 available 置 false */
  async ensureReady(): Promise<boolean> {
    if (this.inited) {
      return this.available;
    }
    this.inited = true;
    try {
      this.available = await localChatModel.init();
    } catch (err) {
      this.available = false;
      const e: BusinessError = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'init failed: %{public}s', e.message);
    }
    hilog.info(DOMAIN, TAG, 'on-device model available: %{public}s', String(this.available));
    return this.available;
  }

  /** 模型当前是否可用（没有就返回 false，调用方应回退到本地词表） */
  isAvailable(): boolean {
    return this.available;
  }

  /**
   * 用画像生成原始回答（JSON 文本）
   *
   * 提示词由 KeywordPrompt.buildKeywordPrompt 拼好；解析、受控词表与本地命中校验
   * 由 KeywordPrompt.parseKeywordResponse 做，这里不自行解析。
   *
   * @returns 模型原文；模型不可用 / 超时 / 失败时返回空串
   */
  async generateRaw(prompt: string): Promise<string> {
    if (!(await this.ensureReady()) || this.busy) {
      return '';
    }
    this.busy = true;
    const startedAt: number = Date.now();
    try {
      const text: string = await this.ask(prompt, startedAt);
      hilog.info(DOMAIN, TAG, '生成回答 %{public}d 字（%{public}dms）',
        text.length, Date.now() - startedAt);
      return text;
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'generateRaw failed: %{public}s', e.message);
      return '';
    } finally {
      this.busy = false;
    }
  }

  /** 真正提问：非流式，等 isFinished 再 resolve；超时直接 reject */
  private ask(prompt: string, startedAt: number): Promise<string> {
    return new Promise<string>((resolve: (value: string) => void,
      reject: (reason: Error) => void) => {
      const info: localChatModel.QuestionInfo = {
        // questionId 只是回包时原样带回，用时间戳足够区分
        questionId: startedAt,
        content: prompt,
      };
      const config: localChatModel.Config = {
        // 非流式：这里只要完整结果，不需要逐字返回
        isStream: false,
      };
      let settled: boolean = false;
      const timer: number = setTimeout(() => {
        if (!settled) {
          settled = true;
          reject(new Error('端侧模型超时'));
        }
      }, AI_TIMEOUT_MS);

      localChatModel.chat(info, config, (err: BusinessError, answer: localChatModel.Answer) => {
        if (settled) {
          return;
        }
        if (err) {
          settled = true;
          clearTimeout(timer);
          reject(new Error(err.message));
          return;
        }
        // isStream=false 时理论上一次就 finished；为稳妥仍然等 isFinished
        if (answer.isFinished) {
          settled = true;
          clearTimeout(timer);
          resolve(answer.content);
        }
      });
    });
  }
}

/** 共享单例（HeartRadio 用这个） */
export function aiKeywordsService(): AiKeywordsService {
  return AiKeywordsService.getInstance();
}
