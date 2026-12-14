const fs = require('fs'), vm = require('vm'), assert = require('assert');
const ts = require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const text = fs.readFileSync('entry/src/main/ets/core/source/SourceCheckup.ets', 'utf8').replace(/^import .*;\r?\n/gm, '');
function setup(options = {}) {
  let script = 'old', loaded = 'original', writes = 0, restores = 0;
  const engine = {
    hasPendingResolve: () => options.resolving === true,
    listAllSources: () => [{id:'a',version:'1',importedAt:options.importedAt || 0}], readSourceScript: () => script,
    getLoadedSourceId: () => loaded, getSandboxEnv: () => 'desktop',
    replaceSourceScript: (id, body) => { writes++; if (options.replaceFail && writes === 1) { script = body; throw Error('index'); } if (options.rollbackFail && writes === 2) throw Error('disk'); script = body; return {id,version:'2'}; },
    restoreSourceScriptSnapshot: (id, body, info) => { writes++; assert.equal(info.version,'1'); if(options.rollbackFail) throw Error('disk'); script=body; },
    loadSource: async id => { loaded = id; if (options.wait) await options.wait; if (options.fail) throw Error(options.superseded ? 'SOURCE_LOAD_SUPERSEDED' : 'init'); },
    restoreSourceSnapshot: async (id, env) => { restores++; assert.equal(env,'desktop'); loaded = id; return !options.restoreFail; }
  };
  const scope = {exports:{},SourceEngine:{getInstance:()=>engine}};
  vm.runInNewContext(ts.transpileModule(text, {compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText, scope);
  return {apply:scope.exports.applySourceUpdateAndReload, state:()=>({script,loaded,writes,restores})};
}
const update = {id:'a',localVersion:'1',script:'new',hasUpdate:true,error:''};
(async () => {
  const busy = setup({resolving:true}); await assert.rejects(busy.apply(update), /播放解析/); assert.equal(busy.state().writes,0);
  let s = setup(); assert.equal((await s.apply(update)).id,'a'); assert.equal(s.state().script,'new');
  await assert.rejects(s.apply(update), /已应用/);
  const background=setup(); await background.apply(update,true); assert.equal(background.state().loaded,'original'); assert.equal(background.state().script,'new');
  s = setup({replaceFail:true}); await assert.rejects(s.apply(update), /旧脚本已恢复/); assert.equal(s.state().script,'old');
  s = setup({fail:true}); await assert.rejects(s.apply(update), /原音源现场已恢复/); assert.equal(s.state().script,'old'); assert.equal(s.state().loaded,'original');
  s = setup({fail:true,rollbackFail:true}); await assert.rejects(s.apply(update), /旧脚本恢复失败/); assert.equal(s.state().restores,0);
  s = setup({fail:true,restoreFail:true}); await assert.rejects(s.apply(update), /原音源现场未恢复/);
  let release; s = setup({wait:new Promise(r=>release=r)}); const first=s.apply(update); await assert.rejects(s.apply(update), /正在更新/); release(); await first; assert.equal(s.state().writes,1);
  s = setup(); await assert.rejects(s.apply({...update,localVersion:'0'}), /重新检查/); assert.equal(s.state().writes,0);
  s = setup({fail:true,superseded:true}); await assert.rejects(s.apply(update), /旧脚本已恢复/); assert.equal(s.state().restores,0);
  s = setup({importedAt:20}); await assert.rejects(s.apply({...update,checkedAt:10}), /重新检查/); assert.equal(s.state().writes,0);
  console.log('PASS source update transaction success, rollback, rollback failure, restore failure, stale and concurrent updates');
})().catch(e=>{console.error(e);process.exitCode=1;});

// Exercise production storage publication with a short-write-capable writer.
const storeText = fs.readFileSync('entry/src/main/ets/core/source/SourceStore.ets','utf8').replace(/^import .*;\r?\n/gm,'');
let files = {'index':'old'}, failWrite = false, failRename = false;
const io = {OpenMode:{READ_WRITE:1,CREATE:2,TRUNC:4},openSync:p=>{files[p]='';return {fd:p}},closeSync:()=>{},accessSync:p=>p in files,unlinkSync:p=>delete files[p],renameSync:(a,b)=>{if(failRename)throw Error('rename');files[b]=files[a];delete files[a]}};
const storeScope = {exports:{},fs:io,hilog:{warn(){}},DiagnosticLog:{getInstance:()=>({writeAll:(fd,text)=>{files[fd]=text.slice(0,2);if(failWrite)throw Error('partial');files[fd]=text}})}};
vm.runInNewContext(ts.transpileModule(storeText,{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,storeScope);
const store = new storeScope.exports.SourceStore();
failWrite=true;assert.throws(()=>store.writeReplacement('index','新版完整'));assert.equal(files.index,'old');assert(!('index.tmp' in files));
failWrite=false;failRename=true;assert.throws(()=>store.writeReplacement('index','新版完整'));assert.equal(files.index,'old');
failRename=false;store.writeReplacement('index','新版完整');assert.equal(files.index,'新版完整');
console.log('PASS source storage preserves destination on incomplete write and rename failure');
const engineText = fs.readFileSync('entry/src/main/ets/core/source/SourceEngine.ets','utf8');
const restoreMethod = engineText.slice(engineText.indexOf('  async restoreSourceSnapshot('),engineText.indexOf('  /** 清掉内存'));
const restoreScope={exports:{}};
vm.runInNewContext(ts.transpileModule('export class RestoreSubject {'+restoreMethod+'}',{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,restoreScope);
(async()=>{
 const x=new restoreScope.exports.RestoreSubject();let writes=0,resets=0;
 Object.assign(x,{loadedSourceId:'a',setSandboxEnv(){},pushLog(){},loadSource:async()=>{throw Error('SOURCE_LOAD_SUPERSEDED: replaced');},store:{saveActive(){writes++;}},resetLoadedState(){resets++;}});
 assert.equal(await x.restoreSourceSnapshot('original','mobile','a'),false);
 assert.equal(writes,0);assert.equal(resets,0);
 console.log('PASS production snapshot restore preserves newer load after supersession');
})().catch(e=>{console.error(e);process.exitCode=1;});
