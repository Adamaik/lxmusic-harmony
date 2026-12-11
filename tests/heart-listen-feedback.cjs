/**
 * 全 App 收听反馈（classifyListen / listenWeight）与画像播放次数口径的宿主回归
 *
 * 覆盖：
 *   1. 3 秒内切走不算反馈；短播算跳过；收藏歌的短播不判跳过；
 *   2. 近 7 天第 3 次听满 → 重复；完播/普通播放的分档；
 *   3. 强度：跳过固定 0.3、重复 1、其余按完播率；
 *   4. ProfileService.setPlays 用 ListenLog 的 30 秒口径镜像播放数。
 *
 * 跑法：node tests/heart-listen-feedback.cjs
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
const hilog = { info: () => {}, warn: () => {}, error: () => {}, debug: () => {} };

function kitStub(spec) {
  if (spec === '@kit.PerformanceAnalysisKit') {
    return { hilog };
  }
  if (spec === '@kit.AbilityKit') {
    return { common: {} };
  }
  if (spec === '@kit.CoreFileKit') {
    return { fileIo: {} };
  }
  throw new Error('未 stub 的平台模块: ' + spec);
}

function makeLoader(overrides) {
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
  return load;
}

// ================================================================ 1. 分档

const load = makeLoader({});
const feedback = load('core/heart/HeartFeedback');
const types = load('core/heart/HeartTypes');

const DURATION = 240000;

// 1.1 3 秒内点开就切走：不算反馈
assert.equal(feedback.classifyListen(0, DURATION, 1, false), -1);
assert.equal(feedback.classifyListen(2999, DURATION, 1, false), -1);

// 1.2 短播（<30s）：跳过；收藏过则整次丢弃
assert.equal(feedback.classifyListen(10000, DURATION, 1, false), types.FB_SKIP);
assert.equal(feedback.classifyListen(10000, DURATION, 1, true), -1, '收藏歌短播不该判跳过');
assert.equal(feedback.classifyListen(20000, 60000, 1, false), types.FB_SKIP, '20s/60s 完播率 33% 但不足 30s');

// 1.3 普通播放 / 完播
assert.equal(feedback.classifyListen(60000, DURATION, 1, false), types.FB_PLAY);
assert.equal(feedback.classifyListen(60000, DURATION, 1, true), types.FB_PLAY, '收藏不吞掉完播/播放');
assert.equal(feedback.classifyListen(220000, DURATION, 1, false), types.FB_COMPLETE);

// 1.4 重复：近 7 天第 3 次听满，优先于完播
assert.equal(feedback.classifyListen(220000, DURATION, 3, false), types.FB_REPEAT);
assert.equal(feedback.classifyListen(220000, DURATION, 2, false), types.FB_COMPLETE);

// 1.5 时长未知：按兜底 210s 算完播率，不抛
assert.equal(feedback.classifyListen(200000, 0, 1, false), types.FB_COMPLETE);

// ================================================================ 2. 强度

assert.equal(feedback.listenWeight(types.FB_SKIP, 10000, DURATION), 0.3);
assert.equal(feedback.listenWeight(types.FB_REPEAT, 220000, DURATION), 1);
assert.equal(feedback.listenWeight(types.FB_COMPLETE, 220000, DURATION), 1);
const half = feedback.listenWeight(types.FB_PLAY, 120000, DURATION);
assert.ok(half > 0.3 && half < 1, `普通播放强度应介于 0.3~1：${half}`);

// ================================================================ 3. 画像播放次数

{
  class FakeStore {
    constructor() {
      this.ready = true;
      this.latest = null;
    }
    init() {}
    takeBootSnapshot() {
      return null;
    }
    currentSnapshot() {
      return this.latest;
    }
    save(data) {
      this.latest = data;
    }
    saveDeferred(provider) {
      this.latest = provider();
    }
    flush() {}
    restoreFromBackup() {
      return true;
    }
    clear() {}
    exportText() {
      return '';
    }
  }
  const store = new FakeStore();
  const loadProfile = makeLoader({
    'core/heart/ProfileStore': { ProfileStore: { getInstance: () => store } },
    'core/settings/RecommendSettings': {
      RecommendSettings: {
        getInstance: () => ({ ready: true, takeLegacyProfileFields: () => null }),
      },
    },
  });
  const { ProfileService } = loadProfile('core/heart/ProfileService');
  const service = ProfileService.getInstance();
  service.init();
  // 重置/新画像 plays=0：不回填历史基线
  service.raisePlaysTo(608);
  assert.equal(service.statsRef().plays, 0, '空白画像不回填历史播放');
  // 每次听满 30 秒累计 +1
  service.addPlay();
  assert.equal(service.statsRef().plays, 1);
  // 升级基线只升不降
  service.raisePlaysTo(608);
  assert.equal(service.statsRef().plays, 608);
  service.raisePlaysTo(500);
  assert.equal(service.statsRef().plays, 608, '基线不能把累计值打回去');
  service.addPlay();
  assert.equal(service.statsRef().plays, 609);
  assert.ok(store.latest !== null && store.latest.stats.plays === 609, '播放数要跟着画像落盘');
}

console.log('PASS 全 App 收听反馈：短播/收藏/完播/重复分档与播放次数口径');
