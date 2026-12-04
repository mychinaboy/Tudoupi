import { http } from '@kit.NetworkKit';
import { parseVideoId } from '../player/YouTubeLink';
import { ApiKey } from './ApiKey';
import { Video } from './Models';
import { ProxyHttp } from '../network/ProxyHttp';

interface SearchItem {
  id?: SearchId;
}

interface SearchId {
  videoId?: string;
}

interface SearchResponse {
  items?: SearchItem[];
}

interface Thumbnail {
  url?: string;
}

interface Thumbnails {
  standard?: Thumbnail;
  high?: Thumbnail;
  medium?: Thumbnail;
}

interface Snippet {
  title: string;
  channelTitle: string;
  thumbnails?: Thumbnails;
}

interface Status {
  privacyStatus?: string;
  embeddable?: boolean;
  madeForKids?: boolean;
}

interface ContentDetails {
  duration?: string;
  contentRating?: ContentRating;
}

interface ContentRating {
  ytRating?: string;
}

interface VideoItem {
  id: string;
  snippet?: Snippet;
  status?: Status;
  contentDetails?: ContentDetails;
}

interface VideoResponse {
  items?: VideoItem[];
}

interface ApiErrorResponse {
  error?: ApiError;
}

interface ApiError {
  status?: string;
  errors?: ApiErrorDetail[];
}

interface ApiErrorDetail {
  reason?: string;
}

function displayDuration(value: string): string {
  const match = /^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?$/.exec(value);
  if (!match || value === 'PT0S') {
    return '';
  }
  const hours = Number(match[1] || 0);
  const minutes = Number(match[2] || 0);
  const seconds = Number(match[3] || 0).toString().padStart(2, '0');
  return hours > 0 ? hours + ':' + minutes.toString().padStart(2, '0') + ':' + seconds : minutes + ':' + seconds;
}

export class YouTubeApi {
  private fixture: boolean;

  constructor(fixture: boolean) {
    this.fixture = fixture;
  }

  async key(): Promise<string> {
    const key = this.fixture ? '' : await ApiKey.read();
    if (!this.fixture && !key) {
      throw new Error('请先在「设置」添加 API Key');
    }
    return key;
  }

  async search(query: string, key: string): Promise<Video[]> {
    const result = JSON.parse(await this.get('search?part=snippet&type=video&videoEmbeddable=true' +
      '&videoSyndicated=true&maxResults=20&q=' + encodeURIComponent(query), key)) as SearchResponse;
    const ids: string[] = [];
    for (const item of result.items ?? []) {
      const id = item.id?.videoId;
      if (id && parseVideoId(id) === id && !ids.includes(id)) {
        ids.push(id);
      }
    }
    return this.videos(ids, key);
  }

  async videos(ids: string[], key: string): Promise<Video[]> {
    if (ids.length === 0) {
      return [];
    }
    const result = JSON.parse(await this.get('videos?part=snippet,status,contentDetails&id=' +
      encodeURIComponent(ids.join(',')), key)) as VideoResponse;
    const videos = new Map<string, Video>();
    for (const item of result.items ?? []) {
      if (!item.snippet || item.status?.privacyStatus !== 'public' || !item.status.embeddable ||
        item.contentDetails?.contentRating?.ytRating === 'ytAgeRestricted') {
        continue;
      }
      const thumbs = item.snippet.thumbnails;
      const image = thumbs?.standard?.url || thumbs?.high?.url || thumbs?.medium?.url || '';
      videos.set(item.id, {
        id: item.id,
        title: item.snippet.title,
        channel: item.snippet.channelTitle,
        thumbnail: image.startsWith('https://') ? image : '',
        duration: displayDuration(item.contentDetails?.duration || ''),
        kids: item.status.madeForKids !== false
      });
    }
    const ordered: Video[] = [];
    for (const id of ids) {
      const video = videos.get(id);
      if (video) {
        ordered.push(video);
      }
    }
    return ordered;
  }

  private async get(path: string, key: string): Promise<string> {
    const client = http.createHttp();
    let response: http.HttpResponse;
    try {
      const base = this.fixture ? 'http://127.0.0.1:39336/youtube/v3/' : 'https://www.googleapis.com/youtube/v3/';
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 8000,
        readTimeout: 15000
      };
      ProxyHttp.applyProxyToOptions(options, base + path);
      if (!this.fixture) {
        options.header = { 'X-Goog-Api-Key': key };
      }
      response = await client.request(base + path, options);
    } catch (_) {
      throw new Error('无法连接搜索服务，请检查网络后重试');
    } finally {
      client.destroy();
    }
    const body = typeof response.result === 'string' ? response.result : '';
    if (response.responseCode !== 200) {
      let reason = '';
      try {
        const error = (JSON.parse(body) as ApiErrorResponse).error;
        reason = error?.errors?.[0]?.reason || error?.status || '';
      } catch (_) {
      }
      if (response.responseCode === 429 || ['quotaExceeded', 'dailyLimitExceeded', 'rateLimitExceeded',
        'RESOURCE_EXHAUSTED'].includes(reason)) {
        throw new Error('已达到搜索配额，请稍后再试');
      }
      if (response.responseCode === 400 || response.responseCode === 403) {
        throw new Error('Google 拒绝此请求，请检查 API Key、项目权限和限制');
      }
      throw new Error('搜索服务暂时不可用');
    }
    return body;
  }
}
