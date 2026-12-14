const assert=require('node:assert/strict'),fs=require('node:fs'),vm=require('node:vm'),crypto=require('node:crypto');
const ts=require('C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript');
const source=fs.readFileSync('entry/src/main/ets/core/plugin/PluginRegistry.ets','utf8').replace(/^import .*;\r?\n/gm,'').replace('export class','class')+'\nthis.Registry=PluginRegistry';
const files=new Map();let fail=false,zero=false;
const fake={OpenMode:{CREATE:1,READ_WRITE:2,TRUNC:4},accessSync:p=>files.has(p),readTextSync:p=>files.get(p),openSync:p=>{if(fail)throw Error('disk');files.set(p,'');return{fd:p}},writeSync:(p,b)=>{if(zero)return 0;const v=Buffer.from(b);files.set(p,files.get(p)+v.toString());return v.length},fsyncSync:()=>{},closeSync:()=>{},renameSync:(a,b)=>{files.set(b,files.get(a));files.delete(a)}};
const scope={fs:fake,PluginBroker:{init:()=>{},removeStorage:()=>{}},util:{TextEncoder:class{encodeInto(s){return Uint8Array.from(Buffer.from(s))}}},cryptoFramework:{createMd:()=>{let input;return{update:async v=>{input=v.data},digest:async()=>({data:crypto.createHash('sha256').update(input).digest()})}}}};
vm.runInNewContext(ts.transpileModule(source,{compilerOptions:{target:ts.ScriptTarget.ES2020}}).outputText,scope);
function pack(){const script='self.listenPlugin={invoke:()=>1}';return{manifest:{id:'test.plugin',name:'Test',version:'1.0.0',manifestVersion:1,apiVersion:1,minHostVersion:'1.0.0',capabilities:['lyrics.fetch'],networkDomains:[],packageDigest:crypto.createHash('sha256').update(script).digest('hex')},script}}
async function malformedPackages() {
 const r = new scope.Registry();
 for (const value of [null, [], {}, {manifest:null,script:'x'}]) await assert.rejects(r.preview(JSON.stringify(value)));
 for (const [key,value] of [['name',12],['description',{}],['capabilities',['lyrics.fetch','lyrics.fetch']],['networkDomains',[12]],['updateUrl','http://example.com/p.json']]) {
  const p=pack();p.manifest[key]=value;await assert.rejects(r.preview(JSON.stringify(p)));
 }
 files.set('/broken/plugins.json',JSON.stringify([{package:{manifest:{id:'x'},script:'x'},enabled:true,installedAt:1}]));
 assert.throws(()=>r.init({filesDir:'/broken'}));assert.equal(r.list().length,0);
 await assert.rejects(r.install(pack()));
 console.log('PASS plugin schema rejects malformed UI fields and preserves corrupted registry');
}
malformedPackages().catch(e=>{console.error(e);process.exitCode=1});
(async()=>{const r=new scope.Registry();r.init({filesDir:'/data'});r.setValidator(async()=>{});let changes=0;r.onChange(()=>changes++);await r.install(pack());assert.equal(r.list()[0].enabled,false);assert.throws(()=>r.getPackage('test.plugin'));r.setEnabled('test.plugin',true);const before=files.get('/data/plugins.json');fail=true;await assert.rejects(r.install(pack()));assert.equal(files.get('/data/plugins.json'),before);assert.equal(r.list()[0].enabled,true);fail=false;zero=true;await assert.rejects(r.install(pack()),/写入失败/);zero=false;const bad=pack();bad.script+='x';await assert.rejects(r.install(bad),/摘要/);r.setValidator(async()=>{throw Error('syntax')});await assert.rejects(r.install(pack()),/syntax/);assert.equal(r.list()[0].enabled,true);r.setValidator(async()=>{});scope.PluginBroker.removeStorage=()=>{throw Error('delete failed')};assert.throws(()=>r.remove('test.plugin'),/delete failed/);assert.equal(r.list()[0].enabled,false);scope.PluginBroker.removeStorage=()=>{};const stale=r.install(pack());r.remove('test.plugin');await assert.rejects(stale,/列表已变化/);assert.equal(r.list().length,0);assert.equal(changes,5);console.log('PASS production registry: authorization, digest, failure rollback, zero writes, removal, notifications');})().catch(e=>{console.error(e);process.exitCode=1});
