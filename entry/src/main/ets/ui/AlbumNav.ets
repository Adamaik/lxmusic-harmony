import { isAlbumSupported } from '../core/music/MusicList';

/**
 * 「点专辑名 → 专辑页」的统一入口
 *
 * 与 ui/ArtistNav.ets 是同一个思路：会显示专辑名的地方（先只有全屏播放页第三行）
 * 不该各自知道页面栈怎么开、播放页那个全屏模态要不要先收起来 —— 那是壳层
 * `pages/Index.ets` 的事。所以这里只负责把「谁点了哪张专辑」报上去，
 * 壳层启动时用 `register()` 交进来一个处理函数；没注册时（单页预览之类）
 * 什么都不做，不会崩。
 *
 * 参数用基本类型逐个传，不打包对象：`@Prop` 与路由都只吃基本类型，
 * 打包成一个对象到了壳层还得再拆一遍，反而多一层。
 */
export type AlbumOpenHandler = (source: string, albumId: string, albumName: string,
  singer: string, cover: string) => void;

export class AlbumNav {
  private static instance: AlbumNav | null = null;

  static getInstance(): AlbumNav {
    if (AlbumNav.instance === null) {
      AlbumNav.instance = new AlbumNav();
    }
    return AlbumNav.instance;
  }

  private handler: AlbumOpenHandler | null = null;

  /** 壳层注册（pages/Index.ets 的 aboutToAppear）；重复注册以后一次为准 */
  register(handler: AlbumOpenHandler): void {
    this.handler = handler;
  }

  /**
   * 这一行的专辑名能不能点
   *
   * 三个条件缺一不可：壳层注册了处理函数（能开页）、这张专辑有平台 id（取得到歌）、
   * 平台有内置实现（酷我 / 酷狗 / 咪咕 / QQ / 网易）。本地歌、云端歌、汽水音乐
   * （没有专辑接口）以及从没在线解析过的老条目都不可点 —— 点了必然失败，
   * 不如保持一行灰字，与改之前一样。
   */
  canOpen(source: string, albumId: string): boolean {
    return this.handler !== null && albumId.trim().length > 0 && isAlbumSupported(source);
  }

  /**
   * 点了一张专辑
   *
   * @param source    这首歌的来源平台（专辑 id 与歌曲 id 同平台才有意义）
   * @param albumId   平台专辑 id（QQ 是专辑 mid）
   * @param albumName 专辑名（专辑页头部直接显示，不再请求详情）
   * @param singer    专辑歌手（播放页那一行，可能多位；与歌手页同一个口径）
   * @param cover     封面兜底（酷我专辑接口不带封面时用这张）
   */
  open(source: string, albumId: string, albumName: string, singer: string, cover: string): void {
    if (this.handler === null || albumId.trim().length === 0) {
      return;
    }
    this.handler(source, albumId.trim(), albumName, singer, cover);
  }
}
