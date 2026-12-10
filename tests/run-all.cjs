/**
 * 一条命令跑完宿主回归：`npm test`
 *
 * 依赖：TypeScript 编译器。按以下顺序找：
 *   1. 环境变量 DEVECO_TS（DevEco 自带的 typescript 目录）
 *   2. 本仓库 node_modules/typescript（CI 里 npm install 后）
 *   3. Windows 上 DevEco 的两个常见安装路径（D: / C: 盘）
 *
 * 每个脚本单独起一个 node 进程（stdio 继承）：它们各自 stub 平台 API，
 * 放进同一进程会互相污染 require 缓存。
 */
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

function resolveTs() {
  const candidates = [
    process.env.DEVECO_TS,
    path.join(__dirname, '..', 'node_modules', 'typescript'),
    'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
    'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  ];
  for (const candidate of candidates) {
    if (candidate && fs.existsSync(candidate)) {
      return candidate;
    }
  }
  return '';
}

const ts = resolveTs();
if (!ts) {
  console.error('找不到 typescript：请设置 DEVECO_TS，或在仓库根目录 npm install');
  process.exit(1);
}
process.env.DEVECO_TS = ts;

const files = fs.readdirSync(__dirname)
  .filter((name) => name.endsWith('.cjs') && name !== 'run-all.cjs')
  .sort();
let failed = 0;
for (const name of files) {
  const result = spawnSync(process.execPath, [path.join(__dirname, name)], {
    stdio: 'inherit',
    env: process.env,
  });
  if (result.status !== 0) {
    failed += 1;
    console.error('FAIL ' + name);
  }
}
console.log('');
console.log(failed === 0 ? `ALL PASS ${files.length} scripts` : `${failed}/${files.length} scripts FAILED`);
process.exit(failed === 0 ? 0 : 1);
