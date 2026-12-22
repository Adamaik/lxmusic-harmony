/**
 * 全真仿真自动切源压测引擎
 *
 * 直接加载生产代码（lx_utils.js / lx_preload.js / SourceEngine.ets /
 * SourceFailover.ets / SourceRouter.ets / PlatformHealth.ets），
 * 在 Node vm 中搭建仿真 ArkWeb 沙箱宿主与可控 LxHttp 网络层，
 * 对自动切换音源全链路进行确定性场景 + 50 轮随机混沌压测。
 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require([
  process.env.DEVECO_TS,
  path.join(__dirname, '..', 'node_modules', 'typescript'),
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
].find((p) => p && fs.existsSync(p)));

function readRepo(rel) {
  return fs.readFileSync(path.join(__dirname, '..', rel), 'utf8');
}

function compileTs(source) {
  return ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  }).outputText;
}

function createSimHarness() {
  const utilsJs = readRepo('entry/src/main/resources/rawfile/lx_utils.js');
  const preloadJs = readRepo('entry/src/main/resources/rawfile/lx_preload.js');

  // 1. 编译生产 SourceRouter & PlatformHealth
  const routerScope = { exports: {}, Date, hilog: { info() {}, warn() {} } };
  vm.runInNewContext(compileTs(readRepo('entry/src/main/ets/core/source/SourceRouter.ets').replace(/^import .*;\r?\n/gm, '')), routerScope);
  const router = new routerScope.exports.SourceRouter();
  let routerDisk = '';
  router.init({ loadRouter: () => routerDisk, saveRouter: (s) => { routerDisk = s; } }, []);

  const healthScope = { exports: {}, Date };
  vm.runInNewContext(compileTs(readRepo('entry/src/main/ets/core/player/PlatformHealth.ets').replace(/^import .*;\r?\n/gm, '')), healthScope);
  const health = new healthScope.exports.PlatformHealth();

  // 2. 仿真网络层（追踪 inFlight / abortedCount / 响应延迟与错误）
  const net = {
    inFlight: new Map(),
    abortedCount: 0,
    totalRequests: 0,
    handlers: new Map(),
    resetStats() {
      this.abortedCount = 0;
      this.totalRequests = 0;
    },
  };

  function lxRequest(url, options, onSuccess, onError) {
    net.totalRequests += 1;
    const reqId = `http_${net.totalRequests}`;
    let finished = false;
    let timer = null;
    const handle = {
      abort() {
        if (finished) return;
        finished = true;
        if (timer) clearTimeout(timer);
        net.inFlight.delete(reqId);
        net.abortedCount += 1;
        onError('aborted');
      },
    };
    net.inFlight.set(reqId, handle);

    let matchedHandler = null;
    for (const [prefix, fn] of net.handlers.entries()) {
      if (url.startsWith(prefix)) {
        matchedHandler = fn;
        break;
      }
    }
    const plan = matchedHandler ? matchedHandler(url, options) : { delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn.example/default.mp3' }) };
    if (plan.hang) {
      // 永不回调，等待 abort()
      return handle;
    }
    timer = setTimeout(() => {
      if (finished) return;
      finished = true;
      net.inFlight.delete(reqId);
      if (plan.networkError) {
        onError(plan.networkError);
      } else {
        onSuccess({
          ok: plan.statusCode >= 200 && plan.statusCode < 300,
          statusCode: plan.statusCode || 200,
          statusMessage: plan.statusCode === 403 ? 'Forbidden' : 'OK',
          headers: {},
          body: plan.body ?? '',
        });
      }
    }, plan.delayMs ?? 5);
    return handle;
  }

  // 3. 仿真 ArkWeb 沙箱
  let sandboxCtx = null;
  let bridgeObj = null;
  const sandboxListeners = { error: new Set(), unhandledrejection: new Set() };
  function resetSandbox() {
    sandboxListeners.error.clear();
    sandboxListeners.unhandledrejection.clear();
    sandboxCtx = vm.createContext({
      console: { log() {}, info() {}, warn() {}, error() {}, debug() {} },
      setTimeout,
      clearTimeout,
      addEventListener(type, fn) {
        if (sandboxListeners[type]) sandboxListeners[type].add(fn);
      },
      removeEventListener(type, fn) {
        if (sandboxListeners[type]) sandboxListeners[type].delete(fn);
      },
      lxBridge: {
        postMessage(action, dataJson) {
          if (bridgeObj) bridgeObj.postMessage(action, dataJson);
        },
      },
    });
    sandboxCtx.window = sandboxCtx;
    sandboxCtx.globalThis = sandboxCtx;
  }
  resetSandbox();

  let jsHangNext = false;
  const controller = {
    async runJavaScript(js) {
      if (jsHangNext && js.includes('hang_js_forever')) {
        return new Promise(() => {});
      }
      try {
        const res = vm.runInContext(js, sandboxCtx);
        return res === undefined ? 'null' : JSON.stringify(res);
      } catch (e) {
        return JSON.stringify(String((e && e.message) || e));
      }
    },
    async runJavaScriptExt(buf) {
      const js = Buffer.from(buf).toString('utf8');
      return this.runJavaScript(js);
    },
    registerJavaScriptProxy() {},
    refresh() {},
  };

  // 4. 编译生产 SourceEngine（缩比例超时以便快速压测）
  const scripts = new Map();
  let activeRecord = null;
  const mockStore = {
    init() {},
    isReady: () => true,
    list: () => Array.from(scripts.values()).map((s) => s.info),
    find: (id) => (scripts.has(id) ? scripts.get(id).info : null),
    getScript: (id) => scripts.get(id).code,
    hasScript: (id) => scripts.has(id),
    loadActive: () => activeRecord,
    saveActive: (id, env) => { activeRecord = { id, env }; },
    clearActive: () => { activeRecord = null; },
    setUpdateUrl: () => false,
  };

  let engineSrc = readRepo('entry/src/main/ets/core/source/SourceEngine.ets')
    .replace(/^import .*;\r?\n/gm, '')
    .replace('const PAGE_READY_TIMEOUT: number = 10000;', 'const PAGE_READY_TIMEOUT: number = 100;')
    .replace('const INIT_TIMEOUT: number = 65000;', 'const INIT_TIMEOUT: number = 400;')
    .replace('const REQUEST_TIMEOUT: number = 60000;', 'const REQUEST_TIMEOUT: number = 400;')
    .replaceAll('await this.delay(150);', 'await this.delay(5);')
    .replace('private store: SourceStore = new SourceStore();', 'private store: any = mockStore;');

  const engineScope = {
    exports: {},
    Date,
    Math,
    JSON,
    setTimeout,
    clearTimeout,
    mockStore,
    lxRequest,
    utf8Bytes: (s) => Array.from(Buffer.from(s, 'utf8')),
    looksLikeEsm: () => false,
    util: { TextDecoder: { create: () => ({ decodeToString: (x) => x }) } },
    hilog: { info() {}, warn() {}, error() {} },
    DiagnosticLog: { getInstance: () => ({ newId: () => 'diag', event() {} }) },
    SourceRouter: { getInstance: () => router },
    MAX_SCRIPT_SIZE: 9 * 1024 * 1024,
    buildSourceInfo: (code) => ({ id: 'x', name: 'x', version: '1', author: '', description: '', homepage: '' }),
    sourceMetaKey: (i) => i.id,
  };
  vm.runInNewContext(compileTs(engineSrc), engineScope);
  const engine = new engineScope.exports.SourceEngine();
  engine.prepared = true;
  engine.utilsJs = utilsJs;
  engine.preloadJs = preloadJs;
  engine.sandboxAssetsMissing = false;
  bridgeObj = {
    postMessage(action, dataJson) {
      engine.handleBridgeMessage(action, dataJson);
    },
  };
  engine.attach(controller, bridgeObj);
  engine.onPageEnd();

  // 5. 编译生产 SourceFailover（缩比例超时：LOAD=80ms, FIRST=90ms, NEXT=70ms, SINGLE=220ms, BUDGET=220ms, LAST_CHANCE=220ms）
  const events = [];
  let autoSwitch = true;
  const failoverSrc = readRepo('entry/src/main/ets/core/source/SourceFailover.ets')
    .replace(/^import .*;\r?\n/gm, '')
    .replace('const FIRST_TIMEOUT_MS: number = 7000;', 'const FIRST_TIMEOUT_MS: number = 90;')
    .replace('const NEXT_TIMEOUT_MS: number = 5000;', 'const NEXT_TIMEOUT_MS: number = 70;')
    .replace('const SINGLE_TIMEOUT_MS: number = 25000;', 'const SINGLE_TIMEOUT_MS: number = 220;')
    .replace('const BUDGET_MS: number = 15000;', 'const BUDGET_MS: number = 450;')
    .replace('const LOAD_TIMEOUT_MS: number = 6000;', 'const LOAD_TIMEOUT_MS: number = 80;')
    .replace('const RESTORE_TIMEOUT_MS: number = 5000;', 'const RESTORE_TIMEOUT_MS: number = 60;')
    .replace('const LAST_CHANCE_TIMEOUT_MS: number = 25000;', 'const LAST_CHANCE_TIMEOUT_MS: number = 220;');

  const failoverScope = {
    exports: {},
    Date,
    Math,
    hilog: { info() {}, warn() {} },
    DiagnosticLog: { getInstance: () => ({ newId: () => 'route-sim', event: (...args) => events.push(args) }) },
    PlaySettings: { getInstance: () => ({ isAutoSourceSwitch: () => autoSwitch }) },
    PlatformHealth: { getInstance: () => health },
    SEARCH_PLATFORMS: ['tx', 'wy', 'kw', 'kg', 'mg'],
    pickQuality: (json, platform, q) => q,
    SourceEngine: { getInstance: () => engine },
    SourceRouter: { getInstance: () => router },
  };
  vm.runInNewContext(compileTs(failoverSrc), failoverScope);

  function addSource(id, name, code, disabled = false) {
    scripts.set(id, {
      info: { id, name, version: '1.0', author: 'sim', description: '', homepage: '', disabled },
      code,
    });
  }

  function clearSources() {
    scripts.clear();
  }

  return {
    engine,
    router,
    health,
    net,
    events,
    sandboxCtx,
    sandboxListeners,
    addSource,
    clearSources,
    setAutoSwitch: (v) => { autoSwitch = v; },
    setJsHang: (v) => { jsHangNext = v; },
    resolve: (platform = 'tx', quality = '320k', hooks = {}, wantQuality = '') =>
      failoverScope.exports.resolveUrlWithSourceFailover(
        JSON.stringify({ songmid: '123', name: 'Test', singer: 'Tester' }),
        platform,
        quality,
        hooks,
        wantQuality,
      ),
  };
}

// 辅助：构造真实洛雪自定义源脚本
function makeScript({ platforms = { tx: ['128k', '320k', 'flac'] }, initHang = false, initThrow = false, noHandler = false, apiUrl = 'https://api.sim/ok' }) {
  if (initThrow) {
    return `throw new Error('init crashed');`;
  }
  const sourcesObj = {};
  for (const [p, qs] of Object.entries(platforms)) {
    sourcesObj[p] = { type: 'music', actions: ['musicUrl'], qualitys: qs };
  }
  return `
    ${noHandler ? '' : `lx.on(lx.EVENT_NAMES.request, ({ source, action, info }) => {
      return new Promise((resolve, reject) => {
        lx.request('${apiUrl}/' + source + '/' + info.type, { method: 'get' }, (err, resp) => {
          if (err) return reject(err);
          if (resp.statusCode >= 400) return reject(new Error('HTTP ' + resp.statusCode));
          try {
            const d = JSON.parse(resp.body);
            resolve(d.url || '');
          } catch (e) {
            reject(e);
          }
        });
      });
    });`}
    ${initHang ? '// hang forever' : `lx.send(lx.EVENT_NAMES.inited, { sources: ${JSON.stringify(sourcesObj)} });`}
  `;
}

async function runTests() {
  // 场景 1：死源初始化挂死（永不 inited）→ 在 LOAD_TIMEOUT_MS 内超时并切到好源成功播放，绝不卡死
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/good', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/good.mp3' }) }));
    sim.addSource('dead_init', 'DeadInit', makeScript({ initHang: true }));
    sim.addSource('good', 'Good', makeScript({ apiUrl: 'https://api.sim/good' }));
    const t0 = Date.now();
    const res = await sim.resolve('tx', '320k', { isPlayback: true });
    const elapsed = Date.now() - t0;
    assert.equal(res.sourceId, 'good');
    assert.equal(res.url, 'https://cdn/good.mp3');
    assert(elapsed < 350, `死源初始化应快速超时切换，实际耗时 ${elapsed}ms`);
  }

  // 场景 2：坏源脚本抛异常 / 未注册 handler / 返回空链 → 快速跳过并切到好源
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/empty', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: '' }) }));
    sim.net.handlers.set('https://api.sim/good', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/ok2.mp3' }) }));
    sim.addSource('throw_src', 'Throw', makeScript({ initThrow: true }));
    sim.addSource('no_handler', 'NoHandler', makeScript({ noHandler: true }));
    sim.addSource('empty_src', 'Empty', makeScript({ apiUrl: 'https://api.sim/empty' }));
    sim.addSource('good', 'Good', makeScript({ apiUrl: 'https://api.sim/good' }));
    const res = await sim.resolve('tx', '320k', { isPlayback: true });
    assert.equal(res.sourceId, 'good');
    assert.equal(res.url, 'https://cdn/ok2.mp3');
  }

  // 场景 3：403 坏源 + 超时慢源 + 正常好源 → 好源胜出，403 进冷却，慢源不进冷却仅降级，下次好源排第一
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/403', () => ({ delayMs: 5, statusCode: 403, body: 'forbidden' }));
    sim.net.handlers.set('https://api.sim/slow', () => ({ hang: true }));
    sim.net.handlers.set('https://api.sim/good', () => ({ delayMs: 10, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/ok3.mp3' }) }));
    sim.addSource('bad403', 'Bad403', makeScript({ apiUrl: 'https://api.sim/403' }));
    sim.addSource('slow', 'Slow', makeScript({ apiUrl: 'https://api.sim/slow' }));
    sim.addSource('good', 'Good', makeScript({ apiUrl: 'https://api.sim/good' }));

    const res1 = await sim.resolve('tx', '320k', { isPlayback: true });
    assert.equal(res1.sourceId, 'good');
    assert.equal(sim.health.isCooling('bad403', 'tx'), true, '403 应进冷却');
    assert.equal(sim.health.isCooling('slow', 'tx'), false, '超时慢源不应进冷却');
    assert.equal(sim.router.failStreakOf('slow', 'tx') >= 1, true, '慢源应记路由失败');

    // 第二次解析：good 排在第一位，0 切换直接命中
    let switched = 0;
    const res2 = await sim.resolve('tx', '320k', { isPlayback: true, onSwitch: () => { switched += 1; } });
    assert.equal(res2.sourceId, 'good');
    assert.equal(switched, 0, '好源已粘住，第二次应 0 切换');
  }

  // 场景 4：连续快速切歌（loadSource 期间与 getMusicUrl 期间打断）→ 旧请求立刻 reject，最新切歌成功
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/s1', () => ({ hang: true }));
    sim.net.handlers.set('https://api.sim/s2', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/s2.mp3' }) }));
    sim.addSource('s1', 'S1', makeScript({ apiUrl: 'https://api.sim/s1' }));
    sim.addSource('s2', 'S2', makeScript({ apiUrl: 'https://api.sim/s2' }));
    await sim.engine.loadSource('s1');

    let cancel1 = false;
    const p1 = sim.resolve('tx', '320k', { isPlayback: true, isCancelled: () => cancel1 }).then(() => null, (e) => e);
    await new Promise((r) => setTimeout(r, 15));
    cancel1 = true;
    const p2 = sim.resolve('tx', '320k', { isPlayback: true, skipSources: ['s1'] });
    const [err1, res2] = await Promise.all([p1, p2]);
    assert(err1 && typeof err1.message === 'string', '被切歌打断的旧请求应 reject');
    assert.equal(res2.sourceId, 's2');
    assert.equal(sim.health.isCooling('s1', 'tx'), false, '被切歌打断不应误记冷却');
  }

  // 场景 5：播放 loadSource 期间后台下载并发请求 → hasPendingResolve() 为 true，后台下载让位不打断播放
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/s2', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/s2.mp3' }) }));
    sim.addSource('s1', 'S1', makeScript({ initHang: true }));
    sim.addSource('s2', 'S2', makeScript({ apiUrl: 'https://api.sim/s2' }));
    const loadP = sim.engine.loadSource('s1', 80).catch(() => {});
    assert.equal(sim.engine.hasPendingResolve(), true, 'loadSource 期间 hasPendingResolve 必须为 true');
    // 后台下载（isPlayback: false）尝试切到 s2，应被让位跳过
    const dlRes = await sim.resolve('tx', '320k', { isPlayback: false, skipSources: ['s1'] }).then(() => 'ok', () => 'skipped');
    assert.equal(dlRes, 'skipped');
    await loadP;
  }

  // 场景 6：全源明确 403 报错 → 跳过 lastChance 快速失败；全源慢超时 → lastChance 仍能兜底成功
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/403a', () => ({ delayMs: 5, statusCode: 403, body: 'no' }));
    sim.net.handlers.set('https://api.sim/403b', () => ({ delayMs: 5, statusCode: 403, body: 'no' }));
    sim.addSource('a403', 'A403', makeScript({ apiUrl: 'https://api.sim/403a' }));
    sim.addSource('b403', 'B403', makeScript({ apiUrl: 'https://api.sim/403b' }));
    await sim.engine.loadSource('a403');
    const t0 = Date.now();
    const err = await sim.resolve('tx', '320k', { isPlayback: true }).then(() => null, (e) => e);
    assert(err && typeof err.message === 'string');
    assert(Date.now() - t0 < 180, '全源明确 403 应跳过 220ms lastChance 快速失败');
  }
  {
    const sim = createSimHarness();
    let count = 0;
    sim.net.handlers.set('https://api.sim/slow_ok', () => {
      count += 1;
      // 第一次在 90ms 超时后才回，第二次（lastChance 220ms）在 110ms 成功
      return { delayMs: 110, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/slow_ok.mp3' }) };
    });
    sim.net.handlers.set('https://api.sim/bad', () => ({ delayMs: 5, statusCode: 403, body: 'no' }));
    sim.addSource('a_slow', 'ASlow', makeScript({ apiUrl: 'https://api.sim/slow_ok' }));
    sim.addSource('b_bad', 'BBad', makeScript({ apiUrl: 'https://api.sim/bad' }));
    // 让 b_bad 先排第一、a_slow 为 previousId，这样 a_slow 不会在首轮拿长预算，而是走 lastChance 兜底
    await sim.engine.loadSource('a_slow');
    sim.router.markSuccess('b_bad', 'tx', 1);
    const res = await sim.resolve('tx', '320k', { isPlayback: true });
    assert.equal(res.sourceId, 'a_slow');
    assert.equal(res.url, 'https://cdn/slow_ok.mp3');
  }

  // 场景 7：超时后孤儿 HTTP 请求被中止（abortedCount > 0, inFlight === 0），且迟到响应不污染新源
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/hang', () => ({ hang: true }));
    sim.net.handlers.set('https://api.sim/good', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/clean.mp3' }) }));
    sim.addSource('hang', 'Hang', makeScript({ apiUrl: 'https://api.sim/hang' }));
    sim.addSource('good', 'Good', makeScript({ apiUrl: 'https://api.sim/good' }));
    await sim.engine.loadSource('hang');
    const res = await sim.resolve('tx', '320k', { isPlayback: true });
    assert.equal(res.sourceId, 'good');
    assert(sim.net.abortedCount > 0, '超时/换源后孤儿 HTTP 请求必须被 abort');
    assert.equal(sim.net.inFlight.size, 0, '完成后不应残留未释放的 inFlight 请求');
  }

  // 场景 8：50 轮随机混沌压测
  {
    const sim = createSimHarness();
    let seed = 42;
    const rand = () => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed / 4294967296;
    };
    const kinds = ['good', 'slow', '403', 'empty', 'initHang'];
    for (let round = 0; round < 50; round++) {
      sim.clearSources();
      sim.net.handlers.clear();
      const count = 4 + Math.floor(rand() * 3);
      let hasGood = false;
      for (let i = 0; i < count; i++) {
        const kind = (i === count - 1 && !hasGood) ? 'good' : kinds[Math.floor(rand() * kinds.length)];
        if (kind === 'good') hasGood = true;
        const id = `r${round}_s${i}`;
        const url = `https://api.sim/${id}`;
        if (kind === 'good') sim.net.handlers.set(url, () => ({ delayMs: 2 + Math.floor(rand() * 10), statusCode: 200, body: JSON.stringify({ url: `https://cdn/${id}.mp3` }) }));
        if (kind === 'slow') sim.net.handlers.set(url, () => ({ hang: true }));
        if (kind === '403') sim.net.handlers.set(url, () => ({ delayMs: 3, statusCode: 403, body: 'no' }));
        if (kind === 'empty') sim.net.handlers.set(url, () => ({ delayMs: 3, statusCode: 200, body: JSON.stringify({ url: '' }) }));
        sim.addSource(id, id, makeScript({ initHang: kind === 'initHang', apiUrl: url }));
      }
      const res = await sim.resolve('tx', '320k', { isPlayback: true });
      assert(res.url.startsWith('https://cdn/'), `第 ${round} 轮混沌压测失败`);
      assert.equal(sim.net.inFlight.size, 0, `第 ${round} 轮存在未清理的 inFlight 请求`);
    }
  }

  // 场景 9：验证 PlaySession.ets 中冷却判断与自动切换记账逻辑
  {
    const ps = readRepo('entry/src/main/ets/core/player/PlaySession.ets');
    assert(ps.includes('hasHealthyAlternate'), 'PlaySession 应检查是否存在其他健康音源');
    assert(ps.includes("caughtErr.message.includes('SOURCE_LOAD_SUPERSEDED')"), 'PlaySession 应识别 SOURCE_LOAD_SUPERSEDED 避免继续降档');
    assert(ps.includes('!PlaySettings.getInstance().isAutoSourceSwitch()'), 'PlaySession 仅在单源模式下对 loadedId 记平台失败');
    assert(ps.includes('const canAutoSwitch: boolean = PlaySettings.getInstance().isAutoSourceSwitch() && engine.listSources().length > 0;'), 'PlaySession.playAt 在自动切换开启且有启用音源时不应被 !engine.isInited() 挡死');
    assert(ps.includes('SEARCH_PLATFORMS.includes(item.source) && engine.listSources().length > 0'), 'PlaySession.ensurePlayable 应放行带 musicInfoJson 的条目交给 SourceFailover');
  }

  // 场景 10：旧源异步错误与换源套娃隔离（监听器不堆积、__lx_raw_setTimeout__ 不套娃、旧 scriptKey 错误不杀新源）
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/good', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/good10.mp3' }) }));
    for (let i = 0; i < 5; i++) {
      sim.addSource(`s_${i}`, `S${i}`, makeScript({ apiUrl: 'https://api.sim/good' }));
      await sim.engine.loadSource(`s_${i}`);
    }
    assert.equal(sim.sandboxListeners.error.size, 1, '连续换源后 error 监听器不能堆积');
    assert.equal(sim.sandboxListeners.unhandledrejection.size, 1, '连续换源后 unhandledrejection 监听器不能堆积');
    assert.equal(sim.sandboxCtx.__lx_raw_setTimeout__, setTimeout, '__lx_raw_setTimeout__ 应保持原生 setTimeout，不能套娃');

    // 向宿主注入一条带旧 scriptKey 的 scriptError，不能影响当前已加载的源
    sim.engine.handleBridgeMessage('scriptError', JSON.stringify({ message: 'old source crash', scriptKey: 'old_key_xyz' }));
    const res = await sim.resolve('tx', '320k', { isPlayback: true });
    assert.equal(res.url, 'https://cdn/good10.mp3');
  }

  // 场景 11：坏源耗光总预算导致 previousId 未被主循环试到时，lastChance 仍能兜底命中 previousId
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/prev_ok', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/prev_ok.mp3' }) }));
    sim.addSource('prev_ok', 'PrevOK', makeScript({ apiUrl: 'https://api.sim/prev_ok' }));
    for (let i = 0; i < 7; i++) {
      sim.addSource(`hang_${i}`, `Hang${i}`, makeScript({ initHang: true }));
      sim.router.markSuccess(`hang_${i}`, 'tx', 1);
    }
    // 当前加载的是 prev_ok，但路由表把 7 个 hang_* 排在前面，总预算 450ms 在第 6 个就耗尽，prev_ok 在主循环一次都没被试到
    await sim.engine.loadSource('prev_ok');
    const res = await sim.resolve('tx', '320k', { isPlayback: true });
    assert.equal(res.sourceId, 'prev_ok');
    assert.equal(res.url, 'https://cdn/prev_ok.mp3');
  }

  // 场景 12：lastResponseExcerpt 不跨源串味
  {
    const sim = createSimHarness();
    sim.net.handlers.set('https://api.sim/403_excerpt', () => ({ delayMs: 5, statusCode: 403, body: 'auth_denied_403' }));
    sim.net.handlers.set('https://api.sim/timeout_only', () => ({ hang: true }));
    sim.addSource('src_403', 'Src403', makeScript({ apiUrl: 'https://api.sim/403_excerpt' }));
    sim.addSource('src_timeout', 'SrcTimeout', makeScript({ apiUrl: 'https://api.sim/timeout_only' }));
    await sim.engine.loadSource('src_403');
    const err = await sim.resolve('tx', '320k', { isPlayback: true }).then(() => null, (e) => e);
    assert(err && typeof err.message === 'string');
    assert(!err.message.includes('auth_denied_403'), '第二个源超时不应串味带上第一个源的 403 响应摘要');
    assert.equal(sim.health.isCooling('src_timeout', 'tx'), false, '超时源不应因串味被误判进冷却');
  }

  // 场景 13：ArkWeb runJavaScript 挂死时 loadSource 严格按预算超时并切到好源
  {
    const sim = createSimHarness();
    sim.setJsHang(true);
    sim.net.handlers.set('https://api.sim/good13', () => ({ delayMs: 5, statusCode: 200, body: JSON.stringify({ url: 'https://cdn/good13.mp3' }) }));
    sim.addSource('js_hang', 'JsHang', `/* hang_js_forever */`);
    sim.addSource('good13', 'Good13', makeScript({ apiUrl: 'https://api.sim/good13' }));
    const t0 = Date.now();
    const res = await sim.resolve('tx', '320k', { isPlayback: true });
    assert.equal(res.sourceId, 'good13');
    assert.equal(res.url, 'https://cdn/good13.mp3');
    assert(Date.now() - t0 < 300, 'runJavaScript 挂死应在 LOAD_TIMEOUT_MS 内超时切换');
  }

  // 场景 14：LxHttp 零句柄泄漏验证（成功 / 失败 / 超时 / abort 四种结局均精确 destroy 1 次）
  {
    const cases = ['success', 'error', 'timeout', 'abort'];
    for (const mode of cases) {
      let destroyCount = 0;
      const lxHttpScope = {
        exports: {},
        Date,
        JSON,
        setTimeout,
        clearTimeout,
        hilog: { info() {}, warn() {}, error() {} },
        DiagnosticLog: { getInstance: () => ({ newId: () => 'h', event() {} }) },
        http: {
          RequestMethod: { GET: 'GET', POST: 'POST', HEAD: 'HEAD', PUT: 'PUT', DELETE: 'DELETE', OPTIONS: 'OPTIONS', TRACE: 'TRACE', CONNECT: 'CONNECT' },
          HttpDataType: { STRING: 0, ARRAY_BUFFER: 2 },
          createHttp: () => ({
            request: () => {
              if (mode === 'success') return Promise.resolve({ responseCode: 200, header: {}, result: '{"ok":1}' });
              if (mode === 'error') return Promise.reject({ code: 1, message: 'net err' });
              return new Promise(() => {});
            },
            destroy: () => { destroyCount += 1; },
          }),
        },
      };
      vm.runInNewContext(compileTs(readRepo('entry/src/main/ets/core/source/LxHttp.ets').replace(/^import .*;\r?\n/gm, '')), lxHttpScope);
      await new Promise((resolve) => {
        const handle = lxHttpScope.exports.lxRequest(
          'https://example.com/test',
          { timeout: mode === 'timeout' ? 20 : 200 },
          () => resolve(),
          () => resolve(),
        );
        if (mode === 'abort') {
          setTimeout(() => { handle.abort(); resolve(); }, 10);
        }
      });
      assert.equal(destroyCount, 1, `LxHttp 在 ${mode} 模式下必须精确调用 destroy() 1 次`);
    }
  }

  // 场景 15：PlaySession.prefetchNext 防抢占与防误杀验证
  {
    const ps = readRepo('entry/src/main/ets/core/player/PlaySession.ets');
    assert(ps.includes('if (!engine.isInited() || engine.hasPendingResolve())'), 'prefetchNext 在沙箱忙碌时应让位');
    assert(ps.includes('const prefetchSourceId: string = engine.getLoadedSourceId();'), 'prefetchNext 应捕获发起时的音源 id');
    assert(ps.includes('if (!isSlowOrSuperseded)'), 'prefetchNext 超时或切歌/换源顶替时不应误杀冷却');
  }

  allPassed = true;
  console.log('PASS source-failover-engine-sim: all 15 deterministic & 50-round chaos scenarios passed');
}

let allPassed = false;
process.on('beforeExit', () => {
  if (!allPassed) {
    console.error('FAIL source-failover-engine-sim: exited prematurely with unsettled promise');
    process.exit(1);
  }
});

runTests().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
