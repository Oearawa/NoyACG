/**
 * HistoryViewModel.ets —— 阅读历史视图模型与元数据水合器（Phase 16B：本地记录 + 云端历史）
 *
 * 职责：
 * - 本地记录：从 HistoryStorePort 读取最近阅读历史（离线优先，按时间倒序、按漫画 ID 去重），
 *   对缺失元数据条目并发补齐；支持单条删除与一键清空。
 * - 云端历史：经 ReadingSyncRepository 调用 POST /api/v3/history（start 偏移量分页，每页 20）
 *   与 POST /api/v3/history/clear；未登录时设置 cloudNeedsLogin=true 引导登录。
 */
import { Comic } from '../model/Comic';
import { ComicDetail } from '../model/ComicDetail';
import { PageInfo } from '../model/PageInfo';
import { IComicSource } from '../source/IComicSource';
import { noyAcgSource } from '../source/NoyAcgSource';
import { HISTORY_PAGE_SIZE } from '../source/NoyAcgProtocol';
import { ReadingSyncRepository } from '../api/ReadingSyncRepository';
import { AuthRequiredError } from '../api/ApiErrors';
import { HttpError } from '../api/HttpManager';
import { AuthManager } from '../utils/AuthManager';
import { DatabaseManager, HistoryRecord } from '../utils/DatabaseManager';
import { ComicMetaCache, HistoryMetadata } from '../utils/ComicMetaCache';
import { Logger } from '../utils/Logger';

const TAG: string = 'HistoryViewModel';

export const HISTORY_TAB_LOCAL: string = 'local';
export const HISTORY_TAB_CLOUD: string = 'cloud';

export interface HistoryStorePort {
  getRecentHistories(limit?: number): Promise<HistoryRecord[]>;
  updateHistoryMetadata(comicId: string, meta: HistoryMetadata): Promise<void>;
  removeHistory(comicId: string): Promise<void>;
  clearAllHistories(): Promise<void>;
}

class DefaultHistoryStore implements HistoryStorePort {
  async getRecentHistories(limit?: number): Promise<HistoryRecord[]> {
    return await DatabaseManager.getInstance().getRecentHistories(limit);
  }

  async updateHistoryMetadata(comicId: string, meta: HistoryMetadata): Promise<void> {
    await DatabaseManager.getInstance().updateHistoryMetadata(comicId, meta);
  }

  async removeHistory(comicId: string): Promise<void> {
    await DatabaseManager.getInstance().removeHistory(comicId);
  }

  async clearAllHistories(): Promise<void> {
    await DatabaseManager.getInstance().clearAllHistories();
  }
}

@ObservedV2
export class HistoryViewModel {
  @Trace activeTab: string = HISTORY_TAB_LOCAL;

  // ==================== 本地记录 ====================
  @Trace records: HistoryRecord[] = [];
  @Trace isLoading: boolean = false;
  @Trace errorMessage: string = '';

  // ==================== 云端历史（Phase 16B） ====================
  @Trace cloudItems: Comic[] = [];
  @Trace cloudLoading: boolean = false;
  @Trace cloudError: string = '';
  @Trace cloudNeedsLogin: boolean = false;
  @Trace cloudHasMore: boolean = false;
  @Trace cloudLoaded: boolean = false;
  @Trace cloudClearing: boolean = false;

  private store: HistoryStorePort;
  private source: IComicSource;
  private readingSync: ReadingSyncRepository;
  private isAuthenticatedFn: () => boolean;
  private loadGeneration: number = 0;
  private cloudGeneration: number = 0;
  private cloudStartOffset: number = 0;

  constructor(store?: HistoryStorePort, source?: IComicSource,
    readingSync?: ReadingSyncRepository, isAuthenticatedFn?: () => boolean) {
    this.store = store ?? new DefaultHistoryStore();
    this.source = source ?? noyAcgSource;
    this.readingSync = readingSync ?? new ReadingSyncRepository();
    this.isAuthenticatedFn = isAuthenticatedFn ?? ((): boolean => AuthManager.getInstance().isAuthenticated);
  }

