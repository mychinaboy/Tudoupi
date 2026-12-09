import { videoCard } from '../components/VideoCard';
import { webview } from '@kit.ArkWeb';
import { SymbolGlyphModifier, uiMaterial, window, curves } from '@kit.ArkUI';
import { bundleManager, common, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog, clearAppHilog, exportAppHilog, readAppHilog, readSelfFaultLogs, startAppHilogRecording,
  stopAppHilogRecording } from '../utils/AppHilog';
import { http } from '@kit.NetworkKit';
import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { HomeCache } from '../feed/HomeCache';
import { ADVANCE_HOME_FEED, decodeHomeCards, HOME_DEFAULT, HomeCard, HomeSnapshot, READ_HOME_CARDS } from '../feed/HomeSnapshot';
import { HomeThumbnails } from '../feed/HomeThumbnails';
import { WatchParams } from '../catalog/Models';
import { NativeBrowsePage } from './NativeBrowsePage';
import { SearchPage } from './SearchPage';
import { initializeUiLanguage, setUiLanguage, tr, UI_LANGUAGES } from '../i18n/UiLanguage';
import { BrowseSnapshot, isNativeBrowsePath } from '../feed/NativeBrowseData';
import { ADVANCE_SHORTS_FEED, decodeShortsCounts, decodeShortsFeed, READ_SHORTS_COUNTS, READ_SHORTS_FEED,
  ShortsCounts } from '../feed/ShortsFeed';
import { ShortsFeedController } from '../feed/ShortsFeedController';
import { WatchPage, WatchNavigation } from './Watch';
import { EMBED_ORIGIN } from '../player/YouTubeLink';
import { DownloadedVideo, DownloadLibrary } from '../player/DownloadLibrary';
import { WatchedVideo, WatchHistory } from '../player/WatchHistory';
import { SettingChoice, CONTENT_LANGUAGES, CONTENT_REGIONS, DEFAULT_QUALITY, QUALITY_CHOICES,
  youtubeLocalizedUrl, youtubeLocaleParams } from '../player/PlaybackPreferences';
import { decodeChips, FeedChip, NO_HOME_RECOMMENDATIONS, PUBLIC_HOME, READ_CHIPS, selectChipScript,
  YOUTUBE_HOME } from '../feed/YouTubeFeed';
import { NetworkProxyConfig, NetworkProxyStatus } from '../network/NetworkProxyConfig';
import { ProxyHttp } from '../network/ProxyHttp';
import { probeVideoHwDecoders } from '@yourpipe/libmpv-napi';
import { HdrSupport } from '../player/HdrSupport';
import { SubtitleLlmConfig } from '../player/SubtitleLlmConfig';
import { testLlmConnection } from '../player/SubtitleTranslator';
import { PotTokenProvider } from '../player/PotTokenProvider';
import { PotTokenWebRuntime } from '../components/PotTokenWebRuntime';
import { isImmersiveMaterialSupported } from '../utils/ImmersiveCompat';
import { util } from '@kit.ArkTS';
import { PLAYER_CAPTURE_HOOK_SCRIPT, sabrDecodeSeed, sabrSeedFormats, sabrSynthSeedFromCont,
  umpBodyBytes, umpSessionKey } from '../player/DirectLinkProbe';
import { decodePlayer, READ_PLAYER, SabrPrewarmSeed, StreamVideoFormat } from '../player/OfficialPlayer';

const INK = $r('app.color.page_text');
const MUTED = $r('app.color.page_secondary');
const SURFACE = '#FFFFFF';
const TAB_HEIGHTS: number[] = [48, 56, 64];
const DEFAULT_TAB_HEIGHT = 56;
const TAB_BOTTOM_MARGIN = 28;
const HOME_DOUBLE_TAP_MS = 380;
const MINI_PLAYER_WIDTH = 202;
const SEARCH_FAB_SIZE = 52;
const SEARCH_FAB_GAP = 16;
const LIGHT = $r('app.color.page_raised');
/** 预热种子多槽容量（'sabrPrewarm' 数组上限）；过期修剪后腾出的槽位可复用。 */
const PREWARM_SLOTS = 5;
const PREWARM_TTL_MS = 5 * 60 * 1000;

type TabParticleOptions = ParticleOptions<ParticleType.POINT, ParticleUpdater.CURVE, ParticleUpdater.CURVE,
  ParticleUpdater.NONE, ParticleUpdater.NONE, ParticleUpdater.NONE, ParticleUpdater.NONE>;

interface Accent {
  label: string;
  value: string;
}

const ACCENTS: Accent[] = [
  { label: '电光蓝', value: '#175EE8' },
  { label: '碧海蓝', value: '#0075A8' },
  { label: '晴空蓝', value: '#006FB7' },
  { label: '星河靛', value: '#4B4CF0' },
  { label: '电紫', value: '#7A3CE8' },
  { label: '兰花紫', value: '#B92ACE' },
  { label: '亮玫红', value: '#D91675' },
  { label: '覆盆莓', value: '#B32455' },
  { label: '珊瑚红', value: '#D52F42' },
  { label: '火焰橙', value: '#C34311' },
  { label: '琥珀金', value: '#A86500' },
  { label: '青柠绿', value: '#557E00' },
  { label: '翡翠绿', value: '#008449' },
  { label: '孔雀青', value: '#007D70' }
];

const LEGACY_ACCENTS = new Map<string, string>([
  ['#16634F', '#008449'],
  ['#185BB2', '#175EE8'],
  ['#A53458', '#D91675'],
  ['#6841A1', '#7A3CE8'],
  ['#435261', '#006FB7']
]);
const PROFILE_ROUTE = 'profile';
const APPEARANCE_ROUTE = 'appearance';
const LOCALE_ROUTE = 'locale';
const PLAYBACK_ROUTE = 'playback';
const NETWORK_ROUTE = 'network';
const SUBTITLE_LLM_ROUTE = 'subtitle-llm';
const ABOUT_ROUTE = 'about';
const BROWSE_PREFIX = 'browse:';
const LOGIN_ROUTE = 'youtube-login';
// YouTube's /signin endpoint now answers a bare GET (no Google session) with 303 -> /oops.
// Start the sign-in from the accounts.google.com ServiceLogin flow instead; its continue URL
// returns to /signin once authenticated, which then redirects to next=/feed/library.
const LOGIN_CONTINUE_URL = 'https://www.youtube.com/signin?action_handle_signin=true&app=desktop&next=%2Ffeed%2Flibrary';
const LOGIN_URL = 'https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=' +
  encodeURIComponent(LOGIN_CONTINUE_URL);
const DOWNLOADS_ROUTE = 'downloads';
const HISTORY_ROUTE = 'history';
const SEARCH_ROUTE = 'search';
const LOGS_ROUTE = 'logs';
const OSS_ROUTE = 'open-source';
const GITHUB_REPO_URL = 'https://github.com/mychinaboy/Tudoupi';

interface OpenSourceProject {
  name: string;
  author: string;
  desc: string;
  url: string;
  symbol: Resource;
}

/** 预热页 __appDlUmpReqs 捕获条目（PLAYER_CAPTURE_HOOK_SCRIPT 的 {u,b} 子集）。 */
interface PrewarmUmpCapture {
  u?: string;
  b?: string;
}

const OPEN_SOURCE_PROJECTS: OpenSourceProject[] = [
  { name: 'YourPipe', author: 'Ember5843', desc: '为 HarmonyOS 打造的开源第三方视频客户端。',
    url: 'https://github.com/Ember5843/YourPipe', symbol: $r('sys.symbol.rectangle_on_rectangle') },
  { name: 'Qtube', author: 'llnode', desc: '本项目基于的开源上游项目。',
    url: 'https://github.com/llnode/Qtube', symbol: $r('sys.symbol.play_round_triangle') }
];
const COLOR_MODES: SettingChoice[] = [
  { label: '跟随系统', value: 'system' }, { label: '浅色', value: 'light' }, { label: '深色', value: 'dark' }
];

@Component
struct SettingChoiceButton {
  @Prop label: string = '';
  @Prop selected: boolean = false;
  @StorageProp('uiLocale') locale: string = 'zh-Hans';
  @StorageProp('videoLinkAccent') accent: string = ACCENTS[0].value;
  onSelect: () => void = () => {};

  build() {
    Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row() {
        Text(tr(this.label, this.locale)).fontSize(14).fontColor(INK)
        Blank()
        if (this.selected) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([this.accent])
            .accessibilityLevel('no')
        }
      }.width('100%').padding({ left: 14, right: 14 })
    }.width('100%').height(43).backgroundColor(LIGHT)
      .accessibilityText(tr(this.label, this.locale)).accessibilitySelected(this.selected)
      .onClick(() => this.onSelect())
  }
}

@Entry
@Component
struct Index {
  @State activeTab: number = 0;
  @State chips: FeedChip[] = [];
  @State selectedChip: string = '';
  @StorageLink('videoLinkAccent') accent: string = ACCENTS[0].value;
  @State tabHeight: number = DEFAULT_TAB_HEIGHT;
  @State tabBarHidden: boolean = false;
  @State appearanceMessage: string = '';
  @State colorMode: string = 'system';
  @StorageLink('immersiveLight') immersiveLight: boolean = true;
  @State settingsMessage: string = '';
  @StorageLink('contentLanguage') contentLanguage: string = '';
  @StorageProp('uiLanguage') interfaceLanguage: string = 'system';
  @StorageProp('uiLocale') uiLocale: string = 'zh-Hans';
  @StorageLink('contentRegion') contentRegion: string = '';
  @StorageLink('playbackQuality') quality: string = DEFAULT_QUALITY;
  @StorageLink('resumeEnabled') resumeEnabled: boolean = true;
  @StorageLink('hwdecEnabled') hwdecEnabled: boolean = false;
  @State hwCapSummary: string = '';
  @StorageLink('loginPlayback') loginPlayback: boolean = true;
  @State shortsError: boolean = false;
  @State shortsBusy: boolean = false;
  @State shortsRefreshing: boolean = false;
  @State shortsCounts: ShortsCounts | undefined = undefined;
  @State shortsCards: HomeCard[] = [];
  @State shortsStandby: WatchParams | undefined = undefined;
  @State shortsPast: WatchParams | undefined = undefined;
  @State shortsSliding: boolean = false;
  @State shortsDragOffset: number = 0;
  @State viewportHeight: number = 0;
  @State feedBottomInset: number = 0;
  @State publicFallback: boolean = false;
  @State homeCards: HomeCard[] = [];
  @State homeBooted: boolean = false;
  @State splashVisible: boolean = true;
  @State splashLogoScale: number = 0.86;
  @State splashLogoOpacity: number = 0;
  @State splashWordOpacity: number = 0;
  @State splashWordRise: number = 14;
  private splashTimers: number[] = [];
  @State homeWebRevision: number = 0;
  @State homeLoading: boolean = true;
  @State homeRefreshing: boolean = false;
  @State homeNotice: string = '';
  @State homePaging: boolean = false;
  @State retryMore: boolean = false;
  @State watchParams: WatchParams | undefined = undefined;
  @State watchMinimized: boolean = false;
  @State watchSystemPip: boolean = false;
  @State watchAspect: number = 16 / 9;
  @State loginRevision: number = 0;
  @State downloads: DownloadedVideo[] = [];
  @State downloadsLoading: boolean = false;
  @State downloadsError: boolean = false;
  private downloadScroller: ListScroller = new ListScroller();
  @State watchHistory: WatchedVideo[] = [];
  @State historyLoading: boolean = false;
  @State historyError: boolean = false;
  @State profileDetails: BrowseSnapshot | undefined = undefined;
  @State appVersion: string = '';
  @State proxyEnabled: boolean = false;
  @State proxyKind: string = 'http';
  @State proxyHost: string = '';
  @State proxyPort: string = '7890';
  @State proxyUser: string = '';
  @State proxyPass: string = '';
  @State proxyFallbackDirect: boolean = false;
  @State proxyTesting: boolean = false;
  @State proxyLatencyMs: number = -1;
  @State proxyLatencyFastestMs: number = -1;
  @State proxyLatencyError: string = '';
  @State llmBaseUrl: string = 'https://api.siliconflow.cn';
  @State llmModel: string = 'THUDM/GLM-4-9B-0414';
  @State llmApiKey: string = '';
  @State llmTesting: boolean = false;
  @State llmMessage: string = '';
  private llmTestGeneration: number = 0;
  @State logLines: string[] = [];
  @State logKeyword: string = '';
  @State logLevel: string = 'all';
  @State logRecording: boolean = false;
  private rawLogLines: string[] = [];
  @StorageLink('autoTranslate') @Watch('onAutoTranslateSettingChanged') autoTranslate: boolean = false;
  @StorageLink('networkProxyStatus') proxyStatus: NetworkProxyStatus = new NetworkProxyStatus();
  private proxyTestGeneration: number = 0;
  private browseTitles: Map<string, string> = new Map();
  private loginWeb: webview.WebviewController = new webview.WebviewController();

  private watchNavigation: WatchNavigation = new WatchNavigation();

