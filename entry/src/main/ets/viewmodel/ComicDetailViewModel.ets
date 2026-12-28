/**
 * ComicDetailViewModel.ets —— 漫画详情页视图模型（Phase 11 重写，状态管理 V2）
 *
 * 状态机：IDLE → LOADING → SUCCESS / EMPTY / ERROR / AUTH_REQUIRED
 * - `AUTH_REQUIRED` 是**独立状态**，不并入普通网络错误，UI 据此给出「去登录」；
 * - `EMPTY` 表示详情实体存在但没有可展示章节、且不是明确的单本(Mode=0)形态。
 *
 * 关键约束：
 * 1. 请求代际 `generation`：旧请求晚到一律丢弃，不覆盖新结果；
 * 2. `disposed` 守卫：页面销毁后不再回写任何 @Trace 状态；
 * 3. 同 ID 去重：已成功/空态的同一漫画不重复请求（retry 显式 force=true）；
 * 4. 不在 Build 中发请求（由页面 onReady 调用），VM 不拼接任何 API URL；
 * 5. 网络请求失败才进入错误态；本地收藏/历史查询失败降级为默认值，不掩盖网络结果；
 * 6. 章节选择返回 `ComicReaderParam`，同时携带 bookId + chapterId，并带上该章节自己的起始页。
 *
 * I-000002（收藏写入与状态同步）：
 * - 星标 = 账号收藏态，完全以服务端为准（已移除本地收藏读取与镜像写入）：
 *   未登录时固定为 false，点击收藏仅触发登录提示/引导，不写入本地数据库；
 * - 详情响应 `F`（favorited）已知时用它初始化；`POST /api/v4/favorites/toggle` 返回 ok 后直接采信目标态，
 *   重入校准优先使用 `GET /api/v4/book/{id}` 的权威 `favorited`，绝不因第 1 页未命中而误置为 false；
 * - 防抖：toggle 在途忽略第二次点击；失败回滚到操作前状态。
 */
import { ComicDetail, BOOK_MODE_SINGLE } from '../model/ComicDetail';
import { Chapter } from '../model/Chapter';
import { ChapterGroup } from '../model/ChapterGroup';
import { DownloadStatus, DownloadTask } from '../model/DownloadTask';
import { ReaderChapterItem } from '../reader/ReaderTypes';
import { ChapterRow } from '../model/ChapterRow';
import { ComicReaderParam } from '../model/ReaderParam';
import { BookComment, CommentPage } from '../model/BookComment';
import { BasicDataSource } from '../utils/BasicDataSource';
import { IComicSource } from '../source/IComicSource';
import { noyAcgSource } from '../source/NoyAcgSource';
import { AccountFavoritePort } from '../source/AccountFavoritePort';
import { CloudReadingGetResult, FAVORITE_CLASS_ALL, FAVORITE_CLASS_DEFAULT } from '../source/NoyAcgProtocol';
import { ReadingSyncRepository, shouldPreferCloudProgress } from '../api/ReadingSyncRepository';
import { FavoriteClass } from '../model/FavoriteClass';
import { PageInfo } from '../model/PageInfo';
import { Comic } from '../model/Comic';
import { HttpError } from '../api/HttpManager';
import { AuthRequiredError, ProtocolError } from '../api/ApiErrors';
import { DatabaseManager, HistoryRecord, ReadingStorePort } from '../utils/DatabaseManager';
import { ComicMetaCache, HistoryMetadata } from '../utils/ComicMetaCache';
import { DownloadControlPort, NoopDownloadControl } from '../download/DownloadPorts';
import { DownloadFactory, DownloadServices } from '../download/DownloadFactory';
import { AuthManager } from '../utils/AuthManager';
import { LocalizationManager } from '../utils/LocalizationManager';
import { Logger } from '../utils/Logger';
import { RatingSyncState } from '../utils/RatingSync';

const TAG: string = 'ComicDetailViewModel';

/** 详情加载状态（显式枚举，UI 按状态切换视图） */
export enum DetailState {
  IDLE = 'idle',
  LOADING = 'loading',
  SUCCESS = 'success',
  EMPTY = 'empty',
  ERROR = 'error',
  AUTH_REQUIRED = 'auth_required'
}

/** 失败原因分类（保留可诊断信息，不把所有错误都叫「加载失败」） */
export enum DetailErrorKind {
  NONE = 'none',
  AUTH_REQUIRED = 'auth_required',
  NETWORK = 'network',
  PROTOCOL = 'protocol',
  UNKNOWN = 'unknown'
}

@ObservedV2
export class ComicDetailViewModel {
  /** 当前加载状态 */
  @Trace state: DetailState = DetailState.IDLE;
  /** 详情实体（null = 尚未加载成功） */
  @Trace detail: ComicDetail | null = null;
  /** 可诊断的错误信息（含异常类型与状态码） */
  @Trace errorMessage: string = '';
  /** 失败分类 */
  @Trace errorKind: DetailErrorKind = DetailErrorKind.NONE;
  /** 是否因登录失效失败（UI 显示「去登录」） */
  @Trace needsLogin: boolean = false;

  /** 星标展示态 = 账号收藏态（服务端为准；未登录/未知为 false） */
  @Trace isFavorite: boolean = false;
  /** toggle 写请求在途（重复点击防抖 + UI 处理中提示） */
  @Trace isFavoritePending: boolean = false;
  /** 收藏操作反馈（成功/失败/需要登录提示，UI 顶部 banner 展示） */
  @Trace favoriteNotice: string = '';
  /** 用户自定义收藏分类列表（Phase 16A，供详情页长按/菜单分类选择） */
  @Trace favoriteClasses: FavoriteClass[] = [];
  /** 收藏分类加载中 */
  @Trace favoriteClassesLoading: boolean = false;
  /** 当前漫画所在收藏分类（'default' 或自定义 UUID；'' 表示未知） */
  @Trace currentFavoriteClassId: string = '';
  /** 简介是否展开 */
  @Trace isDescriptionExpanded: boolean = false;
  /** 当前选中的章节 id（用于 UI 高亮） */
  @Trace selectedChapterId: string = '';
  /** 章节目录是否倒序展示（默认 false = 服务端正序） */
  @Trace isChapterReversed: boolean = false;
  /** 展示用章节总数（单本归一化后为 1，避免出现 0 话 / 0 分组） */
  @Trace displayChapterCount: number = 0;
  /** 展示用分组总数 */
  @Trace displayGroupCount: number = 0;

