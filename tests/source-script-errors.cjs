const fs = require('fs');
const vm = require('vm');
const assert = require('assert');
const source = fs.readFileSync('entry/src/main/ets/core/source/SourceEngine.ets', 'utf8');
const start = source.indexOf('    const wrapped: string =');
const end = source.indexOf('    const scriptResult:', start);
const expression = source.slice(start, end).replace('const wrapped: string =', 'globalThis.wrapped =');
for (const script of ["throw new Error('original failure')", "throw 'string failure'", 'globalThis.loaded = true']) {
  const messages = [];
  const scope = { script, lxBridge: { postMessage: (type, json) => messages.push({type, ...JSON.parse(json)}) } };
  vm.runInNewContext(expression, scope);
  vm.runInNewContext(scope.wrapped, scope);
  if (script.startsWith('throw')) {
    assert.equal(messages.length, 1);
    assert.equal(messages[0].type, 'scriptError');
    assert.equal(messages[0].message, script.includes('original') ? 'original failure' : 'string failure');
  } else {
    assert.equal(scope.loaded, true);
    assert.equal(messages.length, 0);
  }
}
console.log('PASS production injection wrapper preserves script errors without host-only globals');
