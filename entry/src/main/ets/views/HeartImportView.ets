import { LengthMetrics } from '@kit.ArkUI';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { HintText, ToggleSetting } from '../ui/SettingWidgets';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { fetchTxPlaylistSongs } from '../core/music/TxRecommend';
import { LxMusicInfo } from '../core/music/MusicSearch';
import { PlaySession, SongItem, songFromSearch } from '../core/player/PlaySession';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { HEART_POOL_MAX, HEART_POOL_MIN, HEART_POOL_STEP, K_HEART_ENABLED, K_HEART_POOL_LIMIT, K_PREFER_ORIGINAL, K_PRELOAD_HEART, K_SHUANGE_ENABLED, RecommendSettings } from '../core/settings/RecommendSettings';

/**
 * 导入口味（设置 - 导入口味）
 *
 * 用途：把一张 QQ 音乐歌单里的歌当作「我喜欢」灌进心动模式的画像。
 * 适合冷启动——刚装上、还没在探索页听过几首，先拿一张熟悉的歌单把口味垫起来。
 *
 * 权重故意给小（0.3）：一张歌单几十上百首，单首给满会把之后真实听出来的偏好冲掉。
 *
 * 为什么放在设置里：心动模式只有一个入口（探索页），导入是一次性动作，
 * 塞进探索页会干扰「一屏一首」的沉浸感。
 */
