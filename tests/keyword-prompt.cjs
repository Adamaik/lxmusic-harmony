/**
 * 建池关键词回归：长期/近期口径、维度统计、艺人权重、重复歌名、自述冲突、
 * 受控维度单词、结构化逐词元数据、伪复合词拦截、负向排除与本地命中校验。
 * 跑法：node tests/keyword-prompt.cjs
 */

const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

const TS_CANDIDATES = [
  process.env.DEVECO_TS,
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
];
const tsPath = TS_CANDIDATES.find((candidate) => candidate && fs.existsSync(candidate));
if (!tsPath) {
  throw new Error('找不到 DevEco 自带的 typescript（可用 DEVECO_TS 指定路径）');
}
const ts = require(tsPath);

const etsCache = {};
function loadEts(file) {
  const full = path.resolve(file);
  if (etsCache[full]) return etsCache[full];
  const source = fs.readFileSync(full, 'utf8');
  const js = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  }).outputText;
  const mod = { exports: {} };
  etsCache[full] = mod.exports;
  new Function('module', 'exports', 'require', js)(mod, mod.exports, (req) => {
    const target = path.resolve(path.dirname(full), req.endsWith('.ets') ? req : req + '.ets');
    return loadEts(target);
  });
  return mod.exports;
}
const kp = loadEts('entry/src/main/ets/core/ai/KeywordPrompt.ets');
const idv = loadEts('entry/src/main/ets/core/tag/TagIdVocab.ets');

function play(name, singer, tags) {
  return new kp.KeywordPlay(0, name, singer, tags);
}
const TAG = {
  guFeng: ['风格:古风', '情绪:伤感', '语种:华语', '场景:夜晚', '速度:慢歌', '年代:10年代'],
  yue: ['风格:港乐', '情绪:伤感', '语种:粤语', '场景:夜晚', '速度:中速', '年代:00年代'],
  huaiJiu: ['风格:流行', '情绪:怀旧', '语种:华语', '场景:通勤', '速度:中速', '年代:00年代'],
  qian: ['风格:流行', '情绪:思念', '语种:粤语', '场景:独处', '速度:慢歌', '年代:90年代'],
};
const plays = [
  play('山鬼', '周深', TAG.guFeng),
  play('山鬼 (Live)', '周深', TAG.guFeng),
  play('山鬼', '周深', TAG.guFeng),
  play('富士山下', '陈奕迅', TAG.yue),
  play('红玫瑰', '陈奕迅', TAG.yue),
  play('晴天', '周杰伦', TAG.huaiJiu),
  play('夜曲', '周杰伦', TAG.huaiJiu),
  play('遥远的她', '张学友', TAG.qian),
];
const summary = kp.summarizeKeywordProfile(plays, 4, '', '播放次数');
const specWords = new Set();
for (const spec of kp.KEYWORD_DIM_SPECS) {
  for (const word of spec.words) specWords.add(word);
}

// ---- 统计口径：长期=全部，近期=最近 N 条，近期严格是长期子集 ----
assert.equal(summary.longPlays, 8);
assert.equal(summary.recentPlays, 4);
assert(summary.recentPlays <= summary.longPlays);
for (const dp of summary.dims) {
  const longMap = new Map(dp.longWords.map((s) => [s.word, s.count]));
  for (const st of dp.recentWords) {
    assert(st.count <= (longMap.get(st.word) || 0),
      `${dp.dim}:${st.word} 近期次数不能大于长期次数`);
  }
  assert(dp.recentTagged <= dp.longTagged);
}
const styleDim = summary.dims.find((d) => d.dim === '风格');
assert.equal(styleDim.longWords.find((s) => s.word === '古风').count, 3);
for (const dim of ['语种', '风格', '情绪', '场景', '速度', '年代']) {
  assert(summary.dims.find((d) => d.dim === dim).longWords.length > 0, '维度统计缺失：' + dim);
}

// ---- 艺人权重/角色、重复歌名归并计频 ----
const zhou = summary.artists.find((a) => a.name === '周深');
assert(zhou);
assert.equal(zhou.plays, 3);
assert.equal(zhou.recentPlays, 3);
assert(zhou.role.includes('语种:华语'));
assert.equal(summary.titles[0].name, '山鬼');
assert.equal(summary.titles[0].count, 3);

