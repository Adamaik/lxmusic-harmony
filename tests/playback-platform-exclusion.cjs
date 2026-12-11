const fs=require('fs'),assert=require('assert'),vm=require('vm');
const ts=require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const src=fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets','utf8');
const start=src.indexOf('  private async resolveWithSourceFailover('),end=src.indexOf('\n  }',start)+4;
let calls=[];
const scope={exports:{},DiagnosticLog:{getInstance:()=>({newId:()=> 'resolve-test',event(){}})},PlaySettings:{getInstance:()=>({isExtendQuality:()=>false})},StartupTiming:{getInstance:()=>({note(){}})},resolveUrlWithSourceFailover:async(j,p,q,h)=>{calls.push({p,skip:h.skipSources});return {url:'test',sourceId:'a',quality:q}}};
vm.runInNewContext(ts.transpileModule('export class Session { '+src.slice(start,end)+' }',{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,scope);
(async()=>{
 const s=Object.assign(new scope.exports.Session(),{playToken:1,skipSourcePlatform:'tx',skipSourceIds:['a']});
 for(const p of ['tx','wy','kg'])await s.resolveWithSourceFailover({musicInfoJson:'{}',source:p},'128k',1);
 assert.deepEqual(Array.from(calls[0].skip),['a']);
 assert.equal(calls[1].skip.length,0);assert.equal(calls[2].skip.length,0);
 assert.deepEqual(s.skipSourceIds,['a']);
 console.log('PASS production playback resolver: failed QQ source excluded on QQ, remains eligible on NetEase/Kugou');
})().catch(e=>{console.error(e);process.exitCode=1});
