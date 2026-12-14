const fs=require('fs'),vm=require('vm'),assert=require('assert');
const ts=require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
function execute(path,scope){scope.exports={};vm.runInNewContext(ts.transpileModule(fs.readFileSync(path,'utf8').replace(/^import .*;\r?\n/gm,''),{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,scope);return scope.exports;}
let current={id:'a',version:'1',importedAt:100};
const report=JSON.stringify({version:1,checkedAt:200,results:[{id:'a',version:'1',checkedAt:200}]});
const check=execute('entry/src/main/ets/core/source/SourceCheckup.ets',{SourceEngine:{getInstance:()=>({loadCheckupState:()=>report,listAllSources:()=>[current]})}});
assert.equal(check.loadCheckupResults().length,1);
current={id:'a',version:'2',importedAt:300};assert.equal(check.loadCheckupResults().length,0);
current={id:'a',version:'1',importedAt:300};assert.equal(check.loadCheckupResults().length,0);
current={id:'a',version:'1',importedAt:100};assert.equal(check.loadCheckupResults().length,1,'rollback metadata makes retained old report valid');
current.importedAt=200;assert.equal(check.loadCheckupResults().length,1,'equal timestamp is valid');
let raw='';const routing=execute('entry/src/main/ets/core/source/SourceRouter.ets',{Date:{now:()=>1000000},hilog:{info(){},warn(){}}});
const router=new routing.SourceRouter();router.init({loadRouter:()=>raw,saveRouter:s=>raw=s},['a']);router.recordCapability('a','old',{kw:['320k']});router.markSuccess('a','kw',87);assert(raw.includes('87'));router.markFailure('a','kw','timeout');
assert(raw.includes('timeout'));
router.forget(['a']);router.recordCapability('a','new',{mg:['128k']});
const saved=JSON.parse(raw);assert(!raw.includes('timeout'));assert(!raw.includes('87'));assert.equal((saved.routes.kw||[]).length,0);assert.equal(router.qualitiesOf('a','kw').length,0);assert(router.declaresQuality('a','mg','128k'));assert.equal(router.candidates('kw','',false,['a']).length,0);assert.equal(router.candidates('mg','',false,['a'])[0],'a');
console.log('PASS updated scripts hide stale checkups, rollback restores reports, and router forget clears latency/failure/capabilities');
