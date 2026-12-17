const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require(process.env.DEVECO_TS || 'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript');

const src = fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets', 'utf8');
function slice(start, end) {
  const a = src.indexOf(start);
  const b = src.indexOf(end, a);
  assert.ok(a >= 0 && b > a, `missing source region: ${start}`);
  return src.slice(a, b);
}

// Pull the production matching helpers (not a reimplementation) and run them.
const body = `
const SINGER_SEPARATORS = /、|&|;|；|\\/|,|，|\\|/;
function intervalMs(value) {
  const parts = String(value).split(':');
  if (parts.length !== 2) return 0;
  const minutes = parseInt(parts[0], 10);
  const seconds = parseInt(parts[1], 10);
  return isNaN(minutes) || isNaN(seconds) ? 0 : (minutes * 60 + seconds) * 1000;
}
${slice('function strictKey', 'const VERSION_MARKER_WORDS')}
${slice('const VERSION_MARKER_WORDS', 'function strictlySameSong')}
${slice('function strictlySameSong', 'function strictMatch')}
${slice('function strictMatch', 'const TRANSLATION_DURATION_TOLERANCE_MS')}
${slice('const TRANSLATION_DURATION_TOLERANCE_MS', '/** 两组歌手')}
exports.strictlySameSong = strictlySameSong;
exports.strictMatch = strictMatch;
`;
const scope = { exports: {} };
vm.runInNewContext(ts.transpileModule(body, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, scope);
const { strictlySameSong, strictMatch } = scope.exports;

const item = (name, singer, interval) => ({ name, singer, interval });
const candidate = (name, singer, interval) => ({ name, singer, interval });

assert.equal(strictlySameSong(candidate('ライア', 'Zwei', '05:35'), item('ライア', 'Zwei', '05:35')), true);
assert.equal(strictlySameSong(candidate('ライア (Instrumental)', 'Zwei', '05:35'), item('ライア', 'Zwei', '05:35')), false);
assert.equal(strictlySameSong(candidate('ライア (Off Vocal)', 'Zwei', '05:35'), item('ライア', 'Zwei', '05:35')), false);
assert.equal(strictlySameSong(candidate('ライア (TVサイズ Ver.)', 'Zwei', '02:22'), item('ライア', 'Zwei', '05:35')), false);
assert.equal(strictlySameSong(candidate('ライア (Live)', 'Zwei', '05:35'), item('ライア', 'Zwei', '05:35')), false);
assert.equal(strictlySameSong(candidate('ライア', 'Someone Else', '05:35'), item('ライア', 'Zwei', '05:35')), false);
assert.equal(strictlySameSong(candidate('ライア (Lyra)', 'Zwei', '05:35'), item('ライア', 'Zwei', '05:35')), true);
assert.equal(strictlySameSong(candidate('ライア (Remastered 2015)', 'Zwei', '05:35'), item('ライア', 'Zwei', '05:35')), true);
assert.equal(strictlySameSong(candidate('ライア (Live)', 'Zwei', '05:35'), item('ライア (Live)', 'Zwei', '05:35')), true);
assert.equal(strictlySameSong(candidate('ライア (Live at Budokan)', 'Zwei', '05:35'), item('ライア (Live)', 'Zwei', '05:35')), false);
assert.equal(strictlySameSong(candidate('ライア', 'Zwei', '04:00'), item('ライア', 'Zwei', '05:35')), false);

const rows = [
  candidate('ライア (TVサイズ Ver.)', 'Zwei', '02:22'),
  candidate('ライア (Off Vocal)', 'Zwei', '05:35'),
  candidate('ライア', 'Zwei', '05:35'),
];
assert.equal(strictMatch(rows, item('ライア', 'Zwei', '05:35')).name, 'ライア');
assert.equal(strictMatch(rows.slice(0, 2), item('ライア', 'Zwei', '05:35')), null);

console.log('PASS production strict version matching: instrumental/off-vocal/TV/live/cover rejected, exact original and harmless aliases accepted');
