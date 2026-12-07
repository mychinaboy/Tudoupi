import { tr } from '../i18n/UiLanguage';
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { hilog } from '../utils/AppHilog';
import { videoCard } from '../components/VideoCard';
import { HomeCache } from '../feed/HomeCache';
import { HomeCard } from '../feed/HomeSnapshot';
import { BrowseLink, BrowseSnapshot, decodeNativeBrowse, READ_NATIVE_BROWSE, ADVANCE_NATIVE_BROWSE,
  SUBSCRIBE_CHANNEL, UNSUBSCRIBE_CHANNEL, isNativeBrowsePath }
  from '../feed/NativeBrowseData';
import { FETCH_SUBSCRIPTIONS_FEED, FETCH_SUBSCRIPTIONS_CONTINUATION, decodeFastSubs, decodeFastSubsPage,
  channelFastScript, decodeFastChannel }
  from '../feed/SubscriptionsFeed';
import { youtubeLocalizedUrl, youtubeLocaleParams } from '../player/PlaybackPreferences';

const BROWSE_ORIGIN = 'https://www.youtube.com';
const TEXT = $r('app.color.page_text');
const MUTED = $r('app.color.page_secondary');

/** 订阅/频道流懒加载行数据源：两卡一行，快照变化时整体刷新。 */
class BrowseCardRowSource implements IDataSource {
  private rows: HomeCard[][] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.rows.length;
  }

  getData(index: number): Object {
    return this.rows[index] ?? [];
  }

  replaceAll(rows: HomeCard[][]): void {
    this.rows = rows;
    for (const listener of this.listeners) {
      listener.onDataReloaded();
    }
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter((item: DataChangeListener): boolean => item !== listener);
  }
}

const EMPTY_LINK: BrowseLink = { title: '', path: '', avatar: '' };

/** 订阅频道头像行懒加载数据源，只挂载可见及缓存区的头像。 */
class GuideChipSource implements IDataSource {
  private chips: BrowseLink[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.chips.length;
  }

  getData(index: number): Object {
    return this.chips[index] ?? EMPTY_LINK;
  }

  replaceAll(chips: BrowseLink[]): void {
    this.chips = chips;
    for (const listener of this.listeners) {
      listener.onDataReloaded();
    }
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter((item: DataChangeListener): boolean => item !== listener);
  }
}

@Component
struct GuideChip {
  @StorageProp('videoLinkAccent') accent: string = '#175EE8';
  @Link channelPath: string;
  link: BrowseLink = EMPTY_LINK;
  onChipTap: (link: BrowseLink) => void = (_link: BrowseLink) => {};

  private selected(): boolean {
    return this.channelPath === this.link.path || this.channelPath.startsWith(this.link.path + '/');
  }

  build() {
    Column({ space: 5 }) {
      Stack() {
        if (this.link.avatar) {
          Image(this.link.avatar).width(56).height(56).borderRadius(28).objectFit(ImageFit.Cover)
        } else {
          Stack() {
            SymbolGlyph($r('sys.symbol.person')).fontSize(23).fontColor([MUTED])
          }.width(56).height(56).borderRadius(28).backgroundColor($r('app.color.page_raised'))
        }
      }.padding(2).borderRadius(30).border({ width: 1.5, color: this.selected() ? this.accent : Color.Transparent })
      Text(this.link.title).fontSize(11).fontColor(this.selected() ? TEXT : MUTED).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: 66 })
    }.alignItems(HorizontalAlign.Center).onClick(() => this.onChipTap(this.link))
  }
}

