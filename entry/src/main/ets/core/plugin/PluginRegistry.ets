import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { PluginBroker } from './PluginBroker';
import { PluginPackage, PluginRecord, PluginStoredRecord } from './PluginTypes';
export class PluginRegistry {
 private static instance: PluginRegistry = new PluginRegistry();
 static getInstance(): PluginRegistry { return PluginRegistry.instance; }
 private file: string = '';
 private readOnly: boolean = true;
 private records: PluginStoredRecord[] = [];
 private revision: number = 0;
 private validator?: (pkg: PluginPackage) => Promise<void>;
 setValidator(validator: (pkg: PluginPackage) => Promise<void>): void { this.validator = validator; }
 private listeners: (() => void)[] = [];
 onChange(listener: () => void): void { this.listeners.push(listener); }
 init(context: common.Context): void {
  if (this.file.length > 0) { return; }
  PluginBroker.init(context);
  this.file = context.filesDir + '/plugins.json';
  if (fs.accessSync(this.file)) {
   const text: string = fs.readTextSync(this.file);
   if (new util.TextEncoder().encodeInto(text).length > 4194304) { throw new Error('插件注册表过大'); }
   const restored = JSON.parse(text) as PluginStoredRecord[];
   if (!Array.isArray(restored) || restored.length > 32) { throw new Error('插件注册表损坏'); }
   const ids: Set<string> = new Set();
   restored.forEach((r: PluginStoredRecord): void => {
    if (r === null || typeof r !== 'object' || typeof r.enabled !== 'boolean'
      || typeof r.installedAt !== 'number' || !Number.isFinite(r.installedAt)) { throw new Error('插件注册表损坏'); }
    this.validateShape(r.package);
    if (ids.has(r.package.manifest.id)) { throw new Error('插件注册表 ID 重复'); }
    ids.add(r.package.manifest.id);
   });
   this.records = restored;
  }
  this.readOnly = false;
 }
 generation(): number { return this.revision; }
 list(): PluginRecord[] { return this.records.map((r: PluginStoredRecord): PluginRecord => ({ manifest: JSON.parse(JSON.stringify(r.package.manifest)), enabled: r.enabled, installedAt: r.installedAt })); }
 getPackage(id: string): PluginPackage {
  const r = this.records.find((v: PluginStoredRecord): boolean => v.package.manifest.id === id && v.enabled);
  if (!r) { throw new Error('插件未启用'); }
  return JSON.parse(JSON.stringify(r.package)) as PluginPackage;
 }
 async preview(text: string): Promise<PluginPackage> {
  if (new util.TextEncoder().encodeInto(text).length > 524288) { throw new Error('插件包过大'); }
  const p = JSON.parse(text) as PluginPackage;
  this.validateShape(p);
  const m = p.manifest;
  if (!m || typeof p.script !== 'string' || !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(m.id) || !m.name || !m.version || m.manifestVersion !== 1 || m.apiVersion !== 1 || !Array.isArray(m.capabilities) || !Array.isArray(m.networkDomains)) { throw new Error('无效插件清单'); }
  if (!this.validVersion(m.minHostVersion) || this.compareVersion(m.minHostVersion, '1.0.13') > 0) { throw new Error('插件要求不支持的宿主版本'); }
  m.capabilities.forEach((c: string): void => { if (['lyrics.fetch','metadata.enrich','source.resolve'].indexOf(c) < 0) { throw new Error('未知能力'); } });
  m.networkDomains.forEach((d: string): void => { if (!/^(?=.{1,253}$)[a-z0-9]+([.-][a-z0-9]+)*\.[a-z]{2,63}$/.test(d) || d.endsWith('.local') || d === 'localhost') { throw new Error('网络域名无效'); } });
  if (!this.validVersion(m.version) || typeof m.packageDigest !== 'string' || !/^[0-9a-fA-F]{64}$/.test(m.packageDigest) || m.name.length > 80 || m.capabilities.length < 1 || m.capabilities.length > 3 || m.networkDomains.length > 16) { throw new Error('插件字段无效'); }
  const md = cryptoFramework.createMd('SHA256');
  await md.update({ data: new util.TextEncoder().encodeInto(p.script) });
  const digest = await md.digest();
  let hex: string = '';
  digest.data.forEach((b: number): void => { hex += b.toString(16).padStart(2, '0'); });
  if (hex !== m.packageDigest.toLowerCase()) { throw new Error('插件摘要不匹配'); }
  return p;
 }
 private validateShape(p: PluginPackage): void {
  if (p === null || typeof p !== 'object' || typeof p.script !== 'string' || p.script.length === 0
    || new util.TextEncoder().encodeInto(JSON.stringify(p)).length > 524288) { throw new Error('无效插件包'); }
  const m = p.manifest;
  if (m === null || m === undefined || typeof m !== 'object' || typeof m.id !== 'string'
    || !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(m.id) || typeof m.name !== 'string'
    || m.name.trim().length === 0 || m.name.length > 80 || !this.validVersion(m.version)
    || !this.validVersion(m.minHostVersion) || m.manifestVersion !== 1 || m.apiVersion !== 1
    || typeof m.packageDigest !== 'string' || !/^[a-fA-F0-9]{64}$/.test(m.packageDigest)
    || !Array.isArray(m.capabilities) || m.capabilities.length < 1 || m.capabilities.length > 3
    || !Array.isArray(m.networkDomains) || m.networkDomains.length > 16) { throw new Error('无效插件清单'); }
  if ((m.description !== undefined && (typeof m.description !== 'string' || m.description.length > 1000))
    || (m.author !== undefined && (typeof m.author !== 'string' || m.author.length > 100))
    || (m.entry !== undefined && m.entry !== 'main.js')
    || (m.updateUrl !== undefined && (typeof m.updateUrl !== 'string' || m.updateUrl.length > 2048
      || !/^https:\/\/[a-zA-Z0-9.-]+(?::443)?(?:[/?][^\s]*)?$/.test(m.updateUrl)))) { throw new Error('插件描述或更新地址无效'); }
  const actions: Set<string> = new Set();
  m.capabilities.forEach((action: string): void => {
   if (typeof action !== 'string' || !['lyrics.fetch', 'metadata.enrich', 'source.resolve'].includes(action)
     || actions.has(action)) { throw new Error('插件能力无效或重复'); }
   actions.add(action);
  });
  m.networkDomains.forEach((domain: string): void => {
   if (typeof domain !== 'string' || !/^(?=.{1,253}$)[a-z0-9]+([.-][a-z0-9]+)*\.[a-z]{2,63}$/.test(domain)
     || domain.endsWith('.local')) { throw new Error('插件域名无效'); }
  });
 }
 private save(next: PluginStoredRecord[]): void {
  if (!this.file || this.readOnly) { throw new Error('插件注册表未初始化或已损坏'); }
  if (next.length > 32 || new util.TextEncoder().encodeInto(JSON.stringify(next)).length > 4194304) { throw new Error('插件库配额已满'); }
  const temp = this.file + '.tmp';
  const f = fs.openSync(temp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try { const bytes = new util.TextEncoder().encodeInto(JSON.stringify(next)); let offset = 0; while (offset < bytes.length) { const written = fs.writeSync(f.fd, bytes.buffer.slice(offset)); if (written <= 0) { throw new Error('插件持久化写入失败'); } offset += written; } fs.fsyncSync(f.fd); } finally { fs.closeSync(f); }
  fs.renameSync(temp, this.file);
  this.records = next; this.revision++; this.listeners.forEach((listener: () => void): void => { listener(); });
 }
 private validVersion(version: string): boolean { return typeof version === 'string' && /^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$/.test(version); }
 private compareVersion(a: string, b: string): number { const av = a.split('.').map((v: string): number => Number(v)); const bv = b.split('.').map((v: string): number => Number(v)); for (let i = 0; i < 3; i++) { if (av[i] !== bv[i]) { return av[i] - bv[i]; } } return 0; }
 async install(pkg: PluginPackage): Promise<void> {
  const expectedRevision = this.revision;
  pkg = await this.preview(JSON.stringify(pkg));
  if (!this.validator) { throw new Error('插件宿主尚未就绪'); }
  await this.validator(pkg);
  if (expectedRevision !== this.revision) { throw new Error('插件列表已变化，请重试安装'); }
  const previous = this.records.find((r: PluginStoredRecord): boolean => r.package.manifest.id === pkg.manifest.id);
  if (previous && this.compareVersion(pkg.manifest.version, previous.package.manifest.version) < 0) { throw new Error('禁止降级插件'); }
  const next: PluginStoredRecord[] = this.records.filter((r: PluginStoredRecord): boolean => r.package.manifest.id !== pkg.manifest.id);
  next.push({ package: JSON.parse(JSON.stringify(pkg)), enabled: false, installedAt: Date.now() }); this.save(next);
 }
 setEnabled(id: string, enabled: boolean): void { const next = JSON.parse(JSON.stringify(this.records)) as PluginStoredRecord[]; const r = next.find((v: PluginStoredRecord): boolean => v.package.manifest.id === id); if (!r) { throw new Error('插件不存在'); } r.enabled = enabled; this.save(next); }
 remove(id: string): void { this.setEnabled(id, false); PluginBroker.removeStorage(id); this.save(this.records.filter((r: PluginStoredRecord): boolean => r.package.manifest.id !== id)); }
 disableAll(): void { const next = JSON.parse(JSON.stringify(this.records)) as PluginStoredRecord[]; next.forEach((r: PluginStoredRecord): void => { r.enabled = false; }); this.save(next); }
}
