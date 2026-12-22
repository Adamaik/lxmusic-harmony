import { DiagnosticLog } from '../diagnostics/DiagnosticLog';
import { webview } from '@kit.ArkWeb';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import {
  BridgeInitData,
  BridgePicResultData,
  BridgeResponseData,
  BridgeResult,
  LxBootstrap,
  LxQuality,
  ScriptErrorData,
  SourceInfo,
  SourceLog,
  SupportedSource,
  UpdateAlertData,
} from './LxTypes';
import { SourceStore, ActiveSource } from './SourceStore';
import { SourceRouter } from './SourceRouter';
import { MAX_SCRIPT_SIZE, buildSourceInfo, sourceMetaKey } from './LxMetadata';
import { LxRequestHandle, LxRequestOptions, LxResponse, lxRequest } from './LxHttp';
import { utf8Bytes } from '../music/LxCrypto';

const DOMAIN: number = 0x0001;
const TAG: string = 'SourceEngine';

const PAGE_READY_TIMEOUT: number = 10000;
// Some sources initialize after metadata requests settle (13s by default, up to 60s).
// Allow their fallback/inited handler to run before declaring initialization failure.
const INIT_TIMEOUT: number = 65000;
/**
 * 等待源脚本解析出播放链接的上限。
 * 洛雪本身对 sendAction 不做超时（一直等），这里给一个足够宽松的上限：
 * 很多音源是「代理型」的（脚本再请求一个中转 API），冷启动 + 多次串行请求都可能很慢，
 * 超时太短只会把本来能成功的解析误判成失败。沙箱里 lx.request 自己的 timeout 上限是 60s。
 */
const REQUEST_TIMEOUT: number = 60000;

/**
 * 沙箱资源读不到时的提示。
 * DevEco Previewer（预览器）会把 rawfile / fs / TextDecoder 换成 mock，
 * 此时 lx_utils.js / lx_preload.js 内容为空，沙箱无法工作。
 */
export const SANDBOX_UNAVAILABLE_MESSAGE: string =
  '音源沙箱资源不可用：当前环境（如 DevEco Previewer 预览器）mock 了 rawfile 读取，导致 lx_utils.js / lx_preload.js 为空。请在模拟器或真机上运行。';

export interface SourceUpdateNotice {
  id: string;
  name: string;
  log: string;
  updateUrl: string;
}

interface PendingResponse {
  resolve: (value: string) => void;
  reject: (reason: Error) => void;
  timer: number;
}

/** 沙箱 lx.request(url, options) 里的 options（见 lx_preload.js 的 lx.request） */
interface NativeRequestOptions {
  method?: string;
  headers?: Record<string, string>;
  body?: string | Object;
  form?: Record<string, string>;
  formData?: Record<string, string>;
  timeout?: number;
  binary?: boolean;
}

/** 桥接消息 'request' 的负载：{ requestKey, url, options } */
interface NativeRequestMessage {
  requestKey?: string;
  url?: string;
  options?: NativeRequestOptions;
}

/** 回灌沙箱的 HTTP 响应体（对应 lx_preload.js 里 callback(err, resp) 的 resp） */
interface NativeResponseBody {
  statusCode: number;
  statusMessage: string;
  headers: Record<string, string>;
  body: string | Object | number[];
}

/** 桥接回灌消息 'response' 的负载：{ requestKey, error, response } */
interface NativeResponseMessage {
  requestKey: string;
  error: string | null;
  response: NativeResponseBody | null;
}

/**
 * 一次音源请求响应的两种形态
 *
 * 面板只有一行宽，只能放摘要；用户要定位问题（服务端回了 HTML 错误页、字段改名、
 * body 比 200 字符更长的 JSON）时得看原文。所以同一个响应同时产出两份：
 * 摘要进日志面板保持原观感，原文存进 SourceLog.full 供「日志详情」展示。
 */
interface ResponseDigest {
  /** 面板那一行：状态码 + 正文长度 + 前 200 字符（换行已压成空格） */
  summary: string;
  /** 完整原文：状态码 + 完整正文（不裁剪，换行/缩进原样保留） */
  full: string;
}

/**
 * 洛雪音乐自定义音源核心引擎（HarmonyOS 版）
 *
 * 对应 lx-music-mobile 的组合：
 *   - src/core/userApi.ts                      导入 / 删除 / 加载音源
 *   - src/core/apiSource.ts                    切换音源 -> 拿到各平台 apis
 *   - src/core/init/userApi/index.ts            桥接：init / request / response / log
 *   - src/utils/nativeModules/userApi.ts        loadScript / sendAction
 *   - android/.../userApi/QuickJS.java          JS 沙箱
 *   - android/assets/script/user-api-preload.js 沙箱内的 lx API
 *   - src/core/music/utils.ts#handleGetOnlineMusicUrl  取播放链接的主链路
 *
 * 实现方式：用 ArkWeb 承载 lx_preload.js，得到一个可执行源脚本（源规则）的沙箱；
 * 沙箱里 lx.request 产生的网络请求通过 lxBridge 回调到 ArkTS，由 LxHttp 代理，
 * 再把响应送回沙箱。这与洛雪「QuickJS 沙箱 + 原生代理网络」的架构一一对应。
 *
 * 使用方式（外部调用只需三步）：
 *   1. 页面挂载 SourceSandboxHost（注入沙箱宿主）
 *   2. const info = await SourceEngine.getInstance().importFromUrl(url)   // 导入源
 *      或 SourceEngine.getInstance().importSource(scriptText)
 *   3. await SourceEngine.getInstance().loadSource(info.id)               // 初始化源
 *      const playUrl = await SourceEngine.getInstance().getMusicUrl(musicInfoJson, '320k', 'kw')
 */
export class SourceEngine {
  private static instance: SourceEngine | null = null;

  static getInstance(): SourceEngine {
    if (SourceEngine.instance === null) {
      SourceEngine.instance = new SourceEngine();
    }
    return SourceEngine.instance;
  }

  private store: SourceStore = new SourceStore();
  private controller: webview.WebviewController | null = null;
  private bridge: object | null = null;
  /** 桥接已通过自检 */
  private bridgeReady: boolean = false;
  /** 引擎代码已注入当前页面（之后加载源只在页面内重置，不再 reload） */
  private engineInjected: boolean = false;
  private prepared: boolean = false;
  private sandboxAssetsMissing: boolean = false;
  private utilsJs: string = '';
  private preloadJs: string = '';

  private pageReady: boolean = false;
  private pageWaiters: (() => void)[] = [];

  private scriptKey: string = '';
  private loadedSourceId: string = '';
  private inited: boolean = false;
  private supported: Record<string, SupportedSource> = {};
  private sandboxEnv: string = 'mobile';

  private bridgeProbeResolve: (() => void) | null = null;
  private probeCount: number = 0;
  /** 启动后的「自动恢复上次音源」是否已经尝试过 */
  private restoreTried: boolean = false;
  /** 正在自动恢复上次的音源（界面据此决定「准备音源」要不要等一等） */
  private restoring: boolean = false;
  /** 脚本自己抛出的错误（源脚本里的 throw / 运行时报错），失败时优先展示它 */
  private lastScriptError: string = '';
  private lastUpdateNotice: string = '';
  private updateNotices: Map<string, SourceUpdateNotice> = new Map();
  private updateNoticeListener: ((notice: SourceUpdateNotice) => void) | null = null;
  private loadGeneration: number = 0;
  private loadingSource: boolean = false;

  private initResolve: ((value: Record<string, SupportedSource>) => void) | null = null;
  private initReject: ((reason: Error) => void) | null = null;
  private initTimer: number = 0;

  private pending: Map<string, PendingResponse> = new Map();
  private requestSeq: number = 0;
  /** 源脚本发起、正在由宿主代理的 HTTP 请求（requestKey -> 句柄，用于取消） */
  private httpRequests: Map<string, LxRequestHandle> = new Map();
  /**
   * 正在等回调的解析请求（按发起顺序，最后一个视为「当前这一次」）
   *
   * 源脚本发起的原生请求只带它自己的 key，拿不到「属于哪次解析」。沙箱是单线程、
   * 解析也是串行的，所以用「最近发起的那一次」做归属足够准；万一归错（比如后台预取
   * 同时在跑），最坏结果是那次预取被一起中止 —— 不影响正在放的歌。
   */
  private activeResolves: string[] = [];
  /** 源脚本自己发起的原生请求 key -> 归属的解析请求 key（解析超时时要按归属中止） */
  private nativeOwner: Map<string, string> = new Map();
  /** 源脚本发起的原生请求 key -> 发起时的 loadGeneration（防止旧源迟到回调污染新源） */
  private httpGeneration: Map<string, number> = new Map();
  /** 最近一次音源请求的响应摘要（状态码/长度/片段），源脚本报错时一并展示，便于定位 */
  private lastResponseExcerpt: string = '';

  private logs: SourceLog[] = [];
  private logListener: ((log: SourceLog) => void) | null = null;
  private maxLogs: number = 300;

  // ------------------------------------------------------------ 生命周期

  /** 读取 rawfile 中的沙箱引擎代码，只需要调用一次 */
  prepare(context: common.Context): void {
    if (this.prepared) {
      return;
    }
    this.store.init(context);
    // 老版本导入时不去重，同一个源可能存了好几份，启动时清一次
    if (this.store.isReady()) {
      this.dedupeStored();
      // 音源路由记忆跟着存储一起初始化：顺带按「当前真实存在的源」校验一遍，
      // 用户删过的源不会再出现在尝试顺序里（见 SourceRouter.purge）
      const ids: string[] = [];
      for (const item of this.store.list()) {
        ids.push(item.id);
      }
      SourceRouter.getInstance().init(this.store, ids);
    }
    const decoder = util.TextDecoder.create('utf-8');
    const rm = context.resourceManager;
    this.utilsJs = decoder.decodeToString(rm.getRawFileContentSync('lx_utils.js'));
    this.preloadJs = decoder.decodeToString(rm.getRawFileContentSync('lx_preload.js'));
    this.sandboxAssetsMissing = this.utilsJs.length === 0 || this.preloadJs.length === 0;
    this.prepared = true;
    if (this.sandboxAssetsMissing) {
      this.pushLog('error', SANDBOX_UNAVAILABLE_MESSAGE);
    }
  }

