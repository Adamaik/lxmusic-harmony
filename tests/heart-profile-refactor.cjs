/**
 * 心动模式重构的主机侧回归（不需要设备）
 *
 * 覆盖「会静默出错」的地方：
 *   1. 老画像文件（v1 裸快照）升级到 v2 不丢口味向量；
 *   2. 关键词三类来源的合并（A 有效期 / B 淡出 / 云端 TTL / 现算补位）；
 *   3. 反馈权重的「只乘一次」：种子模式 ×0.5 之后 EMA 不再二次打折；
 *   4. 画像落盘的原子写：写一半失败时正式文件保持上一版、tmp 被清掉；
 *   5. 防抖写与恢复的先后（恢复会作废还没落地的旧快照）；
 *   6. 配置恢复时「本机画像更新则保留本机」。
 *
 * 跑法：node tests/heart-profile-refactor.cjs
 * （会直接转译生产 .ets，stub 掉 @kit 平台 API；不覆盖真机文件系统行为）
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

// ---------------------------------------------------------------- 平台 API 桩

const files = new Map();
let failWrite = false;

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
    if (failWrite) {
      throw new Error('模拟写一半失败');
    }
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
  unlinkSync: (p) => {
    files.delete(p);
  },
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

/** 极简 CommonJS 加载器：把生产 .ets 逐层转译，可按键覆盖某个模块 */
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

const loadPure = makeLoader({});
const types = loadPure('core/heart/ProfileTypes');
const profileMod = loadPure('core/heart/HeartProfile');

// ================================================================ 1. 文件迁移

{
  const legacySnapshot = {
    version: 1,
    dim: 4,
    hasTaste: true,
    taste: [0.6, 0.8, 0, 0],
    anchor: null,
    steps: 12,
    artistAff: [{ k: 'a', v: 1 }],
    albumAff: [],
    skips: [],
    exposure: [],
    blacklist: ['x'],
  };
  const migrated = types.parseProfileData(JSON.stringify(legacySnapshot));
  assert.ok(migrated, 'v1 裸快照应能识别');
  assert.equal(migrated.schema, 2, '升级后 schema=2');
  assert.equal(migrated.profile.dim, 4);
  assert.deepEqual(migrated.profile.taste, legacySnapshot.taste, '口味向量必须原样保留');
  assert.deepEqual(migrated.keywords, {}, '老文件没有关键词');
  assert.equal(migrated.desc, '');

  const v2 = types.buildProfileData(legacySnapshot, (() => {
    const state = new types.HeartKeywordState();
    state.user = ['古风', '女声'];
    state.userAt = 1000;
    state.cloud = ['夜晚'];
    state.cloudAt = 2000;
    state.cloudProfilePlays = 40;
    state.cloudProfileDesc = '喜欢安静';
    state.cloudProfileVersion = 'tagid-v1';
    return state;
  })(), '喜欢安静', (() => {
    const stats = new types.ProfileStats();
    stats.buildsUsed = 3;
    stats.plays = 40;
    stats.lastAutoRefreshAt = 500;
    return stats;
  })(), 3000);
  const roundtrip = types.parseProfileData(JSON.stringify(v2));
  assert.deepEqual(roundtrip.keywords.user, ['古风', '女声']);
  assert.deepEqual(roundtrip.keywords.cloud, ['夜晚']);
  assert.equal(roundtrip.keywords.cloudProfilePlays, 40);
  assert.equal(roundtrip.keywords.cloudProfileDesc, '喜欢安静');
  assert.equal(roundtrip.keywords.cloudProfileVersion, 'tagid-v1');
  assert.equal(roundtrip.desc, '喜欢安静');
  assert.equal(roundtrip.stats.buildsUsed, 3);
  assert.equal(roundtrip.savedAt, 3000);

  assert.equal(types.parseProfileData(''), null);
  assert.equal(types.parseProfileData('{not json'), null);
  assert.equal(types.parseProfileData(JSON.stringify({ hello: 1 })), null, '缺 dim 的 JSON 不能当画像');
  console.log('PASS 画像文件迁移：v1 裸快照升级 v2，口味向量与统计完整保留');
}

// ================================================================ 2. 关键词合并

