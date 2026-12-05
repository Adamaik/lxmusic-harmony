# 播放页的「歌名 · 歌手 · 出处」与（备用）专辑页

2026-12-05 这一版把「关联出处」从列表行搬到了全屏播放页。列表行那两行字的口径没变，
见 [SONG_META.md](SONG_META.md)；这里只写播放页与专辑页。

> 2026-12-05 第二次调整：按用户要求，播放页第二行**去掉了专辑与「歌手：」标签**，只留歌手名；
> 第三行的出处改为「放不下就滚一遍（滚完停住，不循环）」。专辑页与五平台取歌实现还留着，但播放页不再放它的入口
> （见文末「专辑页（目前没有入口）」），以后要挂回去不用重写。

## 播放页的三行

```
ミギヒダリ (左右右右)                      ← 第一行：歌名 (别名)（22 加粗；放不下就跑马灯）
長瀬有花                                   ← 第二行：只有歌手名（13.5，可点进歌手页）
TV动画《最后可以再拜托您一件事吗》片头曲     ← 第三行：关联出处（12.5；放不下就滚一遍）
```

- **第一行**：`K_CURRENT_TITLE` = `SongMeta.songTitleText(name, musicInfo, true)`，
  也就是列表行那一行的拼法（别名接在歌名后面的括号里）。**太长看不全时跑马灯、
  无限循环**：从开头开始一点点往右读，读完回到开头接着滚。
  开关关掉时退回原样的歌名 + 省略号。
- **第二行**：只有歌手名（`SingerLink`），点它进歌手聚合页（`ui/ArtistNav.ets`，
  多位的先开「选择歌手」）；没有「歌手：」这类标签，也不显示专辑。
  本地歌 / 云端歌认不出人时保持不可点的灰字。
- **第三行**：`K_CURRENT_CREDIT`，取值与列表行第二行那半句是同一份
  （`SongMeta.songPlayerMetaOf`：musicInfo 的 `alia` / `subtitle` + 本地侧表）。
  单独一行，因为出处常常很长；**放不下时滚一遍就停**（`loop: 1`，不循环）——
读全这一句就够，一直滚反而晃眼。
  空串时整行不画（本地歌没标签、旧数据缺字段都是这一种）。
  设置 → 外观 →「播放页显示别名与出处」关掉时这一行也不画（见下面的「开关」）。

为什么出处单独一行（列表行是 `歌手 - 出处` 的写法）：播放页是竖排三行，
第二行是「谁唱的」，第三行是「哪部作品的曲子」；出处常常整句二三十个字，
跟歌手挤一行会把两边都截断。

`COVER_BLOCK_CHROME`（封面块里除封面外占掉的高度）在**有出处**时是 84 + 24 = 108：
多一行字，窗口矮的时候封面要先让出这十几 vp，否则第三行会被压到下面的控件上；
没有出处、或开关关掉时仍是原来的 84（见 `coverChrome()`），封面尺寸与改之前完全一样。

### 跑马灯为什么单独封装成 `ui/MarqueeText.ets`

第一行与第三行都用它。之前直接在播放页里写 `Text()` + `TextOverflow.MARQUEE`，
实测**只滚一次就定住**，原因有两个，缺一个都会复发：

1. 跑马灯参数没给全：`loop` 不显式写 `-1` 时，有的系统版本按「滚 1 次」处理；
2. 播放页每秒都在刷新（进度 / 缓冲 / 歌词），父页面重建会把 Text 属性重新算一遍，
   滚动中的跑马灯被当成「配置更新」，默认策略直接把它打回起点或停住。

所以 `MarqueeText` 里把循环次数做成两种模式：`repeat: true` 用 `loop: -1`（第一行歌名，
一直循环）、`repeat: false` 用 `loop: 1`（第三行出处，只滚一遍）；两种都带
`marqueeUpdatePolicy: PRESERVE_POSITION`，属性更新时保留当前位置，并且配置对象放在
组件的固定字段里（不在 build 里现写，避免每次都算「配置变了」）。拆成独立组件还顺带
解决了「父页面重建 → 子组件不重建」：只要 `text` 没变，滚动状态就不会被打断。

## 数据从哪儿来

播放会话在换歌时（`PlaySession.pushQueueState`）把这几项写进 AppStorage：

| 键 | 内容 | 来源 |
| --- | --- | --- |
| `ps_current_title` | 第一行：`歌名 (别名)` | `SongMeta.songTitleText`（与列表行同一处拼法） |
| `ps_current_credit` | 关联出处 | `SongMeta.songPlayerMetaOf` → musicInfo 的 `alia` / `subtitle`，缺了回本地侧表 |
| `ps_current_album` | 专辑名（播放页现在不显示，留给专辑页入口） | musicInfo 的 `albumName` |
| `ps_current_album_id` | 专辑 id（同上） | musicInfo 的 `albumId`（QQ 存的是专辑 mid） |

