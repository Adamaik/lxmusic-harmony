const fs = require('fs'), assert = require('assert');
const read = p => fs.readFileSync('entry/src/main/' + p, 'utf8');
const profile = JSON.parse(read('resources/base/profile/start_window.json'));
assert.equal(profile.startWindowAppIcon, '$media:startIcon');
assert(!profile.startWindowBackgroundImage, 'system icon must not be duplicated as full-screen artwork');
for (const mode of ['base', 'dark']) {
  const colors = JSON.parse(read(`resources/${mode}/element/color.json`)).color;
  assert.equal(colors.find(c => c.name === 'start_window_background').value,
    colors.find(c => c.name === 'c_bg').value);
}
const ability = read('ets/entryability/EntryAbility.ets');
const load = ability.indexOf("windowStage.loadContent('pages/Index'");
for (const setup of ['applyColorMode(this.context)', 'setWindowLayoutFullScreen(true)', "'startup_top_inset'", "'startup_bottom_inset'"])
  assert(ability.indexOf(setup) < load, setup + ' precedes first content');
const index = read('ets/pages/Index.ets');
assert(index.includes("AppStorage.get<number>('startup_top_inset')"));
assert(index.includes("AppStorage.get<number>('startup_bottom_inset')"));
assert(index.includes("on('avoidAreaChange'"), 'retain late system inset corrections');
assert(!/setTimeout\(\(\) => \{\s*this\.readAvoidArea\(\);\s*\}, 500\)/.test(index));
console.log('PASS system startup icon, matching colors, initialization order and inset handoff');
// Execute the production async coordinator with deferred window APIs.
const vm = require('vm');
const ts = require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const begin = ability.indexOf('  private async setupAndLoad(');
const end = ability.indexOf('\n  }', begin) + 4;
const scope = { exports: {}, AppearanceSettings: { getInstance: () => ({ applyColorMode() {} }) },
  AppStorage: { setOrCreate() {} }, window: { AvoidAreaType: { TYPE_SYSTEM: 0, TYPE_NAVIGATION_INDICATOR: 1 } },
  hilog: { info() {}, warn() {}, error() {} }, DOMAIN: 1, applyImageUiCache() {} };
vm.runInNewContext(ts.transpileModule('export class Subject {' + ability.slice(begin, end) + '}', {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
}).outputText, scope);
function deferred() { let resolve, reject; const promise = new Promise((a,b) => {resolve=a; reject=b;}); return {promise,resolve,reject}; }
(async () => {
 for (const failure of [false, true]) {
  const full = deferred(), bars = deferred(); let loaded = 0, barCalls = 0;
  const win = { setWindowLayoutFullScreen: () => full.promise,
   setWindowSystemBarProperties: () => { barCalls++; return bars.promise; },
   getUIContext: () => ({ px2vp: x => x }),
   getWindowAvoidArea: () => ({ topRect: {height:30}, bottomRect: {height:10} }) };
  const subject = new scope.exports.Subject(); subject.isDarkMode = () => false;
  const pending = subject.setupAndLoad({ getMainWindowSync: () => win, loadContent: () => loaded++ });
  assert.equal(loaded,0); assert.equal(barCalls,0);
  full.resolve(); await new Promise(setImmediate); assert.equal(loaded,0); assert.equal(barCalls,1);
  if(failure) bars.reject(new Error('unavailable')); else bars.resolve();
  await pending; assert.equal(loaded,1, 'success and configuration failure both load content after settlement');
 }
 console.log('PASS production startup coordinator awaits deferred window configuration and recovers from rejection');
})().catch(e => { console.error(e); process.exitCode=1; });
