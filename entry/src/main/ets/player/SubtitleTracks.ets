/*
 * YouTube 字幕轨道抓取与选轨。
 * 参考 YourPipe（SubtitleTranslate / DownloadManager.fetchSubtitleAsSrt）：
 * - 从 watch 页 ytInitialPlayerResponse 提取 captionTracks；
 * - 有本应用语言的源字幕轨则直接使用（中文包含简体 zh-Hans/zh-CN 与
 *   繁体 zh-Hant/zh-TW/zh-HK，简繁互通）；
 * - 没有则构造 tlang 自动翻译轨（YouTube timedtext 服务端 Google 机器翻译）。
 */

import { http } from '@kit.NetworkKit';
import { tr } from '../i18n/UiLanguage';
import { hilog } from '../utils/AppHilog';
import { BusinessError } from '@kit.BasicServicesKit';
import { ProxyHttp } from '../network/ProxyHttp';
import { youtubeLocalizedUrl } from './PlaybackPreferences';
import { SubtitleCue, parseJson3Subtitles, parseVttSubtitles } from './SubtitleParser';

const TAG = 'Subtitles';
const WATCH_URL = 'https://www.youtube.com/watch?v=';
const INNERTUBE_ANDROID_URL = 'https://www.youtube.com/youtubei/v1/player?key=';
const INNERTUBE_ANDROID_VERSION = '20.10.38';
const INNERTUBE_API_KEY_DEFAULT = 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8';
const DESKTOP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/120.0.0.0 Safari/537.36';

export interface SubtitleTrack {
  url: string;
  languageCode: string;
  name: string;
  kind: string;
  isTranslatable: boolean;
  autoTranslated: boolean;
  /** 与视频默认（原声）音轨对应的字幕轨，翻译源轨优先取它。 */
  isOriginalAudio: boolean;
}

interface TrackNameRun {
  text?: string;
}

interface TrackName {
  simpleText?: string;
  runs?: TrackNameRun[];
}

interface CaptionTrackRaw {
  baseUrl?: string;
  languageCode?: string;
  kind?: string;
  isTranslatable?: boolean;
  name?: TrackName;
}

interface AudioTrackRaw {
  captionTrackIndices?: number[];
  defaultCaptionTrackIndex?: number;
  hasOriginalAudio?: boolean;
}

interface CaptionTracklistRenderer {
  captionTracks?: CaptionTrackRaw[];
  audioTracks?: AudioTrackRaw[];
}

interface CaptionsRaw {
  playerCaptionsTracklistRenderer?: CaptionTracklistRenderer;
}

interface PlayerResponseRaw {
  captions?: CaptionsRaw;
  playabilityStatus?: InnertubePlayability;
  videoDetails?: VideoDetailsRaw;
}

interface VideoDetailsRaw {
  videoId?: string;
  title?: string;
}

interface InnertubePlayability {
  status?: string;
  reason?: string;
}

interface InnertubePlayerResponse {
  captions?: CaptionsRaw;
  playabilityStatus?: InnertubePlayability;
}

interface InnerTubeClient {
  clientName: string;
  clientVersion: string;
  hl: string;
  gl: string;
}

interface InnerTubeContext {
  client: InnerTubeClient;
}

interface InnerTubeRequest {
  context: InnerTubeContext;
  videoId: string;
  contentCheckOk: boolean;
  racyCheckOk: boolean;
}

/** WebView 会话 cookie（youtube.com）补齐 SOCS 同意 cookie 后作为请求 Cookie 头。 */
export function buildYoutubeCookie(rawCookie: string): string {
  const cookie = rawCookie.trim();
  if (cookie.length === 0) {
    return 'SOCS=CAISAiAD';
  }
  if (cookie.includes('SOCS=')) {
    return cookie;
  }
  return `${cookie}; SOCS=CAISAiAD`;
}

