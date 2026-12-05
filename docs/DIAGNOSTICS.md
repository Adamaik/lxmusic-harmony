# 本地诊断日志

设置 → 上报日志：先复现问题，再保存文件并自行发给开发者。不会自动上传。

JSONL 每行包含 UTC time、本地 offsetMinutes、进程 run、递增 seq、level、category、event、fields。可用 run 区分启动，用业务 correlation/request 标识追踪操作，按时间比较播放器和请求结果。文件含版本、系统、设备型号，不采集唯一设备 ID。

最多四份约 512 KiB 的滚动文件，跨启动保留；内存队列最多 128 条/64K 字符，约每 1.5 秒批量写入，生命周期和导出主动 flush。崩溃、强杀、断电前最后一批可能丢失；error observer 仅记录可观察的 ArkTS 异常，不代表能捕获 native 崩溃或系统强杀。export 事件报告 dropped 计数。seq 缺口可能来自丢弃，滚动会删除最旧记录。

禁止传账号、凭据、Cookie、原始响应正文；常见敏感键遮蔽，URL 去查询参数、片段与用户信息，私有目录遮蔽，字段截断至 2048 字符、每事件最多 24 字段。脱敏是补充防线，新增埋点仍需审查字段。发送前用户可打开 txt 查看。

导出末行 export_manifest 始终包含 schemaVersion、当前版本、当前 run、当前可读取记录的 first/last 时间覆盖，以及丢弃、截断、磁盘写失败计数。读失败以 archive_unreadable 标示，不计入覆盖。start 记录滚出后仍保留当前版本信息。active 标记只在正常 onDestroy 关闭时删除；previous_run_unclosed 表示上次缺少关闭标记，不能推断异常原因。

凭据自由文本包含 Cookie/Authorization 头时整行遮蔽；URL 仅保留协议与主机。明确允许 sessionActive 的 true/false、playToken 和 generation 的纯数字诊断代次；其他匹配敏感键仍遮蔽。此规则不能保证识别所有形式的私人信息，请继续严格限制埋点输入并在分享前查看。

验证：`node tests/diagnostic-log.cjs`，直接转译生产 class，并以内存文件系统替代平台 API；不覆盖真机授权选择器或磁盘行为。脚本默认使用本机 DevEco 自带 TypeScript。

## 排查覆盖矩阵（2026-12-05 审查）

| 流程 | 可用证据 | 边界 / 尚未证明 |
| --- | --- | --- |
| WebDAV 配置同步 | uploadNow/preview/tryAuto 的 correlationId 显式传到读写、探测、建目录及重定向；每个 HTTP 有独立 requestId；skip 同业务 ID | testConnection 独立；网络 response 是传输终态，不等同业务成功 |
| WebDAV 恢复 | restore start/error/finish 和 caught failure | finish 仅代表退出；尚未给所有校验拒绝分支独立原因，不保证磁盘持久化成功 |
| 音源/播放 | 播放代次、URL resolve、source 操作、后台任务及播放器回调 | 见各事件实际 ID；不能把临近时间当跨层关联；真机中断及系统杀进程需设备证据 |
| 线上歌单导入 | import start/saved/error/finish，结果和数量 | saved 表示库 API 返回；底层保存若吞异常不等同已落盘；本地文件/书源导入并非此入口 |
| 账号登录 | 公共 login start/error/finish，平台和成功/失败 | 不记录 Cookie；网页验证码、扫码、中途取消未逐步覆盖；错误仅类型避免认证内容泄露 |
| 收藏 | 公共 addFavorites 的 applied 数量、请求数和总数 | 非全部收藏路径，取消收藏及持久化失败仍有盲区；不记录歌曲内容 |
| 推荐/下载/书源 | 已有操作结果及失败事件 | 不能由这些节点推断整个应用所有请求都有业务关联 |

P1 剩余：恢复校验拒绝原因、收藏取消路径和底层写盘结果、文件导入逐项结果。P2：登录网页子流程、更多系统中断真机验证。滚动/有界队列会丢历史，缺 start 不一定代表未埋点。

并发验证：`node tests/webdav-diagnostics.cjs` 直接转译生产 readTextOrNull，检查两个同时请求的业务关联、独立 requestId 和不含凭据/路径/query 的 host；平台网络由 stub 替代，不覆盖真机网络。

写入发生短写时会继续写入剩余 UTF-8 字节；中途失败尝试恢复该批次写入前的文件长度。若恢复也失败，下次写入会清空损坏的当前页（可能丢失该页已有记录）。导出会剔除非法 JSON 行，并在 export_manifest.invalidLines 标明数量。异常观察器在 Ability 销毁时按原 handler/observer ID 注销。
