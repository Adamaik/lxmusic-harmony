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
import { ensureDimension, LIBRARY_WORDS, resolveAlias } from './TagLibrary';

const FILE_NAME: string = 'song_tags.json';

class TagRow {
  tags: string[] = [];
  at: number = 0;
  src: string = '';
}

/** 校验结果 */
export class TagAudit {
  songs: number = 0;
  words: number = 0;
  known: number = 0;
  fixable: number = 0;
  unknown: number = 0;
  /** 库外词 Top（`词×次数`） */
  top: string[] = [];
}

/** 一个维度的统计 */
export class TagDimStat {
  /** 维度名（风格 / 情绪 / …；空维度记为「（无维度）」） */
  dim: string = '';
  /** 该维度下标签出现总次数 */
  count: number = 0;
  /** 不同词的数量 */
  words: number = 0;
  /** Top 词（`词×次数`） */
  top: string[] = [];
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
  /** 宽松 key → 主 key（回填时兜底用） */
  private looseIndex: Map<string, string> = new Map<string, string>();
  private dirty: boolean = false;
  private timer: number = -1;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
    // 启动时把历史标签按别名归一一次（只动能确定映射的词），避免长尾词灌进画像
    const fixed: number = this.normalizeAll();
    if (fixed > 0) {
      hilog.info(0x0001, 'TagStore', '启动归一：修正 %{public}d 首的标签写法', fixed);
    }
  }

  /** 归一化的缓存 key */
  keyOf(name: string, singer: string): string {
    return (name.trim().toLowerCase() + '|' + singer.trim().toLowerCase())
      .replace(/[（(【\[].*?[)）】\]]/g, '');
  }

  /**
   * 宽松 key：在 keyOf 基础上再去空格、全角括号/空格、末尾的版本后缀
   *
   * 为什么要第二套：池子里同一首歌可能写成 `晴天` / `晴天 (Live)` / `晴天（伴奏）`，
   * 主 key 去括号后仍可能差一个空格或全角字符 —— 实测回填只有 340/757，
   * 另一半就是这种「看起来一样、字符串不一样」的情况。
   */
  keyLoose(name: string, singer: string): string {
    const norm = (t: string): string => {
      let v: string = t.trim().toLowerCase();
      v = v.replace(/[（(【\[].*?[)）】\]]/g, '');
      v = v.replace(/[\s\u3000\-—_·.,，。:：'"'"'']/g, '');
      v = v.replace(/[ａ-ｚ]/g, (c: string) => String.fromCharCode(c.charCodeAt(0) - 0xFEE0));
      v = v.replace(/[Ａ-Ｚ]/g, (c: string) => String.fromCharCode(c.charCodeAt(0) - 0xFEE0));
      v = v.replace(/[０-９]/g, (c: string) => String.fromCharCode(c.charCodeAt(0) - 0xFEE0));
      return v;
    };
    return norm(name) + '|' + norm(singer);
  }

  /** 宽松查表：先按主 key，再按宽松 key（不清缓存也能命中） */
  getLoose(name: string, singer: string): string[] {
    const direct: string[] = this.get(name, singer);
    if (direct.length > 0) {
      return direct;
    }
    const primary: string | undefined = this.looseIndex.get(this.keyLoose(name, singer));
    if (primary === undefined) {
      return [];
    }
    const row: TagRow | undefined = this.rows.get(primary);
    return row === undefined ? [] : row.tags;
  }

  get(name: string, singer: string): string[] {
    const row: TagRow | undefined = this.rows.get(this.keyOf(name, singer));
    return row === undefined ? [] : row.tags;
  }

  has(name: string, singer: string): boolean {
    return this.rows.has(this.keyOf(name, singer));
  }

  put(name: string, singer: string, tags: string[], src: string): void {
    if (tags.length === 0) {
      return;
    }
    const primary: string = this.keyOf(name, singer);
    this.rows.set(primary, { tags: tags, at: Date.now(), src: src });
    this.looseIndex.set(this.keyLoose(name, singer), primary);
    this.dirty = true;
    this.scheduleSave();
  }

  size(): number {
    return this.rows.size;
  }

  /** 这条标签是谁打的（rule / llm / lyric / ''）；宽松匹配，查不到返回空串 */
  srcOf(name: string, singer: string): string {
    const primary: string | undefined = this.looseIndex.get(this.keyLoose(name, singer));
    if (primary === undefined) {
      return '';
    }
    const row: TagRow | undefined = this.rows.get(primary);
    return row === undefined ? '' : row.src;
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
      if (row.src === 'llm' || row.src === 'llm2' || row.src === 'llm3') {
        n += 1;
      }
    });
    return n;
  }

  /**
   * 校验现有标签缓存：统计库内 / 别名可修 / 库外
   *
   * 用途：模型打过的 4000+ 条标签里，总会有「华语流行」「伤感情歌」这类库外说法。
   * 先看有多少、都是什么，再决定要不要开云端归一。
   */
  audit(): TagAudit {
    const out: TagAudit = new TagAudit();
    const unknown: Map<string, number> = new Map<string, number>();
    this.rows.forEach((row: TagRow) => {
      out.songs += 1;
      for (const tag of row.tags) {
        const cut: number = tag.indexOf(':');
        const word: string = cut > 0 ? tag.substring(cut + 1) : tag;
        out.words += 1;
        if (LIBRARY_WORDS.has(word)) {
          out.known += 1;
          continue;
        }
        if (resolveAlias(word).length > 0) {
          out.fixable += 1;
          continue;
        }
        out.unknown += 1;
        unknown.set(word, (unknown.get(word) ?? 0) + 1);
      }
    });
    const list: string[] = [];
    unknown.forEach((n: number, w: string) => {
      list.push(`${w}×${n}`);
    });
    list.sort((a: string, b: string) => {
      const na: number = Number(a.substring(a.indexOf('×') + 1));
      const nb: number = Number(b.substring(b.indexOf('×') + 1));
      return nb - na;
    });
    out.top = list.slice(0, 12);
    hilog.info(0x0001, 'TagStore',
      '校验：%{public}d 首 / %{public}d 标签｜库内 %{public}d｜可修 %{public}d｜库外 %{public}d｜Top %{public}s',
      out.songs, out.words, out.known, out.fixable, out.unknown, out.top.join('、'));
    return out;
  }

  /**
   * 各维度的标签分布
   *
   * 用来回答「我这一库标签到底覆盖了哪些维度、每个维度主要是哪几个词」。
   * 返回按数量倒序的维度列表，每个维度带 Top 词和占比。
   */
  dimensionStats(): TagDimStat[] {
    const dimCount: Map<string, number> = new Map<string, number>();
    const dimWords: Map<string, Map<string, number>> = new Map<string, Map<string, number>>();
    let noDim: number = 0;
    this.rows.forEach((row: TagRow) => {
      for (const tag of row.tags) {
        const cut: number = tag.indexOf(':');
        const dim: string = cut > 0 ? tag.substring(0, cut) : '';
        const word: string = cut > 0 ? tag.substring(cut + 1) : tag;
        if (dim.length === 0) {
          noDim += 1;
          continue;
        }
        dimCount.set(dim, (dimCount.get(dim) ?? 0) + 1);
        let words: Map<string, number> | undefined = dimWords.get(dim);
        if (words === undefined) {
          words = new Map<string, number>();
          dimWords.set(dim, words);
        }
        words.set(word, (words.get(word) ?? 0) + 1);
      }
    });
    const out: TagDimStat[] = [];
    dimCount.forEach((count: number, dim: string) => {
      const stat: TagDimStat = new TagDimStat();
      stat.dim = dim;
      stat.count = count;
      const words: Map<string, number> | undefined = dimWords.get(dim);
      if (words !== undefined) {
        const list: string[] = [];
        words.forEach((n: number, w: string) => {
          list.push(`${w}×${n}`);
        });
        list.sort((a: string, b: string) => {
          const na: number = Number(a.substring(a.lastIndexOf('×') + 1));
          const nb: number = Number(b.substring(b.lastIndexOf('×') + 1));
          return nb - na;
        });
        stat.words = words.size;
        stat.top = list.slice(0, 8);
      }
      out.push(stat);
    });
    out.sort((a: TagDimStat, b: TagDimStat) => b.count - a.count);
    if (noDim > 0) {
      const stat: TagDimStat = new TagDimStat();
      stat.dim = '（无维度）';
      stat.count = noDim;
      out.push(stat);
    }
    return out;
  }

  /**
   * 给所有「裸词」标签补上维度前缀
   *
   * 模型返回的是 `流行` / `伤感` 这种裸词，占全库 69% —— 不影响匹配（匹配会去掉前缀），
   * 但没法按维度统计/筛选，也看不出一个词属于哪一类。
   *
   * @returns 被改写的歌曲数
   */
  prefixAllDimensions(): number {
    let fixed: number = 0;
    this.rows.forEach((row: TagRow) => {
      let changed: boolean = false;
      const next: string[] = [];
      const seen: Set<string> = new Set<string>();
      for (const tag of row.tags) {
        const withDim: string = ensureDimension(tag);
        if (withDim !== tag) {
          changed = true;
        }
        if (!seen.has(withDim)) {
          seen.add(withDim);
          next.push(withDim);
        }
      }
      if (changed) {
        row.tags = next;
        row.at = Date.now();
        fixed += 1;
      }
    });
    if (fixed > 0) {
      this.dirty = true;
      this.saveNow();
    }
    return fixed;
  }

  /** 把能按别名修掉的标签就地改正，返回改了多首 */
  normalizeAll(): number {
    let fixed: number = 0;
    const updates: Map<string, string[]> = new Map<string, string[]>();
    this.rows.forEach((row: TagRow, key: string) => {
      let changed: boolean = false;
      const next: string[] = [];
      const seen: Set<string> = new Set<string>();
      for (const tag of row.tags) {
        const cut: number = tag.indexOf(':');
        const dim: string = cut > 0 ? tag.substring(0, cut) : '';
        const word: string = cut > 0 ? tag.substring(cut + 1) : tag;
        let final: string = tag;
        if (!LIBRARY_WORDS.has(word)) {
          const alias: string = resolveAlias(word);
          if (alias.length > 0) {
            final = dim.length > 0 ? dim + ':' + alias : alias;
            changed = true;
          }
        }
        if (!seen.has(final)) {
          seen.add(final);
          next.push(final);
        }
      }
      if (changed) {
        updates.set(key, next);
      }
    });
    updates.forEach((tags: string[], key: string) => {
      const row: TagRow | undefined = this.rows.get(key);
      if (row !== undefined) {
        row.tags = tags;
        row.at = Date.now();
        fixed += 1;
      }
    });
    if (fixed > 0) {
      this.dirty = true;
      this.saveNow();
    }
    return fixed;
  }

  clear(): void {
    this.rows.clear();
    this.dirty = true;
    this.saveNow();
  }

  /** 从主 key（name|singer）反算宽松 key：主 key 里已经去过括号，够用 */
  private keyLooseFromPrimary(primary: string): string {
    const cut: number = primary.indexOf('|');
    if (cut <= 0) {
      return primary;
    }
    return this.keyLoose(primary.substring(0, cut), primary.substring(cut + 1));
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
          this.looseIndex.set(this.keyLooseFromPrimary(key), key);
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
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(obj));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.warn(0x0001, 'TagStore', '写入失败');
    }
  }
}
