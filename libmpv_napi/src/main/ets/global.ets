import nativeModule, { NativeUmpEvent } from 'libmpv_napi.so';

/**
 * Mux one video file + one audio file into a single output file (remux, no
 * re-encode). Output container is inferred from outPath's extension (.mp4/.mkv).
 * Paths must be real filesystem paths, not file:// URIs.
 *
 * Runs synchronously and may take a while for large files — call it inside an
 * ArkTS TaskPool task to keep it off the UI thread. Throws on failure.
 */
export function muxAudioVideo(videoPath: string, audioPath: string, outPath: string): void {
  nativeModule.muxAudioVideo(videoPath, audioPath, outPath);
}

/**
 * Remux video + optional audio + optional subtitle tracks (.srt/.vtt) into a single
 * container (e.g. .mkv) without re-encoding.
 */
export function muxMedia(
  videoPath: string,
  audioPath: string,
  subtitlePaths: string[],
  subtitleLangs: string[],
  subtitleTitles: string[],
  outPath: string
): void {
  nativeModule.muxMedia(videoPath, audioPath, subtitlePaths, subtitleLangs, subtitleTitles, outPath);
}

/**
 * Set the process-level HTTP proxy env (http_proxy / no_proxy) for MPV-direct
 * fetches (HLS master/segment playlists, sub-add subtitle downloads) via the
 * vendored FFmpeg. Non-empty url may embed user:pass for an authenticated
 * upstream proxy; empty string clears both variables (direct). Loopback
 * (127.0.0.1 / localhost — LocalMediaProxy, SOCKS5 bridge) is pinned to
 * no_proxy and always stays direct.
 */
export function setHttpProxyEnv(url: string): void {
  nativeModule.setHttpProxyEnv(url);
}

export interface VideoHwDecoderCaps {
  probed: boolean;
  avc: boolean;
  hevc: boolean;
  vp9: boolean;
  av1: boolean;
  vp8: boolean;
}

/** Cached OHOS hardware video decoder capability probe. */
export function probeVideoHwDecoders(): VideoHwDecoderCaps {
  return nativeModule.probeVideoHwDecoders() as VideoHwDecoderCaps;
}

/**
 * hwdec-codecs whitelist derived from the probed hardware decoder caps
 * (native is the single source of truth; EnsureMpv applies the same value).
 * Probe failure keeps the legacy full list rather than disabling hwdec.
 */
export function getHwdecCodecsWhitelist(): string {
  return nativeModule.getHwdecCodecsWhitelist();
}

/**
 * Cached device probe: whether the Huawei Video Processing Engine detail
 * enhancer (video super-resolution) is available. false on unsupported
 * devices and the x86_64 emulator stub.
 */
export function probeVideoSuperResolution(): boolean {
  return nativeModule.probeVideoSuperResolution();
}

export interface NativeDirectStreamSpec {
  url: string;
  userAgent?: string;
  contentLength?: number;
  initRangeStart?: number;
  initRangeEnd?: number;
  indexRangeStart?: number;
  indexRangeEnd?: number;
  bitrate?: number;
  itag?: number;
  headers?: Record<string, string>;
}

export interface NativeHlsStreamSpec {
  url: string;
  userAgent?: string;
  bitrate?: number;
  itag?: number;
  isAudio?: boolean;
  headers?: Record<string, string>;
}

export interface NativeStreamProxyConfig {
  kind: string;
  host: string;
  port: number;
  username?: string;
  password?: string;
  bridgePort?: number;
  exclusions?: string[];
  revision?: number;
}

export interface NativeStreamMetrics {
  networkSpeedBps: number;
  totalBytesRead: number;
  retryCount: number;
  lastHttpStatus: number;
}

/** Register a direct HTTP range stream with MPV's native ypstream:// stream_cb bridge. */
export function registerDirectStream(spec: NativeDirectStreamSpec): string {
  return nativeModule.registerDirectStream(JSON.stringify(spec));
}

/** Register a live HLS media playlist stream with MPV's native ypstream:// HlsLiveStream reader. */
export function registerHlsStream(spec: NativeHlsStreamSpec): string {
  return nativeModule.registerHlsStream(JSON.stringify(spec));
}

/** Unregister and cancel any active readers for a ypstream:// stream URL or ID. */
export function unregisterStream(urlOrId: string): void {
  if (!urlOrId) return;
  nativeModule.unregisterStream(urlOrId);
}

/** Update proxy settings used by native ypstream:// librcp_c transfers. */
export function updateStreamProxy(proxy: NativeStreamProxyConfig): void {
  nativeModule.updateStreamProxy(JSON.stringify(proxy));
}

/** Cancel all in-flight ypstream:// HTTP requests on network handover (retries cleanly on new epoch). */
export function abortAllStreams(): void {
  nativeModule.abortAllStreams();
}

export interface NativeUmpRoundSpec {
  tag: string;
  url: string;
  userAgent?: string;
  videoItag: number;
  audioItag: number;
  isWebm: boolean;
  webmPushUrl?: string;
  connectTimeoutMs?: number;
  readTimeoutMs?: number;
}

export type { NativeUmpEvent };

/** Register a sequential C++ in-memory push stream fed directly to MPV via ypstream://. */
export function registerPushStream(suffix: string = ''): string {
  return nativeModule.registerPushStream(suffix);
}

/** Push raw bytes from an ArrayBuffer into a registered ypstream:// push stream. */
export function pushStreamData(urlOrId: string, data: ArrayBuffer, byteOffset: number = 0,
  byteLength?: number): boolean {
  if (!urlOrId) return false;
  return nativeModule.pushStreamData(urlOrId, data, byteOffset, byteLength ?? (data.byteLength - byteOffset));
}

/** Flush buffered WebM init + strictly seq-ordered fragments into MPV's ypstream:// queue. */
export function flushPushStreamWebm(urlOrId: string, flushOutOfOrder: boolean = false): number {
  if (!urlOrId) return 0;
  return nativeModule.flushPushStreamWebm(urlOrId, flushOutOfOrder);
}

/** Signal clean EOF on a registered ypstream:// push stream. */
export function finishPushStream(urlOrId: string): void {
  if (!urlOrId) return;
  nativeModule.finishPushStream(urlOrId);
}

/** Run a SABR UMP POST round on a C++ librcp_c worker thread with native UMP parsing. */
export function startNativeUmpRound(spec: NativeUmpRoundSpec, body: ArrayBuffer,
  onEvent: (ev: NativeUmpEvent) => void): number {
  return nativeModule.startNativeUmpRound(JSON.stringify(spec), body, onEvent);
}

/** Cancel an in-flight native C++ SABR UMP POST round. */
export function cancelNativeUmpRound(handle: number): void {
  if (handle > 0) {
    nativeModule.cancelNativeUmpRound(handle);
  }
}

/** Aggregate live throughput and retry counters from the native ypstream:// layer. */
export function getStreamMetrics(): NativeStreamMetrics {
  return nativeModule.getStreamMetrics() as NativeStreamMetrics;
}