async function fetchTextBody(url: string, cookie: string): Promise<string> {
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'User-Agent': DESKTOP_UA,
      'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
      'Upgrade-Insecure-Requests': '1',
      'Cookie': cookie
    };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: headers,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 8000,
      readTimeout: 20000
    };
    ProxyHttp.applyProxyToOptions(options, url);
    const response = await client.request(url, options).catch((error: BusinessError) => Promise.reject(error));
    if (response.responseCode !== 200) {
      throw new Error('http ' + response.responseCode);
    }
    return typeof response.result === 'string' ? response.result : '';
  } finally {
    client.destroy();
  }
}

/** 从 HTML 中花括号配对提取完整 JSON 对象文本。 */
function extractBalancedJson(text: string, start: number): string {
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = start; i < text.length; i++) {
    const ch = text.charAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === '"') {
        inString = false;
      }
      continue;
    }
    if (ch === '"') {
      inString = true;
    } else if (ch === '{') {
      depth++;
    } else if (ch === '}') {
      depth--;
      if (depth === 0) {
        return text.substring(start, i + 1);
      }
    }
  }
  return '';
}

function extractPlayerResponse(html: string): PlayerResponseRaw | undefined {
  const marker = 'ytInitialPlayerResponse';
  let idx = html.indexOf(marker);
  while (idx >= 0) {
    const brace = html.indexOf('{', idx + marker.length);
    if (brace > idx && brace - idx < 200) {
      const json = extractBalancedJson(html, brace);
      if (json.length > 0) {
        try {
          return JSON.parse(json) as PlayerResponseRaw;
        } catch (_) {
          // 尝试下一个出现位置。
        }
      }
    }
    idx = html.indexOf(marker, idx + marker.length);
  }
  return undefined;
}

function readTrackName(name: TrackName | undefined): string {
  if (!name) {
    return '';
  }
  if (name.simpleText && name.simpleText.length > 0) {
    return name.simpleText;
  }
  const runs = name.runs;
  if (runs && runs.length > 0 && typeof runs[0].text === 'string') {
    return runs[0].text as string;
  }
  return '';
}

function extractInnertubeApiKey(html: string): string {
  const match = html.match(/"INNERTUBE_API_KEY":"([a-zA-Z0-9_-]+)"/);
  return match && match.length > 1 ? match[1] : INNERTUBE_API_KEY_DEFAULT;
}

/**
 * 抓取视频的全部字幕轨（含自动生成轨）。
 * watch 页的 captionTracks baseUrl 带 exp=xpe（要求 PoToken，直接拉取 200 空体/429），
 * 因此先抓 watch 页拿 INNERTUBE_API_KEY，再用 ANDROID innertube player 取干净
 * URL 的轨道（参考 youtube-transcript-api：ANDROID 20.10.38 + key）；innertube
 * 失败时回退 watch 页轨道。
 */
