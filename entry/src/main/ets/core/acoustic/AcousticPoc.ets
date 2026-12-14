/**
 * 声学特征 POC（只做测量，不进入推荐）
 *
 * 目标是先把 5 件事测清楚：
 *   1. seek 成功率（0 / 45% / 尾，3 段）；
 *   2. 单首 3×10s 解码 + 4 个标量的耗时；
 *   3. 并发上限与 RSS；
 *   4. 输入优先级：AudioCache 本地文件优先，未命中才走 URL；
 *   5. 覆盖状态持久化（covered / complete / 失败原因）。
 *
 * 原生侧用独立的 demuxer + codec 解码，不经过音效管线，也不引入 ONNX/YAMNet。
 */

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { extractSnippets } from 'libaudioeffect.so';
import { AudioCache } from '../music/AudioCache';
import { MediaCache, PocUrlSample, mediaKeyOf } from '../music/MediaCache';
import { PlaySession, SongItem } from '../player/PlaySession';
import { LocalStreamProxy } from '../player/LocalStreamProxy';
import { intervalMs } from '../history/ListenLog';
import { readTextOrEmpty, writeTextAtomic } from '../heart/HeartFile';

const DOMAIN: number = 0x0001;
const TAG: string = 'AcousticPoc';
const FILE_NAME: string = 'acoustic_poc.json';
const SNIPPET_MS: number = 10000;
/** 避开 EQ 管线的 taskId（那套从 1 开始自增） */
const TASK_BASE: number = 900000;
const MAX_RECORDS: number = 300;

export type AcousticPocMode = 'cache' | 'url' | 'proxy';

export interface AcousticPocSegment {
  ok: boolean;
  fallback: boolean;
  truncated: boolean;
  timeout: boolean;
  positionPercent: number;
  targetMs: number;
  firstPtsMs: number;
  preRollMs: number;
  decodedAudioMs: number;
  decodeWallMs: number;
  featureMs: number;
  bpm: number;
  energy: number;
  spectralCentroidHz: number;
  zcr: number;
  error: string;
}

interface NativeSnippetResult {
  ok: boolean;
  code: number;
  message: string;
  durationMs: number;
  sampleRate: number;
  channels: number;
  bits: number;
  setupMs: number;
  wallMs: number;
  rssBeforeKb: number;
  rssAfterKb: number;
  rssPeakKb: number;
  queuedMs: number;
  activeAtStart: number;
  peakActive: number;
  segments: AcousticPocSegment[];
}

export interface AcousticPocRecord {
  songKey: string;
  name: string;
  singer: string;
  mode: AcousticPocMode;
  updatedAt: number;
  ok: boolean;
  complete: boolean;
  covered: number[];
  failed: number[];
  usedNetwork: boolean;
  /** proxy 模式是上游真实请求数；url 模式由系统解封装器发请求，数不清，记 -1；cache 为 0 */
  extraRequests: number;
  proxyBytes: number;
  message: string;
  durationMs: number;
  sampleRate: number;
  channels: number;
  bits: number;
  setupMs: number;
  wallMs: number;
  rssBeforeKb: number;
  rssAfterKb: number;
  rssPeakKb: number;
  queuedMs: number;
  activeAtStart: number;
  peakActive: number;
  segments: AcousticPocSegment[];
}

interface PocFile {
  version: number;
  records: Record<string, AcousticPocRecord>;
}

export interface AcousticPocSummary {
  total: number;
  completeRate: number;
  segmentTotal: number;
  segmentOkRate: number;
  /** 成功且没有 fallback 的段占比：这才是“seek 成功率” */
  seekOkRate: number;
  fallbackSegments: number;
  localP50Ms: number;
  localP95Ms: number;
  urlP50Ms: number;
  urlP95Ms: number;
  proxyP50Ms: number;
  proxyP95Ms: number;
  localTotal: number;
  localComplete: number;
  localSegTotal: number;
  localSegOk: number;
  localSeekOk: number;
  urlTotal: number;
  urlComplete: number;
  urlSegTotal: number;
  urlSegOk: number;
  urlSeekOk: number;
  proxyTotal: number;
  proxyComplete: number;
  proxySegTotal: number;
  proxySegOk: number;
  proxySeekOk: number;
  peakActive: number;
  peakRssKb: number;
  proxyRequests: number;
  cacheNetworkViolations: number;
}

