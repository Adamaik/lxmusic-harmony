import { DiagnosticLog } from '../diagnostics/DiagnosticLog';
import { common } from '@kit.AbilityKit';
import { SourceEngine } from './SourceEngine';
import { SourceSubscription } from './SourceSubscription';
import { checkSourceUpdate, applySourceUpdateAndReload, isSourceCheckupRunning, isSourceUpdateRunning } from './SourceCheckup';

/** Process-owned coordinator. Timers only run while the application process exists. */
export class SourceAutoUpdater {
  private static instance: SourceAutoUpdater = new SourceAutoUpdater();
  static getInstance(): SourceAutoUpdater { return SourceAutoUpdater.instance; }
  private deferred: string = '';
  private rejected: Map<string, string> = new Map();
  private trace(event: string, id: string = '', reason: string = '', url: string = ''): void {
    DiagnosticLog.getInstance().event(event === 'failure' ? 'warn' : 'info', 'SourceAutoUpdater', event, { 'sourceId': id, 'url': url, 'reason': reason });
  }
  private digest(script: string): string {
    let hash: number = 2166136261;
    for (let i: number = 0; i < script.length; i++) { hash = Math.imul(hash ^ script.charCodeAt(i), 16777619); }
    return script.length.toString() + ':' + hash.toString();
  }
  private active: boolean = false;
  private running: boolean = false;
  private timer: number = -1;
  private generation: number = 0;
  private attempts: Map<string, number> = new Map();
  private notices: Set<string> = new Set();
  private blocked: boolean = false;
  private manualBusy: (() => boolean) | null = null;
  setManualBusyProvider(provider: (() => boolean) | null): void { this.manualBusy = provider; }

  start(context: common.Context): void {
    SourceSubscription.getInstance().init(context);
    if (this.active) { this.trigger(); return; }
    this.active = true;
    this.trace('start');
    SourceEngine.getInstance().setAutomaticUpdateListener((notice) => {
      this.notices.add(notice.id);
      this.trigger();
    });
    this.timer = setInterval(() => this.trigger(), 30000);
    this.trigger();
  }

  stop(): void {
    this.trace('stop');
    this.active = false;
    this.generation++;
    if (this.timer >= 0) { clearInterval(this.timer); this.timer = -1; }
    SourceEngine.getInstance().setAutomaticUpdateListener(null);
  }

  /** Settings operations reserve the sandbox before starting their asynchronous work. */
  setManualBusy(busy: boolean): void { this.blocked = busy; if (!busy) { this.trigger(); } }

  trigger(): void { if (this.active && !this.running) { void this.run(); } }

  private idle(): boolean {
    const engine = SourceEngine.getInstance();
    const playback: string = AppStorage.get<string>('ps_player_status') ?? 'idle';
    if (playback === 'playing' || playback === 'loading' || playback === 'buffering') {
      if (this.deferred !== playback) { this.trace('defer', '', playback); this.deferred = playback; }
      return false;
    }
    return !this.blocked && (this.manualBusy === null || !this.manualBusy()) && !engine.hasPendingResolve() && !isSourceCheckupRunning()
      && !isSourceUpdateRunning() && engine.isAttached() && (engine.getLoadedSourceId().length === 0 || engine.isInited() || engine.getUpdateNotice(engine.getLoadedSourceId()) !== null);
  }

  private identity(id: string): string {
    const sub = SourceSubscription.getInstance();
    const source = SourceEngine.getInstance().listAllSources().find(item => item.id === id);
    if (source === undefined || source.disabled === true || !sub.isAutoUpdate(id)) { return ''; }
    const notice = SourceEngine.getInstance().getUpdateNotice(id);
    return id + ':' + source.version + ':' + source.importedAt + ':' + source.updateUrl + ':' + sub.urlOf(id)
      + ':' + (notice === null ? '' : notice.updateUrl);
  }

  private async run(): Promise<void> {
    if (!this.idle()) {
      if (this.deferred.length === 0) { this.trace('defer', '', 'sandbox or manual operation busy'); this.deferred = 'busy'; }
      return;
    }
    this.deferred = '';
    this.running = true;
    const generation = this.generation;
    try {
      const sub = SourceSubscription.getInstance();
      for (const id of sub.subscribedIds()) {
        if (!this.active || generation !== this.generation || !this.idle()) { break; }
        const key = this.identity(id);
        if (key.length === 0) { continue; }
        const last = this.attempts.get(key);
        if (last !== undefined && Date.now() - last < 12 * 60 * 60 * 1000 && !this.notices.has(id)) { continue; }
        this.notices.delete(id);

        this.attempts.set(key, Date.now());
        try {
          this.trace('check', id, '', sub.urlOf(id));
          const update = await checkSourceUpdate(id, sub.urlOf(id));
          if (!this.active || generation !== this.generation || this.identity(id) !== key || !this.idle()) {
            this.trace('defer', id, !this.active ? 'stopped' : this.identity(id) !== key ? 'source or authorization changed' : 'became busy', sub.urlOf(id));
            this.attempts.delete(key);
            continue;
          }
          if (update.error.length > 0 || update.manualUpdateUrl !== undefined) {
            this.trace('failure', id, update.error || 'manual webpage update required', update.url || sub.urlOf(id));
            continue;
          }
          if (!update.hasUpdate) { continue; }
          const digest: string = this.digest(update.script);
          if (this.rejected.get(key) === digest) { this.trace('defer', id, 'same rejected script ' + digest, update.url); continue; }
          this.rejected.set(key, digest);
          this.trace('update', id, 'apply ' + digest, update.url);
          const info = await applySourceUpdateAndReload(update, true);
          this.rejected.delete(key);
          this.trace('updated', id, info.version, update.url);
          sub.markUpdated(info.id, info.version);
          SourceEngine.getInstance().clearUpdateNotice(id);
        } catch (error) { this.trace('failure', id, (error as Error).message, sub.urlOf(id)); }
      }
    } finally { this.running = false; }
  }
}