export async function fetchSubtitleTracks(videoId: string, cookie: string,
  webViewPost?: (url: string, jsonBody: string) => Promise<string>,
  webViewPlayerCaptions?: () => Promise<string>): Promise<SubtitleTrack[]> {
  const url = youtubeLocalizedUrl(WATCH_URL + encodeURIComponent(videoId) + '&bpctr=9999999999&has_verified=1&hl=en');
  let body = '';
  try {
    body = await fetchTextBody(url, cookie);
  } catch (error) {
    const first = error as BusinessError;
    hilog.warn(0x0, TAG, 'Watch page fetch failed, retrying: %{public}s', first.message ?? `${first.code}`);
    await sleep(1200);
    try {
      body = await fetchTextBody(url, cookie);
    } catch (retryError) {
      const second = retryError as BusinessError;
      hilog.warn(0x0, TAG, 'Watch page fetch retry failed: %{public}s', second.message ?? `${second.code}`);
    }
  }
  let watchTracks: SubtitleTrack[] = [];
  let apiKey = INNERTUBE_API_KEY_DEFAULT;
  if (body.length > 0) {
    hilog.info(0x0, TAG, 'Watch page fetched, bytes=%{public}d cookieLen=%{public}d', body.length, cookie.length);
    apiKey = extractInnertubeApiKey(body);
    const raw = extractPlayerResponse(body);
    const watchRenderer = raw?.captions?.playerCaptionsTracklistRenderer;
    watchTracks = toTracks(watchRenderer?.captionTracks ?? [], originalAudioCaptionIndex(watchRenderer));
    if (watchTracks.length > 0) {
      hilog.info(0x0, TAG, 'Watch page has %{public}d tracks (status=%{public}s), trying innertube for clean urls',
        watchTracks.length, raw?.playabilityStatus?.status ?? '(none)');
    } else {
      hilog.warn(0x0, TAG, 'Watch page has no caption tracks, status=%{public}s video=%{public}s',
        raw?.playabilityStatus?.status ?? '(no pr)', raw?.videoDetails?.videoId ?? '');
    }
  }
  const innertubeTracks = await fetchInnertubeTracks(videoId, apiKey, cookie, webViewPost);
  if (innertubeTracks.length > 0) {
    hilog.info(0x0, TAG, 'Fetched %{public}d subtitle tracks (innertube ANDROID)', innertubeTracks.length);
    return innertubeTracks;
  }
  // watch 页 0 轨 + innertube 被风控（LOGIN_REQUIRED）时的最后来源：页内活动播放器
  // 自己的 playerResponse.captions（与播放同会话，不受出口 IP bot 标记影响）。
  if (watchTracks.length === 0 && webViewPlayerCaptions) {
    try {
      const raw = await webViewPlayerCaptions();
      if (raw.length > 0) {
        const renderer = JSON.parse(raw) as CaptionTracklistRenderer;
        const playerTracks = toTracks(renderer.captionTracks ?? [], originalAudioCaptionIndex(renderer));
        if (playerTracks.length > 0) {
          hilog.info(0x0, TAG, 'Live player captions: %{public}d tracks', playerTracks.length);
          return playerTracks;
        }
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'Live player captions unavailable: %{public}s', err.message ?? `${err.code}`);
    }
  }
  hilog.warn(0x0, TAG, 'Innertube ANDROID unavailable, using %{public}d watch page tracks', watchTracks.length);
  return watchTracks;
}

/** innertube 客户端配置：客户端名/版本 + 端点 URL + UA。 */
interface InnertubeClientConfig {
  name: string;
  version: string;
  url: string;
  ua: string;
  cookie: string;
}

/**
 * innertube player 客户端链（均返回不带 exp=xpe 的干净 captionTracks baseUrl）：
 * 1. ANDROID 20.10.38 @ www.youtube.com（watch 页提取的 key，参考 youtube-transcript-api）；
 * 2. ANDROID_VR 1.60.19 @ youtubei.googleapis.com（yt-dlp 免 PoT 客户端）；
 * 3. IOS 20.26.4 @ youtubei.googleapis.com。
 * 部分出口 IP 会被 www innertube 的 bot 检查标记（LOGIN_REQUIRED），
 * 依次尝试直到有轨道；最后回退主播放器 WebView 页面内 POST。
 */
function innertubeClientConfigs(apiKey: string): InnertubeClientConfig[] {
  const list: InnertubeClientConfig[] = [];
  list.push({
    name: 'ANDROID',
    version: INNERTUBE_ANDROID_VERSION,
    url: `${INNERTUBE_ANDROID_URL}${encodeURIComponent(apiKey)}&prettyPrint=false`,
    ua: DESKTOP_UA,
    cookie: 'SOCS=CAISAiAD'
  });
  list.push({
    name: 'ANDROID_VR',
    version: '1.60.19',
    url: 'https://youtubei.googleapis.com/youtubei/v1/player?key=AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w&prettyPrint=false',
    ua: 'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
    cookie: ''
  });
  list.push({
    name: 'IOS',
    version: '20.26.4',
    url: 'https://youtubei.googleapis.com/youtubei/v1/player?key=AIzaSyB-63vPrdThhKuerbB2N_l7Kwwcxj6yUAc&prettyPrint=false',
    ua: 'com.google.ios.youtube/20.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X)',
    cookie: ''
  });
  return list;
}

