import { common } from '@kit.AbilityKit';
import { PlaySettings } from '../settings/PlaySettings';
import { AppearanceSettings } from '../settings/AppearanceSettings';
import { AudioEffectSettings, SpaceFxState } from '../settings/AudioEffectSettings';
import { SongMetaSettings } from '../settings/SongMetaSettings';
import { ListenSettings } from '../settings/ListenSettings';
import { RecommendSettings } from '../settings/RecommendSettings';
import { ProfileService } from '../heart/ProfileService';
import { RecognizeSettings } from '../settings/RecognizeSettings';
import { PlatformPushSettings } from '../settings/PlatformPushSettings';
import { AudioCache } from '../music/AudioCache';

/** Additional portable preferences; absent fields always preserve this device. */
export interface ExtraSettingsSnapshot {
  showMeta?: boolean;
  showPlayerMeta?: boolean;
  resumeProgress?: boolean;
  switchPlatformSameSong?: boolean;
  swipeSwitchSong?: boolean;
  hideEcho?: boolean;
  cacheAutoDownload?: boolean;
  cacheLimitMb?: number;
  startupPoolEnabled?: boolean;
  aiKeywordsEnabled?: boolean;
  keywordGenMode?: string;
  tagMode?: boolean;
  tagCount?: number;
  profileDesc?: string;
  kwPeriodicDays?: number;
  kwRecentWindow?: number;
  kwDualWindow?: boolean;
  kwRefreshOnReload?: boolean;
  likedSpread?: boolean;
  likedDropPercent?: number;
  collectedChannel?: boolean;
  shownCooldownEnabled?: boolean;
  shownCooldownMinutes?: number;
  lyricProbe?: boolean;
  lyricLang?: boolean;
  platformLang?: boolean;
  aiThinking?: boolean;
  tagCloudNorm?: boolean;
  tagDims?: string;
  tagIntervalSec?: number;
  tasteCheckupEnabled?: boolean;
  explorePercent?: number;
  newSongPercent?: number;
  eraDiversity?: boolean;
  albumDiversity?: boolean;
  syncCloudKey?: boolean;
  colorMode?: number;
  recognizeSource?: string;
  platformPushEnabled?: boolean;
  platformPushWy?: boolean;
  platformPushTx?: boolean;
  spaceFx?: SpaceFxState;
}

function inRange(value: number | undefined, min: number, max: number): boolean {
  return typeof value === 'number' && Number.isFinite(value) && value >= min && value <= max;
}
function integerRange(value: number | undefined, min: number, max: number): boolean {
  return inRange(value, min, max) && typeof value === 'number' && Number.isInteger(value);
}

