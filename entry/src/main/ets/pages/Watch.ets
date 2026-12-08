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
import { SabrDownloadSource, VideoDownload } from '../player/VideoDownload';
import { PlaybackProgress } from '../player/PlaybackProgress';
import { WatchHistory } from '../player/WatchHistory';
import { DEFAULT_QUALITY, SettingChoice, STREAM_QUALITIES, youtubeLocalizedUrl, youtubeLocaleParams } from '../player/PlaybackPreferences';
import { MpvControlPlayer } from '../player/MpvControlPlayer';
import { probeVideoHwDecoders } from '@yourpipe/libmpv-napi';
import { HdrSupport } from '../player/HdrSupport';
import { StoryboardThumbnails } from '../player/StoryboardThumbnails';
import { findActiveSubtitleText, parseJson3Subtitles, SubtitleCue } from '../player/SubtitleParser';
import { buildYoutubeCookie, detectOriginalTrackLanguage, fetchSubtitleTracks, fetchTrackCues, isSameSubtitleLanguage, pickSubtitleTrack, pickOriginalTrack, SubtitleTrack, subtitleTrackLabel } from '../player/SubtitleTracks';
import { translateSubtitleCues } from '../player/SubtitleTranslator';
import { FragmentPlaylist } from '../player/FragmentPlaylist';
import { BackgroundPlayback } from '../player/BackgroundPlayback';
import { EMBED_ORIGIN, parseVideoId } from '../player/YouTubeLink';
import { WatchParams, viewsSeedFromStats } from '../catalog/Models';
import { ShortsCounts } from '../feed/ShortsFeed';
import { decodeWatchComments, decodeWatchDetails, readCommentsDiag, readWatchComments, readWatchDetails,
  readWatchReplies, readWatchViewsText, RelatedVideo,
  postWatchComment, postWatchReply, requestWatchComments, toggleWatchAction, toggleWatchSubscribe, watchCommentAction,
  WatchCommentsPage, WatchDetails, WebComment }
  from '../player/WatchDetails';
import { clearNextRelayTransport, CommentWriteActions, fetchNativeCommentPage, fetchNativeWatchDetails,
  InnertubeSession, loadInnertubeSession, nativeCreateComment, nativeCreateCommentReply,
  nativePerformCommentAction, NextRelayTransport, performNativeVideoLike, setNextRelayTransport,
  VideoLikeParams, WEB_CLIENT_VERSION, WEB_KEY } from '../player/InnertubeNext';
import { HomeCache } from '../feed/HomeCache';
import { googleLanguageOf, translateCommentBatch, translateLongText } from '../player/CommentTranslate';
import { decodeLiveChatResult, decodeLiveChatToken, decodeLiveViewerCount, fetchLiveChat, LiveChatMessage,
  LiveChatPage, readLiveChatContinuation, readLiveViewerCount, sendLiveChatMessage } from '../player/LiveChat';
import { PIP_FRAME_SCRIPT, PIP_ORIGINS } from '../player/PictureInPicture';
import { isImmersiveMaterialSupported } from '../utils/ImmersiveCompat';
import { decodePlayer, playerPage, PlayerState, READ_PLAYER, SabrPrewarmSeed, StreamVideoFormat } from '../player/OfficialPlayer';
import { runDirectLinkProbeOnce, ProbeWebViewBridge, PLAYER_CAPTURE_HOOK_SCRIPT, SabrStreamSession,
  SabrVideoSpec, SabrSeedFormat, sabrSeedFormats, UmpPageReqDiag, sabrDecodeSeed,
  umpBodyBytes, umpSessionKey, sabrSynthSeedFromCont } from '../player/DirectLinkProbe';
import { cachedShortsMedia, ShortsMediaCacheWriter, ShortsReplaySession, StreamSession } from '../player/ShortsMediaCache';
import { MseCaptureSession } from '../player/MseCaptureSession';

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

/** 中继 fetch 轮询取回的 {s: HTTP 状态, b: 响应 body}。 */
interface RelayFetchResult {
  s: number;
  b: string;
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

/** pillAction 的单参数：@Builder 按引用传递（直接传对象字面量）才能获得状态驱动的 UI 刷新。 */
interface PillActionOption {
  symbol: Resource;
  label: string;
  spoken: string;
  active: boolean;
  run: () => void;
}

interface QualitySelection {
  quality: string;
  fps: number;
  hdr: number; // -1 = 未指定, 0 = SDR, 1 = HDR
}

/** captureSabrSeed 的产出：归属判定后的 UMP init 种子及其接受路径。 */
interface SabrSeedPick {
  seed: Uint8Array;
  url: string;
  matched: boolean;
  via: string;
}

/** consumePrewarmSeed 的产出：预热种子 pick + 交接的页 UA/全片时长/捕获时刻。 */
interface SabrPrewarmHit {
  pick: SabrSeedPick;
  ua: string;
  durMs: number;
  at: number;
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
  // 「自动」不选具体档位：起播固定 720p（首段更小、起播更快），
  // 起播后由 trackAutoQualityUpgrade 稳定升档到 1080p。
  return { quality: value && value !== 'auto' ? value : 'hd720', fps: 0, hdr: -1 };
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
  // 全屏/沉浸 shorts（layoutFullScreen）时窗口延伸到状态栏与摄像头挖孔之下，
  // 头部菜单栏需按避让区（状态栏/挖孔高度）下移，避免被挖孔遮挡。
  @State headerInsetVp: number = 0;
  private avoidWindow?: window.Window;
  private onHeaderAvoidChange = (): void => this.updateHeaderInset();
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
  @State subtitlesEnabled: boolean = AppStorage.get<boolean>('subtitlesEnabled') === true;
  /** 外语视频自动开启的字幕（仅当前视频，不写回用户偏好）。 */
  @State subtitleAutoOn: boolean = false;
  /** 字幕拖动偏移（上移/横移，会话内跨视频保留）。 */
  @State subtitleLift: number = AppStorage.get<number>('subtitleLift') ?? 0;
  @State subtitleOffsetX: number = AppStorage.get<number>('subtitleOffsetX') ?? 0;
  private subtitleLiftDragOrigin: number = 0;
  private subtitleOffsetXDragOrigin: number = 0;
  private subtitleDragging: boolean = false;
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
  /** UP 主订阅数文案（"21.5m subscribers"），空串 = 未知。 */
  @State subscriberCount: string = '';
  @State description: string = '';
  @State subscribed: boolean = false;
  @State disliked: boolean = false;
  @State liveChat: boolean = false;
  /** liveChat 所述视频 id：防串台（上个视频的陈旧直播标记误伤当前 VOD 的 SABR 路径）。 */
  private liveChatForId: string = '';
  @State related: RelatedVideo[] = [];
  @State views: string = '';
  @State likes: string = '';
  @State liked: boolean = false;
  @State likeBusy: boolean = false;
  @State feedback: string = '';
  @State downloading: boolean = false;
  @State downloadPercent: number = 0;
  private videoDownload?: VideoDownload;
  // 原生下载上下文：起播成功的 SABR 种子/UA/规格留存，下载时开独立 to-EOF 会话。
  private sabrDlSeed?: Uint8Array;
  private sabrDlUrl: string = '';
  private sabrDlUa: string = '';
  private sabrDlSpec?: SabrVideoSpec;
  private sabrDlVideoId: string = '';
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
  // 竖屏直播（画面宽高比 <1 的直播）：进入抖音式全屏沉浸布局。
  @State livePortrait: boolean = false;
  private livePortraitPrompted: boolean = false;
  private livePortraitVideoId: string = '';
  private liveChatContinuation: string = '';
  private liveReloadContinuation: string = '';
  private liveChatVideoId: string = '';
  private liveChatRunning: boolean = false;
  private liveChatGeneration: number = 0;
  private liveChatTimer: number = -1;
  private liveFailures: number = 0;
  private liveReconnects: number = 0;
  private liveViewersReadAt: number = 0;
  // 普通视频“N人正在观看”并发徽标轮询（30s，读隐藏页 DOM，零网络）；直播走 liveViewers 15s 路径。
  private watchingViewsTimer: number = -1;
  private watchingViewsVideoId: string = '';
  private liveChatScroller: Scroller = new Scroller();
  private liveChatSenderController: webview.WebviewController = new webview.WebviewController();
  @State liveChatSenderReady: boolean = false;
  @State titleTranslation: string = '';
  @State titleShowOriginal: boolean = false;
  @State descriptionTranslation: string = '';
  @State descriptionShowOriginal: boolean = false;
  @StorageLink('autoTranslate') @Watch('onAutoTranslateChanged') autoTranslate: boolean = false;
  @StorageLink('immersiveLight') immersiveLight: boolean = true;
  @State titleTranslationBusy: boolean = false;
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

  // 沉浸光感总开关：设备支持且用户未在「外观」中关闭时才启用玻璃材质。
  private glassOn(): boolean {
    return this.glassSupported && this.immersiveLight;
  }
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
  // 去 web M1：原生 Innertube /next 的评论 continuation 状态（无 token 时回退 Web 轮询）。
  private nativeCommentsToken: string = '';
  private nativeCommentsNextToken: string = '';
  private nativeReplyTokens: Record<string, string> = {};
  private nativeDetailsRunning: boolean = false;
  private nativeDetailsVideoId: string = '';
  // 去 web M2：登录态写操作——会话（cookie+SAPISIDHASH）、评论 id → 写参数、发评参数。
  private nativeSession: InnertubeSession | undefined = undefined;
  private nativeWriteVideoId: string = '';
  private nativeWriteActions: Record<string, CommentWriteActions> = {};
  private nativeCreateParams: string = '';
  // /next 中继：宿主 details WebView（非隐身、同源、登录态），读写优先页面内同源 fetch。
  private relayTransport: NextRelayTransport | undefined = undefined;
  private relaySeq: number = 0;
  private nativeDetailsRelayRetriedId: string = '';
  private nativeRelayRetryPendingId: string = '';
  // 批4：Shorts 中继可用标记——/watch 302 到 /shorts 后 detailsReady 恒 false，
  // 但页面仍是 www.youtube.com 同源，relay 只认 relayReady。
  private relayReady: boolean = false;
  // 批4：Shorts 原生点赞参数（/next 下发）；双击快进退与提示闪现。
  private nativeLikeParams: VideoLikeParams | undefined = undefined;
  private shortsTapAt: number = 0;
  private shortsTapShowTimer: number = -1;
  private shortsSeekHintTimer: number = -1;
  @State private shortsSeekHint: string = '';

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
  // 启动链路打点（StartupMetrics 日志）：各阶段时刻，均相对 openLink；0=未发生。
  // 同时充当 pollPlayer 墙钟预算的基准（metricsOpenAt），轮询提速后所有放弃/
  // 判定阈值改按墙钟换算，脏/净 IP 下预算与 500ms 时代完全一致。
  private metricsOpenAt: number = 0;
  private metricsAttachAt: number = 0;
  private metricsWebPlayAt: number = 0;
  private metricsSeedAt: number = 0;
  private metricsRelayAt: number = 0;
  private metricsMpvAt: number = 0;
  private metricsFrameAt: number = 0;
  private metricsLogged: boolean = false;
  private metricsOpenedOnce: boolean = false;
  private liveQualityAdjusted: boolean = false;
  private liveBufferSince: number = 0;
  private liveBufferEpisodes: number[] = [];
  private liveQualityAt: number = 0;
  private liveStallTime: number = -1;
  private liveStallSince: number = 0;
  /** 自动档升档状态：upgraded=本会话已升/不再升；stableAt=连续稳定起播时刻。 */
  private autoQualityUpgraded: boolean = false;
  private autoQualityStableAt: number = 0;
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
  private mediaSession?: StreamSession;
  private sabrFailed: boolean = false;
  private sabrStarting: boolean = false;
  private pumpingSabr: boolean = false;
  // 时长可信标记：页面播放器/本地文件/shorts 页读取/replay meta 的时长=可信；
  // mpv 对增长中继报出的 demuxer 时长只是已发布分片窗口，不可经 updateDurationMs
  // 灌入近尾判定（会把 finalizeIfEnded 提前触发：提前 EOF、磁盘缓存截断）。
  private durationTrusted: boolean = false;
  // shorts 跨实例带宽握手（AppStorage 键 shortsStreamHold=正在批量下载的 videoId）：
  // 本实例持有=true。v2.1.2：页面加载/种子捕获并行，仅 session 批量取流按握手
  // 串行（pumpMediaSession 发布/等待；降级即解除，余量让给前向预取）。
  private shortsHoldActive: boolean = false;
  // v2.1.3 本实例 SABR 整片下载处于挂起态（捕获 boost 让渡 / standby 启动窗口
  // 自限 / 降级）：pumpMediaSession 据此避免重复 suspend/resume，晋升或 hold
  // 空闲时恢复续传。
  private shortsBulkSuspended: boolean = false;
  // Pattern-B 合成种子（cas 永不到来、以 cont 证据合成 init）已试败：本会话不再合成。
  private sabrSynthFailed: boolean = false;
  // 已试过合成的 cont URL（缺 uconf/ctx 的 cont 不重试；新 cont 到来仍有合成机会）。
  private sabrSynthTriedUrls: Set<string> = new Set<string>();
  // shorts SABR 有界重试：/shorts 页无 JS 探针兜底，SABR 一败该视频将永远无法
  // 播放（实测空 UMP 响应/种子迟迟不出现/会话被中止均为瞬态，重试可恢复）。
  // sabrRetryCount 上限内按退避重试；晋升（用户实际滑到）时预算重置。
  private sabrRetryCount: number = 0;
  private sabrRetryAt: number = 0;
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
  // 本实例原生播放过（被切走时在播）：再次晋升时 shorts 需从头重播。
  private shortWasCurrent: boolean = false;
  private pipSequence: number = 0;
  private artworkUrl: string = '';
  private mediaArtwork?: image.PixelMap;
  // LTPO 可变帧率协同（无 on('frame') 回调，零 JS 每帧开销）。
  private frameRateSync?: displaySync.DisplaySync;
  private frameRateRangeKey: string = '';
  // 原生 SABR 出画且页内播放器已暂停后，休眠隐藏 WebView 渲染进程以回收 ~13% CPU。
  private webRenderInactive: boolean = false;

  aboutToAppear(): void {
    // 首个视频的启动打点 t0：页面创建（用户感知起点）。openLink 仅在其后
    // 的打开（切视频/重试）重置 t0，保证 attach 阶段（controller 附着）可量化。
    this.metricsOpenAt = Date.now();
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
    this.views = viewsSeedFromStats(this.params?.views ?? '');
    if (!this.standby) {
      this.activatePlaybackContext();
    }
    if (this.params?.kids) {
      this.origin = 'https://www.youtube-nocookie.com';
    }
    const nativeDetailsId = this.params?.id ?? '';
    // shorts standby 预热实例同样加载原生 /next：标题翻译（scheduleTitleTranslation）
    // 在预热期即开始，晋升到本视频时译文已就绪——短视频单条停留只有十几秒，
    // 晋升后才开始翻译往往来不及显示；同时标题/频道/点赞数也提前就绪。
    if ((!this.standby || this.initialVideo.shorts) && nativeDetailsId.length === 11 && !this.params?.localPath) {
      // 批4：Shorts 同样加载原生 /next（标题/观看数/评论 token/点赞参数；
      // /watch 被 302 到 /shorts，DOM 兜底不可用，relay 就绪后重试）。
      this.loadNativeWatchDetails(nativeDetailsId);
    }
    if (this.standby && this.initialVideo.shorts && this.title.trim().length > 0) {
      // 预热期即翻译 feed 标题（无网络取详情成本，仅一次翻译请求）：
      // 晋升到本视频时译文已就绪——短视频单条停留只有十几秒，晋升后才开始
      // 翻译往往来不及显示。晋升后 /next 标题与 feed 标题一致则不重复翻译。
      this.scheduleTitleTranslation();
    }
    // /next 中继注册：details WebView 就绪后读写优先页面内同源 fetch（原生 http 在设备上被 400）。
    const transport: NextRelayTransport = {
      postInnertube: (path: string, payload: string,
        session: InnertubeSession | undefined): Promise<string> => this.relayPostInnertube(path, payload, session)
    };
    this.relayTransport = transport;
    setNextRelayTransport(transport);
    if (AppStorage.get<boolean>('enableDirectLinkProbe') === true) {
      const bridge: ProbeWebViewBridge = {
        post: (url: string, jsonBody: string): Promise<string> => this.postViaMainWebView(url, jsonBody, 'dlPost'),
        fetchUrl: (url: string): Promise<string> => this.fetchViaMainWebView(url, 'dlFetch'),
        evalJs: (js: string): Promise<string> => this.evalInMainWebView(js),
        evalKick: (js: string): Promise<void> => this.kickInMainWebView(js)
      };
      runDirectLinkProbeOnce(this.params?.id ?? '', bridge);
    }
    window.getLastWindow(this.getUIContext().getHostContext() as common.UIAbilityContext).then(mainWindow => {
      this.avoidWindow = mainWindow;
      mainWindow.on('avoidAreaChange', this.onHeaderAvoidChange);
      this.updateHeaderInset();
    }).catch(() => {});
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
    if (!this.initialVideo.shorts && this.initialVideo.resumeFullscreen === true) {
      // 自动连播交接：后继视频直接接管前一个视频留下的全屏窗口
      // （窗口本就横屏+隐藏系统栏，此处等效重申，不产生横竖屏翻转）。
      this.nativeFullscreen = true;
      this.setFullscreen(true);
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
      // 降级即视为曾为当前（含冷晋升后 mpv 未起播即被切走）：pump 门与
      // tryStartSabrSession 据此停掉后台补流/重试，首轮整片下载不再抢前向预取带宽。
      this.shortWasCurrent = true;
      if (this.nativeVisible && native?.isActive()) {
        this.onShortProgress(this.initialVideo.id, native.currentTime());
        native.setPlayingFromSession(false);
        if (native instanceof MpvControlPlayer) {
          native.setBackgroundPlayback(undefined);
        }
      }
      // 降级即解除带宽握手并停止后台补流（pump 门按 shortWasCurrent 关闭）：
      // 未下载完的余量留给重新晋升时恢复，带宽让给前向预取。
      this.releaseShortsStreamHold();
      if (this.initialVideo.shorts) {
        // 挂起在飞的首轮/续流轮（C++ 侧 abort，保留中继缓冲）；回滑晋升 resume 恢复。
        if (this.sabrLike()) {
          this.sabrLike()?.suspendDownload();
          this.shortsBulkSuspended = true;
        }
      }
      this.backgroundPlayback?.close();
      this.backgroundPlayback = undefined;
      return;
    }
    this.activatePlaybackContext();
    if (this.initialVideo.shorts) {
      // 晋升（含回滑曾为当前的实例）：恢复挂起的后台下载，pump 从上次 publishedVideoEnd 续传。
      this.sabrLike()?.resumeDownload();
      this.shortsBulkSuspended = false;
    }
    if (this.initialVideo.shorts && this.sabrFailed && !this.sabrLike()) {
      // 晋升（用户实际滑到本视频）：SABR 重试预算重置。预热期退避可能已耗尽，
      // 晋升后页面获得前台资源，页内播放器更可能产出种子，值得再给一轮重试。
      this.sabrRetryCount = 0;
      this.sabrRetryAt = 0;
      // 唤醒页内播放器产出 UMP 种子：失败实例无原生会话，页内 <video> 是
      // 重试捕获唯一的种子来源。
      this.resumeShortsPagePlayer();
      hilog.info(0x0, TAG, 'SABR retry budget refreshed on promote');
    }
    // 批4：晋升即夺回全局中继注册（后 stage 的 standby 实例覆盖过），原生详情走本实例。
    if (this.relayTransport) {
      setNextRelayTransport(this.relayTransport);
    }
    const nativeDetailsId = this.params?.id ?? '';
    if (nativeDetailsId.length === 11 && !this.params?.localPath) {
      this.loadNativeWatchDetails(nativeDetailsId);
    }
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
      if (this.initialVideo.shorts && this.shortWasCurrent) {
        // 滑回已播过的 short：一律从头重播（YouTube 行为），不留在上次位置/片尾。
        // nextStarted 一并复位，重播到结尾仍能自动切下一条。
        if (native.seekTo(0, false)) {
          this.playbackTime = 0;
          this.nextStarted = false;
        }
      }
      native.setPlayingFromSession(true);
      if (this.metricsOpenAt > 0) {
        hilog.info(0x0, 'StartupMetrics', 'shorts promote buffered=%{public}s at +%{public}d ms',
          `${this.nativeVisible}`, Date.now() - this.metricsOpenAt);
      }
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
      this.syncLivePortrait();
    }
  }

