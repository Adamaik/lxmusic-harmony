/**
 * 云端模型请求统计
 *
 * 只统计「云端模型」这一类请求（OpenAI 兼容的 /chat/completions），
 * 给「云端模型配置」页一个可核对的账本：调了多少次、成了多少、失败的错是什么、
 * 每次大概多慢、今天用了多少。
 *
 * 不放 API Key；次数 / 耗时 / 状态码 / 脱敏错误用于统计；
 * 另外单独保留最近若干条「请求记录」（提示词 + 模型回答，截断、仅本机），
 * 供「云端请求记录」页排查一次请求到底发了什么、回了什么。
 *
 * 落盘：filesDir/cloud_request_stats.json，走 HeartFile 的原子写；写失败不影响请求本身。
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { readTextOrEmpty, writeTextAtomic } from '../heart/HeartFile';

const DOMAIN: number = 0x0001;
const TAG: string = 'CloudRequestStats';
const FILE_NAME: string = 'cloud_request_stats.json';
const VERSION: number = 2;
/** 功能名最多留多少个（防止调用方传随机串把文件撑大） */
const MAX_FEATURES: number = 12;
const MAX_ERROR_LEN: number = 160;
/** 请求记录最多留多少条（只留最近，防止文件无限增长） */
const MAX_RECORDS: number = 20;
/** 单条提示词 / 回答最多留多少字 */
const MAX_CONTENT_LEN: number = 4000;

export type CloudOutcome = 'ok' | 'fail' | 'empty' | 'skip';

export interface CloudFeatureStat {
  name: string;
  total: number;
  ok: number;
  fail: number;
  empty: number;
  skip: number;
  ms: number;
}

/** 一条具体的云端请求记录（给内容页看：发了什么、回了什么） */
export interface CloudRequestRecord {
  /** 稳定 id（时间 + 累计序号；界面 ForEach 用） */
  id: string;
  at: number;
  feature: string;
  outcome: CloudOutcome;
  elapsedMs: number;
  status: number;
  /** 说明 / 脱敏错误（成功时为空；empty 时为「200 但回答为空」） */
  error: string;
  /** 提示词（截断；skip 时也可能记下来源提示词） */
  prompt: string;
  /** 模型回答（截断；失败时为空串） */
  response: string;
  /** 本次使用的模型名（没有填时按默认 deepseek-chat 记） */
  model: string;
}

interface CloudStatsData {
  version: number;
  /** 本地日期 YYYY-MM-DD：跨天时今天的计数归零 */
  day: string;
  todayTotal: number;
  todayOk: number;
  todayFail: number;
  todayMs: number;
  total: number;
  ok: number;
  fail: number;
  empty: number;
  skip: number;
  totalMs: number;
  lastAt: number;
  lastOkAt: number;
  lastFailAt: number;
  lastMs: number;
  lastFeature: string;
  lastStatus: number;
  lastError: string;
  features: CloudFeatureStat[];
  /** 最近请求记录（新的在前） */
  records: CloudRequestRecord[];
}

/** 给界面/诊断用的只读快照 */
export class CloudStatsSnapshot {
  day: string = '';
  todayTotal: number = 0;
  todayOk: number = 0;
  todayFail: number = 0;
  todayMs: number = 0;
  total: number = 0;
  ok: number = 0;
  fail: number = 0;
  empty: number = 0;
  skip: number = 0;
  totalMs: number = 0;
  lastAt: number = 0;
  lastOkAt: number = 0;
  lastFailAt: number = 0;
  lastMs: number = 0;
  lastFeature: string = '';
  lastStatus: number = 0;
  lastError: string = '';
  features: CloudFeatureStat[] = [];
  records: CloudRequestRecord[] = [];

  /** 平均耗时（skip 不计入 total，所以分母就是 total；没有请求时为 0） */
  get avgMs(): number {
    return this.total > 0 ? Math.round(this.totalMs / this.total) : 0;
  }
}

function dayKey(now: number): string {
  const date: Date = new Date(now);
  const month: string = date.getMonth() + 1 < 10 ? '0' + String(date.getMonth() + 1) : String(date.getMonth() + 1);
  const day: string = date.getDate() < 10 ? '0' + String(date.getDate()) : String(date.getDate());
  return `${date.getFullYear()}-${month}-${day}`;
}

