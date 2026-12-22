/**
 * QQ 音乐歌曲收藏数（匿名）
 *
 * 上游：music.musicasset.SongFavRead / GetSongFansNumberById
 * 入参：v_songId 数组，官方限制 1–20 个数字 songid。匿名 comm 可查，不需要 Cookie。
 * 响应：req_0.data.m_numbers 是 `{ "songid": 数字 }`；超过约百万时数值封顶。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { asNumber, asRecord, httpPostJson } from './PlatformHttp';

const DOMAIN: number = 0x0001;
const TAG: string = 'QqFavCount';
const GATEWAY: string = 'https://u.y.qq.com/cgi-bin/musicu.fcg';
const UA: string = 'Mozilla/5.0';
const BATCH: number = 20;
const CACHE_TTL_MS: number = 7 * 24 * 60 * 60 * 1000;

class FavComm {
  ct: number = 24;
  cv: number = 0;
  uin: number = 0;
}

class FavParam {
  v_songId: number[] = [];
}

class FavReq {
  module: string = 'music.musicasset.SongFavRead';
  method: string = 'GetSongFansNumberById';
  param: FavParam;

  constructor(ids: number[]) {
    this.param = new FavParam();
    this.param.v_songId = ids;
  }
}

class FavEnvelope {
  comm: FavComm = new FavComm();
  req_0: FavReq;

  constructor(ids: number[]) {
    this.req_0 = new FavReq(ids);
  }
}

class FavCacheEntry {
  count: number = 0;
  at: number = 0;
}

const cache: Map<number, FavCacheEntry> = new Map<number, FavCacheEntry>();

function uniqueIds(ids: number[]): number[] {
  const out: number[] = [];
  const seen: Set<number> = new Set<number>();
  for (const raw of ids) {
    const id: number = Number(raw);
    if (!Number.isInteger(id) || id <= 0 || seen.has(id)) {
      continue;
    }
    seen.add(id);
    out.push(id);
  }
  return out;
}

/** 只读缓存；没有缓存返回 null（0 是有效缓存值，表示查过但没数据） */
export function cachedFavCount(id: number): number | null {
  const entry: FavCacheEntry | undefined = cache.get(id);
  if (entry === undefined || Date.now() - entry.at > CACHE_TTL_MS) {
    return null;
  }
  return entry.count;
}

async function fetchBatch(ids: number[]): Promise<Map<number, number>> {
  const result: Map<number, number> = new Map<number, number>();
  try {
    const resp: Record<string, Object> = await httpPostJson(GATEWAY, new FavEnvelope(ids),
      { 'Content-Type': 'application/json', 'Referer': 'https://y.qq.com/', 'User-Agent': UA },
      'QQ收藏数');
    const respCode: number = asNumber(resp['code'], 0);
    const req: Record<string, Object> = asRecord(resp['req_0']);
    const reqCode: number = asNumber(req['code'], 0);
    const data: Record<string, Object> = asRecord(req['data']);
    const rawNumbers: Object | undefined = data['m_numbers'];
    if (respCode !== 0 || reqCode !== 0 || rawNumbers === undefined || rawNumbers === null ||
      typeof rawNumbers !== 'object' || Array.isArray(rawNumbers)) {
      hilog.warn(DOMAIN, TAG, 'fetch error code: resp=%{public}d req=%{public}d', respCode, reqCode);
      return result;
    }
    const numbers: Record<string, Object> = asRecord(rawNumbers);
    const now: number = Date.now();
    for (const id of ids) {
      const raw: Object | undefined = numbers[String(id)];
      const count: number = asNumber(raw, 0);
      const entry: FavCacheEntry = new FavCacheEntry();
      entry.count = count;
      entry.at = now;
      cache.set(id, entry);
      result.set(id, count);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'fetch failed: %{public}s', String(e));
  }
  return result;
}

/**
 * 批量查询 QQ 歌曲收藏数（自动去重、20 个一批、缓存 7 天）。
 * 返回里可能缺项：缺项表示请求失败，不应把热度当 0 写入。
 */
export async function fetchFavCounts(idsIn: number[]): Promise<Map<number, number>> {
  const ids: number[] = uniqueIds(idsIn);
  const result: Map<number, number> = new Map<number, number>();
  const missing: number[] = [];
  for (const id of ids) {
    const cached: number | null = cachedFavCount(id);
    if (cached !== null) {
      result.set(id, cached);
    } else {
      missing.push(id);
    }
  }
  if (missing.length === 0) {
    return result;
  }
  if (cache.size > 5000) {
    cache.clear();
  }
  const batches: number[][] = [];
  for (let i = 0; i < missing.length; i += BATCH) {
    batches.push(missing.slice(i, i + BATCH));
  }
  let cursor: number = 0;
  const worker = async (): Promise<void> => {
    while (cursor < batches.length) {
      const batch: number[] = batches[cursor];
      cursor += 1;
      const got: Map<number, number> = await fetchBatch(batch);
      got.forEach((count: number, id: number) => {
        result.set(id, count);
      });
    }
  };
  const workers: Promise<void>[] = [];
  for (let i = 0; i < 3 && i < batches.length; i++) {
    workers.push(worker());
  }
  await Promise.all(workers);
  return result;
}