{
  const now = 100 * 86400000;
  const make = () => {
    const state = new types.HeartKeywordState();
    state.user = ['古风', '空灵女声', '国风', '治愈'];
    state.userAt = now - 86400000;
    return state;
  };
  const policy = new types.KeywordPolicy();
  policy.max = 8;

  // 2.1 用户词优先，现算词补位
  let res = types.resolveKeywords(make(), 0, policy, ['流行', '古风'], now);
  assert.deepEqual(res.words.slice(0, 4), ['古风', '空灵女声', '国风', '治愈']);
  assert.equal(res.userKept, 4);
  assert.equal(res.computedKept, 1, '现算词去重后只补进「流行」');
  assert.equal(new Set(res.words).size, res.words.length, '不允许重复词');

  // 2.2 A：超过有效期整批作废
  const expired = make();
  const expirePolicy = new types.KeywordPolicy();
  expirePolicy.max = 8;
  expirePolicy.expireEnabled = true;
  expirePolicy.expireDays = 3;
  expired.userAt = now - 10 * 86400000;
  res = types.resolveKeywords(expired, 0, expirePolicy, ['流行'], now);
  assert.equal(res.userKept, 0);
  assert.equal(res.dropped, 'expired');
  assert.deepEqual(res.words, ['流行']);

  // 2.3 B：淡出到 0 之后不再用用户词
  const decayPolicy = new types.KeywordPolicy();
  decayPolicy.max = 8;
  decayPolicy.decayEnabled = true;
  decayPolicy.decayBuilds = 8;
  res = types.resolveKeywords(make(), 8, decayPolicy, ['流行'], now);
  assert.equal(res.userKept, 0);
  assert.equal(res.dropped, 'decayed');

  // 2.4 B：淡出一半时保留一半名额
  res = types.resolveKeywords(make(), 4, decayPolicy, ['a', 'b', 'c', 'd'], now);
  assert.equal(res.userKept, 4, '4/8 权重 → round(8*0.5)=4 个名额，正好 4 个用户词全保留');
  res = types.resolveKeywords(make(), 6, decayPolicy, ['a', 'b'], now);
  assert.equal(res.userKept, 2, '权重 0.25 → 2 个名额');

  // 2.5 云端词：TTL 内可用、过期不用、排在用户词之后
  const st = make();
  st.cloud = ['电音'];
  st.cloudAt = now;
  res = types.resolveKeywords(st, 0, policy, [], now);
  assert.equal(res.cloudKept, 1);
  res = types.resolveKeywords(st, 0, policy, [], now + 7 * 3600000);
  assert.equal(res.cloudKept, 0, '7 小时后云端词过期');

  // 2.6 max 截断
  const tight = new types.KeywordPolicy();
  tight.max = 3;
  res = types.resolveKeywords(make(), 0, tight, ['x', 'y', 'z'], now);
  assert.equal(res.words.length, 3);
  console.log('PASS 关键词合并：A 有效期 / B 淡出 / 云端 TTL / 去重与上限');
}

// ================================================================ 3. 反馈权重只乘一次

{
  class FakeStore {
    constructor() {
      this.ready = true;
      this.saves = [];
      this.latest = null;
      this.boot = null;
      this.restored = null;
    }
    init() {}
    takeBootSnapshot() {
      return this.boot;
    }
    currentSnapshot() {
      return this.latest;
    }
    save(data) {
      this.saves.push(data);
      this.latest = data;
    }
    saveDeferred(provider) {
      this.saves.push(provider);
      this.latest = provider();
    }
    flush() {}
    restoreFromBackup(data) {
      this.restored = data;
      this.latest = data;
      return true;
    }
    clear() {}
    exportText() {
      return '';
    }
  }
  const store = new FakeStore();
  let legacy = null;
  const settingsStub = {
    RecommendSettings: {
      getInstance: () => ({ ready: true, takeLegacyProfileFields: () => legacy }),
    },
  };
  const load = makeLoader({
    'core/heart/ProfileStore': { ProfileStore: { getInstance: () => store } },
    'core/settings/RecommendSettings': settingsStub,
  });
  const { ProfileService } = load('core/heart/ProfileService');
  const service = ProfileService.getInstance();
  service.init();

  const vec = (values) => Float32Array.from(values);
  const doc = { id: 'd1', name: 'n', singer: 's', album: 'a' };

  // 3.1 第一次强反馈直接建立口味向量
  service.seedVectors([vec([1, 0, 0, 0])]);
  service.apply(doc, vec([1, 0, 0, 0]), 3 /* FB_LIKE */, 1);
  const base = service.effectiveTaste();
  assert.ok(base, '有画像后应能取到口味向量');

  // 3.2 weight=0.5：EMA alpha = 0.1 × 0.5 = 0.05（不是 0.025，也不是 0.1）
  service.apply(doc, vec([0, 1, 0, 0]), 3, 0.5);
  const afterHalf = service.effectiveTaste();
  // 期望：taste' = normalize(0.95 × taste + 0.05 × v2)，有效口味再与锚点混合
  const expected = expectedTaste([1, 0, 0, 0], [0, 1, 0, 0], 0.05);
  assert.ok(near(afterHalf, expected, 0.02), `0.5 强度应按 alpha=0.05 记一次: ${Array.from(afterHalf)}`);

  // 3.3 weight 超过 1 截断为 1（alpha 仍是 0.1）
  service.apply(doc, vec([0, 0, 1, 0]), 3, 5);
  const afterFull = service.effectiveTaste();
  const expectedFull = expectedTaste(Array.from(afterHalf), [0, 0, 1, 0], 0.1);
  assert.ok(near(afterFull, expectedFull, 0.02), 'weight 上限 1');

  // 3.4 每次写都过 Store（1.5 秒防抖由 Store 负责，服务层不能吞掉）
  assert.ok(store.saves.length >= 3, '每次反馈都要交一次快照给 Store');

  // 3.5 自述截断到 200 字
  service.setDescription('字'.repeat(260));
  assert.equal(service.description().length, 200);
  console.log('PASS 反馈权重：只乘一次（种子 0.5 不二次打折）、上限截断、落盘通道');
}

