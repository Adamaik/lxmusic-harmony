/**
 * 标签流水线：本地标记 → 初筛 → 批量问模型 → 写缓存 → 产出加权
 *
 * 只在「智能打标」总开关打开时跑（RecommendSettings.isTagMode），默认关。
 *
 * 设计要点：
 *   1. 本地规则先过一遍：版本（伴奏/Live/翻唱）、语种、时长这些**客观字段**
 *      规则比模型准（实测模型会把粤语判成华语），所以它们不进模型，也不花钱
 *   2. 初筛：缓存已命中的、被判成伴奏的，直接跳过，不送模型
 *   3. 批量 100 首/次（实测 100 首一次返回完整、3.3 秒），比 10 首/次省一半输入 token
 *   4. 只问「风格 + 情绪 + 场景」，且标签个数由设置决定（2~6）
 *   5. 失败不阻塞建池：任何一步抛错都只记日志，返回已拿到的部分
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SongItem } from '../player/PlaySession';
import { cloudChat, CloudKeywordConfig } from '../ai/CloudKeywords';
import { RecommendSettings } from '../settings/RecommendSettings';
import { TagStore } from './TagStore';
import { LyricInfo, LyricProbe, LYRIC_INSTRUMENTAL, LYRIC_UNKNOWN, LYRIC_VOCAL } from './LyricProbe';
import { albumOfJson, hasTag, tagsOf, DIM_VERSION } from './SongTagger';
import { songKeyOfItem } from '../heart/HeartIdentity';
import { TagMatcher } from './TagVocab';
import { LIBRARY_WORDS, resolveAlias, TagAliasStore, TAG_LIBRARY } from './TagLibrary';
import { explicitLangOf, singerLangOf } from './LangDict';
import { ProfileService } from '../heart/ProfileService';
import { NegativeTags } from './NegativeTags';
import { tagBoostByDims, tagPenaltyByDims } from '../heart/KeywordDims';
import { conditionAdjust, descFallbackMetaWords, parseDescConditions, DescCondition } from '../heart/DescConditions';

const DOMAIN: number = 0x0001;
const TAG: string = 'TagService';
/** 一次 run 最多问多少首（防止第一次建池就烧穿） */
const MAX_PER_RUN: number = 1200;
/**
 * 两次打标的最小间隔。
 *
 * 一次建池会分 5 步增量入库（finishRest 里每步一次 applyLibrary），每次都会调
 * maybeRunTagging —— 不节流的话一轮「换新」能连跑 5 次模型，每次最多 1200 首。
 * 3 分钟足够覆盖一轮建池，又不影响用户手工点「给当前池打标」之外的正常节奏。
 */
const MIN_INTERVAL_MS: number = 180000;
/** 每批多少首 */
const BATCH_SIZE: number = 100;
/** 单轮最多探测多少首歌词（逐首请求，控制时长） */
const LYRIC_PROBE_PER_RUN: number = 250;
/** 探测时间预算：超过就收尾，剩下的下一轮再探（避免建池后卡几分钟） */
const LYRIC_PROBE_BUDGET_MS: number = 90000;

/** 往数组里加标签（已存在就跳过） */
/**
 * 歌名 → 宽松键（去括号、空格、标点、全角）
 *
 * 为什么用歌名而不是「歌名+歌手」：池子分多次增量入库，不同批次的 SongItem
 * 在歌手写法上常差一个空格/斜杠，而歌名基本一致。诊断里 850 条 boosts 只有
 * 312 个键能对上 doc，换成歌名键之后命中率显著提高。
 */