  /** 将 HistoryRecord 转为官方横向卡片 Comic 数据模型 */
  static toComic(record: HistoryRecord): Comic {
    const title: string = (record.title ?? '') !== '' ? record.title! : `作品 #${record.comicId}`;
    const comic: Comic = new Comic(
      record.comicId,
      title,
      record.coverUrl ?? '',
      record.author ?? '',
      record.tags ?? ''
    );
    comic.isCompleted = record.isCompleted ?? false;
    comic.views = record.views ?? 0;
    comic.favorites = record.favorites ?? 0;
    return comic;
  }

  /** 切换历史 Tab（本地记录 / 云端历史） */
  setActiveTab(tab: string): void {
    const normalized: string = tab === HISTORY_TAB_CLOUD ? HISTORY_TAB_CLOUD : HISTORY_TAB_LOCAL;
    if (this.activeTab === normalized) {
      return;
    }
    this.activeTab = normalized;
    if (normalized === HISTORY_TAB_CLOUD && !this.cloudLoaded && !this.cloudLoading) {
      void this.loadCloudHistory(true);
    }
  }

  /** 加载本地阅读历史并水合补全缺失的作品元数据 */
  async load(limit: number = 100): Promise<void> {
    const gen: number = ++this.loadGeneration;
    this.isLoading = true;
    this.errorMessage = '';
    try {
      const rawList: HistoryRecord[] = await this.store.getRecentHistories(limit);
      if (gen !== this.loadGeneration) {
        return;
      }
      const initial: HistoryRecord[] = [];
      for (let i = 0; i < rawList.length; i++) {
        initial.push(HistoryViewModel.applyCacheIfMissing(rawList[i]));
      }
      this.records = initial;
      this.isLoading = false;

      await this.hydrateMissingRecords(initial, gen);
    } catch (e) {
      if (gen !== this.loadGeneration) {
        return;
      }
      this.errorMessage = `读取阅读历史失败: ${(e as Error).message}`;
      Logger.warn(TAG, this.errorMessage);
    } finally {
      if (gen === this.loadGeneration) {
        this.isLoading = false;
      }
    }
  }

  /**
   * 拉取云端浏览历史分页（POST /api/v3/history）。
   * 未登录时跳过网络请求并置 cloudNeedsLogin=true。
   */
  async loadCloudHistory(refresh: boolean): Promise<void> {
    if (!this.isAuthenticatedFn()) {
      this.cloudNeedsLogin = true;
      this.cloudError = '';
      this.cloudItems = [];
      this.cloudHasMore = false;
      this.cloudLoaded = false;
      this.cloudStartOffset = 0;
      return;
    }
    if (this.cloudLoading && !refresh) {
      return;
    }
    if (!refresh && (!this.cloudHasMore || !this.cloudLoaded)) {
      return;
    }
    const startOffset: number = refresh ? 0 : this.cloudStartOffset;
    const gen: number = refresh ? ++this.cloudGeneration : this.cloudGeneration;
    this.cloudLoading = true;
    this.cloudError = '';
    this.cloudNeedsLogin = false;
    try {
      const page: PageInfo<Comic> = await this.readingSync.fetchCloudHistory(startOffset);
      if (gen !== this.cloudGeneration) {
        return;
      }
      const base: Comic[] = refresh ? [] : this.cloudItems;
      const merged: Comic[] = HistoryViewModel.appendDedupedComics(base, page.list);
      this.cloudItems = merged;
      this.cloudStartOffset = startOffset + page.list.length;
      this.cloudHasMore = page.hasMore && page.list.length >= HISTORY_PAGE_SIZE;
      this.cloudLoaded = true;
    } catch (e) {
      if (gen !== this.cloudGeneration) {
        return;
      }
      if (e instanceof AuthRequiredError) {
        this.cloudNeedsLogin = true;
        this.cloudItems = [];
        this.cloudHasMore = false;
        this.cloudLoaded = false;
      } else {
        this.cloudError = e instanceof HttpError ? e.message : '云端历史加载失败，请稍后重试';
        Logger.warn(TAG, `云端历史加载失败: ${(e as Error).message}`);
      }
    } finally {
      if (gen === this.cloudGeneration) {
        this.cloudLoading = false;
      }
    }
  }

  /** 触底加载更多云端历史 */
  async loadMoreCloudHistory(): Promise<void> {
    await this.loadCloudHistory(false);
  }