  /** 由 SourceSandboxHost 调用，绑定 Web 控制器与桥对象 */
  attach(controller: webview.WebviewController, bridge: object): void {
    this.controller = controller;
    this.bridge = bridge;
  }

  /** 由 SourceSandboxHost 的 onPageEnd 调用 */
  onPageEnd(): void {
    this.pageReady = true;
    const waiters: (() => void)[] = this.pageWaiters;
    this.pageWaiters = [];
    for (const waiter of waiters) {
      waiter();
    }
  }

  isPrepared(): boolean {
    return this.prepared;
  }

  isAttached(): boolean {
    return this.controller !== null;
  }

  /** rawfile 读不到（预览器 mock）时为 true，表示沙箱不可用 */
  isSandboxAvailable(): boolean {
    return this.prepared && !this.sandboxAssetsMissing;
  }

  getStatus(): string {
    if (!this.prepared) {
      return '引擎未初始化';
    }
    if (this.controller === null) {
      return '沙箱未挂载（页面缺少 SourceSandboxHost）';
    }
    if (this.loadedSourceId.length === 0) {
      return '未加载音源';
    }
    return this.inited ? `已就绪：${this.loadedSourceId}` : `加载中/失败：${this.loadedSourceId}`;
  }

  isInited(): boolean {
    return this.inited;
  }

  getSupportedSources(): Record<string, SupportedSource> {
    return this.supported;
  }

  getLoadedSourceId(): string {
    return this.loadedSourceId;
  }

  getUpdateNotice(id: string): SourceUpdateNotice | null {
    const notice = this.updateNotices.get(id);
    return notice === undefined ? null : {
      id: notice.id, name: notice.name, log: notice.log, updateUrl: notice.updateUrl,
    };
  }

  clearUpdateNotice(id: string): void {
    this.updateNotices.delete(id);
  }

  private automaticUpdateListener: ((notice: SourceUpdateNotice) => void) | null = null;

  setAutomaticUpdateListener(listener: ((notice: SourceUpdateNotice) => void) | null): void {
    this.automaticUpdateListener = listener;
  }

  setUpdateNoticeListener(listener: ((notice: SourceUpdateNotice) => void) | null): void {
    this.updateNoticeListener = listener;
  }

  interruptInitializationForUpdate(id: string): boolean {
    if (this.loadedSourceId !== id || this.inited || this.initReject === null) {
      return false;
    }
    const reject = this.initReject;
    this.cancelInitWait();
    reject(new Error('SOURCE_UPDATE_REQUIRED: 音源等待更新，请更新后重新加载'));
    return true;
  }

  private assertLoadGeneration(generation: number): void {
    if (generation !== this.loadGeneration) {
      throw new Error('SOURCE_LOAD_SUPERSEDED: 音源加载已被新的加载替代');
    }
  }

  /**
   * 此刻是否有解析请求还在等沙箱回调
   *
   * 换源会重新注入脚本并把这次解析名下的请求一起中止（见 loadSource / abortNativesOf），
   * 所以「要不要换源」之前必须先问这一句：下载链路在播放正好起播时不该把它打断。
   */
  hasPendingResolve(): boolean {
    return this.activeResolves.length > 0 || this.loadingSource;
  }

  /** 沙箱内 lx.env 的取值。部分源脚本只在特定 env 下调用 lx.send('inited')。 */
  setSandboxEnv(env: string): void {
    this.sandboxEnv = env === 'desktop' ? 'desktop' : 'mobile';
  }

  getSandboxEnv(): string {
    return this.sandboxEnv;
  }

  // ------------------------------------------------------------ 导入 / 管理

  /** 导入源脚本正文 */
  importSource(script: string): SourceInfo {
    if (!this.prepared) {
      throw new Error('SourceEngine 未初始化，请先调用 prepare(context)');
    }
    if (script.length > MAX_SCRIPT_SIZE) {
      throw new Error('源脚本过大（超过 9MB）');
    }
    const info: SourceInfo = buildSourceInfo(script);
    // 同一个源（名字+版本+作者相同）重复导入时不再新增一条，改为覆盖更新，
    // 否则导入两次同一个链接就会在列表里堆出两条一模一样的音源。
    const duplicate: SourceInfo | null = this.findDuplicate(info);
    if (duplicate !== null) {
      const same: boolean = this.isSameScript(duplicate.id, script);
      const updated: SourceInfo = this.store.replace(duplicate.id, info, script);
      // 脚本换了内容等于换了一套后端：它上次声明支持哪些平台、在哪些平台成功过都作废
      if (!same) {
        SourceRouter.getInstance().forget([duplicate.id]);
      }
      this.pushLog('info', same
        ? `该音源已存在，跳过重复导入：${updated.name} [${updated.id}]`
        : `该音源已存在，已用新脚本覆盖更新：${updated.name} [${updated.id}]`);
      return updated;
    }
    this.store.add(info, script);
    this.pushLog('info', `导入音源成功：${info.name} [${info.id}]`);
    return info;
  }

  /** 列表里是否已有同名/同版本/同作者的源 */
  private findDuplicate(info: SourceInfo): SourceInfo | null {
    const key: string = sourceMetaKey(info);
    const list: SourceInfo[] = this.store.list();
    for (const item of list) {
      if (sourceMetaKey(item) === key) {
        return item;
      }
    }
    return null;
  }

  /** 旧脚本正文是否与本次导入的完全一致（一致则只是重复导入，不必覆盖） */
  private isSameScript(id: string, script: string): boolean {
    try {
      if (!this.store.hasScript(id)) {
        return false;
      }
      return this.store.getScript(id) === script;
    } catch (e) {
      return false;
    }
  }

  /**
   * 清理历史遗留的重复音源（早期版本导入时不去重，同一个源会存好几份）。
   * 按「名字+版本+作者」分组，每组只保留最早导入的那条，其余连脚本一起删掉。
   */
  private dedupeStored(): void {
    const list: SourceInfo[] = this.store.list();
    const kept: Record<string, string> = {};
    const remove: string[] = [];
    for (const item of list) {
      const key: string = sourceMetaKey(item);
      const existing: string | undefined = kept[key];
      if (existing === undefined) {
        kept[key] = item.id;
      } else {
        remove.push(item.id);
      }
    }
    if (remove.length === 0) {
      return;
    }
    this.store.remove(remove);
    this.pushLog('info', `已清理 ${remove.length} 条重复音源`);
  }

  /** 通过链接导入源脚本（对应洛雪的「导入在线源」） */
  async importFromUrl(url: string): Promise<SourceInfo> {
    if (!/^https?:\/\//.test(url)) {
      throw new Error('请输入以 http:// 或 https:// 开头的音源链接');
    }
    this.pushLog('info', `正在下载音源：${url}`);
    const script: string = await new Promise<string>((resolve, reject) => {
      lxRequest(url, { method: 'get', timeout: 20000, rawText: true }, (resp: LxResponse) => {
        const body = resp.body;
        resolve(typeof body === 'string' ? body : JSON.stringify(body));
      }, (message: string) => {
        reject(new Error(`下载音源失败：${message}`));
      });
    });
    return this.importSource(script);
  }

  /**
   * 已启用的音源（**播放/下载的候选集合**）
   *
   * 停用的源不在这里出现：换源候选来自这个方法（见 SourceFailover / DownloadFailover），
   * 所以「停用」就等于「不参与自动选源」，不用改编排逻辑一行。
   * 设置页要看全部（含停用的），用 listAllSources()。
   */
  listSources(): SourceInfo[] {
    const all: SourceInfo[] = this.store.list();
    const enabled: SourceInfo[] = [];
    for (const item of all) {
      if (item.disabled !== true) {
        enabled.push(item);
      }
    }
    return enabled;
  }

  /** 全部音源（含用户停用的），音源设置页用 */
  listAllSources(): SourceInfo[] {
    return this.store.list();
  }

  /**
   * 停用 / 启用一个音源
   *
   * 只改一个标记位：脚本、元信息、路由记忆全都保留。停用不动路由表（那是「在哪成功过」
   * 的客观记录），所以重新启用之后它原来的可信度还在，不用从头再观察一遍。
   */
  setSourceDisabled(id: string, disabled: boolean): SourceInfo[] {
    const changed: boolean = this.store.setDisabled(id, disabled);
    if (changed) {
      this.pushLog('info', `${disabled ? '已停用' : '已启用'}音源：${id}`);
    }
    return this.store.list();
  }

  /** 读一个音源的脚本正文（检查更新时用来和新脚本比对） */
  restoreSourceScriptSnapshot(id: string, script: string, info: SourceInfo): void {
    this.store.restore(id, info, script);
    SourceRouter.getInstance().forget([id]);
  }

  readSourceScript(id: string): string {
    try {
      return this.store.getScript(id);
    } catch (e) {
      return '';
    }
  }

