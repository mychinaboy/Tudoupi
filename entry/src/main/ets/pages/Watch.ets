import { tr } from '../i18n/UiLanguage';
import { isNativeBrowsePath } from '../feed/NativeBrowseData';
import { videoCard } from '../components/VideoCard';
import { InfoTabBar, InfoTabBarController } from '../components/InfoTabBar';
import { CommentCache } from '../player/CommentCache';
import { webview } from '@kit.ArkWeb';
import { image } from '@kit.ImageKit';
import { http } from '@kit.NetworkKit';
import { common, Want } from '@kit.AbilityKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { PiPWindow, uiMaterial, window } from '@kit.ArkUI';
import { displaySync } from '@kit.ArkGraphics2D';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { systemShare } from '@kit.ShareKit';
import { hilog } from '../utils/AppHilog';
import { FRAGMENT_FIXTURE, FRAGMENT_SOURCE, FRAGMENT_VIDEO_ID, NativeControlPlayer,
  probeNativeTakeover } from '../player/NativeTakeoverProbe';
import { ProxyHttp } from '../network/ProxyHttp';
import { util } from '@kit.ArkTS';
import { KeyCode } from '@kit.InputKit';
import { VideoDownload } from '../player/VideoDownload';
import { PlaybackProgress } from '../player/PlaybackProgress';
import { WatchHistory } from '../player/WatchHistory';
import { DEFAULT_QUALITY, SettingChoice, STREAM_QUALITIES, youtubeLocalizedUrl, youtubeLocaleParams } from '../player/PlaybackPreferences';
import { MpvControlPlayer } from '../player/MpvControlPlayer';
import { probeVideoHwDecoders } from '@yourpipe/libmpv-napi';
import { HdrSupport } from '../player/HdrSupport';
import { StoryboardThumbnails } from '../player/StoryboardThumbnails';
import { findActiveSubtitleText, parseJson3Subtitles, SubtitleCue } from '../player/SubtitleParser';
import { buildYoutubeCookie, fetchSubtitleTracks, fetchTrackCues, pickSubtitleTrack, pickOriginalTrack, SubtitleTrack, subtitleTrackLabel } from '../player/SubtitleTracks';
import { translateSubtitleCues } from '../player/SubtitleTranslator';
import { FragmentPlaylist } from '../player/FragmentPlaylist';
import { BackgroundPlayback } from '../player/BackgroundPlayback';
import { EMBED_ORIGIN, parseVideoId } from '../player/YouTubeLink';
import { WatchParams } from '../catalog/Models';
import { ShortsCounts } from '../feed/ShortsFeed';
import { decodeWatchComments, decodeWatchDetails, readWatchComments, readWatchDetails, readWatchReplies, RelatedVideo,
  postWatchComment, postWatchReply, requestWatchComments, toggleWatchAction, toggleWatchSubscribe, watchCommentAction,
  WatchCommentsPage, WatchDetails, WebComment }
  from '../player/WatchDetails';
import { HomeCache } from '../feed/HomeCache';
import { googleLanguageOf, translateCommentBatch } from '../player/CommentTranslate';
import { decodeLiveChatResult, decodeLiveChatToken, decodeLiveViewerCount, fetchLiveChat, LiveChatMessage,
  LiveChatPage, readLiveChatContinuation, readLiveViewerCount, sendLiveChatMessage } from '../player/LiveChat';
import { PIP_FRAME_SCRIPT, PIP_ORIGINS } from '../player/PictureInPicture';
import { isImmersiveMaterialSupported } from '../utils/ImmersiveCompat';
import { decodePlayer, playerPage, PlayerState, READ_PLAYER, StreamVideoFormat } from '../player/OfficialPlayer';
import { runDirectLinkProbeOnce, ProbeWebViewBridge, PLAYER_CAPTURE_HOOK_SCRIPT, SabrStreamSession,
  SabrVideoSpec, UmpPageReqDiag, sabrDecodeSeed } from '../player/DirectLinkProbe';

const TAG = 'VideoLink';
const BACKGROUND = '#000000';

const INK = $r('app.color.page_text');
const SURFACE = '#FFFFFF';
const SECONDARY = $r('app.color.page_secondary');
const PALE = $r('app.color.page_raised');
const COMMENT_PAGE_SIZE = 20;
const COMMENT_LINE = $r('app.color.page_rule');
const DETAIL_GLASS_BORDER = $r('app.color.glass_outline');
// 老设备不支持沉浸光感材质（材质表面渲染为透明）时，播放器控件回退的半透明遮罩底色。
const PLAYER_LEGACY_SCRIM = '#66000000';
const VIDEO_CONTROLS_TIMEOUT = 3500;
const CAPTION_SIZES: number[] = [-1, 0, 1, 2, 3];
const STATS_PANEL_WIDTH = 208;
const STATS_PANEL_MARGIN = 4;
const STATS_SPEED_SAMPLES_MAX = 60;

/** 已抓取/已翻译字幕缓存：同一视频重进、开关字幕、重选轨时免重复抓取+翻译。 */
const SUBTITLE_CACHE_LIMIT = 12;
const subtitleCueCache: Map<string, SubtitleCue[]> = new Map();
const subtitleCacheOrder: string[] = [];

function subtitleCacheKey(videoId: string, track: SubtitleTrack): string {
  return `${videoId}|${track.languageCode}|${track.kind}|${track.autoTranslated ? 'auto' : 'raw'}`;
}

function getSubtitleCache(videoId: string, track: SubtitleTrack): SubtitleCue[] | undefined {
  if (videoId.length === 0) {
    return undefined;
  }
  return subtitleCueCache.get(subtitleCacheKey(videoId, track));
}

function putSubtitleCache(videoId: string, track: SubtitleTrack, cues: SubtitleCue[]): void {
  if (videoId.length === 0 || cues.length === 0) {
    return;
  }
  const key = subtitleCacheKey(videoId, track);
  if (!subtitleCueCache.has(key)) {
    subtitleCacheOrder.push(key);
  }
  subtitleCueCache.set(key, cues);
  while (subtitleCacheOrder.length > SUBTITLE_CACHE_LIMIT) {
    const drop = subtitleCacheOrder.shift();
    if (drop !== undefined) {
      subtitleCueCache.delete(drop);
    }
  }
}

export class WatchNavigation {
  back: () => boolean = () => false;
  owner: string = '';
}

const SABR_QUALITY_ORDER: string[] = [
  'highres', 'hd2160', 'hd1440', 'hd1080', 'hd720', 'large', 'medium', 'small', 'tiny'
];

/** 静态兜底 itag（仅在 adaptiveFormats 尚未就绪时使用）：SABR 仅解析 MP4，>1080p 选 MP4 AV1，其余 AVC。 */
function sabrVideoItagOf(quality: string): number {
  switch (quality) {
    case 'highres':
      return 402; // 4320p AV1 MP4
    case 'hd2160':
      return 401; // 2160p AV1 MP4
    case 'hd1440':
      return 400; // 1440p AV1 MP4
    case 'hd720':
      return 136;
    case 'large':
      return 135;
    case 'medium':
      return 134;
    case 'small':
      return 133;
    case 'tiny':
      return 160;
    default:
      return 137;
  }
}

interface QualitySelection {
  quality: string;
  fps: number;
  hdr: number; // -1 = 未指定, 0 = SDR, 1 = HDR
}

function normalizeFpsBucket(fps: number): number {
  if (fps >= 55) {
    return 60;
  }
  if (fps >= 45) {
    return 50;
  }
  if (fps >= 27) {
    return 30;
  }
  if (fps >= 22) {
    return 24;
  }
  return fps > 0 ? Math.round(fps) : 30;
}

function parseQualityChoice(value: string): QualitySelection {
  if (value.startsWith('fmt:')) {
    const parts = value.split(':');
    const quality = parts[1] || 'hd1080';
    const fps = Number.parseInt(parts[2] || '0') || 0;
    const hdr = parts[3] === '1' ? 1 : (parts[3] === '0' ? 0 : -1);
    return { quality, fps, hdr };
  }
  return { quality: value && value !== 'auto' ? value : 'hd1080', fps: 0, hdr: -1 };
}

function baseQualityOf(value: string): string {
  if (!value || value === 'auto') {
    return '';
  }
  if (value.startsWith('fmt:')) {
    return value.split(':')[1] || '';
  }
  return value;
}

function nominalHeightOfQuality(quality: string): number {
  const found = STREAM_QUALITIES.find(option => option.value === quality);
  return found ? (Number.parseInt(found.label) || 0) : 0;
}

interface QualityBucket {
  quality: string;
  qualityIdx: number;
  fps: number;
  hdr: boolean;
  value: string;
}

/** 从片源真实 adaptiveFormats（MP4 + WebM）构建带帧率与 HDR 标签的画质菜单选项。 */
function buildQualityChoices(formats: StreamVideoFormat[], fallbackQualities?: string[]): SettingChoice[] {
  if (formats.length === 0) {
    if (!fallbackQualities || fallbackQualities.length === 0) {
      return [];
    }
    return STREAM_QUALITIES.filter(option => fallbackQualities.includes(option.value));
  }
  const fpsPerQuality = new Map<string, Set<number>>();
  const bucketMap = new Map<string, QualityBucket>();
  for (let i = 0; i < formats.length; i++) {
    const fmt = formats[i];
    const qIdx = SABR_QUALITY_ORDER.indexOf(fmt.quality);
    if (qIdx < 0) {
      continue;
    }
    const fpsBucket = normalizeFpsBucket(fmt.fps);
    let fpsSet = fpsPerQuality.get(fmt.quality);
    if (!fpsSet) {
      fpsSet = new Set<number>();
      fpsPerQuality.set(fmt.quality, fpsSet);
    }
    fpsSet.add(fpsBucket);
    const key = `fmt:${fmt.quality}:${fpsBucket}:${fmt.hdr ? 1 : 0}`;
    if (!bucketMap.has(key)) {
      bucketMap.set(key, {
        quality: fmt.quality,
        qualityIdx: qIdx,
        fps: fpsBucket,
        hdr: fmt.hdr,
        value: key
      });
    }
  }
  const buckets = Array.from(bucketMap.values());
  buckets.sort((a: QualityBucket, b: QualityBucket) => {
    if (a.qualityIdx !== b.qualityIdx) {
      return a.qualityIdx - b.qualityIdx;
    }
    if (a.hdr !== b.hdr) {
      return a.hdr ? -1 : 1;
    }
    return b.fps - a.fps;
  });
  const result: SettingChoice[] = [];
  for (let i = 0; i < buckets.length; i++) {
    const b = buckets[i];
    const baseLabel = STREAM_QUALITIES.find(o => o.value === b.quality)?.label ?? b.quality;
    let label = `${baseLabel} ${b.fps}fps`;
    if (b.hdr) {
      label += ' HDR';
    }
    result.push({ value: b.value, label });
  }
  return result;
}

function isCodecHwSupported(codec: string, hwAvc: boolean, hwVp9: boolean, hwAv1: boolean): boolean {
  if (codec === 'avc') {
    return hwAvc;
  }
  if (codec === 'vp9') {
    return hwVp9;
  }
  if (codec === 'av1') {
    return hwAv1;
  }
  return false;
}

/**
 * 按当前模式与设备能力过滤可选视频流：
 * - 设备不支持 HDR 时过滤掉 HDR 档位；
 * - 硬件解码开关开启（hwOnly=true）时只保留本机支持硬解的编码流；
 * - 硬件解码开关关闭（hwOnly=false，自动模式）时保留全部可软解流（VP9/AV1）。
 */
function filterEligibleFormats(formats: StreamVideoFormat[], hwOnly: boolean, hwAvc: boolean, hwVp9: boolean,
  hwAv1: boolean, supportsHdr: boolean): StreamVideoFormat[] {
  let result = supportsHdr ? formats : formats.filter((item: StreamVideoFormat) => !item.hdr);
  if (hwOnly) {
    const hwMatched = result.filter((item: StreamVideoFormat) =>
      isCodecHwSupported(item.codec, hwAvc, hwVp9, hwAv1));
    if (hwMatched.length > 0) {
      result = hwMatched;
    }
  }
  return result;
}

function toSabrVideoSpec(fmt: StreamVideoFormat): SabrVideoSpec {
  return {
    itag: fmt.itag,
    height: fmt.height > 0 ? fmt.height : nominalHeightOfQuality(fmt.quality),
    fps: fmt.fps > 0 ? fmt.fps : 0,
    hdr: fmt.hdr === true,
    container: fmt.container || 'mp4',
    codec: fmt.codec || '',
    lastModified: fmt.lastModified || '',
    xtags: fmt.xtags || ''
  };
}

/**
 * 从片源真实 adaptiveFormats（MP4 + WebM）中按目标画质（含精确帧率/HDR 选项）选最优 SABR 视频流：
 * - 精确档位（fmt:quality:fps:hdr）优先精确匹配帧率与 HDR；
 * - 目标画质不可用时向下找最近一档（仍无则向上找最近一档）；
 * - 同档位同时有 MP4 与 WebM 时优先 MP4（支持本地 HLS 无缝 seek），仅 WebM 时直接走 WebM 双轨播放；
 * - 开启硬解时优先设备支持硬解的编码，无硬解时仍允许拉取 >1080p 走软解。
 */
function selectSabrVideoFormat(formats: StreamVideoFormat[], qualityPref: string, hwAvc: boolean,
  hwVp9: boolean, hwAv1: boolean, hwOnly: boolean, preferHdr: boolean): SabrVideoSpec {
  const parsed = parseQualityChoice(qualityPref);
  const target = parsed.quality;
  // 仅硬解模式下，选流池严格限定为本机支持硬解的编码，绝不放行软解流。
  let pool = formats;
  if (hwOnly) {
    const hwPool = formats.filter((item: StreamVideoFormat) =>
      isCodecHwSupported(item.codec, hwAvc, hwVp9, hwAv1));
    if (hwPool.length > 0) {
      pool = hwPool;
    }
  }
  if (pool.length === 0) {
    const itag = sabrVideoItagOf(target);
    return {
      itag,
      height: nominalHeightOfQuality(target) || 1080,
      container: 'mp4',
      codec: itag >= 400 ? 'av1' : 'avc',
      lastModified: '',
      xtags: ''
    };
  }
  const targetIdx = SABR_QUALITY_ORDER.indexOf(target);
  const startIdx = targetIdx >= 0 ? targetIdx : SABR_QUALITY_ORDER.indexOf('hd1080');
  let candidates: StreamVideoFormat[] = [];
  for (let i = startIdx; i < SABR_QUALITY_ORDER.length; i++) {
    const level = SABR_QUALITY_ORDER[i];
    const matched = pool.filter((item: StreamVideoFormat) => item.quality === level);
    if (matched.length > 0) {
      candidates = matched;
      break;
    }
  }
  if (candidates.length === 0) {
    for (let i = startIdx - 1; i >= 0; i--) {
      const level = SABR_QUALITY_ORDER[i];
      const matched = pool.filter((item: StreamVideoFormat) => item.quality === level);
      if (matched.length > 0) {
        candidates = matched;
        break;
      }
    }
  }
  if (candidates.length === 0) {
    const itag = sabrVideoItagOf(target);
    return {
      itag,
      height: nominalHeightOfQuality(target) || 1080,
      container: 'mp4',
      codec: itag >= 400 ? 'av1' : 'avc',
      lastModified: '',
      xtags: ''
    };
  }
  if (parsed.hdr >= 0) {
    const wantHdr = parsed.hdr === 1;
    const hdrMatched = candidates.filter((item: StreamVideoFormat) => item.hdr === wantHdr);
    if (hdrMatched.length > 0) {
      candidates = hdrMatched;
    }
  }
  if (parsed.fps > 0) {
    const fpsMatched = candidates.filter((item: StreamVideoFormat) => normalizeFpsBucket(item.fps) === parsed.fps);
    if (fpsMatched.length > 0) {
      candidates = fpsMatched;
    }
  }
  const chosenLevel = candidates[0].quality;
  const isHighRes = chosenLevel === 'highres' || chosenLevel === 'hd2160' || chosenLevel === 'hd1440';
  let best = candidates[0];
  let bestScore = -1e9;
  for (let i = 0; i < candidates.length; i++) {
    const fmt = candidates[i];
    let score = 0;
    const hwSupported = isCodecHwSupported(fmt.codec, hwAvc, hwVp9, hwAv1);
    if (hwSupported) {
      score += 100;
    }
    if (!hwSupported) {
      // 软解场景优先 VP9（CPU 软解开销显著低于 AV1，即便 WebM 也优先于 AV1 MP4）。
      if (fmt.codec === 'vp9') {
        score += 50;
      } else if (fmt.codec === 'avc') {
        score += 40;
      } else if (fmt.codec === 'av1') {
        score += 5;
      }
      if (fmt.container === 'mp4') {
        score += 15;
      }
    } else {
      if (fmt.container === 'mp4') {
        score += 30;
      }
      if (isHighRes) {
        if (fmt.codec === 'vp9') {
          score += 10;
        } else if (fmt.codec === 'av1') {
          score += 5;
        }
      } else {
        if (fmt.codec === 'avc') {
          score += 20;
        } else if (fmt.codec === 'vp9') {
          score += 10;
        } else if (fmt.codec === 'av1') {
          score += 5;
        }
      }
    }
    if (parsed.hdr < 0 && (preferHdr ? fmt.hdr : !fmt.hdr)) {
      score += 15;
    }
    score += Math.min(fmt.fps > 0 ? fmt.fps : 30, 120) * 0.1;
    if (score > bestScore) {
      bestScore = score;
      best = fmt;
    }
  }
  return toSabrVideoSpec(best);
}

/** 首选 itag 起播失败时的 AVC 兜底流（优先从片源真实 MP4 AVC 流中取 ≤1080p 最高档，无则 137）。 */
function sabrFallbackAvcFormat(formats: StreamVideoFormat[], failedItag: number): SabrVideoSpec {
  const avcStart = SABR_QUALITY_ORDER.indexOf('hd1080');
  for (let i = avcStart; i < SABR_QUALITY_ORDER.length; i++) {
    const level = SABR_QUALITY_ORDER[i];
    const match = formats.find((item: StreamVideoFormat) =>
      item.quality === level && item.codec === 'avc' && item.container === 'mp4' && item.itag !== failedItag);
    if (match) {
      return toSabrVideoSpec(match);
    }
  }
  return { itag: 137, height: 1080, container: 'mp4', codec: 'avc', lastModified: '', xtags: '' };
}

@Component
struct ShortAction {
  @Prop icon: Resource;
  @Prop label: string;
  @Prop spoken: string;
  onPress: () => void = () => {};

  build() {
    Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Column({ space: 4 }) {
        SymbolGlyph(this.icon).fontSize(25).fontColor([SURFACE])
        Text(this.label).fontSize(11).fontColor(SURFACE).maxLines(1)
          .textShadow({ radius: 5, color: BACKGROUND, offsetY: 1 })
      }
    }.width(52).height(58).backgroundColor(Color.Transparent)
      .hitTestBehavior(HitTestMode.Block).accessibilityText(this.spoken).onClick(() => this.onPress())
  }
}

function fragmentPlayerPage(): string {
  return `<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
<style>html,body,video{margin:0;width:100%;height:100%;display:block;background:#000}</style>
<video playsinline autoplay src="${FRAGMENT_SOURCE}"></video>
<script>
const video = document.querySelector('video');
window.videoLinkPlayer = {
  state() {
    return { ready: video.readyState >= 2, state: video.paused ? 2 : 1, seconds: video.currentTime,
      duration: video.duration || 0, error: video.error?.code || 0, rate: 1, rates: [1], captionSize: -9,
      videoCodec:'avc', pipReady:false, pipStatus:'', pipDetail:'', pipSequence:0 };
  },
  setPlaying(playing) { if (playing) video.play().catch(() => {}); else video.pause(); return true; },
  seek(seconds) { if (Number.isFinite(seconds)) video.currentTime = seconds; }
};
</script>`;
}

@Component
export struct WatchPage {
  @StorageProp('uiLocale') @Watch('onUiLocaleChanged') uiLocale: string = 'zh-Hans';
  @Prop initialVideo: WatchParams;
  @Prop shortsCounts: ShortsCounts | undefined = undefined;
  @Prop @Watch('standbyChanged') standby: boolean = false;
  @Prop shortResume: number = 0;
  @Link @Watch('syncShortsWindow') minimized: boolean;
  @Link @Watch('syncShortsWindow') systemPip: boolean;
  @State @Watch('videoAspectChanged') videoAspect: number = 16 / 9;
  navigation: WatchNavigation = new WatchNavigation();
  onClose: () => void = () => {};
  onOpenRelated: (params: WatchParams) => void = () => {};
  onNextShort: () => boolean = () => false;
  onShortDragStart: () => boolean = () => false;
  onShortDragMove: (offset: number) => void = () => {};
  onShortDragEnd: (offset: number, velocity: number) => void = () => {};
  onShortDragCancel: () => void = () => {};
  private followingShortDrag: boolean = false;
  onVideoAspect: (aspect: number) => void = () => {};
  onPlaybackReady: (id: string) => void = () => {};
  onShortProgress: (id: string, seconds: number) => void = () => {};
  onOpenChannel: (path: string, title: string) => void = () => {};
  @State title: string = '视频';
  @StorageProp('inBackground') @Watch('backgroundChanged') inBackground: boolean = false;
  @StorageProp('videoLinkAccent') accent: string = '#16634F';
  @State playerError: string = '';
  @State playerReady: boolean = false;
  @State nativeVideoHeight: number = 0;
  @State supportedQualities: SettingChoice[] = [];
  @State requestedQuality: string = '';
  private previousQuality?: string;
  @State nativeVisible: boolean = false;
  @State isPlaying: boolean = false;
  @State isPaused: boolean = false;
  @State isWaitingToPlay: boolean = false;
  @State resuming: boolean = false;
  @State playbackTime: number = 0;
  @State duration: number = 0;
  @State dragging: boolean = false;
  @State seekPreview: number = 0;
  @State statsVisible: boolean = false;
  @State seekThumbnail: image.PixelMap | undefined = undefined;
  private storyboard?: StoryboardThumbnails;
  private storyboardVideoId: string = '';
  private seekThumbSeq: number = 0;
  private seekThumbBusy: boolean = false;
  @State statsDownloadSpeed: number = 0;
  @State statsCacheDuration: number = 0;
  @State statsVideoBitrate: number = 0;
  @State statsFps: number = 0;
  @State statsDroppedFrames: number = 0;
  @State statsResolution: string = '';
  @State statsDecoder: string = '';
  @State statsHdr: string = '';
  @State statsSuperResolution: string = '';
  @State statsPanelX: number = 12;
  @State statsPanelY: number = 48;
  @State statsPanelHeight: number = 0;
  @State playerAreaWidth: number = 0;
  @State playerAreaHeight: number = 0;
  @State statsSpeedSamples: number[] = [];
  private statsCanvasReady: boolean = false;
  private statsCanvasContext: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private statsDragOriginX: number = 0;
  private statsDragOriginY: number = 0;
  @State bufferedAhead: number = 0;
  private statsTimer: number = -1;
  private progressTrackWidth: number = 0;
  private progressDragOrigin: number = 0;
  private progressDragStartX: number = 0;
  private progressDragFine: boolean = false;
  @State usingDirectPlayer: boolean = false;
  @State fullscreen: boolean = false;
  @State videoControlsVisible: boolean = false;
  @State availableHeight: number = 0;
  @State availableWidth: number = 0;
  private shortsWindowActive: boolean = false;
  private shortsImmersive: boolean = false;
  private localCompleted: boolean = false;
  @State officialControls: boolean = false;
  @State menu: string = '';
  @State rate: number = 1;
  @State rates: number[] = [1];
  @State captionSize: number = -9;
  @State captionsRequested: boolean = false;
  @State subtitlesEnabled: boolean = AppStorage.get<boolean>('subtitlesEnabled') !== false;
  @State subtitleTracks: SubtitleTrack[] = [];
  @State subtitleCues: SubtitleCue[] = [];
  @State subtitleText: string = '';
  @State subtitleBusy: boolean = false;
  @State subtitleTrackLabel: string = '';
  @State subtitleFailed: boolean = false;
  private subtitleVideoId: string = '';
  private subtitleSeq: number = 0;
  private subtitlePotRetry: number = 0;
  private subtitleTimer: number = -1;
  private activeSubtitleTrack?: SubtitleTrack;
  private lastSubtitlePollPos: number = -1;
  private lastSubtitleWall: number = 0;
  @State channel: string = '';
  @State channelAvatar: string = '';
  private channelPath: string = '';
  @State description: string = '';
  @State descriptionOpen: boolean = false;
  @State subscribed: boolean = false;
  @State disliked: boolean = false;
  @State liveChat: boolean = false;
  @State related: RelatedVideo[] = [];
  @State views: string = '';
  @State likes: string = '';
  @State liked: boolean = false;
  @State likeBusy: boolean = false;
  @State feedback: string = '';
  @State downloadMounted: boolean = false;
  @State downloadPercent: number = 0;
  private downloadController: webview.WebviewController = new webview.WebviewController();
  private videoDownload?: VideoDownload;
  @State @Watch('onCommentsListChanged') comments: WebComment[] = [];
  @State commentsOpen: boolean = false;
  @State infoTab: number = 0;
  @State infoTabsIndex: number = 0;
  private infoTabsController: TabsController = new TabsController();
  private infoTabBarController: InfoTabBarController = new InfoTabBarController();
  @State replyParent: WebComment | undefined = undefined;
  @State @Watch('onRepliesListChanged') replies: WebComment[] = [];
  @State repliesHasMore: boolean = false;
  @State replyDraftTo: WebComment | undefined = undefined;
  @State replyDraft: string = '';
  @State commentFeedback: string = '';
  @State commentActionBusy: boolean = false;
  @State commentComposeOpen: boolean = false;
  @State commentDraft: string = '';
  @State commentsBusy: boolean = false;
  @State commentsHasMore: boolean = false;
  @State commentsRetry: boolean = false;
  @State commentCount: string = '';
  @State commentNotice: string = '';
  @State commentTranslations: Record<string, string> = {};
  @State commentShowOriginal: Record<string, boolean> = {};
  @State liveChatOpen: boolean = false;
  @State liveMessages: LiveChatMessage[] = [];
  @State liveChatBusy: boolean = false;
  @State liveChatNotice: string = '';
  @State liveChatFailed: boolean = false;
  @State liveFollowTail: boolean = true;
  @State liveOverlayOn: boolean = AppStorage.get<boolean>('liveOverlay') !== false;
  @State liveDraft: string = '';
  @State liveSendBusy: boolean = false;
  @State liveSendFeedback: string = '';
  @State liveViewers: string = '';
  private liveChatContinuation: string = '';
  private liveReloadContinuation: string = '';
  private liveChatVideoId: string = '';
  private liveChatRunning: boolean = false;
  private liveChatGeneration: number = 0;
  private liveChatTimer: number = -1;
  private liveFailures: number = 0;
  private liveReconnects: number = 0;
  private liveViewersReadAt: number = 0;
  private liveChatScroller: Scroller = new Scroller();
  private liveChatSenderController: webview.WebviewController = new webview.WebviewController();
  @State liveChatSenderReady: boolean = false;
  @State titleTranslation: string = '';
  @State titleShowOriginal: boolean = false;
  @State descriptionTranslation: string = '';
  @State descriptionShowOriginal: boolean = false;
  @StorageLink('autoTranslate') @Watch('onAutoTranslateChanged') autoTranslate: boolean = true;
  private titleTranslationBusy: boolean = false;
  private titleTranslatedSource: string = '';
  private descriptionTranslatedSource: string = '';
  private translationQueue: WebComment[] = [];
  private translatedCommentIds: Set<string> = new Set<string>();
  private failedCommentIds: Set<string> = new Set<string>();
  private translationsRunning: boolean = false;
  private translationRunId: number = 0;

