const fs = require('fs'), vm = require('vm'), assert = require('assert');
const ts = require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const source = fs.readFileSync('entry/src/main/ets/views/SourceSettingsView.ets', 'utf8');
const names = ['removeSource','toggleSandboxEnv','startCheckup','importAndLoad','pickSourceFile','importSourceFiles','importSourceFile'];
function method(name) {
  const match = new RegExp('  private (?:async )?' + name + '\\(').exec(source);
  assert(match, name);
  const end = source.indexOf('\n  }', match.index);
  return source.slice(match.index, end + 4);
}
let effects = 0, imports = 0, loads = 0;
const engine = { importSource() { imports++; return { id: 'new', name: 'new' }; } };
const scope = { exports: {}, SourceEngine: { getInstance() { effects++; return engine; } },
  fileNameOf: x => x, readScriptFile: () => 'script', hilog: { error() {} }, DOMAIN: 1, TAG: 'test' };
vm.runInNewContext(ts.transpileModule('export class Subject {' + names.map(method).join('\n') + '}', {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
}).outputText, scope);
function instance() { return Object.assign(new scope.exports.Subject(), {
  updating: false, updatingSubId: '', busy: false, checking: false, status: 'unchanged',
  refreshSources() {}, async loadSource() { loads++; }, toast() { effects++; }
}); }
(async () => {
  for (const lock of [{ updating: true }, { updatingSubId: 'source-a' }]) {
    for (const name of names) {
      const x = Object.assign(instance(), lock);
      const before = effects;
      await x[name](name === 'importSourceFiles' ? ['a', 'b'] : 'a');
      assert.equal(effects, before, name + ' must not reach engine or UI effects');
      assert.equal(x.status, 'unchanged', name + ' must preserve status');
      assert.equal(x.busy, false, name + ' must preserve busy');
      assert.equal(imports, 0, name + ' must not import');
    }
  }
  const single = instance();
  await single.importSourceFiles(['one']);
  assert.equal(imports, 1, 'single selection delegates without self blocking');
  assert.equal(loads, 1);
  const batch = instance();
  await batch.importSourceFiles(['two', 'three']);
  assert.equal(imports, 3, 'batch imports every file without self blocking');
  assert.equal(loads, 1, 'batch must not switch active source');
  assert.equal(batch.busy, false);
  console.log('PASS production UI update locks and single/batch import delegation');
})().catch(e => { console.error(e); process.exitCode = 1; });
