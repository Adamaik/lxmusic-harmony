# 心动模式：画像体系、云端关键词、同步补全与体验修复

> **2026-12-10 补记**：本文描述的是重构前的实现（画像在 `HeartStore`、关键词与自述在
> `RecommendSettings`、引擎直接持有可写的 `HeartProfile`）。之后按
> [`docs/聆听-心动模式与画像-开发方案定稿-v1.0.docx`] 做了边界重构，当前结构见
> `docs/心动模式与画像-重构方案.md`：画像唯一写者 `ProfileService`、反馈单入口
> `FeedbackService`、设置门面 `HeartSettings`、画像与候选池分文件原子写。
> 本文中的字段位置（如 `settings.importedKeywords`）仅作历史参考。

本 PR 基于上一次 `9ca29b0`（推荐页刷歌栏目）之后的工作，把心动模式从「能出歌」补成「可调、可解释、可迁移」的一整套，并修掉了一批实际操作里暴露的问题。

改动共 27 个文件（新增 9 / 修改 18），下面按**功能**分组，每组都写了「为什么」和「怎么实现」，方便逐块 review。

---

## 一、画像体系：多歌单建立画像 + 云端分析

### 1.1 支持同平台 / 跨平台多歌单

**问题**：原来只能填一张 QQ 音乐歌单，`fetchTxPlaylistSongs` 写死了 QQ。

**做法**：

- 改用通用入口 `getPlaylistDetail(source, id, page)`（内部按 kw/kg/mg/tx/wy 分派，`bareListIdOf()` 会把整条分享链接收敛成裸 id）
- 新增 `PendingPlaylist` 列表：平台胶囊 + 输入框 + 「添加」，可加任意多张、跨平台混着加，每行可「移除」
- `importAll()`：**全部拉完 → 去重合并 → 一次性 ingest → 一次云端分析**

**为什么先攒后建**（写在代码注释里）：

1. 逐张 `ingestTaste` 会让口味 EMA 被最后一张歌单主导（顺序效应）
2. 云端分析要的是合并后的整体样本，逐张调用既贵又不准

约束：单次最多吸收 300 首（`PROFILE_IMPORT_MAX`），防止把画像冲平、建库过慢。

### 1.2 云端模型分析（三种关键词来源）

新增 `core/ai/`：

| 文件 | 作用 |
|---|---|
| `KeywordSource.ets` | 从歌单名/榜单名抽「风格/场景」词，本地词表 |
| `CloudKeywords.ets` | OpenAI 兼容 `/chat/completions` 调用 |
| `AiKeywords.ets` | 端侧模型 `localChatModel` 封装 |
| `KeywordPrompt.ets` | 画像统计（长期/近期、艺人、重复播放、自述冲突）+ 受控提示词 + 输出校验 |

设置里是四选一：**关闭 / 本地词 / 端侧模型 / 云端**。

实测日志（DeepSeek）：

```
关键词（cloud）8 个（432ms）：国风流行、古风抒情、空灵女声、治愈温暖、
华语流行、伤感怀旧、夜晚独处、温柔情歌
```

> 2026-12 修订：上面这组「国风流行 / 古风抒情 / 华语流行」已被列为要拦截的
> 伪复合词。现在由 `KeywordPrompt.ets` 负责：
> - 长期 = 全部历史里「听满 30 秒」的播放次数，近期 = 最近 N 次播放（严格子集）；
> - 维度内用 IDF + 频次平方根排序并标覆盖率，艺人带次数/近期次数/代表标签；
>   最近歌名按题目归并计频（标签已计入近期统计），空维度不再输出「（暂无）」；
> - 自述单独标为元偏好，行为占比低于 5% 时生成冲突提示；
> - 模型只输出受控维度的单词列表 `keywords`（JSON，每词带 dimension / source /
>   weight），不再让 LLM 造「粤语情歌 / 伤感慢歌」之类的检索短语；组合交给下游；
>   解析时拦截 A+B 伪复合词、同词根重复、泛词超限、负向排除项、本地命中为 0 的词，
>   不合格/缺项用画像 Top 单维度词兜底，不再二次问模型。
> - 逐词元数据（维度/来源/建议权重）随云端关键词落盘到画像的 `cloudItems`，
>   供后续按维度配额、来源分层和负向排除使用。

### 1.3 画像关键词的三种更新策略（A/B/C 可自由组合）

| 策略 | 行为 | 开关 |
|---|---|---|
| **A 有效期** | 导入词超过 N 天整批作废，回落到现算词 | 7/14/30 天 |
| **B 渐进淡出** | 每次建池让出一个名额给现算词（8 → 6 → 4 → 2 → 0） | 5/8/15 次 |
| **C 自动重算** | 听够 N 首后请云端重新分析一次 | 30/60/100 首 |
| **C 按天重算** | 距上次满 N 天就重算，不看播放量 | 关闭/1/2/3/7 天 |

