import { fileIo as fs } from '@kit.CoreFileKit';
import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '../utils/AppHilog';
import {
  finishPushStream,
  pushStreamData,
  registerPushStream,
  unregisterStream
} from '@yourpipe/libmpv-napi';

interface PlaylistItem {
  sequence: number;
  start: number;
  seconds: number;
  bytes?: Uint8Array;
  cachedPath?: string;
}

export class FragmentPlaylist {
  private server = socket.constructTCPSocketServerInstance();
  private decoder = new util.TextDecoder();
  private encoder = new util.TextEncoder();
  private connections = new Set<socket.TCPSocketConnection>();
  private token = '/' + util.generateRandomUUID() + '/';
  private init?: Uint8Array;
  private items: PlaylistItem[] = [];
  private alongside: number = 0;
  private next: number = 0;
  private closed: boolean = false;
  private ended: boolean = false;
  private base: string = '';
  private sourceEnd: number = 0;
  private startOffset: number = 0;
  private targetDuration: number = 20;
  private cachePath?: string;
  private keepTimeline: boolean = false;
  private inMemoryStart: number = 0;
  private webmInit?: Uint8Array;
  private webmPushUrl: string = '';
  private webmChunks: Uint8Array[] = [];
  private webmDelivered: boolean = false;
  private webmSubscribers = new Map<socket.TCPSocketConnection, Promise<void>>();
  private webmEnded: boolean = false;
  private lastAppendAt: number = 0;
  private playlistServed: boolean = false;

  constructor(cacheDirectory?: string) {
    if (cacheDirectory) {
      const path = cacheDirectory + '/app-stream-' + util.generateRandomUUID();
      fs.mkdirSync(path);
      this.cachePath = path;
      this.keepTimeline = true;
    }
  }

  async open(): Promise<string> {
    this.server.on('connect', client => this.accept(client));
    await this.server.listen({ address: '127.0.0.1', family: 1, port: 0 })
      .catch((error: BusinessError) => Promise.reject(error));
    if (this.closed) {
      await this.server.close().catch(() => {});
      return '';
    }
    const bound = await this.server.getLocalAddress().catch((error: BusinessError) => Promise.reject(error));
    this.base = 'http://127.0.0.1:' + bound.port + this.token;
    return this.base + 'stream.m3u8';
  }

  setInit(bytes: Uint8Array, timelineStart: number): void {
    this.init = bytes;
    this.sourceEnd = timelineStart;
  }

  // 直播跳变对齐：init 包可能在跳变前发布（timelineStart=跳变前首个视频分片），
  // 随后首个媒体分片实际落在跳变后的位置。把合成时间线起点抬到真实内容位
  // 置，避免后续媒体分片被累计在过期时间线上，导致 mpv 启动 seek 超出可用
  // 数据而永久无法完成（hilog-r29 两路直播切画质复现）。列表为空时任意抬
  // 升都生效（hilog-r30 館長/回滚路径验证）；列表非空时已映射分片不可回溯
  // 改写，仅容忍 ≤8s 抬升（mpv 可跨小 PTS 跳变，hilog-r30 實測 ≤3.2s 全部
  // 被容忍），>8s 的内容空洞由调用方重建原生实例处理。返回实际抬升量。
  alignTimeline(start: number): number {
    if (this.closed || this.ended || !this.init ||
      !Number.isFinite(start) || start <= this.sourceEnd) {
      return 0;
    }
    const tolerance = this.items.length > 0 ? 8 : 0;
    const delta = start - this.sourceEnd;
    if (delta <= tolerance) {
      return 0;
    }
    this.sourceEnd = start;
    hilog.info(0x0, 'PlayerRelay', 'Aligned timeline to %{public}d ms (delta=%{public}d ms, items=%{public}d)',
      Math.round(start * 1000), Math.round(delta * 1000), this.items.length);
    return delta;
  }

  // 时间线大跳变（内容空洞）后铰掉空洞前分片：mpv 按 fMP4 内部 tfdt 时间戳
  // 解码，播放列表一旦同时包含空洞两侧分片，mpv 在空洞边界会触发 audio
  // timestamp reset 永久冻结（hilog-r30 CTITV 直播切画质实测：seg0/seg1 各
  // 自音视频连续但相隔 10s）。仅在原生实例重建前调用；与 beginNear 的常规
  // 铰头一致，对在途 HTTP 连接安全。返回移除的分片数。
  trimBefore(start: number): number {
    if (this.closed || !Number.isFinite(start)) {
      return 0;
    }
    let index = 0;
    while (index < this.items.length && this.items[index].start + this.items[index].seconds <= start) {
      index++;
    }
    if (index <= 0) {
      return 0;
    }
    this.items.splice(0, index).forEach(item => { this.alongside -= item.bytes?.length ?? 0; });
    this.inMemoryStart = Math.max(0, this.inMemoryStart - index);
    return index;
  }