  aboutToDisappear(): void {
    this.avoidWindow?.off('avoidAreaChange', this.onHeaderAvoidChange);
    this.avoidWindow = undefined;
    if (this.relayTransport) {
      clearNextRelayTransport(this.relayTransport);
      this.relayTransport = undefined;
    }
    if (this.initialVideo.shorts && !this.standby && this.navigation.owner === this.initialVideo.id) {
      this.shortsWindowActive = false;
      if (this.fullscreen) {
        this.nativeFullscreen = false;
        this.setFullscreen(false);
      } else {
        this.syncShortsWindow();
      }
      this.setShortsOrientation(window.Orientation.UNSPECIFIED);
    } else if (!this.initialVideo.shorts && !this.standby && this.fullscreen && !this.nextStarted) {
      // 全屏的普通视频页被销毁且并非自动连播交接（nextStarted）：兜底恢复竖屏
      // 窗口，否则横屏 + 隐藏系统栏的窗口状态会残留到后续页面，只能强杀应用。
      this.restorePortraitWindow();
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
    clearTimeout(this.shortsTapShowTimer);
    clearTimeout(this.shortsSeekHintTimer);
    this.shortsTapShowTimer = -1;
    this.shortsSeekHintTimer = -1;
    this.shortsTapAt = 0;
    this.shortsSeekHint = '';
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
    this.stopWatchingViewsTimer();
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

  /**
   * 去 web M1：原生 Innertube /next 读观看页元数据（标题/观看数/点赞/简介/频道/相关视频）
   * 与评论 section continuation token，入口即触发，先于 WebView 就绪出数据。
   * M2：登录会话（cookie+SAPISIDHASH）随视频加载刷新一次并随读请求携带。
   * 原生只读：订阅/点赞状态沿用当前值防竞态清空；失败静默，Web 轮询兜底。
   */
  private loadNativeWatchDetails(id: string): void {
    if (this.nativeDetailsRunning || this.nativeDetailsVideoId === id) {
      return;
    }
    this.nativeDetailsRunning = true;
    this.nativeDetailsVideoId = id;
    // M2：换视频清写参数（createCommentParams 绑定视频 id，跨视频复用会发错处）。
    if (this.nativeWriteVideoId !== id) {
      this.nativeWriteVideoId = id;
      this.nativeWriteActions = {};
      this.nativeCreateParams = '';
      this.nativeLikeParams = undefined;
    }
    this.nativeSession = loadInnertubeSession();
    const hl = AppStorage.get<string>('contentLanguage') || '';
    const gl = AppStorage.get<string>('contentRegion') || '';
    fetchNativeWatchDetails(id, hl, gl, this.nativeSession).then(result => {
      this.nativeDetailsRunning = false;
      if (!result) {
        // 设备原生 http 对 youtubei 一律 400：details WebView 就绪（或即将就绪）时经中继重试一次。
        if (this.params?.id === id) {
          this.scheduleNativeDetailsRelayRetry(id);
        }
        return;
      }
      if (this.params?.id !== id) {
        return;
      }
      this.nativeCommentsToken = result.commentsToken;
      this.nativeCommentsNextToken = '';
      this.nativeReplyTokens = {};
      this.nativeLikeParams = result.likeParams;
      const details = result.details;
      // 订阅态：/next 服务端按登录态渲染的布尔优先（免等 Web DOM 水合，已订阅秒显）；
      // 响应无该字段（合作视频/未登录无按钮）时沿用当前值防竞态清空。
      details.subscribed = result.serverSubscribed === undefined ? this.subscribed : result.serverSubscribed;
      details.liked = this.liked;
      details.disliked = this.disliked;
      this.showDetails(details);
      hilog.info(0x0, TAG, 'Native watch details: related=%{public}d commentsToken=%{public}s channel=%{public}s avatar=%{public}s',
        details.related.length, result.commentsToken.length > 0 ? 'yes' : 'no', details.channel,
        details.channelAvatar.length > 0 ? 'yes' : 'no');
      if (this.commentsOpen && this.comments.length === 0) {
        this.restoreComments(this.replyParent);
      }
    }).catch(() => {
      this.nativeDetailsRunning = false;
    });
  }

  /** 原生首轮 /next 失败后安排中继重试：WebView 已就绪立即重试，否则挂起待 onPageEnd。 */
  private scheduleNativeDetailsRelayRetry(id: string): void {
    if (this.nativeDetailsRelayRetriedId === id) {
      return;
    }
    this.nativeDetailsRelayRetriedId = id;
    if (this.detailsReady || this.relayReady) {
      this.nativeDetailsVideoId = '';
      this.loadNativeWatchDetails(id);
    } else {
      this.nativeRelayRetryPendingId = id;
    }
  }

  /** details WebView onPageEnd：消费挂起的中继重试（首轮原生 /next 失败且页面尚未就绪时）。 */
  private retryNativeDetailsViaRelay(): void {
    if (this.nativeRelayRetryPendingId.length > 0 && this.nativeRelayRetryPendingId === this.params?.id) {
      const id = this.nativeRelayRetryPendingId;
      this.nativeRelayRetryPendingId = '';
      this.nativeDetailsVideoId = '';
      // 批4：Shorts 三实例共享全局中继，后 stage 的 standby 实例会覆盖注册；
      // 消费自己挂起的重试前夺回注册，保证 fetch 走本实例已就绪的同源页。
      if (this.relayTransport) {
        setNextRelayTransport(this.relayTransport);
      }
      this.loadNativeWatchDetails(id);
    }
  }

  /**
   * /next 读写中继：在 details WebView（www.youtube.com 同源、登录态）页面上下文 fetch。
   * runJavaScript 不等待 Promise：fetch 结果写入 window 变量后轮询取回（约 15s 超时）。
   */
  private async relayPostInnertube(path: string, payload: string,
    session: InnertubeSession | undefined): Promise<string> {
    // 批4：Shorts 的 /shorts 页同样可作同源中继宿主（relayReady），不必等 watch DOM。
    if (!this.detailsReady && !this.relayReady) {
      throw new Error('relay host not ready');
    }
    const token = 'tdRelay' + (this.relaySeq++);
    const authPart = session && session.authorization.length > 0
      ? `,'Authorization':${JSON.stringify(session.authorization)}` : '';
    const kick = `(window.${token}='',` +
      `fetch('/youtubei/v1/${path}?key=${WEB_KEY}&prettyPrint=false',` +
      `{method:'POST',credentials:'include',headers:{'Content-Type':'application/json',` +
      `'X-Youtube-Client-Name':'1','X-Youtube-Client-Version':'${WEB_CLIENT_VERSION}'${authPart}},` +
      `body:${JSON.stringify(payload)}})` +
      `.then(r=>r.text().then(t=>{window.${token}=JSON.stringify({s:r.status,b:t})}))` +
      `.catch(e=>{window.${token}=JSON.stringify({s:0,b:String(e&&e.message||e)})}),'kicked')`;
    await this.detailsController.runJavaScript(kick).catch((error: BusinessError) => Promise.reject(error));
    for (let i = 0; i < 75; i++) {
      await new Promise<void>(resolve => { setTimeout(resolve, 200); });
      const result = await this.detailsController.runJavaScriptExt(`window.${token}`)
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
      if (text.length > 0) {
        const relayResult = JSON.parse(text) as RelayFetchResult;
        if (relayResult.s === 200) {
          return relayResult.b;
        }
        throw new Error('http ' + relayResult.s.toString() + ' ' + relayResult.b.substring(0, 160));
      }
    }
    throw new Error('relay timeout ' + path);
  }

  private showDetails(details: WatchDetails): void {
    this.title = details.title || this.title;
    if (details.storyboard && this.params?.id && this.storyboardVideoId !== this.params.id) {
      this.storyboard?.clear();
      this.storyboard = new StoryboardThumbnails(details.storyboard);
      this.storyboardVideoId = this.params.id;
    }
    this.channel = details.channel || this.channel;
    if (details.channelPath && isNativeBrowsePath(details.channelPath)) {
      this.channelPath = details.channelPath;
    }
    if (details.channelAvatar) {
      this.channelAvatar = details.channelAvatar;
    }
    if (details.subscriberCount) {
      this.subscriberCount = details.subscriberCount;
    }
    this.updateMediaArtwork();
    this.description = details.description || this.description;
    this.scheduleTitleTranslation();
    this.subscribed = this.subscribeDomStale ? this.subscribed : details.subscribed;
    this.disliked = details.disliked;
    this.liveChatForId = this.params?.id ?? '';
    if (this.liveChat !== details.liveChat) {
      this.liveChat = details.liveChat;
      this.infoTabsIndex = this.indexOfInfoTab(this.infoTab);
      this.infoTabBarController.syncSettledIndex(this.infoTabsIndex);
    }
    if (details.related.length > 0) {
      this.related = details.related;
    }
    this.views = details.views || this.views;
    this.syncWatchingViewsTimer();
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
    this.syncLivePortrait();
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

  /** 竖屏直播沉浸：直播 + 画面宽高比 <1 时自动进入抖音式全屏；每个视频仅自动进入一次。 */
  private syncLivePortrait(): void {
    const portrait = this.liveChat && this.videoAspectKnown && this.videoAspect > 0 &&
      this.videoAspect < 1 && !this.initialVideo.shorts && !this.params?.localPath;
    if (portrait !== this.livePortrait) {
      this.livePortrait = portrait;
    }
    if (this.livePortrait && !this.livePortraitPrompted && !this.fullscreen && !this.minimized &&
      !this.standby && !this.systemPip) {
      this.livePortraitPrompted = true;
      this.nativeFullscreen = true;
      this.setFullscreen(true);
    }
  }

  /** 竖屏直播沉浸模式下抖音式底部聊天入口是否显示（控件/菜单/面板让位）。 */
  private livePortraitBarActive(): boolean {
    return this.livePortrait && this.fullscreen && this.liveChat && !this.minimized &&
      !this.standby && !this.systemPip && !this.videoControlsVisible && !this.officialControls &&
      !this.usingDirectPlayer && !this.liveChatOpen && !this.commentsOpen && !this.playerError;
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
    return this.liveMessages.slice(this.livePortrait && this.fullscreen ? -6 : -3);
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

  /** 定期从隐藏 watch 页读取实时在线人数（15s 一次，零网络：DOM 文本由 YouTube 页面自行刷新）。 */
  private async refreshLiveViewers(): Promise<void> {
    const now = Date.now();
    if (this.liveViewersReadAt > 0 && now - this.liveViewersReadAt < 15000) {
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

  /** views 文案是否为“N人正在观看”并发徽标（热门普通视频，YouTube 以此替换总观看数）。 */
  private viewsWatchTextActive(): boolean {
    return /正在观看|正在觀看|watching/i.test(this.views);
  }

  private stopWatchingViewsTimer(): void {
    if (this.watchingViewsTimer >= 0) {
      clearTimeout(this.watchingViewsTimer);
      this.watchingViewsTimer = -1;
    }
    this.watchingViewsVideoId = '';
  }

  /** “正在观看”徽标在显时启动 30s 轮询（幂等）；直播/待机/换视频/回落为普通观看数时停。 */
  private syncWatchingViewsTimer(): void {
    const id = this.params?.id ?? '';
    const active = !this.liveChat && !this.standby && id.length > 0 && this.viewsWatchTextActive();
    if (!active) {
      this.stopWatchingViewsTimer();
      return;
    }
    if (this.watchingViewsVideoId !== id) {
      this.stopWatchingViewsTimer();
      this.watchingViewsVideoId = id;
      this.watchingViewsTimer = setTimeout(() => this.refreshWatchingViews(id), 30000);
    }
  }

  /** 重读隐藏 watch 页的观看数文案（页面自刷新 DOM，零网络）：并发数字随读跳动，回落自动换回普通观看数。 */
  private async refreshWatchingViews(videoId: string): Promise<void> {
    this.watchingViewsTimer = -1;
    if (!this.detailsReady || this.standby || this.liveChat || this.params?.id !== videoId) {
      return;
    }
    try {
      const raw = await this.detailsController.runJavaScript(readWatchViewsText());
      let text = raw;
      if (text.startsWith('"') && text.endsWith('"')) {
        try {
          text = JSON.parse(text) as string;
        } catch (_) {
          // 保留原始字符串。
        }
      }
      text = text.trim();
      if (text.length > 0 && this.params?.id === videoId) {
        this.views = text;
      }
    } catch (_) {
      // watch 页可能在导航/重载中，保持现有文案下轮再试。
    }
    if (this.params?.id === videoId && !this.standby && !this.liveChat && this.viewsWatchTextActive()) {
      this.watchingViewsTimer = setTimeout(() => this.refreshWatchingViews(videoId), 30000);
    } else {
      this.stopWatchingViewsTimer();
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
          this.commentFeedback = tr('部分评论翻译失败，可点评论旁的“翻译”重试。', this.uiLocale);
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
    const descSource = this.description.trim().replace(/\r\n/g, '\n');
    const titlePending = titleSource !== '' && titleSource !== this.titleTranslatedSource;
    const descPending = descSource !== '' && descSource !== this.descriptionTranslatedSource;
    if (this.titleTranslationBusy || (!titlePending && !descPending)) {
      return;
    }
    this.titleTranslationBusy = true;
    const target = googleLanguageOf(this.uiLocale);
    // 标题与简介分开翻译：简介走 translateLongText 按行拆分，
    // 超过引擎单条上限（4800 字符）或个别块被风控（429）时不再整块丢失。
    if (titlePending) {
      this.titleTranslatedSource = titleSource;
      translateCommentBatch([titleSource], target).then((translated: string[]) => {
        this.titleTranslationBusy = false;
        const value = translated.length > 0 ? translated[0].trim() : '';
        if (this.title.trim() === titleSource && value && value !== titleSource) {
          this.titleTranslation = value;
          this.titleShowOriginal = false;
        }
      }).catch(() => {
        this.titleTranslationBusy = false;
      });
    }
    if (descPending) {
      this.descriptionTranslatedSource = descSource;
      translateLongText(descSource, target).then((value: string) => {
        if (!titlePending) {
          this.titleTranslationBusy = false;
        }
        const normalized = value.trim();
        if (this.description.trim().replace(/\r\n/g, '\n') === descSource && normalized && normalized !== descSource) {
          this.descriptionTranslation = normalized;
          this.descriptionShowOriginal = false;
        }
      }).catch(() => {
        if (!titlePending) {
          this.titleTranslationBusy = false;
        }
      });
    }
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
        const cachedToken = cached.nextToken ?? '';
        if (cachedToken.length > 0) {
          if (parent) {
            this.nativeReplyTokens[parent.id] = cachedToken;
          } else {
            this.nativeCommentsNextToken = cachedToken;
          }
        }
        hilog.info(0x0, TAG, 'Read %{public}d cached %{public}s', cached.comments.length, parent ? 'replies' : 'comments');
      }
    } catch (_) {
      // Continue with a refresh from YouTube.
    }
    if (generation !== this.commentGeneration) {
      return;
    }
    if (await this.tryNativeCommentPage(parent)) {
      return;
    }
    if (generation !== this.commentGeneration) {
      return;
    }
    const target = Math.max(COMMENT_PAGE_SIZE, parent ? this.replies.length : this.comments.length);
    this.pollComments(id, target, generation, 0, parent);
  }

  /**
   * 去 web M1：原生 Innertube 评论分页优先。有 continuation token 时 POST /next
   * （首层用 commentsToken/下一页 token，回复用线程回复 token），结果按 id 合并去重、
   * 写 CommentCache；失败或无 token 返回 false，调用方回退 WebView 轮询。
   * M2：携带登录会话；每页合并 commentActions（点赞/回复参数）与 header 发评参数。
   */
  private async tryNativeCommentPage(parent?: WebComment, reset = false): Promise<boolean> {
    const id = this.params?.id || '';
    if (id.length === 0) {
      return false;
    }
    let token = '';
    if (parent) {
      token = this.nativeReplyTokens[parent.id] ?? '';
    } else {
      token = this.nativeCommentsNextToken || this.nativeCommentsToken;
    }
    if (token.length === 0) {
      return false;
    }
    const generation = this.commentGeneration;
    const hl = AppStorage.get<string>('contentLanguage') || '';
    const gl = AppStorage.get<string>('contentRegion') || '';
    try {
      const result = await fetchNativeCommentPage(token, hl, gl, this.nativeSession);
      if (generation !== this.commentGeneration) {
        return true;
      }
      if (!result) {
        hilog.warn(0x0, TAG, 'Native comment page empty; continuation rejected (token=%{public}s…)',
          token.substring(0, 16));
        return false;
      }
      const nextToken = result.page.nextToken ?? '';
      if (parent) {
        if (nextToken.length > 0) {
          this.nativeReplyTokens[parent.id] = nextToken;
        }
      } else {
        this.nativeCommentsNextToken = nextToken;
      }
      if (!parent && result.commentCount.length > 0) {
        this.commentCount = result.commentCount;
      }
      if (!parent && result.createCommentParams.length > 0) {
        this.nativeCreateParams = result.createCommentParams;
      }
      const actionIds = Object.keys(result.commentActions);
      for (const actionId of actionIds) {
        this.nativeWriteActions[actionId] = result.commentActions[actionId];
      }
      const fresh = parent
        ? result.page.comments.filter((comment: WebComment): boolean => comment.id !== parent.id)
        : result.page.comments;
      // 发评后重取（reset）：整体替换，新评论随第 1 页回到顶部可见区，
      // 避免被 mergeCommentList 追加到已加载列表末尾而不可见。
      const merged = reset ? fresh : this.mergeCommentList(parent ? this.replies : this.comments, fresh);
      const page: WatchCommentsPage = {
        comments: merged,
        hasMore: result.page.hasMore,
        nextToken: nextToken
      };
      this.showCommentPage(page, parent);
      this.commentCache?.write(id, parent?.id || '', page).catch(() => {});
      this.commentsBusy = false;
      hilog.info(0x0, TAG, 'Loaded %{public}d native %{public}s, more=%{public}s',
        merged.length, parent ? 'replies' : 'comments', result.page.hasMore ? 'yes' : 'no');
      return true;
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'Native comment page failed: %{public}s (parent=%{public}s)',
        err.message ?? `${err.code}`, parent ? 'yes' : 'no');
      return generation === this.commentGeneration ? false : true;
    }
  }

  /** 原生评论分页合并：按 id 去重，已有项以新数据更新（保留原位置），新项按序追加。 */
  private mergeCommentList(current: WebComment[], fresh: WebComment[]): WebComment[] {
    const byId = new Map<string, WebComment>();
    for (const comment of current) {
      byId.set(comment.id, comment);
    }
    for (const comment of fresh) {
      byId.set(comment.id, comment);
    }
    const merged: WebComment[] = [];
    for (const comment of byId.values()) {
      merged.push(comment);
    }
    return merged;
  }

  /** reset=true：发评后重取第 1 页整体替换列表（新评论回顶部可见区），否则按 id 合并去重。 */
  private loadCommentPage(target: number, reset = false): void {
    if (!this.commentsOpen || this.commentsBusy || !this.params?.id) {
      return;
    }
    this.commentsBusy = true;
    this.commentsRetry = false;
    const generation = this.commentGeneration;
    const parent = this.replyParent;
    this.tryNativeCommentPage(parent, reset).then(handled => {
      if (handled || generation !== this.commentGeneration) {
        return;
      }
      this.pollComments(this.params?.id || '', target, generation, 0, parent);
    });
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
      if (!parent && this.comments.length === 0 && generation === this.commentGeneration) {
        this.logCommentsDiag(id);
      }
      return;
    }
    this.commentTimer = setTimeout(() => this.pollComments(id, target, generation, attempt + 1, parent), 500);
  }

  /** 顶层评论区空结果放弃时抓一次页面现场写入日志，定位失败原因（页面未就绪/DOM 变更/未登录）。 */
  private async logCommentsDiag(id: string): Promise<void> {
    if (!this.detailsReady) {
      hilog.warn(0x0, TAG, 'Comments not loaded id=%{public}s · details page not ready', id);
      return;
    }
    try {
      const raw = await this.detailsController.runJavaScript(readCommentsDiag(id));
      const text = raw.startsWith('"') ? JSON.parse(raw) as string : raw;
      hilog.warn(0x0, TAG, 'Comments not loaded id=%{public}s diag=%{public}s', id,
        text.length > 0 ? text : '(page not on watch url)');
    } catch (_) {
      hilog.warn(0x0, TAG, 'Comments not loaded id=%{public}s diag eval failed', id);
    }
  }

  /**
   * M2：原生投票成功后的乐观更新——按 id 同步 comments/replies/replyParent 三处，
   * 换数组引用触发 ForEach（key 含 liked/disliked/likes）重建，无网络刷新。
   */
  private applyNativeVote(commentId: string, liked: boolean, disliked: boolean): void {
    const applyList = (list: WebComment[]): boolean => {
      let changed = false;
      for (const item of list) {
        if (item.id === commentId && (item.liked !== liked || item.disliked !== disliked)) {
          item.liked = liked;
          item.disliked = disliked;
          changed = true;
        }
      }
      return changed;
    };
    if (applyList(this.comments)) {
      this.comments = this.comments.slice();
    }
    if (applyList(this.replies)) {
      this.replies = this.replies.slice();
    }
    const parent = this.replyParent;
    if (parent && parent.id === commentId && (parent.liked !== liked || parent.disliked !== disliked)) {
      const updated: WebComment = {
        id: parent.id,
        avatar: parent.avatar,
        repliesLabel: parent.repliesLabel,
        liked: liked,
        disliked: disliked,
        author: parent.author,
        message: parent.message,
        date: parent.date,
        likes: parent.likes
      };
      this.replyParent = updated;
    }
  }

  /**
   * 评论点赞/点踩。M2：登录态且该评论有原生写参数时，原生 perform_comment_action
   * 直发 + 乐观更新（四态互斥切换）；否则回退 WebView DOM 点击（Web 兜底保留）。
   */
  private async reactToComment(comment: WebComment, action: string): Promise<void> {
    if (!this.params?.id || this.commentActionBusy) {
      return;
    }
    const generation = this.commentGeneration;
    const session = this.nativeSession;
    const nativeActions = this.nativeWriteActions[comment.id];
    if (session && nativeActions) {
      let actionParam = '';
      let nextLiked = comment.liked;
      let nextDisliked = comment.disliked;
      if (action === 'like') {
        if (comment.liked) {
          actionParam = nativeActions.unlike;
          nextLiked = false;
        } else {
          actionParam = nativeActions.like;
          nextLiked = true;
          nextDisliked = false;
        }
      } else {
        if (comment.disliked) {
          actionParam = nativeActions.undislike;
          nextDisliked = false;
        } else {
          actionParam = nativeActions.dislike;
          nextDisliked = true;
          nextLiked = false;
        }
      }
      if (actionParam.length > 0) {
        this.commentActionBusy = true;
        this.commentFeedback = '';
        try {
          const hl = AppStorage.get<string>('contentLanguage') || '';
          const gl = AppStorage.get<string>('contentRegion') || '';
          const ok = await nativePerformCommentAction(session, actionParam, hl, gl);
          if (generation === this.commentGeneration) {
            if (ok) {
              this.applyNativeVote(comment.id, nextLiked, nextDisliked);
            } else {
              this.commentFeedback = tr('暂时无法操作这条评论', this.uiLocale);
            }
          }
        } finally {
          this.commentActionBusy = false;
        }
        return;
      }
    }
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

  /**
   * 发表回复。M2：登录态且目标评论有原生回复参数（replyCommand 下发的
   * createReplyParams）时原生 create_comment_reply 直发；否则回退 WebView
   * simplebox 代发（Web 兜底保留）。
   */
  private async submitReply(): Promise<void> {
    const recipient = this.replyDraftTo;
    const message = this.replyDraft.trim();
    if (!recipient || !message || this.commentActionBusy || !this.params?.id) {
      return;
    }
    const generation = this.commentGeneration;
    const session = this.nativeSession;
    const nativeActions = this.nativeWriteActions[recipient.id];
    if (session && nativeActions && nativeActions.replyParams.length > 0) {
      this.commentActionBusy = true;
      let nativeDone = false;
      try {
        const hl = AppStorage.get<string>('contentLanguage') || '';
        const gl = AppStorage.get<string>('contentRegion') || '';
        const ok = await nativeCreateCommentReply(session, nativeActions.replyParams, message, hl, gl);
        if (generation !== this.commentGeneration) {
          return;
        }
        if (ok) {
          this.cancelReply();
          this.commentFeedback = tr('已提交', this.uiLocale);
          this.loadCommentPage(Math.max(COMMENT_PAGE_SIZE, this.replies.length));
          nativeDone = true;
        }
      } finally {
        this.commentActionBusy = false;
      }
      if (nativeDone) {
        return;
      }
    }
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

  /**
   * 评论区顶层"发表评论"。M2：登录态且有评论 header 下发的 createCommentParams 时
   * 原生 create_comment 直发（成功后回评论首页重取）；否则回退隐藏 watch 页的
   * simplebox 编辑器代发（Web 兜底保留）。
   */
  private async submitComment(): Promise<void> {
    const message = this.commentDraft.trim();
    if (!message || this.commentActionBusy || !this.params?.id) {
      return;
    }
    const generation = this.commentGeneration;
    const session = this.nativeSession;
    if (session && this.nativeCreateParams.length > 0) {
      this.commentActionBusy = true;
      let nativeDone = false;
      try {
        const hl = AppStorage.get<string>('contentLanguage') || '';
        const gl = AppStorage.get<string>('contentRegion') || '';
        const ok = await nativeCreateComment(session, this.nativeCreateParams, message, hl, gl);
        if (generation !== this.commentGeneration) {
          return;
        }
        if (ok) {
          this.cancelComment();
          this.commentFeedback = tr('已提交', this.uiLocale);
          if (!this.replyParent) {
            this.nativeCommentsNextToken = '';
          }
          this.loadCommentPage(COMMENT_PAGE_SIZE, true);
          nativeDone = true;
        }
      } finally {
        this.commentActionBusy = false;
      }
      if (nativeDone) {
        return;
      }
    }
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
        this.loadCommentPage(COMMENT_PAGE_SIZE, true);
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
    if (this.initialVideo.shorts) {
      // 批4：Shorts 的 /watch 被 302 到 /shorts，无 watch DOM 可按压，
      // 点赞/点踩走原生 /like/*（参数来自原生 /next）。
      await this.interactShortsNative(action);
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
        this.feedback = tr('登录后可以', this.uiLocale) + label + tr('。', this.uiLocale);
      } else if (result === '"sent"' || result === 'sent') {
        const previous = this.interactionState(action);
        // 批3：确认轮询 350ms×4 → 至多 10 次（~3.5s+eval 开销），
        // 详情页未就绪的空读计入诊断日志。
        let polls = 0;
        let notReadyReads = 0;
        let confirmed = false;
        for (let attempt = 0; attempt < 10; attempt++) {
          await new Promise<void>(resolve => { setTimeout(resolve, 350); });
          const updated = decodeWatchDetails(
            await this.detailsController.runJavaScript(readWatchDetails(this.params.id)));
          polls++;
          if (updated) {
            this.showDetails(updated);
            if (this.interactionState(action) !== previous) {
              confirmed = true;
              break;
            }
          } else {
            notReadyReads++;
          }
        }
        if (!confirmed) {
          hilog.warn(0x0, TAG, 'Interaction unconfirmed action=%{public}s polls=%{public}d notReady=%{public}d',
            action, polls, notReadyReads);
          this.feedback = tr('暂未确认', this.uiLocale) + label + tr('状态。', this.uiLocale);
        }
      } else {
        this.feedback = tr('暂时无法处理', this.uiLocale) + label + tr('。', this.uiLocale);
      }
    } catch (_) {
      this.feedback = tr('暂时无法处理', this.uiLocale) + label + tr('。', this.uiLocale);
    } finally {
      this.likeBusy = false;
    }
  }

  /** 批4：Shorts 点赞/点踩原生路径——/like/* + /next 下发参数；成功后本地翻转计数。 */
  private async interactShortsNative(action: string): Promise<void> {
    const params = this.nativeLikeParams;
    const isDislike = action === 'dislike';
    const label = isDislike ? tr('点踩', this.uiLocale) : tr('点赞', this.uiLocale);
    if (!params) {
      this.feedback = tr('正在连接，请稍后再试。', this.uiLocale);
      return;
    }
    let command: 'like' | 'dislike' | 'removelike' = 'like';
    let endpoint = '';
    if (isDislike) {
      command = this.disliked ? 'removelike' : 'dislike';
      endpoint = this.disliked ? params.removeDislike : params.dislike;
    } else {
      command = this.liked ? 'removelike' : 'like';
      endpoint = this.liked ? params.removeLike : params.like;
    }
    if (endpoint.length === 0) {
      this.feedback = tr('正在连接，请稍后再试。', this.uiLocale);
      return;
    }
    this.feedback = '';
    this.likeBusy = true;
    try {
      const status = await performNativeVideoLike(command, endpoint,
        AppStorage.get<string>('contentLanguage') || '',
        AppStorage.get<string>('contentRegion') || '', this.nativeSession);
      if (status === 200) {
        if (isDislike) {
          this.disliked = !this.disliked;
        } else {
          this.liked = !this.liked;
          this.likes = this.adjustShortsLikeLabel(this.liked);
        }
        hilog.info(0x0, TAG, 'Shorts native %{public}s ok id=%{public}s', command, this.params?.id ?? '');
        return;
      }
      if (status === 400 || status === 401 || status === 403) {
        this.feedback = tr('登录后可以', this.uiLocale) + label + tr('。', this.uiLocale);
      } else {
        this.feedback = tr('暂时无法处理', this.uiLocale) + label + tr('。', this.uiLocale);
      }
      hilog.warn(0x0, TAG, 'Shorts native %{public}s fail status=%{public}d', command, status);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'Shorts native like error: %{public}s', err.message ?? String(error));
      this.feedback = tr('暂时无法处理', this.uiLocale) + label + tr('。', this.uiLocale);
    } finally {
      this.likeBusy = false;
    }
  }

  /** 批4：Shorts 点赞数标签本地 ±1（数字标签直接改，其余保持原样）。 */
  private adjustShortsLikeLabel(likedNow: boolean): string {
    const current = this.likes || this.shortsCounts?.likes || '';
    const match = current.match(/^[0-9]{1,7}$/);
    if (!match) {
      return this.likes;
    }
    const value = Number(current) + (likedNow ? 1 : -1);
    if (value < 0) {
      return this.likes;
    }
    return value.toString();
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
          this.feedback = tr('登录后可以', this.uiLocale) + label + tr('。', this.uiLocale);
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
        this.feedback = tr('暂时无法处理', this.uiLocale) + label + tr('。', this.uiLocale);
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
      this.feedback = tr('暂时无法处理', this.uiLocale) + label + tr('。', this.uiLocale);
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
        title: this.title || tr('视频', this.uiLocale)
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
    this.onOpenRelated({ id: video.id, title: video.title, kids: false, views: video.stats });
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
    // shorts 一律从头重播（对齐 YouTube 官方行为）：不再从记录位置续播，
    // 避免播完的 short 从片尾"续播"立刻再跳走、看一半的停在中间。
    let start = 0;
    if (id && !this.initialVideo.shorts && AppStorage.get<boolean>('resumeEnabled') !== false) {
      start = await this.progressStore?.read(id).catch(() => 0) ?? 0;
    }
    // standby 预热 shorts 不再等 shortsStreamHold 握手清除即开页（v2.1.2 提速）：
    // 页面加载与种子捕获同当前实例下载并行（种子到手即暂停页内播放器，页面
    // 阶段流量有界），只有 session 大流量下载由 pumpMediaSession 的握手门串行。
    // 旧版整链串行（等下载完才开页），晋升时预热常未就绪 → 黑屏等出画。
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

  /** SABR 族会话（SABR 网络 / shorts 缓存重放）：app 自主取流、可跳过 web 轮询。
   *  MSE 捕获会话不属于此族——web 播放器仍是数据源与规格来源。 */
  private sabrLike(): StreamSession | undefined {
    const session = this.mediaSession;
    return session instanceof SabrStreamSession || session instanceof ShortsReplaySession ? session : undefined;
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
    this.durationTrusted = this.duration > 0;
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
    // 切视频：旧种子的 UMP 会话不再可用，原生下载上下文一并作废。
    this.resetSabrDownloadContext();
    this.webRecoveryUntil = 0;
    this.playbackStarted = false;
    this.requestedStart = start;
    this.requestedAutoplay = autoplay;
    this.restartingAudioForSeek = keepAudio;
    this.foregroundHandoffAt = 0;
    this.nextStarted = false;
    if (id !== this.livePortraitVideoId) {
      this.livePortraitVideoId = id;
      this.livePortraitPrompted = false;
      this.livePortrait = false;
    }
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
      this.durationTrusted = false;
    }
    this.dragging = false;
    this.pendingSeekUntil = 0;
    this.playerError = '';
    this.usingDirectPlayer = false;
    this.usingFragments = false;
    this.nativeEarlyStarted = false;
    this.sourceIdled = false;
    this.webTakeoverKept = false;
    if (this.metricsOpenedOnce) {
      this.metricsOpenAt = Date.now();
    }
    this.metricsOpenedOnce = true;
    this.metricsWebPlayAt = 0;
    this.metricsSeedAt = 0;
    this.metricsRelayAt = 0;
    this.metricsMpvAt = 0;
    this.metricsFrameAt = 0;
    this.metricsLogged = false;
    this.relaySegmentsSeen = -1;
    this.pendingFragments = undefined;
    this.sabrFailed = false;
    this.sabrStarting = false;
    this.sabrSynthFailed = false;
    this.sabrRetryCount = 0;
    this.sabrRetryAt = 0;
    this.sabrSynthTriedUrls.clear();
    this.sabrHoldUntil = Date.now() + 60000;
    this.autoQualityUpgraded = false;
    this.autoQualityStableAt = 0;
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
      hilog.warn(0x0, TAG, 'Player load retries exhausted (%{public}d/%{public}d): %{public}s',
        this.playerLoadRetries, maxRetries, finalError);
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

  // 启动链路打点汇总：attach/web/seed/relay/mpv/frame 各段耗时相对 openLink，
  // -1=未发生（如种子走磁盘重放时 seed=0）。脏/净 IP、贴片、种子归属等差异
  // 都会体现在分段耗时里，用于秒播调优的前后量化对比。
  private logStartupMetrics(kind: string): void {
    if (this.metricsLogged || this.metricsOpenAt === 0) {
      return;
    }
    this.metricsLogged = true;
    const sinceOpen = (at: number): number => at >= this.metricsOpenAt ? at - this.metricsOpenAt : -1;
    const totalMs = sinceOpen(this.metricsFrameAt);
    hilog.info(0x0, 'StartupMetrics',
      'id=%{public}s kind=%{public}s attach=%{public}d web=%{public}d seed=%{public}d relay=%{public}d mpv=%{public}d frame=%{public}d total=%{public}d',
      this.params?.id ?? '', kind,
      sinceOpen(this.metricsAttachAt), sinceOpen(this.metricsWebPlayAt), sinceOpen(this.metricsSeedAt),
      sinceOpen(this.metricsRelayAt), sinceOpen(this.metricsMpvAt), totalMs, totalMs);
  }

  // 原生接管启动期（首帧未出）用 250ms 轮询加速种子/放行链路响应；首帧后
  // 回归 500ms 常规心跳。墙钟敏感的阈值（贴片判定 4s 门、20s 放弃预算）已
  // 改按时间计算，轮询提速不压缩脏 IP 下的回退预算。
  private playerPollIntervalMs(): number {
    return this.metricsFrameAt > 0 ? 500 : 250;
  }

  // 放行 mpv 的动态窗口：与 FragmentPlaylist.startupWindowSeconds 联动，由实际
  // 分片粒度推导，替代固定 12 秒。standby 预取沿用 6 秒；非 native 路径保持 12。
  private startupWindowThreshold(): number {
    if (this.standby) {
      return 6;
    }
    if (this.relay && this.usesNativePlayback()) {
      // 放行窗口 preroll：首开 1s / 切画质 6s（首开原 2：SABR 首段常 8-10s，
      // preroll 2 时阈值 target+2=9 往往比首段大零点几秒，白等一个泵周期才
      // 放行；降为 1 后首段即满足阈值，VOD 出画省 ~0.8s。不变量
      // ahead = window - preroll ≥ target 仍成立。慢网起播卡顿时回退 2。
      return this.relay.startupWindowSeconds(this.previousQuality !== undefined ? 6 : 1);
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
      this.relayTimelineBase = this.relay.beginNear(this.requestedStart, true, this.previousQuality !== undefined ? 6 : 1);
      this.clampStartToRelayData();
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
    let audioDelaySec: number | undefined = undefined;
    const sessionSpec = this.sabrLike();
    if (sessionSpec) {
      const h = sessionSpec.getVideoHeight();
      const isHdr = sessionSpec.isVideoHdr();
      skipLoopFilter = h >= 1440 || sessionSpec.getVideoFps() >= 50;
      const codec = sessionSpec.getVideoCodec();
      const isSoftDecode = codec.length > 0 &&
        !isCodecHwSupported(codec, this.sabrHwAvc, this.sabrHwVp9, this.sabrHwAv1);
      // 分档路由（Mate 70 Pro+ 实测结论）：
      // - ≤1080p SDR 软解（NV12 仅 3.1MB/帧）：走 vo=ohos-direct 零 GPU 直出；
      // - ≥1440p 或 HDR（如 4K60 P010）：走 vo=gpu-next（Vulkan 10-bit HEBC 压缩 + 100% HWC 1600nit 直通，
      //   免去 25MB/帧 CPU 打包开销与线性 4K P010 旋转导致的 RenderService GPU 回退）。
      preferDirectVo = isSoftDecode && !isHdr && h > 0 && h <= 1080;
      const lead = sessionSpec.getWebmVideoLeadSec();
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
      shaderCacheDir, skipLoopFilter, preferDirectVo, audioDelaySec);
    hilog.info(0x0, 'PlayerRelay', 'Starting libmpv directly at %{public}d ms, source starts at %{public}d ms%{public}s',
      Math.round(this.requestedStart * 1000), Math.round(this.relayTimelineBase * 1000),
      startPaused ? ' (early paused start)' : '');
    this.nativeControl = native;
    if (this.metricsMpvAt === 0) {
      this.metricsMpvAt = Date.now();
    }
    if (this.rate !== 1) {
      native.setRate(this.rate);
    }
    this.nativeStartAt = Date.now();
    this.nativeProgressAt = this.nativeStartAt;
    this.lastNativeProgress = this.relayTimelineBase;
    native.setStartHandler(() => {
      if (generation === this.generation && this.nativeControl === native) {
        if (this.previousQuality !== undefined && !this.sabrLike() &&
          Math.abs(native.currentTime() - this.requestedStart) > 10) {
          this.restorePreviousQuality();
          return;
        }
        this.restartingAudioForSeek = false;
        this.nativeVisible = true;
        this.metricsFrameAt = Date.now();
        this.logStartupMetrics(this.standby ? 'standby' : 'live');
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

  // 直播 MSE：捕获流从直播沿开始，首个分片晚于页面接管位置（r15 实证晚 7.4s）。
  // mpv 起播位置若停留在数据起点之前，会在无数据区间以 1x 空转爬行直至第一帧
  //（release 后 7s 黑屏）。将起播位置钳制到首个可用数据点，第一帧随释放即出。
  // VOD 下 beginNear 返回的分片边界 ≤ 请求位置，本钳制天然不触发。
  private clampStartToRelayData(): void {
    if (this.relayTimelineBase > this.requestedStart) {
      this.requestedStart = this.relayTimelineBase;
    }
    // 直播 down-clamp：页面 MSE 追加滞后时 requestedStart 可能超出中继已有
    // 数据末端（hilog-r29 RA 路实测超 1.77s），mpv 启动 seek 落在数据之外
    // 永远无法完成 → 时钟冻结 → demand 判定 no-op → 断供 16s 看门狗回滚。
    // 有聊天室（MSE-probe）直播把起播位置钳回数据末端内 1s：最多回退数秒起
    // 播，远好于冻结回滚。VOD 需要精确续播、SABR 直播数据原生持续增长
    //（seek 超界会自愈），均不做 down-clamp。
    if (!this.liveChat || !this.relay) {
      return;
    }
    const dataEnd = this.relay.timelineEnd() - 1;
    if (dataEnd > this.relayTimelineBase && this.requestedStart > dataEnd) {
      hilog.info(0x0, 'PlayerRelay', 'Clamping live start %{public}d ms back to relay data end %{public}d ms',
        Math.round(this.requestedStart * 1000), Math.round(dataEnd * 1000));
      this.requestedStart = dataEnd;
    }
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
      this.previousQuality !== undefined ? 6 : 1);
    this.clampStartToRelayData();
    // 窗口已满（SABR 首段 ≥ 阈值）时免暂停直接起播：省掉暂停预热→下个节拍
    // 轮询放行的整段等待；未满仍走暂停提前实例 + releaseEarlyNative 复查放行
    //（nativeEarlyStarted 仅在暂停实例上置位，直启实例由常规 16s 看门狗兜底）。
    const startPaused = !this.relay.hasStartupWindow(this.startupWindowThreshold());
    if (!this.startSurfacePlayback(generation, startPaused)) {
      return;
    }
    this.usingFragments = true;
    this.nativeEarlyStarted = startPaused;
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

  // 直播时间线大跳变（>8s 内容空洞）原生重建：对齐只能修正中继合成时间线，
  // 无法改写分片内部 tfdt PTS；跨空洞的 libmpv 实例在空洞边界必触发 audio
  // timestamp reset 永久冻结（hilog-r30 CTITV 切 480p：seg0/seg1 各自音视
  // 频连续但相隔 10s，提前实例放行 15ms 后吃到跳变段，冻结到 16s 看门狗回
  // 滚；同日志館長直播 ≤3.2s 跳变全部被容忍）。丢弃跨空洞实例并铰掉空洞前
  // 分片（beginNear 会保留 1 个 preroll 前置分片，纯靠它无法剔除空洞前数
  // 据），pumpTakeoverTail 下个节拍按抬升后的起点重新提前拉起，mpv 拿到纯
  // 空洞后播放列表，偏移归零即可正常出图。
  private restartNativeAfterTimelineJump(generation: number, mediaStart: number): void {
    if (generation !== this.generation || !this.relay) {
      return;
    }
    const native = this.nativeMpv();
    // 已放行且用户主动暂停的实例不重建（不打断用户暂停），冻结场景由常规
    // 看门狗/回滚链路兜底。
    if (native && !this.nativeEarlyStarted && this.isPaused) {
      return;
    }
    if (this.requestedStart < mediaStart) {
      this.requestedStart = mediaStart;
    }
    const trimmed = this.relay.trimBefore(mediaStart);
    if (!native) {
      // 尚无原生实例（standby/表面未就绪）：仅抬升起点并铰掉空洞前分片，
      // 后续提前拉起自然落在空洞后时间线上。
      hilog.warn(0x0, 'PlayerRelay',
        'Live timeline jump to %{public}d ms (no native instance); trimmed %{public}d pre-hole fragment(s)',
        Math.round(mediaStart * 1000), trimmed);
      return;
    }
    this.nativeControl = undefined;
    this.nativeEarlyStarted = false;
    this.usingFragments = false;
    native.release();
    hilog.warn(0x0, 'PlayerRelay',
      'Live timeline jump to %{public}d ms; rebuilding native playback, trimmed %{public}d pre-hole fragment(s)',
      Math.round(mediaStart * 1000), trimmed);
  }

  private failNativePlayback(transientAd = false): void {
    // 不可跳贴片（transientAd）是重载抽签的瞬态失败，与所选画质无关：
    // 走画质回滚会把"这次重载撞上广告"误判成"所选画质不可用"（v2.1.1
    // 实测直播切 720p60 被 8s 内广告回滚，用户侧表现为直播永远无法切
    // 分辨率）。保留所选画质继续静默重载。
    if (!transientAd && this.restorePreviousQuality()) {
      return;
    }
    if (this.playerRetryTimer >= 0) {
      return;
    }
    const id = this.params?.id || '';
    if (id && !this.params?.localPath && this.nativeLoadRetries < 2) {
      // 静默整链重载（0.6s/1.2s 退避），预算 2 次；全部失败才显示错误。
      this.nativeLoadRetries++;
      const wait = 600 * this.nativeLoadRetries;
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

  // 不可跳贴片判定：贴片已持续 >6s 且从未出现过「跳过」按钮（fragment-probe
  // 经 READ_PLAYER 信封上报 '<贴片已持续ms>,<是否见过跳过按钮>,<贴片总长ms>'）。
  // 可跳贴片会在 ~5s 出现按钮（skipSeen=1）不触发；预算用尽后退回常规 21s 超
  // 时路径。elapsed<4s 门控：openLink 后前几秒导航尚未提交，READ_PLAYER 读到
  // 的是旧页面的 __appAdInfo 残留（silent reload 后 ~9s 的旧值），会在重载后
  // 的第一次 poll 立即再触发不可跳判定、白烧一次重载预算。合法检测最早发生在
  // 贴片播满 7s 之后，故 openLink 起 4s 内一律放行通过。贴片临近自然结束（剩
  // 余 ≤3s）时等它播完走正片接管（~4s）比静默重载（1.2s 退避 + 整页重载
  // ~6-7s）更快；总长缺失或不可信（SSAI 拼流/直播 duration 非有限）时维持
  // 原 7s 判定。v1.0.11 实测：9.4s 不可跳贴片在 7s 阈值触发重载，1.8s 后贴片
  // 自然结束。（阈值按墙钟而非 poll 计数：M3 批1 启动期轮询提速到 250ms 后，
  // 计数与时间解耦。）
  private unskippableAdBlocksStartup(sample: PlayerState | undefined, elapsedMs: number): boolean {
    if (elapsedMs < 4000 || !sample?.adInfo || this.nativeLoadRetries >= 2) {
      return false;
    }
    const parts = sample.adInfo.split(',');
    const showingMs = Number(parts[0]);
    const skipSeen = Number(parts[1]);
    const durationMs = Number(parts[2]);
    // 「跳过」按钮最早 5s 出现（adSkipTimer 轮询 ~1s），6s 仍未见即可判不可跳，
    // 较 7s 早 1s 触发整链重载；skippable 在 5s 已被 adSkipTimer 点掉不会走到这。
    if (!Number.isFinite(showingMs) || showingMs < 6000 || skipSeen !== 0) {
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
    // 已到片尾：SABR eot 永不到达（UMP 恒 eot=0）导致 relay 未 finish 时，
    // 冻结满看门狗窗口也按完成推进，而不是重开同一视频。
    if (time + 0.85 >= this.duration) {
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
    this.releaseShortsStreamHold();
    const session = this.mediaSession;
    this.mediaSession = undefined;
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
          'JSON.stringify(window.appRollingProbe?.next(' + duration + ',' + (this.liveChat ? 'true' : 'false') + ') ?? [])');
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
            const staleSession = this.mediaSession;
            this.mediaSession = undefined;
            staleSession?.close();
            const staleRelay = this.relay;
            this.relay = undefined;
            staleRelay?.close();
            hilog.warn(0x0, 'PlayerRelay', 'Discarded orphaned early libmpv before re-init');
          }
          hilog.info(0x0, 'PlayerRelay', 'Opening stream for initialization bytes=%{public}d', size);
          const context = this.getUIContext().getHostContext();
          const session = new MseCaptureSession(this.usesNativePlayback() ? context?.cacheDir : undefined);
          this.mediaSession = session;
          try {
            await session.start(bytes, Number(packet[5]) || 0);
          } catch (error) {
            session.close();
            if (this.mediaSession === session) {
              this.mediaSession = undefined;
            }
            throw new Error(String(error));
          }
          if (generation !== this.generation) {
            session.close();
            return;
          }
          this.relay = session.relay;
          this.relayUrl = session.relayUrl;
          hilog.info(0x0, 'PlayerRelay', 'Loopback stream opened');
        } else {
          // 直播跳变对齐：媒体包携带真实时间线起点（packet[5]），若 init 发布
          // 时的时间线落后于真实内容（跳变先于 init 或 init 早于跳变发布），
          // 先把中继合成时间线抬到真实位置再 append，避免 mpv 启动 seek 超出
          // 可用数据（hilog-r29 两路直播切画质均卡死在启动 seek）。列表非空时
          // 仅容忍 ≤8s 抬升（mpv 可跨小 PTS 跳变）；>8s 的内容空洞（mpv 必触
          // 发 audio timestamp reset 永久冻结，hilog-r30 CTITV 切 480p 实测）
          // 由 restartNativeAfterTimelineJump 重建原生实例。
          const mediaStart = Number(packet[5]) || 0;
          if (mediaStart > 0) {
            const jump = this.relay ? this.relay.alignTimeline(mediaStart) : 0;
            if (jump > 8 && this.liveChat && generation === this.generation) {
              this.restartNativeAfterTimelineJump(generation, mediaStart);
            }
          }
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
          const diagReply = await this.controller.runJavaScript(
            'JSON.stringify(window.appRollingProbe?.diag?.() ?? null)').catch(() => '');
          const diagBody = diagReply.startsWith('"') ? JSON.parse(diagReply) as string : diagReply;
          if (generation === this.generation && diagBody && diagBody !== 'null') {
            hilog.warn(0x0, 'PlayerRelay', 'Rolling probe diag %{public}s', diagBody);
          }
        }
      }
      if (generation !== this.generation || !this.relay) {
        return;
      }
      await this.pumpTakeoverTail(generation);
      const native = this.nativeControl;
      const mode = AppStorage.get<string>('mseSource');
      if (generation === this.generation && this.usingFragments &&
        (mode === 'rolling' ? (native?.shouldPlay() || (this.usingFragments && !!this.relay)) : native?.isPlaying()) &&
        (mode === 'rolling' ? (this.nativeVisible || (this.usingFragments && !!this.relay &&
          (!native?.shouldPlay() || this.liveChat))) :
          AppStorage.get<boolean>('deferredRelay') !== true || this.inBackground)) {
        await this.controller.runJavaScript('window.appRollingProbe?.requestMore(' + (native?.currentTime() ?? 0) +
          ',' + duration + ',' + (this.liveChat ? 'true' : 'false') + ')');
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
    // shorts 专属重试：常规视频 SABR 失败回落 JS 探针仍可播放，而 /shorts 页
    // 无 videoLinkPlayer 探针兜底，失败即该视频永远无法播放。空 UMP 响应
    // （种子不匹配被服务端空答）、种子/格式集迟迟不出现、会话被中止等均为
    // 瞬态故障（实测 at4P03NMeXA 第 3 次会话尝试即成功），按退避有界重试。
    if (this.sabrFailed) {
      if (!this.initialVideo.shorts || this.sabrRetryCount >= 3 || Date.now() < this.sabrRetryAt) {
        return;
      }
      this.sabrRetryCount++;
      this.sabrFailed = false;
      // 合成已试败只对本轮 attempt 生效；新一轮捕获可能有可合成的新 cont。
      this.sabrSynthFailed = false;
      hilog.info(0x0, TAG, 'SABR bounded retry #%{public}d for shorts after failure', this.sabrRetryCount);
    }
    // 预热种子命中：种子已在手（Index 隐藏页提前捕获），跳过页内播放器起播门控，
    // startSabrSession 直接消费；未命中保持原门控（等页内起播再取种子）。
    const prewarmReady = this.peekPrewarmSeedReady(this.params?.id ?? '');
    if (this.mediaSession || this.sabrStarting || this.relay || this.usingFragments ||
      this.inBackground || (this.standby && !this.initialVideo.shorts) || this.officialControls || this.params?.localPath ||
      (this.standby && this.shortWasCurrent) ||
      !this.nativeSurfaceId || AppStorage.get<string>('mseSource') !== 'rolling' ||
      (!shortsLoose && !prewarmReady && (!sample || sample.state !== 1 || sample.seconds < 0.3 || !!sample.adInfo))) {
      return;
    }
    this.sabrStarting = true;
    this.startSabrSession(generation).catch(() => {});
  }

  /** shorts 原生会话挂磁盘缓存写入器：mp4/muxed 路径发布分片写透，完整收尾后可本地重放。 */
  private attachShortsCacheWriter(session: SabrStreamSession, spec: SabrVideoSpec): void {
    if (!this.initialVideo.shorts || !this.params?.id || spec.container === 'webm') {
      return;
    }
    const cacheDir = this.getUIContext().getHostContext()?.cacheDir;
    if (!cacheDir) {
      return;
    }
    session.cacheWriter = ShortsMediaCacheWriter.open(cacheDir, this.params.id,
      spec.height, spec.fps ?? 0, spec.codec, spec.hdr === true);
  }

  private async startSabrSession(generation: number): Promise<void> {
    try {
      // 命中已播 shorts 磁盘缓存：跳过种子捕获与 SABR 网络，直接本地重建中继秒开。
      const hostCtx = this.getUIContext().getHostContext();
      if (this.initialVideo.shorts && this.params?.id && this.usesNativePlayback() && hostCtx?.cacheDir) {
        const replay = await ShortsReplaySession.open(hostCtx.cacheDir, this.params.id);
        if (generation !== this.generation) {
          replay?.close();
          return;
        }
        if (replay && await replay.start()) {
          this.mediaSession = replay;
          this.relay = replay.relay;
          this.relayUrl = replay.relayUrl;
          this.audioRelayUrl = replay.audioRelayUrl;
          this.metricsRelayAt = Date.now();
          hilog.info(0x0, TAG, 'SABR cache replay active relay=%{public}s', this.relayUrl);
          const replayDuration = replay.durationSec();
          if (replayDuration > 0 && this.duration <= 0) {
            // replay 播放列表已 ENDLIST，meta 时长即全片时长（可信）。
            this.duration = replayDuration;
            this.durationTrusted = true;
          }
          // 本地重放已接管：暂停页内播放器，防 /shorts 页 <video> 另起一路流。
          this.pauseShortsPagePlayer();
          return;
        }
        replay?.close();
      }
      // hook 常开捕获（__appDlUmpCapture 默认置位）：等待页内播放器的 SABR POST 种子，
      // 由 captureSabrSeed 做归属判定（详见其注释）。v6 两处收紧：
      // ①就绪门：页内格式集仍是上一视频（sabrVideoFormatsId != want）时一切判定暂停，
      //   防止快速切换视频时误收上一视频的残留空种子（实测 no_video_selected 主因）；
      // ②未归属种子起播失败不再做同种子 AVC 重试（种子不对换 itag 也没用），
      //   改为再捕获一次更好的种子重试——此时同会话的带格式 POST 通常已出现，
      //   可 via=ladder 直接命中；仍败则 MSE 探针兜底。
      const wantId = this.params?.id ?? '';
      // 会话归属裁决（键=UMP URL 的 id= 参数），跨捕获尝试复用：
      // 1=确属当前视频，-1=外来会话（有证据不命中）。
      const sessionVerdict: Map<string, number> = new Map<string, number>();
      // 首页预热种子优先：Index 隐藏 WebView 在刷到卡片时已捕获该视频的 SABR init
      // POST（cas）。命中时连同 UA/时长/格式梯子一并交接，直接采用，省掉本页
      // 播放器起播→UMP 的 3.4-4s 种子窗；未命中/过期/解码失败回落原捕获路径。
      const prewarmHit = this.consumePrewarmSeed(wantId);
      let wvUa = prewarmHit?.ua ?? '';
      if (wvUa.length === 0) {
        try {
          const uaReply = await Promise.race([
            this.controller.runJavaScript('navigator.userAgent'),
            new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
              setTimeout(() => {
                reject(new Error('eval timeout'));
              }, 6000);
            })
          ]).catch(() => '');
          wvUa = (uaReply.startsWith('"') ? JSON.parse(uaReply) as string : uaReply).trim();
        } catch (_) {
          wvUa = '';
        }
      }
      if (prewarmHit !== undefined) {
        if (prewarmHit.durMs > 0 && this.duration <= 0) {
          this.duration = prewarmHit.durMs / 1000;
          this.durationTrusted = true;
        }
        hilog.info(0x0, TAG, 'SABR prewarm hit want=%{public}s ageMs=%{public}d durMs=%{public}d uaLen=%{public}d',
          wantId, Date.now() - prewarmHit.at, prewarmHit.durMs, wvUa.length);
      }
      const context = this.getUIContext().getHostContext();
      this.ensureHwCapsProbed();
      let sabrStarted = false;
      let sabrSessionFailed = false;
      if (this.standby && this.initialVideo.shorts && !this.params?.localPath) {
        // v2.1.3 捕获加速（boost）：不再串行等当前实例整片下载完成（旧 30s 捕获门
        // 是快速连滑转圈的根因——「A 全片 → B 捕获 → B 全片」的串行链在 8-12s
        // 一次的滑速下永远追不上）。改为发布短窗让渡请求（shortsCaptureBoost=
        // wantId|expiryMs）：当前实例 pump 分支见 boost 且自身缓冲充足（整片完成
        // 或 ≥15s 窗口）时 suspendDownload 让出带宽，捕获立即并行推进；缓冲不足
        // 则不让，捕获仍与当前下载并行慢速推进（不再阻塞等待）。
        const gateHold = AppStorage.get<string>('shortsStreamHold') ?? '';
        if (gateHold.length > 0 && gateHold !== wantId) {
          AppStorage.setOrCreate<string>('shortsCaptureBoost', wantId + '|' + String(Date.now() + 8000));
          hilog.info(0x0, TAG, 'SABR capture boost requested want=%{public}s hold=%{public}s',
            wantId, gateHold);
        }
      }
      // 预热种子只在首轮尝试使用；起播失败回落第二轮的本页捕获（captureSabrSeed）。
      let prewarmPick: SabrSeedPick | undefined = prewarmHit?.pick;
      for (let attempt = 0; attempt < 2 && generation === this.generation && !sabrStarted; attempt++) {
        let pick: SabrSeedPick | undefined = prewarmPick;
        prewarmPick = undefined;
        if (pick === undefined) {
          pick = await this.captureSabrSeed(generation, wantId, sessionVerdict,
            attempt === 0 ? 20000 : 8000, attempt === 0 ? 3000 : 2500);
        }
        if (generation !== this.generation) {
          return;
        }
        if (pick === undefined) {
          hilog.warn(0x0, TAG, attempt === 0
            ? 'SABR seed not captured (deadline/live skip); falling back to MSE probe'
            : 'SABR seed recapture failed; falling back to MSE probe');
          break;
        }
        this.metricsSeedAt = Date.now();
        const seedFmts: SabrSeedFormat[] = sabrSeedFormats(pick.seed);
        const ladderParts: string[] = [];
        for (let i = 0; i < seedFmts.length && i < 8; i++) {
          ladderParts.push(`${seedFmts[i].itag}:` +
            (seedFmts[i].lastModified.length > 0 ? seedFmts[i].lastModified.slice(-4) : 'x'));
        }
        hilog.info(0x0, TAG, 'SABR seed captured want=%{public}s matched=%{public}s via=%{public}s ladder=%{public}s',
          wantId, `${pick.matched}`, pick.via, ladderParts.join(','));
        this.sabrSeedUrls.add(pick.url);
        const pickSkey = umpSessionKey(pick.url);
        if (wantId.length > 0 && (pickSkey === wantId || pickSkey.startsWith(wantId + '.'))) {
          // 直播会话（UMP id=<videoId>.N，r14~r16 实测回放式起会话仅回 1+1 分片即停）：
          // SABR 对直播无效，跳过会话启动（省 ~2.3s 失败窗）直接降级 MSE 探针。
          hilog.info(0x0, TAG, 'SABR seed is live session skey=%{public}s; skip to MSE probe', pickSkey);
          break;
        }
        const hwOnly = AppStorage.get<boolean>('hwdecEnabled') !== false;
        const preferHdr = AppStorage.get<boolean>('screenSupportsHdr') ?? HdrSupport.screenSupportsVideoHdr();
        const eligible = this.eligibleVideoFormats();
        const spec = selectSabrVideoFormat(eligible, this.activeQualityPreference(),
          this.sabrHwAvc, this.sabrHwVp9, this.sabrHwAv1, hwOnly, preferHdr);
        if (this.standby && this.shortWasCurrent) {
          // 降级实例（曾被当前、已被切走）不再起新会话：首轮整片下载会抢前向预取带宽。
          // 回滑重新晋升时 standby 变 false，tryStartSabrSession 放行重试。
          return;
        }
        // v2.1.3：种子到手即清本实例的捕获 boost，当前实例尽快恢复整片下载。
        // session.start 立即进行（不再等握手）——首轮下载量由 pumpMediaSession
        // 的启动窗口自限约束（攒够 ~9s 窗口即 suspendDownload，hold 空闲后续传）。
        const boostRaw = AppStorage.get<string>('shortsCaptureBoost') ?? '';
        if (boostRaw.startsWith(wantId + '|')) {
          AppStorage.set<string>('shortsCaptureBoost', '');
          hilog.info(0x0, TAG, 'SABR capture boost cleared (seed captured)');
        }
        if (generation !== this.generation) {
          return;
        }
        hilog.info(0x0, TAG,
          'SABR session starting want=%{public}s itag=%{public}d(%{public}s/%{public}s/%{public}dp) mode=%{public}s formats=%{public}d/%{public}d uaLen=%{public}d startMs=%{public}d',
          wantId, spec.itag, spec.container, spec.codec, spec.height, hwOnly ? 'hw-only' : 'auto',
          eligible.length, this.sabrVideoFormats.length, wvUa.length,
          Math.round(this.requestedStart * 1000));
        let usedSpec: SabrVideoSpec = spec;
        let session = new SabrStreamSession(pick.seed, pick.url, wvUa, spec.itag,
          this.duration > 0 ? Math.round(this.duration * 1000) : 0,
          this.usesNativePlayback() ? context?.cacheDir : undefined, spec);
        this.attachShortsCacheWriter(session, spec);
        let ok = await this.startSabrSessionBounded(session, this.requestedStart, 12000, wantId);
        if (generation !== this.generation) {
          session.close();
          return;
        }
        if ((!ok || !session.relay) && pick.matched && !(this.standby && this.shortWasCurrent)) {
          const fallbackSpec = sabrFallbackAvcFormat(this.sabrVideoFormats, spec.itag);
          if (fallbackSpec.itag !== spec.itag) {
            // 已归属种子首选 itag 起播失败（片源无该档/服务器拒绝）：同种子回退 AVC 重试。
            session.close();
            hilog.warn(0x0, TAG, 'SABR itag=%{public}d start failed; retrying AVC %{public}d want=%{public}s',
              spec.itag, fallbackSpec.itag, wantId);
            session = new SabrStreamSession(pick.seed, pick.url, wvUa, fallbackSpec.itag,
              this.duration > 0 ? Math.round(this.duration * 1000) : 0,
              this.usesNativePlayback() ? context?.cacheDir : undefined, fallbackSpec);
            this.attachShortsCacheWriter(session, fallbackSpec);
            usedSpec = fallbackSpec;
            ok = await this.startSabrSessionBounded(session, this.requestedStart, 12000, wantId);
            if (generation !== this.generation) {
              session.close();
              return;
            }
          }
        }
        if (ok && session.relay) {
          this.mediaSession = session;
          this.relay = session.relay;
          this.relayUrl = session.relayUrl;
          this.audioRelayUrl = session.audioRelayUrl;
          this.metricsRelayAt = Date.now();
          hilog.info(0x0, TAG, 'SABR session active want=%{public}s relay=%{public}s audio=%{public}s',
            wantId, this.relayUrl, this.audioRelayUrl || 'muxed');
          this.storeSabrDownloadContext(wantId, pick.seed, pick.url, wvUa, usedSpec, eligible);
          if (this.initialVideo.shorts) {
            // 种子已到手：暂停页内播放器（否则 /shorts 页 <video> 与原生会话
            // 双下载抢带宽）；异步读 shorts 页真实全片时长（不阻塞起播）。
            // 带宽握手改由 pumpMediaSession 按取流实况发布（v2.1.2）：standby
            // 在此发布会覆盖当前实例的握手，破坏串行；纯预热实例轮到取流时再发布。
            this.acquireShortsDuration(generation);
            this.pauseShortsPagePlayer();
            if (!this.standby) {
              this.publishShortsStreamHold();
            } else if (this.shortWasCurrent) {
              // 降级发生在 session.start 期间（mpv 未起播即被切走）：会话刚激活时
              // 立即挂起首轮后台下载，带宽让给前向预取；回滑晋升时 resumeDownload 恢复。
              session.suspendDownload();
              this.shortsBulkSuspended = true;
            }
          }
          sabrStarted = true;
          break;
        }
        session.close();
        sabrSessionFailed = true;
        if (pick.via === 'synth') {
          // 合成种子起播失败（服务器拒收/缺凭据）：本会话停用合成。standby 继续
          // 重捕获等真实 init（Pattern A 的 cas 通常 6.8~10s 到）；current 直接
          // break 走 MSE 探针回退，不让用户干等重试链。
          this.sabrSynthFailed = true;
          if (this.standby) {
            hilog.warn(0x0, TAG, 'SABR synth seed start failed; recapturing for real seed');
            continue;
          }
          break;
        }
        if (pick.matched) {
          break;
        }
        if (!this.standby) {
          // current 起播失败不进重捕获循环：MSE 探针（页内播放器已在流）立即可
          // 播，不让用户干等重试链（v2.1.3 第三轮实测 vkxNenmGd-k 双种子均黑洞，
          // 悬挂 40s+ 才回退）。
          break;
        }
        // 未归属种子（外来会话残留/新会话尚未选格式）起播失败：该 URL 已拉黑，
        // 循环再捕获一次更好的种子（同会话带格式 POST 或新会话）重试。
        hilog.warn(0x0, TAG, 'SABR unmatched seed start failed; recapturing want=%{public}s', wantId);
      }
      if (!sabrStarted) {
        if (generation === this.generation) {
          this.sabrFailed = true;
          this.sabrRetryAt = Date.now() + 4000 * (this.sabrRetryCount + 1);
        }
        if (sabrSessionFailed) {
          hilog.warn(0x0, TAG, 'SABR session start failed; falling back to MSE probe want=%{public}s', wantId);
        }
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'SABR session attempt failed: %{public}s', err.message ?? `${err.code}`);
      if (generation === this.generation) {
        this.sabrFailed = true;
        this.sabrRetryAt = Date.now() + 4000 * (this.sabrRetryCount + 1);
      }
    } finally {
      this.sabrStarting = false;
    }
  }

  /** 有界 session.start：UMP 首轮悬挂（服务器不回包/连接黑洞）时按超时关闭会话，
   * 迫使调用方走失败重试链（同种子 AVC 回退/重新捕获/MSE 探针回退），避免
   * sabrFailed 永不置位、晋升后 mpv 无流可放、页面无限转圈（v2.1.3 第二轮实测
   * IVPmcWrHico 悬挂 ≥20s 无完成日志）。close() 会中止在途原生轮/销毁 JS http
   * 客户端，使悬挂的 start() 得以解除等待后按失败返回。 */
  private startSabrSessionBounded(session: SabrStreamSession, startSeconds: number,
    timeoutMs: number, wantId: string): Promise<boolean> {
    let timerId = -1;
    let settled = false;
    const bound = new Promise<boolean>((resolve: (value: boolean) => void) => {
      timerId = setTimeout(() => {
        if (settled) {
          return;
        }
        settled = true;
        hilog.warn(0x0, TAG, 'SABR session start timed out want=%{public}s after %{public}d ms; closing session',
          wantId, timeoutMs);
        session.close();
        resolve(false);
      }, timeoutMs);
    });
    const started = session.start(startSeconds);
    // 侧支仅负责超时定时器清理与未决拒绝兜底，不改变主链路的值/拒绝传播。
    started.catch(() => {
      settled = true;
      if (timerId >= 0) {
        clearTimeout(timerId);
      }
    });
    return Promise.race([started, bound]).then((ok: boolean) => {
      settled = true;
      if (timerId >= 0) {
        clearTimeout(timerId);
      }
      return ok;
    });
  }

  /** 切视频/关闭页面时作废原生下载上下文（旧种子的 UMP 会话已不可复用）。 */
  private resetSabrDownloadContext(): void {
    this.sabrDlSeed = undefined;
    this.sabrDlUrl = '';
    this.sabrDlUa = '';
    this.sabrDlSpec = undefined;
    this.sabrDlVideoId = '';
  }

  /** 留存原生下载上下文（与起播会话同源种子）；webm 播放时另挑 mp4 容器档供下载用
   *  （webm 视频分片由 C++ 直推流不进 JS，下载落盘链只支持 mp4 分片）。 */
  private storeSabrDownloadContext(videoId: string, seed: Uint8Array, umpUrl: string, ua: string,
    playedSpec: SabrVideoSpec, eligible: StreamVideoFormat[]): void {
    let spec = playedSpec;
    if (playedSpec.container === 'webm') {
      const mp4Pool = eligible.filter((item: StreamVideoFormat): boolean => item.container === 'mp4');
      if (mp4Pool.length === 0) {
        hilog.info(0x0, TAG, 'download context unavailable: no mp4 format in ladder');
        this.resetSabrDownloadContext();
        return;
      }
      const hwOnly = AppStorage.get<boolean>('hwdecEnabled') !== false;
      const preferHdr = AppStorage.get<boolean>('screenSupportsHdr') ?? HdrSupport.screenSupportsVideoHdr();
      spec = selectSabrVideoFormat(mp4Pool, this.activeQualityPreference(),
        this.sabrHwAvc, this.sabrHwVp9, this.sabrHwAv1, hwOnly, preferHdr);
    }
    this.sabrDlSeed = seed;
    this.sabrDlUrl = umpUrl;
    this.sabrDlUa = ua;
    this.sabrDlSpec = spec;
    this.sabrDlVideoId = videoId;
    hilog.info(0x0, TAG, 'download context stored itag=%{public}d(%{public}s/%{public}s) uaLen=%{public}d',
      spec.itag, spec.container, spec.codec, ua.length);
  }

  /** 捕获并归属页内 SABR 种子；窗口内无可接受种子返回 undefined。
   *  归属判定（v6）：视频 id 不在 UMP 请求里——URL 的 id=o- 是服务端会话号，
   *  VideoPlaybackAbrRequest proto 也无 videoId 字段。可靠信号两层：
   *  ①请求体 FormatId (itag,lastModified)（init 的 field 2/16/17/18 ladder 与
   *    continuation 的 field 6 format_id；lastModified 媒体文件级唯一）与页内
   *    格式集（sabrVideoFormats，同源 player response）比对，命中即当前视频；
   *  ②会话级证据聚合：以 URL id= 参数为会话键（rn 每请求不同，不能整 URL 聚合），
   *    同会话任一请求（含不带 cas 的 continuation）命中 → 该会话 init 立即接受。
   *  就绪门：格式集仍属上一视频（sabrVideoFormatsId != wantId）时判定暂停——
   *  旧集下匹配无意义，且会误收上一视频的残留种子（no_video_selected 主因）。
   *  有格式证据但全部不命中的会话（SSAI 广告/纯音频/预加载相邻 short）永不兜底；
   *  仅零证据 init 在 strictAfterMs 后兜底接受最旧一条（最新捕获更可能是预加载/广告）。
   *  页内格式集缺失或全无 lastModified（lmBlind）时退回宽松规则：全部可兜底。 */
  /**
   * 首页预热种子消费：Index 侧隐藏 WebView 在刷到卡片时已提前捕获该视频的
   * SABR init POST（cas）。命中时省掉本页播放器起播→UMP 的 3.4-4s 种子窗，
   * 点按后直接开 SABR 会话。多槽存储（'sabrPrewarm'=SabrPrewarmSeed[]，伴生
   * 'sabrPrewarmMeta'="id|at,..."）：按 wantId 检出命中槽，过期槽（>5min）
   * 修剪后回写剩余槽；归属不符、解码失败一律返回 undefined 回落 captureSabrSeed
   * 原路径；格式梯子/UA/时长一并交接。
   */
  private consumePrewarmSeed(wantId: string): SabrPrewarmHit | undefined {
    if (wantId.length === 0) {
      return undefined;
    }
    const raw = AppStorage.get<string>('sabrPrewarm') ?? '';
    if (raw.length === 0) {
      hilog.info(0x0, TAG, 'SABR prewarm consume miss (no slots) want=%{public}s', wantId);
      return undefined;
    }
    try {
      const seeds = JSON.parse(raw) as SabrPrewarmSeed[];
      const now = Date.now();
      const ttl = 5 * 60 * 1000;
      let hit: SabrPrewarmSeed | undefined = undefined;
      let expired = 0;
      const keep: SabrPrewarmSeed[] = [];
      const slotDiag: string[] = [];
      for (const slot of seeds) {
        if (now - slot.at > ttl) {
          expired++;
          continue;
        }
        slotDiag.push(slot.id + ':' + String(Math.round((now - slot.at) / 1000)) + 's');
        if (hit === undefined && slot.id === wantId) {
          hit = slot;
          continue;
        }
        keep.push(slot);
      }
      this.writePrewarmSlots(keep);
      if (expired > 0) {
        hilog.info(0x0, TAG, 'SABR prewarm slots pruned expired=%{public}d', expired);
      }
      if (hit === undefined) {
        hilog.info(0x0, TAG, 'SABR prewarm consume miss want=%{public}s slots=%{public}s',
          wantId, slotDiag.length > 0 ? slotDiag.join(',') : '-');
        return undefined;
      }
      const seed = sabrDecodeSeed(hit.b);
      if (seed === undefined || hit.url.length === 0 || hit.b.length === 0) {
        const raw = umpBodyBytes(hit.b);
        hilog.info(0x0, TAG,
          'SABR prewarm consume reject want=%{public}s decoded=%{public}s rawOk=%{public}s rawLen=%{public}d urlLen=%{public}d bLen=%{public}d ageMs=%{public}d head=%{public}s tail=%{public}s',
          wantId, `${seed !== undefined}`, `${raw !== undefined}`, raw !== undefined ? raw.length : -1,
          hit.url.length, hit.b.length, now - hit.at,
          hit.b.slice(0, 24), hit.b.slice(Math.max(0, hit.b.length - 24)));
        return undefined;
      }
      if (hit.formats.length > 0 &&
        (this.sabrVideoFormats.length === 0 || this.sabrVideoFormatsId !== wantId)) {
        this.sabrVideoFormats = hit.formats;
        this.sabrVideoFormatsId = wantId;
        hilog.info(0x0, TAG, 'SABR prewarm formats adopted n=%{public}d', hit.formats.length);
      }
      hilog.info(0x0, TAG, 'SABR prewarm seed consumed want=%{public}s ageMs=%{public}d b=%{public}d',
        wantId, Date.now() - hit.at, hit.b.length);
      return { pick: { seed, url: hit.url, matched: true, via: 'prewarm' },
        ua: hit.ua, durMs: hit.durMs, at: hit.at };
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'SABR prewarm consume error want=%{public}s: %{public}s',
        wantId, err.message ?? String(error));
      return undefined;
    }
  }

  /** 回写预热槽位（空数组即清两个 AppStorage 键）。 */
  private writePrewarmSlots(slots: SabrPrewarmSeed[]): void {
    if (slots.length === 0) {
      AppStorage.set<string>('sabrPrewarm', '');
      AppStorage.set<string>('sabrPrewarmMeta', '');
      return;
    }
    const metaParts: string[] = [];
    for (const slot of slots) {
      metaParts.push(slot.id + '|' + String(slot.at));
    }
    AppStorage.setOrCreate<string>('sabrPrewarm', JSON.stringify(slots));
    AppStorage.setOrCreate<string>('sabrPrewarmMeta', metaParts.join(','));
  }

  /** 廉价探测：预热槽位里是否有命中当前视频且未过期的种子（只读伴生 meta 小键，
   *  不解析大载荷）。供 tryStartSabrSession 跳过页内起播门控（种子已在手）。 */
  private peekPrewarmSeedReady(wantId: string): boolean {
    if (wantId.length === 0) {
      return false;
    }
    const meta = AppStorage.get<string>('sabrPrewarmMeta') ?? '';
    if (meta.length === 0) {
      return false;
    }
    const now = Date.now();
    for (const part of meta.split(',')) {
      const bar = part.indexOf('|');
      if (bar <= 0 || part.substring(0, bar) !== wantId) {
        continue;
      }
      const at = Number(part.substring(bar + 1));
      return Number.isFinite(at) && now - at <= 5 * 60 * 1000;
    }
    return false;
  }

  private async captureSabrSeed(generation: number, wantId: string, verdict: Map<string, number>,
    deadlineMs: number, strictAfterMs: number): Promise<SabrSeedPick | undefined> {
    const deadline = Date.now() + deadlineMs;
    const strictDeadline = Date.now() + strictAfterMs;
    let fallbackSeed: Uint8Array | undefined = undefined;
    let fallbackUrl = '';
    let staleLogged = false;
    // 逐条解码诊断（r9 结论：慢会话分两类——页面 ~10s 才发首条 cas（fallback 恰在
    // 10s 收下）；或 12s 内 cas 始终缺席、reqs 全是 continuation（被 continue 跳过，
    // 连兜底资格都没有）。每颗新 body 记一行解码结果（cas/continuation、会话键、
    // ladder），外加一次性格式集对照，下轮实测即可实锤两类解剖。 */
    const capDiagged: Set<string> = new Set<string>();
    let fmtSetDiagLogged = false;
    // Pattern-B 合成候选：归属命中（verdict=1）会话的最新 continuation 体。页面
    // init(cas) 迟迟不发时（r10：4 请求全 cont，12s 兜底 MSE 总启动 17~21s），
    // strict 窗口后用它合成 init 种子（sabrSynthSeedFromCont），省 6s+ 等待。
    let synthContBody: Uint8Array | undefined = undefined;
    let synthContUrl = '';
    // 直链降级提前兜底：机器人检查（Sign in to confirm you're not a bot）会把页内
    // 播放器降级为渐进模式，SABR 种子永远捕获不到。r7 实测「纯 GET」判据未命中
    // （11/11 慢会话走满 12s 通用兜底），需直接证据：__appDlUmpMM（页内
    // googlevideo 请求方法记录串）与 __appDlUmpReqs 长度在在播/兜底时刻落日志。
    // 四级判定（均要求无贴片且页内在播 state 1/3）：①MM 非空且无 POST（纯 GET
    // 渐进喂 MSE）——2s 兜底；②MM 有 POST 但 __appDlUmpReqs 恒空（请求体始终
    // 捕获不到，种子永不可解）——6s 兜底；③video 元素 src 为直链（非 blob:）
    // ——6s 兜底；④8s 通用兜底（r19 由 12s 收紧：实测 ≥8s 才到的种子走 SABR
    // 出帧（seed+会话启动+帧）反而慢于 8s 即降级 MSE 探针的出帧（页面在播，
    // 探针 ~2.5s 出帧）；且 r19 OBs72BeS2SI（格式集恒空+不透明 cont 不可归属）
    // 走满 12s 出帧 18.7s。早期成功种子最迟 ~12.4s 的旧样本（70wqvUBZI_Y）
    // 按新策略改走 MSE 探针出帧更早，非回归）。
    const bailStartAt = Date.now();
    const noUmpBailAt = bailStartAt + 2000;
    const noBodyBailAt = bailStartAt + 6000;
    const directBailAt = bailStartAt + 6000;
    const playingBailAt = bailStartAt + 8000;
    // ⑤页停滞提前放弃（第四轮实测 dR43NrHvnrw/VHKZfEcbl2o/tQSvvx7CE-M：页 UMP
    // 持续发 cont 且 fmts=-、页视频元素无数据，四条旧兜底全要求「在播」永不命中，
    // /shorts 页又无 videoLinkPlayer，黑洞捕获走满 20s 才 sabrFailed→重载，转圈
    // ~30s）。10s 时页视频元素仍无数据/暂停 = 页停滞，立即放弃捕获走
    // sabrFailed→看门狗 12s 紧预算立即静默重载（第四轮实证重载后第二次尝试全部
    // 恢复），黑洞路径 ~30s 缩到 ~13s。仅 shorts；MSE 探针对停滞页无流可采，
    // 重载才是真恢复路径。
    const stallBailAt = bailStartAt + 10000;
    let playingCheckedAt = 0;
    let seedDiagLogged = false;
    while (generation === this.generation && Date.now() < deadline) {
      // 直播提前让路（r18 实证 8h2IffPz5HA/wK-ma7CnfqQ：页面会话为不透明 skey，
      // skey-skip 无法命中，synth 兜底白跑 6s+ 且 SABR 对直播本就无效）：
      // 当前视频 details 已确认直播（liveChatForId 守卫防陈旧标记）时，
      // 立即放弃种子捕获降级 MSE 探针，省下整个 strict/兜底等待窗。
      if (this.liveChat && this.liveChatForId === wantId) {
        hilog.info(0x0, TAG, 'SABR live chat confirmed for %{public}s; skip seed capture to MSE probe', wantId);
        return undefined;
      }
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
          const stale = this.sabrVideoFormats.length > 0 && this.sabrVideoFormatsId !== wantId;
          if (stale) {
            if (!staleLogged) {
              staleLogged = true;
              hilog.info(0x0, TAG, 'SABR format set stale id=%{public}s want=%{public}s; waiting refresh',
                this.sabrVideoFormatsId, wantId);
            }
          } else {
            const caps = JSON.parse(body) as UmpPageReqDiag[];
            if (!fmtSetDiagLogged) {
              fmtSetDiagLogged = true;
              const setParts: string[] = [];
              for (let si = 0; si < this.sabrVideoFormats.length && si < 12; si++) {
                const vf = this.sabrVideoFormats[si];
                setParts.push(`${vf.itag}:` +
                  (vf.lastModified.length > 0 ? vf.lastModified.slice(-4) : 'x'));
              }
              hilog.info(0x0, TAG, 'SABR cap diag: fmt set id=%{public}s n=%{public}d ladder=%{public}s',
                this.sabrVideoFormatsId, this.sabrVideoFormats.length, setParts.join(','));
            }
            let lmBlind = true;
            for (const vf of this.sabrVideoFormats) {
              if (vf.lastModified.length > 0) {
                lmBlind = false;
                break;
              }
            }
            fallbackSeed = undefined;
            fallbackUrl = '';
            for (let i = caps.length - 1; i >= 0; i--) {
              const capUrl = caps[i].u ?? '';
              const capB64 = caps[i].b ?? '';
              if (capUrl.length === 0 || capB64.length === 0 || this.sabrSeedUrls.has(capUrl)) {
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
                hilog.info(0x0, TAG,
                  'SABR cap diag: skey=%{public}s kind=%{public}s fmts=%{public}s b=%{public}d t=%{public}dms',
                  sKey, decoded !== undefined ? 'cas' : 'cont',
                  fmtParts.length > 0 ? fmtParts.join(',') : '-',
                  capB64.length, Date.now() - bailStartAt);
              }
              let matched = false;
              for (const f of fmts) {
                if (f.lastModified.length === 0) {
                  continue;
                }
                const hit = this.sabrVideoFormats.find((vf: StreamVideoFormat) =>
                  vf.itag === f.itag && vf.lastModified === f.lastModified);
                if (hit) {
                  matched = true;
                  break;
                }
              }
              // skey 内嵌当前视频 id（如 "<videoId>.0"，r13 实证 08SII 类会话）：
              // UMP URL 的 id 参数由页面播放器按当前视频生成，本身就是归属证明，
              // 无需 field 6 证据即可采用该会话的 cas/cont。
              if (!matched && sKey.length > 0 && wantId.length > 0 &&
                (sKey === wantId || sKey.startsWith(wantId + '.'))) {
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
                // continuation：不带 cas 不能作种子，仅向会话证据聚合贡献 field 6。
                if (matched && rawCap.length > 0 && !this.sabrSynthTriedUrls.has(capUrl)) {
                  // 仅自带归属证据（field 6 命中当前视频格式集）的 continuation 可作
                  // 合成候选：hook 对同一 POST 会推多条捕获（同步残体/异步完整体），
                  // 空残体（r12 实证 len=0）无证据，不得借同会话 verdict 覆盖好候选。
                  synthContBody = rawCap;
                  synthContUrl = capUrl;
                }
                continue;
              }
              if (matched) {
                return { seed: decoded, url: capUrl, matched: true, via: 'ladder' };
              }
              if (sKey.length > 0 && verdict.get(sKey) === 1) {
                // init 自身未命中，但同会话其它请求证据已命中：当前视频会话，立即接受。
                return { seed: decoded, url: capUrl, matched: true, via: 'session' };
              }
              // 未归属 init 的兜底候选：有格式证据但不命中 = 外来会话，永不兜底；
              // 零证据（空 ladder 且无 field 6）或 lmBlind 才可兜底。
              // 倒序遍历，最后一次赋值即最旧的一条。
              if (fmts.length === 0 || lmBlind) {
                fallbackSeed = decoded;
                fallbackUrl = capUrl;
              }
            }
            // Pattern-B 合成：归属命中的 cont 已在手、strict 窗口已过而 init(cas)
            // 仍未现身——以 cont 合成 init 种子提前起会话，不再空等 12s 兜底。
            // 该 cont 缺 uconf/ctx 则记入已试集合，后续新 cont 到来再试；本条
            // 不清 synthCont 以外的状态，行为始终可退回原兜底。
            if (synthContBody !== undefined && synthContUrl.length > 0 && !this.sabrSynthFailed &&
              Date.now() >= strictDeadline) {
              const synthSeed = sabrSynthSeedFromCont(synthContBody);
              const triedUrl = synthContUrl;
              synthContBody = undefined;
              synthContUrl = '';
              if (synthSeed !== undefined) {
                hilog.info(0x0, TAG,
                  'SABR synth: cas absent, synthesizing init from matched cont skey=%{public}s at %{public}dms',
                  umpSessionKey(triedUrl), Date.now() - bailStartAt);
                return { seed: synthSeed, url: triedUrl, matched: true, via: 'synth' };
              }
              this.sabrSynthTriedUrls.add(triedUrl);
              hilog.info(0x0, TAG,
                'SABR synth unavailable: cont lacks uconf/ctx at %{public}dms; awaiting next cont',
                Date.now() - bailStartAt);
            }
            if (fallbackSeed !== undefined && fallbackUrl.length > 0 && Date.now() >= strictDeadline) {
              return { seed: fallbackSeed, url: fallbackUrl, matched: false, via: lmBlind ? 'blind' : 'fallback' };
            }
          }
        }
      } catch (_) {
        // 页面导航期 eval 失败：等待后重试。
      }
      if ((Date.now() >= noUmpBailAt || Date.now() >= noBodyBailAt ||
        Date.now() >= directBailAt || Date.now() >= playingBailAt) &&
        Date.now() - playingCheckedAt >= 1000) {
        playingCheckedAt = Date.now();
        const stReply = await Promise.race([
          this.controller.runJavaScript(
            '(function(){try{if(window.__appAdInfo)return \'ad\';' +
            'var mm=String(window.__appDlUmpMM||\'\').split(\'|\').join(\'/\');' +
            'var n=(window.__appDlUmpReqs||[]).length;' +
            'var s=window.videoLinkPlayer&&window.videoLinkPlayer.state();' +
            'var p=!s?\'\':((s.state!==1&&s.state!==3)?\'no\':' +
            '(((document.querySelector(\'#movie_player video\')||{src:\'\'}).src||\'\').indexOf(\'blob:\')===0?\'mse\':\'direct\'));' +
            'var v=document.querySelector(\'#movie_player video\')||document.querySelector(\'video\');' +
            'var vp=!v?\'x\':((!v.paused&&v.readyState>=2)?\'y\':\'n\');' +
            'return mm+\'|\'+n+\'|\'+p+\'|\'+vp' +
            '}catch(e){return \'\'}})()'),
          new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
            setTimeout(() => {
              reject(new Error('eval timeout'));
            }, 2000);
          })
        ]).catch(() => '');
        const stBody = stReply.startsWith('"') ? JSON.parse(stReply) as string : stReply;
        const stParts = stBody.split('|');
        const mmMethods = stParts.length > 2 ? stParts[0] : '';
        const reqLen = stParts.length > 2 ? (Number.parseInt(stParts[1], 10) || 0) : -1;
        const playState = stParts.length > 2 ? stParts[2] : '';
        const videoPlay = stParts.length > 3 ? stParts[3] : '';
        const hasPost = mmMethods.indexOf('POST') >= 0;
        const playing = playState === 'mse' || playState === 'direct';
        if (playing && !seedDiagLogged) {
          seedDiagLogged = true;
          hilog.info(0x0, TAG, 'SABR wait diag: playing mm=%{public}s reqs=%{public}d src=%{public}s',
            mmMethods.slice(0, 160), reqLen, playState);
        }
        if (playing && !hasPost && mmMethods.length > 0 && Date.now() >= noUmpBailAt) {
          hilog.warn(0x0, TAG,
            'SABR UMP POSTs absent: page streams via GET progressive mm=%{public}s at %{public}dms; early MSE relay',
            mmMethods.slice(0, 120), Date.now() - bailStartAt);
          return undefined;
        }
        if (playing && hasPost && reqLen === 0 && Date.now() >= noBodyBailAt) {
          hilog.warn(0x0, TAG,
            'SABR UMP POST bodies uncaptured mm=%{public}s at %{public}dms; early MSE relay',
            mmMethods.slice(0, 120), Date.now() - bailStartAt);
          return undefined;
        }
        if (playState === 'direct' && Date.now() >= directBailAt) {
          hilog.warn(0x0, TAG,
            'SABR seed unlikely: page playing direct source mm=%{public}s reqs=%{public}d at %{public}dms; early MSE fallback',
            mmMethods.slice(0, 120), reqLen, Date.now() - bailStartAt);
          return undefined;
        }
        if (playing && Date.now() >= playingBailAt) {
          hilog.warn(0x0, TAG,
            'SABR seed unlikely after 8s: page playing without usable seed mm=%{public}s reqs=%{public}d; early MSE fallback',
            mmMethods.slice(0, 120), reqLen);
          return undefined;
        }
        if (this.initialVideo.shorts && Date.now() >= stallBailAt && videoPlay === 'n') {
          hilog.warn(0x0, TAG,
            'SABR page stalled: video idle without seed at %{public}dms; early bail want=%{public}s',
            Date.now() - bailStartAt, wantId);
          return undefined;
        }
      }
      await new Promise<void>(resolve => {
        // 250ms 轮询：页内 SABR POST 出现后最多一个周期即被发现（eval 开销可忽略）。
        setTimeout(resolve, 250);
      });
    }
    return undefined;
  }

  /** 两条供流路径（SABR 会话 / MSE 捕获）共享的接管尾部：分片就绪提前拉起、
   *  页面源闲置、放行提前实例、音频交接。此前在 pump 与 feedRolling 各有一份，
   *  行为漂移是 stall/冻结类 bug 的主要来源。 */
  private async pumpTakeoverTail(generation: number): Promise<void> {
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
      await Promise.race([
        this.controller.runJavaScript('window.appIdleSource?.()'),
        new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
          setTimeout(() => {
            reject(new Error('idle source timeout'));
          }, 2000);
        })
      ]).catch(() => '');
      if (this.standby) {
        hilog.info(0, 'Shorts', 'Next source has startup fragments');
      }
    }
    if (this.nativeEarlyStarted) {
      this.releaseEarlyNative(generation);
    }
    await this.startAudioHandoff(generation);
  }

