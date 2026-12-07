/*
 * 原生 SABR 下载（无 WebView）：
 * 复用播放期捕获的 UMP 种子开独立 to-EOF SABR 会话，发布分片经 DownloadFileWriter
 * 直写临时文件（fMP4 init+segments，与下载库/播放器既有格式同构），收尾后移交
 * DownloadLibrary。shorts 完整磁盘缓存命中时零网络直拷（cachedMediaPath 快路径）。
 * 隐藏页方案废弃原因：/watch?v=<shortId> 被 302 到 /shorts/（query 全剥）、播放器
 * 不产出 MSE，fragment-probe 无法采集；且隐藏页导航存在文档已建但 HTML 流永久卡死
 * 的 ArkWeb 故障（v8 日志确证，refresh/重导航均无效）。
 */

import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '../utils/AppHilog';
import { SabrStreamSession, SabrVideoSpec } from './DirectLinkProbe';
import { SabrMediaSink } from './ShortsMediaCache';
import { DownloadLibrary } from './DownloadLibrary';

const TAG = 'Downloads';

/** 原生下载数据源：要么走已捕获的 SABR 种子，要么直接复制完整缓存文件。 */
export interface SabrDownloadSource {
  seed?: Uint8Array;
  umpUrl?: string;
  ua?: string;
  spec?: SabrVideoSpec;
  cachedMediaPath?: string;
}

/** SABR 发布流 → 下载临时文件：init 写头部、分片按序追加，finish 收尾，abort 清理。 */
class DownloadFileWriter implements SabrMediaSink {
  private readonly filePath: string;
  private file?: fs.File = undefined;
  private offset: number = 0;
  private closed: boolean = false;
  private completed: boolean = false;

  private constructor(filePath: string, file: fs.File) {
    this.filePath = filePath;
    this.file = file;
  }

  static open(filePath: string): DownloadFileWriter | undefined {
    try {
      const file = fs.openSync(filePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      return new DownloadFileWriter(filePath, file);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'download writer open failed: %{public}s', err.message ?? `${err.code}`);
      return undefined;
    }
  }

  async setInit(bytes: Uint8Array, _timelineStart: number): Promise<void> {
    const file = this.file;
    if (this.closed || !file || bytes.byteLength === 0) {
      return;
    }
    try {
      const copy = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      const written = await fs.write(file.fd, copy, { offset: 0, length: copy.byteLength });
      if (written !== copy.byteLength) {
        throw new Error('short write');
      }
      this.offset = copy.byteLength;
    } catch (_) {
      this.abort();
    }
  }

  async appendPacket(bytes: Uint8Array, _sec: number): Promise<boolean> {
    const file = this.file;
    if (this.closed || !file || this.offset === 0 || bytes.byteLength === 0) {
      return false;
    }
    try {
      const copy = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      const written = await fs.write(file.fd, copy, { offset: this.offset, length: copy.byteLength });
      if (written !== copy.byteLength) {
        throw new Error('short write');
      }
      this.offset += copy.byteLength;
      return true;
    } catch (_) {
      this.abort();
      return false;
    }
  }

  async finish(_durationSec: number): Promise<void> {
    const file = this.file;
    this.file = undefined;
    this.closed = true;
    if (!file) {
      this.deleteFile();
      return;
    }
    await fs.close(file).catch(() => {});
    if (this.offset > 0) {
      this.completed = true;
      hilog.info(0x0, TAG, 'download file complete bytes=%{public}d', this.offset);
    } else {
      this.deleteFile();
    }
  }

  abort(): void {
    const file = this.file;
    this.file = undefined;
    this.closed = true;
    if (file) {
      fs.closeSync(file);
    }
    this.deleteFile();
  }

  isCompleted(): boolean {
    return this.completed;
  }

  getBytesWritten(): number {
    return this.offset;
  }

  private deleteFile(): void {
    try {
      fs.unlinkSync(this.filePath);
    } catch (_) {
      // 文件已随 rename 移走或本就不存在。
    }
  }
}

export class VideoDownload {
  private cancelled: boolean = false;
  private tempPath: string;
  private library: DownloadLibrary;
  private session?: SabrStreamSession;

