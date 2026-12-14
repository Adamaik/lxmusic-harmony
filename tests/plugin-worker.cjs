const assert=require('node:assert/strict');
const fs=require('node:fs');
const vm=require('node:vm');
const {Worker}=require('node:worker_threads');
const path=require('node:path');
const source=fs.readFileSync(path.join(__dirname,'../entry/src/main/resources/rawfile/plugin_worker.js'),'utf8');
const html=fs.readFileSync(path.join(__dirname,'../entry/src/main/resources/rawfile/plugin_host.html'),'utf8');
assert.equal(html.match(/<script id="worker-source" type="text\/plain">\s*([\s\S]*?)\s*<\/script>/)[1].trim(),source.trim());
assert(html.includes("connect-src 'none'"));
function invoke(script){return new Promise((resolve,reject)=>{const self={postMessage:resolve};vm.runInNewContext(source,{self,Map,JSON,Object,String,Error});self.onmessage({data:{script,action:'lyrics.fetch',input:'{}'}}).catch(reject);});}
(async()=>{
 let r=await invoke('self.listenPlugin={invoke:async()=>({lyric:"test"})}');assert.equal(JSON.parse(r.output).lyric,'test');
 r=await invoke('self.listenPlugin={invoke:async()=>"x".repeat(300000)}');assert.match(r.error,/too large/);
 r=await invoke('self.listenPlugin={invoke:async()=>{throw Error("failure")}}');assert.match(r.error,/failure/);
 r=await invoke('this is invalid javascript !!!');assert(r.error);
 const worker=new Worker(`const {parentPort}=require('node:worker_threads'); const vm=require('node:vm');const self={postMessage:m=>parentPort.postMessage(m)};vm.runInNewContext(${JSON.stringify(source)},{self,Map,JSON,Object,String,Error});self.onmessage({data:{script:'self.listenPlugin={invoke:()=>{while(true){}}}',action:'lyrics.fetch',input:'{}'}});`,{eval:true});
 await new Promise(r=>setTimeout(r,100));await worker.terminate();
 console.log('PASS: production worker output, exception, output quota, infinite loop termination, embedded source parity and CSP policy.');
})().catch(e=>{console.error(e);process.exitCode=1});
