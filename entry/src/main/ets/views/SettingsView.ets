import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { DiagnosticLog } from '../core/diagnostics/DiagnosticLog';
import { LengthMetrics } from '@kit.ArkUI';
import { C_BG, C_CARD, C_CHEVRON, C_DIVIDER, C_FILL_SOFT_STRONG, C_ICON_CIRCLE, C_PRESSED, C_RED, C_TEXT, C_TEXT_SUB, C_TEXT_WEAK, F_ITEM, F_SUB, R_CARD } from '../ui/Theme';
import { I_HEART, I_BOOK, I_BRUSH, I_CACHE, I_CHEVRON_RIGHT, I_DISC, I_DOWNLOAD, I_EQ, I_INFO, I_PERSON, I_REFRESH,
  I_STAR, I_VOLUME, IconGlyph } from '../ui/Icons';
import { TopFade } from '../ui/Widgets';
import { cardColumnsFor, cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { K_MUSIC_LOGGED_WY, K_MUSIC_NICK_WY, K_MUSIC_VIP_WY } from '../core/music/MusicAccount';
import { DismissedSongs } from '../core/music/DismissedSongs';

/** 设置项 */
interface SettingRowDef {
  icon: Resource;
  title: string;
  action: string;
}

const GROUP_SOURCE: SettingRowDef[] = [
  { icon: I_DISC, title: '音源设置', action: 'source' },
  { icon: I_STAR, title: '插件管理', action: 'plugins' },
];

const GROUP_SYNC: SettingRowDef[] = [
  { icon: I_REFRESH, title: '同步设置', action: 'sync' },
];

/**
 * 平台同步（实验性）
 *
 * 入口排在「登录音乐」卡下面：它用的正是登录音乐里登录的账号（网易云 / QQ），没登录就没意义。
 * **默认关闭**，页面里会先把风险讲清楚，再由用户手动开总开关、手动点「立即同步收藏」。
 */
const GROUP_PLATFORM: SettingRowDef[] = [
  { icon: I_PERSON, title: '平台同步（实验性）', action: 'platformpush' },
];

/**
 * 播放设置 / 音效 / 缓存 / 下载 / 云端音乐
 *
 * 音效原来是「播放设置」里的一张卡（开关 + 进控制台）。挪出来单独一行：
 * 它和播放设置里的项不是一类东西 —— 音质/歌词/动效改的是「播什么、怎么显示」，
 * 音效改的是声音本身的频响，而且它自己还有一整页控制台。放在「播放设置」下面、
 * 「缓存」上面，跟「改声音」的邻居关系也更清楚。
 */
const GROUP_PLAY: SettingRowDef[] = [
  { icon: I_VOLUME, title: '播放设置', action: 'play' },
  { icon: I_EQ, title: '音效设置', action: 'eq' },
  { icon: I_CACHE, title: '缓存', action: 'cache' },
  { icon: I_DOWNLOAD, title: '下载设置', action: 'download' },
  // WebDAV 云端音乐：服务器地址 / 账号密码 / 曲库管理都在这一页
  { icon: I_PERSON, title: 'WebDAV 云端音乐', action: 'webdav' },
];

const GROUP_THEME: SettingRowDef[] = [
  { icon: I_BRUSH, title: '外观', action: 'appearance' },
];

/**
 * 推荐
 *
 * 目前只有一项「清空不感兴趣名单」：标记入口在推荐页（长按「推荐歌曲」/「私人雷达」的大卡），
 * 但那里只能加、不能撤，所以这里给一个后悔的出口。这一行是本页自己处理的（action 不走壳层）。
 */
const GROUP_RECOMMEND: SettingRowDef[] = [
  { icon: I_HEART, title: '心动模式与画像（实验）', action: 'heart_import' },
  { icon: I_STAR, title: '清空不感兴趣名单', action: 'clear_dismissed' },
];

/**
 * 听书
 *
 * 目前一项：隐藏「听书」页签。**它必须留在设置里** —— 页签一藏，听书页就没入口了，
 * 这一页是把它找回来的唯一地方（我的 → 设置 → 听书）。
 */
const GROUP_LISTEN: SettingRowDef[] = [
  { icon: I_BOOK, title: '听书', action: 'listen' },
];

/**
 * 关于
 *
 * 原来这一组里还有一项「其它」——它点了只弹「该功能暂未接入」，摆在那里是误导，
 * 已按用户要求去掉（同批删掉了那个死入口）。图标也从齿轮换成信息图标：
 * 齿轮是「设置」的语汇，和底部页签栏那颗齿轮撞在一起反而看不出是「关于」。
 */
const GROUP_ABOUT: SettingRowDef[] = [
  { icon: I_INFO, title: '关于', action: 'about' },
  { icon: I_INFO, title: '上报日志', action: 'diagnostics' },
];

/**
 * 设置页的一行：官方符号图标 + 标题 + 右箭头
 *
 * 这里没有用 HDS 的 HdsListItemCard，两个原因：
 *   1) 它自带卡片外边距，行铺不满内容宽度，比同页的搜索框窄一圈；
 *   2) 想用 cardWidth/cardBackgroundColor/cardBorderRadius/hoverBorderRadius 去调，
 *      结果 cardWidth 会破坏它内部的宽度测量，整行文字直接消失、卡片塌掉。
 * 所以这一行自绘，按压态用 stateStyles 自己给，保证高亮严丝合缝覆盖整行。
 * HDS 组件仍用在子页路由/标题栏、音源设置列表、SnackBar、悬浮页签等处。
 */
@Component
struct SettingRow {
  @Prop icon: Resource;
  @Prop title: string = '';
  @Prop showDivider: boolean = false;
  onTap: () => void = () => {
  };

  build() {
    Column() {
      Row({ space: 13 }) {
        Stack({ alignContent: Alignment.Center }) {
          // 圆底色用 Column + 圆角画，不用 Circle().fill()：fill 收资源色时不可靠
          // （取不到就退回形状默认的黑色，之前那版设置页的图标圈就是一团黑）
          Column()
            .width(34)
            .height(34)
            .borderRadius(17)
            .backgroundColor(C_ICON_CIRCLE)
          IconGlyph({ symbol: this.icon, iconSize: 20, color: C_TEXT })
        }
        .width(34)
        .height(34)

        Text(this.title)
          .fontSize(F_ITEM)
          .fontColor(C_TEXT)
          .layoutWeight(1)
          .textAlign(TextAlign.Start)

        IconGlyph({ symbol: I_CHEVRON_RIGHT, iconSize: 18, color: C_CHEVRON })
      }
      .width('100%')
      .constraintSize({ minHeight: 60 })
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      .stateStyles({
        normal: { .backgroundColor(Color.Transparent) },
        pressed: { .backgroundColor(C_PRESSED) },
      })
      .onClick(() => {
        this.onTap();
      })

      if (this.showDivider) {
        Divider()
          .strokeWidth(0.6)
          .color(C_DIVIDER)
          .margin({ left: 61 })
      }
    }
    .width('100%')
  }
}

/**
 * 设置页
 *
 * 顶部是系统的 Search 组件；下面依次是登录卡、音源设置、播放/下载设置、外观、关于，
 * 每一组都是一张白色圆角卡（与洛雪一致）。搜索词会过滤各组里的设置项。
 */
@Component
export struct SettingsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @Prop sourceSummary: string = '未加载音源';
  onNavigate: (action: string) => void = () => {
  };
  @State keyword: string = '';
  @State exportingLog: boolean = false;
  private async exportLog(): Promise<void> {
    if (this.exportingLog) { return; }
    this.exportingLog = true;
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = ['listen-diagnostics-' + Date.now() + '.txt'];
      const uris = await new picker.DocumentViewPicker(this.getUIContext().getHostContext() as common.UIAbilityContext).save(options);
      if (uris.length === 0) { return; }
      const text = DiagnosticLog.getInstance().exportSnapshot();
      const file = fs.openSync(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { DiagnosticLog.getInstance().writeAll(file.fd, text); } finally { fs.closeSync(file); }
      this.toast('日志已保存，请自行发送给开发者');
    } catch (_) { this.toast('日志保存失败，请重试'); }
    finally { this.exportingLog = false; }
  }
  private showLogExport(): void {
    this.getUIContext().showAlertDialog({ title: '上报日志',
      message: '请先复现问题，再保存近期诊断日志并发送给开发者。日志包含设备环境、歌曲、完整请求地址与参数、接口响应和错误详情，未做脱敏，可能包含登录凭据；发送前可自行查看。不会自动上传。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '保存日志', action: () => { void this.exportLog(); } } });
  }

  /**
   * 窗口宽度（vp）：宽屏下这一页的卡并排（0 = 还没量到，按手机一列）
   *
   * 由壳层写进 AppStorage（见 pages/Index.ets 的 publishLayout），这里只订阅。
   */
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  /** 音乐平台登录态（设置卡上直接显示结果，省得每次点进登录页才知道登没登） */
  @StorageLink(K_MUSIC_LOGGED_WY) musicLogged: boolean = false;
  @StorageLink(K_MUSIC_NICK_WY) musicNick: string = '';
  @StorageLink(K_MUSIC_VIP_WY) musicVip: string = '';

  /** 「登录音乐」那张卡的副标题：未登录说清楚登录能换到什么，已登录直接报账号 */
  private loginSubtitle(): string {
    if (!this.musicLogged) {
      return '网易云未登录 · 登录后接口才返回母带等权益音质';
    }
    const name: string = this.musicNick.length > 0 ? this.musicNick : '网易云账号';
    return this.musicVip.length > 0 ? `已登录：${name} · ${this.musicVip}` : `已登录：${name}`;
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  /**
   * 清空「不感兴趣」名单（二次确认）
   *
   * 名单为空时不必弹框，直接说清楚「没有可清的」就行 —— 弹一个「确定清空吗」然后什么也没清
   * 是最容易让人以为按钮坏了的做法。
   */
  private confirmClearDismissed(): void {
    const count: number = DismissedSongs.getInstance().count();
    if (count === 0) {
      this.toast('「不感兴趣」名单还是空的（推荐页长按卡片就能标记）');
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '清空不感兴趣名单',
      message: `已标记 ${count} 首。清空后它们会重新出现在推荐里。`,
      autoCancel: true,
      buttons: [
        { value: '取消', action: () => { } },
        {
          value: '清空',
          fontColor: C_RED,
          action: () => {
            DismissedSongs.getInstance().clear();
            this.toast('已清空「不感兴趣」名单');
          },
        },
      ],
    });
  }

  /** 宽屏（够两列才并排，见 ui/Layout.ets 的 cardColumnsFor） */
  private cardsSideBySide(): boolean {
    return cardColumnsFor(this.windowWidth) > 1;
  }

  /** 按搜索词过滤一组设置项 */
  private filter(rows: SettingRowDef[]): SettingRowDef[] {
    const key: string = this.keyword.trim().toLowerCase();
    if (key.length === 0) {
      return rows;
    }
    return rows.filter((row: SettingRowDef) => row.title.toLowerCase().includes(key));
  }

  private matchesAccount(): boolean {
    const key: string = this.keyword.trim().toLowerCase();
    return key.length === 0 || ('登录音乐 网易云 账号 ' + this.musicNick).toLowerCase().includes(key);
  }

  private hasResults(): boolean {
    return this.matchesAccount() || this.filter(GROUP_PLATFORM).length > 0 ||
      this.filter(GROUP_SOURCE).length > 0 || this.filter(GROUP_SYNC).length > 0 ||
      this.filter(GROUP_PLAY).length > 0 || this.filter(GROUP_RECOMMEND).length > 0 ||
      this.filter(GROUP_THEME).length > 0 || this.filter(GROUP_LISTEN).length > 0 ||
      this.filter(GROUP_ABOUT).length > 0;
  }

  @Builder
  sectionTitle(title: string) {
    Text(title)
      .fontSize(17)
      .fontWeight(FontWeight.Medium)
      .fontColor(C_TEXT)
      .width('100%')
      .padding({ left: 4, top: 6 })
  }

  @Builder
  cardGroup(rows: SettingRowDef[]) {
    Column() {
      ForEach(this.filter(rows), (row: SettingRowDef, i: number) => {
        SettingRow({
          icon: row.icon,
          title: row.title,
          showDivider: i < this.filter(rows).length - 1,
          onTap: () => {
            if (row.action === 'diagnostics') { this.showLogExport(); return; }
            if (row.action === 'clear_dismissed') {
              this.confirmClearDismissed();
              return;
            }
            this.onNavigate(row.action);
          },
        })
      }, (row: SettingRowDef) => row.action)
    }
    .width('100%')
    .borderRadius(R_CARD)
    .border({ width: 0.5, color: C_DIVIDER })
    .backgroundColor(C_CARD)
    .clip(true)
  }

  @Builder
  hint(text: string) {
    Text(text)
      .fontSize(13)
      .fontColor(C_TEXT_SUB)
      .width('100%')
      .padding({ left: 4, right: 4 })
      .textAlign(TextAlign.Start)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        Scroll() {
          /**
           * 卡片的排布用 Flex 而不是 Column：**宽屏并排、窄屏一列**
           *
           * 窄屏是 `direction: Column` + 不换行 + main 间距 14，与原来的 `Column({ space: 14 })`
           * 逐像素一样；宽屏换成 `Row` + 换行，每张卡 48% 宽（见 cardWidthOf），自动一行两张。
           * 每张「卡 + 它下面那行说明」包在一个 Column 里当**一个单元**：不包的话两张卡之间
           * 会插进别人家的说明文字（并排时它们各自成一个格子）。
           */
          Flex({
            direction: this.cardsSideBySide() ? FlexDirection.Row : FlexDirection.Column,
            wrap: this.cardsSideBySide() ? FlexWrap.Wrap : FlexWrap.NoWrap,
            // 卡片高度差得远（一行的 vs 四行的），居中的话短卡会飘在半空
            alignItems: ItemAlign.Start,
            space: { main: LengthMetrics.vp(22), cross: LengthMetrics.vp(22) },
          }) {
          // 顶部占位：第一行落在透明标题栏下方，但它跟着内容一起滚走，
          // 所以往下滚时下面的设置项能进到标题栏底下并透出来
          // （用容器内边距就会把内容整块裁在标题栏下边缘，看着像"被顶栏挡住"）
          Column().height(this.topInset + 6).width('100%')

          // ------------------------------------------------ 搜索设置（系统 Search 组件）
          Search({ value: this.keyword, placeholder: '搜索设置' })
            .placeholderColor(C_TEXT_WEAK)
            .placeholderFont({ size: 15 })
            .textFont({ size: 15 })
            .height(48)
            .width('100%')
            .backgroundColor(C_CARD)
            .onChange((value: string) => {
              this.keyword = value;
            })

          // ------------------------------------------------ 登录音乐
          if (this.matchesAccount()) {
          Row({ space: 14 }) {
            Stack({ alignContent: Alignment.Center }) {
              Column()
                .width(52)
                .height(52)
                .borderRadius(26)
                .backgroundColor(C_FILL_SOFT_STRONG)
              IconGlyph({
              symbol: I_PERSON,
              iconSize: 34,
              color: C_RED,
            })
            }
            .width(52)
            .height(52)

            Column({ space: 5 }) {
              Text('登录音乐')
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text(this.loginSubtitle())
                .fontSize(F_SUB)
                .fontColor(C_TEXT_SUB)
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            IconGlyph({
              symbol: I_CHEVRON_RIGHT,
              iconSize: 18,
              color: C_CHEVRON,
            })
          }
          .width('100%')
          .constraintSize({ minHeight: 88 })
          .padding({ top: 16, bottom: 16 })
          .padding({ left: 16, right: 14 })
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)
          .onClick(() => {
            this.onNavigate('login');
          })
          }

          // ------------------------------------------------ 平台同步（实验性）
          // 紧跟在「登录音乐」下面：它把收藏写进登录音乐里登录的账号，默认关闭
          if (this.filter(GROUP_PLATFORM).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('账户与平台')
            this.cardGroup(GROUP_PLATFORM)
            this.hint('默认关闭 · 手动同步收藏，开启前请阅读平台风险说明')
          }
          .width('100%')
          }

          // ------------------------------------------------ 音源
          if (this.filter(GROUP_SOURCE).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('音乐来源')
            this.cardGroup(GROUP_SOURCE)
            this.hint(`当前音源：${this.sourceSummary}`)
          }
          .width(cardWidthOf(this.windowWidth))
          }

          // ------------------------------------------------ 同步
          if (this.filter(GROUP_SYNC).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('设备同步')
            this.cardGroup(GROUP_SYNC)
            this.hint('通过洛雪同步服务，在设备间同步列表与收藏')
          }
          .width(cardWidthOf(this.windowWidth))
          }

          // ------------------------------------------------ 播放 / 下载
          if (this.filter(GROUP_PLAY).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('播放与存储')
            this.cardGroup(GROUP_PLAY)
          }
          .width(cardWidthOf(this.windowWidth))
          }

          // ------------------------------------------------ 推荐
          if (this.filter(GROUP_RECOMMEND).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('推荐偏好')
            this.cardGroup(GROUP_RECOMMEND)
            this.hint('管理心动偏好，或恢复被标记为不感兴趣的歌曲')
          }
          .width(cardWidthOf(this.windowWidth))
          }

          // ------------------------------------------------ 外观
          if (this.filter(GROUP_THEME).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('个性外观')
            this.cardGroup(GROUP_THEME)
            this.hint('深浅模式、封面取色与界面材质')
          }
          .width(cardWidthOf(this.windowWidth))
          }

          // ------------------------------------------------ 听书
          if (this.filter(GROUP_LISTEN).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('听书入口')
            this.cardGroup(GROUP_LISTEN)
            this.hint('显示或隐藏听书页签，随时可在此恢复')
          }
          .width(cardWidthOf(this.windowWidth))
          }

          // ------------------------------------------------ 关于
          if (this.filter(GROUP_ABOUT).length > 0) {
          Column({ space: 8 }) {
            this.sectionTitle('支持与诊断')
            this.cardGroup(GROUP_ABOUT)
          }
          .width(cardWidthOf(this.windowWidth))
          }
          if (!this.hasResults()) {
            Column({ space: 8 }) {
              Text('未找到相关设置').fontSize(16).fontColor(C_TEXT)
              Text('试试搜索音源、播放、外观或账号').fontSize(13).fontColor(C_TEXT_SUB)
            }
            .width('100%')
            .padding({ top: 36, bottom: 36 })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: this.bottomInset + 16 })
      }
      .scrollBar(BarState.Off)
      .layoutWeight(1)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)

    // 顶栏渐隐：设置项从透明标题栏底下穿过时靠近顶部淡出，别顶穿「设置」两个字。
    // 高度只给到标题栏下缘再略多一点（壳层传来的 topInset 本身就是「状态栏 + 标题栏」），
    // 渐隐在标题栏下缘就收干净，不会顺带压暗下面正常的内容。
    TopFade({ fadeHeight: this.topInset + 10 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
