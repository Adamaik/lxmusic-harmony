const fs = require('fs');
const assert = require('assert/strict');
const source = fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets', 'utf8');
function method(name, end) {
  return source.slice(source.indexOf('  ' + name), source.indexOf(end, source.indexOf('  ' + name)))
    .replace(/: SongItem \| null/g, '').replace(/: SongItem\[\]/g, '').replace(/: SongItem/g, '')
    .replace(/: (?:boolean|string|number|void)/g, '').replace(/: Promise<number>/g, '')
    .replace(/const loader:.*? = this.queueExtendLoader;/, 'const loader = this.queueExtendLoader;');
}
const add = method('addToQueue(', '\n  removeAt');
const extend = method('async requestQueueExtend(', '\n  /** 追加到队尾');
const Session = new Function('queueKeyOf', `return class { constructor() {this.queue=[];this.currentIndex=-1;this.queueExtendGeneration=0;} get current(){return this.queue[this.currentIndex] || null;} bumpQueueVersion(){} pushQueueState(){} notifyLibrary(){} appendToQueue(items){this.queue.push(...items);return items.length;} ${add} ${extend} }`)(s => s.id);
global.hilog = {info(){}};
for(const [index, move, next] of [[1,0,true],[1,2,true],[1,1,true],[1,1,false],[1,0,false]]) {
 const session = new Session();session.queue=['A','B','C'].map(id=>({id}));session.currentIndex=index;
 const current=session.current;session.addToQueue(session.queue[move],next);
 assert.equal(session.current,current);assert.equal(session.queue.length,3);
 if(move!==index && next) assert.equal(session.queue[session.currentIndex+1].id,['A','B','C'][move]);
}
(async()=>{
 const session=new Session();let resolve;const loader=()=>new Promise(r=>resolve=r);
 session.queueExtendLoader=loader;const pending=session.requestQueueExtend(3);
 session.queue=[{id:'new'}];session.queueExtendGeneration++;session.queueExtendLoader=loader;
 resolve([{id:'stale'}]);assert.equal(await pending,0);assert.deepEqual(session.queue,[{id:'new'}]);
 session.queueExtendLoader=async()=>[{id:'fresh'}];assert.equal(await session.requestQueueExtend(1),1);
 console.log('Queue regression tests passed: current identity, moves, stale and fresh extensions');
})().catch(e=>{console.error(e);process.exitCode=1});
