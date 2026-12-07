/*
 * Shorts 已播媒体磁盘缓存：
 * - 写入：SabrStreamSession 发布 mp4 中继分片时写透 <cacheDir>/shorts-media/<videoId>/media.bin；
 *   relay 正常收尾（ENDLIST / 近尾判定）后落 meta.json 视为完整。
 * - 重放：再次打开同一 shorts 时跳过 SABR 网络，直接从磁盘重建 FragmentPlaylist，
 *   一次发布全部分片并 finish，mpv 走完整 VOD HLS（秒开、可定位、干净 EOF）。
 * - 生命周期：EntryAbility 冷启动清空整个 shorts-media 目录（大退后清除）；
 *   会话内单视频上限 220MB，总量超 800MB 按最旧逐出。
 * 仅覆盖 mp4/muxed 路径（webm 直推流不复用中继分片，不缓存）。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '../utils/AppHilog';
import { FragmentPlaylist } from './FragmentPlaylist';

const TAG = 'ShortsCache';
const ROOT_NAME = 'shorts-media';
const MEDIA_FILE = 'media.bin';
const META_FILE = 'meta.json';
const PER_VIDEO_CAP = 220 * 1024 * 1024;
const TOTAL_CAP = 800 * 1024 * 1024;

/** SABR 会话发布流的落盘接收方（shorts 缓存写入器 / 原生下载文件写入器共用此契约）。 */
export interface SabrMediaSink {
  /** 中继 init 段（moov 等）写入文件头部；必须在首个分片前调用。 */
  setInit(bytes: Uint8Array, timelineStart: number): Promise<void>;
  /** 追加一个中继分片；返回 false 表示写入方已停用，调用方应丢弃 sink。 */
  appendPacket(bytes: Uint8Array, sec: number): Promise<boolean>;
  /** 媒体完整：收尾（关文件/落元数据），幂等。 */
  finish(durationSec: number): Promise<void>;
  /** 中途放弃：清理半截产物。 */
  abort(): void;
}

/** Watch 页对 SABR 会话/缓存重放会话使用的公共面。 */
export interface StreamSession {
  relay?: FragmentPlaylist;
  relayUrl: string;
  audioRelayUrl: string;
  isBroken(): boolean;
  getVideoHeight(): number;
  getVideoFps(): number;
  getVideoCodec(): string;
  isVideoHdr(): boolean;
  getWebmVideoLeadSec(): number;
  updateDurationMs(ms: number): void;
  pump(currentSeconds: number): Promise<void>;
  suspendDownload(): void;
  resumeDownload(): void;
  close(): void;
}

export interface ShortsCachePacket {
  off: number;
  len: number;
  sec: number;
}

export interface ShortsCacheMeta {
  version: number;
  videoId: string;
  durationSec: number;
  timelineStart: number;
  initLen: number;
  totalBytes: number;
  packets: ShortsCachePacket[];
  height: number;
  fps: number;
  codec: string;
  hdr: boolean;
}

interface CacheEntryInfo {
  dir: string;
  mtime: number;
  size: number;
}

function shortsCacheRoot(cacheDir: string): string {
  return cacheDir + '/' + ROOT_NAME;
}

function removeDirRecursive(path: string): void {
  const names = fs.listFileSync(path);
  for (let i = 0; i < names.length; i++) {
    const child = path + '/' + names[i];
    let isDir = false;
    try {
      isDir = fs.statSync(child).isDirectory();
    } catch (_) {
      continue;
    }
    if (isDir) {
      removeDirRecursive(child);
    } else {
      fs.unlinkSync(child);
    }
  }
  fs.rmdirSync(path);
}

/** 冷启动清空整个 shorts-media 缓存目录。 */
export function clearShortsMediaCache(cacheDir: string): void {
  if (!cacheDir) {
    return;
  }
  try {
    removeDirRecursive(shortsCacheRoot(cacheDir));
    hilog.info(0x0, TAG, 'cold start cache cleared');
  } catch (_) {
    // 目录不存在或清理失败：留待下次冷启动再清。
  }
}

