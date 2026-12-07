import { webview } from '@kit.ArkWeb';
import { UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { hilog, initAppHilog, startAppHilogRecording } from './utils/AppHilog';
import { updateSystemUiLanguage } from './i18n/UiLanguage';
import { NetworkProxyConfig } from './network/NetworkProxyConfig';
import { SubtitleLlmConfig } from './player/SubtitleLlmConfig';
import { clearShortsMediaCache } from './player/ShortsMediaCache';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want): void {
    initAppHilog(this.context);
    this.initEarlyLogRecording();
    const source = want.parameters?.mseSource;
    const explicitProbe = this.context.applicationInfo.debug &&
      (source === 'youtube' || source === 'fixture' || source === 'rolling' || source === 'audio');
    const mseProbe = explicitProbe ? source : 'rolling';
    AppStorage.setOrCreate('deferredRelay', explicitProbe && source === 'audio');
    AppStorage.setOrCreate('mseSource', mseProbe);
    const video = want.parameters?.mseVideo;
    AppStorage.setOrCreate('mseVideo',
      (mseProbe === 'rolling' || mseProbe === 'audio') && typeof video === 'string' && /^[A-Za-z0-9_-]{11}$/.test(video) ? video : '');
    AppStorage.setOrCreate('nativeProbe',
      mseProbe !== '');
    AppStorage.setOrCreate('videoLinkFixture',
      this.context.applicationInfo.debug && want.parameters?.videoLinkFixture === true);
    AppStorage.setOrCreate('videoLinkCacheOnly',
      this.context.applicationInfo.debug && want.parameters?.videoLinkCacheOnly === true);
    if (this.context.applicationInfo.debug) {
      webview.WebviewController.setWebDebuggingAccess(true);
    }
    // 提前加载 Web 引擎动态库（全局一次），冷启动首个 Web 组件挂载不再串行等待引擎初始化。
    webview.WebviewController.initializeWebEngine();
    this.initNetworkProxy();
    SubtitleLlmConfig.init(this.context);
    clearShortsMediaCache(this.context.cacheDir);
  }

  /** 启动早期读取“记录日志”偏好，保证冷启动日志也能被记录。 */
  private initEarlyLogRecording(): void {
    preferences.getPreferences(this.context, { name: 'appearance' }).then(store => {
      return store.get('logRecording', false);
    }).then(value => {
      if (value === true) {
        startAppHilogRecording();
      }
    }).catch(() => {
      // 偏好不可用时保持默认不记录。
    });
  }

  /** 启动时应用已保存的代理配置（WebView override / 应用级代理 / SOCKS5 桥）。 */
  private initNetworkProxy(): void {
    try {
      NetworkProxyConfig.init(this.context);
      const cfg = NetworkProxyConfig.load();
      NetworkProxyConfig.applySystemAndProviders(cfg)
        .catch((e: Error) => {
          hilog.warn(0x0, 'AppProxy', 'startup proxy apply failed: %{public}s', e.message);
        });
    } catch (e) {
      hilog.warn(0x0, 'AppProxy', 'startup proxy init failed');
    }
  }

  onForeground(): void {
    AppStorage.setOrCreate('inBackground', false);
    updateSystemUiLanguage(this.context);
  }

  onBackground(): void {
    AppStorage.setOrCreate('inBackground', true);
    webview.WebCookieManager.saveCookieAsync().catch(() => {
      hilog.warn(0x0, 'VideoLink', 'ArkWeb session could not be flushed');
    });
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    stage.loadContent('pages/Index').catch(() => {
      hilog.error(0x0, 'VideoLink', 'Player page failed to load');
    });
  }
}