  setWebmInit(bytes: Uint8Array): string {
    // 优先走 C++ ypstream:// 内存直推通道，彻底省去 127.0.0.1 回环 Socket 与 HTTP chunked 切片拷贝。
    try {
      const pushUrl = registerPushStream('video.webm');
      if (pushUrl.startsWith('ypstream://') &&
        pushStreamData(pushUrl, bytes.buffer as ArrayBuffer, bytes.byteOffset, bytes.byteLength)) {
        this.webmPushUrl = pushUrl;
        return pushUrl;
      }
      if (pushUrl.length > 0) {
        unregisterStream(pushUrl);
      }
    } catch (_) {
      // 回退本地 HTTP 回环中继（例如 x86_64 模拟器 stub）。
    }
    this.webmInit = bytes;
    return this.base + 'video.webm';
  }

  appendWebmChunk(bytes: Uint8Array): void {
    if (this.closed || this.webmEnded || bytes.byteLength === 0) {
      return;
    }
    if (this.webmPushUrl.length > 0) {
      pushStreamData(this.webmPushUrl, bytes.buffer as ArrayBuffer, bytes.byteOffset, bytes.byteLength);
      return;
    }
    if (!this.webmDelivered) {
      this.webmChunks.push(bytes);
    }
    this.webmSubscribers.forEach((chain, connection) => {
      const next = chain.then(() => this.writeWebmChunk(connection, bytes)).catch((error: BusinessError) => {
        if (!this.closed) {
          hilog.warn(0x0, 'PlayerRelay', 'WebM relay write failed: code=%{public}d msg=%{public}s',
            error?.code ?? -1, error?.message ?? `${error}`);
        }
        this.webmSubscribers.delete(connection);
        this.connections.delete(connection);
        connection.close().catch(() => {});
      });
      this.webmSubscribers.set(connection, next);
    });
  }

  async append(bytes: Uint8Array, seconds: number, end: boolean): Promise<void> {
    if (this.closed || this.ended || !this.init || seconds <= 0 || seconds > 20) {
      return;
    }
    while (this.alongside + bytes.byteLength > 52 * 1024 * 1024 &&
      this.items.length - this.inMemoryStart >= 8) {
      if (this.cachePath) {
        await this.spillSegment(this.items[this.inMemoryStart], this.cachePath);
        if (this.closed) {
          return;
        }
        this.inMemoryStart++;
      } else {
        this.alongside -= this.items.shift()?.bytes?.length ?? 0;
      }
    }
    this.items.push({ sequence: this.next++, start: this.sourceEnd, seconds, bytes });
    this.sourceEnd += seconds;
    this.alongside += bytes.byteLength;
    this.lastAppendAt = Date.now();
    this.ended = end;
    hilog.info(0x0, 'PlayerRelay', 'Published media segment %{public}d through %{public}d ms, end=%{public}d',
      this.next - 1, Math.round(this.sourceEnd * 1000), end ? 1 : 0);
  }

  private async spillSegment(item: PlaylistItem, cachePath: string): Promise<void> {
    const bytes = item.bytes;
    if (!bytes) {
      return;
    }
    const filePath = cachePath + '/' + item.sequence.toString() + '.m4s';
    const file = await fs.open(filePath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY)
      .catch((error: BusinessError) => Promise.reject(error));
    try {
      const written = await fs.write(file.fd, bytes.buffer).catch((error: BusinessError) => Promise.reject(error));
      if (written !== bytes.length) {
        throw new Error('Incomplete cached media segment');
      }
    } finally {
      await fs.close(file).catch(() => {});
    }
    item.cachedPath = filePath;
    item.bytes = undefined;
    this.alongside -= bytes.length;
  }

  private async readSegment(item: PlaylistItem): Promise<Uint8Array | undefined> {
    if (item.bytes) {
      return item.bytes;
    }
    if (!item.cachedPath) {
      return undefined;
    }
    const file = await fs.open(item.cachedPath, fs.OpenMode.READ_ONLY)
      .catch((error: BusinessError) => Promise.reject(error));
    try {
      const bytes = new Uint8Array(
        (await fs.stat(file.fd).catch((error: BusinessError) => Promise.reject(error))).size);
      return await fs.read(file.fd, bytes.buffer).catch((error: BusinessError) => Promise.reject(error)) ===
        bytes.length ? bytes : undefined;
    } finally {
      await fs.close(file).catch(() => {});
    }
  }

