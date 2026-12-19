/**
 * 心动模式 · 设置门面（HeartSettings）
 *
 * 为什么要加这一层：心动模式的 28 项设置以前由界面、引擎、推荐池、WebDAV 各自直接读写
 * `RecommendSettings`。同一个字段（比如池子上限）在四个地方被赋默认值，改一个忘一个就
 * 出现「设置里显示 3000、实际建池 500」。更麻烦的是画像数据（关键词 / 自述）也混在
 * 设置里，和口味向量分属两份文件，恢复顺序一变就错位。
 *
 * 现在按职责分三段：
 *
 *   设置（本文件）      开关 / 阈值 / 冷却 / 云端配置 —— 只放「策略」
 *   画像（ProfileService）口味向量 / 亲和 / 黑名单 / 关键词 / 自述 / 统计
 *   候选池（HeartCache） 上一次召回的歌单，可随时丢
 *
 * 界面只调这里；引擎与池子也只读这里。底层存储仍是 RecommendSettings
 * （它同时管推荐来源等非心动设置），但**心动相关的读写不再穿过界面直接落到它身上**。
 */

import { RecommendSettings } from '../settings/RecommendSettings';

/** 关键词来源：关闭 / 本地词表 / 端侧模型 / 云端 */
export type KeywordMode = 'off' | 'local' | 'device' | 'cloud';

export class HeartSettings {
  private static instance: HeartSettings | null = null;

  static getInstance(): HeartSettings {
    if (HeartSettings.instance === null) {
      HeartSettings.instance = new HeartSettings();
    }
    return HeartSettings.instance;
  }

  private rs(): RecommendSettings {
    return RecommendSettings.getInstance();
  }

  // ---------------------------------------------------------------- 总开关与推荐来源

  /** 心动模式总开关（关着走原版行为） */
  enabled(): boolean {
    return this.rs().getHeartEnabled();
  }

  setEnabled(on: boolean): void {
    this.rs().setHeartEnabled(on);
  }

  /** 推荐平台（tx / wy / kw / kg）：心动召回跟随这个设置，种子模式也不再单独硬编码 */
  source(): string {
    return this.rs().getSource();
  }

  setSource(id: string): void {
    this.rs().setSource(id);
  }

  // ---------------------------------------------------------------- 引擎参数

  /** 候选池上限 */
  poolLimit(): number {
    return this.rs().getPoolLimit();
  }

  /** 池子上限的合法区间（界面的加减按钮直接用它，避免两处各写一份夹取） */
  static clampPool(value: number): number {
    return RecommendSettings.clampPool(value);
  }

  setPoolLimit(limit: number): void {
    this.rs().setPoolLimit(limit);
  }

  /** 原唱优先（同名版本里挑原唱，并在打分时扣 cover 分） */
  preferOriginal(): boolean {
    return this.rs().getPreferOriginal();
  }

  setPreferOriginal(on: boolean): void {
    this.rs().setPreferOriginal(on);
  }

  /** 推荐页「刷歌」栏目 */
  shuangeEnabled(): boolean {
    return this.rs().isShuangeEnabled();
  }

  setShuangeEnabled(on: boolean): void {
    this.rs().setShuangeEnabled(on);
  }

  /** 启动时预拉候选池（默认关；界面上已隐藏，字段保留兼容） */
  startupPoolEnabled(): boolean {
    return this.rs().isStartupPoolEnabled();
  }

  setStartupPoolEnabled(on: boolean): void {
    this.rs().setStartupPoolEnabled(on);
  }

  // ---------------------------------------------------------------- 护栏（排除与冷却）

  /** 「挑了没听」的临时排除时长（小时） */
  tempExcludeHours(): number {
    return this.rs().getTempExcludeHours();
  }

  tempExcludeMs(): number {
    return this.rs().getTempExcludeMs();
  }

  setTempExcludeHours(hours: number): void {
    this.rs().setTempExcludeHours(hours);
  }

  /** 「听过」的冷却时长（小时） */
  playedCooldownHours(): number {
    return this.rs().getPlayedCooldownHours();
  }

  playedCooldownMs(): number {
    return this.rs().getPlayedCooldownMs();
  }

  setPlayedCooldownHours(hours: number): void {
    this.rs().setPlayedCooldownHours(hours);
  }

  /** 收藏歌每批打散 / 从探索页过滤的概率（0~100） */
  likedSpread(): boolean {
    return this.rs().isLikedSpread();
  }

  setLikedSpread(on: boolean): void {
    this.rs().setLikedSpread(on);
  }

  likedDropPercent(): number {
    return this.rs().getLikedDropPercent();
  }

  setLikedDropPercent(pct: number): void {
    this.rs().setLikedDropPercent(pct);
  }

  /** 收藏的在线歌单是否参与召回 */
  collectedChannel(): boolean {
    return this.rs().isCollectedChannel();
  }

