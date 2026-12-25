/**
 * StreamPlayerController.ets —— 流媒体原生播放器状态机与纯函数（Phase 17C）
 *
 * 将 @kit.MediaKit AVPlayer 抽象为可注入的 StreamPlayerBackend，便于在无真机环境下
 * 完整覆盖 surfaceId 时序竞态、切集 reset 防乱序、seek 守卫、倍速切换、前后台与幂等释放。
 *
 * 安全边界：播放直链统一由 buildStreamPlayUrl(domain, ep.path) 生成，严禁携带 NOY_SESSION Cookie。
 */
import { media } from '@kit.MediaKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { StreamEpisode } from '../model/StreamDetail';
import { buildStreamPlayUrl } from '../source/NoyAcgProtocol';
import { Logger } from './Logger';

const TAG: string = 'StreamPlayerController';

/** 视频居中适配视口尺寸（vp/px 单位与入参一致） */
export interface VideoViewportSize {
  width: number;
  height: number;
}

/** 播放器状态机对外状态 */
export type StreamPlayerState =
  'idle' | 'initializing' | 'prepared' | 'playing' | 'paused' | 'completed' | 'error' | 'released';

/** 支持的倍速档位 */
export const STREAM_PLAYBACK_SPEEDS: number[] = [0.75, 1.0, 1.25, 1.5, 2.0];

/** 将毫秒格式化为 MM:SS（满 1 小时为 H:MM:SS）；负数 / NaN 归零为 00:00 */
export function formatPlayerTime(ms: number): string {
  if (!Number.isFinite(ms) || ms <= 0) {
    return '00:00';
  }
  const totalSec: number = Math.floor(ms / 1000);
  const hours: number = Math.floor(totalSec / 3600);
  const minutes: number = Math.floor((totalSec % 3600) / 60);
  const seconds: number = totalSec % 60;
  const mm: string = minutes < 10 ? `0${minutes}` : String(minutes);
  const ss: string = seconds < 10 ? `0${seconds}` : String(seconds);
  if (hours > 0) {
    return `${hours}:${mm}:${ss}`;
  }
  return `${mm}:${ss}`;
}

/** 按视频原始宽高比计算容器内居中适配尺寸（未知视频尺寸默认 16:9） */
export function resolveAspectFitSize(
  containerW: number,
  containerH: number,
  videoW: number,
  videoH: number
): VideoViewportSize {
  if (!Number.isFinite(containerW) || !Number.isFinite(containerH) ||
    containerW <= 0 || containerH <= 0) {
    return { width: 0, height: 0 };
  }
  const targetRatio: number = (Number.isFinite(videoW) && Number.isFinite(videoH) &&
    videoW > 0 && videoH > 0) ? (videoW / videoH) : (16 / 9);
  const containerRatio: number = containerW / containerH;
  if (containerRatio > targetRatio) {
    return {
      width: containerH * targetRatio,
      height: containerH
    };
  }
  return {
    width: containerW,
    height: containerW / targetRatio
  };
}

/** 倍速数值映射为 AVPlayer PlaybackSpeed 枚举 */
export function mapSpeedToAvPlayerSpeed(speed: number): media.PlaybackSpeed {
  if (Math.abs(speed - 0.75) < 0.01) {
    return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
  }
  if (Math.abs(speed - 1.25) < 0.01) {
    return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
  }
  if (Math.abs(speed - 1.5) < 0.01) {
    return media.PlaybackSpeed.SPEED_FORWARD_1_50_X;
  }
  if (Math.abs(speed - 2.0) < 0.01) {
    return media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
  }
  return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
}

/** 后端事件回调契约 */
export interface StreamPlayerCallbacks {
  onStateChange(state: string): void;
  onTimeUpdate(timeMs: number): void;
  onDurationUpdate(durationMs: number): void;
  onBufferingState(isBuffering: boolean): void;
  onBufferedUpdate(bufferedMs: number): void;
  onVideoSizeChange(width: number, height: number): void;
  onError(message: string): void;
}

/** 可注入的 AVPlayer 后端接口（默认由 AvPlayerBackend 实现） */
export interface StreamPlayerBackend {
  init(callbacks: StreamPlayerCallbacks): Promise<void>;
  setUrl(url: string): void;
  setSurfaceId(surfaceId: string): void;
  prepare(): Promise<void>;
  play(): Promise<void>;
  pause(): Promise<void>;
  seek(timeMs: number): void;
  setSpeed(speed: media.PlaybackSpeed): void;
  setVolume?(volume: number): void;
  reset(): Promise<void>;
  release(): Promise<void>;
}