function expectedTaste(from, to, alpha) {
  const mixed = new Array(4);
  for (let i = 0; i < 4; i++) {
    mixed[i] = (1 - alpha) * from[i] + alpha * to[i];
  }
  // 有效口味 = 0.5 × EMA + 0.5 × 锚点（锚点是第一次的种子 [1,0,0,0]）
  const anchored = mixed.map((v, i) => 0.5 * v + 0.5 * (i === 0 ? 1 : 0));
  const norm = Math.sqrt(anchored.reduce((sum, v) => sum + v * v, 0));
  return anchored.map((v) => v / norm);
}

function near(actual, expected, tol) {
  for (let i = 0; i < expected.length; i++) {
    if (Math.abs(actual[i] - expected[i]) > tol) {
      return false;
    }
  }
  return true;
}

// ================================================================ 4. 原子写与恢复顺序

{
  const load = makeLoader({});
  const { ProfileStore } = load('core/heart/ProfileStore');
  const store = ProfileStore.getInstance();
  store.init({ filesDir: '/sandbox' });
  const file = '/sandbox/heart_profile.json';

  const snapshot = { version: 1, dim: 4, hasTaste: true, taste: [1, 0, 0, 0], anchor: null, steps: 1,
    artistAff: [], albumAff: [], skips: [], exposure: [], blacklist: [] };
  const data = types.buildProfileData(snapshot, new types.HeartKeywordState(), 'x', new types.ProfileStats(), 111);

  // 4.1 防抖：save 之后不立即写
  store.save(data);
  assert.equal(files.has(file), false, '防抖期内不应写文件');
  store.flush();
  assert.ok(files.get(file).includes('"schema":2'), 'flush 后应有 v2 内容');

  // 4.2 写一半失败：正式文件保持上一版，tmp 清掉
  const before = files.get(file);
  failWrite = true;
  store.save({ ...data, savedAt: 222 });
  store.flush();
  failWrite = false;
  assert.equal(files.get(file), before, '失败时不能破坏正式文件');
  assert.equal(files.has(file + '.tmp'), false, '失败时 tmp 必须清掉');

  // 4.3 恢复配置：立即写，且作废还在防抖队列里的旧快照
  store.save({ ...data, savedAt: 333 });
  const restored = { ...data, savedAt: 444, desc: '恢复的画像' };
  assert.equal(store.restoreFromBackup(restored), true);
  store.flush();
  assert.ok(files.get(file).includes('恢复的画像'), '恢复应立即落盘');
  assert.ok(!files.get(file).includes('"savedAt":333'), '旧快照不能覆盖恢复结果');

  // 4.4 读到坏文件按「没有画像」处理，不抛
  files.set('/broken/heart_profile.json', 'not json');
  const fresh = new (load('core/heart/ProfileStore').ProfileStore)();
  fresh.init({ filesDir: '/broken' });
  assert.equal(fresh.takeBootSnapshot(), null);
  console.log('PASS 画像落盘：原子写、写失败不毁文件、恢复作废旧快照、坏文件不抛');
}

// ================================================================ 5. 反馈服务（种子系数）

