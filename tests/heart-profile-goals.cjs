/**
 * 最初画像规划的 7 项补全回归（宿主侧，不需要设备）
 *
 * 覆盖：
 *   1. 近期兴趣：逐次行为快照、时间戳 + 行为权重、置信度回退；
 *   2. 探索/保守：新歌比例、年代/专辑多样性、ε 可配置的纯策略；
 *   3. 情境模型：小时 / 星期槽的偏好与持久化；
 *   4. 画像更新：双速衰减与周/月负向重估；
 *   5. 自述条件化：「古风偏柔情 / 粤语快歌兴趣低」等条件解析与打分；
 *   6. 负向偏好自动来源：跳过推导、阈值、周/月衰减；
 *   7. 独立风味软种子层：分层锚点与维度组合匹配。
 *
 * 跑法：node tests/heart-profile-goals.cjs
 */

const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');

const TS_CANDIDATES = [
  process.env.DEVECO_TS,
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
];
const tsPath = TS_CANDIDATES.find((candidate) => candidate && fs.existsSync(candidate));
if (!tsPath) {
  throw new Error('找不到 DevEco 自带的 typescript（可用 DEVECO_TS 指定路径）');
}
const ts = require(tsPath);

const ROOT = path.resolve('entry/src/main/ets');
const files = new Map();
const fakeFs = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, APPEND: 4, TRUNC: 8 },
  accessSync: (p) => files.has(p),
  readTextSync: (p) => files.get(p) ?? '',
  openSync: (p, mode) => {
    if ((mode & 8) !== 0 || !files.has(p)) {
      files.set(p, '');
    }
    return { fd: p };
  },
  writeSync: (fd, text) => {
    files.set(fd, (files.get(fd) ?? '') + text);
    return text.length;
  },
  fsyncSync: () => {},
  closeSync: () => {},
  renameSync: (from, to) => {
    if (!files.has(from)) {
      throw new Error('tmp 不存在');
    }
    files.set(to, files.get(from));
    files.delete(from);
  },
  unlinkSync: (p) => {
    files.delete(p);
  },
};
const hilog = { info: () => {}, warn: () => {}, error: () => {}, debug: () => {} };
function kitStub(spec) {
  if (spec === '@kit.PerformanceAnalysisKit') { return { hilog }; }
  if (spec === '@kit.AbilityKit') { return { common: {} }; }
  if (spec === '@kit.CoreFileKit') { return { fileIo: fakeFs }; }
  throw new Error('未 stub 的平台模块: ' + spec);
}
function makeLoader() {
  const cache = new Map();
  function load(file) {
    const withExt = file.endsWith('.ets') ? file : file + '.ets';
    const abs = path.isAbsolute(withExt) ? withExt : path.join(ROOT, withExt);
    if (cache.has(abs)) {
      return cache.get(abs).exports;
    }
    const source = fs.readFileSync(abs, 'utf8');
    const js = ts.transpileModule(source, {
      compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
    }).outputText;
    const module = { exports: {} };
    cache.set(abs, module);
    const localRequire = (spec) => {
      if (spec.startsWith('@kit')) {
        return kitStub(spec);
      }
      if (spec.startsWith('.')) {
        return load(path.resolve(path.dirname(abs), spec));
      }
      return require(spec);
    };
    const wrapper = vm.runInThisContext(
      '(function (exports, require, module, __filename, __dirname) {' + js + '\n})',
      { filename: abs },
    );
    wrapper(module.exports, localRequire, module, abs, path.dirname(abs));
    return module.exports;
  }
  return load;
}

const load = makeLoader();
const DAY = 24 * 60 * 60 * 1000;
const vec = (values) => Float32Array.from(values);