- A、B 只影响「用不用导入词」，C 会**换掉**导入词
- C 有硬性限流：**每天最多 1 次**（`canAutoRefreshNow()`，24 小时滚动窗口），失败不占额度
- 「喜欢」的歌会从排除池里释放，仍可再被推荐

---

## 二、候选池与召回：可解释、可干预

### 2.1 候选池落盘（缓存可开关）

`USE_POOL_CACHE` 常量控制：

- 开启（当前）：建池结果写 `heart_cache.ndjson`，进探索页直接读文件，**不联网**
- 关闭：每次进页面重新召回（约 5 秒）

实测读取：`HeartCache: load 完成 1382 首` + `prepareCached 1382 songs in 337ms`。

### 2.2 排除池（跨会话）

新增 `core/heart/HeartSeen.ets`：

| 状态 | 何时进入 | 何时失效 |
|---|---|---|
| 挑了没听 | `batch()` 挑出来 | 临时排除，默认 24 小时 |
| 听过 | 开始播放 / 完整播完 | 冷却期，默认 72 小时 |
| 点了喜欢 | — | **立刻移出排除池** |

- 存储 `heart_seen.json`，上限 4000 首 FIFO
- 冷却结束回池时**小幅加权 +0.12**（刻意压低，只让它稍微靠前）
- 建池时最多只用最近 400 条（`EXCLUDE_LIMIT`）：792 条时曾把 1102 首召回砍到只剩 310 首
- 改时长设置**实时生效**（`reapplyCooldown()` 会把未过期条目按新时长重算）

### 2.3 分步加载改为一次性建池

池子已经落盘、进页面不联网，分步加载只剩副作用（池子要十几秒才齐、中途反复 `applyLibrary`）。现在一次跑完：召回 → 清洗 → 入库 → 落盘。

### 2.4 池子清洗

`HeartPool.cleanPool()`：同名同曲去重（歌手有交集即视为同一首）、去掉「不感兴趣」、去掉空字段。

---

## 三、可观测性：埋点与日志

新增 `core/heart/HeartTrace.ets`，每次建池打一行汇总：

```
HeartTrace: 启动预热 总 7127ms｜画像 4ms｜关键词 0ms｜排除表 2ms｜
            首批召回 5316ms｜建库 208ms｜取批 232ms｜填队列 12ms
```

配套日志（都带数字，便于判断问题在哪一层）：

```
排除表：冷却中 128 / 长期 0 / 已过期 152 − 已喜欢 1 = 生效 128
推荐阶段：召回 1102 → 排除表 792 → 进池 310 → 建库 310 首
清洗池子：1441 → 1352（同名 71 / 拉黑 3 / 空字段 15）
补歌：请求 10，实际新增 10，队列 20→30
```

---

## 四、WebDAV 同步补全

### 4.1 心动模式设置纳入同步

原来配置同步里**只有 `recommendSource` 一个字段**属于心动模式。现在补齐 18 项：

```
heartEnabled / aiKeywordMode / heartPoolLimit / preferOriginal / shuangeEnabled
tempExcludeHours / playedCooldownHours
importedKeywords / kwExpire* / kwDecay* / kwAutoRefresh* / kwPeriodicDays
aiCloudBase / aiCloudKey / aiCloudModel
heartProfile（画像快照 JSON）
```

`heartProfile` 走 `HeartStore.currentSnapshot()` / `restoreFromBackup()` —— 换手机后口味向量、艺人亲和、黑名单都跟着走。

### 4.2 云端 Key 是否同步（新增开关）

网盘配置文件是明文 JSON，所以默认**不同步 Key**：

```ts
aiCloudKey: isSyncCloudKey() ? getAiCloudKey() : ''
```

导入侧做了保护：**空串不覆盖**本机已有的 Key，避免恢复一次配置把 Key 抹掉。

### 4.3 定期上传配置（新增）

启动 / 退出两个时机在「直接从多任务划掉 App」时不可靠，新增：

- 开关 + 间隔（15/30/60/180 分钟）
- `setTimeout` 链而非 `setInterval`：上一次跑完才排下一次，慢同步不会堆积
- 每次触发打心跳：`periodic: tick #3（间隔 30 分钟）`，用来判断息屏 / 后台时定时器是否还在跑

---

## 五、播放器

### 5.1 播放进度记忆（仅跨重启续播）

新增 `core/player/PlayProgress.ets`：

- 存储 `play_progress.json`，500 首上限
- **只在跨会话时续播**：同一会话里切走再切回来，一律从头