// ---- 自述冲突：自述提到但行为 <5% 时标出 ----
const conflictPlays = [];
for (let i = 0; i < 29; i++) {
  conflictPlays.push(play('歌' + i, '甲', ['风格:古风', '语种:华语', '情绪:怀旧']));
}
conflictPlays.push(play('唯一粤语', '乙', ['风格:古风', '语种:粤语', '情绪:怀旧']));
const conflictSummary = kp.summarizeKeywordProfile(conflictPlays, 0, '我喜欢古风和粤语');
const yueConflict = conflictSummary.conflicts.find((c) => c.term === '粤语');
assert(yueConflict, '自述里的粤语没有被标记为冲突');
assert.equal(yueConflict.count, 1);
assert(yueConflict.share < 0.05);
assert(yueConflict.text.includes('低于 5%'));
assert(!conflictSummary.conflicts.some((c) => c.term === '古风'));

// ---- 固定 system 词表 + 压缩 user 画像，近期/自述有数据才自动启用 ----
const systemPrompt = kp.buildKeywordSystemPrompt();
assert(systemPrompt.includes('词表版本:' + idv.TAG_ID_VOCAB_VERSION));
assert(systemPrompt.includes('语种 61粤语'));
assert(systemPrompt.includes('风格 1古风 2流行 4民谣'));
assert(systemPrompt.includes('年代 90:50年代'));
assert(systemPrompt.includes('共6-8个ID'));
assert(systemPrompt.includes('[1,3,5]'));
assert(systemPrompt.includes('有候选时只从候选ID里选'));

const longOnly = kp.summarizeKeywordProfile(plays, 0, '', '播放次数');
const longPrompt = kp.buildKeywordPrompt(longOnly);
assert(longPrompt.includes('长期Top:'));
assert(longPrompt.includes('×'));
assert(!longPrompt.includes('近期增量:'));
assert(!longPrompt.includes('代表曲目'));
assert(longPrompt.includes('艺人锚点:'));
assert(longPrompt.includes('候选:'));
assert(longPrompt.includes('任务:从候选ID中选6-8个'));
assert(!longPrompt.includes('受控词表'), '词表只应放在 system 提示词里');

const prompt = kp.buildKeywordPrompt(summary);
assert(prompt.includes('近期增量:'));
assert(prompt.includes('长期Top:'));
const descPrompt = kp.buildKeywordPrompt(kp.summarizeKeywordProfile(plays, 0, '我喜欢古风', '播放次数'));
assert(descPrompt.includes('自述:1↑'));

// ---- 规则候选：每维 ≤3、全局 ≤18、维度内归一化、泛词/负向过滤 ----
const candidates = kp.buildKeywordCandidates(longOnly);
assert(candidates.length <= 18, '候选全局上限应为 18');
for (const spec of kp.KEYWORD_DIM_SPECS) {
  const group = candidates.filter((c) => c.dimension === spec.key);
  assert(group.length <= 3, spec.key + ' 候选应 ≤3');
  if (group.length > 0) {
    assert(group.every((c) => c.weight > 0 && c.weight <= 1));
    assert.equal(Math.max(...group.map((c) => c.weight)), 1, spec.key + ' 权重应维度内归一化');
  }
  for (const c of group) {
    assert(spec.words.includes(c.word));
    assert(c.id > 0 && idv.tagIdEntryOf(c.id).word === c.word);
  }
}
assert(!(candidates.some((c) => c.word === '流行') && candidates.some((c) => c.word === '华语')),
  '泛词整组最多保留一个候选');

const ruleSelection = kp.composeKeywordSelection(longOnly, candidates);
assert(ruleSelection.keywords.length >= 6 && ruleSelection.keywords.length <= 8);
assert(ruleSelection.items.every((i) => i.source === '长期'));
assert(ruleSelection.items.every((i) => i.weight > 0 && i.weight <= 1));
for (const spec of kp.KEYWORD_DIM_SPECS) {
  assert((ruleSelection.dimensions[spec.key] || []).length <= 2, spec.key + ' 每维最多 2 个');
}
assert.deepEqual(ruleSelection.keywords,
  kp.composeKeywordSelection(longOnly, kp.buildKeywordCandidates(longOnly)).keywords,
  '纯规则结果应稳定可复现');

// 负向偏好不进候选，并在解析层继续过滤
const withAvoid = kp.summarizeKeywordProfile(plays, 4, '', '播放次数', ['语种:粤语', '风格:港乐']);
assert(withAvoid.avoidTags.includes('语种:粤语'));
const avoidCandidates = kp.buildKeywordCandidates(withAvoid);
assert(!avoidCandidates.some((c) => c.word === '粤语' || c.word === '港乐'));

