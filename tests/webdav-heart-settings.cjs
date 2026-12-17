/**
 * WebDAV 配置同步：心动模式设置必须通过解析白名单（此前 capture 有导出，
 * 但 sanitizeSettings 把它们整段丢掉了，恢复时永远应用不到）。
 * 跑法：node tests/webdav-heart-settings.cjs
 */
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const ts = require([process.env.DEVECO_TS,
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find((p) => p && fs.existsSync(p)));
const src = fs.readFileSync('entry/src/main/ets/core/webdav/WebDavConfigData.ets', 'utf8')
  .replace(/^import[\s\S]*?;\r?\n/gm, '');
const scope = {
  exports: {},
  toMD5: (s) => crypto.createHash('md5').update(s).digest('hex'),
  SourceConfigSync: { validateSnapshot: (s) => s.valid === true },
  CredentialSync: { validateSnapshot: (s) => s.valid === true },
  ExtraSettingsSync: { validateSnapshot: (s) => s.bad ? null : s },
  TagStore: { getInstance: () => ({ mergeAll: (text) => text.length > 0 ? 2 : 0 }) },
  TagAliasStore: { getInstance: () => ({ mergeAll: (text) => text.length > 0 ? 1 : 0 }) },
};
vm.runInNewContext(ts.transpileModule(src, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, scope);
const { parseConfigFile, fingerprintOf, applyTagLibrary } = scope.exports;
const base = { format: 'listen-config-sync', version: 4, exportedAt: 'x', playlists: [] };

const heart = {
  heartEnabled: true,
  aiKeywordMode: 'cloud',
  heartPoolLimit: 3500,
  preferOriginal: false,
  shuangeEnabled: false,
  tempExcludeHours: 24,
  playedCooldownHours: 72,
  kwExpireEnabled: true,
  kwExpireDays: 14,
  kwDecayEnabled: false,
  kwDecayBuilds: 8,
  kwAutoRefreshEnabled: true,
  kwAutoRefreshPlays: 60,
  aiCloudBase: 'https://api.deepseek.com/v1',
  aiCloudKey: 'sk-test',
  aiCloudModel: 'deepseek-chat',
  seedEnabled: true,
  seedUseChannels: false,
  seedUsePlaylists: true,
  seedShareEnabled: true,
  seedSharePercent: 40,
  seedFeedbackDiscount: false,
  artistCapEnabled: true,
  artistCapPerBatch: 2,
  similarRecallEnabled: true,
  similarSeedCount: 30,
};
const parsed = parseConfigFile(JSON.stringify({ ...base, settings: heart }));
assert(parsed.file, '配置文件应可解析');
assert.deepEqual(JSON.parse(JSON.stringify(parsed.file.settings)), heart,
  '心动模式设置不能被 sanitizeSettings 丢掉');

const invalid = {
  heartEnabled: 'yes',
  aiKeywordMode: 'evil',
  heartPoolLimit: 0,
  preferOriginal: 1,
  tempExcludeHours: -1,
  kwExpireDays: 'x',
  aiCloudKey: { secret: true },
  seedSharePercent: 200,
  similarSeedCount: 99999,
};
const cleaned = parseConfigFile(JSON.stringify({ ...base, settings: invalid }));
assert(cleaned.file);
assert.deepEqual(JSON.parse(JSON.stringify(cleaned.file.settings)), {}, '非法的心动字段应被丢弃');

const legacy = parseConfigFile(JSON.stringify({
  ...base,
  settings: { heartProfile: '{"schema":2}', importedKeywords: ['古风', '粤语'] },
}));
assert(legacy.file);
assert.equal(legacy.file.settings.heartProfile, '{"schema":2}');
assert.deepEqual(JSON.parse(JSON.stringify(legacy.file.settings.importedKeywords)), ['古风', '粤语']);

// 标签库 / 别名跟着配置走：解析保留、进指纹、恢复时合并
const tags = {
  tagLibrary: '{"古风|甲乙":{"tags":["风格:古风"],"at":1,"src":"llm"}}',
  tagAliases: '{"国风":"古风"}',
};
const withTags = parseConfigFile(JSON.stringify({ ...base, ...tags }));
assert(withTags.file);
assert.equal(withTags.file.tagLibrary, tags.tagLibrary);
assert.equal(withTags.file.tagAliases, tags.tagAliases);
assert.notEqual(fingerprintOf({ ...base, ...tags }), fingerprintOf({ ...base }));
assert.equal(applyTagLibrary(withTags.file), 3);
const badTags = parseConfigFile(JSON.stringify({
  ...base,
  tagLibrary: 'not json',
  tagAliases: '[]',
}));
assert(badTags.file);
assert.equal(badTags.file.tagLibrary, undefined);
assert.equal(badTags.file.tagAliases, undefined);
console.log('PASS webdav heart settings: sanitize keeps heart fields, rejects invalid values');