  /** Phase 12：加入下载队列后的操作反馈（UI 直接展示） */
  @Trace downloadNotice: string = '';
  /** 当前详情是否来自本地离线降级缓存 */
  @Trace isOfflineFallback: boolean = false;
  /** 本地已完成离线下载的章节 ID 列表 */
  @Trace offlineChapterIds: string[] = [];
  /** 最近一次阅读的章节（空串 = 无有效历史） */
  @Trace historyChapterId: string = '';
  @Trace historyChapterTitle: string = '';
  @Trace historyPageIndex: number = 0;
  /** Phase 16B：云端阅读进度合并提示 */
  @Trace cloudSyncNotice: string = '';

  /** Phase 14-I：评论分页状态（官方置顶评论在 detail.comments 里单独展示，不入此列表） */
  @Trace comments: BookComment[] = [];
  @Trace commentLoading: boolean = false;
  @Trace commentHasMore: boolean = false;
  @Trace commentError: string = '';
  /** 已加载到的评论页码（0 = 尚未加载） */
  @Trace commentPage: number = 0;
  /** 用户当前提交的星级评分（0 = 未评分，1..5） */
  @Trace userRatingStars: number = 0;
  /** 评分操作提示 */
  @Trace ratingNotice: string = '';

  /** 章节目录懒加载数据源（分组头 + 章节行共用一个 LazyForEach） */
  readonly chapterRows: BasicDataSource<ChapterRow> = new BasicDataSource<ChapterRow>();

  /** 漫画源 / 本地存储端口（可注入桩，便于无设备测试） */
  private source: IComicSource;
  private local: ReadingStorePort;
  /** 请求代际：每次真实请求自增，用于废弃过期响应 */
  private generation: number = 0;
  /** 页面是否已销毁 */
  private disposed: boolean = false;
  /** 最近一次请求的漫画 id（retry 用） */
  private currentComicId: string = '';
  /** 内容分级变更判据（Phase 14-S） */
  private ratingSync: RatingSyncState = new RatingSyncState();
  /** 已成功加载过的 id（同 ID 去重） */
  private loadedComicId: string = '';
  /** 在途请求的 id（防同一 ID 并发重复触发） */
  private inFlightId: string = '';
  /** 章节级起始页缓存：chapterId → pageIndex（来自本地 HistoryV2） */
  private pageByChapter: Record<string, number> = {};
  /** 下载控制端口（UI 不接触底层文件/数据库；测试可注入桩） */
  private downloadControl: DownloadControlPort;
  /** 账号收藏端口（I-000002：toggle 写 + /get 校准；测试可注入桩） */
  private accountFav: AccountFavoritePort;
  /** 云端阅读进度同步仓储（Phase 16B；测试可注入桩） */
  private readingSync: ReadingSyncRepository;
  /** 登录态判定函数（测试可注入） */
  private isAuthenticatedFn: () => boolean;
  /** 本地最近一次历史记录时间戳（秒或毫秒，用于云端合并比较） */
  private historyUpdateTime: number = 0;
  /** /get 校准在途（防重复并行校准） */
  private favoriteSyncing: boolean = false;

  constructor(source?: IComicSource, local?: ReadingStorePort,
    downloadControl?: DownloadControlPort, accountFav?: AccountFavoritePort,
    readingSync?: ReadingSyncRepository, isAuthenticatedFn?: () => boolean) {
    this.source = source ?? noyAcgSource;
    this.local = local ?? DatabaseManager.getInstance();
    const services: DownloadServices | undefined = DownloadFactory.get();
    this.downloadControl = downloadControl ?? (services === undefined
      ? new NoopDownloadControl() : services.manager);
    // 默认实现为 NoyAcgSource（implements AccountFavoritePort：/get + /toggle 同源）
    this.accountFav = accountFav ?? noyAcgSource;
    this.readingSync = readingSync ?? new ReadingSyncRepository();
    this.isAuthenticatedFn = isAuthenticatedFn ?? ((): boolean => AuthManager.getInstance().isAuthenticated);
  }

  /**
   * Phase 12 核心流程「详情页 → 选择章节 → 加入下载队列」。
   * 只经 DownloadControlPort，不直接调用 DownloadManager / 文件系统 / 数据库。
   */
  isChapterDownloaded(chapterId: string): boolean {
    return this.offlineChapterIds.indexOf(chapterId) >= 0;
  }

