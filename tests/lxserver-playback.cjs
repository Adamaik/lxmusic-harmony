/**
 * lxserver 播放模式（core/lxserver/LxServerApi.ets）的宿主回归。
 *
 * 不碰真实 HTTP：用假的 http.createHttp 按调用顺序回包，验证
 *   - 地址规范化 / 拼 URL
 *   - songInfo / 缓存 key 的构造
 *   - 「先 cache/select，未命中再 music/url，最后拼 download 代理」的流程与请求体
 */
const fs = require('fs');
const assert = require('assert');
const vm = require('vm');
const path = require('path');
const ts = require([process.env.DEVECO_TS, path.join(__dirname, '..', 'node_modules', 'typescript'),
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p => p && fs.existsSync(p)));

let calls = [];
let responder = null;

const httpStub = {
  RequestMethod: { POST: 'POST', GET: 'GET' },
  HttpDataType: { STRING: 1 },
  createHttp: () => ({
    request: async (url, options) => {
      calls.push({ url: String(url), options: options || {} });
      return responder(String(url), options || {});
    },
    destroy: () => {},
  }),
};

const scope = {
  exports: {},
  http: httpStub,
  hilog: { warn: () => {}, info: () => {}, error: () => {} },
  console: console,
  setTimeout: setTimeout,
  clearTimeout: clearTimeout,
};
const src = fs.readFileSync('entry/src/main/ets/core/lxserver/LxServerApi.ets', 'utf8')
  .replace(/^import .*;\r?\n/gm, '');
vm.runInNewContext(ts.transpileModule(src, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, scope);
const m = scope.exports;

const ok = (name, fn) => { fn(); };
ok('normalize', () => {
  assert.equal(m.normalizeLxServerBase('  http://10.0.0.2:9527/// '), 'http://10.0.0.2:9527');
  assert.equal(m.normalizeLxServerBase('ftp://x'), '');
  assert.equal(m.normalizeLxServerBase(''), '');
});
ok('url builders', () => {
  assert.equal(m.buildLxServerDownloadUrl('http://lx:9527/', 'https://cdn.example/a.mp3?x=1', 'tok'),
    'http://lx:9527/api/music/download?url=https%3A%2F%2Fcdn.example%2Fa.mp3%3Fx%3D1&inline=1&token=tok');
  assert.equal(m.buildLxServerCacheFileUrl('http://lx:9527', '/api/music/cache/file/admin/a.mp3?folder=music', 'tok'),
    'http://lx:9527/api/music/cache/file/admin/a.mp3?folder=music&token=tok');
});
ok('song key and song info', () => {
  const json = JSON.stringify({ songmid: '123', name: '歌', singer: '手', interval: '03:00' });
  const key = m.buildLxServerSongKey(json, 'kw', '歌', '手', '03:00', 'kw_123');
  assert.deepEqual(JSON.parse(JSON.stringify(key)), { source: 'kw', songmid: '123', name: '歌', singer: '手', interval: '03:00' });
  const key2 = m.buildLxServerSongKey(JSON.stringify({ name: '歌' }), 'kw', '歌', '手', '03:00', 'kw_999');
  assert.equal(key2.songmid, '999');
  const info = m.buildLxServerSongInfo(JSON.stringify({ songmid: '123' }), 'kw', '歌', '手', '03:00');
  assert.equal(info.source, 'kw');
});

(async () => {
  // --- 未命中缓存 -> /api/music/url -> download 代理 URL ---
  calls = [];
  responder = (url) => {
    if (url.endsWith('/api/user/login')) return { responseCode: 200, result: JSON.stringify({ success: true, token: 'tok123' }) };
    if (url.endsWith('/api/music/cache/select')) return { responseCode: 200, result: JSON.stringify({ exists: false }) };
    if (url.endsWith('/api/music/url')) return { responseCode: 200, result: JSON.stringify({ url: 'https://cdn.example/a.mp3', sourceName: '测试源' }) };
    throw new Error('unexpected url ' + url);
  };
  const api1 = new m.LxServerApi();
  const res = await api1.resolve('http://lx:9527/', 'admin', 'pw', true,
    JSON.stringify({ songmid: '123', name: '歌', singer: '手', interval: '03:00' }), 'kw', '128k', '歌', '手', '03:00', 'kw_123');
  assert.equal(res.quality, '128k');
  assert.equal(res.sourceName, '测试源');
  assert.equal(res.url, 'http://lx:9527/api/music/download?url=https%3A%2F%2Fcdn.example%2Fa.mp3&inline=1&token=tok123');
  assert.equal(calls.length, 3);
  assert.ok(calls[0].url.endsWith('/api/user/login'));
  assert.equal(JSON.parse(calls[0].options.extraData).username, 'admin');
  assert.equal(calls[2].options.header['x-user-token'], 'tok123');
  assert.equal(calls[2].options.header['x-user-name'], 'admin');
  const body = JSON.parse(calls[2].options.extraData);
  assert.equal(body.songInfo.source, 'kw');
  assert.equal(body.songInfo.songmid, '123');

  // --- 缓存命中：只查 cache/select（token 已缓存，不再 login）---
  calls = [];
  responder = (url) => {
    if (url.endsWith('/api/music/cache/select')) return { responseCode: 200, result: JSON.stringify({
      exists: true, url: '/api/music/cache/file/admin/a.mp3?folder=music', quality: 'flac', folder: 'music', memberIndex: 0 }) };
    throw new Error('unexpected url ' + url);
  };
  const r2 = await api1.resolve('http://lx:9527/', 'admin', 'pw', true,
    JSON.stringify({ songmid: '123', name: '歌', singer: '手', interval: '03:00' }), 'kw', '128k', '歌', '手', '03:00', 'kw_123');
  assert.equal(r2.quality, 'flac');
  assert.equal(r2.sourceName, 'lxserver 缓存');
  assert.equal(r2.url, 'http://lx:9527/api/music/cache/file/admin/a.mp3?folder=music&token=tok123');
  assert.equal(calls.length, 1);

  // --- 关掉服务器转发：直接用 upstream URL ---
  calls = [];
  const api2 = new m.LxServerApi();
  responder = (url) => {
    if (url.endsWith('/api/user/login')) return { responseCode: 200, result: JSON.stringify({ success: true, token: 't2' }) };
    if (url.endsWith('/api/music/cache/select')) return { responseCode: 200, result: JSON.stringify({ exists: false }) };
    if (url.endsWith('/api/music/url')) return { responseCode: 200, result: JSON.stringify({ url: 'https://cdn.example/b.mp3' }) };
    throw new Error('unexpected');
  };
  const r3 = await api2.resolve('http://lx:9527', 'admin', 'pw', false,
    JSON.stringify({ songmid: '321' }), 'kw', '128k', '歌', '手', '03:00', 'kw_321');
  assert.equal(r3.url, 'https://cdn.example/b.mp3');

  console.log('PASS production lxserver playback: login -> cache/select -> music/url -> download proxy URL, cache hit, direct mode');
})().catch(e => { console.error(e); process.exitCode = 1; });
