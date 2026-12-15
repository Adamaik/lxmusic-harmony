const fs = require('fs');
const assert = require('assert/strict');

const recommendView = fs.readFileSync('entry/src/main/ets/views/RecommendView.ets', 'utf8');
const tileCard = fs.readFileSync('entry/src/main/ets/ui/TileCard.ets', 'utf8');
const musicList = fs.readFileSync('entry/src/main/ets/core/music/MusicList.ets', 'utf8');

// 1. 推荐歌曲、歌单分类卡底部压暗遮罩必须使用 angle: 180（从上往下），避免 angle: 0 在顶部画出黑线
assert(!/\.linearGradient\(\{\s*angle:\s*0\b/.test(recommendView), 'RecommendView.ets must not use angle: 0 for bottom scrim');
assert(!/\.linearGradient\(\{\s*angle:\s*0\b/.test(tileCard), 'TileCard.ets must not use angle: 0 for bottom scrim');
assert(/angle:\s*180,\s*colors:\s*\[\['#00000000',\s*0\.0\],\s*\['#99000000',\s*1\.0\]\]/.test(recommendView), 'songTile scrim uses angle: 180');
assert(/angle:\s*180,\s*colors:\s*\[\['#00000000',\s*0\.0\],\s*\['#73000000',\s*0\.5\],\s*\['#E6000000',\s*1\.0\]\]/.test(recommendView), 'catCard scrim uses angle: 180');
assert(/angle:\s*180,\s*colors:\s*\[\['#00000000',\s*0\.0\],\s*\['#A6000000',\s*1\.0\]\]/.test(tileCard), 'TileCard scrim uses angle: 180');

// 2. 网易云每日推荐作为歌单卡片放进「私人推荐」首位，并在歌单详情页按 WY_DAILY_PLAYLIST_ID 返回歌曲
assert(musicList.includes("export const WY_DAILY_PLAYLIST_ID: string = 'wy_daily'"), 'MusicList exports WY_DAILY_PLAYLIST_ID');
assert(musicList.includes('export async function getWyDailySongs()'), 'MusicList exports getWyDailySongs');
assert(musicList.includes('https://music.163.com/weapi/v3/discovery/recommend/songs'), 'getWyDailySongs uses weapi daily songs endpoint');
assert(musicList.includes("data['dailySongs']"), 'getWyDailySongs reads data.dailySongs');
assert(musicList.includes('if (id === WY_DAILY_PLAYLIST_ID)'), 'wyPlaylistDetail handles WY_DAILY_PLAYLIST_ID');
assert(!recommendView.includes('wyDailySection('), 'RecommendView must not render standalone wyDailySection outside wyPrivateSection');

console.log('PASS cover gradient angle=180 and NetEase daily recommend playlist integration');
