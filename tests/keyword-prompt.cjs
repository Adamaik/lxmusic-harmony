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

const source = fs.readFileSync(
  path.resolve('entry/src/main/ets/core/ai/KeywordPrompt.ets'), 'utf8');
const js = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText;
const mod = { exports: {} };
new Function('module', 'exports', js)(mod, mod.exports);
const kp = mod.exports;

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

// ---- 提示词：受控维度、无组合词/无空字段、来源与权重结构 ----
const prompt = kp.buildKeywordPrompt(summary);
assert(prompt.includes('只根据下面的本机画像输出「建池关键词」'));
assert(!prompt.includes('适合用来搜歌'));
assert(!prompt.includes('用顿号分隔'));
assert(!prompt.includes('风格标签：（暂无）'));
assert(prompt.includes('近期是长期的子集'));
assert(prompt.includes('占比差≥5个百分点'));
assert(prompt.includes('受控维度'));
assert(prompt.includes('语种/地域：粤语/港乐/华语'));
assert(prompt.includes('禁止「古风流行」「思念柔情」「夜晚安静」'));
assert(prompt.includes('同词根'));
assert(prompt.includes('泛词「流行」「华语」整组最多保留 1 个'));
assert(prompt.includes('只输出维度单词'));
assert(prompt.includes('不要输出任何组合词或检索短语'));
assert(prompt.includes('"keywords"'));
assert(prompt.includes('"source"'));
assert(prompt.includes('"weight"'));
assert(!prompt.includes('"search_phrases"'));
assert(prompt.includes('山鬼×3'));
assert(prompt.includes('周深'));
assert(prompt.includes('长期标签画像'));
assert(prompt.includes('近期标签画像'));

// 负向偏好进入提示词，并由解析层过滤
const withAvoid = kp.summarizeKeywordProfile(plays, 4, '', '播放次数', ['语种:粤语', '风格:港乐']);
assert(withAvoid.avoidTags.includes('语种:粤语'));
const avoidPrompt = kp.buildKeywordPrompt(withAvoid);
assert(avoidPrompt.includes('用户明确排除的标签（NegativeTags，不要选）'));
assert(avoidPrompt.includes('语种:粤语'));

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