/** 生产默认后端：封装 @kit.MediaKit media.AVPlayer */
class AvPlayerBackend implements StreamPlayerBackend {
  private player: media.AVPlayer | null = null;
  private callbacks: StreamPlayerCallbacks | null = null;

  async init(callbacks: StreamPlayerCallbacks): Promise<void> {
    this.callbacks = callbacks;
    if (this.player !== null) {
      return;
    }
    const avPlayer: media.AVPlayer = await media.createAVPlayer();
    this.player = avPlayer;

    avPlayer.on('stateChange', (state: media.AVPlayerState) => {
      this.callbacks?.onStateChange(state);
    });
    avPlayer.on('timeUpdate', (time: number) => {
      this.callbacks?.onTimeUpdate(time);
    });
    avPlayer.on('durationUpdate', (duration: number) => {
      this.callbacks?.onDurationUpdate(duration);
    });
    avPlayer.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number) => {
      if (infoType === media.BufferingInfoType.BUFFERING_START) {
        this.callbacks?.onBufferingState(true);
      } else if (infoType === media.BufferingInfoType.BUFFERING_END) {
        this.callbacks?.onBufferingState(false);
      } else if (infoType === media.BufferingInfoType.CACHED_DURATION) {
        this.callbacks?.onBufferedUpdate(value);
      }
    });
    avPlayer.on('videoSizeChange', (width: number, height: number) => {
      this.callbacks?.onVideoSizeChange(width, height);
    });
    avPlayer.on('error', (err: BusinessError) => {
      this.callbacks?.onError(err.message !== '' ? err.message : `AVPlayer error ${err.code}`);
    });
  }

  setUrl(url: string): void {
    if (this.player !== null) {
      this.player.url = url;
    }
  }

  setSurfaceId(surfaceId: string): void {
    if (this.player !== null) {
      this.player.surfaceId = surfaceId;
    }
  }

  async prepare(): Promise<void> {
    if (this.player !== null) {
      await this.player.prepare();
    }
  }

  async play(): Promise<void> {
    if (this.player !== null) {
      await this.player.play();
    }
  }

  async pause(): Promise<void> {
    if (this.player !== null) {
      await this.player.pause();
    }
  }

  seek(timeMs: number): void {
    if (this.player !== null) {
      this.player.seek(timeMs, media.SeekMode.SEEK_CLOSEST);
    }
  }

  setSpeed(speed: media.PlaybackSpeed): void {
    if (this.player !== null) {
      this.player.setSpeed(speed);
    }
  }

  setVolume(volume: number): void {
    if (this.player !== null) {
      try {
        this.player.setVolume(volume);
      } catch (e) {
        Logger.warn(TAG, `设置 AVPlayer 音量失败: ${(e as Error).message}`);
      }
    }
  }

  async reset(): Promise<void> {
    if (this.player !== null) {
      await this.player.reset();
    }
  }

  async release(): Promise<void> {
    const p: media.AVPlayer | null = this.player;
    this.player = null;
    this.callbacks = null;
    if (p === null) {
      return;
    }
    try {
      p.off('stateChange');
      p.off('timeUpdate');
      p.off('durationUpdate');
      p.off('bufferingUpdate');
      p.off('videoSizeChange');
      p.off('error');
    } catch (e) {
      Logger.warn(TAG, `解绑 AVPlayer 监听异常: ${(e as Error).message}`);
    }
    try {
      await p.release();
    } catch (e) {
      Logger.warn(TAG, `释放 AVPlayer 失败: ${(e as Error).message}`);
    }
  }
}

class ControllerCallbacks implements StreamPlayerCallbacks {
  private readonly owner: StreamPlayerController;

  constructor(owner: StreamPlayerController) {
    this.owner = owner;
  }

  onStateChange(state: string): void {
    this.owner.handleBackendStateChange(state);
  }

  onTimeUpdate(timeMs: number): void {
    this.owner.handleTimeUpdate(timeMs);
  }

  onDurationUpdate(durationMs: number): void {
    this.owner.handleDurationUpdate(durationMs);
  }

  onBufferingState(isBuffering: boolean): void {
    this.owner.handleBufferingState(isBuffering);
  }

  onBufferedUpdate(bufferedMs: number): void {
    this.owner.handleBufferedUpdate(bufferedMs);
  }

