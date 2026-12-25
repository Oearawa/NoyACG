/**
 * StreamGestureHelper.ets —— 流媒体播放器手势意图判定与数值计算纯函数（Phase 17D）
 *
 * 与 UI 解耦，便于无真机单元测试：
 * - 横向滑动 → 进度预览（整屏横滑映射约 90 秒，钳制 [0, durationMs]）；
 * - 左侧垂直滑动 → 亮度调节（归一化 [0, 1]，上滑增下滑减）；
 * - 右侧垂直滑动 → 音量调节（归一化 [0, 1]，上滑增下滑减）。
 */

export type StreamGestureAxis = 'none' | 'seek' | 'brightness' | 'volume';

/** 判定滑动方向的最小阈值（vp） */
export const STREAM_GESTURE_SLOP_VP: number = 12;
/** 整屏横向滑动映射的进度跨度（ms，默认 90 秒） */
export const STREAM_SEEK_FULL_SWIPE_MS: number = 90000;

/** 根据起点横坐标与位移矢量判定手势意图 */
export function resolveGestureAxis(
  startX: number,
  containerW: number,
  deltaX: number,
  deltaY: number
): StreamGestureAxis {
  const absX: number = Number.isFinite(deltaX) ? Math.abs(deltaX) : 0;
  const absY: number = Number.isFinite(deltaY) ? Math.abs(deltaY) : 0;
  if (absX < STREAM_GESTURE_SLOP_VP && absY < STREAM_GESTURE_SLOP_VP) {
    return 'none';
  }
  if (absX >= absY) {
    return 'seek';
  }
  if (Number.isFinite(containerW) && containerW > 0 && Number.isFinite(startX) &&
    startX < containerW / 2) {
    return 'brightness';
  }
  return 'volume';
}

/** 计算横向拖拽后的目标进度预览值（整屏映射约 90 秒，钳制在 [0, durationMs]） */
export function computeSeekPreviewMs(
  startMs: number,
  deltaX: number,
  containerW: number,
  durationMs: number
): number {
  if (!Number.isFinite(durationMs) || durationMs <= 0) {
    return 0;
  }
  const baseStart: number = Number.isFinite(startMs) && startMs > 0 ? startMs : 0;
  const safeW: number = Number.isFinite(containerW) && containerW > 0 ? containerW : 360;
  const safeDeltaX: number = Number.isFinite(deltaX) ? deltaX : 0;
  const offsetMs: number = (safeDeltaX / safeW) * STREAM_SEEK_FULL_SWIPE_MS;
  const next: number = Math.floor(baseStart + offsetMs);
  return Math.max(0, Math.min(Math.floor(durationMs), next));
}

/** 计算垂直滑动调节后的归一化值（[0, 1]，上滑 deltaY < 0 增加，下滑减少） */
export function computeVerticalStepValue(
  current: number,
  deltaY: number,
  containerH: number
): number {
  const base: number = Number.isFinite(current) ? Math.max(0, Math.min(1, current)) : 0.5;
  const safeH: number = Number.isFinite(containerH) && containerH > 0 ? containerH : 360;
  const safeDeltaY: number = Number.isFinite(deltaY) ? deltaY : 0;
  const next: number = base - safeDeltaY / (safeH * 0.7);
  return Math.max(0, Math.min(1, next));
}