function emptyData(): CloudStatsData {
  return {
    version: VERSION,
    day: '',
    todayTotal: 0,
    todayOk: 0,
    todayFail: 0,
    todayMs: 0,
    total: 0,
    ok: 0,
    fail: 0,
    empty: 0,
    skip: 0,
    totalMs: 0,
    lastAt: 0,
    lastOkAt: 0,
    lastFailAt: 0,
    lastMs: 0,
    lastFeature: '',
    lastStatus: 0,
    lastError: '',
    features: [],
    records: [],
  };
}

/** 错误文案脱敏并截断（不写 key / 请求体） */
function safeError(message: string): string {
  const text: string = message.trim();
  if (text.length === 0) {
    return '';
  }
  return text.length > MAX_ERROR_LEN ? text.substring(0, MAX_ERROR_LEN) : text;
}

/** 提示词 / 回答截断（保留头尾不如保留开头，排查时前面最重要） */
function safeContent(text: string, limit: number = MAX_CONTENT_LEN): string {
  if (text === undefined || text === null || text.length === 0) {
    return '';
  }
  if (text.length <= limit) {
    return text;
  }
  const marker: string = '…（已截断）';
  const keep: number = limit > marker.length ? limit - marker.length : 0;
  return text.substring(0, keep) + marker;
}

export class CloudRequestStats {
  private static instance: CloudRequestStats | null = null;

  static getInstance(): CloudRequestStats {
    if (CloudRequestStats.instance === null) {
      CloudRequestStats.instance = new CloudRequestStats();
    }
    return CloudRequestStats.instance;
  }

  private file: string = '';
  private data: CloudStatsData = emptyData();

  /** EntryAbility.onCreate 里调一次（要 filesDir） */
  init(context: common.Context): void {
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
  }

