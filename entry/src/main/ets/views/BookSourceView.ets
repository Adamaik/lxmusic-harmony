import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';

import { BookEngine, K_BOOK_SOURCES_VERSION } from '../core/book/BookEngine';
import { BookShelf } from '../core/book/BookShelf';
import { BookSourceInfo } from '../core/book/BookTypes';
import { BookLoginWeb } from '../components/BookLoginWeb';
import { C_BG, C_CARD, C_DIVIDER, C_FILL_SOFT, C_ICON, C_RED, C_RED_TINT, C_TEXT, C_TEXT_SUB,
  C_TEXT_WEAK, F_ITEM, F_SUB, R_CARD, R_PILL } from '../ui/Theme';
import { I_IMPORT, I_REFRESH, I_TRASH, IconGlyph } from '../ui/Icons';
import { EmptyState, SectionTitle } from '../ui/Widgets';
import { CONTENT_MAX_WIDTH, contentColumnsFor, K_WINDOW_WIDTH, LAYOUT_UNBOUNDED } from '../ui/Layout';

/**
 * 听书书源管理页（独立二级页）
 *
 * 现代卡片分组语言：
 * - 顶部双主次大圆角操作钮（在线导入 / 本地导入）
 * - 在线导入半模态面板：单输入框自动识别链接（http/https）或 JSON 正文
 * - 本地导入支持一次选择多个 .json 文件批量导入
 * - 已导入书源采用分组卡片 + 首字圆角头像 + 网页登录与二次确认删除
 */