// ================================================================ 1. 近期兴趣
{
  const recent = load('core/heart/RecentInterest');
  const types = load('core/heart/HeartTypes');

  // 1.1 行为权重：跳过为负、收藏 > 听完 > 播放
  assert.ok(recent.behaviorWeightOf(types.FB_SKIP, 1) < 0);
  assert.ok(recent.behaviorWeightOf(types.FB_LIKE, 1) > recent.behaviorWeightOf(types.FB_COMPLETE, 1));
  assert.ok(recent.behaviorWeightOf(types.FB_COMPLETE, 1) > recent.behaviorWeightOf(types.FB_PLAY, 1));

  // 1.2 时间衰减：3 天前的权重是今天的一半
  const now = 10 * DAY;
  const vectors = [vec([1, 0]), vec([0, 1])];
  const samples = [
    { at: now - 3 * DAY, weight: 1, kind: types.FB_LIKE },
    { at: now, weight: 1, kind: types.FB_LIKE },
  ];
  const weighted = recent.weightedRecentVector(vectors, samples, 2, now);
  assert.equal(weighted.fallback, false);
  assert.ok(weighted.vec[1] > weighted.vec[0], '越近的样本权重越大');
  assert.ok(Math.abs(weighted.confidence - 0.5) < 0.01, `置信度应为 1.5/(1.5+1.5)：${weighted.confidence}`);

  // 1.3 置信度回退：一次普通播放的权重不足阈值 → 回退，不产出近期向量
  const weak = recent.weightedRecentVector([vec([0, 1])],
    [{ at: now, weight: recent.behaviorWeightOf(types.FB_PLAY, 0.5), kind: types.FB_PLAY }], 2, now);
  assert.equal(weak.fallback, true);
  assert.equal(weak.vec, null);
  assert.ok(weak.confidence < recent.RECENT_MIN_CONFIDENCE);

  // 1.4 跳过是负权重：会把近期向量从那一类推开
  const neg = recent.weightedRecentVector([vec([1, 0]), vec([0, 1])], [
    { at: now, weight: 1, kind: types.FB_LIKE },
    { at: now, weight: recent.behaviorWeightOf(types.FB_SKIP, 1), kind: types.FB_SKIP },
  ], 2, now);
  assert.ok(neg.vec[1] < 0, '跳过方向的分量应为负');

  // 1.5 流水快照：显式 liked/skipped/kind 优先；旧记录按播放比例推断
  const likedSample = recent.sampleOfListen({
    startedAt: now, playedMs: 10000, durationMs: 240000, liked: true, skipped: false, feedbackKind: types.FB_LIKE,
  });
  assert.equal(likedSample.kind, types.FB_LIKE);
  assert.ok(likedSample.weight > 0);
  const skippedSample = recent.sampleOfListen({
    startedAt: now, playedMs: 5000, durationMs: 240000, liked: false, skipped: true, feedbackKind: types.FB_SKIP,
  });
  assert.equal(skippedSample.kind, types.FB_SKIP);
  assert.ok(skippedSample.weight < 0);
  const inferred = recent.sampleOfListen({ startedAt: now, playedMs: 220000, durationMs: 240000 });
  assert.equal(inferred.kind, types.FB_COMPLETE);
  const discounted = recent.sampleOfListen({
    startedAt: now, playedMs: 10000, durationMs: 240000, liked: true, skipped: false,
    feedbackKind: types.FB_LIKE, behaviorFactor: 0.5,
  });
  assert.ok(Math.abs(discounted.weight - likedSample.weight * 0.5) < 1e-9,
    '种子会话的源系数要作用到近期兴趣权重');
  console.log('PASS 近期兴趣：行为权重 / 时间衰减 / 置信度回退 / 跳过负权 / 流水快照');
}