  /**
   * 用一段新脚本**原地替换**一个已存在的音源（检查更新后「更新」用）
   *
   * 为什么不用 importSource：它的去重键是「名字+版本+作者」，新版本号一变就被当成
   * 另一个音源，于是列表里会同时留着旧版和新版 —— 用户还得自己删掉旧的那条。
   * 这里保持 id 不变（列表里就一条，路由记忆也按 id 索引），脚本正文与元信息换成新的。
   *
   * 路由记忆必须清掉：脚本换了内容等于换了一套后端，它上次声明支持哪些平台、
   * 在哪些平台成功过都不该继续沿用（与 importSource 覆盖更新时同一口径）。
   */
  replaceSourceScript(id: string, script: string): SourceInfo {
    if (!this.prepared) {
      throw new Error('SourceEngine 未初始化，请先调用 prepare(context)');
    }
    if (script.length > MAX_SCRIPT_SIZE) {
      throw new Error('源脚本过大（超过 9MB）');
    }
    const existing: SourceInfo | null = this.store.find(id);
    if (existing === null) {
      throw new Error(`音源不存在：${id}`);
    }
    const info: SourceInfo = buildSourceInfo(script);
    const updated: SourceInfo = this.store.replace(id, info, script);
    SourceRouter.getInstance().forget([id]);
    this.pushLog('info', `已更新音源：${updated.name} ${updated.version} [${id}]`);
    return updated;
  }

  // ------------------------------------------------------------ 自检结果

  /** 上一次「一键自检」的原始 JSON（见 SourceCheckup；读不到返回空串） */
  loadCheckupState(): string {
    return this.store.loadExtras();
  }

  saveCheckupState(json: string): void {
    this.store.saveExtras(json);
  }

  removeSource(id: string): SourceInfo[] {
    const remains: SourceInfo[] = this.store.remove([id]);
    // 删掉的正好是「上次加载的源」，把恢复记录一起清掉，免得下次启动去加载一个不存在的 id
    const active: ActiveSource | null = this.store.loadActive();
    if (active !== null && active.id === id) {
      this.store.clearActive();
    }
    // 路由记忆里也不该再留着它：否则下次挑歌还会先试一个已经删掉的源
    SourceRouter.getInstance().forget([id]);
    return remains;
  }

  /**
   * 启动后自动恢复上次加载的音源
   *
   * 以前每次重启都要去音源设置里重新点一次：加载的是哪个源只存在内存里。
   * 这里在沙箱页面就绪后调用（SourceSandboxHost.onPageEnd），只做一次；
   * 失败只记日志，用户仍可到音源设置里手动选择。
   */
  async restoreLastSource(): Promise<boolean> {
    if (this.restoreTried) {
      return false;
    }
    this.restoreTried = true;
    if (this.inited || !this.prepared || this.sandboxAssetsMissing) {
      return false;
    }
    const active: ActiveSource | null = this.store.loadActive();
    if (active === null || active.id === undefined || active.id.length === 0) {
      return false;
    }
    this.setSandboxEnv(active.env);
    this.restoring = true;
    try {
      await this.loadSource(active.id);
      this.pushLog('info', `已自动恢复上次的音源：${active.id}`);
      return true;
    } catch (e) {
      this.pushLog('warn', `自动恢复音源失败：${(e as Error).message}（可到音源设置里手动选择）`);
      return false;
    } finally {
      this.restoring = false;
    }
  }

  /** 正在自动恢复上次的音源 */
  isRestoring(): boolean {
    return this.restoring;
  }

  // ------------------------------------------------------------ 自检隔离（离线自检专用）