// ---- 紧凑 k 数组：固定索引、长画像强制 source=长期、只选候选词 ----
const pureIds = candidates.slice(0, 8).map((c) => c.id);
const pureSel = kp.parseKeywordResponse(JSON.stringify(pureIds), longOnly, true, candidates);
assert(pureSel.keywords.length > 0);
assert(pureSel.items.every((i) => i.source === '长期'));
assert(pureSel.keywords.every((w) => candidates.some((c) => c.word === w)), '纯 ID 输出只能解码为候选词');

const compactSel = kp.parseKeywordResponse('```json\n' + JSON.stringify({
  k: [
    ['华语', '语种', '近期', 0.9],
    ['古风', '风格', '长期', 0.9],
    ['伤感', '情绪', '长期', 0.8],
    ['怀旧', '情绪', '长期', 0.7],
    ['夜晚', '场景', '长期', 0.6],
    ['独处', '场景', '长期', 0.5],
    ['慢歌', '速度', '长期', 0.4],
    ['00年代', '年代', '长期', 0.3],
  ],
}) + '\n```', longOnly, true, candidates);
assert.deepEqual(compactSel.dimensions['语种/地域'], ['华语']);
assert.deepEqual(compactSel.dimensions['风格'], ['古风']);
assert.deepEqual(compactSel.dimensions['情绪'], ['伤感', '怀旧']);
assert.deepEqual(compactSel.dimensions['场景'], ['夜晚', '独处']);
assert.deepEqual(compactSel.dimensions['速度'], ['慢歌']);
assert.deepEqual(compactSel.dimensions['年代'], ['00年代']);
assert(compactSel.items.every((i) => i.source === '长期'), '仅有长期数据时 source 必须固定长期');

// 有候选的维度只允许候选；无候选的维度允许按样本补词
const onlyStyle = [new kp.KeywordCandidate('古风', '风格', 0.9, 3)];
const restricted = kp.parseKeywordResponse(JSON.stringify({
  k: [
    ['流行', '风格', '长期', 0.9],
    ['粤语', '语种', '长期', 0.8],
  ],
}), summary, true, onlyStyle);
assert(!restricted.keywords.includes('流行'), '风格已有候选，候选外词应被拒绝');
assert(restricted.keywords.includes('粤语'), '语种无候选时允许按代表样本补词');

// ---- 结构化解析：单词受控、维度/来源/权重、伪词丢弃、配额与命中校验 ----
const modelText = '```json\n' + JSON.stringify({
  keywords: [
    { word: '国语', dimension: '语种/地域', source: '长期', weight: 1.5 },
    { word: '粤语', dimension: '语种/地域', source: '长期', weight: 0.9 },
    { word: '港乐', dimension: '语种/地域', source: '长期', weight: 0.8 },
    { word: '国风', dimension: '风格', source: '长期', weight: 0.9 },
    { word: '古风流行', dimension: '风格', source: '长期', weight: 0.9 },
    { word: '流行', dimension: '风格', source: '长期', weight: 0.9 },
    { word: '伤感', dimension: '情绪', source: '长期', weight: 0.8 },
    { word: '思念柔情', dimension: '情绪', source: '长期', weight: 0.8 },
    { word: '怀旧', dimension: '情绪', source: '长期', weight: 0.7 },
    { word: '夜晚', dimension: '场景', source: '长期', weight: 0.6 },
    { word: '夜晚安静', dimension: '场景', source: '长期', weight: 0.6 },
    { word: '慢歌', dimension: '速度', source: '长期', weight: 0.5 },
    { word: '90s', dimension: '年代', source: '长期', weight: 0.5 },
    { word: '90年代', dimension: '年代', source: '长期', weight: 0.5 },
  ],
}) + '\n```';
const selection = kp.parseKeywordResponse(modelText, summary, true);
assert.deepEqual(selection.dimensions['语种/地域'], ['华语', '粤语']);
assert.deepEqual(selection.dimensions['风格'], ['古风']);
assert.deepEqual(selection.dimensions['情绪'], ['伤感', '怀旧']);
assert.deepEqual(selection.dimensions['场景'], ['夜晚']);
assert.deepEqual(selection.dimensions['速度'], ['慢歌']);
assert.deepEqual(selection.dimensions['年代'], ['90年代']);
const dimCount = Object.values(selection.dimensions).reduce((sum, arr) => sum + arr.length, 0);
assert(dimCount >= 6 && dimCount <= 10);
assert.equal(selection.keywords.length, selection.items.length);
assert(!selection.keywords.includes('古风流行'));
assert(!selection.keywords.includes('思念柔情'));
assert(!selection.keywords.includes('夜晚安静'));
assert(!selection.keywords.includes('流行'), '华语已经占用唯一泛词名额，流行应被丢弃');
assert(!selection.keywords.includes('港乐'), '每维最多 2 个，第三个粤语系词应被丢弃');
for (const item of selection.items) {
  assert(specWords.has(item.word), '输出词必须来自受控词表');
  assert(item.dimension.length > 0);
  assert(['长期', '近期', '自述'].includes(item.source));
  assert(item.weight > 0 && item.weight <= 1);
  assert.equal(item.dimension, kp.KEYWORD_DIM_SPECS.find((s) => s.words.includes(item.word)).key);
}
// 来源由当前画像重新判定：古风近期占比从 37.5% 升到 75%，应标「近期」
const guFengItem = selection.items.find((i) => i.word === '古风');
assert.equal(guFengItem.source, '近期');
// 模型权重超界被截断到 1
assert.equal(selection.items.find((i) => i.word === '华语').weight, 1);

