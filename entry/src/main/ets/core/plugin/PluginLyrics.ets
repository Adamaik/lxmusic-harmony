import { PluginRegistry } from './PluginRegistry';
import { PluginHost } from './PluginHost';
import { PlatformLyric } from '../music/PlatformLyric';
import { SongItem } from '../player/PlaySession';
import { PluginRecord } from './PluginTypes';
import { DiagnosticLog } from '../diagnostics/DiagnosticLog';

/** Explicitly enabled providers only; failures fall through to the existing lyric chain. */
export async function fetchPluginLyric(item: SongItem, cancelled: () => boolean): Promise<PlatformLyric> {
  const empty: PlatformLyric = { lyric: '', tlyric: '' };
  const providers = PluginRegistry.getInstance().list().filter((record: PluginRecord) => record.enabled
    && record.manifest.capabilities.includes('lyrics.fetch'));
  const deadline: number = Date.now() + 5000;
  for (const provider of providers.slice(0, 3)) {
    if (cancelled() || Date.now() >= deadline) { return empty; }
    const id: string = provider.manifest.id;
    try {
      const input: Record<string, string> = { 'id': item.id, 'name': item.name, 'singer': item.singer,
        'source': item.source, 'musicInfoJson': item.musicInfoJson };
      const text: string = await PluginHost.getInstance().invoke(id, 'lyrics.fetch', JSON.stringify(input), Math.min(2000, deadline - Date.now()));
      if (cancelled()) { return empty; }
      const result = JSON.parse(text) as PlatformLyric;
      if (result === null || typeof result.lyric !== 'string' || result.lyric.length > 131072
        || (result.tlyric !== undefined && typeof result.tlyric !== 'string')) { throw new Error('歌词插件返回格式无效'); }
      if (/\[\d{1,3}:\d{2}(?:[.:]\d+)?\]/.test(result.lyric)) {
        return { lyric: result.lyric, tlyric: result.tlyric || '' };
      }
    } catch (error) {
      DiagnosticLog.getInstance().event('warn', 'plugin', 'lyrics.fallback', {
        'pluginId': id, 'songId': item.id, 'error': (error as Error).message,
      });
    }
  }
  return empty;
}
