/**
 * ReadingSyncRepository.ets —— 云端阅读进度同步与云端浏览历史仓储（Phase 16B）
 *
 * 离线优先原则：
 *   - 本地 SQLite HistoryV2 是真理源，云端进度仅作为补充与跨设备衔接；
 *   - 定义 ReadingSyncPort 接口与默认实现，便于单元测试注入桩。
 */
import { Comic } from '../model/Comic';
import { PageInfo } from '../model/PageInfo';
import {
  CloudReadingGetResult,
  CloudReadingPostResult,
  CloudReadingProgress,
  RawCloudHistoryClearEnvelope,
  RawCloudHistoryEnvelope,
  RawCloudReadingGetEnvelope,
  RawCloudReadingPostEnvelope,
  buildCloudHistoryForm,
  buildReadingSyncPostForm,
  parseCloudHistory,
  parseCloudHistoryClear,
  parseCloudReadingGet,
  parseCloudReadingPost
} from '../source/NoyAcgProtocol';
import { HttpManager } from '../api/HttpManager';
import { ProtocolError, notifyIfSessionExpired } from '../api/ApiErrors';
import { AuthManager } from '../utils/AuthManager';
import { Logger } from '../utils/Logger';

const TAG: string = 'ReadingSyncRepository';

export interface ReadingSyncPort {
  /** GET /api/v4/sync/reading/{bid} */
  getReadingProgress(bid: string): Promise<CloudReadingGetResult>;
  /** POST /api/v4/sync/reading（form: bid, chapter_id） */
  pushReadingProgress(bid: string, chapterId: string): Promise<CloudReadingPostResult>;
  /** POST /api/v3/history（form: start） */
  fetchCloudHistory(start: number): Promise<PageInfo<Comic>>;
  /** POST /api/v3/history/clear */
  clearCloudHistory(): Promise<void>;
}

/** 将秒级或毫秒级时间戳统一归一化为秒级 Unix 时间戳（非法值返回 0） */
export function normalizeEpochSeconds(timestamp: number): number {
  if (!Number.isFinite(timestamp) || timestamp <= 0) {
    return 0;
  }
  return timestamp >= 1e11 ? Math.floor(timestamp / 1000) : Math.floor(timestamp);
}

/**
 * 判定云端阅读进度是否应覆盖/引导本地「继续阅读」。
 * 规则（离线优先、保守判定）：
 * 1. 云端无有效章节 → false；
 * 2. 本地无该书任何进度 → true；
 * 3. 若云端与本地是同一章节 → false（本地保留精确页码）；
 * 4. 若双方时间戳均已知且云端 updatedAt 严格大于本地 updateTime（秒级比较）→ true；
 * 5. 若双方时间戳均未知或相等，且云端章节序号严格大于本地章节序号 → true；
 * 6. 其余情况保留本地记录。
 */
export function shouldPreferCloudProgress(
  cloud: CloudReadingProgress | null,
  localChapterId: string,
  localUpdateTime: number,
  cloudChapterOrder: number = -1,
  localChapterOrder: number = -1
): boolean {
  if (cloud === null || cloud.chapterId === '') {
    return false;
  }
  if (localChapterId === '') {
    return true;
  }
  if (cloud.chapterId === localChapterId) {
    return false;
  }
  const cloudSec: number = normalizeEpochSeconds(cloud.updatedAt);
  const localSec: number = normalizeEpochSeconds(localUpdateTime);
  if (cloudSec > 0 && localSec > 0) {
    if (cloudSec > localSec) {
      return true;
    }
    if (cloudSec < localSec) {
      return false;
    }
  }
  if (cloudChapterOrder >= 0 && localChapterOrder >= 0 && cloudChapterOrder > localChapterOrder) {
    return true;
  }
  return false;
}

class DefaultReadingSyncPort implements ReadingSyncPort {
  private readonly http: HttpManager = HttpManager.getInstance();

  private reportAuthFailure(e: Object): void {
    notifyIfSessionExpired(e, () => {
      AuthManager.getInstance().notifySessionExpired();
    });
  }

  async getReadingProgress(bid: string): Promise<CloudReadingGetResult> {
    const trimmed: string = bid.trim();
    if (trimmed === '') {
      throw new ProtocolError('读取云端阅读进度需要书籍 id');
    }
    const resp: RawCloudReadingGetEnvelope =
      await this.http.get<RawCloudReadingGetEnvelope>(
        `/api/v4/sync/reading/${encodeURIComponent(trimmed)}`);
    try {
      return parseCloudReadingGet(resp);
    } catch (e) {
      this.reportAuthFailure(e);
      Logger.warn(TAG, `读取云端阅读进度解析失败 bid=${trimmed}: ${(e as Error).message}`);
      throw e as Error;
    }
  }

  async pushReadingProgress(bid: string, chapterId: string): Promise<CloudReadingPostResult> {
    const trimmedBid: string = bid.trim();
    const trimmedCid: string = chapterId.trim();
    if (trimmedBid === '' || trimmedCid === '') {
      throw new ProtocolError('上报阅读进度需要 bid 与 chapter_id');
    }
    const form: Record<string, string> = buildReadingSyncPostForm(trimmedBid, trimmedCid);
    const resp: RawCloudReadingPostEnvelope =
      await this.http.postForm<RawCloudReadingPostEnvelope>('/api/v4/sync/reading', form);
    try {
      return parseCloudReadingPost(resp);
    } catch (e) {
      this.reportAuthFailure(e);
      Logger.warn(TAG, `上报云端阅读进度失败 bid=${trimmedBid}: ${(e as Error).message}`);
      throw e as Error;
    }
  }

  async fetchCloudHistory(start: number): Promise<PageInfo<Comic>> {
    const form: Record<string, string> = buildCloudHistoryForm(start);
    const resp: RawCloudHistoryEnvelope =
      await this.http.postForm<RawCloudHistoryEnvelope>('/api/v3/history', form);
    try {
      return parseCloudHistory(resp, start);
    } catch (e) {
      this.reportAuthFailure(e);
      Logger.warn(TAG, `云端历史解析失败 start=${start}: ${(e as Error).message}`);
      throw e as Error;
    }
  }

  async clearCloudHistory(): Promise<void> {
    const resp: RawCloudHistoryClearEnvelope =
      await this.http.postForm<RawCloudHistoryClearEnvelope>('/api/v3/history/clear', {});
    try {
      parseCloudHistoryClear(resp);
    } catch (e) {
      this.reportAuthFailure(e);
      Logger.warn(TAG, `清空云端历史失败: ${(e as Error).message}`);
      throw e as Error;
    }
  }
}

export class ReadingSyncRepository {
  private readonly port: ReadingSyncPort;

  constructor(port?: ReadingSyncPort) {
    this.port = port ?? new DefaultReadingSyncPort();
  }

  async getReadingProgress(bid: string): Promise<CloudReadingGetResult> {
    return this.port.getReadingProgress(bid);
  }

  async pushReadingProgress(bid: string, chapterId: string): Promise<CloudReadingPostResult> {
    return this.port.pushReadingProgress(bid, chapterId);
  }

  async fetchCloudHistory(start: number): Promise<PageInfo<Comic>> {
    return this.port.fetchCloudHistory(start);
  }

  async clearCloudHistory(): Promise<void> {
    return this.port.clearCloudHistory();
  }
}