// ================================================================ 2. 探索 / 保守
{
  const div = load('core/heart/HeartDiversity');
  const types = load('core/heart/HeartTypes');
  const engineMod = load('core/heart/HeartEngine');

  assert.equal(div.newSongTarget(10, 0), 0);
  assert.equal(div.newSongTarget(10, 0.3), 3);
  assert.equal(div.newSongTarget(4, 0.5), 2);
  assert.equal(div.newSongTarget(10, 2), 10, '比例夹到 1');

  const docOf = (id, year, album, singer) => {
    const d = new types.HeartDoc();
    d.id = id;
    d.name = '歌' + id;
    d.singer = singer;
    d.album = album;
    d.year = year;
    return d;
  };
  // 年代上限：8 首一批，同一年代最多 4 首
  const quota = new div.DiversityQuota(8, 0.5, 0);
  assert.equal(quota.eraCapValue(), 4);
  let eraAllowed = 0;
  for (let i = 0; i < 8; i++) {
    const d = docOf('e' + i, '1995', '专辑' + i, '歌手' + i);
    if (quota.allows(d)) {
      quota.add(d);
      eraAllowed += 1;
    }
  }
  assert.equal(eraAllowed, 4, '1995 年代最多 4 首');
  // 专辑上限：8 首一批，同专辑最多 2 首
  const albumQuota = new div.DiversityQuota(8, 0, 0.25);
  assert.equal(albumQuota.albumCapValue(), 2);
  let albumAllowed = 0;
  for (let i = 0; i < 6; i++) {
    const d = docOf('a' + i, '2000', '同一张专辑', '歌手' + i);
    if (albumQuota.allows(d)) {
      albumQuota.add(d);
      albumAllowed += 1;
    }
  }
  assert.equal(albumAllowed, 2, '同一张专辑最多 2 首');

  // 引擎：新歌比例下限会把新歌换进批次
  const engine = new engineMod.HeartEngine(new types.HeartOptions());
  engine.weightsRef().eps = 0;
  const docs = [];
  for (let i = 0; i < 6; i++) {
    const d = docOf('s' + i, i < 2 ? '2025' : '1995', '专辑' + i, '歌手' + i);
    d.freshBoost = i < 2 ? 1 : 0;
    docs.push(d);
  }
  engine.setLibrary(docs);
  engine.setSeeds([docs[0]]);
  engine.setBatchPolicy(1, 0, 0);
  const picks = engine.nextBatch(4);
  assert.equal(picks.length, 4);
  const freshPicks = picks.filter((p) => p.item.doc.freshBoost >= 0.5).length;
  assert.ok(freshPicks >= 2, '库里只有 2 首新歌时，它们都应被换进批次');

  // 引擎：情境 / 风味打分钩子真的进入分项
  engine.setContextScorer(() => 0.5);
  engine.setFlavorScorer(() => 0.75);
  const hooked = engine.nextBatch(2);
  assert.equal(hooked[0].context, 0.5);
  assert.equal(hooked[0].flavor, 0.75);

  // 引擎：年代多样性（一批 8 首里同年代最多 4 首）
  const engine2 = new engineMod.HeartEngine(new types.HeartOptions());
  engine2.weightsRef().eps = 0;
  const eraDocs = [];
  for (let i = 0; i < 8; i++) {
    const d = docOf('d' + i, i < 4 ? '1995' : '2005', '专辑' + i, '歌手' + i);
    d.freshBoost = 0.5;
    eraDocs.push(d);
  }
  engine2.setLibrary(eraDocs);
  engine2.setSeeds([eraDocs[0]]);
  engine2.setBatchPolicy(0, 0.5, 0);
  const eraPicks = engine2.nextBatch(8);
  assert.equal(eraPicks.length, 8);
  const sameEra = eraPicks.filter((p) => p.item.doc.year === '1995').length;
  assert.ok(sameEra <= 4, `1995 年最多 4 首，实际 ${sameEra}`);
  // ε 探索：eps=1 时每张卡都应被替换成探索卡（旧实现只在未调用的 nextTrack 里做）
  const engine3 = new engineMod.HeartEngine(new types.HeartOptions());
  engine3.setLibrary(eraDocs);
  engine3.setSeeds([eraDocs[0]]);
  engine3.weightsRef().eps = 1;
  engine3.setBatchPolicy(0, 0, 0);
  const explorePicks = engine3.nextBatch(3);
  assert.equal(explorePicks.length, 3);
  assert.equal(explorePicks.every((p) => p.explore === true), true, 'eps=1 时批次里应有探索卡');
  console.log('PASS 探索/保守：新歌比例下限、年代/专辑配额、情境/风味打分钩子');
}