  /**
   * 把「当前音源」还原成离线自检之前的样子
   *
   * 为什么需要它：离线自检必须把示例源导入这个全局单例沙箱并初始化一遍，才能验证
   * 「导入 -> 初始化 -> 解析」整条链路。但示例源的 musicUrl 固定返回
   * https://example.com/test-audio.mp3，如果自检结束后就这么放着，示例源就成了
   * 「当前音源」——之后每次播放都 404；更麻烦的是 loadSource 成功时已经把
   * active_source.json 写成了示例源，重启后 restoreLastSource 恢复的还是它。
   * 所以自检结束必须把现场（已加载的源 + 沙箱环境 + 上次用的源记录）原样还原。
   *
   * @param snapshotId  自检前已加载的音源 id（空串 = 自检前没有加载任何音源）
   * @param snapshotEnv 自检前的沙箱环境（mobile / desktop）
   * @param expectedId  可选：这批自检「最后装进沙箱的源 id」。传了就多一道校验 ——
   *                    当前源既不是它就是快照源时，说明用户在自检期间自己换了源，
   *                    此时**不还原**（还原会把用户刚选好的源和 active_source.json 一起改回去）
   * @returns 是否还原成功；失败时也会把 active_source.json 改回去，避免重启又恢复示例源
   */
  async restoreSourceSnapshot(snapshotId: string, snapshotEnv: string,
    expectedId?: string): Promise<boolean> {
    const env: string = snapshotEnv === 'desktop' ? 'desktop' : 'mobile';
    const currentId: string = this.loadedSourceId;
    if (expectedId !== undefined && expectedId.length > 0
      && currentId.length > 0 && currentId !== expectedId && currentId !== snapshotId) {
      // 自检期间用户自己换了源：别把沙箱环境与 active_source.json 一起改回去
      this.pushLog('info', `自检结束：检测到音源已被切换为 ${currentId}，保留当前选择，不还原快照`);
      return false;
    }
    this.setSandboxEnv(env);
    if (snapshotId.length === 0) {
      // 自检前本来就没有音源：内存现场清空，并把「上次用的源」记录删掉。
      // 不删的话，下次启动会把示例源当成「上次用的源」自动加载回来，继续 404。
      if (this.engineInjected) {
        try {
          await this.callJs('if (typeof __lx_destroy__ === "function") { __lx_destroy__(); }');
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'destroy sandbox script for self-test failed: %{public}s', JSON.stringify(e));
        }
        this.engineInjected = false;
      }
      this.resetLoadedState();
      this.store.clearActive();
      this.pushLog('info', '自检结束：已清空音源现场（自检前未加载任何音源）');
      return true;
    }
    try {
      // 走原来的 loadSource：它会重新初始化沙箱，并在成功时把 active_source.json
      // 写回这个 id（见 loadSource 末尾），所以「当前音源」与「上次用的源」一起还原
      await this.loadSource(snapshotId);
      this.pushLog('info', `自检结束：已还原自检前的音源 ${snapshotId}`);
      return true;
    } catch (e) {
      if ((e as Error).message.includes('SOURCE_LOAD_SUPERSEDED')) {
        return false;
      }
      // 还原失败也不能让示例源留在 active_source.json 里：显式改回原 id，
      // 同时清掉内存状态，让播放侧按「音源未加载」报错，而不是拿一个初始化失败的
      // 源去解析（那会继续产出 404 地址）。
      this.store.saveActive(snapshotId, env);
      this.resetLoadedState();
      this.pushLog('warn',
        `自检结束：还原自检前的音源失败：${(e as Error).message}（已把上次用的源改回 ${snapshotId}，可手动重新加载）`);
      return false;
    }
  }

  /** 清掉内存里的「已加载」标记（不碰音源列表与 active_source.json） */
  private resetLoadedState(): void {
    this.cancelInitWait();
    this.abortHttpRequests();
    this.rejectPendingResolves('SOURCE_LOAD_SUPERSEDED: 音源已重置');
    this.loadingSource = false;
    this.inited = false;
    this.supported = {};
    this.loadedSourceId = '';
    this.scriptKey = '';
    this.lastScriptError = '';
    this.lastResponseExcerpt = '';
  }

  /**
   * 等音源初始化完成（正在自动恢复时用）。
   * 刚启动的那几秒源脚本还在沙箱里跑，这时候点播放不该直接报「音源未加载」。
   * 返回是否就绪；超时就返回 false，由调用方照常报错。
   */
  async whenInited(timeoutMs: number): Promise<boolean> {
    if (this.inited) {
      return true;
    }
    const deadline: number = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      await new Promise<void>((resolve) => {
        setTimeout(() => resolve(), 200);
      });
      if (this.inited) {
        return true;
      }
    }
    return this.inited;
  }

  // ------------------------------------------------------------ 加载源（初始化）

  /**
   * 在沙箱中加载并初始化一个音源。
   * 每次加载都会刷新沙箱页面，保证不同源脚本的全局上下文互不污染
   * （对应洛雪每次 loadScript 都会新建 QuickJSContext）。
   */
  async loadSource(id: string, timeoutMs?: number): Promise<Record<string, SupportedSource>> {
    const initTimeoutMs: number = (timeoutMs !== undefined && timeoutMs > 0) ? timeoutMs : INIT_TIMEOUT;
    const loadDeadline: number = Date.now() + initTimeoutMs;
    const generation: number = ++this.loadGeneration;
    this.loadingSource = true;
    const previousReject = this.initReject;
    this.cancelInitWait();
    if (previousReject !== null) {
      previousReject(new Error('SOURCE_LOAD_SUPERSEDED: 音源加载已被新的加载替代'));
    }
    const diagStarted: number = Date.now();
    const diagId: string = DiagnosticLog.getInstance().newId('source');
    DiagnosticLog.getInstance().event('info', 'source', 'loadSource.start', { 'correlationId': diagId, 'sourceId': id, 'loadGeneration': String(generation), 'sandboxEnv': this.sandboxEnv, 'timeoutMs': String(initTimeoutMs) });
    try {
    if (!this.prepared) {
      throw new Error('SourceEngine 未初始化，请先调用 prepare(context)');
    }
    const controller = this.controller;
    if (controller === null) {
      throw new Error('音源沙箱未挂载，请确认页面中存在 SourceSandboxHost');
    }
    const info: SourceInfo | null = this.store.find(id);
    if (info === null) {
      throw new Error(`音源不存在：${id}`);
    }
    if (this.sandboxAssetsMissing) {
      throw new Error(SANDBOX_UNAVAILABLE_MESSAGE);
    }
    DiagnosticLog.getInstance().event('info', 'source', 'loadSource.metadata', { 'correlationId': diagId, 'sourceId': id, 'metadata': JSON.stringify(info), 'loadGeneration': String(generation) });
    const script: string = this.store.getScript(id);

    this.inited = false;
    this.supported = {};
    this.lastScriptError = '';
    this.lastUpdateNotice = '';
    this.clearUpdateNotice(id);
    this.loadedSourceId = id;
    this.scriptKey = `lx_${Math.random().toString(36).substring(2)}_${Date.now()}`;
    this.pushLog('info', `开始加载音源：${info.name}`);

    // 1) 等待宿主页首次加载完成。之后不再 refresh：registerJavaScriptProxy 注册的对象
    //    要等页面下次 (re)load 才生效，频繁 reload 会让桥接状态变得不确定。
    await this.whenPageReady(Math.min(PAGE_READY_TIMEOUT, initTimeoutMs));
    this.assertLoadGeneration(generation);

    // 2) 确保桥接可用（必要时用「显式注册 + reload」兜底一次）
    await this.withDeadline(this.ensureBridge(), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);

    // 3) 页面内重置上一次的源脚本状态，再注入引擎
    this.abortHttpRequests();
    this.rejectPendingResolves('SOURCE_LOAD_SUPERSEDED: 音源已切换');
    if (this.engineInjected) {
      await this.withDeadline(this.callJs('if (typeof __lx_destroy__ === "function") { __lx_destroy__(); }'), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
    }
    await this.withDeadline(this.injectEngine(info, script), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
    this.engineInjected = true;

    // 4) 先挂 init 等待再执行脚本，避免脚本同步调用 lx.send('inited') 造成竞态
    const initPromise = new Promise<Record<string, SupportedSource>>((resolve, reject) => {
      this.initResolve = resolve;
      this.initReject = reject;
      this.initTimer = setTimeout(() => {
        this.initResolve = null;
        this.initReject = null;
        this.initTimer = 0;
        if (this.lastUpdateNotice.length > 0) {
          reject(new Error(`音源未完成初始化，脚本提示：${this.lastUpdateNotice}。请检查音源更新。`));
          return;
        }
        // 超时时把沙箱自检状态带上，否则「没 inited」无从判断是脚本没跑起来还是它自己没走到初始化
        this.readDebugState().then((state: SandboxDebugState) => {
          const scriptErr: string = this.lastScriptError.length > 0 ? `脚本抛出：${this.lastScriptError}。` : '';
          reject(new Error(
            `音源初始化超时：宿主未收到有效的初始化完成确认。${scriptErr}沙箱状态：${state.raw}`,
          ));
        }).catch(() => {
          reject(new Error(
            '音源初始化超时：宿主未收到有效的初始化完成确认。' +
            '可能原因：脚本报错（看日志）、脚本要求 lx.env 为 desktop（可切换兼容模式）、或脚本不是洛雪自定义源格式。',
          ));
        });
      }, initTimeoutMs);
    });

    // Observe early bridge rejection while script injection/debug awaits are pending.
    initPromise.catch(() => {});

    if (looksLikeEsm(script)) {
      this.cancelInitWait();
      throw new Error('源脚本是 ES Module（含顶层 import/export），本引擎只支持洛雪自定义源脚本（普通脚本）');
    }
    this.pushLog('info', `源脚本长度 ${script.length} 字符`);
    // 头部（元信息注释）与尾部（通常在这里 lx.send('inited')）最能说明脚本格式是否正常
    this.pushLog('info', `源脚本头部：${script.substring(0, 160)}`);
    this.pushLog('info', `源脚本尾部：${script.substring(script.length > 160 ? script.length - 160 : 0)}`);
    // IIFE 包裹：同一页面里多次加载不同源脚本时，各自作用域互不污染
    const wrapped: string =
      `try { (function () {\n${script}\n})(); } catch (e) {
      lxBridge.postMessage('scriptError', JSON.stringify({ message: String((e && e.message) || e) })); }`;
    const scriptResult: string = await this.withDeadline(this.runJs(wrapped), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
    // scriptError 是异步回传的，等一下再判断，否则拿不到脚本抛出的原始错误
    await this.delay(150);
    this.assertLoadGeneration(generation);
    if (isScriptErrorResult(scriptResult)) {
      this.cancelInitWait();
      throw new Error(`源脚本执行失败：${scriptResult.substring(0, 300)}`);
    }
    if (scriptResult.length > 0 && scriptResult !== 'null' && scriptResult !== 'undefined') {
      // 脚本「返回了个值」本身说明不了什么：IIFE 的完成值、最后一句表达式的值都会落到这里，
      // 大多数正常音源都会带一个。脚本到底跑没跑起来，紧接着的 readDebugState 才说了算。
      this.pushLog('log', `源脚本执行返回：${scriptResult.substring(0, 300)}`, false,
        `源脚本执行返回：${scriptResult}`);
    }
    // ArkWeb 的 runJavaScript 在脚本执行失败时返回 null（不是 reject），
    // 所以不能只看返回值，必须问沙箱「脚本跑到哪一步了」。
    let state: SandboxDebugState = await this.withDeadline(this.readDebugState(), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
    if (!state.hasHandler) {
      this.pushLog('warn', `源脚本未注册 request 处理器（${state.raw}），改用 ArrayBuffer 注入重试`);
      await this.withDeadline(this.callJs('if (typeof __lx_destroy__ === "function") { __lx_destroy__(); }'), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
      await this.withDeadline(this.injectEngine(info, script), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
      await this.withDeadline(this.runJsBuffer(wrapped), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
      await this.delay(150);
    this.assertLoadGeneration(generation);
      state = await this.withDeadline(this.readDebugState(), loadDeadline, '音源初始化');
    this.assertLoadGeneration(generation);
      if (!state.hasHandler) {
        this.cancelInitWait();
        const scriptErr: string = this.lastScriptError.length > 0 ? `脚本抛出：${this.lastScriptError}。` : '';
        throw new Error(
          `源脚本执行后仍未注册 request 处理器（脚本可能不是洛雪自定义源格式，或自身校验未通过）。` +
          `${scriptErr}脚本长度 ${script.length}，沙箱状态 ${state.raw}`,
        );
      }
      this.pushLog('info', '改用 ArrayBuffer 注入后脚本成功注册 request 处理器');
    }
    const sources: Record<string, SupportedSource> = await initPromise;
    this.assertLoadGeneration(generation);
    // 记下这个源声明支持哪些平台、每个平台声明了哪些音质档：
    // 「按音质选源」靠它（用户选了母带，就优先找声明了母带的源），
    // 也用于「别的源失败时知道还有谁可以顶上」（见 SourceRouter）
    const qualitysOf: Record<string, string[]> = {};
    const keys: string[] = Object.keys(sources);
    for (const key of keys) {
      if (sources[key].actions.includes('musicUrl')) {
        qualitysOf[key] = sources[key].qualitys;
      }
    }
    SourceRouter.getInstance().recordCapability(id, info.name, qualitysOf);
    // 记住「这次用的是哪个源」：下次启动自动加载（见 restoreLastSource）
    this.store.saveActive(id, this.sandboxEnv);
    return sources;

    } catch (diagError) {
      if (generation === this.loadGeneration) {
        this.cancelInitWait();
      }
      DiagnosticLog.getInstance().event('error', 'source', 'loadSource.error', { 'correlationId': diagId, 'sourceId': id, 'loadGeneration': String(generation), 'message': (diagError as Error).message, 'stack': (diagError as Error).stack || '', 'elapsedMs': String(Date.now() - diagStarted) });
      throw diagError as Error;
    } finally {
      if (generation === this.loadGeneration) {
        this.loadingSource = false;
      }
      DiagnosticLog.getInstance().event('info', 'source', 'loadSource.finish', { 'correlationId': diagId, 'elapsedMs': String(Date.now() - diagStarted) });
    }
  }

  private delay(ms: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      setTimeout(() => resolve(), ms);
    });
  }

  private withDeadline<T>(task: Promise<T>, deadline: number, label: string): Promise<T> {
    const remaining: number = deadline - Date.now();
    if (remaining <= 0) {
      return Promise.reject(new Error(`${label}超时`));
    }
    return new Promise<T>((resolve, reject) => {
      let settled: boolean = false;
      const timer: number = setTimeout(() => {
        if (!settled) {
          settled = true;
          reject(new Error(`${label}超时`));
        }
      }, remaining);
      task.then((value: T) => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          resolve(value);
        }
      }).catch((err: Error) => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          reject(err);
        }
      });
    });
  }

  /** 取消 init 等待（在抛错前调用，避免留下未处理的 promise 拒绝） */
  private cancelInitWait(): void {
    this.initResolve = null;
    this.initReject = null;
    if (this.initTimer !== 0) {
      clearTimeout(this.initTimer);
      this.initTimer = 0;
    }
  }

  /** 询问沙箱：脚本注册 handler 了吗、send 过哪些事件、发过几次请求 */
  private async readDebugState(): Promise<SandboxDebugState> {
    const fallback: SandboxDebugState = {
      hasHandler: false,
      inited: false,
      sendCalls: [],
      requestCount: 0,
      scriptLength: 0,
      env: '',
      raw: '(无法读取沙箱状态)',
    };
    let text: string = '';
    try {
      const result: string =
        await this.runJs('(typeof __lx_debug_state__ === \'function\') ? __lx_debug_state__() : \'\'');
      text = unwrapJsonString(result);
    } catch (e) {
      return fallback;
    }
    if (text.length === 0) {
      return fallback;
    }
    try {
      const rec = JSON.parse(text) as Record<string, Object>;
      const sendCalls: string[] = [];
      const rawCalls = rec['sendCalls'];
      if (Array.isArray(rawCalls)) {
        for (const item of rawCalls as Object[]) {
          sendCalls.push(typeof item === 'string' ? item as string : JSON.stringify(item));
        }
      }
      return {
        hasHandler: debugBool(rec['hasHandler']),
        inited: debugBool(rec['inited']),
        sendCalls: sendCalls,
        requestCount: debugNumber(rec['requestCount']),
        scriptLength: debugNumber(rec['scriptLength']),
        env: debugString(rec['env']),
        raw: text,
      };
    } catch (e) {
      return fallback;
    }
  }

  /** 注入引擎：bootstrap(元信息) -> 工具库 -> preload(lx API) */
  private async injectEngine(info: SourceInfo, script: string): Promise<void> {
    const boot: LxBootstrap = {
      key: this.scriptKey,
      rawScript: script,
      env: this.sandboxEnv,
      meta: {
        name: info.name,
        description: info.description,
        version: info.version,
        author: info.author,
        homepage: info.homepage,
        updateUrl: info.updateUrl ?? '',
      },
    };
    await this.callJs(`window.__lx_bootstrap__ = ${JSON.stringify(boot)};`);
    await this.callJs(this.utilsJs);
    await this.callJs(this.preloadJs);
  }

  /**
   * 确保沙箱桥接可用。
   * 首次：Web 组件属性注册的代理应已随初始页面注入，直接探针即可。
   * 兜底：按官方建议「显式 registerJavaScriptProxy + reload」再注册一次并重试。
   */
  private async ensureBridge(): Promise<void> {
    if (this.bridgeReady) {
      return;
    }
    try {
      await this.probeBridge();
      this.bridgeReady = true;
      return;
    } catch (e) {
      this.pushLog('warn', `桥接自检未通过（${(e as Error).message}），尝试显式注册 + reload`);
    }
    const controller = this.controller;
    const bridge = this.bridge;
    if (controller === null || bridge === null) {
      throw new Error('沙箱桥接未就绪：缺少 WebviewController 或桥对象');
    }
    // 同一方法同时登记在 methodList 与 asyncMethodList 时，ArkWeb 按异步方法处理
    controller.registerJavaScriptProxy(bridge, 'lxBridge', ['postMessage'], ['postMessage']);
    this.pageReady = false;
    controller.refresh();
    await this.whenPageReady(PAGE_READY_TIMEOUT);
    await this.probeBridge();
    this.bridgeReady = true;
    this.pushLog('info', '桥接在显式注册并 reload 后可用');
  }

  /**
   * 桥接自检：ArkTS -> 沙箱（runJavaScript 检查 lxBridge） -> ArkTS（收到 probe）。
   * 用计数判断而不是「先挂 waiter 再发」，这样同步送达与异步送达都能正确识别。
   */
  private async probeBridge(): Promise<void> {
    const before: number = this.probeCount;
    const probeJs: string =
      '(function(){ if (typeof lxBridge === \'undefined\' || typeof lxBridge.postMessage !== \'function\') return \'BRIDGE_MISSING\'; lxBridge.postMessage(\'probe\', \'{}\'); return \'PROBE_SENT\'; })()';
    const result: string = await this.runJs(probeJs);
    if (result.includes('BRIDGE_MISSING')) {
      throw new Error('window.lxBridge.postMessage 未注入（javaScriptProxy 注册失败）');
    }
    if (!result.includes('PROBE_SENT')) {
      throw new Error(`桥接探针返回了意外结果 ${result.substring(0, 200)}`);
    }
    if (this.probeCount > before) {
      return;
    }
    await new Promise<void>((resolve, reject) => {
      const timer: number = setTimeout(() => {
        this.bridgeProbeResolve = null;
        reject(new Error('lxBridge 消息无法送达宿主'));
      }, 3000);
      this.bridgeProbeResolve = () => {
        clearTimeout(timer);
        this.bridgeProbeResolve = null;
        resolve();
      };
    });
  }

  // ------------------------------------------------------------ 取播放链接（核心）

  /**
   * 根据源规则解析指定音乐的播放链接。
   *
   * @param musicInfoJson 洛雪旧版 musicInfo 的 JSON 文本（与源脚本 request.info.musicInfo 一致）
   * @param quality       目标音质
   * @param source        平台 id（kw/kg/tx/wy/mg），需与 musicInfoJson.source 一致
   * @param timeoutMs     本次解析最多等多久（毫秒，缺省 60s）。多音源切换时由调用方给一个短预算：
   *                      一个源卡住不能把整个换源链路一起拖死，超时后会把这次解析名下的
   *                      原生请求一并中止（见 abortNativesOf）。
   */
  async getMusicUrl(musicInfoJson: string, quality: LxQuality, source: string, timeoutMs?: number, parentId: string = ''): Promise<string> {
    const diagnosticSourceId: string = this.loadedSourceId;
    const diagnosticGeneration: number = this.loadGeneration;
    const diagStarted: number = Date.now();
    const diagId: string = DiagnosticLog.getInstance().newId('source');
    DiagnosticLog.getInstance().event('info', 'source', 'getMusicUrl.start', { 'correlationId': diagId, 'parentId': parentId, 'sourceId': diagnosticSourceId, 'platform': source, 'quality': quality, 'musicInfoJson': musicInfoJson, 'timeoutMs': String(timeoutMs || REQUEST_TIMEOUT), 'loadGeneration': String(diagnosticGeneration) });
    try {
    if (!this.inited) {
      throw new Error('音源未加载或初始化失败，请先调用 loadSource()');
    }
    const supportedSource = this.findSupported(source);
    if (supportedSource === undefined) {
      throw new Error(`当前音源不支持平台：${source}（支持：${Object.keys(this.supported).join(', ')}）`);
    }
    if (!supportedSource.actions.includes('musicUrl')) {
      throw new Error(`当前音源的 ${source} 未实现 musicUrl`);
    }
    const requestKey = `req_${this.requestSeq++}_${Math.random().toString(36).substring(2)}`;
    DiagnosticLog.getInstance().event('info', 'source', 'bridge.resolve', { 'correlationId': diagId, 'bridgeRequestId': requestKey, 'parentId': parentId });
    const payload: string =
      `{"requestKey":${JSON.stringify(requestKey)},"data":{"source":${JSON.stringify(source)},"action":"musicUrl","info":{"type":${JSON.stringify(quality)},"musicInfo":${musicInfoJson}}}}`;
    const started: number = Date.now();
    this.lastResponseExcerpt = '';
    let resultJson: string;
    try {
      resultJson = await this.sendToSandbox(requestKey, payload, timeoutMs);
    } catch (e) {
      DiagnosticLog.getInstance().event('warn', 'source', 'operation.failure', { 'correlationId': diagId, 'reason': 'caught_error', 'elapsedMs': String(Date.now() - diagStarted) });
      // 源脚本报的错（如「unknow error」）往往只是它对响应的解读，
      // 把最近一次真实响应的状态码/长度/片段带上，才能判断是接口报错还是响应格式变了。
      const message: string = (e as Error).message;
      const extra: string = this.lastResponseExcerpt.length > 0
        ? `；最近一次音源请求响应：${this.lastResponseExcerpt}` : '';
      // 先归类（人机验证 / 卡密 / 403 → 指到「换音源或填卡密」），认不出的原样带出
      throw new Error(describeSourceFailure(message) + extra);
    }
    let url: string = '';
    try {
      const result = JSON.parse(resultJson) as BridgeResult;
      url = result.data.url !== undefined ? result.data.url : '';
    } catch (e) {
      DiagnosticLog.getInstance().event('warn', 'source', 'operation.failure', { 'correlationId': diagId, 'reason': 'caught_error', 'elapsedMs': String(Date.now() - diagStarted) });
      url = '';
    }
    if (url.length === 0) {
      throw new Error('音源未返回播放链接');
    }
    DiagnosticLog.getInstance().event('info', 'source', 'getMusicUrl.success', { 'correlationId': diagId, 'parentId': parentId, 'bridgeRequestId': requestKey, 'sourceId': diagnosticSourceId, 'platform': source, 'quality': quality, 'url': url });
    this.pushLog('info', `解析播放链接成功（${Date.now() - started}ms）：${url}`);
    return url;

    } catch (diagError) {
      DiagnosticLog.getInstance().event('error', 'source', 'getMusicUrl.error', { 'correlationId': diagId, 'message': (diagError as Error).message, 'stack': (diagError as Error).stack || '', 'sourceId': diagnosticSourceId, 'platform': source, 'elapsedMs': String(Date.now() - diagStarted) });
      throw diagError as Error;
    } finally {
      DiagnosticLog.getInstance().event('info', 'source', 'getMusicUrl.finish', { 'correlationId': diagId, 'elapsedMs': String(Date.now() - diagStarted) });
    }
  }

  /** 取歌词（源脚本实现 lyric 时可用），返回 result.data 的 JSON 文本 */
  async getLyric(musicInfoJson: string, source: string): Promise<string> {
    const diagStarted: number = Date.now();
    const diagId: string = DiagnosticLog.getInstance().newId('source');
    DiagnosticLog.getInstance().event('info', 'source', 'getLyric.start', { 'correlationId': diagId });
    try {
    if (!this.inited) {
      throw new Error('音源未加载或初始化失败，请先调用 loadSource()');
    }
    const requestKey = `req_${this.requestSeq++}_${Math.random().toString(36).substring(2)}`;
    const payload: string =
      `{"requestKey":${JSON.stringify(requestKey)},"data":{"source":${JSON.stringify(source)},"action":"lyric","info":{"musicInfo":${musicInfoJson}}}}`;
    return this.sendToSandbox(requestKey, payload);

    } catch (diagError) {
      DiagnosticLog.getInstance().event('error', 'source', 'getLyric.error', { 'correlationId': diagId, 'elapsedMs': String(Date.now() - diagStarted) });
      throw diagError as Error;
    } finally {
      DiagnosticLog.getInstance().event('info', 'source', 'getLyric.finish', { 'correlationId': diagId, 'elapsedMs': String(Date.now() - diagStarted) });
    }
  }

  /**
   * 取封面（源脚本实现 pic 时可用）。
   * pic 的 result.data 是裸字符串（见 lx_preload.js 的 handleRequest），不是对象。
   */
  async getPic(musicInfoJson: string, source: string): Promise<string> {
    const diagStarted: number = Date.now();
    const diagId: string = DiagnosticLog.getInstance().newId('source');
    DiagnosticLog.getInstance().event('info', 'source', 'getPic.start', { 'correlationId': diagId });
    try {
    if (!this.inited) {
      throw new Error('音源未加载或初始化失败，请先调用 loadSource()');
    }
    const requestKey = `req_${this.requestSeq++}_${Math.random().toString(36).substring(2)}`;
    const payload: string =
      `{"requestKey":${JSON.stringify(requestKey)},"data":{"source":${JSON.stringify(source)},"action":"pic","info":{"musicInfo":${musicInfoJson}}}}`;
    const resultJson: string = await this.sendToSandbox(requestKey, payload);
    try {
      const result = JSON.parse(resultJson) as BridgePicResultData;
      return typeof result.data === 'string' ? result.data as string : '';
    } catch (e) {
      DiagnosticLog.getInstance().event('warn', 'source', 'operation.failure', { 'correlationId': diagId, 'reason': 'caught_error', 'elapsedMs': String(Date.now() - diagStarted) });
      return '';
    }

    } catch (diagError) {
      DiagnosticLog.getInstance().event('error', 'source', 'getPic.error', { 'correlationId': diagId, 'elapsedMs': String(Date.now() - diagStarted) });
      throw diagError as Error;
    } finally {
      DiagnosticLog.getInstance().event('info', 'source', 'getPic.finish', { 'correlationId': diagId, 'elapsedMs': String(Date.now() - diagStarted) });
    }
  }

  /** 该平台的源脚本是否声明了某个 action（pic / lyric / musicUrl） */
  supportsAction(source: string, action: string): boolean {
    const supportedSource: SupportedSource | undefined = this.findSupported(source);
    return supportedSource !== undefined && supportedSource.actions.includes(action);
  }

  private findSupported(source: string): SupportedSource | undefined {
    const keys: string[] = Object.keys(this.supported);
    for (const key of keys) {
      if (key === source) {
        return this.supported[key];
      }
    }
    return undefined;
  }

  /**
   * 把一次 request action 投递给沙箱里的源脚本，等待它按源规则解析完成。
   * resolve 值为 BridgeResult 的 JSON 文本（即 {source, action, data}）。
   */
  private sendToSandbox(requestKey: string, payload: string, timeoutMs?: number): Promise<string> {
    const budget: number = (timeoutMs !== undefined && timeoutMs > 0) ? timeoutMs : REQUEST_TIMEOUT;
    return new Promise<string>((resolve, reject) => {
      const timer: number = setTimeout(() => {
        this.pending.delete(requestKey);
        this.finishResolve(requestKey);
        // 这次解析已经不等了：把它名下的原生请求一起中止，别让它继续占着网络、
        // 也别让迟到的回调在换源之后回灌到新沙箱里
        this.abortNativesOf(requestKey);
        if (this.activeResolves.length === 0) {
          const orphanKeys: string[] = [];
          this.httpGeneration.forEach((gen: number, key: string) => {
            if (gen === this.loadGeneration) {
              orphanKeys.push(key);
            }
          });
          for (const key of orphanKeys) {
            const handle: LxRequestHandle | undefined = this.httpRequests.get(key);
            this.httpGeneration.delete(key);
            this.nativeOwner.delete(key);
            if (handle !== undefined) {
              this.httpRequests.delete(key);
              handle.abort();
            }
          }
        }
        reject(new Error(`音源响应超时（${Math.round(budget / 1000)} 秒）`));
      }, budget);
      this.pending.set(requestKey, { resolve: resolve, reject: reject, timer: timer });
      this.activeResolves.push(requestKey);
      const js: string =
        `window.__lx_native__(${JSON.stringify(this.scriptKey)}, 'request', ${JSON.stringify(payload)});`;
      this.callJs(js).catch((err: Error) => {
        const target = this.pending.get(requestKey);
        if (target === undefined) {
          return;
        }
        this.pending.delete(requestKey);
        this.finishResolve(requestKey);
        clearTimeout(target.timer);
        target.reject(new Error(`调用音源失败：${err.message}`));
      });
    });
  }

  /** 一次解析结束（成功 / 失败 / 超时）时把它从「进行中」列表里摘掉 */
  private finishResolve(requestKey: string): void {
    const index: number = this.activeResolves.indexOf(requestKey);
    if (index >= 0) {
      this.activeResolves.splice(index, 1);
    }
  }

  /** 中止某次解析名下的原生请求（解析超时 / 换源时调用） */
  private abortNativesOf(resolveKey: string): void {
    const owned: string[] = [];
    this.nativeOwner.forEach((owner: string, nativeKey: string) => {
      if (owner === resolveKey) {
        owned.push(nativeKey);
      }
    });
    for (const nativeKey of owned) {
      const handle: LxRequestHandle | undefined = this.httpRequests.get(nativeKey);
      this.nativeOwner.delete(nativeKey);
      if (handle !== undefined) {
        this.httpRequests.delete(nativeKey);
        handle.abort();
      }
    }
  }

  /**
   * 源脚本里的 lx.request 会带着 requestKey 回调到宿主，这里用 LxHttp 发起真实请求，
   * 拿到响应后再回灌沙箱的 requestQueue（对应洛雪的原生网络代理）。
   * 少了这一步，任何走 lx.request 的音源都不会有回调，表现为「音源响应超时」。
   */
  private handleNativeRequest(dataJson: string): void {
    let data: NativeRequestMessage;
    try {
      data = JSON.parse(dataJson) as NativeRequestMessage;
    } catch (e) {
      return;
    }
    const requestKey: string = data.requestKey !== undefined ? data.requestKey : '';
    const url: string = data.url !== undefined ? data.url : '';
    if (requestKey.length === 0 || url.length === 0) {
      return;
    }
    // No async ownership token exists in the user-script bridge. Never infer ownership
    // from activeResolves: cancelling another concurrent resolve would abort this request.
    // Unknown requests finish at their own HTTP deadline or explicit native cancellation.
    // Arbitrary user scripts can resume after await; activeResolves is not an async context.
    // Report candidates explicitly instead of claiming that the most recent request is the parent.
    DiagnosticLog.getInstance().event('info', 'source', 'bridge.http', {
      'correlationId': requestKey, 'bridgeRequestId': requestKey,
      'sourceId': this.loadedSourceId, 'loadGeneration': String(this.loadGeneration), 'url': url, 'parentCandidates': this.activeResolves.join(','), 'association': 'unknown_async_context'
    });
    const options: LxRequestOptions = {};
    const raw: NativeRequestOptions | undefined = data.options;
    if (raw !== undefined) {
      if (raw.method !== undefined) {
        options.method = raw.method;
      }
      if (raw.headers !== undefined) {
        options.headers = raw.headers;
      }
      if (raw.body !== undefined) {
        options.body = raw.body;
      }
      if (raw.form !== undefined) {
        options.form = raw.form;
      }
      if (raw.formData !== undefined) {
        options.formData = raw.formData;
      }
      if (raw.timeout !== undefined) {
        options.timeout = raw.timeout;
      }
      if (raw.binary !== undefined) {
        options.binary = raw.binary === true;
      }
    }
    this.pushLog('log', `音源请求：${options.method !== undefined ? options.method : 'get'} ${url}`);
    const reqGen: number = this.loadGeneration;
    this.httpGeneration.set(requestKey, reqGen);
    const handle: LxRequestHandle = lxRequest(url, options, (resp: LxResponse) => {
      this.httpRequests.delete(requestKey);
      this.nativeOwner.delete(requestKey);
      this.httpGeneration.delete(requestKey);
      if (reqGen !== this.loadGeneration) {
        return;
      }
      const digest: ResponseDigest = this.describeResponse(resp);
      this.lastResponseExcerpt = digest.summary;
      // 摘要进面板（观感不变），原文随这条日志一起存下来，点开详情才看全文
      this.pushLog(resp.ok ? 'info' : 'warn', `音源请求响应：${digest.summary}`, false,
        `音源请求响应：${digest.full}`);
      const body: NativeResponseBody = {
        statusCode: resp.statusCode,
        statusMessage: resp.statusMessage,
        headers: resp.headers,
        body: resp.body,
      };
      const envelope: NativeResponseMessage = {
        requestKey: requestKey,
        error: null,
        response: body,
      };
      this.postResponseToSandbox(envelope);
    }, (message: string) => {
      this.httpRequests.delete(requestKey);
      this.nativeOwner.delete(requestKey);
      this.httpGeneration.delete(requestKey);
      if (reqGen !== this.loadGeneration) {
        return;
      }
      const friendly: string = describeNetworkError(message, url);
      this.lastResponseExcerpt = `请求失败(${url})：${friendly}`;
      this.pushLog('warn', `音源请求失败（${url}）：${friendly}`);
      const envelope: NativeResponseMessage = {
        requestKey: requestKey,
        error: message,
        response: null,
      };
      this.postResponseToSandbox(envelope);
    }, requestKey);
    this.httpRequests.set(requestKey, handle);
  }

  /**
   * 把响应拆成「面板摘要」和「完整原文」两段
   *
   * 摘要是给日志面板那一行用的：状态码 + 正文长度 + 前 200 字符。源脚本的 handler
   * 只看 body 里的字段，一旦它报「unknow error」这类自己的错，只有这行摘要能说明
   * 服务端到底回了什么（HTML 错误页 / 空 body / 字段改名）。
   *
   * 但 200 字符常常正好差在出错字段上（用户报的就是这个），所以原文另存一份 ——
   * 面板照旧显示裁剪版，点开「日志详情」才看全文（见 LxTypes 的 SourceLog.full）。
   */
  private describeResponse(resp: LxResponse): ResponseDigest {
    const raw: string | Object | number[] = resp.body;
    let text: string;
    if (typeof raw === 'string') {
      text = raw as string;
    } else if (Array.isArray(raw)) {
      text = `[binary ${(raw as number[]).length} bytes]`;
    } else {
      text = JSON.stringify(raw);
    }
    // 原文不压单行：JSON 错误体的缩进/换行本身就是线索，详情页能滚动，不必迁就一行
    const full: string = `HTTP ${resp.statusCode}, body(${text.length})：\n${text}`;
    const clipped: string = text.length > 200 ? `${text.substring(0, 200)}…` : text;
    // 压成单行：状态栏只有一行，HTML 错误页里的换行会让提示被截断得毫无信息
    const oneLine: string = clipped.split('\r').join(' ').split('\n').join(' ').split('\t').join(' ').trim();
    const summary: string = `HTTP ${resp.statusCode}, body(${text.length})=${oneLine}`;
    return { summary: summary, full: full };
  }

  /** 源脚本取消请求（lx.request 返回的 cancel / 请求超时） */
  private handleCancelRequest(dataJson: string): void {
    let requestKey: string = dataJson;
    try {
      const parsed = JSON.parse(dataJson) as Record<string, Object>;
      if (parsed !== null && typeof parsed === 'object' && typeof parsed['requestKey'] === 'string') {
        requestKey = parsed['requestKey'] as string;
      } else if (typeof parsed === 'string') {
        requestKey = parsed as string;
      }
    } catch (e) {
      if (requestKey.length >= 2 && requestKey.charAt(0) === '"' && requestKey.charAt(requestKey.length - 1) === '"') {
        requestKey = requestKey.substring(1, requestKey.length - 1);
      }
    }
    const handle: LxRequestHandle | undefined = this.httpRequests.get(requestKey);
    if (handle !== undefined) {
      this.httpRequests.delete(requestKey);
      this.httpGeneration.delete(requestKey);
      handle.abort();
    }
  }

  /** 把网络响应回灌沙箱（对应洛雪原生侧把结果写回 QuickJS 的 response 通道） */
  private postResponseToSandbox(envelope: NativeResponseMessage): void {
    if (this.controller === null) {
      return;
    }
    const payload: string = JSON.stringify(envelope);
    const js: string =
      `window.__lx_native__(${JSON.stringify(this.scriptKey)}, 'response', ${JSON.stringify(payload)});`;
    this.callJs(js).catch((err: Error) => {
      this.pushLog('error', `回灌网络响应失败：${err.message}`);
    });
  }

  /** 中断所有宿主代理中的请求（换源 / 销毁时调用，避免旧源的回调回灌到新沙箱） */
  private abortHttpRequests(): void {
    for (const handle of this.httpRequests.values()) {
      handle.abort();
    }
    this.httpRequests.clear();
    // 归属表与「进行中的解析」一起清：换源之后旧的 requestKey 再也不会被回灌，
    // 留着这些键只会让 abortNativesOf 去查一堆早已不存在的句柄
    this.nativeOwner.clear();
    this.httpGeneration.clear();
    this.activeResolves = [];
  }

  /** 换源或销毁时立即 reject 挂起的解析请求，避免僵尸 Promise 长期挂起 */
  private rejectPendingResolves(reason: string): void {
    this.pending.forEach((target: PendingResponse) => {
      clearTimeout(target.timer);
      target.reject(new Error(reason));
    });
    this.pending.clear();
    this.activeResolves = [];
  }

  // ------------------------------------------------------------ 沙箱消息处理

  private isCurrentScriptMessage(dataJson: string): boolean {
    try {
      const envelope = JSON.parse(dataJson) as Record<string, Object>;
      if (envelope !== null && typeof envelope === 'object' && typeof envelope['scriptKey'] === 'string') {
        return envelope['scriptKey'] === this.scriptKey;
      }
    } catch (e) {
      // ignore non-JSON payloads
    }
    return true;
  }

  /** 由 LxBridge（javaScriptProxy）回调 */
  handleBridgeMessage(action: string, dataJson: string): void {
    switch (action) {
      case 'probe': {
        this.probeCount++;
        const resolve = this.bridgeProbeResolve;
        if (resolve !== null) {
          resolve();
        }
        break;
      }
      case 'init': {
        try {
          const envelope = JSON.parse(dataJson) as Record<string, string>;
          if (envelope.scriptKey !== this.scriptKey) return;
        } catch (e) { return; }
        this.handleInit(dataJson);
        break;
      }
      case 'request':
        if (!this.isCurrentScriptMessage(dataJson)) { return; }
        this.handleNativeRequest(dataJson);
        break;
      case 'cancelRequest':
        if (!this.isCurrentScriptMessage(dataJson)) { return; }
        this.handleCancelRequest(dataJson);
        break;
      case 'response':
        if (!this.isCurrentScriptMessage(dataJson)) { return; }
        this.handleResponse(dataJson);
        break;
      case 'log':
        this.handleLog(dataJson);
        break;
      case 'scriptError':
        if (!this.isCurrentScriptMessage(dataJson)) { return; }
        this.handleScriptError(dataJson);
        break;
      case 'showUpdateAlert':
        if (!this.isCurrentScriptMessage(dataJson)) { return; }
        this.handleUpdateAlert(dataJson);
        break;
      default:
        break;
    }
  }

  private handleInit(dataJson: string): void {
    let data: BridgeInitData;
    try {
      data = JSON.parse(dataJson) as BridgeInitData;
    } catch (e) {
      return;
    }
    const resolve = this.initResolve;
    const reject = this.initReject;
    this.initResolve = null;
    this.initReject = null;
    if (this.initTimer !== 0) {
      clearTimeout(this.initTimer);
      this.initTimer = 0;
    }
    if (resolve === null || reject === null) {
      return;
    }
    if (data.status && data.info !== null && data.info !== undefined) {
      if (!data.info.sources || typeof data.info.sources !== 'object' ||
        Object.keys(data.info.sources).some((platform: string) => {
          const source = data.info!.sources[platform];
          return !source || !Array.isArray(source.actions) || !Array.isArray(source.qualitys);
        })) {
        this.inited = false;
        reject(new Error('音源初始化声明格式错误'));
        return;
      }
      this.supported = data.info.sources;
      this.inited = true;
      this.pushLog('info', `音源初始化成功，支持平台：${Object.keys(this.supported).join(', ')}`);
      // 每个平台声明了哪些音质档：拓展音质「选不中」时，第一个要看的就是这一行
      // （沙箱会把音源声明与本工程的宿主白名单取交集，交集为空的表现就是「没有更高档」）
      const platforms: string[] = Object.keys(this.supported);
      const parts: string[] = [];
      for (const platform of platforms) {
        parts.push(`${platform}=${this.supported[platform].qualitys.join('/')}`);
      }
      this.pushLog('log', `音源声明的音质档：${parts.join('  ')}`);
      resolve(data.info.sources);
    } else {
      this.inited = false;
      const message: string = data.errorMessage !== undefined ? data.errorMessage : '音源初始化失败';
      this.pushLog('error', message);
      reject(new Error(message));
    }
  }

  private handleResponse(dataJson: string): void {
    let data: BridgeResponseData;
    try {
      data = JSON.parse(dataJson) as BridgeResponseData;
    } catch (e) {
      return;
    }
    const target = this.pending.get(data.requestKey);
    if (target === undefined) {
      return;
    }
    this.pending.delete(data.requestKey);
    this.finishResolve(data.requestKey);
    clearTimeout(target.timer);
    if (!data.status) {
      target.reject(new Error(data.errorMessage !== undefined ? data.errorMessage : '音源解析失败'));
      return;
    }
    const result = data.result;
    if (result === undefined) {
      target.reject(new Error('音源返回为空'));
      return;
    }
    target.resolve(JSON.stringify(result));
  }

  private handleLog(dataJson: string): void {
    try {
      const data = JSON.parse(dataJson) as LogData;
      const type: string = data.type !== undefined ? data.type : 'log';
      const message: string = data.log !== undefined ? data.log : '';
      this.pushLog(type, message);
    } catch (e) {
      // ignore
    }
  }

  private handleScriptError(dataJson: string): void {
    let message: string = '源脚本运行异常';
    try {
      const data = JSON.parse(dataJson) as ScriptErrorData;
      if (data.message !== undefined) {
        message = data.message;
      }
    } catch (e) {
      // ignore
    }
    DiagnosticLog.getInstance().event('error', 'source', 'script.error', { 'message': message });
    this.lastScriptError = message;
    this.pushLog('error', `源脚本异常：${message}`);
    const reject = this.initReject;
    if (reject !== null) {
      this.initResolve = null;
      this.initReject = null;
      if (this.initTimer !== 0) {
        clearTimeout(this.initTimer);
        this.initTimer = 0;
      }
      reject(new Error(message));
    }
  }

  private handleUpdateAlert(dataJson: string): void {
    try {
      const data = JSON.parse(dataJson) as UpdateAlertData;
      const name: string = data.name !== undefined ? data.name : '';
      const log: string = data.log !== undefined ? data.log : '';
      const updateUrl: string = data.updateUrl !== undefined ? data.updateUrl : '';
      // 脚本自报的更新地址要留下来：这是「检查更新」唯一的地址来源
      // （洛雪头部字段里没有 updateUrl，见 LxMetadata）。记在**当前加载的源**名下，
      // 因为这条消息只会由正在跑的脚本发出。
      const loadedId: string = this.loadedSourceId;
      if (updateUrl.length > 0 && loadedId.length > 0) {
        const changed: boolean = this.store.setUpdateUrl(loadedId, updateUrl);
        if (changed) {
          this.pushLog('log', `已记下音源「${name.length > 0 ? name : loadedId}」的更新地址，可在音源设置里检查更新`);
        }
      }
      if (loadedId.length > 0) {
        const notice: SourceUpdateNotice = { id: loadedId, name: name, log: log, updateUrl: updateUrl };
        this.updateNotices.set(loadedId, notice);
        const automaticListener = this.automaticUpdateListener;
        if (automaticListener !== null) { setTimeout(() => {
          if (this.automaticUpdateListener === automaticListener && this.updateNotices.get(loadedId) === notice) {
            try { automaticListener(notice); } catch (_) { this.pushLog('warn', '自动更新监听器执行失败'); }
          }
        }, 0); }
        const listener = this.updateNoticeListener;
        if (listener !== null) {
          setTimeout(() => {
            if (this.updateNoticeListener !== listener || this.updateNotices.get(loadedId) !== notice) {
              return;
            }
            try {
              listener({ id: notice.id, name: notice.name, log: notice.log, updateUrl: notice.updateUrl });
            } catch (e) {
              this.pushLog('warn', '音源更新提示监听器执行失败');
            }
          }, 0);
        }
      }
      this.lastUpdateNotice = log.substring(0, 500);
      this.pushLog('warn', `音源 ${name} 有更新提示：${log}`, true);
    } catch (e) {
      // ignore
    }
  }

  // ------------------------------------------------------------ 工具

  private async callJs(js: string): Promise<void> {
    await this.runJs(js);
  }

  /** 执行注入的 JS，并返回 runJavaScript 的原始结果（JSON 字符串） */
  private async runJs(js: string): Promise<string> {
    const controller = this.controller;
    if (controller === null) {
      throw new Error('音源沙箱未挂载');
    }
    const result: string = await controller.runJavaScript(js);
    return result !== null && result !== undefined ? result : '';
  }

  /**
   * 以 ArrayBuffer 形式执行注入的 JS（runJavaScriptExt，API 12+ 支持）。
   * 大脚本用字符串形式注入可能失败且被 ArkWeb 静默吞成 null，这里作为兜底注入方式。
   */
  private async runJsBuffer(js: string): Promise<void> {
    const controller = this.controller;
    if (controller === null) {
      throw new Error('音源沙箱未挂载');
    }
    const bytes = new Uint8Array(utf8Bytes(js));
    await controller.runJavaScriptExt(bytes.buffer as ArrayBuffer);
  }

  private whenPageReady(timeoutMs: number): Promise<void> {
    if (this.pageReady) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve, reject) => {
      const timer: number = setTimeout(() => {
        reject(new Error('沙箱页面加载超时'));
      }, timeoutMs);
      this.pageWaiters.push(() => {
        clearTimeout(timer);
        resolve();
      });
    });
  }

  // ------------------------------------------------------------ 日志

  setLogListener(listener: ((log: SourceLog) => void) | null): void {
    this.logListener = listener;
  }

  getLogs(): SourceLog[] {
    return this.logs;
  }

  clearLogs(): void {
    this.logs = [];
  }

  /**
   * 记一条日志
   *
   * 默认只落日志（面板里能看），不弹提示条 —— 这里的绝大多数条目都是「过程留痕」：
   * 自动恢复失败可以手动选音源、脚本没注册 handler 会换注入方式重试、某个接口 404
   * 了脚本自己会兜底。链路既然还能走通，就不该拿提示条打断用户（见 SourceLog.alert）。
   *
   * `message` 是面板那一行（调用方按需先裁剪，保持面板观感）；`full` 传同一段话的
   * 完整原文，只有被裁剪过的日志才需要传，缺省就等于 `message`。
   * 参数都带默认值，所以既有调用点不用动、行为也不变。
   */
  private pushLog(type: string, message: string, alert: boolean = false, full: string = ''): void {
    // 空串按「没传原文」处理：避免详情页对没裁剪的日志显示一片空白
    const log: SourceLog = {
      time: Date.now(),
      type: type,
      message: message,
      alert: alert,
      full: full.length > 0 ? full : message,
    };
    hilog.info(DOMAIN, TAG, '[%{public}s] %{public}s', type, message);
    this.logs.push(log);
    if (this.logs.length > this.maxLogs) {
      this.logs.shift();
    }
    const listener = this.logListener;
    if (listener !== null) {
      listener(log);
    }
  }

  destroy(): void {
    for (const value of this.pending.values()) {
      clearTimeout(value.timer);
      value.reject(new Error('引擎已销毁'));
    }
    this.pending.clear();
    this.abortHttpRequests();
    this.loadingSource = false;
    this.inited = false;
    this.supported = {};
    this.loadedSourceId = '';
    this.controller = null;
  }
}

