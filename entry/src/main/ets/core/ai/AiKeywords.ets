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
 * 这里换一条路：把画像（常听艺人、流派、歌名样本）喂给**端侧问答模型**，让它输出
 * 8 个适合拿去搜歌的关键词（风格 / 场景 / 情绪 / 相似艺人），再拿这些词去召回。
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
/** 最多留几个词：多了会把召回预算摊薄 */
export const AI_MAX_KEYWORDS: number = 8;

/** 切词用的分隔符：模型经常混用顿号、逗号、空格、换行、斜杠 */
const SEPARATORS: string[] = ['、', '，', ',', ' ', '\n', '\r', '/', '；', ';', '|'];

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
   * 用画像生成搜索关键词
   *
   * @param prompt 由 buildKeywordPrompt() 拼好的提示词
   * @returns 关键词数组；模型不可用 / 超时 / 解析不出东西时返回空数组
   */
  async generate(prompt: string): Promise<string[]> {
    if (!(await this.ensureReady()) || this.busy) {
      return [];
    }
    this.busy = true;
    const startedAt: number = Date.now();
    try {
      const text: string = await this.ask(prompt, startedAt);
      const words: string[] = parseKeywords(text);
      hilog.info(DOMAIN, TAG, '生成 %{public}d 个词（%{public}dms）：%{public}s',
        words.length, Date.now() - startedAt, words.join('、'));
      return words;
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'generate failed: %{public}s', e.message);
      return [];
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

/**
 * 拼提示词：把画像压缩成一段「已知信息」，然后**只**要求输出关键词
 *
 * 几个刻意的写法：
 *   - 明确要「中文、2~6 字、顿号分隔、不要解释」：端侧小模型很容易开始写作文
 *   - 明确「不要抄歌名」：否则模型会把歌名原样吐回来，搜出来的还是老歌
 *   - 给 8 个词的上限：召回预算有限，词越多每个词分到的页数越少
 */
export function buildKeywordPrompt(artists: string[], genres: string[], titles: string[],
  desc: string = '', recentTags: string[] = [], longTags: string[] = [],
  recentWindow: number = 100): string {
  const artistText: string = artists.length > 0 ? artists.join('、') : '（暂无）';
  const genreText: string = genres.length > 0 ? genres.join('、') : '（暂无）';
  const titleText: string = titles.length > 0 ? titles.join('、') : '（暂无）';
  let prompt: string = '';
  prompt += '你是一个音乐推荐助手。下面是一个用户最近常听的音乐信息：\n';
  prompt += '常听艺人：' + artistText + '\n';
  prompt += '风格标签：' + genreText + '\n';
  if (longTags.length > 0) {
    prompt += '长期听歌标签（全部历史）：' + longTags.join('、') + '\n';
  }
  if (recentTags.length > 0) {
    prompt += `近期听歌标签（最近 ${recentWindow} 首统计）：` + recentTags.join('、') + '\n';
    if (longTags.length > 0) {
      prompt += '说明：以「长期听歌标签」为主；近期标签只反映最近几天的偏好，'
        + '如果两者差异明显，请保留 2~3 个长期标签，避免关键词全部集中在近期那一类。\n';
    }
    prompt += '最近的歌名（仅作补充，不要在关键词里出现歌名）：' + titleText + '\n';
  } else {
    prompt += '最近在听的歌：' + titleText + '\n';
  }
  // 用户自己写的「我喜欢什么」：比行为数据更直接，有就带上
  if (desc.length > 0) {
    prompt += '用户的自述（自定义画像描述）：' + desc + '\n';
  }
  prompt += '\n';
  prompt += '请根据这些信息，推断他可能喜欢的音乐类型、场景或情绪，';
  prompt += '输出 ' + String(AI_MAX_KEYWORDS) + ' 个适合用来搜歌的中文关键词。\n';
  prompt += '要求：每个词 2 到 6 个字；不要出现歌名；不要解释；';
  prompt += '用顿号分隔，只输出这一行词。';
  return prompt;
}

/**
 * 解析模型输出
 *
 * 端侧小模型经常在关键词前后加一句「关键词：」或者换行，这里只做两件事：
 * 按分隔符切开、过滤掉明显不是词的片段（太长 / 带冒号 / 空）。
 */
export function parseKeywords(text: string): string[] {
  if (text.length === 0) {
    return [];
  }
  // 先把整体按所有分隔符切开
  let parts: string[] = [text];
  for (const sep of SEPARATORS) {
    const next: string[] = [];
    for (const part of parts) {
      for (const piece of part.split(sep)) {
        next.push(piece);
      }
    }
    parts = next;
  }
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  for (const raw of parts) {
    // 去掉序号、引号、书名号、冒号前缀这类噪声
    let word: string = raw.trim();
    word = word.replace(/^[0-9]+[.、)）]/, '');
    word = word.replace(/^[•\-*]/, '');
    word = word.replace(/[「」『』\"'《》]/g, '');
    word = word.trim();
    if (word.length < 2 || word.length > 8) {
      continue;
    }
    // 「关键词：」「输出：」这种前缀整段丢掉
    if (word.indexOf('：') >= 0 || word.indexOf(':') >= 0) {
      continue;
    }
    if (seen.has(word)) {
      continue;
    }
    seen.add(word);
    out.push(word);
    if (out.length >= AI_MAX_KEYWORDS) {
      break;
    }
  }
  return out;
}