  finish(): void {
    if (!this.closed && !this.ended) {
      this.ended = true;
      hilog.info(0x0, 'PlayerRelay', 'Final playlist published');
    }
    if (!this.closed && !this.webmEnded) {
      this.webmEnded = true;
      if (this.webmPushUrl.length > 0) {
        finishPushStream(this.webmPushUrl);
      }
      this.webmSubscribers.forEach((chain, connection) => {
        const next = chain.then(() => connection.send({ data: '0\r\n\r\n' })).catch(() => {}).finally(() => {
          this.webmSubscribers.delete(connection);
          this.connections.delete(connection);
          connection.close().catch(() => {});
        });
        this.webmSubscribers.set(connection, next);
      });
    }
  }

  isFinished(): boolean {
    return this.ended;
  }

  timelineEnd(): number {
    return this.sourceEnd;
  }

  hasStartupWindow(minimumSeconds: number = 12): boolean {
    return this.ended || this.items.reduce((seconds, item) => seconds + item.seconds, 0) >= minimumSeconds;
  }

  publishedCount(): number {
    return this.next;
  }

  // FFmpeg 的 HLS live 逻辑以 EXT-X-TARGETDURATION 为重载间隔，mpv 放行后
  // 必须保证「窗口内可播时长 ≥ targetDuration」，否则首次耗尽分片后要等
  // 一个完整的重载间隔才拿得到新分片，表现为起播后卡顿。窗口与 targetDuration
  // 必须由同一份分片数据推导，保持 ahead = window - preroll ≥ target。
  startupTargetDuration(): number {
    let largest = 0;
    for (const item of this.items) {
      largest = Math.max(largest, Math.ceil(item.seconds));
    }
    // M3 批1 秒播调优：clamp 由 [4,8] 收紧到 [3,7]，早 ~1s 放行；典型 5s 分片
    // ceil 后为 5-6 不受影响，仅长分片（>8s）与极短分片（<4s）阈值下调。
    // 回退值：Math.min(8, Math.max(4, largest))。
    return Math.min(7, Math.max(3, largest));
  }

  // 不额外 +1：targetDuration 按 ceil(分片时长) 取整，v1.0.12 实测直播
  // 5.005s 分片 → target 6 → 阈值 6+3+1=10s，而两段分片只累计 9.94s，+1
  // 冗余与 ceil 边界共同过冲，放行永远差一口气，用户盯冻结首帧 15s 后切
  // 走。window = target + preroll 时 ahead = target（不变量取等号仍成立），
  // ceil 相对真实分片时长的余量已留给 FFmpeg 的重载间隔。
  startupWindowSeconds(preroll: number): number {
    // M3 批1：cap 由 12 下调到 10（切画质长窗口场景早 ~2s 放行；首开窗口
    // = target+2 通常 < 10 不触 cap）。回退值：Math.min(12, ...)。
    return Math.min(10, this.startupTargetDuration() + Math.max(0, preroll));
  }

  beginNear(seconds: number, nativePlayback: boolean = false, preroll: number = 3): number {
    if (nativePlayback) {
      this.targetDuration = this.startupTargetDuration();
    }
    const earliest = nativePlayback ? Math.max(0, seconds - preroll) : seconds;
    let index = 0;
    while (index + 1 < this.items.length && this.items[index + 1].start <= earliest) {
      index++;
    }
    this.items.splice(0, index).forEach(item => { this.alongside -= item.bytes?.length ?? 0; });
    this.inMemoryStart = Math.max(0, this.inMemoryStart - index);
    const begin = this.items[0]?.start ?? 0;
    this.startOffset = nativePlayback ? 0 : Math.max(0, Math.min(seconds, this.sourceEnd) - begin);
    return begin;
  }

  close(): void {
    this.closed = true;
    this.webmEnded = true;
    this.webmDelivered = false;
    if (this.webmPushUrl.length > 0) {
      const pushUrl = this.webmPushUrl;
      this.webmPushUrl = '';
      try {
        unregisterStream(pushUrl);
      } catch (_) {
      }
    }
    this.webmSubscribers.clear();
    this.webmChunks = [];
    this.webmInit = undefined;
    for (const connection of this.connections) {
      connection.close().catch(() => {});
    }
    this.connections.clear();
    this.items = [];
    this.init = undefined;
    this.server.close().catch(() => {});
    if (this.cachePath) {
      fs.rmdir(this.cachePath).catch(() => {});
    }
  }

