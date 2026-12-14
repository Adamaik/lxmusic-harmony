/**
 * 心动模式 · 探索 / 保守护栏（纯函数，可宿主机单测）
 *
 * 最初画像规划要的是「探索 / 保守可配置」：用户应该能自己调
 *   - 新歌比例：每批里至少有几首来自新歌 / 新来源；
 *   - 年代多样性：同一年代的歌不能占满整批；
 *   - 专辑多样性：同一张专辑不能占满整批；
 *   - ε 探索比例（这个放在 HeartSettings / 引擎权重里）。
 *
 * 这里只放可复现的算术，引擎的选批与宿主单测共用同一套口径。
 */

import { HeartDoc } from './HeartTypes';
import { eraOfYear } from './KeywordDims';

export const EXPLORE_PERCENT_MIN: number = 0;
export const EXPLORE_PERCENT_MAX: number = 40;
export const NEW_SONG_PERCENT_MIN: number = 0;
export const NEW_SONG_PERCENT_MAX: number = 50;

/** 新歌比例的下限目标（向上取整；0 表示不要求） */
export function newSongTarget(count: number, ratio: number): number {
  if (count <= 0 || !(ratio > 0)) {
    return 0;
  }
  const safe: number = ratio > 1 ? 1 : ratio;
  return Math.min(count, Math.ceil(count * safe));
}

/**
 * 每批的年代 / 专辑上限追踪器
 *
 * eraShare / albumShare 为 0 表示不启用；上限按批次大小换算（至少 1 首）。
 * 没有年代 / 专辑名的歌不参与对应上限，不会被误伤。
 */
export class DiversityQuota {
  private eraCap: number = 0;
  private albumCap: number = 0;
  private eraUsed: Map<string, number> = new Map<string, number>();
  private albumUsed: Map<string, number> = new Map<string, number>();
  private droppedEra: number = 0;
  private droppedAlbum: number = 0;

  constructor(batchCount: number, eraShare: number, albumShare: number) {
    const n: number = batchCount > 0 ? batchCount : 0;
    this.eraCap = eraShare > 0 ? Math.max(1, Math.ceil(n * Math.min(1, eraShare))) : 0;
    this.albumCap = albumShare > 0 ? Math.max(1, Math.ceil(n * Math.min(1, albumShare))) : 0;
  }

  active(): boolean {
    return this.eraCap > 0 || this.albumCap > 0;
  }

  /** 还能不能放进这首（只检查，不记账） */
  allows(doc: HeartDoc): boolean {
    if (this.eraCap > 0) {
      const era: string = eraOfYear(typeof doc.year === 'string' ? doc.year : '');
      if (era.length > 0 && (this.eraUsed.get(era) ?? 0) >= this.eraCap) {
        return false;
      }
    }
    if (this.albumCap > 0) {
      const album: string = typeof doc.album === 'string' ? doc.album.trim() : '';
      if (album.length > 0 && (this.albumUsed.get(album) ?? 0) >= this.albumCap) {
        return false;
      }
    }
    return true;
  }

  /** 记一首已选中（调用方应先 allows） */
  add(doc: HeartDoc): void {
    if (this.eraCap > 0) {
      const era: string = eraOfYear(typeof doc.year === 'string' ? doc.year : '');
      if (era.length > 0) {
        this.eraUsed.set(era, (this.eraUsed.get(era) ?? 0) + 1);
      }
    }
    if (this.albumCap > 0) {
      const album: string = typeof doc.album === 'string' ? doc.album.trim() : '';
      if (album.length > 0) {
        this.albumUsed.set(album, (this.albumUsed.get(album) ?? 0) + 1);
      }
    }
  }

  /** 诊断：被年代 / 专辑上限挡掉的次数 */
  droppedEraCount(): number {
    return this.droppedEra;
  }

  noteDroppedEra(): void {
    this.droppedEra += 1;
  }

  droppedAlbumCount(): number {
    return this.droppedAlbum;
  }

  noteDroppedAlbum(): void {
    this.droppedAlbum += 1;
  }

  eraCapValue(): number {
    return this.eraCap;
  }

  albumCapValue(): number {
    return this.albumCap;
  }
}
