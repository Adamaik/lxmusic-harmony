import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { PluginRegistry } from '../core/plugin/PluginRegistry';
import { PluginHost } from '../core/plugin/PluginHost';
import { PluginPackage, PluginRecord } from '../core/plugin/PluginTypes';
import { PluginCatalog, PluginCatalogEntry } from '../core/plugin/PluginCatalog';
import { PlaySession } from '../core/player/PlaySession';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_SUB, R_CARD } from '../ui/Theme';

@Component
export struct PluginSettingsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @State records: PluginRecord[] = [];
  @State entries: PluginCatalogEntry[] = [];
  @State catalogUrl: string = '';
  @State packageUrl: string = '';
  @State status: string = '';
  @State busy: boolean = false;
  @State showCatalog: boolean = false;
  private visible: boolean = false;
  private context(): common.UIAbilityContext { return this.getUIContext().getHostContext() as common.UIAbilityContext; }
  aboutToAppear(): void {
    this.visible = true;
    try {
      PluginRegistry.getInstance().init(this.context());
      PluginCatalog.getInstance().init(this.context());
      this.catalogUrl = PluginCatalog.getInstance().getUrl();
      this.refresh();
    } catch (error) { this.status = (error as Error).message; }
  }
  aboutToDisappear(): void { this.visible = false; }
  private refresh(): void { this.records = PluginRegistry.getInstance().list(); }
  private permissions(pkg: PluginPackage): string {
    return `能力：${pkg.manifest.capabilities.join('、')}\n网络域名：${pkg.manifest.networkDomains.join('、') || '不请求网络'}\n安装后默认停用，启用前需授权。插件由作者提供，摘要校验不代表作者身份认证。`;
  }
  private async preview(text: string, expectedId: string = '', expectedVersion: string = ''): Promise<void> {
    const pkg: PluginPackage = await PluginRegistry.getInstance().preview(text);
    if (expectedId.length > 0 && pkg.manifest.id !== expectedId) { throw new Error('下载的插件 ID 与所选条目不一致'); }
    if (expectedVersion.length > 0 && pkg.manifest.version !== expectedVersion) { throw new Error('下载的插件版本与目录不一致，请刷新目录'); }
    if (!this.visible) { return; }
    this.getUIContext().showAlertDialog({
      title: `安装 ${pkg.manifest.name} ${pkg.manifest.version}`,
      message: `${pkg.manifest.description || ''}\n${this.permissions(pkg)}`,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '安装', action: () => { void this.install(pkg); } },
    });
  }
  private async install(pkg: PluginPackage): Promise<void> {
    if (this.busy || !this.visible) { return; }
    this.busy = true;
    try {
      await PluginRegistry.getInstance().install(pkg);
      this.refresh();
      this.status = `${pkg.manifest.name} 已安装，请确认权限后启用`;
    } catch (error) { this.status = `安装失败：${(error as Error).message}`; }
    finally { this.busy = false; }
  }
  private async importLocal(): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      const paths: string[] = await new picker.DocumentViewPicker(this.context()).select({ maxSelectNumber: 1 });
      if (paths.length === 0) { return; }
      const file = fs.openSync(paths[0], fs.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const size: number = fs.statSync(file.fd).size;
        if (size <= 0 || size > 2 * 1024 * 1024) { throw new Error('请选择 2 MiB 以内的插件 JSON 文件'); }
        const data: ArrayBuffer = new ArrayBuffer(size);
        const count: number = fs.readSync(file.fd, data);
        if (count !== size) { throw new Error('插件文件未完整读取'); }
        text = util.TextDecoder.create('utf-8').decodeWithStream(new Uint8Array(data));
      } finally { fs.closeSync(file); }
      await this.preview(text);
    } catch (error) { this.status = `导入失败：${(error as Error).message}`; }
    finally { this.busy = false; }
  }
  private async fromUrl(url: string, expectedId: string = '', expectedVersion: string = ''): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    this.status = '正在下载并校验插件…';
    try {
      const text: string = await PluginCatalog.getInstance().download(url.trim());
      await this.preview(text, expectedId, expectedVersion);
      this.status = '校验完成，请核对安装内容与权限';
    } catch (error) { this.status = (error as Error).message; }
    finally { this.busy = false; }
  }
  private async example(name: string): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      const bytes: Uint8Array = this.context().resourceManager.getRawFileContentSync(name);
      await this.preview(util.TextDecoder.create('utf-8').decodeWithStream(bytes));
    } catch (error) { this.status = (error as Error).message; }
    finally { this.busy = false; }
  }
  private async loadCatalog(): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      const address: string = this.catalogUrl.trim();
      const entries: PluginCatalogEntry[] = await PluginCatalog.getInstance().load(address);
      if (!this.visible) { return; }
      PluginCatalog.getInstance().setUrl(address);
      this.entries = entries;
      this.status = `已加载 ${entries.length} 个插件；目录提供方不等于插件作者，请核对权限`;
    } catch (error) { this.status = (error as Error).message; }
    finally { this.busy = false; }
  }
  private changeEnabled(item: PluginRecord): void {
    if (this.busy) { return; }
    if (item.enabled) { this.setEnabled(item.manifest.id, false); return; }
    this.getUIContext().showAlertDialog({
      title: `启用 ${item.manifest.name}`,
      message: `允许能力：${item.manifest.capabilities.join('、')}\n允许访问：${item.manifest.networkDomains.join('、') || '无网络域名'}\n歌词插件会收到当前歌曲的名称、歌手与平台信息。可随时停用。`,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '授权并启用', action: () => { if (this.visible) { this.setEnabled(item.manifest.id, true); } } },
    });
  }
  private setEnabled(id: string, enabled: boolean): void {
    try {
      PluginRegistry.getInstance().setEnabled(id, enabled);
      this.refresh();
      this.status = enabled ? '已启用，下次获取歌词时生效；已有缓存歌词保持不变' : '已停用，进行中的插件请求已取消';
    } catch (error) { this.status = (error as Error).message; }
  }
  private remove(item: PluginRecord): void {
    this.getUIContext().showAlertDialog({
      title: `删除 ${item.manifest.name}？`, message: '将停用插件并删除插件包及其独立数据。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', action: () => {
        if (!this.visible || this.busy) { return; }
        try { PluginRegistry.getInstance().remove(item.manifest.id); this.refresh(); this.status = '插件已删除'; }
        catch (error) { this.status = (error as Error).message; }
      } },
    });
  }
  private disableAll(): void {
    try { PluginRegistry.getInstance().disableAll(); this.refresh(); this.status = '所有插件已停用'; }
    catch (error) { this.status = (error as Error).message; }
  }
  private async tryCurrent(item: PluginRecord): Promise<void> {
    const song = PlaySession.getInstance().current;
    if (song === null) { this.status = '请先选择一首歌曲，再试运行插件'; return; }
    if (this.busy) { return; }
    this.busy = true;
    try {
      const input: Record<string, string> = { 'id': song.id, 'name': song.name, 'singer': song.singer, 'source': song.source,
        'musicInfoJson': song.musicInfoJson };
      const result: string = await PluginHost.getInstance().invoke(item.manifest.id, item.manifest.capabilities[0], JSON.stringify(input), 5000);
      this.status = `试运行结果（不修改歌曲）：\n${result.slice(0, 2000)}`;
    } catch (error) { this.status = `试运行失败：${(error as Error).message}`; }
    finally { this.busy = false; }
  }

  @Builder
  private installedCard(item: PluginRecord) {
    Column({ space: 10 }) {
      Row() {
        Text(item.manifest.name).fontSize(18).fontWeight(FontWeight.Medium).fontColor(C_TEXT).layoutWeight(1)
        Text(item.enabled ? '已启用' : '已停用').fontSize(12).fontColor(item.enabled ? C_RED : C_TEXT_SUB)
      }.width('100%')
      Text(`${item.manifest.version} · ${item.manifest.author || '未署名'}`).fontSize(12).fontColor(C_TEXT_SUB).width('100%')
      Text(item.manifest.description || item.manifest.capabilities.join(' · ')).fontSize(14).fontColor(C_TEXT_SUB).width('100%')
      Row({ space: 8 }) {
        Button(item.enabled ? '停用' : '启用').layoutWeight(1).height(44).enabled(!this.busy).onClick(() => this.changeEnabled(item))
        Button('删除').layoutWeight(1).height(44).fontColor(C_RED).enabled(!this.busy).onClick(() => this.remove(item))
      }.width('100%')
      Row({ space: 8 }) {
        Button('用当前歌曲试运行').layoutWeight(1).height(44).enabled(!this.busy && item.enabled).onClick(() => { void this.tryCurrent(item); })
        if (item.manifest.updateUrl !== undefined && item.manifest.updateUrl.length > 0) {
          Button('检查更新').height(44).enabled(!this.busy).onClick(() => { void this.fromUrl(item.manifest.updateUrl || '', item.manifest.id); })
        }
      }.width('100%')
    }.padding(16).width('100%').backgroundColor(C_CARD).borderRadius(R_CARD)
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Blank().height(this.topInset + 6)
        Row({ space: 10 }) {
          Button('已安装').layoutWeight(1).height(44).onClick(() => { this.showCatalog = false; this.refresh(); })
          Button('插件目录').layoutWeight(1).height(44).onClick(() => { this.showCatalog = true; })
        }.width('100%')
        if (this.status.length > 0) {
          Text(this.status).fontSize(14).fontColor(C_TEXT_SUB).width('100%').padding(12).backgroundColor(C_CARD).borderRadius(12)
        }
        if (!this.showCatalog) {
          Column({ space: 12 }) {
            Text('安装扩展').fontSize(18).fontWeight(FontWeight.Medium).fontColor(C_TEXT).width('100%')
            Text('支持聆听插件 JSON 包。洛雪音源仍在“音源设置”管理。歌词能力已接入播放；元数据和取址能力可在这里试运行。').fontSize(13).fontColor(C_TEXT_SUB).width('100%')
            Button('从文件导入').height(44).width('100%').enabled(!this.busy).onClick(() => { void this.importLocal(); })
            TextInput({ text: this.packageUrl, placeholder: '插件 JSON 的 HTTPS 直链' }).onChange((text: string) => { this.packageUrl = text; })
            Button('下载并查看权限').height(44).width('100%').enabled(!this.busy && this.packageUrl.trim().length > 0).onClick(() => { void this.fromUrl(this.packageUrl); })
          }.padding(16).width('100%').backgroundColor(C_CARD).borderRadius(R_CARD)
          if (this.records.length > 0) {
            Button('停用全部插件').height(44).width('100%').enabled(!this.busy).onClick(() => this.disableAll())
            ForEach(this.records, (item: PluginRecord) => { this.installedCard(item) }, (item: PluginRecord) => item.manifest.id)
          } else { Text('还没有安装插件').fontColor(C_TEXT_SUB).padding(20) }
        } else {
          Column({ space: 12 }) {
            Text('内置示例').fontSize(18).fontWeight(FontWeight.Medium).fontColor(C_TEXT).width('100%')
            Text('用于了解插件能力，默认不安装、不启用。示例不提供音乐资源。').fontSize(13).fontColor(C_TEXT_SUB).width('100%')
            Button('歌词示例 · 离线演示').height(44).width('100%').enabled(!this.busy).onClick(() => { void this.example('plugin-example-lyrics.json'); })
            Button('元数据示例 · 名称整理').height(44).width('100%').enabled(!this.busy).onClick(() => { void this.example('plugin-example-metadata.json'); })
          }.padding(16).width('100%').backgroundColor(C_CARD).borderRadius(R_CARD)
          Column({ space: 12 }) {
            Text('添加第三方插件目录').fontSize(18).fontWeight(FontWeight.Medium).fontColor(C_TEXT).width('100%')
            Text('填写作者提供的目录地址，浏览后逐个确认安装。当前没有内置公共市场服务。').fontSize(13).fontColor(C_TEXT_SUB).width('100%')
            TextInput({ text: this.catalogUrl, placeholder: '目录 JSON 的 HTTPS 地址' }).onChange((text: string) => { this.catalogUrl = text; })
            Button('加载并保存目录').height(44).width('100%').enabled(!this.busy && this.catalogUrl.trim().length > 0).onClick(() => { void this.loadCatalog(); })
          }.padding(16).width('100%').backgroundColor(C_CARD).borderRadius(R_CARD)
          ForEach(this.entries, (item: PluginCatalogEntry) => {
            Column({ space: 10 }) {
              Text(`${item.name} · ${item.version}`).fontSize(17).fontColor(C_TEXT).width('100%')
              Text(item.description).fontSize(14).fontColor(C_TEXT_SUB).width('100%')
              Button('查看并安装').width('100%').height(44).enabled(!this.busy).onClick(() => { void this.fromUrl(item.url, item.id, item.version); })
            }.padding(16).width('100%').backgroundColor(C_CARD).borderRadius(R_CARD)
          }, (item: PluginCatalogEntry) => item.id)
        }
        Blank().height(this.bottomInset + 24)
      }.padding({ left: 16, right: 16 }).width('100%')
    }.width('100%').height('100%').backgroundColor(C_BG)
  }
}