  // SABR 族会话补流，随后走共享接管尾部。
  private async pumpMediaSession(generation: number): Promise<void> {
    if (this.pumpingSabr) {
      return;
    }
    this.pumpingSabr = true;
    try {
      const session = this.sabrLike();
      if (session) {
        if (this.duration > 0 && this.durationTrusted) {
          // 仅可信时长（页面播放器/本地/replay meta/shorts 页读取）可回填：
          // 近尾判定 lastEndMs >= durationMs-800 一旦被 mpv 对增长中继报出的
          // 窗口时长污染会提前 finish relay（提前 EOF/切下一条、缓存截断）。
          // 不可信时长不推送，收尾由 endOfTrack 分支兜底。
          session.updateDurationMs(Math.round(this.duration * 1000));
        }
        let holdGated = false;
        if (this.initialVideo.shorts && !this.params?.localPath) {
          const own = this.params?.id ?? '';
          if (!this.standby) {
            if (!this.shortsHoldActive) {
              // 当前实例取流即发布握手：后续 standby 的批量预取排队在本实例之后。
              this.publishShortsStreamHold();
            }
            // v2.1.3 boost 让渡：standby 捕获种子需要带宽（页内 <video> 真实出流
            // 才产带格式 POST）。本实例缓冲充足（整片完成或 ≥15s 窗口）时短窗
            // 让渡整片下载；boost 失效（过期/清除/换 id）或缓冲吃紧立即恢复。
            const boostRaw = AppStorage.get<string>('shortsCaptureBoost') ?? '';
            const boostSep = boostRaw.indexOf('|');
            const boostId = boostSep > 0 ? boostRaw.substring(0, boostSep) : '';
            const boostValid = boostId.length > 0 && boostId !== own &&
              Date.now() < Number.parseInt(boostRaw.substring(boostSep + 1));
            const bufferedEnough = this.relay !== undefined &&
              (this.relay.isFinished() || this.relay.hasStartupWindow(15));
            if (boostValid && bufferedEnough && !this.shortsBulkSuspended) {
              session.suspendDownload();
              this.shortsBulkSuspended = true;
              hilog.info(0x0, TAG, 'SABR bulk suspended for capture boost id=%{public}s', boostId);
            } else if (this.shortsBulkSuspended && (!boostValid || !bufferedEnough)) {
              session.resumeDownload();
              this.shortsBulkSuspended = false;
              hilog.info(0x0, TAG, 'SABR bulk resumed (boost gone)');
            }
          } else if (!this.shortWasCurrent) {
            const hold = AppStorage.get<string>('shortsStreamHold') ?? '';
            if (hold.length > 0 && hold !== own) {
              // v2.1.3 启动窗口自限：当前实例仍在下载时不再整体排队——首轮下载
              // 并行攒 ~9s 起播窗口（threshold+3，晋升时 mpv 瞬时起播），攒够即
              // suspendDownload 自限，剩余大流量等 hold 空闲再续传（pump 续轮）。
              if (this.relay && this.relay.hasStartupWindow(this.startupWindowThreshold() + 3)) {
                if (!this.shortsBulkSuspended) {
                  session.suspendDownload();
                  this.shortsBulkSuspended = true;
                  hilog.info(0x0, TAG, 'SABR standby startup window ready; bulk suspended own=%{public}s hold=%{public}s',
                    own, hold);
                }
                holdGated = true;
              }
            } else {
              // hold 空闲：恢复此前自限/让渡挂起的下载，发布握手全速补流。
              if (this.shortsBulkSuspended) {
                session.resumeDownload();
                this.shortsBulkSuspended = false;
                hilog.info(0x0, TAG, 'SABR standby bulk resumed (hold idle) own=%{public}s', own);
              }
              if (!this.shortsHoldActive) {
                this.publishShortsStreamHold();
              }
            }
          } else {
            // 被切走（曾为当前）的实例：后台不再补流抢带宽，让给前向预取；
            // 重新晋升后由非 standby 分支恢复下载。
            holdGated = true;
          }
        }
        if (!holdGated) {
          const native = this.nativeControl;
          const current = this.nativeVisible && native ? native.currentTime() : this.playbackTime;
          await session.pump(current);
          if (this.shortsHoldActive && this.relay && this.relay.isFinished()) {
            // 全部分片已发布（relay 已收尾）：解除带宽握手，放行 standby 预热下一条。
            this.releaseShortsStreamHold();
          }
        }
      }
      await this.pumpTakeoverTail(generation);
    } catch (error) {
      hilog.warn(0x0, 'PlayerRelay', 'SABR pump error %{public}s', String(error));
    } finally {
      this.pumpingSabr = false;
    }
  }