  private homeWeb: webview.WebviewController = new webview.WebviewController();
  private homeCache?: HomeCache;
  private thumbnails?: HomeThumbnails;
  private homeGeneration: number = 0;
  private homeKey: string = HOME_DEFAULT;
  private homeReady: boolean = false;
  private homeDocumentReady: boolean = false;
  private requestedChip: string = '';
  private chipAppliedAt: number = 0;
  private homeFallback: boolean = false;
  private homeSourceKey: string = '';
  private exhaustedHome: boolean = false;
  /** 批5：原生首页刷新在途标记（滚动收割期间防重入）。 */
  private homeNativeFeedBusy: boolean = false;
  /** 批5：当前 homeWeb 实例是否已预热（提前触发页面首次续传加载）。 */
  private homePrewarmed: boolean = false;
  private shortsWeb: webview.WebviewController = new webview.WebviewController();
  private shortsRefreshWeb: webview.WebviewController = new webview.WebviewController();
  private shortsRefreshRunning: boolean = false;
  private shortsRefreshGeneration: number = 0;
  private shortsAttached: boolean = false;
  private prefetchedWatchIds: Set<string> = new Set();
  private shortsGeneration: number = 0;
  private shortsAnchor: string = '';
  private seenShorts: Set<string> = new Set();
  private shortsHistory: WatchParams[] = [];
  private shortsIndex: number = -1;
  private shortsPrefetchGeneration: number = -1;
  // —— 首页 SABR 预热（预热起播）——
  private prewarmWeb: webview.WebviewController = new webview.WebviewController();
  private prewarmAttached: boolean = false;
  private prewarmGeneration: number = 0;
  private prewarmId: string = '';
  private prewarmDone: Set<string> = new Set<string>();
  private shortMetrics: Map<string, ShortsCounts> = new Map();
  private shortReadyId: string = '';
  private shortPositions: Map<string, number> = new Map();
  private shortsSlideGeneration: number = 0;
  private shortsDragging: boolean = false;
  private pendingShortAutoplay: boolean = false;
  private shortsListGoal: number = 12;
  private mainWindow?: window.Window;
  private readonly onFeedInsetsChanged = (options: window.AvoidAreaOptions): void => {
    if (options.type === window.AvoidAreaType.TYPE_SYSTEM ||
      options.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
      this.updateFeedBottomInset();
    }
  };
  private tabs: TabsController = new TabsController();
  private homeScroller: Scroller = new Scroller();
  private chipsScroller: Scroller = new Scroller();
  private chipWidths: Map<string, number> = new Map<string, number>();
  private chipsRowWidth: number = 0;
  private lastHomeTap: number = 0;
  private appearance?: preferences.Preferences;
  private appearanceRoutes: NavPathStack = new NavPathStack();
  private chipTimer: number = -1;
  private tabMaterial: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
    materialColor: $r('app.color.tab_material'),
    applyShadow: true,
    interactive: true,
    lightEffect: { color: Color.White }
  });
  // 设备不支持沉浸光感时，systemMaterial 玻璃控件需回退到显式背景色，否则表面为全透明。
  private readonly glassSupported: boolean = isImmersiveMaterialSupported();
  private retryMaterial: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.THIN, materialColor: Color.Transparent, applyShadow: false,
    interactive: true, lightEffect: { color: Color.White }
  });
  private tabParticleKey: string = '';
  private tabParticleCache: TabParticleOptions[] = [];

  // 沉浸光感总开关：设备支持且用户未在「外观」中关闭时才启用玻璃材质。
  private glassOn(): boolean {
    return this.glassSupported && this.immersiveLight;
  }

  // 悬浮胶囊页签：玻璃材质随沉浸光感开关联动；自带蒙层始终禁用，
  // 底部渐变由全宽渐变层（build 内）提供，铺满屏幕底部而非围绕胶囊。
  private buildFloatingTab(): FloatingTabBarStyle {
    if (this.glassOn()) {
      return {
        barSideMargin: 16,
        barBottomMargin: TAB_BOTTOM_MARGIN,
        maskColor: Color.Transparent,
        maskHeight: 0,
        systemMaterial: this.tabMaterial
      };
    }
    return {
      barSideMargin: 16,
      barBottomMargin: TAB_BOTTOM_MARGIN,
      maskColor: Color.Transparent,
      maskHeight: 0
    };
  }

  aboutToAppear(): void {
    this.playSplashIntro();
    this.loadAppearance().then(() => this.loadCachedHome());
    this.loadProxyConfig();
    this.loadSubtitleLlmConfig();
    // 启动即预热 BotGuard 运行时（隐藏 WebView 挂载后自动引导），
    // 用户点开视频时 PoToken 铸币近乎瞬时——直连秒开的关键。
    PotTokenProvider.getInstance().warmRuntime();
    AppStorage.setOrCreate('uiContext', this.getUIContext());
    bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).then(info => {
      this.appVersion = info.versionName;
    }).catch(() => {});
    const context = this.getUIContext().getHostContext();
    if (context) {
      initializeUiLanguage(context as common.UIAbilityContext).catch(() => {});
      window.getLastWindow(context).then(mainWindow => {
        this.mainWindow = mainWindow;
        this.updateFeedBottomInset();
        mainWindow.on('avoidAreaChange', this.onFeedInsetsChanged);
      }).catch(() => {});
    }
  }

  aboutToDisappear(): void {
    this.splashTimers.forEach((timerId: number) => clearTimeout(timerId));
    this.splashTimers = [];
    this.homeGeneration++;
    this.shortsGeneration++;
    this.shortsRefreshGeneration++;
    this.stopChipTimer();
    this.mainWindow?.off('avoidAreaChange', this.onFeedInsetsChanged);
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_) {
    }
  }

  private updateFeedBottomInset(): void {
    if (!this.mainWindow) {
      return;
    }
    let system = 0;
    let gesture = 0;
    try {
      system = this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).bottomRect.height;
      gesture = this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR).bottomRect.height;
    } catch (error) {
      const err = error as BusinessError;
      throw new Error(err.message ?? String(error));
    }
    this.feedBottomInset = this.getUIContext().px2vp(Math.max(system, gesture));
  }

  private extendsFeedBottom(): boolean {
    return !this.watchParams;
  }

  private feedTabInset(): number {
    return this.extendsFeedBottom() ? this.feedBottomInset : 0;
  }

  private async loadAppearance(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.appearance = await preferences.getPreferences(context, { name: 'appearance' });
      const mode = await this.appearance.get('colorMode', 'system');
      if (typeof mode === 'string' && COLOR_MODES.some(choice => choice.value === mode) && mode !== 'system') {
        this.applyColorMode(mode);
      }
      const language = await this.appearance.get('contentLanguage', '');
      const region = await this.appearance.get('contentRegion', '');
      const quality = await this.appearance.get('quality', DEFAULT_QUALITY);
      const resume = await this.appearance.get('resumeEnabled', true);
      if (typeof language === 'string' && CONTENT_LANGUAGES.some(choice => choice.value === language)) {
        this.contentLanguage = language;
      }
      if (typeof region === 'string' && CONTENT_REGIONS.some(choice => choice.value === region)) {
        this.contentRegion = region;
      }
      if (typeof quality === 'string' && QUALITY_CHOICES.some(choice => choice.value === quality)) {
        this.quality = quality;
      }
      this.resumeEnabled = resume !== false;
      // 默认关闭硬件解码（自动模式：全画质可见，VP9/AV1 走软解），用户可在设置中手动开启。
      const hwdec = await this.appearance.get('hwdecEnabled', false);
      this.hwdecEnabled = hwdec === true;
      const immersiveLight = await this.appearance.get('immersiveLight', true);
      this.immersiveLight = immersiveLight !== false;
      try {
        const hwCaps = probeVideoHwDecoders();
        AppStorage.setOrCreate('hwCapProbed', true);
        AppStorage.setOrCreate('hwCapAvc', hwCaps.avc);
        AppStorage.setOrCreate('hwCapHevc', hwCaps.hevc);
        AppStorage.setOrCreate('hwCapVp9', hwCaps.vp9);
        AppStorage.setOrCreate('hwCapAv1', hwCaps.av1);
        const list: string[] = [];
        if (hwCaps.avc) {
          list.push('H.264');
        }
        if (hwCaps.hevc) {
          list.push('HEVC');
        }
        if (hwCaps.vp9) {
          list.push('VP9');
        }
        if (hwCaps.av1) {
          list.push('AV1');
        }
        this.hwCapSummary = list.join(' / ');
        const hdrSupported = HdrSupport.screenSupportsVideoHdr();
        AppStorage.setOrCreate('screenSupportsHdr', hdrSupported);
        hilog.info(0, 'Startup', 'Device caps hw=[%{public}s] hdr=%{public}s',
          this.hwCapSummary, `${hdrSupported}`);
      } catch (_) {
      }
      const loginPlayback = await this.appearance.get('loginPlayback', true);
      this.loginPlayback = loginPlayback !== false;
      const autoTranslate = await this.appearance.get('autoTranslate', false);
      this.autoTranslate = autoTranslate === true;
      const logRecording = await this.appearance.get('logRecording', false);
      this.logRecording = logRecording === true;
      if (this.logRecording) {
        startAppHilogRecording();
      }
      const stored = await this.appearance.get('accent', ACCENTS[0].value);
      if (typeof stored === 'string') {
        const current = LEGACY_ACCENTS.get(stored) ?? stored;
        if (ACCENTS.some(option => option.value === current)) {
          this.accent = current;
        }
      }
      const height = await this.appearance.get('tabHeight', DEFAULT_TAB_HEIGHT);
      if (typeof height === 'number' && TAB_HEIGHTS.includes(height)) {
        this.tabHeight = height;
      }
    } catch (_) {
      // An unavailable preferences store leaves the default palette in place.
    }
  }

  private async storeSetting(key: string, value: string | boolean): Promise<void> {
    this.settingsMessage = '';
    try {
      if (!this.appearance) {
        throw new Error('Preferences unavailable');
      }
      await this.appearance.put(key, value);
      await this.appearance.flush();
    } catch (_) {
      this.settingsMessage = tr('本次设置已生效，暂时无法保存', this.uiLocale);
    }
  }

  private chooseLocale(language: boolean, value: string): void {
    if (language) {
      if (this.contentLanguage === value) return;
      this.contentLanguage = value;
      this.storeSetting('contentLanguage', value);
    } else {
      if (this.contentRegion === value) return;
      this.contentRegion = value;
      this.storeSetting('contentRegion', value);
    }
    this.homeGeneration++;
    this.stopChipTimer();
    this.resetHomeSource();
    this.homeCards = [];
    this.chips = [];
    this.selectedChip = '';
    this.requestedChip = '';
    this.homeFallback = false;
    this.publicFallback = false;
    this.homeLoading = true;
    this.homeKey = HOME_DEFAULT;
    this.homeReady = false;
    this.homeDocumentReady = false;
    this.homeBooted = false;
    this.loadCachedHome();
    if (this.activeTab === 1) {
      this.loadShorts();
    }
  }

  private localizedCacheKey(category: string): string {
    const locale = youtubeLocaleParams();
    return locale ? locale + '|' + category : category;
  }

  private async chooseAccent(color: string): Promise<void> {
    if (this.accent === color) {
      return;
    }
    this.accent = color;
    this.appearanceMessage = '';
    try {
      if (!this.appearance) {
        throw new Error('Preferences unavailable');
      }
      await this.appearance.put('accent', color);
      await this.appearance.flush();
    } catch (_) {
      this.appearanceMessage = tr('强调色本次有效，暂时无法保存', this.uiLocale);
    }
  }

  private applyColorMode(choice: string): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context) {
      const color = choice === 'dark' ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK :
        choice === 'light' ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT :
        ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
      try {
        context.getApplicationContext().setColorMode(color);
      } catch (error) {
        const err = error as BusinessError;
        throw new Error(err.message ?? String(error));
      }
      this.colorMode = choice;
    }
  }

  private async chooseColorMode(choice: string): Promise<void> {
    this.appearanceMessage = '';
    try {
      this.applyColorMode(choice);
      await this.appearance?.put('colorMode', choice);
      await this.appearance?.flush();
    } catch (_) {
      this.appearanceMessage = tr('暂时无法保存外观模式', this.uiLocale);
    }
  }

  private async chooseInterfaceLanguage(value: string): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context) {
      this.settingsMessage = '';
      try {
        await setUiLanguage(context, value, true);
      } catch (_) {
        this.settingsMessage = tr('无法保存界面语言', this.uiLocale);
      }
    }
  }

  private async chooseTabHeight(height: number): Promise<void> {
    this.tabHeight = height;
    this.appearanceMessage = '';
    try {
      if (!this.appearance) {
        throw new Error('Preferences unavailable');
      }
      await this.appearance.put('tabHeight', height);
      await this.appearance.flush();
    } catch (_) {
      this.appearanceMessage = tr('底栏高度本次有效，暂时无法保存', this.uiLocale);
    }
  }

  private async chooseImmersiveLight(enabled: boolean): Promise<void> {
    if (this.immersiveLight === enabled) {
      return;
    }
    this.immersiveLight = enabled;
    this.appearanceMessage = '';
    try {
      if (!this.appearance) {
        throw new Error('Preferences unavailable');
      }
      await this.appearance.put('immersiveLight', enabled);
      await this.appearance.flush();
    } catch (_) {
      this.appearanceMessage = tr('沉浸光感本次有效，暂时无法保存', this.uiLocale);
    }
  }

  private loadProxyConfig(): void {
    const cfg = NetworkProxyConfig.load();
    this.proxyEnabled = cfg.enabled;
    this.proxyKind = cfg.kind === 'socks5' ? 'socks5' : 'http';
    this.proxyHost = cfg.host;
    this.proxyPort = `${cfg.port}`;
    this.proxyUser = cfg.username;
    this.proxyPass = cfg.password;
    this.proxyFallbackDirect = cfg.fallbackDirect;
    NetworkProxyConfig.ensureStatusMirror();
  }

  private buildProxyConfig(): NetworkProxyConfig {
    const cfg = new NetworkProxyConfig();
    cfg.enabled = this.proxyEnabled;
    cfg.kind = this.proxyKind === 'socks5' ? 'socks5' : 'http';
    cfg.host = this.proxyHost.trim();
    const port = parseInt(this.proxyPort, 10);
    cfg.port = Number.isFinite(port) && port > 0 && port <= 65535 ? port : 7890;
    cfg.username = this.proxyUser;
    cfg.password = this.proxyPass;
    cfg.fallbackDirect = this.proxyFallbackDirect;
    return cfg;
  }

  private persistProxy(): void {
    this.proxyTestGeneration++;
    this.proxyTesting = false;
    this.proxyLatencyMs = -1;
    this.proxyLatencyFastestMs = -1;
    this.proxyLatencyError = '';
    const cfg = this.buildProxyConfig();
    NetworkProxyConfig.save(cfg);
    NetworkProxyConfig.applySystemAndProviders(cfg)
      .catch((e: Error) => hilog.warn(0, 'AppProxy', 'apply proxy failed: %{public}s', e.message));
  }

  private proxySubtitle(): string {
    if (!this.proxyEnabled) {
      return tr('关闭', this.uiLocale);
    }
    const host = this.proxyHost.trim();
    if (!host || !this.proxyPort) {
      return tr('未配置', this.uiLocale);
    }
    return `${host}:${this.proxyPort}`;
  }

  private proxyStatusText(): string {
    const status = this.proxyStatus;
    if (!this.proxyEnabled) {
      return tr('代理已关闭', this.uiLocale);
    }
    if (status.fallbackActive) {
      return tr('代理不可用，已回退直连', this.uiLocale);
    }
    if (status.state === 'applying') {
      return tr('正在应用…', this.uiLocale);
    }
    if (status.bridgeFuseBlown) {
      return tr('代理通道已熔断，请重新应用配置', this.uiLocale);
    }
    if (!status.lastApplyOk) {
      return tr('代理配置应用失败，请检查后重试', this.uiLocale);
    }
    if (status.bridgeRunning && status.bridgePort > 0) {
      return tr('已连接，本地端口 ', this.uiLocale) + status.bridgePort;
    }
    return tr('已连接', this.uiLocale);
  }

  /** 测试连接：3 次经代理探测 generate_204，平均/最快延迟显示在按钮上。 */
  private async runProxyTest(): Promise<void> {
    if (this.proxyTesting) {
      return;
    }
    if (!this.proxyEnabled) {
      this.proxyLatencyError = tr('请先开启代理', this.uiLocale);
      return;
    }
    const cfg = this.buildProxyConfig();
    if (!cfg.isReady()) {
      this.proxyLatencyError = tr('请先填写代理服务器地址和端口', this.uiLocale);
      return;
    }
    this.persistProxy();
    this.proxyTesting = true;
    this.proxyLatencyError = '';
    const generation = ++this.proxyTestGeneration;
    const revision = NetworkProxyConfig.getRevision();
    try {
      await NetworkProxyConfig.awaitReady();
      if (generation !== this.proxyTestGeneration || revision !== NetworkProxyConfig.getRevision()) {
        return;
      }
      if (NetworkProxyConfig.isDirectFallbackActive()) {
        this.proxyLatencyError = tr('代理不可用，已自动切换为直连', this.uiLocale);
        NetworkProxyConfig.recordTestResult(false, revision);
        return;
      }
      const samples: number[] = [];
      for (let attempt = 0; attempt < 3; attempt++) {
        const startedAt = Date.now();
        const response = await this.proxyProbe('https://www.youtube.com/generate_204');
        if (generation !== this.proxyTestGeneration || revision !== NetworkProxyConfig.getRevision()) {
          return;
        }
        if (response >= 200 && response < 400) {
          if (NetworkProxyConfig.isDirectFallbackActive()) {
            // 测试期间自动直连已触发：后续探测走的是直连，不能当代理延迟。
            this.proxyLatencyError = tr('代理不可用，已自动切换为直连', this.uiLocale);
            NetworkProxyConfig.recordTestResult(false, revision);
            return;
          }
          samples.push(Date.now() - startedAt);
        } else if (response === 407) {
          this.proxyLatencyError = tr('代理认证失败，请检查用户名和密码', this.uiLocale);
          NetworkProxyConfig.recordTestResult(false, revision);
          return;
        }
      }
      if (samples.length === 0) {
        this.proxyLatencyError = tr('代理返回异常，无法测出延迟', this.uiLocale);
        NetworkProxyConfig.recordTestResult(false, revision);
        return;
      }
      let total = 0;
      let fastest = samples[0];
      for (const sample of samples) {
        total += sample;
        if (sample < fastest) {
          fastest = sample;
        }
      }
      this.proxyLatencyMs = Math.round(total / samples.length);
      this.proxyLatencyFastestMs = fastest;
      NetworkProxyConfig.recordTestResult(true, revision);
    } catch (_) {
      if (generation !== this.proxyTestGeneration || revision !== NetworkProxyConfig.getRevision()) {
        return;
      }
      this.proxyLatencyError = tr('连接失败，请检查代理设置与网络', this.uiLocale);
      NetworkProxyConfig.recordTestResult(false, revision);
    } finally {
      if (generation === this.proxyTestGeneration) {
        this.proxyTesting = false;
      }
    }
  }

  /** 代理输入变化时清空旧延迟结果（按钮回到「测试连接」）。 */
  private resetProxyLatency(): void {
    this.proxyLatencyMs = -1;
    this.proxyLatencyFastestMs = -1;
    this.proxyLatencyError = '';
  }

  /** 「测试连接」按钮文案：检测中 / 错误 / 平均·最快延迟 / 默认。 */
  private proxyButtonText(): string {
    if (this.proxyTesting) {
      return tr('检测中…', this.uiLocale);
    }
    if (this.proxyLatencyError) {
      return this.proxyLatencyError;
    }
    if (this.proxyLatencyMs < 0 || this.proxyLatencyFastestMs < 0) {
      return tr('测试连接', this.uiLocale);
    }
    return tr('平均 ', this.uiLocale) + this.proxyLatencyMs +
      tr(' ms · 最快 ', this.uiLocale) + this.proxyLatencyFastestMs + ' ms';
  }

  /** 按钮文字配色：出错红；按平均延迟 ≤300ms 绿、≤800ms 橙、更高红；默认白。 */
  private proxyButtonTextColor(): ResourceColor {
    if (this.proxyLatencyError) {
      return '#E8404A';
    }
    if (this.proxyTesting || this.proxyLatencyMs < 0) {
      return SURFACE;
    }
    if (this.proxyLatencyMs <= 300) {
      return '#34C759';
    }
    if (this.proxyLatencyMs <= 800) {
      return '#FF9500';
    }
    return '#E8404A';
  }

  /** 按钮底色：显示结果/错误时浅色承载彩色文字，其余保持主题色。 */
  private proxyButtonBgColor(): ResourceColor {
    if (!this.proxyTesting && (this.proxyLatencyError || this.proxyLatencyMs >= 0)) {
      return LIGHT;
    }
    return this.accent;
  }

  private loadSubtitleLlmConfig(): void {
    const cfg = SubtitleLlmConfig.load();
    this.llmBaseUrl = cfg.baseUrl;
    this.llmModel = cfg.model;
    this.llmApiKey = cfg.apiKey;
  }

  private persistSubtitleLlm(): void {
    const cfg = new SubtitleLlmConfig();
    cfg.baseUrl = this.llmBaseUrl.trim().length > 0 ? this.llmBaseUrl.trim() : 'https://api.siliconflow.cn';
    cfg.model = this.llmModel.trim().length > 0 ? this.llmModel.trim() : 'THUDM/GLM-4-9B-0414';
    cfg.apiKey = this.llmApiKey.trim();
    SubtitleLlmConfig.update(cfg);
  }

  /** "我的"页 AI 翻译行右侧摘要。 */
  private subtitleLlmSubtitle(): string {
    const cfg = SubtitleLlmConfig.load();
    if (!cfg.isReady()) {
      return tr('未配置（使用免费翻译）', this.uiLocale);
    }
    return cfg.model;
  }

  private async runLlmTest(): Promise<void> {
    if (this.llmTesting) {
      return;
    }
    this.persistSubtitleLlm();
    const cfg = SubtitleLlmConfig.load();
    if (!cfg.isReady()) {
      this.llmMessage = tr('请先填写 API 密钥', this.uiLocale);
      return;
    }
    this.llmTesting = true;
    this.llmMessage = tr('正在测试…', this.uiLocale);
    const generation = ++this.llmTestGeneration;
    try {
      await testLlmConnection();
      if (generation !== this.llmTestGeneration) {
        return;
      }
      this.llmMessage = tr('连接成功', this.uiLocale);
    } catch (error) {
      if (generation !== this.llmTestGeneration) {
        return;
      }
      const err = error as BusinessError;
      this.llmMessage = tr('连接失败：', this.uiLocale) + (err.message ?? `${err.code}`);
    } finally {
      if (generation === this.llmTestGeneration) {
        this.llmTesting = false;
      }
    }
  }

  private async proxyProbe(url: string): Promise<number> {
    const client = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        connectTimeout: 10000,
        readTimeout: 10000,
        usingCache: false
      };
      ProxyHttp.applyProxyToOptions(options, url);
      const response = await client.request(url, options).catch((error: BusinessError) => Promise.reject(error));
      return response.responseCode;
    } finally {
      client.destroy();
    }
  }

  private switchTab(index: number): void {
    if (index === this.activeTab) {
      return;
    }
    this.activeTab = index;
    this.setTabBarHidden(false);
    if (index === 0) {
      this.scheduleSabrPrewarm();
    }
    if (index === 1) {
      this.loadShortsCache();
      if (this.shortsAttached && !this.shortsGeneration) {
        this.loadShorts();
      }
    }
  }

  private homeTabTapped(index: number): void {
    if (index !== 0) {
      this.lastHomeTap = 0;
      return;
    }
    const now = Date.now();
    if (now - this.lastHomeTap <= HOME_DOUBLE_TAP_MS) {
      this.lastHomeTap = 0;
      this.scrollHomeToTop();
    } else {
      this.lastHomeTap = now;
    }
  }

  private scrollHomeToTop(): void {
    if (this.activeTab === 0 && this.homeCards.length > 0) {
      this.setTabBarHidden(false);
      this.homeScroller.scrollTo({ xOffset: 0, yOffset: 0, animation: false });
    }
  }

  // 底栏区域恒定预留：内容始终铺到底栏后方，底栏隐藏/出现动画不再引起内容跳动或下方留白。
  private tabBarSpace(): number {
    return this.tabHeight + TAB_BOTTOM_MARGIN;
  }

  private setTabBarHidden(hidden: boolean): void {
    if (this.tabBarHidden === hidden) {
      return;
    }
    this.getUIContext().animateTo({ duration: 240, curve: Curve.EaseOut }, () => {
      this.tabBarHidden = hidden;
    });
  }

  private onFeedScroll(offset: number, state: ScrollState): void {
    if (state === ScrollState.Idle || (this.watchParams && !this.watchMinimized)) {
      return;
    }
    if (offset > 1) {
      this.setTabBarHidden(true);
    } else if (offset < -1) {
      this.setTabBarHidden(false);
    }
  }

  private tabParticleOption(radius: number, speedFrom: number, speedTo: number,
    fromColor: ResourceColor, toColor: ResourceColor): TabParticleOptions {
    return {
      emitter: {
        particle: {
          type: ParticleType.POINT,
          config: { radius: radius },
          count: -1,
          lifetime: 2600,
          lifetimeRange: 1000
        },
        emitRate: 4,
        shape: ParticleEmitterShape.RECTANGLE,
        position: [0, this.tabHeight - 6],
        size: ['100%', 16]
      },
      color: {
        range: [fromColor, fromColor],
        updater: {
          type: ParticleUpdater.CURVE,
          config: [
            { from: fromColor, to: toColor, startMillis: 0, endMillis: 2600, curve: Curve.EaseOut }
          ]
        }
      },
      opacity: {
        range: [0, 0],
        updater: {
          type: ParticleUpdater.CURVE,
          config: [
            { from: 0, to: 0.9, startMillis: 0, endMillis: 800, curve: Curve.EaseOut },
            { from: 0.9, to: 0, startMillis: 800, endMillis: 2600, curve: Curve.EaseIn }
          ]
        }
      },
      scale: {
        range: [0.6, 1.3]
      },
      velocity: {
        speed: [speedFrom, speedTo],
        angle: [252, 288]
      }
    };
  }

  private tabParticles(): TabParticleOptions[] {
    const key = this.accent + '|' + this.tabHeight.toString();
    if (this.tabParticleKey !== key) {
      this.tabParticleKey = key;
      this.tabParticleCache = [
        this.tabParticleOption(1.6, 4, 11, this.accent, '#FFFFFF'),
        this.tabParticleOption(1.0, 7, 18, '#FFFFFF', this.accent)
      ];
    }
    return this.tabParticleCache;
  }

  private loadShorts(): void {
    if (!this.shortsAttached) {
      return;
    }
    const current = this.watchParams?.shorts ? this.watchParams.id : '';
    this.shortsAnchor = current;
    this.shortsError = false;
    const generation = ++this.shortsGeneration;
    const target = YOUTUBE_HOME + '/shorts' + (current ? '/' + current : '');
    this.shortsBusy = false;
    try {
      this.shortsWeb.loadUrl(youtubeLocalizedUrl(target));
      this.prefetchShorts(generation);
    } catch (_) {
      this.shortsBusy = false;
      this.shortsError = true;
    }
  }

  private acceptsShortsFeed(current?: WatchParams): boolean {
    if (!current || (this.shortsAnchor && current.id !== this.shortsAnchor)) {
      return false;
    }
    if (this.shortsAnchor) {
      this.shortsAnchor = '';
      hilog.info(0, 'Shorts', 'Official recommendation feed matched the selected Short');
    }
    return true;
  }

  private async readShorts(generation: number, previous: string): Promise<void> {
    let advanced = false;
    for (let attempt = 0; attempt < 36; attempt++) {
      await new Promise<void>(resolve => { setTimeout(resolve, 350); });
      if (generation !== this.shortsGeneration || this.watchParams?.id !== previous) {
        return;
      }
      try {
        const feed = decodeShortsFeed(await this.shortsWeb.runJavaScript(READ_SHORTS_FEED));
        if (generation !== this.shortsGeneration) {
          return;
        }
        const current = feed[0];
        if (!this.acceptsShortsFeed(current)) {
          continue;
        }
        const next = feed.find(item => item.id !== previous && !this.seenShorts.has(item.id));
        if (next) {
          this.seenShorts.add(next.id);
          this.shortsHistory.push(next);
          this.shortsBusy = false;
          this.activateShort(next, this.shortsHistory.length - 1);
          return;
        }
        if (!advanced) {
          advanced = (await this.shortsWeb.runJavaScript(ADVANCE_SHORTS_FEED)) === 'true';
        }
      } catch (_) {
        // ArkWeb briefly rejects scripts during navigation.
      }
    }
    if (generation === this.shortsGeneration) {
      this.shortsBusy = false;
      this.shortsError = true;
    }
  }

  private nextShort(): boolean {
    if (this.shortsDragging) {
      this.pendingShortAutoplay = true;
      return true;
    }
    if (!this.watchParams?.shorts || this.shortsBusy || this.shortsSliding) {
      return false;
    }
    const queued = this.shortsHistory[this.shortsIndex + 1];
    if (queued) {
      this.activateShort(queued, this.shortsIndex + 1);
      return true;
    }
    this.shortsBusy = true;
    this.shortsError = false;
    this.readShorts(++this.shortsGeneration, this.watchParams.id);
    return true;
  }

  private beginShortDrag(id: string): boolean {
    if (this.watchParams?.id !== id || !this.viewportHeight || this.shortsSliding || this.shortsBusy ||
      this.watchMinimized || this.watchSystemPip) {
      return false;
    }
    this.shortsDragging = true;
    return true;
  }

  private stageAdjacentShort(item: WatchParams, direction: number): boolean {
    if (!ShortsFeedController.needsStaging(item, direction, this.shortsPast?.id, this.shortsStandby?.id)) {
      return false;
    }
    if (direction < 0) {
      this.shortsPast = item;
    } else {
      this.shortsStandby = item;
    }
    return true;
  }

  private moveShortDrag(offset: number): void {
    if (!this.shortsDragging || !Number.isFinite(offset)) {
      return;
    }
    const direction = offset > 0 ? -1 : 1;
    const adjacent = this.shortsHistory[this.shortsIndex + direction];
    if (adjacent) {
      this.stageAdjacentShort(adjacent, direction);
    }
    this.shortsDragOffset = ShortsFeedController.dragOffsetFor(offset, !!adjacent, this.viewportHeight);
  }

  private finishShortDrag(offset: number, velocity: number): void {
    if (!this.shortsDragging) {
      return;
    }
    const direction = offset > 0 ? -1 : 1;
    const index = this.shortsIndex + direction;
    const adjacent = this.shortsHistory[index];
    const commit = ShortsFeedController.shouldCommitDrag(offset, velocity, this.viewportHeight);
    if (commit && adjacent) {
      this.shortsDragging = false;
      this.pendingShortAutoplay = false;
      this.activateShort(adjacent, index);
    } else {
      this.resetShortDrag(commit && direction > 0);
    }
  }

  private resetShortDrag(loadNext: boolean = false): void {
    if (!this.shortsDragging || this.shortsSliding) {
      return;
    }
    const generation = ++this.shortsSlideGeneration;
    this.shortsSliding = true;
    this.getUIContext().animateTo({
      duration: 200, curve: Curve.EaseOut,
      onFinish: () => {
        if (generation !== this.shortsSlideGeneration) {
          return;
        }
        this.shortsSliding = false;
        this.shortsDragging = false;
        const advance = loadNext || this.pendingShortAutoplay;
        this.pendingShortAutoplay = false;
        if (advance) {
          this.nextShort();
        }
      }
    }, () => { this.shortsDragOffset = 0; });
  }

  private activateShort(item: WatchParams, index: number, prefetch: boolean = true): void {
    const current = this.watchParams;
    const direction = index < this.shortsIndex ? -1 : 1;
    if (current?.shorts && current.id !== item.id && this.viewportHeight && !this.watchMinimized &&
      !this.watchSystemPip && AppStorage.get<boolean>('inBackground') !== true) {
      this.shortsSliding = true;
      const needsLayout = this.stageAdjacentShort(item, direction);
      const generation = ++this.shortsSlideGeneration;
      const settle = () => {
        if (generation !== this.shortsSlideGeneration) {
          return;
        }
        this.getUIContext().animateTo({
          duration: 235, curve: Curve.EaseOut,
          onFinish: () => {
            if (generation === this.shortsSlideGeneration) {
              this.showShort(item, index, prefetch);
            }
          }
        }, () => { this.shortsDragOffset = direction > 0 ? -this.viewportHeight : this.viewportHeight; });
      };
      if (needsLayout) {
        setTimeout(settle, 24);
      } else {
        settle();
      }
      return;
    }
    this.showShort(item, index, prefetch);
  }

  private showShort(item: WatchParams, index: number, prefetch: boolean): void {
    const current = this.watchParams?.shorts ? this.watchParams : undefined;
    const goingBack = index < this.shortsIndex;
    this.shortsIndex = index;
    const minimized = this.watchMinimized;
    this.shortsCounts = this.shortMetrics.get(item.id);
    this.presentWatch(item);
    this.watchMinimized = minimized;
    this.shortsPast = goingBack ? undefined : current;
    this.shortsStandby = goingBack ? current : undefined;
    this.shortsSliding = false;
    this.shortsDragOffset = 0;
    if (prefetch) {
      this.prefetchShorts(this.shortsGeneration);
    }
  }

  private queueShortWarmup(): void {
    if (ShortsFeedController.warmupEligible(this.watchParams?.shorts === true, this.shortsSliding,
      this.watchParams?.id ?? '', this.shortReadyId, AppStorage.get<string>('mseSource'))) {
      const next = this.shortsHistory[this.shortsIndex + 1];
      if (next && next.id !== this.shortsStandby?.id) {
        this.shortsStandby = next;
        hilog.info(0, 'Shorts', 'Scheduled next media warmup');
      }
    }
  }

  private watchPlaybackReady(id: string): void {
    if (id === this.watchParams?.id) {
      this.shortReadyId = id;
      this.queueShortWarmup();
    }
  }

  private loadShortsCache(): void {
    this.homeCache?.readBrowse('shorts-feed|' + youtubeLocaleParams()).then(snapshot => {
      if (!this.shortsCards.length && snapshot?.cards.length) {
        this.shortsCards = snapshot.cards;
      }
    }).catch(() => {});
  }

  private listShorts(): HomeCard[] {
    const seen = new Set<string>();
    return this.shortsCards.concat(this.homeCards.filter(card => card.shorts)).filter(card => {
      if (seen.has(card.id)) {
        return false;
      }
      seen.add(card.id);
      return true;
    });
  }

  @Builder
  shortsList() {
    if (this.listShorts().length) {
      Refresh({ refreshing: $$this.shortsRefreshing }) {
        Grid() {
          ForEach(this.listShorts(), (card: HomeCard) => {
            GridItem() { videoCard(card, () => this.openHomeCard(card), 9 / 16, this.uiLocale) }.align(Alignment.Top)
          }, (card: HomeCard) => card.id + card.title + card.author + card.stats + card.image + card.duration)
        }.columnsTemplate('1fr 1fr').columnsGap(10).rowsGap(14)
          .width('100%').height('100%')
          .padding({ left: 14, right: 14, top: 5, bottom: this.tabBarSpace() + 20 + this.feedTabInset() })
          .scrollBar(BarState.Off).onReachEnd(() => {
            if (!this.shortsRefreshRunning && !this.watchParams?.shorts &&
              this.shortsHistory.length >= this.shortsListGoal) {
              this.shortsListGoal += 9;
              this.prefetchShorts(this.shortsGeneration);
            }
          })
          .onDidScroll((scrollOffset: number, scrollState: ScrollState) => {
            this.onFeedScroll(scrollOffset, scrollState);
          })
      }.width('100%').height('100%').onRefreshing(() => this.refreshShorts())
    } else if (this.shortsError) {
      Column() {
        Button(tr('重试', this.uiLocale)).onClick(() => this.refreshShorts())
      }.width('100%').height('100%').justifyContent(FlexAlign.Center)
    } else {
      Column() {
        LoadingProgress().width(28).height(28).color(this.accent)
      }.width('100%').height('100%').justifyContent(FlexAlign.Center)
    }
  }

  private shortCard(item: WatchParams): HomeCard {
    return {
      id: item.id, title: item.title, author: '', avatar: '', stats: '', duration: '',
      image: 'https://i.ytimg.com/vi/' + item.id + '/hqdefault.jpg', shorts: true
    };
  }

  private cacheShortsCards(): void {
    this.homeCache?.replaceBrowse('shorts-feed|' + youtubeLocaleParams(), {
      title: 'Shorts', subtitle: '', description: '', avatar: '', signedIn: false, ready: true,
      cards: this.shortsCards, links: []
    }).catch(() => {});
  }

  private rememberShort(item: WatchParams): void {
    if (!item.title || this.shortsRefreshRunning || this.shortsCards.some(card => card.id === item.id)) {
      return;
    }
    this.shortsCards = this.shortsCards.concat([this.shortCard(item)]).slice(0, 90);
    this.cacheShortsCards();
  }

  private async refreshShorts(): Promise<void> {
    if (this.shortsRefreshRunning) {
      return;
    }
    const generation = ++this.shortsRefreshGeneration;
    this.shortsRefreshing = true;
    this.shortsRefreshRunning = true;
    const existing = new Set(this.listShorts().map(card => card.id));
    const fresh: HomeCard[] = [];
    let advancedFrom = '';
    let lastNewAt = 0;
    try {
      this.shortsRefreshWeb.setAudioMuted(true);
      this.shortsRefreshWeb.loadUrl(youtubeLocalizedUrl(YOUTUBE_HOME + '/shorts'),
        [{ headerKey: 'Cache-Control', headerValue: 'no-cache' }]);
      for (let attempt = 0; attempt < 24 && fresh.length < 4; attempt++) {
        await new Promise<void>(resolve => { setTimeout(resolve, 450); });
        if (generation !== this.shortsRefreshGeneration) {
          return;
        }
        try {
          const feed = decodeShortsFeed(await this.shortsRefreshWeb.runJavaScript(READ_SHORTS_FEED));
          for (const item of feed) {
            if (item.title && !existing.has(item.id)) {
              existing.add(item.id);
              fresh.push(this.shortCard(item));
              lastNewAt = Date.now();
            }
          }
          if (lastNewAt && Date.now() - lastNewAt >= 2400) {
            break;
          }
          const current = feed[0];
          if (current && current.id !== advancedFrom && (current.title || attempt % 4 === 3) &&
            (await this.shortsRefreshWeb.runJavaScript(ADVANCE_SHORTS_FEED)) === 'true') {
            advancedFrom = current.id;
          }
        } catch (_) {
          // The source may briefly reject scripts between reels.
        }
      }
    } catch (_) {
      // Keep the visible list available if the source cannot open.
    } finally {
      if (generation === this.shortsRefreshGeneration) {
        this.shortsRefreshRunning = false;
        this.shortsRefreshing = false;
        if (fresh.length) {
          this.shortsCards = fresh.concat(this.shortsCards).slice(0, 90);
          this.shortsError = false;
          this.cacheShortsCards();
          hilog.info(0, 'Shorts', 'Refreshed list with %{public}d new items', fresh.length);
        } else if (this.activeTab === 1) {
          this.toast(tr('暂时没有新的 Shorts，请稍后再试', this.uiLocale));
        }
      }
    }
  }

  private async prefetchShorts(generation: number): Promise<void> {
    if (this.shortsPrefetchGeneration === generation) {
      return;
    }
    this.shortsPrefetchGeneration = generation;
    let advancedFrom = '';
    let waitedForCounts = 0;
    try {
      for (let attempt = 0; attempt < 28 && generation === this.shortsGeneration; attempt++) {
        await new Promise<void>(resolve => { setTimeout(resolve, 500); });
        if (generation !== this.shortsGeneration || this.shortsBusy) {
          return;
        }
        try {
          const feed = decodeShortsFeed(await this.shortsWeb.runJavaScript(READ_SHORTS_FEED));
          if (generation !== this.shortsGeneration || !this.acceptsShortsFeed(feed[0])) {
            continue;
          }
          const metrics = decodeShortsCounts(await this.shortsWeb.runJavaScript(READ_SHORTS_COUNTS));
          if (generation !== this.shortsGeneration) {
            return;
          }
          if (metrics?.id && (metrics.likes || metrics.comments)) {
            this.shortMetrics.set(metrics.id, metrics);
            if (metrics.id === this.watchParams?.id) {
              this.shortsCounts = metrics;
            }
          }
          for (const item of feed) {
            if (this.shortsHistory.length - this.shortsIndex - 1 >= (this.watchParams?.shorts ? 3 : this.shortsListGoal)) {
              return;
            }
            this.rememberShort(item);
            if (!this.seenShorts.has(item.id)) {
              this.seenShorts.add(item.id);
              this.shortsHistory.push(item);
              this.queueShortWarmup();
              const embed = 'https://www.youtube.com/embed/' + item.id;
              hilog.info(0, 'Shorts', 'Prefetched feed entries=%{public}d',
                this.shortsHistory.length - this.shortsIndex - 1);
              webview.WebviewController.prepareForPageLoad(embed, true, 2);
              this.shortsWeb.prefetchPage(embed);
            }
          }
          if (this.shortsHistory.length - this.shortsIndex - 1 >= (this.watchParams?.shorts ? 3 : this.shortsListGoal)) {
            return;
          }
          if (advancedFrom !== feed[0].id && ((metrics?.likes && metrics.comments) || waitedForCounts >= 4)) {
            if ((await this.shortsWeb.runJavaScript(ADVANCE_SHORTS_FEED)) === 'true') {
              advancedFrom = feed[0].id;
              waitedForCounts = 0;
            }
          } else {
            waitedForCounts++;
          }
        } catch (_) {
          // The reel view can be transitioning to the next entry.
        }
      }
      if (generation === this.shortsGeneration && !this.listShorts().length) {
        this.shortsError = true;
      }
    } finally {
      if (this.shortsPrefetchGeneration === generation) {
        this.shortsPrefetchGeneration = -1;
      }
    }
  }

  private stopChipTimer(): void {
    if (this.chipTimer >= 0) {
      clearTimeout(this.chipTimer);
      this.chipTimer = -1;
    }
  }

  private async loadCachedHome(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const generation = this.homeGeneration;
    if (!this.homeCache) {
      this.homeCache = new HomeCache(context);
      this.thumbnails = new HomeThumbnails(context.cacheDir);
      this.loadShortsCache();
    }
    try {
      const cached = await this.homeCache.read(this.localizedCacheKey(HOME_DEFAULT));
      if (generation !== this.homeGeneration) {
        return;
      }
      if (cached) {
        this.showHome(cached);
      }
    } catch (_) {
      if (generation !== this.homeGeneration) {
        return;
      }
      this.homeNotice = tr('暂时无法读取首页缓存。', this.uiLocale);
    }
    if (AppStorage.get<boolean>('videoLinkCacheOnly') === true) {
      this.homeLoading = false;
    } else {
      this.recreateHomeWeb();
      this.scheduleHome(generation, 0, 1000);
    }
  }

  private showHome(snapshot: HomeSnapshot): void {
    this.homeCards = snapshot.cards.map((card: HomeCard): HomeCard => ({
      id: card.id, title: card.title, author: card.author, stats: card.stats, duration: card.duration,
      shorts: card.shorts, avatar: card.avatar, image: this.thumbnails?.cached(card) || card.image
    }));
    if (snapshot.labels.length > 0) {
      this.chips = snapshot.labels.map((label: string): FeedChip => ({ label: label, selected: false }));
      this.selectedChip = this.requestedChip || snapshot.labels[0];
    }
    this.publicFallback = snapshot.officialChannel;
    this.homeLoading = false;
    this.homeNotice = '';
    this.thumbnails?.warm(snapshot.cards);
    this.prefetchHomeWatchPages();
    this.scheduleSabrPrewarm();
  }

  // 首页卡片 watch 页预取：与 Watch.ets openLink 的新视频 URL 完全一致
  // （&t=0&appStart=0.000），命中时省掉点按后的 HTML 往返。已预取的 id 不重复。
  private prefetchHomeWatchPages(): void {
    if (!this.shortsAttached || AppStorage.get<boolean>('videoLinkCacheOnly') === true) {
      return;
    }
    let queued = 0;
    for (const card of this.homeCards) {
      if (queued >= 3) {
        break;
      }
      if (!card.id || card.shorts || this.prefetchedWatchIds.has(card.id)) {
        continue;
      }
      this.prefetchedWatchIds.add(card.id);
      const url = youtubeLocalizedUrl(EMBED_ORIGIN + '/watch?v=' + card.id + '&t=0&appStart=0.000');
      try {
        webview.WebviewController.prepareForPageLoad(url, true, 2);
        const options = new webview.PrefetchOptions();
        options.ignoreCacheControlNoStore = true;
        options.minTimeBetweenPrefetchesMs = 200;
        this.shortsWeb.prefetchPage(url, undefined, options);
        queued++;
      } catch (error) {
        const err = error as BusinessError;
        hilog.warn(0x0, 'VideoLink', 'Watch page prefetch failed: %{public}s', err.message ?? String(error));
      }
    }
  }

  // —— 首页 SABR 预热（预热起播）——
  // 刷到首页卡片时对首张未预热的视频卡起隐藏 /watch 页（与 Watch openLink 同构：
  // 同脚本、同 URL），页内播放器自动静音起播发 SABR POST，捕获 UMP init（cas）
  // 种子 + UA + 时长 + 格式梯子，经 AppStorage('sabrPrewarm') 交接给 Watch；
  // 点按后 Watch 免等本页 3.4-4s 的种子窗直接开 SABR 会话（VOD 冷开 6.5s→~3s）。
  // 成本：每卡 ~1-2MB 流量 + 一个隐藏 WebView；未命中回落原路径，零风险。

  /** 预热 WebView 注入脚本：捕获 hook + fragment-probe（rolling/watch-source 模式），
   *  与 Watch openLink 页同构，使页内播放器自动起播并发 SABR POST。 */
  private prewarmScripts(): ScriptItem[] {
    const scripts: ScriptItem[] = [
      { script: PLAYER_CAPTURE_HOOK_SCRIPT, scriptRules: ['https://www.youtube.com'] }
    ];
    const context = this.getUIContext().getHostContext();
    if (context) {
      try {
        const bytes = context.resourceManager.getRawFileContentSync('fragment-probe.js');
        const flag = 'window.appFileDownload = false;\nglobalThis.appRolling = true;\n' +
          'globalThis.appWatchSource = true;\n';
        scripts.push({ script: flag + new util.TextDecoder().decodeToString(bytes),
          scriptRules: ['https://www.youtube.com'] });
      } catch (_) {
        // 原始脚本读取失败时仍保留捕获 hook，种子可捕获、格式梯子缺失由超时兜底。
      }
    }
    return scripts;
  }

  /** 预热调度：仅在 feed 可见（无在播、首页 tab）、SABR(rolling) 模式下生效；
   *  取首张未预热的非 shorts 卡；已在预热其它卡时换目标（新 feed 优先）。
   *  多槽存储（PREWARM_SLOTS 张、5min 过期）+ 完成后自动接续（finishSabrPrewarm），
   *  停留 feed 时按顺序逐张预热前几张卡，点开任意已预热卡都可命中。 */
  private scheduleSabrPrewarm(): void {
    if (AppStorage.get<string>('mseSource') !== 'rolling' ||
      AppStorage.get<boolean>('videoLinkCacheOnly') === true ||
      this.watchParams !== undefined || this.activeTab !== 0 || !this.prewarmAttached) {
      return;
    }
    if (this.prewarmSlotsFree() <= 0) {
      return;
    }
    let target = '';
    for (const card of this.homeCards) {
      if (card.id && !card.shorts && !this.prewarmDone.has(card.id)) {
        target = card.id;
        break;
      }
    }
    if (target.length === 0 || target === this.prewarmId) {
      return;
    }
    if (this.prewarmId.length > 0) {
      this.cancelSabrPrewarm();
    }
    this.prewarmId = target;
    const generation = ++this.prewarmGeneration;
    const url = youtubeLocalizedUrl(EMBED_ORIGIN + '/watch?v=' + target + '&t=0&appStart=0.000');
    hilog.info(0x0, 'VideoLink', 'SABR prewarm start id=%{public}s', target);
    try {
      this.prewarmWeb.loadUrl(url);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, 'VideoLink', 'SABR prewarm load failed: %{public}s', err.message ?? String(error));
      this.prewarmId = '';
      this.prewarmGeneration++;
      return;
    }
    this.prewarmPollLoop(generation, target, Date.now());
  }

  /** 统计预热槽位剩余容量：解析伴生 meta 小键（"id|at,..."），过期条目不计。 */
  private prewarmSlotsFree(): number {
    const meta = AppStorage.get<string>('sabrPrewarmMeta') ?? '';
    if (meta.length === 0) {
      return PREWARM_SLOTS;
    }
    const now = Date.now();
    let live = 0;
    for (const part of meta.split(',')) {
      const bar = part.indexOf('|');
      if (bar <= 0) {
        continue;
      }
      const at = Number(part.substring(bar + 1));
      if (Number.isFinite(at) && now - at <= PREWARM_TTL_MS) {
        live++;
      }
    }
    return PREWARM_SLOTS - live;
  }

  /** 追加一个预热槽位：修剪过期槽、按 id 去重后上限 PREWARM_SLOTS；满则拒绝
   *  （prewarmSlotsFree 已在调度前把关，此处为并发兜底）。 */
  private appendPrewarmSlot(payload: SabrPrewarmSeed): boolean {
    const raw = AppStorage.get<string>('sabrPrewarm') ?? '';
    let seeds: SabrPrewarmSeed[] = [];
    if (raw.length > 0) {
      try {
        seeds = JSON.parse(raw) as SabrPrewarmSeed[];
      } catch (_) {
        seeds = [];
      }
    }
    const now = Date.now();
    const keep: SabrPrewarmSeed[] = [];
    for (const slot of seeds) {
      if (now - slot.at <= PREWARM_TTL_MS && slot.id !== payload.id) {
        keep.push(slot);
      }
    }
    if (keep.length >= PREWARM_SLOTS) {
      return false;
    }
    keep.push(payload);
    const metaParts: string[] = [];
    for (const slot of keep) {
      metaParts.push(slot.id + '|' + String(slot.at));
    }
    AppStorage.setOrCreate<string>('sabrPrewarm', JSON.stringify(keep));
    AppStorage.setOrCreate<string>('sabrPrewarmMeta', metaParts.join(','));
    return true;
  }

  /** 作废在途预热：轮询代际失效 + 置空导航释放页面。 */
  private cancelSabrPrewarm(): void {
    this.prewarmGeneration++;
    this.prewarmId = '';
    try {
      this.prewarmWeb.loadUrl('about:blank');
    } catch (_) {
    }
  }

  /** 预热轮询：与 Watch captureSabrSeed 接受逻辑同构。归属判定 = 格式梯子
   *  （种子/cont 内 itag+lastModified 命中页内格式集）或 skey 内嵌视频 id
   *  （r37 实证本环境 UMP 会话键不透明，skey 匹配几乎不命中，梯子匹配才是
   *  主要归属证据，故每 tick 先读 READ_PLAYER 格式集再判归属）；归属命中的
   *  cas 立即收下；3s strict 窗后以归属 cont 合成 init（Pattern-B）或收下
   *  零证据兜底 init（仅当页主内容在播且无贴片，防广告 SSAI init 混入）。
   *  直播卡 2.5-8s 窗内探测 ytInitialPlayerResponse 提前放弃；22s 超时放弃。
   *  种子+格式集就绪即交接并收尾，统一置 about:blank 释放页面与带宽。 */
  private async prewarmPollLoop(generation: number, id: string, startedAt: number): Promise<void> {
    const reqExpr = '(function(){var a=window.__appDlUmpReqs||[];return JSON.stringify(a)})()';
    const liveExpr = '(function(){var d=globalThis.ytInitialPlayerResponse&&' +
      'globalThis.ytInitialPlayerResponse.videoDetails;return d?String(!!d.isLiveContent):"na"})()';
    const strictAt = startedAt + 3000;
    const capDiagged: Set<string> = new Set<string>();
    const verdict = new Map<string, number>();
    const synthTriedUrls: Set<string> = new Set<string>();
    let seedUrl = '';
    let seedB64 = '';
    let seedVia = '';
    let synthContUrl = '';
    let synthContB64 = '';
    let stalePageLogged = false;
    let formats: StreamVideoFormat[] = [];
    let formatsReady = false;
    let durMs = 0;
    while (generation === this.prewarmGeneration && Date.now() - startedAt < 22000) {
      try {
        const elapsed = Date.now() - startedAt;
        // 脏归属防线（r40 实证 yYC 换目标后 142ms 即“捕获”——loadUrl 未完成时
        // 页内仍是旧 watch 页，旧 __appDlUmpReqs 与旧格式集互相梯子命中，旧 cas
        // 被错存到新目标 id 下）：每 tick 先验 location.href，新页 watch?v=id
        // 未就位则整 tick 跳过（格式采纳/归属分类/直播探测全部延后）。
        const hrefReply = await Promise.race([
          this.prewarmWeb.runJavaScript('location.href'),
          new Promise<string>((resolveFn: (value: string) => void) => {
            setTimeout(() => {
              resolveFn('');
            }, 3000);
          })
        ]).catch(() => '');
        const href = hrefReply.startsWith('"') ? JSON.parse(hrefReply) as string : hrefReply;
        if (href.indexOf('watch?v=' + id) < 0) {
          if (!stalePageLogged) {
            stalePageLogged = true;
            hilog.info(0x0, 'VideoLink', 'SABR prewarm stale page wait id=%{public}s href=%{public}s',
              id, href.length > 90 ? href.substring(0, 90) : href);
          }
          await new Promise<void>(resolve => {
            setTimeout(resolve, 500);
          });
          continue;
        }
        if (stalePageLogged) {
          stalePageLogged = false;
          hilog.info(0x0, 'VideoLink', 'SABR prewarm page ready id=%{public}s at %{public}dms', id, elapsed);
        }
        if (seedUrl.length === 0 && elapsed >= 2500 && elapsed <= 8000) {
          const liveReply = await Promise.race([
            this.prewarmWeb.runJavaScript(liveExpr),
            new Promise<string>((resolveFn: (value: string) => void) => {
              setTimeout(() => {
                resolveFn('');
              }, 3000);
            })
          ]).catch(() => '');
          const live = liveReply.startsWith('"') ? JSON.parse(liveReply) as string : liveReply;
          if (live === 'true') {
            hilog.info(0x0, 'VideoLink', 'SABR prewarm live card; skip id=%{public}s', id);
            this.finishSabrPrewarm(generation, id);
            return;
          }
        }
        const playerReply = await Promise.race([
          this.prewarmWeb.runJavaScript(READ_PLAYER),
          new Promise<string>((resolveFn: (value: string) => void) => {
            setTimeout(() => {
              resolveFn('');
            }, 3000);
          })
        ]).catch(() => '');
        const sample = playerReply.length > 0 ? decodePlayer(playerReply) : undefined;
        if (sample !== undefined) {
          if (sample.videoFormats !== undefined && sample.videoFormats.length > 0) {
            formats = sample.videoFormats;
            formatsReady = true;
          }
          if (sample.duration > 0) {
            durMs = Math.round(sample.duration * 1000);
          }
        }
        const mainPlaying = sample !== undefined && sample.state === 1 &&
          !sample.adInfo && sample.seconds > 0.3;
        let lmBlind = true;
        for (const vf of formats) {
          if (vf.lastModified.length > 0) {
            lmBlind = false;
            break;
          }
        }
        if (seedUrl.length === 0) {
          const reply = await Promise.race([
            this.prewarmWeb.runJavaScript(reqExpr),
            new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
              setTimeout(() => {
                reject(new Error('eval timeout'));
              }, 3000);
            })
          ]).catch(() => '');
          const body = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
          if (body.startsWith('[')) {
            const caps = JSON.parse(body) as PrewarmUmpCapture[];
            let fallbackUrl = '';
            let fallbackB64 = '';
            for (let i = caps.length - 1; i >= 0; i--) {
              const capUrl = caps[i].u ?? '';
              const capB64 = caps[i].b ?? '';
              if (capUrl.length === 0 || capB64.length === 0) {
                continue;
              }
              const decoded = sabrDecodeSeed(capB64);
              const rawCap = decoded ?? umpBodyBytes(capB64);
              if (rawCap === undefined) {
                continue;
              }
              const sKey = umpSessionKey(capUrl);
              const fmts = sabrSeedFormats(rawCap);
              if (!capDiagged.has(capUrl)) {
                capDiagged.add(capUrl);
                const fmtParts: string[] = [];
                for (let fi = 0; fi < fmts.length && fi < 6; fi++) {
                  fmtParts.push(`${fmts[fi].itag}:` +
                    (fmts[fi].lastModified.length > 0 ? fmts[fi].lastModified.slice(-4) : 'x'));
                }
                hilog.info(0x0, 'VideoLink',
                  'SABR prewarm cap diag: skey=%{public}s kind=%{public}s fmts=%{public}s b=%{public}d t=%{public}dms',
                  sKey, decoded !== undefined ? 'cas' : 'cont',
                  fmtParts.length > 0 ? fmtParts.join(',') : '-',
                  capB64.length, elapsed);
              }
              let matched = false;
              for (const f of fmts) {
                if (f.lastModified.length === 0) {
                  continue;
                }
                if (formats.find((vf: StreamVideoFormat) =>
                  vf.itag === f.itag && vf.lastModified === f.lastModified)) {
                  matched = true;
                  break;
                }
              }
              if (!matched && sKey.length > 0 && (sKey === id || sKey.startsWith(id + '.'))) {
                matched = true;
              }
              if (sKey.length > 0) {
                if (matched) {
                  verdict.set(sKey, 1);
                } else if (fmts.length > 0 && verdict.get(sKey) !== 1) {
                  verdict.set(sKey, -1);
                }
              }
              if (decoded === undefined) {
                // continuation：归属命中（梯子或 skey）才可作合成候选；倒序遍历
                // 保留最旧一条（与 captureSabrSeed 的候选选择一致）。
                if (matched && !synthTriedUrls.has(capUrl)) {
                  synthContUrl = capUrl;
                  synthContB64 = capB64;
                }
                continue;
              }
              if (matched) {
                seedUrl = capUrl;
                seedB64 = capB64;
                seedVia = 'ladder';
                break;
              }
              if (sKey.length > 0 && verdict.get(sKey) === 1) {
                seedUrl = capUrl;
                seedB64 = capB64;
                seedVia = 'session';
                break;
              }
              // 零证据（空梯子）或 lmBlind 的未归属 init 才可兜底；倒序遍历保留
              // 最旧一条（最新捕获更可能是预加载/广告）。
              if (fmts.length === 0 || lmBlind) {
                fallbackUrl = capUrl;
                fallbackB64 = capB64;
              }
            }
            // Pattern-B 合成：strict 窗后以归属 cont 合成 init（产出含 cas 可被
            // sabrDecodeSeed 解码）；缺 uconf/ctx 记入已试集合，等下一条归属 cont。
            if (seedUrl.length === 0 && synthContUrl.length > 0 && Date.now() >= strictAt) {
              const contRaw = umpBodyBytes(synthContB64);
              const synthSeed = contRaw !== undefined ? sabrSynthSeedFromCont(contRaw) : undefined;
              const triedUrl = synthContUrl;
              synthContUrl = '';
              synthContB64 = '';
              if (synthSeed !== undefined) {
                seedUrl = triedUrl;
                seedB64 = new util.Base64Helper().encodeToStringSync(synthSeed);
                seedVia = 'synth';
                hilog.info(0x0, 'VideoLink', 'SABR prewarm synth seed id=%{public}s ageMs=%{public}d',
                  id, Date.now() - startedAt);
              } else {
                synthTriedUrls.add(triedUrl);
              }
            }
            // 零证据兜底：strict 窗后且页主内容在播（无贴片）才收，防广告 SSAI
            // init 混入；起播失败由 Watch 回落本页捕获（attempt 2）兜底。
            if (seedUrl.length === 0 && fallbackUrl.length > 0 && Date.now() >= strictAt &&
              mainPlaying) {
              seedUrl = fallbackUrl;
              seedB64 = fallbackB64;
              seedVia = lmBlind ? 'blind' : 'fallback';
              hilog.info(0x0, 'VideoLink',
                'SABR prewarm fallback seed id=%{public}s via=%{public}s ageMs=%{public}d',
                id, seedVia, Date.now() - startedAt);
            }
          }
        }
        if (seedUrl.length > 0 && formatsReady) {
          const uaReply = await Promise.race([
            this.prewarmWeb.runJavaScript('navigator.userAgent'),
            new Promise<string>((resolveFn: (value: string) => void) => {
              setTimeout(() => {
                resolveFn('');
              }, 3000);
            })
          ]).catch(() => '');
          const ua = (uaReply.startsWith('"') ? JSON.parse(uaReply) as string : uaReply).trim();
          const payload: SabrPrewarmSeed = {
            id: id, url: seedUrl, b: seedB64, ua: ua, durMs: durMs,
            formats: formats, at: Date.now()
          };
          const stored = this.appendPrewarmSlot(payload);
          hilog.info(0x0, 'VideoLink',
            'SABR prewarm captured id=%{public}s via=%{public}s stored=%{public}s slotsFree=%{public}d formats=%{public}d durMs=%{public}d ageMs=%{public}d b=%{public}d head=%{public}s tail=%{public}s',
            id, seedVia, `${stored}`, this.prewarmSlotsFree(), formats.length, durMs,
            Date.now() - startedAt, seedB64.length,
            seedB64.slice(0, 24), seedB64.slice(Math.max(0, seedB64.length - 24)));
          this.finishSabrPrewarm(generation, id);
          return;
        }
      } catch (_) {
      }
      await new Promise<void>(resolve => {
        setTimeout(resolve, 500);
      });
    }
    if (generation === this.prewarmGeneration) {
      hilog.info(0x0, 'VideoLink', 'SABR prewarm gave up id=%{public}s', id);
      this.finishSabrPrewarm(generation, id);
    }
  }

  /** 预热收尾：作废轮询代际、记已完成（不重试同 id）、置空导航释放页面与带宽；
   *  600ms 后自动调度下一张未完成卡（槽位未满时），停留 feed 期间连续预热。 */
  private finishSabrPrewarm(generation: number, id: string): void {
    if (generation !== this.prewarmGeneration) {
      return;
    }
    this.prewarmGeneration++;
    this.prewarmId = '';
    this.prewarmDone.add(id);
    try {
      this.prewarmWeb.loadUrl('about:blank');
    } catch (_) {
    }
    setTimeout(() => {
      this.scheduleSabrPrewarm();
    }, 600);
  }

  private async pickChip(label: string): Promise<void> {
    if ((label === this.selectedChip && this.homeSourceKey === this.homeKey) || this.homeRefreshing) {
      return;
    }
    this.homeGeneration++;
    const generation = this.homeGeneration;
    this.stopChipTimer();
    this.resetHomeSource();
    this.requestedChip = label === this.chips[0]?.label ? '' : label;
    this.homeKey = this.requestedChip ? 'topic:' + this.requestedChip : HOME_DEFAULT;
    this.chipAppliedAt = 0;
    this.homeNotice = '';
    this.homeLoading = true;
    try {
      const snapshot = await this.homeCache?.read(this.localizedCacheKey(this.homeKey));
      if (generation !== this.homeGeneration) {
        return;
      }
      if (snapshot?.cards.length) {
        this.showHome(snapshot);
      }
    } catch (_) {
      // Keep the last displayed recommendations if the category has no readable cache.
    }
    if (generation === this.homeGeneration) {
      this.scheduleHome(generation, 0, 0);
    }
  }

  private swipeHomeFeed(offsetX: number, offsetY: number): void {
    if (this.chips.length < 2 || Math.abs(offsetX) < 60 || Math.abs(offsetX) <= Math.abs(offsetY)) {
      return;
    }
    let index = 0;
    for (let i = 0; i < this.chips.length; i++) {
      if (this.chips[i].label === this.selectedChip) {
        index = i;
        break;
      }
    }
    const nextIndex = offsetX < 0
      ? Math.min(this.chips.length - 1, index + 1)
      : Math.max(0, index - 1);
    if (nextIndex === index) {
      return;
    }
    this.pickChip(this.chips[nextIndex].label);
    this.scrollChipsToVisible(nextIndex);
  }

  private scrollChipsToVisible(index: number): void {
    if (index < 0 || index >= this.chips.length) {
      return;
    }
    let leading = 14;
    for (let i = 0; i < index; i++) {
      leading += (this.chipWidths.get(this.chips[i].label) ?? 90) + 7;
    }
    const chipWidth = this.chipWidths.get(this.chips[index].label) ?? 90;
    const target = leading + chipWidth / 2 - this.chipsRowWidth / 2;
    this.chipsScroller.scrollTo({ xOffset: Math.max(0, target), yOffset: 0,
      animation: { duration: 220, curve: Curve.EaseOut } });
  }

  private resetHomeSource(): void {
    this.homeSourceKey = '';
    this.homePaging = false;
    this.retryMore = false;
    this.exhaustedHome = false;
  }

  private recreateHomeWeb(): void {
    this.homeReady = false;
    this.homeDocumentReady = false;
    this.homePrewarmed = false;
    this.homeWeb = new webview.WebviewController();
    this.homeWebRevision++;
    this.homeBooted = true;
  }

  private refreshNativeHome(): void {
    const generation = ++this.homeGeneration;
    this.stopChipTimer();
    this.homeRefreshing = true;
    this.homeNotice = '';
    this.chipAppliedAt = 0;
    // 批5：默认首页下拉走原生 /browse 推进（每次拿未看过的下一批）；
    // 其余场景（选中分类 chip、兜底频道、web 未就绪、空列表、原生在途）沿用隐藏页重读。
    if (this.homeKey === HOME_DEFAULT && !this.requestedChip && !this.homeFallback &&
      this.homeReady && this.homeDocumentReady && this.homeCards.length > 0 && !this.homeNativeFeedBusy) {
      this.refreshHomeViaNative(generation);
      return;
    }
    hilog.info(0, 'HomeFeed',
      'Legacy refresh dispatched gen=%{public}d key=%{public}s chip=%{public}s fallback=%{public}s ready=%{public}s doc=%{public}s cards=%{public}d busy=%{public}s',
      generation, this.homeKey, this.requestedChip, String(this.homeFallback), String(this.homeReady),
      String(this.homeDocumentReady), this.homeCards.length, String(this.homeNativeFeedBusy));
    this.startLegacyHomeRefresh(generation);
  }

  /** 旧刷新链路：重建隐藏首页页 + 轮询读 DOM（原生路径的兜底与冷启动初始加载）。 */
  private startLegacyHomeRefresh(generation: number): void {
    this.resetHomeSource();
    this.homeFallback = false;
    this.recreateHomeWeb();
    this.scheduleHome(generation, 0, 700);
  }

  /** 批5：预热——首页初始加载成功后主动滚动隐藏页一次，提前触发页面自身的
   *  首次续传加载（实测冷启动后第一次下拉时续传尚未完成，会误报"没有新内容"）。
   *  页面续传就位后用户首次下拉即可立即收割。续传元素未就绪时静默重试。 */
  private prewarmHomeFeed(round: number): void {
    if (round >= 5) {
      return;
    }
    this.homeWeb.runJavaScript(ADVANCE_HOME_FEED).then((advanced: string) => {
      hilog.info(0, 'HomeFeed', 'Native prewarm round=%{public}d advanced=%{public}s', round, advanced);
      if (advanced !== 'true') {
        setTimeout(() => this.prewarmHomeFeed(round + 1), 2000);
      }
    }).catch(() => {
      // 预热失败不影响主流程，首次下拉时刷新流程会自行滚动。
    });
  }

  /** 批5：homeWeb 页内滚动收割刷新——驱动隐藏页自身的无限滚动
   *  （ADVANCE_HOME_FEED，与 moreHome 同一已验证机制），READ_HOME_CARDS
   *  读 DOM 收割新出现的卡片置顶。手动 POST /browse continuation 实测
   *  （未登录、带页面原样 INNERTUBE_CONTEXT）持续返回空响应，已放弃；
   *  页面自身 JS 的滚动加载走的内部链路可用。任一环节失败回退
   *  startLegacyHomeRefresh，旧链路保持可用。 */
  private async refreshHomeViaNative(generation: number): Promise<void> {
    this.homeNativeFeedBusy = true;
    hilog.info(0, 'HomeFeed', 'Native refresh start gen=%{public}d', generation);
    try {
      const cacheKey = this.localizedCacheKey(HOME_DEFAULT);
      const previous = await this.homeCache?.read(cacheKey).catch(() => undefined);
      if (generation !== this.homeGeneration) {
        return;
      }
      const seen = new Set<string>();
      for (const card of previous ? previous.cards : this.homeCards) {
        seen.add(card.id);
      }
      const fresh: HomeCard[] = [];
      let advanced = false;
      for (let attempt = 0; attempt < 7 && fresh.length < 6 && generation === this.homeGeneration; attempt++) {
        if (attempt % 3 === 0) {
          const result = await this.homeWeb.runJavaScript(ADVANCE_HOME_FEED).catch(() => 'false');
          if (generation !== this.homeGeneration) {
            return;
          }
          advanced = advanced || result === 'true';
        }
        await new Promise<void>(resolve => { setTimeout(resolve, 650); });
        if (generation !== this.homeGeneration) {
          return;
        }
        const loaded = decodeHomeCards(await this.homeWeb.runJavaScript(READ_HOME_CARDS));
        if (generation !== this.homeGeneration) {
          return;
        }
        for (const card of loaded) {
          if (!seen.has(card.id)) {
            seen.add(card.id);
            fresh.push(card);
          }
        }
        hilog.info(0, 'HomeFeed', 'Native scroll attempt=%{public}d loaded=%{public}d fresh=%{public}d',
          attempt, loaded.length, fresh.length);
      }
      if (generation !== this.homeGeneration) {
        return;
      }
      if (!fresh.length) {
        hilog.warn(0, 'HomeFeed', 'Native refresh finished with no new cards advanced=%{public}s',
          String(advanced));
        this.finishHome(tr('暂时没有新的推荐，请稍后再试。', this.uiLocale));
        return;
      }
      const prior = previous ? previous.cards : this.homeCards;
      const freshIds = new Set<string>(fresh.map((card: HomeCard): string => card.id));
      const snapshot: HomeSnapshot = {
        cards: fresh.concat(prior.filter((card: HomeCard): boolean => !freshIds.has(card.id))).slice(0, 150),
        labels: previous && previous.labels.length > 0 ? previous.labels :
          this.chips.map((chip: FeedChip): string => chip.label),
        officialChannel: previous ? previous.officialChannel : false
      };
      let displayed = snapshot;
      try {
        await this.homeCache?.replace(cacheKey, snapshot);
        displayed = await this.homeCache?.read(cacheKey) ?? snapshot;
      } catch (_) {
        // 缓存不可用时不影响已取到的内容展示。
      }
      if (generation !== this.homeGeneration) {
        return;
      }
      this.homeSourceKey = HOME_DEFAULT;
      this.exhaustedHome = false;
      this.retryMore = false;
      this.showHome(displayed);
      this.finishHome();
      hilog.info(0, 'HomeFeed', 'Native refresh done fresh=%{public}d total=%{public}d',
        fresh.length, displayed.cards.length);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0, 'HomeFeed', 'Native refresh failed: %{public}s; fallback to legacy',
        err.message ?? String(error));
      if (generation === this.homeGeneration) {
        this.startLegacyHomeRefresh(generation);
      }
    } finally {
      this.homeNativeFeedBusy = false;
    }
  }

  private scheduleHome(generation: number, attempt: number, delay: number): void {
    this.stopChipTimer();
    this.chipTimer = setTimeout(() => this.fetchHome(generation, attempt), delay);
  }

  private finishHome(message: string = ''): void {
    this.homeRefreshing = false;
    this.homeLoading = false;
    this.homeNotice = message;
  }

  private async fetchHome(generation: number, attempt: number): Promise<void> {
    if (generation !== this.homeGeneration) {
      return;
    }
    if (attempt > 20) {
      this.finishHome(this.homeCards.length ? tr('暂时无法刷新，已保留本地内容。', this.uiLocale) : tr('暂时无法加载首页。', this.uiLocale));
      return;
    }
    if (!this.homeReady || !this.homeDocumentReady) {
      this.scheduleHome(generation, attempt + 1, 600);
      return;
    }
    try {
      const labels = decodeChips(await this.homeWeb.runJavaScript(READ_CHIPS));
      if (generation !== this.homeGeneration) {
        return;
      }
      const selected = labels.find(item => item.selected)?.label || labels[0]?.label;
      if (attempt >= 6 && labels.length && this.requestedChip &&
        !labels.some(item => item.label === this.requestedChip)) {
        this.requestedChip = '';
        this.homeKey = HOME_DEFAULT;
        this.chipAppliedAt = 0;
      }
      const desired = this.requestedChip || labels[0]?.label;
      const key = this.homeKey;
      if (labels.length && desired && selected !== desired) {
        if (!this.chipAppliedAt || Date.now() - this.chipAppliedAt >= 1400) {
          await this.homeWeb.runJavaScript(selectChipScript(desired));
          if (generation === this.homeGeneration) {
            this.chipAppliedAt = Date.now();
          }
        }
      } else if (!this.chipAppliedAt || Date.now() - this.chipAppliedAt >= 1400) {
        const cards = decodeHomeCards(await this.homeWeb.runJavaScript(READ_HOME_CARDS));
        if (generation !== this.homeGeneration) {
          return;
        }
        if (cards.length && (labels.length > 0 || this.homeFallback || attempt >= 4)) {
          const cacheKey = this.localizedCacheKey(key);
          const previous = this.homeRefreshing ? undefined : await this.homeCache?.read(cacheKey).catch(() => undefined);
          if (generation !== this.homeGeneration) {
            return;
          }
          const seen = new Set(cards.map(card => card.id));
          const snapshot: HomeSnapshot = {
            cards: previous ? cards.concat(previous.cards.filter(card => !seen.has(card.id))) : cards,
            labels: labels.length ? labels.map(item => item.label) : this.chips.map(item => item.label),
            officialChannel: this.homeFallback
          };
          let displayed = snapshot;
          try {
            await this.homeCache?.replace(cacheKey, snapshot);
            displayed = await this.homeCache?.read(cacheKey) ?? snapshot;
          } catch (_) {
            // An unavailable cache must not suppress a successfully loaded page.
          }
          if (generation !== this.homeGeneration) {
            return;
          }
          this.homeSourceKey = key;
          this.showHome(displayed);
          this.finishHome();
          if (key === HOME_DEFAULT && !this.requestedChip && !this.homeFallback && !this.homePrewarmed) {
            this.homePrewarmed = true;
            this.prewarmHomeFeed(0);
          }
          return;
        }
        if (!this.homeFallback && !this.requestedChip && attempt >= 3) {
          const empty = await this.homeWeb.runJavaScript(NO_HOME_RECOMMENDATIONS);
          if (empty === 'true' && generation === this.homeGeneration) {
            this.homeFallback = true;
            this.homeDocumentReady = false;
            this.homeWeb.loadUrl(youtubeLocalizedUrl(YOUTUBE_HOME + PUBLIC_HOME));
          }
        }
      }
    } catch (_) {
      // Keep the last committed SQLite snapshot while the source page or network recovers.
    }
    if (generation === this.homeGeneration) {
      this.scheduleHome(generation, attempt + 1, 600);
    }
  }

  private async moreHome(): Promise<void> {
    if (this.activeTab !== 0 || this.homePaging || this.homeRefreshing || this.homeLoading || this.exhaustedHome ||
      this.homeSourceKey !== this.homeKey || !this.homeCache) {
      return;
    }
    const generation = this.homeGeneration;
    const category = this.homeKey;
    this.homePaging = true;
    this.retryMore = false;
    try {
      const previous = await this.homeCache.read(this.localizedCacheKey(category));
      if (!previous || generation !== this.homeGeneration) {
        return;
      }
      const seen = new Set(previous.cards.map(card => card.id));
      let continuation = false;
      for (let attempt = 0; attempt < 10 && generation === this.homeGeneration; attempt++) {
        if (attempt % 3 === 0) {
          const advanced = await this.homeWeb.runJavaScript(ADVANCE_HOME_FEED);
          continuation = continuation || advanced === 'true';
        }
        await new Promise<void>(resolve => { setTimeout(resolve, 650); });
        if (generation !== this.homeGeneration) {
          return;
        }
        const loaded = decodeHomeCards(await this.homeWeb.runJavaScript(READ_HOME_CARDS));
        if (generation !== this.homeGeneration) {
          return;
        }
        const additional = loaded.filter(card => !seen.has(card.id));
        if (additional.length > 0) {
          const snapshot: HomeSnapshot = {
            cards: previous.cards.concat(additional),
            labels: previous.labels,
            officialChannel: previous.officialChannel
          };
          await this.homeCache.replace(this.localizedCacheKey(category), snapshot);
          const saved = await this.homeCache.read(this.localizedCacheKey(category));
          if (generation === this.homeGeneration && saved) {
            this.showHome(saved);
          }
          return;
        }
      }
      if (generation === this.homeGeneration) {
        this.exhaustedHome = !continuation;
        this.retryMore = continuation;
      }
    } catch (_) {
      if (generation === this.homeGeneration) {
        this.retryMore = true;
      }
    } finally {
      if (generation === this.homeGeneration) {
        this.homePaging = false;
      }
    }
  }

  private openHomeCard(card: HomeCard): void {
    if (card.shorts) {
      this.closeWatch();
      const short: WatchParams = { id: card.id, title: card.title, kids: false, shorts: true };
      this.shortsHistory = [short];
      this.seenShorts = new Set([card.id]);
      this.showShort(short, 0, false);
      this.loadShorts();
      return;
    }
    this.presentWatch({ id: card.id, title: card.title, kids: false, views: card.stats });
  }

  private presentWatch(params: WatchParams): void {
    // 用户已明确想看某视频：记为已预热（不再回头预热已看过的卡）。仅当打开的
    // 正是在途预热目标时才作废预热（本页即将自行捕获，避免同视频双下载）；打开
    // 其它视频不打断——r37 实证全量取消会让首卡预热被反复作废重启、永不完成。
    if (params.id.length > 0) {
      this.prewarmDone.add(params.id);
    }
    if (this.prewarmId.length > 0 && params.id === this.prewarmId) {
      this.cancelSabrPrewarm();
    }
    if (this.watchParams?.id !== params.id || this.watchParams?.localPath !== params.localPath) {
      this.watchAspect = params.shorts ? 9 / 16 : 16 / 9;
      this.watchSystemPip = false;
      this.watchParams = params;
    }
    this.watchMinimized = false;
  }

  private closeWatch(): void {
    const wasShort = this.watchParams?.shorts;
    if (wasShort) {
      this.shortsGeneration++;
      this.shortsAnchor = '';
      this.shortsIndex = -1;
      this.shortsBusy = false;
    }
    this.shortsSlideGeneration++;
    this.shortsSliding = false;
    this.shortsDragOffset = 0;
    this.shortsDragging = false;
    this.pendingShortAutoplay = false;
    this.shortsPast = undefined;
    this.shortsStandby = undefined;
    this.shortReadyId = '';
    this.watchParams = undefined;
    this.watchSystemPip = false;
    this.watchMinimized = false;
    this.watchNavigation.back = () => false;
    if (wasShort && this.activeTab === 1) {
      this.prefetchShorts(this.shortsGeneration);
    }
    // 关播回 feed：延迟调度预热。延迟让可能的紧随导航（如首页点 shorts 卡先
    // closeWatch 再 showShort）先落定，scheduleSabrPrewarm 内部的 watchParams/
    // activeTab 门控届时已能正确让位。
    setTimeout(() => {
      this.scheduleSabrPrewarm();
    }, 600);
  }

  private playerItems(): WatchParams[] {
    if (!this.watchParams) {
      return [];
    }
    const items: WatchParams[] = [this.watchParams];
    if (this.shortsPast && this.shortsPast.id !== this.watchParams.id) {
      items.push(this.shortsPast);
    }
    if (this.shortsStandby && this.shortsStandby.id !== this.watchParams.id &&
      this.shortsStandby.id !== this.shortsPast?.id) {
      items.push(this.shortsStandby);
    }
    return items;
  }

  private watchOffset(id: string): number {
    if (id === this.watchParams?.id) {
      return this.shortsDragOffset;
    }
    return this.shortsDragOffset + (id === this.shortsPast?.id ? -1 : 1) * this.viewportHeight;
  }

  onBackPress(): boolean {
    if (this.watchParams && !this.watchSystemPip && this.watchNavigation.back()) {
      return true;
    }
    if (this.appearanceRoutes.size() > 0) {
      this.appearanceRoutes.pop();
      return true;
    }
    if (this.activeTab !== 0) {
      this.tabs.changeIndex(0);
      return true;
    }
    return false;
  }

  @Builder
  header() {
    Row({ space: 9 }) {
      if (this.activeTab === 0) {
        Row({ space: 7 }) {
          Image($r('app.media.tudoupi_icon'))
            .width(28).height(28).borderRadius(7).objectFit(ImageFit.Cover)
          Image($r('app.media.tudoupi_wordmark'))
            .width(79).height(28).objectFit(ImageFit.Contain).offset({ y: 3 })
        }.alignItems(VerticalAlign.Center)
        .accessibilityText('tudoupi')
      } else {
        Text([tr('首页', this.uiLocale), 'Shorts', tr('订阅', this.uiLocale), tr('我的', this.uiLocale)][this.activeTab])
          .fontSize(19).fontWeight(FontWeight.Bold).fontColor(INK)
      }
      Blank().height('100%')
        .gesture(TapGesture({ count: 2 }).onAction(() => this.scrollHomeToTop()))
    }.width('100%').height(53).padding({ left: 16, right: 16 })
  }

  private openBrowse(path: string, title: string): void {
    if (!isNativeBrowsePath(path)) {
      return;
    }
    if (this.watchParams) {
      this.closeWatch();
    }
    const route = BROWSE_PREFIX + path;
    this.browseTitles.set(route, title);
    this.appearanceRoutes.pushPathByName(route, undefined);
  }

  private openNativeSignIn(): void {
    this.loginWeb = new webview.WebviewController();
    this.appearanceRoutes.pushPathByName(LOGIN_ROUTE, undefined);
  }

  /** 退出登录确认：清空 ArkWeb cookie store（含 accounts.google.com 会话）。 */
  private confirmNativeSignOut(): void {
    this.getUIContext().showAlertDialog({
      title: tr('退出登录', this.uiLocale),
      message: tr('将清除 YouTube 登录 Cookie，需要重新登录。', this.uiLocale),
      primaryButton: {
        value: tr('取消', this.uiLocale),
        action: () => {}
      },
      secondaryButton: {
        value: tr('退出', this.uiLocale),
        fontColor: Color.Red,
        action: () => this.nativeSignOut()
      }
    });
  }

  private async nativeSignOut(): Promise<void> {
    try {
      await webview.WebCookieManager.clearAllCookies();
      this.profileDetails = undefined;
      this.loginRevision++;
      this.appearanceRoutes.pop();
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, 'LoginPage', 'sign out failed: %{public}s', err.message ?? String(error));
    }
  }

  private async readDownloads(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context || this.downloadsLoading) {
      return;
    }
    this.downloadsLoading = true;
    this.downloadsError = false;
    try {
      this.downloads = await new DownloadLibrary(context).list();
    } catch (_) {
      this.downloadsError = true;
    } finally {
      this.downloadsLoading = false;
    }
  }

  private async removeDownload(id: string): Promise<void> {
    this.downloads = this.downloads.filter(video => video.id !== id);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context) {
      await new DownloadLibrary(context).remove(id).catch(() => {});
    }
  }

  private downloadFileName(video: DownloadedVideo): string {
    const clean = video.title.replace(/[\\/:*?"<>|]/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 80);
    return (clean || video.id) + '.mp4';
  }

  private async exportDownload(video: DownloadedVideo): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context) {
      return;
    }
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [this.downloadFileName(video)];
    const uris = await new picker.DocumentViewPicker().save(options).catch(() => [] as string[]);
    if (!uris.length) {
      return;
    }
    let src: fs.File | undefined;
    try {
      src = fs.openSync(video.path, fs.OpenMode.READ_ONLY);
      const dst = fs.openSync(uris[0], fs.OpenMode.READ_WRITE);
      try {
        fs.copyFileSync(src.fd, dst.fd);
      } finally {
        fs.closeSync(dst);
      }
      this.getUIContext().getPromptAction().showToast({ message: tr('已保存到下载文件夹', this.uiLocale) });
    } catch (_) {
      this.toast(tr('保存失败', this.uiLocale));
    } finally {
      if (src) {
        try {
          fs.closeSync(src);
        } catch (_) {
        }
      }
    }
  }

  private async readHistory(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context || this.historyLoading) {
      return;
    }
    this.historyLoading = true;
    this.historyError = false;
    try {
      this.watchHistory = await new WatchHistory(context).list();
    } catch (_) {
      this.historyError = true;
    } finally {
      this.historyLoading = false;
    }
  }

  private async removeHistory(id: string): Promise<void> {
    this.watchHistory = this.watchHistory.filter(video => video.id !== id);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context) {
      await new WatchHistory(context).remove(id).catch(() => {});
    }
  }

  private historyClock(seconds: number): string {
    const whole = Math.max(0, Math.floor(seconds));
    const minutes = Math.floor(whole / 60);
    const remainder = (whole % 60).toString().padStart(2, '0');
    return minutes < 60 ? minutes.toString() + ':' + remainder :
      Math.floor(minutes / 60).toString() + ':' + (minutes % 60).toString().padStart(2, '0') + ':' + remainder;
  }

  @Builder
  historyList() {
    Scroll() {
      Column({ space: 10 }) {
        if (this.historyLoading) {
          LoadingProgress().width(28).height(28).color(this.accent)
        } else if (this.historyError) {
          Button(tr('历史记录加载失败，重试', this.uiLocale)).onClick(() => this.readHistory())
        } else if (!this.watchHistory.length) {
          Text(tr('暂无观看记录', this.uiLocale)).fontSize(15).fontColor(MUTED)
        }
        ForEach(this.watchHistory, (video: WatchedVideo) => {
          Row({ space: 12 }) {
            Stack() {
              Image('https://i.ytimg.com/vi/' + video.id + '/mqdefault.jpg')
                .width(118).height(66).borderRadius(11).objectFit(ImageFit.Cover)
              if (video.duration > 0) {
                Text(this.historyClock(video.duration)).fontSize(10).fontColor(SURFACE)
                  .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                  .backgroundColor('#CC000000').borderRadius(4)
                  .position({ x: '62%', y: '68%' })
              }
            }.alignContent(Alignment.Start)
            Column({ space: 4 }) {
              Text(video.title).fontSize(14).fontWeight(FontWeight.Medium).fontColor(INK)
                .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              if (video.channel) {
                Text(video.channel).fontSize(12).fontColor(MUTED).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              if (video.duration > 0 && video.position > 0 && video.position < video.duration) {
                Progress({ value: video.position, total: video.duration })
                  .width('100%').height(3).color(this.accent)
                  .backgroundColor($r('app.color.page_rule'))
                Text(tr('看到 ', this.uiLocale) + this.historyClock(video.position))
                  .fontSize(11).fontColor(MUTED)
              }
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
              SymbolGlyph($r('sys.symbol.trash')).fontSize(17).fontColor([MUTED])
            }.width(34).height(34).backgroundColor(Color.Transparent)
              .accessibilityText(tr('删除这条记录', this.uiLocale))
              .onClick(() => this.removeHistory(video.id))
          }.width('100%').padding(12).borderRadius(14).backgroundColor(LIGHT)
            .alignItems(VerticalAlign.Center)
            .onClick(() => this.presentWatch({ id: video.id, title: video.title, kids: false }))
        }, (video: WatchedVideo) => video.id + video.position.toString() + video.watchedAt.toString())
      }.width('100%').padding(16).alignItems(HorizontalAlign.Start)
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  downloadSwipeAction(label: string, bg: ResourceColor, run: () => void) {
    Button({ type: ButtonType.Normal }) {
      Text(label).fontSize(13).fontColor(Color.White).maxLines(2).textAlign(TextAlign.Center)
    }
    .width(88)
    .height('100%')
    .borderRadius(14)
    .backgroundColor(bg)
    .onClick(() => {
      this.downloadScroller.closeAllSwipeActions();
      run();
    })
  }

  @Builder
  downloadSwipeActions(video: DownloadedVideo) {
    Row({ space: 8 }) {
      this.downloadSwipeAction(tr('保存到下载文件夹', this.uiLocale), this.accent,
        (): void => { this.exportDownload(video) })
      this.downloadSwipeAction(tr('删除', this.uiLocale), '#E5484D',
        (): void => { this.removeDownload(video.id) })
    }.height('100%')
  }

  @Builder
  downloadList() {
    List({ space: 10, scroller: this.downloadScroller }) {
      if (this.downloadsLoading) {
        ListItem() {
          LoadingProgress().width(28).height(28).color(this.accent)
        }
      } else if (this.downloadsError) {
        ListItem() {
          Button(tr('下载列表加载失败，重试', this.uiLocale)).onClick(() => this.readDownloads())
        }
      } else if (!this.downloads.length) {
        ListItem() {
          Text(tr('暂无下载', this.uiLocale)).fontSize(15).fontColor(MUTED)
        }
      }
      ForEach(this.downloads, (video: DownloadedVideo) => {
        ListItem() {
          Row({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.play_round_triangle')).fontSize(25).fontColor([this.accent])
            Column({ space: 4 }) {
              Text(video.title).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
                .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              if (video.channel) {
                Text(video.channel).fontSize(12).fontColor(MUTED).maxLines(1)
              }
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(13).fontColor([MUTED])
          }.width('100%').padding(14).borderRadius(14).backgroundColor(LIGHT)
            .alignItems(VerticalAlign.Center)
            .onClick(() => this.presentWatch({ id: video.id, title: video.title, kids: false,
              localPath: video.path, localDuration: video.duration, localChannel: video.channel }))
        }.swipeAction({
          end: (): void => { this.downloadSwipeActions(video) },
          edgeEffect: SwipeEdgeEffect.None
        })
      }, (video: DownloadedVideo) => video.id)
    }.width('100%').height('100%').padding(16).edgeEffect(EdgeEffect.None)
  }

  private async checkNativeSignIn(): Promise<void> {
    try {
      const result = await this.loginWeb.runJavaScript('location.hostname.endsWith("youtube.com") && window.ytcfg?.get?.("LOGGED_IN") === true');
      const paths = this.appearanceRoutes.getAllPathName();
      if (result === 'true' && paths[paths.length - 1] === LOGIN_ROUTE) {
        await webview.WebCookieManager.saveCookieAsync();
        this.loginRevision++;
        this.appearanceRoutes.pop();
      }
    } catch (_) {
      // The official account page may still be navigating.
    }
  }

  private copyAboutText(text: string): void {
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      this.getUIContext().getPromptAction().showToast({ message: tr('已复制', this.uiLocale) });
    }).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: tr('复制失败', this.uiLocale) });
    });
  }

  private openAboutLink(url: string): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const want: Want = { action: 'ohos.want.action.viewData', uri: url };
    context.startAbility(want).catch(() => {
      this.getUIContext().getPromptAction().showToast({ message: tr('无法打开链接。', this.uiLocale) });
    });
  }

  @Builder
  aboutInfoRow(label: string, detail: string, onTap: () => void) {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row() {
        Text(tr(label, this.uiLocale)).fontSize(15).fontColor(INK).layoutWeight(1).maxLines(1)
        Text(detail).fontSize(13).fontColor(MUTED).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '55%' })
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([$r('app.color.settings_chevron')])
      }.width('100%').padding({ left: 16, right: 14 })
    }.width('100%').height(48).padding(0).backgroundColor(Color.Transparent)
      .accessibilityText(tr(label, this.uiLocale)).onClick(() => onTap())
  }

  @Builder
  aboutProjectRow(project: OpenSourceProject) {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 12 }) {
        SymbolGlyph(project.symbol).fontSize(24).fontColor([this.accent])
        Column({ space: 3 }) {
          Text(project.name).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK).maxLines(1)
          Text(project.author).fontSize(12).fontColor(MUTED).maxLines(1)
          Text(tr(project.desc, this.uiLocale)).fontSize(12).fontColor(MUTED).lineHeight(17).maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([$r('app.color.settings_chevron')])
      }.width('100%').alignItems(VerticalAlign.Center).padding({ left: 16, right: 14, top: 12, bottom: 12 })
    }.width('100%').padding(0).backgroundColor(Color.Transparent)
      .accessibilityText(project.name).onClick(() => this.openAboutLink(project.url))
  }

  @Builder
  appearanceDestination(name: string) {
    if (name === SEARCH_ROUTE) {
      NavDestination() {
        SearchPage({ onVideo: card => this.openHomeCard(card), onBrowse: (path, title) => this.openBrowse(path, title) })
      }.title(tr('搜索', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === DOWNLOADS_ROUTE) {
      NavDestination() {
        this.downloadList()
      }.title(tr('下载', this.uiLocale)).backgroundColor($r('app.color.page_surface')).onShown(() => this.readDownloads())
    } else if (name === HISTORY_ROUTE) {
      NavDestination() {
        this.historyList()
      }.title(tr('历史记录', this.uiLocale)).backgroundColor($r('app.color.page_surface')).onShown(() => this.readHistory())
    } else if (name.startsWith(BROWSE_PREFIX)) {
      NavDestination() {
        NativeBrowsePage({
          path: name.slice(BROWSE_PREFIX.length),
          section: 'detail',
          onVideo: card => this.openHomeCard(card),
          onBrowse: (path, title) => this.openBrowse(path, title),
          onSignIn: () => this.openNativeSignIn()
        })
      }.title(this.browseTitles.get(name) ?? tr('频道', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === LOGIN_ROUTE) {
      NavDestination() {
        Web({ src: LOGIN_URL,
          controller: this.loginWeb })
          .javaScriptAccess(true).domStorageAccess(true).fileAccess(false)
          .onConsole((event: OnConsoleEvent): boolean => {
            hilog.info(0x0, 'LoginPage', '%{public}s',
              `[${event.message.getMessageLevel()}] ${event.message.getMessage()} @ ${event.message.getSourceId()}:${event.message.getLineNumber()}`);
            return false;
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            hilog.error(0x0, 'LoginPage', '%{public}s',
              `load ${event.request.getRequestUrl()} failed: ${event.error.getErrorCode()} ${event.error.getErrorInfo()}`);
          })
          .onPageEnd(() => this.checkNativeSignIn())
          .width('100%').height('100%')
      }.title(tr('登录', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === PROFILE_ROUTE) {
      NavDestination() {
        Column({ space: 12 }) {
          if (this.profileDetails?.avatar) {
            Image(this.profileDetails.avatar).width(72).height(72).borderRadius(36).objectFit(ImageFit.Cover)
          }
          Text(this.profileDetails?.title || tr('账号', this.uiLocale)).fontSize(21).fontWeight(FontWeight.Bold).fontColor(INK)
          if (this.profileDetails?.subtitle) {
            Text(this.profileDetails.subtitle).fontSize(14).fontColor(MUTED)
          }
          if (this.profileDetails?.signedIn) {
            Button(tr('重新登录', this.uiLocale)).onClick(() => this.openNativeSignIn())
          } else {
            Button(tr('登录', this.uiLocale)).onClick(() => this.openNativeSignIn())
          }
          Button(tr('退出登录', this.uiLocale), { type: ButtonType.Normal }).backgroundColor(Color.Transparent)
            .fontColor($r('app.color.settings_chevron')).onClick(() => this.confirmNativeSignOut())
        }.width('100%').padding(20).alignItems(HorizontalAlign.Start)
      }.title(tr('个人详情', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === LOCALE_ROUTE) {
      NavDestination() {
        Scroll() {
          Column({ space: 10 }) {
            Text(tr('界面语言', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK)
            ForEach(UI_LANGUAGES, (option: SettingChoice) => {
              SettingChoiceButton({
                label: option.label, selected: this.interfaceLanguage === option.value,
                onSelect: () => this.chooseInterfaceLanguage(option.value)
              })
            }, (option: SettingChoice) => option.value)
            Text(tr('内容语言', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 12 })
            ForEach(CONTENT_LANGUAGES, (choice: SettingChoice) => {
              SettingChoiceButton({
                label: choice.label, selected: this.contentLanguage === choice.value,
                onSelect: () => this.chooseLocale(true, choice.value)
              })
            }, (choice: SettingChoice) => choice.value)
            Text(tr('内容地区', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 12 })
            ForEach(CONTENT_REGIONS, (choice: SettingChoice) => {
              SettingChoiceButton({
                label: choice.label, selected: this.contentRegion === choice.value,
                onSelect: () => this.chooseLocale(false, choice.value)
              })
            }, (choice: SettingChoice) => choice.value)
            if (this.settingsMessage) {
              Text(this.settingsMessage).fontColor(MUTED).fontSize(12)
            }
          }.width('100%').constraintSize({ maxWidth: 560 }).alignItems(HorizontalAlign.Start).padding(18)
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      }.title(tr('语言与地区', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === PLAYBACK_ROUTE) {
      NavDestination() {
        Scroll() {
          Column({ space: 10 }) {
            Text(tr('默认清晰度', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK)
            ForEach(QUALITY_CHOICES, (choice: SettingChoice) => {
              SettingChoiceButton({
                label: tr(choice.label, this.uiLocale), selected: this.quality === choice.value,
                onSelect: () => {
                  this.quality = choice.value;
                  this.storeSetting('quality', choice.value);
                }
              })
            }, (choice: SettingChoice) => choice.value)
            Text(tr('实际清晰度取决于片源与网络。', this.uiLocale)).fontSize(13).fontColor(MUTED)
            Row({ space: 10 }) {
              Column({ space: 4 }) {
                Text(tr('断点续播', this.uiLocale)).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
                Text(tr('再次打开同一条视频时，从上次的进度继续。', this.uiLocale)).fontSize(13).fontColor(MUTED)
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.resumeEnabled }).selectedColor(this.accent)
                .accessibilityText(tr('断点续播', this.uiLocale)).onChange((enabled: boolean) => {
                  this.resumeEnabled = enabled;
                  this.storeSetting('resumeEnabled', enabled);
                })
            }.width('100%').padding(12).backgroundColor(LIGHT).borderRadius(15).margin({ top: 10 })
            Row({ space: 10 }) {
              Column({ space: 4 }) {
                Text(tr('硬件解码', this.uiLocale)).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
                if (this.hwdecEnabled) {
                  Text(tr('已开启：仅显示并播放支持硬件解码的画质', this.uiLocale) +
                    (this.hwCapSummary ? '（' + this.hwCapSummary + '）' : '')).fontSize(13).fontColor(MUTED)
                } else {
                  Text(tr('自动模式：优先硬件解码，不支持时走软解，并显示 VP9/AV1 等全部高画质。', this.uiLocale))
                    .fontSize(13).fontColor(MUTED)
                }
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.hwdecEnabled }).selectedColor(this.accent)
                .accessibilityText(tr('硬件解码', this.uiLocale)).onChange((enabled: boolean) => {
                  this.hwdecEnabled = enabled;
                  this.storeSetting('hwdecEnabled', enabled);
                })
            }.width('100%').padding(12).backgroundColor(LIGHT).borderRadius(15)
            Text(tr('登录态用于播放', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold)
              .fontColor(INK).margin({ top: 10 })
            Text(tr('秒开速度 vs 绕过风控', this.uiLocale)).fontSize(13).fontColor(MUTED)
            SettingChoiceButton({
              label: '关闭：匿名直连秒开，偶遇风控拦截', selected: !this.loginPlayback,
              onSelect: () => {
                this.loginPlayback = false;
                this.storeSetting('loginPlayback', false);
              }
            })
            SettingChoiceButton({
              label: '开启：可看受限视频，非会员约等5秒', selected: this.loginPlayback,
              onSelect: () => {
                this.loginPlayback = true;
                this.storeSetting('loginPlayback', true);
              }
            })
            if (this.settingsMessage) {
              Text(this.settingsMessage).fontColor(MUTED).fontSize(12)
            }
          }.width('100%').constraintSize({ maxWidth: 560 }).alignItems(HorizontalAlign.Start).padding(18)
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      }.title(tr('播放设置', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === NETWORK_ROUTE) {
      NavDestination() {
        Scroll() {
          Column({ space: 10 }) {
            Row({ space: 10 }) {
              Column({ space: 4 }) {
                Text(tr('使用代理', this.uiLocale)).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
                Text(tr('应用流量将通过指定的代理服务器转发。', this.uiLocale)).fontSize(13).fontColor(MUTED)
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.proxyEnabled }).selectedColor(this.accent)
                .accessibilityText(tr('使用代理', this.uiLocale)).onChange((enabled: boolean) => {
                  this.proxyEnabled = enabled;
                  this.persistProxy();
                })
            }.width('100%').padding(12).backgroundColor(LIGHT).borderRadius(15)
            Row({ space: 10 }) {
              Column({ space: 4 }) {
                Text(tr('代理不可用时自动直连', this.uiLocale)).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
                Text(tr('开启后代理连接失败时自动改为直连继续访问；关闭时代理失败将阻止联网。', this.uiLocale))
                  .fontSize(13).fontColor(MUTED)
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.proxyFallbackDirect }).selectedColor(this.accent)
                .accessibilityText(tr('代理不可用时自动直连', this.uiLocale)).onChange((enabled: boolean) => {
                  this.proxyFallbackDirect = enabled;
                  this.persistProxy();
                })
            }.width('100%').padding(12).backgroundColor(LIGHT).borderRadius(15)
            Row() {
              Text(tr('代理状态', this.uiLocale)).fontSize(14).fontColor(INK).layoutWeight(1)
              Text(this.proxyStatusText()).fontSize(13).fontColor(MUTED).maxLines(2)
                .textAlign(TextAlign.End)
            }.width('100%').padding(12).backgroundColor(LIGHT).borderRadius(15)
            Text(tr('代理类型', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 8 })
            Row({ space: 9 }) {
              ForEach(['http', 'socks5'], (kind: string) => {
                Button(kind === 'http' ? 'HTTP' : 'SOCKS5', { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
                  .height(44).layoutWeight(1).fontSize(14)
                  .fontWeight(this.proxyKind === kind ? FontWeight.Bold : FontWeight.Medium)
                  .fontColor(this.proxyKind === kind ? SURFACE : INK)
                  .backgroundColor(this.proxyKind === kind ? this.accent : LIGHT)
                  .accessibilityText((kind === 'http' ? 'HTTP' : 'SOCKS5') +
                    (this.proxyKind === kind ? tr('，已选中', this.uiLocale) : ''))
                  .onClick(() => {
                    if (this.proxyKind !== kind) {
                      this.proxyKind = kind;
                      this.persistProxy();
                    }
                  })
              }, (kind: string) => kind + this.proxyKind)
            }.width('100%')
            Text(tr('代理服务器', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 8 })
            TextInput({ text: this.proxyHost, placeholder: '127.0.0.1' })
              .height(46).fontSize(15).fontColor(INK).backgroundColor(LIGHT).borderRadius(15)
              .padding({ left: 14, right: 14 })
              .onChange((value: string) => {
                this.proxyHost = value.trim();
                this.resetProxyLatency();
              })
              .onSubmit(() => this.persistProxy())
            TextInput({ text: this.proxyPort, placeholder: '7890' })
              .height(46).fontSize(15).fontColor(INK).backgroundColor(LIGHT).borderRadius(15)
              .padding({ left: 14, right: 14 }).type(InputType.Number)
              .onChange((value: string) => {
                const port = parseInt(value, 10);
                this.proxyPort = Number.isFinite(port) && port > 0
                  ? `${Math.min(65535, port)}` : value.replace(/[^0-9]/g, '');
                this.resetProxyLatency();
              })
              .onSubmit(() => this.persistProxy())
            Text(tr('示例：HTTP 或 SOCKS5 代理的地址与端口，如 127.0.0.1:7890。', this.uiLocale))
              .fontSize(12).fontColor(MUTED)
            Text(tr('用户名（可选）', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 8 })
            TextInput({ text: this.proxyUser, placeholder: tr('用户名', this.uiLocale) })
              .height(46).fontSize(15).fontColor(INK).backgroundColor(LIGHT).borderRadius(15)
              .padding({ left: 14, right: 14 })
              .onChange((value: string) => {
                this.proxyUser = value;
                this.resetProxyLatency();
              })
              .onSubmit(() => this.persistProxy())
            Text(tr('密码（可选）', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 8 })
            TextInput({ text: this.proxyPass, placeholder: tr('密码', this.uiLocale) })
              .height(46).fontSize(15).fontColor(INK).backgroundColor(LIGHT).borderRadius(15)
              .padding({ left: 14, right: 14 }).type(InputType.Password)
              .onChange((value: string) => {
                this.proxyPass = value;
                this.resetProxyLatency();
              })
              .onSubmit(() => this.persistProxy())
            Button(this.proxyButtonText(),
              { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
              .width('100%').height(46).fontSize(15)
              .backgroundColor(this.proxyButtonBgColor()).fontColor(this.proxyButtonTextColor())
              .enabled(!this.proxyTesting)
              .onClick(() => this.runProxyTest())
              .margin({ top: 10 })
            if (this.settingsMessage) {
              Text(this.settingsMessage).fontColor(MUTED).fontSize(12)
            }
          }.width('100%').constraintSize({ maxWidth: 560 }).alignItems(HorizontalAlign.Start)
            .padding({ left: 18, right: 18, top: 14, bottom: 28 })
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      }.title(tr('网络', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
        .onShown(() => NetworkProxyConfig.publishStatus())
    } else if (name === SUBTITLE_LLM_ROUTE) {
      NavDestination() {
        Scroll() {
          Column({ space: 10 }) {
            Text(tr('字幕和评论的自动翻译优先使用下方 OpenAI 兼容端点（自备 API 密钥）；未配置或失败时回退免费翻译服务（出口 IP 被 Google 风控时建议配置本端点）。', this.uiLocale))
              .fontSize(13).fontColor(MUTED).width('100%')
            Row({ space: 10 }) {
              Column({ space: 4 }) {
                Text(tr('自动翻译', this.uiLocale)).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
                Text(tr('开启后自动翻译视频标题与评论区；关闭后显示原文，可点击“翻译”手动翻译。', this.uiLocale)).fontSize(13).fontColor(MUTED)
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.autoTranslate }).selectedColor(this.accent)
                .accessibilityText(tr('自动翻译', this.uiLocale)).onChange((enabled: boolean) => {
                  this.autoTranslate = enabled;
                })
            }.width('100%').padding(12).backgroundColor(LIGHT).borderRadius(15).margin({ top: 10 })
            Text(tr('接口地址（Base URL）', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold)
              .fontColor(INK).margin({ top: 8 })
            TextInput({ text: this.llmBaseUrl, placeholder: 'https://api.siliconflow.cn' })
              .height(46).fontSize(15).fontColor(INK).backgroundColor(LIGHT).borderRadius(15)
              .padding({ left: 14, right: 14 })
              .onChange((value: string) => {
                this.llmBaseUrl = value.trim();
                this.llmMessage = '';
              })
              .onSubmit(() => this.persistSubtitleLlm())
            Text(tr('示例：硅基流动填 https://api.siliconflow.cn（带不带 /v1 均可）；DeepSeek 填 https://api.deepseek.com。', this.uiLocale))
              .fontSize(12).fontColor(MUTED)
            Text(tr('模型', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 8 })
            TextInput({ text: this.llmModel, placeholder: 'THUDM/GLM-4-9B-0414' })
              .height(46).fontSize(15).fontColor(INK).backgroundColor(LIGHT).borderRadius(15)
              .padding({ left: 14, right: 14 })
              .onChange((value: string) => {
                this.llmModel = value.trim();
                this.llmMessage = '';
              })
              .onSubmit(() => this.persistSubtitleLlm())
            Text(tr('API 密钥', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 8 })
            TextInput({ text: this.llmApiKey, placeholder: 'sk-…' })
              .height(46).fontSize(15).fontColor(INK).backgroundColor(LIGHT).borderRadius(15)
              .padding({ left: 14, right: 14 }).type(InputType.Password)
              .onChange((value: string) => {
                this.llmApiKey = value.trim();
                this.llmMessage = '';
              })
              .onSubmit(() => this.persistSubtitleLlm())
            Button(tr('保存', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
              .width('100%').height(46).fontSize(15).backgroundColor(LIGHT).fontColor(INK)
              .onClick(() => {
                this.persistSubtitleLlm();
                this.llmMessage = tr('已保存', this.uiLocale);
              })
              .margin({ top: 10 })
            Button(this.llmTesting ? tr('正在测试…', this.uiLocale) : tr('测试连接', this.uiLocale),
              { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
              .width('100%').height(46).fontSize(15).backgroundColor(this.accent).fontColor(SURFACE)
              .enabled(!this.llmTesting)
              .onClick(() => this.runLlmTest())
            if (this.llmMessage) {
              Text(this.llmMessage).fontSize(13).fontColor(MUTED).width('100%')
            }
          }.width('100%').constraintSize({ maxWidth: 560 }).alignItems(HorizontalAlign.Start)
            .padding({ left: 18, right: 18, top: 14, bottom: 28 })
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      }.title(tr('AI 翻译', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === APPEARANCE_ROUTE) {
      NavDestination() {
        Scroll() {
          Column({ space: 13 }) {
            Text(tr('外观模式', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK)
            ForEach(COLOR_MODES, (option: SettingChoice) => {
              SettingChoiceButton({
                label: option.label, selected: this.colorMode === option.value,
                onSelect: () => this.chooseColorMode(option.value)
              })
            }, (option: SettingChoice) => option.value)
            Text(tr('主题色', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK)
            ForEach([0, 2, 4, 6, 8, 10, 12], (offset: number) => {
              Row({ space: 10 }) {
                this.accentButton(ACCENTS[offset])
                this.accentButton(ACCENTS[offset + 1])
              }.width('100%')
            }, (offset: number) => offset.toString())

            Text(tr('底栏高度', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold).fontColor(INK).margin({ top: 9 })
            Row({ space: 9 }) {
              ForEach(TAB_HEIGHTS, (height: number) => {
                Button(height.toString() + ' vp', { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
                  .height(44).layoutWeight(1).fontSize(14)
                  .fontWeight(this.tabHeight === height ? FontWeight.Bold : FontWeight.Medium)
                  .fontColor(this.tabHeight === height ? SURFACE : INK)
                  .backgroundColor(this.tabHeight === height ? this.accent : LIGHT)
                  .accessibilityText(height.toString() + ' vp' + (this.tabHeight === height ? tr('，已选中', this.uiLocale) : ''))
                  .onClick(() => this.chooseTabHeight(height))
              }, (height: number) => height.toString())
            }.width('100%')
            if (this.appearanceMessage) {
              Text(this.appearanceMessage).fontColor(MUTED).fontSize(12)
            }
          }.width('100%').constraintSize({ maxWidth: 560 }).alignItems(HorizontalAlign.Start)
            .padding({ left: 18, right: 18, top: 14, bottom: 28 })
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      }.title(tr('外观', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === ABOUT_ROUTE) {
      NavDestination() {
        Scroll() {
          Column() {
            Column({ space: 12 }) {
              Image($r('app.media.tudoupi_icon')).width(76).height(76).borderRadius(18)
                .objectFit(ImageFit.Cover).shadow({ radius: 12, color: '#22000000', offsetY: 4 })
              Column({ space: 4 }) {
                Text(tr('土豆皮', this.uiLocale)).fontSize(23).fontWeight(FontWeight.Bold).fontColor(INK)
                Text('Tudoupi v' + this.appVersion).fontSize(13).fontColor(MUTED)
              }
              Text(tr('为 HarmonyOS 打造的开源第三方视频客户端。', this.uiLocale))
                .fontSize(13).fontColor(MUTED).textAlign(TextAlign.Center).lineHeight(20)
            }.width('100%').alignItems(HorizontalAlign.Center).padding({ top: 20, bottom: 18 })

            Column() {
              this.aboutInfoRow('包名', 'com.cex.tudoupi', () => this.copyAboutText('com.cex.tudoupi'))
              Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 16, right: 14 })
              this.aboutInfoRow('GitHub 仓库', 'mychinaboy/Tudoupi', () => this.openAboutLink(GITHUB_REPO_URL))
            }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
              .border({ width: 0.5, color: $r('app.color.settings_group_edge') })

            Text(tr('参考的项目信息', this.uiLocale)).fontSize(13).fontColor(MUTED)
              .width('100%').padding({ left: 12, top: 14 })
            Column() {
              this.aboutInfoRow('开源项目', 'YourPipe / Qtube',
                () => this.appearanceRoutes.pushPathByName(OSS_ROUTE, undefined))
            }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
              .border({ width: 0.5, color: $r('app.color.settings_group_edge') })

            Text(tr('鸣谢', this.uiLocale)).fontSize(13).fontColor(MUTED)
              .width('100%').padding({ left: 12, top: 14 })
            Column() {
              this.aboutInfoRow('TG大佬', '性感小裤衩', () => this.copyAboutText('性感小裤衩'))
            }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
              .border({ width: 0.5, color: $r('app.color.settings_group_edge') })

            Column({ space: 3 }) {
              Text('Tudoupi v' + this.appVersion + ' · GPL-3.0').fontSize(11).fontColor(MUTED)
              Text('© 2026 Tudoupi').fontSize(11).fontColor(MUTED)
            }.width('100%').padding({ top: 18, bottom: 30 }).alignItems(HorizontalAlign.Center)
          }.width('100%').constraintSize({ maxWidth: 560 }).padding({ left: 16, right: 16 })
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      }.title(tr('关于', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === OSS_ROUTE) {
      NavDestination() {
        Scroll() {
          Column() {
            Column() {
              ForEach(OPEN_SOURCE_PROJECTS, (project: OpenSourceProject, index: number) => {
                this.aboutProjectRow(project)
                if (index < OPEN_SOURCE_PROJECTS.length - 1) {
                  Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 16, right: 14 })
                }
              }, (project: OpenSourceProject) => project.name)
            }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
              .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
            Text(tr('点击可打开项目主页', this.uiLocale)).fontSize(11).fontColor(MUTED)
              .width('100%').textAlign(TextAlign.Center).padding({ top: 12, bottom: 8 })
          }.width('100%').constraintSize({ maxWidth: 560 }).padding({ left: 16, right: 16, top: 12 })
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
      }.title(tr('开源项目', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
    } else if (name === LOGS_ROUTE) {
      NavDestination() {
        this.logsPanel()
      }.title(tr('诊断日志', this.uiLocale)).backgroundColor($r('app.color.page_surface'))
        .onShown(() => this.loadDiagnosticLogs())
    }
  }

  @Builder
  settingsBadge(icon: Resource, color: ResourceColor) {
    Stack() {
      Image(icon).width('100%').height('100%').objectFit(ImageFit.Contain)
    }.width(31).height(31).backgroundColor(color).borderRadius(16).accessibilityLevel('no-hide-descendants')
  }

  @Builder
  mineSettingRow(title: string, detail: string, icon: Resource, color: ResourceColor, destination: string) {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 10 }) {
        this.settingsBadge(icon, color)
        Text(tr(title, this.uiLocale)).fontSize(15).fontColor(INK).layoutWeight(1).maxLines(1)
        Text(tr(detail, this.uiLocale)).fontSize(13).fontColor(MUTED).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '42%' })
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([$r('app.color.settings_chevron')])
      }.width('100%').padding({ left: 12, right: 14 })
    }.width('100%').height(49).padding(0).backgroundColor(Color.Transparent)
      .accessibilityText(tr(title, this.uiLocale)).onClick(() => this.appearanceRoutes.pushPathByName(destination, undefined))
  }

  @Builder
  mineLocalRow(title: string, symbol: Resource, destination: string) {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 10 }) {
        Stack() {
          SymbolGlyph(symbol).fontSize(26).fontColor([Color.White])
        }.width(31).height(31).backgroundColor(this.accent).borderRadius(16)
        Text(tr(title, this.uiLocale)).fontSize(15).fontColor(INK).layoutWeight(1).maxLines(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([$r('app.color.settings_chevron')])
      }.width('100%').padding({ left: 12, right: 14 })
    }.width('100%').height(49).padding(0).backgroundColor(Color.Transparent)
      .accessibilityText(tr(title, this.uiLocale)).onClick(() => this.appearanceRoutes.pushPathByName(destination, undefined))
  }

  @Builder
  mineBrowseRow(title: string, symbol: Resource, path: string) {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 10 }) {
        Stack() {
          SymbolGlyph(symbol).fontSize(26).fontColor([Color.White])
        }.width(31).height(31).backgroundColor(this.accent).borderRadius(16)
        Text(tr(title, this.uiLocale)).fontSize(15).fontColor(INK).layoutWeight(1).maxLines(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([$r('app.color.settings_chevron')])
      }.width('100%').padding({ left: 12, right: 14 })
    }.width('100%').height(49).padding(0).backgroundColor(Color.Transparent)
      .accessibilityText(tr(title, this.uiLocale))
      .onClick(() => this.openBrowse(path, tr(title, this.uiLocale)))
  }

  @Builder
  mineActionRow(title: string, symbol: Resource, action: () => void) {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 10 }) {
        Stack() {
          SymbolGlyph(symbol).fontSize(26).fontColor([Color.White])
        }.width(31).height(31).backgroundColor(this.accent).borderRadius(16)
        Text(tr(title, this.uiLocale)).fontSize(15).fontColor(INK).layoutWeight(1).maxLines(1)
      }.width('100%').padding({ left: 12, right: 14 })
    }.width('100%').height(49).padding(0).backgroundColor(Color.Transparent)
      .accessibilityText(tr(title, this.uiLocale)).onClick(action)
  }

  private onAutoTranslateSettingChanged(): void {
    this.storeSetting('autoTranslate', this.autoTranslate);
  }

  /** 日志记录开关：开启立即落盘，关闭停止并自动导出本次会话。 */
  private setLogRecording(enabled: boolean): void {
    if (enabled === this.logRecording) {
      return;
    }
    this.logRecording = enabled;
    this.storeSetting('logRecording', enabled);
    if (enabled) {
      startAppHilogRecording();
      this.toast(tr('开始记录日志', this.uiLocale));
    } else {
      stopAppHilogRecording();
      this.toast(tr('已停止记录', this.uiLocale));
      this.exportDiagnosticLogs();
    }
  }

  private async loadDiagnosticLogs(): Promise<void> {
    const text = readAppHilog();
    const lines = text.length > 0 ? text.split('\n').filter((line: string) => line.length > 0) : [];
    const faults = await readSelfFaultLogs();
    for (const fault of faults) {
      lines.push(fault.summaryLine);
    }
    this.rawLogLines = lines;
    this.applyLogFilter();
  }

  private applyLogFilter(): void {
    const keyword = this.logKeyword.trim().toLowerCase();
    const matched: string[] = [];
    for (const line of this.rawLogLines) {
      if (this.logLevel === 'warn' && !line.includes(' W/')) {
        continue;
      }
      if (this.logLevel === 'error' && !line.includes(' E/')) {
        continue;
      }
      if (keyword.length > 0 && !line.toLowerCase().includes(keyword)) {
        continue;
      }
      matched.push(line);
    }
    const capped = matched.length > 3000 ? matched.slice(matched.length - 3000) : matched.slice();
    capped.reverse();
    this.logLines = capped;
  }

  private clearDiagnosticLogs(): void {
    clearAppHilog();
    this.rawLogLines = [];
    this.logLines = [];
    this.toast(tr('日志已清空', this.uiLocale));
  }

  private async exportDiagnosticLogs(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context) {
      return;
    }
    const faults = await readSelfFaultLogs();
    if (readAppHilog().trim().length === 0 && faults.length === 0) {
      this.toast(tr('暂无可导出的日志', this.uiLocale));
      return;
    }
    const srcPath = await exportAppHilog(context, faults);
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = ['Tudoupi-v' + this.appVersion + '-logs.txt'];
    const uris = await new picker.DocumentViewPicker().save(options).catch(() => [] as string[]);
    if (!uris.length) {
      return;
    }
    let src: fs.File | undefined;
    try {
      src = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
      const dst = fs.openSync(uris[0], fs.OpenMode.READ_WRITE);
      try {
        fs.copyFileSync(src.fd, dst.fd);
      } finally {
        fs.closeSync(dst);
      }
      this.getUIContext().getPromptAction().showToast({ message: tr('日志已导出', this.uiLocale) });
    } catch (_) {
      this.toast(tr('导出失败', this.uiLocale));
    } finally {
      if (src) {
        try {
          fs.closeSync(src);
        } catch (_) {
        }
      }
    }
  }

  private logLineColor(line: string): ResourceColor {
    if (line.includes(' E/')) {
      return '#D93025';
    }
    if (line.includes(' W/')) {
      return '#B45309';
    }
    return INK;
  }

  @Builder
  logsPanel() {
    Column() {
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Row({ space: 7 }) {
            Text(this.logRecording ? tr('正在记录日志', this.uiLocale) : tr('记录日志', this.uiLocale))
              .fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
            if (this.logRecording) {
              Circle({ width: 8, height: 8 }).fill('#E62E2E')
            }
          }
          Text(this.logRecording ? tr('日志正在写入文件，停止后自动导出。', this.uiLocale) :
            tr('未开启时仅保留警告和错误日志；开启后全量记录，停止时自动导出。', this.uiLocale))
            .fontSize(13).fontColor(MUTED)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.logRecording }).selectedColor(this.accent)
          .accessibilityText(tr('记录日志', this.uiLocale))
          .onChange((enabled: boolean) => this.setLogRecording(enabled))
      }.width('100%').padding(12).backgroundColor(LIGHT).borderRadius(15)
        .margin({ top: 10, left: 16, right: 16 })
      Row({ space: 8 }) {
        TextInput({ text: this.logKeyword, placeholder: tr('搜索日志', this.uiLocale) })
          .height(40).fontSize(13).fontColor(INK).backgroundColor(LIGHT).borderRadius(13)
          .padding({ left: 13, right: 13 }).layoutWeight(1)
          .onChange((value: string) => {
            this.logKeyword = value;
            this.applyLogFilter();
          })
        Button(tr('刷新', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(40).fontSize(13).backgroundColor(this.accent).fontColor(SURFACE)
          .onClick(() => this.loadDiagnosticLogs())
      }.width('100%').padding({ left: 16, right: 16, top: 10 })
      Row({ space: 6 }) {
        Button(tr('全部', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(30).fontSize(12)
          .fontColor(this.logLevel === 'all' ? SURFACE : INK)
          .backgroundColor(this.logLevel === 'all' ? this.accent : LIGHT)
          .onClick(() => {
            this.logLevel = 'all';
            this.applyLogFilter();
          })
        Button(tr('警告', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(30).fontSize(12)
          .fontColor(this.logLevel === 'warn' ? SURFACE : INK)
          .backgroundColor(this.logLevel === 'warn' ? this.accent : LIGHT)
          .onClick(() => {
            this.logLevel = 'warn';
            this.applyLogFilter();
          })
        Button(tr('错误', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(30).fontSize(12)
          .fontColor(this.logLevel === 'error' ? SURFACE : INK)
          .backgroundColor(this.logLevel === 'error' ? this.accent : LIGHT)
          .onClick(() => {
            this.logLevel = 'error';
            this.applyLogFilter();
          })
        Blank()
        Button(tr('清空', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(30).fontSize(12).backgroundColor(LIGHT).fontColor(INK)
          .onClick(() => this.clearDiagnosticLogs())
        Button(tr('导出', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(30).fontSize(12).backgroundColor(LIGHT).fontColor(INK)
          .onClick(() => {
            this.exportDiagnosticLogs();
          })
      }.width('100%').padding({ left: 16, right: 16, top: 8 })
      Text(this.logLines.length.toString() + ' ' + tr('条记录', this.uiLocale))
        .fontSize(11).fontColor(MUTED).width('100%')
        .padding({ left: 18, top: 8, bottom: 4 })
      Divider().strokeWidth(0.5).color($r('app.color.page_rule'))
      if (this.logLines.length > 0) {
        List() {
          ForEach(this.logLines, (line: string, index: number) => {
            ListItem() {
              Text(line).fontSize(11).fontColor(this.logLineColor(line)).width('100%')
                .fontFamily('monospace').textOverflow({ overflow: TextOverflow.None })
                .padding({ left: 16, right: 16, top: 3, bottom: 3 })
            }
          }, (line: string, index: number) => index.toString() + '-' + line.slice(0, 48))
        }.width('100%').layoutWeight(1).scrollBar(BarState.Auto)
          .divider({ strokeWidth: 0.4, color: $r('app.color.page_rule'), startMargin: 16, endMargin: 16 })
      } else {
        Column({ space: 10 }) {
          Text(tr('暂无日志', this.uiLocale)).fontSize(14).fontColor(MUTED)
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      }
    }.width('100%').height('100%')
  }

  @Builder
  mineSettings() {
    Column({ space: 8 }) {
      Text(tr('账号', this.uiLocale)).fontSize(13).fontColor(MUTED).padding({ left: 12 })
      Column() {
        this.mineActionRow('重新登录', $r('sys.symbol.person'), () => this.openNativeSignIn())
        Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 53, right: 14 })
        this.mineActionRow('退出登录', $r('sys.symbol.xmark'), () => this.confirmNativeSignOut())
      }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
      Text(tr('本地', this.uiLocale)).fontSize(13).fontColor(MUTED).padding({ left: 12, top: 5 })
      Column() {
        this.mineLocalRow('历史记录', $r('sys.symbol.clock'), HISTORY_ROUTE)
        Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 53, right: 14 })
        this.mineBrowseRow('播放列表', $r('sys.symbol.rectangle_stack'), '/feed/playlists')
        Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 53, right: 14 })
        this.mineBrowseRow('稍后观看', $r('sys.symbol.timer'), '/playlist?list=WL')
        Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 53, right: 14 })
        this.mineLocalRow('下载', $r('sys.symbol.arrow_down_to_line'), DOWNLOADS_ROUTE)
      }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
      Text(tr('个性化', this.uiLocale)).fontSize(13).fontColor(MUTED).padding({ left: 12, top: 5 })
      Column() {
        this.mineSettingRow(tr('外观', this.uiLocale), tr(COLOR_MODES.find(choice => choice.value === this.colorMode)?.label ?? '', this.uiLocale),
          $r('app.media.settings_appearance'), $r('app.color.settings_badge_appearance'), APPEARANCE_ROUTE)
        Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 53, right: 14 })
        this.mineSettingRow(tr('语言与地区', this.uiLocale), '', $r('app.media.settings_languages'),
          $r('app.color.settings_badge_language'), LOCALE_ROUTE)
        Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 53, right: 14 })
        Row({ space: 10 }) {
          this.settingsBadge($r('app.media.settings_appearance'), $r('app.color.settings_badge_appearance'))
          Column({ space: 2 }) {
            Text(tr('沉浸光感', this.uiLocale)).fontSize(15).fontColor(INK).maxLines(1)
            Text(this.glassSupported ? tr('调整沉浸光感的效果与性能', this.uiLocale)
              : tr('当前设备不支持或系统已关闭沉浸光感，已自动使用兼容样式', this.uiLocale))
              .fontSize(11).fontColor(MUTED).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.immersiveLight }).selectedColor(this.accent)
            .enabled(this.glassSupported)
            .accessibilityText(tr('沉浸光感', this.uiLocale))
            .onChange((enabled: boolean) => {
              this.chooseImmersiveLight(enabled);
            })
        }.width('100%').padding({ top: 7, bottom: 7, left: 12, right: 14 }).alignItems(VerticalAlign.Center)
      }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
      Text(tr('播放', this.uiLocale)).fontSize(13).fontColor(MUTED).padding({ left: 12, top: 5 })
      Column() {
        this.mineSettingRow(tr('播放设置', this.uiLocale), tr(QUALITY_CHOICES.find(choice => choice.value === this.quality)?.label ?? '', this.uiLocale),
          $r('app.media.settings_playback'), $r('app.color.settings_badge_playback'), PLAYBACK_ROUTE)
        Divider().strokeWidth(0.5).color($r('app.color.page_rule')).margin({ left: 53, right: 14 })
        this.mineSettingRow(tr('AI 翻译', this.uiLocale), this.subtitleLlmSubtitle(),
          $r('app.media.settings_subtitles'), $r('app.color.settings_badge_playback'), SUBTITLE_LLM_ROUTE)
      }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
      Text(tr('网络', this.uiLocale)).fontSize(13).fontColor(MUTED).padding({ left: 12, top: 5 })
      Column() {
        this.mineSettingRow(tr('网络', this.uiLocale), this.proxySubtitle(),
          $r('app.media.settings_network'), $r('app.color.settings_badge_network'), NETWORK_ROUTE)
      }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
      Text(tr('诊断', this.uiLocale)).fontSize(13).fontColor(MUTED).padding({ left: 12, top: 5 })
      Column() {
        this.mineSettingRow(tr('诊断日志', this.uiLocale), '',
          $r('app.media.settings_network'), $r('app.color.settings_badge_network'), LOGS_ROUTE)
      }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
      Text(tr('应用信息', this.uiLocale)).fontSize(13).fontColor(MUTED).padding({ left: 12, top: 5 })
      Column() {
        this.mineSettingRow('关于', this.appVersion, $r('app.media.settings_information'),
          $r('app.color.settings_badge_information'), ABOUT_ROUTE)
      }.width('100%').borderRadius(18).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  @Builder
  accentButton(color: Accent) {
    Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 8 }) {
        Row().width(23).height(23).borderRadius(12).backgroundColor(color.value)
        Text(tr(color.label, this.uiLocale)).fontColor(INK).fontSize(14).maxLines(1).layoutWeight(1)
        if (this.accent === color.value) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([color.value])
        }
      }.width('100%').padding({ left: 11, right: 12 })
    }.height(44).layoutWeight(1).backgroundColor(LIGHT)
      .border({ width: 1, color: this.accent === color.value ? color.value : Color.Transparent })
      .accessibilityText(tr(color.label, this.uiLocale) + (this.accent === color.value ? tr('，已选中', this.uiLocale) : ''))
      .onClick(() => this.chooseAccent(color.value))
  }

  @Builder
  filters() {
    if (this.chips.length > 0) {
      Scroll(this.chipsScroller) {
        Row({ space: 7 }) {
          ForEach(this.chips, (chip: FeedChip) => {
            Button(chip.label, { type: ButtonType.Capsule }).height(34).fontSize(14)
              .fontWeight(FontWeight.Medium).padding({ left: 13, right: 13 })
              .fontColor(this.selectedChip === chip.label ? SURFACE : INK)
              .backgroundColor(this.selectedChip === chip.label ? this.accent : LIGHT)
              .onClick(() => this.pickChip(chip.label))
              .onAreaChange((_oldArea: Area, newArea: Area) => {
                this.chipWidths.set(chip.label, Number(newArea.width));
              })
          }, (chip: FeedChip) => chip.label)
        }.padding({ left: 14, right: 14 })
      }.width('100%').height(46).scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
        .onAreaChange((_oldArea: Area, newArea: Area) => {
          this.chipsRowWidth = Number(newArea.width);
        })
    } else if (this.publicFallback) {
      Text(tr('官方频道', this.uiLocale)).fontSize(13).fontColor(MUTED).width('100%')
        .padding({ left: 16, right: 16, bottom: 10 })
    }
  }

  @Builder
  homeRetryButton() {
    Navigation()
      .mode(NavigationMode.Stack)
      .titleMode(NavigationTitleMode.Mini)
      .hideBackButton(true)
      .hideToolBar(true)
      .title({ builder: this.homeRetryGlassButton, height: 40 }, { backgroundColor: Color.Transparent })
      .width(76).height(40).backgroundColor(Color.Transparent)
  }

  @Builder
  homeRetryGlassButton() {
    Button(tr('重试', this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
      .width('100%').height(40).fontColor(this.accent)
      .backgroundColor(this.glassOn() ? Color.Transparent : $r('app.color.page_raised'))
      .border({ width: 1, color: $r('app.color.glass_outline') })
      .systemMaterial(this.glassOn() ? this.retryMaterial : undefined).onClick(() => this.refreshNativeHome())
  }

  @Builder
  homeFeed() {
    Stack({ alignContent: Alignment.Top }) {
      if (this.homeBooted) {
        ForEach([this.homeWebRevision], (revision: number) => {
          Web({ src: youtubeLocalizedUrl(YOUTUBE_HOME + '/'), controller: this.homeWeb })
            .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(true)
            .onControllerAttached(() => {
              if (revision === this.homeWebRevision) this.homeReady = true;
            })
            .onPageBegin(() => {
              if (revision === this.homeWebRevision) this.homeDocumentReady = false;
            })
            .onPageEnd(() => {
              if (revision === this.homeWebRevision) this.homeDocumentReady = true;
            })
            .onRenderExited(() => {
              if (revision === this.homeWebRevision) {
                this.homeReady = false;
                this.homeDocumentReady = false;
                this.finishHome(this.homeCards.length ? tr('暂时无法刷新，已保留本地内容。', this.uiLocale) : tr('暂时无法加载首页。', this.uiLocale));
              }
            })
            .width('100%').height('100%').opacity(0).hitTestBehavior(HitTestMode.None)
            .accessibilityLevel('no-hide-descendants')
        }, (revision: number) => revision.toString())
      }
      Column() {
        if (this.homeNotice && this.homeCards.length > 0) {
          Row({ space: 8 }) {
            Text(this.homeNotice).fontSize(12).fontColor(MUTED).layoutWeight(1)
            this.homeRetryButton()
          }.width('100%').padding({ left: 14, right: 14, bottom: 5 })
        }
        if (this.homeCards.length > 0) {
          Refresh({ refreshing: $$this.homeRefreshing }) {
            Grid(this.homeScroller) {
              ForEach(this.homeCards, (card: HomeCard) => {
                GridItem() { videoCard(card, () => this.openHomeCard(card), 16 / 9, this.uiLocale) }.align(Alignment.Top)
              }, (card: HomeCard) => card.id + card.title + card.author + card.stats + card.image + card.duration)
            }.columnsTemplate('1fr 1fr').columnsGap(10).rowsGap(19)
              .width('100%').height('100%')
              .padding({ left: 14, right: 14, bottom: this.tabBarSpace() + 16 + this.feedTabInset() })
              .scrollBar(BarState.Off).onReachEnd(() => this.moreHome())
              .onDidScroll((scrollOffset: number, scrollState: ScrollState) => {
                this.onFeedScroll(scrollOffset, scrollState);
              })
          }.width('100%').layoutWeight(1).onRefreshing(() => this.refreshNativeHome())
        } else {
          Column({ space: 13 }) {
            if (this.homeLoading || this.homeRefreshing) {
              LoadingProgress().width(27).height(27).color(this.accent)
              Text(tr('正在加载首页', this.uiLocale)).fontSize(14).fontColor(MUTED)
            } else {
              Text(this.homeNotice || tr('暂无视频', this.uiLocale)).fontSize(15).fontColor(INK)
              this.homeRetryButton()
            }
          }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
        }
      }.width('100%').height('100%').backgroundColor($r('app.color.page_surface'))
      if (this.homePaging || this.retryMore) {
        Column() {
          Blank()
          if (this.homePaging) {
            LoadingProgress().width(23).height(23).color(this.accent)
          } else {
            Button(tr('继续加载', this.uiLocale)).height(34).fontColor(this.accent).backgroundColor(LIGHT)
              .onClick(() => this.moreHome())
          }
        }.width('100%').height('100%').padding({ bottom: this.tabBarSpace() + 12 + this.feedTabInset() })
          .hitTestBehavior(HitTestMode.Transparent)
      }
    }.width('100%').height('100%')
      .gesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 8 })
        .onActionEnd((event: GestureEvent) => this.swipeHomeFeed(event.offsetX, event.offsetY)))
  }

  private tabStyle(icon: Resource, selectedIcon: Resource, label: string, height: number, accent: string): BottomTabBarStyle {
    const iconSize = height === 48 ? 19 : height === 64 ? 24 : 22;
    const symbols: TabBarSymbol = {
      normal: new SymbolGlyphModifier(icon).fontSize(iconSize).fontColor([MUTED]),
      selected: new SymbolGlyphModifier(selectedIcon).fontSize(iconSize).fontColor([accent])
    };
    return BottomTabBarStyle.of(symbols, label).labelStyle({
      font: { size: height === 48 ? 10 : 11 },
      selectedColor: accent,
      unselectedColor: MUTED
    });
  }

  @Builder
  mainPage() {
    Column() {
      this.header()
      if (this.activeTab === 0) {
        this.filters()
      }
      Stack({ alignContent: Alignment.Bottom }) {
        Stack() {
          this.homeFeed()
        }.width('100%').height('100%').visibility(this.activeTab === 0 ? Visibility.Visible : Visibility.Hidden)
        if (this.activeTab === 2 || this.activeTab === 3) {
          ForEach([this.activeTab.toString() + ':' + this.loginRevision.toString() + ':' + youtubeLocaleParams()],
            (_route: string) => {
              NativeBrowsePage({
                path: this.activeTab === 2 ? '/feed/subscriptions' : '/feed/you',
                section: this.activeTab === 2 ? 'subscriptions' : 'mine',
                bottomPadding: (this.activeTab === 2 ? this.tabBarSpace() : this.tabHeight + TAB_BOTTOM_MARGIN) +
                  20 + this.feedTabInset(),
                onFeedScroll: (offset: number) => {
                  if (this.activeTab === 2) {
                    this.onFeedScroll(offset, ScrollState.Scroll);
                  }
                },
                onVideo: card => this.openHomeCard(card),
                onBrowse: (path, title) => this.openBrowse(path, title),
                onSignIn: () => this.openNativeSignIn(),
                onProfile: (profile?: BrowseSnapshot) => {
                  this.profileDetails = profile;
                  this.appearanceRoutes.pushPathByName(PROFILE_ROUTE, undefined);
                },
                mineSettings: () => { this.mineSettings(); }
              })
            }, (route: string) => route)
        }
        if (this.activeTab === 1) {
          this.shortsList()
        }
        Stack({ alignContent: Alignment.Bottom }) {
          Tabs({ barPosition: BarPosition.End, controller: this.tabs, index: this.activeTab }) {
            TabContent() {}.tabBar(this.tabStyle($r('sys.symbol.square_grid_2x2'), $r('sys.symbol.square_fill_grid_2x2'),
              tr('首页', this.uiLocale), this.tabHeight, this.accent))
            TabContent() {}.tabBar(this.tabStyle($r('sys.symbol.play_round_triangle'), $r('sys.symbol.play_round_triangle_fill'),
              'Shorts', this.tabHeight, this.accent))
            TabContent() {}.tabBar(this.tabStyle($r('sys.symbol.rectangle_on_rectangle'), $r('sys.symbol.rectangle_on_rectangle_fill'),
              tr('订阅', this.uiLocale), this.tabHeight, this.accent))
            TabContent() {}.tabBar(this.tabStyle($r('sys.symbol.person'), $r('sys.symbol.person_fill'),
              tr('我的', this.uiLocale), this.tabHeight, this.accent))
          }.width('100%').height(this.tabHeight + TAB_BOTTOM_MARGIN).barHeight(this.tabHeight)
            .barOverlap(true).barFloatingStyle(this.buildFloatingTab()).scrollable(false)
            .onTabBarClick(index => this.homeTabTapped(index))
            .onChange(index => this.switchTab(index))
          Particle({ particles: this.tabParticles() })
            .width('100%').height(this.tabHeight + TAB_BOTTOM_MARGIN + 26)
            .hitTestBehavior(HitTestMode.None).accessibilityLevel('no-hide-descendants')
        }.width('100%').height(this.tabHeight + TAB_BOTTOM_MARGIN)
          .margin({ bottom: this.feedTabInset() })
          .translate({ y: this.tabBarHidden ? this.tabHeight + TAB_BOTTOM_MARGIN + this.feedTabInset() : 0 })
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.NORMAL }) {
          SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(24).fontColor([Color.White])
        }.width(SEARCH_FAB_SIZE).height(SEARCH_FAB_SIZE).backgroundColor(this.accent)
          .shadow({ radius: 16, color: '#26000000', offsetX: 0, offsetY: 6 })
          .position({ right: 20, bottom: this.feedTabInset() + this.tabHeight + TAB_BOTTOM_MARGIN + SEARCH_FAB_GAP })
          .translate({
            y: this.tabBarHidden ?
              this.feedTabInset() + this.tabHeight + TAB_BOTTOM_MARGIN + SEARCH_FAB_GAP + SEARCH_FAB_SIZE : 0
          })
          .visibility(this.watchMinimized || this.activeTab !== 0 ? Visibility.None : Visibility.Visible)
          .accessibilityText(tr('搜索', this.uiLocale))
          .onClick(() => this.appearanceRoutes.pushPathByName(SEARCH_ROUTE, undefined))
      }.width('100%').layoutWeight(1)
    }.width('100%').height('100%').backgroundColor($r('app.color.page_surface'))
      .visibility(this.watchParams && !this.watchMinimized && !this.watchSystemPip ? Visibility.Hidden : Visibility.Visible)
      .accessibilityLevel(this.watchParams && !this.watchMinimized && !this.watchSystemPip ? 'no-hide-descendants' : 'auto')
  }

  /** 冷启动开屏：遮罩无缝衔接系统启动窗，图标弹性入场、字标上浮，随后整体淡出露出首页。 */
  private playSplashIntro(): void {
    const ui = this.getUIContext();
    this.splashTimers.push(setTimeout(() => {
      ui.animateTo({ duration: 520, curve: curves.springMotion(0.5, 0.82) }, () => {
        this.splashLogoScale = 1;
      });
      ui.animateTo({ duration: 240, curve: Curve.EaseOut }, () => {
        this.splashLogoOpacity = 1;
      });
    }, 40));
    this.splashTimers.push(setTimeout(() => {
      ui.animateTo({ duration: 340, curve: Curve.EaseOut }, () => {
        this.splashWordOpacity = 1;
        this.splashWordRise = 0;
      });
    }, 300));
    this.splashTimers.push(setTimeout(() => {
      this.splashVisible = false;
    }, 1100));
  }

  @Builder
  splashVeil() {
    Stack() {
      Column({ space: 18 }) {
        Image($r('app.media.tudoupi_icon'))
          .width(96).height(96).borderRadius(23).objectFit(ImageFit.Cover)
          .scale({ x: this.splashLogoScale, y: this.splashLogoScale })
          .opacity(this.splashLogoOpacity)
        Image($r('app.media.tudoupi_wordmark_light'))
          .width(132).height(47).objectFit(ImageFit.Contain)
          .opacity(this.splashWordOpacity)
          .translate({ y: this.splashWordRise })
      }.justifyContent(FlexAlign.Center)
    }
    .width('100%').height('100%')
    .backgroundColor($r('app.color.launch_background'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .transition(TransitionEffect.OPACITY.animation({ duration: 380, curve: Curve.EaseInOut }))
  }

  @Builder
  contentLayer() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (this.activeTab === 1 || this.shortsRefreshing) {
        Web({ src: '', controller: this.shortsRefreshWeb })
          .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(true)
          .enableWebAVSession(false)
          .width('100%').height('100%').opacity(0)
          .hitTestBehavior(HitTestMode.None).accessibilityLevel('no-hide-descendants')
      }
      if (this.activeTab === 1 || this.watchParams?.shorts || this.homeCards.length > 0) {
        Web({ src: '', controller: this.shortsWeb })
          .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(true)
          .enableWebAVSession(false)
          .onControllerAttached(() => {
            this.shortsAttached = true;
            this.shortsWeb.setAudioMuted(true);
            this.loadShorts();
            this.prefetchHomeWatchPages();
          })
          .width('100%').height('100%').opacity(0)
          .hitTestBehavior(HitTestMode.None).accessibilityLevel('no-hide-descendants')
      }
      if (this.homeCards.length > 0) {
        Web({ src: '', controller: this.prewarmWeb })
          .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(true)
          .enableWebAVSession(false)
          .javaScriptOnDocumentStart(this.prewarmScripts())
          .onControllerAttached(() => {
            this.prewarmAttached = true;
            try {
              this.prewarmWeb.setAudioMuted(true);
            } catch (_) {
            }
            this.scheduleSabrPrewarm();
          })
          .width('100%').height('100%').opacity(0)
          .hitTestBehavior(HitTestMode.None).accessibilityLevel('no-hide-descendants')
      }
      Navigation(this.appearanceRoutes) {
        this.mainPage()
      }.width('100%').height('100%').mode(NavigationMode.Stack).hideTitleBar(true)
        .navDestination(this.appearanceDestination)
        .accessibilityLevel(this.watchParams && !this.watchMinimized && !this.watchSystemPip ? 'no-hide-descendants' : 'auto')

      ForEach(this.playerItems(), (params: WatchParams) => {
        WatchPage({
          initialVideo: params,
          shortsCounts: this.shortsCounts,
          minimized: this.watchMinimized,
          systemPip: this.watchSystemPip,
          standby: params.id !== this.watchParams?.id,
          shortResume: this.shortPositions.get(params.id) ?? 0,
          onShortProgress: (id: string, seconds: number) => { this.shortPositions.set(id, seconds); },
          onVideoAspect: (ratio: number) => { if (params.id === this.watchParams?.id) this.watchAspect = ratio; },
          onPlaybackReady: (id: string) => this.watchPlaybackReady(id),
          navigation: this.watchNavigation,
          onClose: () => this.closeWatch(),
          onOpenRelated: (related: WatchParams) => this.presentWatch(related),
          onNextShort: () => this.nextShort(),
          onShortDragStart: () => this.beginShortDrag(params.id),
          onShortDragMove: (offset: number) => this.moveShortDrag(offset),
          onShortDragEnd: (offset: number, velocity: number) => this.finishShortDrag(offset, velocity),
          onShortDragCancel: () => this.resetShortDrag(),
          onOpenChannel: (path: string, title: string) => this.openBrowse(path, title)
        }).width(this.watchMinimized ? MINI_PLAYER_WIDTH : '100%')
          .height(this.watchMinimized ? Math.min(250, MINI_PLAYER_WIDTH / this.watchAspect) : '100%')
          .translate({ y: this.watchOffset(params.id) })
          .zIndex(this.watchSystemPip ? -1 : (params.id === this.watchParams?.id ? 1 : 2))
          .hitTestBehavior(params.id === this.watchParams?.id && !this.shortsSliding ? HitTestMode.Default : HitTestMode.None)
          .accessibilityLevel(this.watchSystemPip || params.id !== this.watchParams?.id ? 'no-hide-descendants' : 'auto')
          .margin({ bottom: this.watchMinimized ? this.tabBarSpace() + 13 : 0, right: this.watchMinimized ? 10 : 0 })
      }, (params: WatchParams) => params.id + (params.localPath ? ':local' : ''))
    }.width('100%').height(LayoutPolicy.matchParent).clip(true)
      .ignoreLayoutSafeArea(this.extendsFeedBottom() ? [LayoutSafeAreaType.SYSTEM] : [],
        this.extendsFeedBottom() ? [LayoutSafeAreaEdge.BOTTOM] : [])
      .onSizeChange((_oldSize, size) => { this.viewportHeight = Number(size.height); })
  }

  build() {
    Stack() {
      Stack() {}
        .width('100%').height('100%').backgroundColor($r('app.color.page_surface'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        .hitTestBehavior(HitTestMode.None)
      this.contentLayer()
      PotTokenWebRuntime()
      if (this.splashVisible) {
        this.splashVeil()
      }
    }.width('100%').height('100%')
  }
}
