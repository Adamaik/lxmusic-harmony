/**
 * 冷却分类回归：听过（长）不能被「看到/开始播」的临时排除降级；
 * 未听满 30 秒时只按临时排除；设置重算只改同一类条目。
 * 跑法：node tests/heart-seen-cooldown.cjs
 */
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');
const ts = require([process.env.DEVECO_TS,
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find((p) => p && fs.existsSync(p)));
const source = fs.readFileSync('entry/src/main/ets/core/heart/HeartSeen.ets', 'utf8')
  .replace(/^import[\s\S]*?;\r?\n/gm, '');
const scope = {
  exports: {},
  fs: { accessSync: () => false, readTextSync: () => '', OpenMode: {} },
  writeTextAtomic: () => {},
  hilog: { info() {}, warn() {} },
  setTimeout: () => 0,
  clearTimeout: () => {},
  console,
};
vm.runInNewContext(ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, scope);
const { HeartSeen } = scope.exports;
const hour = 3600000;
const now = Date.now();
const seen = new HeartSeen();
seen.init({ filesDir: '/tmp/heart-seen-test' });

// 听满 30 秒（听到）→ 72h；随后 markSeen/markShown 的 24h 不能降级
seen.markListened(['listened'], 72 * hour);
const listenedUntil = seen.untilOf('listened');
assert(listenedUntil > now + 70 * hour);
seen.add(['listened'], 24 * hour);
assert.equal(seen.untilOf('listened'), listenedUntil, '听过冷却不能被临时排除缩短');
// 临时排除（跳了没听）只按 24h，再重算成 6h
seen.add(['skipped'], 24 * hour);
assert(seen.untilOf('skipped') < now + 25 * hour && seen.untilOf('skipped') > now + 23 * hour);
seen.reapplyCooldown(6 * hour, false);
assert(seen.untilOf('skipped') < now + 7 * hour && seen.untilOf('skipped') > now + 5 * hour);
// 听过条目只跟 playedCooldown 重算，不跟 temp 重算
seen.markListened(['played'], 72 * hour);
seen.reapplyCooldown(6 * hour, false);
assert(seen.untilOf('played') > now + 70 * hour, 'temp 重算不能改听过条目');
seen.reapplyCooldown(72 * hour, true);
assert(seen.untilOf('played') > now + 70 * hour);
console.log('PASS heart seen cooldown: listened not downgraded, temp/played classified, reapply scoped');
