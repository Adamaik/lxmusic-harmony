import { PluginPackage } from './PluginTypes';
import { DiagnosticLog } from '../diagnostics/DiagnosticLog';
import { PluginBroker } from './PluginBroker';
import { webview } from '@kit.ArkWeb';
import { PluginRegistry } from './PluginRegistry';
interface PluginMessage { id: number; output?: string; error?: string; }
interface PluginPending { resolve: (value: string) => void; reject: (reason: Error) => void; generation: number; timer: number; pluginId: string; started: number; action: string; requests: number; active: number; bytes: number; }
export class PluginHost {
 private static instance: PluginHost = new PluginHost();
 static getInstance(): PluginHost { return PluginHost.instance; }
 private controller?: webview.WebviewController;
 private ready: boolean = false;
 private serial: number = 0;
 private pending: Map<number, PluginPending> = new Map();
 private constructor() { PluginRegistry.getInstance().onChange((): void => { this.pending.forEach((p: PluginPending, id: number): void => { clearTimeout(p.timer); PluginBroker.cancel(p.pluginId + '#' + id); this.run('window.pluginCancel(' + id + ')'); p.reject(new Error('插件授权已变更')); }); this.pending.clear(); }); }
 attach(controller: webview.WebviewController): void { this.controller = controller; this.ready = false; PluginRegistry.getInstance().setValidator((pkg: PluginPackage): Promise<void> => this.validatePackage(pkg)); }
 detach(): void { this.ready = false; this.pending.forEach((p: PluginPending, id: number): void => { clearTimeout(p.timer); PluginBroker.cancel(p.pluginId + '#' + id); this.run('window.pluginCancel(' + id + ')'); p.reject(new Error('插件宿主已关闭')); }); this.pending.clear(); this.controller = undefined; }
 private validatePackage(pkg: PluginPackage): Promise<void> {
  return new Promise((resolve, reject): void => {
   if (!this.ready || this.pending.size >= 4) { reject(new Error('插件宿主未就绪或忙碌')); return; }
   const id = ++this.serial;
   const timer = setTimeout((): void => { this.pending.delete(id); this.run('window.pluginCancel(' + id + ')'); reject(new Error('插件预检超时')); }, 3100);
   this.pending.set(id, { resolve: (_value: string): void => { resolve(); }, reject: reject, generation: PluginRegistry.getInstance().generation(), timer: timer, pluginId: pkg.manifest.id, started: Date.now(), action: '__validate__', requests: 0, active: 0, bytes: 0 });
   this.run('window.pluginRun(' + JSON.stringify({ id: id, script: pkg.script, action: '__validate__', input: '{}', timeout: 3000 }) + ')');
  });
 }
 onPageEnd(): void { this.ready = true; }
 private run(script: string): void { if (this.controller) { this.controller.runJavaScript(script).catch((): void => {}); } }
 private async rpc(m: RpcMessage): Promise<void> {
  const p = this.pending.get(m.id); if (!p) { return; }
  let value: string = ''; let error: string = ''; let acquired: boolean = false;
  try {
   if (p.action === '__validate__') { throw new Error('预检阶段禁止请求'); }
   if (++p.requests > 32 || p.active >= 2 || !Array.isArray(m.args)) { throw new Error('插件请求预算已用尽'); }
   if ((m.op === 'set' && m.args.length !== 2) || (m.op !== 'set' && m.args.length !== 1)) { throw new Error('请求参数数量无效'); }
   if (m.args.some((arg: string): boolean => typeof arg !== 'string' || arg.length > 4096)) { throw new Error('请求参数无效'); }
   p.active++; acquired = true;
   if (m.op === 'fetch') { value = await PluginBroker.fetch(p.pluginId, m.args[0], p.pluginId + '#' + m.id); }
   else if (m.op === 'get') { value = PluginBroker.get(p.pluginId, m.args[0]); }
   else if (m.op === 'set') { PluginBroker.set(p.pluginId, m.args[0], m.args[1]); }
   else { throw new Error('未知请求'); }
   p.bytes += value.length; if (p.bytes > 524288) { throw new Error('插件响应预算已用尽'); }
  } catch (e) { error = String(e); } finally { if (acquired) { p.active = Math.max(0, p.active - 1); } }
  if (this.pending.get(m.id) !== p) { return; }
  this.run('window.pluginReply(' + JSON.stringify({ id: m.id, rpc: m.rpc, value: value, error: error }) + ')');
 }
 handleBridgeMessage(action: string, text: string): void {
  if (text.length > 524288) { return; }
  let m: PluginMessage; try { m = JSON.parse(text) as PluginMessage; } catch (_) { return; }
  if (!m || typeof m !== 'object' || !Number.isInteger(m.id) || m.id <= 0) { return; }
  if (m.output !== undefined && (typeof m.output !== 'string' || m.output.length > 262144)) { return; }
  if (m.error !== undefined && (typeof m.error !== 'string' || m.error.length > 4096)) { return; }
  if (action === 'rpc') { void this.rpc(JSON.parse(text) as RpcMessage); return; }
  if (action !== 'result') { return; }
  const p = this.pending.get(m.id); if (!p) { return; }
  clearTimeout(p.timer); this.pending.delete(m.id); PluginBroker.cancel(p.pluginId + '#' + m.id);
  DiagnosticLog.getInstance().event(m.error ? 'warn' : 'info', 'plugin', 'result', { 'id': p.pluginId, 'action': p.action, 'elapsedMs': String(Date.now() - p.started), 'error': m.error || '' });
  if (p.generation !== PluginRegistry.getInstance().generation()) { p.reject(new Error('插件授权已变更')); return; }
  if (m.error) { p.reject(new Error(m.error)); } else { p.resolve(m.output || 'null'); }
 }
 async invoke(id: string, action: string, inputJson: string, timeoutMs: number = 5000): Promise<string> {
  const initialGeneration = PluginRegistry.getInstance().generation();
  await PluginRegistry.getInstance().preview(JSON.stringify(PluginRegistry.getInstance().getPackage(id)));
  if (initialGeneration !== PluginRegistry.getInstance().generation()) { throw new Error('插件授权已变更'); }
  return new Promise((resolve, reject): void => {
   const registry = PluginRegistry.getInstance();
   let script: string = '';
   try { const pkg = registry.getPackage(id); if (pkg.manifest.capabilities.indexOf(action) < 0) { throw new Error('插件未声明此能力'); } script = pkg.script; JSON.parse(inputJson); if (inputJson.length > 65536) { throw new Error('输入过大'); } if (!this.ready || this.pending.size >= 4) { throw new Error('插件宿主未就绪或忙碌'); } } catch (e) { reject(new Error(String(e))); return; }
   DiagnosticLog.getInstance().event('info', 'plugin', 'invoke', { 'id': id, 'action': action });
   const requestId = ++this.serial;
   const timeout = Math.max(100, Math.min(timeoutMs, 15000));
   const timer = setTimeout((): void => { this.pending.delete(requestId); PluginBroker.cancel(id + '#' + requestId); this.run('window.pluginCancel(' + requestId + ')'); reject(new Error('插件执行超时')); }, timeout + 100);
   this.pending.set(requestId, { resolve: resolve, reject: reject, generation: registry.generation(), timer: timer, pluginId: id, started: Date.now(), action: action, requests: 0, active: 0, bytes: 0 });
   this.run('window.pluginRun(' + JSON.stringify({ id: requestId, script: script, action: action, input: inputJson, timeout: timeout }) + ')');
  });
 }
}
interface RpcMessage { id: number; rpc: number; op: string; args: string[]; }
