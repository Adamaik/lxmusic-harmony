const fs=require('fs'),assert=require('assert');
const source=fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets','utf8');
const start=source.indexOf('  private retryAfterPlayFailure('),end=source.indexOf('\n  }',start);
const method=source.slice(start,end+4).replace('private ','').replace(/:\s*(?:string|boolean|SongItem)/g,'');
const DiagnosticLog={getInstance:()=>({event(){}})};
const hilog={warn(){}},DOMAIN=0,TAG='test';let auto=true;
const PlaySettings={getInstance:()=>({isAutoSourceSwitch:()=>auto})};
const MediaCache={getInstance:()=>({dropMusicUrl(){}})},SourceRouter={getInstance:()=>({markFailure(){}})},PlatformHealth=SourceRouter;
const SourceEngine={getInstance:()=>({getLoadedSourceId:()=> 'source'})},StartupTiming={getInstance:()=>({note(){}})};
const lowerQuality=(_json,_source,used)=> Number(used)>0?String(Number(used)-1):'';
const qualityLabel=x=>x,isDeadUrlError=()=>false;
const Session=eval('(class {'+method+'})');
function session(){return Object.assign(new Session(),{queue:[{quality:'6',musicInfoJson:'',source:'tx',name:'song'}],currentIndex:0,currentCacheQuality:'6',currentCacheKey:'key',resolvedSourceId:'source',skipSourceIds:[],failRetry:0,qualityFailRetry:0,notify(){},playAt(){this.calls++},calls:0});}
const x=session();for(let i=0;i<6;i++)assert(x.retryAfterPlayFailure('Unsupported Format'));
assert.equal(x.queue[0].quality,'0');assert.equal(x.failRetry,0);
for(let i=0;i<3;i++)assert(x.retryAfterPlayFailure('Unsupported Format'));
assert.equal(x.failRetry,3);assert.equal(x.retryAfterPlayFailure('Unsupported Format'),false);assert.equal(x.calls,9);
auto=false;const y=session();assert(y.retryAfterPlayFailure('decode'));y.queue[0].quality='0';assert.equal(y.retryAfterPlayFailure('decode'),false);assert.equal(y.failRetry,0);
x.currentIndex=-1;assert.equal(x.retryAfterPlayFailure('decode'),false);
assert(source.includes('this.failRetry = 0;'));
console.log('PASS production retry method: six downgrades preserve three source retries; bounded exhaustion; auto-switch disabled; invalid queue');

auto=true;const loop=session();for(let i=0;i<7;i++){loop.queue[0].quality='6';assert(loop.retryAfterPlayFailure('decode'));}
assert.equal(loop.qualityFailRetry,7);assert.equal(loop.failRetry,0);
for(let i=0;i<3;i++){loop.queue[0].quality='6';assert(loop.retryAfterPlayFailure('decode'));}
assert.equal(loop.retryAfterPlayFailure('decode'),false);assert.equal(loop.calls,10);
assert(source.includes('this.qualityFailRetry = 0;'));
console.log('PASS repeated high-quality negotiation exhausts independent downgrade and source budgets');
const scoped=session();scoped.queue[0].quality='0';scoped.skipSourcePlatform='tx';scoped.skipSourceIds=['old'];scoped.queue[0].source='wy';
assert(scoped.retryAfterPlayFailure('failed'));assert.equal(scoped.skipSourcePlatform,'wy');assert.deepEqual(scoped.skipSourceIds,['source']);
console.log('PASS source exclusions reset when actual failed platform changes');