{
  const calls = [];
  const profileStub = {
    seedVectors: (vecs) => calls.push(['seed', vecs.length]),
    apply: (doc, vec, kind, weight) => calls.push(['apply', kind, weight]),
    absorb: (doc, vec, weight) => calls.push(['absorb', weight]),
    recordExposure: () => calls.push(['exposure']),
    unlike: () => calls.push(['unlike']),
    reset: () => calls.push(['reset']),
  };
  const load = makeLoader({
    'core/heart/ProfileService': { ProfileService: { getInstance: () => profileStub } },
  });
  const { FeedbackService } = load('core/heart/FeedbackService');
  const feedback = FeedbackService.getInstance();
  const doc = { id: 'x' };
  const now = Date.now();

  // 5.1 普通会话：权重原样
  assert.equal(feedback.effectiveWeight(0.8, now), 0.8);
  feedback.onFeedback(doc, null, 3, 0.8);
  assert.deepEqual(calls.at(-1), ['apply', 3, 0.8]);

  // 5.2 种子会话：只有来自种子池的歌才 ×0.5（按 recallOrigin 归因）
  feedback.beginSeedSession(now);
  assert.equal(feedback.inSeedSession(now + 1000), true);
  const seedDoc = { id: 's1', recallOrigin: 'seed-kw' };
  assert.equal(feedback.effectiveWeight(0.8, now + 1000, true), 0.4);
  assert.equal(feedback.effectiveWeight(0.8, now + 1000, false), 0.8, '画像来源的反馈不打折');
  feedback.onFeedback(seedDoc, null, 3, 0.8);
  assert.deepEqual(calls.at(-1), ['apply', 3, 0.4]);
  feedback.onFeedback(doc, null, 3, 0.8);
  assert.deepEqual(calls.at(-1), ['apply', 3, 0.8], '普通歌在种子会话里仍是原值');

  // 5.3 种子会话过期后恢复原值；不会累乘
  assert.equal(feedback.effectiveWeight(0.8, now + 7 * 3600 * 1000, true), 0.8);
  assert.equal(feedback.effectiveWeight(1, now, true), 0.5, '1 × 0.5 = 0.5（不是 0.25）');

  // 5.4 导入歌单不受种子系数影响
  feedback.onAbsorb(doc, null, 0.3);
  assert.deepEqual(calls.at(-1), ['absorb', 0.3]);
  console.log('PASS 反馈服务：种子会话 ×0.5 只乘一次，导入不吃折扣');
}


// ================================================================ 6. 配置同步与 reset（P0-1/2/3）

{
  class FakeStore {
    constructor() {
      this.ready = true;
      this.latest = null;
      this.boot = null;
      this.restoredSavedAt = 0;
      this.cleared = 0;
      this.saves = 0;
    }
    init() {}
    takeBootSnapshot() { return this.boot; }
    currentSnapshot() { return this.latest; }
    save() { this.saves += 1; }
    saveDeferred(provider) { this.saves += 1; this.latest = provider(); }
    flush() {}
    restoreFromBackup(data) { this.restoredSavedAt = data.savedAt; this.latest = data; return true; }
    clear() { this.cleared += 1; this.latest = null; }
    exportText() { return ''; }
  }
  const store = new FakeStore();
  const settings = {
    ready: true,
    legacyCleared: 0,
    takeLegacyProfileFields: () => null,
    clearLegacyProfileFields: () => { settings.legacyCleared += 1; },
  };
  const load = makeLoader({
    'core/heart/ProfileStore': { ProfileStore: { getInstance: () => store } },
    'core/settings/RecommendSettings': { RecommendSettings: { getInstance: () => settings } },
  });
  const { ProfileService } = load('core/heart/ProfileService');
  const service = ProfileService.getInstance();
  service.init();

  const profile = (steps) => ({
    version: 1, dim: 4, hasTaste: false, taste: [0, 0, 0, 0], anchor: null, steps: steps,
    artistAff: [], albumAff: [], skips: [], exposure: [], blacklist: [],
  });
  store.latest = { schema: 2, savedAt: 12345, profile: profile(0), keywords: {}, desc: '', stats: {} };

  // 6.1 导出：savedAt 必须是「画像最后一次落盘时间」，不能每次取 now
  const first = JSON.parse(service.exportJson());
  const second = JSON.parse(service.exportJson());
  assert.equal(first.savedAt, 12345);
  assert.equal(second.savedAt, first.savedAt, '重复导出必须同一个 savedAt（否则同步指纹每轮都变）');

  // 6.2 导入：比画像自己的 savedAt，而不是网盘 exportedAt
  const remote = (savedAt) => JSON.stringify({
    schema: 2, savedAt: savedAt, profile: profile(7), keywords: {}, desc: '', stats: {},
  });
  assert.equal(service.importJson(remote(1000), 999999), false, '网盘 exportedAt 新但画像是旧的 → 保留本机');
  assert.equal(service.importJson(remote(20000), 20001), true, '画像本身更新 → 恢复');
  assert.equal(store.restoredSavedAt, 20000);

  // 6.3 reset：必须顺手清掉设置文件里的遗留画像字段，否则下次启动迁移会复活
  service.reset();
  assert.equal(settings.legacyCleared, 1, 'reset 要调用 clearLegacyProfileFields');
  assert.equal(store.cleared, 1, 'reset 要删画像文件');
  console.log('PASS 配置同步：导出 savedAt 稳定、按画像 savedAt 判新旧、reset 清遗留字段');
}

