/**
 * 回归：lxserver 模式下「本机没装音源也能播放」这条链路的两个前置关卡。
 *
 * 用户场景：手机没导入任何音源（SourceEngine.isInited() === false），
 * 只开了 lxserver 播放模式并填好地址/账号/密码 —— 点歌必须能进解析环节，
 * 不能再被「请先导入并加载一个音源」和「没有可搜索的平台」挡回来。
 */
const fs = require('fs');
const assert = require('assert');
const vm = require('vm');
const path = require('path');
const ts = require([process.env.DEVECO_TS, path.join(__dirname, '..', 'node_modules', 'typescript'),
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p => p && fs.existsSync(p)));

const src = fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets', 'utf8');

// 1) 闸门源码断言：没音源时，只有 lxserver 没配好才报错
assert(src.includes('if (!engine.isInited() && !lxServerReady)'), 'gate must allow lxserver mode');

// 2) 抠出 lxServerConfigured + ensurePlayable 两段方法单独跑（它们依赖很少）
function slice(sig) {
  const s = src.indexOf(sig);
  assert(s >= 0, 'method not found: ' + sig);
  const e = src.indexOf('\n  }', s) + 4;
  return src.slice(s, e);
}
const methods = slice('private lxServerConfigured()') + '\n' + slice('private async ensurePlayable(');

let cfg = { on: false, url: '', user: '', pass: '' };
let resolveItemCalls = 0;
const settingsStub = {
  isLxServerEnabled: () => cfg.on,
  getLxServerUrl: () => cfg.url,
  getLxServerUser: () => cfg.user,
  getLxServerPassword: () => cfg.pass,
};
const scope = {
  exports: {}, console,
  PlaySettings: { getInstance: () => settingsStub },
  SourceEngine: { getInstance: () => ({ getSupportedSources: () => ({}) }) },
  isSearchSupported: () => true,
};
vm.runInNewContext(ts.transpileModule('export class Session { ' + methods + ' }', {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, scope);
const session = Object.assign(new scope.exports.Session(), {
  resolveItem: async () => { resolveItemCalls++; return { id: 'resolved' }; },
});

(async () => {
  const song = { id: 'kw_1', musicInfoJson: JSON.stringify({ songmid: '1' }), name: 'x', singer: 'y', source: 'kw' };

  // 没开 lxserver：ensurePlayable 走老路径（要本机音源搜索）
  cfg = { on: false, url: '', user: '', pass: '' };
  assert.equal(session.lxServerConfigured(), false);
  await session.ensurePlayable(song);
  assert.equal(resolveItemCalls, 1, 'off -> must use resolveItem');

  // 开了但没填全：仍不算配置好，走老路径
  cfg = { on: true, url: 'http://lx:9527', user: 'admin', pass: '' };
  assert.equal(session.lxServerConfigured(), false);
  await session.ensurePlayable(song);
  assert.equal(resolveItemCalls, 2);

  // 开且配置全：直通，不碰本机音源搜索（即使 SourceEngine 空）
  cfg = { on: true, url: 'http://lx:9527', user: 'admin', pass: 'pw' };
  assert.equal(session.lxServerConfigured(), true);
  const r = await session.ensurePlayable(song);
  assert.equal(r, song, 'configured -> must return item as-is');
  assert.equal(resolveItemCalls, 2, 'configured -> must NOT call resolveItem');

  // 开了但条目没有 musicInfo：仍走老路径（没有 musicInfo 时服务器也解析不了）
  await session.ensurePlayable({ id: 'z', musicInfoJson: '', name: 'z', singer: '', source: 'kw' });
  assert.equal(resolveItemCalls, 3);

  console.log('PASS production lxserver no-source gate: configured mode passes playAt gate and ensurePlayable without local music source');
})().catch(e => { console.error(e); process.exitCode = 1; });