/** 已完整缓存的 shorts 媒体文件路径（meta.json 存在才算完整）；无缓存返回 undefined。 */
export function cachedShortsMedia(cacheDir: string, videoId: string): string | undefined {
  if (!cacheDir || !validVideoId(videoId)) {
    return undefined;
  }
  const dir = shortsCacheRoot(cacheDir) + '/' + videoId;
  const media = dir + '/' + MEDIA_FILE;
  try {
    fs.statSync(dir + '/' + META_FILE);
    fs.statSync(media);
    return media;
  } catch (_) {
    return undefined;
  }
}

function readTextFileSync(path: string): string {
  const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
  try {
    const size = fs.statSync(file.fd).size;
    const buf = new ArrayBuffer(size);
    const got = fs.readSync(file.fd, buf, { offset: 0, length: size });
    if (got !== size) {
      throw new Error('short read');
    }
    return buffer.from(buf).toString('utf-8');
  } finally {
    fs.closeSync(file);
  }
}

function validVideoId(videoId: string): boolean {
  return /^[A-Za-z0-9_-]{1,64}$/.test(videoId);
}

/** 总量超限时按最旧完整条目逐出。 */
function enforceTotalCap(root: string): void {
  try {
    const names = fs.listFileSync(root);
    const entries: CacheEntryInfo[] = [];
    let total = 0;
    for (let i = 0; i < names.length; i++) {
      const dir = root + '/' + names[i];
      try {
        let isDir = false;
        try {
          isDir = fs.statSync(dir).isDirectory();
        } catch (_) {
          continue;
        }
        if (!isDir) {
          continue;
        }
        let size = 0;
        const files = fs.listFileSync(dir);
        for (let j = 0; j < files.length; j++) {
          try {
            size += fs.statSync(dir + '/' + files[j]).size;
          } catch (_) {
          }
        }
        entries.push({ dir, mtime: fs.statSync(dir).mtime, size });
        total += size;
      } catch (_) {
      }
    }
    if (total <= TOTAL_CAP) {
      return;
    }
    entries.sort((left: CacheEntryInfo, right: CacheEntryInfo) => left.mtime - right.mtime);
    for (let i = 0; i < entries.length && total > TOTAL_CAP; i++) {
      try {
        removeDirRecursive(entries[i].dir);
        total -= entries[i].size;
        hilog.info(0x0, TAG, 'evicted cache entry %{public}s bytes=%{public}d',
          entries[i].dir.slice(-16), entries[i].size);
      } catch (_) {
      }
    }
  } catch (_) {
  }
}

export class ShortsMediaCacheWriter implements SabrMediaSink {
  private readonly dir: string;
  private readonly videoId: string;
  private readonly height: number;
  private readonly fps: number;
  private readonly codec: string;
  private readonly hdr: boolean;
  private file?: fs.File = undefined;
  private packets: ShortsCachePacket[] = [];
  private offset: number = 0;
  private initLen: number = 0;
  private timelineStart: number = 0;
  private closed: boolean = false;

  private constructor(dir: string, file: fs.File, videoId: string,
    height: number, fps: number, codec: string, hdr: boolean) {
    this.dir = dir;
    this.file = file;
    this.videoId = videoId;
    this.height = height;
    this.fps = fps;
    this.codec = codec;
    this.hdr = hdr;
  }

  static open(cacheDir: string, videoId: string, height: number, fps: number,
    codec: string, hdr: boolean): ShortsMediaCacheWriter | undefined {
    if (!cacheDir || !validVideoId(videoId)) {
      return undefined;
    }
    const root = shortsCacheRoot(cacheDir);
    try {
      fs.mkdirSync(root);
    } catch (_) {
      // 已存在。
    }
    const dir = root + '/' + videoId;
    try {
      removeDirRecursive(dir);
    } catch (_) {
      // 无旧数据。
    }
    try {
      fs.mkdirSync(dir);
      const file = fs.openSync(dir + '/' + MEDIA_FILE, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
      return new ShortsMediaCacheWriter(dir, file, videoId, height, fps, codec, hdr);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'writer open failed: %{public}s', err.message ?? `${err.code}`);
      return undefined;
    }
  }

