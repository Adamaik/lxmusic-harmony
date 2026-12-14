import { http } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { DiagnosticLog } from '../diagnostics/DiagnosticLog';

export interface PluginCatalogEntry {
  id: string;
  name: string;
  description: string;
  version: string;
  url: string;
}

interface CatalogDocument {
  schemaVersion: number;
  plugins: PluginCatalogEntry[];
}

/** A user-selected directory, not an endorsement of its publishers. Downloads never execute code. */
export class PluginCatalog {
  private static instance: PluginCatalog = new PluginCatalog();
  static getInstance(): PluginCatalog { return PluginCatalog.instance; }
  private file: string = '';
  private url: string = '';
  init(context: common.Context): void {
    if (this.file.length > 0) { return; }
    this.file = context.filesDir + '/plugin_catalog_url.txt';
    if (fs.accessSync(this.file)) { this.url = fs.readTextSync(this.file).trim(); }
  }
  getUrl(): string { return this.url; }
  setUrl(url: string): void {
    const next: string = url.trim();
    if (next.length > 0) { this.validateUrl(next); }
    if (this.file.length === 0) { throw new Error('插件目录尚未初始化'); }
    const temp: string = this.file + '.tmp';
    const handle = fs.openSync(temp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(next);
      let offset: number = 0;
      while (offset < bytes.length) {
        const count: number = fs.writeSync(handle.fd, bytes.slice(offset).buffer);
        if (count <= 0) { throw new Error('插件目录地址保存失败'); }
        offset += count;
      }
    } finally { fs.closeSync(handle); }
    fs.renameSync(temp, this.file);
    this.url = next;
  }
  private validateUrl(url: string): void {
    if (url.length > 2048 || !/^https:\/\/[a-zA-Z0-9.-]+(?::443)?(?:[/?][^\s]*)?$/.test(url)) {
      throw new Error('请输入 HTTPS 直链，不含账号密码');
    }
  }
  async download(url: string): Promise<string> {
    this.validateUrl(url);
    const request = http.createHttp();
    const log = DiagnosticLog.getInstance();
    const requestId: string = log.newId('plugin-download');
    log.event('info', 'plugin', 'download.start', { 'requestId': requestId, 'url': url });
    try {
      const response = await request.request(url, {
        method: http.RequestMethod.GET, expectDataType: http.HttpDataType.STRING,
        connectTimeout: 10000, readTimeout: 15000, maxLimit: 2 * 1024 * 1024, maxRedirects: 0,
      });
      if (response.responseCode !== 200) {
        throw new Error(`下载失败 HTTP ${response.responseCode}，请使用可直接下载的 HTTPS 地址`);
      }
      if (typeof response.result !== 'string') { throw new Error('插件文件不是文本'); }
      const text: string = response.result;
      if (new util.TextEncoder().encodeInto(text).length > 2 * 1024 * 1024) { throw new Error('插件文件超过 2 MiB'); }
      log.event('info', 'plugin', 'download.success', { 'requestId': requestId, 'url': url, 'length': String(text.length) });
      return text;
    } catch (error) {
      log.event('error', 'plugin', 'download.failed', { 'requestId': requestId, 'url': url, 'error': (error as Error).message });
      throw error as Error;
    } finally { request.destroy(); }
  }
  async load(url: string): Promise<PluginCatalogEntry[]> {
    const text: string = await this.download(url);
    const data = JSON.parse(text) as CatalogDocument;
    if (data === null || data.schemaVersion !== 1 || !Array.isArray(data.plugins) || data.plugins.length > 100) {
      throw new Error('插件目录格式错误或条目超过 100 个');
    }
    const seen: Set<string> = new Set();
    for (const item of data.plugins) {
      if (item === null || typeof item.id !== 'string' || !/^[a-z][a-z0-9.-]{2,63}$/.test(item.id)
        || seen.has(item.id) || typeof item.name !== 'string' || item.name.length > 80
        || typeof item.description !== 'string' || item.description.length > 500
        || typeof item.version !== 'string' || item.version.length > 40 || typeof item.url !== 'string') {
        throw new Error('插件目录条目无效或 ID 重复');
      }
      this.validateUrl(item.url);
      seen.add(item.id);
    }
    return data.plugins;
  }
}
