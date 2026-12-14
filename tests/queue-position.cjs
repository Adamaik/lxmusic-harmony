const fs=require('fs'),vm=require('vm'),assert=require('assert'),ts=require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const raw=fs.readFileSync('entry/src/main/ets/views/PlayQueueSheet.ets','utf8'),source=fs.readFileSync('entry/src/main/ets/ui/SongListSource.ets','utf8').replace(/^import .*;\r?\n/gm,'');
function method(signature){const at=raw.indexOf(signature);assert(at>=0,signature);return raw.slice(at,raw.indexOf('\n  }',at)+4)}
let queue=Array.from({length:20},(_,i)=>({id:'s'+i,name:'Song '+i,singer:'Singer'})),session={queue,currentIndex:12,canExtendQueue:true,requestQueueExtend:async()=>0},timers=new Map(),timerId=0;
const scope={exports:{},PlaySession:{getInstance:()=>session},Date,EXT_SHORT_QUEUE:8,EXTEND_PROGRESS:.85,EXTEND_NEAR:3,EXTEND_COOLDOWN_MS:1200,EXTEND_DEBOUNCE_MS:180,EXTEND_CHUNK:10,hilog:{info(){}},setTimeout:fn=>{timers.set(++timerId,fn);return timerId},clearTimeout:id=>timers.delete(id)};
const transpile=s=>ts.transpileModule(s,{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText;
vm.runInNewContext(transpile(source),scope);const Source=scope.exports.SongListSource;
vm.runInNewContext(transpile('export class Queue { '+['  aboutToAppear():','  private refresh():','  aboutToDisappear():','  private maybeExtend(','  private async extendQueue():','  private isPlaying('].map(method).join('\n')+' }'),scope);
const events=[],data=new Source(),listener={onDataReloaded:()=>events.push(['reload']),onDataChange:i=>events.push(['change',i]),onDataAdd:i=>events.push(['add',i]),onDataDelete:i=>events.push(['delete',i])};data.registerDataChangeListener(listener);let scrolls=0;
const q=Object.assign(new scope.exports.Queue(),{source:data,items:[],playingIndex:-1,initialRow:0,currentId:'s12',visible:false,extendTimer:-1,lastExtendAt:0,extending:false,scroller:{scrollToIndex(){scrolls++}}});
(async()=>{
q.aboutToAppear();assert.equal(q.initialRow,12);assert.equal(data.totalCount(),20);assert.equal(scrolls,0);assert.equal(events.filter(x=>x[0]==='reload').length,0);events.length=0;
q.refresh();q.refresh();q.refresh();assert.deepEqual(events,[]);assert.equal(q.initialRow,12);
session.currentIndex=13;q.currentId='s13';q.refresh();assert.deepEqual(events,[['change',12],['change',13]]);assert.equal(q.initialRow,12);assert.equal(scrolls,0);events.length=0;
session.queue=queue.slice();session.queue[14]={...queue[13]};session.currentIndex=14;q.refresh();assert(!q.isPlaying(q.items[13],13));assert(q.isPlaying(q.items[14],14));assert.equal(events.filter(x=>x[0]==='reload').length,0);events.length=0;
session.queue=session.queue.concat({id:'new',name:'New',singer:''});q.refresh();assert.deepEqual(events,[['add',20]]);events.length=0;
session.queue=session.queue.slice(0,-1);q.refresh();assert.deepEqual(events,[['delete',20]]);events.length=0;
session.queue=session.queue.map((s,i)=>i===0?{...s,name:'Renamed'}:s);q.refresh();assert.deepEqual(events,[['change',0]]);events.length=0;
q.maybeExtend(19);assert.equal(timers.size,1);q.aboutToDisappear();assert.equal(timers.size,0);assert.equal(q.extendTimer,-1);session.currentIndex=5;q.currentId='s5';q.refresh();assert.equal(q.playingIndex,14);q.aboutToAppear();assert.equal(q.initialRow,5);assert.equal(q.playingIndex,5);assert.equal(scrolls,0);
q.aboutToDisappear();q.maybeExtend(19);assert.equal(timers.size,0);data.unregisterDataChangeListener(listener);events.length=0;data.notifyItemChanged(1);assert.deepEqual(events,[]);
assert(raw.includes('initialIndex: this.initialRow'));assert(!raw.includes('scrollToIndex('));assert(!raw.includes('this.source.setItems('));
console.log('PASS production queue positioning: initial layout, repeated watchers, change highlight, duplicate row, append/delete/metadata without reload or scroll, close/reopen and timer cleanup');
})().catch(e=>{console.error(e);process.exitCode=1});
