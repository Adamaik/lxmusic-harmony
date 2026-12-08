const fs=require('fs'),assert=require('assert');
const source=fs.readFileSync('entry/src/main/ets/core/player/PlaybackService.ets','utf8');
const start=source.indexOf('  private ensureSession(): void');
const method=source.slice(start,source.indexOf('\n  }',start)+4).replace('private ensureSession(): void','ensureSession()').replace(/:\s*(?:number|avSession.AVSession|BusinessError)/g,'');
const DiagnosticLog={getInstance:()=>({event(){}})},hilog={info(){},warn(){},error(){}};
const DOMAIN=0,TAG='',SESSION_TAG='test';
let create,created=0,destroyed=0,activated=0,rejectActivate=false;
const avSession={createAVSession(){created++;return new Promise(r=>create=r)}};
const C=eval('(class {'+method+'})');
const session=()=>({destroy:async()=>{destroyed++},activate:async()=>{activated++;if(rejectActivate)throw {code:1}}});
function instance(){return Object.assign(new C(),{context:{},lifecycle:0,session:null,sessionCreating:false,sessionFailed:false,registerCommands(){},applyMetadata:async()=>{},pushPlaybackState:async()=>{},isPlayState:()=>true,startBackgroundTask(){},declareMediaCenterControls(){},declareLoopModes(){},setupDesktopLyric:async()=>{}})}
async function flush(){for(let i=0;i<30;i++)await Promise.resolve()}
(async()=>{
 const closed=instance();closed.ensureSession();closed.lifecycle++;closed.context=null;create(session());await flush();assert.equal(closed.session,null);assert.equal(destroyed,1);assert.equal(activated,0);
 const retry=instance();rejectActivate=true;retry.ensureSession();create(session());await flush();assert.equal(retry.session,null);assert(retry.sessionFailed);const before=created;retry.ensureSession();await flush();assert.equal(created,before);
 // updateState resets the failure latch on a new play/preparing transition, before ensureSession.
 const update=source.slice(source.indexOf('  updateState('),source.indexOf('  updateState(')+2300);assert(update.indexOf('this.sessionFailed = false')<update.indexOf('this.ensureSession()'));
 retry.sessionFailed=false;rejectActivate=false;retry.ensureSession();create(session());await flush();assert(retry.diagnosticSessionActive);assert.equal(created,before+1);
 console.log('PASS: actual session method closes pending creation, cleans activation failure, avoids automatic retries, and permits explicit playback retry');
})().catch(e=>{console.error(e);process.exitCode=1});
