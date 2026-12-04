import { http } from '@kit.NetworkKit';
import { image } from '@kit.ImageKit';
import { ProxyHttp } from '../network/ProxyHttp';
import { hilog } from '../utils/AppHilog';

const TAG = 'Storyboard';
const MAX_CACHE_PAGES = 6;
const MAX_CACHE_THUMBS = 48;

interface StoryboardLevel {
  pageUrl: string;
  paged: boolean;
  frameWidth: number;
  frameHeight: number;
  totalCount: number;
  cols: number;
  rows: number;
  intervalMs: number;
}

interface StoryboardPage {
  bytes: ArrayBuffer;
  width: number;
  height: number;
}

/**
 * 解析 YouTube playerStoryboardSpecRenderer.spec，
 * 为拖动进度条提供时间点预览缩略图（从 storyboard 雪碧图裁剪）。
 */
export class StoryboardThumbnails {
  private level?: StoryboardLevel;
  private pageCache: Map<string, StoryboardPage> = new Map();
  private thumbCache: Map<string, image.PixelMap> = new Map();
  private failedPages: Set<string> = new Set();

  constructor(spec: string) {
    const parts = spec.split('|');
    if (parts.length < 2) {
      return;
    }
    const template = parts[0];
    let chosen: StoryboardLevel | undefined = undefined;
    for (let i = 1; i < parts.length; i++) {
      const fields = parts[i].split('#');
      if (fields.length !== 8) {
        continue;
      }
      const frameWidth = Number.parseInt(fields[0]);
      const frameHeight = Number.parseInt(fields[1]);
      const totalCount = Number.parseInt(fields[2]);
      const cols = Number.parseInt(fields[3]);
      const rows = Number.parseInt(fields[4]);
      const intervalMs = Number.parseInt(fields[5]);
      const name = fields[6];
      const sigh = fields[7];
      if (!(frameWidth > 0) || !(frameHeight > 0) || !(cols > 0) || !(rows > 0) ||
        !(intervalMs > 0) || !sigh) {
        continue;
      }
      const pageUrl = template.replace('$L', (i - 1).toString())
        .replace('$N', name) + '&sigh=' + sigh;
      const level: StoryboardLevel = {
        pageUrl,
        paged: pageUrl.indexOf('$M') >= 0,
        frameWidth,
        frameHeight,
        totalCount,
        cols,
        rows,
        intervalMs
      };
      // 优先选 160 宽左右的档位（移动端拖动预览常用），没有则保留首个可用档。
      if (frameWidth >= 100 && frameWidth <= 240) {
        chosen = level;
        break;
      }
      chosen = chosen ?? level;
    }
    this.level = chosen;
    if (chosen) {
      hilog.info(0x0, TAG, 'Storyboard ready %{public}dx%{public}d interval=%{public}dms total=%{public}d',
        chosen.frameWidth, chosen.frameHeight, chosen.intervalMs, chosen.totalCount);
    }
  }

  isAvailable(): boolean {
    return this.level !== undefined;
  }

  async thumbnail(seconds: number): Promise<image.PixelMap | undefined> {
    const level = this.level;
    if (!level || !Number.isFinite(seconds) || seconds < 0) {
      return undefined;
    }
    const frameIndex = Math.min(level.totalCount > 0 ? level.totalCount - 1 : 0,
      Math.floor(seconds * 1000 / level.intervalMs));
    if (frameIndex < 0) {
      return undefined;
    }
    const pageSize = level.cols * level.rows;
    const pageIndex = level.paged ? Math.floor(frameIndex / pageSize) : 0;
    const indexInPage = level.paged ? frameIndex % pageSize : frameIndex;
    const key = pageIndex.toString() + ':' + indexInPage.toString();
    const cached = this.thumbCache.get(key);
    if (cached) {
      return cached;
    }
    const page = await this.loadPage(level, pageIndex);
    if (!page) {
      return undefined;
    }
    const col = indexInPage % level.cols;
    const row = Math.floor(indexInPage / level.cols);
    const regionWidth = Math.min(level.frameWidth, page.width - col * level.frameWidth);
    const regionHeight = Math.min(level.frameHeight, page.height - row * level.frameHeight);
    if (regionWidth <= 0 || regionHeight <= 0) {
      return undefined;
    }
    const source = image.createImageSource(page.bytes.slice(0));
    try {
      const pixel = await source.createPixelMap({
        desiredRegion: {
          size: { width: regionWidth, height: regionHeight },
          x: col * level.frameWidth,
          y: row * level.frameHeight
        }
      });
      this.cacheThumb(key, pixel);
      return pixel;
    } catch (_) {
      return undefined;
    } finally {
      await source.release();
    }
  }

  clear(): void {
    this.thumbCache.forEach((pixel: image.PixelMap) => {
      pixel.release().catch(() => {});
    });
    this.thumbCache.clear();
    this.pageCache.clear();
    this.failedPages.clear();
  }

  private cacheThumb(key: string, pixel: image.PixelMap): void {
    if (this.thumbCache.size >= MAX_CACHE_THUMBS) {
      for (const oldest of this.thumbCache.keys()) {
        const evicted = this.thumbCache.get(oldest);
        evicted?.release().catch(() => {});
        this.thumbCache.delete(oldest);
        break;
      }
    }
    this.thumbCache.set(key, pixel);
  }

  private async loadPage(level: StoryboardLevel, pageIndex: number): Promise<StoryboardPage | undefined> {
    const url = level.paged ? level.pageUrl.replace('$M', pageIndex.toString()) : level.pageUrl;
    const cached = this.pageCache.get(url);
    if (cached) {
      return cached;
    }
    if (this.failedPages.has(url)) {
      return undefined;
    }
    const request = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        expectDataType: http.HttpDataType.ARRAY_BUFFER, connectTimeout: 6000, readTimeout: 10000
      };
      ProxyHttp.applyProxyToOptions(options, url);
      const response = await request.request(url, options);
      const bytes = response.result;
      if (response.responseCode !== 200 || !(bytes instanceof ArrayBuffer) || bytes.byteLength === 0 ||
        bytes.byteLength > 4 * 1024 * 1024) {
        this.failedPages.add(url);
        return undefined;
      }
      const source = image.createImageSource(bytes.slice(0));
      try {
        const info = await source.getImageInfo();
        const page: StoryboardPage = { bytes, width: info.size.width, height: info.size.height };
        this.cachePage(url, page);
        return page;
      } finally {
        await source.release();
      }
    } catch (_) {
      this.failedPages.add(url);
      return undefined;
    } finally {
      request.destroy();
    }
  }

  private cachePage(url: string, page: StoryboardPage): void {
    if (this.pageCache.size >= MAX_CACHE_PAGES) {
      for (const oldest of this.pageCache.keys()) {
        this.pageCache.delete(oldest);
        break;
      }
    }
    this.pageCache.set(url, page);
  }
}