  constructor(context: common.UIAbilityContext) {
    this.library = new DownloadLibrary(context);
    this.tempPath = this.library.folder + '/' + util.generateRandomUUID() + '.part';
  }

  cancel(): void {
    this.cancelled = true;
    // close 会中止在途 UMP 轮次并 abort 未收尾的 writer（清理临时文件）。
    this.session?.close();
  }

  async save(source: SabrDownloadSource, id: string, title: string, channel: string, durationSec: number,
    progress: (percent: number) => void): Promise<boolean> {
    try {
      if (!await fs.access(this.library.folder).catch(() => false)) {
        await fs.mkdir(this.library.folder, true).catch(async (error: Error) => {
          if (!await fs.access(this.library.folder).catch(() => false)) {
            throw error;
          }
        });
      }
      if (source.cachedMediaPath) {
        // shorts 完整磁盘缓存：零网络直拷。
        hilog.info(0x0, TAG, 'download from cached media: %{public}s', source.cachedMediaPath.slice(-40));
        await fs.copyFile(source.cachedMediaPath, this.tempPath).catch((error: BusinessError) => {
          throw new Error('cache copy failed: ' + (error.message ?? `${error.code}`));
        });
        progress(100);
        await this.library.save(this.tempPath, id, title || '视频', channel, durationSec);
        return true;
      }
      const seed = source.seed;
      const umpUrl = source.umpUrl;
      const spec = source.spec;
      if (!seed || !umpUrl || !spec) {
        throw new Error('download source missing sabr seed');
      }
      const writer = DownloadFileWriter.open(this.tempPath);
      if (!writer) {
        throw new Error('cannot create temp file');
      }
      const session = new SabrStreamSession(seed, umpUrl, source.ua ?? '', spec.itag,
        durationSec > 0 ? Math.round(durationSec * 1000) : 0, undefined, spec);
      this.session = session;
      session.cacheWriter = writer;
      const started = await session.start(0);
      if (!started) {
        if (this.cancelled) {
          return false;
        }
        throw new Error('download session start failed');
      }
      let lastEnd = session.getPublishedVideoEnd();
      let lastProgressAt = Date.now();
      while (!this.cancelled) {
        if (session.isRelayFinished()) {
          break;
        }
        if (durationSec > 0) {
          progress(Math.min(99, Math.floor(session.getPublishedVideoEnd() * 100 / durationSec)));
        }
        // 虚拟播放点贴着已发布前沿（-40s 保持 pump 取流条件恒真），全速拉到 EOF。
        await session.pump(Math.max(0, session.getPublishedVideoEnd() - 40));
        if (session.isRelayFinished()) {
          break;
        }
        const end = session.getPublishedVideoEnd();
        if (end > lastEnd + 0.01) {
          lastEnd = end;
          lastProgressAt = Date.now();
        }
        if (session.isBroken()) {
          if (!this.cancelled) {
            throw new Error('download stream broken at ' + lastEnd.toFixed(1) + 's');
          }
          return false;
        }
        if (Date.now() - lastProgressAt > 60000) {
          throw new Error('download stalled at ' + lastEnd.toFixed(1) + 's');
        }
        await new Promise<void>(resolve => {
          setTimeout(resolve, 200);
        });
      }
      if (this.cancelled) {
        return false;
      }
      // relay.finish 先于 writer.finish（异步 fire-and-forget），轮询等 writer 收尾落定。
      for (let i = 0; i < 150 && !writer.isCompleted() && !this.cancelled; i++) {
        await new Promise<void>(resolve => {
          setTimeout(resolve, 100);
        });
      }
      if (!writer.isCompleted()) {
        throw new Error('download ended before media complete at ' + lastEnd.toFixed(1) + 's');
      }
      progress(100);
      hilog.info(0x0, TAG, 'native download collected bytes=%{public}d end=%{public}s',
        writer.getBytesWritten(), lastEnd.toFixed(1));
      await this.library.save(this.tempPath, id, title || '视频', channel,
        durationSec > 0 ? durationSec : lastEnd);
      return true;
    } finally {
      const session = this.session;
      this.session = undefined;
      if (session) {
        session.close(); // 已收尾时幂等；未收尾时 abort writer 清理临时文件。
      }
      await fs.unlink(this.tempPath).catch(() => {});
    }
  }
}