**专辑名 / id 只从 musicInfo 读**，不走本地侧表：侧表里没存专辑，也不值得为它多存一份 ——
只要这首歌是在线解析过的，musicInfo 里本来就带着这两项。本地文件、云端音乐、旧数据
可能只有 `albumName` 没有 `albumId`：专辑页那时只能显示歌、点不进专辑。

## 专辑页（目前没有入口）

`views/AlbumView.ets`，路由 `PAGE_ALBUM`，入口 `ui/AlbumNav.ets`（与 `ArtistNav` 同一个写法：
播放页只报「点了哪张专辑」，收播放页模态、压路由栈都在壳层 `pages/Index.ets`）。

**2026-12-05 第二次调整后，播放页第二行不再显示专辑，所以这一页目前没有入口**。
代码、路由与五平台取歌接口都保留着（`AlbumNav` 的注册也还在），以后要把「点专辑进专辑页」
挂回去时，只要在任意位置调一次 `AlbumNav.getInstance().open(source, albumId, albumName, singer, cover)`
即可，不必重写取歌那一层。`PlaySession` 也仍在写 `ps_current_album` / `ps_current_album_id`。

页头**不请求专辑详情**：专辑名 / 歌手 / 封面都是调用方带过来的（路由参数），
这一页只取歌。少一次请求，也少一处「页头名字和歌对不上」的可能。

### 五个平台的取歌接口

| 平台 | 接口 | 说明 |
| --- | --- | --- |
| 酷我 kw | `search.kuwo.cn/r.s?stype=album&albumid=…&pn=…&rn=…` | 一条请求给歌与总数；返回的大写字段（`MUSICRID` / `ARTIST` / `MINFO`）先铺成 `kwFilterSongs` 认得的形状，音质与歌手拼接复用那一份 |
| 酷狗 kg | `mobilecdn.kugou.com/api/v3/album/song?albumid=…` | 只回 hash，再走 `kgSongsByHash`（与歌单详情同一条 gateway 换歌信息的链路） |
| 咪咕 mg | `app.c.nf.migu.cn/MIGUM2.0/v1.0/content/queryAlbumSong` | 旧结构（`singer` 是字符串、音质在 `newRateFormats`），补一个 `artists` 数组后交给 `mgFilterSongs` |
| QQ tx | `musicu.fcg` → `GetAlbumSongList` | 专辑 id 就是专辑 mid；每项外面包一层 `songInfo`，剥出来交给 `txFilterSongs` |
| 网易 wy | `music.163.com/api/v1/album/<id>` | 一次回全；不带 privileges，用每首歌自己的 `h` / `sq` / `hr` 反推（`wyPrivilegeOf`） |

统一在 `core/music/MusicList.getAlbumSongs`：返回 `{ list, total, page, maxPage }`，
翻页口径与歌单详情一致（page 从 1、滚到底再拉）。网易是一页到底，其余按 50 首一页。

### 不可点的情况

- 这条歌没有 `albumId`（本地 / 云端 / 旧数据）—— 认不出是哪张专辑；
- 平台不在上面五个里（汽水音乐只有搜索与播放，没有专辑接口）；
- 壳层没注册 `AlbumNav`（单页预览之类）。

这三种情况专辑名都是一行灰字，与改动前一样，不会出现「点了没反应」。

## 开关

设置 → 外观 →「**播放页显示别名与出处**」，**默认关**（保持原来的两行，想看再打开）：

- 默认关着：播放页就是原来的「歌名 + 歌手」两行 —— 第一行不拼别名、不跑马灯（省略号），
  第三行出处不画；封面尺寸也是原来的 84；
- 打开后：第一行变成「歌名 (别名)」（放不下跑马灯）、第三行出现关联出处（放不下滚一遍）；
- 开关与列表那一项（「歌曲列表显示别名与出处」）**互相独立**：想只要列表、不要播放页，
  就关这一个；两个都关也不会影响歌名 / 歌手 / 播放本身；
- 存档：`filesDir/song_meta_settings.json`，与列表那一项同一份文件（新加一个可选的
  `player` 字段；老文件没有这个字段时按默认关处理，版本号不用 +1）；
- 界面通过 AppStorage 的 `cfg_song_meta_player` 订阅（`SongMetaSettings` 的
  `K_SONG_META_PLAYER`），改完立刻重画。

## 已知限制

- 网易的专辑接口一次给出全专辑，翻页字段固定 `maxPage = 1`；超长专辑（几百首）也只能一页拿全。
- 酷狗专辑接口只给 hash，超出一页时会分两次请求（先 hash、再 gateway），首屏比别家慢一拍。
- 专辑页不显示发行日期 / 厂牌 / 专辑简介：这些字段五个平台口径不一，且一页歌单式的页面
  放不下 —— 需要时再单独做「专辑信息」页。
