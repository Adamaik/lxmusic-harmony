const fs = require('fs'), assert = require('assert'), vm = require('vm');
const ts = require([
  process.env.DEVECO_TS,
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
].find(p => p && fs.existsSync(p)));

const src = fs.readFileSync('entry/src/main/ets/core/music/Lyric.ets', 'utf8');
const scope = { exports: {} };
vm.runInNewContext(
  ts.transpileModule(src, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  }).outputText,
  scope
);

const { translationMatchesLyric, lyricNeedsAutoTranslation } = scope.exports;

// 1) 单行时间戳误撞拒绝（10 行原文仅 1 行撞上）
const lyric10 = Array.from({ length: 10 }, (_, i) => `[00:${String(i * 5).padStart(2, '0')}.00]Line ${i}`).join('\n');
assert.equal(translationMatchesLyric(lyric10, '[00:00.00]偶然撞上一行'), false);
// 正常多行译文通过（5/10 >= 25% 且 >= 3）
const trans5 = Array.from({ length: 5 }, (_, i) => `[00:${String(i * 5).padStart(2, '0')}.00]译文 ${i}`).join('\n');
assert.equal(translationMatchesLyric(lyric10, trans5), true);
// 短歌词（4 行需要 >= 2 行）
const lyric4 = '[00:01.00]A\n[00:05.00]B\n[00:10.00]C\n[00:15.00]D';
assert.equal(translationMatchesLyric(lyric4, '[00:01.00]甲'), false);
assert.equal(translationMatchesLyric(lyric4, '[00:01.00]甲\n[00:05.00]乙'), true);

// 2) 语言过滤：中文歌跳过自动查找，日/英/韩文歌放行
const zhLyric = '[00:00.00]作词 : 方文山\n[00:05.00]天青色等烟雨 而我在等你\n[00:10.00]炊烟袅袅升起 隔江千万里';
assert.equal(lyricNeedsAutoTranslation(zhLyric), false);
assert.equal(lyricNeedsAutoTranslation('[00:05.00]君の名は\n[00:10.00]ずっと探していた'), true);
assert.equal(lyricNeedsAutoTranslation('[00:05.00]Never gonna give you up\n[00:10.00]Never gonna let you down'), true);
assert.equal(lyricNeedsAutoTranslation('[00:05.00]사랑해요\n[00:10.00]보고 싶어요'), true);

console.log('PASS production Lyric translationMatchesLyric & lyricNeedsAutoTranslation');
