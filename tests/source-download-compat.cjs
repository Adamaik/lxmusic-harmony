let initFallbackErrors = [];
let expectingInitFallback = false;
process.on('unhandledRejection', error => {
  const causes = error.errors || [];
  if (expectingInitFallback && error.name === 'AggregateError' && causes.length === 2
      && causes.every(c => c.name === 'Error' && /:423:11/.test(String(c.stack)))) {
    initFallbackErrors.push(error);
  } else {
    process.exitCode = 1;
    console.log(JSON.stringify({sourceUnhandledRejection:error.name}));
  }
});
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const assert = require('node:assert/strict');
const root = path.join(__dirname, '../entry/src/main/resources/rawfile');
function sandbox(script = '', env = 'mobile') {
  const messages = [];
  const context = vm.createContext({ __lx_bootstrap__: {key:'test', rawScript:script, env}, lxBridge: {postMessage(action, json) { messages.push({action, data:JSON.parse(json)}); }}, setTimeout() {return 1;}, clearTimeout() {}, console: {log(){},info(){},warn(){},error(){},debug(){}} }, {codeGeneration:{strings:false,wasm:false},microtaskMode:'afterEvaluate'});
  vm.runInContext('let seed = 1; Math.random = () => ((seed++ * 16807) % 2147483647) / 2147483647; Date.now = () => 1700000000000;', context);
  for (const file of ['lx_utils.js','lx_preload.js']) vm.runInContext(fs.readFileSync(path.join(root,file),'utf8').replace('bufToString (buf, format) {', 'bufToString (buf, format) { (global.__formats || (global.__formats = [])).push(format); if(format === \'base64\' && U.base64EncodeBytes(Array.from(buf)) !== U.str2b64(U.bytesToString(Array.from(buf)))) global.__binaryCorruption = (global.__binaryCorruption || 0) + 1;'), context, {timeout:1000});
  return {context,messages};
}
function native(context,action,data) {
 context.payload=JSON.stringify(data);
 vm.runInContext(`__lx_native__('test', '${action}', payload)`,context,{timeout:1000});
}
function drain(context) { for(let i=0;i<20;i++) vm.runInContext('void 0',context,{timeout:1000}); }
const {context} = sandbox();
assert.equal(vm.runInContext("lx.utils.buffer.bufToString(new Uint8Array([0,127,128,255]), 'base64')",context), 'AH/wv4CA');
console.log('Upstream UTF-8 base64 semantics passed');
(async () => {
if (process.argv[2]) {
  const files = fs.readdirSync(process.argv[2], {recursive:true}).filter(f=>f.endsWith('.js'));
  for (const file of files) {
    const script = fs.readFileSync(path.join(process.argv[2],file),'utf8');
    const traces = {}; const playbackUrls = {};
    for (const env of ['mobile', 'desktop']) {
    const {context,messages} = sandbox(script, env);
    try {
      initFallbackErrors = [];
      expectingInitFallback = /^野[花草]/.test(path.basename(file));
      vm.runInContext(script,context,{timeout:2000});
      // Exercise each source's own offline fallback; no remote code is fetched.
      for (const m of messages.slice().filter(m=>m.action==='request')) native(context,'response',{requestKey:m.data.requestKey,response:{statusCode:200,headers:{},body:{latest:{vinfo:{'':{s:'kw|128k&kg|128k&tx|128k&wy|128k&mg|128k'}}}}}});
      drain(context);
      const init=messages.find(m=>m.action==='init');
      assert.ok(init && init.data.status, 'source did not initialize');
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(initFallbackErrors.length, expectingInitFallback ? 1 : 0, 'unexpected metadata fallback rejection count');
      expectingInitFallback = false;
      const results=[];
      for (const [source,capability] of Object.entries(init.data.info.sources)) {
        const start=messages.length;
        native(context,'request',{requestKey:source,data:{source,action:'musicUrl',info:{type:capability.qualitys[0],musicInfo:{id:'12345',songmid:'12345',hash:'0123456789ABCDEF0123456789ABCDEF',copyrightId:'12345',name:'fixture',singer:'fixture',albumName:'fixture'}}}});
        drain(context);
        for(const m of messages.slice(start).filter(m=>m.action==='request')) native(context,'response',{requestKey:m.data.requestKey,response:{statusCode:200,statusMessage:'OK',headers:{'content-type':'application/json'},body: path.basename(file).includes('17') ? {code:source==='mg'?'000000':200,data:{url:'https://fixture.invalid/music.mp3'},url:'https://fixture.invalid/music.mp3'} : {code:0,data:'https://fixture.invalid/music.mp3',url:'https://fixture.invalid/music.mp3'}}});
        drain(context);
        const reply=messages.slice(start).find(m=>m.action==='response');
        assert.equal(reply?.data.status, true, source + ' musicUrl fixture failed');
        results.push({source,fixture:'verified',requests:messages.slice(start).filter(m=>m.action==='request').length,status:reply?.data.status,error:reply?.data.errorMessage});
      }
      playbackUrls[env] = messages.filter(m=>m.action==='response').map(m=>m.data.data);
      traces[env] = messages.filter(m=>m.action==='request').map(m=>({url:m.data.url, options:m.data.options}));
      console.log(JSON.stringify({file:path.basename(file),env,inited:true,results}));
    }
    catch(e) {process.exitCode=1; console.log(JSON.stringify({file:path.basename(file),env,error:e.name,message:e.message}));}
    }
    if (traces.mobile && traces.desktop) {
      assert.equal(traces.mobile.length, traces.desktop.length, 'Environment changed request count');
      const differences=traces.mobile.map((m,i)=>{ const d=traces.desktop[i]; const headers = [...new Set([...Object.keys(m.options.headers||{}),...Object.keys(d.options.headers||{})])].filter(k=>m.options.headers?.[k]!==d.options.headers?.[k]); return {request:i,urlChanged:m.url!==d.url,headerNamesChanged:headers}; }).filter(d=>d.urlChanged||d.headerNamesChanged.length);
      console.log(JSON.stringify({file:path.basename(file),playbackResultsChanged:JSON.stringify(playbackUrls.mobile)!==JSON.stringify(playbackUrls.desktop),environmentDifferences:differences}));
    }
  }
}

})().catch(error => { process.exitCode=1; console.log(JSON.stringify({harnessFailure:error.name})); });