// ================================================================ 3. 情境模型
{
  const ctx = load('core/heart/ContextModel');
  const model = new ctx.ContextModel();
  const night = new Date(2026, 0, 5, 23, 0, 0).getTime();
  const noon = new Date(2026, 0, 5, 10, 0, 0).getTime();
  const nextNight = new Date(2026, 0, 6, 23, 0, 0).getTime();
  const doc = { genre: '', lang: '粤语', year: '1995' };
  model.add(doc, night, 1);
  assert.ok(model.size() > 0);
  const same = model.score({ genre: '', lang: '粤语', year: '1995' }, night);
  const otherLang = model.score({ genre: '', lang: '英语', year: '2000' }, night);
  assert.ok(same > 0, '深夜听过粤语，深夜再看到粤语应有情境加成');
  assert.ok(same > otherLang, '不匹配的语种没有加成');
  const sameDayNoon = model.score({ genre: '', lang: '粤语', year: '1995' }, noon);
  assert.ok(same > sameDayNoon, '小时槽与星期槽叠加应高于只有星期槽');
  assert.ok(sameDayNoon > 0, '同星期的其他时段仍有一份星期槽加成');
  const nextDaySameHour = model.score({ genre: '', lang: '粤语', year: '1995' }, nextNight);
  assert.ok(nextDaySameHour > 0, '第二天同一小时命中小时槽');
  assert.ok(same > nextDaySameHour, '同一时刻叠加星期槽之后更高');
  // 落盘/恢复
  const snap = JSON.parse(JSON.stringify(model.snapshot()));
  const restored = new ctx.ContextModel();
  restored.restore(snap);
  assert.equal(restored.size(), model.size());
  assert.equal(restored.score({ genre: '', lang: '粤语', year: '1995' }, night), same);
  // 坏数据不抛
  restored.restore({ hour: [{ s: 99, k: 'x', v: 1 }, null], day: 'bad' });
  assert.equal(restored.size(), 0);
  console.log('PASS 情境模型：小时/星期槽偏好、打分、快照恢复与坏数据容错');
}

// ================================================================ 4. 画像更新机制
{
  const profileMod = load('core/heart/HeartProfile');
  const types = load('core/heart/HeartTypes');
  const p = new profileMod.HeartProfile(2);
  const t0 = new Date(2026, 0, 5, 20, 0, 0).getTime();
  const doc = new types.HeartDoc();
  doc.id = 'skip1';
  doc.name = '被跳过的歌';
  doc.singer = '歌手A';
  doc.album = '专辑A';
  doc.lang = '粤语';
  doc.year = '1995';

  p.applyTimeDecay(t0); // 记下衰减游标
  p.update(doc, types.FB_SKIP, null, 1, t0);
  assert.equal(p.isBlacklisted('skip1'), true, '第一次跳过默认达到黑名单阈值（阈值 1）');
  assert.ok(p.snapshot().skipAt.length === 1);
  // 2 小时后：跳过计数不做小时级衰减，仍应保持黑名单（周级重估）
  p.applyTimeDecay(t0 + 2 * 60 * 60 * 1000);
  assert.equal(p.isBlacklisted('skip1'), true, '单次跳过不该在几小时内被衰减解封');
  // 15 天后：跳过计数按 14 天半衰期衰减，已不足阈值 → 自动解封
  p.applyTimeDecay(t0 + 15 * DAY);
  assert.equal(p.isBlacklisted('skip1'), false, '跳过计数衰减后应自动解除黑名单');
  // 30 天后：陈旧跳过被月级重估清掉
  p.applyTimeDecay(t0 + 70 * DAY);
  assert.equal(p.snapshot().skips.length, 0, '超过 30 天的陈旧跳过应被清掉');

  // 长期亲和半衰期 90 天 + 情境随快照落盘
  const p2 = new profileMod.HeartProfile(2);
  p2.applyTimeDecay(t0);
  p2.update(doc, types.FB_LIKE, null, 1, t0);
  const before = p2.affinityBonus(doc);
  assert.ok(before > 0);
  p2.applyTimeDecay(t0 + 90 * DAY);
  const after = p2.affinityBonus(doc);
  assert.ok(after > 0 && after < before, `90 天后亲和应衰减（${before} → ${after}）`);
  const snap = p2.snapshot();
  assert.ok(snap.context !== undefined && (snap.context.hour?.length ?? 0) + (snap.context.day?.length ?? 0) > 0,
    '情境偏好要进入画像快照');
  const p3 = new profileMod.HeartProfile(2);
  assert.equal(p3.restore(snap), true);
  assert.equal(p3.contextSize(), p2.contextSize());
  console.log('PASS 画像更新：双速衰减（亲和 90 天 / 跳过 14 天）、陈旧跳过月级清理、情境落盘');
}

