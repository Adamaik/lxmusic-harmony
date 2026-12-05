# 列表行的「别名」与「关联出处」

参考图里每一行是两行字：

```
ミギヒダリ (左右右右)
長瀬有花

インフェリア
tuki. - TV动画《最后可以再拜托您一件事吗》片头曲
```

- **第一行**：歌名 + 别名（译名），别名接在歌名后面的括号里；
- **第二行**：歌手 - 关联出处（「TV动画《…》片头曲」这类），出处接在歌手名后面；
- **专辑不显示**（出处指的是「这首歌是哪部作品的主题曲」这种关联信息，不是专辑名）。

## 数据从哪儿来

| 用途 | 网易 wy | QQ tx | 其它平台 |
| --- | --- | --- | --- |
| 别名（译名） | `tns` | — | 无可靠字段 |
| 关联出处 | `alia` | `subtitle` | 无可靠字段 |

洛雪原来的 `musicInfo` 没有这两项，所以给 `LxMusicInfo` 加了两个**可选**字段：

- `alias`：别名 / 译名（`MusicSearch.parseWySongs`、`MusicList.wyFilterSongs` 写）
- `subtitle`：关联出处（`parseTxSongs` / `parseWySongs`、`txFilterSongs` / `wyFilterSongs` 写）

两者都是可选的：老数据、本地歌、同步回来的条目都没有，读取侧不能假设它们存在。
解析与显示共用 `core/music/SongMeta.ets` 的 `aliasOfMusicInfo()` / `subtitleOfMusicInfo()`。

## 显示规则

第一行（`songTitleText`）：

1. `alias` 有值且歌名里还没有这段字 → 追加 ` (别名)`；
2. 歌名自己就以括号结尾（`歌名 (中文名)`）→ 那一段认作别名，不重复加；
3. 都没有 → 原样返回歌名。

第二行（`songCreditText` + `ui/SongByline.ets`）：

1. `subtitle` 有值 → 渲染成 `歌手 - 关联出处`，点它仍然进歌手页；
2. 没有 → **原样退回** `SingerLink`（只有歌手、带右箭头），与改动前逐像素一致。

去重用的是去掉空白 / 括号 / 全半角标点后的比较（`looseKey`），
所以 `絶対称賛！` 与平台给的 `絶対称賛!` 不会被叠成两段。

## 搜索

歌单详情页那个搜索框（`views/PlaylistDetailView.ets` 的 `matchKeyword`）走
`SongMeta.songMatchesKeyword()`：**歌名 / 歌手 / 别名 / 关联出处** 都参与匹配。
所以敲「最后可以再拜托」「TV动画」「左右右右」都能把那行筛出来。

> 注意：全局搜索页（`views/SearchView.ets`）是**平台在线搜索**，关键词发给酷我 / 网易 / QQ
> 这些接口，它们只按歌名 / 歌手检索，副标题不在检索范围内 —— 想按别名 / 出处搜，
> 目前只能搜**已经在曲库里**的歌（歌单详情里的筛选），或者用平台能搜到的歌名去搜。

## 开关

设置 → 外观 → 「歌曲列表显示别名与出处」，**默认开**。

- 关掉后：歌名与第二行都回到改动前的样子；
- 存档：`filesDir/song_meta_settings.json`（`core/settings/SongMetaSettings.ets`），
  与 `AppearanceSettings` 同一套写法，但单独一份文件 —— 那一份会被 WebDAV 配置同步整体
  搬运，往里加字段要动同步链路，这一项只是显示开关，不值得。
- 界面通过 AppStorage 的 `cfg_song_meta` 订阅，改完立刻重画。

## 覆盖的列表

- 歌单详情（`views/PlaylistDetailView.ets`）—— 在线歌单 / 平台歌单每次都是现取的，
  别名与出处都全，搜索框也能按它们筛；
- 在线榜单 / 在线歌单（`views/OnlineListView.ets`）；
- 搜索、我的、播放历史、本地音乐、云端音乐、歌手页 —— 都走共用的
  `views/SongListPane.ets`；收藏 / 自建歌单靠下面那张本地侧表补；
- 播放队列（`views/PlayQueueSheet.ets`）。

**不在**这次的范围内：迷你播放栏、全屏播放页、下载管理列表（那一行的第二行是下载状态）、
推荐页的卡片（封面压在歌名下面，塞不下第三段字）。

## 收藏 / 歌单为什么也能显示（本地侧表）

收藏、自建歌单、重启后的队列存的是洛雪那套 `LxMusicInfoNew`（要按它算同步快照 md5），
里面只有歌名 / 歌手 / 专辑，别名与出处会被丢掉。所以另存了一张**本地侧表**：

- `core/music/SongMetaStore.ets`，落盘 `filesDir/song_meta_cache.json`；
- 每次从平台解析出一首歌（`PlaySession.songFromSearch`）就把别名 / 出处记下来，
  键是 `source + songmid`（酷狗再带 hash），与收藏里那份 musicInfo 对得上；
- 显示时 `SongMeta` 在 musicInfo 里读不到就回侧表查（`metaOfMusicInfo`）；
- 只在本地生效，不改同步格式，官方洛雪客户端不受影响。

也就是说：**这首歌在你的曲库里出现过一次（搜索 / 在线歌单 / 榜单 / 播放），
之后在收藏、自建歌单里都能看到别名与出处**。从没在线解析过的老条目没有。

## 已知限制

- 侧表是按「解析过的歌」积累的：刚装上这个版本时，收藏里那些从没在搜索结果里出现过的歌
  仍然没有别名 / 出处，放一次 / 搜一次之后就有了。
- 酷我 / 酷狗 / 咪咕 / 汽水的接口里没有可靠的别名字段（酷狗的 `remark` 在榜单里被当成
  专辑名用，不能拿来当别名），所以这几个平台只能靠歌名自带的括号。
- 全局搜索按不了别名 / 出处搜，原因见上面「搜索」一节。
