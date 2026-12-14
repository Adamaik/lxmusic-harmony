# 聆听插件 v1

## 用户入口与实际范围

“我的 → 设置 → 插件管理”提供已安装列表、启停、删除、一键停用、更新、本地 JSON 导入、HTTPS 包地址安装及第三方目录浏览。安装前显示能力和网络域名；安装和更新后均保持停用，需再次明确授权。

目录页内置两个离线示例（不自动安装）：歌词演示仅在歌名为“聆听插件演示”时返回时间轴歌词；名称整理示例返回规范空格后的歌名与歌手，不修改曲库。`node tools/build_plugin_examples.cjs` 可重建示例与摘要。

这是一套可由作者自行托管目录的插件分发入口，没有运营中的官方公共市场、账号后台、签名认证或审核服务。包内 SHA-256 用于内容校验，不证明发布者可信。

现有洛雪脚本继续在音源设置管理，与新插件运行器独立。歌词扩展已经自动接入在线歌曲原有取词链路：缓存优先，启用的插件其次，然后原音源及内置平台歌词；插件失败、无时间标签或超时会继续原链路。最多试 3 个歌词插件，总预算 5 秒，单个最多 2 秒。已有歌词缓存不会被启用插件立即覆盖。

`metadata.enrich`、`source.resolve` 已有调用协议及管理页当前歌曲试运行，但尚未自动改写歌曲元数据或替换播放路由。第一版不提供任意原生 UI、播放控制、后台常驻或插件市场服务端。

## 包格式

一个 UTF-8 JSON 文件包含 `manifest` 和 `script`，脚本位于字符串内，无 ZIP 解压和外部入口文件。

```json
{
  "manifest": {
    "id": "author.my-lyrics",
    "name": "我的歌词扩展",
    "version": "1.0.0",
    "manifestVersion": 1,
    "apiVersion": 1,
    "minHostVersion": "1.0.13",
    "entry": "main.js",
    "capabilities": ["lyrics.fetch"],
    "networkDomains": ["lyrics.example.com"],
    "description": "从作者的服务获取歌词",
    "author": "作者",
    "updateUrl": "https://example.com/my-lyrics.json",
    "packageDigest": "脚本原始 UTF-8 字节的 64 位十六进制 SHA-256"
  },
  "script": "self.listenPlugin = { invoke: async function(action, input, api) { return {lyric: '', tlyric: ''}; } };"
}
```

版本采用三段数字。安装会拒绝未知主协议、能力、无效域名、超限内容、错误摘要、宿主版本不兼容和降级包。摘要使用 HarmonyOS [CryptoFramework SHA-256](https://developer.huawei.com/consumer/en/doc/harmonyos-guides/crypto-generate-message-digest/)。

更新先在独立 Worker 中运行顶层代码并检查 `listenPlugin.invoke` 是否存在；预检禁止 RPC，3 秒超时会终止。语法错误、初始化死循环、持久化失败不会替换旧包。更新期间删除或变更授权会使旧候选失效。

## 插件 API

```js
self.listenPlugin = {
  async invoke(action, input, api) {
    const raw = await api.fetch('https://lyrics.example.com/song?id=' + encodeURIComponent(input.id));
    const data = JSON.parse(raw);
    await api.storage.set('last-id', input.id);
    return { lyric: data.lyric, tlyric: data.translation || '' };
  }
};
```

- 输入为当前歌曲的 `id/name/singer/source/musicInfoJson`，不开放应用 Context、登录 Cookie、账号密码和文件句柄。
- `lyrics.fetch` 返回 `{lyric: string, tlyric?: string}`；自动取词只采纳带时间标签的歌词。
- `metadata.enrich`、`source.resolve` 试运行结果为可序列化 JSON，由管理页展示，不自动写入或播放。
- `api.fetch(url)` 仅 GET，返回文本；精确域名匹配，仅 HTTPS，拒绝非 2xx（包括重定向）。不隐式附带平台登录态。
- `api.storage.get(key)` 返回字符串，缺省为空；`set(key, value)` 写入插件独立存储。键仅字母数字、下划线和连字符，最多 64 字符；最多 16 键、每值 4 KiB。
- 执行环境没有 DOM、宿主桥或原生控件；网络只能走 broker。每次调用新建 Worker，结束后销毁，长期状态应存入插件存储。

运行预算由宿主限制，插件不能自行延长：普通调用最多 15 秒，32 次 RPC、同时 2 个 RPC，单次网络响应最多 256 KiB。停用、更新、删除和宿主关闭会取消执行及原生网络请求。Blob Worker 继承 CSP 的 `connect-src 'none'`，且关闭直接请求与子 Worker 入口；不能将这些措施表述为已完成对恶意代码的全面安全认证。

## 第三方目录

作者在 HTTPS 直链托管下列 JSON，用户在插件目录页填入地址。单目录最多 100 项；包下载后必须与条目的 ID、版本一致，并再次展示权限。

```json
{
  "schemaVersion": 1,
  "plugins": [{
    "id": "author.my-lyrics",
    "name": "我的歌词扩展",
    "description": "获取歌词",
    "version": "1.0.0",
    "url": "https://example.com/my-lyrics.json"
  }]
}
```

目录与包下载不跟随重定向，地址必须直达 JSON。安装器不会自动启用第三方代码。删除插件会清理其独立数据，其他插件数据保留。

## 验证边界

生产代码转译测试覆盖注册、摘要、版本、写盘失败、删除竞态、权限变更、网络域名及重定向、存储隔离、RPC 并发、歌词回退和目录校验；Node Worker 执行测试覆盖真实脚本结果、异常、语法错误、超量输出和同步死循环终止。

没有连接手机，尚未在设备 ArkWeb 验证桥接与 CSP 行为；桌面 Edge headless 尝试未产生有效验证输出，不能据此宣称浏览器侧实测通过。没有发布测试包或公共插件市场。
