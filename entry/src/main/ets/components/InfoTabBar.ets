import { AttributeUpdater } from '@kit.ArkUI';
import { tr } from '../i18n/UiLanguage';

const INK = $r('app.color.page_text');
const SECONDARY = $r('app.color.page_secondary');
const INDICATOR_WIDTH = 20;
const INDICATOR_HEIGHT = 3;

/**
 * 详情标签栏指示条属性直通更新器：
 * 在 Tabs 120Hz 跟手滑动期间直接更新指示条的 GPU translateX，
 * 不触发任何 @State 标脏与 ArkUI 重新 build/Measure/Layout。
 */
class TabIndicatorUpdater extends AttributeUpdater<ColumnAttribute> {
  private barWidth: number = 0;
  private tabCount: number = 3;
  private progress: number = 0;
  private lastX: number = Number.NaN;
  private lastVisible: boolean = false;

  initializeModifier(instance: ColumnAttribute): void {
    this.applyTo(instance, true);
  }

  setLayout(barWidth: number, tabCount: number): void {
    const safeCount = Math.max(1, tabCount);
    if (Math.abs(barWidth - this.barWidth) < 0.1 && safeCount === this.tabCount) {
      return;
    }
    this.barWidth = barWidth;
    this.tabCount = safeCount;
    this.apply(true);
  }

  setProgress(progress: number): void {
    const maxIndex = Math.max(0, this.tabCount - 1);
    const clamped = Math.max(0, Math.min(maxIndex, progress));
    if (Math.abs(clamped - this.progress) < 0.0005 && this.lastVisible) {
      return;
    }
    this.progress = clamped;
    this.apply(false);
  }

  private computeX(): number {
    const slotWidth = this.barWidth / Math.max(1, this.tabCount);
    return (this.progress + 0.5) * slotWidth - INDICATOR_WIDTH / 2;
  }

  private apply(force: boolean): void {
    const attr = this.attribute;
    if (!attr) {
      return;
    }
    this.applyTo(attr, force);
  }

  private applyTo(attr: ColumnAttribute, force: boolean): void {
    const visible = this.barWidth > 0;
    if (visible !== this.lastVisible || force) {
      attr.opacity(visible ? 1 : 0);
      this.lastVisible = visible;
    }
    if (!visible) {
      return;
    }
    const x = this.computeX();
    if (force || Number.isNaN(this.lastX) || Math.abs(x - this.lastX) >= 0.05) {
      attr.translate({ x });
      this.lastX = x;
    }
  }
}

/**
 * 协调 Watch 页 Tabs 与 InfoTabBar 之间的实时指示条位置和标签高亮状态。
 * 非状态类：所有每帧更新仅通过 AttributeUpdater 直达指示条节点，不触发父组件 Watch 重绘。
 */
export class InfoTabBarController {
  private updater?: TabIndicatorUpdater;
  private onVisualIndexChange?: (index: number) => void;
  private barWidth: number = 0;
  private tabCount: number = 3;
  private visualIndex: number = 0;
  private progress: number = 0;
  private animating: boolean = false;
  private animFrom: number = 0;
  private animTo: number = 0;

  currentVisualIndex(): number {
    return this.visualIndex;
  }

  attach(updater: TabIndicatorUpdater, onVisualIndexChange: (index: number) => void, tabCount: number): void {
    this.updater = updater;
    this.onVisualIndexChange = onVisualIndexChange;
    this.tabCount = Math.max(1, tabCount);
    const maxIndex = Math.max(0, this.tabCount - 1);
    this.visualIndex = Math.max(0, Math.min(maxIndex, this.visualIndex));
    this.progress = Math.max(0, Math.min(maxIndex, this.progress));
    if (this.barWidth > 0) {
      updater.setLayout(this.barWidth, this.tabCount);
    }
    updater.setProgress(this.progress);
  }

  detach(updater: TabIndicatorUpdater): void {
    if (this.updater === updater) {
      this.updater = undefined;
      this.onVisualIndexChange = undefined;
    }
  }

  setLayout(barWidth: number, tabCount: number): void {
    this.barWidth = barWidth;
    this.tabCount = Math.max(1, tabCount);
    this.updater?.setLayout(this.barWidth, this.tabCount);
    this.updater?.setProgress(this.progress);
  }

  setTabCount(tabCount: number): void {
    this.tabCount = Math.max(1, tabCount);
    this.updater?.setLayout(this.barWidth, this.tabCount);
    this.updater?.setProgress(this.progress);
  }

  /** 跟手拖拽过程逐帧回调（vp 偏移）。 */
  onGestureSwipe(index: number, currentOffset: number): void {
    if (!Number.isFinite(currentOffset) || this.barWidth <= 0) {
      return;
    }
    // 用户在动画途中再次手指接管时，立即切回实时跟手态。
    this.animating = false;
    const progress = index - currentOffset / this.barWidth;
    this.updateProgress(progress, true);
  }

  /** 切页动画开始（点击标签或松手惯性滑行）：立即切换目标标签文字高亮，消除 onChange 延迟。 */
  onAnimationStart(index: number, targetIndex: number): void {
    this.animating = true;
    this.animFrom = index;
    this.animTo = targetIndex;
    this.setVisualIndex(targetIndex);
  }