  /** 中继 init 段（moov 等）写入文件头部；必须在首个分片前调用。 */
  async setInit(bytes: Uint8Array, timelineStart: number): Promise<void> {
    const file = this.file;
    if (this.closed || !file || bytes.byteLength === 0) {
      return;
    }
    const copy = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    try {
      const written = await fs.write(file.fd, copy, { offset: 0, length: copy.byteLength });
      if (written !== copy.byteLength) {
        throw new Error('short write');
      }
      this.initLen = copy.byteLength;
      this.offset = copy.byteLength;
      this.timelineStart = timelineStart;
    } catch (_) {
      this.abort();
    }
  }

  /** 追加一个中继分片；返回 false 表示缓存已停用（容量上限/写入失败），调用方应丢弃 writer。 */
  async appendPacket(bytes: Uint8Array, sec: number): Promise<boolean> {
    const file = this.file;
    if (this.closed || !file || this.initLen === 0 || bytes.byteLength === 0 || sec <= 0) {
      return false;
    }
    const copy = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    try {
      const written = await fs.write(file.fd, copy, { offset: this.offset, length: copy.byteLength });
      if (written !== copy.byteLength) {
        throw new Error('short write');
      }
      this.packets.push({ off: this.offset, len: copy.byteLength, sec });
      this.offset += copy.byteLength;
      if (this.offset > PER_VIDEO_CAP) {
        hilog.info(0x0, TAG, 'video over per-item cap, stop caching at %{public}d bytes', this.offset);
        this.abort();
        return false;
      }
      return true;
    } catch (_) {
      this.abort();
      return false;
    }
  }

  /** 媒体完整：关闭文件并落 meta.json（存在 meta.json 才可重放）。 */
  async finish(durationSec: number): Promise<void> {
    const file = this.file;
    this.file = undefined;
    this.closed = true;
    if (!file || this.initLen === 0 || this.packets.length === 0) {
      if (file) {
        fs.closeSync(file);
      }
      this.deleteDir();
      return;
    }
    await fs.close(file).catch(() => {});
    const meta: ShortsCacheMeta = {
      version: 1,
      videoId: this.videoId,
      durationSec: durationSec > 0 ? durationSec : 0,
      timelineStart: this.timelineStart,
      initLen: this.initLen,
      totalBytes: this.offset,
      packets: this.packets,
      height: this.height,
      fps: this.fps,
      codec: this.codec,
      hdr: this.hdr
    };
    let metaFile: fs.File | undefined = undefined;
    try {
      metaFile = fs.openSync(this.dir + '/' + META_FILE, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY);
      const text = JSON.stringify(meta);
      const written = await fs.write(metaFile.fd, text, { offset: 0 });
      if (written !== text.length) {
        throw new Error('short write');
      }
      await fs.close(metaFile);
      hilog.info(0x0, TAG, 'cached video=%{public}s packets=%{public}d bytes=%{public}d dur=%{public}s',
        this.videoId, meta.packets.length, meta.totalBytes, meta.durationSec.toFixed(1));
      enforceTotalCap(shortsCacheRoot(this.dir.slice(0, this.dir.lastIndexOf('/'))));
    } catch (_) {
      if (metaFile) {
        fs.closeSync(metaFile);
      }
      this.deleteDir();
    }
  }

  /** 中途放弃（页面销毁/会话关闭）：删目录，不留半截缓存。 */
  abort(): void {
    const file = this.file;
    this.file = undefined;
    this.closed = true;
    if (file) {
      fs.closeSync(file);
    }
    this.deleteDir();
  }

  private deleteDir(): void {
    try {
      removeDirRecursive(this.dir);
    } catch (_) {
    }
  }
}

