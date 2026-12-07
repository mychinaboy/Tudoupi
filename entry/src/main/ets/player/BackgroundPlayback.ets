import { common, wantAgent } from '@kit.AbilityKit';
import { avSession } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { hilog } from '../utils/AppHilog';
import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';

// 一个 Ability 仅允许存在一个 AVSession。此前每页各自 create/destroy，
// 页面快速切换（shorts 连播）时旧页 destroy 未完成、新页 create 必然
// 6600101 "session is existed"，重试 6 次仍失败则该视频后台音频永久缺失。
// 改为应用级单例：整个进程只创建一次、永不销毁，play/pause/stop/seek
// 事件路由到当前活跃页（active），页面 close() 仅让出 active 身份并停止
// 自己的长时任务。另外原生 IsValid() 要求 speed > 0（见 publishPlaybackState）。
let sharedSession: avSession.AVSession | undefined;
let sharedCreating: Promise<avSession.AVSession> | undefined;
let active: BackgroundPlayback | undefined;

async function ensureSession(context: common.UIAbilityContext): Promise<avSession.AVSession> {
  if (sharedSession) {
    return sharedSession;
  }
  if (!sharedCreating) {
    sharedCreating = avSession.createAVSession(context, 'Tudoupi', 'video').then(async (session) => {
      try {
        session.on('play', () => active?.sessionControl(true));
        session.on('pause', () => active?.sessionControl(false));
        session.on('stop', () => active?.sessionControl(false));
        session.on('seek', (milliseconds: number) => active?.sessionSeek(milliseconds / 1000));
        await session.setBackgroundPlayMode(avSession.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
        await session.activate();
      } catch (error) {
        await session.destroy().catch(() => {});
        const err = error as BusinessError;
        throw new Error(`avsession setup failed: ${err.code} ${err.message ?? ''}`);
      }
      sharedSession = session;
      return session;
    });
    sharedCreating.catch(() => {
      sharedCreating = undefined;
    });
  }
  return sharedCreating;
}

export class BackgroundPlayback {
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

  /** 共享 AVSession 的播控事件入口（模块级路由，见 ensureSession）。 */
  sessionControl(playing: boolean): void {
    this.control(playing);
  }

  sessionSeek(seconds: number): void {
    this.seekTo?.(seconds);
  }

  setPresentation(title: string, artist: string, artwork?: image.PixelMap | string): void {
    if (this.title === title && this.artist === artist && this.artwork === artwork) {
      return;
    }
    this.title = title;
    this.artist = artist;
    this.artwork = artwork;
    if (active === this && this.playing) {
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
      if (active === this) {
        this.queue = this.queue.then(() => this.publishMetadata()).catch(() => {});
      }
    }
    this.positionMs = durationMs > 0 ? Math.min(positionMs, durationMs) : positionMs;
    this.speed = Number.isFinite(speed) && speed > 0 ? speed : 1;
    // 稳定播放期每 5s 校准一次 AVSession 时间轴（系统按 speed+updateTime 自行外推），
    // 暂停/seek/倍速/时长变更仍即时上报，避免 4K60 高负载时每秒刷 IPC 触发 timeout。
    if (active !== this || this.timelineQueued ||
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
      // 让出活跃身份：后续系统媒体控制事件不再路由到本页。共享 AVSession
      // 不销毁（单例常驻），新页 apply(true) 直接复用。
      if (active === this) {
        active = undefined;
      }
    }).catch(() => {});
  }

  private async publishMetadata(): Promise<void> {
    if (active !== this || !sharedSession) {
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
    await sharedSession.setAVMetadata(metadata).catch((error: BusinessError) => Promise.reject(error));
    if (this.artwork) {
      hilog.info(0x0, 'PlayerRelay', 'AVSession creator artwork published pixelMap=%{public}d',
        typeof this.artwork === 'string' ? 0 : 1);
    }
  }

  private async publishPlaybackState(playing: boolean): Promise<void> {
    if (active !== this || !sharedSession) {
      return;
    }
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
    await sharedSession.setAVPlaybackState(state).catch((error: BusinessError) => Promise.reject(error));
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
    await ensureSession(this.context);
    // 接管共享 AVSession：本页成为系统媒体控制（播控中心/耳机键）的路由目标。
    active = this;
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
