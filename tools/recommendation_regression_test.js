const fs = require('fs');
const assert = require('assert/strict');
const source = fs.readFileSync('entry/src/main/ets/views/RecommendView.ets', 'utf8');
function method(name) {
  const start = source.indexOf(`  private ${name}(`) >= 0 ? source.indexOf(`  private ${name}(`) : source.indexOf(`  private async ${name}(`);
  const actual = start >= 0 ? start : source.indexOf(`  ${name}(`);
  const end = source.indexOf('\n  }', actual) + 4;
  assert(actual >= 0 && end > actual, name);
  return source.slice(actual, end).replace(/private /g, '')
    .replace(/: Promise<void>/g, '').replace(/: (?:LxPlaylistItem|LxMusicInfo|SongItem)\[\]/g, '')
    .replace(/: (?:number|string|boolean|void)/g, '');
}
let cookie = {wy:'A',tx:'A'}, response, now = Date.parse('2026-12-04T15:59:59Z');
const clock = class extends Date { static now(){return now;} };
const methods = ['recommendationDay','checkRecommendationDay','aboutToDisappear','loadWyRec','loadTxDaily','loadTxRadar','loadTxGuess'].map(method).join('\n');
const View = new Function('musicCookieHeader','getWyPersonalizedPlaylists','fetchTxDaily','fetchTxRadar','fetchTxGuess','PlaySession','songFromSearch','Date','clearInterval', `return class {${methods}}`)(p=>cookie[p],()=>response,()=>response,()=>response,()=>response,{getInstance:()=>({quality:'test'})},x=>x,clock,()=>{});
function view(platform='wy') {
 const v=new View(); Object.assign(v,{platform,wyLogged:true,txLogged:true,wyRecGeneration:0,txRecGeneration:0,wyRec:[{id:'old'}],wyRecCookie:'A',txRecCookie:'A',wyRecAsked:true,txDailyAsked:true,txRadarAsked:true,txGuessAsked:true});
 for(const k of ['Daily','Radar','Guess']) {v['tx'+k]=[{id:'old'}];v['tx'+k+'Source']={setItems(){}};}
 v.keepRecommended=x=>x;return v;
}
function deferred(){let resolve,reject;const promise=new Promise((a,b)=>{resolve=a;reject=b});return {promise,resolve,reject};}
// Execute the production reload reset section before network/board work.
const resetStart=source.indexOf('  private async reload(): Promise<void> {');
const resetEnd=source.indexOf('    // 刷新后那块', resetStart);
const resetBody=source.slice(source.indexOf('\n',resetStart)+1,resetEnd);
const reset=new Function('musicCookieHeader',`return function(){${resetBody}}`)(p=>cookie[p]);
for(const platform of ['wy','tx']) {
 cookie={wy:'A',tx:'A'};const v=view(platform);v.heroSource={setItems(){}};v.plazaRows={setItems(){}};v.gridCols=()=>2;
 reset.call(v);assert.equal(v[platform==='wy'?'wyRec':'txRadar'][0].id,'old');assert.equal(v.wyRecGeneration,1);assert.equal(v.txRecGeneration,1);
 cookie[platform]='B';reset.call(v);assert.deepEqual(v[platform==='wy'?'wyRec':'txRadar'],[]);
}
console.log('Production reload reset passed: same-account data retained, different-account data cleared, requests invalidated.');

(async()=>{
 let v=view();assert.equal(v.recommendationDay(),'2026-12-04');v.recDay=v.recommendationDay();let reloads=0;v.reload=()=>{reloads++};v.checkRecommendationDay();assert.equal(reloads,0);now+=1000;v.checkRecommendationDay();assert.equal(reloads,1);assert.equal(v.recDay,'2026-12-05');v.checkRecommendationDay();assert.equal(reloads,1);
 for(const [platform,loader,list,generation] of [['wy','loadWyRec','wyRec','wyRecGeneration'],...['Daily','Radar','Guess'].map(k=>['tx','loadTx'+k,'tx'+k,'txRecGeneration'])]) {
  cookie={wy:'A',tx:'A'};v=view(platform);let d=deferred();response=d.promise;let pending=v[loader]();cookie[platform]='B';d.resolve([{id:'stale-account'}]);await pending;assert.equal(v[list][0].id,'old');
  cookie={wy:'A',tx:'A'};v=view(platform);d=deferred();response=d.promise;pending=v[loader]();v[generation]++;d.resolve([{id:'stale-refresh'}]);await pending;assert.equal(v[list][0].id,'old');
  v=view(platform);response=Promise.reject(new Error('offline'));await v[loader]();assert.equal(v[list][0].id,'old');
  response=Promise.resolve([]);await v[loader]();assert.equal(v[list][0].id,'old');
  response=Promise.resolve([{id:'fresh'}]);await v[loader]();assert.equal(v[list][0].id,'fresh');
  v=view(platform);d=deferred();response=d.promise;pending=v[loader]();v.aboutToDisappear();d.resolve([{id:'after-dispose'}]);await pending;assert.equal(v[list][0].id,'old');assert.equal(v.recRefreshTimer,-1);
 }
 console.log('Recommendation production-method regression passed: Beijing day boundary, account/refresh/dispose races, offline/empty retention, successful replacement (four feeds).');
})().catch(e=>{console.error(e);process.exitCode=1});

