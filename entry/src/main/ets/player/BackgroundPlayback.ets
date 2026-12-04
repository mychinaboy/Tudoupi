import { common, wantAgent } from '@kit.AbilityKit';
import { avSession } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { hilog } from '../utils/AppHilog';
import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';

// 一个 Ability 仅允许存在一个 AVSession，且 destroy 是异步接口：页面切换
// （自动连播/点开推荐）时旧页 close() 排队的 destroy 尚未完成，新页
// createAVSession 会失败，错误被吞掉后该视频的 AVSession 与长时任务永久
// 缺失，后台音频随之中断。全局串行链保证 destroy 先于下一次 create 完成；
// 创建重试兜底残余竞态。另外原生 IsValid() 要求 speed > 0（见
// publishPlaybackState）。
let avSessionGate: Promise<void> = Promise.resolve();

const AVSESSION_CREATE_ATTEMPTS = 6;
const AVSESSION_RETRY_DELAY_MS = 400;

async function createVideoSession(context: common.UIAbilityContext): Promise<avSession.AVSession> {
  for (let attempt = 0; ; attempt++) {
    try {
      return await avSession.createAVSession(context, 'Tudoupi', 'video');
    } catch (error) {
      const err = error as BusinessError;
      if (attempt >= AVSESSION_CREATE_ATTEMPTS - 1) {
        throw new Error(`avsession create failed after ${AVSESSION_CREATE_ATTEMPTS} attempts: `
          + `${err.code} ${err.message ?? ''}`);
      }
      hilog.warn(0x0, 'VideoLink', 'AVSession create attempt %{public}d failed code=%{public}d',
        attempt, err.code);
      await new Promise<void>(resolve => setTimeout(resolve, AVSESSION_RETRY_DELAY_MS));
    }
  }
}

export class BackgroundPlayback {
  private session?: avSession.AVSession;
  private taskId?: number;
  private queue: Promise<void> = Promise.resolve();
  private playing: boolean = false;
  private title: string = '';
  private artist: string = '';
  private artwork?: image.PixelMap | string;
  private durationMs: number = 0;
  private positionMs: number = 0;
  private speed: number = 1;
  private lastTimelineUpdate: number = 0;
  private timelineQueued: boolean = false;
  private refreshQueued: boolean = false;

  private context: common.UIAbilityContext;
  private assetId: string;
  private control: (playing: boolean) => void;
  private seekTo?: (seconds: number) => void;

  constructor(context: common.UIAbilityContext, assetId: string, control: (playing: boolean) => void,
    seekTo?: (seconds: number) => void) {
    this.context = context;
    this.assetId = assetId;
    this.control = control;
    this.seekTo = seekTo;
  }

  setPresentation(title: string, artist: string, artwork?: image.PixelMap | string): void {
    if (this.title === title && this.artist === artist && this.artwork === artwork) {
      return;
    }
    this.title = title;
    this.artist = artist;
    this.artwork = artwork;
    if (this.session && this.playing) {
      this.queue = this.queue.then(() => this.publishMetadata()).catch(() => {});
    }
  }

  reportTimeline(seconds: number, duration: number = 0, speed: number = 1): void {
    if (!Number.isFinite(seconds) || seconds < 0) {
      return;
    }
    const durationMs = Number.isFinite(duration) && duration > 0 ? Math.round(duration * 1000) : this.durationMs;
    const changed = durationMs !== this.durationMs || speed !== this.speed;
    const positionMs = Math.round(seconds * 1000);
    const jump = Math.abs(positionMs - this.positionMs) >= 2000;
    if (durationMs !== this.durationMs) {
      this.durationMs = durationMs;
      if (this.session) {
        this.queue = this.queue.then(() => this.publishMetadata()).catch(() => {});
      }
    }
    this.positionMs = durationMs > 0 ? Math.min(positionMs, durationMs) : positionMs;
    this.speed = Number.isFinite(speed) && speed > 0 ? speed : 1;
    // 稳定播放期每 5s 校准一次 AVSession 时间轴（系统按 speed+updateTime 自行外推），
    // 暂停/seek/倍速/时长变更仍即时上报，避免 4K60 高负载时每秒刷 IPC 触发 timeout。
    if (!this.session || this.timelineQueued ||
      (!changed && !jump && Date.now() - this.lastTimelineUpdate < 5000)) {
      return;
    }
    this.timelineQueued = true;
    this.queue = this.queue.then(async () => {
      this.timelineQueued = false;
      await this.publishPlaybackState(this.playing);
    }).catch(() => { this.timelineQueued = false; });
  }

  reportEnd(): void {
    if (this.durationMs) {
      this.reportTimeline(this.durationMs / 1000);
    }
  }

  update(playing: boolean, title: string): Promise<void> {
    if (title && this.title !== title) {
      this.setPresentation(title, this.artist, this.artwork);
    }
    // apply 失败过（会话/长时任务缺失）时，同样的播放态也要重试 apply，
    // 否则错误被吞掉后该视频后台音频永久失效。
    if (this.playing === playing && !(playing && this.applyFailed)) {
      return this.queue;
    }
    this.playing = playing;
    this.queue = this.queue.then(() => this.apply(playing)).then(() => {
      if (playing) {
        this.applyFailed = false;
      }
    }).catch((error: BusinessError) => {
      if (playing) {
        this.applyFailed = true;
      }
      hilog.warn(0x0, 'VideoLink', 'Background audio registration error: %{public}s',
        error.message ?? `${error.code}`);
    });
    return this.queue;
  }