  onVideoSizeChange(width: number, height: number): void {
    this.owner.handleVideoSizeChange(width, height);
  }

  onError(message: string): void {
    this.owner.handleBackendError(message);
  }
}

@ObservedV2
export class StreamPlayerController {
  @Trace state: StreamPlayerState = 'idle';
  @Trace currentIndex: number = 0;
  @Trace currentTimeMs: number = 0;
  @Trace durationMs: number = 0;
  @Trace bufferedMs: number = 0;
  @Trace isBuffering: boolean = false;
  @Trace playbackSpeed: number = 1.0;
  @Trace volume: number = 1.0;
  @Trace videoWidth: number = 0;
  @Trace videoHeight: number = 0;
  @Trace errorMessage: string = '';
  @Trace currentPlayUrl: string = '';

  domain: string = '';
  episodes: StreamEpisode[] = [];
  title: string = '';

  private readonly backend: StreamPlayerBackend;
  private backendInitialized: boolean = false;
  private backendState: string = 'idle';
  private surfaceId: string = '';
  private prepareRequested: boolean = false;
  private released: boolean = false;
  private loadGeneration: number = 0;
  private activeGeneration: number = 0;
  private pendingSeekMs: number = 0;

  constructor(backend?: StreamPlayerBackend) {
    this.backend = backend !== undefined ? backend : new AvPlayerBackend();
  }

  configure(domain: string, episodes: StreamEpisode[], title: string = ''): void {
    this.domain = domain;
    this.episodes = episodes.slice();
    this.title = title;
  }

  currentEpisode(): StreamEpisode | null {
    if (this.currentIndex < 0 || this.currentIndex >= this.episodes.length) {
      return null;
    }
    return this.episodes[this.currentIndex];
  }

  hasPrevious(): boolean {
    return this.currentIndex > 0;
  }

  hasNext(): boolean {
    return this.currentIndex >= 0 && this.currentIndex < this.episodes.length - 1;
  }

  /** XComponent.onLoad 就绪后挂载 surfaceId（兼容早于或晚于 initialized 的竞态） */
  attachSurface(surfaceId: string): void {
    if (this.released) {
      return;
    }
    const clean: string = surfaceId.trim();
    if (clean === '') {
      return;
    }
    this.surfaceId = clean;
    this.tryPrepareIfReady();
  }

  /** 设置下次进入 prepared 时自动定位的毫秒数（用完自动清零） */
  setPendingSeek(ms: number): void {
    if (!Number.isFinite(ms) || ms <= 0) {
      this.pendingSeekMs = 0;
      return;
    }
    this.pendingSeekMs = Math.floor(ms);
  }

  /** 切换并播放指定分集（递增 generation 防止旧回调覆盖） */
  async switchEpisode(index: number, initialPositionMs: number = 0): Promise<boolean> {
    if (this.released) {
      return false;
    }
    if (index < 0 || index >= this.episodes.length) {
      return false;
    }
    const ep: StreamEpisode = this.episodes[index];
    const url: string = buildStreamPlayUrl(this.domain, ep.path);
    if (url === '') {
      this.currentIndex = index;
      this.currentPlayUrl = '';
      this.pendingSeekMs = 0;
      this.state = 'error';
      this.errorMessage = '当前剧集缺少有效播放地址';
      return false;
    }

    const gen: number = ++this.loadGeneration;
    this.activeGeneration = gen;
    this.currentIndex = index;
    this.currentPlayUrl = url;
    this.currentTimeMs = 0;
    this.durationMs = 0;
    this.bufferedMs = 0;
    this.isBuffering = false;
    this.errorMessage = '';
    this.prepareRequested = false;
    this.setPendingSeek(initialPositionMs);
    this.state = 'initializing';

    try {
      if (!this.backendInitialized) {
        await this.backend.init(new ControllerCallbacks(this));
        if (this.released || gen !== this.loadGeneration) {
          return false;
        }
        this.backendInitialized = true;
        this.backendState = 'idle';
      } else if (this.backendState !== 'idle') {
        await this.backend.reset();
        if (this.released || gen !== this.loadGeneration) {
          return false;
        }
        this.backendState = 'idle';
      }
      this.backend.setUrl(url);
      return true;
    } catch (e) {
      if (this.released || gen !== this.loadGeneration) {
        return false;
      }
      this.state = 'error';
      this.errorMessage = (e as Error).message !== '' ? (e as Error).message : '播放器初始化失败';
      return false;
    }
  }

