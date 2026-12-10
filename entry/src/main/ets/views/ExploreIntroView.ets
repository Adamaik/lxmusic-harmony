/**
 * 探索页使用说明
 *
 * 两个用途共用同一份内容：
 *   1. `ExploreIntroContent` —— 探索页里首次进入时弹出的卡片（带「知道了」按钮）
 *   2. `ExploreIntroView`    —— 设置里的独立说明页（没有按钮，靠标题栏返回）
 *
 * 内容刻意写成「用户视角」：每个按钮做什么、推荐怎么算、补歌什么时候发生、
 * 想改这些去哪里。算法部分不讲公式，只讲它**会带来什么体感**。
 */

import { RecommendSettings } from '../core/settings/RecommendSettings';
import { HeartSettings } from '../core/heart/HeartSettings';
import { C_RED } from '../ui/Theme';

/** 说明卡片的内容（自带滚动），`showButton` 决定底部是否放「知道了」 */
@Component
export struct ExploreIntroContent {
  /** 点「知道了」的回调；独立页传空实现即可 */
  onConfirm: () => void = () => {};
  /** 是否显示底部按钮（独立页不需要） */
  showButton: boolean = true;
  /** 独立页要更高一点，卡片模式由外层限制高度 */
  dense: boolean = false;

  @Builder
  section(title: string, body: string) {
    Column({ space: 4 }) {
      Text(title)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor('#1A1A1A')
        .width('100%')
        .textAlign(TextAlign.Start)
      Text(body)
        .fontSize(12.5)
        .fontColor('#444444')
        .lineHeight(19)
        .width('100%')
        .textAlign(TextAlign.Start)
    }
    .width('100%')
  }

  build() {
    Column({ space: 12 }) {
      Text('探索 · 使用说明')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor('#1A1A1A')
        .width('100%')
        .textAlign(TextAlign.Start)

      this.section('这一页在做什么',
        '一屏一首，按「你的口味」从全网挑歌：下滑换下一首，划过去就不回头。'
          + '歌不在本地曲库里，是每次建池时从各平台现召回来的候选。')

      this.section('右上两颗按钮',
        '换新：重新召回一批候选（联网，几秒）。会先停播、清空当前队列与候选池，再按画像重新挑一批。\n'
          + '换一批：只从已有候选池里换这一屏，不联网，毫秒级。')

      this.section('下滑 / 播放 / 喜欢',
        '下滑：换下一首，同时把当前这首记成「跳过」（负反馈）。\n'
          + '点封面：播放 / 暂停。\n'
          + '双击封面：喜欢（收藏 + 强正反馈），会从排除池里放出来、以后还能再推。\n'
          + '长按封面：更多操作（加入队列、看歌词、查看专辑等）。')

      this.section('推荐是怎么算的',
        '1. 召回：榜单、歌单广场、艺人作品、收藏歌单、歌单/单曲搜索、账号推荐各取一批；\n'
          + '2. 清洗：同名同曲去重、去掉「不感兴趣」、去掉空字段；\n'
          + '3. 打分：内容相似度 × 口味向量 + 艺人亲和 + 播放次数 + 新鲜度 + 热度，再减去「非原唱」惩罚；\n'
          + '4. 重排：MMR 做多样性，避免一屏全是同一类；\n'
          + '5. 规避：跳过 / 听过 / 刚推过的歌进「排除池」，冷却期内不再出现。')

      this.section('播放列表与自动补歌',
        '起播时队列就是这一屏的 20 首；滑到剩下 3 首会自动再取 20 首接在后面。\n'
          + '播放列表拉到底会一次补 10 首（本地池子直接取，不联网）。')

      this.section('这些都能在设置里调',
        '设置 →「心动模式与画像」：总开关、说明、画像、召回关键词来源、候选池大小、'
          + '「挑了没听」与「听过」各自的冷却时长、原唱优先、刷歌栏目。\n'
          + '「画像与关键词」里：用 QQ / 网易云 / 酷我 / 酷狗的歌单建立画像（可多张合并）、'
          + '画像关键词的三种更新策略、云端模型配置。')

      if (this.showButton) {
        Button('知道了，开始吧')
          .width('100%')
          .height(44)
          .fontSize(15)
          .fontColor(Color.White)
          .backgroundColor(C_RED)
          .borderRadius(12)
          .margin({ top: 4 })
          .onClick(() => {
            // 只在真正关闭时落盘：说明页可以反复打开，但「首次自动弹」只弹一次
            HeartSettings.getInstance().markExploreIntroSeen();
            this.onConfirm();
          })
      }
    }
    .width('100%')
    .padding({ left: 18, right: 18, top: 18, bottom: 18 })
  }
}

/** 设置里的独立说明页：内容同上，不带按钮（返回用标题栏） */
@Component
export struct ExploreIntroView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;

  build() {
    Scroll() {
      Column() {
        Column().height(this.topInset + 6).width('100%')
        ExploreIntroContent({ showButton: false, dense: true })
        Column().height(this.bottomInset + 24).width('100%')
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    .backgroundColor('#F4F4F6')
  }
}