@Component
export struct NativeBrowsePage {
  @StorageProp('uiLocale') uiLocale: string = 'zh-Hans';
  @Prop path: string;
  @Prop @Watch('onSectionChanged') section: string;
  @Prop bottomPadding: number = 16;
  @StorageProp('videoLinkAccent') accent: string = '#175EE8';
  @State @Watch('onSnapshotChanged') snapshot: BrowseSnapshot | undefined = undefined;
  @State busy: boolean = true;
  @State message: string = '';
  @State channelPath: string = '';
  @State channelTabs: BrowseLink[] = [];
  @State @Watch('onGuideChannelsChanged') guideChannels: BrowseLink[] = [];
  @State channelSubscribed: boolean | undefined = undefined;
  @State subscribeBusy: boolean = false;
  @State refreshing: boolean = false;
  @StorageLink('subscriptionsDirty') @Watch('onSubscriptionsDirty') subscriptionsDirty: number = 0;
  onVideo: (card: HomeCard) => void = () => {};
  onBrowse: (path: string, title: string) => void = () => {};
  onSignIn: () => void = () => {};
  onProfile: (profile?: BrowseSnapshot) => void = () => {};
  onFeedScroll: (offset: number) => void = () => {};
  @Builder emptySettings() {}
  @BuilderParam mineSettings: () => void = this.emptySettings;
  private web: webview.WebviewController = new webview.WebviewController();
  private cardRowSource: BrowseCardRowSource = new BrowseCardRowSource();
  private guideChipSource: GuideChipSource = new GuideChipSource();
  private cache?: HomeCache;
  private timer: number = -1;
  private generation: number = 0;
  private paging: boolean = false;
  private noMore: boolean = false;
  private channelStage: number = 0;
  private channelForced: boolean = false;
  private feedApiActive: boolean = false;
  private feedApiFailed: boolean = false;
  private feedApiToken: string = '';
  private feedApiGuideDone: boolean = false;
  private enrichTimer: number = -1;
  private channelFastActive: boolean = false;
  private channelApiFailed: boolean = false;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context) {
      this.cache = new HomeCache(context);
      const generation = this.generation;
      this.cache.readBrowse(this.cacheKey()).then(snapshot => {
        if (generation === this.generation && !this.snapshot && snapshot) {
          this.snapshot = snapshot;
          this.channelSubscribed = snapshot.subscribed;
          this.mergeGuideChannels(snapshot.guideChannels);
          this.promoteLastSubscribed();
        }
      }).catch(() => {});
    }
    this.syncCardRows();
  }

  aboutToDisappear(): void {
    this.generation++;
    clearTimeout(this.timer);
    clearTimeout(this.enrichTimer);
  }

  private sourcePath(): string {
    return this.channelPath || this.path;
  }

  private cacheKey(): string {
    return this.sourcePath() + '|' + youtubeLocaleParams();
  }

  private browseScript(): string {
    if (this.section !== 'search' && !this.channelPath) {
      return READ_NATIVE_BROWSE;
    }
    return `(() => {
      const expected = new URL(${JSON.stringify(this.sourcePath())}, location.origin);
      const current = new URL(location.href);
      if (current.pathname !== expected.pathname ||
        [...expected.searchParams].some(([key, value]) => current.searchParams.get(key) !== value)) return '';
      return ${READ_NATIVE_BROWSE.trim().replace(/;$/, '')};
    })()`;
  }

  private refresh(forceNetwork: boolean = false): void {
    if (this.section === 'subscriptions' && this.channelPath && this.channelStage === 1) {
      this.channelStage = 2;
    }
    if (this.section === 'subscriptions' && this.channelStage === 1 && !this.channelPath) {
      return;
    }
    if (this.section === 'subscriptions' && forceNetwork) {
      this.channelStage = 0;
      this.channelForced = true;
    }
    const generation = ++this.generation;
    clearTimeout(this.timer);
    clearTimeout(this.enrichTimer);
    this.feedApiActive = false;
    this.feedApiFailed = false;
    this.feedApiToken = '';
    this.feedApiGuideDone = false;
    this.channelFastActive = false;
    this.channelApiFailed = false;
    this.busy = true;
    this.noMore = false;
    this.message = '';
    if (!this.snapshot || (this.channelPath && !this.snapshot.cards.length)) {
      this.cache?.readBrowse(this.cacheKey()).then(snapshot => {
        if (generation === this.generation && snapshot &&
          (!this.snapshot || (this.channelPath && !this.snapshot.cards.length && snapshot.cards.length))) {
          this.snapshot = snapshot;
          if (snapshot.subscribed !== undefined) {
            this.channelSubscribed = snapshot.subscribed;
          }
          this.mergeGuideChannels(snapshot.guideChannels);
          this.promoteLastSubscribed();
        }
      }).catch(() => {});
    }
    try {
      const url = youtubeLocalizedUrl(BROWSE_ORIGIN + this.sourcePath());
      if (forceNetwork) {
        this.web.loadUrl(url, [{ headerKey: 'Cache-Control', headerValue: 'no-cache' }]);
      } else {
        this.web.loadUrl(url);
      }
      this.schedule(this.generation, 0);
    } catch (_) {
      this.finish(tr('暂时无法加载', this.uiLocale));
    }
  }

  private finish(message: string = ''): void {
    this.busy = false;
    this.refreshing = false;
    this.message = message;
  }

  private schedule(generation: number, attempt: number, delay: number = 550): void {
    clearTimeout(this.timer);
    this.timer = setTimeout(() => this.read(generation, attempt), delay);
  }

  private async read(generation: number, attempt: number): Promise<void> {
    if (generation !== this.generation) {
      return;
    }
    if (this.section === 'subscriptions' && !this.channelPath && this.channelStage === 0 && !this.feedApiFailed) {
      await this.readFast(generation, attempt);
      return;
    }
    if (!this.channelApiFailed && this.isChannelFastPath()) {
      await this.readChannelFast(generation, attempt);
      return;
    }
    await this.readDom(generation, attempt);
  }

  /** 频道页（/@x 或 /channel/UC…，含 videos/shorts 等 tab，排除播放列表 tab）可走 ytInitialData 快路径。 */
  private isChannelFastPath(): boolean {
    if (!this.channelBasePath()) {
      return false;
    }
    return !/\/(?:playlists|podcasts|releases)$/.test(this.sourcePath());
  }

  /** 订阅页首屏快路径：页面上下文内直接 fetch Innertube JSON，不等待 DOM 渲染；失败回落 readDom。 */
  private async readFast(generation: number, attempt: number): Promise<void> {
    let signal = '';
    try {
      signal = await this.web.runJavaScript(FETCH_SUBSCRIPTIONS_FEED);
    } catch (_) {
      signal = '';
    }
    if (generation !== this.generation) {
      return;
    }
    const payload = decodeFastSubs(signal);
    if (payload) {
      if (payload.signedIn && !payload.cards.length && !payload.guide.length) {
        hilog.info(0x0, 'NativeBrowse', 'Fast subs empty while signed in, fallback dom subs=%{public}s chan=%{public}s',
          payload.dbgSubs ?? 'n/a', payload.dbgChan ?? 'n/a');
        this.feedApiFailed = true;
        await this.readDom(generation, 0);
        return;
      }
      this.feedApiActive = true;
      this.feedApiToken = payload.token;
      this.feedApiGuideDone = payload.guide.length > 0;
      const data: BrowseSnapshot = {
        title: '', subtitle: '', description: '', avatar: '',
        signedIn: payload.signedIn, ready: true, cards: payload.cards, links: [], guideChannels: []
      };
      this.snapshot = data;
      if (payload.guide.length) {
        this.mergeGuideChannels(payload.guide);
        this.promoteLastSubscribed();
        data.guideChannels = this.guideChannels;
        this.persistGuideChannels();
      }
      this.cache?.replaceBrowse(this.cacheKey(), data).catch(() => {});
      hilog.info(0x0, 'NativeBrowse', 'Fast subs rendered via=%{public}s cards=%{public}d guide=%{public}d token=%{public}s',
        payload.via ?? 'unknown', payload.cards.length, this.guideChannels.length, String(Boolean(payload.token)));
      if (!payload.guide.length) {
        hilog.info(0x0, 'NativeBrowse', 'Fast subs guide empty chan=%{public}s', payload.dbgChan ?? 'n/a');
      }
      this.finish();
      if (payload.signedIn && !this.feedApiGuideDone) {
        this.startChannelListFetch();
      } else {
        this.scheduleEnrich(generation, 0);
      }
      return;
    }
    let marker = signal;
    if (marker.length > 1 && marker.charAt(0) === '"') {
      try {
        marker = JSON.parse(marker) as string;
      } catch (_) {
        marker = '';
      }
    }
    if ((marker === 'no-cfg' || marker === '') && attempt < 10) {
      this.schedule(generation, attempt + 1);
      return;
    }
    if (marker === 'pending' && attempt < 24) {
      this.schedule(generation, attempt + 1);
      return;
    }
    hilog.info(0x0, 'NativeBrowse', 'Fast subs unavailable signal=%{public}s attempt=%{public}d',
      marker.slice(0, 40), attempt);
    this.feedApiFailed = true;
    await this.readDom(generation, 0);
  }

  /** 快路径渲染后延迟补齐 DOM 才有的信息：标题/副标题/入口链接/侧栏头像行。 */
  private scheduleEnrich(generation: number, attempt: number): void {
    clearTimeout(this.enrichTimer);
    this.enrichTimer = setTimeout(() => this.enrichFast(generation, attempt), 900);
  }

  private async enrichFast(generation: number, attempt: number): Promise<void> {
    if (generation !== this.generation || !this.feedApiActive || this.channelStage !== 0) {
      return;
    }
    try {
      const data = decodeNativeBrowse(await this.web.runJavaScript(this.browseScript()));
      if (generation !== this.generation || !this.feedApiActive || !data?.ready || !this.snapshot) {
        if (generation === this.generation && this.feedApiActive && attempt < 12) {
          this.scheduleEnrich(generation, attempt + 1);
        }
        return;
      }
      const current = this.snapshot;
      const merged: BrowseSnapshot = {
        title: current.title || data.title, subtitle: current.subtitle || data.subtitle,
        description: current.description || data.description, avatar: current.avatar || data.avatar,
        signedIn: current.signedIn, ready: true, cards: current.cards,
        links: data.links.length ? data.links : current.links, tabs: current.tabs,
        guideChannels: this.guideChannels
      };
      let changed = merged.title !== current.title || merged.subtitle !== current.subtitle ||
        merged.avatar !== current.avatar || merged.links.length !== current.links.length;
      if (data.guideChannels?.length) {
        this.mergeGuideChannels(data.guideChannels);
        this.promoteLastSubscribed();
        merged.guideChannels = this.guideChannels;
        changed = true;
      }
      if (changed) {
        this.snapshot = merged;
        this.cache?.replaceBrowse(this.cacheKey(), merged).catch(() => {});
        hilog.info(0x0, 'NativeBrowse', 'Fast subs enriched title=%{public}s links=%{public}d',
          merged.title.slice(0, 24), merged.links.length);
      }
    } catch (_) {
      // The DOM may still be hydrating; retry via scheduleEnrich below.
    }
    if (generation === this.generation && this.feedApiActive && attempt < 12) {
      this.scheduleEnrich(generation, attempt + 1);
    }
  }

  /** 频道页快路径：HTML 一到即解析 window.ytInitialData 渲染（标题/头像/订阅数/视频流/tab），
    * 不等 DOM 水合；成功后延迟回读 DOM 补订阅态，失败回落 readDom。 */
  private async readChannelFast(generation: number, attempt: number): Promise<void> {
    let signal = '';
    try {
      signal = await this.web.runJavaScript(channelFastScript(this.sourcePath()));
    } catch (_) {
      signal = '';
    }
    if (generation !== this.generation) {
      return;
    }
    const payload = decodeFastChannel(signal);
    if (payload && (payload.title || payload.cards.length)) {
      this.channelFastActive = true;
      this.feedApiToken = payload.token;
      this.channelTabs = payload.tabs;
      const fastSubscribed = typeof payload.subscribed === 'boolean' ? payload.subscribed : undefined;
      if (fastSubscribed !== undefined) {
        this.channelSubscribed = fastSubscribed;
        hilog.info(0x0, 'NativeBrowse', 'Fast channel subscribed=%{public}s', String(fastSubscribed));
      }
      const data: BrowseSnapshot = {
        title: payload.title, subtitle: payload.subtitle, description: payload.description,
        avatar: payload.avatar, signedIn: true, ready: true, cards: payload.cards, links: [],
        tabs: payload.tabs, guideChannels: this.guideChannels, subscribed: fastSubscribed
      };
      this.snapshot = data;
      this.cache?.replaceBrowse(this.cacheKey(), data).catch(() => {});
      hilog.info(0x0, 'NativeBrowse', 'Fast channel rendered cards=%{public}d tabs=%{public}d token=%{public}s',
        payload.cards.length, payload.tabs.length, String(Boolean(payload.token)));
      this.finish();
      this.scheduleChannelEnrich(generation, 0);
      return;
    }
    let marker = signal;
    if (marker.length > 1 && marker.charAt(0) === '"') {
      try {
        marker = JSON.parse(marker) as string;
      } catch (_) {
        marker = '';
      }
    }
    if (marker === 'nav' && attempt < 20) {
      this.schedule(generation, attempt + 1, 300);
      return;
    }
    hilog.info(0x0, 'NativeBrowse', 'Fast channel unavailable signal=%{public}s attempt=%{public}d',
      marker.slice(0, 40), attempt);
    this.channelApiFailed = true;
    await this.readDom(generation, 0);
  }

  private scheduleChannelEnrich(generation: number, attempt: number): void {
    clearTimeout(this.enrichTimer);
    this.enrichTimer = setTimeout(() => this.enrichChannel(generation, attempt), attempt === 0 ? 600 : 450);
  }

  /** 快路径渲染后回读 DOM：补齐订阅按钮状态、登录态及快路径可能缺失的页头/tab 信息。 */
  private async enrichChannel(generation: number, attempt: number): Promise<void> {
    if (generation !== this.generation || !this.channelFastActive || this.channelApiFailed) {
      return;
    }
    let settled = false;
    try {
      const data = decodeNativeBrowse(await this.web.runJavaScript(this.browseScript()));
      if (generation !== this.generation || !this.channelFastActive) {
        return;
      }
      if (data?.ready && this.snapshot) {
        settled = data.subscribed !== undefined;
        if (data.subscribed !== undefined && this.channelSubscribed !== data.subscribed) {
          this.channelSubscribed = data.subscribed;
        }
        const current = this.snapshot;
        if (!this.channelTabs.length && data.tabs?.length) {
          this.channelTabs = data.tabs;
        }
        const merged: BrowseSnapshot = {
          title: current.title || data.title, subtitle: current.subtitle || data.subtitle,
          description: current.description || data.description, avatar: current.avatar || data.avatar,
          signedIn: data.signedIn, ready: true, cards: current.cards,
          links: current.links.length ? current.links : data.links, tabs: this.channelTabs,
          guideChannels: this.guideChannels, subscribed: data.subscribed
        };
        if (merged.title !== current.title || merged.subtitle !== current.subtitle ||
          merged.avatar !== current.avatar || merged.links.length !== current.links.length ||
          merged.signedIn !== current.signedIn || merged.tabs !== current.tabs ||
          merged.subscribed !== current.subscribed) {
          this.snapshot = merged;
          this.cache?.replaceBrowse(this.cacheKey(), merged).catch(() => {});
        }
      }
    } catch (_) {
      // The DOM may still be hydrating; retry below.
    }
    if (generation === this.generation && this.channelFastActive && !settled && attempt < 18) {
      this.scheduleChannelEnrich(generation, attempt + 1);
    }
  }

  private async readDom(generation: number, attempt: number): Promise<void> {
    if (generation !== this.generation) {
      return;
    }
    try {
      const data = decodeNativeBrowse(await this.web.runJavaScript(this.browseScript()));
      if (generation !== this.generation) {
        return;
      }
      if (data?.ready && (data.cards.length > 0 || data.links.length > 0 || attempt >= 8)) {
        if (this.section === 'subscriptions' && this.channelStage === 1) {
          this.readChannelList(data, attempt);
          return;
        }
        if (data.tabs?.length) {
          this.channelTabs = data.tabs;
        }
        if (this.section === 'subscriptions') {
          this.mergeGuideChannels(data.guideChannels);
          this.promoteLastSubscribed();
          data.guideChannels = this.guideChannels;
        }
        if (this.section === 'search' || !this.snapshot || data.cards.length || data.links.length || data.title || !data.signedIn) {
          this.snapshot = data;
        }
        if (data.subscribed !== undefined) {
          this.channelSubscribed = data.subscribed;
        }
        hilog.info(0x0, 'NativeBrowse', 'Rendered videos=%{public}d categories=%{public}d guide=%{public}d signedIn=%{public}s',
          data.cards.length, this.channelTabs.length, this.guideChannels.length, String(data.signedIn));
        if (this.section === 'search' || data.cards.length || data.title || data.links.length) {
          this.cache?.replaceBrowse(this.cacheKey(), data).catch(() => {});
        }
        this.finish();
        if (this.section === 'subscriptions' && this.channelStage === 0 && data.signedIn && !this.channelPath &&
          (this.guideChannels.length <= 1 || this.channelForced ||
            this.guideChannels.some((item: BrowseLink): boolean => !item.avatar))) {
          this.startChannelListFetch();
        }
        return;
      }
    } catch (_) {
      // The source may still be navigating.
    }
    if (attempt >= 18) {
      this.finish(tr('暂时无法加载', this.uiLocale));
    } else {
      this.schedule(generation, attempt + 1);
    }
  }

  private async more(): Promise<void> {
    const before = this.snapshot;
    if (this.section === 'mine' || !before || this.busy || this.paging || this.noMore || !before.cards.length ||
      (this.section === 'subscriptions' && this.channelStage === 1)) {
      return;
    }
    if (this.section === 'subscriptions' && !this.channelPath && this.feedApiActive) {
      if (!this.feedApiToken) {
        this.noMore = true;
        return;
      }
      await this.moreViaApi(before);
      return;
    }
    if (this.channelFastActive) {
      if (!this.feedApiToken) {
        this.noMore = true;
        return;
      }
      await this.moreViaApi(before);
      return;
    }
    const generation = this.generation;
    this.paging = true;
    try {
      let withoutContinuation = 0;
      const known = new Set(before.cards.map(card => card.id));
      for (let attempt = 0; attempt < 8 && this.generation === generation; attempt++) {
        const signal = await this.web.runJavaScript(ADVANCE_NATIVE_BROWSE);
        withoutContinuation = signal.includes('no-continuation') ? withoutContinuation + 1 : 0;
        await new Promise<void>(resolve => { setTimeout(resolve, 550); });
        if (this.generation !== generation) return;
        const next = decodeNativeBrowse(await this.web.runJavaScript(this.browseScript()));
        const additional = next?.cards.filter(card => !known.has(card.id)) || [];
        if (additional.length) {
          const snapshot: BrowseSnapshot = {
            title: before.title, subtitle: before.subtitle, description: before.description, avatar: before.avatar,
            signedIn: before.signedIn, ready: before.ready, links: before.links, tabs: before.tabs,
            cards: before.cards.concat(additional), guideChannels: this.guideChannels
          };
          this.snapshot = snapshot;
          this.cache?.replaceBrowse(this.cacheKey(), snapshot).catch(() => {});
          hilog.info(0x0, 'NativeBrowse', 'Appended videos=%{public}d total=%{public}d', additional.length, snapshot.cards.length);
          return;
        }
        if (withoutContinuation >= 4) {
          this.noMore = true;
          return;
        }
      }
    } catch (_) {
      // The next scroll to the end can retry.
    } finally {
      this.paging = false;
    }
  }

  /** 快路径翻页：Innertube continuation token 取下一页视频流，失败静默结束 API 翻页。 */
  private async moreViaApi(before: BrowseSnapshot): Promise<void> {
    const generation = this.generation;
    this.paging = true;
    let emptyRounds = 0;
    try {
      for (let attempt = 0; attempt < 14 && this.generation === generation; attempt++) {
        const signal = await this.web.runJavaScript(FETCH_SUBSCRIPTIONS_CONTINUATION);
        if (this.generation !== generation) {
          return;
        }
        const page = decodeFastSubsPage(signal);
        if (!page) {
          let marker = signal;
          if (marker.length > 1 && marker.charAt(0) === '"') {
            try {
              marker = JSON.parse(marker) as string;
            } catch (_) {
              marker = '';
            }
          }
          if (marker === 'pending') {
            await new Promise<void>(resolve => { setTimeout(resolve, 400); });
            continue;
          }
          this.feedApiToken = '';
          hilog.info(0x0, 'NativeBrowse', 'Fast subs continuation ended signal=%{public}s', marker.slice(0, 40));
          return;
        }
        this.feedApiToken = page.token;
        const known = new Set(before.cards.map(card => card.id));
        const fresh = page.cards.filter(card => !known.has(card.id));
        const additional = this.channelFastActive ? fresh.map((card: HomeCard): HomeCard => ({
          id: card.id, title: card.title, author: before.title || card.author,
          avatar: before.avatar || card.avatar, stats: card.stats, image: card.image,
          duration: card.duration, shorts: card.shorts, browsePath: card.browsePath
        })) : fresh;
        if (!additional.length) {
          emptyRounds++;
          if (!page.token || emptyRounds >= 2) {
            this.noMore = true;
            return;
          }
          await new Promise<void>(resolve => { setTimeout(resolve, 400); });
          continue;
        }
        const snapshot: BrowseSnapshot = {
          title: before.title, subtitle: before.subtitle, description: before.description, avatar: before.avatar,
          signedIn: before.signedIn, ready: before.ready, links: before.links, tabs: before.tabs,
          cards: before.cards.concat(additional), guideChannels: this.guideChannels
        };
        this.snapshot = snapshot;
        this.cache?.replaceBrowse(this.cacheKey(), snapshot).catch(() => {});
        if (!page.token) {
          this.noMore = true;
        }
        hilog.info(0x0, 'NativeBrowse', 'Fast subs appended=%{public}d total=%{public}d more=%{public}s',
          additional.length, snapshot.cards.length, String(Boolean(page.token)));
        return;
      }
    } catch (_) {
      this.feedApiToken = '';
    } finally {
      this.paging = false;
    }
  }

  private openCard(card: HomeCard): void {
    if (card.browsePath && isNativeBrowsePath(card.browsePath)) {
      this.onBrowse(card.browsePath, card.title);
    } else {
      this.onVideo(card);
    }
  }

  private selectChannelTab(link: BrowseLink): void {
    if (link.path === this.sourcePath() || !isNativeBrowsePath(link.path)) {
      return;
    }
    this.channelPath = link.path;
    this.snapshot = undefined;
    this.refresh();
  }

  private selectAllChannels(): void {
    if (!this.channelPath) {
      return;
    }
    this.channelPath = '';
    this.channelTabs = [];
    this.snapshot = undefined;
    this.refresh();
  }

  private selectGuideChannel(link: BrowseLink): void {
    const suffix = /\/(?:videos|shorts|streams|playlists|featured|releases|podcasts)$/.test(link.path) ? '' : '/videos';
    const target = link.path + suffix;
    if (target === this.channelPath || !isNativeBrowsePath(target)) {
      return;
    }
    this.channelPath = target;
    this.channelTabs = [];
    this.channelSubscribed = this.isRowChannel(this.normalizeChannel(target));
    this.snapshot = {
      title: link.title, subtitle: '', description: '', avatar: link.avatar,
      signedIn: true, ready: true, cards: [], links: [], guideChannels: this.guideChannels
    };
    this.refresh();
  }

  private mergeGuideChannels(list: BrowseLink[] | undefined): void {
    if (!list?.length) {
      return;
    }
    const index = new Map<string, number>();
    this.guideChannels.forEach((item: BrowseLink, position: number) => {
      const key = this.normalizeChannel(item.path);
      if (!index.has(key)) {
        index.set(key, position);
      }
    });
    let changed = false;
    const added: BrowseLink[] = [];
    for (const link of list) {
      if (!link.path) {
        continue;
      }
      const key = this.normalizeChannel(link.path);
      const existing = index.get(key);
      if (existing === undefined) {
        index.set(key, -1);
        added.push(link);
        changed = true;
      } else if (existing >= 0 && !this.guideChannels[existing].avatar && link.avatar) {
        this.guideChannels[existing] = link;
        changed = true;
      }
    }
    if (changed) {
      this.guideChannels = this.guideChannels.concat(added);
    }
  }

  private startChannelListFetch(): void {
    this.channelStage = 1;
    try {
      this.web.loadUrl(youtubeLocalizedUrl(BROWSE_ORIGIN + '/feed/channels'));
      this.schedule(this.generation, 0);
    } catch (_) {
      this.channelStage = 2;
    }
  }

  private readChannelList(data: BrowseSnapshot, attempt: number): void {
    const found = data.links.filter((link: BrowseLink): boolean =>
      /^\/(?:@|channel\/|c\/|user\/)/.test(link.path) && isNativeBrowsePath(link.path));
    const withAvatar = found.filter((link: BrowseLink): boolean => Boolean(link.avatar)).length;
    if (!(found.length && (withAvatar > 0 || attempt >= 8)) && attempt < 14) {
      this.schedule(this.generation, attempt + 1);
      return;
    }
    if (found.length || attempt >= 14) {
      this.channelForced = false;
      if (found.length) {
        this.mergeGuideChannels(found);
        this.promoteLastSubscribed();
        this.persistGuideChannels();
      }
      const sample = found.find((link: BrowseLink): boolean => Boolean(link.avatar))?.avatar.slice(0, 80) ?? 'EMPTY';
      hilog.info(0x0, 'NativeBrowse', 'Channel list fetched=%{public}d total=%{public}d avatars=%{public}d sample=%{public}s',
        found.length, this.guideChannels.length, withAvatar, sample);
      this.channelStage = 2;
      try {
        this.web.loadUrl(youtubeLocalizedUrl(BROWSE_ORIGIN + this.sourcePath()));
      } catch (_) {
        // The next interaction can reload the feed.
      }
    } else {
      this.schedule(this.generation, attempt + 1);
    }
  }

  private persistGuideChannels(): void {
    if (this.section !== 'subscriptions') {
      return;
    }
    const cache = this.cache;
    if (!cache) {
      return;
    }
    const key = this.path + '|' + youtubeLocaleParams();
    const write = (base: BrowseSnapshot | undefined): void => {
      if (!base) {
        return;
      }
      const updated: BrowseSnapshot = {
        title: base.title, subtitle: base.subtitle, description: base.description, avatar: base.avatar,
        signedIn: base.signedIn, ready: base.ready, cards: base.cards, links: base.links,
        tabs: base.tabs, guideChannels: this.guideChannels
      };
      cache.replaceBrowse(key, updated).catch(() => {});
    };
    if (!this.channelPath) {
      write(this.snapshot);
    } else {
      cache.readBrowse(key).then(feed => write(feed)).catch(() => {});
    }
  }

  /** 当前浏览的频道基础路径（/@x 或 /channel/UC…），非频道页返回空串。 */
  private channelBasePath(): string {
    const base = this.sourcePath().replace(/\/(?:videos|shorts|streams|playlists|featured|releases|podcasts)$/, '');
    return /^\/(?:@[^/?#\s]+|(?:channel|c|user)\/[A-Za-z0-9_.%-]+)$/.test(base) ? base : '';
  }

  private normalizeChannel(path: string): string {
    return path.replace(/\/(?:videos|shorts|streams|playlists|featured|releases|podcasts)$/, '');
  }

  private isRowChannel(base: string): boolean {
    return this.guideChannels.some((item: BrowseLink): boolean => this.normalizeChannel(item.path) === base);
  }

  private applySubscribeState(subscribed: boolean): void {
    const base = this.channelBasePath();
    this.channelSubscribed = subscribed;
    if (!base || this.section !== 'subscriptions') {
      return;
    }
    if (subscribed) {
      if (!this.isRowChannel(base) && this.snapshot) {
        const entry: BrowseLink = { title: this.snapshot.title, path: base, avatar: this.snapshot.avatar };
        this.guideChannels = [entry].concat(this.guideChannels);
        this.persistGuideChannels();
      }
    } else {
      const remaining = this.guideChannels.filter((item: BrowseLink): boolean => this.normalizeChannel(item.path) !== base);
      if (remaining.length !== this.guideChannels.length) {
        this.guideChannels = remaining;
        this.persistGuideChannels();
      }
    }
  }

  /** 在隐藏 WebView 中切换频道订阅：先尝试 DOM 点击，失败后降级到 Innertube API，再回读 DOM 验证。 */
  private async toggleSubscribe(): Promise<void> {
    const base = this.channelBasePath();
    if (this.subscribeBusy || !base || !this.snapshot?.signedIn || this.channelSubscribed === undefined) {
      return;
    }
    const generation = this.generation;
    const wasSubscribed = this.channelSubscribed === true;
    const target = !wasSubscribed;
    const script = wasSubscribed ? UNSUBSCRIBE_CHANNEL : SUBSCRIBE_CHANNEL;
    this.subscribeBusy = true;
    let acted = false;
    let apiOk = false;
    let flipped = false;
    let lastSignal = '';
    try {
      for (let attempt = 0; attempt < 14 && generation === this.generation; attempt++) {
        const signal = await this.web.runJavaScript(script);
        lastSignal = signal.slice(0, 60);
        if (signal.includes('api-ok')) {
          acted = true;
          apiOk = true;
          break;
        }
        if (signal.includes('api-started') || signal.includes('api-pending')
          || signal.includes('confirmed') || signal.includes('clicked') || signal.includes('menu-opened')) {
          acted = true;
        } else if (signal.includes('not-subscribed') || signal.includes('already-subscribed')) {
          acted = true;
          break;
        } else {
          break;
        }
        if (!flipped) {
          this.channelSubscribed = target;
          flipped = true;
        }
        await new Promise<void>(resolve => { setTimeout(resolve, 650); });
      }
      hilog.info(0x0, 'NativeBrowse', 'Subscribe phase1 acted=%{public}s api=%{public}s signal=%{public}s',
        String(acted), String(apiOk), lastSignal);
      if (!acted || generation !== this.generation) {
        return;
      }
      this.channelSubscribed = target;
      if (apiOk) {
        this.applySubscribeState(target);
        if (target) {
          this.markChannelSubscribed();
        }
        if (this.section !== 'subscriptions') {
          this.markSubscriptionsDirty();
        }
        hilog.info(0x0, 'NativeBrowse', 'Subscribe toggled to=%{public}s via api', String(target));
        return;
      }
      for (let attempt = 0; attempt < 14 && generation === this.generation; attempt++) {
        await new Promise<void>(resolve => { setTimeout(resolve, 800); });
        if (generation !== this.generation) {
          return;
        }
        const data = decodeNativeBrowse(await this.web.runJavaScript(this.browseScript()));
        if (data?.ready && data.subscribed !== undefined) {
          if (data.subscribed !== wasSubscribed) {
            this.applySubscribeState(data.subscribed);
            if (data.subscribed) {
              this.markChannelSubscribed();
            }
            if (this.section !== 'subscriptions') {
              this.markSubscriptionsDirty();
            }
            hilog.info(0x0, 'NativeBrowse', 'Subscribe toggled to=%{public}s', String(data.subscribed));
            return;
          }
          if (attempt >= 6) {
            break;
          }
        }
      }
      if (generation === this.generation) {
        hilog.info(0x0, 'NativeBrowse', 'Subscribe verify timeout, revert');
        this.channelSubscribed = wasSubscribed;
      }
    } catch (_) {
      // A navigation can interrupt the automation; keep the previous state.
    } finally {
      this.subscribeBusy = false;
    }
  }

  private onGuideChannelsChanged(): void {
    this.guideChipSource.replaceAll(this.guideChannels);
  }

  /** 订阅状态在别处（观看页/频道页）变化后，本订阅页实例强制网络刷新头像行与列表。 */
  private onSubscriptionsDirty(): void {
    if (this.section !== 'subscriptions') {
      return;
    }
    this.refresh(true);
  }

  /** 通知订阅页实例刷新：递增全局脏标记并失效订阅 Feed 磁盘缓存。 */
  private markSubscriptionsDirty(): void {
    AppStorage.setOrCreate('subscriptionsDirty', (AppStorage.get<number>('subscriptionsDirty') ?? 0) + 1);
    this.cache?.removeBrowse('/feed/subscriptions|' + youtubeLocaleParams()).catch(() => {});
  }

  /** 记录最近订阅的频道（路径+名称+头像），订阅页据此将其头像置顶。 */
  private markChannelSubscribed(): void {
    const base = this.channelBasePath();
    if (base) {
      AppStorage.setOrCreate('lastSubscribedChannel', base);
    }
    if (this.snapshot?.title) {
      AppStorage.setOrCreate('lastSubscribedTitle', this.snapshot.title);
    }
    if (this.snapshot?.avatar) {
      AppStorage.setOrCreate('lastSubscribedAvatar', this.snapshot.avatar);
    }
  }

  /** 将最近订阅的频道移到头像行最前（宽松匹配，未命中则前插），实现“新订阅靠前显示”。 */
  private promoteLastSubscribed(): void {
    if (this.section !== 'subscriptions') {
      return;
    }
    const base = (AppStorage.get<string>('lastSubscribedChannel') ?? '')
      .replace(/\/(?:videos|shorts|streams|playlists|featured|releases|podcasts)$/, '');
    const title = AppStorage.get<string>('lastSubscribedTitle') ?? '';
    const avatar = AppStorage.get<string>('lastSubscribedAvatar') ?? '';
    if (!base && !title) {
      return;
    }
    const fold = (value: string): string => value.trim().toLowerCase().replace(/\s+/g, ' ');
    const wanted = fold(title);
    const index = this.guideChannels.findIndex((item: BrowseLink): boolean =>
      (base !== '' && this.normalizeChannel(item.path) === base) ||
      (wanted !== '' && fold(item.title).indexOf(wanted) >= 0));
    if (index === 0) {
      return;
    }
    if (index > 0) {
      const promoted = this.guideChannels[index];
      const rest = this.guideChannels.slice(0, index).concat(this.guideChannels.slice(index + 1));
      this.guideChannels = [promoted].concat(rest);
      hilog.info(0x0, 'NativeBrowse', 'Promoted last subscribed channel=%{public}s', promoted.title);
      this.persistGuideChannels();
      return;
    }
    if (title && base) {
      const entry: BrowseLink = { title, path: base, avatar };
      this.guideChannels = [entry].concat(this.guideChannels);
      hilog.info(0x0, 'NativeBrowse', 'Inserted last subscribed channel=%{public}s base=%{public}s', title, base);
      this.persistGuideChannels();
      return;
    }
    hilog.info(0x0, 'NativeBrowse', 'Promote miss base=%{public}s title=%{public}s first=%{public}s',
      base, title, this.guideChannels.length ? this.guideChannels[0].title : '');
  }

  private guideChipKey(item: Object): string {
    const link = item as BrowseLink;
    return link.path + '|' + link.avatar;
  }

  private rows(): HomeCard[][] {
    const cards = this.snapshot?.cards ?? [];
    const result: HomeCard[][] = [];
    for (let offset = 0; offset < cards.length; offset += 2) {
      result.push(cards.slice(offset, offset + 2));
    }
    return result;
  }

  private onSnapshotChanged(): void {
    this.syncCardRows();
  }

  private onSectionChanged(): void {
    this.syncCardRows();
  }

  /** 把快照卡片同步进懒加载数据源（「我的」页不展示卡片流）。 */
  private syncCardRows(): void {
    this.cardRowSource.replaceAll(this.section === 'mine' ? [] : this.rows());
  }

  /** 取回懒加载行数据（IDataSource 项统一为 Object，这里还原成卡片数组）。 */
  private rowCards(item: Object): HomeCard[] {
    return item as HomeCard[];
  }

  @Builder
  guideAvatarChip(avatar: string, fallback: Resource, title: string, selected: boolean, onTap: () => void) {
    Column({ space: 5 }) {
      Stack() {
        if (avatar) {
          Image(avatar).width(56).height(56).borderRadius(28).objectFit(ImageFit.Cover)
        } else {
          Stack() {
            SymbolGlyph(fallback).fontSize(23).fontColor([selected ? this.accent : MUTED])
          }.width(56).height(56).borderRadius(28).backgroundColor($r('app.color.page_raised'))
        }
      }.padding(2).borderRadius(30).border({ width: 1.5, color: selected ? this.accent : Color.Transparent })
      Text(title).fontSize(11).fontColor(selected ? TEXT : MUTED).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: 66 })
    }.alignItems(HorizontalAlign.Center).onClick(() => onTap())
  }

  @Builder
  guideAvatarRow() {
    List({ space: 10 }) {
      ListItem() {
        this.guideAvatarChip('', $r('sys.symbol.square_grid_2x2'), tr('全部', this.uiLocale),
          !this.channelPath, () => this.selectAllChannels())
      }
      LazyForEach(this.guideChipSource, (item: Object) => {
        ListItem() {
          GuideChip({ link: item as BrowseLink, channelPath: this.channelPath,
            onChipTap: (link: BrowseLink) => this.selectGuideChannel(link) })
        }
      }, (item: Object): string => this.guideChipKey(item))
    }.listDirection(Axis.Horizontal)
    .width('100%').height(96)
    .cachedCount(4)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .padding({ left: 14, right: 16, top: 7, bottom: 8 })
  }

  @Builder
  linkButton(link: BrowseLink) {
    Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row({ space: 5 }) {
        if (link.avatar) {
          Image(link.avatar).width(24).height(24).borderRadius(12).objectFit(ImageFit.Cover)
        }
        Text(link.title).fontSize(13).fontColor(this.accent).maxLines(1)
      }.padding({ left: 11, right: 11 })
    }.height(37).backgroundColor($r('app.color.page_raised')).onClick(() => this.onBrowse(link.path, link.title))
  }

  private additionalLinks(): BrowseLink[] {
    const links = this.snapshot?.links ?? [];
    if (this.section === 'mine') {
      return links.filter(link => !['/feed/history', '/feed/playlists', '/feed/watch_later', '/playlist?list=WL']
        .includes(link.path) && link.path !== this.profileChannel()?.path);
    }
    if (this.section === 'subscriptions') {
      return links.filter(link => link.path !== '/feed/channels');
    }
    return links.filter(link => !this.channelTabs.some(tab => tab.path === link.path));
  }

  private profileChannel(): BrowseLink | undefined {
    return this.snapshot?.links.find(link => /^\/(?:@|channel\/|user\/|c\/)/.test(link.path) &&
      isNativeBrowsePath(link.path));
  }

  private openProfile(): void {
    const channel = this.profileChannel();
    if (channel) {
      this.onBrowse(channel.path, this.snapshot?.title || tr('个人详情', this.uiLocale));
    } else {
      this.onProfile(this.snapshot);
    }
  }

  @Builder
  profileHeader() {
    if (this.section === 'mine') {
      Stack() {
        Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Row({ space: 12 }) {
            if (this.snapshot?.avatar) {
              Image(this.snapshot?.avatar).width(52).height(52).borderRadius(13).objectFit(ImageFit.Cover)
            } else {
              Stack() {
                SymbolGlyph($r('sys.symbol.person')).fontSize(25).fontColor([MUTED])
              }.width(52).height(52).borderRadius(13).backgroundColor($r('app.color.page_raised'))
            }
            Column({ space: 3 }) {
              Text(this.snapshot?.title || tr('账号', this.uiLocale)).fontSize(20).fontWeight(FontWeight.Bold).fontColor(TEXT)
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              if (this.snapshot?.subtitle) {
                Text(this.snapshot.subtitle).fontSize(13).fontColor(MUTED).maxLines(1)
              }
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([MUTED])
          }.width('100%').padding({ left: 13, right: 15, top: 11, bottom: 11 })
        }.width('100%').padding(0).borderRadius(19).backgroundColor(Color.Transparent)
          .accessibilityText(tr('打开个人详情', this.uiLocale)).onClick(() => this.openProfile())
      }.width('100%').borderRadius(19).clip(true).backgroundColor($r('app.color.settings_group_surface'))
        .border({ width: 0.5, color: $r('app.color.settings_group_edge') })
    } else if (this.snapshot?.title || this.snapshot?.avatar) {
      Row({ space: 12 }) {
        if (this.snapshot?.avatar) {
          Image(this.snapshot?.avatar).width(52).height(52).borderRadius(26).objectFit(ImageFit.Cover)
        }
        Column({ space: 4 }) {
          if (this.snapshot?.title) {
            Text(this.snapshot?.title).fontSize(21).fontWeight(FontWeight.Bold).fontColor(TEXT)
          }
          if (this.snapshot?.subtitle) {
            Text(this.snapshot?.subtitle).fontSize(13).fontColor(MUTED).maxLines(2)
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        if (this.channelBasePath() && this.snapshot?.signedIn && this.channelSubscribed !== undefined) {
          Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
            if (this.subscribeBusy) {
              LoadingProgress().width(18).height(18).color(this.accent)
            } else if (this.channelSubscribed) {
              Row({ space: 5 }) {
                SymbolGlyph($r('sys.symbol.bell')).fontSize(14).fontColor([MUTED])
                Text(tr('已订阅', this.uiLocale)).fontSize(13).fontColor(MUTED)
              }
            } else {
              Text(tr('订阅频道', this.uiLocale)).fontSize(13).fontColor(Color.White)
            }
          }.height(34).padding({ left: 14, right: 14 })
          .backgroundColor(this.subscribeBusy || this.channelSubscribed ? $r('app.color.page_raised') : this.accent)
          .accessibilityText(this.channelSubscribed ? tr('已订阅', this.uiLocale) : tr('订阅频道', this.uiLocale))
          .onClick(() => {
            this.toggleSubscribe();
          })
        }
      }.width('100%')
    }
    if (this.snapshot?.description) {
      Text(this.snapshot?.description).fontSize(13).fontColor(MUTED).width('100%').maxLines(4)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    if (this.section === 'subscriptions' && this.snapshot?.signedIn && !this.guideChannels.length) {
      Row() {
        this.linkButton({ title: tr('全部频道', this.uiLocale), path: '/feed/channels', avatar: '' })
      }.width('100%')
    }
    if (this.channelTabs.length) {
      Scroll() {
        Row({ space: 7 }) {
          ForEach(this.channelTabs, (link: BrowseLink) => {
            Button(link.title, { type: ButtonType.Capsule }).height(35).fontSize(13)
              .padding({ left: 12, right: 12 })
              .fontColor(link.path === this.sourcePath() ? Color.White : TEXT)
              .backgroundColor(link.path === this.sourcePath() ? this.accent : $r('app.color.page_raised'))
              .onClick(() => this.selectChannelTab(link))
          }, (link: BrowseLink) => link.path)
        }.width('100%')
      }.width('100%').scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
    }
    if (this.additionalLinks().length) {
      Scroll() {
        Row({ space: 7 }) {
          ForEach(this.additionalLinks(), (link: BrowseLink) => {
            this.linkButton(link)
          }, (link: BrowseLink) => link.path)
        }
      }.width('100%').scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
    }
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Web({ src: '', controller: this.web })
        .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(true)
        .enableWebAVSession(false)
        .onControllerAttached(() => {
          this.web.setAudioMuted(true);
          this.refresh();
        })
        .onPageEnd(() => {
          if (this.busy) {
            this.schedule(this.generation, 0);
          }
        })
        .width('100%').height('100%').opacity(0).hitTestBehavior(HitTestMode.None)
        .accessibilityLevel('no-hide-descendants')
      Column() {
        if (this.section === 'subscriptions' && this.guideChannels.length) {
          this.guideAvatarRow()
        }
        Refresh({ refreshing: $$this.refreshing }) {
          List({ space: 13 }) {
          ListItem() {
            Column({ space: 13 }) {
              this.profileHeader()
              if (this.section === 'mine') {
                this.mineSettings()
              }
              if (this.section !== 'mine') {
                if (this.message) {
                  Row({ space: 8 }) {
                    Text(this.message).fontSize(14).fontColor(MUTED)
                    Button(tr('重试', this.uiLocale), { type: ButtonType.Capsule }).fontColor(this.accent).height(35)
                      .backgroundColor($r('app.color.page_raised')).onClick(() => this.refresh())
                  }.width('100%')
                }
                if (this.busy && !(this.snapshot?.cards.length || this.snapshot?.links.length)) {
                  LoadingProgress().width(28).height(28).color(this.accent).margin({ top: 30 })
                } else if (!this.snapshot?.cards.length && !this.snapshot?.links.length &&
                  !this.snapshot?.signedIn && this.section === 'subscriptions' && !this.message) {
                  Text(tr('登录后查看你订阅的频道', this.uiLocale)).fontSize(14).fontColor(MUTED)
                  Button(tr('登录', this.uiLocale), { type: ButtonType.Capsule }).height(39).fontColor(Color.White)
                    .backgroundColor(this.accent).onClick(() => this.onSignIn())
                } else if (!this.busy && this.snapshot && !this.snapshot.cards.length &&
                  !this.snapshot.links.length && !this.message) {
                  Text(this.section === 'search' ? tr('没有找到结果', this.uiLocale) : tr('暂无可显示的视频', this.uiLocale)).fontSize(14).fontColor(MUTED)
                }
              }
            }.width('100%').alignItems(HorizontalAlign.Start)
          }
          LazyForEach(this.cardRowSource, (item: Object) => {
            ListItem() {
              Row({ space: 10 }) {
                ForEach(this.rowCards(item), (card: HomeCard) => {
                  Column() { videoCard(card, () => this.openCard(card), 16 / 9, this.uiLocale) }.layoutWeight(1)
                }, (card: HomeCard) => card.id)
                if (this.rowCards(item).length === 1) {
                  Blank().layoutWeight(1)
                }
              }.width('100%').alignItems(VerticalAlign.Top)
            }
          }, (item: Object): string => this.rowCards(item).map((card: HomeCard): string => card.id).join('|'))
        }.width('100%').height('100%').scrollBar(BarState.Off)
          .cachedCount(4)
          .padding({ top: 13, left: 14, right: 14, bottom: this.bottomPadding })
          .onReachEnd(() => this.more())
          .onDidScroll((scrollOffset: number, _scrollState: ScrollState) => {
            this.onFeedScroll(scrollOffset);
          })
        }.width('100%').layoutWeight(1).onRefreshing(() => this.refresh(true))
      }.width('100%').height('100%')
    }.width('100%').height('100%').backgroundColor($r('app.color.page_surface'))
  }
}