/** Invalid known fields are omitted; unknown fields can never invoke a setter. */
export function validateSnapshot(payload: Object): ExtraSettingsSnapshot | null {
  if (payload === null || typeof payload !== 'object' || Array.isArray(payload)) { return null; }
  const raw: ExtraSettingsSnapshot = payload as ExtraSettingsSnapshot;
  const out: ExtraSettingsSnapshot = {};
  if (typeof raw.showMeta === 'boolean') { out.showMeta = raw.showMeta; }
  if (typeof raw.showPlayerMeta === 'boolean') { out.showPlayerMeta = raw.showPlayerMeta; }
  if (typeof raw.resumeProgress === 'boolean') { out.resumeProgress = raw.resumeProgress; }
  if (typeof raw.switchPlatformSameSong === 'boolean') { out.switchPlatformSameSong = raw.switchPlatformSameSong; }
  if (typeof raw.swipeSwitchSong === 'boolean') { out.swipeSwitchSong = raw.swipeSwitchSong; }
  if (typeof raw.hideEcho === 'boolean') { out.hideEcho = raw.hideEcho; }
  if (typeof raw.cacheAutoDownload === 'boolean') { out.cacheAutoDownload = raw.cacheAutoDownload; }
  if (integerRange(raw.cacheLimitMb, 0, 1048576)) { out.cacheLimitMb = raw.cacheLimitMb; }
  if (typeof raw.startupPoolEnabled === 'boolean') { out.startupPoolEnabled = raw.startupPoolEnabled; }
  if (typeof raw.aiKeywordsEnabled === 'boolean') { out.aiKeywordsEnabled = raw.aiKeywordsEnabled; }
  if (raw.keywordGenMode === 'auto' || raw.keywordGenMode === 'rule' || raw.keywordGenMode === 'llm') {
    out.keywordGenMode = raw.keywordGenMode;
  }
  if (typeof raw.tagMode === 'boolean') { out.tagMode = raw.tagMode; }
  if (integerRange(raw.tagCount, 2, 6)) { out.tagCount = raw.tagCount; }
  if (typeof raw.profileDesc === 'string' && raw.profileDesc.length <= 200) { out.profileDesc = raw.profileDesc; }
  if (integerRange(raw.kwPeriodicDays, 0, 3650)) { out.kwPeriodicDays = raw.kwPeriodicDays; }
  if (integerRange(raw.kwRecentWindow, 1, 1000)) { out.kwRecentWindow = raw.kwRecentWindow; }
  if (typeof raw.kwDualWindow === 'boolean') { out.kwDualWindow = raw.kwDualWindow; }
  if (typeof raw.kwRefreshOnReload === 'boolean') { out.kwRefreshOnReload = raw.kwRefreshOnReload; }
  if (typeof raw.likedSpread === 'boolean') { out.likedSpread = raw.likedSpread; }
  if (integerRange(raw.likedDropPercent, 0, 100)) { out.likedDropPercent = raw.likedDropPercent; }
  if (typeof raw.collectedChannel === 'boolean') { out.collectedChannel = raw.collectedChannel; }
  if (typeof raw.shownCooldownEnabled === 'boolean') { out.shownCooldownEnabled = raw.shownCooldownEnabled; }
  if (integerRange(raw.shownCooldownMinutes, 1, 1440)) { out.shownCooldownMinutes = raw.shownCooldownMinutes; }
  if (typeof raw.lyricProbe === 'boolean') { out.lyricProbe = raw.lyricProbe; }
  if (typeof raw.lyricLang === 'boolean') { out.lyricLang = raw.lyricLang; }
  if (typeof raw.platformLang === 'boolean') { out.platformLang = raw.platformLang; }
  if (typeof raw.aiThinking === 'boolean') { out.aiThinking = raw.aiThinking; }
  if (typeof raw.tagCloudNorm === 'boolean') { out.tagCloudNorm = raw.tagCloudNorm; }
  if (typeof raw.tagDims === 'string' && raw.tagDims.length <= 2048) { out.tagDims = raw.tagDims; }
  if (integerRange(raw.tagIntervalSec, 0, 86400)) { out.tagIntervalSec = raw.tagIntervalSec; }
  if (typeof raw.tasteCheckupEnabled === 'boolean') { out.tasteCheckupEnabled = raw.tasteCheckupEnabled; }
  if (integerRange(raw.explorePercent, 0, 40)) { out.explorePercent = raw.explorePercent; }
  if (integerRange(raw.newSongPercent, 0, 50)) { out.newSongPercent = raw.newSongPercent; }
  if (typeof raw.eraDiversity === 'boolean') { out.eraDiversity = raw.eraDiversity; }
  if (typeof raw.albumDiversity === 'boolean') { out.albumDiversity = raw.albumDiversity; }
  if (typeof raw.syncCloudKey === 'boolean') { out.syncCloudKey = raw.syncCloudKey; }
  if (integerRange(raw.colorMode, 0, 2)) { out.colorMode = raw.colorMode; }
  if (raw.recognizeSource === 'mic' || raw.recognizeSource === 'playback') { out.recognizeSource = raw.recognizeSource; }
  if (typeof raw.platformPushEnabled === 'boolean') { out.platformPushEnabled = raw.platformPushEnabled; }
  if (typeof raw.platformPushWy === 'boolean') { out.platformPushWy = raw.platformPushWy; }
  if (typeof raw.platformPushTx === 'boolean') { out.platformPushTx = raw.platformPushTx; }
  const fx: SpaceFxState | undefined = raw.spaceFx;
  if (fx !== undefined && fx !== null && typeof fx === 'object' && !Array.isArray(fx)
    && integerRange(fx.soundField, 0, 4) && integerRange(fx.environment, 0, 4)
    && integerRange(fx.spaceMode, 0, 3) && integerRange(fx.autoHeadroom, 0, 1)
    && inRange(fx.posX, -5, 5) && inRange(fx.posY, -5, 5) && inRange(fx.posZ, -5, 5)
    && integerRange(fx.surroundTime, 2, 40) && integerRange(fx.surroundDir, 0, 1)
    && inRange(fx.extRadius, 1, 5) && integerRange(fx.extAngle, 1, 359)
    && Number(fx.soundField > 0) + Number(fx.environment > 0) + Number(fx.spaceMode > 0) <= 1) {
    out.spaceFx = { soundField: fx.soundField, environment: fx.environment, spaceMode: fx.spaceMode,
      autoHeadroom: fx.autoHeadroom, posX: fx.posX, posY: fx.posY, posZ: fx.posZ,
      surroundTime: fx.surroundTime, surroundDir: fx.surroundDir, extRadius: fx.extRadius, extAngle: fx.extAngle };
  }
  return out;
}

