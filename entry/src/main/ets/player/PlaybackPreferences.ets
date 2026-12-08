export interface SettingChoice {
  value: string;
  label: string;
}

export const DEFAULT_QUALITY = 'hd1080';
export const QUALITY_CHOICES: SettingChoice[] = [
  { value: 'auto', label: '自动' },
  { value: 'highres', label: '4320p' },
  { value: 'hd2160', label: '2160p' },
  { value: 'hd1440', label: '1440p' },
  { value: 'hd1080', label: '1080p' },
  { value: 'hd720', label: '720p' },
  { value: 'large', label: '480p' },
  { value: 'medium', label: '360p' },
  { value: 'small', label: '240p' },
  { value: 'tiny', label: '144p' }
];
export const STREAM_QUALITIES: SettingChoice[] = [
  { value: 'highres', label: '4320p' },
  { value: 'hd2160', label: '2160p' },
  { value: 'hd1440', label: '1440p' },
  { value: 'hd1080', label: '1080p' },
  { value: 'hd720', label: '720p' },
  { value: 'large', label: '480p' },
  { value: 'medium', label: '360p' },
  { value: 'small', label: '240p' },
  { value: 'tiny', label: '144p' }
];
export const CONTENT_LANGUAGES: SettingChoice[] = [
  { value: '', label: '默认' },
  { value: 'zh-CN', label: '简体中文' },
  { value: 'zh-TW', label: '繁體中文' },
  { value: 'en', label: 'English' },
  { value: 'ja', label: '日本語' },
  { value: 'ko', label: '한국어' },
  { value: 'fr', label: 'Français' }, { value: 'de', label: 'Deutsch' },
  { value: 'it', label: 'Italiano' }, { value: 'nl', label: 'Nederlands' },
  { value: 'es', label: 'Español' }, { value: 'pt', label: 'Português' },
  { value: 'ru', label: 'Русский' }, { value: 'pl', label: 'Polski' },
  { value: 'vi', label: 'Tiếng Việt' }, { value: 'id', label: 'Bahasa Indonesia' },
  { value: 'ms', label: 'Bahasa Melayu' }, { value: 'th', label: 'ไทย' },
  { value: 'lo', label: 'ພາສາລາວ' }, { value: 'km', label: 'ភាសាខ្មែរ' },
  { value: 'my', label: 'မြန်မာ' }
];
export const CONTENT_REGIONS: SettingChoice[] = [
  { value: '', label: '默认' },
  { value: 'HK', label: '中国香港' },
  { value: 'TW', label: '中国台湾' },
  { value: 'US', label: '美国' },
  { value: 'GB', label: '英国' },
  { value: 'JP', label: '日本' },
  { value: 'SG', label: '新加坡' }
];

export function youtubeLocaleParams(): string {
  const language = AppStorage.get<string>('contentLanguage') || '';
  const region = AppStorage.get<string>('contentRegion') || '';
  const query: string[] = [];
  if (language) {
    query.push('hl=' + encodeURIComponent(language));
  }
  if (region) {
    query.push('gl=' + encodeURIComponent(region));
  }
  return query.join('&');
}

export function youtubeLocalizedUrl(url: string): string {
  const query = youtubeLocaleParams();
  return query ? url + (url.includes('?') ? '&' : '?') + query : url;
}
