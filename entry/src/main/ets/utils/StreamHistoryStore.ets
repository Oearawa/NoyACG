/**
 * StreamHistoryStore.ets —— 流媒体本地断点续播纯函数与仓储封装（Phase 17D）
 *
 * - 续播规则：仅当 positionMs >= 5s 且（durationMs <= 0 或距离结尾 >= 5s）才续播，
 *   避免刚开头或接近片尾反复回跳；
 * - 存储委托给 DatabaseManager 的非破坏性 StreamHistory 表（DB 未就绪时安全降级）。
 */
import { DatabaseManager, StreamProgressRecord } from './DatabaseManager';

export { StreamProgressRecord };

/** 触发断点续播的最小已播时长（ms） */
export const STREAM_RESUME_MIN_MS: number = 5000;
/** 距离片尾保留边界（ms），小于该余量视为已看完不再续播 */
export const STREAM_RESUME_END_MARGIN_MS: number = 5000;

/** 判定当前进度是否满足断点续播条件 */
export function shouldResumeStreamPosition(positionMs: number, durationMs: number): boolean {
  if (!Number.isFinite(positionMs) || positionMs < STREAM_RESUME_MIN_MS) {
    return false;
  }
  if (!Number.isFinite(durationMs) || durationMs <= 0) {
    return true;
  }
  return positionMs < durationMs - STREAM_RESUME_END_MARGIN_MS;
}

/** 返回钳制后的有效续播毫秒数；不满足续播条件返回 0 */
export function normalizeResumePosition(positionMs: number, durationMs: number): number {
  if (!shouldResumeStreamPosition(positionMs, durationMs)) {
    return 0;
  }
  return Math.floor(positionMs);
}

/** 流媒体断点续播仓储入口 */
export class StreamHistoryStore {
  static async save(record: StreamProgressRecord): Promise<void> {
    await DatabaseManager.getInstance().saveStreamHistory(record);
  }

  static async get(sid: string): Promise<StreamProgressRecord | null> {
    return await DatabaseManager.getInstance().getStreamHistory(sid);
  }

  static async remove(sid: string): Promise<void> {
    await DatabaseManager.getInstance().removeStreamHistory(sid);
  }
}
