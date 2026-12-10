/**
 * 静态边界守卫（架构约束的 grep 版）
 *
 * 对应 docs/心动模式与画像-重构方案.md §2 的硬规则：
 *   1. 画像写者唯一：HeartProfile 只在 ProfileService 里 new，外部只能拿 ProfileView；
 *   2. 视图层不直接写心动设置：views/*.ets 里不许出现 RecommendSettings.getInstance().set*
 *   3. heart 模块不直接开文件写：只允许 HeartFile / ProfileStore / HeartCache；
 *   4. 已删除的 HeartStore 不许再出现。
 *
 * 这不是替代类型系统，而是防止「新代码图省事绕过门面」——CI 与本地都能跑。
 */
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve('entry/src/main/ets');
const files = [];
(function walk(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const abs = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walk(abs);
    } else if (entry.name.endsWith('.ets')) {
      files.push(abs);
    }
  }
})(root);

const problems = [];
function rel(abs) {
  return path.relative(root, abs).replace(/\\/g, '/');
}
function read(abs) {
  return fs.readFileSync(abs, 'utf8');
}
/** 只检查代码：注释里提到 HeartStore/旧写法是允许的 */
function codeOf(text) {
  return text.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');
}

for (const abs of files) {
  const name = rel(abs);
  const text = codeOf(read(abs));

  // 1. HeartProfile 只在 ProfileService 里实例化
  if (!name.endsWith('core/heart/ProfileService.ets') && /new\s+HeartProfile\s*\(/.test(text)) {
    problems.push(`${name}: 只有 ProfileService 能 new HeartProfile（画像唯一写者）`);
  }

  // 2. 视图层不直接写设置
  if (name.startsWith('views/') && /RecommendSettings\.getInstance\(\)\.set[A-Za-z]+/.test(text)) {
    problems.push(`${name}: 视图层直接写 RecommendSettings，请走 HeartSettings/ProfileService`);
  }

  // 3. heart 模块不直接开写文件句柄
  const allowedWriters = ['core/heart/HeartFile.ets', 'core/heart/ProfileStore.ets', 'core/heart/HeartCache.ets'];
  if (name.startsWith('core/heart/') && !allowedWriters.includes(name)
    && /fs\.openSync\([^)]*OpenMode\.(READ_WRITE|CREATE)/.test(text)) {
    problems.push(`${name}: heart 模块直接开文件写，请用 HeartFile.writeTextAtomic`);
  }

  // 4. 不允许再引用已删除的 HeartStore
  if (/\bHeartStore\b/.test(text)) {
    problems.push(`${name}: 引用了已删除的 HeartStore（用 ProfileStore/ProfileService）`);
  }
}

if (problems.length > 0) {
  console.error('边界守卫失败：');
  for (const problem of problems) {
    console.error(' - ' + problem);
  }
  process.exit(1);
}
console.log(`PASS 静态边界守卫：${files.length} 个 .ets（画像唯一写者 / 视图不直写设置 / heart 不裸开文件 / 无 HeartStore）`);