function innertubePayload(cfg: InnertubeClientConfig, videoId: string): string {
  const payload: InnerTubeRequest = {
    context: {
      client: {
        clientName: cfg.name,
        clientVersion: cfg.version,
        hl: 'en',
        gl: 'US'
      }
    },
    videoId: videoId,
    contentCheckOk: true,
    racyCheckOk: true
  };
  return JSON.stringify(payload);
}

async function fetchInnertubeTracks(videoId: string, apiKey: string, cookie: string,
  webViewPost?: (url: string, jsonBody: string) => Promise<string>): Promise<SubtitleTrack[]> {
  const configs = innertubeClientConfigs(apiKey);
  for (const cfg of configs) {
    const body = await postInnertubeHttp(cfg, videoId);
    const tracks = parseInnertubeTracks(body, cfg.name);
    if (tracks.length > 0) {
      return tracks;
    }
  }
  if (webViewPost) {
    try {
      const cfg = configs[0];
      const body = await webViewPost(cfg.url, innertubePayload(cfg, videoId));
      hilog.info(0x0, TAG, 'Innertube %{public}s via webview, bytes=%{public}d', cfg.name, body.length);
      const tracks = parseInnertubeTracks(body, cfg.name);
      if (tracks.length > 0) {
        return tracks;
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'Innertube webview post failed: %{public}s', err.message ?? `${err.code}`);
    }
  }
  return [];
}

function parseInnertubeTracks(body: string, clientName: string): SubtitleTrack[] {
  if (body.length === 0) {
    return [];
  }
  try {
    const parsed = JSON.parse(body) as InnertubePlayerResponse;
    const status = parsed.playabilityStatus?.status ?? '(none)';
    const reason = parsed.playabilityStatus?.reason ?? '';
    const renderer = parsed.captions?.playerCaptionsTracklistRenderer;
    const list = renderer?.captionTracks ?? [];
    hilog.info(0x0, TAG, 'Innertube %{public}s status=%{public}s tracks=%{public}d reason=%{public}s',
      clientName, status, list.length, reason);
    return toTracks(list, originalAudioCaptionIndex(renderer));
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'Innertube %{public}s parse failed: %{public}s', clientName, err.message ?? `${err.code}`);
    return [];
  }
}

async function postInnertubeHttp(cfg: InnertubeClientConfig, videoId: string): Promise<string> {
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'User-Agent': cfg.ua
    };
    if (cfg.cookie.length > 0) {
      headers['Cookie'] = cfg.cookie;
    }
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 8000,
      readTimeout: 15000,
      extraData: innertubePayload(cfg, videoId)
    };
    ProxyHttp.applyProxyToOptions(options, cfg.url);
    const response = await client.request(cfg.url, options);
    if (response.responseCode !== 200) {
      hilog.warn(0x0, TAG, 'Innertube %{public}s http %{public}d', cfg.name, response.responseCode);
      return '';
    }
    return typeof response.result === 'string' ? response.result : '';
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'Innertube %{public}s http failed: %{public}s', cfg.name, err.message ?? `${err.code}`);
    return '';
  } finally {
    client.destroy();
  }
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>(resolve => setTimeout(resolve, ms));
}

function toTracks(list: CaptionTrackRaw[], originalIndex: number = -1): SubtitleTrack[] {
  const tracks: SubtitleTrack[] = [];
  let rawIndex = 0;
  for (const item of list) {
    const currentIndex = rawIndex;
    rawIndex++;
    const baseUrl = item.baseUrl ?? '';
    if (!baseUrl.startsWith('https://') && !baseUrl.startsWith('http://')) {
      continue;
    }
    const track: SubtitleTrack = {
      url: baseUrl,
      languageCode: item.languageCode ?? '',
      name: readTrackName(item.name),
      kind: item.kind ?? '',
      isTranslatable: item.isTranslatable === true,
      autoTranslated: false,
      isOriginalAudio: currentIndex === originalIndex
    };
    tracks.push(track);
  }
  return tracks;
}

