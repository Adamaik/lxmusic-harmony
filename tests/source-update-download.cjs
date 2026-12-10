const fs = require('fs'), vm = require('vm'), assert = require('assert');
const ts = require([process.env.DEVECO_TS,'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript','C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find(p=>p&&fs.existsSync(p)));
const source = fs.readFileSync('entry/src/main/ets/core/source/SourceCheckup.ets','utf8').replace(/^import .*;\r?\n/gm,'');
let response, writes = 0;
const oldScript = '/**\n * @name Test\n * @version 2.0\n */\nold();';
const engine = {listAllSources:()=>[{id:'a',name:'Test',version:'2.0',updateUrl:'https://example.test/update'}],readSourceScript:()=>oldScript,replaceSourceScript:()=>{writes++;throw Error('must not replace during check');}};
const scope = {exports:{},setTimeout,clearTimeout,SourceEngine:{getInstance:()=>engine},
  lxRequest:(url,options,done)=>done(response),
  parseSourceMeta:script=>{const header=script.match(/^\s*\/\*\*([\s\S]*?)\*\//);if(!header)throw Error('header');const version=header[1].match(/@version\s+(\S+)/);return {version:version?version[1]:''};}};
vm.runInNewContext(ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText,scope);
const check = async body => {response={ok:true,statusCode:200,body};return scope.exports.checkSourceUpdate('a');};
(async()=>{
  for (const html of ['<!DOCTYPE html><html><body>语雀更新页</body></html>','  <html lang="zh"><body>download</body></html>']) {
    const result=await check(html);assert.equal(result.hasUpdate,false);assert.equal(result.manualUpdateUrl,'https://example.test/update');assert(result.error.includes('更新地址是网页'));assert.equal(result.script,'');
  }
  let result=await check(oldScript.replace('2.0','3.0'));assert.equal(result.hasUpdate,true);assert.equal(result.remoteVersion,'3.0');assert.equal(result.manualUpdateUrl,undefined);
  result=await check(oldScript.replace('2.0','1.0'));assert.equal(result.hasUpdate,false);assert(result.note.includes('更旧'));
  response={ok:false,statusCode:503,body:'service unavailable'};result=await scope.exports.checkSourceUpdate('a');assert.equal(result.hasUpdate,false);assert(result.error.includes('503'));assert.equal(result.manualUpdateUrl,undefined);
  result=await check('this is not a source script');assert.equal(result.hasUpdate,false);assert(result.error.includes('缺少头部'));assert.equal(result.manualUpdateUrl,undefined);
  assert.equal(writes,0);console.log('PASS production source update download: HTML manual URL, valid upgrade, downgrade, HTTP failure and invalid script never replace storage');
})().catch(e=>{console.error(e);process.exitCode=1;});
