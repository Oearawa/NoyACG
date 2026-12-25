/**
 * StreamPhase17C.test.ets —— Phase 17C 原生流媒体播放器状态机与纯函数单元测试
 *
 * 覆盖：
 * - formatPlayerTime（0 / 负数 / NaN / 59s / 1h2m3s）
 * - resolveAspectFitSize（16:9 竖屏 / 横屏 / 未知尺寸兜底）
 * - mapSpeedToAvPlayerSpeed
 * - surfaceId 先于 / 晚于 initialized 两种时序竞态
 * - switchEpisode reset 与非法索引/无直链安全拦截
 * - seekTo 状态守卫与边界钳制、completed 后 togglePlayPause 从 0 重播
 * - setSpeed 应用、onBackground 暂停、release 幂等释放与释放后忽略指令
 */
import { describe, it, expect } from '@ohos/hypium';
import { media } from '@kit.MediaKit';
import { StreamEpisode } from '../main/ets/model/StreamDetail';
import {
  StreamPlayerBackend,
  StreamPlayerCallbacks,
  StreamPlayerController,
  VideoViewportSize,
  formatPlayerTime,
  mapSpeedToAvPlayerSpeed,
  resolveAspectFitSize
} from '../main/ets/utils/StreamPlayerController';

function makeEpisode(id: number, path: string, sort: number, displayTitle: string): StreamEpisode {
  const ep: StreamEpisode = new StreamEpisode();
  ep.id = id;
  ep.sid = '147';
  ep.path = path;
  ep.sort = sort;
  ep.displayTitle = displayTitle;
  return ep;
}

class MockPlayerBackend implements StreamPlayerBackend {
  callbacks: StreamPlayerCallbacks | null = null;
  initCalls: number = 0;
  urls: string[] = [];
  surfaceIds: string[] = [];
  prepareCalls: number = 0;
  playCalls: number = 0;
  pauseCalls: number = 0;
  seeks: number[] = [];
  speeds: media.PlaybackSpeed[] = [];
  resetCalls: number = 0;
  releaseCalls: number = 0;

  async init(callbacks: StreamPlayerCallbacks): Promise<void> {
    this.initCalls++;
    this.callbacks = callbacks;
  }

  setUrl(url: string): void {
    this.urls.push(url);
  }

  setSurfaceId(surfaceId: string): void {
    this.surfaceIds.push(surfaceId);
  }

  async prepare(): Promise<void> {
    this.prepareCalls++;
  }

  async play(): Promise<void> {
    this.playCalls++;
  }

  async pause(): Promise<void> {
    this.pauseCalls++;
  }

  seek(timeMs: number): void {
    this.seeks.push(timeMs);
  }

  setSpeed(speed: media.PlaybackSpeed): void {
    this.speeds.push(speed);
  }

  async reset(): Promise<void> {
    this.resetCalls++;
  }

  async release(): Promise<void> {
    this.releaseCalls++;
  }
}