/**
 * 从 playerCaptionsTracklistRenderer.audioTracks 定位与视频默认（原声）音轨对应的
 * captionTracks 下标：优先 hasOriginalAudio 条目，取其 captionTrackIndices[
 * defaultCaptionTrackIndex]；无 audioTracks 时返回 -1（不标记）。
 */
function originalAudioCaptionIndex(renderer: CaptionTracklistRenderer | undefined): number {
  const audioTracks = renderer?.audioTracks;
  if (!audioTracks || audioTracks.length === 0) {
    return -1;
  }
  let chosen: AudioTrackRaw | undefined =
    audioTracks.find((a: AudioTrackRaw): boolean => a.hasOriginalAudio === true);
  if (!chosen) {
    chosen = audioTracks[0];
  }
  // defaultCaptionTrackIndex 是 captionTracks 数组的直接下标（NewPipe AudioTrack 语义），
  // 不是 captionTrackIndices 的下标；缺失时退回 captionTrackIndices 首项。
  const def = chosen.defaultCaptionTrackIndex;
  if (typeof def === 'number' && def >= 0) {
    return def;
  }
  const indices = chosen.captionTrackIndices ?? [];
  return indices.length > 0 ? indices[0] : -1;
}

/** 语言码归一化用于匹配：zh-CN/zh-HANS→zh-hans；zh-TW/zh-HK/zh-Hant/zh-MO→zh-hant；其余取主码。 */
function normalizeTrackLang(code: string): string {
  const lower = code.trim().toLowerCase().replace(/_/g, '-');
  if (lower === 'zh-cn' || lower === 'zh-hans') {
    return 'zh-hans';
  }
  if (lower === 'zh-tw' || lower === 'zh-hk' || lower === 'zh-hant' || lower === 'zh-mo') {
    return 'zh-hant';
  }
  const dash = lower.indexOf('-');
  return dash > 0 ? lower.substring(0, dash) : lower;
}

/** 是否英文语言轨（en / en-US / en-GB …）。 */
function isEnglishLang(code: string): boolean {
  return normalizeTrackLang(code) === 'en';
}

/** 应用 UI 语言（zh-Hans / en-US / ja-JP …）→ 匹配用语言键。 */
function appLangKey(uiLocale: string): string {
  return normalizeTrackLang(uiLocale);
}

/** 应用 UI 语言 → YouTube timedtext tlang 码（zh-Hans / zh-Hant / 主码）。 */
export function toYoutubeTlang(uiLocale: string): string {
  const lower = uiLocale.trim().toLowerCase().replace(/_/g, '-');
  if (lower.startsWith('zh')) {
    return lower.includes('hant') || lower.startsWith('zh-tw') || lower.startsWith('zh-hk') ? 'zh-Hant' : 'zh-Hans';
  }
  const dash = lower.indexOf('-');
  return dash > 0 ? lower.substring(0, dash) : lower;
}

/**
 * 构造 tlang 自动翻译轨（YouTube timedtext 服务端 Google 机器翻译）。
 * 参考 YourPipe SubtitleTranslate.buildAutoTranslatedTrack：清洗 xosf/tlang 后追加目标语言。
 * 翻译源轨优先级（走到这里说明没有应用目标语言的源轨）：
 * ① 英文自动生成轨（en ASR）：英文 ASR 质量最高，多音轨视频常为英文语境，
 *    LLM 英→目标语言翻译效果最好；
 * ② 与默认（原声）音轨对应的字幕轨（纯外语文、无英文轨时）；
 * ③ 首条可翻译轨。
 */
