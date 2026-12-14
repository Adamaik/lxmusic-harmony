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
 *   4. 问「风格 / 情绪 / 语种 / 年代 / 速度 / 场景」，标签个数由设置决定（2~6）
 *   5. 失败不阻塞建池：任何一步抛错都只记日志，返回已拿到的部分
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SongItem } from '../player/PlaySession';
import { cloudChat, CloudKeywordConfig } from '../ai/CloudKeywords';
import { RecommendSettings } from '../settings/RecommendSettings';
import { ProfileService } from '../heart/ProfileService';
import { TagStore } from './TagStore';
import { albumOfJson, hasTag, tagsOf, DIM_VERSION } from './SongTagger';
import { normalizeTag, tagBoostByDims, tagPenaltyByDims } from '../heart/KeywordDims';
import { NegativeTags } from './NegativeTags';

const DOMAIN: number = 0x0001;
const TAG: string = 'TagService';
/** 一次 run 最多问多少首（防止第一次建池就烧穿） */
const MAX_PER_RUN: number = 1200;
/** 每批多少首 */
const BATCH_SIZE: number = 100;

function tagDimOf(tag: string): string {
  const colon: number = tag.indexOf(':');
  return colon > 0 ? tag.substring(0, colon) : '';
}

/** 新模型标签扩展/替换同维度旧标签；版本/时长等规则标签保留 */
function mergeTags(oldTags: string[], freshTags: string[]): string[] {
  const freshDims: Set<string> = new Set<string>();
  for (const tag of freshTags) {
    const dim: string = tagDimOf(tag);
    if (dim.length > 0) {
      freshDims.add(dim);
    }
  }
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  for (const raw of oldTags) {
    const tag: string = normalizeTag(raw);
    const dim: string = tagDimOf(tag);
    if (dim.length > 0 && freshDims.has(dim)) {
      continue;
    }
    if (tag.length > 0 && !seen.has(tag)) {
      seen.add(tag);
      out.push(tag);
    }
  }
  for (const tag of freshTags) {
    if (tag.length > 0 && !seen.has(tag)) {
      seen.add(tag);
      out.push(tag);
    }
  }
  return out;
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
  private lastMsg: string = '';
  private lastCount: number = 0;
  private lastMs: number = 0;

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
   * @param onDone 拿到「歌 id → 标签加权 0~1」的回调；引擎据此重排
   */
  async run(items: SongItem[], onDone: (boosts: Map<string, number>) => void): Promise<void> {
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
      // 第二步：规则标签之外还要做一次「扩维」模型打标（新增语言/年代/速度），
      // src 为 llm2 才表示已经扩过维；老的 llm 行会重问一次。
      for (const item of items) {
        const tags: string[] = store.get(item.name, item.singer);
        if (tags.length === 0 || store.srcOf(item.name, item.singer) !== 'llm2') {
          if (hasTag(tags, DIM_VERSION, '伴奏')) {
            continue;
          }
          pending.push(item);
          if (pending.length >= MAX_PER_RUN) {
            break;
          }
        }
      }
      hilog.info(DOMAIN, TAG, '初筛：池子 %{public}d 首，规则标注 %{public}d，送模型 %{public}d',
        items.length, ruleHits, pending.length);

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
          // 语义层至少需要 风格/情绪/语种/年代/速度 五个维度；旧设置小于 5 时不再截断。
          const want: number = Math.max(settings.getTagCount(), 5);
          for (let start = 0; start < pending.length; start += BATCH_SIZE) {
            const batch: SongItem[] = pending.slice(start, start + BATCH_SIZE);
            const tags: string[][] = await this.askModel(cfg, batch, want);
            for (let i = 0; i < batch.length && i < tags.length; i++) {
              if (tags[i].length === 0) {
                continue;
              }
              const oldTags: string[] = store.get(batch[i].name, batch[i].singer);
              store.put(batch[i].name, batch[i].singer, mergeTags(oldTags, tags[i]), 'llm2');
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

      // ---- ③ 产出加权：把标签与「画像关键词」的重叠度算成 0~1 ----
      const boosts: Map<string, number> = new Map<string, number>();
      // 关键词只从画像里读（画像的唯一写者是 ProfileService）；标签服务只读不写
      const profileTags: string[] = ProfileService.getInstance().keywordState().user;
      for (const item of items) {
        const tags: string[] = store.get(item.name, item.singer);
        if (tags.length === 0) {
          continue;
        }
        boosts.set(item.id, this.boostOf(tags, profileTags));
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
    }
  }

  /**
   * 标签 → 加权
   *
   * 维度独立计分：命中 2 个维度就算满值（0~0.9）。
   * 自述只补关键词没覆盖到的维度，权重减半；负向偏好按维度扣分。
   */
  private boostOf(tags: string[], profileTags: string[]): number {
    const desc: string = ProfileService.getInstance().description();
    const positive: number = tagBoostByDims(tags, profileTags, desc.length > 0 ? [desc] : []);
    const negative: number = tagPenaltyByDims(tags, NegativeTags.getInstance().list());
    return Math.max(-0.9, Math.min(0.9, positive - negative));
  }

  /** 问一批：返回与入参同序的标签数组（失败的给空数组） */
  private async askModel(cfg: CloudKeywordConfig, batch: SongItem[], want: number): Promise<string[][]> {
    const lines: string[] = [];
    for (let i = 0; i < batch.length; i++) {
      lines.push(`${i}. ${batch[i].name} - ${batch[i].singer}`);
    }
    const prompt: string =
      '你是音乐标签标注器。为下面每首歌单独判断，输出最多 ' + want + ' 个最贴切的中文标签。\n'
        + '每条标签必须带维度前缀。可用维度：\n'
        + '风格（流行/古风/国风/港乐/电子/说唱/民谣/摇滚/爵士/纯音乐/ACG/儿歌/戏曲/民乐/影视原声/情歌）、\n'
        + '情绪（治愈/伤感/燃/安静/思念/快乐/孤独/热血/励志/悬疑/怀旧/柔情/空灵/抒情/清冷）、\n'
        + '语种（华语/粤语/欧美/日语/韩语/纯音乐）、年代（70年代/80年代/90年代/00年代/10年代/经典）、\n'
        + '速度（慢/中/快）、场景（夜晚/清晨/通勤/运动/睡前/雨天/咖啡/旅行/独处）。\n'
        + '优先级：风格、情绪、语种、年代、速度；每个维度最多 1 个，不确定的维度不要编。\n'
        + '只输出 JSON 数组，不要解释、不要代码块：\n'
        + '[{"i":0,"tags":["风格:古风","情绪:伤感","语种:粤语","年代:90年代","速度:慢"]}, ...]\n\n'
        + '歌曲列表：\n' + lines.join('\n');
    let text: string = '';
    try {
      text = await cloudChat(cfg, prompt, 'tagging');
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
          const normalized: string = normalizeTag(String(t));
          if (normalized.length > 0) {
            tags.push(normalized);
          }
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