  confirmPlayback(): void {
    if (!this.playing || this.taskId !== undefined || this.refreshQueued) {
      return;
    }
    this.refreshQueued = true;
    this.queue = this.queue.then(async () => {
      try {
        if (this.playing && this.taskId === undefined) {
          await this.apply(true);
        }
      } finally {
        this.refreshQueued = false;
      }
    }).catch((error: BusinessError) => {
      hilog.warn(0x0, 'PlayerRelay', 'Background playback retry failed code=%{public}d', error.code);
    });
  }

  private applyFailed: boolean = false;

  close(): void {
    this.update(false, '');
    this.queue = this.queue.then(async () => {
      const session = this.session;
      this.session = undefined;
      if (session) {
        // destroy 排入全局串行链：新页的 createAVSession 会等它完成。
        const release = avSessionGate.then(() => session.destroy());
        avSessionGate = release.catch(() => {});
        await release.catch(() => {});
      }
    }).catch(() => {});
  }

  private async publishMetadata(): Promise<void> {
    if (!this.session) {
      return;
    }
    const metadata: avSession.AVMetadata = { assetId: this.assetId, title: this.title || 'Tudoupi' };
    if (this.artist) {
      metadata.artist = this.artist;
    }
    if (this.durationMs > 0) {
      metadata.duration = this.durationMs;
    }
    if (this.artwork) {
      metadata.mediaImage = this.artwork;
    }
    await this.session.setAVMetadata(metadata).catch((error: BusinessError) => Promise.reject(error));
    if (this.artwork) {
      hilog.info(0x0, 'PlayerRelay', 'AVSession creator artwork published pixelMap=%{public}d',
        typeof this.artwork === 'string' ? 0 : 1);
    }
  }

  private async publishPlaybackState(playing: boolean): Promise<void> {
    const now = Date.now();
    this.lastTimelineUpdate = now;
    // 原生校验 AVPlaybackState::IsValid() 强制 speed > 0（暂停时传 0 或缺省
    // 均以 "SetAVPlaybackState failed : native invalid parameters" 401 拒绝），
    // 暂停态也必须携带正的 speed。
    const state: avSession.AVPlaybackState = {
      state: playing ? avSession.PlaybackState.PLAYBACK_STATE_PLAY : avSession.PlaybackState.PLAYBACK_STATE_PAUSE,
      position: { elapsedTime: this.positionMs, updateTime: now },
      speed: this.speed
    };
    if (this.durationMs > 0) {
      state.duration = this.durationMs;
    }
    await this.session?.setAVPlaybackState(state).catch((error: BusinessError) => Promise.reject(error));
  }

  private async apply(playing: boolean): Promise<void> {
    if (!playing) {
      if (this.taskId !== undefined) {
        const id = this.taskId;
        this.taskId = undefined;
        await backgroundTaskManager.stopBackgroundRunning(this.context, id).catch(() => {});
      }
      await this.publishPlaybackState(false);
      return;
    }
    if (!this.playing) {
      return;
    }
    if (!this.session) {
      // 创建排入全局串行链：等待旧页排在前面的 destroy 完成后再创建。
      const creation = avSessionGate.then(async () => {
        if (!this.playing || this.session) {
          return;
        }
        const session = await createVideoSession(this.context);
        try {
          session.on('play', () => this.control(true));
          session.on('pause', () => this.control(false));
          session.on('stop', () => this.control(false));
          if (this.seekTo) {
            session.on('seek', (milliseconds: number) => this.seekTo?.(milliseconds / 1000));
          }
          await session.setBackgroundPlayMode(avSession.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
          await session.activate();
          this.session = session;
        } catch (error) {
          await session.destroy().catch(() => {});
          const err = error as BusinessError;
          throw new Error(`avsession setup failed: ${err.code} ${err.message ?? ''}`);
        }
      });
      avSessionGate = creation.catch(() => {});
      await creation;
    }
    await this.publishMetadata().catch((error: BusinessError) => {
      hilog.warn(0x0, 'PlayerRelay', 'Media metadata update failed code=%{public}d', error.code);
    });
    await this.publishPlaybackState(true).catch((error: BusinessError) => {
      hilog.warn(0x0, 'PlayerRelay', 'Media playback state update failed code=%{public}d', error.code);
    });
    if (!this.playing || this.taskId !== undefined) {
      return;
    }
    const agent = await wantAgent.getWantAgent({
      wants: [{ bundleName: this.context.applicationInfo.name, abilityName: 'EntryAbility' }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    }).catch((error: BusinessError) => Promise.reject(error));
    const task = await backgroundTaskManager.startBackgroundRunning(this.context, ['audioPlayback'], agent)
      .catch((error: BusinessError) => Promise.reject(error));
    const taskId = task.continuousTaskId;
    this.taskId = taskId;
    hilog.info(0x0, 'PlayerRelay', 'Background audio task registered id=%{public}d', taskId ?? -1);
  }
}