export function buildAutoTranslatedTrack(tracks: SubtitleTrack[], uiLocale: string): SubtitleTrack | undefined {
  const tlang = toYoutubeTlang(uiLocale);
  if (!tlang || tracks.length === 0) {
    return undefined;
  }
  let source: SubtitleTrack | undefined =
    tracks.find((t: SubtitleTrack): boolean => t.kind === 'asr' && isEnglishLang(t.languageCode) &&
      t.isTranslatable && t.url.length > 0);
  if (!source) {
    source = tracks.find((t: SubtitleTrack): boolean => t.isOriginalAudio && t.isTranslatable && t.url.length > 0);
  }
  if (!source) {
    source = tracks.find((t: SubtitleTrack): boolean => isEnglishLang(t.languageCode) &&
      t.isTranslatable && t.url.length > 0);
  }
  if (!source) {
    source = tracks.find((t: SubtitleTrack): boolean => t.isTranslatable && t.url.length > 0);
  }
  if (!source) {
    source = tracks.find((t: SubtitleTrack): boolean => t.url.length > 0);
  }
  if (!source) {
    return undefined;
  }
  hilog.info(0x0, TAG, 'Auto-translate source lang=%{public}s kind=%{public}s originalAudio=%{public}s',
    source.languageCode, source.kind, `${source.isOriginalAudio}`);
  const cleanedBase = source.url
    .replace(/([?&])xosf=[^&]*/g, '$1')
    .replace(/([?&])tlang=[^&]*/g, '$1')
    .replace(/&&+/g, '&')
    .replace(/\?&/, '?')
    .replace(/&$/, '')
    .replace(/\?$/, '');
  const sep = cleanedBase.includes('?') ? '&' : '?';
  const track: SubtitleTrack = {
    url: `${cleanedBase}${sep}tlang=${encodeURIComponent(tlang)}`,
    languageCode: tlang,
    name: '',
    kind: source.kind === 'asr' ? 'asr' : '',
    isTranslatable: false,
    autoTranslated: true,
    isOriginalAudio: false
  };
  return track;
}

/**
 * 自动选轨：有本应用语言的源字幕轨则用源轨（中文简繁互通，任一中文变体都算匹配，
 * 精确同书写系统优先、手动轨优先于 ASR）；否则回退 tlang 自动翻译轨。
 */
export function pickSubtitleTrack(tracks: SubtitleTrack[], uiLocale: string): SubtitleTrack | undefined {
  const original = pickOriginalTrack(tracks, uiLocale);
  if (original) {
    return original;
  }
  return buildAutoTranslatedTrack(tracks, uiLocale);
}

/** 仅在原声/原文轨中选最优（不构造 tlang 翻译轨），用于翻译轨 429 失败后的回退。 */
export function pickOriginalTrack(tracks: SubtitleTrack[], uiLocale: string): SubtitleTrack | undefined {
  if (tracks.length === 0) {
    return undefined;
  }
  const target = appLangKey(uiLocale);
  const wantChinese = target.startsWith('zh');
  let best: SubtitleTrack | undefined = undefined;
  let bestScore = 0;
  for (const track of tracks) {
    if (track.autoTranslated) {
      continue;
    }
    const code = normalizeTrackLang(track.languageCode);
    let score = 0;
    if (code === target) {
      score = 8;
    } else if (wantChinese && code.startsWith('zh')) {
      // 中文字幕包含简体与繁体：另一书写系统的中文轨同样可用。
      score = 6;
    } else if (code.length > 0 && (code.startsWith(target) || target.startsWith(code))) {
      score = 5;
    }
    if (score === 0) {
      continue;
    }
    if (track.kind !== 'asr') {
      score += 1;
    }
    if (score > bestScore) {
      bestScore = score;
      best = track;
    }
  }
  return best;
}

function stripFmt(url: string): string {
  return url.replace(/([?&])fmt=[^&]*/g, '$1').replace(/&&+/g, '&')
    .replace(/\?&/, '?').replace(/&$/, '').replace(/\?$/, '');
}

function withFmt(url: string, fmt: string): string {
  const base = stripFmt(url);
  return `${base}${base.includes('?') ? '&' : '?'}fmt=${fmt}`;
}

/**
 * 抓取并解析单条字幕轨：优先 json3（时间精度与 ASR 兼容性最好），失败回退 VTT。
 * webViewFetch 非空时优先用内嵌 WebView 同源 fetch（完整浏览器会话，
 * 绕过 timedtext 对纯 HTTP 客户端的 429 限流），失败回退 HTTP 抓取。
 */
