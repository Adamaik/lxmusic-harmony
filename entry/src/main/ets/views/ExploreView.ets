/**
 * 探索 · 心动模式刷歌页（底部页签）
 *
 * 交互（照抖音，单向不可回退）：
 *   - 进页面 / 每次换歌：自动播放当前这首
 *   - **竖向 Swiper** 翻页：下滑到下一首；翻过去就回不来（往上滑会被强制拉回当前页）
 *   - 下滑 = 跳过这首 = 不喜欢（回写强负反馈）
 *   - 双击封面 = 喜欢（收藏 + 强正反馈），单击 = 播放/暂停
 *   - 一首放完播放器自动切下一首时，页面跟着走，并把上一首记成「自然播完」而非跳过
 *
 * 为什么用 Swiper 而不是在根容器上挂 PanGesture：
 *   这套页面在 HdsTabs → TabContent 里，根容器的 PanGesture 实测拿不到事件
 *   （无论下滑多长都不触发）。Swiper 是框架自己在管的翻页容器，项目里
 *   EchoView / PlayerView 都用它，滑动可靠；「不能回翻」在 onChange 里做，
 *   发现用户往回滑就把下标强制拨回来。
 *
 * 数据分工见 core/heart/HeartRadio：画像来自本地历史 + 收藏 + 本地曲库，
 * 候选来自全网目录层（榜单 / 推荐歌单 / 艺人作品）召回的几百首；批次只在后台懒加载，
 * 界面不显示「第几批 / 共几首」。
 */

import { K_FAVORITE_IDS } from '../core/player/FavoriteIndex';
import { K_CURRENT_ID, K_PLAYER_STATUS, PlaySession, SongItem } from '../core/player/PlaySession';
import { ListenTracker } from '../core/history/ListenTracker';
import { ExploreCard, HeartRadio, sharedHeartRadio } from '../core/heart/HeartRadio';
import { HeartPick } from '../core/heart/HeartTypes';
import { CoverStore } from '../core/music/CoverStore';
import { C_RED, F_SUB } from '../ui/Theme';
import { CoverArt, EmptyState } from '../ui/Widgets';
import { I_CHEVRON_DOWN, I_DISC, I_HEART, I_HEART_FILLED, I_PAUSE, I_PLAY } from '../ui/Icons';

/**
 * 探索页卡片的懒加载数据源
 *
 * 以前 Swiper 里用 ForEach 一次性建 20 页：每页都是一张「全屏封面 + blur(48) + 阴影」，
 * 光挂载就要做 20 次全屏模糊 —— 真机上直接出现
 * ArkUI request vsync, but no vsync received in 3 seconds，也就是用户感觉到的「一滑就卡」。
 * 换成 LazyForEach 之后只挂当前页和左右各一页，模糊只算 3 次。
 */
class ExploreCardSource implements IDataSource {
  private data: ExploreCard[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.data.length;
  }

