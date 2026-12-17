/**
 * 智能打标提示词回归：按维度配额、满配示例、词表去重、结构化解析与缺维度补全。
 * 跑法：node tests/tag-prompt.cjs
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
  path.resolve('entry/src/main/ets/core/tag/TagPrompt.ets'), 'utf8');
const js = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText;
const mod = { exports: {} };
new Function('module', 'exports', js)(mod, mod.exports);
const tp = mod.exports;

const dims = ['风格', '情绪', '语种', '年代', '场景', '主题', '速度'];
const vocab = {};
for (const dim of dims) {
  vocab[dim] = tp.promptWordsOf(dim);
}

// ---- 提示词：紧凑短键格式、词表、满配示例 ----
const header = tp.buildTagInstructions(dims, vocab);
assert(header.includes('你是音乐打标器'));
assert(header.includes('仅输出JSON，无解释/代码块'));
assert(header.includes('格式示例：'));
for (const dim of dims) {
  assert(header.includes(dim + '('), '缺少维度配额行：' + dim);
}

// 词表去重：同义词只留规范词，纯音乐只出现在语种
assert(!header.includes('国语'));
assert(!header.includes('普通话'));
assert(!header.includes('驾车'));
assert(!header.includes('自驾'));
assert(!header.includes('热血'));
assert(!header.includes('清新'));
assert.equal((header.match(/纯音乐/g) || []).length, 1, '纯音乐只能出现在语种词表');

// 示例是合法 JSON、短键、满配并覆盖全部维度
const exampleStart = header.lastIndexOf('[{"i":0');
assert(exampleStart >= 0, '示例必须是结构化 JSON');
const exampleEnd = header.indexOf('\n\n歌曲：', exampleStart);
assert(exampleEnd > exampleStart, '示例后必须紧跟歌曲区');
const example = JSON.parse(header.substring(exampleStart, exampleEnd));
for (const dim of dims) {
  const rule = tp.promptRuleOf(dim);
  const key = tp.tagFieldKeyOf(dim);
  assert.equal(typeof example[0][key], 'string', '示例缺少短键字段：' + key);
  const words = example[0][key].split('|');
  assert(words.length >= rule.min && words.length <= rule.max);
}
const exampleTags = dims.reduce(
  (sum, dim) => sum + example[0][tp.tagFieldKeyOf(dim)].split('|').length, 0);
assert(exampleTags >= 8 && exampleTags <= 10, '示例应是 8–10 个标签的满配，实际 ' + exampleTags);

// ---- 同义词归一与配额截断 ----
assert.deepEqual(
  tp.normalizeDimWords('语种', ['国语', '普通话', '粤语'], 2, tp.promptWordsOf('语种')),
  ['华语', '粤语']);
assert.deepEqual(
  tp.normalizeDimWords('场景', ['驾车', '自驾', '开车', '开车听'], 2, tp.promptWordsOf('场景')),
  ['开车']);
assert.deepEqual(
  tp.normalizeDimWords('情绪', ['热血', '燃', '清新', '安静'], 2, tp.promptWordsOf('情绪')),
  ['燃', '安静']);
assert.deepEqual(
  tp.normalizeDimWords('风格', ['国风', '古风', '流行'], 2, tp.promptWordsOf('风格')),
  ['古风', '流行']);
assert.deepEqual(
  tp.normalizeDimWords('风格', ['纯音乐'], 2, tp.promptWordsOf('风格')),
  [], '风格维度不再接收纯音乐');
assert.deepEqual(
  tp.normalizeDimWords('年代', ['00s', '00年代'], 1, tp.promptWordsOf('年代')),
  ['00年代']);
assert.deepEqual(
  tp.normalizeDimWords('风格', ['流行', '摇滚', '电子'], 2, tp.promptWordsOf('风格')),
  ['流行', '摇滚'], '每个维度按 max 截断');

// ---- 紧凑响应解析：短键 + | 拼接、字段→维度前缀、配额、去重 ----
const compact = JSON.stringify([{
  i: 0, s: '流行|港乐|古风', m: '热血', l: '国语', d: '00年代',
  c: '夜晚|深夜', t: '爱情', v: '慢歌',
}]);
const parsed = tp.parseTagResponse(compact, 1, dims, vocab);
assert.deepEqual(parsed[0], [
  '风格:流行', '风格:港乐', '情绪:燃', '语种:华语',
  '年代:00年代', '场景:夜晚', '主题:爱情', '速度:慢歌',
]);
assert.deepEqual(tp.missingDimsOf(parsed[0], dims), []);

// 旧中文数组字段仍兼容
const structured = JSON.stringify([{
  i: 0,
  风格: ['流行', '港乐', '古风'],
  情绪: ['热血'],
  语种: ['国语'],
  年代: ['00年代'],
  场景: ['夜晚', '深夜'],
  主题: ['爱情'],
  速度: ['慢歌'],
}]);
const parsedLegacyFields = tp.parseTagResponse(structured, 1, dims, vocab);
assert.deepEqual(parsedLegacyFields[0], [
  '风格:流行', '风格:港乐', '情绪:燃', '语种:华语',
  '年代:00年代', '场景:夜晚', '主题:爱情', '速度:慢歌',
]);
assert.deepEqual(tp.missingDimsOf(parsedLegacyFields[0], dims), []);

// 合并字段「主题/速度」也能拆回两个维度
const combined = tp.parseTagResponse(
  JSON.stringify([{ i: 0, '主题/速度': ['爱情', '慢歌'] }]), 1, dims, vocab);
assert(combined[0].includes('主题:爱情'));
assert(combined[0].includes('速度:慢歌'));

// ---- 缺维度检测、补全提示词与「未知」兜底 ----
const partial = tp.parseTagResponse(
  JSON.stringify([{ i: 0, 风格: ['古风'], 情绪: ['伤感', '怀旧'] }]), 1, dims, vocab);
assert.deepEqual(tp.missingDimsOf(partial[0], dims), ['语种', '年代', '场景', '主题', '速度']);
const filledUnknown = tp.fillMissingWithUnknown(partial[0], dims);
for (const dim of ['语种', '年代', '场景', '主题', '速度']) {
  assert(filledUnknown.includes(dim + ':未知'));
}
const fillHeader = tp.buildFillInstructions(['语种', '年代'], vocab);
assert(fillHeader.includes('语种(1):'));
assert(fillHeader.includes('年代(1):'));
assert(!fillHeader.includes('风格('));
const fillParsed = tp.parseTagResponse(
  JSON.stringify([{ i: 0, l: '粤语', d: '90年代' }]), 1, ['语种', '年代'], vocab);
assert.deepEqual(fillParsed[0], ['语种:粤语', '年代:90年代']);

// ---- 旧格式兼容与异常输入 ----
const legacy = tp.parseTagResponse(
  JSON.stringify([{ i: 0, tags: ['古风', '伤感'] }]), 1, dims, vocab);
assert.deepEqual(legacy[0], ['风格:古风', '情绪:伤感']);
assert.deepEqual(tp.parseTagResponse('not json', 1, dims, vocab), [[]]);
// 缺 i / i 越界时按数组下标兜底
assert.deepEqual(tp.parseTagResponse('[{"s":"流行"}]', 1, dims, vocab)[0], ['风格:流行']);

// ---- 专辑保留规则：同名、占位、纯数字省略；真正有语义的保留 ----
assert.equal(tp.albumContextOf('山鬼', '山鬼'), '');
assert.equal(tp.albumContextOf('晴天 (Live)', '晴天'), '');
assert.equal(tp.albumContextOf('山鬼', '未知专辑'), '');
assert.equal(tp.albumContextOf('山鬼', 'Single'), '');
assert.equal(tp.albumContextOf('山鬼', '2024'), '');
assert.equal(tp.albumContextOf('山鬼', '国风新语'), '国风新语');
assert.equal(tp.albumContextOf('大地飞歌', '大地飞歌'), '');

console.log('PASS tag prompt: compact keys/|join/quotas/example/legacy/missing/fill/album');
