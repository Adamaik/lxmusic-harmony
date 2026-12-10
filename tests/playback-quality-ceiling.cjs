const fs=require('fs'),assert=require('assert'),vm=require('vm'),ts=require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const ladder=['master','atmos_plus','atmos','hires','flac24bit','flac','320k','128k'];
let auto=false,loaded='a',ids=['a','b'],calls=[],fail=0;
const engine={getLoadedSourceId:()=>loaded,getSupportedSources:()=>({tx:{qualitys:ladder},wy:{qualitys:ladder}}),listSources:()=>ids.map(id=>({id})),supportsAction:()=>true,isInited:()=>true,hasPendingResolve:()=>false,loadSource:async id=>{loaded=id},getMusicUrl:async(j,q,p,b)=>{calls.push({q,p,b,id:loaded});if(fail-->0)throw Error('timeout');return 'url'}};
const router={candidates:()=>ids,declaresQuality:()=>true,failStreakOf:()=>2,nameOf:x=>x,markSuccess(){},markFailure(){}};
const scope={DiagnosticLog:{getInstance:()=>({event(){},newId:()=> 'route-test'})},exports:{},hilog:{info(){},warn(){}},SEARCH_PLATFORMS:['tx','wy'],PlaySettings:{getInstance:()=>({qualityCandidates:()=>ladder,isExtendQuality:()=>true,isAutoSourceSwitch:()=>auto})},SourceEngine:{getInstance:()=>engine},SourceRouter:{getInstance:()=>router},PlatformHealth:{getInstance:()=>({isCooling:()=>false,markSuccess(){},markFailure(){}})}};
function load(path){const raw=fs.readFileSync(path,'utf8').replace(/^import .*;\r?\n/gm,'');vm.runInNewContext(ts.transpileModule(raw,{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,{...scope});}
load('entry/src/main/ets/core/music/Quality.ets');scope.pickQuality=scope.exports.pickQuality;
load('entry/src/main/ets/core/source/SourceFailover.ets');
const json=JSON.stringify({_types:{flac:{},'320k':{},'128k':{}}}),pick=scope.pickQuality;
assert.equal(pick(json,'tx','320k'),'master');for(const p of ['tx','wy'])assert.equal(pick(json,p,'master','320k'),'320k');
(async()=>{const resolve=scope.exports.resolveUrlWithSourceFailover;
await resolve(json,'tx','320k',{},'master','','320k');assert.equal(calls[0].q,'320k');
auto=true;calls=[];fail=1;loaded='a';await resolve(json,'tx','320k',{},'master','','320k');assert.equal(calls.length,2);assert(calls.every(c=>c.q==='320k'));
calls=[];fail=2;loaded='a';await resolve(json,'wy','320k',{},'master','','320k');assert.equal(calls.length,3);assert.equal(calls[2].id,'a');assert.equal(calls[2].b,25000);assert(calls.every(c=>c.q==='320k'));
calls=[];fail=0;await resolve(json,'tx','320k',{},'master');assert.equal(calls[0].q,'master');
const play=fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets','utf8');assert(play.includes("'该平台暂时不可用（冷却中）', forcedQuality)"));assert(play.includes('candidate, nextQuality, token, qualityCeiling)'));assert(play.includes('pickQuality(candidate.musicInfoJson, platform, quality, qualityCeiling)'));
console.log('PASS production Quality and SourceFailover: manual, automatic candidates, lastChance, cross-platform ceiling and ordinary preference');})().catch(e=>{console.error(e);process.exitCode=1});