export default function streamPhase17CTest(): void {
  describe('StreamPhase17C', () => {
    it('formatTimeAndAspectFitAndSpeedMapping', 0, () => {
      expect(formatPlayerTime(0)).assertEqual('00:00');
      expect(formatPlayerTime(-5000)).assertEqual('00:00');
      expect(formatPlayerTime(Number.NaN)).assertEqual('00:00');
      expect(formatPlayerTime(59000)).assertEqual('00:59');
      expect(formatPlayerTime(3723000)).assertEqual('1:02:03');

      // 竖屏 400x800 适配 16:9 → 400x225
      const p: VideoViewportSize = resolveAspectFitSize(400, 800, 1920, 1080);
      expect(Math.round(p.width)).assertEqual(400);
      expect(Math.round(p.height)).assertEqual(225);

      // 横屏 1000x400 适配 16:9 → 711x400
      const l: VideoViewportSize = resolveAspectFitSize(1000, 400, 1920, 1080);
      expect(Math.round(l.width)).assertEqual(711);
      expect(Math.round(l.height)).assertEqual(400);

      // 未知尺寸兜底 16:9
      const f: VideoViewportSize = resolveAspectFitSize(320, 320, 0, 0);
      expect(Math.round(f.width)).assertEqual(320);
      expect(Math.round(f.height)).assertEqual(180);

      expect(mapSpeedToAvPlayerSpeed(0.75)).assertEqual(media.PlaybackSpeed.SPEED_FORWARD_0_75_X);
      expect(mapSpeedToAvPlayerSpeed(1.0)).assertEqual(media.PlaybackSpeed.SPEED_FORWARD_1_00_X);
      expect(mapSpeedToAvPlayerSpeed(1.25)).assertEqual(media.PlaybackSpeed.SPEED_FORWARD_1_25_X);
      expect(mapSpeedToAvPlayerSpeed(1.5)).assertEqual(media.PlaybackSpeed.SPEED_FORWARD_1_50_X);
      expect(mapSpeedToAvPlayerSpeed(2.0)).assertEqual(media.PlaybackSpeed.SPEED_FORWARD_2_00_X);
    });

    it('surfaceIdBeforeAndAfterInitializedBothPrepareAndPlay', 0, async () => {
      const domain: string = 'https://stream-box.noyteam.online';
      const eps: StreamEpisode[] = [
        makeEpisode(1, '/d/147/ep1.mp4', 1, '第 01 集')
      ];

      // 场景 A：surfaceId 先于 initialized 到达
      const backendA: MockPlayerBackend = new MockPlayerBackend();
      const ctrlA: StreamPlayerController = new StreamPlayerController(backendA);
      ctrlA.configure(domain, eps, '测试');
      ctrlA.setSpeed(1.5);
      ctrlA.attachSurface('surface-A');
      expect(backendA.prepareCalls).assertEqual(0);

      await ctrlA.switchEpisode(0);
      expect(backendA.urls.length).assertEqual(1);
      expect(backendA.prepareCalls).assertEqual(0);

      backendA.callbacks?.onStateChange('initialized');
      expect(backendA.surfaceIds.length).assertEqual(1);
      expect(backendA.surfaceIds[0]).assertEqual('surface-A');
      expect(backendA.prepareCalls).assertEqual(1);

      backendA.callbacks?.onStateChange('prepared');
      expect(backendA.speeds.length).assertEqual(1);
      expect(backendA.speeds[0]).assertEqual(media.PlaybackSpeed.SPEED_FORWARD_1_50_X);
      expect(backendA.playCalls).assertEqual(1);

      // 场景 B：surfaceId 晚于 initialized 到达
      const backendB: MockPlayerBackend = new MockPlayerBackend();
      const ctrlB: StreamPlayerController = new StreamPlayerController(backendB);
      ctrlB.configure(domain, eps, '测试');
      await ctrlB.switchEpisode(0);
      backendB.callbacks?.onStateChange('initialized');
      expect(backendB.prepareCalls).assertEqual(0);

      ctrlB.attachSurface('surface-B');
      expect(backendB.surfaceIds.length).assertEqual(1);
      expect(backendB.surfaceIds[0]).assertEqual('surface-B');
      expect(backendB.prepareCalls).assertEqual(1);
      backendB.callbacks?.onStateChange('prepared');
      expect(backendB.playCalls).assertEqual(1);
    });

    it('switchEpisodeResetsAndGuardsInvalidOrEmptyUrl', 0, async () => {
      const backend: MockPlayerBackend = new MockPlayerBackend();
      const ctrl: StreamPlayerController = new StreamPlayerController(backend);
      ctrl.configure('https://stream-box.noyteam.online', [
        makeEpisode(1, '/d/147/ep1.mp4', 1, '第 01 集'),
        makeEpisode(2, '/d/147/ep2.mp4', 2, '第 02 集'),
        makeEpisode(3, '', 3, '无效集')
      ], '测试');

      expect(await ctrl.switchEpisode(-1)).assertFalse();
      expect(await ctrl.switchEpisode(99)).assertFalse();

      expect(await ctrl.switchEpisode(0)).assertTrue();
      backend.callbacks?.onStateChange('initialized');
      backend.callbacks?.onStateChange('playing');

      expect(await ctrl.switchEpisode(1)).assertTrue();
      expect(backend.resetCalls).assertEqual(1);
      expect(backend.urls[1]).assertEqual('https://stream-box.noyteam.online/d/147/ep2.mp4');

      expect(await ctrl.switchEpisode(2)).assertFalse();
      expect(ctrl.state).assertEqual('error');
    });

    it('seekGuardCompletedReplaySpeedBackgroundAndIdempotentRelease', 0, async () => {
      const backend: MockPlayerBackend = new MockPlayerBackend();
      const ctrl: StreamPlayerController = new StreamPlayerController(backend);
      ctrl.configure('https://stream-box.noyteam.online', [
        makeEpisode(1, '/d/147/ep1.mp4', 1, '第 01 集')
      ], '测试');

      // idle 态忽略 seek
      ctrl.seekTo(5000);
      expect(backend.seeks.length).assertEqual(0);

      await ctrl.switchEpisode(0);
      backend.callbacks?.onStateChange('initialized');
      // initializing 态忽略 seek
      ctrl.seekTo(5000);
      expect(backend.seeks.length).assertEqual(0);

      backend.callbacks?.onDurationUpdate(60000);
      backend.callbacks?.onStateChange('playing');

      // 合法态 seek 且钳制边界
      ctrl.seekTo(-100);
      expect(backend.seeks[0]).assertEqual(0);
      ctrl.seekTo(999999);
      expect(backend.seeks[1]).assertEqual(60000);
      ctrl.seekTo(12345);
      expect(backend.seeks[2]).assertEqual(12345);

      // setSpeed 在播放态立即下发
      ctrl.setSpeed(2.0);
      expect(ctrl.playbackSpeed).assertEqual(2.0);
      expect(backend.speeds[backend.speeds.length - 1])
        .assertEqual(media.PlaybackSpeed.SPEED_FORWARD_2_00_X);

      // onBackground 在播放中自动 pause
      ctrl.onBackground();
      expect(backend.pauseCalls).assertEqual(1);

      // completed 后 togglePlayPause 自动 seek(0) 并 play
      backend.callbacks?.onStateChange('completed');
      await ctrl.togglePlayPause();
      expect(backend.seeks[backend.seeks.length - 1]).assertEqual(0);
      expect(backend.playCalls >= 1).assertTrue();

      // release 幂等且释放后忽略后续指令
      await ctrl.release();
      await ctrl.release();
      expect(backend.releaseCalls).assertEqual(1);
      expect(ctrl.state).assertEqual('released');

      expect(await ctrl.switchEpisode(0)).assertFalse();
      ctrl.seekTo(1000);
      await ctrl.togglePlayPause();
      ctrl.onBackground();
      expect(backend.urls.length).assertEqual(1);
    });
  });
}