  private load(): void {
    const text: string = readTextOrEmpty(this.file);
    if (text.length === 0) {
      return;
    }
    try {
      const parsed: CloudStatsData = JSON.parse(text) as CloudStatsData;
      if (parsed === null || (parsed.version !== 1 && parsed.version !== VERSION)) {
        return;
      }
      parsed.features = parsed.features === undefined || parsed.features === null ? [] : parsed.features;
      parsed.records = parsed.records === undefined || parsed.records === null ? [] : parsed.records;
      this.data = parsed;
      this.rollover(Date.now());
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '云端统计读取失败，按空统计处理');
    }
  }

  private rollover(now: number): void {
    const today: string = dayKey(now);
    if (this.data.day === today) {
      return;
    }
    this.data.day = today;
    this.data.todayTotal = 0;
    this.data.todayOk = 0;
    this.data.todayFail = 0;
    this.data.todayMs = 0;
  }

  private featureOf(name: string): CloudFeatureStat {
    for (const item of this.data.features) {
      if (item.name === name) {
        return item;
      }
    }
    const created: CloudFeatureStat = { name: name, total: 0, ok: 0, fail: 0, empty: 0, skip: 0, ms: 0 };
    if (this.data.features.length < MAX_FEATURES) {
      this.data.features.push(created);
    }
    return created;
  }

  /**
   * 记一次请求
   *
   * @param feature 调用方给的功能名（keywords-build / keywords-refresh / tagging / playlist-analysis）
   * @param outcome ok=200 且有内容；empty=200 但内容为空；fail=非 200/异常；skip=没配置没发请求
   * @param elapsedMs 耗时（skip 传 0）
   * @param status HTTP 状态码（没发请求传 0）
   * @param message 错误/说明（会脱敏截断，不传 key）
   * @param now 注入时间（单测用）
   * @param prompt 本次提示词（会截断后写入请求记录，不写 API Key）
   * @param response 模型回答（会截断后写入请求记录）
   * @param model 本次模型名
   */
  record(feature: string, outcome: CloudOutcome, elapsedMs: number, status: number,
    message: string = '', now: number = Date.now(), prompt: string = '',
    response: string = '', model: string = ''): void {
    if (this.file.length === 0) {
      return;
    }
    this.rollover(now);
    const name: string = feature.trim().length > 0 ? feature.trim() : 'other';
    const stat: CloudFeatureStat = this.featureOf(name);
    const ms: number = elapsedMs > 0 ? elapsedMs : 0;
    stat.total += 1;
    if (outcome === 'ok') {
      stat.ok += 1;
    } else if (outcome === 'empty') {
      stat.empty += 1;
    } else if (outcome === 'fail') {
      stat.fail += 1;
    } else {
      stat.skip += 1;
    }
    if (outcome !== 'skip') {
      stat.ms += ms;
      this.data.total += 1;
      this.data.totalMs += ms;
      if (outcome === 'ok') {
        this.data.ok += 1;
      } else if (outcome === 'empty') {
        this.data.empty += 1;
      } else {
        this.data.fail += 1;
      }
      this.data.todayTotal += 1;
      this.data.todayMs += ms;
      if (outcome === 'ok') {
        this.data.todayOk += 1;
      } else if (outcome === 'fail') {
        this.data.todayFail += 1;
      }
      this.data.lastAt = now;
      this.data.lastMs = ms;
      this.data.lastFeature = name;
      this.data.lastStatus = status;
      if (outcome === 'ok' || outcome === 'empty') {
        this.data.lastOkAt = now;
        this.data.lastError = '';
      } else {
        this.data.lastFailAt = now;
        this.data.lastError = safeError(message);
      }
    } else {
      this.data.skip += 1;
      this.data.lastAt = now;
      this.data.lastFeature = name;
      this.data.lastStatus = 0;
      this.data.lastError = safeError(message);
    }
    const rec: CloudRequestRecord = {
      id: `${now}_${this.data.total + this.data.skip}`,
      at: now,
      feature: name,
      outcome: outcome,
      elapsedMs: ms,
      status: status,
      error: safeError(message),
      prompt: safeContent(prompt),
      response: safeContent(response),
      model: model.trim().length > 0 ? model.trim() : '',
    };
    this.data.records.unshift(rec);
    if (this.data.records.length > MAX_RECORDS) {
      this.data.records = this.data.records.slice(0, MAX_RECORDS);
    }
    this.save();
  }

  snapshot(): CloudStatsSnapshot {
    const out: CloudStatsSnapshot = new CloudStatsSnapshot();
    out.day = this.data.day;
    out.todayTotal = this.data.todayTotal;
    out.todayOk = this.data.todayOk;
    out.todayFail = this.data.todayFail;
    out.todayMs = this.data.todayMs;
    out.total = this.data.total;
    out.ok = this.data.ok;
    out.fail = this.data.fail;
    out.empty = this.data.empty;
    out.skip = this.data.skip;
    out.totalMs = this.data.totalMs;
    out.lastAt = this.data.lastAt;
    out.lastOkAt = this.data.lastOkAt;
    out.lastFailAt = this.data.lastFailAt;
    out.lastMs = this.data.lastMs;
    out.lastFeature = this.data.lastFeature;
    out.lastStatus = this.data.lastStatus;
    out.lastError = this.data.lastError;
    out.records = [];
    for (const rec of this.data.records) {
      out.records.push({
        id: rec.id,
        at: rec.at,
        feature: rec.feature,
        outcome: rec.outcome,
        elapsedMs: rec.elapsedMs,
        status: rec.status,
        error: rec.error,
        prompt: rec.prompt,
        response: rec.response,
        model: rec.model,
      });
    }
    out.features = [];
    for (const item of this.data.features) {
      out.features.push({
        name: item.name, total: item.total, ok: item.ok, fail: item.fail,
        empty: item.empty, skip: item.skip, ms: item.ms,
      });
    }
    return out;
  }

  /** 一行摘要（诊断/日志用） */
  summary(): string {
    const s: CloudStatsSnapshot = this.snapshot();
    return `cloud total=${s.total} ok=${s.ok} fail=${s.fail} empty=${s.empty} skip=${s.skip}`
      + ` avg=${s.avgMs}ms today=${s.todayTotal} last=${s.lastFeature}/${s.lastStatus}`;
  }

  clear(): void {
    if (this.file.length === 0) {
      return;
    }
    this.data = emptyData();
    this.data.day = dayKey(Date.now());
    this.save();
    hilog.info(DOMAIN, TAG, '云端请求统计已清空');
  }

  private save(): void {
    if (!writeTextAtomic(this.file, JSON.stringify(this.data))) {
      hilog.warn(DOMAIN, TAG, '云端统计写入失败（不影响请求）');
    }
  }
}