  /** 一键将所有未完成离线下载的章节加入下载队列 */
  async downloadAllMissingChapters(): Promise<number> {
    if (this.disposed) {
      return 0;
    }
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '' || detail.chapters.length === 0) {
      this.downloadNotice = '暂无可下载章节';
      return 0;
    }
    await this.refreshOfflineChapterIds(detail.id);
    let enqueued: number = 0;
    for (let i = 0; i < detail.chapters.length; i++) {
      const ch: Chapter = detail.chapters[i];
      if (this.isChapterDownloaded(ch.id)) {
        continue;
      }
      try {
        await this.downloadControl.enqueueChapter(detail.id, ch.id, detail.title, ch.title);
        enqueued++;
      } catch (e) {
        this.downloadNotice = `批量入队中断: ${(e as Error).message}`;
        return enqueued;
      }
    }
    this.downloadNotice = enqueued > 0
      ? `已将 ${enqueued} 个未下载章节加入队列`
      : '全部章节均已离线缓存';
    return enqueued;
  }

  async downloadChapter(chapter: Chapter): Promise<void> {
    if (this.disposed) {
      return;
    }
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '' || chapter.id === '') {
      this.downloadNotice = '章节信息不完整，无法加入下载';
      return;
    }
    try {
      this.downloadNotice = await this.downloadControl.enqueueChapter(
        detail.id, chapter.id, detail.title, chapter.title);
    } catch (e) {
      this.downloadNotice = `加入下载失败: ${(e as Error).message}`;
      Logger.warn(TAG, this.downloadNotice);
    }
  }

  /** 是否有「有效」的继续阅读记录（章节仍在目录中，或为单本 cid=0） */
  get hasValidHistory(): boolean {
    if (this.historyChapterId === '' || this.detail === null) {
      return false;
    }
    if (this.detail.isSingleBook) {
      return this.historyChapterId === '0';
    }
    return this.findChapter(this.historyChapterId) !== null;
  }

  /** 是否处于加载中（UI 便捷判断） */
  get isLoading(): boolean {
    return this.state === DetailState.LOADING;
  }

  /**
   * 加载详情。
   * @param comicId 漫画 id（由路由参数传入，VM 不拼 URL）
   * @param force   true = 忽略去重（重试 / 换书强制刷新）
   */
  /**
   * 分级已变化则强制重新校验当前详情（Phase 14-S）。
   * 详情可能因分级变化而不可见 / 字段变化，因此 force=true 绕过缓存。
   */
  /**
   * 页面重新可见时恢复工作状态（Phase 14-T）：清除 `dispose()` 留下的销毁标记，
   * 否则被保留复用的详情页在返回后无法再发起任何请求（`loadDetail` 直接 return）。
   */
  activate(): void {
    if (!this.disposed) {
      return; // 幂等：避免每次页面可见都作废在途请求
    }
    this.disposed = false;
    this.generation++;
    this.inFlightId = '';
  }

  /**
   * 分级变化广播的即时入口（Phase 14-T）：用原 comicId 强制重取详情，
   * 相关推荐随详情一起重新下发，因此不需要额外请求。
   */
  refreshForRating(): void {
    this.ratingSync.markCurrent();
    if (this.currentComicId === '' || this.disposed) {
      return;
    }
    this.loadDetail(this.currentComicId, true);
  }

  reloadIfRatingChanged(): boolean {
    if (!this.ratingSync.takeChange()) {
      return false;
    }
    if (this.currentComicId !== '') {
      this.loadDetail(this.currentComicId, true);
    }
    return true;
  }

  async loadDetail(comicId: string, force: boolean = false): Promise<void> {
    if (this.disposed) {
      return;
    }
    if (!force && this.loadedComicId === comicId &&
      (this.state === DetailState.SUCCESS || this.state === DetailState.EMPTY)) {
      return; // 同 ID 已加载，不重复请求
    }
    if (!force && this.inFlightId === comicId && this.state === DetailState.LOADING) {
      return; // 同 ID 在途，防重复触发
    }

    const gen: number = ++this.generation;
    this.currentComicId = comicId;
    this.inFlightId = comicId;
    this.state = DetailState.LOADING;
    this.errorMessage = '';
    this.errorKind = DetailErrorKind.NONE;
    this.needsLogin = false;
    this.cloudSyncNotice = '';
    this.currentFavoriteClassId = '';

    // Phase 16B：已登录时与详情接口并行拉取云端阅读进度（失败静默降级为 null）
    const cloudProgressPromise: Promise<CloudReadingGetResult | null> = this.isAuthenticatedFn()
      ? this.safeFetchCloudReading(comicId)
      : Promise.resolve<CloudReadingGetResult | null>(null);

    try {
      const detail: ComicDetail = await this.source.getComicDetail(comicId);
      if (this.disposed || gen !== this.generation) {
        Logger.debug(TAG, `废弃过期详情响应 gen=${gen}, id=${comicId}`);
        return;
      }
      // 本地历史查询容错：失败不阻断详情展示，也不伪装成网络成功/失败
      const histories: HistoryRecord[] = await this.safeHistories(comicId);
      const cloudResult: CloudReadingGetResult | null = await cloudProgressPromise;
      if (this.disposed || gen !== this.generation) {
        return;
      }

      this.detail = detail;
      detail.comments = ComicDetailViewModel.filterComments(detail.comments);
      this.collapseAllGroups(detail);
      this.userRatingStars = 0;
      this.ratingNotice = '';
      const meta: HistoryMetadata = ComicMetaCache.putFromDetail(detail);
      if (histories.length > 0) {
        void DatabaseManager.getInstance().updateHistoryMetadata(detail.id, meta).catch(() => {});
      }
      this.isOfflineFallback = false;
      await this.refreshOfflineChapterIds(detail.id);
      // 收藏态完全以服务端账号收藏为准；未登录固定为 false
      if (!this.isAuthenticatedFn()) {
        this.isFavorite = false;
        this.currentFavoriteClassId = '';
      } else {
        const serverFav: boolean | null = detail.favorited;
        this.isFavorite = serverFav === null ? false : serverFav;
        if (serverFav === null) {
          this.syncAccountFavorite(detail.id, false).then((synced: boolean): void => {
            if (!this.disposed && gen === this.generation && synced) {
              this.isFavorite = true;
              this.refreshCurrentFavoriteClassId(detail.id, true);
            }
          }).catch((e: Error): void => {
            Logger.warn(TAG, `收藏校准失败（保留当前值）: ${e.message}`);
          });
        } else {
          this.refreshCurrentFavoriteClassId(detail.id, serverFav);
        }
      }
      this.isDescriptionExpanded = false;
      this.selectedChapterId = '';
      this.applyHistories(histories);
      this.mergeCloudReadingProgress(detail, cloudResult);
      this.rebuildChapterRows();
      this.loadedComicId = comicId;
      // 无章节且不是明确单本 → EMPTY（不编造章节，也不把缺失字段当成功）
      this.state = (detail.hasChapters || detail.mode === BOOK_MODE_SINGLE)
        ? DetailState.SUCCESS : DetailState.EMPTY;
      Logger.info(TAG, `详情加载成功 id=${comicId}, 分组=${detail.groups.length}, ` +
        `章节=${detail.chapters.length}, state=${this.state}`);
      // Phase 14-I：详情成功后加载评论第 1 页（不阻塞详情渲染；官方置顶在 detail.comments）
      this.loadComments(false);
    } catch (e) {
      if (this.disposed || gen !== this.generation) {
        return;
      }
      this.needsLogin = e instanceof AuthRequiredError;
      if (!this.needsLogin && await this.tryLoadOfflineFallback(comicId, gen)) {
        return;
      }
      this.errorKind = ComicDetailViewModel.classify(e);
      this.errorMessage = ComicDetailViewModel.describe(e);
      this.state = this.needsLogin ? DetailState.AUTH_REQUIRED : DetailState.ERROR;
      Logger.warn(TAG, `详情加载失败(${this.errorKind}): ${this.errorMessage}`);
    } finally {
      if (gen === this.generation) {
        this.inFlightId = '';
      }
    }
  }

  /** 重试：忽略同 ID 去重，重新发起当前漫画的详情请求 */
  async retry(): Promise<void> {
    if (this.currentComicId === '') {
      return;
    }
    await this.loadDetail(this.currentComicId, true);
  }

  /**
   * Phase 14-I：加载书籍评论分页。
   * @param append true = 追加下一页；false = 从第 1 页重载（清空已有列表）
   */
  async loadComments(append: boolean): Promise<void> {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '') {
      return;
    }
    if (this.commentLoading) {
      return;
    }
    const nextPage: number = append ? this.commentPage + 1 : 1;
    if (append && !this.commentHasMore) {
      return;
    }
    this.commentLoading = true;
    this.commentError = '';
    try {
      const page: CommentPage = await this.source.getBookComments(detail.id, nextPage);
      if (this.disposed) {
        return;
      }
      const filtered: BookComment[] = ComicDetailViewModel.filterComments(page.comments);
      if (append) {
        this.comments = this.comments.concat(filtered);
      } else {
        this.comments = filtered;
      }
      this.commentPage = page.page;
      this.commentHasMore = page.hasMore;
      Logger.info(TAG, `评论 id=${detail.id} 第${page.page}页: ${filtered.length}条, ` +
        `hasMore=${page.hasMore}`);
    } catch (e) {
      if (this.disposed) {
        return;
      }
      this.commentError = e instanceof HttpError ? e.message : '评论加载失败';
      Logger.warn(TAG, `评论加载失败: ${this.commentError}`);
    } finally {
      this.commentLoading = false;
    }
  }

  /** 展开/收起某个章节分组（只重建目录行，不重新请求网络） */
  toggleGroup(groupId: string): void {
    if (this.detail === null) {
      return;
    }
    const groups: ChapterGroup[] = this.detail.groups;
    for (let i = 0; i < groups.length; i++) {
      if (groups[i].id === groupId) {
        groups[i].isExpanded = !groups[i].isExpanded;
        this.rebuildChapterRows();
        return;
      }
    }
  }

  /** 展开/收起简介 */
  toggleDescription(): void {
    this.isDescriptionExpanded = !this.isDescriptionExpanded;
  }

  /** 切换章节目录正序 / 倒序展示（不改变 detail.chapters 原始顺序） */
  toggleChapterOrder(): void {
    this.isChapterReversed = !this.isChapterReversed;
    this.rebuildChapterRows();
  }

  /**
   * 选择章节 → 生成阅读器参数。
   * 必须同时携带 bookId 与 chapterId；起始页取**该章节自己**的本地记录，没有则从第 1 页开始。
   */
  private buildReaderChapters(detail: ComicDetail): ReaderChapterItem[] {
    if (detail.isSingleBook) {
      return [new ReaderChapterItem('0', detail.title, 1)];
    }
    const items: ReaderChapterItem[] = [];
    for (let i = 0; i < detail.chapters.length; i++) {
      const ch: Chapter = detail.chapters[i];
      items.push(new ReaderChapterItem(ch.id, ch.title, ch.order));
    }
    return items;
  }

  selectChapter(chapter: Chapter): ComicReaderParam | null {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '' || chapter.id === '') {
      return null;
    }
    this.selectedChapterId = chapter.id;
    const startPage: number = this.pageOf(chapter.id);
    Logger.info(TAG, `选择章节 bid=${detail.id} cid=${chapter.id} startPage=${startPage}`);
    return new ComicReaderParam(
      detail.id,
      chapter.id,
      chapter.title,
      startPage,
      this.buildReaderChapters(detail)
    );
  }

  /** 从头阅读 / 开始阅读：始终从第 1 章（单本 cid='0'）第 1 页开始，不复用上次进度 */
  startReading(): ComicReaderParam | null {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '') {
      return null;
    }
    if (detail.isSingleBook) {
      this.selectedChapterId = '0';
      Logger.info(TAG, `从头阅读(单本) bid=${detail.id} cid=0 startPage=1`);
      return new ComicReaderParam(
        detail.id,
        '0',
        detail.title,
        1,
        this.buildReaderChapters(detail)
      );
    }
    if (!detail.hasChapters) {
      return null;
    }
    const firstChapter: Chapter = detail.chapters[0];
    if (firstChapter.id === '') {
      return null;
    }
    this.selectedChapterId = firstChapter.id;
    Logger.info(TAG, `从头阅读 bid=${detail.id} cid=${firstChapter.id} startPage=1`);
    return new ComicReaderParam(
      detail.id,
      firstChapter.id,
      firstChapter.title,
      1,
      this.buildReaderChapters(detail)
    );
  }

  /** 继续阅读：仅在历史记录仍有效时返回参数 */
  continueReading(): ComicReaderParam | null {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || !this.hasValidHistory) {
      return null;
    }
    this.selectedChapterId = this.historyChapterId;
    return new ComicReaderParam(
      detail.id,
      this.historyChapterId,
      this.historyChapterTitle === '' ? '继续阅读' : this.historyChapterTitle,
      Math.max(this.historyPageIndex, 1),
      this.buildReaderChapters(detail)
    );
  }

  /** 该章节是否有可信的本地阅读记录（用于「已读」标记） */
  isChapterRead(chapterId: string): boolean {
    return this.pageByChapter[chapterId] !== undefined;
  }

  /** 是否为「上次阅读到」的章节 */
  isCurrentChapter(chapterId: string): boolean {
    return this.historyChapterId === chapterId;
  }

  /**
   * 切换账号收藏（I-000002 写路径）。
   * - 未登录直接提示登录，不修改收藏态、不写本地数据库；
   * - 防抖：toggle 在途时忽略重复点击；
   * - 成功直接采信切换后的目标态（避免仅查第 1 页导致 >20 本收藏误判）；
   * - 失败直接回滚到操作前状态。
   */
  async toggleFavorite(): Promise<void> {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '') {
      return;
    }
    const lm: LocalizationManager = LocalizationManager.getInstance();
    if (!this.isAuthenticatedFn()) {
      this.favoriteNotice = lm.getString(
        $r('app.string.detail_fav_login_required'),
        '登录已失效，请重新登录'
      );
      return;
    }
    if (this.isFavoritePending) {
      return; // 防抖：toggle 在途时忽略第二次点击
    }
    this.isFavoritePending = true;
    this.favoriteNotice = '';
    const previous: boolean = this.isFavorite;
    const optimistic: boolean = !previous;
    this.isFavorite = optimistic; // 乐观更新
    try {
      await this.accountFav.toggleFavorite(detail.id);
      if (!this.disposed) {
        this.isFavorite = optimistic;
        detail.favorited = optimistic;
        this.refreshCurrentFavoriteClassId(detail.id, optimistic);
        this.favoriteNotice = '已同步收藏';
      }
    } catch (e) {
      const authFailed: boolean = e instanceof AuthRequiredError;
      if (!this.disposed) {
        this.isFavorite = previous;
        this.favoriteNotice = authFailed
          ? lm.getString($r('app.string.detail_fav_login_not_saved'), '登录已失效，收藏未保存')
          : `收藏切换失败: ${(e as Error).message}`;
      }
      Logger.error(TAG, `账号收藏切换失败，已回滚(${authFailed ? 'auth' : 'other'}): ${(e as Error).message}`);
    } finally {
      if (!this.disposed) {
        this.isFavoritePending = false;
      }
    }
  }

  /** 按当前收藏态从端口缓存回填分类 ID（'' 归一为 'default'；未收藏置空） */
  private refreshCurrentFavoriteClassId(bid: string, favorited: boolean): void {
    if (!favorited) {
      this.currentFavoriteClassId = '';
      return;
    }
    const cached: string | undefined = this.accountFav.getCachedFavoriteClass !== undefined
      ? this.accountFav.getCachedFavoriteClass(bid)
      : undefined;
    if (cached === undefined) {
      this.currentFavoriteClassId = '';
    } else {
      this.currentFavoriteClassId = cached === '' ? FAVORITE_CLASS_DEFAULT : cached;
    }
  }

  /**
   * 懒加载收藏分类列表（Phase 16A 详情页分类选择器用）。
   * 失败静默降级，仍保留内置「未分类」。
   */
  async loadFavoriteClasses(): Promise<void> {
    if (this.favoriteClassesLoading || this.disposed) {
      return;
    }
    this.favoriteClassesLoading = true;
    try {
      const classes: FavoriteClass[] = await this.accountFav.fetchFavoriteClasses();
      if (!this.disposed) {
        this.favoriteClasses = classes;
      }
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        if (!this.disposed) {
          this.favoriteNotice = LocalizationManager.getInstance().getString(
            $r('app.string.detail_fav_login_required'),
            '登录已失效，请重新登录'
          );
        }
      } else {
        Logger.warn(TAG, `详情页加载收藏分类失败（降级）: ${(e as Error).message}`);
      }
    } finally {
      if (!this.disposed) {
        this.favoriteClassesLoading = false;
      }
    }
  }

  /**
   * 将当前漫画加入指定分类或移动到目标分类（Phase 16A）。
   * - 未收藏 → POST /api/v4/favorites/add（form: bid, class_id）
   * - 已收藏 → POST /api/v4/favorites/change（form: bid, class）
   * - 防抖：复用 isFavoritePending；失败回滚保持操作前状态。
   */
  async saveFavoriteToClass(classId: string): Promise<boolean> {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '' || this.isFavoritePending) {
      return false;
    }
    const lm: LocalizationManager = LocalizationManager.getInstance();
    if (!this.isAuthenticatedFn()) {
      this.favoriteNotice = lm.getString(
        $r('app.string.detail_fav_login_required'),
        '登录已失效，请重新登录'
      );
      return false;
    }
    const targetClass: string = classId.trim() === '' ? FAVORITE_CLASS_DEFAULT : classId.trim();
    const wasFavorited: boolean = this.isFavorite;
    const previousClass: string = this.currentFavoriteClassId;
    this.isFavoritePending = true;
    this.favoriteNotice = '';
    try {
      if (wasFavorited) {
        await this.accountFav.changeFavoriteClass(detail.id, targetClass);
      } else {
        await this.accountFav.addFavorite(detail.id, targetClass);
      }
      if (!this.disposed) {
        this.isFavorite = true;
        detail.favorited = true;
        this.currentFavoriteClassId = targetClass;
        this.favoriteNotice = wasFavorited
          ? lm.getString($r('app.string.detail_fav_moved_to_class'), '已移动到指定分类')
          : lm.getString($r('app.string.detail_fav_added_to_class'), '已加入指定分类');
      }
      return true;
    } catch (e) {
      if (!this.disposed) {
        this.isFavorite = wasFavorited;
        this.currentFavoriteClassId = previousClass;
        this.favoriteNotice = e instanceof AuthRequiredError
          ? lm.getString($r('app.string.detail_fav_login_not_saved'), '登录已失效，收藏未保存')
          : lm.getString(
              $r('app.string.detail_fav_class_save_failed_fmt'),
              '分类保存失败: %s',
              (e as Error).message
            );
      }
      Logger.warn(TAG, `详情页保存收藏分类失败: ${(e as Error).message}`);
      return false;
    } finally {
      if (!this.disposed) {
        this.isFavoritePending = false;
      }
    }
  }

  /**
   * 页面重新可见时以服务端为准校准收藏态（I-000002 状态同步）。
   * 优先采用 GET /api/v4/book/{id} 返回的权威 favorited（非 null 时）；
   * 若权威字段缺失再回退到 /get 第 1 页，仅明确命中时置 true，绝不因未命中而误置为 false。
   */
  async resyncFavoriteOnReentry(): Promise<void> {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '' || this.disposed || this.isFavoritePending) {
      return;
    }
    if (!this.isAuthenticatedFn()) {
      this.isFavorite = false;
      this.currentFavoriteClassId = '';
      return;
    }
    try {
      const latest: ComicDetail = await this.source.getComicDetail(detail.id);
      if (this.disposed) {
        return;
      }
      if (latest.favorited !== null) {
        this.isFavorite = latest.favorited;
        detail.favorited = latest.favorited;
        this.refreshCurrentFavoriteClassId(detail.id, latest.favorited);
        return;
      }
      const synced: boolean = await this.syncAccountFavorite(detail.id, this.isFavorite);
      if (!this.disposed && synced) {
        this.isFavorite = true;
        detail.favorited = true;
        this.refreshCurrentFavoriteClassId(detail.id, true);
      }
    } catch (e) {
      Logger.warn(TAG, `重新进入收藏校准失败（保留当前值）: ${(e as Error).message}`);
    }
  }

  /** 重新进入详情页时同步本地阅读进度与离线下载状态（跨页面数据一致性） */
  async resyncProgressAndDownloadsOnReentry(): Promise<void> {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '' || this.disposed) {
      return;
    }
    const histories: HistoryRecord[] = await this.safeHistories(detail.id);
    if (!this.disposed) {
      this.applyHistories(histories);
    }
    await this.refreshOfflineChapterIds(detail.id);
  }

  /** 页面销毁：标记 + 让在途响应作废 */
  dispose(): void {
    this.disposed = true;
    this.generation++;
    this.inFlightId = '';
  }

  // ==================== 内部方法 ====================

  /** 本地历史查询容错：失败按「无历史」降级 */
  private async safeHistories(comicId: string): Promise<HistoryRecord[]> {
    try {
      return await this.local.getHistories(comicId);
    } catch (e) {
      Logger.warn(TAG, `阅读历史读取失败: ${(e as Error).message}`);
      return [];
    }
  }

  /**
   * 仅在权威字段缺失时的保守校准：
   * 读 /api/v4/favorites/get 第 1 页，仅在明确命中时返回 true，
   * 未命中时保留 fallback（绝不因超过 20 本收藏而误判为 false）。
   */
  private async syncAccountFavorite(comicId: string, fallback: boolean): Promise<boolean> {
    if (this.favoriteSyncing) {
      return this.isFavorite; // 防重复并行校准
    }
    this.favoriteSyncing = true;
    try {
      const page: PageInfo<Comic> = await this.accountFav.fetchAccountFavorites(1, FAVORITE_CLASS_ALL);
      if (this.disposed) {
        return this.isFavorite;
      }
      const list: Comic[] = page.list;
      for (let i = 0; i < list.length; i++) {
        if (list[i].id === comicId) {
          return true;
        }
      }
      return fallback;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        throw e; // 登录失效需要上抛，由调用方决定提示
      }
      Logger.warn(TAG, `收藏状态重取失败: ${(e as Error).message}`);
      return fallback;
    } finally {
      this.favoriteSyncing = false;
    }
  }

  /** 安全拉取云端阅读进度（失败静默返回 null，回退本地 HistoryV2） */
  private async safeFetchCloudReading(comicId: string): Promise<CloudReadingGetResult | null> {
    try {
      return await this.readingSync.getReadingProgress(comicId);
    } catch (e) {
      Logger.debug(TAG, `云端阅读进度查询失败（已回退本地）: ${(e as Error).message}`);
      return null;
    }
  }

  /** 将云端进度与本地进度按保守策略合并（仅引导「继续阅读」，不破坏本地 SQLite 真理源） */
  private mergeCloudReadingProgress(detail: ComicDetail,
    cloudResult: CloudReadingGetResult | null): void {
    if (cloudResult === null || !cloudResult.hasData || cloudResult.data === null) {
      return;
    }
    const cloudData = cloudResult.data;
    const cloudChapter: Chapter | null = detail.isSingleBook && cloudData.chapterId === '0'
      ? new Chapter('0', detail.title, 1)
      : this.findChapter(cloudData.chapterId);
    if (cloudChapter === null) {
      return;
    }
    const localChapter: Chapter | null = this.historyChapterId !== ''
      ? this.findChapter(this.historyChapterId) : null;
    const shouldUseCloud: boolean = shouldPreferCloudProgress(
      cloudData,
      this.historyChapterId,
      this.historyUpdateTime,
      cloudChapter.order,
      localChapter !== null ? localChapter.order : -1
    );
    if (shouldUseCloud) {
      this.historyChapterId = cloudChapter.id;
      this.historyChapterTitle = cloudChapter.title;
      this.historyPageIndex = Math.max(this.pageOf(cloudChapter.id), 1);
      this.cloudSyncNotice = '已定位至云端最新进度';
      Logger.info(TAG, `已采用云端阅读进度 bid=${detail.id} cid=${cloudChapter.id}`);
    }
  }

  /** 把章节级历史写入内存缓存，并计算「最近阅读」章节（列表已按时间降序） */
  private applyHistories(histories: HistoryRecord[]): void {
    this.pageByChapter = {};
    for (let i = 0; i < histories.length; i++) {
      const record: HistoryRecord = histories[i];
      if (record.chapterId === '') {
        continue;
      }
      this.pageByChapter[record.chapterId] = Math.max(record.pageIndex, 1);
    }
    if (histories.length > 0) {
      const latest: HistoryRecord = histories[0];
      this.historyChapterId = latest.chapterId;
      this.historyChapterTitle = latest.chapterTitle;
      this.historyPageIndex = Math.max(latest.pageIndex, 1);
      this.historyUpdateTime = latest.updateTime;
    } else {
      this.historyChapterId = '';
      this.historyChapterTitle = '';
      this.historyPageIndex = 0;
      this.historyUpdateTime = 0;
    }
  }

  /** 章节起始页：无记录一律回到第 1 页，绝不复用上一章节页码 */
  private pageOf(chapterId: string): number {
    const page: number | undefined = this.pageByChapter[chapterId];
    return page === undefined ? 1 : Math.max(page, 1);
  }

  /** 按分组顺序 + 展开状态重建目录行（LazyForEach 单一数据源；单本自动归一化为 1 话） */
  private rebuildChapterRows(): void {
    const rows: ChapterRow[] = [];
    const detail: ComicDetail | null = this.detail;
    if (detail === null) {
      this.displayChapterCount = 0;
      this.displayGroupCount = 0;
      this.chapterRows.setData(rows);
      return;
    }

    const groups: ChapterGroup[] = detail.groups;
    if (groups.length === 0 && detail.isSingleBook) {
      const singleChapter: Chapter = new Chapter('0', '全一话', 1);
      singleChapter.groupId = 'single';
      singleChapter.groupName = '单本';
      rows.push(ChapterRow.header('single', '单本', true, 1));
      rows.push(ChapterRow.item('single', '单本', singleChapter));
      this.displayChapterCount = 1;
      this.displayGroupCount = 1;
      this.chapterRows.setData(rows);
      return;
    }

    let chapterTotal: number = 0;
    for (let i = 0; i < groups.length; i++) {
      const group: ChapterGroup = groups[i];
      chapterTotal += group.chapters.length;
      rows.push(ChapterRow.header(group.id, group.name, group.isExpanded, group.count));
      if (group.isExpanded) {
        const chapters: Chapter[] = group.chapters;
        if (this.isChapterReversed) {
          for (let j = chapters.length - 1; j >= 0; j--) {
            rows.push(ChapterRow.item(group.id, group.name, chapters[j]));
          }
        } else {
          for (let j = 0; j < chapters.length; j++) {
            rows.push(ChapterRow.item(group.id, group.name, chapters[j]));
          }
        }
      }
    }
    this.displayChapterCount = chapterTotal;
    this.displayGroupCount = groups.length;
    this.chapterRows.setData(rows);
  }

  /** 在拍平章节中按 id 查找（校验历史章节是否仍存在） */
  private async refreshOfflineChapterIds(comicId: string): Promise<void> {
    try {
      const tasks: DownloadTask[] = await this.downloadControl.listTasks();
      if (this.disposed) {
        return;
      }
      const ids: string[] = [];
      for (let i = 0; i < tasks.length; i++) {
        const t: DownloadTask = tasks[i];
        if (t.bookId === comicId && t.status === DownloadStatus.COMPLETED && t.isComplete) {
          ids.push(t.chapterId);
        }
      }
      this.offlineChapterIds = ids;
    } catch (_e) {
      // 忽略本地任务列表查询异常，不影响详情主流程
    }
  }

  /** 无网/详情拉取失败时，若本地存在已下载章节，降级构建离线详情与章节目录 */
  private async tryLoadOfflineFallback(comicId: string, gen: number): Promise<boolean> {
    try {
      const tasks: DownloadTask[] = await this.downloadControl.listTasks();
      if (this.disposed || gen !== this.generation) {
        return false;
      }
      const bookTasks: DownloadTask[] = [];
      for (let i = 0; i < tasks.length; i++) {
        const t: DownloadTask = tasks[i];
        if (t.bookId === comicId && (t.status === DownloadStatus.COMPLETED || t.completedImages > 0)) {
          bookTasks.push(t);
        }
      }
      if (bookTasks.length === 0) {
        return false;
      }
      bookTasks.sort((a: DownloadTask, b: DownloadTask): number => a.createdAt - b.createdAt);

      const fallbackDetail: ComicDetail = new ComicDetail(comicId,
        bookTasks[0].bookTitle === '' ? `漫画 #${comicId}` : bookTasks[0].bookTitle, '');
      const isSingleOffline: boolean = bookTasks.length === 1 && bookTasks[0].chapterId === '0';
      if (isSingleOffline) {
        fallbackDetail.mode = BOOK_MODE_SINGLE;
      }
      const chapters: Chapter[] = [];
      const offlineIds: string[] = [];
      for (let i = 0; i < bookTasks.length; i++) {
        const t: DownloadTask = bookTasks[i];
        const ch: Chapter = new Chapter(
          t.chapterId,
          t.chapterTitle === '' ? (t.chapterId === '0' ? '全一话' : `章节 #${t.chapterId}`) : t.chapterTitle,
          i + 1
        );
        ch.pageCount = t.totalImages;
        ch.groupId = 'offline';
        ch.groupName = isSingleOffline ? '单本' : '已离线章节';
        chapters.push(ch);
        if (t.status === DownloadStatus.COMPLETED && t.isComplete) {
          offlineIds.push(t.chapterId);
        }
      }
      fallbackDetail.chapters = chapters;
      fallbackDetail.groups = [new ChapterGroup('offline', isSingleOffline ? '单本' : '已离线章节', chapters)];

      const histories: HistoryRecord[] = await this.safeHistories(comicId);
      if (this.disposed || gen !== this.generation) {
        return false;
      }
      this.detail = fallbackDetail;
      this.collapseAllGroups(fallbackDetail);
      this.isOfflineFallback = true;
      this.offlineChapterIds = offlineIds;
      this.isFavorite = false;
      this.applyHistories(histories);
      this.rebuildChapterRows();
      this.loadedComicId = comicId;
      this.errorMessage = '';
      this.state = DetailState.SUCCESS;
      Logger.info(TAG, `详情离线降级成功 id=${comicId}, 离线章节=${chapters.length}`);
      return true;
    } catch (_e) {
      return false;
    }
  }

  private collapseAllGroups(detail: ComicDetail): void {
    for (let i = 0; i < detail.groups.length; i++) {
      detail.groups[i].isExpanded = false;
    }
  }

  /** 判断是否全部章节均已离线 */
  isAllChaptersDownloaded(): boolean {
    const detail: ComicDetail | null = this.detail;
    if (detail === null) {
      return false;
    }
    if (detail.isSingleBook) {
      return this.offlineChapterIds.indexOf('0') >= 0;
    }
    if (detail.chapters.length === 0) {
      return false;
    }
    for (let i = 0; i < detail.chapters.length; i++) {
      if (this.offlineChapterIds.indexOf(detail.chapters[i].id) < 0) {
        return false;
      }
    }
    return true;
  }

  /** 提交星级评分（1..5）并实时更新评分状态与人数 */
  submitRating(stars: number, loggedInOverride?: boolean): boolean {
    const detail: ComicDetail | null = this.detail;
    if (detail === null || detail.id === '') {
      return false;
    }
    const loggedIn: boolean = loggedInOverride !== undefined
      ? loggedInOverride : AuthManager.getInstance().isAuthenticated;
    if (!loggedIn) {
      this.ratingNotice = '请先登录后评分';
      return false;
    }
    const clamped: number = Math.max(1, Math.min(5, Math.round(stars)));
    const prevStars: number = this.userRatingStars;
    const prevCount: number = Math.max(detail.ratingCount, 0);
    const prevScore10: number = detail.rating >= 0 ? detail.rating : 0;
    const nextScore10: number = clamped * 2;
    if (prevStars === 0) {
      const nextCount: number = prevCount + 1;
      detail.rating = Number(((prevScore10 * prevCount + nextScore10) / nextCount).toFixed(1));
      detail.ratingCount = nextCount;
    } else if (prevCount > 0) {
      detail.rating = Number(
        Math.max(0, Math.min(10, (prevScore10 * prevCount - prevStars * 2 + nextScore10) / prevCount)).toFixed(1)
      );
    }
    this.userRatingStars = clamped;
    this.ratingNotice = `已评分 ${ComicDetailViewModel.ratingLabelForStars(clamped)}`;
    return true;
  }

  /** 可见评论数（过滤官方旧版升级公告后保持列表与数量一致） */
  visibleCommentCount(): number {
    const detail: ComicDetail | null = this.detail;
    if (detail === null) {
      return this.comments.length;
    }
    if (this.comments.length > 0) {
      return Math.max(detail.commentCount, this.comments.length);
    }
    return detail.comments.length;
  }

  /** 过滤官方旧版客户端升级公告 */
  static isOfficialUpgradeNotice(c: BookComment): boolean {
    if (c.isOfficial) {
      return true;
    }
    if (c.username.trim().includes('官方公告')) {
      return true;
    }
    const body: string = c.content;
    return body.includes('舊版本將會緩慢停止服務') ||
      body.includes('旧版本将会缓慢停止服务') ||
      body.includes('2.x 和 3.x 是圖標長得完全一樣') ||
      body.includes('2.x 和 3.x 是图标长得完全一樣') ||
      body.includes('2.x 和 3.x 是图标长得完全一样');
  }

  static filterComments(list: BookComment[]): BookComment[] {
    const out: BookComment[] = [];
    for (let i = 0; i < list.length; i++) {
      if (!ComicDetailViewModel.isOfficialUpgradeNotice(list[i])) {
        out.push(list[i]);
      }
    }
    return out;
  }

  static ratingLabelForStars(stars: number, locale: string = 'zh-CN'): string {
    if (locale === 'en-US') {
      if (stars === 1) {
        return '1★ Poor';
      }
      if (stars === 2) {
        return '2★ Fair';
      }
      if (stars === 3) {
        return '3★ Average';
      }
      if (stars === 4) {
        return '4★ Good';
      }
      if (stars === 5) {
        return '5★ Excellent';
      }
      return '';
    }
    if (locale === 'zh-TW') {
      if (stars === 1) {
        return '1星 較差';
      }
      if (stars === 2) {
        return '2星 一般';
      }
      if (stars === 3) {
        return '3星 還行';
      }
      if (stars === 4) {
        return '4星 推薦';
      }
      if (stars === 5) {
        return '5星 非常好';
      }
      return '';
    }
    if (stars === 1) {
      return '1星 较差';
    }
    if (stars === 2) {
      return '2星 一般';
    }
    if (stars === 3) {
      return '3星 还行';
    }
    if (stars === 4) {
      return '4星 推荐';
    }
    if (stars === 5) {
      return '5星 非常好';
    }
    return '点击星星评分';
  }

  static buildShareLink(comicId: string): string {
    return `https://noy.asia/comic/${comicId.trim()}`;
  }

  static buildShareText(title: string, comicId: string): string {
    const cleanTitle: string = title.trim();
    const link: string = ComicDetailViewModel.buildShareLink(comicId);
    return cleanTitle === '' ? link : `${cleanTitle} ${link}`;
  }

  private findChapter(chapterId: string): Chapter | null {
    const detail: ComicDetail | null = this.detail;
    if (detail === null) {
      return null;
    }
    const chapters: Chapter[] = detail.chapters;
    for (let i = 0; i < chapters.length; i++) {
      if (chapters[i].id === chapterId) {
        return chapters[i];
      }
    }
    return null;
  }

  /** 错误分类：认证失效 / 协议 / 网络 / 未知 */
  private static classify(e: Object): DetailErrorKind {
    if (e instanceof AuthRequiredError) {
      return DetailErrorKind.AUTH_REQUIRED;
    }
    if (e instanceof ProtocolError || (e instanceof HttpError && e.statusCode === -1)) {
      return DetailErrorKind.PROTOCOL;
    }
    if (e instanceof HttpError) {
      return DetailErrorKind.NETWORK;
    }
    return DetailErrorKind.UNKNOWN;
  }

  /** 可诊断错误文本：带异常名与 HTTP 状态码，便于定位而不泄露敏感数据 */
  private static describe(e: Object): string {
    if (e instanceof HttpError) {
      return `${e.name}(statusCode=${e.statusCode}): ${e.message}`;
    }
    const err: Error = e as Error;
    return `${err.name ?? 'Error'}: ${err.message ?? '未知错误'}`;
  }
}
