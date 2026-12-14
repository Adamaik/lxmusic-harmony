/**
 * 关键词维度化回归：拆维度、去冗余、自述降级与负向扣分。
 * 跑法：node tests/keyword-dims.cjs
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
  path.resolve('entry/src/main/ets/core/heart/KeywordDims.ets'), 'utf8');
const js = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText;
const mod = { exports: {} };
new Function('module', 'exports', js)(mod, mod.exports);
const kd = mod.exports;

const parsed = kd.parseKeywordDims(['粤语经典', '港乐情歌', '怀旧金曲']);
const keys = parsed.map((d) => d.dim + ':' + d.value);
assert(keys.includes('语种:粤语'));
assert(keys.includes('风格:港乐'));
assert(keys.includes('情绪:柔情') || keys.includes('情绪:怀旧'));

// 同维度同值的关键词不能重复产生维度项
const dup = kd.parseKeywordDims(['古风', '国风', '唯美古风']);
assert.equal(dup.filter((d) => d.dim === '风格' && d.value === '古风').length, 1);

// 去冗余：国风/古风是同一维度值；粤语经典保留，怀旧金曲被已有维度覆盖后丢弃
const deduped = kd.dedupeKeywords(['粤语经典', '怀旧金曲', '古风', '国风']);
assert(deduped.includes('粤语经典'));
assert(deduped.includes('古风'));
assert(!deduped.includes('国风'));

// 标签命中按维度计一次：同一维度的两个词不能把权重翻倍
const one = kd.tagBoostByDims(['风格:古风'], ['古风']);
const two = kd.tagBoostByDims(['风格:古风'], ['古风', '国风']);
assert.equal(one, two);
assert(one > 0 && one < 0.9);

// 自述降级：只有关键词没覆盖的维度才从 meta 补，且权重更低
const fromKeyword = kd.tagBoostByDims(['语种:粤语'], ['粤语']);
const fromMeta = kd.tagBoostByDims(['语种:粤语'], [], ['喜欢粤语']);
assert(fromMeta > 0 && fromMeta < fromKeyword);
assert.equal(kd.tagBoostByDims(['语种:粤语'], ['粤语'], ['喜欢粤语']), fromKeyword);

// 负向偏好：同维度扣分，最多 0.9
assert(kd.tagPenaltyByDims(['风格:古风'], ['风格:古风']) > 0);
assert.equal(
  kd.tagPenaltyByDims(['风格:古风', '风格:摇滚'], ['风格:古风', '风格:摇滚']),
  kd.tagPenaltyByDims(['风格:古风'], ['风格:古风']));

// 旧缓存的无前缀标签也能归一化
assert.equal(kd.normalizeTag('古风'), '风格:古风');
assert.equal(kd.normalizeTag('语种:粤语'), '语种:粤语');

console.log('PASS keyword dims: parse/dedupe/meta/negative/normalize');