  getData(index: number): ExploreCard {
    return this.data[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const pos: number = this.listeners.indexOf(listener);
    if (pos >= 0) {
      this.listeners.splice(pos, 1);
    }
  }

  /** 整表替换（卡片变动的六个地方都走它） */
  reset(items: ExploreCard[]): void {
    this.data = items;
    for (const listener of this.listeners) {
      listener.onDataReloaded();
    }
  }
}

/** 一批多少首（只在后台懒加载时用，界面不显示） */
const BATCH_SIZE: number = 20;
/** 滑到还剩几首时提前续批 */
const REFILL_AHEAD: number = 3;
/** 双击喜欢后那颗大红心停留多久（毫秒） */
const HEART_FLASH_MS: number = 650;

@Component
export struct ExploreView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /**
   * 本页是不是**当前页签**（由壳层 pages/Index.ets 按 activeTabKey 传进来）
   *
   * 这一页本来是「一进来就自动起播」的（心动模式），但页签内容会被框架提前挂载：
   * 冷启动时「探索」虽然不可见、也会走一遍 aboutToAppear，于是它抢先把心动那首播出来，
   * 把用户正在听的歌顶掉（群里报的「第一次进软件点开我的，稳定触发探索里的歌」）。
   * 现在自动起播只在「真的切到探索」且「本来没在放任何东西」时才发生，
   * 见 maybeAutoPlay。
   */
  @Prop @Watch('onActiveChanged') active: boolean = false;
  @State cards: ExploreCard[] = [];
  /** 当前是第几张；只增不减 —— 翻过去的回不来 */
  @State index: number = 0;
  @State loading: boolean = false;
  /** 双击喜欢后的短暂红心 */
  @State heartFlash: boolean = false;
  /**
   * 当前这张是否已收藏（必须是被 @State 跟踪的值）
   *
   * 以前直接调 adio.isLiked(item) 在 build 里算：那不是响应式数据，收藏状态变了
   * 也不会触发重绘 —— 所以点了红心不变红。现在点完显式更新这个状态。
   */
  @State likedNow: boolean = false;
  @StorageLink(K_FAVORITE_IDS) @Watch('onFavoritesChanged') favIds: string[] = [];
  @StorageLink(K_CURRENT_ID) @Watch('onCurrentChanged') currentId: string = '';
  @StorageLink(K_PLAYER_STATUS) @Watch('onPlayerStatusChanged') playerStatus: string = 'idle';
  private radio: HeartRadio = sharedHeartRadio();
  private swiper: SwiperController = new SwiperController();
  /** 懒加载数据源（与 this.cards 保持同步，见 applyCards） */
  private source: ExploreCardSource = new ExploreCardSource();
  /** 自己拨动 Swiper 时不要被 onChange 当成用户滑动 */
  private ownedId: string = '';
  private ownedSince: number = 0;

  private seedFromCurrent(): void {
    const current = PlaySession.getInstance().current;
    if (!this.active || current === null || current.id === this.ownedId) { return; }
    /*
     * 只换种子，**不做重排**。
     *
     * 重排一次要 4.2 秒（日志 erankUpcoming 20 张 → 20 张，用时 4273ms）：
     * 它走 atch(20) → MMR 选批，Among 800 个候选上反复算 128 维余弦。
     * 换页签这个动作根本不值得付这个代价 —— 当前这屏卡片继续显示、继续能播，
     * 下次滑动或补货时自然会用新的种子重新排。
     */
    this.radio.setSessionSeed(current);
  }

  private finishCurrent(swiped: boolean): void {
    const card = this.card();
    if (card === null || card.item.id !== this.ownedId) { return; }
    const record = ListenTracker.getInstance().takeFeedback(this.ownedId, this.ownedSince);
    this.ownedId = '';
    if (record !== null) {
      this.radio.finishListen(card.item, record.playedMs, record.durationMs, swiped);
    }
  }

  private snapping: boolean = false;
  /** 正在重建候选池：避免「刷完了」时并发拉起多次 refresh */
  private refilling: boolean = false;
  /** 引擎预热只跑一次（重复进入页面时不要重入） */
  private warming: boolean = false;

  /**
   * 首屏「接着上次」：从上次播放队列里取当前这首往后最多 20 首
   *
   * 不再用「池子里排好的前 20 首」当快照 —— 那等于每次开屏都塞一份新的每日推荐。
   * 你真正想接着听的是**上次没听完的那一段**：PlaySession 启动时已经恢复 queue/index，
   * 这里直接取，连文件都不用读。
   */
  private resumeCards(): SongItem[] {
    const queue: SongItem[] = PlaySession.getInstance().queue;
    if (queue.length === 0) {
      return [];
    }
    let start: number = PlaySession.getInstance().currentIndex;
    if (start < 0 || start >= queue.length) {
      start = 0;
    }
    const out: SongItem[] = [];
    for (let i = start; i < queue.length && out.length < 20; i++) {
      out.push(queue[i]);
    }
    return out;
  }

