/*
 * Shorts 翻页策略（纯逻辑，无 UI 状态）：
 * 拖拽跟手偏移、翻页提交判定、相邻页暂存规则、预热资格。此前散在
 * Index.ets 的手势回调里与渲染状态混写，阈值调整无从单测。
 * Index 保留 @State 与动画编排，决策全部委托到这里。
 */

import { WatchParams } from '../catalog/Models';

export class ShortsFeedController {
  /** 拖拽跟手偏移：有相邻页时整屏跟随（±viewport 夹取），无相邻页时橡皮筋阻尼。 */
  static dragOffsetFor(offset: number, hasAdjacent: boolean, viewportHeight: number): number {
    if (hasAdjacent) {
      return Math.max(-viewportHeight, Math.min(viewportHeight, offset));
    }
    return Math.sign(offset) * Math.min(64, Math.abs(offset) * 0.22);
  }

  /** 翻页提交：位移过阈值（视口 20%，54~140px 夹取）或快速轻扫（≥22px 且 ≥700px/s 同向）。 */
  static shouldCommitDrag(offset: number, velocity: number, viewportHeight: number): boolean {
    const distance = Math.abs(offset);
    const flick = distance >= 22 && Math.abs(velocity) >= 700 && Math.sign(velocity) === Math.sign(offset);
    return distance >= Math.min(140, Math.max(54, viewportHeight * 0.20)) || flick;
  }

  /** 相邻页暂存：往前翻暂存到 past、往后翻暂存到 standby；已暂存同一项则无需重排。 */
  static needsStaging(item: WatchParams, direction: number, pastId: string | undefined,
    standbyId: string | undefined): boolean {
    return direction < 0 ? pastId !== item.id : standbyId !== item.id;
  }

  /** 预热下一个 shorts 的资格：当前页就绪、非滑动中、rolling/默认取流模式。 */
  static warmupEligible(currentIsShorts: boolean, sliding: boolean, currentId: string, readyId: string,
    mode: string | undefined): boolean {
    return currentIsShorts && !sliding && currentId === readyId &&
      (mode === 'rolling' || mode === undefined || mode === '');
  }
}
