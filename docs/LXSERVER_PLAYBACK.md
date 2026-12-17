# lxserver 播放模式（服务器解析 + 服务器转发）

设置 → 播放设置 → **lxserver 播放模式（服务器解析）**。

打开后，播放地址不再由本机音源脚本解析，而是把当前歌曲的 `musicInfo` 交给自建的
[lxserver](https://github.com/XCQ0607/lxserver)（LX Music Sync Server 增强版，默认 9527）：

1. `POST /api/user/login` —— 用设置里填的用户名 / 密码换 `x-user-token`
2. `POST /api/music/cache/select` —— 先看服务器 `music` / `cache` 里有没有现成文件，命中直接用
3. `POST /api/music/url` —— 没命中就让服务器用它加载的自定义源解析
4. `GET /api/music/download?url=...&inline=1&token=...` —— 默认由服务器转发音频流
   （「经服务器转发音频流」开关；关掉则直接用上游直链）

实现：`entry/src/main/ets/core/lxserver/LxServerApi.ets`；
接入点：`PlaySession.resolveWithSourceFailover` 入口（开着先走 lxserver，失败/未配置静默回退本机音源）。
设置项在 `PlaySettings`：`lxServerEnabled / lxServerUrl / lxServerUser / lxServerPassword / lxServerProxy`
（默认关；地址需 `http://` 或 `https://` 开头）。