export function exportSnapshot(): ExtraSettingsSnapshot {
  return {
    showMeta: SongMetaSettings.getInstance().isShowMeta(),
    showPlayerMeta: SongMetaSettings.getInstance().isShowPlayerMeta(),
    resumeProgress: PlaySettings.getInstance().isResumeProgress(),
    switchPlatformSameSong: PlaySettings.getInstance().isSwitchPlatformSameSong(),
    swipeSwitchSong: PlaySettings.getInstance().isSwipeSwitchSong(),
    hideEcho: ListenSettings.getInstance().isHideEcho(),
    cacheAutoDownload: AudioCache.getInstance().isAutoDownload(),
    cacheLimitMb: AudioCache.getInstance().getLimitMb(),
    startupPoolEnabled: RecommendSettings.getInstance().isStartupPoolEnabled(),
    aiKeywordsEnabled: RecommendSettings.getInstance().isAiKeywordsEnabled(),
    keywordGenMode: RecommendSettings.getInstance().getKeywordGenMode(),
    tagMode: RecommendSettings.getInstance().isTagMode(),
    tagCount: RecommendSettings.getInstance().getTagCount(),
    kwPeriodicDays: RecommendSettings.getInstance().getKwPeriodicDays(),
    kwRecentWindow: RecommendSettings.getInstance().getKwRecentWindow(),
    kwDualWindow: RecommendSettings.getInstance().isKwDualWindow(),
    kwRefreshOnReload: RecommendSettings.getInstance().isKwRefreshOnReload(),
    likedSpread: RecommendSettings.getInstance().isLikedSpread(),
    likedDropPercent: RecommendSettings.getInstance().getLikedDropPercent(),
    collectedChannel: RecommendSettings.getInstance().isCollectedChannel(),
    shownCooldownEnabled: RecommendSettings.getInstance().isShownCooldownEnabled(),
    shownCooldownMinutes: RecommendSettings.getInstance().getShownCooldownMinutes(),
    lyricProbe: RecommendSettings.getInstance().isLyricProbe(),
    lyricLang: RecommendSettings.getInstance().isLyricLang(),
    platformLang: RecommendSettings.getInstance().isPlatformLang(),
    aiThinking: RecommendSettings.getInstance().isAiThinking(),
    tagCloudNorm: RecommendSettings.getInstance().isTagCloudNorm(),
    tagDims: RecommendSettings.getInstance().getTagDims().join(','),
    tagIntervalSec: RecommendSettings.getInstance().getTagIntervalSec(),
    tasteCheckupEnabled: RecommendSettings.getInstance().isTasteCheckupEnabled(),
    explorePercent: RecommendSettings.getInstance().getExplorePercent(),
    newSongPercent: RecommendSettings.getInstance().getNewSongPercent(),
    eraDiversity: RecommendSettings.getInstance().isEraDiversity(),
    albumDiversity: RecommendSettings.getInstance().isAlbumDiversity(),
    syncCloudKey: RecommendSettings.getInstance().isSyncCloudKey(),
    colorMode: AppearanceSettings.getInstance().getColorMode(),
    recognizeSource: RecognizeSettings.getInstance().getSource(),
    platformPushEnabled: PlatformPushSettings.getInstance().isEnabled(),
    platformPushWy: PlatformPushSettings.getInstance().isSelected('wy'),
    platformPushTx: PlatformPushSettings.getInstance().isSelected('tx'),
    spaceFx: AudioEffectSettings.getInstance().getFx(),
  };
}

