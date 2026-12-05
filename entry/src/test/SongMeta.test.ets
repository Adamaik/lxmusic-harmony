import { describe, it, expect } from '@ohos/hypium';
import { songMetaOf } from '../main/ets/core/music/SongMeta';
import { SongMetaStore } from '../main/ets/core/music/SongMetaStore';

export default function songMetaTest() {
  describe('songMetaTest', () => {
    it('readsSideTableUpdatesImmediately', 0, () => {
      const json: string = '{"source":"wy","songmid":"song-meta-regression"}';
      const store: SongMetaStore = SongMetaStore.getInstance();
      store.remember(json, 'first alias', 'first subtitle');
      expect(songMetaOf('track', json).alias).assertEqual('first alias');
      store.remember(json, 'new alias', 'new subtitle');
      const updated = songMetaOf('track', json);
      expect(updated.alias).assertEqual('new alias');
      expect(updated.subtitle).assertEqual('new subtitle');
    });
  });
}
