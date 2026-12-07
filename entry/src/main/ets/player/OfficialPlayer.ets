import { hilog } from '../utils/AppHilog';
import { STREAM_QUALITIES } from './PlaybackPreferences';

export interface StreamVideoFormat {
  itag: number;
  quality: string;
  qualityLabel: string;
  height: number;
  fps: number;
  codec: string;
  container: string;
  hdr: boolean;
  lastModified: string;
  xtags: string;
}

/** 首页预热种子的 AppStorage 交接载荷（键 'sabrPrewarm'，Index 生产 / Watch 消费）：
 *  id=视频 id、url=页内 SABR POST URL、b=请求体 b64、ua=预热页 UA、durMs=全片时长、
 *  formats=页内格式梯子、at=捕获时刻；伴生小键 'sabrPrewarmMeta'="<id>|<at>" 供廉价探测。 */
export interface SabrPrewarmSeed {
  id: string;
  url: string;
  b: string;
  ua: string;
  durMs: number;
  formats: StreamVideoFormat[];
  at: number;
}

export interface PlayerState {
  ready: boolean;
  state: number;
  seconds: number;
  duration: number;
  error: number;
  rate: number;
  rates: number[];
  captionSize: number;
  pipReady: boolean;
  videoCodec: string;
  qualities?: string[];
  videoFormats?: StreamVideoFormat[];
  pipStatus: string;
  pipDetail: string;
  pipSequence: number;
  adInfo?: string;
}

// 轮询时顺带排水 watch 页 fragment-probe 收集的 APPDIAG 行（window.__appDiagDrain），
// 经包装 hilog 同时进系统日志与应用内「记录日志」导出文件；无 drain 的页面 d 为空串。
// a = window.__appAdInfo：贴片遥测 '<贴片已持续ms>,<是否见过跳过按钮>'，无贴片为空串。
export const READ_PLAYER = 'JSON.stringify({p: window.videoLinkPlayer?.state() || null,'
  + 'd: typeof window.__appDiagDrain === "function" ? window.__appDiagDrain() : "",'
  + 'a: window.__appAdInfo || ""})';

interface PlayerEnvelope {
  p: PlayerState | null;
  d: string;
  a: string;
}

export function decodePlayer(value: string): PlayerState | undefined {
  try {
    const body = value.startsWith('"') ? JSON.parse(value) as string : value;
    const envelope = JSON.parse(body) as PlayerEnvelope;
    const diag = envelope.d ?? '';
    if (diag.length > 0) {
      const lines = diag.split('\n');
      for (const line of lines) {
        if (line.length > 0) {
          hilog.info(0x0, 'APPDIAG', '%{public}s', line);
        }
      }
    }
    const state = envelope.p ?? undefined;
    if (state && (envelope.a ?? '').length > 0) {
      state.adInfo = envelope.a;
    }
    return state;
  } catch (_) {
    return undefined;
  }
}