  aboutToAppear(): void {
    this.seedFromCurrent();
    /*
     * 1) 首屏快照：直接摆上次排好的那 20 首，**不建向量库、不打分**。
     *    以前这里调 `prepareCached()`，它要把一千多首候选编码成向量（真机 1~2 秒），
     *    正好卡在点进页面的那一下 —— 这就是「预加载了还是卡 2~3 秒」的原因。
     *    快照只是「先给你看」，点哪首都能立刻播；真正的打分在下面 warmUp 里做。
     */
    const quick: SongItem[] = this.resumeCards();
    if (quick.length > 0) {
      const cards: ExploreCard[] = [];
      for (const song of quick) {
        const pick: HeartPick = new HeartPick();
        cards.push(new ExploreCard(song, pick));
      }
      this.applyCards(cards);
      this.loading = false;
      this.refreshLikedNow();
    } else {
      this.loading = true;
    }
    // 2) 让首帧先画出来，再做重活（引擎建库 + 后台刷新）
    setTimeout(() => {
      void this.warmUp();
    }, 16);
    this.maybeAutoPlay();
  }

  /**
   * 引擎预热：建向量库 → 出正式的第一批 → 后台刷新候选池
   *
   * 分两步（先缓存的池子、再网络刷新）是为了「进页面先有歌、几秒后换成更好的」，
   * 而不是让用户盯着 loading 等一次全网召回。
   */
  private async warmUp(): Promise<void> {
    if (this.warming) {
      return;
    }
    this.warming = true;
    try {
      const cachedAt: number = Date.now();
      // 分片建库：每 120 首让出一次事件循环，主线程不会再被占满 3 秒
      const cached: number = await this.radio.prepareCached();
      console.info('explore: prepareCached ' + cached + ' songs in ' + (Date.now() - cachedAt) + 'ms');
    if (cached > 0) {
      this.loading = false;
      if (this.cards.length === 0) {
        this.applyCards(this.radio.batch(BATCH_SIZE));
        this.refreshLikedNow();
        this.jumpTo(0);
      }
    }
      // 3) 后台再拉一批新的替换池子；成功且当前还没歌才补第一批
      const fresh: number = await this.radio.refresh();
      if (fresh > 0 && this.cards.length === 0) {
        this.loading = false;
        this.applyCards(this.radio.batch(BATCH_SIZE));
        this.refreshLikedNow();
        this.jumpTo(0);
      } else if (fresh > 0 && this.cards.length > 0) {
        /*
         * 首屏用的是上次的缓存快照：**别替换**，把新池子里的下一批「接到后面」。
         * 这样正在放的那首不会被打断，用户也能从缓存曲目自然过渡到新召回的歌。
         */
        const more: ExploreCard[] = this.radio.batch(BATCH_SIZE);
        if (more.length > 0) {
          this.applyCards(this.cards.concat(more));
          PlaySession.getInstance().appendToQueue(more.map((card: ExploreCard): SongItem => card.item));
        }
      }
      this.loading = false;
      this.maybeAutoPlay();
    } catch (e) {
      this.loading = false;
    } finally {
      this.warming = false;
    }
  }

  /** 页签切换：切到探索这一栏时才考虑自动起播 */
  private onActiveChanged(): void {
    this.seedFromCurrent();
    this.maybeAutoPlay();
  }

  /**
   * 心动模式的「自动起播」——只在**两个条件同时成立**时才真的播
   *
   * 1. `active`：本页是当前页签。页签内容会被框架提前挂载（冷启动时「探索」不可见也会
   *    aboutToAppear），条件不放宽就会被判成「一进软件就自动放歌」，还会顶掉用户的播放；
   * 2. 播放器**不是在放**：只在 `idle/stopped/paused` 时接手。正在放的歌不许被打断 ——
   *    这是群里反馈的那个 bug 的另一半（用户听着歌切页签，歌被换掉了）。
   *    「暂停」不算在放：上次退出留下的暂停态很常见，用户主动点进探索时应该直接开始心动模式。
   */
  private maybeAutoPlay(): void {
    if (!this.active || this.cards.length === 0) {
      return;
    }
    if (this.playerStatus === 'playing' || this.playerStatus === 'loading') {
      return;
    }
    this.playCurrent();
  }

  private card(): ExploreCard | null {
    if (this.index < 0 || this.index >= this.cards.length) {
      return null;
    }
    return this.cards[this.index];
  }