function percentile(values: number[], p: number): number {
  if (values.length === 0) {
    return 0;
  }
  const sorted: number[] = values.slice();
  sorted.sort((a: number, b: number): number => a - b);
  const idx: number = Math.min(sorted.length - 1, Math.max(0, Math.ceil(p * sorted.length) - 1));
  return sorted[idx];
}

export class AcousticPoc {
  private static instance: AcousticPoc | null = null;

  static getInstance(): AcousticPoc {
    if (AcousticPoc.instance === null) {
      AcousticPoc.instance = new AcousticPoc();
    }
    return AcousticPoc.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private records: Record<string, AcousticPocRecord> = {};
  private seq: number = 0;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
  }

  private load(): void {
    const raw: string = readTextOrEmpty(this.file);
    if (raw.length === 0) {
      return;
    }
    try {
      const parsed: PocFile = JSON.parse(raw) as PocFile;
      if (parsed !== null && parsed !== undefined && parsed.records !== undefined &&
        parsed.records !== null) {
        this.records = parsed.records;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'poc file parse failed: %{public}s', String(e));
    }
  }

  private save(): void {
    if (this.file.length === 0) {
      return;
    }
    const keys: string[] = Object.keys(this.records);
    if (keys.length > MAX_RECORDS) {
      keys.sort((a: string, b: string): number => this.records[a].updatedAt - this.records[b].updatedAt);
      const kept: Record<string, AcousticPocRecord> = {};
      for (let i = keys.length - MAX_RECORDS; i < keys.length; i++) {
        kept[keys[i]] = this.records[keys[i]];
      }
      this.records = kept;
    }
    const data: PocFile = { version: 1, records: this.records };
    if (!writeTextAtomic(this.file, JSON.stringify(data))) {
      hilog.warn(DOMAIN, TAG, 'poc file save failed');
    }
  }

  list(): AcousticPocRecord[] {
    const out: AcousticPocRecord[] = [];
    const keys: string[] = Object.keys(this.records);
    for (const key of keys) {
      out.push(this.records[key]);
    }
    out.sort((a: AcousticPocRecord, b: AcousticPocRecord): number => b.updatedAt - a.updatedAt);
    return out;
  }

  clear(): void {
    this.records = {};
    this.save();
  }

  private failRecordRaw(key: string, name: string, singer: string, mode: AcousticPocMode,
    usedNetwork: boolean, message: string): AcousticPocRecord {
    const now: number = Date.now();
    const rec: AcousticPocRecord = {
      songKey: key,
      name: name,
      singer: singer,
      mode: mode,
      updatedAt: now,
      ok: false,
      complete: false,
      covered: [],
      failed: [0, 45, 100],
      usedNetwork: usedNetwork,
      extraRequests: mode === 'cache' ? 0 : -1,
      proxyBytes: 0,
      message: message,
      durationMs: 0,
      sampleRate: 0,
      channels: 0,
      bits: 0,
      setupMs: 0,
      wallMs: 0,
      rssBeforeKb: 0,
      rssAfterKb: 0,
      rssPeakKb: 0,
      queuedMs: 0,
      activeAtStart: 0,
      peakActive: 0,
      segments: [],
    };
    this.records[`${key}|${mode}`] = rec;
    this.save();
    return rec;
  }

  private failRecord(item: SongItem, key: string, mode: AcousticPocMode, usedNetwork: boolean,
    message: string): AcousticPocRecord {
    return this.failRecordRaw(key, item.name, item.singer, mode, usedNetwork, message);
  }

  private async runNativeFile(path: string): Promise<AcousticPocRecord> {
    const slash: number = path.lastIndexOf('/');
    const key: string = slash >= 0 ? path.substring(slash + 1) : path;
    this.seq += 1;
    const taskId: number = TASK_BASE + (this.seq % 100000);
    try {
      const json: string = await extractSnippets(path, false, SNIPPET_MS, 0, taskId);
      const res: NativeSnippetResult = JSON.parse(json) as NativeSnippetResult;
      return this.recordFromRaw(key, key, '', 'cache', false, res, 0, 0);
    } catch (e) {
      return this.failRecordRaw(key, key, '', 'cache', false, 'native 提取失败：' + String(e));
    }
  }