export function playerPage(id: string, host: string, origin: string, officialControls: boolean,
  start: number, autoplay: boolean, enableCaptions: boolean, preferAvc: boolean, sourceOnly: boolean = false, locale: string = '',
  quality: string = '', desiredPosition: number = 0, fileDownload: boolean = false): string {
  const requestedHeight = Number.parseInt(STREAM_QUALITIES.find(option => option.value === quality)?.label || '0');
  const flags: string[] = [];
  if (preferAvc) {
    flags.push('app-avc');
  }
  if (quality) {
    flags.push('app-quality=' + encodeURIComponent(quality));
  }
  const src = host + '/embed/' + id + '?enablejsapi=1&amp;playsinline=1&amp;origin=' +
    encodeURIComponent(origin) + '&amp;start=' + Math.floor(start).toString() +
    '&amp;autoplay=' + (autoplay && !sourceOnly ? '1' : '0') + '&amp;controls=' + (officialControls ? '1' : '0') +
    '&amp;fs=' + (officialControls ? '1' : '0') + (enableCaptions ? '&amp;cc_load_policy=1' : '') +
    (locale ? '&amp;' + locale.replace(/&/g, '&amp;') : '') + (flags.length ? '#' + flags.join('&amp;') : '');
  return `<!doctype html>
<html><head><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="strict-origin-when-cross-origin">
<style>html,body,iframe{width:100%;height:100%;margin:0;border:0;display:block;background:#000}body{overflow:hidden}</style></head>
<body><iframe id="player" src="${src}" title="播放器" allow="autoplay; encrypted-media; picture-in-picture; fullscreen"
  referrerpolicy="strict-origin-when-cross-origin" allowfullscreen></iframe>
<script>
window.appRequestedVideoHeight = ${requestedHeight};
window.appRequestedVideoStart = ${desiredPosition};
window.appFileDownload = ${fileDownload};
const iframe = document.getElementById('player');
const embedHost = ${JSON.stringify(host)};
let qualities = [];
let videoCodec = '', pipReady = false, pipStatus = '', pipDetail = '', pipSequence = 0;
window.addEventListener('message', event => {
  if (event.source !== iframe.contentWindow || event.origin !== embedHost) return;
  const status = event.data?.appPip;
  if (status === 'codec') {
    videoCodec = ['avc', 'vp9', 'av1'].includes(event.data.detail) ? event.data.detail : 'other';
  } else if (status === 'qualities' && typeof event.data.detail === 'string') {
    qualities = event.data.detail.split(',');
  } else if (status === 'ready') {
    pipReady = true;
  } else if (['entered','left','fallback','gesture-needed'].includes(status)) {
    pipStatus = status;
    pipDetail = typeof event.data.detail === 'string' ? event.data.detail : '';
    pipSequence++;
  }
});
const sourceOnly = ${sourceOnly};
let sourceViewportLocked = false;
window.appIdleSource = () => {
  if (sourceOnly && ready && !sourceViewportLocked) {
    sourceViewportLocked = true;
    player.pauseVideo();
  }
};
const fitPlayer = () => {
  if (sourceViewportLocked) return;
  const w = document.documentElement.clientWidth, h = document.documentElement.clientHeight;
  if (!w || !h) return;
  // Preserve the embed's viewport when the visible in-app player becomes smaller.
  const scale = Math.min(1, w / 200, h / 200);
  iframe.style.width = Math.ceil(w / scale) + 'px';
  iframe.style.height = Math.ceil(h / scale) + 'px';
  iframe.style.transformOrigin = 'top left';
  iframe.style.transform = 'scale(' + scale + ')';
};
window.addEventListener('resize', fitPlayer);
fitPlayer();
let player, ready = false, error = 0;
let sourcePlaybackTimer;
window.appSeekSourceForQuality = seconds => {
  if (sourceOnly && ready && !sourceViewportLocked && Number.isFinite(seconds)) {
    player.mute();
    player.seekTo(seconds, true);
  }
};
window.appRequestMore = (seconds, refill = false) => {
  if (!ready || (!sourceViewportLocked && !document.getElementById('appNativeRelay'))) return;
  if (sourceOnly) {
    player.pauseVideo();
    player.seekTo(seconds, true);
    return;
  }
  player.mute();
  player.seekTo(seconds, true);
  if (refill && sourceViewportLocked) {
    player.playVideo();
    clearTimeout(sourcePlaybackTimer);
    sourcePlaybackTimer = setTimeout(() => {
      if (sourceViewportLocked) player.pauseVideo();
    }, 1800);
  }
};
let foregroundPlayer, handoffTimer;
window.appStartRelay = url => {
  if (!ready || document.getElementById('appNativeRelay')) return false;
  const previous = window.videoLinkPlayer;
  foregroundPlayer = previous;
  const video = document.createElement('video');
  video.id = 'appNativeRelay';
  video.playsInline = true;
  video.autoplay = true;
  video.style.cssText = 'position:absolute;inset:0;width:100%;height:100%;background:#000';
  window.videoLinkPlayer = {
    ...previous,
    state() {
      const old = previous.state();
      const state = video.ended ? 0 : video.readyState < 2 ? 3 : video.paused ? 2 : 1;
      return {...old, ready: video.readyState >= 2, state, seconds: video.currentTime, error: video.error?.code || 0};
    },
    toggle() { return this.setPlaying(video.paused); },
    setPlaying(playing) { if (playing) video.play().catch(() => {}); else video.pause(); return true; },
    seek(seconds) { video.currentTime = seconds; return true; }
  };
  document.body.append(video);
  video.src = url;
  video.play().catch(() => {});
  handoffTimer = setTimeout(() => {
    if (document.hidden && document.getElementById('appNativeRelay') === video &&
        player.getPlayerState() === 2 && !player.isMuted()) player.playVideo();
  }, 160);
  return true;
};
window.appCommitBackground = (nativeSurface = false) => {
  clearTimeout(handoffTimer);
  if (!ready || (!nativeSurface && !document.getElementById('appNativeRelay'))) return false;
  sourceViewportLocked = nativeSurface;
  player.mute();
  player.pauseVideo();
  return true;
};
window.appPrepareForeground = (seconds, playing) => {
  clearTimeout(handoffTimer);
  if (!foregroundPlayer || !ready) return false;
  player.mute();
  player.seekTo(seconds, true);
  if (playing) player.playVideo();
  else player.pauseVideo();
  return true;
};
window.appCommitForeground = (seconds, playing) => {
  if (!foregroundPlayer || !ready) return false;
  const state = player.getPlayerState();
  if ((playing ? state !== 1 : state !== 2 && state !== 5) ||
      Math.abs(player.getCurrentTime() - seconds) > 2) return false;
  window.appRollingProbe?.restart(seconds);
  window.videoLinkPlayer = foregroundPlayer;
  foregroundPlayer = undefined;
  if (playing) player.unMute();
  document.getElementById('appNativeRelay')?.remove();
  return true;
};
window.appRelayDuration = () => ready ? player.getDuration() : 0;
window.appRelayTime = () => document.getElementById('appNativeRelay')?.currentTime || 0;
window.appStopRelay = () => {
  clearTimeout(handoffTimer);
  const video = document.getElementById('appNativeRelay');
  const time = video?.currentTime || 0;
  video?.remove();
  return time;
};
const supportsCaptionSize = () => ready && Boolean(player.getOptions?.('captions')?.includes('fontSize'));
window.videoLinkPlayer = {
  state() {
    return { ready, state: ready ? player.getPlayerState() : -1,
      seconds: ready ? player.getCurrentTime() || 0 : 0, duration: ready ? player.getDuration() || 0 : 0, error,
      rate: ready ? player.getPlaybackRate() || 1 : 1, rates: ready ? player.getAvailablePlaybackRates() : [1],
      captionSize: supportsCaptionSize() ? player.getOption('captions', 'fontSize') ?? 0 : -9,
      videoCodec, qualities, pipReady, pipStatus, pipDetail, pipSequence };
  },
  requestPip() {
    iframe.contentWindow?.postMessage({ appPip: 'request' }, embedHost);
  },
  toggle() {
    if (!ready) return false;
    const state = player.getPlayerState();
    if (state === 1 || state === 3) player.pauseVideo();
    else player.playVideo();
    return true;
  },
  setPlaying(playing) {
    if (!ready) return false;
    const state = player.getPlayerState();
    if (playing && state !== 1 && state !== 3 && state !== 0) player.playVideo();
    if (!playing && (state === 1 || state === 3)) player.pauseVideo();
    return true;
  },
  setCaptionSize(size) {
    if (!supportsCaptionSize() || !Number.isInteger(size) || size < -1 || size > 3) return false;
    player.setOption('captions', 'fontSize', size);
    return true;
  },
  setRate(rate) {
    if (!ready || !player.getAvailablePlaybackRates().includes(rate)) return false;
    player.setPlaybackRate(rate);
    return true;
  },
  seek(seconds) {
    if (!ready) return false;
    player.seekTo(seconds, true);
    return true;
  }
};
window.onYouTubeIframeAPIReady = () => {
  player = new YT.Player('player', {events: {
    onReady: () => {
      ready = true;
      if (sourceOnly) {
        player.mute();
        player.playVideo();
      }
    },
    onError: event => { error = event.data; }
  }});
};
</script><script src="https://www.youtube.com/iframe_api"></script></body></html>`;
}
