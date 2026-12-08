export interface Video {
  id: string;
  title: string;
  channel: string;
  thumbnail: string;
  duration: string;
  kids: boolean;
}

export interface WatchParams {
  id: string;
  title: string;
  kids: boolean;
  shorts?: boolean;
  localPath?: string;
  localDuration?: number;
  localChannel?: string;
  /** 入口卡片带来的观看人次文案（可为完整 stats，如 "36万次观看 · 2天前"）。 */
  views?: string;
  /** 自动连播交接：前一个视频在全屏中播完时为 true，后继视频继续全屏（横屏+隐藏系统栏）。 */
  resumeFullscreen?: boolean;
}

/** 从卡片 stats 文本中提取观看人次段；直播（watching/正在观看）或无观看数据返回空串。 */
export function viewsSeedFromStats(stats: string): string {
  const first = (stats.split('·')[0] || '').trim();
  if (!first || !/观看|觀看|views/i.test(first) || /watching|正在观看|正在觀看/i.test(first)) {
    return '';
  }
  return first;
}

export interface SearchResults {
  videos: Video[];
  stale: boolean;
}
