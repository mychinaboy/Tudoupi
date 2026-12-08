import { connection, http } from '@kit.NetworkKit';
import { webview } from '@kit.ArkWeb';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '../utils/AppHilog';
import {
  AppHttpProxySnapshot,
  AppProxyKind,
  AppProxyState,
  ProxyUnavailableError,
  HttpProxyOptions
} from './HttpProxyOptions';
import { socks5Bridge } from './Socks5Bridge';
import { tr } from '../i18n/UiLanguage';

const LOG_DOMAIN = 0xFF00;
const LOG_TAG = 'AppProxy';

class ProxyConfigLogger {
  info(message: string): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', message);
  }

  warn(message: string): void {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '%{public}s', message);
  }

  error(message: string): void {
    hilog.error(LOG_DOMAIN, LOG_TAG, '%{public}s', message);
  }
}

const logger = new ProxyConfigLogger();

const KEY_ENABLED = 'cfg_proxy_enabled';
const KEY_KIND = 'cfg_proxy_kind';
const KEY_HOST = 'cfg_proxy_host';
const KEY_PORT = 'cfg_proxy_port';
const KEY_USER = 'cfg_proxy_username';
const KEY_PASS = 'cfg_proxy_password';
const KEY_FALLBACK = 'cfg_proxy_fallback_direct';

/**
 * 代理连接状态（设置页常驻显示）。用 @Observed 挂在 AppStorage 上，
 * 桥接熔断 / 换端口 / apply 结果都能实时反映到 UI。
 */
@Observed
export class NetworkProxyStatus {
  state: AppProxyState = 'disabled';
  revision: number = 0;
  /** 配置是否启用。 */
  enabled: boolean = false;
  /** 走本地桥接时的端口（0 = 未走桥接，或桥接没起来）。 */
  bridgePort: number = 0;
  /** 桥接是否在监听。 */
  bridgeRunning: boolean = false;
  /** 桥接熔断：自愈失败，必须重新应用配置才能恢复。 */
  bridgeFuseBlown: boolean = false;
  /** 最近一次 apply 的结果。 */
  lastApplyOk: boolean = true;
  lastApplyError: string = '';
  lastApplyAtMs: number = 0;
  /** 最近一次连接测试的结果（时间戳 0 = 没测过）。 */
  lastTestOk: boolean = false;
  lastTestAtMs: number = 0;
  lastTestMessage: string = '';
  /** 代理不可用且用户开启了自动直连：当前流量已回退直连。 */
  fallbackActive: boolean = false;
}

export class NetworkProxyConfig {
  private static requestedCfg?: NetworkProxyConfig;
  private static revision: number = 0;
  private static state: AppProxyState = 'disabled';
  private static store?: preferences.Preferences;
  /** 代理不可用且用户开启自动直连后置位：所有出站流量改走直连。 */
  private static directFallbackActive: boolean = false;
  /** 运行期健康监控（仅 fallbackDirect 开启时运行）：定时器、序号与连续失败数。 */
  private static healthTimerId: number = -1;
  private static healthSeq: number = 0;
  private static healthFailStreak: number = 0;
  private static readonly HEALTH_FIRST_CHECK_MS: number = 1000;
  private static readonly HEALTH_CHECK_INTERVAL_MS: number = 10000;
  private static readonly HEALTH_QUICK_RECHECK_MS: number = 2000;
  private static readonly HEALTH_FAIL_STREAK_LIMIT: number = 2;
  private static readonly HEALTH_PROBE_TIMEOUT_MS: number = 6000;
  /** 回退直连后的自动恢复监控：定时探测上游，恢复即自动重新应用代理。 */
  private static recoveryTimerId: number = -1;
  private static recoverySeq: number = 0;
  private static readonly RECOVERY_FIRST_PROBE_MS: number = 3000;
  private static readonly RECOVERY_PROBE_INTERVAL_MS: number = 10000;

  /** 在 EntryAbility 启动时调用，初始化同步偏好存储。 */
  static init(context: common.UIAbilityContext): void {
    if (NetworkProxyConfig.store) {
      return;
    }
    try {
      NetworkProxyConfig.store = preferences.getPreferencesSync(context, { name: 'app-network' });
    } catch (e) {
      logger.warn(`network proxy preferences unavailable: ${e instanceof Error ? e.message : String(e)}`);
    }
  }

  private static getString(key: string, fallback: string): string {
    const store = NetworkProxyConfig.store;
    if (!store) {
      return fallback;
    }
    try {
      return store.getSync(key, fallback) as string;
    } catch (e) {
      logger.warn(`proxy preference read ${key} failed: ${e instanceof Error ? e.message : String(e)}`);
      return fallback;
    }
  }