export async function fetchTrackCues(track: SubtitleTrack, cookie: string,
  webViewFetch?: (url: string) => Promise<string>): Promise<SubtitleCue[]> {
  const formats: string[] = ['json3', 'vtt'];
  for (const fmt of formats) {
    const url = withFmt(track.url, fmt);
    if (webViewFetch) {
      let body = '';
      try {
        body = await webViewFetch(url);
      } catch (error) {
        const err = error as BusinessError;
        hilog.warn(0x0, TAG, 'webview %{public}s fetch failed: %{public}s', fmt, err.message ?? `${err.code}`);
        body = '';
      }
      if (body.length > 0) {
        const cues = fmt === 'json3' ? parseJson3Subtitles(body) : parseVttSubtitles(body);
        if (cues.length > 0) {
          hilog.info(0x0, TAG, 'Loaded %{public}d %{public}s cues via webview (%{public}s%{public}s)', cues.length,
            fmt, track.languageCode, track.autoTranslated ? ',translated' : '');
          return cues;
        }
        hilog.warn(0x0, TAG, 'webview %{public}s parse empty, body head: %{public}s', fmt, body.substring(0, 120));
      }
    }
    let body = '';
    try {
      body = await fetchTextBody(url, cookie);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '%{public}s fetch failed: %{public}s', fmt, err.message ?? `${err.code}`);
      body = '';
    }
    if (body.length > 0) {
      const cues = fmt === 'json3' ? parseJson3Subtitles(body) : parseVttSubtitles(body);
      if (cues.length > 0) {
        hilog.info(0x0, TAG, 'Loaded %{public}d %{public}s cues (%{public}s%{public}s)', cues.length,
          fmt, track.languageCode, track.autoTranslated ? ',translated' : '');
        return cues;
      }
      hilog.warn(0x0, TAG, '%{public}s parse empty, body head: %{public}s', fmt, body.substring(0, 120));
    }
  }
  hilog.warn(0x0, TAG, 'No cues for track %{public}s', track.languageCode);
  return [];
}

/**
 * 字幕轨语言与应用 UI 语言是否同语言（zh 简繁互通、主码比较）。
 * 语言码为空时视为相同（无法判定时保守不自动开字幕）。
 */
export function isSameSubtitleLanguage(trackLang: string, uiLocale: string): boolean {
  const track = normalizeTrackLang(trackLang);
  if (track.length === 0) {
    return true;
  }
  const target = appLangKey(uiLocale);
  if (target.startsWith('zh') && track.startsWith('zh')) {
    return true;
  }
  return track === target;
}

/**
 * 判定视频原声语言码（用于字幕偏好关闭时识别外语视频自动开字幕）：
 * 优先与默认（原声）音轨对应的字幕轨语言；否则首条 asr 轨（ASR 跟随口音语言）；
 * 否则首条轨。无法判定返回 ''。rendererJson 为 playerCaptionsTracklistRenderer JSON 文本。
 */
export function detectOriginalTrackLanguage(rendererJson: string): string {
  if (rendererJson.trim().length === 0) {
    return '';
  }
  try {
    const renderer = JSON.parse(rendererJson) as CaptionTracklistRenderer;
    const tracks = toTracks(renderer.captionTracks ?? [], originalAudioCaptionIndex(renderer));
    const original = tracks.find((t: SubtitleTrack): boolean => t.isOriginalAudio && t.languageCode.length > 0);
    if (original) {
      return original.languageCode;
    }
    const asr = tracks.find((t: SubtitleTrack): boolean => t.kind === 'asr' && t.languageCode.length > 0);
    if (asr) {
      return asr.languageCode;
    }
    return tracks.length > 0 ? tracks[0].languageCode : '';
  } catch (_) {
    return '';
  }
}

/** 菜单展示名：轨道名（或语言码）+ 自动生成/自动翻译标注。 */
export function subtitleTrackLabel(track: SubtitleTrack): string {
  let label = track.name.trim();
  if (label.length === 0) {
    label = track.languageCode;
  }
  if (track.kind === 'asr') {
    label += tr('（自动生成）');
  }
  if (track.autoTranslated) {
    label += tr('（自动翻译）');
  }
  return label;
}
