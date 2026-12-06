import UIAbility from '@ohos.app.ability.UIAbility';
import type { AbilityConstant, Want } from '@kit.AbilityKit';
import window from '@ohos.window';
import { BusinessError } from '@ohos.base';

/** 前后台标记：Index.ets 通过 @StorageLink 监听，切后台时暂停 Web 的渲染与计时器。 */
export const APP_BACKGROUND_KEY: string = 'foliaAppInBackground';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 性能实验记录：按华为文档在 onCreate 里调用 webview.WebviewController.initializeWebEngine()
    // 预启动 ArkWeb 渲染进程，实测（HBN-AL00 / HarmonyOS 7.0.0.111）反而让
    // contentLoaded→pageBegin 从 ~570ms 涨到 ~900ms、pageEnd 从 ~400ms 涨到 ~900-1400ms，
    // 与官方数据相反，故不启用，保持默认启动路径。
    AppStorage.setOrCreate(APP_BACKGROUND_KEY, false);
  }

  /**
   * 切到后台：通知首页暂停 Web 的动画与全部 JS 计时器（Index.ets 里做）。
   *
   * 音频播放不经过 WebView（FoliaNativePlayer 走原生 AVPlayer），暂停 Web 不影响听歌；
   * 但界面上的 rAF 动效、队列同步轮询、桥接心跳在后台都没有意义，继续跑只会白白发热。
   */
  onBackground(): void {
    AppStorage.setOrCreate(APP_BACKGROUND_KEY, true);
    console.info('[FoliaPerf] app background');
  }

  onForeground(): void {
    AppStorage.setOrCreate(APP_BACKGROUND_KEY, false);
    console.info('[FoliaPerf] app foreground');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    console.info(`[FoliaPerf] windowStageCreate`);
    // Match the dark Folia surface instead of the default white system bars.
    try {
      const mainWindow = windowStage.getMainWindowSync();
      mainWindow.setWindowLayoutFullScreen(true).catch((err: BusinessError) => {
        console.warn(`[FoliaWeb] setWindowLayoutFullScreen failed: ${err.code} ${err.message}`);
      });
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#FFFFFF',
        navigationBarColor: '#00000000',
        navigationBarContentColor: '#FFFFFF'
      }).catch((err: BusinessError) => {
        console.warn(`[FoliaWeb] setWindowSystemBarProperties failed: ${err.code} ${err.message}`);
      });
    } catch (err) {
      const error = err as BusinessError;
      console.warn(`[FoliaWeb] system bar setup failed: ${error.code} ${error.message}`);
    }

    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err && err.code) {
        console.error(`[FoliaWeb] loadContent failed: ${err.code} ${err.message}`);
        return;
      }
      console.info(`[FoliaPerf] contentLoaded`);
    });
  }
}
