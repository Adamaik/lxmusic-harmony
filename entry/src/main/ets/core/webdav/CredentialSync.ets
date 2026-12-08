import { fileShare } from '@kit.CoreFileKit';
import { musicAccount } from '../music/MusicAccount';
import { DownloadSettings } from '../download/DownloadSettings';
import { WebDavSettings } from './WebDavSettings';

export interface AccountBackup {
  platform: string;
  cookie: string;
  nickname: string;
  vip: string;
}
export interface DavBackup {
  url: string;
  username: string;
  password: string;
  syncDir: string;
  readTags: boolean;
  autoSync: boolean;
  periodicSync: boolean;
  periodicMinutes: number;
}
export interface CredentialSnapshot {
  version: number;
  accounts: AccountBackup[];
  webdav: DavBackup;
  downloadDirUri: string;
}
export interface CredentialRestoreResult {
  applied: number;
  downloadNeedsSelection: boolean;
}
export class CredentialSync {
  static exportSnapshot(): CredentialSnapshot {
    const account = musicAccount();
    const accounts: AccountBackup[] = [];
    for (const platform of ['wy', 'tx']) {
      const cookie: string = account.cookieOf(platform);
      if (cookie.length > 0) {
        accounts.push({ platform: platform, cookie: cookie, nickname: account.nicknameOf(platform), vip: account.vipOf(platform) });
      }
    }
    const dav = WebDavSettings.getInstance();
    return { version: 1, accounts: accounts, downloadDirUri: DownloadSettings.getInstance().getDownloadDirUri(),
      webdav: { url: dav.getUrl(), username: dav.getUsername(), password: dav.getPassword(), syncDir: dav.getSyncDir(),
        readTags: dav.getReadTags(), autoSync: dav.isAutoSync(), periodicSync: dav.isPeriodicSync(), periodicMinutes: dav.getPeriodicMinutes() } };
  }
  static validateSnapshot(data: CredentialSnapshot): boolean {
    if (data === null || typeof data !== 'object' || data.version !== 1 || !Array.isArray(data.accounts) || data.accounts.length > 2 ||
      typeof data.downloadDirUri !== 'string' || data.downloadDirUri.length > 8192) { return false; }
    const platforms: string[] = [];
    for (const account of data.accounts) {
      if (account === null || typeof account !== 'object' || !['wy', 'tx'].includes(account.platform) || platforms.includes(account.platform) ||
        typeof account.cookie !== 'string' || account.cookie.length > 65536 || typeof account.nickname !== 'string' ||
        typeof account.vip !== 'string') { return false; }
      platforms.push(account.platform);
    }
    const dav: DavBackup = data.webdav;
    return dav !== null && dav !== undefined && typeof dav === 'object' && typeof dav.url === 'string' &&
      (dav.url.length === 0 || /^https?:\/\//i.test(dav.url)) && typeof dav.username === 'string' && typeof dav.password === 'string' &&
      typeof dav.syncDir === 'string' && typeof dav.readTags === 'boolean' && typeof dav.autoSync === 'boolean' &&
      typeof dav.periodicSync === 'boolean' && [0, 15, 30, 60, 180].includes(dav.periodicMinutes);
  }
  static async applySnapshot(data: CredentialSnapshot): Promise<CredentialRestoreResult> {
    if (!CredentialSync.validateSnapshot(data)) { throw new Error('账号与目录备份格式无效'); }
    let applied: number = 0;
    for (const account of data.accounts) {
      if (musicAccount().restoreLogin(account.platform, account.cookie, account.nickname, account.vip)) { applied++; }
    }
    const dav = WebDavSettings.getInstance();
    // Apply connection last in the caller, after all reads from the original server finish.
    if (data.webdav.url.length > 0) {
      dav.setUrl(data.webdav.url); dav.setUsername(data.webdav.username); dav.setPassword(data.webdav.password);
      dav.setSyncDir(data.webdav.syncDir); dav.setReadTags(data.webdav.readTags); dav.setAutoSync(data.webdav.autoSync);
      dav.setPeriodicSync(data.webdav.periodicSync, data.webdav.periodicMinutes); applied++;
    }
    const uri: string = data.downloadDirUri;
    let needsSelection: boolean = false;
    if (uri.length > 0) {
      // Permission grants are OS-owned. A URI alone never grants access on another device.
      try {
        const policies: fileShare.PolicyInfo[] = [{ uri: uri, operationMode: fileShare.OperationMode.WRITE_MODE }];
        const granted: boolean[] = await fileShare.checkPersistentPermission(policies);
        if (granted.length > 0 && granted[0]) {
          await fileShare.activatePermission(policies);
          DownloadSettings.getInstance().learnDownloadDir(uri); applied++;
        } else { needsSelection = true; }
      } catch (_) { needsSelection = true; }
    }
    return { applied: applied, downloadNeedsSelection: needsSelection };
  }
}