/** 从磁盘缓存重建中继的只读会话：一次发布全部分片并 finish，不走网络。 */
export class ShortsReplaySession implements StreamSession {
  relay?: FragmentPlaylist = undefined;
  relayUrl: string = '';
  audioRelayUrl: string = '';
  private readonly cacheDir: string;
  private readonly mediaPath: string;
  private readonly meta: ShortsCacheMeta;
  private closed: boolean = false;

  private constructor(cacheDir: string, mediaPath: string, meta: ShortsCacheMeta) {
    this.cacheDir = cacheDir;
    this.mediaPath = mediaPath;
    this.meta = meta;
  }

  /** 命中完整缓存返回会话，否则 undefined。 */
  static async open(cacheDir: string, videoId: string): Promise<ShortsReplaySession | undefined> {
    if (!cacheDir || !validVideoId(videoId)) {
      return undefined;
    }
    const dir = shortsCacheRoot(cacheDir) + '/' + videoId;
    try {
      const meta = JSON.parse(readTextFileSync(dir + '/' + META_FILE)) as ShortsCacheMeta;
      if (meta.version !== 1 || meta.videoId !== videoId || meta.initLen <= 0 ||
        meta.packets === undefined || meta.packets.length === 0 || meta.totalBytes <= meta.initLen) {
        return undefined;
      }
      if (fs.statSync(dir + '/' + MEDIA_FILE).size !== meta.totalBytes) {
        return undefined;
      }
      return new ShortsReplaySession(cacheDir, dir + '/' + MEDIA_FILE, meta);
    } catch (_) {
      return undefined;
    }
  }

  async start(): Promise<boolean> {
    if (this.closed) {
      return false;
    }
    const meta = this.meta;
    let file: fs.File | undefined = undefined;
    try {
      file = await fs.open(this.mediaPath, fs.OpenMode.READ_ONLY);
    } catch (_) {
      return false;
    }
    const relay = new FragmentPlaylist(this.cacheDir);
    try {
      const initBytes = new Uint8Array(meta.initLen);
      const gotInit = await fs.read(file.fd, initBytes.buffer, { offset: 0, length: meta.initLen });
      if (gotInit !== meta.initLen) {
        throw new Error('init short read');
      }
      const url = await relay.open();
      if (this.closed) {
        relay.close();
        return false;
      }
      relay.setInit(initBytes, meta.timelineStart);
      for (let i = 0; i < meta.packets.length; i++) {
        const packet = meta.packets[i];
        const bytes = new Uint8Array(packet.len);
        const got = await fs.read(file.fd, bytes.buffer, { offset: packet.off, length: packet.len });
        if (got !== packet.len) {
          throw new Error('packet short read');
        }
        await relay.append(bytes, packet.sec, i === meta.packets.length - 1);
      }
      relay.finish();
      this.relay = relay;
      this.relayUrl = url;
      hilog.info(0x0, TAG, 'replay from cache video=%{public}s packets=%{public}d dur=%{public}s',
        meta.videoId, meta.packets.length, meta.durationSec.toFixed(1));
      return true;
    } catch (_) {
      relay.close();
      return false;
    } finally {
      await fs.close(file).catch(() => {});
    }
  }

  isBroken(): boolean {
    return this.relay === undefined;
  }

  getVideoHeight(): number {
    return this.meta.height;
  }

  /** 缓存 meta 记录的全片时长（秒）；0=旧缓存未记录。 */
  durationSec(): number {
    return this.meta.durationSec;
  }

  getVideoFps(): number {
    return this.meta.fps;
  }

  getVideoCodec(): string {
    return this.meta.codec;
  }

  isVideoHdr(): boolean {
    return this.meta.hdr;
  }

  getWebmVideoLeadSec(): number {
    return 0;
  }

  updateDurationMs(_ms: number): void {
  }

  async pump(_currentSeconds: number): Promise<void> {
  }

  suspendDownload(): void {
  }

  resumeDownload(): void {
  }

  close(): void {
    this.closed = true;
    const relay = this.relay;
    this.relay = undefined;
    this.relayUrl = '';
    relay?.close();
  }
}
