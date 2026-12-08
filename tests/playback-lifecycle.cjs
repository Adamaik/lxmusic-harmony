const fs = require('fs');
const assert = require('assert');
const source = fs.readFileSync('entry/src/main/ets/core/player/PlaybackService.ets', 'utf8');
function extract(name) {
 const start = source.indexOf('  private async ' + name + '(');
 return source.slice(start, source.indexOf('\n  }', start) + 4)
 .replace('private async', 'async').replace(/:\s*Promise<void>/g, '')
 .replace(/:\s*\(\) => void/g, '').replace(/:\s*(?:WantAgent\s*\|\s*null|boolean|string|number)/g, '')
 .replace(/new Promise<void>/g, 'new Promise');
}
const DiagnosticLog = {getInstance: () => ({newId: () => 'id', event() {}})};
const hilog = {info(){}, warn(){}, error(){}};
const DOMAIN = 0, TAG = 'test';
let calls = [], release;
const backgroundTaskManager = {BackgroundMode:{AUDIO_PLAYBACK:1}, async startBackgroundRunning(){calls.push('start'); await new Promise(r=>release=r);}, async stopBackgroundRunning(){calls.push('stop');}};
const Service = eval('(class {' + extract('startBackgroundTask') + extract('stopBackgroundTask') + '})');
function service() { return Object.assign(new Service(), {context:{},backgroundRevision:0,backgroundOperation:Promise.resolve(),taskStarting:false,taskRunning:false,taskPending:false,isPlayState:()=>true,buildWantAgent:async()=>({})}); }
(async()=>{
 const x=service(); const a=x.startBackgroundTask();
 while(!release) await Promise.resolve();
 const b=x.stopBackgroundTask();
 release(); await Promise.all([a,b]);
 assert.deepEqual(calls,['start','stop']);
 assert.equal(x.taskStarting,false);
 calls=[]; release=undefined;
 const y=service(); let agent;
 y.buildWantAgent=()=>new Promise(r=>agent=r);
 const c=y.startBackgroundTask(); while(!agent) await Promise.resolve();
 const d=y.stopBackgroundTask(); y.context=null;
 agent({}); await Promise.all([c,d]);
 assert.deepEqual(calls,['stop']);
 assert(source.includes('generation !== this.lifecycle'));
 assert(source.includes('const failedSession = this.session'));
 console.log('PASS: actual background methods serialize stop after pending start and cancel pre-native start after close');
})().catch(e=>{console.error(e);process.exitCode=1;});
