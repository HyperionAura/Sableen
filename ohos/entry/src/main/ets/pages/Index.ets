import { common } from '@kit.AbilityKit';
import { updateManager } from '@kit.AppGalleryKit';
import { webview } from '@kit.ArkWeb';
import { bindAssets, origin } from '../WebAssets';

@Entry
@Component
struct Index {
  private controller: webview.WebviewController = new webview.WebviewController();
  private ability: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private checking: boolean = false;
  @State private failed: boolean = false;

  private notify(message: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message });
    } catch {
      // The window may have closed before the AppGallery response arrived.
    }
  }

  private async update(): Promise<void> {
    if (this.checking) {
      return;
    }
    this.checking = true;
    try {
      const result = await updateManager.checkAppUpdate(this.ability);
      if (result.updateAvailable === updateManager.UpdateAvailableCode.LATER_VERSION_EXIST) {
        const shown = await updateManager.showUpdateDialog(this.ability);
        if (shown !== updateManager.ShowUpdateResultCode.SHOW_DIALOG_SUCCESS) {
          throw new Error('Update dialog unavailable');
        }
      } else {
        this.notify($r('app.string.current'));
      }
    } catch {
      this.notify($r('app.string.update_failed'));
    } finally {
      this.checking = false;
    }
  }

  onBackPress(): boolean {
    try {
      if (this.controller.accessBackward()) {
        this.controller.backward();
        return true;
      }
    } catch {
      // Let the system handle Back when the Web component is detached.
    }
    return false;
  }

  onPageHide(): void {
    try {
      this.controller.pauseAllMedia();
    } catch {
      // A detached Web component already stopped its media session.
    }
  }

  @Builder
  player() {
    Web({ src: origin, controller: this.controller })
      .width('100%').height('100%')
      .javaScriptAccess(true).domStorageAccess(true).fileAccess(false)
      .mixedMode(MixedMode.None).mediaPlayGestureAccess(false)
      .onControllerAttached(() => {
        try {
          bindAssets(this.controller, this.ability.resourceManager);
        } catch {
          this.failed = true;
        }
      })
      .onErrorReceive((event) => {
        if (event?.request.isMainFrame()) {
          this.failed = true;
        }
      })
      .onHttpErrorReceive((event) => {
        if (event?.request.isMainFrame()) {
          this.failed = true;
        }
      })
      .onRenderExited(() => { this.failed = true; })
      .onLoadIntercept((event) => {
        if (!event || !event.data.isMainFrame()) {
          return false;
        }
        const target = event.data.getRequestUrl();
        if (target === origin + 'appgallery-update') {
          this.update();
          return true;
        }
        if (target.startsWith(origin)) {
          return false;
        }
        if (target === 'https://github.com/HyperionAura/Sableen' ||
          target.startsWith('https://github.com/HyperionAura/Sableen/') ||
          target.startsWith('https://hongguoduanju.com/')) {
          this.ability.openLink(target).catch(() => {
            this.notify($r('app.string.link_failed'));
          });
        }
        return true;
      })
  }

  build() {
    Stack() {
      if (this.failed) {
        Button($r('app.string.retry')).onClick(() => { this.failed = false; })
      } else {
        this.player()
      }
    }.width('100%').height('100%')
  }
}
