import { util } from '@kit.ArkTS';
import { bundleManager } from '@kit.AbilityKit';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { deviceInfo } from '@kit.BasicServicesKit';

/** Bounded local diagnostic journal. Never uploads or records response bodies. */
export class DiagnosticLog {
  private static instance: DiagnosticLog = new DiagnosticLog();
  static getInstance(): DiagnosticLog { return DiagnosticLog.instance; }
  private dir: string = '';
  private damaged: boolean = false;
  private version: string = 'unknown';
  private queue: string[] = [];
  private pending: number = 0;
  private dropped: number = 0;
  private seq: number = 0;
  private truncated: number = 0;
  private writeFailures: number = 0;
  private session: string = this.newId('run');
  private timer: number = -1;
  newId(prefix: string): string { return `${prefix}-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 9)}`; }
  init(context: common.UIAbilityContext): void {
    try {
      this.dir = context.filesDir + '/diagnostics';
      if (!fs.accessSync(this.dir)) { fs.mkdirSync(this.dir); }
      const marker = this.dir + '/active';
      if (fs.accessSync(marker)) {
        this.event('warn', 'app', 'previous_run_unclosed', { 'previousRun': fs.readTextSync(marker).slice(0, 100), 'reason': 'unknown; process may have been terminated' });
      }
      const markerFile = fs.openSync(marker, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { this.writeAll(markerFile.fd, this.session); } finally { fs.closeSync(markerFile); }
      this.version = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName;
      this.event('info', 'app', 'start', { 'version': this.version,
        'os': deviceInfo.osFullName, 'model': deviceInfo.productModel });
      this.flush();
    } catch (_) { this.dropped++; }
  }
  sanitize(key: string, value: string): string {
    if ((key === 'playToken' || key === 'generation') && /^\d{1,16}$/.test(value)) { return value; }
    if (key === 'sessionActive' && /^(true|false)$/.test(value)) { return value; }
    if (/cookie|token|authorization|password|passwd|secret|credential|session/i.test(key)) { return '[redacted]'; }
    if (value.length > 2048) { this.truncated++; }
    return value.slice(0, 2048)
      .replace(/(?:cookie|set-cookie|authorization)\s*[:=]\s*[^\r\n]*/gi, '[credential-header-redacted]')
      .replace(/https?:\/\/[^\s"<>]+/gi, (url: string): string => {
        return url.replace(/^(https?:\/\/)(?:[^/@]+@)?([^/?#]+).*$/i, '$1$2/[path-redacted]');
      })
      .replace(/(?:\/data\/[^\s"<>]+|[A-Za-z]:\\Users\\[^\s"<>]+)/g, '[private-path]')
      .replace(/(["']?(?:cookie|token|authorization|password|passwd|secret|credential)["']?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s,;}]+)/gi, '$1[redacted]')
      .replace(/(?:Bearer\s+)[^\s]+/gi, 'Bearer [redacted]');
  }
  event(level: string, category: string, event: string, fields: Record<string, string> = {}): void {
    try {
      const safe: Record<string, string> = {};
      Object.keys(fields).slice(0, 24).forEach((key: string) => { safe[key.slice(0, 64)] = this.sanitize(key, fields[key]); });
      const line = JSON.stringify({ time: new Date().toISOString(), offsetMinutes: -new Date().getTimezoneOffset(),
        seq: ++this.seq, run: this.session, level: level.slice(0, 16), category: category.slice(0, 64),
        event: event.slice(0, 96), fields: safe }) + '\n';
      if (this.pending + line.length > 65536 || this.queue.length >= 128) { this.dropped++; return; }
      this.queue.push(line); this.pending += line.length;
      if (this.timer < 0) { this.timer = setTimeout(() => { this.timer = -1; this.flush(); }, 1500); }
    } catch (_) { this.dropped++; }
  }
  writeAll(fd: number, text: string): void {
    const bytes = new util.TextEncoder().encodeInto(text);
    let offset = 0;
    while (offset < bytes.length) {
      const rest = bytes.slice(offset);
      const count = fs.writeSync(fd, rest.buffer);
      if (count <= 0 || count > rest.length) { throw new Error('diagnostic short write'); }
      offset += count;
    }
  }
  flush(): void {
    if (this.timer >= 0) { clearTimeout(this.timer); this.timer = -1; }
    if (!this.dir || this.queue.length === 0) { return; }
    try {
      const path = this.dir + '/current.jsonl';
      // Account conservatively for UTF-8 (up to three bytes per UTF-16 code unit).
      if (fs.accessSync(path) && fs.statSync(path).size + this.pending * 3 > 524288) {
        const oldest = this.dir + '/3.jsonl';
        if (fs.accessSync(oldest)) { fs.unlinkSync(oldest); }
        for (let i = 2; i >= 1; i--) {
          const source = this.dir + '/' + i + '.jsonl';
          if (fs.accessSync(source)) { fs.renameSync(source, this.dir + '/' + (i + 1) + '.jsonl'); }
        }
        fs.renameSync(path, this.dir + '/1.jsonl');
      }
      if (this.damaged && fs.accessSync(path)) { fs.truncateSync(path, 0); this.damaged = false; }
      const originalSize = fs.accessSync(path) ? fs.statSync(path).size : 0;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
      try { this.writeAll(file.fd, this.queue.join('')); } catch (error) {
        try { fs.truncateSync(file.fd, originalSize); } catch (_) { this.damaged = true; }
        throw error as Error;
      } finally { fs.closeSync(file); }
      this.queue = []; this.pending = 0;
    } catch (_) { this.writeFailures++; this.dropped += this.queue.length; this.queue = []; this.pending = 0; }
  }
  close(): void {
    this.event('info', 'app', 'run_closed'); this.flush();
    try { if (this.dir && fs.accessSync(this.dir + '/active')) { fs.unlinkSync(this.dir + '/active'); } } catch (_) {}
  }
  exportSnapshot(): string {
    this.event('info', 'diagnostics', 'export', { 'dropped': String(this.dropped), 'truncated': String(this.truncated), 'writeFailures': String(this.writeFailures), 'retention': '4 x 512 KiB rolling files',
      'exportedAt': new Date().toISOString() });
    this.flush();
    let result = '';
    for (const name of ['3.jsonl', '2.jsonl', '1.jsonl', 'current.jsonl']) {
      const path = this.dir + '/' + name;
      try { if (this.dir && fs.accessSync(path)) { result += fs.readTextSync(path); } } catch (_) { result += JSON.stringify({ event: 'archive_unreadable', file: name }) + '\n'; }
    }
    let invalidLines = 0;
    const valid: string[] = [];
    for (const line of result.split('\n')) {
      if (!line) { continue; }
      try { JSON.parse(line); valid.push(line); } catch (_) { invalidLines++; }
    }
    result = valid.join('\n') + (valid.length > 0 ? '\n' : '');
    let first = '';
    let last = '';
    for (const line of result.split('\n')) {
      try {
        const record = JSON.parse(line) as Record<string, string>;
        if (typeof record['time'] === 'string') { if (!first) { first = record['time']; } last = record['time']; }
      } catch (_) {}
    }
    result += JSON.stringify({ schemaVersion: 1, invalidLines: invalidLines, version: this.version, run: this.session, first: first, last: last, event: 'export_manifest', time: new Date().toISOString(), dropped: this.dropped, truncated: this.truncated, writeFailures: this.writeFailures, os: deviceInfo.osFullName, model: deviceInfo.productModel }) + '\n';
    return result || JSON.stringify({ time: new Date().toISOString(), event: 'empty', dropped: this.dropped }) + '\n';
  }
}
