# 群反馈复核与待办（2026-12-15）

## 范围

读取本机 QQ 已同步群缓存（群号 `985841125`），最新消息为 `2026-12-14 23:35`，共 2819 条；在上一轮 [FEEDBACK_FOLLOWUP_20261210.md](FEEDBACK_FOLLOWUP_20261210.md) 之后新增 66 条（`2026-12-10 10:22` → `2026-12-14 23:35`）。原始群消息正文与成员资料不加入代码仓库。

本轮同时完成了 GitHub 仓库 `Adamaik/lxmusic-harmony` 三个开放 PR（#11、#12、#14）的合并，并与本地 `1.0.13` 改动（插件体系 v1、音源自动更新、诊断完善）整合。

## 新近反馈与处理结论

| 反馈与时间 | 类别 / 结论 | 当前处理 |
| --- | --- | --- |
| 12/10 10:22：主题作者只做了 6 个图标未做聆听 | 第三方主题图标适配问题（沿用 12/10 结论） | 非应用自身问题，不更改应用品牌图标 |
| 12/10 13:01–15:49：关于其他分支/版本“登录与官方源”的讨论 | 闲聊与产品对比 | 聆听坚持不内置音源、仅用用户导入的音源脚本 |
| 12/10 15:58：求可用听书源 | 求第三方内容源 | 仓库不含任何第三方版权源 |
| 12/10 18:33–20:22：轻启 7 天签名到期提示 | 个人调试签名有效期问题 | 群内已由群友解答申请开发者/延长期限方式 |
| 12/10 20:42–23:29：车机流转相关讨论 | 车机场景 | 按项目既有范围排除 |
| 12/13 15:10–15:33：坚果云网页端账号密码正确，但应用内 WebDAV 同步提示「用户名或密码不对」及同步操作疑问 | **可执行待办（已修复）** | `WebDavClient` 对 401 报错识别 `jianguoyun.com` 并明确提示需在网页端「账户信息 → 安全选项 → 第三方应用管理」生成应用密码；`SyncSettingsView` 与 `WebDavSettingsView` 同步补充操作与坚果云应用密码说明（无需下载客户端） |
| 12/13 16:31–16:45：群内催合 PR（歌词译文、实时频谱） | **可执行待办（已合入并修复后续 Bug）** | 已合并 PR #11、#12、#14，并统一版本号至 `1.0.13`；修复 PR #12 中文歌自动盲搜/单行时间戳误匹配问题，修复 PR #14 C++ 逐样本加锁、NAPI 队列无界与释放泄漏、`tint` 未监听、方块矩阵倒置及 32x 离线 EQ 渲染结束后频谱定格问题 |
| 12/14 11:41–23:35：虚拟机/官方音乐会员/模型更新讨论 | 闲聊 | 无需代码改动 |

## 本轮修复明细

1. **WebDAV 坚果云 401 报错与指引**：
   - `WebDavClient.ets` 新增导出 `authFailureMessage(config, forMkcol)`；
   - `SyncSettingsView.ets`、`WebDavSettingsView.ets` 补充首次备份/恢复步骤与坚果云应用密码获取路径；
   - 新增回归测试 `tests/webdav-auth-message.cjs`。
2. **PR #12 歌词译文稳定性修复**：
   - `Lyric.ets` 新增 `translationMatchesLyric`（要求长歌词至少 3 行且 ≥25% 命中，防止单行时间戳碰撞错贴）与 `lyricNeedsAutoTranslation`（中文歌跳过自动盲搜，手动点「译」仍可搜）；
   - `PlaySession.ets` 增加会话级 `lyricTranslationMisses` 负缓存（上限 200 条），避免无译文歌曲反复打多平台接口；
   - `PlayerView.ets` 在 `maybeAutoTranslate()` 增加 `none`/`loading` 状态守卫；
   - 新增回归测试 `tests/lyric-translation.cjs`。
3. **PR #14 实时频谱性能与状态修复**：
   - `eq_pipeline.cpp` 移除热循环每采样 `feed(f)` 与互斥锁，改为无锁 `active_` 检查 + 按块下混 `feedInterleaved`；
   - `napi_init.cpp` 将 `tsfn` 队列改为有界（4），并修复 `env`/`cb` 为空时的 `delete data` 泄漏；
   - `PlayerStage.ets` 移除临时 `diag_player`/`diag_color` 日志，为 `tint` 增加 `@Watch`，修正方块矩阵 `(5 - bi)` 从底向上点亮，并添加 `staleTimer` 自动回退律动模式；
   - 新增回归测试 `tests/spectrum-regression.cjs`。
