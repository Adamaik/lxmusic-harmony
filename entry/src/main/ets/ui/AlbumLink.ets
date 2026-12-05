import { C_TEXT_SUB, C_TEXT_WEAK, F_SUB } from './Theme';
import { AlbumNav } from './AlbumNav';
import { I_CHEVRON_RIGHT, IconGlyph } from './Icons';

/**
 * 「专辑名」的那一小块字（播放页第三行）
 *
 * 长相与行为跟 ui/Widgets.ets 的 `SingerLink` 对齐：一行字 + 一枚小尖角，
 * 能点时提亮一档、不能点时保持灰字（本地歌 / 云端歌 / 汽水音乐没有专辑接口，
 * 或这一条没有专辑 id —— 它们点了必然失败，不如不装出能点的样子）。
 *
 * 为什么单开一个组件而不是把专辑名塞进 SingerLink：那一行的点击是「进歌手页」，
 * 两段字共用一个热区会让用户点专辑却进了歌手页。分成两个组件，两段各自有热区，
 * 中间用 `·` 分开（见 views/PlayerView.ets 那一行的拼法）。
 */
@Component
export struct AlbumLink {
  /** 专辑名（空串 = 不显示，调用方整块不画） */
  @Prop album: string = '';
  /** 平台专辑 id（空串 = 认不出，不可点） */
  @Prop albumId: string = '';
  /** 这首歌的来源平台：点它时去哪个平台取专辑里的歌 */
  @Prop source: string = '';
  /** 专辑歌手那一行原文（进专辑页后点歌手名还要用；可能多位） */
  @Prop singer: string = '';
  /** 封面兜底（酷我专辑接口不带封面，页头与列表要用这张） */
  @Prop cover: string = '';
  /** 字号：播放页那一行是 13.5 */
  @Prop fontSize: number = F_SUB;
  /** 深色底上用另一组颜色（与 SingerLink 的 onDark 同一个口径） */
  @Prop onDark: boolean = false;
  /** 右尖角大小（0 = 不画） */
  @Prop chevronSize: number = 11;

  private linkable(): boolean {
    return this.album.length > 0 && AlbumNav.getInstance().canOpen(this.source, this.albumId);
  }

  /** 可点时把字提亮一档（「这里能点」），不可点时保持原来的灰 */
  private textColor(): ResourceColor {
    if (this.onDark) {
      return this.linkable() ? '#E8FFFFFF' : '#A6FFFFFF';
    }
    return this.linkable() ? C_TEXT_SUB : C_TEXT_WEAK;
  }

  private chevronColor(): ResourceColor {
    return this.onDark ? '#A6FFFFFF' : C_TEXT_WEAK;
  }

  build() {
    Row({ space: 2 }) {
      Text(this.album)
        .fontSize(this.fontSize)
        .fontColor(this.textColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Start)
      if (this.linkable() && this.chevronSize > 0) {
        IconGlyph({ symbol: I_CHEVRON_RIGHT, iconSize: this.chevronSize, color: this.chevronColor() })
          .accessibilityLevel('no')
      }
    }
    .constraintSize({ maxWidth: '100%' })
    .flexShrink(1)
    .onClick(() => {
      if (this.linkable()) {
        AlbumNav.getInstance().open(this.source, this.albumId, this.album, this.singer, this.cover);
      }
    })
    // 读屏：能点就把「点按做什么」说清楚；不能点就只念专辑名
    .accessibilityText(this.linkable() ? `${this.album}，点按查看这张专辑的全部歌曲` : this.album)
    .accessibilityLevel('yes')
  }
}