// ================================================================ 5. 自述条件化
{
  const desc = load('core/heart/DescConditions');
  const conditions = desc.parseDescConditions('喜欢古风偏柔情，粤语快歌兴趣低，晚上跑步时喜欢听说唱，不喜欢电音');
  assert.ok(conditions.length >= 4, `应解析出至少 4 条条件，实际 ${conditions.length}`);
  const positive = desc.conditionAdjust(['风格:古风', '情绪:柔情'], conditions);
  assert.ok(positive > 0.2, '古风 + 柔情命中正向条件');
  assert.equal(desc.conditionAdjust(['风格:古风', '情绪:伤感'], conditions) <= 0, true,
    '古风但情绪不柔情，不应拿到「古风偏柔情」的正分');
  const negative = desc.conditionAdjust(['语种:粤语', '速度:快'], conditions);
  assert.ok(negative < -0.2, '粤语 + 快歌应命中负向条件');
  assert.ok(desc.conditionAdjust(['语种:粤语', '速度:慢'], conditions) > negative,
    '只命中粤语、不命中快歌，扣分应更轻或不扣');
  assert.ok(desc.conditionAdjust(['风格:电子'], conditions) < 0, '电音命中「不喜欢」');
  assert.equal(desc.conditionAdjust(['风格:流行'], conditions), 0);
  const lines = desc.describeConditions(conditions);
  assert.equal(lines.length, conditions.length);
  assert.ok(lines.some((line) => line.includes('风格:古风') && line.includes('情绪:柔情')));
  // 未被条件解析器识别的分句才进入旧的低权重补维；已结构化的负向句不再当正向词
  const fallback = desc.descFallbackMetaWords('喜欢古风偏柔情，粤语快歌兴趣低，今晚想听点不一样的');
  assert.equal(fallback.includes('今晚想听点不一样的'), true);
  assert.equal(fallback.includes('粤语快歌兴趣低'), false);
  console.log('PASS 自述条件化：古风偏柔情 / 粤语快歌兴趣低 / 时段条件 / 不喜欢电音');
}