  setCollectedChannel(on: boolean): void {
    this.rs().setCollectedChannel(on);
  }

  /** 「出过但没看到」的短冷却（分钟） */
  shownCooldownEnabled(): boolean {
    return this.rs().isShownCooldownEnabled();
  }

  shownCooldownMinutes(): number {
    return this.rs().getShownCooldownMinutes();
  }

  shownCooldownMs(): number {
    return this.rs().getShownCooldownMs();
  }

  setShownCooldown(enabled: boolean, minutes: number): void {
    this.rs().setShownCooldownEnabled(enabled);
    this.rs().setShownCooldownMinutes(minutes);
  }

  // ---------------------------------------------------------------- 关键词策略（词本身在画像里）

  keywordMode(): string {
    return this.rs().getAiKeywordMode();
  }

  setKeywordMode(mode: string): void {
    this.rs().setAiKeywordMode(mode);
  }

  keywordGenMode(): string {
    return this.rs().getKeywordGenMode();
  }

  setKeywordGenMode(mode: string): void {
    this.rs().setKeywordGenMode(mode);
  }

  aiKeywordsEnabled(): boolean {
    return this.rs().isAiKeywordsEnabled();
  }

  setAiKeywordsEnabled(on: boolean): void {
    this.rs().setAiKeywordsEnabled(on);
  }

  /** A 有效期 */
  kwExpireEnabled(): boolean {
    return this.rs().isKwExpireEnabled();
  }

  kwExpireDays(): number {
    return this.rs().getKwExpireDays();
  }

  setKwExpire(enabled: boolean, days: number): void {
    this.rs().setKwExpire(enabled, days);
  }

  /** B 渐进淡出 */
  kwDecayEnabled(): boolean {
    return this.rs().isKwDecayEnabled();
  }

  kwDecayBuilds(): number {
    return this.rs().getKwDecayBuilds();
  }

  setKwDecay(enabled: boolean, builds: number): void {
    this.rs().setKwDecay(enabled, builds);
  }

  /** C 听够自动重算 */
  kwAutoRefreshEnabled(): boolean {
    return this.rs().isKwAutoRefreshEnabled();
  }

  kwAutoRefreshPlays(): number {
    return this.rs().getKwAutoRefreshPlays();
  }

  setKwAutoRefresh(enabled: boolean, plays: number): void {
    this.rs().setKwAutoRefresh(enabled, plays);
  }

  /** C 的按天触发间隔（0 = 按播放量） */
  kwPeriodicDays(): number {
    return this.rs().getKwPeriodicDays();
  }

  setKwPeriodicDays(days: number): void {
    this.rs().setKwPeriodicDays(days);
  }

  // ---------------------------------------------------------------- 云端模型

  cloudBase(): string {
    return this.rs().getAiCloudBase();
  }

  cloudKey(): string {
    return this.rs().getAiCloudKey();
  }

  cloudModel(): string {
    return this.rs().getAiCloudModel();
  }

  setCloud(base: string, key: string, model: string): void {
    this.rs().setAiCloud(base, key, model);
  }

  /** 是否把 API Key 一起同步到网盘（默认关：网盘文件是明文） */
  syncCloudKey(): boolean {
    return this.rs().isSyncCloudKey();
  }

  setSyncCloudKey(on: boolean): void {
    this.rs().setSyncCloudKey(on);
  }

  // ---------------------------------------------------------------- 种子模式与护栏

  /** 种子模式（以歌找歌）总开关 */
  seedEnabled(): boolean {
    return this.rs().isSeedEnabled();
  }

  setSeedEnabled(on: boolean): void {
    this.rs().setSeedEnabled(on);
  }

  /** 种子召回的「同歌手 / 关键词单曲」两路 */
  seedUseChannels(): boolean {
    return this.rs().isSeedUseChannels();
  }

  setSeedUseChannels(on: boolean): void {
    this.rs().setSeedUseChannels(on);
  }

  /** 种子召回的「关键词歌单」一路 */
  seedUsePlaylists(): boolean {
    return this.rs().isSeedUsePlaylists();
  }

  setSeedUsePlaylists(on: boolean): void {
    this.rs().setSeedUsePlaylists(on);
  }

  /** 种子候选占比上限（防固化护栏之一） */
  seedShareEnabled(): boolean {
    return this.rs().isSeedShareEnabled();
  }

  seedSharePercent(): number {
    return this.rs().getSeedSharePercent();
  }

  setSeedShare(enabled: boolean, percent: number): void {
    this.rs().setSeedShare(enabled, percent);
  }

  /** 种子会话反馈 ×0.5 */
  seedFeedbackDiscount(): boolean {
    return this.rs().isSeedFeedbackDiscount();
  }

  setSeedFeedbackDiscount(on: boolean): void {
    this.rs().setSeedFeedbackDiscount(on);
  }

