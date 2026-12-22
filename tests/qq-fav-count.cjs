/**
 * QQ 歌曲收藏数客户端回归：20 首/批、去重、保序、缓存、缺失项处理。
 * 网络用 stub，不访问外网；跑法：node tests/qq-fav-count.cjs
 */
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const ts = require([process.env.DEVECO_TS,
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript'].find((p) => p && fs.existsSync(p)));
const source = fs.readFileSync('entry/src/main/ets/core/music/QqFavCount.ets', 'utf8')
  .replace(/^import[\s\S]*?;\r?\n/gm, '');
let requests = [];
const scope = {
  exports: {},
  asNumber: (v, f = 0) => (typeof v === 'number' ? v : Number(v) || f),
  asRecord: (v) => (v && typeof v === 'object' && !Array.isArray(v) ? v : {}),
  hilog: { warn() {}, info() {} },
  httpPostJson: async (url, body, headers) => {
    const ids = body.req_0.param.v_songId;
    assert(ids.length <= 20, '一次最多 20 个 songid');
    assert(url.includes('musicu.fcg'));
    requests.push(ids.slice());
    const nums = {};
    for (const id of ids) {
      nums[id] = id === 999 ? undefined : id * 10;
    }
    if (ids.includes(8888)) {
      return { code: 0, req_0: { code: 1000, data: {} } };
    }
    return { code: 0, req_0: { code: 0, data: { m_numbers: nums } } };
  },
};
vm.runInNewContext(ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
}).outputText, scope);
const { fetchFavCounts, cachedFavCount } = scope.exports;
(async () => {
  requests = [];
  const first = await fetchFavCounts([1, 2, 3, 2, 999]);
  assert.deepEqual(requests.flat().sort((a, b) => a - b), [1, 2, 3, 999]);
  assert.equal(first.get(1), 10);
  assert.equal(first.get(999), 0);
  assert.equal(cachedFavCount(1), 10);
  assert.equal(cachedFavCount(999), 0);
  // 第二次全部命中缓存，不再发请求
  requests = [];
  const second = await fetchFavCounts([1, 2, 3]);
  assert.equal(requests.length, 0);
  assert.equal(second.get(3), 30);
  // 45 个 id 自动拆成 3 批（≤20）
  requests = [];
  const ids = [];
  for (let i = 1000; i < 1045; i++) ids.push(i);
  const many = await fetchFavCounts(ids);
  assert.equal(requests.reduce((n, b) => n + b.length, 0), 45);
  assert(requests.every((b) => b.length <= 20));
  assert.equal(many.get(1044), 10440);
  // 上游返回非 0 错误码时，不写入缓存也不返回 0
  const errResp = await fetchFavCounts([8888]);
  assert.equal(errResp.has(8888), false);
  assert.equal(cachedFavCount(8888), null);
  console.log('PASS qq fav count: dedupe, batch<=20, cache, missing->0, error->skip');
})().catch((e) => { console.error(e); process.exitCode = 1; });