// ================================================================ 6. 负向偏好自动来源
{
  const negMod = load('core/tag/NegativeTags');
  const negatives = negMod.NegativeTags.getInstance();
  negatives.init({ filesDir: '/sandbox' });
  const t0 = Date.now();
  negatives.reevaluate(t0);
  negatives.addAutoTags(['语种:粤语'], 1);
  negatives.addAutoTags(['语种:粤语'], 1);
  assert.equal(negatives.list().includes('语种:粤语'), false, '自动来源未达阈值不生效');
  negatives.addAutoTags(['语种:粤语'], 1);
  assert.equal(negatives.list().includes('语种:粤语'), true, '自动来源累计 3 次后生效');
  negatives.addTags(['风格:古风']);
  assert.equal(negatives.explicitList().includes('风格:古风'), true);
  assert.equal(negatives.list().includes('风格:古风'), true);
  // 周级衰减：8 天后自动来源 3 → 1.5 低于阈值，不再生效；显式来源仍保留（0.5）
  negatives.reevaluate(t0 + 8 * DAY);
  assert.equal(negatives.autoList().includes('语种:粤语'), false, '自动来源按周半衰期衰减后退出');
  assert.equal(negatives.list().includes('风格:古风'), true, '显式不感兴趣衰减后仍保留');
  // 另验证：流水快照 + 落盘（ListenLog）
  const logMod = load('core/history/ListenLog');
  const log = logMod.ListenLog.getInstance();
  log.init({ filesDir: '/sandbox' });
  const song = {
    id: 'song1', name: '歌', singer: '人', coverUrl: '', art: false, source: 'tx',
    quality: '', interval: '04:00', musicInfoJson: '', albumName: '专辑', durationMs: 240000,
  };
  const record = log.begin(song);
  record.playedMs = 120000;
  record.durationMs = 240000;
  log.close(record);
  log.noteBehavior(record, 3, true, false, 0.5);
  const saved = JSON.parse(files.get('/sandbox/listen_log.json'));
  assert.equal(saved.records[0].liked, true);
  assert.equal(saved.records[0].skipped, false);
  assert.equal(saved.records[0].feedbackKind, 3);
  assert.equal(saved.records[0].behaviorFactor, 0.5);
  log.noteLiked('歌\u0001人', false, Date.now() + 1000);
  const saved2 = JSON.parse(files.get('/sandbox/listen_log.json'));
  assert.equal(saved2.records[0].liked, false, '取消收藏要更新最近的收听快照');
  console.log('PASS 负向偏好自动来源：跳过推导阈值、周/月衰减、ListenLog 行为快照落盘');
}

// ================================================================ 7. 独立风味软种子层
{
  const flavor = load('core/heart/FlavorSeeds');
  const dims = load('core/heart/KeywordDims');
  const c = load('core/heart/DescConditions');
  const anchors = flavor.extractFlavorAnchors(['港乐情歌'], '古风偏柔情', c.parseDescConditions('古风偏柔情'),
    ['风格:古风']);
  assert.ok(anchors.length >= 3);
  const hard = anchors.find((a) => a.dims.length >= 2 && a.strength === 1);
  assert.ok(hard, '关键词「港乐情歌」应形成多维度 hard 锚点');
  const soft = anchors.find((a) => a.strength < 1 && a.strength >= 0.6);
  assert.ok(soft, '自述应形成 soft 层锚点');
  const weak = anchors.find((a) => Math.abs(a.strength - flavor.FLAVOR_TIER_FLAVOR) < 0.001);
  assert.ok(weak, '近期标签应形成 flavor 层锚点');
  const hit = flavor.flavorMatchScore('港乐', '粤语', '1988',
    ['情绪:柔情'], anchors);
  const miss = flavor.flavorMatchScore('电子', '英语', '2020',
    ['风格:电子'], anchors);
  assert.ok(hit > 0.3, `港乐 + 粤语 + 柔情应命中风味锚点：${hit}`);
  assert.ok(miss < hit, '不相关的候选分数应更低');
  // KeywordDims 的字段映射
  assert.deepEqual(dims.docDimTags('流行', '国语', '1995'), ['风格:流行', '语种:华语', '年代:90年代']);
  assert.equal(dims.eraOfYear('1988'), '80年代');
  assert.equal(dims.tagOfField('语种', '广东话'), '语种:粤语');
  assert.ok(flavor.describeFlavorAnchors(anchors, 2).length === 2);
  const negativeAnchors = flavor.extractFlavorAnchors([], '粤语快歌兴趣低，不喜欢电音',
    c.parseDescConditions('粤语快歌兴趣低，不喜欢电音'), []);
  assert.equal(negativeAnchors.length, 0, '负向自述不应被反向当成正向风味锚点');
  console.log('PASS 独立风味软种子层：hard/soft/flavor 分层、多维度组合命中、内容字段映射');
}

console.log('ALL PASS 画像 7 项补全：近期/探索/情境/衰减/自述条件/自动负向/风味层');
