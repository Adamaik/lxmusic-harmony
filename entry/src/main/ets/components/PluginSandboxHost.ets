import { PluginRegistry } from '../core/plugin/PluginRegistry';
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PluginHost } from '../core/plugin/PluginHost';

const DOMAIN: number = 0x0001;
const TAG: string = 'SandboxHost';


interface LxBridgeObject {
  postMessage: (action: string, dataJson: string) => void;
}


@Component
export struct PluginSandboxHost {
  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: LxBridgeObject = {
    postMessage: (action: string, dataJson: string): void => {
      PluginHost.getInstance().handleBridgeMessage(action, dataJson);
    },
  };

  aboutToAppear(): void {
    const engine = PluginHost.getInstance();
    try {
      const context = this.getUIContext().getHostContext() as common.Context;

      PluginRegistry.getInstance().init(context);
      engine.attach(this.controller);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'sandbox host init failed: %{public}s', JSON.stringify(e));
    }
  }

  aboutToDisappear(): void { PluginHost.getInstance().detach(); }
  build() {
    Stack() {
      Web({ src: $rawfile('plugin_host.html'), controller: this.controller })
        .javaScriptProxy({
          object: this.bridge,
          name: 'pluginBridge',
          methodList: ['postMessage'],
          asyncMethodList: ['postMessage'],
          controller: this.controller,
        })
        .javaScriptAccess(true)
        .domStorageAccess(false)
        .fileAccess(false)
        .imageAccess(false)
        .onlineImageAccess(false)
        .zoomAccess(false)
        .onPageEnd(() => {
          const engine = PluginHost.getInstance();
          engine.onPageEnd();

        })
        .width('100%')
        .height('100%')
    }
    .width(1)
    .height(1)
    .opacity(0.01)
    .focusable(false)
  }
}
