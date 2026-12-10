const fs=require('fs'),vm=require('vm'),assert=require('assert');
const tsCandidates=[process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'];
const ts=require(tsCandidates.find(p=>p&&fs.existsSync(p)));
const source=fs.readFileSync('entry/src/main/ets/core/webdav/WebDavConfigSync.ets','utf8'),a=source.indexOf('  async restore('),b=source.indexOf('\n  }',a)+4;
let steps=[],invalid=false,sourceFail=false,profileApplied=true;
const settings={setSyncState(){steps.push('state')},markRestoredPendingSkip(){steps.push('pause-upload')}};
const scope={exports:{},DiagnosticLog:{getInstance:()=>({newId:()=> 'x',event(){}})},WebDavSettings:{getInstance:()=>settings},parseConfigFile:s=>({file:invalid?null:JSON.parse(s),error:'invalid'}),SourceConfigSync:{importSnapshot(){steps.push('sources');if(sourceFail)throw Error('disk');return {a:'new-a'}}},mergePlaylists(){steps.push('playlists');return {playlists:0,songs:0,renamed:0,skippedSongs:0,emptyPlaylists:0}},mergeFavorites(){steps.push('favorites');return 0},mergeHistory:()=>0,mergeDislikes:()=>0,applySettings(){steps.push('settings');return 1},ExtraSettingsSync:{applySnapshot(){steps.push('extra');return 1}},applyHeartProfile(){steps.push('profile');return profileApplied},heartProfileTextOf:()=> '',ProfileService:{getInstance:()=>({validateImport:()=>true})},HeartCache:{getInstance:()=>({clear(){steps.push('pool-clear')}})},CredentialSync:{applySnapshot:async()=>{steps.push('credentials');return {applied:1,downloadNeedsSelection:true}}},fingerprintOf:()=> 'hash',failOutcome:message=>({ok:false,message}),describeError:e=>e.message};
vm.runInNewContext(ts.transpileModule('export class Sync {'+source.slice(a,b)+'}',{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,scope);
function sync(){return Object.assign(new scope.exports.Sync(),{context:{},running:false,publishStatus(){},publishNotice(){},publishSyncedAt(){},restartPeriodicTimer(){steps.push('timer')}})}
(async()=>{
  const file={sources:{},settings:{},extraSettings:{},credentials:{},playlists:[],exportedAt:'time'};
  // 1) 正常恢复：设置 → 画像 → 候选池失效 → 凭据（最后）
  let s=sync();let r=await s.restore(file);
  assert(r.ok);assert(r.message.includes('授权'));
  assert.deepEqual(steps,['sources','playlists','favorites','settings','extra','profile','pool-clear','credentials','timer','state','pause-upload']);
  assert(!s.running);

  // 2) 画像没应用（本机更新）：不清理候选池
  steps=[];profileApplied=false;s=sync();r=await s.restore(file);
  assert(r.ok);assert(!steps.includes('pool-clear'));

  // 3) 非法文件：一步都不写
  steps=[];profileApplied=true;invalid=true;s=sync();r=await s.restore(file);
  assert(!r.ok);assert.equal(steps.length,0);assert(!s.running);
  invalid=false;

  // 4) 音源失败：不进入任何后续写入
  steps=[];sourceFail=true;s=sync();r=await s.restore(file);
  assert(!r.ok);assert(!steps.includes('state'));assert(!s.running);
  sourceFail=false;

  // 5) 缺字段的老文件：缺的段落保持本机（不调对应步骤）
  steps=[];s=sync();r=await s.restore({playlists:[]});
  assert(!steps.includes('sources'));assert(!steps.includes('credentials'));assert(!steps.includes('extra'));
  console.log('PASS production restore coordinator: full prevalidation, sources before collections, settings before profile before credentials, pool invalidated only when profile applied, failure clears busy and does not mark synced');
})().catch(e=>{console.error(e);process.exitCode=1});
