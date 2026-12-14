const fs=require('fs'),assert=require('assert'),vm=require('vm'),ts=require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));let now=0,loaded='original',state='',calls=[],marks=[],events=[];
const engine={getLoadedSourceId:()=>loaded,getSandboxEnv:()=>'',hasPendingResolve:()=>false,isInited:()=>true,listSources:()=>[{id:'a',name:'A',version:'1'}],loadSource:async id=>{loaded=id;return {kw:{qualitys:['320k','future']},kg:{qualitys:['128k']},mg:{qualitys:['128k']},tx:{qualitys:['128k']},qs:{qualitys:['320k']},custom:{qualitys:['future']}}},getMusicUrl:async(s,q)=>{calls.push(q);now+=40;return 'https://example.test/audio'},restoreSourceSnapshot:async id=>{loaded=id},loadCheckupState:()=>state,saveCheckupState:s=>state=s};
const router={healthOf:()=>({platforms:[],lastOkAt:0,lastError:''}),markSuccess:(...a)=>marks.push(a),markFailure:()=>assert.fail('unexpected failure')};
const scope={DiagnosticLog:{getInstance:()=>({event:(level,category,event,fields)=>events.push({event,fields})})},exports:{},Date:{now:()=>now},setTimeout,clearTimeout,SourceEngine:{getInstance:()=>engine},SourceRouter:{getInstance:()=>router},hilog:{info(){},warn(){}},isSearchSupported:()=>true,searchMusic:async()=>{now+=1000;return [{name:'song'}]}};
let s=fs.readFileSync('entry/src/main/ets/core/source/SourceCheckup.ets','utf8').replace(/^import .*;\r?\n/gm,'');vm.runInNewContext(ts.transpileModule(s,{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,scope);
(async()=>{const report=await scope.exports.runSourceCheckup({});const p=report.results[0].probes[0];assert.equal(p.elapsedMs,1040);assert.equal(p.resolveElapsedMs,40);assert.equal(marks[0][2],40);assert.equal(p.succeededQuality,'320k');assert(p.declaredQualities.includes('future'));assert.equal(calls.length,5);assert.equal(report.results[0].probes.length,6);const qsProbe=report.results[0].probes.find(p=>p.platform==='qs');assert(qsProbe && qsProbe.ok, 'declared qs must be detected and probed');assert.equal(qsProbe.succeededQuality,'320k', 'qs must use its declared quality rather than forced 128k');assert(marks.some(m=>m[1]==='qs'), 'qs probe evidence reaches router');assert(report.results[0].probes[5].inconclusive);assert.equal(loaded,'original');assert(events.some(e=>e.event==='checkup.declarations' && e.fields.qsDeclared==='true'));const qe=events.find(e=>e.event==='checkup.probe' && e.fields.platform==='qs');assert.equal(qe.fields.result,'resolved');assert.equal(qe.fields.resolveElapsedMs,'40');assert.equal(qe.fields.succeededQuality,'320k');assert(qe.fields.detail.includes('未验证播放'));const previousMarks=marks.length;scope.searchMusic=async()=>{throw new Error('search unavailable')};events=[];const failedSearch=await scope.exports.runSourceCheckup({});assert(failedSearch.results[0].probes.every(p=>p.inconclusive));assert.equal(marks.length,previousMarks,'search failure must not change router success or failure');assert(events.filter(e=>e.event==='checkup.probe').every(e=>e.fields.result==='inconclusive'));assert(events.some(e=>e.fields.detail && e.fields.detail.includes('search unavailable')));assert(p.detail.includes('未验证播放'));const ui=fs.readFileSync('entry/src/main/ets/views/SourceSettingsView.ets','utf8');assert(ui.includes('声明音质：'));assert(ui.includes('qualityLabel(q)'));const quality=fs.readFileSync('entry/src/main/ets/core/music/Quality.ets','utf8');assert(quality.includes('return quality;'));const failover=fs.readFileSync('entry/src/main/ets/core/source/SourceFailover.ets','utf8');assert(failover.indexOf('return await single();')<failover.indexOf('router.candidates('));console.log('PASS production checkup separates search/resolve, declaration/attempt/success, bounded quality probe and restore');})().catch(e=>{console.error(e);process.exit(1)});

// Execute the actual view's pure presentation methods, without booting ArkUI.
const viewText = fs.readFileSync('entry/src/main/ets/views/SourceSettingsView.ets', 'utf8');
const methodNames = ['platformStatus', 'platformLatency', 'platformQuality'];
const methods = methodNames.map(name => {
  const start = viewText.indexOf(`  private ${name}(`);
  assert(start >= 0, `production method ${name} exists`);
  const end = viewText.indexOf('\n  }', start) + 4;
  return viewText.slice(start, end).replace('  private ', '  ');
}).join('\n');
let testNow = 2_000_000;
const viewScope = { exports: {}, Date: { now: () => testNow },
  SourceRouter: { getInstance: () => ({ qualitiesOf: () => [] }) },
  qualityLabel: q => q === '320k' ? '高音质' : q };
vm.runInNewContext(ts.transpileModule(`export class Metrics { ${methods} }`, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, viewScope);
const metrics = new viewScope.exports.Metrics();
let probe = null;
let result = null;
metrics.probeFor = () => probe;
metrics.resultOf = () => result;
assert.equal(metrics.platformStatus('a', 'kw'), '未测');
assert.equal(metrics.platformLatency('a', 'kw'), '取址时延 —（无记录）');
assert(metrics.platformQuality('a', 'kw').includes('声明音质：未知'));
assert(metrics.platformQuality('a', 'kw').includes('实测音质：未取得成功记录'));
probe = { ok: true, inconclusive: false, elapsedMs: 1040, resolveElapsedMs: 40.4,
  declaredQualities: ['320k', 'future'], succeededQuality: '320k' };
result = { checkedAt: testNow - 30 * 60 * 1000 };
assert.equal(metrics.platformStatus('a', 'kw'), '取址成功');
testNow++;
assert.equal(metrics.platformStatus('a', 'kw'), '取址成功 · 已过期');
assert.equal(metrics.platformLatency('a', 'kw'), '取址时延 40 ms');
assert.equal(metrics.platformQuality('a', 'kw'), '声明音质：高音质 / future\n实测音质：高音质');
probe.ok = false;
assert.equal(metrics.platformStatus('a', 'kw'), '取址失败 · 已过期');
assert(metrics.platformQuality('a', 'kw').includes('实测音质：未取得成功记录'));
probe.resolveElapsedMs = undefined;
assert.equal(metrics.platformLatency('a', 'kw'), '取址时延 —（无记录）', 'never substitute total elapsedMs');
probe.inconclusive = true;
assert.equal(metrics.platformStatus('a', 'kw'), '未测');
probe.resolveElapsedMs = 0;
assert.equal(metrics.platformLatency('a', 'kw'), '取址时延 —（无记录）');
probe.inconclusive = false;
assert.equal(metrics.platformLatency('a', 'kw'), '取址时延 0 ms');
console.log('PASS production source metrics: missing data, failure, exact expiry boundary, resolve-only latency and quality fallback');
