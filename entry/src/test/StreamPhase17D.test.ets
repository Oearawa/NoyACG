/**
 * StreamPhase17D.test.ets —— Phase 17D 断点续播、手势纯函数与播放器续播/音量测试
 *
 * 覆盖：
 * - STREAM_HISTORY_DDL 非破坏性断言（IF NOT EXISTS、无 DROP/ALTER）
 * - shouldResumeStreamPosition / normalizeResumePosition 边界
 * - StreamGestureHelper：resolveGestureAxis / computeSeekPreviewMs / computeVerticalStepValue
 * - StreamPlayerController：pendingSeekMs 首次 prepared 自动定位并清零、playNext 重置、setVolume 钳制
 */
import { describe, it, expect } from '@ohos/hypium';
import { media } from '@kit.MediaKit';
import { DB_SCHEMA_VERSION, STREAM_HISTORY_DDL } from '../main/ets/utils/DatabaseManager';
import {
  normalizeResumePosition,
  shouldResumeStreamPosition
} from '../main/ets/utils/StreamHistoryStore';
import {
  computeSeekPreviewMs,
  computeVerticalStepValue,
  resolveGestureAxis
} from '../main/ets/utils/StreamGestureHelper';
import { StreamEpisode } from '../main/ets/model/StreamDetail';
import {
  StreamPlayerBackend,
  StreamPlayerCallbacks,
  StreamPlayerController
} from '../main/ets/utils/StreamPlayerController';

function makeEp(id: number, path: string, sort: number): StreamEpisode {
  const ep: StreamEpisode = new StreamEpisode();
  ep.id = id;
  ep.sid = '147';
  ep.path = path;
  ep.sort = sort;
  ep.displayTitle = `第 ${sort} 集`;
  return ep;
}

class MockPhase17DBackend implements StreamPlayerBackend {
  callbacks: StreamPlayerCallbacks | null = null;
  seeks: number[] = [];
  volumes: number[] = [];
  playCalls: number = 0;

  async init(callbacks: StreamPlayerCallbacks): Promise<void> {
    this.callbacks = callbacks;
  }

  setUrl(_url: string): void {}
  setSurfaceId(_surfaceId: string): void {}
  async prepare(): Promise<void> {}
  async play(): Promise<void> {
    this.playCalls++;
  }
  async pause(): Promise<void> {}
  seek(timeMs: number): void {
    this.seeks.push(timeMs);
  }
  setSpeed(_speed: media.PlaybackSpeed): void {}
  setVolume(volume: number): void {
    this.volumes.push(volume);
  }
  async reset(): Promise<void> {}
  async release(): Promise<void> {}
}

export default function streamPhase17DTest(): void {
  describe('StreamPhase17D', () => {
    it('streamHistoryDdlAndResumeBoundaries', 0, () => {
      expect(STREAM_HISTORY_DDL.indexOf('IF NOT EXISTS') >= 0).assertTrue();
      expect(STREAM_HISTORY_DDL.indexOf('StreamHistory') >= 0).assertTrue();
      expect(STREAM_HISTORY_DDL.indexOf('DROP') >= 0).assertFalse();
      expect(STREAM_HISTORY_DDL.indexOf('ALTER') >= 0).assertFalse();
      expect(DB_SCHEMA_VERSION >= 4).assertTrue();

      // < 5s 不续播
      expect(shouldResumeStreamPosition(0, 60000)).assertFalse();
      expect(shouldResumeStreamPosition(4999, 60000)).assertFalse();
      expect(normalizeResumePosition(4999, 60000)).assertEqual(0);

      // >= 5s 且距结尾 >= 5s 续播
      expect(shouldResumeStreamPosition(5000, 60000)).assertTrue();
      expect(normalizeResumePosition(30500.9, 60000)).assertEqual(30500);

      // 距结尾 < 5s 不续播
      expect(shouldResumeStreamPosition(55000, 60000)).assertFalse();
      expect(shouldResumeStreamPosition(59000, 60000)).assertFalse();
      expect(normalizeResumePosition(59000, 60000)).assertEqual(0);

      // duration 未知（<= 0）时满 5s 可续播
      expect(shouldResumeStreamPosition(12000, 0)).assertTrue();
      expect(normalizeResumePosition(12000, 0)).assertEqual(12000);
      expect(shouldResumeStreamPosition(Number.NaN, 60000)).assertFalse();
    });

    it('gestureHelperAxisSeekAndVerticalCalculations', 0, () => {
      // 小于阈值 → none
      expect(resolveGestureAxis(100, 400, 5, 5)).assertEqual('none');
      // 横向主导 → seek
      expect(resolveGestureAxis(100, 400, 40, 10)).assertEqual('seek');
      // 左侧纵向 → brightness
      expect(resolveGestureAxis(100, 400, 5, 40)).assertEqual('brightness');
      // 右侧纵向 → volume
      expect(resolveGestureAxis(300, 400, 5, -40)).assertEqual('volume');

      // 横滑整屏 = 90000ms
      expect(computeSeekPreviewMs(10000, 400, 400, 200000)).assertEqual(100000);
      // 钳制上下界
      expect(computeSeekPreviewMs(10000, -400, 400, 200000)).assertEqual(0);
      expect(computeSeekPreviewMs(180000, 400, 400, 200000)).assertEqual(200000);
      expect(computeSeekPreviewMs(10000, 100, 400, 0)).assertEqual(0);

      // 上滑（deltaY < 0）增加，下滑减少，钳制 [0, 1]
      expect(computeVerticalStepValue(0.5, -140, 400)).assertEqual(1.0);
      expect(computeVerticalStepValue(0.5, 280, 400)).assertEqual(0.0);
      const midUp: number = computeVerticalStepValue(0.5, -70, 400);
      expect(midUp > 0.5 && midUp < 1.0).assertTrue();
    });

    it('controllerPendingSeekClearsAfterPreparedAndPlayNextResets', 0, async () => {
      const backend: MockPhase17DBackend = new MockPhase17DBackend();
      const ctrl: StreamPlayerController = new StreamPlayerController(backend);
      ctrl.configure('https://stream-box.noyteam.online', [
        makeEp(1, '/d/147/ep1.mp4', 1),
        makeEp(2, '/d/147/ep2.mp4', 2)
      ], '测试');

      await ctrl.switchEpisode(0, 42000);
      ctrl.attachSurface('surface-d');
      backend.callbacks?.onStateChange('initialized');
      backend.callbacks?.onDurationUpdate(120000);
      backend.callbacks?.onStateChange('prepared');

      expect(backend.seeks.length).assertEqual(1);
      expect(backend.seeks[0]).assertEqual(42000);
      expect(ctrl.currentTimeMs).assertEqual(42000);

      // 再次触发 prepared 不得重复定位
      backend.callbacks?.onStateChange('prepared');
      expect(backend.seeks.length).assertEqual(1);

      // 音量钳制
      ctrl.setVolume(1.8);
      expect(ctrl.volume).assertEqual(1.0);
      ctrl.setVolume(-0.3);
      expect(ctrl.volume).assertEqual(0.0);
      ctrl.setVolume(0.45);
      expect(ctrl.volume).assertEqual(0.45);

      // 连播下一集从 0 开始，不残留 pendingSeekMs
      await ctrl.playNext();
      backend.callbacks?.onStateChange('initialized');
      backend.callbacks?.onDurationUpdate(120000);
      backend.callbacks?.onStateChange('prepared');
      expect(backend.seeks.length).assertEqual(1);
      expect(ctrl.currentIndex).assertEqual(1);
      expect(ctrl.currentTimeMs).assertEqual(0);
    });
  });
}
