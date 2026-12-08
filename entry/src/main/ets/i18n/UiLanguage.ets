import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { i18n } from '@kit.LocalizationKit';
import { hilog } from '../utils/AppHilog';
import { SettingChoice } from '../player/PlaybackPreferences';

export const UI_LANGUAGES: SettingChoice[] = [
  { value: 'system', label: '跟随系统' },
  { value: 'zh-Hans', label: '简体中文' }, { value: 'zh-Hant', label: '繁體中文' },
  { value: 'en-US', label: 'English (US)' }, { value: 'en-GB', label: 'English (UK)' },
  { value: 'fr-FR', label: 'Français' }, { value: 'de-DE', label: 'Deutsch' },
  { value: 'ja-JP', label: '日本語' }, { value: 'ko-KR', label: '한국어' },
  { value: 'it-IT', label: 'Italiano' }, { value: 'nl-NL', label: 'Nederlands' },
  { value: 'es-ES', label: 'Español' }, { value: 'pt-PT', label: 'Português' },
  { value: 'ru-RU', label: 'Русский' }, { value: 'pl-PL', label: 'Polski' },
  { value: 'vi-VN', label: 'Tiếng Việt' }, { value: 'id-ID', label: 'Bahasa Indonesia' },
  { value: 'ms-MY', label: 'Bahasa Melayu' }, { value: 'th-TH', label: 'ไทย' },
  { value: 'lo-LA', label: 'ພາສາລາວ' }, { value: 'km-KH', label: 'ភាសាខ្មែរ' },
  { value: 'my-MM', label: 'မြန်မာ' }
];

let dictionary: Record<string, string> = {};
let locale = '';
let choice = 'system';
let generation = 0;

function resolveLocale(tag: string): string {
  const parts = tag.toLowerCase().replace(/_/g, '-').split('-');
  if (parts[0] === 'zh') {
    return parts.includes('hant') || (!parts.includes('hans') &&
      parts.some(part => ['hk', 'mo', 'tw'].includes(part))) ? 'zh-Hant' : 'zh-Hans';
  }
  if (parts[0] === 'en') {
    return parts.includes('gb') ? 'en-GB' : 'en-US';
  }
  return UI_LANGUAGES.find(option => option.value.startsWith(parts[0] + '-'))?.value ?? 'en-US';
}

export function tr(source: string, _locale: string = ''): string {
  return dictionary[source] || source;
}

export async function setUiLanguage(context: common.UIAbilityContext, language: string,
  persist: boolean = false): Promise<void> {
  const nextLocale = resolveLocale(language === 'system' ? i18n.System.getSystemLanguage() : language);
  if (locale === nextLocale && choice === language && !persist) {
    return;
  }
  const revision = ++generation;
  let next: Record<string, string> = {};
  if (nextLocale !== 'zh-Hans') {
    try {
      const bytes = await context.resourceManager.getRawFileContent('ui-locales/' + nextLocale + '.json');
      next = JSON.parse(new util.TextDecoder('utf-8').decodeToString(bytes)) as Record<string, string>;
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, 'UiLanguage', 'load locale %{public}s failed: %{public}s',
        nextLocale, err.message ?? String(error));
      return;
    }
  }
  if (revision !== generation) return;
  if (persist) {
    try {
      const store = await preferences.getPreferences(context, { name: 'app-language' });
      if (revision !== generation) return;
      await store.put('language', language);
      await store.flush();
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, 'UiLanguage', 'persist language %{public}s failed: %{public}s',
        language, err.message ?? String(error));
      return;
    }
  }
  if (revision !== generation) return;
  locale = nextLocale;
  choice = language;
  dictionary = next;
  AppStorage.setOrCreate('uiLanguage', language);
  AppStorage.setOrCreate('uiLocale', nextLocale);
}

export async function initializeUiLanguage(context: common.UIAbilityContext): Promise<void> {
  let selected = 'system';
  try {
    const store = await preferences.getPreferences(context, { name: 'app-language' });
    const saved = await store.get('language', 'system');
    if (typeof saved === 'string' && UI_LANGUAGES.some(option => option.value === saved)) {
      selected = saved;
    }
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, 'UiLanguage', 'read saved language failed: %{public}s', err.message ?? String(error));
  }
  await setUiLanguage(context, selected);
}

export function updateSystemUiLanguage(context: common.UIAbilityContext): void {
  if (locale && choice === 'system') {
    setUiLanguage(context, 'system').catch(() => {});
  }
}
