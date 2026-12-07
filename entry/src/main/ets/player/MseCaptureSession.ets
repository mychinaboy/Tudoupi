/*
 * rolling MSE 捕获会话：普通视频（非 shorts）rolling 模式下 WebView 播放器
 * 真实播放，hook 脚本拦截 MSE 分片推入本会话（push 型，与 SABR 的 pump 型
 * 相对）。持有 FragmentPlaylist 中继的创建与关闭，与 SabrStreamSession /
 * ShortsReplaySession 共用 StreamSession 契约，Watch 侧只面向统一会话。
 * 视频规格（高/帧率/编码/HDR）对 MSE 捕获不可知，返回零值，
 * startSurfacePlayback 据此回落画质偏好推导。
 */

import { FragmentPlaylist } from './FragmentPlaylist';
import { StreamSession } from './ShortsMediaCache';

export class MseCaptureSession implements StreamSession {
  relay?: FragmentPlaylist;
  relayUrl: string = '';
  audioRelayUrl: string = '';
  private readonly cacheDirectory?: string;

  constructor(cacheDirectory?: string) {
    this.cacheDirectory = cacheDirectory;
  }

  isBroken(): boolean {
    return false;
  }

  /** 首个 init 分片到达：创建中继并以初始化段开流。 */
  async start(initBytes: Uint8Array, baseSeconds: number): Promise<void> {
    const relay = new FragmentPlaylist(this.cacheDirectory);
    this.relay = relay;
    this.relayUrl = await relay.open();
    relay.setInit(initBytes, baseSeconds);
  }

  async appendFragment(bytes: Uint8Array, seconds: number, audioOnly: boolean): Promise<void> {
    await this.relay?.append(bytes, seconds, audioOnly);
  }

  finish(): void {
    this.relay?.finish();
  }

  getVideoHeight(): number {
    return 0;
  }

  getVideoFps(): number {
    return 0;
  }

  getVideoCodec(): string {
    return '';
  }

  isVideoHdr(): boolean {
    return false;
  }

  getWebmVideoLeadSec(): number {
    return 0;
  }

  updateDurationMs(_durationMs: number): void {
  }

  async pump(_currentSeconds: number): Promise<void> {
  }

  suspendDownload(): void {
  }

  resumeDownload(): void {
  }

  close(): void {
    this.relay?.close();
    this.relay = undefined;
    this.relayUrl = '';
  }
}