  async playPrevious(): Promise<boolean> {
    if (!this.hasPrevious()) {
      return false;
    }
    return this.switchEpisode(this.currentIndex - 1, 0);
  }

  async playNext(): Promise<boolean> {
    if (!this.hasNext()) {
      return false;
    }
    return this.switchEpisode(this.currentIndex + 1, 0);
  }

  async retryCurrent(): Promise<boolean> {
    return this.switchEpisode(this.currentIndex, this.currentTimeMs > 0 ? this.currentTimeMs : 0);
  }

  private isSeekableState(): boolean {
    return this.state === 'prepared' || this.state === 'playing' ||
      this.state === 'paused' || this.state === 'completed';
  }

  /** 仅在 prepared / playing / paused / completed 生效，钳制在 [0, durationMs] */
  seekTo(ms: number): void {
    if (this.released || !this.isSeekableState() || !Number.isFinite(ms)) {
      return;
    }
    const maxMs: number = this.durationMs > 0 ? this.durationMs : 0;
    const clamped: number = Math.max(0, Math.min(maxMs, Math.floor(ms)));
    this.currentTimeMs = clamped;
    this.backend.seek(clamped);
  }

  /** 播放/暂停切换；completed 状态下自动 seek(0) 并重播 */
  async togglePlayPause(): Promise<void> {
    if (this.released) {
      return;
    }
    if (this.state === 'playing') {
      try {
        await this.backend.pause();
      } catch (e) {
        Logger.warn(TAG, `暂停失败: ${(e as Error).message}`);
      }
      return;
    }
    if (this.state === 'completed') {
      this.seekTo(0);
      try {
        await this.backend.play();
      } catch (e) {
        Logger.warn(TAG, `重播失败: ${(e as Error).message}`);
      }
      return;
    }
    if (this.state === 'prepared' || this.state === 'paused') {
      try {
        await this.backend.play();
      } catch (e) {
        Logger.warn(TAG, `播放失败: ${(e as Error).message}`);
      }
    }
  }

  /** 更新倍速；若处于可播状态则立即下发至 AVPlayer */
  setSpeed(speed: number): void {
    if (this.released || !Number.isFinite(speed) || speed <= 0) {
      return;
    }
    this.playbackSpeed = speed;
    if (this.isSeekableState()) {
      try {
        this.backend.setSpeed(mapSpeedToAvPlayerSpeed(speed));
      } catch (e) {
        Logger.warn(TAG, `设置倍速失败: ${(e as Error).message}`);
      }
    }
  }

  /** 安全设置音量（归一化钳制 [0, 1]） */
  setVolume(volume: number): void {
    if (this.released || !Number.isFinite(volume)) {
      return;
    }
    const clamped: number = Math.max(0, Math.min(1, volume));
    this.volume = clamped;
    if (this.isSeekableState() && this.backend.setVolume !== undefined) {
      try {
        this.backend.setVolume(clamped);
      } catch (e) {
        Logger.warn(TAG, `设置音量失败: ${(e as Error).message}`);
      }
    }
  }

  /** 在预设倍速档位间循环切换 */
  cycleSpeed(): number {
    let idx: number = -1;
    for (let i = 0; i < STREAM_PLAYBACK_SPEEDS.length; i++) {
      if (Math.abs(STREAM_PLAYBACK_SPEEDS[i] - this.playbackSpeed) < 0.01) {
        idx = i;
        break;
      }
    }
    const nextIdx: number = (idx + 1) % STREAM_PLAYBACK_SPEEDS.length;
    const nextSpeed: number = STREAM_PLAYBACK_SPEEDS[nextIdx];
    this.setSpeed(nextSpeed);
    return nextSpeed;
  }

  /** 页面进入后台：播放中自动暂停 */
  onBackground(): void {
    if (this.released || this.state !== 'playing') {
      return;
    }
    void this.backend.pause().catch((e: Error) => {
      Logger.warn(TAG, `后台暂停失败: ${e.message}`);
    });
  }

  /** 幂等释放播放器与解码器资源 */
  async release(): Promise<void> {
    if (this.released) {
      return;
    }
    this.released = true;
    this.loadGeneration++;
    this.state = 'released';
    this.isBuffering = false;
    this.prepareRequested = false;
    if (this.backendInitialized) {
      this.backendInitialized = false;
      this.backendState = 'released';
      await this.backend.release();
    }
  }