  private async runNativeUrl(sample: PocUrlSample, mode: AcousticPocMode): Promise<AcousticPocRecord> {
    let input: string = sample.url;
    let proxy: LocalStreamProxy | null = null;
    let extraRequests: number = -1;
    let proxyBytes: number = 0;
    if (mode === 'proxy') {
      proxy = new LocalStreamProxy();
      try {
        input = await proxy.start(sample.url, {});
      } catch (e) {
        return this.failRecordRaw(sample.key, sample.key, '', mode, true,
          '启动回环代理失败：' + String(e));
      }
    }
    this.seq += 1;
    const taskId: number = TASK_BASE + (this.seq % 100000);
    try {
      const json: string = await extractSnippets(input, true, SNIPPET_MS, 0, taskId);
      if (proxy !== null) {
        extraRequests = proxy.servedRequestCount();
        proxyBytes = proxy.servedByteCount();
        await proxy.stop();
        proxy = null;
      }
      const res: NativeSnippetResult = JSON.parse(json) as NativeSnippetResult;
      return this.recordFromRaw(sample.key, sample.key, '', mode, true, res,
        extraRequests, proxyBytes);
    } catch (e) {
      if (proxy !== null) {
        extraRequests = proxy.servedRequestCount();
        proxyBytes = proxy.servedByteCount();
        try {
          await proxy.stop();
        } catch (stopErr) {
          hilog.warn(DOMAIN, TAG, 'proxy stop failed: %{public}s', String(stopErr));
        }
      }
      return this.failRecordRaw(sample.key, sample.key, '', mode, true,
        'native 提取失败：' + String(e));
    }
  }

  /** 批量测本地缓存文件：不依赖歌曲队列，直接拿 AudioCache 里的文件 */
  async runCacheFileBatch(limit: number, parallel: number): Promise<AcousticPocRecord[]> {
    const files: string[] = AudioCache.getInstance().pocFiles(limit);
    if (files.length === 0) {
      return [];
    }
    if (parallel <= 1) {
      const out: AcousticPocRecord[] = [];
      for (const path of files) {
        out.push(await this.runNativeFile(path));
      }
      return out;
    }
    const jobs: Promise<AcousticPocRecord>[] = [];
    for (const path of files) {
      jobs.push(this.runNativeFile(path));
    }
    return await Promise.all(jobs);
  }

  /** 批量测最近解析过的网络地址样本（直连 / 回环代理） */
  async runUrlBatch(limit: number, mode: AcousticPocMode,
    parallel: number): Promise<AcousticPocRecord[]> {
    const samples: PocUrlSample[] = MediaCache.getInstance().pocUrls(limit);
    if (samples.length === 0) {
      return [];
    }
    if (parallel <= 1) {
      const out: AcousticPocRecord[] = [];
      for (const sample of samples) {
        out.push(await this.runNativeUrl(sample, mode));
      }
      return out;
    }
    const jobs: Promise<AcousticPocRecord>[] = [];
    for (const sample of samples) {
      jobs.push(this.runNativeUrl(sample, mode));
    }
    return await Promise.all(jobs);
  }

  private recordFromRaw(key: string, name: string, singer: string, mode: AcousticPocMode,
    usedNetwork: boolean, res: NativeSnippetResult, extraRequests: number,
    proxyBytes: number): AcousticPocRecord {
    const covered: number[] = [];
    const failed: number[] = [];
    const segments: AcousticPocSegment[] = res.segments === undefined ? [] : res.segments;
    for (const seg of segments) {
      if (seg.ok) {
        covered.push(seg.positionPercent);
      } else {
        failed.push(seg.positionPercent);
      }
    }
    const rec: AcousticPocRecord = {
      songKey: key,
      name: name,
      singer: singer,
      mode: mode,
      updatedAt: Date.now(),
      ok: res.ok,
      complete: segments.length === 3 && covered.length === 3,
      covered: covered,
      failed: failed,
      usedNetwork: usedNetwork,
      extraRequests: extraRequests,
      proxyBytes: proxyBytes,
      message: res.message,
      durationMs: res.durationMs,
      sampleRate: res.sampleRate,
      channels: res.channels,
      bits: res.bits,
      setupMs: res.setupMs,
      wallMs: res.wallMs,
      rssBeforeKb: res.rssBeforeKb,
      rssAfterKb: res.rssAfterKb,
      rssPeakKb: res.rssPeakKb,
      queuedMs: res.queuedMs,
      activeAtStart: res.activeAtStart,
      peakActive: res.peakActive,
      segments: segments,
    };
    this.records[`${key}|${mode}`] = rec;
    this.save();
    return rec;
  }

