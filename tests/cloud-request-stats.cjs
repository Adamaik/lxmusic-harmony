/**
 * 云端请求统计（CloudRequestStats）的宿主侧回归
 *
 * 覆盖：
 *   1. ok / empty / fail / skip 四种结局的计数与平均耗时；
 *   2. 未配置（skip）不计入请求总数与今日；
 *   3. 跨天时今日计数归零；
 *   4. 错误脱敏截断、清空、落盘文件可读。
 *
 * 跑法：node tests/cloud-request-stats.cjs
 */

const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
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

const ROOT = path.resolve('entry/src/main/ets');
const STATS_FILE = '/sandbox/cloud_request_stats.json';

const files = new Map();
const fakeFs = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, APPEND: 4, TRUNC: 8 },
  accessSync: (p) => files.has(p),
  readTextSync: (p) => files.get(p) ?? '',
  openSync: (p, mode) => {
    if ((mode & 8) !== 0 || !files.has(p)) {
      files.set(p, '');
    }
    return { fd: p };
  },
  writeSync: (fd, text) => {
    files.set(fd, (files.get(fd) ?? '') + String(text));
    return String(text).length;
  },
  fsyncSync: () => {},
  closeSync: () => {},
  renameSync: (from, to) => {
    if (!files.has(from)) {
      throw new Error('tmp 不存在');
    }
    files.set(to, files.get(from));
    files.delete(from);
  },
  unlinkSync: (p) => files.delete(p),
  statSync: (p) => ({ size: (files.get(p) ?? '').length }),
};

const hilog = { info: () => {}, warn: () => {}, error: () => {}, debug: () => {} };

function kitStub(spec) {
  if (spec === '@kit.CoreFileKit') {
    return { fileIo: fakeFs };
  }
  if (spec === '@kit.AbilityKit') {
    return { common: {} };
  }
  if (spec === '@kit.PerformanceAnalysisKit') {
    return { hilog };
  }
  throw new Error('未 stub 的平台模块: ' + spec);
}

const cache = new Map();
function load(file) {
  const withExt = file.endsWith('.ets') ? file : file + '.ets';
  const abs = path.isAbsolute(withExt) ? withExt : path.join(ROOT, withExt);
  if (cache.has(abs)) {
    return cache.get(abs).exports;
  }
  const source = fs.readFileSync(abs, 'utf8');
  const js = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  }).outputText;
  const module = { exports: {} };
  cache.set(abs, module);
  const localRequire = (spec) => {
    if (spec.startsWith('@kit')) {
      return kitStub(spec);
    }
    if (spec.startsWith('.')) {
      return load(path.resolve(path.dirname(abs), spec));
    }
    return require(spec);
  };
  const wrapper = vm.runInThisContext(
    '(function (exports, require, module, __filename, __dirname) {' + js + '\n})',
    { filename: abs },
  );
  wrapper(module.exports, localRequire, module, abs, path.dirname(abs));
  return module.exports;
}

const { CloudRequestStats } = load('core/ai/CloudRequestStats');
const stats = CloudRequestStats.getInstance();

// 未 init：record 静默忽略，snapshot 全零
stats.record('x', 'ok', 10, 200, '');
assert.equal(stats.snapshot().total, 0);

stats.init({ filesDir: '/sandbox' });

const DAY1 = Date.parse('2026-12-12T10:00:00+08:00');
const DAY1_LATE = Date.parse('2026-12-12T23:59:00+08:00');
const DAY2 = Date.parse('2026-12-13T00:01:00+08:00');

// 1. 未配置跳过：不计入请求总数
stats.record('keyword', 'skip', 0, 0, '未配置', DAY1);
let snap = stats.snapshot();
assert.equal(snap.skip, 1);
assert.equal(snap.total, 0);
assert.equal(snap.todayTotal, 0);
assert.equal(snap.avgMs, 0);

// 2. ok / fail / empty
stats.record('keyword', 'ok', 1200, 200, '', DAY1);
stats.record('keyword', 'fail', 800, 500, 'HTTP 500 服务端错误', DAY1);
stats.record('keyword', 'empty', 300, 200, '回答为空', DAY1);
snap = stats.snapshot();
assert.equal(snap.total, 3);
assert.equal(snap.ok, 1);
assert.equal(snap.fail, 1);
assert.equal(snap.empty, 1);
assert.equal(snap.totalMs, 2300);
assert.equal(snap.avgMs, 767);
assert.equal(snap.todayTotal, 3);
assert.equal(snap.todayOk, 1);
assert.equal(snap.todayFail, 1);
assert.equal(snap.lastStatus, 200, '最后一次是 empty，状态码 200');
assert.equal(snap.lastError, '', 'empty 不算错误，清掉旧错误');
assert.equal(snap.features.length, 1);
assert.equal(snap.features[0].total, 4, '功能维度含 skip');

// 3. 错误脱敏截断
const longError = 'x'.repeat(500);
stats.record('tag', 'fail', 100, 502, longError, DAY1_LATE);
snap = stats.snapshot();
assert.equal(snap.lastFeature, 'tag');
assert.equal(snap.lastStatus, 502);
assert.ok(snap.lastError.length <= 160, '错误必须截断');
assert.equal(snap.lastError.length, 160);

// 4. 跨天：今日计数归零，累计保留
stats.record('tag', 'ok', 50, 200, '', DAY2);
snap = stats.snapshot();
assert.equal(snap.day, '2026-12-13');
assert.equal(snap.todayTotal, 1);
assert.equal(snap.todayOk, 1);
assert.equal(snap.todayFail, 0);
assert.equal(snap.total, 5, '累计不跨天归零');
assert.equal(snap.features.length, 2);

// 5. 落盘文件可读且不含 key/提示词
const text = files.get(STATS_FILE);
assert.ok(text.includes('"total":5'), text.slice(0, 200));
assert.ok(!text.includes('sk-'), '统计文件不能出现 key');

// 5.1 请求记录：保存最近若干条的提示词与模型回答，超长截断
stats.record('keyword', 'ok', 88, 200, '', DAY2, '提示词-测试', '回答-测试', 'deepseek-chat');
snap = stats.snapshot();
assert.equal(snap.records.length, 7, '每次记录都进请求记录');
assert.equal(snap.records[0].prompt, '提示词-测试');
assert.equal(snap.records[0].response, '回答-测试');
assert.equal(snap.records[0].model, 'deepseek-chat');
assert.equal(snap.records[0].outcome, 'ok');
const huge = 'x'.repeat(5000);
stats.record('tag', 'fail', 10, 500, '服务器错误', DAY2, huge, huge, '');
snap = stats.snapshot();
assert.ok(snap.records[0].prompt.length <= 4001, '提示词必须截断');
assert.ok(snap.records[0].prompt.includes('已截断'));
assert.ok(snap.records[0].response.length <= 4001, '回答必须截断');
assert.equal(snap.records[0].error, '服务器错误');

// 6. 清空
stats.clear();
snap = stats.snapshot();
assert.equal(snap.total, 0);
assert.equal(snap.skip, 0);
assert.equal(snap.features.length, 0);
assert.equal(snap.records.length, 0, '清空统计同时清空请求记录');
assert.ok(stats.summary().startsWith('cloud total=0 '));

console.log('PASS 云端请求统计：四种结局、跨天归零、错误截断、清空与落盘');
