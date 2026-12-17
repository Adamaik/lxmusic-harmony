const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require(process.env.DEVECO_TS || 'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript');

const src = fs.readFileSync('entry/src/main/ets/core/source/SourceFailover.ets', 'utf8');
const start = src.indexOf('export function audioPlatformOfUrl');
const end = src.indexOf('/** 音源返回了别家平台的 CDN 地址', start);
assert.ok(start >= 0 && end > start, 'missing audioPlatformOfUrl');
const body = `${src.slice(start, end)}\nexports.audioPlatformOfUrl = audioPlatformOfUrl;\n`;
const scope = { exports: {} };
vm.runInNewContext(ts.transpileModule(body, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, scope);
const { audioPlatformOfUrl } = scope.exports;

assert.equal(audioPlatformOfUrl('http://car-er.kuwo.cn/5dc9/resource/1307392909/trackmedia/F000000OnoJ429PRRo_1.flac'), 'kw');
assert.equal(audioPlatformOfUrl('https://m701.music.126.net/obj/audio.mp3'), 'wy');
assert.equal(audioPlatformOfUrl('https://music.163.com/song/media/outer/url?id=1.mp3'), 'wy');
assert.equal(audioPlatformOfUrl('https://isure6.stream.qqmusic.qq.com/C600000n0KPQ0UnD83.m4a'), 'tx');
assert.equal(audioPlatformOfUrl('https://webfs.tx.kugou.com/audio.mp3'), 'kg');
assert.equal(audioPlatformOfUrl('https://freetyst.nf.migu.cn/audio.flac'), 'mg');
assert.equal(audioPlatformOfUrl('http://175.27.166.236/kgqq/qq.php?type=mp3&id=1'), '');
assert.equal(audioPlatformOfUrl('https://some.proxy.example/audio.mp3'), '');
assert.equal(audioPlatformOfUrl('not a url'), '');

console.log('PASS audio URL platform guard: Kuwo/NetEase/QQ/Kugou/Migu CDNs recognized, third-party proxies ignored');
