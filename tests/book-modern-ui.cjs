const fs = require('fs');
const assert = require('assert/strict');

const engine = fs.readFileSync('entry/src/main/ets/core/book/BookEngine.ets', 'utf8');
const shelf = fs.readFileSync('entry/src/main/ets/core/book/BookShelf.ets', 'utf8');
const indexPage = fs.readFileSync('entry/src/main/ets/pages/Index.ets', 'utf8');
const listenView = fs.readFileSync('entry/src/main/ets/views/ListenView.ets', 'utf8');
const sourceView = fs.readFileSync('entry/src/main/ets/views/BookSourceView.ets', 'utf8');
const searchView = fs.readFileSync('entry/src/main/ets/views/BookSearchView.ets', 'utf8');
const bookDetail = fs.readFileSync('entry/src/main/ets/views/BookDetailView.ets', 'utf8');

// 1. BookEngine & BookShelf
assert(engine.includes("export const K_BOOK_SOURCES_VERSION: string = 'book_sources_version'"), 'BookEngine exports K_BOOK_SOURCES_VERSION');
assert(engine.includes('async importFromUrl(url: string)'), 'BookEngine supports importFromUrl');
assert(shelf.includes("export const K_BOOK_SHELF_VERSION: string = 'book_shelf_version'"), 'BookShelf exports K_BOOK_SHELF_VERSION');
assert(shelf.includes('lastPlayedAt?: number'), 'ShelvedBook includes lastPlayedAt');

// 2. Index.ets 独立路由与原生标题栏按钮
assert(indexPage.includes("const PAGE_BOOK_SOURCES: string = 'book_sources'"), 'Index registers PAGE_BOOK_SOURCES');
assert(indexPage.includes("const PAGE_BOOK_SEARCH: string = 'book_search'"), 'Index registers PAGE_BOOK_SEARCH');
assert(indexPage.includes("label: '搜索听书', materialFirst: true"), 'Index homeHeader adds native search button for listen tab');
assert(indexPage.includes("label: '书源管理', materialFirst: true"), 'Index homeHeader adds native source button for listen tab');

// 3. ListenView 纯粹双段胶囊 + 画报书封网格
assert(listenView.includes("labels: ['书架', '发现']"), 'ListenView uses unified 2-tab CapsuleSegment');
assert(listenView.includes('continueHeroCard('), 'ListenView renders continueHeroCard');
assert(listenView.includes('shelfPosterCard('), 'ListenView renders 3:4 shelfPosterCard');
assert(listenView.includes('.aspectRatio(0.75)'), 'ListenView uses 3:4 book poster ratio');
assert(!listenView.includes('sourcePane('), 'ListenView no longer embeds source management');

// 4. BookSourceView 现代分组卡片、在线导入半模态、多文件导入
assert(sourceView.includes('importSheet()'), 'BookSourceView uses bottom sheet for online/JSON import');
assert(sourceView.includes('options.maxSelectNumber = 20'), 'BookSourceView supports multi-file import');
assert(sourceView.includes('confirmRemoveSource('), 'BookSourceView confirms before removing source');
assert(sourceView.includes("this.isLoggedIn(info) ? '重新登录' : '登录'"), 'BookSourceView keeps login contract');

// 5. BookSearchView 横向筛选条与 3:4 竖版书封横卡
assert(searchView.includes('sourceFilterStrip()'), 'BookSearchView uses horizontal sourceFilterStrip');
assert(searchView.includes('bookResultCard('), 'BookSearchView renders magazine-style bookResultCard');
assert(searchView.includes('resultSkeletonList()'), 'BookSearchView renders skeleton loading list');

// 6. BookDetailView 竖版书封与目录能力
assert(bookDetail.includes('locateCurrentChapter()'), 'BookDetailView supports locating current chapter');
assert(bookDetail.includes('toggleOrder()'), 'BookDetailView supports ascending/descending toggle');
assert(bookDetail.includes('const CHUNK_SIZE: number = 100'), 'BookDetailView chunks long audiobooks');
assert(bookDetail.includes('SKIP_PRESETS'), 'BookDetailView provides skip intro/outro presets');

// 7. 听书通用播放缓存接入 & 音效隔离（只影响音乐）
const lxPlayer = fs.readFileSync('entry/src/main/ets/core/player/LxPlayer.ets', 'utf8');
const playSession = fs.readFileSync('entry/src/main/ets/core/player/PlaySession.ets', 'utf8');
assert(lxPlayer.includes('applyEffect: boolean = true'), 'LxPlayer.playUrlWithHeaders supports applyEffect');
assert(lxPlayer.includes('if (!applyEffect)'), 'LxPlayer.playUrlWithHeaders bypasses EQ when applyEffect=false');
assert(playSession.includes('audioCache.localPath(item.id, BOOK_QUALITY)'), 'PlaySession checks AudioCache for book chapters');
assert(playSession.includes('audioCache.cacheSong(item.id, BOOK_QUALITY, audio.url, headers)'), 'PlaySession caches book chapters via AudioCache');
assert(playSession.includes('playUrlWithHeaders(audio.url, headers, false)'), 'PlaySession bypasses EQ for online book playback');
assert(playSession.includes('playLocal(downloaded, false)'), 'PlaySession bypasses EQ for downloaded book playback');
assert(playSession.includes('playLocal(cached, false)'), 'PlaySession bypasses EQ for cached book playback');

console.log('PASS audiobook modern UI, multi-file import, cache, EQ isolation, and navigation contracts');