  /** 从已加载的 /shorts 页读真实全片时长：优先 id 匹配的
   * ytInitialPlayerResponse.videoDetails.lengthSeconds，回退页面 <video>.duration。
   * 增长中继的 mpv demuxer 时长只是已发布分片窗口，不能作进度/近尾判定依据。 */
  private async readShortsPageDurationSec(videoId: string): Promise<number> {
    const reply = await Promise.race([
      this.controller.runJavaScript('(function(){try{' +
        'var p=window.ytInitialPlayerResponse&&window.ytInitialPlayerResponse.videoDetails;' +
        'if(p&&p.videoId==="' + videoId + '"&&p.lengthSeconds)return String(p.lengthSeconds);' +
        'var vs=document.querySelectorAll("video");' +
        'for(var i=0;i<vs.length;i++){var d=vs[i].duration;' +
        'if(d&&isFinite(d)&&d>0)return String(Math.round(d*10)/10);}' +
        '}catch(e){}return ""})()'),
      new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
        setTimeout(() => {
          reject(new Error('shorts duration read timeout'));
        }, 1500);
      })
    ]).catch(() => '');
    const raw = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
    const sec = Number.parseFloat(raw);
    return Number.isFinite(sec) && sec > 0 ? sec : 0;
  }

  /** 会话激活后异步补 shorts 可信时长（不阻塞起播）：成功则刷新进度条全长、
   * 拖动/历史/近尾收尾判定全部就位；失败留 0（收尾由 endOfTrack 兜底）。 */
  private acquireShortsDuration(generation: number): void {
    if (!this.initialVideo.shorts || this.duration > 0) {
      return;
    }
    const videoId = this.params?.id ?? '';
    if (videoId.length === 0) {
      return;
    }
    this.readShortsPageDurationSec(videoId).then((sec: number) => {
      if (generation === this.generation && sec > 0 && this.duration <= 0) {
        this.duration = sec;
        this.durationTrusted = true;
        hilog.info(0x0, TAG, 'Shorts page duration=%{public}s', `${sec}`);
      }
    }).catch(() => {});
  }

  /** shorts 原生会话接管后暂停页内播放器：种子已捕获，页内 <video> 继续拉流只会
   * 与原生下载双下载抢带宽。appIdleSource 仅覆盖 #movie_player，/shorts 页结构
   * 不同，需直接暂停全部 video 元素（防御式：元素不存在则静默无操作）。 */
  private pauseShortsPagePlayer(): void {
    this.controller.runJavaScript('window.appIdleSource&&window.appIdleSource();' +
      'try{var vs=document.querySelectorAll("video");' +
      'for(var i=0;i<vs.length;i++){vs[i].pause();vs[i].autoplay=false;}}catch(e){}')
      .catch(() => {});
  }

  /** 晋升 SABR 失败的 shorts 实例时唤醒页内播放器：失败实例无原生会话接管，
   * 页内播放器是重试捕获 UMP 种子的唯一来源；<video> 曾被暂停或预热页
   * autoplay 未起时，不唤醒则重试捕获永远等不到种子。 */
  private resumeShortsPagePlayer(): void {
    this.controller.runJavaScript('try{var vs=document.querySelectorAll("video");' +
      'for(var i=0;i<vs.length;i++){vs[i].autoplay=true;vs[i].play().catch(function(){});}}catch(e){}')
      .catch(() => {});
  }

  /** 发布 shorts 跨实例带宽握手：AppStorage 键 shortsStreamHold=本实例正在网络
   * 下载的 videoId。standby 预热（openInitialVideo）等待其清除后才开页建会话。 */
  private publishShortsStreamHold(): void {
    const id = this.params?.id ?? '';
    if (id.length === 0) {
      return;
    }
    this.shortsHoldActive = true;
    AppStorage.setOrCreate<string>('shortsStreamHold', id);
  }

  /** 解除带宽握手：仅当 AppStorage 中的持有者仍是本实例发布的 id 时清除，
   * 防止误清其他实例后来发布的握手。 */
  private releaseShortsStreamHold(): void {
    if (!this.shortsHoldActive) {
      return;
    }
    this.shortsHoldActive = false;
    if (AppStorage.get<string>('shortsStreamHold') === (this.params?.id ?? '')) {
      AppStorage.set<string>('shortsStreamHold', '');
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
    // 连播交接：全屏中播完时把全屏状态带给后继视频，避免新页以竖屏布局落在
    // 仍为横屏+隐藏状态栏的窗口里（布局错乱、只能强杀）。
    this.onOpenRelated({ id: next.id, title: next.title, kids: false,
      resumeFullscreen: this.fullscreen && !this.initialVideo.shorts });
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

  /**
   * 自动档升档：「自动」起播固定 720p（parseQualityChoice），起播后持续稳定
   * （无暂停/缓冲/卡顿）10s、当前仍渲染 720p 且片源确有 1080p 档时，自动升一档
   * 到 1080p（upgradeAutoQuality 原位热切换，不重载页面）。每会话一次；片源
   * 上限不足 720p、直播自适应已降档或手动选档后不再升。
   */
  private trackAutoQualityUpgrade(): void {
    if (this.autoQualityUpgraded || !this.params?.id) {
      return;
    }
    if (this.activeQualityPreference() !== 'auto' || !this.usesNativePlayback() ||
      !this.nativeVisible || !this.playbackStarted || this.standby || this.minimized ||
      this.dragging) {
      this.autoQualityStableAt = 0;
      return;
    }
    if (this.isPaused || this.isWaitingToPlay || this.playerError) {
      this.autoQualityStableAt = 0;
      return;
    }
    if (this.initialVideo.shorts || (this.duration > 0 && this.playbackTime + 30 >= this.duration)) {
      // 短视频时长短、上下滑切换频繁，升档收益低且热切换有段边界风险
      // （r10：31s 短视频换 1080p 后在 26/31 段边界断流）；临近片尾同理不升。
      this.autoQualityUpgraded = true;
      return;
    }
    if (this.nativeVideoHeight <= 0) {
      return;
    }
    const fmt = this.currentVideoFormat();
    if (!fmt || fmt.quality !== 'hd720') {
      // 已不在自动起始档（片源上限更低/直播已降档/手动切过档）：本会话不再升档。
      this.autoQualityUpgraded = true;
      return;
    }
    const target = this.supportedQualities.find(option => baseQualityOf(option.value) === 'hd1080');
    if (!target) {
      this.autoQualityUpgraded = true;
      return;
    }
    const now = Date.now();
    if (this.autoQualityStableAt === 0) {
      this.autoQualityStableAt = now;
      return;
    }
    if (now - this.autoQualityStableAt < 10000) {
      return;
    }
    this.autoQualityUpgraded = true;
    hilog.info(0x0, TAG, 'Auto quality: stable, upgrading to %{public}s', target.value);
    this.upgradeAutoQuality(target, this.generation);
  }

  /** 自动档升档执行：在播页面的 UMP POST 持续更新，短窗现采一颗新种子，在目标
   *  itag 上开新 SABR 会话；成功后原位热切换 relay 与 libmpv——不重载页面、不
   *  重跑 openLink（重载路径要重付整段种子捕获，实测升档卡 13~21s，等于二次起播）。
   *  现采失败或新会话起不来则维持 720p 原会话继续播，播放零感知。 */
  private async upgradeAutoQuality(target: SettingChoice, generation: number): Promise<void> {
    const wantId = this.params?.id ?? '';
    if (wantId.length === 0 || !this.relayUrl || !this.nativeSurfaceId || !this.usesNativePlayback()) {
      return;
    }
    const verdict: Map<string, number> = new Map<string, number>();
    const pick = await this.captureSabrSeed(generation, wantId, verdict, 6000, 4000);
    if (generation !== this.generation || !this.params || this.params.id !== wantId || pick === undefined) {
      hilog.info(0x0, TAG, 'Auto quality upgrade: no fresh seed; staying at current quality');
      return;
    }
    if (!pick.matched) {
      // 盲兜底种子归属不明：720p 会话还在正常播，没必要赌一颗来路不明的种子。
      hilog.info(0x0, TAG, 'Auto quality upgrade: seed unmatched (via=%{public}s); staying at current quality', pick.via);
      return;
    }
    let wvUa = '';
    try {
      const uaReply = await Promise.race([
        this.controller.runJavaScript('navigator.userAgent'),
        new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
          setTimeout(() => {
            reject(new Error('eval timeout'));
          }, 3000);
        })
      ]).catch(() => '');
      wvUa = (uaReply.startsWith('"') ? JSON.parse(uaReply) as string : uaReply).trim();
    } catch (_) {
      wvUa = '';
    }
    if (generation !== this.generation) {
      return;
    }
    const context = this.getUIContext().getHostContext();
    this.ensureHwCapsProbed();
    const hwOnly = AppStorage.get<boolean>('hwdecEnabled') !== false;
    const preferHdr = AppStorage.get<boolean>('screenSupportsHdr') ?? HdrSupport.screenSupportsVideoHdr();
    const eligible = this.eligibleVideoFormats();
    const spec = selectSabrVideoFormat(eligible, target.value, this.sabrHwAvc, this.sabrHwVp9,
      this.sabrHwAv1, hwOnly, preferHdr);
    const at = this.playbackTime;
    const session = new SabrStreamSession(pick.seed, pick.url, wvUa, spec.itag,
      this.duration > 0 ? Math.round(this.duration * 1000) : 0,
      this.usesNativePlayback() ? context?.cacheDir : undefined, spec);
    const ok = await this.startSabrSessionBounded(session, at, 12000, wantId);
    if (generation !== this.generation) {
      session.close();
      return;
    }
    if (!ok || !session.relay) {
      session.close();
      hilog.warn(0x0, TAG, 'Auto quality upgrade: session start failed; staying at current quality');
      return;
    }
    // 热切换（以下同步执行，无 await）：先装新会话/relay，再原位重启 libmpv，
    // 最后关旧会话。
    const oldSession = this.mediaSession;
    this.mediaSession = session;
    this.relay = session.relay;
    this.relayUrl = session.relayUrl;
    this.audioRelayUrl = session.audioRelayUrl;
    this.sabrSeedUrls.add(pick.url);
    this.attachShortsCacheWriter(session, spec);
    this.storeSabrDownloadContext(wantId, pick.seed, pick.url, wvUa, spec, eligible);
    this.requestedQuality = target.value;
    this.requestedStart = at;
    this.requestedAutoplay = this.nativeControl?.shouldPlay() ?? !this.isPaused;
    const oldNative = this.nativeControl;
    this.nativeControl = undefined;
    oldNative?.release();
    this.nativeVisible = false;
    this.usingFragments = true;
    this.relayTimelineBase = session.relay.beginNear(at, true, 6);
    this.startSurfacePlayback(generation, false);
    oldSession?.close();
    this.showPipMessage(tr('网络稳定，已自动提升至', this.uiLocale) + ' ' + target.label);
    hilog.info(0x0, TAG, 'Auto quality upgrade: swapped relay to itag=%{public}d(%{public}dp) at %{public}d ms',
      spec.itag, spec.height, Math.round(at * 1000));
  }

  private async pollPlayer(generation: number, attempt: number, start: number, autoplay: boolean): Promise<void> {
    if (generation !== this.generation) {
      return;
    }
    // 墙钟预算：启动期轮询 250ms（见 playerPollIntervalMs）后 attempt 计数与
    // 时间解耦，所有墙钟敏感阈值改按 openLink 起的耗时计算，脏 IP 下 20s 放弃、
    // 贴片判定等预算与原 500ms 轮询完全一致。
    const elapsedMs = this.metricsOpenAt > 0 ? Date.now() - this.metricsOpenAt : attempt * 500;
    this.trackLiveAdaptive();
    this.trackAutoQualityUpgrade();
    try {
      await this.restoreAudioRelayVideo(generation);
      if (generation !== this.generation) {
        return;
      }
      // shorts 的种子格式集只在 startSabrSession 内局部使用（不入 sabrVideoFormats），
      // 且 /shorts 页 sample 恒 undefined，休眠条件以 shorts 会话本身为准：
      // 休眠后 WebView 渲染进程不轮询不渲染，不再与原生下载抢资源。
      const skipWebPoll = this.usesNativePlayback() && this.nativeVisible && !!this.sabrLike() &&
        this.sourceIdled && this.duration > 0 &&
        (this.sabrVideoFormats.length > 0 || this.initialVideo.shorts);
      if (skipWebPoll && !this.subtitleBusy) {
        this.setWebRenderActive(false);
      } else if (this.initialVideo.shorts && this.sabrLike() && attempt % 8 === 0) {
        // 页内播放器可能在会话激活后才起（replay 秒开 vs /shorts 页慢加载），
        // 周期补暂停直至 WebView 休眠接管。
        this.pauseShortsPagePlayer();
      }
      // 页面 JS 线程繁忙时 runJavaScript 可长时间不返回（r19/r20 各出现一次 5s 级
      // relay→mpv 停顿），2s 竞赛超时后本 tick 以无 sample 继续，pump/早启不饿死。
      const sample = skipWebPoll ? undefined : decodePlayer(await Promise.race([
        this.controller.runJavaScript(READ_PLAYER),
        new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
          setTimeout(() => {
            reject(new Error('player read timeout'));
          }, 2000);
        })
      ]).catch(() => ''));
      if (generation !== this.generation) {
        return;
      }
      if (sample?.state === 1 && this.metricsWebPlayAt === 0) {
        this.metricsWebPlayAt = Date.now();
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
        const sabrHolds = mode === 'rolling' && (!!this.sabrLike() || this.sabrStarting ||
          (!this.sabrFailed && Date.now() < this.sabrHoldUntil));
        if (feedWindow && this.sabrLike()) {
          this.pumpMediaSession(generation);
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
          this.durationTrusted = true;
        } else if (this.duration <= 0) {
          // Shorts 原生播放：/watch 被 302 到 /shorts/<id>，无 videoLinkPlayer，
          // sample 恒为 undefined，时长改由 mpv demuxer 提供（否则进度条钉死
          // 100%、拖动/点击进度禁用、历史与进度记录全部失效）。
          // 已知正确时长（正常视频来自 getDuration）不得被中继 demuxer 时长
          // 覆盖：skipWebPoll 期间 sample 也为 undefined，而 SABR 增长中继的
          // demuxer 时长只是当前已发布的分片窗口（实测几十秒/几秒），覆盖会
          // 把全片时长毒化（进度条总长变成"一分钟或几秒"）。仅在时长未知时回填。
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
            // libmpv 会永远停在冻结首帧。此处每个 poll 周期（启动期 250ms /
            // 起播后 500ms）直接复查放行条件，releaseEarlyNative 幂等且自带门控。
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
        } else if (this.unskippableAdBlocksStartup(sample, elapsedMs)) {
          // 不可跳贴片卡住启动：提前走静默重载，不等到 21s 零分片超时。
          hilog.warn(0x0, TAG, 'Unskippable pre-roll ad; early silent reload');
          this.failNativePlayback(true);
          return;
        } else if (sample?.state === 1 && sample.seconds > 0.5 &&
          elapsedMs >= (this.previousQuality !== undefined ? 22500 : 20000)) {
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
          if (sample.duration > 0) {
            this.duration = sample.duration;
            this.durationTrusted = true;
          }
          this.isPlaying = true;
        } else if ((sample?.state !== 1 || (sample?.seconds ?? 0) <= 0.5) &&
          elapsedMs >= this.loadAbandonBudgetMs()) {
          // 批3：无任何播放迹象（原生未接管、网页未在播）时提前放弃进重载/错误链路。
          // 网页已在播（state=1 且出画>0.5s）时绝不放弃：种子捕获/会话建立可能
          // 仍在推进，12s 掐断只会推倒重来（v2.1.1 实测 VodoeEIfcbA/ZuSnj8lUlUg
          // 在 state=1 下被连续放弃，静默重载 3 轮、30~36s 才出画）。此态留给
          // 20s/22.5s 的 keep-web 分支兜底。
          const lastError = sample && sample.error !== undefined ? sample.error : -1;
          hilog.warn(0x0, TAG, 'Load abandoned at %{public}d ms; state=%{public}d error=%{public}d reloads=%{public}d',
            elapsedMs, sample ? sample.state : -1, lastError, this.nativeLoadRetries);
          this.failNativePlayback();
          return;
        }
        this.timer = setTimeout(() => this.pollPlayer(generation, attempt + 1, start, autoplay),
          this.playerPollIntervalMs());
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
            this.metricsFrameAt = Date.now();
            this.logStartupMetrics('web');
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
            this.title || tr('视频', this.uiLocale));
        }
        if (sample.state === 2 && !this.isPaused && !this.officialControls) {
          this.showVideoControls();
        }
        this.isPaused = sample.state === 2;
        this.isWaitingToPlay = sample.state <= 0 || sample.state === 5;
        if (this.resuming && (this.isPlaying || Date.now() >= this.resumeUntil)) {
          this.resuming = false;
        }
        if (sample.duration > 0) {
          this.duration = sample.duration;
          this.durationTrusted = true;
        }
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

  /**
   * 批3 加载放弃预算：无任何播放迹象时放弃进重载/错误链路的墙钟阈值。
   * 种子捕获→MSE 探针兜底需要 20s 种子期限，首轮（未建会话/未失败/未静默重载）
   * 保留 20s/22.5s 防止掐断脏 IP 回退路径；种子链已终结或已进入静默重载后
   * 提前到 12s/13.5s，失败更快暴露错误态+重试入口。
   */
  private loadAbandonBudgetMs(): number {
    if (this.initialVideo.shorts && !this.params?.localPath) {
      // /shorts 页无 videoLinkPlayer、sample 恒 undefined、state=-1 是常态，
      // 看门狗对 shorts 页天然易误杀。v2.1.3 之前 60s 放宽仅限纯预热 standby，
      // 快速连滑下仍有两个误杀源（v2.1.3 首轮实测）：
      // ①晋升后的 current 捕获进行中（无会话、未失败）按 12s 掐断：页龄超
      //   12s 即静默重载，进行中的捕获被推倒重来（YyQVVLj-dxo 晋升 0.5s 后
      //   被重载，种子被迫延后 ~8s，期间转圈）；
      // ②会话已激活（含缓存重放）的实例页面不再是播放源，12s 看门狗却仍
      //   连环重载（S8HBBblHuFE 靠重放正常播放、页面被连重载 3 次白耗带宽）。
      // 放宽为：捕获进行中（未失败）或会话在手一律 60s；仅 SABR 已败且无
      // 会话（音频-only 页等无望路径）保持紧预算走重载重试链，恢复有界
      // （捕获 20s 截止 → sabrFailed → 立即落入紧预算重载）。
      if (!this.sabrFailed || this.sabrLike()) {
        return 60000;
      }
      return this.previousQuality !== undefined ? 13500 : 12000;
    }
    const seedFallbackPending = !this.sabrLike() && !this.sabrFailed && !this.sabrStarting;
    if (seedFallbackPending && this.nativeLoadRetries === 0) {
      return this.previousQuality !== undefined ? 22500 : 20000;
    }
    return this.previousQuality !== undefined ? 13500 : 12000;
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

  private tapVideo(tapX?: number): void {
    if (this.initialVideo.shorts && !this.minimized) {
      this.tapShorts(tapX);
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

  /**
   * 批4：Shorts 点按交互。单击：overlay 显示时立即收起；隐藏时延迟 ~280ms
   * 显示（给双击判定留窗口）；320ms 内二次点按判为双击——左右半屏 ±5s
   * 快退/快进，取消挂起的 overlay 显示，不影响现有单击语义。
   */
  private tapShorts(tapX?: number): void {
    const now = Date.now();
    if (this.videoControlsVisible) {
      clearTimeout(this.shortsTapShowTimer);
      this.shortsTapShowTimer = -1;
      this.shortsTapAt = 0;
      this.videoControlsVisible = false;
      this.menu = '';
      return;
    }
    if (now - this.shortsTapAt < 320) {
      this.shortsTapAt = 0;
      clearTimeout(this.shortsTapShowTimer);
      this.shortsTapShowTimer = -1;
      this.seekShortsByTap(tapX);
      return;
    }
    this.shortsTapAt = now;
    clearTimeout(this.shortsTapShowTimer);
    this.shortsTapShowTimer = setTimeout(() => {
      this.shortsTapShowTimer = -1;
      this.showVideoControls();
    }, 280);
  }

  /** 批4：双击按半屏方向 ±5s；原生在播时以 mpv 时钟为基准，闪现方向提示。 */
  private seekShortsByTap(tapX?: number): void {
    if (this.duration <= 0) {
      return;
    }
    const areaWidth = this.playerAreaWidth > 0 ? this.playerAreaWidth : this.availableWidth;
    const forward = tapX === undefined || areaWidth <= 0 ? true : tapX >= areaWidth / 2;
    const native = this.nativeMpv();
    const base = native && native.isActive() ? native.currentTime() : this.playbackTime;
    const target = Math.max(0, Math.min(this.duration, base + (forward ? 5 : -5)));
    this.seekPlayback(target);
    this.shortsSeekHint = forward ? '+5s' : '-5s';
    clearTimeout(this.shortsSeekHintTimer);
    this.shortsSeekHintTimer = setTimeout(() => {
      this.shortsSeekHint = '';
      this.shortsSeekHintTimer = -1;
    }, 650);
  }

  private shortsFitsWindow(): boolean {
    return this.initialVideo.shorts === true && !this.minimized && this.availableWidth > 0 &&
      this.availableHeight > 0 && (this.availableWidth >= this.availableHeight) === (this.videoAspect >= 1);
  }

  /** 全屏/沉浸 shorts 时按窗口避让区（状态栏+挖孔）计算头部菜单栏下移量；非沉浸时归零。 */
  private updateHeaderInset(): void {
    const mainWindow = this.avoidWindow;
    if (!mainWindow) {
      return;
    }
    if (!this.fullscreen && !this.shortsImmersive) {
      if (this.headerInsetVp !== 0) {
        this.headerInsetVp = 0;
      }
      return;
    }
    try {
      const systemTop = mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).topRect.height;
      const cutoutTop = mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT).topRect.height;
      const px = Math.max(systemTop, cutoutTop);
      const vp = px > 0 ? Math.ceil(this.getUIContext().px2vp(px)) : 0;
      if (vp !== this.headerInsetVp) {
        this.headerInsetVp = vp;
      }
    } catch (_) {
      // 避让区查询失败：保持现有偏移。
    }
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
          this.avoidWindow = mainWindow;
          this.updateHeaderInset();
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

  /** 全屏普通视频页销毁时的兜底：仅复位窗口（竖屏、显示系统栏），不触碰页面 UI 状态。 */
  private restorePortraitWindow(): void {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      return;
    }
    window.getLastWindow(context).then(async mainWindow => {
      await mainWindow.setWindowLayoutFullScreen(false);
      await mainWindow.setPreferredOrientation(window.Orientation.UNSPECIFIED);
      await mainWindow.setWindowSystemBarEnable(['status', 'navigation']);
    }).catch(() => {
      // 窗口恢复失败：保持现状，后续进入/退出全屏时 setFullscreen 会重新同步窗口。
    });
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
        await mainWindow.setPreferredOrientation((this.initialVideo.shorts || this.livePortrait) &&
          this.videoAspect < 1 ? window.Orientation.PORTRAIT : window.Orientation.LANDSCAPE);
      } else {
        await mainWindow.setPreferredOrientation(this.initialVideo.shorts ?
          window.Orientation.AUTO_ROTATION_RESTRICTED : window.Orientation.UNSPECIFIED);
        await mainWindow.setWindowSystemBarEnable(immerseShort ? [] : ['status', 'navigation']);
      }
      this.avoidWindow = mainWindow;
      this.updateHeaderInset();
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
    if (this.fullscreen && this.liveChatOpen) {
      this.closeLiveChat();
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
      }.width(36).height(36).backgroundColor(this.glassOn() ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.glassOn() ? this.transportGlass : undefined)
        .accessibilityText(this.fullscreen ? tr('退出全屏', this.uiLocale) : tr('返回', this.uiLocale)).onClick(() => this.handleBack())
      Blank()
      if (this.officialControls && !this.usingDirectPlayer) {
        Button(tr('返回应用控件', this.uiLocale), { type: ButtonType.Capsule })
          .height(34).fontSize(12).fontColor(SURFACE)
          .backgroundColor(this.glassOn() ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.glassOn() ? this.transportGlass : undefined)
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
      }.width(68).height(68).backgroundColor(this.glassOn() ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.glassOn() ? this.playGlass : undefined)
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
          .onClick(() => {
            // 与普通视频标题翻译同源：已有译文时点按在译文/原文间切换
            // （对应"显示原文/显示翻译"）；自动翻译关闭且尚无译文时点按
            // 手动翻译（对应普通视频的"翻译"按钮）。
            if (this.titleTranslation) {
              this.toggleTitleOriginal()
            } else if (!this.autoTranslate) {
              this.scheduleTitleTranslation(true)
            }
          })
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
          label: this.downloading ? this.downloadPercent.toString() + '%' : tr('下载', this.uiLocale), spoken: tr('下载', this.uiLocale),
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
            if (this.metricsAttachAt === 0) {
              this.metricsAttachAt = Date.now();
            }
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
            (this.usesNativePlayback() && this.nativeVisible && !!this.sabrLike()) ? Visibility.Hidden : Visibility.Visible)
          .accessibilityLevel(this.usesNativePlayback() ? 'no-hide-descendants' : 'auto')
          .hitTestBehavior(this.usesNativePlayback() ? HitTestMode.None : HitTestMode.Default)
          .parallelGesture(TapGesture({ distanceThreshold: this.initialVideo.shorts ? 6 : undefined })
            .onAction((event: GestureEvent) =>
              this.tapVideo(event.fingerList.length > 0 ? event.fingerList[0].localX : undefined)))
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
            .gesture(TapGesture({ distanceThreshold: this.initialVideo.shorts ? 6 : undefined })
              .onAction((event: GestureEvent) => {
                const tapX = event.fingerList.length > 0 ? event.fingerList[0].localX : undefined;
                if (this.minimized) {
                  this.minimized = false;
                  this.showVideoControls();
                } else if (this.initialVideo.shorts) {
                  this.tapVideo(tapX);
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
        if (this.playerError && !this.minimized && !this.standby) {
          // 批3：加载失败错误态+重试入口在播放器区内展示（原来仅 Shorts/本地）。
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
      if (this.initialVideo.shorts && !this.minimized && !this.systemPip && !this.standby &&
        !this.videoControlsVisible && this.duration > 0) {
        // 批4：YouTube Shorts 风格底部常显细进度条；overlay 打开时让位给完整进度条。
        Stack({ alignContent: Alignment.Start }) {
          Column().width('100%').height(2).backgroundColor('#40FFFFFF')
          Column().width((this.duration > 0 ?
            Math.min(100, Math.max(0, this.playbackTime / this.duration * 100)).toFixed(1) : '0') + '%')
            .height(2).backgroundColor(SURFACE)
        }.width('100%').height(2).hitTestBehavior(HitTestMode.None).zIndex(2)
          .accessibilityText(tr('播放进度', this.uiLocale))
      }
      if (this.initialVideo.shorts && !this.minimized && !this.standby && this.shortsSeekHint.length > 0) {
        // 批4：双击 ±5s 方向提示（约 0.65s 自动消失）。
        Text(this.shortsSeekHint).fontSize(15).fontWeight(FontWeight.Bold).fontColor(SURFACE)
          .padding({ left: 14, right: 14, top: 6, bottom: 6 })
          .backgroundColor('#66000000').borderRadius(16)
          .hitTestBehavior(HitTestMode.None).zIndex(3)
      }
      if (!this.minimized && (this.videoControlsVisible || this.officialControls || this.usingDirectPlayer ||
        this.playerError)) {
        Navigation()
          .mode(NavigationMode.Stack)
          .titleMode(NavigationTitleMode.Mini)
          .hideBackButton(true)
          .hideToolBar(true)
          .title({ builder: this.videoHeader, height: 42 }, { backgroundColor: Color.Transparent })
          .height(42).width('100%').position({ x: 0, y: 25 + this.headerInsetVp }).backgroundColor(Color.Transparent)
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
          .margin({
            bottom: (this.videoControlsVisible ? 48 : 12) + (this.fullscreen ? 4 : 0) +
              (this.livePortraitBarActive() ? 46 : 0)
          })
          .hitTestBehavior(HitTestMode.None).zIndex(2)
      }
      if (this.livePortraitBarActive()) {
        // 竖屏直播沉浸：抖音式底部聊天入口 + 弹幕开关。
        Row({ space: 10 }) {
          Button({ type: ButtonType.Capsule }) {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.message')).fontSize(15).fontColor(['#B3FFFFFF'])
              Text(tr('说点什么…', this.uiLocale)).fontSize(13).fontColor('#B3FFFFFF').maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }.constraintSize({ maxWidth: 190 })
          }.height(38).padding({ left: 14, right: 18 }).backgroundColor(PLAYER_LEGACY_SCRIM)
            .accessibilityText(tr('打开直播聊天', this.uiLocale))
            .onClick(() => this.openLiveChat())
          Button(tr('弹幕', this.uiLocale), { type: ButtonType.Capsule })
            .height(38).fontSize(13)
            .fontColor(this.liveOverlayOn ? SURFACE : '#B3FFFFFF')
            .backgroundColor(this.liveOverlayOn ? this.accent : PLAYER_LEGACY_SCRIM)
            .accessibilityText(tr('弹幕', this.uiLocale) + (this.liveOverlayOn ? ' ✓' : ''))
            .onClick(() => this.toggleLiveOverlay())
        }.width('100%').justifyContent(FlexAlign.Start)
          .padding({ left: 12, right: 12 }).margin({ bottom: 16 }).zIndex(2)
      }
      if (this.livePortrait && this.fullscreen && this.liveChat && !this.minimized && !this.standby &&
        !this.systemPip && !this.videoControlsVisible && !this.commentsOpen && !this.officialControls &&
        !this.usingDirectPlayer) {
        // 竖屏直播沉浸：左上角常显 LIVE 徽标 + 实时观看人数。
        Row({ space: 7 }) {
          Text('LIVE').fontSize(10).fontWeight(FontWeight.Bold).fontColor(SURFACE)
            .backgroundColor('#E62E2E').borderRadius(4).padding({ left: 5, right: 5, top: 2, bottom: 2 })
          if (this.liveViewers) {
            Text(this.liveViewers).fontSize(11).fontColor('#CCFFFFFF').maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: 150 })
              .accessibilityText(this.liveViewers)
          }
        }.alignItems(VerticalAlign.Center)
          .padding({ left: 6, right: 9, top: 4, bottom: 4 })
          .backgroundColor('#40000000').borderRadius(13)
          .position({ x: 12, y: this.headerInsetVp + 10 }).zIndex(2)
          .hitTestBehavior(HitTestMode.None)
      }
      if (this.subtitleText && (this.subtitlesEnabled || this.subtitleAutoOn) && !this.minimized) {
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
          .offset({ x: this.clampedSubtitleOffsetX(), y: -this.clampedSubtitleLift() })
          .zIndex(2)
          .onClick(() => this.showVideoControls())
          .gesture(PanGesture({ fingers: 1, distance: 2 })
            .onActionStart((event: GestureEvent) => {
              this.subtitleDragging = true;
              this.subtitleLiftDragOrigin = this.subtitleLift;
              this.subtitleOffsetXDragOrigin = this.subtitleOffsetX;
            })
            .onActionUpdate((event: GestureEvent) => {
              this.subtitleLift = this.clampSubtitleLift(this.subtitleLiftDragOrigin - event.offsetY);
              this.subtitleOffsetX = this.clampSubtitleOffsetX(this.subtitleOffsetXDragOrigin + event.offsetX);
            })
            .onActionEnd(() => {
              this.subtitleDragging = false;
              this.subtitleLift = this.clampSubtitleLift(this.subtitleLift);
              this.subtitleOffsetX = this.clampSubtitleOffsetX(this.subtitleOffsetX);
              AppStorage.setOrCreate('subtitleLift', this.subtitleLift);
              AppStorage.setOrCreate('subtitleOffsetX', this.subtitleOffsetX);
            })
            .onActionCancel(() => {
              this.subtitleDragging = false;
            }))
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
            !this.commentsOpen && !this.menu && !this.dragging && !this.subtitleDragging) {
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
          } else if (event && !this.dragging && !this.subtitleDragging &&
            (!this.initialVideo.shorts || this.minimized)) {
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
    .backgroundColor(this.glassOn() ? Color.Transparent : $r('app.color.popup_material'))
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
    this.subtitleAutoOn = false;
    this.activeSubtitleTrack = undefined;
    this.stopSubtitleTimer();
    if (!this.subtitlesEnabled) {
      // 用户偏好为关：先做轻量语言检测，仅非本应用语言视频自动开启（本视频）。
      this.detectForeignSubtitles(id, seq);
      return;
    }
    this.startSubtitlePreparation(id, seq);
  }

  /** 字幕开启后的完整准备流程（用户偏好开启，或外语视频检测后自动开启）。 */
  private startSubtitlePreparation(id: string, seq: number): void {
    this.subtitleBusy = true;
    hilog.info(0x0, TAG, 'prepareSubtitles for %{public}s', id);
    const cookie = this.youtubeCookie();
    const webViewPost = (url: string, jsonBody: string): Promise<string> => this.postViaMainWebView(url, jsonBody);
    const webViewPlayerCaptions = (): Promise<string> => this.evalInMainWebView(
      '(function(){try{var p=document.getElementById("movie_player");'
      + 'if(p&&p.getPlayerResponse){var c=p.getPlayerResponse().captions;'
      + 'if(c&&c.playerCaptionsTracklistRenderer){return JSON.stringify(c.playerCaptionsTracklistRenderer);}}}'
      + 'catch(e){}return ""})()');
    fetchSubtitleTracks(id, cookie, webViewPost, webViewPlayerCaptions).then((tracks: SubtitleTrack[]) => {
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

  /**
   * 字幕偏好关闭时检测视频原声语言：非本应用语言视频仅本视频自动开启字幕。
   * 只用主 WebView 页内播放器的 captions eval（零额外网络请求）；
   * 用户本次会话内显式关闭过字幕则不再自动开（subtitleForeignAutoOff 会话级抑制）。
   */
  private async detectForeignSubtitles(id: string, seq: number): Promise<void> {
    if (AppStorage.get<boolean>('subtitleForeignAutoOff') === true) {
      return;
    }
    for (let attempt = 0; attempt < 12 && seq === this.subtitleSeq && id === this.subtitleVideoId; attempt++) {
      const raw = await this.evalInMainWebView(
        '(function(){try{var p=document.getElementById("movie_player");'
        + 'if(p&&p.getPlayerResponse){var c=p.getPlayerResponse().captions;'
        + 'if(c&&c.playerCaptionsTracklistRenderer){return JSON.stringify(c.playerCaptionsTracklistRenderer);}}}'
        + 'catch(e){}return ""})()').catch(() => '');
      if (seq !== this.subtitleSeq || id !== this.subtitleVideoId) {
        return;
      }
      if (raw.length > 0) {
        const lang = detectOriginalTrackLanguage(raw);
        if (lang.length > 0 && !isSameSubtitleLanguage(lang, this.uiLocale)) {
          hilog.info(0x0, TAG, 'Foreign video %{public}s lang=%{public}s; auto-enabling subtitles', id, lang);
          this.subtitleAutoOn = true;
          this.startSubtitlePreparation(id, seq);
        }
        return;
      }
      await new Promise<void>(resolve => { setTimeout(resolve, 700); });
    }
  }

  /** 字幕上移量钳制：0（原位，防遮挡边距生效）到播放器顶部减安全余量。 */
  private clampSubtitleLift(lift: number): number {
    const areaHeight = this.playerAreaHeight > 0 ? this.playerAreaHeight : this.availableHeight;
    const maxLift = Math.max(0, areaHeight - 80);
    return Math.min(Math.max(0, lift), maxLift);
  }

  private clampedSubtitleLift(): number {
    return this.clampSubtitleLift(this.subtitleLift);
  }

  /** 字幕横移钳制：以水平居中为原点，左右限制在播放器区域内。 */
  private clampSubtitleOffsetX(offsetX: number): number {
    const areaWidth = this.playerAreaWidth > 0 ? this.playerAreaWidth : this.availableWidth;
    const maxX = Math.max(0, areaWidth / 2 - 50);
    return Math.min(Math.max(-maxX, offsetX), maxX);
  }

  private clampedSubtitleOffsetX(): number {
    return this.clampSubtitleOffsetX(this.subtitleOffsetX);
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
    if ((!this.subtitlesEnabled && !this.subtitleAutoOn) || !this.canFetchViaMainWebView()) {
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
    this.subtitleAutoOn = false;
    const seq = ++this.subtitleSeq;
    this.subtitleCues = [];
    this.subtitleText = '';
    this.subtitleTrackLabel = '';
    this.activeSubtitleTrack = undefined;
    this.subtitleFailed = false;
    if (this.subtitleTracks.length === 0) {
      // 字幕偏好关闭期间未抓取过轨道（首次开启）：走完整准备流程。
      if (this.params?.id) {
        this.prepareSubtitles(this.params.id);
      } else {
        this.subtitleFailed = true;
      }
      return;
    }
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
    this.subtitleAutoOn = false;
    // 用户显式关闭：本次会话内不再对任何视频自动开启字幕。
    AppStorage.setOrCreate('subtitleForeignAutoOff', true);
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
    if (this.subtitleCues.length === 0 || (!this.subtitlesEnabled && !this.subtitleAutoOn)) {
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
      } else if ((!this.subtitlesEnabled && !this.subtitleAutoOn) || this.subtitleCues.length === 0) {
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
    .backgroundColor(this.glassOn() ? Color.Transparent : $r('app.color.popup_material'))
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
        Text(label).fontSize(13).fontColor(INK).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Blank()
        if (this.isQualityOptionSelected(value)) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(14).fontColor([this.accent])
        }
      }.width('100%')
    }.height(30).width('100%')
      .accessibilityText(label + (this.isQualityOptionSelected(value) ? tr('，已选中', this.uiLocale) : ''))
      .onClick(() => this.choosePlaybackQuality(value))
  }

  /** 画质菜单双列拆分：0=左列（前一半），1=右列（后一半）。 */
  private qualityMenuColumn(column: number): SettingChoice[] {
    const half = Math.ceil(this.supportedQualities.length / 2);
    return column === 0 ? this.supportedQualities.slice(0, half) :
      this.supportedQualities.slice(half);
  }

  @Builder
  qualityMenu() {
    Column({ space: 4 }) {
      Text(this.nativeVideoHeight > 0 ? tr('当前画质 · ', this.uiLocale) + this.currentQualityLabel() : tr('画质', this.uiLocale))
        .fontSize(16).fontWeight(FontWeight.Medium).fontColor(INK).margin({ bottom: 4 })
      this.qualityOption('auto', tr('自动', this.uiLocale))
      Scroll() {
        Row({ space: 2 }) {
          Column({ space: 2 }) {
            ForEach(this.qualityMenuColumn(0), (option: SettingChoice) => {
              this.qualityOption(option.value, option.label)
            }, (option: SettingChoice) => option.value)
          }.layoutWeight(1)
          Column({ space: 2 }) {
            ForEach(this.qualityMenuColumn(1), (option: SettingChoice) => {
              this.qualityOption(option.value, option.label)
            }, (option: SettingChoice) => option.value)
          }.layoutWeight(1)
        }
      }.width('100%').constraintSize({ maxHeight: this.qualityMenuMaxHeight() }).scrollBar(BarState.Auto)
      if (this.supportedQualities.length === 0) {
        Text(tr('等待片源提供可选清晰度', this.uiLocale)).fontSize(12).fontColor(SECONDARY)
      }
    }.width(236).padding(12).borderRadius(24)
    .backgroundColor(this.glassOn() ? Color.Transparent : $r('app.color.popup_material'))
  }

  /** 画质菜单滚动区高度：随播放器区域自适应（锚点在顶部 header，向下弹出），防竖屏溢出屏幕。 */
  private qualityMenuMaxHeight(): number {
    const areaHeight = this.playerAreaHeight > 0 ? this.playerAreaHeight : this.availableHeight;
    return Math.max(120, Math.min(320, areaHeight - 90));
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
        systemMaterial: this.glassOn() ? this.menuGlass : undefined,
        onStateChange: event => { if (!event.isVisible && this.menu === 'quality') { this.menu = ''; } }
      })
    Button(this.rate.toString() + '×', { type: ButtonType.Capsule }).height(40).padding({ left: 9, right: 9 }).fontSize(13)
      .fontColor(SURFACE).backgroundColor(Color.Transparent)
      .enabled(this.playerReady).accessibilityText(tr('播放速度', this.uiLocale))
      .onClick(() => { this.menu = 'speed'; })
      .bindPopup(this.menu === 'speed', {
        builder: this.speedMenu, placement: Placement.Bottom, enableArrow: false,
        systemMaterial: this.glassOn() ? this.menuGlass : undefined,
        onStateChange: event => { if (!event.isVisible && this.menu === 'speed') { this.menu = ''; } }
      })
    Button('CC', { type: ButtonType.Capsule }).height(40).padding({ left: 9, right: 9 }).fontSize(13).fontColor(SURFACE)
      .backgroundColor(Color.Transparent).enabled(this.playerReady)
      .accessibilityText(tr('字幕', this.uiLocale)).onClick(() => { this.menu = 'cc'; })
      .bindPopup(this.menu === 'cc', {
        builder: this.captionsMenu, placement: Placement.Bottom, enableArrow: false,
        systemMaterial: this.glassOn() ? this.menuGlass : undefined,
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
    }.height(42).borderRadius(21).backgroundColor(this.glassOn() ? Color.Transparent : PLAYER_LEGACY_SCRIM).systemMaterial(this.glassOn() ? this.transportGlass : undefined)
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
    if (!context || !this.params?.id || this.liveChat) {
      this.showPipMessage(tr('此视频暂时无法下载', this.uiLocale));
      return;
    }
    if (this.duration <= 0) {
      // 起播中点下载：时长尚未上报（视频仍可下载，隐藏页自会取时长），
      // 最多等 10s 再放行/拒绝，避免"刚进页点下载即被拒"。
      this.showPipMessage(tr('正在准备下载…', this.uiLocale));
      this.awaitDownloadReady(context, 0);
      return;
    }
    this.startVideoDownload(context);
  }

  private awaitDownloadReady(context: common.UIAbilityContext, attempt: number): void {
    if (this.videoDownload || !this.params?.id) {
      return;
    }
    if (this.duration > 0) {
      this.startVideoDownload(context);
      return;
    }
    if (attempt >= 20 || this.liveChat) {
      this.showPipMessage(tr('此视频暂时无法下载', this.uiLocale));
      return;
    }
    setTimeout(() => this.awaitDownloadReady(context, attempt + 1), 500);
  }

  private startVideoDownload(context: common.UIAbilityContext): void {
    const id = this.params?.id;
    if (!id) {
      this.showPipMessage(tr('此视频暂时无法下载', this.uiLocale));
      return;
    }
    // shorts 已完整缓存（播放期写透落盘）时零网络直拷；否则要求本视频的原生 SABR 上下文。
    const cached = this.initialVideo.shorts ? cachedShortsMedia(context.cacheDir, id) : undefined;
    if (!cached && (this.sabrDlVideoId !== id || !this.sabrDlSeed || !this.sabrDlSpec)) {
      hilog.info(0x0, 'Downloads', 'download unavailable: no native context for %{public}s', id);
      this.showPipMessage(tr('此视频暂时无法下载', this.uiLocale));
      return;
    }
    this.downloading = true;
    this.downloadPercent = 0;
    hilog.info(0, 'Downloads', 'Download started (native SABR) cached=%{public}s', cached ? 'yes' : 'no');
    this.videoDownload = new VideoDownload(context);
    this.runNativeDownload(id, this.duration, cached);
  }

  private async runNativeDownload(id: string, durationSec: number, cachedPath: string | undefined): Promise<void> {
    const task = this.videoDownload;
    if (!task) {
      return;
    }
    const source: SabrDownloadSource = {
      seed: cachedPath ? undefined : this.sabrDlSeed,
      umpUrl: cachedPath ? undefined : this.sabrDlUrl,
      ua: cachedPath ? undefined : this.sabrDlUa,
      spec: cachedPath ? undefined : this.sabrDlSpec,
      cachedMediaPath: cachedPath
    };
    try {
      const saved = await task.save(source, id, this.title, this.channel, durationSec, (percent: number) => {
        this.downloadPercent = percent;
      });
      if (saved) {
        hilog.info(0, 'Downloads', 'Download saved in private storage');
        this.showPipMessage(tr('已保存到「我的」→「下载」', this.uiLocale));
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0, 'Downloads', 'Download did not complete: %{public}s', err.message ?? String(error));
      this.showPipMessage(tr('无法完成此视频的下载', this.uiLocale));
    } finally {
      if (this.videoDownload === task) {
        this.downloading = false;
        this.videoDownload = undefined;
      }
    }
  }

  /** B 站风格等宽互动按钮：点赞/点踩/翻译/下载。必须单对象字面量传参（按引用），状态变化才会刷新。 */
  @Builder
  pillAction(opt: PillActionOption) {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        SymbolGlyph(opt.symbol).fontSize(17).fontColor([opt.active ? this.accent : INK])
        if (opt.label) {
          Text(opt.label).fontSize(12).fontColor(opt.active ? this.accent : INK).maxLines(1)
        }
      }
    }.layoutWeight(1).height(40).backgroundColor(PALE)
      .accessibilityText(opt.spoken).onClick(opt.run)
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
      Column({ space: 2 }) {
        Text(this.channel).fontSize(15).fontWeight(FontWeight.Medium).fontColor(INK)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.subscriberCount) {
          Text(this.subscriberCount).fontSize(11).fontColor(SECONDARY)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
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

  /** 简介块：标题 + 复制按钮 + 描述全文。 */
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
        .maxLines(9999)
        .copyOption(CopyOptions.LocalDevice)
      if (this.descriptionTranslation) {
        Button(this.descriptionShowOriginal ? tr('显示翻译', this.uiLocale) : tr('显示原文', this.uiLocale),
          { buttonStyle: ButtonStyleMode.TEXTUAL })
          .fontSize(12).height(30).padding({ left: 0, right: 8 }).fontColor(SECONDARY)
          .onClick(() => this.toggleDescriptionOriginal())
      }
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
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
              SymbolGlyph($r('sys.symbol.arrowshape_turn_up_right')).fontSize(15).fontColor([SECONDARY])
            }.width(32).height(32).accessibilityText(tr('在浏览器打开', this.uiLocale))
              .onClick(() => this.openOfficialVideo())
          }.width('100%').alignItems(VerticalAlign.Top)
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
            this.pillAction({
              symbol: this.liked ? $r('sys.symbol.hand_thumbsup_fill') : $r('sys.symbol.hand_thumbsup'),
              label: this.likes ? this.likes : tr('点赞', this.uiLocale),
              spoken: this.liked ? tr('取消点赞', this.uiLocale) : tr('点赞', this.uiLocale),
              active: this.liked,
              run: () => this.interact('like')
            })
            this.pillAction({
              symbol: this.disliked ? $r('sys.symbol.hand_thumbsdown_fill') : $r('sys.symbol.hand_thumbsdown'),
              label: tr('点踩', this.uiLocale),
              spoken: this.disliked ? tr('取消点踩', this.uiLocale) : tr('点踩', this.uiLocale),
              active: this.disliked,
              run: () => this.interact('dislike')
            })
            this.pillAction({
              symbol: $r('sys.symbol.translate'),
              label: this.titleTranslationBusy ? tr('翻译中…', this.uiLocale) :
              (this.titleTranslation ? (this.titleShowOriginal ? tr('译文', this.uiLocale) : tr('原文', this.uiLocale)) :
              tr('翻译', this.uiLocale)),
              spoken: tr('翻译', this.uiLocale),
              active: !!this.titleTranslation && !this.titleShowOriginal,
              run: () => {
                if (this.titleTranslation) {
                  this.toggleTitleOriginal()
                  // 与首次翻译联动一致：恢复/再显译文时简介跟随标题。
                  this.descriptionShowOriginal = this.titleShowOriginal
                } else {
                  this.scheduleTitleTranslation(true)
                }
              }
            })
            this.pillAction({
              symbol: this.downloading ? $r('sys.symbol.xmark') : $r('sys.symbol.arrow_down_to_line'),
              label: this.downloading ? this.downloadPercent.toString() + '%' : tr('下载', this.uiLocale),
              spoken: this.downloading ? tr('取消', this.uiLocale) : tr('下载', this.uiLocale),
              active: this.downloading,
              run: () => {
                if (this.downloading) {
                  this.videoDownload?.cancel()
                } else {
                  this.requestVideoDownload()
                }
              }
            })
          }.width('100%')
          if (this.channel) {
            this.channelCard()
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
      .backgroundColor(this.glassOn() ? Color.Transparent : $r('app.color.comment_material'))
      .systemMaterial(this.glassOn() ? this.commentGlass : undefined)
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
              this.retryNativeDetailsViaRelay();
              return;
            }
            // 批4：Shorts 的 /watch 被 302 到 /shorts/<id>——watch DOM 不存在，
            // 但页面仍是 www.youtube.com 同源、登录态：标记 relay 可用并消费
            // 挂起的原生详情重试（评论 token/点赞参数经此就位）。
            if (event?.url.startsWith(EMBED_ORIGIN + '/shorts/')) {
              this.relayReady = true;
              this.retryNativeDetailsViaRelay();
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
      if (this.fullscreen && this.livePortrait && this.liveChatOpen && !this.minimized && !this.systemPip) {
        // 竖屏直播沉浸：底部弹出的实时聊天面板，可观看也可发言。
        Column() {
          this.liveChatPanel(true)
        }.width('100%').height('62%').borderRadius({ topLeft: 24, topRight: 24 })
          .clip(true).backgroundColor($r('app.color.page_surface')).zIndex(7)
      }
    }.width('100%').height('100%')
  }
}