function looseNameOf(name: string): string {
  return name.toLowerCase()
    .replace(/[（(【\[].*?[)）】\]]/g, '')
    .replace(/[\s\u3000\-_—·.,，。:：'\"]/g, '');
}

function pushUnique(list: string[], tag: string): void {
  if (list.indexOf(tag) < 0) {
    list.push(tag);
  }
}

/** 本地规则能直接定性的标签前缀（这些不再问模型） */
function objectiveOnly(tags: string[]): boolean {
  const hasContent: boolean = tags.some((t: string) => {
    return t.startsWith('风格:') || t.startsWith('情绪:') || t.startsWith('场景:');
  });
  return !hasContent;
}

export class TagService {
  private static instance: TagService | null = null;

  static getInstance(): TagService {
    if (TagService.instance === null) {
      TagService.instance = new TagService();
    }
    return TagService.instance;
  }

  private running: boolean = false;
  /**
   * 上次打标结束时间（节流用）
   *
   * 持久化在设置里：之前只存内存，**每次冷启动都会归零 → 节流失效**，
   * 于是「打开 App」就等于「又打一轮标」，用户没点换新也会看到云端请求。
   */
  private lastFinishedAt: number = RecommendSettings.getInstance().getTagLastRunAt();
  /** 本轮打标的原因（写进云端请求记录） */
  private tagReason: string = '自动';
  private lastMsg: string = '';
  private lastCount: number = 0;
  private lastMs: number = 0;

  /** 距上次打标结束是否太近；返回空串表示可以跑，否则返回原因 */
  throttleReason(): string {
    if (this.lastFinishedAt === 0) {
      return '';
    }
    const gap: number = Date.now() - this.lastFinishedAt;
    // 间隔可在设置里改（60/180/360/720 秒），改小就意味着更频繁地花 token
    const interval: number = RecommendSettings.getInstance().getTagIntervalSec() * 1000;
    if (gap >= interval) {
      return '';
    }
    return `距上次打标 ${Math.round(gap / 1000)} 秒（最短间隔 ${Math.round(interval / 1000)} 秒）`;
  }

  isRunning(): boolean {
    return this.running;
  }

  status(): string {
    return this.lastMsg;
  }

  lastTagged(): number {
    return this.lastCount;
  }

  lastCostMs(): number {
    return this.lastMs;
  }

  /**
   * 跑一轮打标
   *
   * @param items 候选池（建池后的全量）
   *
   * @param onDone 拿到「songKey（歌名+歌手归一）→ 标签加权 0~1」的回调
   *
   * 为什么用 songKey 而不是 SongItem.id：池子从缓存恢复时，同一首歌的 id 可能和
   * 引擎库里那份对不上（缓存存的是 key），用 id 当键会有一半回填不上（实测 418/871）。
   */
  async run(items: SongItem[], profile: TagMatcher | null,
    onDone: (boosts: Map<string, number>) => void): Promise<void> {
    const settings = RecommendSettings.getInstance();
    if (!settings.isTagMode() || this.running) {
      return;
    }
    this.running = true;
    const startedAt: number = Date.now();
    const store: TagStore = TagStore.getInstance();
    try {
      // ---- ① 本地标记 + 初筛 ----
      const pending: SongItem[] = [];
      let ruleHits: number = 0;
      /*
       * 第一步：**整池**都过一遍规则（免费、毫秒级）。
       *
       * 之前把「规则标注」和「攒待问列表」写在同一个循环里，循环又在 pending 满
       * 300 时 break —— 结果池子 618 首只有 300 首拿到规则标签，剩下 318 首
       * 连「版本/语种」都没有。规则是免费的，没理由跟着模型额度一起被截断。
       */
      for (const item of items) {
        if (store.has(item.name, item.singer)) {
          continue;
        }
        const album: string = albumOfJson(item.musicInfoJson);
        const rule: string[] = tagsOf(item.name, item.singer, album, item.interval);
        store.put(item.name, item.singer, rule, 'rule');
        ruleHits += 1;
      }
      /*
       * 第二步：歌词探测（免费，逐首；命中缓存的直接跳过）
       *
       * 顺序上把「名字像纯音乐」的排前面（伴奏/纯音乐/钢琴/吉他/Instrumental…）：
       * 这些是最需要验证判据的一批，先探它们，一轮就能看出准不准。
       */
      const probeQueue: SongItem[] = [];
      for (const item of items) {
        if (LyricProbe.getInstance().hasProbe(item)) {
          continue;
        }
        probeQueue.push(item);
      }
      probeQueue.sort((a: SongItem, b: SongItem) => {
        const sa: number = this.instrumentalHint(a.name + a.singer) ? 1 : 0;
        const sb: number = this.instrumentalHint(b.name + b.singer) ? 1 : 0;
        return sb - sa;
      });
      // 纯音乐直接定性，语种/片段顺手补上；确认纯音乐的**不再送模型**
      if (settings.isLyricProbe()) {
        /*
         * 探测放到后台跑：它只产出「语种 / 纯音乐」，不影响本轮的风格/情绪打标。
         * 之前是 await 串行，250 首平台语种要 67 秒，把建池后的等待拖到 105 秒；
         * 改成不等待后，打标 34 秒就结束，探测在后台继续补（结果下一轮生效）。
         */
        void this.runProbe(probeQueue, store);
      }

      // 第三步：挑出「还缺风格/情绪」的，送去问模型（有上限，防一次烧穿）
      const seenKeys: Set<string> = new Set<string>();
      let skippedAsked: number = 0;
      for (const item of items) {
        // 宽松查表：标签是按归一 key 存的，歌名差个括号/空格就会 miss → 每轮重复打标
        const tags: string[] = store.getLoose(item.name, item.singer);
        /*
         * 只有「客观标签」的歌会被反复送模型 —— 但模型可能也只给出客观词（比如
         * 只判了纯音乐），于是下一轮又被当成「缺风格/情绪」再问一次，无限循环。
         * 实测：同一批 68 首在 26 分钟里被问了 5 次，prompt 完全一样。
         *
         * 所以：已经由模型打过（src=llm）的歌不再重复送，哪怕它仍然只有客观标签。
         */
        const tagSrc: string = store.srcOf(item.name, item.singer);
        if (tags.length > 0 && objectiveOnly(tags) && (tagSrc === 'llm' || tagSrc === 'llm2')) {
          skippedAsked += 1;
          continue;
        }
        if (tags.length === 0 || objectiveOnly(tags)) {
          const key: string = songKeyOfItem(item);
          if (seenKeys.has(key)) {
            continue;
          }
          seenKeys.add(key);
          if (hasTag(tags, DIM_VERSION, '伴奏')) {
            continue;
          }
          // 歌词已确认是纯音乐：不再花模型的钱问情绪（模型对纯音乐常给「伤感」这类没依据的词）
          if (hasTag(tags, '风格', '纯音乐')) {
            continue;
          }
          pending.push(item);
          if (pending.length >= MAX_PER_RUN) {
            break;
          }
        }
      }
      this.tagReason = `池子 ${items.length} 首，缺风格/情绪 ${pending.length} 首`;
      hilog.info(DOMAIN, TAG, '初筛：池子 %{public}d 首，规则标注 %{public}d，送模型 %{public}d（已问过跳过 %{public}d）',
        items.length, ruleHits, pending.length, skippedAsked);
      if (pending.length === 0) {
        return;
      }

      /** 本轮遇到的库外词（去重） */
      const unknownWords: Set<string> = new Set<string>();
      // ---- ② 批量问模型 ----
      let asked: number = 0;
      if (pending.length > 0) {
        const cfg: CloudKeywordConfig = new CloudKeywordConfig();
        cfg.baseUrl = settings.getAiCloudBase();
        cfg.apiKey = settings.getAiCloudKey();
        cfg.model = settings.getAiCloudModel();
        if (cfg.apiKey.trim().length === 0) {
          hilog.warn(DOMAIN, TAG, '云端未配置 key，跳过模型打标（只用规则标签）');
        } else {
          const want: number = settings.getTagCount();
          for (let start = 0; start < pending.length; start += BATCH_SIZE) {
            const batch: SongItem[] = pending.slice(start, start + BATCH_SIZE);
            const tags: string[][] = await this.askModel(cfg, batch, want);
            for (let i = 0; i < batch.length && i < tags.length; i++) {
              if (tags[i].length === 0) {
                continue;
              }
              // 归一：库外词先记下来，按开关送云端映射
              const normalized: string[] = this.normalizeTags(tags[i], unknownWords);
              store.put(batch[i].name, batch[i].singer, normalized, 'llm');
              asked += 1;
            }
            hilog.info(DOMAIN, TAG, '批 %{public}d：%{public}d 首，已打标 %{public}d',
              start / BATCH_SIZE + 1, batch.length, asked);
            // 批间隔：避免把免费额度打成 429
            if (start + BATCH_SIZE < pending.length) {
              await this.sleep(600);
            }
          }
        }
      }

      // 库外标签 → 云端算相似度并入库（开关控制）
      if (settings.isTagCloudNorm() && unknownWords.size > 0) {
        const cfgNorm: CloudKeywordConfig = new CloudKeywordConfig();
        cfgNorm.baseUrl = settings.getAiCloudBase();
        cfgNorm.apiKey = settings.getAiCloudKey();
        cfgNorm.model = settings.getAiCloudModel();
        await this.mapUnknownToLibrary(cfgNorm, unknownWords);
      }

      // ---- ③ 产出加权：把标签与「画像关键词」的重叠度算成 0~1 ----
      const boosts: Map<string, number> = new Map<string, number>();
      /*
       * 画像标签表：由 HeartRadio 用「你收藏的歌」的标签统计出来（比 8 个召回词宽得多）。
       * 为空时退回旧口径 —— 拿 8 个召回关键词当画像，保证不会因为没收藏就没加权。
       */
      let matcher: TagMatcher | null = profile;
      if (matcher === null || matcher.isEmpty()) {
        const fallback: Map<string, number> = new Map<string, number>();
        for (const word of ProfileService.getInstance().keywordState().user) {
          fallback.set(word, 1);
        }
        matcher = TagMatcher.fromCounts(fallback);
      }
      if (matcher.count() > 0) {
        hilog.info(DOMAIN, TAG, '画像标签表：%{public}d 个，Top %{public}s',
          matcher.count(), matcher.top(6).join('、'));
      }
      const negativeStore: NegativeTags = NegativeTags.getInstance();
      negativeStore.reevaluate(Date.now());
      const explicitNegatives: string[] = negativeStore.explicitList();
      const autoNegatives: string[] = negativeStore.autoList();
      const kwState = ProfileService.getInstance().keywordState();
      const metaWords: string[] = descFallbackMetaWords(ProfileService.getInstance().description());
      const conditions: DescCondition[] = parseDescConditions(ProfileService.getInstance().description());
      for (const item of items) {
        const tags: string[] = store.getLoose(item.name, item.singer);
        if (tags.length === 0) {
          continue;
        }
        let score: number = matcher.boostOf(tags);
        const kwBoost: number = tagBoostByDims(tags, kwState.user, metaWords);
        if (kwBoost > score) {
          score = kwBoost;
        }
        const condBoost: number = conditionAdjust(tags, conditions);
        if (condBoost !== 0) {
          score = Math.max(0, score + condBoost);
        }
        let penalty: number = 0;
        if (explicitNegatives.length > 0) {
          penalty += tagPenaltyByDims(tags, explicitNegatives);
        }
        if (autoNegatives.length > 0) {
          penalty += 0.5 * tagPenaltyByDims(tags, autoNegatives);
        }
        if (penalty > 0) {
          score = Math.max(0, score - penalty);
        }
        boosts.set(looseNameOf(item.name), score);
      }

      this.lastCount = asked;
      this.lastMs = Date.now() - startedAt;
      this.lastMsg = `规则 ${ruleHits} 首｜模型 ${asked} 首｜用时 ${this.lastMs}ms｜缓存 ${store.size()} 首`;
      hilog.info(DOMAIN, TAG, '完成：%{public}s', this.lastMsg);
      onDone(boosts);
    } catch (e) {
      this.lastMsg = '打标失败：' + String(e);
      hilog.warn(DOMAIN, TAG, '打标失败：%{public}s', String(e));
    } finally {
      this.running = false;
      this.lastFinishedAt = Date.now();
      RecommendSettings.getInstance().setTagLastRunAt(this.lastFinishedAt);
    }
  }

  /**
   * 标签归一：库里有的直接过，别名映射，剩下的记为 unknown
   *
   * 例：`风格:华语流行` → `风格:流行`（人工别名）
   *     `情绪:伤感情歌` → `情绪:伤感`
   *     `风格:赛博朋克`  → 库外，暂存，等待云端映射
   */
  private normalizeTags(tags: string[], unknown: Set<string>): string[] {
    const out: string[] = [];
    const alias: TagAliasStore = TagAliasStore.getInstance();
    for (const raw of tags) {
      const cut: number = raw.indexOf(':');
      const dim: string = cut > 0 ? raw.substring(0, cut) : '';
      const word: string = cut > 0 ? raw.substring(cut + 1) : raw;
      if (LIBRARY_WORDS.has(word)) {
        pushUnique(out, dim.length > 0 ? dim + ':' + word : word);
        continue;
      }
      const byAlias: string = resolveAlias(word);
      if (byAlias.length > 0) {
        pushUnique(out, dim.length > 0 ? dim + ':' + byAlias : byAlias);
        continue;
      }
      const learned: string = alias.get(word);
      if (learned.length > 0) {
        pushUnique(out, dim.length > 0 ? dim + ':' + learned : learned);
        continue;
      }
      // 库外：先原样留着（不影响展示），并记下来等云端映射
      unknown.add(word);
      pushUnique(out, raw);
    }
    return out;
  }

  /**
   * 库外标签 → 云端映射到标准词表
   *
   * 只问一次（一批最多 40 个词），返回 JSON `{"原词":"标准词"}`；
   * 结果写进 TagAliasStore（tag_alias.json），下次直接命中，不再花钱。
   */
  private async mapUnknownToLibrary(cfg: CloudKeywordConfig, unknown: Set<string>): Promise<void> {
    if (cfg.apiKey.trim().length === 0) {
      return;
    }
    const words: string[] = [];
    unknown.forEach((w: string) => {
      words.push(w);
    });
    const batch: string[] = words.slice(0, 40);
    const lib: string[] = [];
    for (const entry of TAG_LIBRARY) {
      lib.push(entry.word);
    }
    const prompt: string =
      '把下面这些「非标准音乐标签」映射到标准词表里最接近的一个词。\n'
        + '标准词表：' + lib.join('、') + '\n'
        + '待映射：' + batch.join('、') + '\n'
        + '要求：含义真的接近才映射；不接近就输出空串。只输出 JSON 对象，不要解释：\n'
        + '{"原词":"标准词"}';
    try {
      const text: string = await cloudChat(cfg, prompt, '库外归一', `库外词 ${batch.length} 个`);
      const start: number = text.indexOf('{');
      const end: number = text.lastIndexOf('}');
      if (start < 0 || end <= start) {
        return;
      }
      const obj: Record<string, Object> = JSON.parse(text.substring(start, end + 1)) as Record<string, Object>;
      let learned: number = 0;
      for (const raw of batch) {
        const mapped: Object | undefined = obj[raw];
        if (mapped === undefined) {
          continue;
        }
        const word: string = String(mapped).trim();
        if (word.length > 0 && LIBRARY_WORDS.has(word)) {
          TagAliasStore.getInstance().put(raw, word);
          learned += 1;
        }
      }
      hilog.info(DOMAIN, TAG, '云端归一：%{public}d 个库外词，学到 %{public}d 条别名', batch.length, learned);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '云端归一失败：%{public}s', String(e));
    }
  }

      /** 名字里有没有「像纯音乐」的线索（只用于探测排序，不当作判据） */
  private instrumentalHint(text: string): boolean {
    const lower: string = text.toLowerCase();
    const words: string[] = ['纯音乐', '伴奏', '钢琴', '吉他', '古筝', '轻音乐',
      'instrumental', 'karaoke', 'bgm', 'ost', 'piano', 'guitar'];
    for (const w of words) {
      if (lower.indexOf(w) >= 0) {
        return true;
      }
    }
    return false;
  }

  /**
   * 后台探测：语种 / 纯音乐（不阻塞打标）
   *
   * 先问平台语种（QQ language）——拿到就直接定性，不再拉歌词；
   * 拿不到才回落到歌词探测（占位词判纯音乐 / 字符判语种）。
   */
  private async runProbe(queue: SongItem[], store: TagStore): Promise<void> {
    const settings: RecommendSettings = RecommendSettings.getInstance();
    try {
      let probed: number = 0;
      let instruments: number = 0;
      const startedAt: number = Date.now();
      for (const item of queue) {
        if (probed >= LYRIC_PROBE_PER_RUN) {
          break;
        }
        if (Date.now() - startedAt > LYRIC_PROBE_BUDGET_MS) {
          hilog.info(DOMAIN, TAG, '探测时间到（%{public}dms），已处理 %{public}d 首，剩余下一轮继续',
            Date.now() - startedAt, probed);
          break;
        }
        const tags: string[] = store.getLoose(item.name, item.singer);
        let platLang: string = '';
        if (settings.isPlatformLang()) {
          platLang = await LyricProbe.getInstance().platformLangOf(item);
        }
        const info: LyricInfo = platLang.length > 0
          ? LyricProbe.getInstance().fromPlatform(item, platLang)
          : await LyricProbe.getInstance().probe(item);
        if (info.cls === LYRIC_UNKNOWN) {
          continue;
        }
        probed += 1;
        const merged: string[] = tags.slice();
        if (info.cls === LYRIC_INSTRUMENTAL || platLang === '纯音乐') {
          instruments += 1;
          pushUnique(merged, '风格:纯音乐');
          pushUnique(merged, '语种:纯音乐');
        } else if (info.cls === LYRIC_VOCAL && settings.isLyricLang()) {
          const explicit: string = explicitLangOf(item.name + ' ' + albumOfJson(item.musicInfoJson));
          const bySinger: string = singerLangOf(item.singer);
          let finalLang: string = '';
          if (explicit.length > 0) {
            finalLang = explicit;
          } else if (platLang.length > 0) {
            finalLang = platLang;
          } else if (info.lang.length > 0) {
            finalLang = info.lang;
          } else if (bySinger.length > 0) {
            finalLang = bySinger;
          }
          const kept: string[] = merged.filter((tag: string) => !tag.startsWith('语种:'));
          merged.length = 0;
          for (const tag of kept) {
            merged.push(tag);
          }
          if (finalLang.length > 0) {
            pushUnique(merged, '语种:' + finalLang);
          }
        }
        store.put(item.name, item.singer, merged, 'lyric');
      }
      hilog.info(DOMAIN, TAG, '歌词探测：处理 %{public}d 首，其中纯音乐 %{public}d 首', probed, instruments);
      hilog.info(DOMAIN, TAG, '探测明细：%{public}s', LyricProbe.getInstance().probeStats());
      LyricProbe.getInstance().resetStats();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '后台探测失败：%{public}s', String(e));
    }
  }

  /**
   * 按勾选的维度拼提示词
   *
   * 每个维度给一批示例词（来自标签库），模型照着选，输出才集中。
   */
  private buildTagPrompt(want: number): string {
    const dims: string[] = RecommendSettings.getInstance().getTagDims();
    let text: string = '你是音乐标签标注器。为下面每首歌单独判断，输出 ' + want + ' 个以内最贴切的中文标签。\n';
    text += '可用维度：\n';
    for (const dim of dims) {
      const words: string[] = this.sampleWordsOf(dim, 12);
      if (words.length === 0) {
        continue;
      }
      text += '- ' + dim + '：' + words.join('/') + '\n';
    }
    text += '每首歌必须独立判断，禁止复用其他歌的标签；不确定的维度宁可不给。\n';
    text += '只输出 JSON 数组，不要解释、不要代码块：\n';
    text += '[{"i":0,"tags":["古风","伤感"]}, ...]';
    return text;
  }

  /** 从标签库里取某个维度的示例词（最多 n 个） */
  private sampleWordsOf(dim: string, n: number): string[] {
    const words: string[] = [];
    for (const entry of TAG_LIBRARY) {
      if (entry.dim !== dim) {
        continue;
      }
      if (words.indexOf(entry.word) >= 0) {
        continue;
      }
      words.push(entry.word);
      if (words.length >= n) {
        break;
      }
    }
    return words;
  }

  /** 问一批：返回与入参同序的标签数组（失败的给空数组） */
  private async askModel(cfg: CloudKeywordConfig, batch: SongItem[], want: number): Promise<string[][]> {
    const lines: string[] = [];
    for (let i = 0; i < batch.length; i++) {
      lines.push(`${i}. ${batch[i].name} - ${batch[i].singer}`);
    }
    /*
     * 提示词按「设置里勾选的维度」动态拼。
     *
     * 以前写死风格/情绪/场景三类，用户在「标签维度」里勾了别的也不生效。
     * 现在勾什么就写什么：维度越多标签越丰富，但输出 token（=费用）也越高。
     */
    const prompt: string = this.buildTagPrompt(want) + '\n歌曲列表：\n' + lines.join('\n');
    let text: string = '';
    try {
      text = await cloudChat(cfg, prompt, '打标', this.tagReason);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '请求失败：%{public}s', String(e));
      return [];
    }
    return this.parse(text, batch.length);
  }

  /** 解析模型返回，容错：截断的尾项丢掉 */
  private parse(text: string, n: number): string[][] {
    const out: string[][] = [];
    for (let i = 0; i < n; i++) {
      out.push([]);
    }
    const start: number = text.indexOf('[');
    const end: number = text.lastIndexOf(']');
    const body: string = start >= 0 && end > start ? text.substring(start, end + 1) : text;
    try {
      const arr: Object[] = JSON.parse(body) as Object[];
      for (const raw of arr) {
        const item: Record<string, Object> = raw as Record<string, Object>;
        const idxObj: Object | undefined = item['i'];
        const tagsObj: Object | undefined = item['tags'];
        if (idxObj === undefined || tagsObj === undefined) {
          continue;
        }
        const idx: number = Number(idxObj);
        if (idx < 0 || idx >= n) {
          continue;
        }
        const list: Object[] = tagsObj as Object[];
        const tags: string[] = [];
        for (const t of list) {
          tags.push(String(t));
        }
        out[idx] = tags;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '结果解析失败（保留已解析部分）');
    }
    return out;
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }
}