  /**
   * Tabs 滑动逐帧回调（覆盖手指拖拽、松手回弹/惯性滑行及 changeIndex 跨页跳转）。
   * - 跨非相邻页点击跳转（|animTo - animFrom| > 1）：仅跟踪 animTo 页面归一化进度，避免两页坐标不一致引起抖动；
   * - 相邻页拖拽/滑动：任一可见页均满足 continuousIndex = index - position。
   */
  onContentDidScroll(_selectedIndex: number, index: number, position: number, mainAxisLength: number): void {
    if (!Number.isFinite(position) || mainAxisLength <= 0) {
      return;
    }
    if (this.animating && Math.abs(this.animTo - this.animFrom) > 1) {
      if (index !== this.animTo) {
        return;
      }
      const rawT = this.animTo > this.animFrom ? 1 - position : 1 + position;
      const t = Math.max(0, Math.min(1, rawT));
      const progress = this.animFrom + (this.animTo - this.animFrom) * t;
      this.updateProgress(progress, false);
      return;
    }
    this.updateProgress(index - position, !this.animating);
  }

  /** 切页动画结束（含手势中断）：归位到精确目标索引。 */
  onAnimationEnd(index: number): void {
    this.animating = false;
    this.updateProgress(index, false);
    this.setVisualIndex(index);
  }

  /** 非动画态程序化切页（退出全屏、恢复状态、直播标签动态出现等）同步归位。 */
  syncSettledIndex(index: number): void {
    if (this.animating) {
      return;
    }
    this.updateProgress(index, false);
    this.setVisualIndex(index);
  }

  private updateProgress(rawProgress: number, updateHighlight: boolean): void {
    const maxIndex = Math.max(0, this.tabCount - 1);
    const clamped = Math.max(0, Math.min(maxIndex, rawProgress));
    this.progress = clamped;
    this.updater?.setProgress(clamped);
    if (updateHighlight) {
      const nearest = Math.round(clamped);
      if (nearest !== this.visualIndex) {
        this.setVisualIndex(nearest);
      }
    }
  }

  private setVisualIndex(index: number): void {
    const maxIndex = Math.max(0, this.tabCount - 1);
    const clamped = Math.max(0, Math.min(maxIndex, index));
    if (clamped === this.visualIndex) {
      return;
    }
    this.visualIndex = clamped;
    this.onVisualIndexChange?.(clamped);
  }
}

/**
 * 播放页详情标签栏（简介 / 评论 / 直播聊天 / 推荐）：
 * 独立轻量组件 + 共享连续指示条，拖拽与点按全程 120Hz 贴手滑动，且与 Watch 播放态完全隔离。
 */
@Component
export struct InfoTabBar {
  @Prop uiLocale: string = 'zh-Hans';
  @Prop commentSuffix: string = '';
  @Prop @Watch('onTabCountChanged') liveChat: boolean = false;
  @Prop accent: string = '#16634F';
  controller: InfoTabBarController = new InfoTabBarController();
  onSelect: (tab: number) => void = () => {};
  @State private visualIndex: number = 0;
  private indicatorUpdater: TabIndicatorUpdater = new TabIndicatorUpdater();

  private tabCount(): number {
    return this.liveChat ? 4 : 3;
  }

  aboutToAppear(): void {
    this.visualIndex = this.controller.currentVisualIndex();
    this.controller.attach(this.indicatorUpdater, (index: number) => {
      this.visualIndex = index;
    }, this.tabCount());
  }

  aboutToDisappear(): void {
    this.controller.detach(this.indicatorUpdater);
  }

  private onTabCountChanged(): void {
    this.controller.setTabCount(this.tabCount());
  }

  @Builder
  private tabCell(label: string, logicalTab: number, visualIdx: number, spoken: string) {
    Column() {
      Text(label)
        .fontSize(15)
        .fontWeight(this.visualIndex === visualIdx ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.visualIndex === visualIdx ? INK : SECONDARY)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .accessibilityText(spoken + (this.visualIndex === visualIdx ? tr('，已选中', this.uiLocale) : ''))
    .onClick(() => this.onSelect(logicalTab))
  }

  build() {
    Stack({ alignContent: Alignment.BottomStart }) {
      Row() {
        this.tabCell(tr('简介', this.uiLocale), 0, 0, tr('简介', this.uiLocale))
        this.tabCell(tr('评论', this.uiLocale) + this.commentSuffix, 1, 1, tr('评论', this.uiLocale))
        if (this.liveChat) {
          this.tabCell(tr('直播聊天', this.uiLocale), 2, 2, tr('直播聊天', this.uiLocale))
        }
        this.tabCell(tr('推荐', this.uiLocale), 3, this.liveChat ? 3 : 2, tr('推荐', this.uiLocale))
      }
      .width('100%')
      .height('100%')
      .padding({ bottom: 6 })

      Column()
        .width(INDICATOR_WIDTH)
        .height(INDICATOR_HEIGHT)
        .borderRadius(INDICATOR_HEIGHT / 2)
        .backgroundColor(this.accent)
        .margin({ bottom: 6 })
        .hitTestBehavior(HitTestMode.None)
        .attributeModifier(this.indicatorUpdater)
    }
    .width('100%')
    .height(46)
    .onSizeChange((_previous: SizeOptions, current: SizeOptions) => {
      const width = Number(current.width);
      if (Number.isFinite(width) && width > 0) {
        this.controller.setLayout(width, this.tabCount());
      }
    })
  }
}
