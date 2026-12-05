import { ARTIST_PLATFORMS } from '../core/music/MusicArtist';
import { C_TEXT_SUB, C_TEXT_WEAK, F_SUB } from './Theme';
import { ArtistNav } from './ArtistNav';
import { SingerLink } from './Widgets';

/**
 * 列表行第二行：「歌手 - 关联出处」
 *
 * 第一行只有「歌名 (别名)」；「TV动画《最后可以再拜托您一件事吗》片头曲」这种关联出处
 * 接在这里的歌手名后面（数据见 core/music/SongMeta.songCreditText）。
 *
 * 拿不到出处时（本地歌没标签、旧数据缺字段、或设置里关掉了这一项）**原样退回**
 * {@link SingerLink} —— 也就是说没有出处的那些行与改动前逐像素一样，
 * 点歌手进聚合页、右边的箭头这些原有行为都还在。
 *
 * 为什么不是「SingerLink + 一段文字」两段拼起来：那一行在歌单详情、搜索、队列三处的
 * 父容器各不相同（Column / 带 Blank 的 Row / 带权重的小列），塞一个带权重的子组件会把
 * 原有的右对齐排版挤乱。这里合成一段文本，尺寸行为与 SingerLink 相同
 * （`maxLines(1)` + `flexShrink(1)`），换到哪儿都不会改变原有版式。
 *
 * 代价是带上出处时不再画那枚右箭头（一段文本里画不了图标），点击进歌手页的行为保留。
 */
@Component
export struct SongByline {
  /** 歌手那一行的原文，可能是一位，也可能是「周杰伦、方文山」多位 */
  @Prop singer: string = '';
  /** 这首歌的来源平台：点它时先去哪个平台认人（认不到会自动换别的平台） */
  @Prop source: string = '';
  /** 关联出处（TV动画《…》片头曲）；空串 = 不显示，退回原来的「只有歌手」 */
  @Prop credit: string = '';
  /** 字号：各处行的样式不一样（列表行 12.5、播放页那一行 13.5） */
  @Prop fontSize: number = F_SUB;
  /** 深色底上用另一组颜色（与 SingerLink 的 onDark 同一个口径） */
  @Prop onDark: boolean = false;

  private linkable(): boolean {
    return this.singer.length > 0 && ARTIST_PLATFORMS.includes(this.source)
      && ArtistNav.getInstance().canOpen(this.singer);
  }

  /** 可点时把字提亮一档（「这里能点」），不可点时保持原来的灰 */
  private textColor(): ResourceColor {
    if (this.onDark) {
      return this.linkable() ? '#E8FFFFFF' : '#A6FFFFFF';
    }
    return this.linkable() ? C_TEXT_SUB : C_TEXT_WEAK;
  }

  private caption(): string {
    return `${this.singer} - ${this.credit}`;
  }

  build() {
    if (this.credit.length > 0) {
      Text(this.caption())
        .fontSize(this.fontSize)
        .fontColor(this.textColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Start)
        .constraintSize({ maxWidth: '100%' })
        .flexShrink(1)
        .onClick(() => {
          if (this.linkable()) {
            ArtistNav.getInstance().open(this.source, this.singer);
          }
        })
        // 读屏：能点就把「点按做什么」说清楚；不能点就只念这一行
        .accessibilityText(this.linkable()
          ? `${this.caption()}，点按查看这位歌手的全部歌曲`
          : this.caption())
        .accessibilityLevel('yes')
    } else {
      SingerLink({ singer: this.singer, source: this.source, fontSize: this.fontSize, onDark: this.onDark })
    }
  }
}
