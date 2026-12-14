import { DiagnosticLog } from '../diagnostics/DiagnosticLog';
import { http } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { PluginRegistry } from './PluginRegistry';
export class PluginBroker {
 private static requests: Map<string, http.HttpRequest[]> = new Map();
 static cancel(id: string): void { const requests = PluginBroker.requests.get(id); if (requests) { requests.forEach((r: http.HttpRequest): void => { r.destroy(); }); PluginBroker.requests.delete(id); } }
 static removeStorage(id: string): void { PluginBroker.cancel(id); const prefix = 'plugin_storage_' + id.length + '_' + id + '.'; fs.listFileSync(PluginBroker.directory).filter((name: string): boolean => name.startsWith(prefix)).forEach((name: string): void => { fs.unlinkSync(PluginBroker.directory + '/' + name); }); }
 private static directory: string = '';
 static init(context: common.Context): void { PluginBroker.directory = context.filesDir; }
 static async fetch(id: string, url: string, owner: string = id): Promise<string> {
  const pkg = PluginRegistry.getInstance().getPackage(id);
  const match = /^https:\/\/([a-z0-9.-]+)(?::443)?(?:\/[^\r\n]*)?$/.exec(url);
  if (url.length > 4096 || !match || pkg.manifest.networkDomains.indexOf(match[1]) < 0) { throw new Error('网络地址未授权'); }
  DiagnosticLog.getInstance().event('info', 'plugin', 'fetch', { 'id': id, 'url': url });
  const request = http.createHttp();
  let active = PluginBroker.requests.get(owner); if (!active) { active = []; PluginBroker.requests.set(owner, active); } active.push(request);
  try {
   const response = await request.request(url, { method: http.RequestMethod.GET, expectDataType: http.HttpDataType.STRING, connectTimeout: 4000, readTimeout: 5000, usingCache: false, maxLimit: 262144, maxRedirects: 0 });
   if (response.responseCode < 200 || response.responseCode >= 300) { throw new Error('网络响应失败（禁止重定向）'); }
   const result = response.result as string;
   if (new util.TextEncoder().encodeInto(result).length > 262144) { throw new Error('网络响应过大'); }
   return result;
  } finally { request.destroy(); const active = PluginBroker.requests.get(owner); if (active) { const index = active.indexOf(request); if (index >= 0) { active.splice(index, 1); } if (active.length === 0) { PluginBroker.requests.delete(owner); } } }
 }
 private static path(id: string, key: string): string {
  if (!PluginBroker.directory || !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(id) || !/^[a-zA-Z0-9_-]{1,64}$/.test(key)) { throw new Error('存储键无效'); }
  return PluginBroker.directory + '/plugin_storage_' + id.length + '_' + id + '.' + key;
 }
 static get(id: string, key: string): string { const path = PluginBroker.path(id, key); return fs.accessSync(path) ? fs.readTextSync(path) : ''; }
 static set(id: string, key: string, value: string): void {
  const path = PluginBroker.path(id, key);
  const bytes = new util.TextEncoder().encodeInto(value);
  if (bytes.length > 4096) { throw new Error('存储配额已满'); }
  const prefix = 'plugin_storage_' + id.length + '_' + id + '.';
  const files = fs.listFileSync(PluginBroker.directory).filter((name: string): boolean => name.startsWith(prefix) && !name.endsWith('.tmp'));
  if (files.length >= 16 && !fs.accessSync(path)) { throw new Error('存储配额已满'); }
  const f = fs.openSync(path + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try { let offset = 0; while (offset < bytes.length) { const written = fs.writeSync(f.fd, bytes.buffer.slice(offset)); if (written <= 0) { throw new Error('插件存储写入失败'); } offset += written; } fs.fsyncSync(f.fd); } finally { fs.closeSync(f); }
  fs.renameSync(path + '.tmp', path);
 }
}
