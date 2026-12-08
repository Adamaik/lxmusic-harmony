import { bundleManager, common, Want } from '@kit.AbilityKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LengthMetrics } from '@kit.ArkUI';
import { C_BG, C_CARD, C_CHEVRON, C_DIVIDER, C_ICON_BLUE, C_ICON_CIRCLE, C_PRESSED, C_RED, C_TEXT, C_TEXT_SUB, C_TEXT_WEAK, F_ITEM, F_SUB, R_CARD } from '../ui/Theme';
import { HintText } from '../ui/SettingWidgets';
import { I_BELL, I_CHECK_CIRCLE, I_CHEVRON_RIGHT, I_COPY, I_EXTERNAL, I_GROUP, IconGlyph } from '../ui/Icons';
import { cardColumnsFor, cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { latestMonthDayOf, updateCount } from '../core/changelog/Changelog';

const DOMAIN: number = 0x0001;
const TAG: string = 'AboutView';

/** 项目主页（点开交给系统浏览器；地址按用户给的原样展示，带 .git 也能正常打开） */
const REPO_URL: string = 'https://github.com/Adamaik/lxmusic-harmony.git';
const AUTHOR: string = 'adamaik';
/** 协议名按官方写法给出，中文说明里再说一次「阿帕奇 2.0」 */
const LICENSE: string = 'Apache License 2.0';
const QQ_GROUP: string = '985841125';
/** 「已复制」这种临时反馈停留多久（毫秒） */
const COPIED_HINT_MS: number = 1800;

/**
 * 版本号取自安装包信息
 *
 * 不写死在界面里：`AppScope/app.json5` 的 versionName 一改这里跟着变，
 * 免得出现「界面写着 1.0.0、装的是 1.1.0」这种对不上的情况。
 */
function readVersionName(): string {
  try {
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    return info.versionName;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read version failed: %{public}s', (e as BusinessError).message);
    return '';
  }
}

/**
 * 关于（设置 - 关于）
 *
 * 三块：应用本身（图标 / 名称 / 版本）、关于软件（作者 / 协议 / 仓库地址）、
 * 以及反馈渠道（作者与用户群）。能点的都做成可点的：仓库地址交给系统浏览器打开，
 * 群号点一下就复制 —— 这类信息最常被用到的动作就是「复制走」。
 */
@Component
export struct AboutView {
  /** 内容让出标题栏那一段（壳层传来的「状态栏 + 标题栏」）：见滚动内容里的顶部占位 */
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  /**
   * 去「更新公告」页
   *
   * 路由由壳层实现（页面自己不认识 PAGE_*），与设置页/我的页那种「去哪」的回调同一个做法。
   */
  onOpenChangelog: () => void = () => {
  };
  @State version: string = '';
  /** 群号刚复制过（给一个短暂的「已复制」反馈） */
  @State copied: boolean = false;
  private copiedTimer: number = 0;
  /**
   * 窗口宽度（vp）：宽屏下这几张卡并排（0 = 还没量到，按手机一列）
   *
   * 由壳层写进 AppStorage（见 pages/Index.ets 的 publishLayout），这里只订阅。
   */
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;

  /** 宽屏（够两列才并排，见 ui/Layout.ets 的 cardColumnsFor） */
  private cardsSideBySide(): boolean {
    return cardColumnsFor(this.windowWidth) > 1;
  }

  aboutToAppear(): void {
    this.version = readVersionName();
  }

  aboutToDisappear(): void {
    if (this.copiedTimer !== 0) {
      clearTimeout(this.copiedTimer);
      this.copiedTimer = 0;
    }
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  /**
   * 打开项目主页
   *
   * 这里**不用** `UIAbilityContext.openLink()`：那个接口要求应用在 module.json5 里
   * 声明并校验过域名归属（域名没验证过会报 16000019「没有匹配的应用」），
   * 传一个任意 https 地址是打不开的。用一个「浏览网页」的隐式 Want 让系统去挑浏览器，
   * 是通用且稳定的做法。
   *
   * 失败不静默：把地址原样弹出来，用户至少能自己复制去搜。
   */
  private openRepo(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: REPO_URL,
    };
    context.startAbility(want).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'open repo failed: %{public}s', err.message);
      this.toast(`没能打开浏览器，地址是：${REPO_URL}`);
    });
  }

  /** 复制群号（复制失败也要让群号看得见，所以失败时把群号弹出来） */
  private copyGroup(): void {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, QQ_GROUP);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.copied = true;
        this.toast(`群号已复制：${QQ_GROUP}`);
        if (this.copiedTimer !== 0) {
          clearTimeout(this.copiedTimer);
        }
        this.copiedTimer = setTimeout(() => {
          this.copied = false;
          this.copiedTimer = 0;
        }, COPIED_HINT_MS);
      }).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'copy group failed: %{public}s', err.message);
        this.toast(`群号：${QQ_GROUP}`);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'copy group threw: %{public}s', (e as BusinessError).message);
      this.toast(`群号：${QQ_GROUP}`);
    }
  }

  /** 应用卡片：图标 + 名称 + 版本与一句话说明 */
  @Builder
  appCard() {
    Row({ space: 15 }) {
      Image($r('app.media.startIcon'))
        .width(62)
        .height(62)
        .borderRadius(15)
        .draggable(false)

      Column({ space: 6 }) {
        Text('聆听')
          .fontSize(21)
          .fontWeight(FontWeight.Bold)
          .fontColor(C_TEXT)
          .width('100%')
          .textAlign(TextAlign.Start)
        Text(this.version.length > 0
          ? `v${this.version} · 洛雪音乐（LX Music）的鸿蒙移植版`
          : '洛雪音乐（LX Music）的鸿蒙移植版')
          .fontSize(F_SUB)
          .fontColor(C_TEXT_WEAK)
          .maxLines(2)
          .width('100%')
          .textAlign(TextAlign.Start)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({ left: 18, right: 18, top: 20, bottom: 20 })
    .borderRadius(R_CARD)
    .backgroundColor(C_CARD)
  }

  /** 键值一行（作者 / 开源协议） */
  @Builder
  infoRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(F_ITEM)
        .fontColor(C_TEXT)
        .layoutWeight(1)
        .textAlign(TextAlign.Start)
      Text(value)
        .fontSize(F_SUB)
        .fontColor(C_TEXT_SUB)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .height(56)
    .padding({ left: 18, right: 18 })
  }

  /** 项目主页：上面一行小字标签，下面是完整地址（点开浏览器） */
  @Builder
  repoRow() {
    Column({ space: 5 }) {
      Text('项目主页')
        .fontSize(F_SUB)
        .fontColor(C_TEXT_WEAK)
        .width('100%')
        .textAlign(TextAlign.Start)
      Row({ space: 6 }) {
        Text(REPO_URL)
          .fontSize(13.5)
          .fontColor(C_ICON_BLUE)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Start)
        IconGlyph({ symbol: I_EXTERNAL, iconSize: 15, color: C_ICON_BLUE })
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 18, right: 16, top: 14, bottom: 15 })
    .stateStyles({
      normal: { .backgroundColor(Color.Transparent) },
      pressed: { .backgroundColor(C_PRESSED) },
    })
    .onClick(() => {
      this.openRepo();
    })
    .accessibilityText(`打开项目主页 ${REPO_URL}`)
    .accessibilityLevel('yes')
  }

  @Builder
  aboutCard() {
    Column() {
      this.infoRow('作者', AUTHOR)
      Divider().strokeWidth(0.6).color(C_DIVIDER).margin({ left: 18 })
      this.infoRow('开源协议', LICENSE)
      Divider().strokeWidth(0.6).color(C_DIVIDER).margin({ left: 18 })
      this.repoRow()
    }
    .width('100%')
    .borderRadius(R_CARD)
    .backgroundColor(C_CARD)
    .clip(true)
  }

  /** 反馈渠道：用户群（点一下复制群号） */
  @Builder
  feedbackCard() {
    Row({ space: 12 }) {
      Stack({ alignContent: Alignment.Center }) {
        // 圆底色用 Column + 圆角，不用 Circle().fill(资源色)：fill 取不到资源时会退回黑色
        Column()
          .width(34)
          .height(34)
          .borderRadius(17)
          .backgroundColor(C_ICON_CIRCLE)
        IconGlyph({ symbol: I_GROUP, iconSize: 19, color: C_TEXT })
      }
      .width(34)
      .height(34)

      Column({ space: 3 }) {
        Text('聆听用户反馈 Q 群')
          .fontSize(F_ITEM)
          .fontColor(C_TEXT)
          .width('100%')
          .textAlign(TextAlign.Start)
        Text(this.copied ? '已复制到剪贴板' : '点击复制群号')
          .fontSize(11.5)
          .fontColor(this.copied ? C_RED : C_TEXT_WEAK)
          .width('100%')
          .textAlign(TextAlign.Start)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Text(QQ_GROUP)
        .fontSize(15.5)
        .fontWeight(FontWeight.Medium)
        .fontColor(C_TEXT)

      IconGlyph({
        symbol: this.copied ? I_CHECK_CIRCLE : I_COPY,
        iconSize: 16,
        color: this.copied ? C_RED : C_ICON_BLUE,
      })
    }
    .width('100%')
    .height(70)
    .padding({ left: 16, right: 16 })
    .borderRadius(R_CARD)
    .backgroundColor(C_CARD)
    .stateStyles({
      normal: { .backgroundColor(C_CARD) },
      pressed: { .backgroundColor(C_PRESSED) },
    })
    .onClick(() => {
      this.copyGroup();
    })
    .accessibilityText(`复制用户群号 ${QQ_GROUP}`)
    .accessibilityLevel('yes')
  }

  /**
   * 更新公告入口
   *
   * 副标题给「本机版本 + 公告更新到哪天」——用户不用点进去就知道自己装的是哪一版、
   * 这一版更新到哪天；点进去看到的是从新到旧连成一条线的时间线（见 views/ChangelogView.ets）。
   * 与反馈卡同一套行式布局：左边圆底图标、中间标题 + 副标题、右边箭头。
   */
  @Builder
  changelogCard() {
    Row({ space: 12 }) {
      Stack({ alignContent: Alignment.Center }) {
        // 圆底色用 Column + 圆角，不用 Circle().fill(资源色)：fill 取不到资源时会退回黑色
        Column()
          .width(34)
          .height(34)
          .borderRadius(17)
          .backgroundColor(C_ICON_CIRCLE)
        IconGlyph({ symbol: I_BELL, iconSize: 19, color: C_TEXT })
      }
      .width(34)
      .height(34)

      Column({ space: 3 }) {
        Text('更新公告')
          .fontSize(F_ITEM)
          .fontColor(C_TEXT)
          .width('100%')
          .textAlign(TextAlign.Start)
        /**
         * 副标题一行同时给两块信息：本机版本 + 公告最新到哪天
         *
         * 只写「最近更新」时，用户没法把自己装的版本和公告对上 —— 群反馈
         * 「为啥新版本不需要更新啊」问的就是这个：本机到底是哪一版、有没有新的一版，
         * 界面上没有一处能直接看。带上 `v1.0.9` 之后，群置顶装完包回来一看就知道有没有变。
         * 文案刻意压在 ~16 个字符：这张卡高度固定 70，窄屏 + 字体放大时多一行就会被裁。
         */
        Text(this.version.length > 0
          ? `v${this.version} · 更新至 ${latestMonthDayOf()}`
          : `更新至 ${latestMonthDayOf()} · 共 ${updateCount()} 次`)
          .fontSize(11.5)
          .fontColor(C_TEXT_WEAK)
          .width('100%')
          .textAlign(TextAlign.Start)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      IconGlyph({ symbol: I_CHEVRON_RIGHT, iconSize: 18, color: C_CHEVRON })
    }
    .width('100%')
    .height(70)
    .padding({ left: 16, right: 16 })
    .borderRadius(R_CARD)
    .backgroundColor(C_CARD)
    .stateStyles({
      normal: { .backgroundColor(C_CARD) },
      pressed: { .backgroundColor(C_PRESSED) },
    })
    .onClick(() => {
      this.onOpenChangelog();
    })
    .accessibilityText(this.version.length > 0
      ? `查看更新公告，本机 v${this.version}，公告更新至 ${latestMonthDayOf()}`
      : `查看更新公告，公告更新至 ${latestMonthDayOf()}`)
    .accessibilityLevel('yes')
  }

  build() {
    Column() {
      Scroll() {
        /**
         * 卡片的排布用 Flex 而不是 Column：**宽屏并排、窄屏一列**
         *
         * 窄屏是 `direction: Column` + 不换行 + main 间距 14，与原来的 `Column({ space: 14 })`
         * 逐像素一样；宽屏换成 `Row` + 换行，每张卡 48% 宽（见 ui/Layout.ets 的 cardWidthOf）。
         * 卡下面那行说明跟它的卡包在一个 Column 里当**一个单元**：说明文字本身铺满宽度，
         * 不包起来会把换行打断，两张卡就并不到一排去。
         */
        Flex({
          direction: this.cardsSideBySide() ? FlexDirection.Row : FlexDirection.Column,
          wrap: this.cardsSideBySide() ? FlexWrap.Wrap : FlexWrap.NoWrap,
          alignItems: ItemAlign.Start,
          space: { main: LengthMetrics.vp(14), cross: LengthMetrics.vp(14) },
        }) {
          // 顶部占位：第一行落在透明标题栏下方，但它跟着内容一起滚走 —— 用容器内边距会把
          // 这一段内容裁在标题栏下边缘，看起来就"像被顶栏挡住"（首页就是这么做的）
          Column().height(this.topInset + 6).width('100%')

          Column({ space: 14 }) {
            this.appCard()
          }
          .width(cardWidthOf(this.windowWidth))

          // 更新公告：单独一组（宽屏时与相邻那组并排、窄屏时紧跟在应用卡片下面）
          Column({ space: 14 }) {
            this.changelogCard()
          }
          .width(cardWidthOf(this.windowWidth))

          Column({ space: 14 }) {
            this.aboutCard()
            HintText({ text: '该软件在 GitHub 上以阿帕奇 2.0 协议开源，欢迎 Star、提 Issue 或提 PR。' })
          }
          .width(cardWidthOf(this.windowWidth))

          Column({ space: 14 }) {
            this.feedbackCard()
            HintText({ text: '有改进建议或者功能需求，欢迎向作者反馈：在 GitHub 仓库里提 Issue，或加入用户群聊一聊。' })
          }
          .width(cardWidthOf(this.windowWidth))

          /**
           * 常见问题：这三条是用户群里反复问的，且答案都不在界面里
           *
           * 用 HintText 而不是再做一张卡片：卡片的行式布局是「图标 + 标题 + 箭头」，
           * 而这三条是**纯说明**、没有可点进去的下一页，做成卡片反而给出错误的可点暗示。
           * 内容只写结论不写原理 —— 问这个问题的人要的是「我该怎么办」，不是为什么。
           */
          Column({ space: 14 }) {
            HintText({ text: '安装测试包：群置顶链接会跳到 AppTest，如果停在白页，先点右上角「…」选「在浏览器打开」，再在浏览器里下载安装。' })
            HintText({ text: '提示「应用已过期」：先从群置顶测试链接查看可用的测试版本，优先覆盖更新。不要直接卸载；卸载会清除本地歌单、收藏和播放记录。需要重装时，先确认已有可恢复的备份。' })
            /**
             * 群反馈（2026-11-20 10:57 自取其乐。：「为啥新版本不需要更新啊」）：
             * 本应用**没有**应用内检查更新（没有后端可拉，也不请求任何服务器），
             * 新包只靠群置顶的 AppTest 链接分发。用户看不到「有新版」的提示、
             * 又不知道去哪对版本，就只能靠猜。这一条把「怎么看自己是不是最新」说清楚。
             */
            HintText({ text: '手机更新：从群置顶测试链接进入测试页面查看更新，无需电脑。上方显示本机实际版本，更新公告随安装包提供；GitHub 代码有更新不代表测试包已发布。优先覆盖安装以保留数据，安装后核对版本号。' })
            HintText({ text: '车机 / HiCar：受审核限制，应用无法安装到车机系统；现在支持在车机上显示蓝牙歌词，用蓝牙连手机播放即可。' })
            /**
             * 群反馈（2026-11-19 19:24 ā-á-ǎ-à）：「桌面歌词怎么解除锁定」「锁定以后想换个位置要清理后台重进应用」
             * —— 入口在系统音频控制中心，不在应用里，所以这里写清路径；位置记忆/描边是系统接口限制，一并说明。
             */
            HintText({ text: '桌面歌词锁定 / 换位置：桌面歌词是系统悬浮窗，解除锁定在系统「音频控制中心」——从控制中心打开正在播放的媒体卡片 → 右上角「更多」→「解锁桌面歌词」，之后就能拖动。位置和文字描边不支持自定义，是系统接口没开放（不是应用没做）。' })
            HintText({ text: '换手机怎么搬歌单：不用自己搭服务器 ——「设置 - 同步设置」里有「网盘同步（WebDAV）」，两台设备填同一个网盘账号（Nextcloud / Alist / 群晖 / 坚果云等）就能传歌单和播放设置；也可以用歌单 ⋮「导出为文件」导出 JSON 再导入。' })
            HintText({ text: '问题反馈：先复现问题，再到「设置 - 上报日志」保存诊断文件，手动发送给开发者。请附本机版本、设备与系统版本、发生时间和操作步骤；播放问题还请注明歌曲、音源和音质。找不到日志入口时先核对安装版本。' })
            HintText({ text: '自己编译：装好 DevEco Studio 打开工程即可一键编译；自己签名安装最简单，给别人分发要联网走 AppTest 的测试签名。' })
          }
          .width(cardWidthOf(this.windowWidth))
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: this.bottomInset + 20 })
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
