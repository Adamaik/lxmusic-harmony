const fs = require('fs'), assert = require('assert'), vm = require('vm');
const ts = require([
  process.env.DEVECO_TS,
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
].find(p => p && fs.existsSync(p)));

const src = fs.readFileSync('entry/src/main/ets/core/webdav/WebDavClient.ets', 'utf8');
const a = src.indexOf('export function authFailureMessage(');
const b = src.indexOf('function assertOk(', a);
assert(a >= 0 && b > a, 'authFailureMessage exists');

const scope = { exports: {} };
vm.runInNewContext(
  ts.transpileModule(src.slice(a, b), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  }).outputText,
  scope
);

const { authFailureMessage } = scope.exports;
assert.equal(authFailureMessage({ url: 'https://dav.jianguoyun.com/dav/', username: '' }, false), '服务器要求登录，请填用户名和密码');
assert.equal(authFailureMessage({ url: 'https://dav.jianguoyun.com/dav/', username: '' }, true), '用户名或密码不对，建不了目录');
assert(authFailureMessage({ url: 'https://dav.jianguoyun.com/dav/', username: 'u@example.com' }, false).includes('第三方应用管理'));
assert(authFailureMessage({ url: 'https://dav.jianguoyun.com/dav/', username: 'u@example.com' }, true).startsWith('建不了目录：'));
assert(authFailureMessage({ url: 'https://nas.example.com/dav/', username: 'u' }, false).includes('第三方应用密码'));
assert(authFailureMessage({ url: 'https://nas.example.com/dav/', username: 'u' }, true).startsWith('建不了目录：'));

console.log('PASS production WebDAV authFailureMessage: empty user, Jianguoyun hint, generic hint, and mkcol prefix');
