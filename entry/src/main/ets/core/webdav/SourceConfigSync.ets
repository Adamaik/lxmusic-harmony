import { common } from '@kit.AbilityKit';
import { SourceStore, SubscriptionRecord } from '../source/SourceStore';
import { SourceInfo } from '../source/LxTypes';
import { buildSourceInfo } from '../source/LxMetadata';
import { SourceRouter, SourceRoute } from '../source/SourceRouter';
import { SourceCheckupResult } from '../source/SourceCheckup';

export interface SyncedSourceScript { info: SourceInfo; script: string; }
interface SyncedRoutes {
  version: number;
  routes: Record<string, SourceRoute[]>;
  caps: Record<string, string[]>;
  quals: Record<string, Record<string, string[]>>;
  names: Record<string, string>;
}
interface SyncedCheckup { version: number; checkedAt: number; results: SourceCheckupResult[]; }
export interface SourceConfigSnapshot {
  version: number;
  scripts: SyncedSourceScript[];
  subscriptions: SubscriptionRecord[];
  router: string;
  checkup: string;
}

function routeEvidenceAt(route: SourceRoute): number {
  return Math.max(route.lastPlayedAt || 0, route.lastPlaybackFailAt || 0,
    route.lastFailAt || 0, route.lastOkAt || 0, route.measuredAt || 0);
}

/** Does not load scripts or restore active_source.json. Script equality is the identity boundary. */
export class SourceConfigSync {
  static validateSnapshot(snapshot: SourceConfigSnapshot): boolean {
    try {
      if (snapshot === null || snapshot.version !== 1 || !Array.isArray(snapshot.scripts) ||
        snapshot.scripts.length > 1000 || !Array.isArray(snapshot.subscriptions) ||
        typeof snapshot.router !== 'string' || typeof snapshot.checkup !== 'string' ||
        snapshot.router.length > 16000000 || snapshot.checkup.length > 16000000) { return false; }
      const ids: string[] = [];
      let total = 0;
      for (const item of snapshot.scripts) {
        if (item === null || item.info === null || typeof item.script !== 'string' ||
          item.script.length === 0 || item.script.length > 9000000 ||
          typeof item.info.id !== 'string' || item.info.id.length === 0 || item.info.id.length > 512 ||
          ids.includes(item.info.id) || typeof item.info.version !== 'string' ||
          !Number.isFinite(item.info.importedAt) || item.info.importedAt < 0 ||
          (item.info.disabled !== undefined && typeof item.info.disabled !== 'boolean') ||
          (item.info.updateUrl !== undefined && typeof item.info.updateUrl !== 'string')) { return false; }
        total += item.script.length;
        if (total > 128000000) { return false; }
        buildSourceInfo(item.script);
        ids.push(item.info.id);
      }
      if (snapshot.subscriptions.length > 1000) { return false; }
      for (const row of snapshot.subscriptions) {
        if (row === null || !ids.includes(row.id) || typeof row.url !== 'string' ||
          typeof row.subscribed !== 'boolean' ||
          (row.autoUpdate !== undefined && typeof row.autoUpdate !== 'boolean') ||
          !Number.isFinite(row.subscribedAt) || !Number.isFinite(row.lastCheckedAt) ||
          typeof row.lastResult !== 'string' || typeof row.lastRemoteVersion !== 'string' ||
          typeof row.lastNote !== 'string') { return false; }
      }
      if (snapshot.router.length > 0) {
        const router = JSON.parse(snapshot.router) as SyncedRoutes;
        if (router.version !== 2 || !router.routes || !router.caps || !router.quals || !router.names) { return false; }
        for (const platform of Object.keys(router.routes)) {
          if (!Array.isArray(router.routes[platform])) { return false; }
          for (const row of router.routes[platform]) {
            if (row === null || !ids.includes(row.id) || !Number.isFinite(row.lastOkAt) ||
              !Number.isFinite(row.failStreak) || !Number.isFinite(row.lastFailAt) ||
              typeof row.lastError !== 'string' || routeEvidenceAt(row) > Date.now() + 300000) { return false; }
          }
        }
        for (const id of Object.keys(router.caps)) {
          if (!ids.includes(id) || !Array.isArray(router.caps[id]) ||
            !router.caps[id].every((value: string) => typeof value === 'string')) { return false; }
        }
        for (const id of Object.keys(router.quals)) {
          if (!ids.includes(id) || router.quals[id] === null) { return false; }
          for (const platform of Object.keys(router.quals[id])) {
            if (!Array.isArray(router.quals[id][platform]) ||
              !router.quals[id][platform].every((value: string) => typeof value === 'string')) { return false; }
          }
        }
        for (const id of Object.keys(router.names)) {
          if (!ids.includes(id) || typeof router.names[id] !== 'string') { return false; }
        }
      }
      if (snapshot.checkup.length > 0) {
        const checkup = JSON.parse(snapshot.checkup) as SyncedCheckup;
        if (checkup.version !== 1 || checkup.checkedAt > Date.now() + 300000 || !Number.isFinite(checkup.checkedAt) || !Array.isArray(checkup.results)) { return false; }
        for (const row of checkup.results) {
          if (row === null || !ids.includes(row.id) || typeof row.version !== 'string' ||
            !Number.isFinite(row.checkedAt) || row.checkedAt > Date.now() + 300000 || !Array.isArray(row.probes)) { return false; }
        }
      }
      return true;
    } catch (e) { return false; }
  }

