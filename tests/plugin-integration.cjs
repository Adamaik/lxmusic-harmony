const fs = require('fs'), vm = require('vm'), assert = require('assert');
const ts = require('C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript');
function load(file, scope) {
  const text = fs.readFileSync(file, 'utf8').replace(/^import .*;\r?\n/gm, '');
  const ctx = { exports: {}, ...scope };
  vm.runInNewContext(ts.transpileModule(text, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 } }).outputText, ctx);
  return ctx.exports;
}
const events = [], calls = [];
let records = [], result = '{}', fail = false, cancel = false;
const { fetchPluginLyric } = load('entry/src/main/ets/core/plugin/PluginLyrics.ets', {
  PluginRegistry: { getInstance: () => ({ list: () => records }) },
  PluginHost: { getInstance: () => ({ invoke: async (...args) => { calls.push(args); if (fail) throw Error('plugin crashed'); return result; } }) },
  DiagnosticLog: { getInstance: () => ({ event: (...args) => events.push(args) }) },
});
(async () => {
  const song = { id: 'a', name: 'song', singer: 'artist', source: 'wy', musicInfoJson: '{}' };
  assert.equal((await fetchPluginLyric(song, () => cancel)).lyric, ''); assert.equal(calls.length, 0);
  records = [{ enabled: false, manifest: { id: 'p', capabilities: ['lyrics.fetch'] } }];
  await fetchPluginLyric(song, () => cancel); assert.equal(calls.length, 0);
  records[0].enabled = true; result = JSON.stringify({ lyric: '[00:01.00]line', tlyric: 'translation' });
  assert.equal((await fetchPluginLyric(song, () => cancel)).lyric, '[00:01.00]line');
  assert.equal(JSON.parse(calls[0][2]).name, 'song');
  fail = true; assert.equal((await fetchPluginLyric(song, () => cancel)).lyric, ''); assert(events.some(e => e[2] === 'lyrics.fallback'));
  fail = false; result = '{broken'; assert.equal((await fetchPluginLyric(song, () => cancel)).lyric, '');
  result = JSON.stringify({ lyric: { invalid: true } }); assert.equal((await fetchPluginLyric(song, () => cancel)).lyric, '');
  cancel = true; const before = calls.length; await fetchPluginLyric(song, () => cancel); assert.equal(calls.length, before);
  let body = '', status = 200, destroyed = 0, opts;
  const { PluginCatalog } = load('entry/src/main/ets/core/plugin/PluginCatalog.ets', {
    util: { TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text); } } },
    http: { RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 1 }, createHttp: () => ({
      request: async (url, options) => { opts = options; return { result: body, responseCode: status }; }, destroy: () => destroyed++,
    }) },
    DiagnosticLog: { getInstance: () => ({ event() {}, newId: () => 'download' }) },
  });
  const catalog = PluginCatalog.getInstance();
  await assert.rejects(catalog.download('http://example.test/plugin.json'));
  await assert.rejects(catalog.download('https://user:secret@example.test/plugin.json'));
  status = 302; await assert.rejects(catalog.download('https://example.test/plugin.json')); assert.equal(opts.maxRedirects, 0); assert.equal(destroyed, 1);
  status = 200;
  const entry = { id: 'test.plugin', name: 'Test', description: '', version: '1.0.0', url: 'https://example.test/plugin.json' };
  body = JSON.stringify({ schemaVersion: 1, plugins: [entry] }); assert.equal((await catalog.load('https://example.test/catalog.json')).length, 1);
  body = JSON.stringify({ schemaVersion: 1, plugins: [entry, entry] }); await assert.rejects(catalog.load('https://example.test/catalog.json'));
  body = JSON.stringify({ schemaVersion: 2, plugins: [] }); await assert.rejects(catalog.load('https://example.test/catalog.json'));
  const player = fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets', 'utf8');
  assert(player.includes('await fetchPluginLyric(item, () => token !== this.playToken)'));
  console.log('PASS production plugin lyric fallback/cancel/invalid result and catalog HTTP/validation');
})().catch(e => { console.error(e); process.exitCode = 1; });
