/**
 * 云端关键词：调 OpenAI 兼容的 `/chat/completions` 拿一批搜索词
 *
 * 为什么做成「用户自己填 key」：
 *   - 小艺没有对第三方 App 开放的对话 API（官方只有拉起智能体 UI 的组件，拿不回文本）；
 *   - 盘古 / DeepSeek / 硅基流动都提供 OpenAI 兼容接口，一套代码能接；
 *   - key 存在本机设置里，不上传、不硬编码，用户随时可以清空。
 *
 * 失败一律返回空串 —— 调用方会回退到本地词表，推荐链路不受影响。
 */

import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { CloudRequestStats } from './CloudRequestStats';
import { RecommendSettings } from '../settings/RecommendSettings';

const DOMAIN: number = 0x0001;
const TAG: string = 'CloudKeywords';
const TIMEOUT_MS: number = 20000;

export class CloudKeywordConfig {
  baseUrl: string = '';
  apiKey: string = '';
  model: string = 'deepseek-chat';
}

/** 拼 OpenAI 兼容请求体（非流式，一次要完整结果） */
function buildBody(model: string, prompt: string, disableThinking: boolean = true,
  systemPrompt: string = ''): string {
  const userMessage: string = '{"role":"user","content":' + JSON.stringify(prompt) + '}';
  const messages: string = systemPrompt.length > 0
    ? '[{"role":"system","content":' + JSON.stringify(systemPrompt) + '},' + userMessage + ']'
    : '[' + userMessage + ']';
  const think: string = disableThinking ? ',"thinking":{"type":"disabled"}' : '';
  return '{"model":' + JSON.stringify(model) + ',"messages":' + messages
    + ',"temperature":0.7,"stream":false' + think + '}';
}

/** 从 OpenAI 兼容响应里取 choices[0].message.content */
function readContent(text: string): string {
  try {
    const root: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    const choices: Object[] = root['choices'] as Object[];
    if (choices === undefined || choices === null || choices.length === 0) {
      return '';
    }
    const first: Record<string, Object> = choices[0] as Record<string, Object>;
    const message: Record<string, Object> = first['message'] as Record<string, Object>;
    if (message === undefined || message === null) {
      return '';
    }
    const content: string = message['content'] as string;
    return content === undefined || content === null ? '' : content;
  } catch (e) {
    return '';
  }
}

/**
 * 调一次云端模型
 *
 * @param config base_url / api_key / model（base_url 形如 https://api.deepseek.com/v1）
 * @param prompt 提示词（与端侧共用 buildKeywordPrompt 拼出来的那段）
 * @returns 模型原文；失败返回空串
 */
export async function cloudChat(config: CloudKeywordConfig, prompt: string,
  feature: string = 'other', reason: string = '', systemPrompt: string = ''): Promise<string> {
  if (reason.length > 0) {
    hilog.info(DOMAIN, TAG, '云端请求：%{public}s（%{public}s）', feature, reason);
  }
  const stats: CloudRequestStats = CloudRequestStats.getInstance();
  const base: string = config.baseUrl.trim().replace(/\/+$/, '');
  const modelName: string = config.model.trim().length > 0 ? config.model.trim() : 'deepseek-chat';
  if (base.length === 0 || config.apiKey.trim().length === 0) {
    hilog.warn(DOMAIN, TAG, 'base_url 或 api_key 为空，跳过云端');
    stats.record(feature, 'skip', 0, 0, '未配置 base_url 或 api_key', Date.now(), prompt, '', modelName);
    return '';
  }
  const url: string = base + '/chat/completions';
  hilog.info(DOMAIN, TAG, '请求地址 %{public}s（key 长度 %{public}d）', url, config.apiKey.trim().length);
  const request: http.HttpRequest = http.createHttp();
  const startedAt: number = Date.now();
  try {
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer ' + config.apiKey.trim(),
      },
      extraData: buildBody(modelName,
        prompt, !RecommendSettings.getInstance().isAiThinking(), systemPrompt),
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: TIMEOUT_MS,
      readTimeout: TIMEOUT_MS,
    };
    let resp: http.HttpResponse = await request.request(url, options);
    if (resp.responseCode === 400) {
      const errBody: string = typeof resp.result === 'string' ? resp.result as string : '';
      if (errBody.indexOf('thinking') >= 0) {
        hilog.warn(DOMAIN, TAG, '服务端不认 thinking 参数，去掉后重试');
        const retryOptions: http.HttpRequestOptions = {
          method: http.RequestMethod.POST,
          header: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer ' + config.apiKey.trim(),
          },
          extraData: buildBody(modelName,
            prompt, false, systemPrompt),
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: TIMEOUT_MS,
          readTimeout: TIMEOUT_MS,
        };
        resp = await request.request(url, retryOptions);
      }
    }
    const elapsed: number = Date.now() - startedAt;
    const body: string = typeof resp.result === 'string' ? resp.result as string : '';
    hilog.info(DOMAIN, TAG, 'HTTP %{public}d，%{public}dms，%{public}d 字节',
      resp.responseCode, elapsed, body.length);
    if (resp.responseCode !== 200) {
      hilog.warn(DOMAIN, TAG, '云端返回非 200：%{public}s', body.substring(0, 200));
      stats.record(feature, 'fail', elapsed, resp.responseCode,
        `HTTP ${resp.responseCode} ${body.substring(0, 120)}`, Date.now(), prompt, body, modelName);
      return '';
    }
    const content: string = readContent(body);
    hilog.info(DOMAIN, TAG, '关键词返回：prompt %{public}d 字 → 回答 %{public}d 字',
      prompt.length, content.length);
    stats.record(feature, content.length > 0 ? 'ok' : 'empty', elapsed, resp.responseCode,
      content.length > 0 ? '' : '200 但回答为空', Date.now(), prompt,
      content.length > 0 ? content : body, modelName);
    return content;
  } catch (err) {
    const e: BusinessError = err as BusinessError;
    hilog.warn(DOMAIN, TAG, '请求失败：%{public}s', e.message);
    stats.record(feature, 'fail', Date.now() - startedAt, 0, e.message, Date.now(), prompt, '', modelName);
    return '';
  } finally {
    request.destroy();
  }
}
