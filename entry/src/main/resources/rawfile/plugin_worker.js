'use strict';
self.onmessage = async function(event) {
 const m=event.data;
 try {
  const pending=new Map(); let serial=0;
  self.onmessage=e=>{const r=e.data;const p=pending.get(r.rpc);if(p){pending.delete(r.rpc);r.error?p.reject(new Error(r.error)):p.resolve(r.value);}};
  const rpc=(op,args)=>new Promise((resolve,reject)=>{const id=++serial;pending.set(id,{resolve,reject});self.postMessage({rpc:id,op,args});});
  const api=Object.freeze({fetch:url=>rpc('fetch',[String(url)]),storage:Object.freeze({get:key=>rpc('get',[String(key)]),set:(key,value)=>rpc('set',[String(key),String(value)])})});
  self.fetch=undefined; self.XMLHttpRequest=undefined; self.WebSocket=undefined; self.importScripts=undefined;
  Object.defineProperty(self,'Worker',{value:undefined,writable:false,configurable:false});
  Object.defineProperty(self,'SharedWorker',{value:undefined,writable:false,configurable:false});
  (0,eval)(m.script);
  if(!self.listenPlugin || typeof self.listenPlugin.invoke!=='function')throw Error('Missing listenPlugin.invoke');
  if(m.action==='__validate__'){self.postMessage({done:true,output:'null'});return;}
  const result=await self.listenPlugin.invoke(m.action,JSON.parse(m.input),api);
  const output=JSON.stringify(result===undefined?null:result);
  if(output.length>262144)throw Error('Plugin output too large');
  self.postMessage({done:true,output});
 }catch(e){self.postMessage({done:true,error:String(e)});}
};