@Component
export struct HeartImportView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /** 窗口宽度（vp）：宽屏下卡片宽度跟其它设置页一致 */
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  /** 用户填的歌单 ID（QQ 音乐分享链接里那串数字） */
  @State tidText: string = '';
  @State busy: boolean = false;
  @State message: string = '';
  /** 原唱优先开关（实验功能，与推荐设置同一份落盘） */
  @StorageLink(K_PREFER_ORIGINAL) preferOriginal: boolean = true;
  /** 启动时预加载心动模式列表（默认关） */
  @StorageLink(K_PRELOAD_HEART) preloadHeart: boolean = false;
  /** 候选池上限（默认 3000，按 500 一档增减） */
  @StorageLink(K_HEART_POOL_LIMIT) poolLimit: number = 3000;
  /** 心动模式总开关（默认关；关着走原版行为） */
  @StorageLink(K_HEART_ENABLED) heartEnabled: boolean = false;
  /** 推荐页「刷歌」栏目是否显示（默认显示；歌来自 QQ 音乐推荐流） */
  @StorageLink(K_SHUANGE_ENABLED) shuangeEnabled: boolean = true;

  /** 拉歌单 → 转 SongItem → 灌进画像 */
  private async importPlaylist(): Promise<void> {
    if (this.busy) {
      return;
    }
    const tid: number = Number(this.tidText.trim());
    if (!(tid > 0)) {
      this.message = '先填一个歌单 ID（只填数字）';
      return;
    }
    this.busy = true;
    this.message = '正在拉取歌单…';
    try {
      const infos: LxMusicInfo[] = await fetchTxPlaylistSongs(tid, 200);
      if (infos.length === 0) {
        this.message = '这个歌单没拉到歌：ID 不对、歌单是私密的，或者没登录 QQ 音乐';
        return;
      }
      const quality: string = PlaySession.getInstance().quality;
      const items: SongItem[] = [];
      for (const info of infos) {
        items.push(songFromSearch(info, quality));
      }
      const count: number = sharedHeartRadio().ingestTaste(items, 0.3);
      this.message = `已灌入 ${count} 首（单首权重 0.3）`;
    } catch (e) {
      const text: string = e instanceof Error ? e.message : JSON.stringify(e);
      this.message = `导入失败：${text}`;
    } finally {
      this.busy = false;
    }
  }

  /** 手动重新加载候选池（走 HeartRadio.reloadPool，跳过单飞与写盘节流） */
  private async reloadPool(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.message = '正在重新加载候选池…';
    try {
      const n: number = await sharedHeartRadio().reloadPool();
      this.message = n > 0 ? ('候选池已重建：' + n + ' 首')
        : '重建失败：没有召回到候选（检查网络或登录态）';
    } catch (e) {
      this.message = '重建失败：' + (e instanceof Error ? e.message : String(e));
    } finally {
      this.busy = false;
    }
  }

  build() {
    Column() {
      Scroll() {
        Flex({
          direction: FlexDirection.Column,
          alignItems: ItemAlign.Start,
          space: { main: LengthMetrics.vp(14), cross: LengthMetrics.vp(14) },
        }) {
          Column().height(this.topInset + 6).width('100%')

          // ---- 心动模式总开关（默认关）----
          Column({ space: 8 }) {
            ToggleSetting({
              label: '心动模式（实验）',
              value: this.heartEnabled,
              onPick: (next: boolean) => {
                this.heartEnabled = next;
                RecommendSettings.getInstance().setHeartEnabled(next);
              },
            })
            HintText({
              text: this.heartEnabled
                ? '已开启：探索页使用实验版推荐（多入口召回 / 序列嵌入 / 原唱优先 / 可导入口味）。改动在下一次建池生效。'
                : '关闭时走原版行为：只按内容相似度、亲和与新精度排序；下面的实验项都不生效。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          // ---- 候选池维护（手动卸载 / 重新加载）----
          Column({ space: 10 }) {
            Text('候选池')
              .fontSize(13)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            Row({ space: 10 }) {
              Button(this.busy ? '处理中…' : '卸载候选池')
                .layoutWeight(1)
                .height(40)
                .fontSize(14)
                .fontColor(C_TEXT)
                .backgroundColor(C_BG)
                .borderRadius(10)
                .enabled(!this.busy)
                .onClick(() => {
                  sharedHeartRadio().unloadPool();
                  this.message = '候选池已卸载（画像保留）。点「重新加载」可立即重建。';
                })
              Button('重新加载')
                .layoutWeight(1)
                .height(40)
                .fontSize(14)
                .fontColor(Color.White)
                .backgroundColor(C_RED)
                .borderRadius(10)
                .enabled(!this.busy)
                .onClick(() => {
                  void this.reloadPool();
                })
            }
            .width('100%')
            if (this.message.length > 0) {
              Text(this.message)
                .fontSize(12)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            HintText({
              text: '「卸载」只清候选歌单，不动口味画像；「重新加载」重新从榜单 / 歌单 / 账号推荐召回一批。',
            })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)

          Column({ space: 14 }) {
            Column({ space: 10 }) {
              Text('QQ 音乐歌单 ID')
                .fontSize(13)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
              TextInput({ placeholder: '例如 9812278204', text: this.tidText })
                .type(InputType.Number)
                .height(44)
                .fontSize(15)
                .borderRadius(10)
                .backgroundColor(C_BG)
                .onChange((value: string) => {
                  this.tidText = value;
                })
              Button(this.busy ? '导入中…' : '导入到心动模式')
                .width('100%')
                .height(42)
                .fontSize(15)
                .fontColor(Color.White)
                .backgroundColor(C_RED)
                .borderRadius(10)
                .enabled(!this.busy)
                .onClick(() => {
                  void this.importPlaylist();
                })
              if (this.message.length > 0) {
                Text(this.message)
                  .fontSize(12)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .borderRadius(R_CARD)
            .backgroundColor(C_CARD)

            HintText({
              text: '歌单 ID 取分享链接里那串数字，例如 '
                + 'y.qq.com/n/ryqq/playlist/9812278204 里的 9812278204。'
                + '导入只是往口味画像里加一层偏好，之后在探索页真实听、真实划，仍会继续修正它。',
            })

            // ---- 实验功能 ----
            Column({ space: 8 }) {
              ToggleSetting({
                label: '显示「刷歌」栏目',
                value: this.shuangeEnabled,
                onPick: (next: boolean) => {
                  this.shuangeEnabled = next;
                  RecommendSettings.getInstance().setShuangeEnabled(next);
                },
              })
              HintText({
                text: '推荐页「刷歌」那一行：歌来自 QQ 音乐的推荐流（get_radio_track，每次 5 首、'
                  + '每次都不一样），需要登录 QQ 音乐。不想看就把这项关掉。',
              })
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              ToggleSetting({
                label: '启动时预加载心动模式',
                value: this.preloadHeart,
                onPick: (next: boolean) => {
                  this.preloadHeart = next;
                  RecommendSettings.getInstance().setPreloadHeart(next);
                },
              })
              HintText({
                text: '开启后：应用启动后台就把候选池建好，第一次点「探索」秒开；'
                  + '代价是启动后有十来秒在偷偷跑网络请求。默认关闭。',
              })
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              // ---- 候选池大小 ----
              Row({ space: 10 }) {
                Text('候选池大小')
                  .fontSize(15)
                  .fontColor(C_TEXT)
                  .layoutWeight(1)
                  .textAlign(TextAlign.Start)
                Button('−')
                  .width(36)
                  .height(32)
                  .fontSize(18)
                  .fontColor(C_TEXT)
                  .backgroundColor(C_BG)
                  .borderRadius(8)
                  .enabled(this.poolLimit > HEART_POOL_MIN)
                  .onClick(() => {
                    this.poolLimit = RecommendSettings.clampPool(this.poolLimit - HEART_POOL_STEP);
                    RecommendSettings.getInstance().setPoolLimit(this.poolLimit);
                  })
                Text(this.poolLimit + ' 首')
                  .fontSize(14)
                  .fontColor(C_TEXT)
                  .width(78)
                  .textAlign(TextAlign.Center)
                Button('+')
                  .width(36)
                  .height(32)
                  .fontSize(18)
                  .fontColor(C_TEXT)
                  .backgroundColor(C_BG)
                  .borderRadius(8)
                  .enabled(this.poolLimit < HEART_POOL_MAX)
                  .onClick(() => {
                    this.poolLimit = RecommendSettings.clampPool(this.poolLimit + HEART_POOL_STEP);
                    RecommendSettings.getInstance().setPoolLimit(this.poolLimit);
                  })
              }
              .width('100%')
              .height(44)
              HintText({
                text: '候选池越大召回越宽（长尾越多），但首次建池更慢、内存占用更高。'
                  + '默认 3000 首，范围 ' + HEART_POOL_MIN + '~' + HEART_POOL_MAX + '，按 ' + HEART_POOL_STEP + ' 一档。下一次建池生效。',
              })
              Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
              ToggleSetting({
                label: '原唱优先（实验）',
                value: this.preferOriginal,
                onPick: (next: boolean) => {
                  this.preferOriginal = next;
                  RecommendSettings.getInstance().setPreferOriginal(next);
                },
              })
              HintText({
                text: '开启后：同名歌曲优先保留原唱，翻唱 / Live / 伴奏 / 片段在推荐里降权；'
                  + '关掉则所有版本平等竞争。改动在心动模式下一次刷新候选池时生效。',
              })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            .borderRadius(R_CARD)
            .backgroundColor(C_CARD)
          }
          .width(cardWidthOf(this.windowWidth))
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: this.bottomInset + 16 })
      }
      .scrollBar(BarState.Off)
      .layoutWeight(1)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
