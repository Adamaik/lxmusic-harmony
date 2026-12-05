import { C_ICON } from './Theme';

/**
 * 单行「跑马灯文本」—— 放不下时滚动，放得下时就是一行静止的字
 *
 * 两种模式：
 *   - `repeat = true`：滚完一遍回到开头，**一直循环**（播放页第一行的歌名 / 别名用）；
 *   - `repeat = false`：**只滚一遍就停住**（播放页第三行的关联出处用）——
 *     出处是一整句说明，滚一遍看全就够了，一直循环反而晃眼。
 *
 * 为什么单独做一个组件，而不是直接在播放页里写 `Text().textOverflow(MARQUEE)`：
 *
 * 1. **播放页每秒都在刷新**（进度条、缓冲、歌词）。父页面每次重建都会把 Text 的属性
 *    重新算一遍；滚动中的跑马灯一旦被当成「属性更新」处理，默认策略会把它打回起点、
 *    甚至停住。把这一段拆成独立组件后，父页面重建时只要 `text` 等 @Prop 没变，
 *    这个组件就不会重建，滚动状态得以一直续下去。
 * 2. 跑马灯的参数必须显式给全：`loop`（循环次数）与
 *    `marqueeUpdatePolicy: PRESERVE_POSITION`（属性更新时保留当前位置，不回到起点）。
 * 3. 两个用它的地方（播放页第一行歌名、第三行出处）共用同一份实现，只是循环次数不同。
 *
 * `scroll = false` 时退回普通的一行省略号文本（播放页开关关掉时用）。
 */
@Component
export struct MarqueeText {
  /** 要显示 / 滚动的文字 */
  @Prop text: string = '';
  @Prop fontSize: number = 14;
  @Prop weight: FontWeight = FontWeight.Normal;
  @Prop color: ResourceColor = C_ICON;
  /** 要不要跑马灯（false = 省略号截断） */
  @Prop scroll: boolean = true;
  /** true = 无限循环；false = 只滚一遍就停（默认） */
  @Prop repeat: boolean = false;
  /** 读屏文案（空 = 直接念 text；出处那一行用它加「关联出处：」前缀） */
  @Prop a11yText: string = '';

  /**
   * 跑马灯配置：两种模式各建一次（对象要固定，不能在 build 里现写）
   *
   * `loop` 显式写：<= 0 才是无限循环，不写时有的系统版本按「滚 1 次」处理；
   * 两个对象分别对应「只滚一遍」与「一直循环」，父页面重建时引用不变，不会重新应用。
   */
  private onceOptions: TextMarqueeOptions = {
    start: true,
    step: 4,
    loop: 1,
    fromStart: true,
    marqueeUpdatePolicy: MarqueeUpdatePolicy.PRESERVE_POSITION,
  };
  private repeatOptions: TextMarqueeOptions = {
    start: true,
    step: 4,
    loop: -1,
    fromStart: true,
    marqueeUpdatePolicy: MarqueeUpdatePolicy.PRESERVE_POSITION,
  };

  private options(): TextMarqueeOptions {
    return this.repeat ? this.repeatOptions : this.onceOptions;
  }

  private overflow(): TextOverflowOptions {
    if (this.scroll) {
      return { overflow: TextOverflow.MARQUEE };
    }
    return { overflow: TextOverflow.Ellipsis };
  }

  build() {
    Text(this.text)
      .fontSize(this.fontSize)
      .fontWeight(this.weight)
      .fontColor(this.color)
      .maxLines(1)
      .width('100%')
      .textAlign(TextAlign.Start)
      .textOverflow(this.overflow())
      .marqueeOptions(this.options())
      .accessibilityText(this.a11yText.length > 0 ? this.a11yText : this.text)
  }
}