  private async writeWebmChunk(connection: socket.TCPSocketConnection, bytes: Uint8Array): Promise<void> {
    if (this.closed || bytes.byteLength === 0) {
      return;
    }
    // 按 256 KiB 切片发送 HTTP chunked 帧：避免把 10~15 MB 单个 WebM 分片一次塞进
    // TCPSocketConnection.send() 导致内核回环缓冲背压阻塞 FFRT 线程超过 1s。
    const sliceLimit = 262144;
    let offset = 0;
    while (offset < bytes.byteLength) {
      if (this.closed) {
        return;
      }
      const end = Math.min(offset + sliceLimit, bytes.byteLength);
      const len = end - offset;
      const head = len.toString(16) + '\r\n';
      const headLen = head.length;
      const frame = new Uint8Array(headLen + len + 2);
      for (let i = 0; i < headLen; i++) {
        frame[i] = head.charCodeAt(i);
      }
      frame.set(bytes.subarray(offset, end), headLen);
      frame[headLen + len] = 13; // '\r'
      frame[headLen + len + 1] = 10; // '\n'
      await connection.send({ data: frame.buffer });
      offset = end;
    }
  }

  private attachWebmSubscriber(connection: socket.TCPSocketConnection): void {
    if (this.closed || !this.webmInit) {
      connection.send({ data: 'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n' })
        .catch(() => {}).finally(() => {
          this.connections.delete(connection);
          connection.close().catch(() => {});
        });
      return;
    }
    const initBytes = this.webmInit;
    const existing = this.webmChunks.slice();
    this.webmDelivered = true;
    this.webmChunks = [];
    const header = 'HTTP/1.1 200 OK\r\nContent-Type: video/webm\r\nTransfer-Encoding: chunked\r\n' +
      'Connection: close\r\nCache-Control: no-store\r\n\r\n';
    const initialChain = (async (): Promise<void> => {
      await connection.send({ data: header });
      await this.writeWebmChunk(connection, initBytes);
      for (let i = 0; i < existing.length; i++) {
        await this.writeWebmChunk(connection, existing[i]);
      }
      if (this.webmEnded) {
        await connection.send({ data: '0\r\n\r\n' });
        this.webmSubscribers.delete(connection);
        this.connections.delete(connection);
        await connection.close().catch(() => {});
      }
    })().catch((error: BusinessError) => {
      if (!this.closed) {
        hilog.warn(0x0, 'PlayerRelay', 'WebM relay initial write failed: code=%{public}d msg=%{public}s',
          error?.code ?? -1, error?.message ?? `${error}`);
      }
      this.webmSubscribers.delete(connection);
      this.connections.delete(connection);
      connection.close().catch(() => {});
    });
    if (!this.webmEnded) {
      this.webmSubscribers.set(connection, initialChain);
    }
  }

  private accept(connection: socket.TCPSocketConnection): void {
    if (this.closed || this.connections.size >= 12) {
      connection.close().catch(() => {});
      return;
    }
    this.connections.add(connection);
    let received = '';
    let handled = false;
    const timeout = setTimeout(() => connection.close().catch(() => {}), 8000);
    connection.on('close', () => {
      clearTimeout(timeout);
      this.webmSubscribers.delete(connection);
      this.connections.delete(connection);
    });
    connection.on('error', () => {
      this.webmSubscribers.delete(connection);
      connection.close().catch(() => {});
    });
    connection.on('message', event => {
      if (handled) {
        return;
      }
      received += this.decoder.decodeToString(new Uint8Array(event.message));
      if (received.length > 8192) {
        handled = true;
        connection.close().catch(() => {});
      } else if (received.includes('\r\n\r\n')) {
        handled = true;
        const reqMatch = /^(GET|HEAD) (\/[^ ]*) HTTP\/1\.[01]\r\n/.exec(received);
        if (reqMatch && reqMatch[1] === 'GET' && reqMatch[2] === this.token + 'video.webm') {
          clearTimeout(timeout);
          this.attachWebmSubscriber(connection);
          return;
        }
        this.reply(connection, received).catch(() => {}).finally(() => {
          this.connections.delete(connection);
          connection.close().catch(() => {});
        });
      }
    });
  }