  private static setString(key: string, value: string): void {
    const store = NetworkProxyConfig.store;
    if (!store) {
      return;
    }
    try {
      store.putSync(key, value);
    } catch (e) {
      logger.warn(`proxy preference write ${key} failed: ${e instanceof Error ? e.message : String(e)}`);
    }
    store.flush().catch(() => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'network proxy preferences flush failed');
    });
  }

  static getRevision(): number { return NetworkProxyConfig.revision; }

  snapshot(): NetworkProxyConfig {
    const copy = new NetworkProxyConfig();
    copy.enabled = this.enabled;
    copy.kind = this.kind;
    copy.host = this.host;
    copy.port = this.port;
    copy.username = this.username;
    copy.password = this.password;
    copy.fallbackDirect = this.fallbackDirect;
    return copy;
  }
  enabled: boolean = false;
  kind: AppProxyKind = 'http';
  host: string = '';
  port: number = 7890;
  username: string = '';
  password: string = '';
  /** 代理不可用时自动回退直连（默认关闭：代理失败保持阻断，绝不静默直连）。 */
  fallbackDirect: boolean = false;

  static load(): NetworkProxyConfig {
    const cfg = new NetworkProxyConfig();
    cfg.enabled = NetworkProxyConfig.getString(KEY_ENABLED, 'false') === 'true';
    const kindRaw = NetworkProxyConfig.getString(KEY_KIND, 'http');
    cfg.kind = kindRaw === 'socks5' ? 'socks5' : 'http';
    cfg.host = NetworkProxyConfig.getString(KEY_HOST, '');
    const portRaw = parseInt(NetworkProxyConfig.getString(KEY_PORT, '7890'), 10);
    cfg.port = Number.isFinite(portRaw) && portRaw > 0 && portRaw <= 65535 ? portRaw : 7890;
    cfg.username = NetworkProxyConfig.getString(KEY_USER, '');
    cfg.password = NetworkProxyConfig.getString(KEY_PASS, '');
    cfg.fallbackDirect = NetworkProxyConfig.getString(KEY_FALLBACK, 'false') === 'true';
    return cfg;
  }

  static save(cfg: NetworkProxyConfig): void {
    NetworkProxyConfig.setString(KEY_ENABLED, cfg.enabled ? 'true' : 'false');
    NetworkProxyConfig.setString(KEY_KIND, cfg.kind === 'socks5' ? 'socks5' : 'http');
    NetworkProxyConfig.setString(KEY_HOST, cfg.host || '');
    NetworkProxyConfig.setString(KEY_PORT, `${Math.max(1, Math.min(65535, Math.round(cfg.port || 7890)))}`);
    NetworkProxyConfig.setString(KEY_USER, cfg.username || '');
    NetworkProxyConfig.setString(KEY_PASS, cfg.password || '');
    NetworkProxyConfig.setString(KEY_FALLBACK, cfg.fallbackDirect ? 'true' : 'false');
  }

  static resetToDefault(): NetworkProxyConfig {
    const cfg = new NetworkProxyConfig();
    NetworkProxyConfig.save(cfg);
    NetworkProxyConfig.applySystemAndProviders(cfg)
      .catch((e: Error) => logger.warn(`resetToDefault apply proxy failed: ${e.message}`));
    return cfg;
  }

  /** AppStorage 上的状态镜像（单例，设置页 @StorageLink 订阅）。 */
  private static readonly statusInstance: NetworkProxyStatus = new NetworkProxyStatus();
  static readonly STATUS_KEY: string = 'networkProxyStatus';

  /** 当前代理状态快照（不改动 UI 镜像）。 */
  static getStatus(): NetworkProxyStatus {
    const cfg = NetworkProxyConfig.requestedCfg;
    const status = NetworkProxyConfig.statusInstance;
    status.enabled = cfg ? cfg.enabled : false;
    status.state = NetworkProxyConfig.state;
    status.revision = NetworkProxyConfig.revision;
    status.bridgePort = socks5Bridge.getPort();
    status.bridgeRunning = socks5Bridge.isRunning();
    status.bridgeFuseBlown = socks5Bridge.isFuseBlown();
    status.fallbackActive = NetworkProxyConfig.directFallbackActive;
    return status;
  }

  /** 把状态镜像挂到 AppStorage（首次调用时创建，之后原地更新）。 */
  static ensureStatusMirror(): NetworkProxyStatus {
    const existing = AppStorage.get<NetworkProxyStatus>(NetworkProxyConfig.STATUS_KEY);
    if (existing) {
      return existing;
    }
    AppStorage.setOrCreate(NetworkProxyConfig.STATUS_KEY, NetworkProxyConfig.statusInstance);
    return NetworkProxyConfig.statusInstance;
  }

  /** 刷新状态镜像（apply 结束 / 桥接事件 / 测试结束后调用）。 */
  static publishStatus(): NetworkProxyStatus {
    const status = NetworkProxyConfig.ensureStatusMirror();
    NetworkProxyConfig.getStatus();
    return status;
  }

  toSnapshot(): AppHttpProxySnapshot {
    const exclusions = HttpProxyOptions.defaultExclusions();
    if (!this.enabled) {
      return {
        kind: 'none',
        host: '',
        port: 0,
        username: '',
        password: '',
        exclusionList: exclusions
      };
    }
    if (this.kind === 'socks5') {
      const bridgePort = socks5Bridge.getPort();
      return {
        kind: 'socks5',
        host: (this.host || '').trim(),
        port: this.port,
        username: this.username || '',
        password: this.password || '',
        exclusionList: exclusions,
        socks5LocalPort: bridgePort > 0 ? bridgePort : undefined
      };
    }
    return {
      kind: 'http',
      host: (this.host || '').trim(),
      port: this.port,
      username: this.username || '',
      password: this.password || '',
      exclusionList: exclusions
    };
  }

  subtitle(): string {
    if (!this.enabled) {
      return '关闭';
    }
    const host = (this.host || '').trim();
    if (!host || this.port <= 0) {
      return '未配置';
    }
    return `${host}:${this.port}`;
  }

  isReady(): boolean {
    return this.enabled
      && (this.kind === 'http' || this.kind === 'socks5')
      && (this.host || '').trim().length > 0
      && this.port > 0
      && this.port <= 65535;
  }

  /**
   * Route all WebView traffic through the app proxy (ProxyController, API 15+).
   * Chromium honors neither setAppHttpProxy nor the http module's usingProxy, so
   * the login page runtime would go direct while app HTTP requests used the
   * proxy — inconsistent egress IP. No direct fallback rules are installed for
   * HTTP/HTTPS: insertDirectRule(MATCH_HTTP/HTTPS) would make Chromium silently
   * fall back to a direct connection whenever the proxy is unavailable, which is
   * exactly the leak a proxy user wants to avoid. The implicit rules stay —
   * localhost / local-IP hosts remain direct.
   */
  private static applyWebViewProxy(proxyUrl: string): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('WebView proxy apply timed out')), 8000);
      try {
        const config = new webview.ProxyConfig();
        config.insertProxyRule(proxyUrl, webview.ProxySchemeFilter.MATCH_ALL_SCHEMES);
        webview.ProxyController.applyProxyOverride(config, () => {
          logger.info('webview proxy override applied');
          clearTimeout(timer);
          resolve();
        });
      } catch (e) {
        logger.warn(`applyProxyOverride failed: ${e instanceof Error ? e.message : String(e)}`);
        clearTimeout(timer);
        reject(e as Error);
      }
    });
  }

  private static removeWebViewProxy(): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('WebView proxy removal timed out')), 8000);
      try {
        webview.ProxyController.removeProxyOverride(() => {
          logger.info('webview proxy override removed');
          clearTimeout(timer);
          resolve();
        });
      } catch (e) {
        logger.warn(`removeProxyOverride failed: ${e instanceof Error ? e.message : String(e)}`);
        clearTimeout(timer);
        reject(e as Error);
      }
    });
  }

  private static setAppProxy(proxy: connection.HttpProxy, logMessage: string): void {
    try {
      connection.setAppHttpProxy(proxy);
      logger.info(logMessage);
    } catch (e) {
      logger.warn(`setAppHttpProxy failed: ${e instanceof Error ? e.message : String(e)}`);
      throw e as Error;
    }
  }

  private static clearAppProxy(): void {
    NetworkProxyConfig.setAppProxy({
      host: '',
      port: 0,
      exclusionList: HttpProxyOptions.defaultExclusions()
    } as connection.HttpProxy, 'app http proxy cleared');
  }

  /** Promise of the latest applySystemAndProviders run (never rejects). */
  private static applyPromise: Promise<void> = Promise.resolve();

  /** Latest config that finished applyInternal — used by the bridge port-change listener. */
  private static lastAppliedCfg?: NetworkProxyConfig;

  /** Guard against double registration of the single-slot bridge listeners. */
  private static bridgeListenersRegistered: boolean = false;

  private static ensureBridgeListeners(): void {
    if (NetworkProxyConfig.bridgeListenersRegistered) {
      return;
    }
    NetworkProxyConfig.bridgeListenersRegistered = true;
    socks5Bridge.setPortChangeListener((port: number) => NetworkProxyConfig.onBridgePortChanged(port));
    socks5Bridge.setFailureListener((reason: string) => NetworkProxyConfig.onBridgeFuseBlown(reason));
    socks5Bridge.setUpstreamFailureListener((reason: string) => NetworkProxyConfig.onUpstreamLooksDead(reason));
  }

  /** 当前配置是否经 loopback 桥 egress（socks5，或带用户名认证的 http）。 */
  private static cfgUsesBridge(cfg: NetworkProxyConfig): boolean {
    return cfg.kind === 'socks5' || (cfg.kind === 'http' && (cfg.username || '').length > 0);
  }

  /**
   * Resolves when the latest applySystemAndProviders has fully settled —
   * for socks5 that includes the loopback bridge listen. Startup network work
   * (home feed, proxy test) should await this so it never runs in the bridge's
   * async startup window (which would go direct).
   */
  static async awaitReady(): Promise<void> {
    let tail: Promise<void>;
    do {
      tail = NetworkProxyConfig.applyPromise;
      await tail;
    } while (tail !== NetworkProxyConfig.applyPromise);
    if (NetworkProxyConfig.requestedCfg?.enabled && !NetworkProxyConfig.directFallbackActive &&
      NetworkProxyConfig.state !== 'ready') {
      throw new ProxyUnavailableError();
    }
  }

  /** 代理不可用后是否已按用户开关回退为直连。 */
  static isDirectFallbackActive(): boolean {
    return NetworkProxyConfig.directFallbackActive;
  }

  /**
   * Wire HttpProxyOptions provider + app-level HTTP proxy + WebView proxy
   * override. Call after load and after every settings change. The returned
   * promise never rejects; it settles once the configuration is fully applied
   * (for socks5: after the bridge started or failed).
   *
   * SOCKS5 starts a loopback HTTP CONNECT bridge (Socks5Bridge); only after
   * the bridge is listening do we point the WebView override and the
   * app-level proxy at 127.0.0.1:{bridgePort} — the app-level proxy lets paths
   * that share the netstack default (notably ArkUI Image thumbnails) ride the
   * bridge too. The app-level system proxy stays HTTP-only and carries the
   * user proxy directly for unauthenticated kind==='http'. HTTP with
   * credentials starts the same bridge in HTTP-upstream mode and points BOTH
   * the WebView override and the app-level proxy at 127.0.0.1:{bridgePort}
   * (insertProxyRule does not accept userinfo, and the ArkUI Image fetcher
   * does not answer proxy 407 challenges — the bridge's loopback side is
   * auth-free, so thumbnails work); only the netstack request snapshot
   * (HttpProxyOptions) keeps the native credentialed fields. A bridge start
   * failure removes the WebView override and clears the app proxy — fail
   * visible, never silent direct.
   */
  static applySystemAndProviders(cfg: NetworkProxyConfig): Promise<void> {
    NetworkProxyConfig.ensureBridgeListeners();
    const snapshot = cfg.snapshot();
    const revision = ++NetworkProxyConfig.revision;
    NetworkProxyConfig.requestedCfg = snapshot;
    NetworkProxyConfig.state = 'applying';
    NetworkProxyConfig.stopHealthMonitor();
    NetworkProxyConfig.stopRecoveryMonitor();
    NetworkProxyConfig.directFallbackActive = false;
    HttpProxyOptions.setProvider((): AppHttpProxySnapshot => {
      const current = NetworkProxyConfig.requestedCfg!;
      const result = current.toSnapshot();
      if (NetworkProxyConfig.directFallbackActive && current.enabled) {
        // 自动直连回退生效：HTTP 请求快照按“无代理”出站。
        result.kind = 'none';
        result.host = '';
        result.port = 0;
        result.username = '';
        result.password = '';
      }
      result.state = NetworkProxyConfig.state;
      result.revision = NetworkProxyConfig.revision;
      return result;
    });
    NetworkProxyConfig.publishStatus().lastTestAtMs = 0;
    // Serialize applies (promise-chain mutex): each new apply chains onto the
    // previous tail, so two applies can never interleave (e.g. a socks5 apply
    // awaiting bridge start racing a user switch to http). The last requested
    // config always lands last. awaitReady() returns the tail as of call time,
    // so waiters resolve once the latest requested apply settles.
    const tail: Promise<void> = NetworkProxyConfig.applyPromise;
    const p: Promise<void> = tail
      .catch((e: Error) => logger.warn(`previous proxy apply failed: ${e.message}`))
      .then(() => NetworkProxyConfig.applyWithStatus(snapshot, revision));
    NetworkProxyConfig.applyPromise = p;
    return p;
  }

  private static onBridgePortChanged(port: number): void {
    if (NetworkProxyConfig.state === 'applying') return;
    const cfg = NetworkProxyConfig.lastAppliedCfg;
    if (!cfg || !cfg.isReady() || !NetworkProxyConfig.cfgUsesBridge(cfg) || !socks5Bridge.isRunning()) {
      logger.warn(`bridge port change to ${port} ignored (bridge no longer the active config)`);
      return;
    }
    logger.info(`bridge re-listened on new port=${port}, re-pointing webview/app proxy`);
    // HttpProxyOptions needs no update: the installed provider reads
    // socks5Bridge.getPort() lazily per snapshot, so downloaders follow the new
    // port on their own.
    const revision = NetworkProxyConfig.revision;
    NetworkProxyConfig.state = 'applying';
    NetworkProxyConfig.publishStatus();
    NetworkProxyConfig.applyWebViewProxy(`http://127.0.0.1:${port}`).then(() => {
      if (revision !== NetworkProxyConfig.revision) return;
      NetworkProxyConfig.setAppProxy({ host: '127.0.0.1', port: port,
        exclusionList: HttpProxyOptions.defaultExclusions() }, `app proxy re-applied on bridge port=${port}`);
      NetworkProxyConfig.state = 'ready';
      NetworkProxyConfig.publishStatus();
    }).catch((e: Error) => {
      if (revision === NetworkProxyConfig.revision) NetworkProxyConfig.onBridgeFuseBlown(e.message);
    });
  }

  private static onBridgeFuseBlown(reason: string): void {
    const cfg = NetworkProxyConfig.lastAppliedCfg;
    if (cfg?.enabled && cfg.fallbackDirect) {
      logger.warn(`socks5 bridge fuse blown, auto fallback to direct: ${reason}`);
      NetworkProxyConfig.fallBackToDirect(reason);
      return;
    }
    NetworkProxyConfig.state = 'blocked';
    logger.error(`socks5 bridge fuse blown, proxy unavailable until settings are re-applied: ${reason}`);
    const status = NetworkProxyConfig.publishStatus();
    status.lastApplyOk = false;
    status.lastApplyError = reason;
    status.lastApplyAtMs = Date.now();
    NetworkProxyConfig.showToast(tr('代理通道不可用，请到网络设置重新应用'));
  }

  /**
   * 代理不可用且用户开启“自动直连”时的回退动作：停桥、移除 WebView
   * override、清 app 级代理，全部流量改走直连，并提示用户已回退。
   */
  private static fallBackToDirect(reason: string): void {
    NetworkProxyConfig.directFallbackActive = true;
    NetworkProxyConfig.stopHealthMonitor();
    socks5Bridge.stop();
    NetworkProxyConfig.removeWebViewProxy().catch((e: Error) =>
      logger.warn(`remove webview proxy on fallback failed: ${e.message}`));
    try {
      NetworkProxyConfig.clearAppProxy();
    } catch (e) {
      logger.warn(`clear app proxy on fallback failed: ${e instanceof Error ? e.message : String(e)}`);
    }
    NetworkProxyConfig.state = 'fallback';
    const status = NetworkProxyConfig.publishStatus();
    status.lastApplyOk = false;
    status.lastApplyError = reason;
    status.lastApplyAtMs = Date.now();
    logger.warn(`proxy unavailable, traffic falls back to direct: ${reason}`);
    NetworkProxyConfig.startRecoveryMonitor();
    NetworkProxyConfig.showToast(tr('代理不可用，已自动切换为直连'));
  }

  // ── 运行期上游健康监控（仅 fallbackDirect 开启时激活）─────────────────────
  // 应用配置只做本地操作（WebView override / setAppHttpProxy / 桥监听），不
  // 接触上游，因此“配置时活着、之后挂掉”（如代理节点自动切换期间断流）原先
  // 完全检测不到，自动直连从不触发。现在有两条互补通道：
  // ① 桥模式事件驱动：上游连续 2 次失败 → onUpstreamLooksDead → 探测确认。
  // ② 定时兜底：首测 1s、平时 10s 一测；失败后 2s 快速复测，连续 2 败确认。
  // ③ 回退后自动恢复：回退直连期间持续探测，上游恢复即自动切回代理。

  private static startHealthMonitor(cfg: NetworkProxyConfig): void {
    NetworkProxyConfig.stopHealthMonitor();
    NetworkProxyConfig.healthFailStreak = 0;
    NetworkProxyConfig.scheduleHealthCheck(cfg, NetworkProxyConfig.healthSeq,
      NetworkProxyConfig.HEALTH_FIRST_CHECK_MS);
  }

  private static stopHealthMonitor(): void {
    NetworkProxyConfig.healthSeq++;
    if (NetworkProxyConfig.healthTimerId >= 0) {
      clearTimeout(NetworkProxyConfig.healthTimerId);
      NetworkProxyConfig.healthTimerId = -1;
    }
  }

  private static scheduleHealthCheck(cfg: NetworkProxyConfig, seq: number, delayMs: number): void {
    if (seq !== NetworkProxyConfig.healthSeq) {
      return;
    }
    NetworkProxyConfig.healthTimerId = setTimeout(() => {
      NetworkProxyConfig.healthTimerId = -1;
      if (seq !== NetworkProxyConfig.healthSeq) {
        return;
      }
      NetworkProxyConfig.runHealthCheck(cfg, seq);
    }, delayMs);
  }

  private static runHealthCheck(cfg: NetworkProxyConfig, seq: number): void {
    if (seq !== NetworkProxyConfig.healthSeq) {
      return;
    }
    if (NetworkProxyConfig.state !== 'ready') {
      NetworkProxyConfig.stopHealthMonitor();
      return;
    }
    NetworkProxyConfig.probeUpstream(cfg, NetworkProxyConfig.HEALTH_PROBE_TIMEOUT_MS)
      .then((alive: boolean) => {
        if (seq !== NetworkProxyConfig.healthSeq || NetworkProxyConfig.state !== 'ready') {
          return;
        }
        if (alive) {
          NetworkProxyConfig.healthFailStreak = 0;
          NetworkProxyConfig.scheduleHealthCheck(cfg, seq, NetworkProxyConfig.HEALTH_CHECK_INTERVAL_MS);
          return;
        }
        NetworkProxyConfig.healthFailStreak++;
        logger.warn(`proxy health check failed streak=${NetworkProxyConfig.healthFailStreak}`);
        if (NetworkProxyConfig.healthFailStreak >= NetworkProxyConfig.HEALTH_FAIL_STREAK_LIMIT) {
          NetworkProxyConfig.fallBackToDirect('proxy health check failed');
          return;
        }
        NetworkProxyConfig.scheduleHealthCheck(cfg, seq, NetworkProxyConfig.HEALTH_QUICK_RECHECK_MS);
      });
  }

  // ③ 回退直连后的自动恢复：每 10s（首次 3s）探测一次上游，恢复即自动重新
  //    应用代理配置。此前回退是单向的，代理节点切换恢复后 App 永远停在直连，
  //    只能手动重新应用；现在双向自动切换。
  private static startRecoveryMonitor(): void {
    NetworkProxyConfig.stopRecoveryMonitor();
    const cfg = NetworkProxyConfig.requestedCfg;
    if (!cfg || !cfg.enabled || !cfg.fallbackDirect) {
      return;
    }
    NetworkProxyConfig.scheduleRecoveryProbe(cfg, NetworkProxyConfig.recoverySeq,
      NetworkProxyConfig.RECOVERY_FIRST_PROBE_MS);
  }

  private static stopRecoveryMonitor(): void {
    NetworkProxyConfig.recoverySeq++;
    if (NetworkProxyConfig.recoveryTimerId >= 0) {
      clearTimeout(NetworkProxyConfig.recoveryTimerId);
      NetworkProxyConfig.recoveryTimerId = -1;
    }
  }

  private static scheduleRecoveryProbe(cfg: NetworkProxyConfig, seq: number, delayMs: number): void {
    if (seq !== NetworkProxyConfig.recoverySeq) {
      return;
    }
    NetworkProxyConfig.recoveryTimerId = setTimeout(() => {
      NetworkProxyConfig.recoveryTimerId = -1;
      if (seq !== NetworkProxyConfig.recoverySeq) {
        return;
      }
      NetworkProxyConfig.runRecoveryProbe(cfg, seq);
    }, delayMs);
  }

  private static runRecoveryProbe(cfg: NetworkProxyConfig, seq: number): void {
    if (seq !== NetworkProxyConfig.recoverySeq || !NetworkProxyConfig.directFallbackActive) {
      return;
    }
    NetworkProxyConfig.probeUpstream(cfg, NetworkProxyConfig.HEALTH_PROBE_TIMEOUT_MS)
      .then((alive: boolean) => {
        if (seq !== NetworkProxyConfig.recoverySeq || !NetworkProxyConfig.directFallbackActive) {
          return;
        }
        if (alive) {
          logger.info('proxy upstream recovered, re-applying proxy config automatically');
          NetworkProxyConfig.applySystemAndProviders(cfg);
          return;
        }
        NetworkProxyConfig.scheduleRecoveryProbe(cfg, seq, NetworkProxyConfig.RECOVERY_PROBE_INTERVAL_MS);
      });
  }

  /** 桥上报“上游疑似不可用”（连续失败达到阈值）：探测确认后自动直连。 */
  private static onUpstreamLooksDead(reason: string): void {
    const cfg = NetworkProxyConfig.requestedCfg;
    if (!cfg || !cfg.enabled || !cfg.fallbackDirect) {
      return;
    }
    if (NetworkProxyConfig.state !== 'ready') {
      return;
    }
    logger.warn(`bridge upstream looks unavailable, verifying: ${reason}`);
    NetworkProxyConfig.probeUpstream(cfg, NetworkProxyConfig.HEALTH_PROBE_TIMEOUT_MS)
      .then((alive: boolean) => {
        if (alive) {
          // 探测走 netstack 直连用户代理，不经桥；显式复位桥的失败计数，
          // 让下一轮故障仍能触发通知。
          socks5Bridge.noteUpstreamSuccess();
          logger.info('bridge upstream probe succeeded, keeping proxy');
          return;
        }
        if (NetworkProxyConfig.state !== 'ready') {
          return;
        }
        const cur = NetworkProxyConfig.requestedCfg;
        if (!cur || !cur.enabled || !cur.fallbackDirect) {
          return;
        }
        NetworkProxyConfig.fallBackToDirect(`proxy upstream unavailable: ${reason}`);
      });
  }

  /**
   * 探测上游代理是否可用：按 cfg（不读全局回退状态）经用户代理请求
   * generate_204。出站路径与 HttpDownloader 一致：socks5 走 netstack
   * usingSocks5Proxy（代理解析 DNS），http（含认证）走 usingProxy。
   */
  private static probeUpstream(cfg: NetworkProxyConfig, timeoutMs: number): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      const client = http.createHttp();
      let settled = false;
      let timerId = -1;
      const finish = (ok: boolean): void => {
        if (settled) {
          return;
        }
        settled = true;
        if (timerId >= 0) {
          clearTimeout(timerId);
        }
        try {
          client.destroy();
        } catch (_e) {
        }
        resolve(ok);
      };
      timerId = setTimeout(() => finish(false), timeoutMs);
      try {
        const options: http.HttpRequestOptions = {
          method: http.RequestMethod.GET,
          connectTimeout: timeoutMs,
          readTimeout: timeoutMs,
          usingCache: false
        };
        const snap = cfg.toSnapshot();
        if (snap.kind === 'socks5') {
          const socks5: connection.Socks5Proxy = {
            host: snap.host.trim(),
            port: snap.port,
            dnsStrategy: connection.Socks5DnsStrategy.PROXY_MODE,
            exclusionList: HttpProxyOptions.defaultExclusions()
          };
          if (snap.username.length > 0) {
            socks5.username = snap.username;
            socks5.password = snap.password;
          }
          options.usingSocks5Proxy = socks5;
        } else if (snap.kind === 'http') {
          const proxy: connection.HttpProxy = {
            host: snap.host.trim(),
            port: snap.port,
            exclusionList: HttpProxyOptions.defaultExclusions()
          };
          if (snap.username.length > 0) {
            proxy.username = snap.username;
            proxy.password = snap.password;
          }
          options.usingProxy = proxy;
        } else {
          finish(true);
          return;
        }
        client.request('https://www.youtube.com/generate_204', options)
          .then((resp: http.HttpResponse) => {
            finish(resp.responseCode >= 200 && resp.responseCode < 400);
          })
          .catch((e: BusinessError) => {
            logger.info(`proxy probe failed: ${e.message}`);
            finish(false);
          });
      } catch (e) {
        finish(false);
      }
    });
  }

  private static showToast(message: string): void {
    try {
      const uiContext = AppStorage.get<UIContext>('uiContext');
      if (!uiContext) {
        logger.warn('proxy notice toast skipped, missing uiContext');
        return;
      }
      uiContext.getPromptAction().showToast({ message, duration: 3000 });
    } catch (e) {
      logger.warn(`proxy notice toast failed: ${e instanceof Error ? e.message : String(e)}`);
    }
  }

  private static async applyWithStatus(cfg: NetworkProxyConfig, revision: number): Promise<void> {
    if (revision !== NetworkProxyConfig.revision) return;
    try {
      await NetworkProxyConfig.applyInternal(cfg);
      if (revision !== NetworkProxyConfig.revision) return;
      NetworkProxyConfig.lastAppliedCfg = cfg;
      NetworkProxyConfig.state = cfg.enabled ? 'ready' : 'disabled';
      if (cfg.enabled && cfg.fallbackDirect) {
        // 运行期健康监控：仅“代理不可用时自动直连”开启时启动（桥模式另有
        // 上游连续失败的事件驱动通道，本监控兜底无桥路径与无流量时段）。
        NetworkProxyConfig.startHealthMonitor(cfg);
      }
      const status = NetworkProxyConfig.publishStatus();
      status.lastApplyOk = true;
      status.lastApplyError = '';
      status.lastApplyAtMs = Date.now();
    } catch (e) {
      if (revision !== NetworkProxyConfig.revision) return;
      const reason = (e as Error).message;
      if (cfg.enabled && cfg.fallbackDirect) {
        // 用户开启“代理不可用时自动直连”：应用失败直接回退直连，不再阻断请求。
        NetworkProxyConfig.fallBackToDirect(reason);
        return;
      }
      NetworkProxyConfig.state = 'blocked';
      const status = NetworkProxyConfig.publishStatus();
      status.lastApplyOk = false;
      status.lastApplyError = 'Proxy configuration unavailable';
      status.lastApplyAtMs = Date.now();
      logger.error(`proxy apply failed revision=${revision}: ${reason}`);
      if (cfg.enabled) {
        try {
          const port = await socks5Bridge.blockRequests();
          NetworkProxyConfig.setAppProxy({ host: '127.0.0.1', port: port,
            exclusionList: HttpProxyOptions.defaultExclusions() }, 'app proxy blocking external requests');
          await NetworkProxyConfig.applyWebViewProxy(`http://127.0.0.1:${port}`);
        } catch (blockError) {
          logger.error(`proxy blocking listener failed revision=${revision}: ${(blockError as Error).message}`);
        }
      }
      throw new ProxyUnavailableError();
    }
  }

  private static async applyInternal(cfg: NetworkProxyConfig): Promise<void> {
    if (cfg.enabled && !cfg.isReady()) throw new ProxyUnavailableError();
    if (cfg.isReady() && cfg.kind === 'socks5') {
      const ok: boolean = await socks5Bridge.start(cfg.host.trim(), cfg.port, cfg.username || '', cfg.password || '')
        .catch((e: Error) => {
          logger.warn(`socks5 bridge start failed: ${e.message}`);
          return false;
        });
      const port = socks5Bridge.getPort();
      logger.info(`socks5 bridge start ok=${ok} localPort=${port}`);
      if (ok && port > 0) {
        await NetworkProxyConfig.applyWebViewProxy(`http://127.0.0.1:${port}`);
        NetworkProxyConfig.setAppProxy({
          host: '127.0.0.1',
          port: port,
          exclusionList: HttpProxyOptions.defaultExclusions()
        } as connection.HttpProxy, `app http proxy on socks5 bridge port=${port}`);
      } else {
        throw new ProxyUnavailableError();
      }
    } else if (cfg.isReady() && cfg.kind === 'http') {
      if (cfg.username && cfg.username.length > 0) {
        // ArkWeb insertProxyRule 只支持 [scheme://]host[:port]，不接受 userinfo；
        // ArkUI Image 的 fetcher 同样不会应答代理 407 质询。带认证时 WebView
        // override 和 app 级代理都指向 loopback 桥（桥向上游注入 Basic 认证，
        // 127.0.0.1 侧免认证），netstack 请求快照（HttpProxyOptions）保持原生
        // 带凭据字段，不随桥走。
        const ok: boolean = await socks5Bridge.start(cfg.host.trim(), cfg.port, cfg.username, cfg.password || '', 'http')
          .catch((e: Error) => {
            logger.warn(`http proxy bridge start failed: ${e.message}`);
            return false;
          });
        const bridgePort = socks5Bridge.getPort();
        logger.info(`http proxy bridge start ok=${ok} localPort=${bridgePort}`);
        if (ok && bridgePort > 0) {
          await NetworkProxyConfig.applyWebViewProxy(`http://127.0.0.1:${bridgePort}`);
          NetworkProxyConfig.setAppProxy({
            host: '127.0.0.1',
            port: bridgePort,
            exclusionList: HttpProxyOptions.defaultExclusions()
          } as connection.HttpProxy, `app http proxy on http-auth bridge port=${bridgePort}`);
        } else {
          // 桥不可用时不留指向死端口的 override，也不装 direct 规则——WebView
          // 明确失败，绝不静默直连。app 级代理同样清掉（与 socks5 失败路径一致）。
          throw new ProxyUnavailableError();
        }
      } else {
        socks5Bridge.stop();
        await NetworkProxyConfig.applyWebViewProxy(`http://${cfg.host.trim()}:${cfg.port}`);
        const proxy: connection.HttpProxy = {
          host: cfg.host.trim(),
          port: cfg.port,
          exclusionList: HttpProxyOptions.defaultExclusions()
        };
        NetworkProxyConfig.setAppProxy(proxy, `app http proxy on host=${cfg.host.trim()} port=${cfg.port}`);
      }
    } else {
      socks5Bridge.stop();
      await NetworkProxyConfig.removeWebViewProxy();
      NetworkProxyConfig.clearAppProxy();
    }
  }

  /**
   * 记录一次连接测试结果（设置页「测试连接」按钮调用）。
   * 只更新状态镜像，不改代理配置。
   */
  static recordTestResult(ok: boolean, revision: number = NetworkProxyConfig.revision): void {
    if (revision !== NetworkProxyConfig.revision) return;
    const status = NetworkProxyConfig.publishStatus();
    status.lastTestOk = ok;
    status.lastTestAtMs = Date.now();
  }
}