@Component
export struct BookSourceView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @Prop safeTop: number = 0;
  @Prop safeBottom: number = 0;

  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink(K_BOOK_SOURCES_VERSION) @Watch('refresh') sourcesVersion: number = 0;

  @State sources: BookSourceInfo[] = [];
  @State loggedIds: string[] = [];

  @State importOpen: boolean = false;
  @State importInput: string = '';
  @State busy: boolean = false;
  @State sourceStatus: string = '';

  /** 书源登录弹窗 */
  @State loginOpen: boolean = false;
  @State loginSourceId: string = '';
  @State loginSourceName: string = '';
  @State loginStatus: string = '';
  @State loginBusy: boolean = false;

  /** 网页登录覆盖层 */
  @State loginWebOpen: boolean = false;
  @State loginWebSourceId: string = '';
  @State loginWebTitle: string = '';
  @State loginWebUrl: string = '';
  @State loginWebSite: string = '';

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.Context;
    BookShelf.getInstance().init(context);
    this.refresh();
  }

  private refresh(): void {
    const engine = BookEngine.getInstance();
    this.sources = engine.listSources();
    const logged: string[] = [];
    for (const info of this.sources) {
      if (engine.hasLoginInfo(info.id)) {
        logged.push(info.id);
      }
    }
    this.loggedIds = logged;
  }

  private columns(): number {
    return contentColumnsFor(this.windowWidth);
  }

  private formMaxWidth(): number {
    return this.columns() > 1 ? CONTENT_MAX_WIDTH : LAYOUT_UNBOUNDED;
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message });
  }

  private initialOf(name: string): string {
    const t: string = name.trim();
    return t.length > 0 ? t.substring(0, 1).toUpperCase() : '书';
  }

  // ------------------------------------------------------------ 导入与删除

  private async submitOnlineImport(): Promise<void> {
    const raw: string = this.importInput.trim();
    if (raw.length === 0) {
      this.sourceStatus = '请输入书源链接或 JSON 内容';
      return;
    }
    this.busy = true;
    const isUrl: boolean = /^https?:\/\//i.test(raw);
    this.sourceStatus = isUrl ? '正在从链接拉取书源…' : '正在解析书源 JSON…';
    try {
      const imported: BookSourceInfo[] = isUrl
        ? await BookEngine.getInstance().importFromUrl(raw)
        : BookEngine.getInstance().importSources(raw);
      this.refresh();
      this.sourceStatus = `已导入 ${imported.length} 个书源：${imported[0].name}${imported.length > 1 ? ' 等' : ''}`;
      this.importInput = '';
      this.importOpen = false;
      this.toast(this.sourceStatus);
    } catch (e) {
      this.sourceStatus = `导入失败：${(e as Error).message}`;
    } finally {
      this.busy = false;
    }
  }

  private async pickSourceFile(): Promise<void> {
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 20;
      options.fileSuffixFilters = ['.json'];
      const documentPicker: picker.DocumentViewPicker =
        new picker.DocumentViewPicker(this.getUIContext().getHostContext() as common.Context);
      const uris: string[] = await documentPicker.select(options);
      if (uris === undefined || uris === null || uris.length === 0) {
        return;
      }
      this.busy = true;
      this.sourceStatus = `正在导入 ${uris.length} 个书源文件…`;
      let totalSources: number = 0;
      let successFiles: number = 0;
      const errors: string[] = [];
      try {
        for (const uri of uris) {
          try {
            const imported: BookSourceInfo[] = BookEngine.getInstance().importFromUri(uri);
            totalSources += imported.length;
            successFiles++;
          } catch (e) {
            errors.push((e as Error).message);
          }
        }
        this.refresh();
        if (totalSources > 0 && errors.length === 0) {
          this.sourceStatus = `已从 ${successFiles} 个文件导入 ${totalSources} 个书源`;
        } else if (totalSources > 0) {
          this.sourceStatus = `已从 ${successFiles} 个文件导入 ${totalSources} 个书源（${errors.length} 个失败：${errors[0]}）`;
        } else {
          this.sourceStatus = `导入失败：${errors.length > 0 ? errors[0] : '未识别到有效书源'}`;
        }
        this.toast(this.sourceStatus);
      } finally {
        this.busy = false;
      }
    } catch (e) {
      this.sourceStatus = `选择文件失败：${(e as Error).message}`;
    }
  }

  private confirmRemoveSource(info: BookSourceInfo): void {
    this.getUIContext().showAlertDialog({
      title: '删除书源',
      message: `确定删除「${info.name}」吗？该书源下已加入书架的书籍也会一并移除。`,
      autoCancel: true,
      buttons: [
        { value: '取消', action: () => { } },
        {
          value: '删除',
          fontColor: C_RED,
          action: () => {
            this.removeSource(info.id);
          },
        },
      ],
    });
  }

  private removeSource(id: string): void {
    BookEngine.getInstance().removeSource(id);
    BookShelf.getInstance().dropBySource(id);
    this.refresh();
    this.sourceStatus = '已删除该书源';
    this.toast('已删除该书源');
  }

  // ------------------------------------------------------------ 书源登录

  private isLoggedIn(info: BookSourceInfo): boolean {
    return this.loggedIds.includes(info.id);
  }

  private openLogin(info: BookSourceInfo): void {
    this.loginSourceId = info.id;
    this.loginSourceName = info.name;
    this.loginStatus = this.isLoggedIn(info) ? '已保存登录信息，可直接重新登录或清除' : '';
    this.loginBusy = false;
    this.loginOpen = true;
  }

  private openWebLogin(): void {
    const engine = BookEngine.getInstance();
    const url: string = engine.loginPageUrl(this.loginSourceId);
    if (!/^https?:/i.test(url)) {
      this.loginStatus = '这个书源没有可打开的登录页（缺 loginUrl / bookSourceUrl）';
      return;
    }
    const info: BookSourceInfo | null = engine.getSource(this.loginSourceId);
    this.loginWebSourceId = this.loginSourceId;
    this.loginWebTitle = this.loginSourceName;
    this.loginWebUrl = url;
    this.loginWebSite = info !== null ? info.url : '';
    this.loginOpen = false;
    this.loginWebOpen = true;
  }

  private onWebLoginClosed(cookie: string): void {
    this.loginWebOpen = false;
    const text: string = cookie !== undefined && cookie !== null ? cookie.trim() : '';
    if (text.length === 0) {
      this.loginStatus = '没抓到 Cookie（可能还没登录成功）';
      return;
    }
    BookEngine.getInstance().saveWebLogin(this.loginWebSourceId, text);
    this.loginStatus = `已抓取本站 Cookie（${text.length} 字符）并保存`;
    this.refresh();
    this.toast('登录信息已保存');
  }

  private async checkLoginNow(): Promise<void> {
    const engine = BookEngine.getInstance();
    this.loginBusy = true;
    try {
      const text: string = await engine.checkLogin(this.loginSourceId);
      if (text.length === 0) {
        this.loginStatus = '这个书源没有提供登录检查';
      } else if (text === 'false' || text === '0') {
        this.loginStatus = '还没登录（检查未通过）';
      } else {
        this.loginStatus = `登录检查：${text}`;
      }
      this.refresh();
    } catch (e) {
      this.loginStatus = `检查失败：${(e as Error).message}`;
    } finally {
      this.loginBusy = false;
    }
  }

  private clearLoginNow(): void {
    BookEngine.getInstance().clearLoginInfo(this.loginSourceId);
    this.loginStatus = '已清除登录信息';
    this.refresh();
    this.toast('已清除登录信息');
  }

  private sourceLine(info: BookSourceInfo): string {
    const caps: string[] = [];
    if (info.canSearch) {
      caps.push('搜索');
    }
    if (info.canExplore) {
      caps.push('发现');
    }
    const suffix: string = caps.length > 0 ? caps.join('/') : '无搜索';
    return `${info.group.length > 0 ? info.group + ' · ' : ''}${suffix} · ${info.url}`;
  }

  @Builder
  importSheet() {
    Column({ space: 14 }) {
      Text('支持填入书源直链（http/https），或直接粘贴阅读（Legado）JSON 正文。')
        .fontSize(F_SUB)
        .fontColor(C_TEXT_SUB)
        .width('100%')
        .textAlign(TextAlign.Start)

      TextArea({ text: this.importInput, placeholder: 'https://… 或粘贴书源 JSON' })
        .placeholderColor(C_TEXT_WEAK)
        .placeholderFont({ size: 14 })
        .fontSize(13.5)
        .height(120)
        .width('100%')
        .backgroundColor(C_FILL_SOFT)
        .borderRadius(14)
        .padding(12)
        .onChange((value: string) => {
          this.importInput = value;
        })

      Button(this.busy ? '正在导入…' : '导入书源')
        .type(ButtonType.Capsule)
        .height(44)
        .width('100%')
        .backgroundColor(C_RED)
        .fontColor(Color.White)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .enabled(!this.busy && this.importInput.trim().length > 0)
        .onClick(() => {
          void this.submitOnlineImport();
        })

      Column().height(this.bottomInset + 8)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  loginSheet() {
    Column({ space: 12 }) {
      Text(this.loginSourceName)
        .fontSize(F_ITEM)
        .fontColor(C_TEXT)
        .fontWeight(FontWeight.Medium)
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

      Button('网页登录')
        .fontSize(15)
        .height(44)
        .width('100%')
        .enabled(!this.loginBusy)
        .onClick(() => {
          this.openWebLogin();
        })
      Text('在应用内打开该站点的登录页，登录成功后点右上角「完成」，应用会自动抓取本站 Cookie。')
        .fontSize(F_SUB)
        .fontColor(C_TEXT_SUB)
        .width('100%')
        .textAlign(TextAlign.Start)

      if (this.loginStatus.length > 0) {
        Text(this.loginStatus)
          .fontSize(F_SUB)
          .fontColor(C_TEXT_SUB)
          .width('100%')
          .textAlign(TextAlign.Start)
      }

      Row({ space: 10 }) {
        Button(this.loginBusy ? '处理中…' : '检查登录')
          .fontSize(14)
          .height(38)
          .layoutWeight(1)
          .enabled(!this.loginBusy)
          .onClick(() => {
            void this.checkLoginNow();
          })
        Button('清除登录')
          .fontSize(14)
          .height(38)
          .layoutWeight(1)
          .enabled(!this.loginBusy)
          .onClick(() => {
            this.clearLoginNow();
          })
      }
      .width('100%')

      Column().height(this.bottomInset + 12)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 4 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  loginWebCover() {
    BookLoginWeb({
      title: this.loginWebTitle,
      loginUrl: this.loginWebUrl,
      siteUrl: this.loginWebSite,
      safeTop: this.safeTop,
      safeBottom: this.safeBottom,
      onClose: (cookie: string) => {
        this.onWebLoginClosed(cookie);
      },
    })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Scroll() {
        Column({ space: 14 }) {
          Column().height(this.topInset + 8).width('100%')

          Row({ space: 12 }) {
            Button('在线导入')
              .type(ButtonType.Capsule)
              .fontSize(15.5)
              .fontWeight(FontWeight.Medium)
              .height(46)
              .layoutWeight(1)
              .backgroundColor(C_RED)
              .fontColor(Color.White)
              .enabled(!this.busy)
              .onClick(() => {
                this.importOpen = true;
              })

            Button('本地导入')
              .type(ButtonType.Capsule)
              .fontSize(15.5)
              .fontWeight(FontWeight.Medium)
              .height(46)
              .layoutWeight(1)
              .backgroundColor(C_CARD)
              .fontColor(C_TEXT)
              .enabled(!this.busy)
              .onClick(() => {
                void this.pickSourceFile();
              })
          }
          .width('100%')
          .constraintSize({ maxWidth: this.formMaxWidth() })

          if (this.sourceStatus.length > 0) {
            Text(this.sourceStatus)
              .fontSize(F_SUB)
              .fontColor(C_TEXT_SUB)
              .width('100%')
              .padding({ left: 4, right: 4 })
              .textAlign(TextAlign.Start)
          }

          Row({ space: 8 }) {
            SectionTitle({ text: `已导入书源（${this.sources.length}）` })
            Blank()
            IconGlyph({ symbol: I_REFRESH, iconSize: 18, color: C_ICON })
              .onClick(() => {
                this.refresh();
                this.sourceStatus = '已刷新';
              })
              .accessibilityText('刷新书源列表')
              .accessibilityLevel('yes')
          }
          .width('100%')
          .padding({ top: 4 })

          if (this.sources.length === 0) {
            EmptyState({
              icon: I_IMPORT,
              text: '还没有听书书源',
              hint: '点上方「在线导入」输入书源链接或 JSON，或「本地导入」一次选择多个 .json 文件。',
              topPadding: 36,
            })
          } else {
            Column() {
              ForEach(this.sources, (info: BookSourceInfo, index: number) => {
                Column() {
                  Row({ space: 12 }) {
                    Stack({ alignContent: Alignment.Center }) {
                      Text(this.initialOf(info.name))
                        .fontSize(16)
                        .fontWeight(FontWeight.Bold)
                        .fontColor(C_RED)
                    }
                    .width(40)
                    .height(40)
                    .borderRadius(12)
                    .backgroundColor(C_RED_TINT)

                    Column({ space: 4 }) {
                      Row({ space: 6 }) {
                        Text(info.name)
                          .fontSize(15.5)
                          .fontWeight(FontWeight.Medium)
                          .fontColor(C_TEXT)
                          .maxLines(1)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .layoutWeight(1)
                        if (info.needLogin && !this.isLoggedIn(info)) {
                          Text('需登录')
                            .fontSize(10.5)
                            .fontColor(C_TEXT_SUB)
                            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                            .backgroundColor(C_FILL_SOFT)
                            .borderRadius(6)
                        }
                      }
                      .width('100%')

                      Text(this.sourceLine(info))
                        .fontSize(F_SUB)
                        .fontColor(C_TEXT_SUB)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .width('100%')
                        .textAlign(TextAlign.Start)
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)

                    if (info.needLogin) {
                      Text(this.isLoggedIn(info) ? '重新登录' : '登录')
                        .fontSize(12.5)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(this.isLoggedIn(info) ? C_TEXT_SUB : C_RED)
                        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                        .backgroundColor(this.isLoggedIn(info) ? C_FILL_SOFT : C_RED_TINT)
                        .borderRadius(R_PILL)
                        .onClick(() => {
                          this.openLogin(info);
                        })
                        .accessibilityText(this.isLoggedIn(info)
                          ? `已登录书源 ${info.name}，点按可重新登录`
                          : `登录书源 ${info.name}`)
                        .accessibilityLevel('yes')
                    }

                    IconGlyph({ symbol: I_TRASH, iconSize: 18, color: C_TEXT_WEAK })
                      .padding({ left: 6, right: 4, top: 6, bottom: 6 })
                      .onClick(() => {
                        this.confirmRemoveSource(info);
                      })
                      .accessibilityText(`删除书源 ${info.name}`)
                      .accessibilityLevel('yes')
                  }
                  .width('100%')
                  .padding({ left: 14, right: 12, top: 12, bottom: 12 })

                  if (index < this.sources.length - 1) {
                    Divider()
                      .strokeWidth(0.6)
                      .color(C_DIVIDER)
                      .margin({ left: 66, right: 14 })
                  }
                }
              }, (info: BookSourceInfo) => `${info.id}|${this.isLoggedIn(info) ? 'in' : 'out'}`)
            }
            .width('100%')
            .backgroundColor(C_CARD)
            .borderRadius(R_CARD)
          }

          Column().height(this.bottomInset + 48).width('100%')
        }
        .width('100%')
        .padding({ left: 16, right: 16 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .bindContentCover($$this.loginWebOpen, this.loginWebCover(), {
        modalTransition: ModalTransition.NONE,
      })

      // 标题栏实心底色防穿透层（与 SourceSettingsView 同款）
      Column()
        .width('100%')
        .height(this.topInset)
        .backgroundColor(C_BG)

      // 在线导入 Sheet 独立 1×1 挂载点，避免与 loginOpen Sheet 互相干扰
      Column()
        .width(1)
        .height(1)
        .position({ x: 0, y: 0 })
        .bindSheet($$this.importOpen, this.importSheet(), {
          preferType: SheetType.BOTTOM,
          detents: [SheetSize.MEDIUM],
          dragBar: true,
          showClose: true,
          title: { title: '在线导入书源' },
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
    .bindSheet($$this.loginOpen, this.loginSheet(), {
      preferType: SheetType.BOTTOM,
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      detentSelection: SheetSize.MEDIUM,
      dragBar: true,
      showClose: true,
      title: { title: '书源登录' },
    })
  }
}
