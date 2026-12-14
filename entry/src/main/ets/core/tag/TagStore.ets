/**
 * 标签缓存（song_tags.json）
 *
 * key 用「歌名|歌手」归一化后的串 —— 平台 id 跨源不一致，同一个歌在 QQ/酷狗
 * 拿到的 songmid 不同，只有名字+歌手是稳定的。
 *
 * 结构：{ "歌名|歌手": { "tags": ["风格:古风", ...], "at": 1767..., "src": "rule|llm" } }
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { writeTextAtomic } from '../heart/HeartFile';

const FILE_NAME: string = 'song_tags.json';

class TagRow {
  tags: string[] = [];
  at: number = 0;
  src: string = '';
}

interface TagRowJson {
  tags?: string[];
  at?: number;
  src?: string;
}

export class TagStore {
  private static instance: TagStore | null = null;

  static getInstance(): TagStore {
    if (TagStore.instance === null) {
      TagStore.instance = new TagStore();
    }
    return TagStore.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private rows: Map<string, TagRow> = new Map<string, TagRow>();
  private dirty: boolean = false;
  private timer: number = -1;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
  }

  /** 归一化的缓存 key */
  keyOf(name: string, singer: string): string {
    return (name.trim().toLowerCase() + '|' + singer.trim().toLowerCase())
      .replace(/[（(【\[].*?[)）】\]]/g, '');
  }

  get(name: string, singer: string): string[] {
    const row: TagRow | undefined = this.rows.get(this.keyOf(name, singer));
    return row === undefined ? [] : row.tags;
  }

  /** 标签来源（rule / llm / llm2）；llm2 = 扩维后的模型标签 */
  srcOf(name: string, singer: string): string {
    const row: TagRow | undefined = this.rows.get(this.keyOf(name, singer));
    return row === undefined ? '' : row.src;
  }

  has(name: string, singer: string): boolean {
    return this.rows.has(this.keyOf(name, singer));
  }

  put(name: string, singer: string, tags: string[], src: string): void {
    if (tags.length === 0) {
      return;
    }
    this.rows.set(this.keyOf(name, singer), { tags: tags, at: Date.now(), src: src });
    this.dirty = true;
    this.scheduleSave();
  }

  size(): number {
    return this.rows.size;
  }

  // ---------------------------------------------------------- 网盘备份（整库）

  /**
   * 导出整库 JSON
   *
   * 实测体积：约 70 字节/首（946 首 = 67KB）。整库上传在这个量级下没问题 ——
   * 之前做分片是为了几万首的情况，实际到不了，分片反而多了一堆文件要维护。
   */
  exportAll(): string {
    const obj: Record<string, TagRowJson> = {};
    this.rows.forEach((row: TagRow, key: string) => {
      obj[key] = { tags: row.tags, at: row.at, src: row.src };
    });
    return JSON.stringify(obj);
  }

  /** 合并整库（同 key 以较新的 at 为准，不覆盖本地更新的） */
  mergeAll(text: string): number {
    if (text.length === 0) {
      return 0;
    }
    let merged: number = 0;
    try {
      const obj: Record<string, TagRowJson> = JSON.parse(text) as Record<string, TagRowJson>;
      for (const key of Object.keys(obj)) {
        const row: TagRowJson = obj[key];
        const tags: string[] = row.tags === undefined ? [] : row.tags;
        if (tags.length === 0) {
          continue;
        }
        const at: number = row.at === undefined ? 0 : row.at;
        const old: TagRow | undefined = this.rows.get(key);
        if (old !== undefined && old.at >= at) {
          continue;
        }
        this.rows.set(key, { tags: tags, at: at, src: row.src === undefined ? '' : row.src });
        merged += 1;
      }
      if (merged > 0) {
        this.dirty = true;
        this.saveNow();
      }
    } catch (e) {
      hilog.warn(0x0001, 'TagStore', '整库解析失败');
    }
    return merged;
  }

  /** src 为 llm 的条数（界面上区分「规则打的」与「模型打的」） */
  llmCount(): number {
    let n: number = 0;
    this.rows.forEach((row: TagRow) => {
      if (row.src === 'llm' || row.src === 'llm2') {
        n += 1;
      }
    });
    return n;
  }

  clear(): void {
    this.rows.clear();
    this.dirty = true;
    this.saveNow();
  }

  private load(): void {
    try {
      if (this.file.length === 0 || !fs.accessSync(this.file)) {
        return;
      }
      const text: string = fs.readTextSync(this.file) as string;
      const obj: Record<string, TagRowJson> = JSON.parse(text) as Record<string, TagRowJson>;
      for (const key of Object.keys(obj)) {
        const row: TagRowJson = obj[key];
        const tags: string[] = row.tags === undefined ? [] : row.tags;
        if (tags.length > 0) {
          this.rows.set(key, {
            tags: tags,
            at: row.at === undefined ? 0 : row.at,
            src: row.src === undefined ? '' : row.src
          });
        }
      }
      hilog.info(0x0001, 'TagStore', '载入 %{public}d 首的标签', this.rows.size);
    } catch (e) {
      hilog.warn(0x0001, 'TagStore', '读取失败（当作空表）');
    }
  }

  private scheduleSave(): void {
    if (this.timer >= 0) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.saveNow();
    }, 1200);
  }

  private saveNow(): void {
    if (!this.dirty || this.file.length === 0) {
      return;
    }
    this.dirty = false;
    try {
      const obj: Record<string, TagRowJson> = {};
      this.rows.forEach((row: TagRow, key: string) => {
        obj[key] = { tags: row.tags, at: row.at, src: row.src };
      });
      // 标签库同样走原子写：截断一次就要重新打标（要花钱）
      writeTextAtomic(this.file, JSON.stringify(obj));
    } catch (e) {
      hilog.warn(0x0001, 'TagStore', '写入失败');
    }
  }
}