  private recordFrom(item: SongItem, key: string, mode: AcousticPocMode, usedNetwork: boolean,
    res: NativeSnippetResult, extraRequests: number, proxyBytes: number): AcousticPocRecord {
    return this.recordFromRaw(key, item.name, item.singer, mode, usedNetwork, res,
      extraRequests, proxyBytes);
  }

  /**
   * 只测一首。
   * - cache：必须命中 AudioCache；命中失败直接记失败，不偷偷回退网络；
   * - url：使用当前播放地址（直连）；
   * - proxy：把当前播放地址包一层 LocalStreamProxy，统计实际向上游的请求数。
   */
  async runSong(item: SongItem, mode: AcousticPocMode): Promise<AcousticPocRecord> {
    const key: string = mediaKeyOf(item.musicInfoJson).length > 0
      ? mediaKeyOf(item.musicInfoJson) : item.id;
    let input: string = '';
    let isUrl: boolean = false;
    let usedNetwork: boolean = false;
    let extraRequests: number = mode === 'cache' ? 0 : -1;
    let proxyBytes: number = 0;
    let proxy: LocalStreamProxy | null = null;

    if (mode === 'cache') {
      input = AudioCache.getInstance().localPath(key, item.quality);
      if (input.length === 0) {
        return this.failRecord(item, key, mode, false, '本地缓存未命中（按 cache-first 规则不偷偷回退网络）');
      }
    } else {
      let target: string = PlaySession.getInstance().getCurrentPlayUrlForPoc();
      if (target.length === 0) {
        // 当前没在播放时，退回歌曲解析地址缓存；仍然拿不到才记失败。
        target = MediaCache.getInstance().getMusicUrl(key, item.quality);
      }
      if (target.length === 0) {
        return this.failRecord(item, key, mode, true, '当前没有可用的播放地址');
      }
      usedNetwork = true;
      if (mode === 'proxy') {
        proxy = new LocalStreamProxy();
        try {
          input = await proxy.start(target, {});
          isUrl = true;
        } catch (e) {
          return this.failRecord(item, key, mode, true, '启动回环代理失败：' + String(e));
        }
      } else {
        input = target;
        isUrl = true;
      }
    }

    this.seq += 1;
    const taskId: number = TASK_BASE + (this.seq % 100000);
    try {
      const json: string = await extractSnippets(input, isUrl, SNIPPET_MS,
        intervalMs(item.interval), taskId);
      if (proxy !== null) {
        extraRequests = proxy.servedRequestCount();
        proxyBytes = proxy.servedByteCount();
        await proxy.stop();
        proxy = null;
      }
      const res: NativeSnippetResult = JSON.parse(json) as NativeSnippetResult;
      return this.recordFrom(item, key, mode, usedNetwork, res, extraRequests, proxyBytes);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'extract failed: %{public}s', String(e));
      if (proxy !== null) {
        extraRequests = proxy.servedRequestCount();
        proxyBytes = proxy.servedByteCount();
        try {
          await proxy.stop();
        } catch (stopErr) {
          hilog.warn(DOMAIN, TAG, 'proxy stop failed: %{public}s', String(stopErr));
        }
      }
      return this.failRecord(item, key, mode, usedNetwork, 'native 提取失败：' + String(e));
    }
  }

  /** 从当前播放队列里找命中本地缓存的歌（最多 limit 首） */
  cachedCandidates(limit: number): SongItem[] {
    const out: SongItem[] = [];
    const queue: SongItem[] = PlaySession.getInstance().queue;
    const cache: AudioCache = AudioCache.getInstance();
    for (const item of queue) {
      const key: string = mediaKeyOf(item.musicInfoJson);
      if (key.length === 0) {
        continue;
      }
      if (cache.localPath(key, item.quality).length > 0) {
        out.push(item);
        if (out.length >= limit) {
          break;
        }
      }
    }
    return out;
  }

  /** 串行/并发跑缓存候选；并发数交给 native 的 2 路闸门 */
  async runCachedBatch(limit: number, parallel: number): Promise<AcousticPocRecord[]> {
    const items: SongItem[] = this.cachedCandidates(limit);
    if (items.length === 0) {
      return [];
    }
    if (parallel <= 1) {
      const out: AcousticPocRecord[] = [];
      for (const item of items) {
        out.push(await this.runSong(item, 'cache'));
      }
      return out;
    }
    const jobs: Promise<AcousticPocRecord>[] = [];
    for (const item of items) {
      jobs.push(this.runSong(item, 'cache'));
    }
    return await Promise.all(jobs);
  }

  summary(): AcousticPocSummary {
    const all: AcousticPocRecord[] = this.list();
    const localWall: number[] = [];
    const urlWall: number[] = [];
    const proxyWall: number[] = [];
    let segTotal: number = 0;
    let segOk: number = 0;
    let seekOk: number = 0;
    let fallback: number = 0;
    let complete: number = 0;
    let peakActive: number = 0;
    let peakRss: number = 0;
    let proxyRequests: number = 0;
    let cacheViolations: number = 0;
    let localTotal: number = 0;
    let localComplete: number = 0;
    let localSegTotal: number = 0;
    let localSegOk: number = 0;
    let localSeekOk: number = 0;
    let urlTotal: number = 0;
    let urlComplete: number = 0;
    let urlSegTotal: number = 0;
    let urlSegOk: number = 0;
    let urlSeekOk: number = 0;
    let proxyTotal: number = 0;
    let proxyComplete: number = 0;
    let proxySegTotal: number = 0;
    let proxySegOk: number = 0;
    let proxySeekOk: number = 0;
    for (const rec of all) {
      if (rec.mode === 'cache') {
        localWall.push(rec.wallMs);
        localTotal += 1;
        if (rec.complete) {
          localComplete += 1;
        }
        if (rec.usedNetwork) {
          cacheViolations += 1;
        }
      } else if (rec.mode === 'url') {
        urlWall.push(rec.wallMs);
        urlTotal += 1;
        if (rec.complete) {
          urlComplete += 1;
        }
      } else if (rec.mode === 'proxy') {
        proxyWall.push(rec.wallMs);
        proxyTotal += 1;
        if (rec.complete) {
          proxyComplete += 1;
        }
        if (rec.extraRequests > 0) {
          proxyRequests += rec.extraRequests;
        }
      }
      if (rec.complete) {
        complete += 1;
      }
      if (rec.peakActive > peakActive) {
        peakActive = rec.peakActive;
      }
      if (rec.rssPeakKb > peakRss) {
        peakRss = rec.rssPeakKb;
      }
      for (const seg of rec.segments) {
        segTotal += 1;
        if (seg.ok) {
          segOk += 1;
        }
        if (seg.ok && !seg.fallback) {
          seekOk += 1;
        }
        if (seg.fallback) {
          fallback += 1;
        }
        if (rec.mode === 'cache') {
          localSegTotal += 1;
          if (seg.ok) localSegOk += 1;
          if (seg.ok && !seg.fallback) localSeekOk += 1;
        } else if (rec.mode === 'url') {
          urlSegTotal += 1;
          if (seg.ok) urlSegOk += 1;
          if (seg.ok && !seg.fallback) urlSeekOk += 1;
        } else if (rec.mode === 'proxy') {
          proxySegTotal += 1;
          if (seg.ok) proxySegOk += 1;
          if (seg.ok && !seg.fallback) proxySeekOk += 1;
        }
      }
    }
    return {
      total: all.length,
      completeRate: all.length > 0 ? complete / all.length : 0,
      segmentTotal: segTotal,
      segmentOkRate: segTotal > 0 ? segOk / segTotal : 0,
      seekOkRate: segTotal > 0 ? seekOk / segTotal : 0,
      fallbackSegments: fallback,
      localP50Ms: percentile(localWall, 0.5),
      localP95Ms: percentile(localWall, 0.95),
      urlP50Ms: percentile(urlWall, 0.5),
      urlP95Ms: percentile(urlWall, 0.95),
      proxyP50Ms: percentile(proxyWall, 0.5),
      proxyP95Ms: percentile(proxyWall, 0.95),
      localTotal: localTotal,
      localComplete: localComplete,
      localSegTotal: localSegTotal,
      localSegOk: localSegOk,
      localSeekOk: localSeekOk,
      urlTotal: urlTotal,
      urlComplete: urlComplete,
      urlSegTotal: urlSegTotal,
      urlSegOk: urlSegOk,
      urlSeekOk: urlSeekOk,
      proxyTotal: proxyTotal,
      proxyComplete: proxyComplete,
      proxySegTotal: proxySegTotal,
      proxySegOk: proxySegOk,
      proxySeekOk: proxySeekOk,
      peakActive: peakActive,
      peakRssKb: peakRss,
      proxyRequests: proxyRequests,
      cacheNetworkViolations: cacheViolations,
    };
  }
}