  /** 无声地把 Swiper 拨到某页（不触发「用户滑动」的处理） */
  private jumpTo(target: number): void {
    if (target < 0 || target >= this.cards.length || target === this.index) {
      return;
    }
    this.snapping = true;
    this.index = target;
    this.swiper.changeIndex(target);
    this.snapping = false;
  }

  /** 播放当前这张（换歌时 setQueueAndPlay 本身就打断了上一首） */
  private playCurrent(): void {
    const card: ExploreCard | null = this.card();
    if (card === null) {
      return;
    }
    const queue: SongItem[] = [];
    for (let i = 0; i < this.cards.length; i++) {
      queue.push(this.cards[i].item);
    }
    this.ownedSince = Date.now();
    this.ownedId = card.item.id;
    PlaySession.getInstance().setQueueAndPlay(queue, this.index);
    /*
     * 播放列表拉到底时自动补歌：`setQueueAndPlay` 会把两个加载器都清掉（防止把探索的
     * 候选追加到别人的歌单队列上），所以每换一次队列都要重新注册。
     */
    PlaySession.getInstance().setQueueExtend(
      (count: number): Promise<SongItem[]> => this.extendFromQueue(count));
    this.radio.played(card.item.id);
  }

  /**
   * 点播放钮
   *
   * 关键：**只有在放的正是这一张时才去 toggle**。以前这里无条件 `PlaySession.toggle()`，
   * 于是「别处正在放别的歌」时点探索页的播放钮，暂停/继续的其实是别人的歌 ——
   * 用户看到的是「点了探索的歌，响的是另一首，或者干脆把另一首暂停了」。
   *
   * 现在：不是这一张 → 直接切到这一张播；就是这一张 → 才做播放/暂停切换。
   * 图标仍然按全局播放状态画（别处有歌在放时显示暂停），这与用户预期一致。
   */
  private togglePlay(): void {
    const card: ExploreCard | null = this.card();
    if (card === null) {
      return;
    }
    if (this.currentId !== card.item.id) {
      // 正在放的不是这张：切歌（不碰别人的播放状态，setQueueAndPlay 本身就是打断并重排）
      this.playCurrent();
      return;
    }
    PlaySession.getInstance().toggle();
  }

  private playing(): boolean {
    return this.playerStatus === 'playing';
  }

  private isFav(item: SongItem): boolean {
    return this.radio.isLiked(item);
  }

  /** 收藏列表变了（播放器里取消收藏等）：画像同步扣掉那一笔正反馈 */
  private onFavoritesChanged(): void {
    this.radio.syncLikes();
    // 在播放页取消/添加收藏后，探索页这颗心要立刻跟上
    this.refreshLikedNow();
  }

  /**
   * 用户翻页（Swiper 回调）
   *
   * - 往后滑：上一首没被喜欢过 = 不喜欢 → 强负反馈；前进、自动播、后台续批
   * - 往前滑：**不允许回翻**，立刻把 Swiper 拨回当前页
   */
  private onSwipe(next: number): void {
    if (this.snapping || next === this.index) {
      return;
    }
    if (next < this.index) {
      // 用户想回翻：拨回当前页
      this.snapping = true;
      const current: number = this.index;
      this.swiper.changeIndex(current);
      this.snapping = false;
      return;
    }
    this.finishCurrent(true);
    const upcoming = this.radio.rerankUpcoming(this.cards.slice(next));
    this.applyCards(this.cards.slice(0, next).concat(upcoming));
    this.index = next;
    this.playCurrent();
    this.refreshLikedNow();
    if (this.cards.length - this.index <= REFILL_AHEAD) {
      this.refill();
    }
  }

  /**
   * 取下一批候选并塞进 cards，返回新增的歌（**不碰播放队列**）
   *
   * 拆出来是为了两处复用：播放到队尾时（refill）和用户把播放列表拉到底时（extendFromQueue）。
   */
  private takeNextBatch(size: number): SongItem[] {
    if (!this.radio.isReady || this.radio.exhausted || size <= 0) {
      return [];
    }
    const more: ExploreCard[] = this.radio.batch(size);
    if (more.length === 0) {
      return [];
    }
    this.applyCards(this.cards.concat(more));
    const items: SongItem[] = [];
    for (const card of more) {
      items.push(card.item);
    }
    return items;
  }