interface LogData {
  type?: string;
  log?: string;
}

/**
 * 判断源脚本是否为 ES Module。
 * 洛雪自定义源是普通脚本（由宿主 evaluate），ESM 需要 import/export，本引擎不支持。
 */
function looksLikeEsm(script: string): boolean {
  const head: string = script.substring(0, 6000);
  const lines: string[] = head.split(/\r?\n/);
  for (const rawLine of lines) {
    const line: string = rawLine.trim();
    if (line.startsWith('import ') || line.startsWith('export ')) {
      return true;
    }
  }
  return false;
}

/** runJavaScript 结果里出现这些关键字，说明脚本本身抛错了（ArkWeb 有时以返回值而非 reject 报错） */
function isScriptErrorResult(result: string): boolean {
  const lower: string = result.toLowerCase();
  return lower.includes('syntaxerror') || lower.includes('referenceerror') ||
    lower.includes('typeerror') || lower.includes('is not defined');
}

/** 取出 URL 里的主机名（提示里要说清是哪个服务端连不上） */
function hostOf(url: string): string {
  const matched: RegExpMatchArray | null = url.match(/^https?:\/\/([^/?#]+)/);
  return matched !== null ? matched[1] : url;
}

/**
 * 把网络层的英文错误翻成能指导操作的中文
 *
 * 音源脚本的播放链接是它自己的服务端给的，那个域名一旦失效（最常见：
 * 卖音源的服务端跑路/换域名），报错原文只有一句 "Failed to resolve the host name"，
 * 看上去像手机没网。这里点明是哪台服务端、并告知换音源，用户才知道下一步该做什么。
 */
function describeNetworkError(message: string, url: string): string {
  const lower: string = message.toLowerCase();
  const host: string = hostOf(url);
  if (lower.includes('resolve') || lower.includes('unknown host') || lower.includes('no address')) {
    return `连不上音源服务端 ${host}（域名解析失败）。该音源很可能已经失效，` +
      `请到「设置 → 音源设置」换一个音源`;
  }
  if (lower.includes('timeout') || lower.includes('timed out')) {
    return `音源服务端 ${host} 响应超时；可稍后重试，或到「设置 → 音源设置」换一个音源`;
  }
  if (lower.includes('refused')) {
    return `音源服务端 ${host} 拒绝连接（服务可能已关闭）；建议换一个音源`;
  }
  if (lower.includes('reset') || lower.includes('broken pipe') || lower.includes('disconnect')) {
    return `与音源服务端 ${host} 的连接被中断；可稍后重试`;
  }
  return `${message}（${host}）`;
}

/**
 * 源脚本自己抛的错，翻成「用户能照做」的话
 *
 * 音源脚本的取址多半是打它自己的后端（星海那类源就是 `https://yy1.zddyr.top/lx/api/`），
 * 后端会在几种情况下直接拒：没带它签发的令牌、没填卡密、同一 IP 请求过频被风控。
 * 脚本往往把这些原样抛给我们，于是用户看到的是「触发人机验证」「后端聚合接口返回403」
 * 这类只有作者看得懂的句子 —— 它既不是手机的问题，也不是本软件的问题。
 *
 * 这里只做「归类 + 给出下一步」，不掩盖原文：认不出来的照旧原样返回。
 */
export function describeSourceFailure(message: string): string {
  const lower: string = message.toLowerCase();
  const hitVerify: boolean = message.includes('人机验证') || lower.includes('captcha') ||
    lower.includes('verify') || message.includes('验证');
  if (hitVerify) {
    return '音源服务端要求人机验证：多半是该音源需要填卡密 / 授权，或请求过于频繁被风控。' +
      '请到「设置 → 音源设置」确认该音源是否要卡密，或换用其它音源';
  }
  const hitAuth: boolean = message.includes('卡密') || lower.includes('license') ||
    lower.includes('unauthorized') || message.includes('认证') || message.includes('403');
  if (hitAuth) {
    return '该音源仅对认证用户开放（需要在音源脚本里填卡密）：未认证时请换用其它音源';
  }
  return message;
}

/** 沙箱自检状态（由 lx_preload.js 的 __lx_debug_state__() 返回） */
interface SandboxDebugState {
  hasHandler: boolean;
  inited: boolean;
  sendCalls: string[];
  requestCount: number;
  scriptLength: number;
  env: string;
  /** 原始 JSON，直接拼进错误信息便于排查 */
  raw: string;
}

function debugBool(v: Object | undefined): boolean {
  return typeof v === 'boolean' ? v as boolean : false;
}

function debugNumber(v: Object | undefined): number {
  return typeof v === 'number' ? v as number : 0;
}

function debugString(v: Object | undefined): string {
  return typeof v === 'string' ? v as string : '';
}

/**
 * runJavaScript 返回的是结果的 JSON 序列化字符串。
 * 这里把「返回一个字符串」的情况还原成字符串本体。
 *
 * 两个引擎都要用（书源那边同样吃亏，见 `docs/DEFECTS.md` D-007），所以导出。
 * 它对「宿主已经还原过」的输入也安全：拿到对象就吐回 JSON 文本，拿到字符串就吐回本体。
 */
export function unwrapJsonString(result: string): string {
  if (result.length === 0 || result === 'null' || result === 'undefined') {
    return '';
  }
  try {
    const parsed = JSON.parse(result) as Object;
    if (typeof parsed === 'string') {
      return parsed as string;
    }
    if (parsed !== null && typeof parsed === 'object') {
      return JSON.stringify(parsed);
    }
    return result;
  } catch (e) {
    return result;
  }
}