/** Applies preferences only: no platform push, recording, or playback is started. */
export function applySnapshot(context: common.Context, payload: Object): number {
  const data: ExtraSettingsSnapshot | null = validateSnapshot(payload);
  if (data === null) { return 0; }
  let applied: number = 0;
  if (data.showMeta !== undefined) { SongMetaSettings.getInstance().setShowMeta(data.showMeta); applied++; }
  if (data.showPlayerMeta !== undefined) { SongMetaSettings.getInstance().setShowPlayerMeta(data.showPlayerMeta); applied++; }
  if (data.resumeProgress !== undefined) { PlaySettings.getInstance().setResumeProgress(data.resumeProgress); applied++; }
  if (data.switchPlatformSameSong !== undefined) { PlaySettings.getInstance().setSwitchPlatformSameSong(data.switchPlatformSameSong); applied++; }
  if (data.swipeSwitchSong !== undefined) { PlaySettings.getInstance().setSwipeSwitchSong(data.swipeSwitchSong); applied++; }
  if (data.hideEcho !== undefined) { ListenSettings.getInstance().setHideEcho(data.hideEcho); applied++; }
  if (data.cacheAutoDownload !== undefined) { AudioCache.getInstance().setAutoDownload(data.cacheAutoDownload); applied++; }
  if (data.cacheLimitMb !== undefined) { AudioCache.getInstance().setLimitMb(data.cacheLimitMb); applied++; }
  if (data.startupPoolEnabled !== undefined) { RecommendSettings.getInstance().setStartupPoolEnabled(data.startupPoolEnabled); applied++; }
  if (data.aiKeywordsEnabled !== undefined) { RecommendSettings.getInstance().setAiKeywordsEnabled(data.aiKeywordsEnabled); applied++; }
  if (data.keywordGenMode !== undefined) {
    RecommendSettings.getInstance().setKeywordGenMode(data.keywordGenMode);
    applied++;
  }
  if (data.tagMode !== undefined) { RecommendSettings.getInstance().setTagMode(data.tagMode); applied++; }
  if (data.tagCount !== undefined) { RecommendSettings.getInstance().setTagCount(data.tagCount); applied++; }
  // 画像自述从 v4 起跟着画像走（heartProfile），这里只兼容读老备份
  if (data.profileDesc !== undefined) { ProfileService.getInstance().setDescription(data.profileDesc); applied++; }
  if (data.kwPeriodicDays !== undefined) { RecommendSettings.getInstance().setKwPeriodicDays(data.kwPeriodicDays); applied++; }
  if (data.kwRecentWindow !== undefined) { RecommendSettings.getInstance().setKwRecentWindow(data.kwRecentWindow); applied++; }
  if (data.kwDualWindow !== undefined) { RecommendSettings.getInstance().setKwDualWindow(data.kwDualWindow); applied++; }
  if (data.kwRefreshOnReload !== undefined) { RecommendSettings.getInstance().setKwRefreshOnReload(data.kwRefreshOnReload); applied++; }
  if (data.likedSpread !== undefined) { RecommendSettings.getInstance().setLikedSpread(data.likedSpread); applied++; }
  if (data.likedDropPercent !== undefined) { RecommendSettings.getInstance().setLikedDropPercent(data.likedDropPercent); applied++; }
  if (data.collectedChannel !== undefined) { RecommendSettings.getInstance().setCollectedChannel(data.collectedChannel); applied++; }
  if (data.shownCooldownEnabled !== undefined) { RecommendSettings.getInstance().setShownCooldownEnabled(data.shownCooldownEnabled); applied++; }
  if (data.shownCooldownMinutes !== undefined) { RecommendSettings.getInstance().setShownCooldownMinutes(data.shownCooldownMinutes); applied++; }
  if (data.lyricProbe !== undefined) { RecommendSettings.getInstance().setLyricProbe(data.lyricProbe); applied++; }
  if (data.lyricLang !== undefined) { RecommendSettings.getInstance().setLyricLang(data.lyricLang); applied++; }
  if (data.platformLang !== undefined) { RecommendSettings.getInstance().setPlatformLang(data.platformLang); applied++; }
  if (data.aiThinking !== undefined) { RecommendSettings.getInstance().setAiThinking(data.aiThinking); applied++; }
  if (data.tagCloudNorm !== undefined) { RecommendSettings.getInstance().setTagCloudNorm(data.tagCloudNorm); applied++; }
  if (data.tagDims !== undefined) {
    RecommendSettings.getInstance().setTagDims(data.tagDims.split(',').filter((d: string) => d.length > 0));
    applied++;
  }
  if (data.tagIntervalSec !== undefined) { RecommendSettings.getInstance().setTagIntervalSec(data.tagIntervalSec); applied++; }
  if (data.tasteCheckupEnabled !== undefined) { RecommendSettings.getInstance().setTasteCheckupEnabled(data.tasteCheckupEnabled); applied++; }
  if (data.explorePercent !== undefined) { RecommendSettings.getInstance().setExplorePercent(data.explorePercent); applied++; }
  if (data.newSongPercent !== undefined) { RecommendSettings.getInstance().setNewSongPercent(data.newSongPercent); applied++; }
  if (data.eraDiversity !== undefined) { RecommendSettings.getInstance().setEraDiversity(data.eraDiversity); applied++; }
  if (data.albumDiversity !== undefined) { RecommendSettings.getInstance().setAlbumDiversity(data.albumDiversity); applied++; }
  if (data.syncCloudKey !== undefined) { RecommendSettings.getInstance().setSyncCloudKey(data.syncCloudKey); applied++; }
  if (data.colorMode !== undefined) { AppearanceSettings.getInstance().setColorMode(data.colorMode, context); applied++; }
  // The current recognizer does not support playback capture on this build.
  if (data.recognizeSource !== undefined) { RecognizeSettings.getInstance().setSource('mic'); applied++; }
  if (data.platformPushWy !== undefined) { PlatformPushSettings.getInstance().setSelected('wy', data.platformPushWy); applied++; }
  if (data.platformPushTx !== undefined) { PlatformPushSettings.getInstance().setSelected('tx', data.platformPushTx); applied++; }
  if (data.platformPushEnabled !== undefined) { PlatformPushSettings.getInstance().setEnabled(data.platformPushEnabled); applied++; }
  if (data.spaceFx !== undefined) { AudioEffectSettings.getInstance().applySyncedFx(data.spaceFx); applied++; }
  return applied;
}

/** Static entry points used by the WebDAV configuration coordinator. */
export class ExtraSettingsSync {
  static exportSnapshot(): ExtraSettingsSnapshot { return exportSnapshot(); }
  static validateSnapshot(payload: Object): ExtraSettingsSnapshot | null { return validateSnapshot(payload); }
  static applySnapshot(context: common.Context, payload: Object): number { return applySnapshot(context, payload); }
}