  private manifest(): Uint8Array {
    const lines = ['#EXTM3U', '#EXT-X-VERSION:7', '#EXT-X-TARGETDURATION:' + this.targetDuration,
      '#EXT-X-MEDIA-SEQUENCE:' + (this.items[0]?.sequence ?? 0),
      '#EXT-X-START:TIME-OFFSET=' + this.startOffset.toFixed(3) + ',PRECISE=YES', '#EXT-X-MAP:URI="' + this.base + 'init.mp4"'];
    if (this.keepTimeline) {
      lines.push('#EXT-X-PLAYLIST-TYPE:EVENT');
    }
    for (const item of this.items) {
      lines.push('#EXTINF:' + item.seconds.toFixed(3) + ',', this.base + item.sequence + '.m4s');
    }
    if (this.ended) {
      lines.push('#EXT-X-ENDLIST');
    }
    return this.encoder.encodeInto(lines.join('\n') + '\n');
  }

  // FFmpeg 的 HLS live 重载以 TARGETDURATION 为间隔：mpv 首次 m3u8 只拿到
  // 单个分片时，若该分片不足以起播（音/视轨不齐），要干等一个完整重载间隔
  // （实测 6~7s）才拿得到后续分片。首次播放列表请求先等满 3 个分片（或流已
  // 结束），让 mpv 一次拿到足够起播的窗口；4s 上限防止 UMP 断供时连单分片
  // 清单都拿不到（accept 的 8s 连接超时覆盖此等待）。
  // r17 实证（直播 MSE 捕获断供型会话）：FFmpeg 打开 URL 会拉取 playlist 两
  // 次（probe 探测一次 + hls read_header 一次），断供下每次都等满 4s 上限，
  // start-file→file-loaded 卡 8.45-8.53s（Pattern X 的 9s 主成分）。故：
  // 1) playlistServed——首服后所有后续请求（含 read_header 与播放中的 live
  //    重载）立即返回，消除双等待叠加；
  // 2) 断流豁免——已有分片但 >600ms 无新分片（直播接管后页面供片停滞的典
  //    型形态）时不再苦等 3 个，按现有分片立即放行。
  private async awaitStartupEntries(): Promise<void> {
    const deadline = Date.now() + 4000;
    while (!this.closed && !this.ended && this.next < 3 && Date.now() < deadline &&
      (this.next === 0 || Date.now() - this.lastAppendAt < 600)) {
      await new Promise<void>(resolve => setTimeout(resolve, 120));
    }
  }

  private async reply(connection: socket.TCPSocketConnection, request: string): Promise<void> {
    const match = /^(GET|HEAD) (\/[^ ]*) HTTP\/1\.[01]\r\n/.exec(request);
    let type = 'video/mp4';
    let content: Uint8Array | undefined;
    if (match && match[2].startsWith(this.token)) {
      const path = match[2].slice(this.token.length);
      if (path === 'stream.m3u8') {
        if (!this.playlistServed) {
          this.playlistServed = true;
          await this.awaitStartupEntries();
        }
        content = this.manifest();
        type = 'application/vnd.apple.mpegurl';
      } else if (path === 'init.mp4') {
        content = this.init;
      } else if (/^\d+\.m4s$/.test(path)) {
        const number = Number.parseInt(path);
        const first = this.items[0]?.sequence ?? 0;
        const segment = this.items[number - first];
        if (segment) {
          content = await this.readSegment(segment);
        }
      }
    }
    let status = content ? '200 OK' : '404 Not Found';
    let range = '';
    const requested = /^Range: bytes=(\d+)-(\d*)\r?$/im.exec(request);
    if (content && requested) {
      const start = Number(requested[1]);
      const end = Math.min(requested[2] ? Number(requested[2]) : content.length - 1, content.length - 1);
      if (start <= end) {
        range = 'Content-Range: bytes ' + start + '-' + end + '/' + content.length + '\r\n';
        content = content.slice(start, end + 1);
        status = '206 Partial Content';
      } else {
        content = undefined;
        status = '416 Range Not Satisfiable';
      }
    }
    const header = 'HTTP/1.1 ' + status + '\r\nContent-Type: ' + type + '\r\nContent-Length: ' +
      (content?.length ?? 0) + '\r\nConnection: close\r\nCache-Control: no-store\r\n' + range + '\r\n';
    await connection.send({ data: header }).catch((error: BusinessError) => Promise.reject(error));
    if (content && match?.[1] === 'GET') {
      await connection.send({ data: content.buffer }).catch((error: BusinessError) => Promise.reject(error));
    }
  }
}