  /**
   * 后台懒加载下一批：剩余不多时悄悄续上，界面不显示批次
   *
   * 两件事都必须做，少一件都会「放完就停」：
   *   1. `cards` 追加——界面才有下一张可滑；
   *   2. `PlaySession.appendToQueue`——**播放队列也要跟着长**。playCurrent 只把当时
   *      那一批塞进了队列，不追加的话放到最后一首播放器就 stopped，界面上再多卡片
   *      也没人播（这就是「20 首放完不刷新」的直接原因）。
   */
  /** 改 cards 的唯一入口：同时同步懒加载数据源，避免两处状态不一致 */
  private applyCards(next: ExploreCard[]): void {
    this.cards = next;
    this.source.reset(next);
  }

  private refill(): void {
    if (!this.radio.isReady) {
      return;
    }
    if (this.radio.exhausted) {
      // 池子被刷完了：去拉一批新候选再续，而不是干等到用户手动刷新
      void this.refillFromFreshPool();
      return;
    }
    const items: SongItem[] = this.takeNextBatch(BATCH_SIZE);
    if (items.length > 0) {
      PlaySession.getInstance().appendToQueue(items);
    }
  }

  /**
   * 播放列表被拉到底（PlayQueueSheet 触发）：按需再要 `count` 首
   *
   * 与 refill 的区别只是触发源和批量：那边是播放进行到队尾（一次 20 首，用户看不见），
   * 这边是用户手指还停在列表上（一次几首，避免列表整体重建导致滚动卡顿）。
   * 候选池刷完时先重建池子再取，避免「拉到底没反应」。
   */
  private async extendFromQueue(count: number): Promise<SongItem[]> {
    if (!this.radio.isReady) {
      return [];
    }
    if (this.radio.exhausted) {
      try {
        await this.radio.refresh();
      } catch (e) {
        return [];
      }
    }
    return this.takeNextBatch(count);
  }

  /** 候选池刷完了：后台重建池子，成功后再补一批（失败就等下次滑动/播完再试） */
  private async refillFromFreshPool(): Promise<void> {
    if (this.refilling) {
      return;
    }
    this.refilling = true;
    try {
      const fresh: number = await this.radio.refresh();
      if (fresh > 0) {
        this.refill();
      }
    } catch (e) {
      // 网络失败不是致命错：保持现有队列，下次触发再试
    } finally {
      this.refilling = false;
    }
  }

  /** 播放器切歌时跟上页面（自然播完 = 中等正反馈，不是跳过） */
  private onCurrentChanged(): void {
    if (this.currentId.length === 0) {
      return;
    }
    const next: number = this.indexOfCard(this.currentId);
    if (next === this.index || this.currentId === this.ownedId) { return; }
    // 这首歌不在卡片里（别处起的歌 / 队列被换过）：不跟，也不要把当前这张的反馈记到它头上
    if (next < 0) {
      return;
    }
    const owned = this.ownedId.length > 0;
    this.finishCurrent(false);
    if (owned) {
      this.ownedId = this.currentId;
      this.ownedSince = 0;
      this.radio.played(this.currentId);
    }
    /*
     * 一定要跳，不区分往前还是往后。
     *
     * 以前这里写的是 `if (next > this.index)` —— 顺序播放没问题（下一首永远在后面），
     * 但**随机播放的下一首可以是任意一张**，抽到前面的卡片时界面就停着不动，
     * 播放器却在放另一首：卡片、进度、当前歌三者对不上。这就是那个 bug 的根因。
     */
    this.jumpTo(next);
    this.refreshLikedNow();
    // 自然播到后半段也要补货：之前只在「滑动」里补，顺序播放到第 20 首就断了
    if (this.cards.length - this.index <= REFILL_AHEAD) {
      this.refill();
    }
  }