// ================================================================ 7. 防固化护栏（纯函数）

{
  const guards = loadPure('core/heart/HeartGuards');
  // 种子占比：40% 时 40 首种子 → 池子 100 首
  assert.equal(guards.seedShareTarget(0, 40), 0);
  assert.equal(guards.seedShareTarget(40, 40), 100);
  assert.equal(guards.seedShareTarget(3, 40), 8);
  assert.equal(guards.seedShareTarget(10, 40), 25);
  // 越界夹取：<20 按 20、>90 按 90
  assert.equal(guards.seedShareTarget(10, 5), 50);
  assert.equal(guards.seedShareTarget(10, 95), 12);
  // 同艺人每批上限
  assert.equal(guards.artistCapAllows(0, 2), true);
  assert.equal(guards.artistCapAllows(1, 2), true);
  assert.equal(guards.artistCapAllows(2, 2), false);
  assert.equal(guards.artistCapAllows(0, 0), true, '非法上限按 1 处理');
  assert.equal(guards.artistCapAllows(1, 0), false);
  console.log('PASS 防固化护栏：种子占比反算与同艺人上限');
}


// ================================================================ 8. 口味拉平（同艺人 + 风格封顶）

{
  const guards = loadPure('core/heart/HeartGuards');
  // 10 首：A 唱 5 首、其余 5 个歌手各 1 首；风格：古风 6 首、流行 4 首
  const names = ['n1','n2','n3','n4','n5','n6','n7','n8','n9','n10'];
  const singers = ['A','A','A','A','A','B','C','D','E','F'];
  const styles = ['古风','古风','古风','古风','古风','古风','流行','流行','流行','流行'];
  const opts = new guards.BalanceOptions();
  opts.maxPerArtist = 0; // 自动：max(2, ceil(10*0.03)) = 2
  opts.maxStyleShare = 0.4; // 风格上限 ceil(10*0.4)=4
  const r = guards.balanceIndices(names, singers, styles, opts);
  assert.equal(r.keep.length, 10);
  // A 最多 2 首：第 3 个 A 起被挡
  assert.equal(r.keep[0], true);
  assert.equal(r.keep[1], true);
  assert.equal(r.keep[2], false);
  assert.equal(r.keep[3], false);
  assert.equal(r.keep[4], false);
  // 古风 3 首（A×2 + B），流行 4 首（C/D/E/F），都没到 4 的上限
  assert.equal(r.keep[5], true);
  assert.equal(r.keep[6], true);
  assert.equal(r.droppedArtist, 3);
  assert.equal(r.droppedStyle, 0);

  // 单一风格封顶：6 首不同歌手、全是古风，上限 ceil(6*0.4)=3 → 后 3 首按风格挡掉
  const r3 = guards.balanceIndices(['a','b','c','d','e','f'], ['A','B','C','D','E','F'],
    ['古风','古风','古风','古风','古风','古风'], new guards.BalanceOptions());
  assert.deepEqual(r3.keep, [true, true, true, false, false, false]);
  assert.equal(r3.droppedStyle, 3);
  assert.equal(r3.droppedArtist, 0);

  // 全部不同艺人 / 无风格：一个都不该丢
  const r2 = guards.balanceIndices(['a','b','c'], ['A','B','C'], ['', '', ''], new guards.BalanceOptions());
  assert.deepEqual(r2.keep, [true, true, true]);
  assert.equal(r2.droppedArtist, 0);
  assert.equal(r2.droppedStyle, 0);
  console.log('PASS 口味拉平：同艺人上限与单一风格封顶');
}
console.log('ALL PASS heart profile refactor');