  /** 仅当已持有有效 surfaceId 且 AVPlayer 处于 initialized 时才写入 surfaceId 并 prepare() */
  private tryPrepareIfReady(): void {
    if (this.released || this.prepareRequested) {
      return;
    }
    if (this.surfaceId === '' || this.backendState !== 'initialized') {
      return;
    }
    this.prepareRequested = true;
    const gen: number = this.activeGeneration;
    this.backend.setSurfaceId(this.surfaceId);
    void this.backend.prepare().catch((e: Error) => {
      if (this.released || gen !== this.activeGeneration) {
        return;
      }
      this.state = 'error';
      this.errorMessage = e.message !== '' ? e.message : '视频准备失败';
    });
  }

  // ==================== 后端回调分发 ====================

  handleBackendStateChange(rawState: string): void {
    if (this.released || this.activeGeneration !== this.loadGeneration) {
      return;
    }
    this.backendState = rawState;
    if (rawState === 'idle') {
      if (this.state !== 'error') {
        this.state = 'idle';
      }
    } else if (rawState === 'initialized') {
      this.state = 'initializing';
      this.tryPrepareIfReady();
    } else if (rawState === 'prepared') {
      this.state = 'prepared';
      this.isBuffering = false;
      try {
        this.backend.setSpeed(mapSpeedToAvPlayerSpeed(this.playbackSpeed));
      } catch (e) {
        Logger.warn(TAG, `应用倍速失败: ${(e as Error).message}`);
      }
      if (this.backend.setVolume !== undefined) {
        try {
          this.backend.setVolume(this.volume);
        } catch (e) {
          Logger.warn(TAG, `应用音量失败: ${(e as Error).message}`);
        }
      }
      if (this.pendingSeekMs > 0) {
        const requested: number = this.pendingSeekMs;
        this.pendingSeekMs = 0;
        const clampedTarget: number = this.durationMs > 0
          ? Math.max(0, Math.min(this.durationMs, requested))
          : requested;
        this.currentTimeMs = clampedTarget;
        this.backend.seek(clampedTarget);
      }
      const gen: number = this.activeGeneration;
      void this.backend.play().catch((e: Error) => {
        if (this.released || gen !== this.activeGeneration) {
          return;
        }
        this.state = 'error';
        this.errorMessage = e.message !== '' ? e.message : '视频播放启动失败';
      });
    } else if (rawState === 'playing') {
      this.state = 'playing';
      this.isBuffering = false;
    } else if (rawState === 'paused') {
      this.state = 'paused';
    } else if (rawState === 'completed') {
      this.state = 'completed';
      this.isBuffering = false;
    } else if (rawState === 'error') {
      this.state = 'error';
      this.isBuffering = false;
      if (this.errorMessage === '') {
        this.errorMessage = '视频播放失败';
      }
    } else if (rawState === 'released') {
      this.state = 'released';
    }
  }

  handleTimeUpdate(timeMs: number): void {
    if (this.released || this.activeGeneration !== this.loadGeneration) {
      return;
    }
    if (Number.isFinite(timeMs) && timeMs >= 0) {
      this.currentTimeMs = timeMs;
    }
  }

  handleDurationUpdate(durationMs: number): void {
    if (this.released || this.activeGeneration !== this.loadGeneration) {
      return;
    }
    if (Number.isFinite(durationMs) && durationMs >= 0) {
      this.durationMs = durationMs;
    }
  }

  handleBufferingState(isBuffering: boolean): void {
    if (this.released || this.activeGeneration !== this.loadGeneration) {
      return;
    }
    this.isBuffering = isBuffering;
  }

  handleBufferedUpdate(bufferedMs: number): void {
    if (this.released || this.activeGeneration !== this.loadGeneration) {
      return;
    }
    if (Number.isFinite(bufferedMs) && bufferedMs >= 0) {
      this.bufferedMs = bufferedMs;
    }
  }

  handleVideoSizeChange(width: number, height: number): void {
    if (this.released || this.activeGeneration !== this.loadGeneration) {
      return;
    }
    if (Number.isFinite(width) && width > 0 && Number.isFinite(height) && height > 0) {
      this.videoWidth = width;
      this.videoHeight = height;
    }
  }

  handleBackendError(message: string): void {
    if (this.released || this.activeGeneration !== this.loadGeneration) {
      return;
    }
    this.state = 'error';
    this.isBuffering = false;
    this.errorMessage = message !== '' ? message : '视频播放失败';
  }
}