  private transportGlass: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.ULTRA_THIN, materialColor: Color.Transparent,
    interactive: true, lightEffect: { color: Color.White }
  });
  // 设备不支持沉浸光感时，所有 systemMaterial 玻璃控件需回退到显式背景色，否则表面为全透明。
  private readonly glassSupported: boolean = isImmersiveMaterialSupported();
  private detailGlass: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.ULTRA_THIN, materialColor: Color.Transparent,
    colorInvert: true, applyShadow: false, interactive: true, lightEffect: { color: Color.White }
  });
  private playGlass: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.ULTRA_THIN, materialColor: Color.Transparent,
    interactive: true, lightEffect: { color: Color.White }
  });
  private commentGlass: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.THIN, materialColor: $r('app.color.comment_material'),
    interactive: true, applyShadow: false, lightEffect: {}
  });
  private menuGlass: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.THICK, materialColor: $r('app.color.popup_material'), lightEffect: {}
  });
  private infoScroller: Scroller = new Scroller();
  private commentsScroller: Scroller = new Scroller();
  private repliesScroller: Scroller = new Scroller();
  private commentCache?: CommentCache;
  private cache?: HomeCache;
  private detailsController: webview.WebviewController = new webview.WebviewController();
  private detailTimer: number = -1;
  private commentTimer: number = -1;
  private commentGeneration: number = 0;
  private detailGeneration: number = 0;
  private detailsReady: boolean = false;
  private subscribeDomStale: boolean = false;
  private videoAspectKnown: boolean = false;

  private params?: WatchParams;
  private origin: string = EMBED_ORIGIN;
  private controller: webview.WebviewController = new webview.WebviewController();
  private fullScreenExit?: FullScreenExitHandler;
  private nativeFullscreen: boolean = false;
  private pendingSeekUntil: number = 0;
  private restartingAudioForSeek: boolean = false;
  private resumeUntil: number = 0;
  private generation: number = 0;
  private timer: number = -1;
  private controlsTimer: number = -1;
  private playerTapTimer: number = -1;
  private pipBridgeReady: boolean = false;
  private progressStore?: PlaybackProgress;
  private historyStore?: WatchHistory;
  private checkpointAt: number = 0;
  private requestedStart: number = 0;
  private requestedAutoplay: boolean = true;
  private preferAvc: boolean = AppStorage.get<string>('mseSource') !== 'audio';
  private videoCodec: string = '';
  private backgroundPlayback?: BackgroundPlayback;
  private nativeControl?: NativeControlPlayer | MpvControlPlayer;
  private nativeSurface: XComponentController = new XComponentController();
  private nativeProgressAt: number = 0;
  private nativeStartAt: number = 0;
  private lastNativeProgress: number = 0;
  // 提前拉起标记：分片到达即创建暂停态 libmpv，启动窗口填满后再放行。
  private nativeEarlyStarted: boolean = false;
  private sourceIdled: boolean = false;
  private retriedNativePlayback: boolean = false;
  private nativeLoadRetries: number = 0;
  private liveQualityAdjusted: boolean = false;
  private liveBufferSince: number = 0;
  private liveBufferEpisodes: number[] = [];
  private liveQualityAt: number = 0;
  private liveStallTime: number = -1;
  private liveStallSince: number = 0;
  private playerLoadRetries: number = 0;
  private playerRetryTimer: number = -1;
  @State initialLoadDone: boolean = false;
  @State detailsAllowed: boolean = false;
  private detailsTimer: number = -1;
  private pendingUnmute: boolean = false;
  private readyReported: boolean = false;
  private webRecoveryUntil: number = 0;
  private nativeSurfaceId: string = '';
  private nativeSurfaceWidth: number = 0;
  private nativeSurfaceHeight: number = 0;
  private nativePip?: PiPWindow.PiPController;
  private openingNativePip: boolean = false;
  private pendingFragments?: Uint8Array;
  private readingFragments: boolean = false;
  private usingFragments: boolean = false;
  private relay?: FragmentPlaylist;
  private relayUrl: string = '';
  private audioRelayUrl: string = '';
  private relayTimelineBase: number = 0;
  private relaySuppressed: boolean = false;
  // SABR 原生会话（M2）：rolling 模式优先数据源；失败回落 MSE JS 探针路径。
  private sabrSession?: SabrStreamSession;
  private sabrFailed: boolean = false;
  private sabrStarting: boolean = false;
  private pumpingSabr: boolean = false;
  // 已用作 SABR 种子的捕获 URL：排除旧会话 init POST（SPA 换视频后数组仍残留）。
  private sabrSeedUrls: Set<string> = new Set<string>();
  // 开播后 JS 探针喂流抑制窗口截止：给 SABR 会话留出确定性拿 relay 槽的时间
  //（attempt 门 state=1 晚于首个喂流机会，若不抑制 JS 路径会抢先建 relay）。
  private sabrHoldUntil: number = 0;
  // SABR 硬解能力缓存与当前视频真实 adaptiveFormats 缓存。
  private sabrHwAvc: boolean = true;
  private sabrHwVp9: boolean = false;
  private sabrHwAv1: boolean = false;
  private sabrHwProbed: boolean = false;
  private sabrVideoFormats: StreamVideoFormat[] = [];
  private sabrVideoFormatsId: string = '';
  private relaySegmentsSeen: number = -1;
  private relaySegmentsAt: number = 0;
  private webTakeoverKept: boolean = false;
  private backgroundHandoffRequested: boolean = false;
  private foregroundHandoffAt: number = 0;
  private playbackStarted: boolean = false;
  private nextStarted: boolean = false;
  private pipSequence: number = 0;
  private artworkUrl: string = '';
  private mediaArtwork?: image.PixelMap;
  // LTPO 可变帧率协同（无 on('frame') 回调，零 JS 每帧开销）。
  private frameRateSync?: displaySync.DisplaySync;
  private frameRateRangeKey: string = '';
  // 原生 SABR 出画且页内播放器已暂停后，休眠隐藏 WebView 渲染进程以回收 ~13% CPU。
  private webRenderInactive: boolean = false;

  aboutToAppear(): void {
    const hostContext = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (hostContext) {
      this.cache = new HomeCache(hostContext);
    }
    if (this.initialVideo.shorts) {
      this.videoAspect = 9 / 16;
    }
    this.params = this.initialVideo;
    const selected = AppStorage.get<string>('mseVideo');
    if (selected) {
      this.params = { id: selected, title: '', kids: false };
      AppStorage.set<string>('mseVideo', '');
    }
    const fragmentMode = AppStorage.get<string>('mseSource');
    this.title = fragmentMode === 'youtube' ? 'Big Buck Bunny · © Blender Foundation · CC BY 3.0' :
      this.params?.title || '';
    if (!this.standby) {
      this.activatePlaybackContext();
    }
    if (this.params?.kids) {
      this.origin = 'https://www.youtube-nocookie.com';
    }
    if (AppStorage.get<boolean>('enableDirectLinkProbe') === true) {
      const bridge: ProbeWebViewBridge = {
        post: (url: string, jsonBody: string): Promise<string> => this.postViaMainWebView(url, jsonBody, 'dlPost'),
        fetchUrl: (url: string): Promise<string> => this.fetchViaMainWebView(url, 'dlFetch'),
        evalJs: (js: string): Promise<string> => this.evalInMainWebView(js),
        evalKick: (js: string): Promise<void> => this.kickInMainWebView(js)
      };
      runDirectLinkProbeOnce(this.params?.id ?? '', bridge);
    }
  }

  private activatePlaybackContext(): void {
    this.navigation.owner = this.initialVideo.id;
    this.navigation.back = () => this.handleBack();
    if (this.initialVideo.shorts) {
      this.shortsWindowActive = true;
      this.setShortsOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED);
      this.syncShortsWindow();
    }
    this.onVideoAspect(this.videoAspect);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context && this.params?.id && !this.backgroundPlayback) {
      this.progressStore = new PlaybackProgress(context);
      this.historyStore = new WatchHistory(context);
      if (!this.params.localPath) {
        this.commentCache = new CommentCache(context);
        this.readCommentPreview(this.params.id);
      } else {
        this.channel = this.params.localChannel || '';
      }
      this.backgroundPlayback = new BackgroundPlayback(context, this.params.id, playing => {
        if (playing && this.localCompleted) {
          this.openLocalVideo(0, true);
          return;
        }
        if (this.nativeControl?.isActive()) {
          this.requestedAutoplay = playing;
          this.nativeControl.setPlayingFromSession(playing);
          return;
        }
        if (this.usesNativePlayback()) {
          this.requestedAutoplay = playing;
          return;
        }
        this.controlPlayer(playing ? 'window.videoLinkPlayer?.setPlaying(true)' :
          'window.videoLinkPlayer?.setPlaying(false)');
      }, seconds => this.seekPlayback(seconds));
    }
  }

  private standbyChanged(): void {
    if (this.standby) {
      const native = this.nativeControl;
      const pip = this.nativePip;
      this.nativePip = undefined;
      pip?.stopPiP().catch(() => {});
      this.shortsWindowActive = false;
      this.shortsImmersive = false;
      this.stopLiveChat();
      this.liveChatSenderReady = false;
      try {
        // 被切走的页面：静音并暂停网页播放器，避免与当前视频出声/抢带宽。
        this.controller.setAudioMuted(true);
        this.controller.runJavaScript('window.videoLinkPlayer?.setPlaying(false)').catch(() => {});
      } catch (_) {
        // The web controller may not be attached (local playback).
      }
      if (this.nativeVisible && native?.isActive()) {
        this.onShortProgress(this.initialVideo.id, native.currentTime());
        native.setPlayingFromSession(false);
        if (native instanceof MpvControlPlayer) {
          native.setBackgroundPlayback(undefined);
        }
      }
      this.backgroundPlayback?.close();
      this.backgroundPlayback = undefined;
      return;
    }
    this.activatePlaybackContext();
    if (!this.usesNativePlayback()) {
      // 预加载的下一个短视频切入时：恢复声音并起播（由 pollPlayer 就绪后触发）。
      this.pendingUnmute = true;
      try {
        this.controller.setAudioMuted(false);
      } catch (_) {
        // The web controller may not be attached yet.
      }
    }
    const native = this.nativeControl;
    if (native instanceof MpvControlPlayer && native.isActive()) {
      native.setBackgroundPlayback(this.backgroundPlayback);
      this.requestedAutoplay = true;
      native.setPlayingFromSession(true);
      this.publishMediaPresentation();
      if (this.nativeVisible) {
        this.onPlaybackReady(this.initialVideo.id);
        hilog.info(0, 'Shorts', 'Promoted buffered media');
      }
    } else if (this.playerError) {
      this.manualPlayerRetry();
    }
  }

  private videoAspectChanged(): void {
    if (!this.standby) {
      this.onVideoAspect(this.videoAspect);
      this.syncShortsWindow();
    }
  }

  aboutToDisappear(): void {
    if (this.initialVideo.shorts && !this.standby && this.navigation.owner === this.initialVideo.id) {
      this.shortsWindowActive = false;
      if (this.fullscreen) {
        this.nativeFullscreen = false;
        this.setFullscreen(false);
      } else {
        this.syncShortsWindow();
      }
      this.setShortsOrientation(window.Orientation.UNSPECIFIED);
    }
    this.videoDownload?.cancel();
    if (this.initialVideo.shorts && this.nativeVisible && this.nativeControl?.isActive()) {
      this.onShortProgress(this.initialVideo.id, this.nativeControl.currentTime());
    }
    this.saveCheckpoint(true);
    this.stopPlayerPolling();
    if (this.detailsTimer >= 0) {
      clearTimeout(this.detailsTimer);
      this.detailsTimer = -1;
    }
    this.backgroundPlayback?.close();
    this.artworkUrl = '';
    this.mediaArtwork = undefined;
    this.pendingFragments = undefined;
    this.closeRelay();
    this.stopDetails();
    this.stopComments();
    this.stopLiveChat();
    this.resetCommentTranslations();
    clearTimeout(this.controlsTimer);
    clearTimeout(this.playerTapTimer);
    this.stopStatsPolling();
    this.stopDisplaySync();
    this.storyboard?.clear();
    this.storyboard = undefined;
    this.seekThumbnail = undefined;
    this.stopSubtitleTimer();
  }

  private publishMediaPresentation(): void {
    const artwork = this.mediaArtwork ?? (this.artworkUrl || undefined);
    this.backgroundPlayback?.setPresentation(this.title, this.channel, artwork);
    this.nativeControl?.setPresentation(this.title, this.channel, artwork);
  }

  private updateMediaArtwork(): void {
    const url = this.channelAvatar;
    if (/^https:\/\/(?:yt3\.ggpht\.com|yt3\.googleusercontent\.com|lh3\.googleusercontent\.com)\//i.test(url) &&
      url !== this.artworkUrl) {
      this.artworkUrl = url;
      this.mediaArtwork = undefined;
      this.loadMediaArtwork(url);
    }
    this.publishMediaPresentation();
  }

  private async loadMediaArtwork(url: string): Promise<void> {
    const request = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        expectDataType: http.HttpDataType.ARRAY_BUFFER, connectTimeout: 6000, readTimeout: 6000
      };
      ProxyHttp.applyProxyToOptions(options, url);
      const response = await request.request(url, options);
      const bytes = response.result;
      if (response.responseCode !== 200 || !(bytes instanceof ArrayBuffer) || bytes.byteLength > 1024 * 1024 ||
        url !== this.artworkUrl) {
        return;
      }
      const source = image.createImageSource(bytes);
      try {
        const artwork = await source.createPixelMap({ desiredSize: { width: 128, height: 128 } });
        if (this.artworkUrl === url) {
          this.mediaArtwork = artwork;
          this.publishMediaPresentation();
        } else {
          await artwork.release();
        }
      } finally {
        await source.release();
      }
    } catch (_) {
      // The session already has the creator's HTTPS artwork URI.
    } finally {
      request.destroy();
    }
  }

  private stopDetails(): void {
    this.detailGeneration++;
    if (this.detailTimer >= 0) {
      clearTimeout(this.detailTimer);
      this.detailTimer = -1;
    }
  }

  private beginDetails(): void {
    this.stopDetails();
    this.subscribeDomStale = false;
    this.loadDetails(this.detailGeneration, 0);
  }

  private async loadDetails(generation: number, attempt: number): Promise<void> {
    if (generation !== this.detailGeneration || !this.params?.id || !this.detailsReady) {
      return;
    }
    const id = this.params.id;
    try {
      if (this.comments.length === 0 && !this.commentNotice && attempt % 3 === 0) {
        await this.detailsController.runJavaScript(requestWatchComments(id));
      }
      const details = decodeWatchDetails(await this.detailsController.runJavaScript(readWatchDetails(id)));
      if (generation !== this.detailGeneration) {
        return;
      }
      if (details) {
        this.showDetails(details);
      }
    } catch (_) {
      // The page can still be loading the metadata and comment elements.
    }
    if (generation !== this.detailGeneration) {
      return;
    }
    const wantsComments = (!this.commentCount || this.comments.length === 0) && !this.commentNotice;
    if (attempt < 16 && (!this.title || !this.channel || !this.channelAvatar || !this.likes || !this.videoAspectKnown
      || (!this.views && !this.liveChat) || wantsComments)) {
      this.detailTimer = setTimeout(() => this.loadDetails(generation, attempt + 1), 650);
    }
  }

  private showDetails(details: WatchDetails): void {
    this.title = details.title || this.title;
    if (details.storyboard && this.params?.id && this.storyboardVideoId !== this.params.id) {
      this.storyboard?.clear();
      this.storyboard = new StoryboardThumbnails(details.storyboard);
      this.storyboardVideoId = this.params.id;
    }
    this.channel = details.channel;
    if (details.channelPath && isNativeBrowsePath(details.channelPath)) {
      this.channelPath = details.channelPath;
    }
    if (details.channelAvatar) {
      this.channelAvatar = details.channelAvatar;
    }
    this.updateMediaArtwork();
    this.description = details.description;
    this.scheduleTitleTranslation();
    this.subscribed = this.subscribeDomStale ? this.subscribed : details.subscribed;
    this.disliked = details.disliked;
    if (this.liveChat !== details.liveChat) {
      this.liveChat = details.liveChat;
      this.infoTabsIndex = this.indexOfInfoTab(this.infoTab);
      this.infoTabBarController.syncSettledIndex(this.infoTabsIndex);
    }
    this.related = details.related;
    this.views = details.views || this.views;
    if (details.videoAspect > 0 && Number.isFinite(details.videoAspect)) {
      this.videoAspectKnown = true;
      this.videoAspect = details.videoAspect;
    }
    this.likes = details.likes || this.likes;
    this.liked = details.liked;
    this.commentCount = details.commentCount || this.commentCount;
    this.commentNotice = details.commentNotice;
    if (!this.commentsOpen && this.comments.length < details.comments.length) {
      this.comments = details.comments;
    }
    this.maybeStartLiveChat();
  }

  private stopComments(): void {
    this.commentGeneration++;
    if (this.commentTimer >= 0) {
      clearTimeout(this.commentTimer);
      this.commentTimer = -1;
    }
    this.commentsBusy = false;
  }

  /** 直播检测到后启动实时聊天轮询（幂等：重复调用受运行态守卫）。 */
  private maybeStartLiveChat(): void {
    if (!this.liveChat || this.standby || !this.detailsReady || !this.params?.id) {
      return;
    }
    if (this.liveChatRunning && this.liveChatVideoId === this.params.id) {
      return;
    }
    this.startLiveChat();
  }

  private startLiveChat(): void {
    const id = this.params?.id || '';
    if (!id) {
      return;
    }
    this.stopLiveChat();
    this.liveChatVideoId = id;
    this.liveChatRunning = true;
    this.liveChatBusy = true;
    this.liveChatFailed = false;
    this.liveChatNotice = '';
    this.liveFailures = 0;
    this.liveReconnects = 0;
    this.liveViewers = '';
    this.liveViewersReadAt = 0;
    this.liveChatContinuation = '';
    this.liveReloadContinuation = '';
    this.connectLiveChat(this.liveChatGeneration, 0);
  }

  private retryLiveChat(): void {
    this.liveChatRunning = false;
    this.liveMessages = [];
    this.liveChatNotice = '';
    this.liveChatFailed = false;
    this.maybeStartLiveChat();
  }

  private stopLiveChat(): void {
    this.liveChatGeneration++;
    this.liveChatRunning = false;
    this.liveChatBusy = false;
    if (this.liveChatTimer >= 0) {
      clearTimeout(this.liveChatTimer);
      this.liveChatTimer = -1;
    }
  }

  /** 从隐藏 watch 页的 ytInitialData 里挖直播聊天 continuation，最多重试约 17 秒。 */
  private async connectLiveChat(generation: number, attempt: number): Promise<void> {
    if (generation !== this.liveChatGeneration || !this.detailsReady) {
      return;
    }
    try {
      const raw = await this.detailsController.runJavaScript(readLiveChatContinuation());
      const token = decodeLiveChatToken(raw);
      if (generation !== this.liveChatGeneration) {
        return;
      }
      if (attempt < 3 || token) {
        hilog.info(0x0, TAG, 'Live connect attempt=%{public}d raw=%{public}s tokenLen=%{public}d',
          attempt, raw.slice(0, 90), token.length);
      }
      if (token) {
        this.liveChatContinuation = token;
        this.liveChatBusy = false;
        hilog.info(0x0, TAG, 'Live chat connected for %{public}s', this.liveChatVideoId);
        this.refreshLiveViewers();
        this.pollLiveChat(generation);
        return;
      }
    } catch (_) {
      // The watch page can still be hydrating ytInitialData.
    }
    if (generation !== this.liveChatGeneration) {
      return;
    }
    if (attempt >= 19) {
      this.reconnectLiveChat(generation, tr('直播聊天暂不可用', this.uiLocale));
      return;
    }
    this.liveChatTimer = setTimeout(() => this.connectLiveChat(generation, attempt + 1), 900);
  }

  /**
   * 静默重连直播聊天：退避（4s/8s/12s）后重新挖 continuation，最多 3 轮；
   * 预算用尽才显示失败提示，期间界面保持"正在连接"不报错。
   */
  private reconnectLiveChat(generation: number, finalNotice: string): void {
    if (generation !== this.liveChatGeneration) {
      return;
    }
    if (this.liveReconnects >= 3) {
      this.stopLiveChat();
      this.liveChatBusy = false;
      this.liveChatFailed = true;
      this.liveChatNotice = finalNotice;
      return;
    }
    this.liveReconnects++;
    this.liveFailures = 0;
    const wait = Math.min(4000 * this.liveReconnects, 12000);
    hilog.warn(0x0, TAG, 'Live chat reconnecting, round %{public}d/3 in %{public}d ms',
      this.liveReconnects, wait);
    this.liveChatContinuation = '';
    this.liveChatBusy = true;
    this.liveChatFailed = false;
    this.liveChatNotice = '';
    this.liveChatTimer = setTimeout(() => {
      this.liveChatTimer = -1;
      this.connectLiveChat(generation, 0);
    }, wait);
  }

  /**
   * 在隐藏 watch 页 WebView 里执行 kick 脚本（结果写入 window 变量），
   * 轮询取回该变量（runJavaScriptExt 不等待 Promise，必须走变量中转）。
   */
  private async awaitDetailsScript(kick: string, token: string, iterations: number,
    controller?: webview.WebviewController): Promise<string> {
    const target = controller ?? this.detailsController;
    await target.runJavaScript(kick).catch((error: BusinessError) => Promise.reject(error));
    for (let i = 0; i < iterations; i++) {
      await new Promise<void>(resolve => { setTimeout(resolve, 200); });
      const result = await target.runJavaScriptExt('window.' + token)
        .catch((error: BusinessError) => Promise.reject(error));
      if (result.getType() !== webview.JsMessageType.STRING) {
        continue;
      }
      let text = '';
      try {
        text = result.getString();
      } catch (error) {
        const err = error as BusinessError;
        throw new Error(err.message ?? String(error));
      }
      if (text.startsWith('"')) {
        try {
          text = JSON.parse(text) as string;
        } catch (_) {
          continue;
        }
      }
      if (text) {
        return text;
      }
    }
    throw new Error('details script timeout');
  }

  /** 轮询 get_live_chat：追加新消息、应用删除、跟随返回的 continuation 与节奏。 */
  private async pollLiveChat(generation: number): Promise<void> {
    if (generation !== this.liveChatGeneration) {
      return;
    }
    const continuation = this.liveChatContinuation;
    if (!continuation) {
      return;
    }
    let wait = 2000;
    try {
      const raw = await this.awaitDetailsScript(fetchLiveChat(continuation), 'liveChatResult', 60);
      if (generation !== this.liveChatGeneration) {
        return;
      }
      const page = decodeLiveChatResult(raw);
      if (!page || page.status !== 'ok' || this.liveFailures > 0) {
        hilog.info(0x0, TAG,
          'Live poll result=%{public}s msgs=%{public}d fail=%{public}d',
          raw.slice(0, 100), page ? page.messages.length : -1, this.liveFailures);
      }
      if (!page || page.status === 'unavailable') {
        this.liveFailures++;
      } else if (page.status === 'invalid') {
        if (this.liveReloadContinuation && this.liveReloadContinuation !== continuation) {
          this.liveChatContinuation = this.liveReloadContinuation;
        } else {
          this.reconnectLiveChat(generation, tr('直播可能已结束', this.uiLocale));
          return;
        }
      } else {
        this.liveFailures = 0;
        this.liveReconnects = 0;
        this.applyLiveChatPage(page);
        this.refreshLiveViewers();
        if (page.continuation) {
          this.liveChatContinuation = page.continuation;
        }
        if (page.reloadContinuation) {
          this.liveReloadContinuation = page.reloadContinuation;
        }
        const timeout = page.timeoutMs > 0 ? page.timeoutMs : 2000;
        wait = Math.max(1200, Math.min(timeout, 6000));
      }
    } catch (_) {
      this.liveFailures++;
      hilog.warn(0x0, TAG, 'Live poll await failed, failures=%{public}d', this.liveFailures);
    }
    if (generation !== this.liveChatGeneration) {
      return;
    }
    if (this.liveFailures >= 20) {
      this.reconnectLiveChat(generation, tr('直播聊天暂不可用', this.uiLocale));
      return;
    }
    if (this.liveFailures > 0) {
      wait = Math.min(1500 * this.liveFailures, 12000);
    }
    this.liveChatTimer = setTimeout(() => this.pollLiveChat(generation), wait);
  }

  private applyLiveChatPage(page: LiveChatPage): void {
    const known = new Set<string>();
    for (const message of this.liveMessages) {
      known.add(message.id);
    }
    let next = this.liveMessages.slice();
    let changed = false;
    for (const message of page.messages) {
      if (!message.id || known.has(message.id)) {
        continue;
      }
      if (!message.message.trim() && !message.amount) {
        continue;
      }
      known.add(message.id);
      next.push(message);
      changed = true;
    }
    if (page.deletedIds.length > 0) {
      const dropped = new Set<string>();
      for (const id of page.deletedIds) {
        dropped.add(id);
      }
      const kept = next.filter((message: LiveChatMessage): boolean => !dropped.has(message.id));
      if (kept.length !== next.length) {
        next = kept;
        changed = true;
      }
    }
    while (next.length > 200) {
      next.shift();
    }
    if (!changed) {
      return;
    }
    this.liveMessages = next;
    if (this.liveFollowTail && this.liveChatOpen) {
      this.scrollLiveToBottom();
    }
  }

  private scrollLiveToBottom(): void {
    setTimeout(() => {
      try {
        this.liveChatScroller.scrollEdge(Edge.Bottom);
      } catch (_) {
        // The scroller may not be attached yet.
      }
    }, 50);
  }

  private openLiveChat(): void {
    this.liveChatOpen = true;
    this.liveFollowTail = true;
    this.liveSendFeedback = '';
    this.maybeStartLiveChat();
    if (this.liveMessages.length > 0) {
      this.scrollLiveToBottom();
    }
  }

  private closeLiveChat(): void {
    this.liveChatOpen = false;
    this.liveChatSenderReady = false;
    this.liveSendFeedback = '';
  }

  private liveOverlayMessages(): LiveChatMessage[] {
    return this.liveMessages.slice(-3);
  }

  private liveAuthorPrefix(message: LiveChatMessage): string {
    return message.author ? message.author + '：' : '';
  }

  private liveAuthorColor(message: LiveChatMessage): ResourceColor {
    return message.badge === 'OWNER' || message.badge === 'MODERATOR' ? this.accent : INK;
  }

  private toggleLiveOverlay(): void {
    this.liveOverlayOn = !this.liveOverlayOn;
    AppStorage.setOrCreate('liveOverlay', this.liveOverlayOn);
  }

  /** 定期从隐藏 watch 页读取实时在线人数（45s 一次，DOM 文本由 YouTube 页面自行刷新）。 */
  private async refreshLiveViewers(): Promise<void> {
    const now = Date.now();
    if (this.liveViewersReadAt > 0 && now - this.liveViewersReadAt < 45000) {
      return;
    }
    this.liveViewersReadAt = now;
    try {
      const raw = await this.detailsController.runJavaScript(readLiveViewerCount());
      const text = decodeLiveViewerCount(raw);
      if (text) {
        this.liveViewers = text;
      }
    } catch (_) {
      // The watch page may be reloading.
    }
  }

  private async sendLiveDraft(): Promise<void> {
    const message = this.liveDraft.trim();
    if (!message || this.liveSendBusy || !this.params?.id) {
      return;
    }
    if (!this.liveChatSenderReady) {
      this.liveSendFeedback = tr('聊天窗口加载中，请稍候', this.uiLocale);
      return;
    }
    this.liveSendBusy = true;
    this.liveSendFeedback = '';
    try {
      const status = await this.awaitDetailsScript(sendLiveChatMessage(message), 'liveSendResult', 85,
        this.liveChatSenderController);
      if (status === 'sent') {
        this.liveDraft = '';
        this.liveSendFeedback = tr('已发送', this.uiLocale);
        this.liveFollowTail = true;
        this.scrollLiveToBottom();
      } else if (status === 'sign-in') {
        this.liveSendFeedback = tr('登录后可发言', this.uiLocale);
      } else {
        this.liveSendFeedback = tr('暂时无法发送，请稍后再试', this.uiLocale);
      }
    } catch (_) {
      this.liveSendFeedback = tr('暂时无法发送，请稍后再试', this.uiLocale);
    } finally {
      this.liveSendBusy = false;
    }
  }

  private async readCommentPreview(id: string): Promise<void> {
    try {
      const cached = await this.commentCache?.read(id, '');
      if (!this.commentsOpen && !this.commentNotice && this.params?.id === id &&
        cached && cached.comments.length > this.comments.length) {
        this.comments = cached.comments;
        this.commentsHasMore = cached.hasMore;
      }
    } catch (_) {
      // Comments remain available from the web source when local storage is unavailable.
    }
  }

  /** 设置里切换“自动翻译”开关：开启时恢复翻译，关闭时清空译文显示原文。 */
  private onAutoTranslateChanged(): void {
    if (!this.autoTranslate) {
      this.titleTranslation = '';
      this.titleShowOriginal = false;
      this.titleTranslatedSource = '';
      this.descriptionTranslation = '';
      this.descriptionShowOriginal = false;
      this.descriptionTranslatedSource = '';
      this.resetCommentTranslations();
      return;
    }
    this.scheduleTitleTranslation();
    this.syncCommentTranslations();
  }

  private onUiLocaleChanged(): void {
    // 应用语言切换后旧译文失效，清空后按新目标语言重新自动翻译。
    this.resetCommentTranslations();
    this.syncCommentTranslations();
    this.titleTranslation = '';
    this.titleShowOriginal = false;
    this.titleTranslatedSource = '';
    this.descriptionTranslation = '';
    this.descriptionShowOriginal = false;
    this.descriptionTranslatedSource = '';
    this.scheduleTitleTranslation();
  }

  private onCommentsListChanged(): void {
    this.syncCommentTranslations();
  }

  private onRepliesListChanged(): void {
    this.syncCommentTranslations();
  }

  private resetCommentTranslations(): void {
    this.translationRunId++;
    this.translationQueue = [];
    this.translationsRunning = false;
    this.translatedCommentIds.clear();
    this.failedCommentIds.clear();
    this.commentTranslations = {};
    this.commentShowOriginal = {};
  }

  private syncCommentTranslations(): void {
    const all: WebComment[] = [];
    if (this.replyParent) {
      all.push(this.replyParent);
    }
    for (const comment of this.comments) {
      all.push(comment);
    }
    for (const reply of this.replies) {
      all.push(reply);
    }
    const next: Record<string, string> = {};
    const nextOriginal: Record<string, boolean> = {};
    for (const comment of all) {
      const value = this.commentTranslations[comment.id];
      next[comment.id] = value !== undefined ? value : '';
      nextOriginal[comment.id] = this.commentShowOriginal[comment.id] === true;
    }
    this.commentTranslations = next;
    this.commentShowOriginal = nextOriginal;
    this.scheduleCommentTranslations(all);
  }

  private scheduleCommentTranslations(list: WebComment[]): void {
    if (!this.autoTranslate) {
      return;
    }
    let queued = false;
    for (const comment of list) {
      if (!comment.id || !comment.message.trim() || this.translatedCommentIds.has(comment.id) ||
        this.failedCommentIds.has(comment.id) ||
        this.translationQueue.some((item: WebComment): boolean => item.id === comment.id)) {
        continue;
      }
      this.translationQueue.push(comment);
      queued = true;
    }
    if (queued) {
      this.drainTranslationQueue();
    }
  }

  private drainTranslationQueue(): void {
    if (this.translationsRunning) {
      return;
    }
    this.translationsRunning = true;
    const runId = this.translationRunId;
    const target = googleLanguageOf(this.uiLocale);
    const step = async (): Promise<void> => {
      while (runId === this.translationRunId) {
        // 整批一起翻译（内部再按字符预算分块），避免逐条请求被 gtx 429 风控。
        const batch: WebComment[] = [];
        while (batch.length < COMMENT_PAGE_SIZE && this.translationQueue.length > 0) {
          const comment = this.translationQueue.shift();
          if (comment) {
            this.translatedCommentIds.add(comment.id);
            batch.push(comment);
          }
        }
        if (batch.length === 0) {
          break;
        }
        let translated: string[] = [];
        try {
          translated = await translateCommentBatch(
            batch.map((item: WebComment): string => item.message), target);
        } catch (_) {
          for (const comment of batch) {
            this.failedCommentIds.add(comment.id);
          }
        }
        if (runId !== this.translationRunId) {
          return;
        }
        for (let i = 0; i < batch.length; i++) {
          this.commentTranslations[batch[i].id] = i < translated.length ? translated[i] : '';
        }
      }
      this.translationsRunning = false;
    };
    step();
  }

  /** 评论区主文案：默认译文，点"显示原文"后切回原文。 */
  private commentBodyText(comment: WebComment): string {
    const translated = this.commentTranslations[comment.id];
    if (translated && !this.commentShowOriginal[comment.id]) {
      return translated;
    }
    return comment.message;
  }

  private toggleCommentOriginal(id: string): void {
    this.commentShowOriginal[id] = !(this.commentShowOriginal[id] === true);
  }

  /** 手动翻译单条评论：开关关闭时由评论旁“翻译”按钮触发，失败后可重试。 */
  private translateCommentManually(comment: WebComment): void {
    if (!comment.id || !comment.message.trim() ||
      this.commentTranslations[comment.id] ||
      this.translationQueue.some((item: WebComment): boolean => item.id === comment.id) ||
      (this.translatedCommentIds.has(comment.id) && !this.failedCommentIds.has(comment.id))) {
      return;
    }
    this.failedCommentIds.delete(comment.id);
    this.translationQueue.push(comment);
    this.drainTranslationQueue();
  }

  /** 视频标题自动翻译：与评论共用引擎调度（LLM 优先，gtx 兜底）。manual=true 时由“翻译”按钮触发，不受开关限制。简介随标题同一批一起翻译。 */
  private scheduleTitleTranslation(manual: boolean = false): void {
    if (!manual && !this.autoTranslate) {
      return;
    }
    const titleSource = this.title.trim();
    const descSource = this.description.trim();
    const titlePending = titleSource !== '' && titleSource !== this.titleTranslatedSource;
    const descPending = descSource !== '' && descSource !== this.descriptionTranslatedSource;
    if (this.titleTranslationBusy || (!titlePending && !descPending)) {
      return;
    }
    this.titleTranslationBusy = true;
    const batch: string[] = [];
    if (titlePending) {
      this.titleTranslatedSource = titleSource;
      batch.push(titleSource);
    }
    if (descPending) {
      this.descriptionTranslatedSource = descSource;
      batch.push(descSource);
    }
    const target = googleLanguageOf(this.uiLocale);
    translateCommentBatch(batch, target).then((translated: string[]) => {
      this.titleTranslationBusy = false;
      let index = 0;
      if (titlePending) {
        const value = translated.length > index ? translated[index].trim() : '';
        index++;
        if (this.title.trim() === titleSource && value && value !== titleSource) {
          this.titleTranslation = value;
          this.titleShowOriginal = false;
        }
      }
      if (descPending) {
        const value = translated.length > index ? translated[index].trim() : '';
        if (this.description.trim() === descSource && value && value !== descSource) {
          this.descriptionTranslation = value;
          this.descriptionShowOriginal = false;
        }
      }
    }).catch(() => {
      this.titleTranslationBusy = false;
    });
  }

  /** 视频标题主文案：默认译文，点"显示原文"后切回原文。 */
  private displayTitle(): string {
    if (this.titleTranslation && !this.titleShowOriginal) {
      return this.titleTranslation;
    }
    return this.title;
  }

  private toggleTitleOriginal(): void {
    this.titleShowOriginal = !this.titleShowOriginal;
  }

  /** 简介主文案：默认译文，点"显示原文"后切回原文。 */
  private displayDescription(): string {
    if (this.descriptionTranslation && !this.descriptionShowOriginal) {
      return this.descriptionTranslation;
    }
    return this.description;
  }

  private toggleDescriptionOriginal(): void {
    this.descriptionShowOriginal = !this.descriptionShowOriginal;
  }

  private openComments(): void {
    this.failedCommentIds.clear();
    this.commentsOpen = true;
    this.replyParent = undefined;
    this.restoreComments();
  }

  /** 评论入口统一走这里：全屏展开覆盖层，竖屏切到评论标签页。 */
  private openCommentsEntry(): void {
    if (this.fullscreen) {
      this.openComments();
      return;
    }
    this.selectInfoTab(1);
  }

  private closeComments(): void {
    this.stopComments();
    this.cancelReply();
    this.commentComposeOpen = false;
    this.commentDraft = '';
    this.commentFeedback = '';
    this.replyParent = undefined;
    this.commentsOpen = false;
    this.commentsRetry = false;
  }

  /** Tabs 可见页序号 → 逻辑标签：非直播时无直播聊天页，序号 2 对应逻辑标签 3(推荐)。 */
  private infoTabOfIndex(index: number): number {
    return this.liveChat || index < 2 ? index : index + 1;
  }

  /** 逻辑标签 → Tabs 可见页序号。 */
  private indexOfInfoTab(tab: number): number {
    return this.liveChat || tab < 2 ? tab : tab - 1;
  }

  /** 标签点击入口：Tabs 已挂载时走 changeIndex 动画切换（onAnimationStart/onContentDidScroll 实时联动指示条，onChange 同步业务态）。 */
  private selectInfoTab(tab: number): void {
    const targetIndex = this.indexOfInfoTab(tab);
    if (tab === this.infoTab && targetIndex === this.infoTabBarController.currentVisualIndex()) {
      return;
    }
    try {
      this.infoTabsController.changeIndex(targetIndex);
      return;
    } catch (_) {
      // Tabs 未挂载（全屏/最小化）：直接切状态，infoTabsIndex 由 switchInfoTab 对齐，重新挂载时恢复。
    }
    this.switchInfoTab(tab);
  }

  /** 详情区标签页切换：0 简介 / 1 评论 / 2 直播聊天 / 3 推荐；离开评论/直播页时停止其轮询。 */
  private switchInfoTab(tab: number): void {
    const settledIndex = this.indexOfInfoTab(tab);
    if (tab === this.infoTab) {
      this.infoTabBarController.syncSettledIndex(settledIndex);
      return;
    }
    const previous = this.infoTab;
    this.infoTab = tab;
    this.infoTabsIndex = settledIndex;
    this.infoTabBarController.syncSettledIndex(settledIndex);
    if (previous === 1 && tab !== 1) {
      this.closeComments();
    }
    if (previous === 2 && tab !== 2) {
      this.closeLiveChat();
    }
    if (tab === 1) {
      this.openComments();
    } else if (tab === 2) {
      this.openLiveChat();
    }
  }

  private commentCountSuffix(): string {
    if (this.commentCount && !['评论', '評論'].includes(this.commentCount)) {
      return ' ' + this.commentCount;
    }
    return '';
  }

  private copyDescription(): void {
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.description);
    pasteboard.getSystemPasteboard().setData(data)
      .then(() => { this.feedback = tr('简介已复制', this.uiLocale); })
      .catch(() => { this.feedback = tr('复制失败', this.uiLocale); });
  }

  private openReplies(parent: WebComment): void {
    this.failedCommentIds.clear();
    this.stopComments();
    this.replies = [];
    this.repliesHasMore = false;
    this.replyParent = parent;
    this.restoreComments(parent);
  }

  private backToComments(): void {
    this.stopComments();
    this.cancelReply();
    this.commentFeedback = '';
    this.replyParent = undefined;
    this.commentsRetry = false;
    if (this.comments.length < COMMENT_PAGE_SIZE && !this.commentNotice) {
      this.loadCommentPage(COMMENT_PAGE_SIZE);
    }
  }

  private async restoreComments(parent?: WebComment): Promise<void> {
    this.allowDetails();
    this.stopComments();
    this.commentsBusy = true;
    this.commentsRetry = false;
    const generation = this.commentGeneration;
    const id = this.params?.id || '';
    try {
      const cached = await this.commentCache?.read(id, parent?.id || '');
      if (generation !== this.commentGeneration) {
        return;
      }
      if (cached && cached.comments.length >= (parent ? this.replies.length : this.comments.length)) {
        this.showCommentPage(cached, parent);
        hilog.info(0x0, TAG, 'Read %{public}d cached %{public}s', cached.comments.length, parent ? 'replies' : 'comments');
      }
    } catch (_) {
      // Continue with a refresh from YouTube.
    }
    if (generation === this.commentGeneration) {
      const target = Math.max(COMMENT_PAGE_SIZE, parent ? this.replies.length : this.comments.length);
      this.pollComments(id, target, generation, 0, parent);
    }
  }

  private loadCommentPage(target: number): void {
    if (!this.commentsOpen || this.commentsBusy || !this.params?.id) {
      return;
    }
    this.commentsBusy = true;
    this.commentsRetry = false;
    this.pollComments(this.params.id, target, this.commentGeneration, 0, this.replyParent);
  }

  private showCommentPage(page: WatchCommentsPage, parent?: WebComment): void {
    if (parent) {
      this.replies = page.comments;
      this.repliesHasMore = page.hasMore;
    } else {
      this.comments = page.comments;
      this.commentsHasMore = page.hasMore;
    }
  }

  private async pollComments(id: string, target: number, generation: number, attempt: number,
    parent?: WebComment): Promise<void> {
    if (!this.commentsOpen || this.commentGeneration !== generation) {
      return;
    }
    try {
      const requestMore = attempt % 3 === 0;
      const script = parent ? readWatchReplies(id, parent, target, requestMore) :
        readWatchComments(id, target, requestMore);
      const page = this.detailsReady ? decodeWatchComments(await this.detailsController.runJavaScript(script)) : undefined;
      if (this.commentGeneration !== generation) {
        return;
      }
      if (page) {
        if (page.comments.length >= (parent ? this.replies.length : this.comments.length)) {
          this.showCommentPage(page, parent);
        }
        if (page.comments.length >= target || (page.comments.length > 0 && !page.hasMore && attempt >= 2)) {
          this.showCommentPage(page, parent);
          this.commentsBusy = false;
          this.commentCache?.write(id, parent?.id || '', page).catch(() => {});
          hilog.info(0x0, TAG, 'Loaded %{public}d %{public}s, more=%{public}s',
            page.comments.length, parent ? 'replies' : 'comments', page.hasMore ? 'yes' : 'no');
          return;
        }
        if (requestMore && parent && !page.comments.length) {
          // Rehydrate the source thread if the user opened it from a cached later page.
          await this.detailsController.runJavaScript(readWatchComments(id, Math.max(target, this.comments.length), true));
        }
      } else if (parent && this.detailsReady && requestMore) {
        await this.detailsController.runJavaScript(readWatchComments(id, this.comments.length, true));
      }
    } catch (_) {
      // The web source builds comment continuations asynchronously.
    }
    if (this.commentGeneration !== generation) {
      return;
    }
    if (attempt >= 14 || (!parent && this.commentNotice)) {
      this.commentsBusy = false;
      this.commentsRetry = parent ? this.repliesHasMore || this.replies.length === 0 :
        !this.commentNotice && (this.commentsHasMore || this.comments.length === 0);
      return;
    }
    this.commentTimer = setTimeout(() => this.pollComments(id, target, generation, attempt + 1, parent), 500);
  }

  private async reactToComment(comment: WebComment, action: string): Promise<void> {
    if (!this.params?.id || this.commentActionBusy) {
      return;
    }
    const generation = this.commentGeneration;
    this.commentActionBusy = true;
    this.commentFeedback = '';
    try {
      const result = await this.detailsController.runJavaScript(watchCommentAction(this.params.id, comment.id, action));
      if (generation !== this.commentGeneration) {
        return;
      }
      if (result.includes('sent')) {
        const parent = this.replyParent;
        if (parent?.id === comment.id) {
          const raw = await this.detailsController.runJavaScript(readWatchComments(this.params.id,
            Math.max(COMMENT_PAGE_SIZE, this.comments.length), false));
          const fresh = decodeWatchComments(raw)?.comments.find(item => item.id === parent.id);
          if (fresh && generation === this.commentGeneration) {
            this.replyParent = fresh;
          }
        } else {
          this.loadCommentPage(Math.max(COMMENT_PAGE_SIZE, parent ? this.replies.length : this.comments.length));
        }
      } else {
        this.commentFeedback = result.includes('sign-in') ? tr('登录后可互动', this.uiLocale) : tr('暂时无法操作这条评论', this.uiLocale);
      }
    } catch (_) {
      if (generation === this.commentGeneration) {
        this.commentFeedback = tr('暂时无法操作这条评论', this.uiLocale);
      }
    } finally {
      this.commentActionBusy = false;
    }
  }

  private beginReply(comment: WebComment): void {
    if (!this.replyParent) {
      this.openReplies(comment);
    }
    this.replyDraftTo = comment;
    this.replyDraft = '';
    this.commentFeedback = '';
  }

  private cancelReply(): void {
    this.replyDraft = '';
    this.replyDraftTo = undefined;
  }

  private async submitReply(): Promise<void> {
    const recipient = this.replyDraftTo;
    const message = this.replyDraft.trim();
    if (!recipient || !message || this.commentActionBusy || !this.params?.id) {
      return;
    }
    const generation = this.commentGeneration;
    this.commentActionBusy = true;
    try {
      // runJavaScriptExt 不等待脚本返回的 Promise，统一走 kick + window 变量轮询。
      const status = await this.awaitDetailsScript(postWatchReply(this.params.id, recipient.id, message),
        'watchReplyResult', 85);
      if (generation !== this.commentGeneration) {
        return;
      }
      if (status === 'sent') {
        this.cancelReply();
        this.commentFeedback = tr('已提交', this.uiLocale);
        this.loadCommentPage(Math.max(COMMENT_PAGE_SIZE, this.replies.length));
      } else if (status === 'sign-in') {
        this.commentFeedback = tr('登录后可回复', this.uiLocale);
      } else {
        this.commentFeedback = tr('暂时无法发送回复，草稿已保留', this.uiLocale);
      }
    } catch (_) {
      if (generation === this.commentGeneration) {
        this.commentFeedback = tr('暂时无法发送回复，草稿已保留', this.uiLocale);
      }
    } finally {
      this.commentActionBusy = false;
    }
  }

  private cancelComment(): void {
    this.commentDraft = '';
    this.commentComposeOpen = false;
  }

  /** 评论区顶层"发表评论"：借助隐藏 watch 页的 simplebox 编辑器代发。 */
  private async submitComment(): Promise<void> {
    const message = this.commentDraft.trim();
    if (!message || this.commentActionBusy || !this.params?.id) {
      return;
    }
    const generation = this.commentGeneration;
    this.commentActionBusy = true;
    try {
      const status = await this.awaitDetailsScript(postWatchComment(this.params.id, message),
        'watchCommentResult', 85);
      if (generation !== this.commentGeneration) {
        return;
      }
      if (status === 'sent') {
        this.cancelComment();
        this.commentFeedback = tr('已提交', this.uiLocale);
        this.loadCommentPage(COMMENT_PAGE_SIZE);
      } else if (status === 'sign-in') {
        this.commentFeedback = tr('登录后可评论', this.uiLocale);
      } else {
        this.commentFeedback = tr('暂时无法发布评论，草稿已保留', this.uiLocale);
      }
    } catch (_) {
      if (generation === this.commentGeneration) {
        this.commentFeedback = tr('暂时无法发布评论，草稿已保留', this.uiLocale);
      }
    } finally {
      this.commentActionBusy = false;
    }
  }

  private async interact(action: string): Promise<void> {
    if (action === 'subscribe') {
      await this.toggleWatchSubscribeState();
      return;
    }
    if (this.likeBusy || !this.params?.id) {
      return;
    }
    if (!this.detailsReady) {
      this.feedback = tr('正在连接，请稍后再试。', this.uiLocale);
      return;
    }
    const label = action === 'subscribe' ? tr('订阅', this.uiLocale) : (action === 'dislike' ? tr('点踩', this.uiLocale) : tr('点赞', this.uiLocale));
    this.feedback = '';
    this.likeBusy = true;
    try {
      const result = await this.detailsController.runJavaScript(toggleWatchAction(this.params.id, action));
      if (result === '"sign-in"' || result === 'sign-in') {
        this.feedback = tr('登录后可以', this.uiLocale) + label + '。';
      } else if (result === '"sent"' || result === 'sent') {
        const previous = this.interactionState(action);
        for (let attempt = 0; attempt < 4; attempt++) {
          await new Promise<void>(resolve => { setTimeout(resolve, 350); });
          const updated = decodeWatchDetails(
            await this.detailsController.runJavaScript(readWatchDetails(this.params.id)));
          if (updated) {
            this.showDetails(updated);
            if (this.interactionState(action) !== previous) {
              return;
            }
          }
        }
        this.feedback = tr('暂未确认', this.uiLocale) + label + tr('状态。', this.uiLocale);
      } else {
        this.feedback = tr('暂时无法处理', this.uiLocale) + label + '。';
      }
    } catch (_) {
      this.feedback = tr('暂时无法处理', this.uiLocale) + label + '。';
    } finally {
      this.likeBusy = false;
    }
  }

  private interactionState(action: string): boolean {
    if (action === 'subscribe') {
      return this.subscribed;
    }
    return action === 'dislike' ? this.disliked : this.liked;
  }

  /** 观看页订阅双向切换：DOM 按压优先、Innertube API 降级，成功后失效订阅 Feed 缓存。 */
  private async toggleWatchSubscribeState(): Promise<void> {
    const videoId = this.params?.id;
    if (this.likeBusy || !videoId) {
      return;
    }
    if (!this.detailsReady) {
      this.feedback = tr('正在连接，请稍后再试。', this.uiLocale);
      return;
    }
    const wasSubscribed = this.subscribed;
    const wantSub = !wasSubscribed;
    const label = tr('订阅', this.uiLocale);
    this.feedback = '';
    this.likeBusy = true;
    let acted = false;
    let apiOk = false;
    let flipped = false;
    let lastSignal = '';
    try {
      for (let attempt = 0; attempt < 14; attempt++) {
        if (this.params?.id !== videoId) {
          return;
        }
        const signal = await this.detailsController.runJavaScript(toggleWatchSubscribe(videoId, wantSub));
        lastSignal = signal.slice(0, 60);
        if (signal.includes('sign-in')) {
          this.feedback = tr('登录后可以', this.uiLocale) + label + '。';
          return;
        }
        if (signal.includes('api-ok')) {
          acted = true;
          apiOk = true;
          break;
        }
        if (signal.includes('api-started') || signal.includes('api-pending') || signal.includes('clicked')) {
          acted = true;
        } else if (signal.includes('already-subscribed') || signal.includes('not-subscribed')) {
          acted = true;
          break;
        } else {
          break;
        }
        if (!flipped) {
          this.subscribed = wantSub;
          flipped = true;
        }
        await new Promise<void>(resolve => { setTimeout(resolve, 650); });
      }
      hilog.info(0x0, TAG, 'Watch subscribe phase1 acted=%{public}s api=%{public}s signal=%{public}s',
        String(acted), String(apiOk), lastSignal);
      if (!acted) {
        this.feedback = tr('暂时无法处理', this.uiLocale) + label + '。';
        return;
      }
      this.subscribed = wantSub;
      if (apiOk) {
        this.subscribeDomStale = true;
        if (wantSub) {
          this.markChannelSubscribed();
        }
        await this.invalidateSubscriptionsCache();
        hilog.info(0x0, TAG, 'Watch subscribe toggled to=%{public}s via api', String(wantSub));
        return;
      }
      for (let attempt = 0; attempt < 8; attempt++) {
        await new Promise<void>(resolve => { setTimeout(resolve, 600); });
        if (this.params?.id !== videoId) {
          return;
        }
        const updated = decodeWatchDetails(
          await this.detailsController.runJavaScript(readWatchDetails(videoId)));
        if (updated && updated.subscribed === wantSub) {
          this.showDetails(updated);
          if (updated.subscribed) {
            this.markChannelSubscribed();
          }
          await this.invalidateSubscriptionsCache();
          hilog.info(0x0, TAG, 'Watch subscribe toggled to=%{public}s', String(updated.subscribed));
          return;
        }
      }
      this.subscribed = wasSubscribed;
      this.feedback = tr('暂未确认', this.uiLocale) + label + tr('状态。', this.uiLocale);
    } catch (_) {
      this.subscribed = wasSubscribed;
      this.feedback = tr('暂时无法处理', this.uiLocale) + label + '。';
    } finally {
      this.likeBusy = false;
    }
  }

  /** 记录最近订阅的频道（路径+名称+头像），订阅页据此将其头像置顶。 */
  private markChannelSubscribed(): void {
    const base = this.channelPath.replace(/\/(?:videos|shorts|streams|playlists|featured|releases|podcasts)$/, '');
    if (base) {
      AppStorage.setOrCreate('lastSubscribedChannel', base);
    }
    if (this.channel) {
      AppStorage.setOrCreate('lastSubscribedTitle', this.channel);
    }
    if (this.channelAvatar) {
      AppStorage.setOrCreate('lastSubscribedAvatar', this.channelAvatar);
    }
  }

  /** 订阅状态变化后失效订阅 Feed 缓存并通知订阅页实例刷新。 */
  private async invalidateSubscriptionsCache(): Promise<void> {
    AppStorage.setOrCreate('subscriptionsDirty', (AppStorage.get<number>('subscriptionsDirty') ?? 0) + 1);
    if (!this.cache) {
      return;
    }
    try {
      await this.cache.removeBrowse('/feed/subscriptions|' + youtubeLocaleParams());
    } catch (_) {
    }
  }

  private async shareVideo(): Promise<void> {
    const id = this.params?.id;
    if (!id) {
      return;
    }
    try {
      const data = new systemShare.SharedData({
        utd: uniformTypeDescriptor.UniformDataType.HYPERLINK,
        content: EMBED_ORIGIN + '/watch?v=' + id,
        title: this.title || '视频'
      });
      const controller = new systemShare.ShareController(data);
      await controller.show(this.getUIContext().getHostContext() as common.UIAbilityContext, {
        previewMode: systemShare.SharePreviewMode.DEFAULT,
        selectionMode: systemShare.SelectionMode.SINGLE
      });
    } catch (_) {
      this.feedback = tr('暂时无法打开系统分享。', this.uiLocale);
    }
  }

  private openRelated(video: RelatedVideo): void {
    this.onOpenRelated({ id: video.id, title: video.title, kids: false });
  }

  private async openOfficialVideo(): Promise<void> {
    const id = this.params?.id;
    if (!id) {
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const want: Want = { action: 'ohos.want.action.viewData', uri: EMBED_ORIGIN + '/watch?v=' + id };
    try {
      await context.startAbility(want);
    } catch (_) {
      this.feedback = tr('无法打开网页。', this.uiLocale);
    }
  }

  private async openInitialVideo(): Promise<void> {
    const id = this.params?.id || '';
    const generation = this.generation;
    let start = this.initialVideo.shorts ? this.shortResume : 0;
    if (id && !this.initialVideo.shorts && AppStorage.get<boolean>('resumeEnabled') !== false) {
      start = await this.progressStore?.read(id).catch(() => 0) ?? 0;
    }
    if (generation === this.generation) {
      this.openLink(id, start);
    }
  }

  private saveCheckpoint(force: boolean = false): void {
    const id = this.params?.id;
    if (!id || !this.playbackStarted || this.duration <= 0) {
      return;
    }
    const now = Date.now();
    if (force || now - this.checkpointAt >= 5000) {
      this.checkpointAt = now;
      const position = this.nativeVisible ? this.nativeControl?.currentTime() ?? this.playbackTime : this.playbackTime;
      if (AppStorage.get<boolean>('resumeEnabled') !== false) {
        this.progressStore?.save(id, position, this.duration).catch(() => {});
      }
      this.historyStore?.record(id, this.title, this.channel, position, this.duration).catch(() => {});
    }
  }

  private usesNativePlayback(): boolean {
    return !!this.params?.localPath || (AppStorage.get<string>('mseSource') === 'rolling' && !this.officialControls);
  }

  private openLocalVideo(start: number, autoplay: boolean): void {
    this.localCompleted = false;
    this.stopPlayerPolling();
    this.closeRelay();
    this.requestedStart = start;
    this.requestedAutoplay = autoplay;
    this.playerError = '';
    this.playbackTime = start;
    this.duration = this.params?.localDuration ?? 0;
    this.playerReady = false;
    this.isPaused = !autoplay;
    this.isPlaying = false;
    if (!this.startSurfacePlayback(this.generation)) {
      this.playerError = tr('无法打开此下载', this.uiLocale);
      return;
    }
    this.pollLocalVideo(this.generation);
  }

  private pollLocalVideo(generation: number): void {
    const native = this.nativeControl;
    if (generation !== this.generation || !(native instanceof MpvControlPlayer) || !native.isActive()) {
      return;
    }
    this.playerReady = this.nativeVisible;
    this.playbackStarted = this.nativeVisible;
    if (this.rates.length <= 1) {
      this.rates = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
    }
    if (this.localCompleted) {
      return;
    }
    this.playbackTime = this.nativeVisible ? native.currentTime() : this.requestedStart;
    this.isPlaying = native.isPlaying();
    this.isPaused = !native.shouldPlay();
    const aspect = native.videoAspect();
    if (aspect > 0 && Number.isFinite(aspect)) {
      this.videoAspect = aspect;
    }
    this.backgroundPlayback?.reportTimeline(this.playbackTime, this.duration, this.rate);
    if (this.isPlaying) {
      this.saveCheckpoint();
    }
    this.timer = setTimeout(() => this.pollLocalVideo(generation), 350);
  }

  private openLink(link: string, start: number = 0, autoplay: boolean = true, keepAudio: boolean = false): void {
    if (this.params?.localPath) {
      this.openLocalVideo(start, autoplay);
      return;
    }
    const fragmentMode = AppStorage.get<string>('mseSource');
    const id = fragmentMode === 'youtube' ? FRAGMENT_VIDEO_ID : parseVideoId(link);
    if (!id) {
      this.playerError = tr('此视频链接无效', this.uiLocale);
      return;
    }
    if (fragmentMode !== 'fixture' && !this.params?.localPath) {
      this.prepareSubtitles(id);
    }
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    if (!this.standby && !this.detailsAllowed && this.detailsTimer < 0) {
      // 详情页兜底：未起播（如关闭自动播放）也要能拿到标题/评论。
      this.detailsTimer = setTimeout(() => {
        this.detailsTimer = -1;
        this.detailsAllowed = true;
      }, 4000);
    }
    this.stopPlayerPolling();
    this.webRecoveryUntil = 0;
    this.playbackStarted = false;
    this.requestedStart = start;
    this.requestedAutoplay = autoplay;
    this.restartingAudioForSeek = keepAudio;
    this.foregroundHandoffAt = 0;
    this.nextStarted = false;
    this.backgroundPlayback?.reportTimeline(start);
    if (!this.standby) {
      this.systemPip = false;
    }
    this.pipBridgeReady = false;
    this.videoCodec = '';
    this.pipSequence = 0;
    this.playerReady = false;
    this.nativeVideoHeight = 0;
    if (!keepAudio) {
      this.backgroundPlayback?.update(false, this.title);
    }
    this.isPlaying = false;
    this.isPaused = false;
    this.isWaitingToPlay = false;
    this.resuming = false;
    this.playbackTime = start;
    this.rate = 1;
    this.rates = [1];
    this.captionSize = -9;
    if (!keepAudio) {
      this.duration = 0;
    }
    this.dragging = false;
    this.pendingSeekUntil = 0;
    this.playerError = '';
    this.usingDirectPlayer = false;
    this.usingFragments = false;
    this.nativeEarlyStarted = false;
    this.sourceIdled = false;
    this.webTakeoverKept = false;
    this.relaySegmentsSeen = -1;
    this.pendingFragments = undefined;
    this.sabrFailed = false;
    this.sabrStarting = false;
    this.sabrHoldUntil = Date.now() + 60000;
    if (id !== this.sabrVideoFormatsId) {
      this.sabrVideoFormats = [];
      this.sabrVideoFormatsId = id;
      this.supportedQualities = [];
    }
    this.closeRelay();
    const appOrigin = 'https://' + context.applicationInfo.name.toLowerCase();
    try {
      this.controller.setAudioMuted(this.usesNativePlayback() || this.standby);
      if (fragmentMode === 'fixture') {
        this.controller.loadUrl(FRAGMENT_FIXTURE);
      } else if (this.usesNativePlayback()) {
        // The /embed/ player client is blocked for flagged exit IPs; capture
        // fragments from the desktop watch page instead.
        const baseQuality = baseQualityOf(this.requestedQuality);
        const preroll = baseQuality ? 22 : 3;
        const sourceStart = Math.max(0, start - preroll);
        const height = nominalHeightOfQuality(baseQuality);
        const quality = baseQuality;
        this.controller.loadUrl(youtubeLocalizedUrl(EMBED_ORIGIN + '/watch?v=' + id + '&t=' +
          Math.floor(sourceStart) + '&appStart=' + start.toFixed(3) +
          (height > 0 ? '&appHeight=' + height.toString() : '') +
          (quality ? '&appQuality=' + quality : '')));
      } else {
        this.controller.loadData(playerPage(id, this.origin, appOrigin, this.officialControls, start,
          autoplay && !this.standby,
          this.captionsRequested, this.preferAvc, false, youtubeLocaleParams(),
          baseQualityOf(this.requestedQuality) || this.requestedQuality, start), 'text/html', 'UTF-8',
          appOrigin + '/watch-player', appOrigin + '/watch-player');
      }
      this.pollPlayer(this.generation, 0, start, autoplay && !this.standby);
    } catch (_) {
      if (this.usesNativePlayback()) {
        this.failNativePlayback();
      } else {
        this.loadDirectPlayer(id, appOrigin, start, autoplay);
      }
    }
  }

  private loadDirectPlayer(id: string, appOrigin: string, start: number, autoplay: boolean): void {
    this.stopPlayerPolling();
    this.usingDirectPlayer = true;
    try {
      this.controller.loadUrl(this.origin + '/embed/' + id + '?playsinline=1&fs=1&controls=1&start=' +
        Math.floor(start).toString() + '&autoplay=' + (autoplay ? '1' : '0') +
        (this.captionsRequested ? '&cc_load_policy=1' : ''),
        [{ headerKey: 'Referer', headerValue: appOrigin }]);
    } catch (_) {
      this.playerError = tr('播放器加载失败，请重试。', this.uiLocale);
    }
  }

  /**
   * 静默后台重试加载：普通视频最多 3 次（0.9s 递增退避）；直播最多 5 次（1.5s 递增退避）。
   * 期间不提示用户，全部失败才显示错误。
   */
  private schedulePlayerRetry(start: number, autoplay: boolean, finalError: string): void {
    if (this.playerRetryTimer >= 0) {
      return;
    }
    const maxRetries = this.liveChat ? 5 : 3;
    if (this.playerLoadRetries >= maxRetries) {
      this.playerError = finalError;
      return;
    }
    const wait = Math.min((this.liveChat ? 1500 : 900) * (this.playerLoadRetries + 1), 6000);
    const retryDirect = this.usingDirectPlayer;
    this.playerLoadRetries++;
    hilog.warn(0x0, TAG, 'Player load failed; silent retry %{public}d/%{public}d in %{public}d ms',
      this.playerLoadRetries, maxRetries, wait);
    const generation = this.generation;
    this.playerRetryTimer = setTimeout(() => {
      this.playerRetryTimer = -1;
      if (generation !== this.generation) {
        return;
      }
      if (retryDirect) {
        this.fallbackPlayer(start, autoplay);
      } else {
        this.openLink(this.params?.id || '', start, autoplay);
      }
    }, wait);
  }

  /** 详情/评论用的隐藏 watch 页让位于播放器：起播后（或 4 秒兜底/用户展开评论时）才加载。 */
  private allowDetails(): void {
    if (this.detailsTimer >= 0) {
      clearTimeout(this.detailsTimer);
      this.detailsTimer = -1;
    }
    this.detailsAllowed = true;
  }

  private manualPlayerRetry(): void {
    this.playerLoadRetries = 0;
    this.nativeLoadRetries = 0;
    this.openLink(this.params?.id || '');
  }

  private stopPlayerPolling(): void {
    this.generation++;
    if (this.playerRetryTimer >= 0) {
      clearTimeout(this.playerRetryTimer);
      this.playerRetryTimer = -1;
    }
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }

  private fragmentScripts(): ScriptItem[] {
    const quality = AppStorage.get<string>('playbackQuality') ?? DEFAULT_QUALITY;
    const playerScript = 'globalThis.appPreferredQuality = ' + JSON.stringify(quality) + ';\n' + PIP_FRAME_SCRIPT;
    const scripts: ScriptItem[] = [{ script: playerScript, scriptRules: PIP_ORIGINS }];
    // 直链探针：player 请求捕获 hook 必须在页面脚本之前就位（document-start），
    // 否则会被页面导航清掉、漏掉初始 /youtubei/v1/player 请求（可能带 poToken）。
    scripts.push({ script: PLAYER_CAPTURE_HOOK_SCRIPT, scriptRules: ['https://www.youtube.com'] });
    const mode = AppStorage.get<string>('mseSource');
    if (!mode) {
      return scripts;
    }
    const context = this.getUIContext().getHostContext();
    if (context) {
      const bytes = this.readResourceScript(context, 'fragment-probe.js');
      let flag = '';
       if (mode === 'rolling' || mode === 'audio') {
        flag = 'window.appFileDownload = false;\nglobalThis.appRolling = true;\n';
      }
      if (mode === 'rolling') {
        flag += 'globalThis.appWatchSource = true;\n';
      }
      if (mode === 'audio') {
        flag += 'globalThis.appAudioRelay = true;\n';
        const requests = this.readResourceScript(context, 'audio-only-request.js');
        scripts.push({ script: new util.TextDecoder().decodeToString(requests),
          scriptRules: ['https://www.youtube.com'] });
      }
      scripts.push({ script: flag + new util.TextDecoder().decodeToString(bytes), scriptRules:
        ['https://com.cex.tudoupi', 'https://www.youtube.com', 'http://127.0.0.1:39334'] });
    }
    return scripts;
  }

  private readResourceScript(context: common.Context, name: string): Uint8Array {
    try {
      return context.resourceManager.getRawFileContentSync(name);
    } catch (error) {
      const err = error as BusinessError;
      throw new Error(err.message ?? String(error));
    }
  }

  private downloadScripts(): ScriptItem[] {
    // Downloads reuse the desktop watch-page source mechanism, independent of
    // the configured playback source: the /embed/ player client can be blocked
    // for flagged exit IPs while /watch keeps serving AVC+AAC fragments.
    const scripts: ScriptItem[] = [];
    const context = this.getUIContext().getHostContext();
    if (context) {
      const bytes = this.readResourceScript(context, 'fragment-probe.js');
      scripts.push({
        script: 'globalThis.appRolling = true;\nglobalThis.appWatchSource = true;\n' +
          'window.appFileDownload = true;\n' + new util.TextDecoder().decodeToString(bytes),
        scriptRules: ['https://www.youtube.com', 'https://www.youtube-nocookie.com']
      });
    }
    return scripts;
  }

  private backgroundChanged(): void {
    this.foregroundHandoffAt = 0;
    if (this.inBackground) {
      this.stopDisplaySync();
      this.saveCheckpoint(true);
    }
    if (!this.inBackground) {
      this.backgroundHandoffRequested = false;
      return;
    }
    this.backgroundHandoffRequested = this.playbackStarted && this.isPlaying && !this.isPaused;
    if (this.backgroundHandoffRequested) {
      hilog.info(0x0, 'PlayerRelay', 'Background transition requested');
      this.startAudioHandoff(this.generation);
    }
  }

  // 放行 mpv 的动态窗口：与 FragmentPlaylist.startupWindowSeconds 联动，由实际
  // 分片粒度推导，替代固定 12 秒。standby 预取沿用 6 秒；非 native 路径保持 12。
  private startupWindowThreshold(): number {
    if (this.standby) {
      return 6;
    }
    if (this.relay && this.usesNativePlayback()) {
      return this.relay.startupWindowSeconds(this.previousQuality !== undefined ? 8 : 3);
    }
    return 12;
  }

  private async startAudioHandoff(generation: number): Promise<void> {
    if (generation !== this.generation || this.usingFragments || (this.systemPip && !this.standby) ||
      (this.minimized && !this.usesNativePlayback()) || this.officialControls ||
      !this.relay || !this.relayUrl || !this.relay.hasStartupWindow(this.startupWindowThreshold())) {
      return;
    }
    if (this.usesNativePlayback()) {
      this.relayTimelineBase = this.relay.beginNear(this.requestedStart, true, this.previousQuality !== undefined ? 8 : 3);
      this.usingFragments = this.startSurfacePlayback(generation);
      return;
    }
    const deferred = AppStorage.get<boolean>('deferredRelay') === true;
    if (!deferred && !this.restartingAudioForSeek && (!this.playbackStarted || this.isPaused)) {
      return;
    }
    if (deferred && (!this.inBackground || (!this.backgroundHandoffRequested && !this.restartingAudioForSeek))) {
      return;
    }
    this.relayTimelineBase = this.relay.beginNear(this.playbackTime);
    this.usingFragments = true;
    hilog.info(0x0, 'PlayerRelay', 'Starting native playback at seconds=%{public}d', Math.floor(this.playbackTime));
    try {
      const result = await this.controller.runJavaScriptExt('window.appStartRelay?.(' + JSON.stringify(FRAGMENT_SOURCE) + ') ?? false');
      if (generation === this.generation && !result.getBoolean()) {
        this.usingFragments = false;
      }
    } catch (_) {
      if (generation === this.generation) {
        this.usingFragments = false;
      }
    }
  }

  private startSurfacePlayback(generation: number, startPaused: boolean = false): boolean {
    const source = this.params?.localPath || this.relayUrl;
    if (!this.nativeSurfaceId || !source) {
      return false;
    }
    const hostContext = this.getUIContext().getHostContext();
    const shaderCacheDir = hostContext?.cacheDir ? `${hostContext.cacheDir}/mpv-shader-cache` : undefined;
    let skipLoopFilter = false;
    let preferDirectVo = false;
    let srAllowed = true;
    let audioDelaySec: number | undefined = undefined;
    if (this.sabrSession) {
      const h = this.sabrSession.getVideoHeight();
      const isHdr = this.sabrSession.isVideoHdr();
      skipLoopFilter = h >= 1440 || this.sabrSession.getVideoFps() >= 50;
      const codec = this.sabrSession.getVideoCodec();
      const isSoftDecode = codec.length > 0 &&
        !isCodecHwSupported(codec, this.sabrHwAvc, this.sabrHwVp9, this.sabrHwAv1);
      // 分档路由（Mate 70 Pro+ 实测结论）：
      // - ≤1080p SDR 软解（NV12 仅 3.1MB/帧）：走 vo=ohos-direct 零 GPU 直出，且原生兼容华为 VPE 细节增强超分；
      // - ≥1440p 或 HDR（如 4K60 P010）：走 vo=gpu-next（Vulkan 10-bit HEBC 压缩 + 100% HWC 1600nit 直通，
      //   免去 25MB/帧 CPU 打包开销与线性 4K P010 旋转导致的 RenderService GPU 回退）。
      preferDirectVo = isSoftDecode && !isHdr && h > 0 && h <= 1080;
      srAllowed = !isHdr && (h === 0 || (h >= 512 && h <= 1080)) && (!isSoftDecode || preferDirectVo);
      const lead = this.sabrSession.getWebmVideoLeadSec();
      if (lead > 0.05) {
        audioDelaySec = -lead;
      }
    } else if (!this.params?.localPath) {
      const parsed = parseQualityChoice(this.activeQualityPreference());
      skipLoopFilter = nominalHeightOfQuality(parsed.quality) >= 1440 || parsed.fps >= 50;
    }
    const native = new MpvControlPlayer(source, this.nativeSurfaceId, this.requestedAutoplay && !this.standby,
      this.relayTimelineBase, this.requestedStart, this.nativeSurfaceWidth, this.nativeSurfaceHeight,
      this.backgroundPlayback, startPaused, this.params?.localPath ? undefined : this.audioRelayUrl,
      shaderCacheDir, skipLoopFilter, preferDirectVo, srAllowed, audioDelaySec);
    hilog.info(0x0, 'PlayerRelay', 'Starting libmpv directly at %{public}d ms, source starts at %{public}d ms%{public}s',
      Math.round(this.requestedStart * 1000), Math.round(this.relayTimelineBase * 1000),
      startPaused ? ' (early paused start)' : '');
    this.nativeControl = native;
    if (this.rate !== 1) {
      native.setRate(this.rate);
    }
    this.nativeStartAt = Date.now();
    this.nativeProgressAt = this.nativeStartAt;
    this.lastNativeProgress = this.relayTimelineBase;
    native.setStartHandler(() => {
      if (generation === this.generation && this.nativeControl === native) {
        if (this.previousQuality !== undefined && !this.sabrSession &&
          Math.abs(native.currentTime() - this.requestedStart) > 10) {
          this.restorePreviousQuality();
          return;
        }
        this.restartingAudioForSeek = false;
        this.nativeVisible = true;
        if (this.standby) {
          hilog.info(0, 'Shorts', 'Next media buffered');
        } else {
          this.onPlaybackReady(this.initialVideo.id);
        }
        this.previousQuality = undefined;
        hilog.info(0x0, 'PlayerRelay', 'libmpv output ready at %{public}d ms',
          Math.round(native.currentTime() * 1000));
      }
    });
    native.setCompletionHandler(() => {
      if (generation === this.generation && this.nativeControl === native) {
        this.finishNativePlayback(native);
      }
    });
    native.setFailureHandler(() => {
      if (generation === this.generation && this.nativeControl === native) {
        if (this.params?.localPath) {
          this.stopPlayerPolling();
          this.closeRelay();
          this.backgroundPlayback?.update(false, this.title);
          this.playerError = tr('无法播放此下载', this.uiLocale);
        } else {
          this.resumeStalledNativePlayback(Math.max(this.requestedStart, native.currentTime()));
        }
      }
    });
    this.publishMediaPresentation();
    return true;
  }

  // 提前放行：首段分片落盘即拉起暂停态 libmpv，让开流/解封装/首帧解码与启动
  // 窗口的网络填充并行；窗口填满后由 releaseEarlyNative 解除暂停。standby
  //（Shorts 预热）沿用旧路径，避免改变其缓冲契约。
  private earlyStartNativePlayback(generation: number): void {
    if (this.usingFragments || !this.relay || !this.relayUrl || !this.nativeSurfaceId ||
      this.standby || this.nativeControl) {
      return;
    }
    this.relayTimelineBase = this.relay.beginNear(this.requestedStart, true,
      this.previousQuality !== undefined ? 8 : 3);
    if (!this.startSurfacePlayback(generation, true)) {
      return;
    }
    this.usingFragments = true;
    this.nativeEarlyStarted = true;
  }

  // 启动窗口填满后放行提前拉起的 libmpv；requestedAutoplay=false 时保持暂停
  //（与旧路径行为一致，等待用户手动起播）。
  private releaseEarlyNative(generation: number): void {
    const native = this.nativeMpv();
    if (generation !== this.generation || !native || !native.isActive()) {
      return;
    }
    if (!this.relay || !this.relay.hasStartupWindow(this.startupWindowThreshold())) {
      return;
    }
    this.nativeEarlyStarted = false;
    this.nativeStartAt = Date.now();
    this.nativeProgressAt = this.nativeStartAt;
    hilog.info(0x0, 'PlayerRelay', 'Startup window filled; releasing paused libmpv');
    if (this.requestedAutoplay && !this.standby) {
      native.setPlayingFromSession(true);
    }
  }

  private failNativePlayback(): void {
    if (this.restorePreviousQuality()) {
      return;
    }
    if (this.playerRetryTimer >= 0) {
      return;
    }
    const id = this.params?.id || '';
    if (id && !this.params?.localPath && this.nativeLoadRetries < 2) {
      // 静默整链重载（1.2s/2.4s 退避），预算 2 次；全部失败才显示错误。
      this.nativeLoadRetries++;
      const wait = 1200 * this.nativeLoadRetries;
      hilog.warn(0x0, TAG, 'Native load failed; silent reload %{public}d/2 in %{public}d ms',
        this.nativeLoadRetries, wait);
      this.stopPlayerPolling();
      this.closeRelay();
      this.backgroundPlayback?.update(false, this.title);
      const start = this.playbackTime > 0.2 ? this.playbackTime : this.requestedStart;
      const autoplay = this.requestedAutoplay;
      const generation = this.generation;
      this.playerRetryTimer = setTimeout(() => {
        this.playerRetryTimer = -1;
        if (generation !== this.generation) {
          return;
        }
        this.retriedNativePlayback = false;
        this.openLink(id, start, autoplay);
      }, wait);
      return;
    }
    this.stopPlayerPolling();
    this.closeRelay();
    this.backgroundPlayback?.update(false, this.title);
    this.playerError = tr('原生播放器暂时无法播放此视频。', this.uiLocale);
    this.showVideoControls();
  }

  // 不可跳贴片判定：贴片已持续 >7s 且从未出现过「跳过」按钮（fragment-probe
  // 经 READ_PLAYER 信封上报 '<贴片已持续ms>,<是否见过跳过按钮>,<贴片总长ms>'）。
  // 可跳贴片会在 ~5s 出现按钮（skipSeen=1）不触发；预算用尽后退回常规 21s 超
  // 时路径。attempt>=8 门控：openLink 后前几个 poll 周期（500ms/次）导航尚未
  // 提交，READ_PLAYER 读到的是旧页面的 __appAdInfo 残留（silent reload 后
  // ~9s 的旧值），会在重载后的第一次 poll 立即再触发不可跳判定、白烧一次
  // 重载预算。合法检测最早发生在贴片播满 7s 之后（poll 从 0 起步 ≈ attempt
  // 14+），故 attempt<8 一律放行通过。贴片临近自然结束（剩余 ≤3s）时等它
  // 播完走正片接管（~4s）比静默重载（1.2s 退避 + 整页重载 ~6-7s）更快；
  // 总长缺失或不可信（SSAI 拼流/直播 duration 非有限）时维持原 7s 判定。
  // v1.0.11 实测：9.4s 不可跳贴片在 7s 阈值触发重载，1.8s 后贴片自然结束。
  private unskippableAdBlocksStartup(sample: PlayerState | undefined, attempt: number): boolean {
    if (attempt < 8 || !sample?.adInfo || this.nativeLoadRetries >= 2) {
      return false;
    }
    const parts = sample.adInfo.split(',');
    const showingMs = Number(parts[0]);
    const skipSeen = Number(parts[1]);
    const durationMs = Number(parts[2]);
    if (!Number.isFinite(showingMs) || showingMs < 7000 || skipSeen !== 0) {
      return false;
    }
    if (Number.isFinite(durationMs) && durationMs > showingMs && durationMs - showingMs <= 3000) {
      return false;
    }
    return true;
  }

  private finishNativePlayback(native: NativeControlPlayer | MpvControlPlayer): void {
    const time = native.currentTime();
    if (!this.params?.localPath && this.duration > 0 && time + 0.85 < this.duration) {
      this.resumeStalledNativePlayback(time);
      return;
    }
    this.playbackStarted = true;
    if (this.params?.localPath && this.params.id) {
      this.localCompleted = true;
      this.progressStore?.save(this.params.id, this.duration, this.duration).catch(() => {});
      this.playbackTime = this.duration;
      this.isPaused = true;
      this.isPlaying = false;
      native.setPlayingFromSession(false);
      this.showVideoControls();
      return;
    }
    this.saveCheckpoint(true);
    if (this.initialVideo.shorts) {
      native.setPlayingFromSession(false);
      this.playNextRecommendation();
    } else if (!this.playNextRecommendation()) {
      native.setPlayingFromSession(false);
    }
  }

  private checkNativePlayback(native: NativeControlPlayer | MpvControlPlayer): boolean {
    const now = Date.now();
    const time = native.currentTime();
    if (this.nativeEarlyStarted && now - this.nativeStartAt >= 12000) {
      // 提前拉起后启动窗口迟迟未填满（分片断供/阈值差一口气）：恢复路径兜
      // 底。v1.0.12 实测用户盯冻结首帧 ~14-15s 即切走，20s 看门狗从未真正
      // 触发过，收紧到 12s。
      this.nativeEarlyStarted = false;
      this.resumeStalledNativePlayback(Math.max(this.requestedStart, time));
      return true;
    }
    if (!this.nativeVisible && native.shouldPlay() && now - this.nativeStartAt >= 16000) {
      this.resumeStalledNativePlayback(Math.max(this.requestedStart, time));
      return true;
    }
    if (!this.nativeVisible || !native.shouldPlay() || this.nativeEarlyStarted || time > this.lastNativeProgress + 0.1 ||
      time < this.lastNativeProgress || this.duration <= 0) {
      this.lastNativeProgress = time;
      this.nativeProgressAt = now;
      return false;
    }
    const finished = this.relay?.isFinished() === true;
    if (now - this.nativeProgressAt < (finished ? 4500 : 12000)) {
      return false;
    }
    if (finished && time + 0.85 >= this.duration) {
      const generation = this.generation;
      this.finishNativePlayback(native);
      return generation !== this.generation;
    }
    this.resumeStalledNativePlayback(time);
    return true;
  }

  private resumeStalledNativePlayback(time: number): void {
    if (this.restorePreviousQuality()) {
      return;
    }
    hilog.warn(0x0, 'PlayerRelay', 'Native stream stalled at %{public}d of %{public}d',
      Math.floor(time), Math.floor(this.duration));
    if (this.usesNativePlayback()) {
      if (this.retriedNativePlayback) {
        this.failNativePlayback();
      } else {
        const keepAudio = this.inBackground && this.nativeControl?.shouldPlay() === true;
        this.retriedNativePlayback = true;
        this.openLink(this.params?.id || '', time, this.requestedAutoplay, keepAudio);
      }
      return;
    }
    const retryNative = this.inBackground && !this.retriedNativePlayback;
    this.retriedNativePlayback = true;
    this.relaySuppressed = !retryNative;
    this.openLink(this.params?.id || '', time, true, retryNative);
    if (!retryNative) {
      this.webRecoveryUntil = Date.now() + 12000;
    }
  }

  private async restoreAudioRelayVideo(generation: number): Promise<boolean> {
    const native = this.nativeControl;
    if (this.inBackground || !this.usingFragments || !this.relay || !native?.isActive() ||
      AppStorage.get<string>('mseSource') !== 'audio' ||
      AppStorage.get<boolean>('deferredRelay') !== true || this.readingFragments) {
      return false;
    }
    const time = native.currentTime();
    const playing = native.shouldPlay();
    const now = Date.now();
    if (!this.foregroundHandoffAt || now - this.foregroundHandoffAt > 3200) {
      this.foregroundHandoffAt = now;
      const target = Math.min(Math.max(time, this.duration ? this.duration - 0.4 : time), time + (playing ? 0.7 : 0));
      await this.controller.runJavaScript('window.appPrepareForeground?.(' + target + ',' + playing + ')')
        .catch((error: BusinessError) => Promise.reject(error));
    }
    const restored = await this.controller.runJavaScriptExt('window.appCommitForeground?.(' + time + ',' + playing + ') ?? false')
      .catch((error: BusinessError) => Promise.reject(error));
    if (generation !== this.generation || this.inBackground) {
      return false;
    }
    let restoredOk = false;
    try {
      restoredOk = restored.getBoolean();
    } catch (error) {
      const err = error as BusinessError;
      throw new Error(err.message ?? String(error));
    }
    if (!restoredOk) {
      return false;
    }
    this.usingFragments = false;
    this.foregroundHandoffAt = 0;
    this.closeRelay();
    hilog.info(0x0, 'PlayerRelay', 'Foreground handoff resumed at seconds=%{public}d', Math.floor(time));
    return true;
  }

  private setWebRenderActive(active: boolean): void {
    if (this.params?.localPath) {
      return;
    }
    const wantInactive = !active;
    if (this.webRenderInactive === wantInactive) {
      return;
    }
    this.webRenderInactive = wantInactive;
    try {
      if (wantInactive) {
        this.controller.onInactive();
      } else {
        this.controller.onActive();
      }
    } catch (_) {
      this.webRenderInactive = false;
    }
  }

  private closeRelay(): void {
    this.stopDisplaySync();
    this.setWebRenderActive(true);
    this.nativeVisible = false;
    this.nativeEarlyStarted = false;
    this.sourceIdled = false;
    const session = this.sabrSession;
    this.sabrSession = undefined;
    session?.close();
    const pip = this.nativePip;
    this.nativePip = undefined;
    pip?.stopPiP().catch(() => {});
    const relay = this.relay;
    this.relay = undefined;
    this.relayUrl = '';
    this.audioRelayUrl = '';
    this.relayTimelineBase = 0;
    if (relay || this.params?.localPath) {
      const native = this.nativeControl;
      this.nativeControl = undefined;
      native?.release();
      relay?.close();
    }
  }

  private async readFragmentBytes(object: string, size: number, generation: number): Promise<Uint8Array> {
    const bytes = new Uint8Array(size);
    const chunkLimit = 128 * 1024;
    for (let offset = 0; offset < size && generation === this.generation; offset += chunkLimit) {
      const length = Math.min(chunkLimit, size - offset);
      const result = await this.controller.runJavaScriptExt(object + '.read(' + offset + ',' + length + ')')
        .catch((error: BusinessError) => Promise.reject(error));
      let buffer: ArrayBuffer;
      try {
        buffer = result.getArrayBuffer();
      } catch (error) {
        const err = error as BusinessError;
        throw new Error(err.message ?? String(error));
      }
      const part = new Uint8Array(buffer);
      if (part.length !== length) {
        throw new Error('Incomplete fragment transfer');
      }
      bytes.set(part, offset);
    }
    return bytes;
  }

  private async feedRollingPlayback(generation: number, duration: number): Promise<void> {
    if (this.readingFragments || this.relaySuppressed || !duration) {
      return;
    }
    this.readingFragments = true;
    try {
      for (let n = 0; n < 6 && generation === this.generation; n++) {
        const reply = await this.controller.runJavaScript(
          'JSON.stringify(window.appRollingProbe?.next(' + duration + ') ?? [])');
        const body = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
        const packet = JSON.parse(body) as Array<number | boolean>;
        const size = Number(packet[0]);
        if (size === 0 && packet[3] === true && this.relay) {
          hilog.info(0x0, 'PlayerRelay', 'Rolling probe finished relay');
          this.relay.finish();
          await this.controller.runJavaScript('window.appRollingProbe?.commit()');
          break;
        }
        if (!Number.isInteger(size) || size <= 0 || size > 12 * 1024 * 1024) {
          break;
        }
        const init = packet[2] === true;
        const bytes = await this.readFragmentBytes('window.appRollingProbe', size, generation);
        if (generation !== this.generation) {
          return;
        }
        if (init) {
          if (this.nativeEarlyStarted) {
            // silent reload 竞态修复：旧页在导航提交前用残留分片提前拉起了
            // 暂停态 libmpv；新 init 到达意味着中继即将被替换，那个提前实
            // 例会变成无人供数、永不放行的孤儿（v1.0.11 直播首发视频实测
            // 卡死到 20s 看门狗前用户即切走）。丢弃未放行的提前实例并复位
            // 标记，让新中继重新走提前拉起 → 放行链路。
            const orphan = this.nativeControl;
            this.nativeControl = undefined;
            this.nativeEarlyStarted = false;
            this.usingFragments = false;
            this.sourceIdled = false;
            orphan?.release();
            const staleRelay = this.relay;
            this.relay = undefined;
            staleRelay?.close();
            hilog.warn(0x0, 'PlayerRelay', 'Discarded orphaned early libmpv before re-init');
          }
          hilog.info(0x0, 'PlayerRelay', 'Opening stream for initialization bytes=%{public}d', size);
          const context = this.getUIContext().getHostContext();
          const relay = new FragmentPlaylist(this.usesNativePlayback() ? context?.cacheDir : undefined);
          this.relay = relay;
          try {
            this.relayUrl = await relay.open();
          } catch (error) {
            relay.close();
            if (this.relay === relay) {
              this.relay = undefined;
            }
            throw new Error(String(error));
          }
          if (generation !== this.generation) {
            relay.close();
            return;
          }
          relay.setInit(bytes, Number(packet[5]) || 0);
          hilog.info(0x0, 'PlayerRelay', 'Loopback stream opened');
        } else {
          await this.relay?.append(bytes, Number(packet[1]), packet[3] === true);
          if (generation !== this.generation) {
            return;
          }
          if (this.usesNativePlayback() && (Math.abs(Number(packet[6])) > 0.04 || Math.abs(Number(packet[7])) > 0.04)) {
            hilog.warn(0x0, 'PlayerRelay', 'Fragment gap video=%{public}d ms audio=%{public}d ms',
              Math.round(Number(packet[6]) * 1000), Math.round(Number(packet[7]) * 1000));
          }
          if (packet[4] === true) {
            hilog.info(0x0, 'PlayerRelay', 'Published audio-only fragment');
          }
        }
        await this.controller.runJavaScript('window.appRollingProbe?.commit()');
      }
      // probe 卡死归因：分片断供 ≥6s（直播健康节奏 ~5s/段，VOD 更快）时倾倒
      // probe 内部状态。qualityWait（画质/起始位置门控等待）与 error（readTrack
      // 抛错）此前对 app 侧完全不可见——v1.0.13 实测 gI462qDWXeY 连续 3 个会
      // 话 init 后 0 分片，21s 超时只能盲重载，无法定位根因。
      const published = this.relay?.publishedCount() ?? 0;
      const nowMs = Date.now();
      if (published !== this.relaySegmentsSeen) {
        this.relaySegmentsSeen = published;
        this.relaySegmentsAt = nowMs;
      } else if (generation === this.generation && nowMs - this.relaySegmentsAt >= 6000 &&
        (!this.relay || !this.relay.isFinished())) {
        this.relaySegmentsAt = nowMs;
        const reply = await this.controller.runJavaScript(
          'JSON.stringify((() => { const s = window.appRollingProbe?.state?.(); return s ? ' +
          '[Math.round(s.videoEnd), Math.round(s.audioEnd), s.sequence, ' +
          's.done ? 1 : 0, Math.round(s.lastDemand ?? 0), s.qualityWait ?? "", s.error ?? ""] : null; })())')
          .catch(() => '');
        const stateBody = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
        if (generation === this.generation && stateBody) {
          const state = JSON.parse(stateBody) as Array<number | string>;
          hilog.warn(0x0, 'PlayerRelay',
            'Rolling probe idle videoEnd=%{public}d audioEnd=%{public}d sequence=%{public}d done=%{public}d lastDemand=%{public}d qualityWait=%{public}s error=%{public}s',
            Math.round(Number(state[0]) || 0), Math.round(Number(state[1]) || 0), Number(state[2]) || 0,
            Number(state[3]) || 0, Math.round(Number(state[4]) || 0), String(state[5] ?? ''),
            String(state[6] ?? ''));
        }
      }
      if (generation !== this.generation || !this.relay) {
        return;
      }
      if (this.usesNativePlayback() && !this.usingFragments && !this.standby &&
        this.nativeSurfaceId && this.relay.hasStartupWindow(2)) {
        // 分片就绪即提前拉起暂停态 libmpv，与窗口填充并行。
        this.earlyStartNativePlayback(generation);
      }
      if (this.usesNativePlayback() && this.relay.hasStartupWindow(this.startupWindowThreshold()) &&
        !this.sourceIdled && this.nativeSurfaceId) {
        this.sourceIdled = true;
        await this.controller.runJavaScript('window.appIdleSource?.()');
        if (this.standby) {
          hilog.info(0, 'Shorts', 'Next source has startup fragments');
        }
      }
      if (this.nativeEarlyStarted) {
        this.releaseEarlyNative(generation);
      }
      await this.startAudioHandoff(generation);
      const native = this.nativeControl;
      const mode = AppStorage.get<string>('mseSource');
      if (generation === this.generation && this.usingFragments &&
        (mode === 'rolling' ? (native?.shouldPlay() || (this.usingFragments && !!this.relay)) : native?.isPlaying()) &&
        (mode === 'rolling' ? (this.nativeVisible || (this.usingFragments && !!this.relay && !native?.shouldPlay())) :
          AppStorage.get<boolean>('deferredRelay') !== true || this.inBackground)) {
        await this.controller.runJavaScript('window.appRollingProbe?.requestMore(' + (native?.currentTime() ?? 0) +
          ',' + duration + ')');
      }
    } catch (error) {
      hilog.warn(0x0, 'PlayerRelay', 'Fragment feed error %{public}s', String(error));
    } finally {
      this.readingFragments = false;
    }
  }

  // ===================== M2：SABR 原生会话（rolling 模式优先数据源） =====================

  private ensureHwCapsProbed(): void {
    if (this.sabrHwProbed) {
      return;
    }
    if (AppStorage.get<boolean>('hwCapProbed') === true) {
      this.sabrHwAvc = AppStorage.get<boolean>('hwCapAvc') !== false;
      this.sabrHwVp9 = AppStorage.get<boolean>('hwCapVp9') === true;
      this.sabrHwAv1 = AppStorage.get<boolean>('hwCapAv1') === true;
      this.sabrHwProbed = true;
      return;
    }
    try {
      const caps = probeVideoHwDecoders();
      this.sabrHwAvc = caps.avc;
      this.sabrHwVp9 = caps.vp9;
      this.sabrHwAv1 = caps.av1;
      AppStorage.setOrCreate('hwCapProbed', true);
      AppStorage.setOrCreate('hwCapAvc', caps.avc);
      AppStorage.setOrCreate('hwCapHevc', caps.hevc);
      AppStorage.setOrCreate('hwCapVp9', caps.vp9);
      AppStorage.setOrCreate('hwCapAv1', caps.av1);
    } catch (_) {
      this.sabrHwAvc = true;
      this.sabrHwVp9 = false;
      this.sabrHwAv1 = false;
    }
    this.sabrHwProbed = true;
    hilog.info(0x0, TAG, 'SABR hw caps avc=%{public}s vp9=%{public}s av1=%{public}s',
      `${this.sabrHwAvc}`, `${this.sabrHwVp9}`, `${this.sabrHwAv1}`);
  }

  private eligibleVideoFormats(): StreamVideoFormat[] {
    this.ensureHwCapsProbed();
    const hwOnly = AppStorage.get<boolean>('hwdecEnabled') !== false;
    const supportsHdr = AppStorage.get<boolean>('screenSupportsHdr') ?? HdrSupport.screenSupportsVideoHdr();
    return filterEligibleFormats(this.sabrVideoFormats, hwOnly,
      this.sabrHwAvc, this.sabrHwVp9, this.sabrHwAv1, supportsHdr);
  }

  /**
   * 页面播放器起播主内容后，取其 SABR POST 为种子开原生会话；成功则本会话成为
   * relay 数据源（feedRollingPlayback 的 JS 探针路径被旁路），失败回落 JS 路径。
   * 门控：主内容在播（state=1 且非贴片）才取种子，避免广告期 SSAI 请求混入。
   */
  private tryStartSabrSession(generation: number, sample: PlayerState | undefined): void {
    // shorts 会被 YouTube 302 到 /shorts/<id>，该页可能无 videoLinkPlayer/#movie_player，
    // 页面播放器确认（sample）不可得或未就绪时不作为门控，直接进种子捕获：
    // 种子解码自带校验，shorts 无贴片，误启动风险由 startSabrSession 的失败回落兜底。
    const shortsLoose = this.initialVideo.shorts && !(sample?.adInfo) &&
      (sample === undefined || !sample.ready);
    // shorts 预热页（standby）也开 SABR：shorts 被 302 后 JS 探针路径不可用，
    // 预热页若再被 gate 掉将完全取不到流（下一个视频零预缓存）；mpv 由
    // startAudioHandoff 以暂停态拉起缓冲，晋升时即时起播。
    if (this.sabrSession || this.sabrStarting || this.sabrFailed || this.relay || this.usingFragments ||
      this.inBackground || (this.standby && !this.initialVideo.shorts) || this.officialControls || this.params?.localPath ||
      !this.nativeSurfaceId || AppStorage.get<string>('mseSource') !== 'rolling' ||
      (!shortsLoose && (!sample || sample.state !== 1 || sample.seconds < 0.3 || !!sample.adInfo))) {
      return;
    }
    this.sabrStarting = true;
    this.startSabrSession(generation).catch(() => {});
  }

  private async startSabrSession(generation: number): Promise<void> {
    try {
      // hook 常开捕获（__appDlUmpCapture 默认置位）：等待页内播放器的 SABR POST 种子。
      // 倒序找最新带 clientAbrState 的会话 init 捕获（continuation POST 不带 cas），
      // 并排除已被前会话用过的 URL（SPA 换视频后旧 init 仍留在捕获数组里）。
      let seedUrl = '';
      let seed: Uint8Array | undefined = undefined;
      const deadline = Date.now() + 20000;
      while (generation === this.generation && Date.now() < deadline && seed === undefined) {
        try {
          const reply = await Promise.race([
            this.controller.runJavaScript(
              '(function(){var a=window.__appDlUmpReqs||[];return JSON.stringify(a)})()'),
            new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
              setTimeout(() => {
                reject(new Error('eval timeout'));
              }, 6000);
            })
          ]).catch(() => '');
          const body = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
          if (body.startsWith('[')) {
            const caps = JSON.parse(body) as UmpPageReqDiag[];
            for (let i = caps.length - 1; i >= 0; i--) {
              const capUrl = caps[i].u ?? '';
              const capB64 = caps[i].b ?? '';
              if (capUrl.length === 0 || capB64.length === 0 || this.sabrSeedUrls.has(capUrl)) {
                continue;
              }
              const decoded = sabrDecodeSeed(capB64);
              if (decoded !== undefined) {
                seed = decoded;
                seedUrl = capUrl;
                break;
              }
            }
          }
        } catch (_) {
          // 页面导航期 eval 失败：等待后重试。
        }
        if (seed === undefined) {
          await new Promise<void>(resolve => {
            setTimeout(resolve, 1000);
          });
        }
      }
      if (generation !== this.generation) {
        return;
      }
      if (seed === undefined || seedUrl.length === 0) {
        hilog.warn(0x0, TAG, 'SABR seed not captured in 20s; falling back to MSE probe');
        this.sabrFailed = true;
        return;
      }
      this.sabrSeedUrls.add(seedUrl);
      let wvUa = '';
      try {
        const reply = await Promise.race([
          this.controller.runJavaScript('navigator.userAgent'),
          new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
            setTimeout(() => {
              reject(new Error('eval timeout'));
            }, 6000);
          })
        ]).catch(() => '');
        wvUa = (reply.startsWith('"') ? JSON.parse(reply) as string : reply).trim();
      } catch (_) {
        wvUa = '';
      }
      const context = this.getUIContext().getHostContext();
      this.ensureHwCapsProbed();
      const hwOnly = AppStorage.get<boolean>('hwdecEnabled') !== false;
      const preferHdr = AppStorage.get<boolean>('screenSupportsHdr') ?? HdrSupport.screenSupportsVideoHdr();
      const eligible = this.eligibleVideoFormats();
      const spec = selectSabrVideoFormat(eligible, this.activeQualityPreference(),
        this.sabrHwAvc, this.sabrHwVp9, this.sabrHwAv1, hwOnly, preferHdr);
      hilog.info(0x0, TAG,
        'SABR session starting itag=%{public}d(%{public}s/%{public}s/%{public}dp) mode=%{public}s formats=%{public}d/%{public}d uaLen=%{public}d startMs=%{public}d',
        spec.itag, spec.container, spec.codec, spec.height, hwOnly ? 'hw-only' : 'auto',
        eligible.length, this.sabrVideoFormats.length, wvUa.length,
        Math.round(this.requestedStart * 1000));
      let session = new SabrStreamSession(seed, seedUrl, wvUa, spec.itag,
        this.duration > 0 ? Math.round(this.duration * 1000) : 0,
        this.usesNativePlayback() ? context?.cacheDir : undefined, spec);
      let ok = await session.start(this.requestedStart);
      if (generation !== this.generation) {
        session.close();
        return;
      }
      if (!ok || !session.relay) {
        const fallbackSpec = sabrFallbackAvcFormat(this.sabrVideoFormats, spec.itag);
        if (fallbackSpec.itag !== spec.itag) {
          // 首选 itag 起播失败（片源无该档/服务器拒绝）：回退 AVC 重试一次。
          session.close();
          hilog.warn(0x0, TAG, 'SABR itag=%{public}d start failed; retrying AVC %{public}d', spec.itag, fallbackSpec.itag);
          session = new SabrStreamSession(seed, seedUrl, wvUa, fallbackSpec.itag,
            this.duration > 0 ? Math.round(this.duration * 1000) : 0,
            this.usesNativePlayback() ? context?.cacheDir : undefined, fallbackSpec);
          ok = await session.start(this.requestedStart);
          if (generation !== this.generation) {
            session.close();
            return;
          }
        }
      }
      if (!ok || !session.relay) {
        session.close();
        this.sabrFailed = true;
        hilog.warn(0x0, TAG, 'SABR session start failed; falling back to MSE probe');
        return;
      }
      this.sabrSession = session;
      this.relay = session.relay;
      this.relayUrl = session.relayUrl;
      this.audioRelayUrl = session.audioRelayUrl;
      hilog.info(0x0, TAG, 'SABR session active relay=%{public}s audio=%{public}s',
        this.relayUrl, this.audioRelayUrl || 'muxed');
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'SABR session attempt failed: %{public}s', err.message ?? `${err.code}`);
      if (generation === this.generation) {
        this.sabrFailed = true;
      }
    } finally {
      this.sabrStarting = false;
    }
  }

  // SABR 会话补流 + 与 MSE 路径共享的接管尾部（提前拉起/页面源闲置/放行/后台交接）。
  private async pumpSabrSession(generation: number): Promise<void> {
    if (this.pumpingSabr) {
      return;
    }
    this.pumpingSabr = true;
    try {
      const session = this.sabrSession;
      if (session) {
        const native = this.nativeControl;
        const current = this.nativeVisible && native ? native.currentTime() : this.playbackTime;
        await session.pump(current);
      }
      if (generation !== this.generation || !this.relay) {
        return;
      }
      if (this.usesNativePlayback() && !this.usingFragments && !this.standby &&
        this.nativeSurfaceId && this.relay.hasStartupWindow(2)) {
        this.earlyStartNativePlayback(generation);
      }
      if (this.usesNativePlayback() && this.relay.hasStartupWindow(this.startupWindowThreshold()) &&
        !this.sourceIdled && this.nativeSurfaceId) {
        this.sourceIdled = true;
        await this.controller.runJavaScript('window.appIdleSource?.()');
        if (this.standby) {
          hilog.info(0, 'Shorts', 'Next source has startup fragments');
        }
      }
      if (this.nativeEarlyStarted) {
        this.releaseEarlyNative(generation);
      }
      await this.startAudioHandoff(generation);
    } catch (error) {
      hilog.warn(0x0, 'PlayerRelay', 'SABR pump error %{public}s', String(error));
    } finally {
      this.pumpingSabr = false;
    }
  }

  private async tryFragmentPlayback(generation: number): Promise<void> {
    if (!AppStorage.get<string>('mseSource') || this.readingFragments || this.usingFragments) {
      return;
    }
    this.readingFragments = true;
    try {
      const size = (await this.controller.runJavaScriptExt('window.appFragmentProbe?.prepare() || 0')).getNumber();
      if (!Number.isInteger(size) || size <= 0 || size > 24 * 1024 * 1024) {
        return;
      }
      const merged = await this.readFragmentBytes('window.appFragmentProbe', size, generation);
      if (generation === this.generation) {
        this.usingFragments = true;
        this.pendingFragments = merged;
        this.backgroundPlayback?.update(false, this.title);
        hilog.info(0x0, 'PlayerTakeover', 'Assembled MP4 in app bytes=%{public}d mode=%{public}s', size,
          AppStorage.get<string>('mseSource') ?? '');
        this.controller.loadData(fragmentPlayerPage(), 'text/html', 'UTF-8',
          'https://com.cex.tudoupi/fragment-player', 'https://com.cex.tudoupi/fragment-player');
      }
    } catch (error) {
      hilog.warn(0x0, 'PlayerTakeover', 'Fragment transfer failed %{public}s', (error as Error).message);
    } finally {
      this.readingFragments = false;
    }
  }

  private playNextRecommendation(): boolean {
    if (this.nextStarted || !this.playbackStarted || this.params?.localPath) {
      return false;
    }
    if (this.initialVideo.shorts) {
      this.nextStarted = this.onNextShort();
      return this.nextStarted;
    }
    const current = this.params?.id;
    const next = this.related.find(video => video.id !== current);
    if (!next) {
      return false;
    }
    this.nextStarted = true;
    hilog.info(0x0, 'PlayerRelay', 'Autoplaying next recommendation');
    this.onOpenRelated({ id: next.id, title: next.title, kids: false });
    return true;
  }

  /**
   * 直播自适应画质：仅原生转码播放生效。持续 ≥4s 的缓冲记一次事件（含起播等待与
   * 已起播后的进度冻结卡顿），90s 内 ≥2 次自动降一档（至少间隔 45s）；稳定 3 分钟自动
   * 升一档，升到顶则恢复"自动"。用户手动选清晰度后本次会话内不再自动调整。
   */
  private trackLiveAdaptive(): void {
    const now = Date.now();
    if (!this.liveChat || this.params?.localPath || !this.playbackStarted || this.isPaused ||
      this.playerError || this.standby || this.minimized || this.dragging ||
      !this.usesNativePlayback() ||
      (this.activeQualityPreference() !== 'auto' && !this.liveQualityAdjusted)) {
      this.liveBufferSince = 0;
      this.liveStallSince = 0;
      return;
    }
    if (this.isWaitingToPlay) {
      if (this.liveBufferSince === 0) {
        this.liveBufferSince = now;
      } else if (now - this.liveBufferSince >= 4000) {
        this.liveBufferSince = 0;
        this.liveBufferEpisodes.push(now);
      }
    } else {
      this.liveBufferSince = 0;
    }
    // 已起播后转码流缓冲耗尽表现为进度冻结：同样按缓冲事件计数。
    const native = this.nativeControl;
    if (native?.isActive() && this.nativeVisible && native.shouldPlay()) {
      const time = native.currentTime();
      if (this.liveStallTime >= 0 && Math.abs(time - this.liveStallTime) < 0.04) {
        if (this.liveStallSince === 0) {
          this.liveStallSince = now;
        } else if (now - this.liveStallSince >= 4000) {
          this.liveStallSince = 0;
          this.liveBufferEpisodes.push(now);
        }
      } else {
        this.liveStallSince = 0;
      }
      this.liveStallTime = time;
    } else {
      this.liveStallSince = 0;
      this.liveStallTime = -1;
    }
    this.liveBufferEpisodes = this.liveBufferEpisodes.filter((at: number): boolean => now - at < 90000);
    if (this.liveBufferEpisodes.length >= 2 && now - this.liveQualityAt > 45000) {
      this.adjustLiveQuality(-1);
    } else if (this.liveQualityAdjusted && this.liveBufferEpisodes.length === 0 &&
      now - this.liveQualityAt > 180000) {
      this.adjustLiveQuality(1);
    }
  }

  /** 相对当前档位在可选清晰度中降/升一档（菜单按画质从高到低排序）；升到顶时恢复"自动"。 */
  private adjustLiveQuality(direction: number): void {
    if (!this.params?.id || this.supportedQualities.length === 0 || this.nativeVideoHeight <= 0) {
      return;
    }
    const currentIndex = this.currentQualityIndex();
    if (currentIndex < 0) {
      return;
    }
    let target: SettingChoice | undefined = undefined;
    if (direction < 0) {
      target = currentIndex + 1 < this.supportedQualities.length
        ? this.supportedQualities[currentIndex + 1] : undefined;
    } else {
      if (currentIndex > 0) {
        target = this.supportedQualities[currentIndex - 1];
      }
      if (!target) {
        // 已是最高档且网络稳定：恢复自动画质。
        this.liveQualityAt = Date.now();
        this.liveBufferEpisodes = [];
        this.liveBufferSince = 0;
        this.liveQualityAdjusted = false;
        this.requestedQuality = 'auto';
        this.retriedNativePlayback = false;
        this.nativeLoadRetries = 0;
        hilog.info(0x0, TAG, 'Live adaptive: stable at top level, restoring auto quality');
        this.openLink(this.params.id, this.playbackTime, this.nativeControl?.shouldPlay() ?? !this.isPaused);
        this.showPipMessage(tr('网络已恢复，已切回自动画质', this.uiLocale));
        return;
      }
    }
    if (!target) {
      return;
    }
    const label = target.label;
    this.liveQualityAt = Date.now();
    this.liveBufferEpisodes = [];
    this.liveBufferSince = 0;
    this.liveQualityAdjusted = true;
    this.requestedQuality = target.value;
    this.retriedNativePlayback = false;
    this.nativeLoadRetries = 0;
    if (direction < 0) {
      hilog.warn(0x0, TAG, 'Live adaptive: network slow, downgrading to %{public}s', target.value);
      this.showPipMessage(tr('网络较慢，已自动切换至', this.uiLocale) + ' ' + label);
    } else {
      hilog.info(0x0, TAG, 'Live adaptive: network recovered, upgrading to %{public}s', target.value);
      this.showPipMessage(tr('网络已恢复，已自动提升至', this.uiLocale) + ' ' + label);
    }
    this.openLink(this.params.id, this.playbackTime, this.nativeControl?.shouldPlay() ?? !this.isPaused);
  }

  private async pollPlayer(generation: number, attempt: number, start: number, autoplay: boolean): Promise<void> {
    if (generation !== this.generation) {
      return;
    }
    this.trackLiveAdaptive();
    try {
      await this.restoreAudioRelayVideo(generation);
      if (generation !== this.generation) {
        return;
      }
      const skipWebPoll = this.usesNativePlayback() && this.nativeVisible && !!this.sabrSession &&
        this.sourceIdled && this.duration > 0 && this.sabrVideoFormats.length > 0;
      if (skipWebPoll && !this.subtitleBusy) {
        this.setWebRenderActive(false);
      }
      const sample = skipWebPoll ? undefined : decodePlayer(await this.controller.runJavaScript(READ_PLAYER));
      if (generation !== this.generation) {
        return;
      }
      if (sample?.videoFormats && sample.videoFormats.length > 0) {
        this.sabrVideoFormats = sample.videoFormats;
        this.sabrVideoFormatsId = this.params?.id || '';
      }
      const mode = AppStorage.get<string>('mseSource');
      if (mode === 'rolling' || mode === 'audio') {
        if (mode === 'rolling') {
          this.tryStartSabrSession(generation, sample);
        }
        const feedWindow = !this.foregroundHandoffAt || this.inBackground;
        const sabrHolds = mode === 'rolling' && (!!this.sabrSession || this.sabrStarting ||
          (!this.sabrFailed && Date.now() < this.sabrHoldUntil));
        if (feedWindow && this.sabrSession) {
          this.pumpSabrSession(generation);
        } else if (feedWindow && !sabrHolds) {
          this.feedRollingPlayback(generation, sample?.duration || this.duration);
        }
      } else if (attempt % 4 === 0) {
        this.tryFragmentPlayback(generation);
      }
      if (!this.usesNativePlayback() && this.preferAvc && !this.usingFragments && (sample?.error === 5 ||
        (autoplay && attempt >= 20 && sample?.state === 3 && sample.seconds === 0))) {
        hilog.info(0x0, TAG, 'AVC startup unavailable; using default codecs');
        this.preferAvc = false;
        this.openLink(this.params?.id || '', start, autoplay);
        return;
      }
      if (this.sabrVideoFormats.length > 0 || (sample?.qualities && sample.qualities.length > 0)) {
        const eligible = this.eligibleVideoFormats();
        const options = buildQualityChoices(eligible,
          this.sabrVideoFormats.length > 0 ? undefined : sample?.qualities);
        if (options.map(option => option.value + '=' + option.label).join(',') !==
          this.supportedQualities.map(option => option.value + '=' + option.label).join(',')) {
          this.supportedQualities = options;
        }
      }
      if (this.usesNativePlayback()) {
        if (sample?.error && !this.nativeControl?.isActive()) {
          this.failNativePlayback();
          return;
        }
        if (sample?.duration) {
          this.duration = sample.duration;
        } else {
          // Shorts 原生播放：/watch 被 302 到 /shorts/<id>，无 videoLinkPlayer，
          // sample 恒为 undefined，时长改由 mpv demuxer 提供（否则进度条钉死
          // 100%、拖动/点击进度禁用、历史与进度记录全部失效）。
          const nativeDuration = this.nativeMpv()?.duration() ?? 0;
          if (nativeDuration > 0) {
            this.duration = nativeDuration;
          }
        }
        const native = this.nativeControl;
        if (native?.isActive()) {
          if (this.checkNativePlayback(native)) {
            return;
          }
          if (this.nativeEarlyStarted) {
            // 放行复查不依赖 feedRollingPlayback 后置块：分片流断供时
            // （v1.0.12 直播实测）feed 停转后后置块不再执行，提前拉起的
            // libmpv 会永远停在冻结首帧。此处每个 poll 周期（500ms）直
            // 接复查放行条件，releaseEarlyNative 幂等且自带门控。
            this.releaseEarlyNative(generation);
          }
          this.playerReady = true;
          this.initialLoadDone = true;
          if (this.rates.length <= 1) {
            this.rates = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
          }
          if (native instanceof MpvControlPlayer) {
            this.nativeVideoHeight = native.videoHeight();
            const aspect = native.videoAspect();
            if (aspect > 0 && Number.isFinite(aspect)) {
              this.videoAspectKnown = true;
              if (Math.abs(this.videoAspect - aspect) > 0.001) {
                this.videoAspect = aspect;
              }
            }
            if (this.initialVideo.shorts) {
              native.setCover(this.shortsFitsWindow() && !this.systemPip);
            }
          }
          this.isPlaying = native.isPlaying();
          const paused = !native.shouldPlay();
          if (paused && !this.isPaused) {
            this.showVideoControls();
          }
          this.isPaused = paused;
          this.isWaitingToPlay = !this.nativeVisible && !paused;
          if (this.nativeVisible) {
            this.playerLoadRetries = 0;
            this.nativeLoadRetries = 0;
            this.allowDetails();
          }
          this.playbackStarted = this.playbackStarted || this.nativeVisible;
          this.playbackTime = this.nativeVisible ? native.currentTime() : this.requestedStart;
          this.backgroundPlayback?.reportTimeline(this.playbackTime, this.duration, this.rate);
          if (native.isPlaying()) {
            this.saveCheckpoint();
          }
          this.syncDisplayFrameRate();
        } else if (this.unskippableAdBlocksStartup(sample, attempt)) {
          // 不可跳贴片卡住启动：提前走静默重载，不等到 21s 零分片超时。
          hilog.warn(0x0, TAG, 'Unskippable pre-roll ad; early silent reload');
          this.failNativePlayback();
          return;
        } else if (attempt >= (this.previousQuality !== undefined ? 45 : 40)) {
          if (sample?.state === 1 && sample.seconds > 0.5) {
            // probe 卡死但网页播放器已在正常播放：继续静默重载只会每 ~21s
            // 打断一次观看（v1.0.13 实测 gI462qDWXeY 连续 3 会话零分片、
            // 重载 3 次）。放弃本次原生接管、保留网页播放；卡死原因由
            // feedRollingPlayback 的 Rolling probe idle 日志另行暴露。
            if (!this.webTakeoverKept) {
              this.webTakeoverKept = true;
              this.playbackStarted = true;
              this.isWaitingToPlay = false;
              hilog.warn(0x0, 'PlayerRelay', 'Native takeover stalled; keeping web playback at %{public}d',
                Math.floor(sample.seconds));
            }
            this.playbackTime = sample.seconds;
            this.duration = sample.duration || this.duration;
            this.isPlaying = true;
          } else {
            this.failNativePlayback();
            return;
          }
        }
        this.timer = setTimeout(() => this.pollPlayer(generation, attempt + 1, start, autoplay), 500);
        return;
      }
      if (sample?.error === 153) {
        this.fallbackPlayer(start, autoplay);
        return;
      }
      if (sample && sample.error && this.usingFragments && this.relay) {
        this.relaySuppressed = true;
        this.openLink(this.params?.id || '', this.playbackTime);
        return;
      }
      if (sample && sample.error) {
        this.backgroundPlayback?.update(false, this.title);
        if (sample.error === 5) {
          // 5 = HTML5 播放器瞬时错误，静默重试即可。
          this.schedulePlayerRetry(this.playbackTime, this.requestedAutoplay,
            tr('暂时无法播放此视频。', this.uiLocale));
        } else {
          this.playerError = tr('暂时无法播放此视频。', this.uiLocale);
        }
        return;
      }
      if (sample) {
        this.updatePictureInPicture(sample);
      }
      const native = this.nativeControl;
      if (native?.isActive() && this.checkNativePlayback(native)) {
        return;
      }
      if (sample && this.relay && this.usingFragments && native?.isActive() &&
        (mode === 'rolling' ? this.nativeVisible : native.isPlaying())) {
        sample.ready = true;
        sample.state = native.isPlaying() ? 1 : native.shouldPlay() ? 3 : 2;
        sample.seconds = native.currentTime();
        sample.rate = this.nativeMpv()?.rate() ?? sample.rate;
        sample.rates = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
      }
      if (sample?.ready) {
        if (this.pendingUnmute && !this.standby) {
          this.pendingUnmute = false;
          this.controller.runJavaScript('window.videoLinkPlayer?.setPlaying(true)').catch(() => {});
        }
        if (this.webRecoveryUntil) {
          if (sample.state === 1 || Date.now() >= this.webRecoveryUntil) {
            if (sample.state === 1) {
              hilog.info(0x0, 'PlayerRelay', 'Web recovery playing at %{public}d', Math.floor(sample.seconds));
            }
            this.webRecoveryUntil = 0;
          } else if (!this.inBackground && attempt % 3 === 0 && sample.state !== 3) {
            this.controlPlayer('window.videoLinkPlayer?.setPlaying(true)');
          }
        }
        this.backgroundPlayback?.reportTimeline(sample.seconds, sample.duration, sample.rate);
        if (sample.state === 1 && sample.seconds > 0) {
          this.playbackStarted = true;
          this.playerLoadRetries = 0;
          this.nativeLoadRetries = 0;
          this.allowDetails();
          if (!this.readyReported && !this.standby) {
            this.readyReported = true;
            this.onPlaybackReady(this.initialVideo.id);
          }
        }
        if (sample.state === 0 && this.playNextRecommendation()) {
          return;
        }
        this.playerReady = true;
        this.initialLoadDone = true;
        this.isPlaying = sample.state === 1 || sample.state === 3;
        const keepingAudioTask = this.restartingAudioForSeek || (this.relay && (this.usingFragments ||
          (mode === 'audio' && AppStorage.get<boolean>('inBackground') === true &&
            this.backgroundHandoffRequested && !this.systemPip && !this.minimized)));
        if (!this.nativeControl?.isActive() && !keepingAudioTask) {
          this.backgroundPlayback?.update(this.isPlaying && (sample.state === 1 || sample.seconds > 0),
            this.title || '视频');
        }
        if (sample.state === 2 && !this.isPaused && !this.officialControls) {
          this.showVideoControls();
        }
        this.isPaused = sample.state === 2;
        this.isWaitingToPlay = sample.state <= 0 || sample.state === 5;
        if (this.resuming && (this.isPlaying || Date.now() >= this.resumeUntil)) {
          this.resuming = false;
        }
        this.duration = sample.duration;
        this.rate = sample.rate;
        this.captionSize = sample.captionSize;
        if (this.rates.join(',') !== sample.rates.join(',')) {
          this.rates = sample.rates;
        }
        if (Date.now() >= this.pendingSeekUntil) {
          this.playbackTime = sample.seconds;
        }
      }
    } catch (_) {
      // The document can be between navigations.
    }
    if (generation === this.generation) {
      if (!this.playerReady && attempt >= 14) {
        this.fallbackPlayer(start, autoplay);
      } else {
        this.timer = setTimeout(() => this.pollPlayer(generation, attempt + 1, start, autoplay), 500);
      }
    }
  }

  private fallbackPlayer(start: number, autoplay: boolean): void {
    const id = this.params?.id;
    const context = this.getUIContext().getHostContext();
    if (id && context) {
      this.loadDirectPlayer(id, 'https://' + context.applicationInfo.name.toLowerCase(), start, autoplay);
    }
  }

  private async controlPlayer(script: string): Promise<void> {
    try {
      await this.controller.runJavaScript(script);
    } catch (_) {
      this.feedback = tr('播放器正在加载，请稍后再试。', this.uiLocale);
    }
  }

  private seekPlayback(value: number): void {
    if (!Number.isFinite(value) || this.duration <= 0 || (!this.playerReady && !this.restartingAudioForSeek)) {
      return;
    }
    const target = Math.max(0, Math.min(value, Math.max(0, this.duration - 0.25)));
    if (this.params?.localPath) {
      const native = this.nativeMpv();
      if (native?.isActive() && native.seekTo(target, !this.isPaused)) {
        hilog.info(0x0, TAG, 'In-place local seek to %{public}d ms', Math.round(target * 1000));
        this.playbackTime = target;
        return;
      }
      this.openLocalVideo(target, !this.isPaused);
      return;
    }
    if (this.usingDirectPlayer) {
      this.openLink(this.params?.id || '', target, !this.isPaused);
      return;
    }
    if (this.restartingAudioForSeek || (this.nativeControl?.isActive() && this.relay)) {
      const native = this.nativeMpv();
      if (!this.restartingAudioForSeek && native && this.relay &&
        target >= this.relayTimelineBase + 0.5 && target <= this.relay.timelineEnd() - 0.5) {
        const keepAudio = AppStorage.get<boolean>('inBackground') === true && native.isPlaying();
        if (native.seekTo(target, keepAudio || !this.isPaused)) {
          hilog.info(0x0, TAG, 'In-place relay seek to %{public}d ms, window %{public}d-%{public}d ms',
            Math.round(target * 1000), Math.round(this.relayTimelineBase * 1000),
            Math.round(this.relay.timelineEnd() * 1000));
          this.playbackTime = target;
          return;
        }
      }
      hilog.info(0x0, TAG, 'Seek to %{public}d ms', Math.round(target * 1000));
      const keepAudio = AppStorage.get<boolean>('inBackground') === true &&
        (this.restartingAudioForSeek || this.nativeControl?.isPlaying() === true);
      this.openLink(this.params?.id || '', target, keepAudio || !this.isPaused, keepAudio);
      return;
    }
    this.playbackTime = target;
    this.pendingSeekUntil = Date.now() + 1800;
    this.controlPlayer('window.videoLinkPlayer?.seek(' + target.toString() + ')');
  }

  private nativeMpv(): MpvControlPlayer | undefined {
    return this.nativeControl instanceof MpvControlPlayer ? this.nativeControl : undefined;
  }

  private toggleStatsPanel(): void {
    this.statsVisible = !this.statsVisible;
    this.showVideoControls();
  }

  private startStatsPolling(): void {
    if (this.statsTimer >= 0) {
      return;
    }
    this.statsTimer = setInterval(() => this.pollNativeStats(), 500);
    this.pollNativeStats();
  }

  private stopStatsPolling(): void {
    if (this.statsTimer >= 0) {
      clearInterval(this.statsTimer);
      this.statsTimer = -1;
    }
  }

  private pollNativeStats(): void {
    const native = this.nativeMpv();
    if (!native || !native.isActive()) {
      this.stopStatsPolling();
      return;
    }
    this.statsDownloadSpeed = native.downloadSpeed();
    this.statsCacheDuration = native.cacheDuration();
    this.statsVideoBitrate = native.videoBitrate();
    this.statsFps = native.fps();
    this.statsDroppedFrames = native.droppedFrames();
    const width = native.videoWidth();
    const height = native.videoHeight();
    this.statsResolution = width > 0 && height > 0 ? width.toString() + ' × ' + height.toString() : '';
    const format = native.videoFormat();
    const decoder = native.decoder();
    const parts: string[] = [];
    if (format) {
      parts.push(format);
    }
    if (decoder && decoder !== 'no') {
      parts.push(decoder);
    }
    this.statsDecoder = parts.join(' / ');
    this.statsHdr = this.buildHdrLabel(native.sourceGamma(), native.targetGamma());
    this.statsSuperResolution = tr(native.superResolutionEngaged() ? '已开启' : '未开启', this.uiLocale);
    this.bufferedAhead = native.cacheDuration();
    this.statsSpeedSamples.push(this.statsDownloadSpeed);
    if (this.statsSpeedSamples.length > STATS_SPEED_SAMPLES_MAX) {
      this.statsSpeedSamples.shift();
    }
    this.drawStatsGraph();
  }

  /** 统计面板 HDR 行：源 HDR 类型 + 实际输出 + 屏幕能力。 */
  private buildHdrLabel(gamma: string, targetGamma: string): string {
    const screenSupports = HdrSupport.screenSupportsVideoHdr();
    const screenNote = tr(screenSupports ? '屏幕支持 HDR' : '屏幕不支持 HDR', this.uiLocale);
    if (!gamma) {
      return screenNote;
    }
    if (!HdrSupport.isHdrTransfer(gamma)) {
      return 'SDR · ' + screenNote;
    }
    const sourceLabel = HdrSupport.transferLabel(gamma);
    if (!screenSupports) {
      return sourceLabel + ' · ' + tr('设备不支持 HDR', this.uiLocale);
    }
    const outputHdr = targetGamma.length > 0 ? HdrSupport.isHdrTransfer(targetGamma) : true;
    return sourceLabel + ' · ' + tr(outputHdr ? 'HDR 输出' : 'SDR 输出', this.uiLocale);
  }

  /** 把统计面板 X 坐标限制在播放器区域内。 */
  private clampStatsPanelX(x: number): number {
    const areaWidth = this.playerAreaWidth > 0 ? this.playerAreaWidth : this.availableWidth;
    const max = Math.max(STATS_PANEL_MARGIN, areaWidth - STATS_PANEL_WIDTH - STATS_PANEL_MARGIN);
    return Math.max(STATS_PANEL_MARGIN, Math.min(x, max));
  }

  /** 把统计面板 Y 坐标限制在播放器区域内。 */
  private clampStatsPanelY(y: number): number {
    const areaHeight = this.playerAreaHeight > 0 ? this.playerAreaHeight : this.availableHeight;
    const panelHeight = this.statsPanelHeight > 0 ? this.statsPanelHeight : 140;
    const max = Math.max(STATS_PANEL_MARGIN, areaHeight - panelHeight - STATS_PANEL_MARGIN);
    return Math.max(STATS_PANEL_MARGIN, Math.min(y, max));
  }

  /** 下载速率迷你折线图：绿色曲线 + 半透明填充，随轮询滚动刷新。 */
  private drawStatsGraph(): void {
    if (!this.statsCanvasReady) {
      return;
    }
    const ctx = this.statsCanvasContext;
    const width = ctx.width;
    const height = ctx.height;
    ctx.clearRect(0, 0, width, height);
    const samples = this.statsSpeedSamples;
    if (samples.length < 2 || width <= 0 || height <= 0) {
      return;
    }
    let peak = 0;
    for (const sample of samples) {
      if (sample > peak) {
        peak = sample;
      }
    }
    if (peak <= 0) {
      peak = 1;
    }
    const stepX = width / (STATS_SPEED_SAMPLES_MAX - 1);
    const startX = width - (samples.length - 1) * stepX;
    const pointY = (sample: number): number => height - 2 - sample / peak * (height - 5);
    ctx.beginPath();
    ctx.moveTo(startX, pointY(samples[0]));
    for (let i = 1; i < samples.length; i++) {
      ctx.lineTo(startX + i * stepX, pointY(samples[i]));
    }
    ctx.strokeStyle = '#34A853';
    ctx.lineWidth = 1.5;
    ctx.stroke();
    ctx.lineTo(startX + (samples.length - 1) * stepX, height);
    ctx.lineTo(startX, height);
    ctx.closePath();
    ctx.fillStyle = 'rgba(52,168,83,0.15)';
    ctx.fill();
  }

  /** 复制统计报告到剪贴板。 */
  private copyStatsReport(): void {
    const report: string[] = [
      tr('播放器', this.uiLocale) + ': ' + (this.usesNativePlayback() ? 'mpv' : 'web'),
      tr('视频 ID', this.uiLocale) + ': ' + (this.params?.id || '—'),
      tr('进度', this.uiLocale) + ': ' + this.clockLabel(this.playbackTime) + ' / ' + this.clockLabel(this.duration),
      tr('分辨率', this.uiLocale) + ': ' + (this.statsResolution || '—'),
      tr('帧率', this.uiLocale) + ': ' + (this.statsFps > 0 ? this.statsFps.toFixed(2) + ' fps' : '—'),
      tr('码率', this.uiLocale) + ': ' +
        (this.statsVideoBitrate > 0 ? this.formatBitrate(this.statsVideoBitrate) : '—'),
      tr('下载速率', this.uiLocale) + ': ' +
        (this.statsDownloadSpeed > 0 ? this.formatRate(this.statsDownloadSpeed) : '—'),
      tr('缓冲', this.uiLocale) + ': ' +
        (this.statsCacheDuration > 0 ? this.statsCacheDuration.toFixed(1) + ' s' : '—'),
      tr('丢帧', this.uiLocale) + ': ' + this.statsDroppedFrames.toString(),
      tr('解码', this.uiLocale) + ': ' + (this.statsDecoder || '—'),
      'HDR: ' + (this.statsHdr || '—'),
      tr('超分', this.uiLocale) + ': ' + (this.statsSuperResolution || '—'),
    ];
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, report.join('\n'));
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.getUIContext().getPromptAction().showToast({
          message: tr('已复制', this.uiLocale), duration: 1500
        });
      }).catch(() => {});
    } catch (_) {
      // 剪贴板不可用时静默失败。
    }
  }

  private formatRate(bytesPerSecond: number): string {
    if (bytesPerSecond >= 1024 * 1024) {
      return (bytesPerSecond / 1024 / 1024).toFixed(2) + ' MB/s';
    }
    if (bytesPerSecond >= 1024) {
      return (bytesPerSecond / 1024).toFixed(1) + ' KB/s';
    }
    return Math.round(bytesPerSecond) + ' B/s';
  }

  private formatBitrate(bitsPerSecond: number): string {
    if (bitsPerSecond >= 1000000) {
      return (bitsPerSecond / 1000000).toFixed(2) + ' Mbps';
    }
    if (bitsPerSecond >= 1000) {
      return (bitsPerSecond / 1000).toFixed(0) + ' Kbps';
    }
    return Math.round(bitsPerSecond) + ' bps';
  }

  private playedBarPercent(): number {
    const total = Math.max(1, this.duration);
    const value = this.dragging ? this.seekPreview : this.playbackTime;
    return Math.max(0, Math.min(100, value / total * 100));
  }

  private bufferBarPercent(): number {
    const total = Math.max(1, this.duration);
    const end = this.playbackTime + this.bufferedAhead;
    return Math.max(this.playedBarPercent(), Math.min(100, end / total * 100));
  }

  private previewBubbleX(): number {
    if (this.progressTrackWidth <= 0) {
      return 0;
    }
    const raw = this.playedBarPercent() / 100 * this.progressTrackWidth;
    return Math.max(30, Math.min(this.progressTrackWidth - 30, raw));
  }

  private async requestSeekThumbnail(): Promise<void> {
    const storyboard = this.storyboard;
    const videoId = this.params?.id;
    if (!storyboard || !videoId || this.storyboardVideoId !== videoId ||
      !this.dragging || this.seekThumbBusy) {
      return;
    }
    this.seekThumbBusy = true;
    const seconds = this.seekPreview;
    const seq = ++this.seekThumbSeq;
    try {
      const pixel = await storyboard.thumbnail(seconds);
      if (pixel && seq === this.seekThumbSeq && this.dragging) {
        this.seekThumbnail = pixel;
      }
    } catch (_) {
      // 预览图加载失败时继续使用当前图或占位。
    } finally {
      this.seekThumbBusy = false;
    }
  }

  private clockLabel(seconds: number): string {
    const whole = Math.max(0, Math.floor(seconds));
    const minutes = Math.floor(whole / 60);
    const remainder = (whole % 60).toString().padStart(2, '0');
    return minutes < 60 ? minutes.toString() + ':' + remainder :
      Math.floor(minutes / 60).toString() + ':' + (minutes % 60).toString().padStart(2, '0') + ':' + remainder;
  }

  private stopDisplaySync(): void {
    if (this.frameRateRangeKey.length === 0) {
      return;
    }
    this.frameRateRangeKey = '';
    try {
      this.frameRateSync?.stop();
    } catch (_) {
      // Ignore DisplaySync teardown errors on unsupported devices.
    }
  }

  private syncDisplayFrameRate(): void {
    // 仅在全屏（或沉浸短视频）、原生播放已出画、正在播放、无控件/菜单/统计/评论覆盖、
    // 非后台非小窗非画中画时申报 LTPO 期望帧率区间，退出上述条件立即恢复系统自适应高刷。
    const native = this.nativeMpv();
    const immerse = this.fullscreen || (this.initialVideo.shorts && this.shortsImmersive);
    const active = !!native?.isActive() && this.nativeVisible && this.isPlaying && !this.isPaused &&
      immerse && !this.videoControlsVisible && !this.menu && !this.commentsOpen &&
      !this.minimized && !this.standby && !this.inBackground && !this.systemPip && !this.statsVisible;
    if (!active || !native) {
      this.stopDisplaySync();
      return;
    }
    const fps = native.fps();
    if (!Number.isFinite(fps) || fps <= 0) {
      return;
    }
    let minFps = 30;
    let expectedFps = 60;
    let maxFps = 60;
    if (fps <= 26) {
      minFps = 24;
      expectedFps = 48;
      maxFps = 60;
    } else if (fps <= 32) {
      minFps = 30;
      expectedFps = 30;
      maxFps = 60;
    } else if (fps <= 62) {
      // 遵循 @performance/no-high-loaded-frame-rate-range：min < max，避免 LTPO 60/90/120Hz 跳变。
      minFps = 45;
      expectedFps = 60;
      maxFps = 60;
    } else {
      minFps = 60;
      expectedFps = 90;
      maxFps = 120;
    }
    const key = `${minFps}:${expectedFps}:${maxFps}`;
    if (key === this.frameRateRangeKey) {
      return;
    }
    try {
      if (!this.frameRateSync) {
        this.frameRateSync = displaySync.create();
      }
      const sync = this.frameRateSync;
      const wasStopped = this.frameRateRangeKey.length === 0;
      const range: ExpectedFrameRateRange = { min: minFps, expected: expectedFps, max: maxFps };
      this.getUIContext().runScopedTask(() => {
        sync.setExpectedFrameRateRange(range);
        if (wasStopped) {
          sync.start();
        }
      });
      this.frameRateRangeKey = key;
      hilog.info(0x0, 'PlayerRelay', 'DisplaySync LTPO range=%{public}s (videoFps=%{public}d)',
        key, Math.round(fps));
    } catch (_) {
      this.frameRateRangeKey = '';
    }
  }

  private showVideoControls(): void {
    this.stopDisplaySync();
    if (!this.videoControlsVisible) {
      this.getUIContext().animateTo({ duration: 150 }, () => { this.videoControlsVisible = true; });
    }
    clearTimeout(this.controlsTimer);
    if (this.nativeMpv()) {
      this.startStatsPolling();
    }
    if (this.initialVideo.shorts) {
      return;
    }
    this.controlsTimer = setTimeout(() => {
      if (this.menu || this.dragging || this.statsVisible || (this.isPaused && !this.resuming)) {
        this.showVideoControls();
      } else {
        this.getUIContext().animateTo({ duration: 180 }, () => { this.videoControlsVisible = false; });
        if (!this.statsVisible) {
          this.stopStatsPolling();
        }
        setTimeout(() => this.syncDisplayFrameRate(), 220);
      }
    }, VIDEO_CONTROLS_TIMEOUT);
  }

  private showsPauseCover(): boolean {
    return this.isPaused && !this.resuming && !this.minimized && !this.officialControls &&
      !this.usingDirectPlayer && !this.params?.localPath && !this.initialVideo.shorts;
  }

  /**
   * PC/2in1 键盘与智慧屏遥控器按键适配：
   * 空格/回车/遥控确认=播放暂停，左右方向键=±10s，F=全屏，Esc=关菜单/退出全屏。
   * 返回 true 消费按键，避免继续冒泡触发其他行为。
   */
  private onPlayerKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) {
      return false;
    }
    if (this.menu && event.keyCode !== KeyCode.KEYCODE_ESCAPE) {
      return false;
    }
    switch (event.keyCode) {
      case KeyCode.KEYCODE_SPACE:
      case KeyCode.KEYCODE_ENTER:
      case KeyCode.KEYCODE_DPAD_CENTER:
        if (this.minimized) {
          this.minimized = false;
          this.showVideoControls();
        } else {
          this.togglePlayback();
          this.showVideoControls();
        }
        return true;
      case KeyCode.KEYCODE_DPAD_LEFT:
        if (!this.minimized && this.duration > 0) {
          this.seekPlayback(this.playbackTime - 10);
          this.showVideoControls();
          return true;
        }
        return false;
      case KeyCode.KEYCODE_DPAD_RIGHT:
        if (!this.minimized && this.duration > 0) {
          this.seekPlayback(this.playbackTime + 10);
          this.showVideoControls();
          return true;
        }
        return false;
      case KeyCode.KEYCODE_F:
        if (!this.initialVideo.shorts && !this.minimized) {
          this.nativeFullscreen = !this.fullscreen;
          this.setFullscreen(this.nativeFullscreen);
          return true;
        }
        return false;
      case KeyCode.KEYCODE_ESCAPE:
        if (this.menu) {
          this.menu = '';
          return true;
        }
        if (this.fullscreen || this.minimized) {
          return this.handleBack();
        }
        return false;
      default:
        return false;
    }
  }

  private togglePlayback(): void {
    this.webRecoveryUntil = 0;
    clearTimeout(this.playerTapTimer);
    if (this.localCompleted) {
      this.openLocalVideo(0, true);
      return;
    }
    if (this.nativeControl?.isActive()) {
      const resume = !this.nativeControl.shouldPlay();
      hilog.info(0x0, TAG, 'Toggle native playback: %{public}s', resume ? 'play' : 'pause');
      this.requestedAutoplay = resume;
      this.nativeControl.setPlayingFromSession(resume);
      return;
    }
    if (this.usesNativePlayback()) {
      return;
    }
    if (!this.isPaused) {
      this.controlPlayer('window.videoLinkPlayer?.toggle()');
      return;
    }
    if (this.resuming) {
      return;
    }
    this.resuming = true;
    this.resumeUntil = Date.now() + 2200;
    const generation = this.generation;
    this.playerTapTimer = setTimeout(() => {
      if (generation === this.generation) {
        this.controlPlayer('window.videoLinkPlayer?.setPlaying(true)');
      }
    }, 100);
  }

  private updatePictureInPicture(sample: PlayerState): void {
    this.pipBridgeReady = sample.pipReady;
    this.videoCodec = sample.videoCodec;
    if (sample.pipSequence === this.pipSequence) {
      return;
    }
    this.pipSequence = sample.pipSequence;
    hilog.info(0x0, TAG, 'PiP %{public}s %{public}s', sample.pipStatus, sample.pipDetail);
    if (sample.pipStatus === 'entered') {
      this.systemPip = true;
      if (this.fullscreen) {
        this.nativeFullscreen = false;
        this.setFullscreen(false);
      }
    } else if (sample.pipStatus === 'left') {
      this.systemPip = false;
    } else if (sample.pipStatus === 'fallback') {
      this.openInAppMiniPlayer();
    } else if (sample.pipStatus === 'gesture-needed') {
      this.showPipMessage(tr('请再触摸一次视频画面，以开启系统画中画', this.uiLocale));
    }
  }

  private requestSystemPip(): void {
    if (this.nativeVisible && this.nativeControl?.isActive()) {
      this.startNativePip();
      return;
    }
    if (this.usesNativePlayback()) {
      this.showPipMessage(tr('播放器正在加载，请稍后开启画中画', this.uiLocale));
      return;
    }
    if (this.relay && this.usingFragments) {
      this.relaySuppressed = true;
      this.openLink(this.params?.id || '', this.playbackTime);
      this.showPipMessage(tr('已恢复网页播放，画面起播后可开启系统画中画', this.uiLocale));
      return;
    }
    if (this.pipBridgeReady && this.isPlaying) {
      if (!this.preferAvc && this.videoCodec && this.videoCodec !== 'avc') {
        this.preferAvc = true;
        this.openLink(this.params?.id || '', this.playbackTime);
        this.showPipMessage(tr('正在切换画中画兼容格式，起播后再点一次画中画', this.uiLocale));
        return;
      }
      this.controlPlayer('window.videoLinkPlayer?.requestPip()');
    } else {
      this.openInAppMiniPlayer();
    }
  }

  private async startNativePip(): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (!context || this.nativePip || this.openingNativePip) {
      return;
    }
    this.openingNativePip = true;
    const generation = this.generation;
    try {
      const pip = await PiPWindow.create({ context, componentController: this.nativeSurface,
        contentWidth: Math.max(1, Math.round(720 * this.videoAspect)), contentHeight: 720,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY, defaultWindowSizeType: 1 });
      if (generation !== this.generation) {
        return;
      }
      pip.setAutoStartEnabled(false);
      this.nativePip = pip;
      pip.on('stateChange', state => {
        if (this.nativePip !== pip) {
          return;
        }
        if (state === PiPWindow.PiPState.STARTED) {
          this.systemPip = true;
          if (this.fullscreen) {
            this.nativeFullscreen = false;
            this.setFullscreen(false);
          }
        } else if (state === PiPWindow.PiPState.STOPPED || state === PiPWindow.PiPState.ERROR) {
          this.nativePip = undefined;
          this.systemPip = false;
        }
        hilog.info(0x0, TAG, 'Native PiP state=%{public}d', state);
      });
      await pip.startPiP();
    } catch (_) {
      if (generation === this.generation) {
        this.nativePip = undefined;
        this.systemPip = false;
        this.openInAppMiniPlayer();
      }
    } finally {
      this.openingNativePip = false;
    }
  }

  private showPipMessage(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message });
    } catch (_) {
      // The watch page may have left the foreground.
    }
  }

  private openInAppMiniPlayer(): void {
    this.showPipMessage(tr('系统画中画暂不可用，已切换到应用内小窗', this.uiLocale));
    this.minimizePlayer();
  }

  private tapVideo(): void {
    if (this.initialVideo.shorts && !this.minimized) {
      if (this.videoControlsVisible) {
        this.videoControlsVisible = false;
        this.menu = '';
      } else {
        this.showVideoControls();
      }
      return;
    }
    if (this.showsPauseCover() || this.resuming) {
      this.showVideoControls();
      return;
    }
    const wasPlaying = this.isPlaying;
    const generation = this.generation;
    if (this.minimized) {
      this.minimized = false;
    } else {
      this.showVideoControls();
    }
    if (this.usingDirectPlayer || !this.playerReady) {
      return;
    }
    // ArkWeb also forwards the tap to the embed. Keep the prior playback state after it handles the tap.
    clearTimeout(this.playerTapTimer);
    this.playerTapTimer = setTimeout(() => {
      if (this.generation === generation) {
        this.controlPlayer('window.videoLinkPlayer?.setPlaying(' + (wasPlaying ? 'true' : 'false') + ')');
      }
    }, 230);
  }

  private shortsFitsWindow(): boolean {
    return this.initialVideo.shorts === true && !this.minimized && this.availableWidth > 0 &&
      this.availableHeight > 0 && (this.availableWidth >= this.availableHeight) === (this.videoAspect >= 1);
  }

  private syncShortsWindow(): void {
    if (!this.initialVideo.shorts || this.nativeFullscreen) {
      return;
    }
    const immersive = this.shortsWindowActive && !this.systemPip && this.shortsFitsWindow();
    if (this.shortsImmersive === immersive) {
      return;
    }
    this.shortsImmersive = immersive;
    const context = this.getUIContext().getHostContext();
    if (context) {
      window.getLastWindow(context).then(async mainWindow => {
        if (this.shortsImmersive === immersive) {
          await mainWindow.setWindowLayoutFullScreen(immersive);
          if (this.shortsImmersive === immersive) {
            await mainWindow.setWindowSystemBarEnable(immersive ? [] : ['status', 'navigation']);
          }
        }
      }).catch(() => {});
    }
  }

  private async setShortsOrientation(orientation: window.Orientation): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (context) {
      try {
        const mainWindow = await window.getLastWindow(context);
        await mainWindow.setPreferredOrientation(orientation);
      } catch (_) {
        // The layout still adapts to the current orientation.
      }
    }
  }

  private async setFullscreen(entered: boolean): Promise<void> {
    this.fullscreen = entered;
    clearTimeout(this.controlsTimer);
    this.videoControlsVisible = false;
    this.menu = '';
    if (!entered) {
      this.stopDisplaySync();
    }
    if (entered) {
      // 全屏下简介/评论标签页不可见，收起评论避免后台空轮询。
      if (this.commentsOpen) {
        this.closeComments();
      }
    } else if (!this.initialVideo.shorts) {
      if (this.commentsOpen && this.infoTab !== 1) {
        // 从全屏返回时把仍在查看的评论带回标签页布局。
        this.switchInfoTab(1);
      } else if (!this.commentsOpen && this.infoTab === 1) {
        // 全屏前收起的评论标签页：恢复加载。
        this.openComments();
      }
    }
    if (entered && this.isPaused && !this.officialControls) {
      this.showVideoControls();
    }
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    try {
      const mainWindow = await window.getLastWindow(context);
      if (this.fullscreen !== entered) {
        return;
      }
      const immerseShort = !entered && this.shortsWindowActive && !this.systemPip && this.shortsFitsWindow();
      this.shortsImmersive = !!immerseShort;
      await mainWindow.setWindowLayoutFullScreen(entered || !!immerseShort);
      if (entered) {
        await mainWindow.setWindowSystemBarEnable([]);
        await mainWindow.setPreferredOrientation(this.initialVideo.shorts && this.videoAspect < 1 ?
          window.Orientation.PORTRAIT : window.Orientation.LANDSCAPE);
      } else {
        await mainWindow.setPreferredOrientation(this.initialVideo.shorts ?
          window.Orientation.AUTO_ROTATION_RESTRICTED : window.Orientation.UNSPECIFIED);
        await mainWindow.setWindowSystemBarEnable(immerseShort ? [] : ['status', 'navigation']);
      }
      hilog.info(0x0, TAG, 'Fullscreen %{public}s', entered ? 'entered' : 'exited');
    } catch (_) {
      hilog.warn(0x0, TAG, 'Fullscreen window transition unavailable');
    }
  }

  private handleBack(): boolean {
    if (this.initialVideo.shorts && this.commentsOpen) {
      if (this.replyParent) {
        this.backToComments();
      } else {
        this.closeComments();
      }
      return true;
    }
    if (this.fullscreen && this.commentsOpen) {
      if (this.replyParent) {
        this.backToComments();
      } else {
        this.closeComments();
      }
      return true;
    }
    if (this.fullscreen && this.fullScreenExit) {
      this.fullScreenExit.exitFullScreen();
      return true;
    }
    if (this.nativeFullscreen) {
      this.nativeFullscreen = false;
      this.setFullscreen(false);
      return true;
    }
    if (this.minimized) {
      this.minimized = false;
      return true;
    }
    if (this.replyParent) {
      this.backToComments();
      return true;
    }
    if (this.infoTab !== 0) {
      this.selectInfoTab(0);
      return true;
    }
    this.onClose();
    return true;
  }

  private handleVideoSwipe(offset: number): void {
    if (Math.abs(offset) < 32) {
      return;
    }
    if (offset > 0) {
      this.minimizePlayer();
    } else if (this.minimized) {
      this.minimized = false;
    } else if (!this.fullscreen) {
      this.nativeFullscreen = true;
      this.setFullscreen(true);
    }
  }

  private minimizePlayer(): void {
    this.menu = '';
    if (this.fullscreen) {
      this.handleBack();
    }
    this.minimized = true;
  }

  private switchPlayerControls(official: boolean): void {
    this.menu = '';
    this.officialControls = official;
    if (!official) {
      this.captionsRequested = false;
    }
    this.openLink(this.params?.id || '', this.playbackTime, this.isPlaying);
  }

  @Builder
  videoHeader() {
    Row({ space: 8 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(20).fontColor([SURFACE])
      }.width(36).height(36).backgroundColor(this.glassSupported ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.transportGlass)
        .accessibilityText(this.fullscreen ? tr('退出全屏', this.uiLocale) : tr('返回', this.uiLocale)).onClick(() => this.handleBack())
      Blank()
      if (this.officialControls && !this.usingDirectPlayer) {
        Button(tr('返回应用控件', this.uiLocale), { type: ButtonType.Capsule })
          .height(34).fontSize(12).fontColor(SURFACE)
          .backgroundColor(this.glassSupported ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.transportGlass)
          .onClick(() => this.switchPlayerControls(false))
      } else if (!this.usingDirectPlayer && this.videoControlsVisible) {
        this.playerButtonGroup()
      }
    }.width('100%').height('100%').padding({ left: 20, right: 20 })
  }

  @Builder
  centerPlaybackButton() {
    Row() {
      Button({ type: ButtonType.Circle }) {
        if (this.isPlaying) {
          SymbolGlyph($r('sys.symbol.pause_fill')).fontSize(31).fontColor([SURFACE])
        } else {
          SymbolGlyph($r('sys.symbol.play_fill')).fontSize(32).fontColor([SURFACE])
        }
      }.width(68).height(68).backgroundColor(this.glassSupported ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.playGlass)
        .accessibilityText(this.isPlaying ? tr('暂停播放', this.uiLocale) : tr('继续播放', this.uiLocale)).onClick(() => this.togglePlayback())
    }.width('100%').height('100%').justifyContent(FlexAlign.Center)
  }

  private updateNativeSurface(area: Area): void {
    const ui = this.getUIContext();
    const width = Math.round(ui.vp2px(Number(area.width)));
    const height = Math.round(ui.vp2px(Number(area.height)));
    if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) {
      return;
    }
    this.nativeSurfaceWidth = width;
    this.nativeSurfaceHeight = height;
    if (this.nativeControl instanceof MpvControlPlayer) {
      this.nativeControl.resize(width, height);
    }
  }

  private shortCommentLabel(label: string, fallback: string): string {
    const count = label.match(/[0-9]+(?:[.,，][0-9]+)*(?:\s*[万萬亿億KMB])?/i)?.[0] || fallback;
    if (!count) {
      return tr('评论', this.uiLocale);
    }
    return /[万萬亿億KMB]/i.test(count) || Number(count.replace(/[,，]/g, '')) > 99 ? '99+' : count;
  }

  @Builder
  shortOverlay() {
    Row() {
      Column({ space: 6 }) {
        if (this.channel) {
          Row({ space: 7 }) {
            if (this.channelAvatar) {
              Image(this.channelAvatar).width(27).height(27).borderRadius(14).objectFit(ImageFit.Cover)
            }
            Text(this.channel).fontSize(14).fontWeight(FontWeight.Bold).fontColor(SURFACE)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .textShadow({ radius: 5, color: BACKGROUND, offsetY: 1 })
          }.onClick(() => this.openChannel())
        }
        Text(this.displayTitle()).fontSize(14).fontColor(SURFACE).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textShadow({ radius: 6, color: BACKGROUND, offsetY: 1 })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1).padding({ right: 12, bottom: 4 })
        .hitTestBehavior(HitTestMode.Transparent)
      Column({ space: 8 }) {
        ShortAction({ icon: this.isPlaying ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'),
          label: this.isPlaying ? tr('暂停', this.uiLocale) : tr('播放', this.uiLocale), spoken: this.isPlaying ? tr('暂停播放', this.uiLocale) : tr('继续播放', this.uiLocale),
          onPress: () => this.togglePlayback() })
        ShortAction({ icon: this.liked ? $r('sys.symbol.hand_thumbsup_fill') : $r('sys.symbol.hand_thumbsup'),
          label: this.likes || this.shortsCounts?.likes || tr('点赞', this.uiLocale), spoken: this.liked ? tr('取消点赞', this.uiLocale) : tr('点赞', this.uiLocale),
          onPress: () => this.interact('like') })
        ShortAction({ icon: $r('sys.symbol.message'),
          label: this.shortCommentLabel(this.commentCount, this.shortsCounts?.comments || ''),
          spoken: tr('展开评论', this.uiLocale), onPress: () => this.openComments() })
        ShortAction({ icon: $r('sys.symbol.share'), label: tr('分享', this.uiLocale), spoken: tr('分享', this.uiLocale), onPress: () => this.shareVideo() })
        ShortAction({ icon: $r('sys.symbol.arrow_down_to_line'),
          label: this.downloadMounted ? this.downloadPercent.toString() + '%' : tr('下载', this.uiLocale), spoken: tr('下载', this.uiLocale),
          onPress: () => this.requestVideoDownload() })
      }
    }.width('100%').padding({ left: 18, right: 12 })
      .alignItems(VerticalAlign.Bottom).hitTestBehavior(HitTestMode.Transparent)
  }

  @Builder
  playback() {
    Stack({ alignContent: Alignment.Bottom }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.initialVideo.shorts && !this.nativeVisible) {
          Image('https://i.ytimg.com/vi/' + this.initialVideo.id + '/hqdefault.jpg')
            .width('100%').height('100%').objectFit(this.shortsFitsWindow() ? ImageFit.Cover : ImageFit.Contain)
            .zIndex(2).hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
        }
        if (!this.params?.localPath) {
          // 登录态用于播放=关闭时以隐身模式加载（独立 cookie 空间，匿名直连），
          // 评论/直播聊天等其余 webview 不受影响，保持登录。
          Web({ src: '', controller: this.controller,
            incognitoMode: AppStorage.get<boolean>('loginPlayback') === false })
          .mediaOptions({ audioExclusive: false, audioSessionType: AudioSessionType.AMBIENT })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .fileAccess(false)
          .mediaPlayGestureAccess(false)
          .enableWebAVSession(false)
          .javaScriptOnDocumentStart(this.fragmentScripts())
          .enableNativeMediaPlayer({
            enable: AppStorage.get<boolean>('nativeProbe') === true, shouldOverlay: false
          })
          .onControllerAttached(() => {
            const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
            if (context && AppStorage.get<boolean>('nativeProbe') === true) {
              this.controller.onCreateNativeMediaPlayer((handler, info) => {
                const native = probeNativeTakeover(handler, info, context, this.pendingFragments,
                  this.relayUrl || undefined, this.backgroundPlayback);
                if (native) {
                  this.nativeControl = native;
                  this.restartingAudioForSeek = false;
                  native.setTimelineBase(this.relayTimelineBase);
                  const generation = this.generation;
                  if (this.relay) {
                    native.setStartHandler(() => {
                      if (generation === this.generation && this.nativeControl === native &&
                        (this.inBackground || AppStorage.get<boolean>('deferredRelay') !== true)) {
                        this.controlPlayer('window.appCommitBackground?.()');
                      }
                    });
                  }
                  native.setCompletionHandler(() => {
                    if (generation === this.generation) {
                      this.playbackStarted = true;
                      this.playNextRecommendation();
                    }
                  });
                  this.publishMediaPresentation();
                  this.pendingFragments = undefined;
                }
                return native;
              });
            }
            this.openInitialVideo();
          })
          .onErrorReceive(event => {
            if (event?.request.isMainFrame()) {
              hilog.warn(0x0, TAG, 'Main-frame load error %{public}d', event.error.getErrorCode());
              this.schedulePlayerRetry(this.requestedStart, this.requestedAutoplay,
                tr('无法连接，请检查网络后重试', this.uiLocale));
            }
          })
          .onFullScreenEnter(event => {
            this.fullScreenExit = event.handler;
            this.setFullscreen(true);
          })
          .onFullScreenExit(() => {
            this.fullScreenExit = undefined;
            this.setFullscreen(false);
          })
          .width('100%').height('100%').backgroundColor(BACKGROUND)
          .opacity(this.usesNativePlayback() ? 0 : 1)
          // 原生 SABR 播放出画后隐藏底层 Web，移除与 XComponent 视频层重叠的 RosenWeb SurfaceNode，
          // 减少 Render Service HWC 硬件直通合成干扰（同时保持 Web 实例存活供 JS/切换视频使用）。
          .visibility((this.showsPauseCover() && !this.usesNativePlayback()) ||
            (this.usesNativePlayback() && this.nativeVisible && !!this.sabrSession) ? Visibility.Hidden : Visibility.Visible)
          .accessibilityLevel(this.usesNativePlayback() ? 'no-hide-descendants' : 'auto')
          .hitTestBehavior(this.usesNativePlayback() ? HitTestMode.None : HitTestMode.Default)
          .parallelGesture(TapGesture({ distanceThreshold: this.initialVideo.shorts ? 6 : undefined })
            .onAction(() => this.tapVideo()))
        }
        if (this.params?.localPath || AppStorage.get<string>('mseSource') === 'rolling') {
          XComponent({ id: 'app-native-video-' + this.initialVideo.id, type: XComponentType.SURFACE, controller: this.nativeSurface })
            .onLoad(() => {
              this.nativeSurfaceId = this.nativeSurface.getXComponentSurfaceId();
              if (this.params?.localPath) {
                this.openInitialVideo();
              }
            })
            .width('100%').height('100%').renderFit(RenderFit.RESIZE_CONTAIN)
            .onAreaChange((_oldArea: Area, area: Area) => this.updateNativeSurface(area))
            .zIndex(this.usesNativePlayback() ? 1 : -1)
            .gesture(TapGesture({ distanceThreshold: this.initialVideo.shorts ? 6 : undefined }).onAction(() => {
              if (this.minimized) {
                this.minimized = false;
                this.showVideoControls();
              } else if (this.initialVideo.shorts) {
                this.tapVideo();
              } else {
                this.showVideoControls();
              }
            }))
        }
        if (!this.initialVideo.shorts && !this.params?.localPath && !this.initialLoadDone &&
          !this.usingDirectPlayer && !this.playerError) {
          // 首次加载期间用封面图垫底，避免黑屏等待。
          Image('https://i.ytimg.com/vi/' + this.initialVideo.id + '/hqdefault.jpg')
            .width('100%').height('100%').objectFit(ImageFit.Cover)
            .zIndex(2).hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
        }
        if (!this.params?.localPath && !this.usesNativePlayback() && !this.initialLoadDone &&
          !this.usingDirectPlayer && !this.playerError && !this.minimized && !this.standby) {
          LoadingProgress().width(36).height(36).color(SURFACE).zIndex(3)
            .accessibilityText(tr('正在缓冲视频', this.uiLocale))
        }
        if (this.usesNativePlayback() && !this.nativeVisible && !this.playerError && !this.isPaused && !this.minimized &&
          !this.standby) {
          LoadingProgress().width(36).height(36).color(SURFACE).zIndex(3)
            .accessibilityText(tr('正在缓冲视频', this.uiLocale))
        }
        if (this.playerError && (this.initialVideo.shorts || this.params?.localPath)) {
          Column({ space: 8 }) {
            Text(this.playerError).fontSize(14).fontColor(SURFACE).textAlign(TextAlign.Center)
            Button(tr('重试', this.uiLocale)).onClick(() => this.manualPlayerRetry())
          }.padding(16).zIndex(2)
        }
        if (this.showsPauseCover()) {
          Image('https://i.ytimg.com/vi/' + (this.params?.id || '') + '/mqdefault.jpg')
            .width('100%').height('100%').objectFit(ImageFit.Contain).accessibilityLevel('no').zIndex(2)
            .onClick(() => this.showVideoControls())
        }
        if (!this.initialVideo.shorts && !this.minimized && !this.officialControls && !this.usingDirectPlayer &&
          (this.showsPauseCover() || (this.params?.localPath && this.isPaused) ||
            (!this.usesNativePlayback() && this.isWaitingToPlay && this.playerReady) ||
            (this.videoControlsVisible && this.isPlaying))) {
          Navigation()
            .mode(NavigationMode.Stack)
            .titleMode(NavigationTitleMode.Mini)
            .hideBackButton(true)
            .hideToolBar(true)
            .title({ builder: this.centerPlaybackButton, height: 76 }, { backgroundColor: Color.Transparent })
            .width(80).height(76).backgroundColor(Color.Transparent).zIndex(2)
        }
      }.width('100%').height('100%')
      if (this.initialVideo.shorts && this.videoControlsVisible && !this.minimized && !this.systemPip && !this.commentsOpen) {
        Column() {
          this.shortOverlay()
        }.width('100%').margin({ bottom: this.videoControlsVisible ? 58 : 24 })
          .zIndex(2).hitTestBehavior(HitTestMode.Transparent)
      }
      if (!this.minimized && (this.videoControlsVisible || this.officialControls || this.usingDirectPlayer ||
        this.playerError)) {
        Navigation()
          .mode(NavigationMode.Stack)
          .titleMode(NavigationTitleMode.Mini)
          .hideBackButton(true)
          .hideToolBar(true)
          .title({ builder: this.videoHeader, height: 42 }, { backgroundColor: Color.Transparent })
          .height(42).width('100%').position({ x: 0, y: 25 }).backgroundColor(Color.Transparent)
          .transition(TransitionEffect.OPACITY)
          .onTouch(() => this.showVideoControls())
      }
      if (this.statsVisible && !this.minimized && !this.standby) {
        Column() {
          this.statsPanel()
        }.position({ x: this.statsPanelX, y: this.statsPanelY }).zIndex(4).hitTestBehavior(HitTestMode.Default)
          .onAreaChange((_oldArea: Area, area: Area) => {
            this.statsPanelHeight = Number(area.height);
          })
          .gesture(PanGesture({ fingers: 1, distance: 2 })
            .onActionStart(() => {
              this.statsDragOriginX = this.statsPanelX;
              this.statsDragOriginY = this.statsPanelY;
            })
            .onActionUpdate((event: GestureEvent) => {
              this.statsPanelX = this.clampStatsPanelX(this.statsDragOriginX + event.offsetX);
              this.statsPanelY = this.clampStatsPanelY(this.statsDragOriginY + event.offsetY);
            }))
      }
      if (!this.minimized && !this.officialControls && !this.usingDirectPlayer &&
        this.videoControlsVisible) {
        Row() {
          this.playbackProgress()
        }.height(36).width('94%').constraintSize({ maxWidth: 540 }).margin({ bottom: this.fullscreen ? 20 : 1 })
          .transition(TransitionEffect.OPACITY).zIndex(3)
          .onTouch(() => this.showVideoControls())
      }
      if (this.liveChat && this.liveOverlayOn && !this.initialVideo.shorts && !this.minimized &&
        !this.standby && !this.systemPip && this.liveMessages.length > 0) {
        Row() {
          Column({ space: 4 }) {
            ForEach(this.liveOverlayMessages(), (message: LiveChatMessage) => {
              Row({ space: 5 }) {
                if (message.time) {
                  Text(message.time).fontSize(10).fontColor('#99FFFFFF')
                }
                Text(this.liveAuthorPrefix(message) + message.message)
                  .fontSize(12).fontColor(SURFACE).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .constraintSize({ maxWidth: '70%' })
              }
              .padding({ left: 9, right: 9, top: 3, bottom: 3 })
              .backgroundColor('#59000000').borderRadius(11)
              .constraintSize({ maxWidth: '78%' })
            }, (message: LiveChatMessage) => message.id)
          }.alignItems(HorizontalAlign.Start)
        }.width('100%').justifyContent(FlexAlign.Start)
          .padding({ left: 10, right: 10 })
          .margin({ bottom: (this.videoControlsVisible ? 48 : 12) + (this.fullscreen ? 4 : 0) })
          .hitTestBehavior(HitTestMode.None).zIndex(2)
      }
      if (this.subtitleText && this.subtitlesEnabled && !this.minimized) {
        Text(this.subtitleText)
          .fontSize(this.fullscreen ? 20 : 16)
          .fontColor(SURFACE)
          .textAlign(TextAlign.Center)
          .lineHeight(this.fullscreen ? 28 : 22)
          .padding({ left: 10, right: 10, top: 3, bottom: 3 })
          .backgroundColor('#96000000')
          .borderRadius(6)
          .textShadow({ radius: 2, color: '#CC000000', offsetY: 1 })
          .constraintSize({ maxWidth: '88%' })
          .margin({
            bottom: (this.videoControlsVisible && !this.officialControls && !this.usingDirectPlayer ? 44 : 14) +
              (this.fullscreen ? 6 : 0)
          })
          .zIndex(2)
          .hitTestBehavior(HitTestMode.None)
          .accessibilityText(this.subtitleText)
      }
    }.width('100%').layoutWeight(this.fullscreen || this.minimized || this.initialVideo.shorts ? 1 : 0)
      .aspectRatio(this.fullscreen || this.minimized || this.initialVideo.shorts ? undefined : this.videoAspect)
      .constraintSize({
        minHeight: this.fullscreen || this.minimized || this.initialVideo.shorts ? undefined : 200,
        maxHeight: this.fullscreen || this.minimized || this.initialVideo.shorts || !this.availableHeight ? undefined :
          Math.max(200, this.availableHeight * 0.58)
      }).backgroundColor(BACKGROUND)
      // PC/2in1 与智慧屏：播放器区域默认获得焦点并响应键盘/遥控器按键。
      .focusable(true)
      .defaultFocus(true)
      .onKeyEvent((event: KeyEvent) => this.onPlayerKey(event))
      .onAreaChange((_oldArea: Area, area: Area) => {
        this.playerAreaWidth = Number(area.width);
        this.playerAreaHeight = Number(area.height);
      })
      .parallelGesture(PanGesture({ direction: PanDirection.Vertical, distance: this.initialVideo.shorts ? 6 : 18 })
        .onActionStart(event => {
          if (event && this.initialVideo.shorts && !this.standby && !this.minimized &&
            !this.commentsOpen && !this.menu && !this.dragging) {
            this.followingShortDrag = this.onShortDragStart();
            if (this.followingShortDrag) {
              this.onShortDragMove(event.offsetY);
            }
          }
        })
        .onActionUpdate(event => {
          if (event && this.followingShortDrag) {
            this.onShortDragMove(event.offsetY);
          }
        })
        .onActionEnd(event => {
          if (this.followingShortDrag) {
            this.followingShortDrag = false;
            if (event && !this.dragging) {
              this.onShortDragEnd(event.offsetY, event.velocityY);
            } else {
              this.onShortDragCancel();
            }
          } else if (event && !this.dragging && (!this.initialVideo.shorts || this.minimized)) {
            this.handleVideoSwipe(event.offsetY);
          }
        })
        .onActionCancel(() => {
          if (this.followingShortDrag) {
            this.followingShortDrag = false;
            this.onShortDragCancel();
          }
        }))
  }

  @Builder
  speedMenu() {
    Column({ space: 5 }) {
      Text(tr('播放速度', this.uiLocale)).fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK).margin({ bottom: 4 })
      ForEach(this.rates, (rate: number) => {
        Button(rate.toString() + '×' + (this.rate === rate ? '  ✓' : ''), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .width('100%').height(36).fontColor(this.rate === rate ? this.accent : INK)
          .onClick(() => {
            const native = this.nativeMpv();
            if (native?.isActive()) {
              native.setRate(rate);
              this.rate = rate;
              this.backgroundPlayback?.reportTimeline(this.playbackTime, this.duration, this.rate);
            } else {
              this.controlPlayer('window.videoLinkPlayer?.setRate(' + rate.toString() + ')');
            }
            this.menu = '';
          })
      }, (rate: number) => rate.toString())
    }.width(155).padding(12).borderRadius(24)
    .backgroundColor(this.glassSupported ? Color.Transparent : $r('app.color.popup_material'))
  }

  /** 自动准备字幕：有本应用语言的源字幕轨则用源轨，否则 tlang 自动翻译。 */
  private prepareSubtitles(id: string): void {
    if (!id || (id === this.subtitleVideoId &&
      (this.subtitleBusy || this.subtitleCues.length > 0 || this.subtitleTracks.length > 0))) {
      return;
    }
    const seq = ++this.subtitleSeq;
    this.subtitleVideoId = id;
    this.subtitlePotRetry = 0;
    this.subtitleTracks = [];
    this.subtitleCues = [];
    this.subtitleText = '';
    this.subtitleTrackLabel = '';
    this.subtitleFailed = false;
    this.activeSubtitleTrack = undefined;
    this.stopSubtitleTimer();
    if (!this.subtitlesEnabled) {
      return;
    }
    this.subtitleBusy = true;
    hilog.info(0x0, TAG, 'prepareSubtitles for %{public}s', id);
    const cookie = this.youtubeCookie();
    const webViewPost = (url: string, jsonBody: string): Promise<string> => this.postViaMainWebView(url, jsonBody);
    fetchSubtitleTracks(id, cookie, webViewPost).then((tracks: SubtitleTrack[]) => {
      if (seq !== this.subtitleSeq) {
        return;
      }
      this.subtitleTracks = tracks;
      // 预热：装捕获 hook + 加载 captions 模块，尽早启动播放器内部 pot 铸造（约 17s）。
      this.warmPlayerCaptions();
      const track = pickSubtitleTrack(tracks, this.uiLocale);
      if (!track) {
        this.subtitleBusy = false;
        this.subtitleFailed = tracks.length === 0;
        if (tracks.length === 0) {
          hilog.warn(0x0, TAG, 'No subtitle tracks for %{public}s', id);
        }
        return;
      }
      this.loadSubtitleTrack(track, seq);
    }).catch((error: BusinessError) => {
      if (seq !== this.subtitleSeq) {
        return;
      }
      hilog.warn(0x0, TAG, 'Subtitle prepare failed: %{public}s', error.message ?? `${error.code}`);
      this.subtitleBusy = false;
      this.subtitleFailed = true;
    });
  }

  /** 复用内嵌 WebView 的 YouTube 会话 cookie（含 visitor 标识），绕过纯 HTTP 客户端的 bot 检查。 */
  private youtubeCookie(): string {
    try {
      const raw = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
      return buildYoutubeCookie(typeof raw === 'string' ? raw : '');
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'Fetch youtube cookie failed: %{public}s', err.message ?? `${err.code}`);
      return buildYoutubeCookie('');
    }
  }

  /** 主播放器 WebView 当前是否在 youtube.com 同源上下文（可用同源 fetch 拉 timedtext）。 */
  private canFetchViaMainWebView(): boolean {
    try {
      return this.controller.getUrl().startsWith(EMBED_ORIGIN + '/');
    } catch (_) {
      return false;
    }
  }

  /**
   * 在主播放器 WebView 的 youtube.com 页面上下文里同源 fetch（完整浏览器会话，绕过 429 限流）。
   * runJavaScript 不会等待 Promise：先发起 fetch 把结果写入 window 变量，再轮询读取。
   */
  private async fetchViaMainWebView(url: string, token: string = 'cueFetchResult'): Promise<string> {
    this.setWebRenderActive(true);
    const kick = `(window.${token}='',fetch(${JSON.stringify(url)},{credentials:'include'})`
      + `.then(r=>r.text().then(t=>{window.${token}=r.ok?t:'APP_HTTP_'+r.status;}))`
      + `.catch(e=>{window.${token}='APP_ERR_'+(e&&e.message?e.message:e);}),'kicked')`;
    await this.controller.runJavaScript(kick).catch((error: BusinessError) => Promise.reject(error));
    return await this.pollWebViewWindowVar(token, 60);
  }

  /** 轮询读取 WebView window 变量（runJavaScriptExt 返回 JSON 编码字符串）。 */
  private async pollWebViewWindowVar(token: string, iterations: number): Promise<string> {
    for (let i = 0; i < iterations; i++) {
      await new Promise<void>(resolve => { setTimeout(resolve, 200); });
      const result = await this.controller.runJavaScriptExt(`window.${token}`)
        .catch((error: BusinessError) => Promise.reject(error));
      if (result.getType() !== webview.JsMessageType.STRING) {
        continue;
      }
      let text = '';
      try {
        text = result.getString();
      } catch (error) {
        const err = error as BusinessError;
        throw new Error(err.message ?? String(error));
      }
      if (text.startsWith('"')) {
        text = JSON.parse(text) as string;
      }
      if (text) {
        if (text.startsWith('APP_HTTP_')) {
          throw new Error('http ' + text.substring('APP_HTTP_'.length));
        }
        if (text.startsWith('APP_ERR_')) {
          throw new Error(text.substring('APP_ERR_'.length));
        }
        return text;
      }
    }
    throw new Error('webview fetch timeout');
  }

  /**
   * 在主播放器 WebView 的 youtube.com 页面上下文里同源 POST JSON（真实 Chromium
   * 网络栈 + 完整浏览器会话，绕过应用 HTTP 栈对 innertube 的 bot 检查）。
   * 页面可能正在导航：失败时等待后重试。
   */
  private async postViaMainWebView(url: string, jsonBody: string, token: string = 'postResult'): Promise<string> {
    this.setWebRenderActive(true);
    const kick = `(window.${token}='',fetch(${JSON.stringify(url)}`
      + `,{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},`
      + `body:${JSON.stringify(jsonBody)}})`
      + `.then(r=>r.text().then(t=>{window.${token}=r.ok?t:'APP_HTTP_'+r.status;}))`
      + `.catch(e=>{window.${token}='APP_ERR_'+(e&&e.message?e.message:e);}),'kicked')`;
    for (let attempt = 0; attempt < 4; attempt++) {
      if (!this.canFetchViaMainWebView()) {
        await new Promise<void>(resolve => { setTimeout(resolve, 400); });
        continue;
      }
      try {
        await this.controller.runJavaScript(kick);
        return await this.pollWebViewWindowVar(token, 20);
      } catch (_) {
        await new Promise<void>(resolve => { setTimeout(resolve, 400); });
      }
    }
    throw new Error('webview post unavailable');
  }

  /** 主 WebView 页面内求值 JS 表达式，返回字符串结果（仅 youtube 同源时可用）。 */
  private async evalInMainWebView(js: string): Promise<string> {
    this.setWebRenderActive(true);
    if (!this.canFetchViaMainWebView()) {
      throw new Error('webview not on youtube origin');
    }
    const r = await this.controller.runJavaScriptExt(js).catch((error: BusinessError) => Promise.reject(error));
    if (r.getType() !== webview.JsMessageType.STRING) {
      throw new Error('non-string result');
    }
    let text = '';
    try {
      text = r.getString();
    } catch (error) {
      const err = error as BusinessError;
      throw new Error(err.message ?? String(error));
    }
    return this.decodeJsResult(text);
  }

  /** 主 WebView 页面内 fire-and-forget 提交 JS（runJavaScript，不取回结果）。 */
  private async kickInMainWebView(js: string): Promise<void> {
    this.setWebRenderActive(true);
    if (!this.canFetchViaMainWebView()) {
      throw new Error('webview not on youtube origin');
    }
    await this.controller.runJavaScript(js).catch((error: BusinessError) => Promise.reject(error));
  }

  /** 预热：装捕获 hook + 预加载 captions 模块并立即关闭渲染
   * （模块默认请求提前启动 pot 铸造约 17s；track={} 不渲染，避免露出默认语言字幕）。 */
  private warmPlayerCaptions(): void {
    if (!this.subtitlesEnabled || !this.canFetchViaMainWebView()) {
      return;
    }
    this.setWebRenderActive(true);
    this.installTimedTextHook().catch(() => {});
    const js = `(function(){try{var p=document.getElementById('movie_player');if(!p)return;`
      + `p.loadModule('captions');`
      + `p.setOption('captions','track',{});}catch(e){}})()`;
    this.controller.runJavaScript(js).catch(() => {});
  }

  /** 隐藏内嵌播放器自带的字幕渲染：应用自行叠加字幕，避免双字幕/其他语言字幕露出。 */
  private hidePlayerCaptions(): void {
    if (!this.canFetchViaMainWebView()) {
      return;
    }
    const js = `(function(){try{var p=document.getElementById('movie_player');`
      + `if(p&&p.unloadModule){p.unloadModule('captions');}}catch(e){}})()`;
    this.controller.runJavaScript(js).catch(() => {});
  }

  /** 捕获到 pot URL 后立即关闭播放器字幕显示（保留模块）：拉取+客户端翻译窗口期内
   * 不露出原声外语字幕（LLM 翻译约 20-30s，播放器渲染会先显示未翻译原文）。 */
  private mutePlayerCaptionRender(): void {
    if (!this.canFetchViaMainWebView()) {
      return;
    }
    const js = `(function(){try{var p=document.getElementById('movie_player');if(!p)return;`
      + `p.setOption('captions','track',{});}catch(e){}})()`;
    this.controller.runJavaScript(js).catch(() => {});
  }

  /** 安装 timedtext 捕获 hook：记录播放器自身 /api/timedtext 请求（幂等，页面导航后重装）。 */
  private async installTimedTextHook(): Promise<void> {
    const hook = `(function(){if(window.__appCapInstalled)return 'already';window.__appCapInstalled=true;`
      + `window.__appCap=[];`
      + `var of=window.fetch;if(of){window.fetch=function(a,b){var s='';var h={};`
      + `try{s=(typeof a==='string')?a:((a&&a.url)||'');}catch(e){}`
      + `try{if(b&&b.headers){if(b.headers.forEach){b.headers.forEach(function(v,k){h[k]=v;});}else{h=b.headers;}}}catch(e){}`
      + `try{if(s.indexOf('/api/timedtext')>=0){var rec={u:s,h:h};window.__appCap.push(rec);`
      + `var pr=of.apply(this,arguments);`
      + `pr.then(function(r){try{rec.s=r.status;}catch(e){}},function(){try{rec.s=-1;}catch(e){}});`
      + `return pr;}}catch(e){}`
      + `return of.apply(this,arguments);};}`
      + `var oo=XMLHttpRequest.prototype.open;XMLHttpRequest.prototype.open=function(m,u){`
      + `try{var s=String(u||'');if(s.indexOf('/api/timedtext')>=0){this.__appU=s;this.__appH={};}}catch(e){}`
      + `return oo.apply(this,arguments);};`
      + `var osr=XMLHttpRequest.prototype.setRequestHeader;XMLHttpRequest.prototype.setRequestHeader=function(k,v){`
      + `try{if(this.__appU){this.__appH[String(k)]=String(v);}}catch(e){}`
      + `return osr.apply(this,arguments);};`
      + `var osd=XMLHttpRequest.prototype.send;XMLHttpRequest.prototype.send=function(){`
      + `try{var x=this;if(x.__appU){var rec={u:x.__appU,h:x.__appH};window.__appCap.push(rec);`
      + `x.addEventListener('load',function(){try{rec.s=x.status;}catch(e){}});}}catch(e){}`
      + `return osd.apply(this,arguments);};return 'installed';})()`;
    const r = await this.controller.runJavaScript(hook).catch((error: BusinessError) => Promise.reject(error));
    hilog.info(0x0, TAG, 'Timedtext hook: %{public}s', this.decodeJsResult(r));
  }

  /** 让内嵌播放器加载目标字幕轨（setOption 精确控制源语言/ASR/翻译目标）。 */
  private async steerPlayerCaptions(track: SubtitleTrack, seq: number): Promise<void> {
    const lm = track.url.match(/[?&]lang=([^&]+)/);
    const lang = lm ? lm[1] : track.languageCode;
    const kind = track.kind === 'asr' ? 'asr' : '';
    // 自动翻译轨：translationLanguage=应用目标语言；原声轨：重置为轨道自身语言，避免残留 tlang。
    const tlang = track.autoTranslated ? track.languageCode : lang;
    // 翻译轨必须把 translationLanguage 放进 track 对象内（API 要求），否则播放器不发起翻译请求。
    const kindPart = kind.length > 0 ? ",kind:'asr'" : '';
    const trackObj = track.autoTranslated
      ? `{languageCode:'${lang}'${kindPart},translationLanguage:'${tlang}'}`
      : `{languageCode:'${lang}'${kindPart}}`;
    const js = `(function(){var p=document.getElementById('movie_player');if(!p)return 'no-player';`
      + `try{p.loadModule('captions');}catch(e){}`
      + `try{p.setOption('captions','translationLanguage',{languageCode:'${tlang}'});}catch(e){return 'tlerr:'+e.message;}`
      + `try{p.setOption('captions','track',${trackObj});return 'ok';}catch(e){return 'trerr:'+e.message;}})()`;
    for (let attempt = 0; attempt < 15; attempt++) {
      if (seq !== this.subtitleSeq) {
        throw new Error('stale');
      }
      const r = await this.controller.runJavaScript(js).catch((error: BusinessError) => Promise.reject(error));
      const res = this.decodeJsResult(r);
      if (res === 'ok') {
        hilog.info(0x0, TAG, 'Steer captions: lang=%{public}s kind=%{public}s tlang=%{public}s',
          lang, kind, tlang);
        return;
      }
      hilog.warn(0x0, TAG, 'Steer captions attempt %{public}d: %{public}s', attempt, res);
      await new Promise<void>(resolve => { setTimeout(resolve, 1000); });
    }
    throw new Error('steer captions failed');
  }

  /** 等待 hook 捕获到与目标轨道匹配（v/lang/kind）且带 pot 的 timedtext URL。
   * 自动翻译轨忽略 tlang：播放器翻译请求 429 后的 pot 重试会丢弃 tlang 回退原声。 */
  private async waitForPottedCaptionUrl(track: SubtitleTrack, seq: number, iterations: number): Promise<string> {
    const lm = track.url.match(/[?&]lang=([^&]+)/);
    const lang = lm ? lm[1] : track.languageCode;
    const kind = track.kind === 'asr' ? 'asr' : '';
    const vm = track.url.match(/[?&]v=([^&]+)/);
    const vid = vm ? vm[1] : '';
    const js = `(function(){var a=window.__appCap||[];for(var i=a.length-1;i>=0;i--){var u=a[i].u;`
      + `if(u.indexOf('pot=')<0)continue;`
      + (vid.length > 0 ? `var vi=/[?&]v=([^&]*)/.exec(u);if(!vi||vi[1]!=='${vid}')continue;` : ``)
      + `var l=/[?&]lang=([^&]*)/.exec(u);if(!l||l[1]!=='${lang}')continue;`
      + (track.autoTranslated
        ? ``
        : `var t=/[?&]tlang=([^&]*)/.exec(u);if(t&&t[1]!=='${lang}')continue;`)
      + (kind.length > 0 ? `if(u.indexOf('kind=${kind}')<0)continue;` : `if(/[?&]kind=/.test(u))continue;`)
      + `return u;}return '';})()`;
    for (let i = 0; i < iterations; i++) {
      if (seq !== this.subtitleSeq) {
        throw new Error('stale');
      }
      await new Promise<void>(resolve => { setTimeout(resolve, 1000); });
      const r = await this.controller.runJavaScriptExt(js).catch((error: BusinessError) => Promise.reject(error));
      if (r.getType() === webview.JsMessageType.STRING) {
        let raw = '';
        try {
          raw = r.getString();
        } catch (error) {
          const err = error as BusinessError;
          throw new Error(err.message ?? String(error));
        }
        const url = this.decodeJsResult(raw);
        if (url.length > 0) {
          return url;
        }
      }
    }
    throw new Error('potted url not captured');
  }

  /**
   * 播放器 pot 路径：直连 timedtext 429 后的兜底。让内嵌播放器自己请求目标字幕轨
   * （其内部 BotGuard 生成 pot，绕过出口 IP 风控），hook 捕获带 pot 的 URL 后
   * 同源复拉 json3。首次 pot 铸造约需 17s。
   */
  private async fetchCuesViaPlayerPot(track: SubtitleTrack, seq: number): Promise<SubtitleCue[]> {
    if (!this.canFetchViaMainWebView()) {
      throw new Error('webview not on youtube origin');
    }
    await this.installTimedTextHook();
    await this.steerPlayerCaptions(track, seq);
    // 快路径：xorb 编排请求（播放器自身字幕管线，必带 pot，steer 后数秒内出现）。
    // steer 的 lang 匹配 timedtext 在部分播放器状态下永不带 pot（429 后不重试），
    // xorb 是此场景下唯一可靠的带 pot 数据源。
    let body = '';
    const xorbUrl = await this.waitForXorbUrl(track, seq, 8);
    if (xorbUrl.length > 0) {
      try {
        hilog.info(0x0, TAG, 'Xorb fetch: %{public}s', xorbUrl.slice(0, 600));
        const xb = await this.fetchViaMainWebView(xorbUrl);
        const xc = parseJson3Subtitles(xb);
        hilog.info(0x0, TAG, 'Xorb resp len=%{public}d cues=%{public}d head=%{public}s',
          xb.length, xc.length, xb.slice(0, 200));
        if (xc.length > 0) {
          body = xb;
        }
      } catch (error) {
        const err = error as BusinessError;
        hilog.warn(0x0, TAG, 'Xorb fetch failed: %{public}s', err.message ?? `${err.code}`);
      }
    }
    if (body.length === 0) {
      // 慢路径：等待 steer 的 lang 匹配 potted URL（setOption 可能被静默忽略，
      // 未捕获则重新 steer，最多 2 轮）。
      let potUrl = '';
      for (let round = 0; round < 2 && potUrl.length === 0; round++) {
        if (round > 0) {
          await this.steerPlayerCaptions(track, seq);
        }
        // 首轮覆盖 pot 铸造窗口（首次请求 429 → BotGuard 铸 pot → 带 pot 重试，约 17-24s）。
        const iters = round === 0 ? 24 : 20;
        try {
          potUrl = await this.waitForPottedCaptionUrl(track, seq, iters);
        } catch (error) {
          const err = error as BusinessError;
          if (err.message === 'stale') {
            throw new Error('stale');
          }
          hilog.warn(0x0, TAG, 'Pot capture round %{public}d timeout, re-steer', round);
        }
      }
      if (potUrl.length === 0) {
        throw new Error('potted url not captured');
      }
      // 捕获成功：立即关闭播放器渲染，拉取+翻译窗口期内不显示原声外语字幕。
      this.mutePlayerCaptionRender();
      let baseJson3Url = potUrl.replace(/([?&])fmt=[^&]*/g, '$1').replace(/&&+/g, '&')
        .replace(/\?&/, '?').replace(/&$/, '').replace(/\?$/, '') + '&fmt=json3';
      if (track.autoTranslated) {
        // tlang 服务端翻译被 429 风控（含播放器自身），拉原声 cues 后走客户端 gtx 翻译。
        baseJson3Url = baseJson3Url.replace(/([?&])tlang=[^&]*/g, '$1').replace(/&&+/g, '&')
          .replace(/\?&/, '?').replace(/&$/, '').replace(/\?$/, '');
      }
      hilog.info(0x0, TAG, 'Pot fetch: %{public}s', baseJson3Url.slice(0, 900));
      body = await this.fetchViaMainWebView(baseJson3Url);
    } else {
      this.mutePlayerCaptionRender();
    }
    let cues = parseJson3Subtitles(body);
    if (cues.length === 0) {
      // 慢路径抓到的 URL 可能返回空轨（如 80 字节占位）：播放器已预热，再试一次 xorb。
      const retryXorb = await this.waitForXorbUrl(track, seq, 10);
      if (retryXorb.length > 0) {
        try {
          const xb = await this.fetchViaMainWebView(retryXorb);
          const xc = parseJson3Subtitles(xb);
          hilog.info(0x0, TAG, 'Xorb resp(2) len=%{public}d cues=%{public}d', xb.length, xc.length);
          if (xc.length > 0) {
            body = xb;
            cues = xc;
            this.mutePlayerCaptionRender();
          }
        } catch (error) {
          const err = error as BusinessError;
          hilog.warn(0x0, TAG, 'Xorb fetch(2) failed: %{public}s', err.message ?? `${err.code}`);
        }
      }
    }
    if (track.autoTranslated && cues.length > 0) {
      // 分批渐进应用：首批（约覆盖开头 90s）翻译完即显示，不必等全部批次。
      cues = await translateSubtitleCues(cues, track.languageCode, (partial: SubtitleCue[]) => {
        if (seq === this.subtitleSeq && partial.length > 0) {
          this.applyPartialCues(track, partial);
        }
      });
    }
    // 空结果不入缓存（避免投毒：后续加载命中空缓存导致字幕永远空白）。
    if (cues.length > 0) {
      putSubtitleCache(this.params?.id ?? '', track, cues);
    }
    hilog.info(0x0, TAG, 'Potted json3 len=%{public}d cues=%{public}d for %{public}s',
      body.length, cues.length, track.languageCode);
    return cues;
  }

  /** 等待 hook 捕获 xorb 编排请求（pot 必带，无 lang 参数，返回当前视频默认 ASR）。 */
  private async waitForXorbUrl(track: SubtitleTrack, seq: number, iterations: number): Promise<string> {
    const vm = track.url.match(/[?&]v=([^&]+)/);
    const vid = vm ? vm[1] : '';
    const js = `(function(){var a=window.__appCap||[];for(var i=a.length-1;i>=0;i--){var u=a[i].u;`
      + `if(u.indexOf('pot=')<0)continue;`
      + `if(u.indexOf('xorb=')<0)continue;`
      + (vid.length > 0 ? `if(/[?&]v=/.test(u)){var vi=/[?&]v=([^&]*)/.exec(u);if(!vi||vi[1]!=='${vid}')continue;}` : ``)
      + `return u;}return '';})()`;
    for (let i = 0; i < iterations; i++) {
      if (seq !== this.subtitleSeq) {
        throw new Error('stale');
      }
      await new Promise<void>(resolve => { setTimeout(resolve, 1000); });
      const r = await this.controller.runJavaScriptExt(js).catch((error: BusinessError) => Promise.reject(error));
      if (r.getType() === webview.JsMessageType.STRING) {
        let raw = '';
        try {
          raw = r.getString();
        } catch (error) {
          const err = error as BusinessError;
          throw new Error(err.message ?? String(error));
        }
        const url = this.decodeJsResult(raw);
        if (url.length > 0) {
          return url;
        }
      }
    }
    return '';
  }

  /** 渐进应用：已翻译完成的 cues 先上屏，后续批次在最终 apply 时整体替换。 */
  private applyPartialCues(track: SubtitleTrack, cues: SubtitleCue[]): void {
    this.subtitleBusy = false;
    this.subtitleCues = cues;
    this.subtitleTrackLabel = subtitleTrackLabel(track);
    this.startSubtitleTimer();
    this.hidePlayerCaptions();
  }

  /** runJavaScript/runJavaScriptExt 返回值统一 JSON 解码。 */
  private decodeJsResult(raw: string): string {
    if (raw.length > 0 && raw.startsWith('"')) {
      try {
        return JSON.parse(raw) as string;
      } catch (_) {
        return raw;
      }
    }
    return raw;
  }

  private loadSubtitleTrack(track: SubtitleTrack, seq: number, allowFallback: boolean = true): void {
    this.subtitleBusy = true;
    this.subtitleCues = [];
    this.subtitleText = '';
    this.activeSubtitleTrack = track;
    const cached = getSubtitleCache(this.params?.id ?? '', track);
    if (cached) {
      hilog.info(0x0, TAG, 'Subtitle cache hit for %{public}s (%{public}d cues)', track.languageCode, cached.length);
      this.applySubtitleCues(track, cached);
      return;
    }
    const webViewFetch = this.canFetchViaMainWebView() ?
      (url: string): Promise<string> => this.fetchViaMainWebView(url) : undefined;
    fetchTrackCues(track, this.youtubeCookie(), webViewFetch).then((cues: SubtitleCue[]) => {
      if (seq !== this.subtitleSeq) {
        return;
      }
      if (cues.length > 0) {
        putSubtitleCache(this.params?.id ?? '', track, cues);
        this.applySubtitleCues(track, cues);
        return;
      }
      hilog.warn(0x0, TAG, 'No direct cues for %{public}s, trying player pot path', track.languageCode);
      this.loadCuesViaPlayerPot(track, seq, allowFallback);
    }).catch((error: BusinessError) => {
      if (seq !== this.subtitleSeq) {
        return;
      }
      hilog.warn(0x0, TAG, 'Direct cue fetch failed: %{public}s, trying player pot path',
        error.message ?? `${error.code}`);
      this.loadCuesViaPlayerPot(track, seq, allowFallback);
    });
  }

  private applySubtitleCues(track: SubtitleTrack, cues: SubtitleCue[]): void {
    this.subtitleBusy = false;
    this.subtitleCues = cues;
    this.subtitleTrackLabel = subtitleTrackLabel(track);
    if (cues.length > 0) {
      const lastCue = cues[cues.length - 1];
      hilog.info(0x0, TAG, 'Subtimeline lang=%{public}s count=%{public}d span=%{public}d-%{public}dms dur=%{public}ds cover=%{public}s',
        track.languageCode, cues.length, cues[0].startMs, lastCue.endMs, Math.round(this.duration),
        this.duration > 0 ? `${Math.round(lastCue.endMs / 1000 / this.duration * 100)}%` : '?');
    }
    this.startSubtitleTimer();
    // 应用叠加层已就绪，隐藏播放器自带字幕渲染（pot 路径 steer 会让播放器显示同内容）。
    this.hidePlayerCaptions();
  }

  private loadCuesViaPlayerPot(track: SubtitleTrack, seq: number, allowFallback: boolean): void {
    this.fetchCuesViaPlayerPot(track, seq).then((cues: SubtitleCue[]) => {
      if (seq !== this.subtitleSeq) {
        return;
      }
      if (cues.length > 0) {
        this.applySubtitleCues(track, cues);
        return;
      }
      hilog.warn(0x0, TAG, 'Player pot path returned no cues for %{public}s', track.languageCode);
      this.handleNoSubtitleCues(track, seq, allowFallback);
    }).catch((error: BusinessError) => {
      if (seq !== this.subtitleSeq) {
        return;
      }
      hilog.warn(0x0, TAG, 'Player pot path failed: %{public}s', error.message ?? `${error.code}`);
      this.handleNoSubtitleCues(track, seq, allowFallback);
    });
  }

  /** 无可用 cues：自动翻译轨失败回退最优原声轨，否则标记失败。 */
  private handleNoSubtitleCues(track: SubtitleTrack, seq: number, allowFallback: boolean): void {
    if (this.subtitleCues.length > 0) {
      // 另一条并发加载已成功上屏，忽略本次失败。
      return;
    }
    if (allowFallback && track.autoTranslated) {
      const fallback = pickOriginalTrack(this.subtitleTracks, this.uiLocale);
      if (fallback && fallback.url !== track.url) {
        hilog.info(0x0, TAG, 'Falling back to original track %{public}s', fallback.languageCode);
        this.loadSubtitleTrack(fallback, seq, false);
        return;
      }
    }
    // 冷启动首视频常见 pot 捕获失败（播放器 BotGuard 未预热，steer 请求 429 后不重试）。
    // 保持 busy 并延迟重试完整加载：约 90s 后播放器已铸 pot，捕获可成功。
    if (this.subtitlePotRetry < 2 && this.subtitleSeq === seq && this.subtitleVideoId.length > 0) {
      this.subtitlePotRetry++;
      hilog.warn(0x0, TAG, 'Subtitle load failed, scheduled retry #%{public}d in 90s', this.subtitlePotRetry);
      setTimeout(() => {
        // 并发加载可能已成功（cues>0）或仍在进行（busy），此时不重试。
        if (this.subtitleSeq === seq && this.subtitleCues.length === 0 && !this.subtitleBusy) {
          hilog.info(0x0, TAG, 'Retrying subtitle load for %{public}s', track.languageCode);
          this.loadSubtitleTrack(track, seq, allowFallback);
        }
      }, 90000);
      return;
    }
    this.subtitleBusy = false;
    this.subtitleTrackLabel = '';
    this.subtitleFailed = true;
    this.hidePlayerCaptions();
  }

  private chooseAutoSubtitles(): void {
    this.menu = '';
    this.subtitlesEnabled = true;
    AppStorage.setOrCreate('subtitlesEnabled', true);
    const seq = ++this.subtitleSeq;
    this.subtitleCues = [];
    this.subtitleText = '';
    this.subtitleTrackLabel = '';
    this.activeSubtitleTrack = undefined;
    this.subtitleFailed = false;
    const track = pickSubtitleTrack(this.subtitleTracks, this.uiLocale);
    if (!track) {
      this.subtitleFailed = this.subtitleTracks.length === 0;
      return;
    }
    this.loadSubtitleTrack(track, seq);
  }

  private chooseSubtitleTrack(track: SubtitleTrack): void {
    this.menu = '';
    this.subtitlesEnabled = true;
    AppStorage.setOrCreate('subtitlesEnabled', true);
    const seq = ++this.subtitleSeq;
    this.loadSubtitleTrack(track, seq);
  }

  private disableSubtitles(): void {
    this.menu = '';
    this.subtitlesEnabled = false;
    AppStorage.setOrCreate('subtitlesEnabled', false);
    this.subtitleText = '';
    this.stopSubtitleTimer();
    this.hidePlayerCaptions();
  }

  private startSubtitleTimer(): void {
    if (this.subtitleTimer >= 0) {
      return;
    }
    this.lastSubtitlePollPos = -1;
    this.lastSubtitleWall = Date.now();
    this.subtitleTimer = setInterval(() => this.tickSubtitles(), 200);
  }

  private stopSubtitleTimer(): void {
    if (this.subtitleTimer >= 0) {
      clearInterval(this.subtitleTimer);
      this.subtitleTimer = -1;
    }
  }

  /** 200ms 刷新当前 cue：原生路径用播放器时钟，Web 路径在轮询间隔内插值。 */
  private tickSubtitles(): void {
    if (this.subtitleCues.length === 0 || !this.subtitlesEnabled) {
      return;
    }
    const now = Date.now();
    let position: number;
    const native = this.nativeControl;
    if (this.nativeVisible && native?.isActive()) {
      position = native.currentTime();
    } else {
      if (this.playbackTime !== this.lastSubtitlePollPos) {
        this.lastSubtitlePollPos = this.playbackTime;
        this.lastSubtitleWall = now;
      }
      position = this.isPlaying && !this.isPaused && !this.dragging ?
        // 插值上限 0.75s（轮询周期 500ms 的平滑），poll 停更/缓冲时字幕冻结在最近位置，
        // 不会按墙钟跑赢视频。
        this.playbackTime + Math.min((now - this.lastSubtitleWall) / 1000, 0.75) : this.playbackTime;
    }
    const text = findActiveSubtitleText(this.subtitleCues, Math.max(0, position) * 1000);
    if (text !== this.subtitleText) {
      this.subtitleText = text;
    }
  }

  @Builder
  subtitleTrackOption(track: SubtitleTrack) {
    Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row() {
        Text(subtitleTrackLabel(track)).fontSize(13)
          .fontColor(this.activeSubtitleTrack === track ? this.accent : INK).maxLines(1)
        Blank()
        if (this.activeSubtitleTrack === track) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(14).fontColor([this.accent])
        }
      }.width('100%')
    }.height(32).width('100%')
      .accessibilityText(subtitleTrackLabel(track))
      .onClick(() => this.chooseSubtitleTrack(track))
  }

  @Builder
  captionsMenu() {
    Column({ space: 8 }) {
      Text(tr('字幕', this.uiLocale)).fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK)
      if (this.subtitleBusy) {
        Text(tr('正在加载字幕…', this.uiLocale)).fontSize(13).fontColor(SECONDARY)
      } else if (this.subtitleFailed) {
        Text(this.subtitleTracks.length > 0 ? tr('字幕加载失败，请重试', this.uiLocale) :
          tr('未找到可用字幕', this.uiLocale)).fontSize(13).fontColor(SECONDARY)
      } else if (!this.subtitlesEnabled || this.subtitleCues.length === 0) {
        Text(tr('字幕已关闭', this.uiLocale)).fontSize(13).fontColor(SECONDARY)
      } else {
        Text(tr('当前：', this.uiLocale) + this.subtitleTrackLabel).fontSize(13)
          .fontColor(SECONDARY).maxLines(2)
      }
      Button(tr('跟随应用语言', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL })
        .height(32).width('100%').fontSize(13).fontColor(INK)
        .onClick(() => this.chooseAutoSubtitles())
      Scroll() {
        Column({ space: 2 }) {
          ForEach(this.subtitleTracks, (track: SubtitleTrack) => {
            this.subtitleTrackOption(track)
          }, (track: SubtitleTrack) => track.url)
        }.width('100%')
      }.width('100%').constraintSize({ maxHeight: 168 }).scrollBar(BarState.Auto)
      if (this.subtitleCues.length > 0) {
        Button(tr('关闭字幕', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32).width('100%').fontSize(13).fontColor(INK)
          .onClick(() => this.disableSubtitles())
      }
      if (this.captionSize >= -1) {
        Divider().color(COMMENT_LINE).margin({ top: 2, bottom: 2 })
        Text(tr('字号', this.uiLocale)).fontSize(13).fontColor(SECONDARY)
        Row() {
          ForEach(CAPTION_SIZES, (size: number) => {
            Button((size + 2).toString(), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .layoutWeight(1).height(38).padding(0).fontSize(14)
              .fontColor(this.captionSize === size ? SURFACE : INK)
              .backgroundColor(this.captionSize === size ? this.accent : Color.Transparent)
              .accessibilityText(tr('字幕字号 ', this.uiLocale) + (size + 2).toString())
              .onClick(() => this.controlPlayer('window.videoLinkPlayer?.setCaptionSize(' + size.toString() + ')'))
          }, (size: number) => size.toString())
        }.width('100%')
      }
    }.width(252).padding(14).borderRadius(24)
    .backgroundColor(this.glassSupported ? Color.Transparent : $r('app.color.popup_material'))
  }

  private activeQualityPreference(): string {
    return this.requestedQuality || (AppStorage.get<string>('playbackQuality') ?? DEFAULT_QUALITY);
  }

  /**
   * 当前渲染流对应的片源格式：竖屏视频渲染高度（长边）与档位名（短边）不同，
   * 不能拿渲染高度直接对档位标签，须按高度回查片源格式再定档位。
   */
  private currentVideoFormat(): StreamVideoFormat | undefined {
    if (this.nativeVideoHeight <= 0 || this.sabrVideoFormats.length === 0) {
      return undefined;
    }
    const matched = this.sabrVideoFormats.filter(
      fmt => fmt.height === this.nativeVideoHeight);
    if (matched.length === 0) {
      return undefined;
    }
    if (matched.length > 1) {
      // 同高度多桶（帧率/HDR/编码并存）时优先与正在渲染的帧率一致。
      const native = this.nativeControl;
      if (native instanceof MpvControlPlayer) {
        const fps = native.fps();
        if (fps > 0) {
          const bucket = normalizeFpsBucket(fps);
          const fpsMatched = matched.filter(fmt => normalizeFpsBucket(fmt.fps) === bucket);
          if (fpsMatched.length > 0) {
            return fpsMatched[0];
          }
        }
      }
    }
    return matched[0];
  }

  /** 当前播放档位在画质菜单中的下标；解析不出时返回 -1。 */
  private currentQualityIndex(): number {
    const fmt = this.currentVideoFormat();
    if (fmt) {
      const key = `fmt:${fmt.quality}:${normalizeFpsBucket(fmt.fps)}:${fmt.hdr ? 1 : 0}`;
      const idx = this.supportedQualities.findIndex(option => option.value === key);
      if (idx >= 0) {
        return idx;
      }
    }
    return this.supportedQualities.findIndex(
      option => Number.parseInt(option.label) === this.nativeVideoHeight);
  }

  /** 当前渲染流对应的菜单标签（带帧率/HDR），找不到时退回档位名或纯高度。 */
  private currentQualityLabel(): string {
    const idx = this.currentQualityIndex();
    if (idx >= 0) {
      return this.supportedQualities[idx].label;
    }
    const fmt = this.currentVideoFormat();
    if (fmt) {
      return STREAM_QUALITIES.find(option => option.value === fmt.quality)?.label ?? fmt.quality;
    }
    return this.nativeVideoHeight.toString() + 'p';
  }

  private choosePlaybackQuality(value: string): void {
    this.menu = '';
    if (value === this.activeQualityPreference() || !this.params?.id) {
      return;
    }
    const native = this.nativeControl;
    const position = this.nativeVisible ? native?.currentTime() ?? this.playbackTime : this.playbackTime;
    const currentIndex = this.currentQualityIndex();
    const current = currentIndex >= 0 ? this.supportedQualities[currentIndex].value : undefined;
    if (!value.startsWith('fmt:') && current === value) {
      this.requestedQuality = value;
      return;
    }
    this.previousQuality = this.requestedQuality || current || '';
    this.requestedQuality = value;
    hilog.info(0x0, TAG, 'Selecting quality %{public}s at %{public}d ms', value, Math.round(position * 1000));
    this.retriedNativePlayback = false;
    this.nativeLoadRetries = 0;
    this.liveQualityAdjusted = false;
    this.liveBufferEpisodes = [];
    this.liveBufferSince = 0;
    this.openLink(this.params.id, position, native?.shouldPlay() ?? !this.isPaused);
    this.showVideoControls();
  }

  private restorePreviousQuality(): boolean {
    if (this.previousQuality === undefined || !this.params?.id) {
      return false;
    }
    const value = this.requestedQuality;
    this.requestedQuality = this.previousQuality;
    this.previousQuality = undefined;
    const position = this.requestedStart;
    const playing = this.requestedAutoplay;
    this.openLink(this.params.id, position, playing);
    this.showPipMessage(tr('片源未能切换到所选画质，已恢复原画质', this.uiLocale));
    hilog.warn(0x0, TAG, 'Requested quality unavailable %{public}s', value);
    return true;
  }

  private isQualityOptionSelected(value: string): boolean {
    const active = this.activeQualityPreference();
    if (value === active) {
      return true;
    }
    if (value.startsWith('fmt:') && !active.startsWith('fmt:') && active !== 'auto') {
      const firstMatch = this.supportedQualities.find(opt => baseQualityOf(opt.value) === active);
      return firstMatch?.value === value;
    }
    return false;
  }

  @Builder
  qualityOption(value: string, label: string) {
    Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Row() {
        Text(label).fontSize(14).fontColor(INK).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Blank()
        if (this.isQualityOptionSelected(value)) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([this.accent])
        }
      }.width('100%')
    }.height(34).width('100%')
      .accessibilityText(label + (this.isQualityOptionSelected(value) ? tr('，已选中', this.uiLocale) : ''))
      .onClick(() => this.choosePlaybackQuality(value))
  }

  @Builder
  qualityMenu() {
    Column({ space: 4 }) {
      Text(this.nativeVideoHeight > 0 ? tr('当前画质 · ', this.uiLocale) + this.currentQualityLabel() : tr('画质', this.uiLocale))
        .fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK).margin({ bottom: 4 })
      Scroll() {
        Column({ space: 2 }) {
          this.qualityOption('auto', tr('自动', this.uiLocale))
          ForEach(this.supportedQualities, (option: SettingChoice) => {
            this.qualityOption(option.value, option.label)
          }, (option: SettingChoice) => option.value)
        }.width('100%')
      }.width('100%').constraintSize({ maxHeight: 240 }).scrollBar(BarState.Auto)
      if (this.supportedQualities.length === 0) {
        Text(tr('等待片源提供可选清晰度', this.uiLocale)).fontSize(12).fontColor(SECONDARY)
      }
    }.width(210).padding(12).borderRadius(24)
    .backgroundColor(this.glassSupported ? Color.Transparent : $r('app.color.popup_material'))
  }

  @Builder
  playerButtonGroup() {
    Row() {
    if (!this.params?.localPath) {
    Button(tr('画质', this.uiLocale), { type: ButtonType.Capsule }).height(40).padding({ left: 9, right: 9 }).fontSize(13).fontColor(SURFACE)
      .backgroundColor(Color.Transparent).enabled(this.playerReady && (!this.usesNativePlayback() || this.nativeVisible))
      .onClick(() => { this.menu = 'quality'; })
      .bindPopup(this.menu === 'quality', {
        builder: this.qualityMenu, placement: Placement.Bottom, enableArrow: false,
        systemMaterial: this.menuGlass,
        onStateChange: event => { if (!event.isVisible && this.menu === 'quality') { this.menu = ''; } }
      })
    Button(this.rate.toString() + '×', { type: ButtonType.Capsule }).height(40).padding({ left: 9, right: 9 }).fontSize(13)
      .fontColor(SURFACE).backgroundColor(Color.Transparent)
      .enabled(this.playerReady).accessibilityText(tr('播放速度', this.uiLocale))
      .onClick(() => { this.menu = 'speed'; })
      .bindPopup(this.menu === 'speed', {
        builder: this.speedMenu, placement: Placement.Bottom, enableArrow: false,
        systemMaterial: this.menuGlass,
        onStateChange: event => { if (!event.isVisible && this.menu === 'speed') { this.menu = ''; } }
      })
    Button('CC', { type: ButtonType.Capsule }).height(40).padding({ left: 9, right: 9 }).fontSize(13).fontColor(SURFACE)
      .backgroundColor(Color.Transparent).enabled(this.playerReady)
      .accessibilityText(tr('字幕', this.uiLocale)).onClick(() => { this.menu = 'cc'; })
      .bindPopup(this.menu === 'cc', {
        builder: this.captionsMenu, placement: Placement.Bottom, enableArrow: false,
        systemMaterial: this.menuGlass,
        onStateChange: event => { if (!event.isVisible && this.menu === 'cc') { this.menu = ''; } }
      })
    if (this.fullscreen) {
      // 全屏下没有标签页入口，头部补一个评论区按钮；竖屏走简介页预览卡/评论标签页。
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.message')).fontSize(17).fontColor([SURFACE])
      }.width(40).height(40).backgroundColor(Color.Transparent)
        .accessibilityText(tr('展开评论', this.uiLocale))
        .onClick(() => this.openCommentsEntry())
    }
    }
    if (this.nativeMpv()) {
      Button(tr('统计', this.uiLocale), { type: ButtonType.Capsule }).height(40).padding({ left: 9, right: 9 }).fontSize(13)
        .fontColor(SURFACE)
        .backgroundColor(this.statsVisible ? this.accent : Color.Transparent)
        .accessibilityText(this.statsVisible ? tr('关闭统计面板', this.uiLocale) : tr('打开统计面板', this.uiLocale))
        .onClick(() => this.toggleStatsPanel())
    }
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph($r('sys.symbol.rectangle_on_rectangle')).fontSize(18).fontColor([SURFACE])
    }.width(40).height(40).backgroundColor(Color.Transparent)
      .accessibilityText(tr('系统画中画', this.uiLocale))
      .onClick(() => this.requestSystemPip())
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph($r('sys.symbol.fullscreen')).fontSize(19).fontColor([SURFACE])
    }.width(40).height(40).backgroundColor(Color.Transparent)
      .accessibilityText(this.fullscreen ? tr('退出全屏', this.uiLocale) : tr('全屏', this.uiLocale))
      .onClick(() => {
        this.nativeFullscreen = !this.fullscreen;
        this.setFullscreen(this.nativeFullscreen);
      })
    }.height(42).borderRadius(21).backgroundColor(this.glassSupported ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.transportGlass)
  }

  @Builder
  statsRow(label: string, value: string) {
    Row({ space: 8 }) {
      Text(label).fontSize(10).fontColor('#B3FFFFFF').constraintSize({ maxWidth: 66 })
      Text(value).fontSize(10).fontColor(SURFACE).layoutWeight(1).maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }.width('100%')
  }

  @Builder
  statsPanel() {
    Column({ space: 3 }) {
      Row({ space: 6 }) {
        Text(tr('统计', this.uiLocale)).fontSize(10).fontColor('#B3FFFFFF').fontWeight(FontWeight.Bold)
        Blank()
        SymbolGlyph($r('sys.symbol.doc_text_on_doc_text')).fontSize(11).fontColor(['#B3FFFFFF'])
          .accessibilityText(tr('复制统计', this.uiLocale))
          .onClick(() => this.copyStatsReport())
        SymbolGlyph($r('sys.symbol.xmark')).fontSize(11).fontColor(['#B3FFFFFF'])
          .accessibilityText(tr('关闭统计面板', this.uiLocale))
          .onClick(() => {
            this.statsVisible = false;
          })
      }.width('100%')
      Divider().strokeWidth(0.5).color('#33FFFFFF').margin({ top: 1, bottom: 2 })
      this.statsRow(tr('播放器', this.uiLocale), this.usesNativePlayback() ? 'mpv' : 'web')
      this.statsRow(tr('视频 ID', this.uiLocale), this.params?.id || '—')
      this.statsRow(tr('进度', this.uiLocale),
        this.clockLabel(this.playbackTime) + ' / ' + this.clockLabel(this.duration))
      this.statsRow(tr('分辨率', this.uiLocale), this.statsResolution || '—')
      this.statsRow(tr('帧率', this.uiLocale), this.statsFps > 0 ? this.statsFps.toFixed(2) + ' fps' : '—')
      this.statsRow(tr('码率', this.uiLocale), this.statsVideoBitrate > 0 ? this.formatBitrate(this.statsVideoBitrate) : '—')
      this.statsRow(tr('下载速率', this.uiLocale),
        this.statsDownloadSpeed > 0 ? this.formatRate(this.statsDownloadSpeed) : '—')
      this.statsRow(tr('缓冲', this.uiLocale), this.statsCacheDuration > 0 ? this.statsCacheDuration.toFixed(1) + ' s' : '—')
      this.statsRow(tr('丢帧', this.uiLocale), this.statsDroppedFrames.toString())
      this.statsRow(tr('解码', this.uiLocale), this.statsDecoder || '—')
      this.statsRow('HDR', this.statsHdr || '—')
      this.statsRow(tr('超分', this.uiLocale), this.statsSuperResolution || '—')
      Divider().strokeWidth(0.5).color('#33FFFFFF').margin({ top: 2, bottom: 2 })
      Canvas(this.statsCanvasContext)
        .width('100%').height(40)
        .onReady(() => {
          this.statsCanvasReady = true;
          this.drawStatsGraph();
        })
    }.alignItems(HorizontalAlign.Start)
    .padding({ left: 10, right: 10, top: 7, bottom: 8 })
    .backgroundColor('#99000000').borderRadius(10)
    .width(STATS_PANEL_WIDTH)
    .accessibilityText(tr('播放统计', this.uiLocale))
  }

  @Builder
  playbackProgress() {
    Row({ space: 5 }) {
      Text(this.clockLabel(this.dragging ? this.seekPreview : this.playbackTime)).fontSize(11).fontColor(SURFACE).textShadow({ radius: 3, color: '#80000000', offsetY: 1 }).padding({ left: 3, right: 3 })
      Stack({ alignContent: Alignment.Start }) {
        Column().width('100%').height(this.dragging ? 5 : 3).borderRadius(2).backgroundColor('#99505A67')
        Column().width(this.bufferBarPercent().toString() + '%').height(this.dragging ? 5 : 3)
          .borderRadius(2).backgroundColor('#73FFFFFF')
        Column().width(this.playedBarPercent().toString() + '%').height(this.dragging ? 5 : 3)
          .borderRadius(2).backgroundColor(SURFACE)
        Row() {
          Blank()
          Circle({ width: this.dragging ? 15 : 11, height: this.dragging ? 15 : 11 })
            .fill(SURFACE).shadow({ radius: 4, color: '#66000000', offsetY: 1 })
        }.width(this.playedBarPercent().toString() + '%').height('100%').alignItems(VerticalAlign.Center)
        if (this.dragging) {
          Column({ space: 3 }) {
            if (this.seekThumbnail) {
              Image(this.seekThumbnail).width(96).height(54).borderRadius(6)
                .objectFit(ImageFit.Cover).interpolation(ImageInterpolation.Medium)
            } else {
              Column().width(96).height(54).borderRadius(6).backgroundColor('#66000000')
            }
            Text(this.clockLabel(this.seekPreview)).fontSize(11).fontColor(SURFACE)
              .padding({ left: 7, right: 7, top: 1, bottom: 1 })
              .backgroundColor('#B3000000').borderRadius(6)
          }.alignItems(HorizontalAlign.Center)
          .position({ x: this.previewBubbleX(), y: -6 })
          .markAnchor({ x: '50%', y: '100%' })
        }
      }.layoutWeight(1).height('100%')
        .enabled(this.playerReady && this.duration > 0)
        .accessibilityText(tr('播放进度', this.uiLocale))
        .onAreaChange((_oldArea: Area, area: Area) => {
          this.progressTrackWidth = Number(area.width);
        })
        .onClick((event: ClickEvent) => {
          if (!this.playerReady || this.duration <= 0 || this.progressTrackWidth <= 0) {
            return;
          }
          const value = Math.max(0, Math.min(this.duration,
            event.x / this.progressTrackWidth * this.duration));
          hilog.info(0x0, TAG, 'Progress tap x=%{public}d track=%{public}d duration=%{public}d -> %{public}d ms',
            Math.round(event.x), Math.round(this.progressTrackWidth),
            Math.round(this.duration * 1000), Math.round(value * 1000));
          this.seekPreview = value;
          this.seekPlayback(value);
        })
        .gesture(PanGesture({ fingers: 1, distance: 3 })
          .onActionStart((event: GestureEvent) => {
            if (!this.playerReady || this.duration <= 0) {
              return;
            }
            this.dragging = true;
            this.progressDragFine = false;
            this.progressDragOrigin = this.playbackTime;
            this.progressDragStartX = 0;
            this.seekPreview = this.playbackTime;
            this.showVideoControls();
            this.requestSeekThumbnail();
          })
          .onActionUpdate((event: GestureEvent) => {
            if (!this.dragging || this.duration <= 0) {
              return;
            }
            if (!this.progressDragFine && event.offsetY > 50) {
              this.progressDragFine = true;
              this.progressDragOrigin = this.seekPreview;
              this.progressDragStartX = event.offsetX;
            }
            const dx = event.offsetX - this.progressDragStartX;
            const scale = this.progressDragFine ? 0.2 : 1;
            const rate = this.duration / Math.max(1, this.progressTrackWidth) * scale;
            this.seekPreview = Math.max(0, Math.min(this.duration, this.progressDragOrigin + dx * rate));
            this.requestSeekThumbnail();
          })
          .onActionEnd(() => {
            if (!this.dragging) {
              return;
            }
            this.dragging = false;
            this.seekPlayback(this.seekPreview);
          })
          .onActionCancel(() => {
            if (!this.dragging) {
              return;
            }
            this.dragging = false;
            this.seekPlayback(this.seekPreview);
          }))
      Text(this.duration > 0 ? this.clockLabel(this.duration) : '—')
        .fontSize(11).fontColor(SURFACE).textShadow({ radius: 3, color: '#80000000', offsetY: 1 }).padding({ left: 3, right: 3 })
    }.width('100%').height(36).padding({ left: 14, right: 14 })
  }

  private requestVideoDownload(): void {
    if (this.videoDownload) {
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (!context || !this.params?.id || this.duration <= 0 || this.liveChat) {
      this.showPipMessage(tr('此视频暂时无法下载', this.uiLocale));
      return;
    }
    this.downloadPercent = 0;
    hilog.info(0, 'Downloads', 'Download started');
    this.downloadController = new webview.WebviewController();
    this.videoDownload = new VideoDownload(context);
    this.downloadMounted = true;
  }

  private async collectDownload(): Promise<void> {
    const task = this.videoDownload;
    const id = this.params?.id;
    if (!task || !id) {
      return;
    }
    const currentIndex = this.currentQualityIndex();
    const quality = baseQualityOf(currentIndex >= 0 ? this.supportedQualities[currentIndex].value : '');
    const height = nominalHeightOfQuality(quality);
    try {
      this.downloadController.loadUrl(youtubeLocalizedUrl(EMBED_ORIGIN + '/watch?v=' + id +
        '&t=0&appStart=0' + (height > 0 ? '&appHeight=' + height.toString() : '') +
        (quality ? '&appQuality=' + quality : '')));
      const saved = await task.save(this.downloadController, id, this.title, this.channel, (percent: number) => {
        this.downloadPercent = percent;
      });
      if (saved) {
        hilog.info(0, 'Downloads', 'Download saved in private storage');
        this.showPipMessage(tr('已保存到「我的」→「下载」', this.uiLocale));
      }
    } catch (error) {
      hilog.warn(0, 'Downloads', 'Download did not complete: %{public}s', String(error));
      this.showPipMessage(tr('无法完成此视频的下载', this.uiLocale));
    } finally {
      if (this.videoDownload === task) {
        this.downloadMounted = false;
        this.videoDownload = undefined;
      }
    }
  }

  /** B 站风格等宽互动按钮：点赞/点踩/分享/下载。 */
  @Builder
  pillAction(symbol: Resource, label: string, spoken: string, active: boolean, run: () => void) {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        SymbolGlyph(symbol).fontSize(17).fontColor([active ? this.accent : INK])
        if (label) {
          Text(label).fontSize(12).fontColor(active ? this.accent : INK).maxLines(1)
        }
      }
    }.layoutWeight(1).height(40).backgroundColor(PALE)
      .accessibilityText(spoken).onClick(run)
  }

  /** UP 主信息卡：圆形头像 + 频道名 + 订阅按钮。 */
  @Builder
  channelCard() {
    Row({ space: 11 }) {
      if (this.channelAvatar) {
        Image(this.channelAvatar).width(40).height(40).borderRadius(20).objectFit(ImageFit.Cover)
          .accessibilityLevel('no')
      } else {
        Text(this.channel.slice(0, 1)).width(40).height(40).fontSize(16).fontColor(this.accent)
          .textAlign(TextAlign.Center).borderRadius(20).backgroundColor(PALE)
      }
      Text(this.channel).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
        .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      Button(this.subscribed ? tr('已订阅', this.uiLocale) : tr('订阅', this.uiLocale), { type: ButtonType.Capsule })
        .height(32).padding({ left: 14, right: 14 }).fontSize(13)
        .fontColor(this.subscribed ? SECONDARY : SURFACE)
        .backgroundColor(this.subscribed ? PALE : this.accent)
        .enabled(!this.likeBusy)
        .accessibilityText(this.subscribed ? tr('已订阅', this.uiLocale) : tr('订阅', this.uiLocale))
        .onClick(() => this.interact('subscribe'))
    }.width('100%').alignItems(VerticalAlign.Center)
      .accessibilityText(tr('打开频道·', this.uiLocale) + this.channel)
      .onClick(() => this.openChannel())
  }

  /** 简介块：标题 + 复制按钮 + 可折叠描述文本。 */
  @Builder
  descriptionBlock() {
    Column({ space: 9 }) {
      Row({ space: 8 }) {
        Text(tr('简介', this.uiLocale)).fontSize(15).fontWeight(FontWeight.Bold).fontColor(INK)
        Blank()
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          SymbolGlyph($r('sys.symbol.doc_text_on_doc_text')).fontSize(15).fontColor([SECONDARY])
        }.width(30).height(30).accessibilityText(tr('复制简介', this.uiLocale))
          .onClick(() => this.copyDescription())
      }.width('100%')
      Text(this.displayDescription())
        .fontSize(13).lineHeight(20).fontColor(SECONDARY).width('100%')
        .maxLines(this.descriptionOpen ? 9999 : 3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .copyOption(CopyOptions.LocalDevice)
      if (this.descriptionTranslation) {
        Button(this.descriptionShowOriginal ? tr('显示翻译', this.uiLocale) : tr('显示原文', this.uiLocale),
          { buttonStyle: ButtonStyleMode.TEXTUAL })
          .fontSize(12).height(30).padding({ left: 0, right: 8 }).fontColor(SECONDARY)
          .onClick(() => this.toggleDescriptionOriginal())
      }
      Button(this.descriptionOpen ? tr('收起简介', this.uiLocale) : tr('展开简介', this.uiLocale),
        { buttonStyle: ButtonStyleMode.TEXTUAL })
        .fontSize(13).height(30).padding({ left: 0, right: 8 }).fontColor(this.accent)
        .accessibilityText(this.descriptionOpen ? tr('收起简介', this.uiLocale) : tr('展开简介', this.uiLocale))
        .onClick(() => { this.descriptionOpen = !this.descriptionOpen; })
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  private openChannel(): void {
    if (this.channelPath) {
      const path = this.channelPath.endsWith('/featured') ? this.channelPath.slice(0, -9) : this.channelPath;
      this.onOpenChannel(path.endsWith('/videos') ? path : path + '/videos', this.channel);
    }
  }

  @Builder
  liveMessageRow(message: LiveChatMessage) {
    Row({ space: 9 }) {
      if (message.avatar) {
        Image(message.avatar).width(30).height(30).borderRadius(15).objectFit(ImageFit.Cover)
          .accessibilityLevel('no')
      } else {
        Text(message.author.slice(0, 1)).width(30).height(30).fontSize(12).fontColor(this.accent)
          .textAlign(TextAlign.Center).borderRadius(15).backgroundColor(PALE)
      }
      Column({ space: 3 }) {
        Row({ space: 5 }) {
          Text(message.author).fontSize(12).fontWeight(FontWeight.Medium)
            .fontColor(this.liveAuthorColor(message)).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (message.time) {
            Text(message.time).fontSize(10).fontColor(SECONDARY)
          }
          if (message.badgeImage) {
            Image(message.badgeImage).width(15).height(15).objectFit(ImageFit.Contain).accessibilityLevel('no')
          } else if (message.badgeTooltip) {
            Text(message.badgeTooltip).fontSize(9).fontColor(SECONDARY).maxLines(1)
          }
        }.width('100%')
        if (message.amount) {
          Row({ space: 6 }) {
            Text(message.amount).fontSize(11).fontColor(SURFACE)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(4)
              .backgroundColor(message.amountColor ? message.amountColor : this.accent)
            Text(message.message).fontSize(13).fontColor(INK).layoutWeight(1).maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }.width('100%').alignItems(VerticalAlign.Top)
        } else {
          Text(message.message).fontSize(13).lineHeight(19).fontColor(INK).width('100%')
            .copyOption(CopyOptions.LocalDevice)
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.width('100%').alignItems(VerticalAlign.Top)
  }

  /** 实时评论区：滚动跟随最新、可回看、可发言；失败/结束提供重试与 YouTube 兜底。标签页模式下隐藏标题与关闭按钮。 */
  @Builder
  liveChatPanel(showClose: boolean) {
    Column() {
      Row({ space: 9 }) {
        Text('LIVE').fontSize(10).fontWeight(FontWeight.Bold).fontColor(SURFACE)
          .backgroundColor('#E62E2E').borderRadius(4).padding({ left: 5, right: 5, top: 2, bottom: 2 })
        if (showClose) {
          Text(tr('直播聊天', this.uiLocale)).fontSize(19).fontColor(INK).fontWeight(FontWeight.Bold)
        }
        if (this.liveViewers) {
          Text(this.liveViewers).fontSize(11).fontColor(SECONDARY).maxLines(1).layoutWeight(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).margin({ left: 4, right: 8 })
            .accessibilityText(this.liveViewers)
        }
        if (this.liveChatBusy) {
          LoadingProgress().width(16).height(16).color(this.accent)
        }
        Blank()
        Button(tr('弹幕', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontSize(12).height(36)
          .fontColor(this.liveOverlayOn ? this.accent : SECONDARY)
          .accessibilityText(tr('弹幕', this.uiLocale) + (this.liveOverlayOn ? ' ✓' : ''))
          .onClick(() => this.toggleLiveOverlay())
        if (showClose) {
          Button(tr('关闭', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontSize(13)
            .fontColor(this.accent).height(40)
            .accessibilityText(tr('关闭直播聊天', this.uiLocale)).onClick(() => this.closeLiveChat())
        }
      }.width('100%').height(52).padding({ left: 17, right: 12 })
      Divider().color(COMMENT_LINE)
      Stack({ alignContent: Alignment.Bottom }) {
        Scroll(this.liveChatScroller) {
          Column({ space: 14 }) {
            if (this.liveChatFailed) {
              Column({ space: 9 }) {
                Text(this.liveChatNotice).fontSize(13).fontColor(SECONDARY)
                Row({ space: 12 }) {
                  Button(tr('重试', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL })
                    .fontColor(this.accent).onClick(() => this.retryLiveChat())
                  Button(tr('查看直播聊天', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL })
                    .fontColor(SECONDARY).onClick(() => this.openOfficialVideo())
                }
              }.width('100%')
            } else if (this.liveMessages.length === 0) {
              Text(this.liveChatBusy ? tr('正在连接直播聊天', this.uiLocale) :
                (this.liveChatNotice || tr('暂无消息', this.uiLocale))).fontSize(14).fontColor(SECONDARY)
            }
            ForEach(this.liveMessages, (message: LiveChatMessage) => {
              this.liveMessageRow(message)
            }, (message: LiveChatMessage) => message.id)
          }.width('100%').padding(17).alignItems(HorizontalAlign.Start)
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
          .onDidScroll((_xOffset: number, yOffset: number, _scrollState: ScrollState) => {
            if (yOffset < 0) {
              this.liveFollowTail = false;
            }
          })
          .onReachEnd(() => {
            this.liveFollowTail = true;
          })
        if (!this.liveFollowTail) {
          Button(tr('回到最新', this.uiLocale), { type: ButtonType.Capsule }).fontSize(12).height(32)
            .fontColor(SURFACE).backgroundColor(this.accent).margin({ bottom: 10 })
            .onClick(() => {
              this.liveFollowTail = true;
              this.scrollLiveToBottom();
            })
        }
      }.width('100%').layoutWeight(1)
      if (this.liveSendFeedback) {
        Text(this.liveSendFeedback).width('100%').fontSize(12).fontColor(SECONDARY)
          .padding({ left: 16, bottom: 4 })
      }
      Row({ space: 8 }) {
        TextInput({ placeholder: tr('说点什么…', this.uiLocale), text: this.liveDraft })
          .layoutWeight(1).height(40).fontSize(14).backgroundColor(PALE)
          .onChange(value => { this.liveDraft = value; })
          .onSubmit(() => {
            this.sendLiveDraft();
          })
        Button(tr('发送', this.uiLocale), { type: ButtonType.Capsule }).height(36).fontSize(13)
          .backgroundColor(this.accent)
          .enabled(Boolean(this.liveDraft.trim()) && !this.liveSendBusy)
          .onClick(() => {
            this.sendLiveDraft();
          })
      }.width('100%').padding({ left: 14, right: 14, bottom: 12 })
    }.width('100%').layoutWeight(1).backgroundColor($r('app.color.page_surface'))
  }

  /** 简介标签页：标题、元数据、互动按钮、频道卡、可折叠简介。 */
  @Builder
  descTab() {
    List({ scroller: this.infoScroller, space: 13 }) {
      ListItem() {
        Column({ space: 13 }) {
          if (this.playerError) {
            Row({ space: 8 }) {
              Text(this.playerError).fontSize(13).fontColor(SECONDARY).layoutWeight(1)
              Button(tr('重试', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontColor(this.accent)
                .onClick(() => { this.manualPlayerRetry(); })
            }.width('100%')
          }
          Row({ space: 8 }) {
            Text(this.displayTitle() || tr('视频详情', this.uiLocale)).fontSize(17).fontWeight(FontWeight.Bold)
              .fontColor(INK).layoutWeight(1).textAlign(TextAlign.Start)
              .maxLines(this.descriptionOpen ? 7 : 2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
              SymbolGlyph($r('sys.symbol.arrowshape_turn_up_right')).fontSize(15).fontColor([SECONDARY])
            }.width(32).height(32).accessibilityText(tr('在浏览器打开', this.uiLocale))
              .onClick(() => this.openOfficialVideo())
          }.width('100%').alignItems(VerticalAlign.Top)
          if (this.titleTranslation) {
            Button(this.titleShowOriginal ? tr('显示翻译', this.uiLocale) : tr('显示原文', this.uiLocale),
              { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(12).height(30).padding({ left: 0, right: 8 }).fontColor(SECONDARY)
              .onClick(() => this.toggleTitleOriginal())
          } else if (!this.autoTranslate) {
            Button(tr('翻译', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(12).height(30).padding({ left: 0, right: 8 }).fontColor(SECONDARY)
              .onClick(() => this.scheduleTitleTranslation(true))
          }
          if (this.views || this.liveViewers) {
            Row({ space: 10 }) {
              if (this.views) {
                Text(this.views).fontSize(13).fontColor(SECONDARY).maxLines(1)
              }
              if (this.liveViewers) {
                Text(this.liveViewers).fontSize(13).fontColor(SECONDARY).maxLines(1).layoutWeight(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }.width('100%')
          }
          Row({ space: 10 }) {
            this.pillAction(this.liked ? $r('sys.symbol.hand_thumbsup_fill') : $r('sys.symbol.hand_thumbsup'),
              this.likes ? this.likes : tr('点赞', this.uiLocale),
              this.liked ? tr('取消点赞', this.uiLocale) : tr('点赞', this.uiLocale), this.liked, () => this.interact('like'))
            this.pillAction(this.disliked ? $r('sys.symbol.hand_thumbsdown_fill') : $r('sys.symbol.hand_thumbsdown'),
              tr('点踩', this.uiLocale), this.disliked ? tr('取消点踩', this.uiLocale) : tr('点踩', this.uiLocale),
              this.disliked, () => this.interact('dislike'))
            this.pillAction($r('sys.symbol.share'), tr('分享', this.uiLocale), tr('分享', this.uiLocale),
              false, () => this.shareVideo())
            this.pillAction($r('sys.symbol.arrow_down_to_line'), tr('下载', this.uiLocale), tr('下载', this.uiLocale),
              false, () => this.requestVideoDownload())
          }.width('100%')
          if (this.channel) {
            this.channelCard()
          }
          if (this.downloadMounted) {
            Row() {
              Text(this.downloadPercent >= 100 ? tr('正在保存到土豆皮', this.uiLocale) :
                tr('正在下载 ', this.uiLocale) + this.downloadPercent.toString() + '%')
                .fontSize(13).fontColor(SECONDARY).layoutWeight(1)
              Button(tr('取消', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).height(32)
                .onClick(() => this.videoDownload?.cancel())
            }.width('100%')
          }
          if (this.feedback) {
            Text(this.feedback).fontSize(13).fontColor(SECONDARY)
          }
          if (this.description) {
            this.descriptionBlock()
          }
        }.width('100%').alignItems(HorizontalAlign.Start).padding({ top: 4, bottom: 24 })
      }
    }.width('100%').layoutWeight(1).constraintSize({ maxWidth: 820 })
      .padding({ left: 17, right: 17 }).scrollBar(BarState.Off)
  }

  /** 推荐标签页：双列视频卡片网格。 */
  @Builder
  relatedTab() {
    if (this.related.length > 0) {
      Grid() {
        ForEach(this.related, (video: RelatedVideo) => {
          GridItem() {
            videoCard(video, () => this.openRelated(video), 16 / 9, this.uiLocale)
          }
        }, (video: RelatedVideo) => video.id)
      }.columnsTemplate('1fr 1fr').columnsGap(10).rowsGap(19)
        .width('100%').layoutWeight(1).constraintSize({ maxWidth: 820 })
        .padding({ left: 17, right: 17, top: 14, bottom: 20 })
        .scrollBar(BarState.Off)
    } else {
      Column() {
        Text(tr('暂无推荐视频', this.uiLocale)).fontSize(14).fontColor(SECONDARY)
      }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
    }
  }

  @Builder
  videoInfo() {
    Column() {
      InfoTabBar({
        uiLocale: this.uiLocale,
        commentSuffix: this.commentCountSuffix(),
        liveChat: this.liveChat,
        accent: this.accent,
        controller: this.infoTabBarController,
        onSelect: (tab: number) => this.selectInfoTab(tab)
      })
      Tabs({ index: this.infoTabsIndex, controller: this.infoTabsController }) {
        TabContent() {
          Column() {
            this.descTab()
          }.width('100%').height('100%')
        }
        TabContent() {
          Column() {
            this.commentsPanel(false)
          }.width('100%').height('100%')
        }
        if (this.liveChat) {
          TabContent() {
            Column() {
              this.liveChatPanel(false)
            }.width('100%').height('100%')
          }
        }
        TabContent() {
          Column() {
            this.relatedTab()
          }.width('100%').height('100%')
        }
      }.width('100%').layoutWeight(1).barHeight(0).scrollable(true)
        .animationDuration(260)
        .onGestureSwipe((index: number, event: TabsAnimationEvent) => {
          this.infoTabBarController.onGestureSwipe(index, event.currentOffset);
        })
        .onAnimationStart((index: number, targetIndex: number) => {
          this.infoTabBarController.onAnimationStart(index, targetIndex);
        })
        .onContentDidScroll((selectedIndex: number, index: number, position: number, mainAxisLength: number) => {
          this.infoTabBarController.onContentDidScroll(selectedIndex, index, position, mainAxisLength);
        })
        .onAnimationEnd((index: number) => {
          this.infoTabBarController.onAnimationEnd(index);
        })
        .onChange((index: number) => { this.switchInfoTab(this.infoTabOfIndex(index)); })
    }.width('100%').layoutWeight(1)
  }

  @Builder
  commentRow(comment: WebComment, nested: boolean) {
    Row({ space: 10 }) {
      if (comment.avatar) {
        Image(comment.avatar).width(nested ? 24 : 32).height(nested ? 24 : 32)
          .borderRadius(16).objectFit(ImageFit.Cover).accessibilityLevel('no')
      } else {
        Text(comment.author.slice(0, 1)).width(nested ? 24 : 32).height(nested ? 24 : 32)
          .fontSize(12).fontColor(this.accent).textAlign(TextAlign.Center).borderRadius(16).backgroundColor(PALE)
      }
      Column({ space: 5 }) {
        Row({ space: 7 }) {
          Text(comment.author).fontSize(13).fontWeight(FontWeight.Medium).fontColor(INK)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (comment.date) {
            Text(comment.date).fontSize(11).fontColor(SECONDARY).maxLines(1)
          }
        }.width('100%')
        Text(this.commentBodyText(comment)).width('100%').fontSize(14).lineHeight(21).fontColor(INK)
          .copyOption(CopyOptions.LocalDevice)
        if (this.commentTranslations[comment.id]) {
          Button(this.commentShowOriginal[comment.id] ? tr('显示翻译', this.uiLocale) : tr('显示原文', this.uiLocale),
            { buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontSize(12).height(30).padding({ left: 0, right: 8 }).fontColor(SECONDARY)
            .onClick(() => this.toggleCommentOriginal(comment.id))
        } else if (!this.autoTranslate) {
          Button(tr('翻译', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontSize(12).height(30).padding({ left: 0, right: 8 }).fontColor(SECONDARY)
            .onClick(() => this.translateCommentManually(comment))
        }
        this.commentActions(comment)
        if (!nested && !this.replyParent && comment.repliesLabel) {
          Button(comment.repliesLabel, { buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontSize(13).height(35).fontColor(this.accent)
            .onClick(() => this.openReplies(comment))
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.width('100%').alignItems(VerticalAlign.Top)
  }

  @Builder
  commentActions(comment: WebComment) {
    Row({ space: 2 }) {
      Button({ type: ButtonType.Capsule }) {
        Row({ space: 4 }) {
          SymbolGlyph(comment.liked ? $r('sys.symbol.hand_thumbsup_fill') : $r('sys.symbol.hand_thumbsup'))
            .fontSize(14).fontColor([comment.liked ? this.accent : INK])
          if (comment.likes) {
            Text(comment.likes).fontSize(11).fontColor(INK)
          }
        }.padding({ left: 7, right: 7 })
      }.height(30).backgroundColor(Color.Transparent).accessibilityText(comment.liked ? tr('取消点赞', this.uiLocale) : tr('点赞', this.uiLocale))
        .enabled(!this.commentActionBusy).onClick(() => this.reactToComment(comment, 'like'))
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph(comment.disliked ? $r('sys.symbol.hand_thumbsdown_fill') : $r('sys.symbol.hand_thumbsdown'))
          .fontSize(14).fontColor([comment.disliked ? this.accent : INK])
      }.width(32).height(30).backgroundColor(Color.Transparent).accessibilityText(comment.disliked ? tr('取消点踩', this.uiLocale) : tr('点踩', this.uiLocale))
        .enabled(!this.commentActionBusy).onClick(() => this.reactToComment(comment, 'dislike'))
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.message')).fontSize(14).fontColor([INK])
      }.width(32).height(30).backgroundColor(Color.Transparent).accessibilityText(tr('回复这条评论', this.uiLocale))
        .onClick(() => this.beginReply(comment))
    }.height(32).padding({ left: 2, right: 2 }).borderRadius(16)
      .backgroundColor(this.glassSupported ? Color.Transparent : $r('app.color.comment_material'))
      .systemMaterial(this.commentGlass)
  }

  @Builder
  replyBranch(reply: WebComment, last: boolean) {
    Row({ space: 0 }) {
      Stack({ alignContent: Alignment.TopStart }) {
        if (last) {
          Divider().vertical(true).color(COMMENT_LINE).strokeWidth(1).height(20)
        }
        Divider().color(COMMENT_LINE).strokeWidth(1).width(14).margin({ top: 19 })
      }.width(15).height(31)
      Column() {
        this.commentRow(reply, true)
      }.layoutWeight(1).padding({ top: 7, bottom: 10 })
    }.width('100%').alignItems(VerticalAlign.Top)
      .border({ width: { left: last ? 0 : 1 }, color: COMMENT_LINE })
  }

  @Builder
  replyComposer() {
    Column({ space: 6 }) {
      Row() {
        Text(tr('回复 ', this.uiLocale) + this.replyDraftTo?.author).fontSize(12).fontColor(SECONDARY).layoutWeight(1).maxLines(1)
        Button(tr('取消', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontSize(13).height(32)
          .padding({ left: 16, right: 16 }).fontColor(SECONDARY)
          .onClick(() => this.cancelReply())
      }.width('100%')
      Row({ space: 8 }) {
        TextInput({ placeholder: tr('写回复', this.uiLocale), text: this.replyDraft })
          .layoutWeight(1).height(40).fontSize(14).backgroundColor(PALE)
          .onChange(value => { this.replyDraft = value; })
          .onSubmit(() => { this.submitReply(); })
        Button(tr('发送', this.uiLocale), { type: ButtonType.Capsule }).height(36).fontSize(13)
          .padding({ left: 16, right: 16 }).backgroundColor(this.accent)
          .enabled(Boolean(this.replyDraft.trim()) && !this.commentActionBusy).onClick(() => { this.submitReply(); })
      }.width('100%')
    }.width('100%')
  }

  /** 评论区顶层"发表评论"编辑器：文本 + 发送，经隐藏 watch 页 simplebox 代发。 */
  @Builder
  commentComposer() {
    Column({ space: 6 }) {
      Row() {
        Text(tr('发表评论', this.uiLocale)).fontSize(12).fontColor(SECONDARY).layoutWeight(1)
        Button(tr('取消', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontSize(13).height(32)
          .padding({ left: 16, right: 16 }).fontColor(SECONDARY)
          .onClick(() => this.cancelComment())
      }.width('100%')
      Row({ space: 8 }) {
        TextInput({ placeholder: tr('发表公开评论', this.uiLocale), text: this.commentDraft })
          .layoutWeight(1).height(40).fontSize(14).backgroundColor(PALE)
          .onChange(value => { this.commentDraft = value; })
          .onSubmit(() => { this.submitComment(); })
        Button(tr('发送', this.uiLocale), { type: ButtonType.Capsule }).height(36).fontSize(13)
          .padding({ left: 16, right: 16 }).backgroundColor(this.accent)
          .enabled(Boolean(this.commentDraft.trim()) && !this.commentActionBusy).onClick(() => { this.submitComment(); })
      }.width('100%')
    }.width('100%')
  }

  @Builder
  commentsFooter(count: number, more: boolean, nested: boolean) {
    if (this.commentsBusy) {
      Row({ space: 9 }) {
        LoadingProgress().width(19).height(19).color(this.accent)
        Text(nested ? tr('正在加载回复', this.uiLocale) : tr('正在加载评论', this.uiLocale)).fontSize(13).fontColor(SECONDARY)
      }.height(38)
    } else if (this.commentsRetry) {
      Button(tr('重试', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontColor(this.accent).height(38)
        .onClick(() => this.loadCommentPage(count + COMMENT_PAGE_SIZE))
    } else if (more) {
      ForEach([count], (loaded: number) => {
        Blank().width('100%').height(18)
          .onVisibleAreaChange([0.25], (visible, ratio) => {
            if (visible && ratio >= 0.25 && nested === Boolean(this.replyParent)) {
              this.loadCommentPage(loaded + COMMENT_PAGE_SIZE);
            }
          }, true)
      }, (loaded: number) => loaded.toString())
    }
  }

  /** 评论区面板。showClose 为 true 时（Shorts 半屏）显示标题与关闭按钮；标签页模式仅在查看回复时显示返回头。 */
  @Builder
  commentsPanel(showClose: boolean) {
    Column() {
      if (showClose || this.replyParent) {
        Row({ space: 10 }) {
          if (this.replyParent) {
            Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
              SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([INK])
            }.width(38).height(38).accessibilityText(tr('返回评论', this.uiLocale)).onClick(() => this.backToComments())
          }
          Text(this.replyParent ? tr('回复', this.uiLocale) : tr('评论', this.uiLocale)).fontSize(19).fontColor(INK).fontWeight(FontWeight.Bold)
          if (!this.replyParent && showClose && this.commentCount && !['评论', '評論'].includes(this.commentCount)) {
            Text(this.commentCount).fontSize(12).fontColor(SECONDARY)
          }
          Blank()
          if (showClose) {
            Button(tr('关闭', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontSize(13).fontColor(this.accent).height(40)
              .accessibilityText(tr('关闭评论', this.uiLocale)).onClick(() => this.closeComments())
          }
        }.width('100%').height(52).padding({ left: 17, right: 12 })
        Divider().color(COMMENT_LINE)
      }
      Stack({ alignContent: Alignment.TopStart }) {
        Scroll(this.commentsScroller) {
          Column({ space: 16 }) {
            if (!this.commentsBusy && !this.commentsRetry && this.comments.length === 0) {
              Text(this.commentNotice || tr('暂无评论', this.uiLocale)).fontSize(14).fontColor(SECONDARY)
            }
            if (!this.commentComposeOpen && !this.replyDraftTo) {
              Text(tr('发表评论', this.uiLocale)).fontSize(14).fontColor(SECONDARY)
                .width('100%').padding({ left: 15, right: 15, top: 11, bottom: 11 })
                .borderRadius(19).backgroundColor(PALE).textAlign(TextAlign.Start)
                .accessibilityText(tr('发表评论', this.uiLocale))
                .onClick(() => {
                  this.commentFeedback = '';
                  this.commentComposeOpen = true;
                })
            }
            if (this.commentComposeOpen) {
              this.commentComposer()
            }
            ForEach(this.comments, (comment: WebComment) => {
              this.commentRow(comment, false)
            }, (comment: WebComment) => comment.id + comment.repliesLabel + comment.likes + comment.liked + comment.disliked)
            if (!this.replyParent) {
              this.commentsFooter(this.comments.length, this.commentsHasMore, false)
            }
          }.width('100%').padding(17).alignItems(HorizontalAlign.Start)
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
          .visibility(this.replyParent ? Visibility.Hidden : Visibility.Visible)
          .accessibilityLevel(this.replyParent ? 'no-hide-descendants' : 'auto')
          .onReachEnd(() => {
            if (!this.replyParent && this.commentsHasMore && !this.commentsRetry) {
              this.loadCommentPage(this.comments.length + COMMENT_PAGE_SIZE);
            }
          })

        if (this.replyParent) {
          Scroll(this.repliesScroller) {
            Column({ space: 16 }) {
              this.commentRow(this.replyParent, false)
              if (this.replyDraftTo && this.replyDraftTo.id === this.replyParent.id) {
                this.replyComposer()
              }
              Column() {
                ForEach(this.replies, (reply: WebComment, index: number) => {
                  this.replyBranch(reply, index === this.replies.length - 1 && !this.repliesHasMore)
                  if (this.replyDraftTo && this.replyDraftTo.id === reply.id) {
                    this.replyComposer()
                  }
                }, (reply: WebComment, index: number) => reply.id + reply.likes + reply.liked + reply.disliked +
                  (index === this.replies.length - 1 && !this.repliesHasMore))
                this.commentsFooter(this.replies.length, this.repliesHasMore, true)
              }.width('100%').padding({ left: 15 }).alignItems(HorizontalAlign.Start)
            }.width('100%').padding(17).alignItems(HorizontalAlign.Start)
          }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
            .onReachEnd(() => {
              if (this.repliesHasMore && !this.commentsRetry) {
                this.loadCommentPage(this.replies.length + COMMENT_PAGE_SIZE);
              }
            })
        }
      }.width('100%').layoutWeight(1)
      if (this.commentFeedback) {
        Text(this.commentFeedback).width('100%').fontSize(12).fontColor(SECONDARY)
          .padding({ left: 16, bottom: 5 })
      }
    }.width('100%').layoutWeight(1).backgroundColor($r('app.color.page_surface'))
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
       if (this.downloadMounted) {
         Web({ src: '', controller: this.downloadController })
           .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(false)
           .mediaOptions({ audioExclusive: false, audioSessionType: AudioSessionType.AMBIENT })
           .javaScriptOnDocumentStart(this.downloadScripts())
           .enableWebAVSession(false)
          .onControllerAttached(() => {
            this.downloadController.setAudioMuted(true);
            this.collectDownload();
          })
          .width('100%').height('100%').opacity(0).hitTestBehavior(HitTestMode.None)
          .accessibilityLevel('no-hide-descendants')
      }
      if (this.params?.id && !this.params.localPath && !this.standby && this.detailsAllowed) {
        Web({ src: youtubeLocalizedUrl(EMBED_ORIGIN + '/watch?v=' + this.params.id), controller: this.detailsController })
          .mediaOptions({ audioExclusive: false, audioSessionType: AudioSessionType.AMBIENT })
          .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(true)
          .enableWebAVSession(false)
          .onControllerAttached(() => {
            this.detailsController.setAudioMuted(true);
          })
          .onPageEnd(event => {
            if (event?.url.startsWith(EMBED_ORIGIN + '/watch?')) {
              this.detailsReady = true;
              this.beginDetails();
            }
          })
          .onErrorReceive(event => {
            if (event?.request.isMainFrame()) {
              hilog.warn(0x0, TAG, 'Details web main-frame error %{public}d', event.error.getErrorCode());
              this.commentsBusy = false;
              this.commentNotice = tr('暂时无法加载评论。', this.uiLocale);
            }
          })
          .width('100%').height('100%').opacity(0).hitTestBehavior(HitTestMode.None)
          .accessibilityLevel('no-hide-descendants')
      }
      if (this.liveChatOpen && this.params?.id && !this.params.localPath && !this.standby) {
        // 隐藏的独立 live_chat 页：登录态下借助其输入框代发实时评论。
        Web({ src: youtubeLocalizedUrl(EMBED_ORIGIN + '/live_chat?v=' + this.params.id),
          controller: this.liveChatSenderController })
          .mediaOptions({ audioExclusive: false, audioSessionType: AudioSessionType.AMBIENT })
          .javaScriptAccess(true).domStorageAccess(true).fileAccess(false).mediaPlayGestureAccess(false)
          .enableWebAVSession(false)
          .onControllerAttached(() => {
            this.liveChatSenderController.setAudioMuted(true);
          })
          .onPageEnd(event => {
            if (event?.url.includes('/live_chat')) {
              this.liveChatSenderReady = true;
            }
          })
          .width(320).height(480).opacity(0).hitTestBehavior(HitTestMode.None)
          .accessibilityLevel('no-hide-descendants')
      }
      Column() {
        this.playback()
        if (!this.fullscreen && !this.minimized && !this.initialVideo.shorts) {
          if (this.params?.localPath) {
            Column({ space: 8 }) {
              Text(this.displayTitle()).fontSize(17).fontColor(INK).fontWeight(FontWeight.Bold)
              Text(this.channel).fontSize(13).fontColor(SECONDARY)
            }.width('100%').alignItems(HorizontalAlign.Start).padding(16)
          } else {
            this.videoInfo()
          }
        }
      }.width('100%').height('100%').backgroundColor(this.fullscreen || this.initialVideo.shorts ? BACKGROUND : $r('app.color.page_surface'))
        .onSizeChange((_previous, current) => {
          this.availableHeight = Number(current.height);
          this.availableWidth = Number(current.width);
          this.syncShortsWindow();
        })
      if (this.initialVideo.shorts && !this.minimized && !this.systemPip && this.commentsOpen) {
        Column() {
          this.commentsPanel(true)
        }.width('100%').height('68%').borderRadius({ topLeft: 24, topRight: 24 })
          .clip(true).backgroundColor($r('app.color.page_surface')).zIndex(5)
      }
      if (this.fullscreen && !this.initialVideo.shorts && !this.minimized && !this.systemPip &&
        this.commentsOpen) {
        // 全屏播放时的评论区入口：底部 68% 覆盖层，可看评论/回复，返回键或关闭按钮收起。
        Column() {
          this.commentsPanel(true)
        }.width('100%').height('68%').borderRadius({ topLeft: 24, topRight: 24 })
          .clip(true).backgroundColor($r('app.color.page_surface')).zIndex(6)
      }
    }.width('100%').height('100%')
  }
}
