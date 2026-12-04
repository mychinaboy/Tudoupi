import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { HomeCard } from './HomeSnapshot';
import { ProxyHttp } from '../network/ProxyHttp';

const MAX_THUMBNAIL_BYTES = 280000;

export class HomeThumbnails {
  private directory: string;
  private scheduled: Set<string> = new Set();
  private queue: HomeCard[] = [];
  private active: number = 0;

  constructor(cacheDir: string) {
    this.directory = cacheDir + '/home-thumbnails';
    try {
      fileIo.mkdirSync(this.directory, true);
    } catch (_) {
      // The cache directory is normally already present on later launches.
    }
  }

  cached(card: HomeCard): string {
    try {
      const path = this.path(card.id);
      return fileIo.accessSync(path) ? 'file://' + path : '';
    } catch (_) {
      return '';
    }
  }

  private path(id: string): string {
    return this.directory + '/' + id + '.img';
  }

  warm(cards: HomeCard[]): void {
    for (const card of cards) {
      if (!this.scheduled.has(card.id) && !this.cached(card)) {
        this.scheduled.add(card.id);
        this.queue.push(card);
      }
    }
    this.pump();
  }

  private pump(): void {
    while (this.active < 6 && this.queue.length > 0) {
      const card = this.queue.shift();
      if (card) {
        this.active++;
        this.download(card).finally(() => {
          this.active--;
          this.scheduled.delete(card.id);
          this.pump();
        });
      }
    }
  }

  private async download(card: HomeCard): Promise<void> {
    if (!/^https:\/\/i[0-9]*\.ytimg\.com\//.test(card.image) || !/^[A-Za-z0-9_-]{11}$/.test(card.id)) {
      return;
    }
    const client = http.createHttp();
    const dest = this.path(card.id);
    const temp = dest + '.tmp';
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 6000,
        readTimeout: 10000,
        maxLimit: MAX_THUMBNAIL_BYTES,
        usingCache: true
      };
      ProxyHttp.applyProxyToOptions(options, card.image);
      const response = await client.request(card.image, options);
      if (response.responseCode !== 200 || !(response.result instanceof ArrayBuffer) ||
        response.result.byteLength < 128 || response.result.byteLength > MAX_THUMBNAIL_BYTES) {
        return;
      }
      const file = await fileIo.open(temp, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
      try {
        await fileIo.write(file.fd, response.result);
      } finally {
        await fileIo.close(file);
      }
      await fileIo.rename(temp, dest);
    } catch (_) {
      // A missing thumbnail can still be fetched through ArkUI when the network returns.
    } finally {
      client.destroy();
    }
  }
}