```ts
if (row.at >= sessionStartedAt) return 0;   // 本次会话内的不续播
```

- 刚点开 < 15 秒、或已听到结尾 15 秒内也不续播
- 设置里独立开关（默认开），关掉会顺手清记录

### 5.2 播放列表：换歌只换高亮，不滚动

修两个真实 bug：

1. **红字不跟随换歌**：`isPlaying()` 原来读 `PlaySession.currentIndex`（普通字段），LazyForEach 已建好的行不会重绘 → 改成 `@State playingIndex`，并在换歌时 `setItems` 强制重绘
2. **列表被拽走**：换歌时不再滚到当前歌；`setItems` 会复位到顶部，所以记 `topRow` 并在重载后 `scrollToIndex(topRow, START)` 复原，视觉上完全不动

---

## 六、UI 与入口整理

| 改动 | 说明 |
|---|---|
| 探索页首次说明 | 首进弹卡片（6 节：按钮 / 手势 / 算法 / 补歌 / 设置入口），看过落盘不再弹；`ExploreIntroView.ets` 同时提供独立页面，内容只维护一份 |
| 探索页视觉 | 顶部渐变遮罩 + 标题转白（`onDark`），「换新 / 换一批」改成白底/描边的主次关系 |
| 设置页拆分 | 「心跳模式与画像」主页面只留策略开关；新增下级页「画像与关键词」（多歌单、A/B/C、云端入口）与「云端模型配置」 |
| 菜单顺序 | 总开关 → 说明 → 画像 → 候选池 → 实验功能 |
| 候选池维护 | 「卸载候选池」「重新加载」（重载会停播 + 清队列 + 清池 + 重新召回） |
| 心动模式改名 | 「导入到心动模式」→「建立用户画像」，避免歧义 |

---

## 七、顺带修掉的 bug

| 问题 | 根因 |
|---|---|
| 下滑闪一下别的封面 | 滑动时 `rerankUpcoming` + 整表 `reset`，LazyForEach 被拆掉重建 |
| 补歌「请求 10 只进 8」 | 引擎不知道上次队列里的歌，重复被 dedupe 丢掉 → `markShown` + `takeNextBatch` 循环补齐 |
| 队列里同一首歌两行 | `appendToQueue` 只按 id 去重，跨来源同一首 id 不同 → 加「歌名+歌手」双键；`addToQueue` 改为存在则移动 |
| 列表到 153 首刷不出来 | MMR 只在前 150 名里挑，窗口耗尽 → 退到全量候选 |
| 排除池统计对不上 | 旧版 `heart_seen.json` 格式被误解析成「字符串按字符切」，`until` 变 NaN → 加格式迁移 |
| `5400102` 音频错误 | `audioRendererInfo` 在 idle 态设置被丢弃 → 挪到 `initialized`（`prepareWithStrategy`） |

---

## 八、已知限制（写清楚，避免 review 时误判）

1. **端侧模型**依赖设备是否装了模型：这台 Mate 70 上 `InitLocalModel failed`，会静默回退本地词表
2. **定期上传**依赖进程存活：长时任务（AUDIO_PLAYBACK）在播放时保活，暂停后被冻结则定时器停摆；`aa start` 锁屏失败不算崩溃
3. **云端重算**会产生真实费用（一次约千分之一元）：每天最多 1 次硬上限，失败不占额度
4. **候选池缓存**开启时首次建池仍需联网；关闭缓存则每次进探索页重新召回

---

## 九、验证方式

- 编译：`assembleHap` 通过，实机（Mate 70 / HarmonyOS 6.1）安装启动无 JS 崩溃
- 已实测通过的链路：
  - `HeartCache: load 完成 1382 首` / `prepareCached 337ms`
  - `CloudKeywords: HTTP 200，432ms，495 字节` → `关键词（cloud）8 个`
  - `WebDavConfigSync: auto upload done from start / exit`
  - `补歌：请求 10，实际新增 10，队列 20→30`
  - `HeartTrace: 启动预热 总 7127ms｜…｜取批 232ms`

## 十、提交拆分建议

建议按下列顺序拆成 6 个 commit，便于回滚：

1. `feat(heart): 画像体系（多歌单 + 云端关键词 + A/B/C 更新策略）`
2. `feat(heart): 排除池跨会话化与候选池清洗`
3. `feat(heart): 埋点与可观测性（HeartTrace / 阶段日志）`
4. `feat(sync): 心动模式设置与画像纳入 WebDAV + 定期上传 + Key 开关`
5. `feat(player): 跨重启续播 + 播放列表高亮修复`
6. `feat(ui): 探索页说明与设置页拆分`
