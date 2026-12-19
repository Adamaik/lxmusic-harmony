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
const tp = loadEts('entry/src/main/ets/core/tag/TagPrompt.ets');
const idv = loadEts('entry/src/main/ets/core/tag/TagIdVocab.ets');

const dims = ['风格', '情绪', '语种', '年代', '场景', '主题', '速度'];
const vocab = {};
for (const dim of dims) {
  vocab[dim] = tp.promptWordsOf(dim);
}

// ---- 提示词：固定 ID 映射、system 提示词、满配示例 ----
const header = tp.buildTagInstructions(dims, vocab);
assert(header.includes('你是音乐打标器'));
assert(header.includes('仅输出JSON，无解释/代码块'));
assert(header.includes('词表版本:' + idv.TAG_ID_VOCAB_VERSION));
assert(header.includes('风格 1古风 2流行 3港乐'));
assert(header.includes('情绪 30治愈 31伤感 32燃'));
assert(header.includes('格式示例：'));
for (const dim of dims) {
  assert(header.includes(dim + ' '), '缺少 ID 映射行：' + dim);
}

// 词表去重：同义词只留规范词，纯音乐只出现在语种
assert(!header.includes('国语'));
assert(!header.includes('普通话'));
assert(!header.includes('驾车'));
assert(!header.includes('自驾'));
assert(!header.includes('热血'));
assert(!header.includes('清新'));
assert.equal((header.match(/纯音乐/g) || []).length, 1, '纯音乐只能出现在语种词表');

// 示例是合法 ID 对象，解码后覆盖全部启用维度且满足配额
const exampleStart = header.lastIndexOf('{"0":[');
assert(exampleStart >= 0, '示例必须是 ID 对象 JSON');
const example = JSON.parse(header.substring(exampleStart));
assert(Array.isArray(example['0']));
const exampleCount = {};
for (const id of example['0']) {
  const entry = idv.tagIdEntryOf(id);
  assert(entry, '示例 ID 必须在词表中：' + id);
  exampleCount[entry.dim] = (exampleCount[entry.dim] || 0) + 1;
}
for (const dim of dims) {
  const rule = tp.promptRuleOf(dim);
  assert(exampleCount[dim] >= rule.min && exampleCount[dim] <= rule.max,
    '示例配额不符：' + dim);
}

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
const idStyle = idv.tagIdOf('风格', '流行');
const idMood = idv.tagIdOf('情绪', '伤感');
const idLang = idv.tagIdOf('语种', '粤语');
const idEra = idv.tagIdOf('年代', '00年代');
const idScene = idv.tagIdOf('场景', '夜晚');
const idTheme = idv.tagIdOf('主题', '爱情');
const idSpeed = idv.tagIdOf('速度', '慢歌');
const idOut = tp.parseTagResponse(JSON.stringify({ '0': [idStyle, idMood, idLang, idEra, idScene, idTheme, idSpeed] }), 1, dims, vocab);
assert.deepEqual(idOut[0], [
  '风格:流行', '情绪:伤感', '语种:粤语', '年代:00年代', '场景:夜晚', '主题:爱情', '速度:慢歌',
]);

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
assert(fillHeader.includes('语种 60华语'));
assert(fillHeader.includes('年代 90年代') === false);
assert(fillHeader.includes('年代 90')); // 50年代 90 ... / 年代词表在 ID 60 段之后
assert(!fillHeader.includes('风格 '));
const fillParsed = tp.parseTagResponse(
  JSON.stringify([{ i: 0, l: '粤语', d: '90年代' }]), 1, ['语种', '年代'], vocab);
assert.deepEqual(fillParsed[0], ['语种:粤语', '年代:90年代']);
const fillIdParsed = tp.parseTagResponse(
  JSON.stringify({ '0': [idv.tagIdOf('语种', '粤语'), idv.tagIdOf('年代', '90年代')] }),
  1, ['语种', '年代'], vocab);
assert.deepEqual(fillIdParsed[0], ['语种:粤语', '年代:90年代']);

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

console.log('PASS tag prompt: ID mapping/system prompt/quota/example/legacy/missing/fill/album');