  /**
   * 队列真的放到底了（播放器 stopped）
   *
   * 顺序播放到最后一首时不会再触发 `onCurrentChanged`，所以单靠那边补货仍然会停。
   * 这里兜一层：补一批、跳下一张、接着放。
   *
   * 只在「还是我们自己那首歌停在队尾」时接手 —— 用户主动停止（current 被清空）
   * 或别处换歌时不能抢播放权。
   */
  private onPlayerStatusChanged(): void {
    if (!this.active || this.playerStatus !== 'stopped') {
      return;
    }
    if (this.currentId.length === 0) {
      return;
    }
    const atTail: boolean = this.index >= this.cards.length - 1;
    if (!atTail) {
      return;
    }
    this.refill();
    const next: number = this.index + 1;
    if (next < this.cards.length) {
      this.jumpTo(next);
      this.playCurrent();
    }
  }

  private indexOfCard(id: string): number {
    for (let i = 0; i < this.cards.length; i++) {
      if (this.cards[i].item.id === id) {
        return i;
      }
    }
    return -1;
  }

  /**
   * 双击：喜欢 / 取消喜欢
   *
   * 收藏与算法回写都交给 HeartRadio：它按「歌名+歌手」认歌，
   * 所以同一首歌在别的音源已经收藏过时不会重复加，也不会误判成"没收藏"。
   */
  private toggleFav(): void {
    const card: ExploreCard | null = this.card();
    if (card === null) {
      return;
    }
    if (this.radio.isLiked(card.item)) {
      this.radio.unlike(card.item);
      this.refreshLikedNow();
      return;
    }
    this.radio.like(card.item);
    this.refreshLikedNow();
    this.heartFlash = true;
    setTimeout(() => {
      this.heartFlash = false;
    }, HEART_FLASH_MS);
  }

  private coverOf(item: SongItem): string {
    return CoverStore.getInstance().coverFor(item.musicInfoJson, item.coverUrl);
  }

  // ---------------------------------------------------------------- 视图

