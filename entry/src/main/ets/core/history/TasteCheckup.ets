/**
 * 口味体检（趋势对比）
 *
 * 定稿 §10 的高优项：原来只能看「当前分布」，看不出「比上期变窄了没有」。
 * 这里做两件事：
 *   1. 从最近 N 首历史里算风格 / 情绪 / 艺人的 Top1 占比（用标签库，缺失就不计入）；
 *   2. 与本机上一次体检的结果比出变化量（±百分点），并落盘这次的结果作为下一期基线。
 *
 * 计算是纯函数（`measure` 接收历史与标签查找），落盘只在 `refresh` 里发生。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { ListenLog, ListenSong } from './ListenLog';
import { TagStore } from '../tag/TagStore';
import { writeTextAtomic } from '../heart/HeartFile';

const DOMAIN: number = 0x0001;
const TAG: string = 'TasteCheckup';
const FILE_NAME: string = 'taste_checkup.json';
/** 体检样本：最近多少首（太少不稳定，太多反映不出「最近」） */
export const CHECKUP_SAMPLE: number = 300;

/** 一次体检的结果（占比都是 0~1） */
export class TasteShares {
  sample: number = 0;
  styleName: string = '';
  styleShare: number = 0;
  moodName: string = '';
  moodShare: number = 0;
  artistName: string = '';
  artistShare: number = 0;
  artistCount: number = 0;
}

/** 体检 + 与上期的差（百分点） */
export class TasteTrend {
  current: TasteShares = new TasteShares();
  hasBaseline: boolean = false;
  styleDelta: number = 0;
  moodDelta: number = 0;
  artistDelta: number = 0;
}

interface BaselineFile {
  at?: number;
  styleShare?: number;
  moodShare?: number;
  artistShare?: number;
}

function topOf(counter: Map<string, number>, total: number): string[] {
  let name: string = '';
  let count: number = 0;
  counter.forEach((value: number, key: string) => {
    if (value > count) {
      count = value;
      name = key;
    }
  });
  return [name, count === 0 || total === 0 ? '0' : String(count / total)];
}

/**
 * 算一次分布（纯函数：历史 + 标签查找）
 *
 * @param songs 样本歌曲（最近的在前）
 * @param tagOf 取一首歌的标签（'风格:xx' / '情绪:xx'）
 */
export function measureTaste(songs: ListenSong[],
  tagOf: (name: string, singer: string) => string[]): TasteShares {
  const shares: TasteShares = new TasteShares();
  const styles: Map<string, number> = new Map<string, number>();
  const moods: Map<string, number> = new Map<string, number>();
  const artists: Map<string, number> = new Map<string, number>();
  let styleTotal: number = 0;
  let moodTotal: number = 0;
  let artistTotal: number = 0;
  for (const song of songs) {
    const tags: string[] = tagOf(song.name, song.singer);
    for (const tag of tags) {
      const cut: number = tag.indexOf(':');
      if (cut <= 0) {
        continue;
      }
      const dim: string = tag.substring(0, cut);
      const word: string = tag.substring(cut + 1).trim();
      if (word.length === 0) {
        continue;
      }
      if (dim === '风格') {
        styles.set(word, (styles.get(word) ?? 0) + 1);
        styleTotal += 1;
      } else if (dim === '情绪') {
        moods.set(word, (moods.get(word) ?? 0) + 1);
        moodTotal += 1;
      }
    }
    const singer: string = song.singer.trim();
    if (singer.length > 0) {
      artists.set(singer, (artists.get(singer) ?? 0) + 1);
      artistTotal += 1;
    }
  }
  shares.sample = songs.length;
  const topStyle: string[] = topOf(styles, styleTotal);
  shares.styleName = topStyle[0];
  shares.styleShare = Number(topStyle[1]);
  const topMood: string[] = topOf(moods, moodTotal);
  shares.moodName = topMood[0];
  shares.moodShare = Number(topMood[1]);
  const topArtist: string[] = topOf(artists, artistTotal);
  shares.artistName = topArtist[0];
  shares.artistShare = Number(topArtist[1]);
  shares.artistCount = artists.size;
  return shares;
}

export class TasteCheckup {
  private static instance: TasteCheckup | null = null;

  static getInstance(): TasteCheckup {
    if (TasteCheckup.instance === null) {
      TasteCheckup.instance = new TasteCheckup();
    }
    return TasteCheckup.instance;
  }

  private file: string = '';
  private inited: boolean = false;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.inited = true;
  }

  /** 体检一次：算当前分布 → 读上期基线 → 存这次基线 */
  refresh(): TasteTrend {
    const songs: ListenSong[] = ListenLog.getInstance().recentSongs(CHECKUP_SAMPLE);
    const store: TagStore = TagStore.getInstance();
    const current: TasteShares = measureTaste(songs, (name: string, singer: string): string[] => {
      return store.get(name, singer);
    });
    const trend: TasteTrend = new TasteTrend();
    trend.current = current;
    const baseline: BaselineFile | null = this.read();
    if (baseline !== null) {
      trend.hasBaseline = true;
      trend.styleDelta = Math.round((current.styleShare - (baseline.styleShare ?? 0)) * 100);
      trend.moodDelta = Math.round((current.moodShare - (baseline.moodShare ?? 0)) * 100);
      trend.artistDelta = Math.round((current.artistShare - (baseline.artistShare ?? 0)) * 100);
    }
    this.write(current);
    return trend;
  }

  private read(): BaselineFile | null {
    if (!this.inited || this.file.length === 0) {
      return null;
    }
    try {
      if (!fs.accessSync(this.file)) {
        return null;
      }
      const text: string = fs.readTextSync(this.file);
      if (text.length === 0) {
        return null;
      }
      return JSON.parse(text) as BaselineFile;
    } catch (e) {
      return null;
    }
  }

  private write(shares: TasteShares): void {
    if (!this.inited || this.file.length === 0) {
      return;
    }
    const data: BaselineFile = {
      at: Date.now(),
      styleShare: shares.styleShare,
      moodShare: shares.moodShare,
      artistShare: shares.artistShare,
    };
    if (!writeTextAtomic(this.file, JSON.stringify(data))) {
      hilog.warn(DOMAIN, TAG, '写入体检基线失败');
    }
  }
}
