const fs=require('fs'),vm=require('vm'),assert=require('assert');
const ts=require('C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript');
const events=[];let seq=0,mode='ok';
const DiagnosticLog={getInstance:()=>({newId:()=>String(++seq),event:(l,c,e,f)=>events.push({e,...f})})};
(async()=>{
for(const [file,name] of [['WyWrite','wyLike'],['TxWrite','txFavorite']]){
 const s=fs.readFileSync(`entry/src/main/ets/core/music/${file}.ets`,'utf8');const start=s.lastIndexOf(`export async function ${name}(`);
 const scope={DiagnosticLog,Error};scope[name+'Impl']=async()=>{if(mode==='throw')throw new Error('full failure details');return {ok:mode==='ok',code:mode==='ok'?0:301,message:mode==='ok'?'accepted':'login missing'};};
 vm.runInNewContext(ts.transpileModule(s.slice(start).replace('export ',''),{compilerOptions:{target:ts.ScriptTarget.ES2020}}).outputText,scope);
 for(mode of ['ok','login','throw']){events.length=0;const args=name==='wyLike'?['123456789',true,'operation-a']:['123456789',0,true,'operation-a'];try{await scope[name](...args);assert.notEqual(mode,'throw');}catch(e){assert.equal(mode,'throw');}assert.equal(events.length,2);assert(events.every(e=>e.operationId==='operation-a'));assert(events[0].arguments.includes('123456789'));assert.equal(events[1].e,mode==='throw'?'request.error':'request.result');}
}
const s=fs.readFileSync('entry/src/main/ets/core/sync/PlatformPush.ets','utf8');const a=s.indexOf('  private async applyOne('),b=s.indexOf('// ------------------------------------------------------------ 远端',a);
let enabled=false;const settings={isEnabled:()=>enabled,isSelected:()=>true};const scope={DiagnosticLog,PlatformPushSettings:{getInstance:()=>settings},parsePushSong:()=>null};
vm.runInNewContext(ts.transpileModule('class C { trace(reason,fields){DiagnosticLog.getInstance().event("info","platformPush",reason,fields);}'+s.slice(a,b)+'}\nthis.C=C;',{compilerOptions:{target:ts.ScriptTarget.ES2020}}).outputText,scope);
events.length=0;await new scope.C().applyOne('wy',{source:'wy'},'');assert.equal(events[0].reason,'disabled_or_unselected');enabled=true;events.length=0;await new scope.C().applyOne('wy',{source:'wy',musicInfoJson:'broken'},'');assert.equal(events[0].reason,'invalid_song_metadata');
console.log('PASS production platform write wrappers: success, login failure, exception, operation correlation; PlatformPush disabled and invalid metadata reasons');
})().catch(e=>{console.error(e);process.exit(1)});
