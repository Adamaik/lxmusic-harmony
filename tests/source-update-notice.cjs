const fs = require('fs');
const vm = require('vm');
const assert = require('assert');
const source = fs.readFileSync('entry/src/main/ets/core/source/SourceEngine.ets', 'utf8');
const start = source.indexOf('  private handleUpdateAlert(');
const end = source.indexOf('  // ------------------------------------------------------------ 工具', start);
let body = source.slice(start, end).replace('private handleUpdateAlert(dataJson: string): void', 'handleUpdateAlert(dataJson)')
  .replace(/ as UpdateAlertData/g, '').replace(/: (?:string|boolean|SourceUpdateNotice)/g, '');
const timers = [];
const events = [];
const scope = { setTimeout: fn => timers.push(fn), engine: { loadedSourceId: 'a',
  store: { setUpdateUrl: () => { events.push('saved'); return true; } },
  automaticUpdateListener: null, updateNotices: new Map(), updateNoticeListener: notice => events.push(notice), pushLog() {} } };
vm.runInNewContext('engine.handleUpdateAlert = function' + body.slice(body.indexOf('(')), scope);
scope.engine.handleUpdateAlert(JSON.stringify({name:'test',log:'new',updateUrl:'https://example.com/source.js'}));
assert.deepEqual(events, ['saved']);
assert.equal(scope.engine.updateNotices.get('a').id, 'a');
timers.shift()();
assert.equal(events[1].updateUrl, 'https://example.com/source.js');
scope.engine.updateNoticeListener = () => { throw Error('listener'); };
scope.engine.handleUpdateAlert('{}');
assert.doesNotThrow(() => timers.shift()());
assert(source.includes('initPromise.catch(() => {});'));
assert(source.includes('SOURCE_UPDATE_REQUIRED:'));
assert(source.includes('this.assertLoadGeneration(generation);'));
console.log('PASS update notices persist before asynchronous notification and isolate listener failure');

// A queued notice belongs to its original mounted listener only.
scope.engine.handleUpdateAlert('{}');
const queued = timers.shift();
let nextPageCalls = 0;
scope.engine.updateNoticeListener = () => nextPageCalls++;
queued();
assert.equal(nextPageCalls, 0);
// Clearing a notice for reload also invalidates queued notifications.
scope.engine.handleUpdateAlert('{}');
scope.engine.updateNotices.delete('a');
timers.shift()();
assert.equal(nextPageCalls, 0);
assert(source.includes('this.clearUpdateNotice(id);'));

let automaticCalls=0; scope.engine.automaticUpdateListener=()=>automaticCalls++; scope.engine.updateNoticeListener=null; scope.engine.handleUpdateAlert('{}'); while(timers.length)timers.shift()(); assert.equal(automaticCalls,1,'service listener survives UI unmount');
