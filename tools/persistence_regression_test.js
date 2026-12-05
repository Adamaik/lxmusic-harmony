const fs=require('fs'),assert=require('assert/strict');
const source=fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets','utf8').replace(/\r\n/g,'\n');
let body=source.slice(source.indexOf('  private applyPersistedState('),source.indexOf('    const current: SongItem | null | undefined = state.current;'));
body=body.slice(body.indexOf('{')+1).replace(/const state: PersistedPlayState = JSON.parse\(text\) as PersistedPlayState;/,'const state = JSON.parse(text);').replace(/\(item: SongItem\)/g,'(item)');
body=body.replace(/let snapshot: PersistedPlayState \| null = null;/,'let snapshot = null;').replace(/const queueText: string/,'const queueText').replace(/const parsed: PersistedPlayState = JSON.parse\(queueText\) as PersistedPlayState;/,'const parsed = JSON.parse(queueText);');
const restore=new Function('text','PLAY_STATE_VERSION','isDemoEntry','DiagnosticLog',body);
const diagnostics={getInstance:()=>({event(){}})};
function run(state){const session={queue:[{id:'sync'}],stateStore:{readQueue(){return ''}},adoptLegacyHistory(){},setQueueExtend(){},bumpQueueVersion(){}};restore.call(session,JSON.stringify(state),1,()=>false,diagnostics);return session.queue;}
const local={id:'local:file://deleted.mp3',name:'Local',source:'local',singer:'',interval:'',coverUrl:'',quality:'128k',art:false,musicInfoJson:'{"uri":"file://deleted.mp3"}'};
const online={id:'online',name:'Online',source:'wy',singer:'',interval:'',coverUrl:'',quality:'128k',art:false,musicInfoJson:'{}'};
assert.deepEqual(run({version:1,queue:[local,online]}),[local,online]);
assert.deepEqual(run({version:1,queue:[]}),[]);
assert.deepEqual(run({version:1}),[{id:'sync'}]);
assert.deepEqual(run({version:1,queue:[null,{},local]}),[local]);
assert.deepEqual(run({version:99,queue:[]}),[{id:'sync'}]);
assert.throws(()=>restore.call({},'{bad',1,()=>false,diagnostics));
assert(source.includes('this.lastPersistQueueVersion === this.queueVersion'));
const store=fs.readFileSync('entry/src/main/ets/core/player/PlayStateStore.ets','utf8').replace(/\r\n/g,'\n');
assert(store.indexOf('fs.closeSync(file)')<store.indexOf('fs.renameSync(temporary, path)'));
console.log('Persistence regression passed: mixed/local missing file preserved, empty/legacy/malformed/version, dirty version and atomic replacement');
const start=source.indexOf('  private applyPersistedState('),end=source.lastIndexOf('  /**',source.indexOf('  private adoptLegacyHistory(',start));
let full=source.slice(start,end);full=full.slice(full.indexOf('{')+1,full.lastIndexOf('}')).replace(/: PersistedPlayState \| null/g,'').replace(/: PersistedPlayState/g,'').replace(/ as PersistedPlayState/g,'').replace(/: SongItem \| null \| undefined/g,'').replace(/: SongItem\[\]/g,'').replace(/: SongItem/g,'').replace(/: (number|string)/g,'');
const apply=new Function('text','PLAY_STATE_VERSION','isDemoEntry','DiagnosticLog','sameSong','hilog','DOMAIN','TAG','AppStorage','K_PROGRESS',full);
function restart(snapshot,state){const session={queue:[],currentIndex:-1,stateStore:{readQueue:()=>snapshot},adoptLegacyHistory(){},setQueueExtend(){},bumpQueueVersion(){},dedupeQueueAfterRestore(){}};apply.call(session,JSON.stringify(state),1,()=>false,diagnostics,(a,b)=>a.id===b.id,{info(){}},0,'test',{setOrCreate(){}},'progress');return session;}
// Snapshot succeeds but small state write is interrupted: removed current must not return.
assert.equal(restart(JSON.stringify({version:1,queue:[]}),{version:1,current:local}).currentIndex,-1);
const after=restart(JSON.stringify({version:1,queue:[online]}),{version:1,current:local});assert.deepEqual(after.queue,[online]);assert.equal(after.currentIndex,0);
// Failed queue write preserves previous atomic snapshot; damaged snapshot falls back to legacy inline.
assert.deepEqual(restart(JSON.stringify({version:1,queue:[local]}),{version:1,current:local}).queue,[local]);
assert.deepEqual(restart('{broken',{version:1,queue:[online],current:online}).queue,[online]);
console.log('Snapshot restart tests passed: interrupted state write, empty authority, removed current, failed snapshot and legacy fallback');
// Exercise production append + persistence together, then restart from captured files.
function production(name,end){let s=source.slice(source.indexOf('  '+name),source.indexOf(end,source.indexOf('  '+name)));return s.replace(/: PersistedPlayState/g,'').replace(/ as PersistedPlayState/g,'').replace(/: SongItem\[\]/g,'').replace(/: (?:number|string|boolean|void)/g,'');}
const appendCode=production('appendToQueue(', '\n}\n').replace(/: Set<string>/g,'').replace(/new Set<string>/g,'new Set');
const persistCode=production('persistPlayState(', '\n  /**').replace(/get<number>/g,'get');
const PersistSession=new Function('PLAY_STATE_VERSION','DiagnosticLog','AppStorage','K_PROGRESS','queueKeyOf','hilog','DOMAIN','TAG',`return class {${appendCode} ${persistCode}}`)(1,diagnostics,{get:()=>0},'progress',s=>s.id,{info(){},warn(){}},0,'test');
let queueFile='',stateFile='';const live=new PersistSession();Object.assign(live,{queue:[online],current:online,currentIndex:0,playMode:'list',stateInited:true,stateRestored:true,queueVersion:1,lastPersistQueueVersion:-1,lastPersistAt:0,stateStore:{writeQueue(s){queueFile=s},write(s){stateFile=s}},bumpQueueVersion(){this.queueVersion++},pushQueueState(){this.persistPlayState()},notifyLibrary(){}});
live.persistPlayState(true);live.appendToQueue([local]);live.persistPlayState(true);
assert.deepEqual(restart(queueFile,JSON.parse(stateFile)).queue,[online,local]);
console.log('Production append -> persist -> restart passed (including immediate append within throttle)');



const librarySource=fs.readFileSync('entry/src/main/ets/core/sync/LocalLibrary.ets','utf8');
let mirror=librarySource.slice(librarySource.indexOf('  mirrorToSession(): void {'),librarySource.indexOf('\n  // ------------------------------------------------------------ 配置同步'));
mirror=mirror.slice(mirror.indexOf('{')+1,mirror.lastIndexOf('}')).replace(/: SongItem\[\]/g,'').replace(/: SongItem/g,'').replace(/: number/g,'');
const library={data:{defaultList:[online],loveList:[]},sideSongsOf:()=>[]};
const mirrored={queue:[local,online],adoptLibraryState(queue){this.queue=queue}};
new Function('PlaySession','fromLxMusicInfo','isSyncable','LIST_ID_LOVE',mirror).call(library,{getInstance:()=>mirrored},s=>s,s=>s.source!=='local','love');
assert.deepEqual(mirrored.queue,[local,online]);
console.log('Production library mirror preserves local-only queue during unrelated library edits');