  /** 背景：封面铺满 + 压暗（与播放页同一套深色底） */
  @Builder
  backdrop(item: SongItem) {
    Stack() {
      if (this.coverOf(item).length > 0) {
        Image(this.coverOf(item))
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .blur(48)
          .opacity(0.5)
      } else {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#141418')
      }
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 180,
          colors: [['#66000000', 0.0], ['#B3000000', 0.5], ['#F2000000', 1.0]]
        })
    }
    .width('100%')
    .height('100%')
  }

  /** 播放钮：白色圆底 + 深色图标（与播放页主钮同一套观感） */
  @Builder
  playButton() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width(68)
        .height(68)
        .borderRadius(34)
        .backgroundColor('#F4F4F6')
        .shadow({ radius: 24, color: '#4DFFFFFF', offsetX: 0, offsetY: 0 })
      SymbolGlyph(this.playing() ? I_PAUSE : I_PLAY)
        .fontSize(26)
        .fontColor(['#17171A'])
    }
    .width(68)
    .height(68)
    .onClick(() => {
      this.togglePlay();
    })
    .accessibilityText(this.playing() ? '暂停' : '播放')
    .accessibilityLevel('yes')
  }

  /**
   * 喜欢钮（播放键左边那颗）
   *
   * 双击封面也能喜欢，但那是个隐藏手势 —— 很多用户根本不知道。放在播放键旁边
   * 才看得见。已收藏时实心红，再点一次取消（与双击封面同一套逻辑）。
   */
  @Builder
  favButton() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width(52)
        .height(52)
        .borderRadius(26)
        .backgroundColor('#26FFFFFF')
        .border({ width: 0.8, color: '#33FFFFFF' })
      SymbolGlyph(this.likedNow ? I_HEART_FILLED : I_HEART)
        .fontSize(21)
        .fontColor([this.likedNow ? C_RED : '#FFFFFFFF'])
    }
    .width(52)
    .height(52)
    .onClick(() => {
      this.toggleFav();
    })
    .accessibilityText(this.likedNow ? '取消喜欢' : '喜欢')
    .accessibilityLevel('yes')
  }

  /** 底部操作组：播放/暂停 + 喜欢（喜欢放在播放键右边） */
  @Builder
  actions() {
    Row({ space: 18 }) {
      this.playButton()
      this.favButton()
    }
    .alignItems(VerticalAlign.Center)
    .justifyContent(FlexAlign.Center)
  }

  /** 把「当前这张是否已收藏」同步到响应式状态（换歌、收藏变化、点红心后都要调） */
  private refreshLikedNow(): void {
    const card: ExploreCard | null = this.card();
    if (card === null) {
      this.likedNow = false;
      return;
    }
    // 按「歌名+歌手」认歌（跨音源）：radio.isLiked 内部就是这个口径
    this.likedNow = this.radio.isLiked(card.item);
  }

  /** 一张卡：封面 / 歌名 / 歌手 / 推荐理由 / 播放钮；双击封面 = 喜欢 */
  @Builder
  cardPage(card: ExploreCard) {
    Stack({ alignContent: Alignment.Center }) {
      this.backdrop(card.item)

      Column({ space: 14 }) {
        CoverArt({
          url: this.coverOf(card.item),
          name: card.item.name,
          art: card.item.art,
          boxSize: 252,
          radius: 20,
        })
          .shadow({ radius: 30, color: '#66000000', offsetX: 0, offsetY: 10 })
          .gesture(
            GestureGroup(GestureMode.Exclusive,
              TapGesture({ count: 2 }).onAction(() => {
                this.toggleFav();
              }),
              TapGesture({ count: 1 }).onAction(() => {
                this.togglePlay();
              }))
          )

        Column({ space: 6 }) {
          Text(card.item.name)
            .fontSize(22)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFFFF')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Center)
          Text(card.item.singer)
            .fontSize(14.5)
            .fontColor('#B3FFFFFF')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(card.reason())
            .fontSize(F_SUB)
            .fontColor('#8CFFFFFF')
            .maxLines(1)
        }
        .alignItems(HorizontalAlign.Center)

        this.actions()

        Text('双击封面喜欢')
          .fontSize(11.5)
          .fontColor('#66FFFFFF')
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      // 上下让位：顶端是导航标题与「下滑换下一首」提示，底端是迷你播放条
      .padding({ left: 24, right: 24, top: this.topInset + 96, bottom: this.bottomInset + 96 })

      if (this.heartFlash) {
        SymbolGlyph(I_HEART_FILLED)
          .fontSize(96)
          .fontColor([C_RED])
          .opacity(0.85)
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 空态：没有候选时的引导 */
  @Builder
  emptyPage() {
    Column() {
      EmptyState({
        icon: I_DISC,
        text: this.loading ? '正在找歌…' : '这次没取到候选',
        hint: this.loading
          ? '按你的历史与收藏，正在从全网找你可能喜欢的歌（第一次会慢几秒）'
          : '稍后下滑重试；若平台接口异常，也可能只是这一轮没取回来',
        topPadding: this.topInset + 140,
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0C0C0E')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.cards.length === 0) {
        this.emptyPage()
      } else {
        // 竖向 Swiper 接管滑动：下滑换下一首（框架级翻页，不依赖根容器手势）
        Swiper(this.swiper) {
          LazyForEach(this.source, (card: ExploreCard) => {
            this.cardPage(card)
          }, (card: ExploreCard) => card.item.id)
        }
        .vertical(true)
        .loop(false)
        .indicator(false)
        .duration(260)
        .curve(Curve.Friction)
        .index(this.index)
        .width('100%')
        .height('100%')
        .onChange((next: number) => {
          this.onSwipe(next);
        })
      }

      // 顶端提示：下滑换下一首（不挡手势、不挡点击）
      if (this.cards.length > 0) {
        Column({ space: 2 }) {
          SymbolGlyph(I_CHEVRON_DOWN)
            .fontSize(16)
            .fontColor(['#99FFFFFF'])
          Text('下滑换下一首')
            .fontSize(12)
            .fontColor('#99FFFFFF')
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Start)
        .padding({ top: this.topInset + 6 })
        .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0C0C0E')
  }
}