  /** 相似歌曲补充召回（QQ 非官方接口，默认关） */
  similarRecallEnabled(): boolean {
    return this.rs().isSimilarRecallEnabled();
  }

  setSimilarRecall(on: boolean): void {
    this.rs().setSimilarRecall(on);
  }

  similarSeedCount(): number {
    return this.rs().getSimilarSeedCount();
  }

  setSimilarSeedCount(count: number): void {
    this.rs().setSimilarSeedCount(count);
  }

  // ---------------------------------------------------------------- 探索 / 保守

  /** ε 探索比例（%） */
  explorePercent(): number {
    return this.rs().getExplorePercent();
  }

  setExplorePercent(pct: number): void {
    this.rs().setExplorePercent(pct);
  }

  /** 每批新歌比例下限（%） */
  newSongPercent(): number {
    return this.rs().getNewSongPercent();
  }

  setNewSongPercent(pct: number): void {
    this.rs().setNewSongPercent(pct);
  }

  /** 年代 / 专辑多样性护栏 */
  eraDiversity(): boolean {
    return this.rs().isEraDiversity();
  }

  setEraDiversity(on: boolean): void {
    this.rs().setEraDiversity(on);
  }

  albumDiversity(): boolean {
    return this.rs().isAlbumDiversity();
  }

  setAlbumDiversity(on: boolean): void {
    this.rs().setAlbumDiversity(on);
  }

  /** 同艺人每批上限（防固化护栏之一） */
  artistCapEnabled(): boolean {
    return this.rs().isArtistCapEnabled();
  }

  artistCapPerBatch(): number {
    return this.rs().getArtistCapPerBatch();
  }

  setArtistCap(enabled: boolean, perBatch: number): void {
    this.rs().setArtistCap(enabled, perBatch);
  }

  // ---------------------------------------------------------------- 智能打标

  tagMode(): boolean {
    return this.rs().isTagMode();
  }

  setTagMode(on: boolean): void {
    this.rs().setTagMode(on);
  }

  tagCount(): number {
    return this.rs().getTagCount();
  }

  setTagCount(count: number): void {
    this.rs().setTagCount(count);
  }

  lyricProbe(): boolean { return this.rs().isLyricProbe(); }
  setLyricProbe(on: boolean): void { this.rs().setLyricProbe(on); }
  lyricLang(): boolean { return this.rs().isLyricLang(); }
  setLyricLang(on: boolean): void { this.rs().setLyricLang(on); }
  platformLang(): boolean { return this.rs().isPlatformLang(); }
  setPlatformLang(on: boolean): void { this.rs().setPlatformLang(on); }
  aiThinking(): boolean { return this.rs().isAiThinking(); }
  setAiThinking(on: boolean): void { this.rs().setAiThinking(on); }
  tagCloudNorm(): boolean { return this.rs().isTagCloudNorm(); }
  setTagCloudNorm(on: boolean): void { this.rs().setTagCloudNorm(on); }
  tagDims(): string[] { return this.rs().getTagDims(); }
  setTagDims(dims: string[]): void { this.rs().setTagDims(dims); }
  tagIntervalSec(): number { return this.rs().getTagIntervalSec(); }
  setTagIntervalSec(sec: number): void { this.rs().setTagIntervalSec(sec); }
  tagLastRunAt(): number { return this.rs().getTagLastRunAt(); }
  setTagLastRunAt(at: number): void { this.rs().setTagLastRunAt(at); }
  kwRecentWindow(): number { return this.rs().getKwRecentWindow(); }
  setKwRecentWindow(n: number): void { this.rs().setKwRecentWindow(n); }
  kwDualWindow(): boolean { return this.rs().isKwDualWindow(); }
  setKwDualWindow(on: boolean): void { this.rs().setKwDualWindow(on); }
  kwRefreshOnReload(): boolean { return this.rs().isKwRefreshOnReload(); }
  setKwRefreshOnReload(on: boolean): void { this.rs().setKwRefreshOnReload(on); }
  tasteCheckupEnabled(): boolean { return this.rs().isTasteCheckupEnabled(); }
  setTasteCheckupEnabled(on: boolean): void { this.rs().setTasteCheckupEnabled(on); }

  // ---------------------------------------------------------------- 其他

  /** 探索页首次说明是否看过 */
  exploreIntroSeen(): boolean {
    return this.rs().isExploreIntroSeen();
  }

  markExploreIntroSeen(): void {
    this.rs().markExploreIntroSeen();
  }

  /** 上次导入的歌单（预填输入框用；只是界面记忆，不是画像数据） */
  lastImportTid(): number {
    return this.rs().getLastImportTid();
  }

  lastImportCount(): number {
    return this.rs().getLastImportCount();
  }

  setLastImport(tid: number, count: number): void {
    this.rs().setLastImport(tid, count);
  }
}
