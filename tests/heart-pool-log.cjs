/**
 * 候选池日志（HeartPoolLog）的宿主侧回归
 *
 * 覆盖：
 *   1. 一次重建的 kept / added / removed / overlap / jaccard 算得对；
 *   2. 指纹只看「身份键集合」，池内顺序变化不影响，换一首就变；
 *   3. 日志按上限裁剪（不会无限涨），坏行不会让 count/ summary 抛；
 *   4. 未 init 时 record 返回 null，不抛（后台初始化顺序容错）。
 *
 * 跑法：node tests/heart-pool-log.cjs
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
const LOG_FILE = '/sandbox/heart_pool_log.ndjson';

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
    files.set(fd, (files.get(fd) ?? '') + text);
    return text.length;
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
  if (spec === '@kit.PerformanceAnalysisKit') {
    return { hilog };
  }
  if (spec === '@kit.AbilityKit') {
    return { common: {} };
  }
  if (spec === '@kit.CoreFileKit') {
    return { fileIo: fakeFs };
  }
  throw new Error('未 stub 的平台模块: ' + spec);
}

const overrides = {
  'core/player/PlaySession': {
    SongItem: class SongItem {},
  },
};

const cache = new Map();
function load(file) {
  const withExt = file.endsWith('.ets') ? file : file + '.ets';
  const abs = path.isAbsolute(withExt) ? withExt : path.join(ROOT, withExt);
  if (cache.has(abs)) {
    return cache.get(abs).exports;
  }
  const key = path.relative(ROOT, abs).replace(/\\/g, '/').replace(/\.ets$/, '');
  if (overrides[key]) {
    cache.set(abs, { exports: overrides[key] });
    return overrides[key];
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

const { HeartPoolLog } = load('core/heart/HeartPoolLog');
const log = HeartPoolLog.getInstance();

function song(name, singer, id) {
  return { id: id ?? `${name}_${singer}`, name: name, singer: singer, interval: '03:00' };
}

// 0. 未 init：不抛、返回 null
assert.equal(log.record({ trigger: 'x', source: 'tx', items: [song('a', 'A')], prev: [] }), null);

log.init({ filesDir: '/sandbox' });
assert.equal(log.ready, true);

// 1. 首次建池：3 首全新
const first = [song('晴天', '周杰伦'), song('夜曲', '周杰伦'), song('无羁', '肖战、王一博')];
let record = log.record({ trigger: 'heart', source: 'tx', items: first, prev: [], extras: ['exclude=3'] });
assert.equal(record.size, 3);
assert.equal(record.prevSize, 0);
assert.equal(record.kept, 0);
assert.equal(record.added, 3);
assert.equal(record.removed, 0);
assert.equal(record.overlap, 0);
assert.equal(record.jaccard, 0);
assert.equal(record.fp.length, 8);
assert.deepEqual(record.head, ['晴天 - 周杰伦', '夜曲 - 周杰伦', '无羁 - 肖战、王一博']);
assert.equal(record.extras, 'exclude=3');
assert.ok(files.get(LOG_FILE).includes('"trigger":"heart"'));

// 2. 第二次：保留 2、新增 1、移除 1 → overlap 2/3，jaccard 2/4
const second = [song('晴天', '周杰伦'), song('夜曲', '周杰伦'), song('兰亭序', '周杰伦')];
record = log.record({ trigger: 'heart', source: 'tx', items: second, prev: first, extras: [] });
assert.equal(record.kept, 2);
assert.equal(record.added, 1);
assert.equal(record.removed, 1);
assert.ok(Math.abs(record.overlap - 2 / 3) < 1e-9);
assert.ok(Math.abs(record.jaccard - 2 / 4) < 1e-9);
assert.deepEqual(record.newSample, ['兰亭序 - 周杰伦']);

// 3. 指纹只看集合：顺序不同应相同；换一首应不同
const fpA = log.record({ trigger: 'fp', source: 'tx', items: first, prev: [] }).fp;
const shuffled = [first[2], first[0], first[1]];
const fpB = log.record({ trigger: 'fp', source: 'tx', items: shuffled, prev: [] }).fp;
assert.equal(fpA, fpB, '同一集合换顺序，指纹必须相同');
const changed = [first[0], first[1], song('兰亭序', '周杰伦')];
const fpC = log.record({ trigger: 'fp', source: 'tx', items: changed, prev: [] }).fp;
assert.notEqual(fpA, fpC, '换一首歌，指纹必须变化');

// 4. 同一个池子连续两次重建：added/removed 都是 0，overlap=1
record = log.record({ trigger: 'same', source: 'tx', items: second, prev: second, extras: [] });
assert.equal(record.added, 0);
assert.equal(record.removed, 0);
assert.equal(record.overlap, 1);
assert.equal(record.jaccard, 1);

// 5. 渠道分布按首数降序
const origins = new Map(first.map((item) => [`${item.name}\u0001${item.singer}`, item.name === '晴天' ? 'board' : 'splaylist']));
record = log.record({ trigger: 'channels', source: 'tx', items: first, prev: [], origins: origins });
assert.equal(record.channels, 'splaylist=2|board=1');

// 6. 上限裁剪：写 300 条后条数不超过 240
for (let i = 0; i < 300; i++) {
  log.record({ trigger: 'loop', source: 'tx', items: [song(`n${i}`, 'A')], prev: [], extras: [] });
}
assert.equal(log.count(), 240, '日志必须裁到 MAX_RECORDS');
assert.equal(log.exportText().split('\n').filter((line) => line.trim().length > 0).length, 240);

// 7. 坏行不影响计数 / 摘要
files.set(LOG_FILE, files.get(LOG_FILE) + '{not json}\n');
assert.equal(log.count(), 240);
const summary = log.summary();
assert.ok(summary.startsWith('n=240 '), summary);
assert.ok(summary.includes('last loop '), summary);

// 8. recent：新→旧
const recent = log.recent(2);
assert.equal(recent.length, 2);
assert.equal(recent[0].size, 1);

// 9. 清空
log.clear();
assert.equal(log.count(), 0);
assert.equal(log.exportText(), '');

console.log('PASS 候选池日志：保留/新增/移除、指纹、渠道、裁剪、坏行容错');