// ---- 自述来源：行为占比 <5% 且自述提到时允许标为「自述」 ----
const selfSelection = kp.parseKeywordResponse(JSON.stringify({
  keywords: [
    { word: '粤语', dimension: '语种/地域', source: '长期', weight: 0.4 },
    { word: '古风', dimension: '风格', source: '长期', weight: 0.9 },
  ],
}), conflictSummary, true);
const selfItem = selfSelection.items.find((i) => i.word === '粤语');
assert(selfItem, '行为里有少量命中时自述词应保留');
assert.equal(selfItem.source, '自述');
assert(selfItem.weight <= 0.3, '自述词只能作为低权重偏置');

// ---- 负向排除：明确排除的标签在解析/补齐时都不出现 ----
const avoidSelection = kp.parseKeywordResponse(JSON.stringify({
  keywords: [
    { word: '粤语', dimension: '语种/地域', source: '长期', weight: 0.9 },
    { word: '港乐', dimension: '语种/地域', source: '长期', weight: 0.8 },
    { word: '古风', dimension: '风格', source: '长期', weight: 0.9 },
    { word: '伤感', dimension: '情绪', source: '长期', weight: 0.8 },
    { word: '怀旧', dimension: '情绪', source: '长期', weight: 0.8 },
    { word: '夜晚', dimension: '场景', source: '长期', weight: 0.8 },
    { word: '慢歌', dimension: '速度', source: '长期', weight: 0.8 },
  ],
}), withAvoid, true);
assert(!avoidSelection.keywords.includes('粤语'));
assert(!avoidSelection.keywords.includes('港乐'));
assert(avoidSelection.keywords.includes('古风'));

// ---- 模型全给伪词时：丢弃并用画像 Top 单维度词兜底 ----
const badText = JSON.stringify({
  keywords: [
    { word: '古风流行', dimension: '风格', source: '长期', weight: 0.9 },
    { word: '思念柔情', dimension: '情绪', source: '长期', weight: 0.8 },
    { word: '夜晚安静', dimension: '场景', source: '长期', weight: 0.8 },
    { word: '华语流行', dimension: '风格', source: '长期', weight: 0.8 },
  ],
});
const fallback = kp.parseKeywordResponse(badText, summary, true);
assert(fallback.keywords.length >= 6, '维度词不足 6 个时应从画像 Top 标签补齐');
for (const bad of ['古风流行', '思念柔情', '夜晚安静', '华语流行']) {
  assert(!fallback.keywords.includes(bad));
}
for (const word of fallback.keywords) {
  assert(specWords.has(word), '兜底词也必须是受控单词：' + word);
}
assert(fallback.items.every((i) => i.weight > 0 && i.weight <= 1));

// ---- 无本地标签的导入歌单分析：仍按受控词表校验，但拦截复合词 ----
const emptySummary = kp.summarizeKeywordProfile([], 0, '', '首（导入歌单）');
const noEvidence = kp.parseKeywordResponse(JSON.stringify({
  keywords: [
    { word: '粤语', dimension: '语种/地域', source: '长期', weight: 0.8 },
    { word: '古风', dimension: '风格', source: '长期', weight: 0.8 },
    { word: '伤感', dimension: '情绪', source: '长期', weight: 0.8 },
    { word: '怀旧', dimension: '情绪', source: '长期', weight: 0.8 },
    { word: '粤语情歌', dimension: '语种/地域', source: '长期', weight: 0.8 },
  ],
}), emptySummary, false);
assert(noEvidence.dimensions['语种/地域'].includes('粤语'));
assert(noEvidence.keywords.includes('古风'));
assert(!noEvidence.keywords.includes('粤语情歌'));

console.log('PASS keyword prompt: subset stats, controlled single words, metadata, avoid, fallback');
