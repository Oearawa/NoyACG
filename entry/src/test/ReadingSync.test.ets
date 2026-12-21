/**
 * ReadingSync.test.ets —— Phase 16B 云端阅读进度同步与云端浏览历史测试
 *
 * 覆盖：
 * - 协议层：GET/POST /api/v4/sync/reading、POST /api/v3/history、POST /api/v3/history/clear
 *   字段映射（snake_case）、status=login → AuthRequiredError、缺失/非法响应 → ProtocolError
 * - ReadingProgressStore：未登录跳过上报、同 bid+chapterId 去重、切章上报、失败静默降级不阻塞本地
 * - 合并策略 shouldPreferCloudProgress + ComicDetailViewModel 并行查询与静默回退
 * - HistoryViewModel：未登录置 cloudNeedsLogin、分页偏移累加与去重、清空云端历史
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  CloudReadingGetResult,
  CloudReadingPostResult,
  RawBookListItem,
  buildCloudHistoryForm,
  buildReadingSyncPostForm,
  parseBookDetailJson,
  parseCloudHistory,
  parseCloudHistoryClear,
  parseCloudReadingGet,
  parseCloudReadingPost
} from '../main/ets/source/NoyAcgProtocol';
import {
  ReadingSyncPort,
  ReadingSyncRepository,
  normalizeEpochSeconds,
  shouldPreferCloudProgress
} from '../main/ets/api/ReadingSyncRepository';
import { ReadingProgressStore } from '../main/ets/reader/ReadingProgressStore';
import { ReaderMode, ReadingProgressSnapshot } from '../main/ets/reader/ReaderTypes';
import { ComicDetailViewModel } from '../main/ets/viewmodel/ComicDetailViewModel';
import { HISTORY_TAB_CLOUD, HistoryStorePort, HistoryViewModel } from '../main/ets/viewmodel/HistoryViewModel';
import { Comic } from '../main/ets/model/Comic';
import { PageInfo } from '../main/ets/model/PageInfo';
import { HistoryRecord } from '../main/ets/utils/DatabaseManager';
import { HistoryMetadata } from '../main/ets/utils/ComicMetaCache';
import { AuthRequiredError, ProtocolError } from '../main/ets/api/ApiErrors';
import { HttpError } from '../main/ets/api/HttpManager';
import { InMemoryReadingStore, StubDetailSource } from './DetailStubs';
import { BOOK_DETAIL_FULL_DERIVED } from './fixtures/FixtureData';

function catchSync(fn: () => void): Error | null {
  try {
    fn();
    return null;
  } catch (e) {
    return e as Error;
  }
}

class StubReadingSyncPort implements ReadingSyncPort {
  getCalls: string[] = [];
  pushCalls: string[] = [];
  historyStarts: number[] = [];
  clearCalls: number = 0;

  getResult: CloudReadingGetResult = {
    hasData: false,
    data: null,
    syncTime: 0,
    msg: 'No reading progress on server'
  };
  pushResult: CloudReadingPostResult = {
    accepted: true,
    hasData: true,
    data: null,
    syncTime: 0,
    msg: ''
  };
  historyPages: Map<number, PageInfo<Comic>> = new Map<number, PageInfo<Comic>>();
  getError: HttpError | null = null;
  pushError: HttpError | null = null;
  historyError: HttpError | null = null;
  clearError: HttpError | null = null;

  async getReadingProgress(bid: string): Promise<CloudReadingGetResult> {
    this.getCalls.push(bid);
    if (this.getError !== null) {
      throw this.getError;
    }
    return this.getResult;
  }

  async pushReadingProgress(bid: string, chapterId: string): Promise<CloudReadingPostResult> {
    this.pushCalls.push(`${bid}:${chapterId}`);
    if (this.pushError !== null) {
      throw this.pushError;
    }
    return this.pushResult;
  }

  async fetchCloudHistory(start: number): Promise<PageInfo<Comic>> {
    this.historyStarts.push(start);
    if (this.historyError !== null) {
      throw this.historyError;
    }
    return this.historyPages.get(start) ?? new PageInfo<Comic>(1, -1, [], false, -1);
  }

  async clearCloudHistory(): Promise<void> {
    this.clearCalls++;
    if (this.clearError !== null) {
      throw this.clearError;
    }
  }
}

class StubHistoryStore implements HistoryStorePort {
  async getRecentHistories(_limit?: number): Promise<HistoryRecord[]> {
    return [];
  }
  async updateHistoryMetadata(_comicId: string, _meta: HistoryMetadata): Promise<void> {}
  async removeHistory(_comicId: string): Promise<void> {}
  async clearAllHistories(): Promise<void> {}
}

function makeComics(startId: number, count: number): Comic[] {
  const list: Comic[] = [];
  for (let i = 0; i < count; i++) {
    const id: string = String(startId + i);
    list.push(new Comic(id, `Cloud ${id}`, ''));
  }
  return list;
}

export default function readingSyncTest() {
  describe('ReadingSync_Phase16B', () => {
    // ==================== 协议层 ====================
    it('readingSyncFormsAndGetPostParsing', 0, () => {
      const postForm: Record<string, string> = buildReadingSyncPostForm(' 66377 ', ' 123456 ');
      expect(postForm['bid']).assertEqual('66377');
      expect(postForm['chapter_id']).assertEqual('123456');

      const emptyRes = parseCloudReadingGet({
        status: 'ok',
        has_data: false,
        data: null,
        msg: 'No reading progress on server',
        sync_time: 1797260124
      });
      expect(emptyRes.hasData).assertFalse();
      expect(emptyRes.data === null).assertTrue();
      expect(emptyRes.syncTime).assertEqual(1797260124);

      const hasRes = parseCloudReadingGet({
        status: 'ok',
        has_data: true,
        data: { bid: 66377, chapter_id: 222, uid: 10, updated_at: 1797260999 },
        sync_time: 1797261000
      });
      expect(hasRes.hasData).assertTrue();
      expect(hasRes.data !== null).assertTrue();
      expect(hasRes.data!.chapterId).assertEqual('222');
      expect(hasRes.data!.updatedAt).assertEqual(1797260999);

      const postRes = parseCloudReadingPost({
        status: 'ok',
        accepted: true,
        has_data: true,
        data: { bid: 66377, chapter_id: 222, uid: 10, updated_at: 1797260999 },
        sync_time: 1797261000
      });
      expect(postRes.accepted).assertTrue();
      expect(postRes.hasData).assertTrue();

      expect(catchSync(() => parseCloudReadingGet({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseCloudReadingPost({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseCloudReadingGet(undefined))
        instanceof ProtocolError).assertTrue();
    });

    it('cloudHistoryFormPaginationAndClearParsing', 0, () => {
      expect(buildCloudHistoryForm(-5)['start']).assertEqual('0');
      expect(buildCloudHistoryForm(20)['start']).assertEqual('20');

      const rawItems: RawBookListItem[] = [];
      for (let i = 1; i <= 20; i++) {
        rawItems.push({ Bid: i, Bookname: `Book ${i}` });
      }
      const page1 = parseCloudHistory({ status: 'ok', data: rawItems }, 0);
      expect(page1.list.length).assertEqual(20);
      expect(page1.hasMore).assertTrue();

      const page2 = parseCloudHistory({ status: 'ok', data: [{ Bid: 21, Bookname: 'Book 21' }] }, 20);
      expect(page2.list.length).assertEqual(1);
      expect(page2.hasMore).assertFalse();

      parseCloudHistoryClear({ status: 'ok' });
      expect(catchSync(() => parseCloudHistory({ status: 'login' }, 0))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseCloudHistoryClear({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseCloudHistory({ status: 'ok' }, 0))
        instanceof ProtocolError).assertTrue();
    });

    // ==================== ReadingProgressStore 上报去重与静默失败 ====================
    it('progressStoreDeduplicatesAndSkipsWhenLoggedOut', 0, async () => {
      const local: InMemoryReadingStore = new InMemoryReadingStore();
      const port: StubReadingSyncPort = new StubReadingSyncPort();
      const repo: ReadingSyncRepository = new ReadingSyncRepository(port);

      // 未登录：跳过云端上报
      let authed: boolean = false;
      const store = new ReadingProgressStore(local, 350, repo, (): boolean => authed);
      expect(await store.syncProgressToCloud('100', '200')).assertFalse();
      expect(port.pushCalls.length).assertEqual(0);

      // 已登录：上报一次，相同 bid+chapterId 去重不上报
      authed = true;
      expect(await store.syncProgressToCloud('100', '200')).assertTrue();
      expect(await store.syncProgressToCloud('100', '200')).assertFalse();
      expect(port.pushCalls.length).assertEqual(1);
      expect(port.pushCalls[0]).assertEqual('100:200');

      // 切换章节 → 重新上报
      expect(await store.syncProgressToCloud('100', '201')).assertTrue();
      expect(port.pushCalls.length).assertEqual(2);

      // 云端失败 → 静默返回 false 且不影响本地写入
      port.pushError = new HttpError(500, 'timeout');
      expect(await store.syncProgressToCloud('100', '202')).assertFalse();
      const saved: boolean = await store.saveNow(
        new ReadingProgressSnapshot('100', '202', '第3话', 5, 18, ReaderMode.PAGE_LTR, 1700000000000)
      );
      expect(saved).assertTrue();
    });

    // ==================== 合并策略与详情页集成 ====================
    it('mergeStrategyPrefersNewerCloudAndNormalizesTimestamps', 0, () => {
      expect(normalizeEpochSeconds(1700000000000)).assertEqual(1700000000);
      expect(normalizeEpochSeconds(1700000000)).assertEqual(1700000000);

      // 本地无记录 → 采用云端
      expect(shouldPreferCloudProgress(
        { bid: '1', chapterId: 'c2', uid: 'u', updatedAt: 1000 }, '', 0
      )).assertTrue();

      // 同章节 → 保留本地精确页码
      expect(shouldPreferCloudProgress(
        { bid: '1', chapterId: 'c2', uid: 'u', updatedAt: 2000 }, 'c2', 1000
      )).assertFalse();

      // 云端秒级时间 > 本地毫秒时间换算后 → 采用云端
      expect(shouldPreferCloudProgress(
        { bid: '1', chapterId: 'c2', uid: 'u', updatedAt: 1700000500 }, 'c1', 1700000100000
      )).assertTrue();

      // 本地更新 → 保留本地
      expect(shouldPreferCloudProgress(
        { bid: '1', chapterId: 'c1', uid: 'u', updatedAt: 1700000100 }, 'c2', 1700000500000
      )).assertFalse();
    });

    it('detailViewModelMergesCloudAndFallsBackOnError', 0, async () => {
      const src: StubDetailSource = new StubDetailSource();
      const detail = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900201');
      src.detail = detail;
      const targetChapter = detail.chapters[detail.chapters.length - 1];
      const store: InMemoryReadingStore = new InMemoryReadingStore();
      const port: StubReadingSyncPort = new StubReadingSyncPort();
      port.getResult = {
        hasData: true,
        data: { bid: '900201', chapterId: targetChapter.id, uid: 'u1', updatedAt: 1790000000 },
        syncTime: 1790000001,
        msg: ''
      };
      const vm: ComicDetailViewModel = new ComicDetailViewModel(
        src, store, undefined, undefined, new ReadingSyncRepository(port), (): boolean => true
      );
      await vm.loadDetail('900201');
      expect(port.getCalls.length).assertEqual(1);
      expect(vm.historyChapterId).assertEqual(targetChapter.id);
      expect(vm.cloudSyncNotice !== '').assertTrue();

      // 云端查询失败 → 静默回退本地 HistoryV2
      store.seed({
        comicId: '900201',
        chapterId: detail.chapters[0].id,
        chapterTitle: detail.chapters[0].title,
        pageIndex: 4,
        updateTime: 1790000000000
      });
      port.getError = new HttpError(500, 'network error');
      await vm.loadDetail('900201', true);
      expect(vm.historyChapterId).assertEqual(detail.chapters[0].id);
      expect(vm.historyPageIndex).assertEqual(4);
      expect(vm.cloudSyncNotice).assertEqual('');
    });

    // ==================== HistoryViewModel 云端历史分页与清空 ====================
    it('historyViewModelCloudLoginPaginationAndClear', 0, async () => {
      const port: StubReadingSyncPort = new StubReadingSyncPort();
      port.historyPages.set(0, new PageInfo<Comic>(1, -1, makeComics(1, 20), true, -1));
      port.historyPages.set(20, new PageInfo<Comic>(2, -1, makeComics(20, 3), false, -1));

      let authed: boolean = false;
      const vm: HistoryViewModel = new HistoryViewModel(
        new StubHistoryStore(),
        new StubDetailSource(),
        new ReadingSyncRepository(port),
        (): boolean => authed
      );

      // 未登录：不发网络请求，置 cloudNeedsLogin
      vm.setActiveTab(HISTORY_TAB_CLOUD);
      await Promise.resolve();
      expect(vm.cloudNeedsLogin).assertTrue();
      expect(port.historyStarts.length).assertEqual(0);

      // 已登录：分页加载与去重
      authed = true;
      await vm.loadCloudHistory(true);
      expect(vm.cloudItems.length).assertEqual(20);
      expect(vm.cloudHasMore).assertTrue();
      expect(port.historyStarts[0]).assertEqual(0);

      await vm.loadMoreCloudHistory();
      expect(port.historyStarts[1]).assertEqual(20);
      // Bid=20 去重后共 22 条
      expect(vm.cloudItems.length).assertEqual(22);
      expect(vm.cloudHasMore).assertFalse();

      // 清空云端历史
      expect(await vm.clearCloudHistory()).assertTrue();
      expect(port.clearCalls).assertEqual(1);
      expect(vm.cloudItems.length).assertEqual(0);
    });
  });
}
