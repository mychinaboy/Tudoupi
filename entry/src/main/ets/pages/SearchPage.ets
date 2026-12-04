import { tr } from '../i18n/UiLanguage';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { http } from '@kit.NetworkKit';
import { hilog } from '../utils/AppHilog';
import { HomeCard } from '../feed/HomeSnapshot';
import { youtubeLocalizedUrl } from '../player/PlaybackPreferences';
import { NativeBrowsePage } from './NativeBrowsePage';
import { ProxyHttp } from '../network/ProxyHttp';

interface SearchFilter {
  label: string;
  token: string;
}

const FILTERS: SearchFilter[] = [
  { label: '全部', token: '' },
  { label: '视频', token: 'EgIQAfABAQ%3D%3D' },
  { label: '频道', token: 'EgIQAvABAQ%3D%3D' },
  { label: '播放列表', token: 'EgIQA_ABAQ%3D%3D' }
];
const TEXT = $r('app.color.page_text');
const MUTED = $r('app.color.page_secondary');
const SURFACE = $r('app.color.page_surface');
const RAISED = $r('app.color.page_raised');

@Component
export struct SearchPage {
  @StorageProp('uiLocale') uiLocale: string = 'zh-Hans';
  @State input: string = '';
  @State submitted: string = '';
  @State filter: string = '';
  @State suggestions: string[] = [];
  @State recent: string[] = [];
  @StorageProp('videoLinkAccent') accent: string = '#175EE8';
  onVideo: (card: HomeCard) => void = () => {};
  onBrowse: (path: string, title: string) => void = () => {};
  private history?: preferences.Preferences;
  private timer: number = -1;
  private generation: number = 0;
  private request?: http.HttpRequest;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (context) {
      this.readHistory(context);
    }
  }

  aboutToDisappear(): void {
    this.cancelSuggestions();
  }

  private async readHistory(context: common.UIAbilityContext): Promise<void> {
    try {
      this.history = await preferences.getPreferences(context, { name: 'search_history' });
      const saved = await this.history.get('recent', '[]');
      if (typeof saved === 'string' && !this.recent.length) {
        this.recent = (JSON.parse(saved) as string[]).slice(0, 12);
      }
    } catch (_) {
      // Search still works if local history is unavailable.
    }
  }

  private async saveHistory(entries: string[]): Promise<void> {
    try {
      await this.history?.put('recent', JSON.stringify(entries));
      await this.history?.flush();
    } catch (_) {
      // Keep this session's recent searches visible.
    }
  }

  private cancelSuggestions(): void {
    ++this.generation;
    clearTimeout(this.timer);
    this.request?.destroy();
    this.request = undefined;
  }

  private edit(value: string): void {
    this.input = value;
    this.cancelSuggestions();
    this.suggestions = [];
    const query = value.trim();
    if (query && query !== this.submitted) {
      const generation = this.generation;
      this.timer = setTimeout(() => this.fetchSuggestions(query, generation), 300);
    }
  }

  private async fetchSuggestions(query: string, generation: number): Promise<void> {
    const request = http.createHttp();
    this.request = request;
    try {
      const url = youtubeLocalizedUrl('https://suggestqueries.google.com/complete/search?client=firefox&ds=yt&q=' +
        encodeURIComponent(query));
      const options: http.HttpRequestOptions = {
        expectDataType: http.HttpDataType.STRING, connectTimeout: 6000, readTimeout: 8000
      };
      ProxyHttp.applyProxyToOptions(options, url);
      const response = await request.request(url, options);
      if (generation === this.generation && response.responseCode === 200 && typeof response.result === 'string') {
        const result = JSON.parse(response.result) as Object[];
        const words = result[1] as string[];
        this.suggestions = Array.isArray(words) ? words.filter(word => typeof word === 'string' && word.length > 0)
          .slice(0, 8) : [];
        hilog.info(0, 'SearchPage', 'Suggestions count=%{public}d', this.suggestions.length);
      }
    } catch (_) {
      if (generation === this.generation) {
        hilog.warn(0, 'SearchPage', 'Suggestions unavailable');
      }
    } finally {
      if (this.request === request) {
        this.request = undefined;
        request.destroy();
      }
    }
  }

  private submit(value: string): void {
    const query = value.trim();
    if (!query) {
      return;
    }
    this.cancelSuggestions();
    this.suggestions = [];
    this.getUIContext().getFocusController().clearFocus();
    this.input = query;
    if (query !== this.submitted) {
      this.filter = '';
      this.submitted = query;
    }
    this.recent = [query].concat(this.recent.filter(term => term !== query)).slice(0, 12);
    this.saveHistory(this.recent);
  }

  private resultPath(query: string, filter: string): string {
    return '/results?search_query=' + encodeURIComponent(query) + (filter ? '&sp=' + encodeURIComponent(filter) : '');
  }

  @Builder
  entries() {
    Scroll() {
      Column({ space: 4 }) {
        if (!this.input.trim() && this.recent.length > 0) {
          Row() {
            Text(tr('最近搜索', this.uiLocale)).fontSize(14).fontColor(MUTED).layoutWeight(1)
            Button(tr('清空', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).fontSize(13).fontColor(this.accent)
              .onClick(() => {
                this.recent = [];
                this.saveHistory([]);
              })
          }.width('100%')
        }
        ForEach(this.input.trim() ? this.suggestions : this.recent, (term: string) => {
          Button({ buttonStyle: ButtonStyleMode.TEXTUAL }) {
            Row({ space: 12 }) {
              SymbolGlyph(this.input.trim() ? $r('sys.symbol.magnifyingglass') : $r('sys.symbol.clock'))
                .fontSize(16).fontColor([MUTED])
              Text(term).fontSize(15).fontColor(TEXT).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }.width('100%')
          }.width('100%').height(43).accessibilityText(term).onClick(() => this.submit(term))
        }, (term: string) => term)
      }.width('100%').padding({ left: 16, right: 16 }).alignItems(HorizontalAlign.Start)
    }.width('100%').height('100%').align(Alignment.Top)
  }

  build() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        TextInput({ placeholder: tr('搜索', this.uiLocale), text: this.input })
          .layoutWeight(1).height(42).fontColor(TEXT).backgroundColor(RAISED)
          .enterKeyType(EnterKeyType.Search).onChange(value => this.edit(value)).onSubmit(() => this.submit(this.input))
        Button(tr('搜索', this.uiLocale), { buttonStyle: ButtonStyleMode.TEXTUAL }).height(42).fontColor(this.accent)
          .enabled(this.input.trim().length > 0).onClick(() => this.submit(this.input))
      }.width('100%').padding({ left: 14, right: 10 })
      if (this.submitted && this.input.trim() === this.submitted) {
        Row({ space: 8 }) {
          ForEach(FILTERS, (option: SearchFilter) => {
            Button(tr(option.label, this.uiLocale), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
              .height(33).padding({ left: 12, right: 12 }).fontSize(13)
              .fontColor(this.filter === option.token ? Color.White : TEXT)
              .backgroundColor(this.filter === option.token ? this.accent : RAISED)
              .onClick(() => { this.filter = option.token; })
          }, (option: SearchFilter) => option.label)
        }.width('100%').padding({ left: 14, right: 14 })
      }
      Stack() {
        if (this.submitted) {
          ForEach([this.resultPath(this.submitted, this.filter)], (path: string) => {
            NativeBrowsePage({
              path, section: 'search', onVideo: card => this.onVideo(card),
              onBrowse: (path, title) => this.onBrowse(path, title)
            })
          }, (path: string) => path)
        }
        if (this.input.trim() !== this.submitted || !this.submitted) {
          Column() {
            this.entries()
          }.width('100%').height('100%').backgroundColor(SURFACE)
        }
      }.width('100%').layoutWeight(1)
    }.width('100%').height('100%').padding({ top: 5 }).backgroundColor(SURFACE)
  }
}