  static exportSnapshot(context: common.Context): SourceConfigSnapshot {
    const store = new SourceStore();
    store.init(context);
    const scripts: SyncedSourceScript[] = [];
    for (const info of store.list()) {
      scripts.push({ info: info, script: store.getScript(info.id) });
    }
    return { version: 1, scripts: scripts, subscriptions: store.loadSubscriptions(),
      router: store.loadRouter(), checkup: store.loadExtras() };
  }

  static importSnapshot(context: common.Context, snapshot: SourceConfigSnapshot): Record<string, string> {
    if (!SourceConfigSync.validateSnapshot(snapshot)) {
      throw new Error('Unsupported source configuration snapshot');
    }
    // Validate all scripts before the first mutation. Never trust remote IDs as file paths.
    for (const item of snapshot.scripts) { buildSourceInfo(item.script); }
    const store = new SourceStore();
    store.init(context);
    // Parse existing optional caches before changing any scripts. Corrupt caches are disposable.
    let localRoutes: SyncedRoutes = { version: 2, routes: {}, caps: {}, quals: {}, names: {} };
    let localCheckup: SyncedCheckup = { version: 1, checkedAt: 0, results: [] };
    try {
      const value = JSON.parse(store.loadRouter()) as SyncedRoutes;
      if (value.version === 2 && value.routes && value.caps && value.quals && value.names &&
        Object.keys(value.routes).every((key: string) => Array.isArray(value.routes[key]))) { localRoutes = value; }
    } catch (e) { /* A damaged cache must not prevent restoring configuration. */ }
    try {
      const value = JSON.parse(store.loadExtras()) as SyncedCheckup;
      if (value.version === 1 && Array.isArray(value.results)) { localCheckup = value; }
    } catch (e) { /* Rebuild the damaged optional cache. */ }
    const mapping: Record<string, string> = {};
    for (const item of snapshot.scripts) {
      const local = store.list();
      let matched: SourceInfo | null = null;
      for (const info of local) {
        if (store.getScript(info.id) === item.script) { matched = info; break; }
      }
      if (matched === null) {
        const info = buildSourceInfo(item.script);
        const baseId: string = info.id;
        let collision: number = 0;
        while (store.find(info.id) !== null) { info.id = baseId + '_sync_' + String(++collision); }
        info.disabled = item.info.disabled === true;
        info.importedAt = item.info.importedAt;
        info.updateUrl = item.info.updateUrl;
        store.add(info, item.script);
        if (store.find(info.id) === null || store.getScript(info.id) !== item.script) {
          throw new Error('Source script persistence verification failed');
        }
        matched = info;
      } else {
        store.setDisabled(matched.id, item.info.disabled === true);
        if (item.info.updateUrl !== undefined) { store.setUpdateUrl(matched.id, item.info.updateUrl); }
      }
      mapping[item.info.id] = matched.id;
    }
    const subscriptions = store.loadSubscriptions();
    for (const item of snapshot.subscriptions) {
      const id = mapping[item.id];
      if (id === undefined) { continue; }
      const restored = JSON.parse(JSON.stringify(item)) as SubscriptionRecord;
      restored.id = id;
      const index = subscriptions.findIndex((row: SubscriptionRecord) => row.id === id);
      if (index < 0) { subscriptions.push(restored); } else { subscriptions[index] = restored; }
    }
    store.saveSubscriptions(subscriptions);
    const persistedSubscriptions = store.loadSubscriptions();
    if (persistedSubscriptions.length !== subscriptions.length || !subscriptions.every((row: SubscriptionRecord) =>
      persistedSubscriptions.some((saved: SubscriptionRecord) => saved.id === row.id && saved.url === row.url &&
        saved.subscribed === row.subscribed && (saved.autoUpdate === true) === (row.autoUpdate === true) &&
        saved.subscribedAt === row.subscribedAt && saved.lastCheckedAt === row.lastCheckedAt &&
        saved.lastResult === row.lastResult && saved.lastRemoteVersion === row.lastRemoteVersion && saved.lastNote === row.lastNote))) {
      throw new Error('Source subscription persistence verification failed');
    }
    if (snapshot.router.length > 0) {
      const remote = JSON.parse(snapshot.router) as SyncedRoutes;
      if (remote.version === 2) {
        const merged: SyncedRoutes = localRoutes;
        for (const oldId of Object.keys(mapping)) {
          const id = mapping[oldId];
          if (remote.caps[oldId] !== undefined) { merged.caps[id] = remote.caps[oldId]; }
          if (remote.quals[oldId] !== undefined) { merged.quals[id] = remote.quals[oldId]; }
          if (remote.names[oldId] !== undefined) { merged.names[id] = remote.names[oldId]; }
        }
        for (const platform of Object.keys(remote.routes)) {
          let rows = merged.routes[platform] || [];
          for (const route of remote.routes[platform]) {
            const id = mapping[route.id];
            if (id === undefined) { continue; }
            const restored = JSON.parse(JSON.stringify(route)) as SourceRoute;
            restored.id = id;
            const existing = rows.find((row: SourceRoute) => row.id === id);
            // Preserve the complete newer conclusion: an old success must never erase a recent failure.
            if (existing !== undefined && routeEvidenceAt(existing) >= routeEvidenceAt(restored)) { continue; }
            rows = rows.filter((row: SourceRoute) => row.id !== id);
            rows.push(restored);
          }
          merged.routes[platform] = rows;
        }
        const encoded: string = JSON.stringify(merged);
        store.saveRouter(encoded);
        if (store.loadRouter() !== encoded) { throw new Error('Source router persistence verification failed'); }
        SourceRouter.getInstance().init(store, store.list().map((info: SourceInfo) => info.id));
      }
    }
    if (snapshot.checkup.length > 0) {
      const remote = JSON.parse(snapshot.checkup) as SyncedCheckup;
      const merged: SyncedCheckup = localCheckup;
      for (const result of remote.results) {
        const id = mapping[result.id];
        const info = id !== undefined ? store.find(id) : null;
        if (info === null || info.version !== result.version || info.importedAt > result.checkedAt) { continue; }
        const restored = JSON.parse(JSON.stringify(result)) as SourceCheckupResult;
        restored.id = id;
        const existing = merged.results.find((row: SourceCheckupResult) => row.id === id);
        if (existing !== undefined && existing.checkedAt >= restored.checkedAt) { continue; }
        merged.results = merged.results.filter((row: SourceCheckupResult) => row.id !== id);
        merged.results.push(restored);
      }
      merged.checkedAt = Math.max(merged.checkedAt, remote.checkedAt);
      const encoded: string = JSON.stringify(merged);
      store.saveExtras(encoded);
      if (store.loadExtras() !== encoded) { throw new Error('Source checkup persistence verification failed'); }
    }
    return mapping;
  }
}
