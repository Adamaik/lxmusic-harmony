/**
 * 关键词来源（心动模式的召回词）
 *
 * 三条路，界面上可自由切换（见 RecommendSettings 里的 aiKeywordMode）：
 *
 *   off     关闭，用原来的本地切词（歌名双字词）
 *   local   本地词表：从**歌单名 / 榜单名 / 艺人名**里抽词（不联网、零成本）
 *   device  端侧问答模型（系统自带 localChatModel，需要设备装了模型）
 *   cloud   云端 OpenAI 兼容接口（自己填 base_url / api_key / model）
 *
 * 为什么优先推荐 local：
 *   原来召回用的词是从歌名切的（「琵琶」「你的」「琶曲」），基本是碎片；
 *   而召回时看到的歌单名信息量高得多 ——
 *     「影视剧里的中国风对唱」「宅家枯燥？静享民谣式情调」「电子梦境，让Drop点燃灵魂」
 *   这些名字本身就是风格 / 场景标签，拿来当搜索词比歌名碎片强，而且不花钱。
 */

const DOMAIN: number = 0x0001;
const TAG: string = 'KeywordSource';

/** 歌单名里常见的分隔符：把它们当断词点 */
const NAME_SEPARATORS: string[] = ['｜', '|', '丨', '/', '·', '・', '：', ':', '-', '—', '、', '，', ',', ' ', '　', '《', '》', '「', '」', '（', '）'];

/** 没信息量的词：抽标签时要挡掉 */
const STOP_WORDS: string[] = [
  '的歌', '我们', '你们', '他们', '一个', '什么', '怎么', '没有', '就是', '可以',
  '这个', '那个', '不是', '时候', '因为', '所以', '如果', '还是', '真的', '一样',
  '歌单', '精选', '推荐', '合集', '必听', '好听', '一下', '这些', '那些', '以及',
  '第一', '第二', '第三', '最新', '热门', '经典', '珍藏', '循环', '单曲', '版'
];

/** 明显不是风格 / 场景的中缀词 */
const NOISE_WORDS: string[] = ['里的', '中的', '让你', '带你', '听完', '听了', '适合'];

/** 抽出来的标签最多留这么多（再多也只是噪声） */
export const LOCAL_TAG_LIMIT: number = 60;

/** 把一批歌单名 / 榜单名切成候选标签 */
export function extractTags(names: string[], limit: number = LOCAL_TAG_LIMIT): string[] {
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  for (const name of names) {
    if (name.length === 0) {
      continue;
    }
    let text: string = name;
    for (const sep of NAME_SEPARATORS) {
      text = text.split(sep).join(' ');
    }
    for (const raw of text.split(' ')) {
      const word: string = raw.trim();
      if (word.length < 2 || word.length > 10) {
        continue;
      }
      if (!isUseful(word)) {
        continue;
      }
      if (seen.has(word)) {
        continue;
      }
      seen.add(word);
      out.push(word);
      if (out.length >= limit) {
        return out;
      }
    }
  }
  return out;
}

/** 过滤：停用词、纯数字、无汉字的 */
function isUseful(word: string): boolean {
  if (STOP_WORDS.includes(word)) {
    return false;
  }
  for (const noise of NOISE_WORDS) {
    if (word.indexOf(noise) >= 0) {
      return false;
    }
  }
  if (/^[0-9]+$/.test(word)) {
    return false;
  }
  return /[\u4e00-\u9fa5]/.test(word);
}

/**
 * local 模式的最终关键词：**歌单标签优先**，再用流派、艺人名补齐
 *
 * 为什么标签在前：标签是「风格 / 场景」，能召回画像之外的新歌；
 * 艺人名召回的永远是这个人的歌，属于「已经听过的」。
 * 但艺人名也不能丢 —— 刚冷启动时 poolTags 还是空的。
 */
export function localKeywords(artists: string[], genres: string[], tags: string[],
  limit: number): string[] {
  const out: string[] = [];
  const seen: Set<string> = new Set<string>();
  for (const group of [tags, genres, artists]) {
    for (const word of group) {
      const w: string = normalizeKeyword(word);
      if (w.length < 2 || seen.has(w)) {
        continue;
      }
      seen.add(w);
      out.push(w);
      if (out.length >= limit) {
        return out;
      }
    }
  }
  return out;
}

/** 统一清洗：去引号、书名号、首尾空白 */
function normalizeKeyword(word: string): string {
  let w: string = word.trim();
  w = w.replace(/[「」『』《》"']/g, '');
  return w.trim();
}