  /** 清空云端浏览历史（防抖，失败保留原列表） */
  async clearCloudHistory(): Promise<boolean> {
    if (this.cloudClearing) {
      return false;
    }
    if (!this.isAuthenticatedFn()) {
      this.cloudNeedsLogin = true;
      return false;
    }
    this.cloudClearing = true;
    try {
      await this.readingSync.clearCloudHistory();
      this.cloudItems = [];
      this.cloudHasMore = false;
      this.cloudStartOffset = 0;
      this.cloudLoaded = true;
      return true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.cloudNeedsLogin = true;
      }
      Logger.warn(TAG, `清空云端历史失败: ${(e as Error).message}`);
      return false;
    } finally {
      this.cloudClearing = false;
    }
  }

  private static appendDedupedComics(base: Comic[], incoming: Comic[]): Comic[] {
    const result: Comic[] = base.slice();
    const seen: string[] = [];
    for (let i = 0; i < result.length; i++) {
      seen.push(result[i].id);
    }
    for (let i = 0; i < incoming.length; i++) {
      const item: Comic = incoming[i];
      if (item.id === '' || seen.indexOf(item.id) >= 0) {
        continue;
      }
      seen.push(item.id);
      result.push(item);
    }
    return result;
  }

  private static applyCacheIfMissing(record: HistoryRecord): HistoryRecord {
    if ((record.title ?? '') !== '' && (record.coverUrl ?? '') !== '') {
      return record;
    }
    const cached: HistoryMetadata | null = ComicMetaCache.get(record.comicId);
    if (cached === null) {
      return record;
    }
    return HistoryViewModel.mergeMetadata(record, cached);
  }

  private static mergeMetadata(record: HistoryRecord, meta: HistoryMetadata): HistoryRecord {
    return {
      comicId: record.comicId,
      chapterId: record.chapterId,
      chapterTitle: record.chapterTitle,
      pageIndex: record.pageIndex,
      totalPages: record.totalPages,
      updateTime: record.updateTime,
      title: meta.title,
      coverUrl: meta.coverUrl,
      author: meta.author,
      tags: meta.tags,
      isCompleted: meta.isCompleted,
      views: meta.views,
      favorites: meta.favorites
    };
  }

  private async hydrateMissingRecords(list: HistoryRecord[], gen: number): Promise<void> {
    const missingIds: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const r: HistoryRecord = list[i];
      if ((r.title ?? '') === '' || (r.coverUrl ?? '') === '') {
        if (missingIds.indexOf(r.comicId) < 0) {
          missingIds.push(r.comicId);
        }
      }
    }
    if (missingIds.length === 0) {
      return;
    }

    const hydratedMap: Map<string, HistoryMetadata> = new Map<string, HistoryMetadata>();
    const batchSize: number = 4;
    for (let start = 0; start < missingIds.length; start += batchSize) {
      if (gen !== this.loadGeneration) {
        return;
      }
      const slice: string[] = missingIds.slice(start, start + batchSize);
      await Promise.all(slice.map(async (comicId: string): Promise<void> => {
        try {
          const detail: ComicDetail = await this.source.getComicDetail(comicId);
          const meta: HistoryMetadata = ComicMetaCache.putFromDetail(detail);
          hydratedMap.set(comicId, meta);
          await this.store.updateHistoryMetadata(comicId, meta);
        } catch (_e) {
          // 单条详情补全失败静默跳过，不阻断其它记录展示
        }
      }));
    }

    if (gen !== this.loadGeneration || hydratedMap.size === 0) {
      return;
    }
    const nextList: HistoryRecord[] = [];
    for (let i = 0; i < this.records.length; i++) {
      const cur: HistoryRecord = this.records[i];
      const meta: HistoryMetadata | undefined = hydratedMap.get(cur.comicId);
      nextList.push(meta !== undefined ? HistoryViewModel.mergeMetadata(cur, meta) : cur);
    }
    this.records = nextList;
  }

  /** 删除单条本地历史记录 */
  async remove(comicId: string): Promise<boolean> {
    try {
      await this.store.removeHistory(comicId);
      this.records = this.records.filter((r: HistoryRecord): boolean => r.comicId !== comicId);
      return true;
    } catch (e) {
      Logger.warn(TAG, `删除历史记录失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 清空全部本地历史记录 */
  async clearAll(): Promise<boolean> {
    try {
      await this.store.clearAllHistories();
      this.records = [];
      return true;
    } catch (e) {
      Logger.warn(TAG, `清空历史记录失败: ${(e as Error).message}`);
      return false;
    }
  }
}
