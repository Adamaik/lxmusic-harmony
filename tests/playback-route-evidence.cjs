const fs=require('fs'),assert=require('assert'),vm=require('vm'),ts=require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const source=fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets','utf8');
function method(name){const a=source.indexOf('  private '+name+'('),b=source.indexOf('\n  }',a)+4;assert(a>=0);return source.slice(a,b);}
let ok=[],bad=[],events=[];
const scope={exports:{},DiagnosticLog:{getInstance:()=>({event:(l,c,e,f)=>events.push({e,...f})})},SourceRouter:{getInstance:()=>({markPlaybackSuccess:(...x)=>ok.push(x),markPlaybackFailure:(...x)=>bad.push(x)})}};
vm.runInNewContext(ts.transpileModule('export class Session {'+method('onPlayerState')+'}',{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,scope);
function make(){return Object.assign(new scope.exports.Session(),{playToken:1,playbackRouteToken:-1,playbackFailureToken:-1,resolvedSourceId:'a',currentUrlFromCache:false,currentLocalPath:'',current:{id:'song',source:'tx'},currentIndex:0,queue:[{id:'song'}],currentCacheQuality:'320k',resumePosition:0,urlRetried:true,setStatus(){},applyResumePaused(){},applyResumeSeek(){},applyBookSkipIntro(){},retryAfterPlayFailure(){return true}})}
const s=make();s.onPlayerState('playing','');s.onPlayerState('playing','');assert.equal(ok.length,1);assert.deepEqual(ok[0],['a','tx']);s.onPlayerState('error','prepare failed');s.onPlayerState('error','repeat callback');assert.equal(bad.length,1);assert.equal(bad[0][2],'prepare failed');
for(const changes of [{currentUrlFromCache:true},{currentLocalPath:'/cache/a'},{resolvedSourceId:''},{current:null}]){const x=Object.assign(make(),changes);x.onPlayerState('playing','');x.onPlayerState('error','not source evidence');}assert.equal(ok.length,1);assert.equal(bad.length,1);
s.playToken=2;s.onPlayerState('playing','');assert.equal(ok.length,2);
console.log('PASS production player state: confirmed playback evidence, one failure per request, local/cache/unknown origin excluded, new request recovery');
