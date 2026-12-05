# 播放列表：换歌后红字高亮不跟随（修复说明）

## 现象

播放列表打开着，播放器自动切歌（或点「下一首」）之后：

- 当前这首歌的红色标题、喇叭图标**停在旧行**不动
- 把播放列表关掉再打开，就正常了

早期排查方向是「列表没有滚动到当前歌」，于是加了 `scrollToIndex(index)` —— 结果更糟：
列表会「突然滑一段，但停在错的行」。因为 `currentIndex`（队列下标）和 `items`（列表快照）
在队列被整体换过之后不再对应。

## 根因

`isPlaying()` 读的是**单例上的普通字段**：

```ts
private isPlaying(item: SongItem, index: number): boolean {
  return index === PlaySession.getInstance().currentIndex   // ← 普通字段
    && this.currentId.length > 0
    && item.id === this.currentId;
}
```

列表是 `LazyForEach` 建的。**已经建好的行不会因为一个普通字段变化而重跑 builder**，
所以 `currentId`（`@StorageLink`）虽然更新了，那一行也不会重绘 —— 红字自然不动。
关掉再打开时 `aboutToAppear` 重建整表，才「看起来修好了」。

## 修复

三处：

**① 行号搬进 `@State`**

```ts
@State playingIndex: number = -1;
@State topRow: number = 0;      // 列表顶部行号，用来复原滚动位置
```

`isPlaying()` 改成读 `this.playingIndex`，让行 builder 有可跟随的依赖。

**② 换歌时强制重载数据源**

```ts
@StorageLink(K_CURRENT_ID) @Watch('refreshAndFocus') currentId: string = '';

private refreshAndFocus(): void {
  this.refresh();
  this.playingIndex = PlaySession.getInstance().currentIndex;
  const anchor = this.topRow;
  this.source.setItems(this.items);        // LazyForEach 按 key 复用，必须重载才会重绘
  if (anchor > 0) {
    this.scroller.scrollToIndex(anchor, false, ScrollAlign.START);   // 复原位置，视觉上不动
  }
}
```

**③ 不滚动到当前歌**

用户明确要求：切歌时列表不要被拽走，只让红字跟随。所以这里只复原滚动位置，
不做「滚到当前行」。`onScrollIndex` 记下 `topRow`，重载后滚回同一行。

## 验证

实机（Mate 70 / HarmonyOS 6.1）：

1. 打开播放列表，手动滑到中间某个位置
2. 点列表里**别的**歌 → 红字与喇叭立即换行，**列表不跳**
3. 等自动切歌 → 同样立即跟随，列表仍不动
4. 关掉再打开 → 定位到当前行（首次打开才滚）

## 影响面

只改 `views/PlayQueueSheet.ets`，不涉及播放器、队列数据与打分逻辑。
`Scroller` 绑定是为了复原滚动位置；如果列表本来不在顶部，重载后不会跳回顶部。
