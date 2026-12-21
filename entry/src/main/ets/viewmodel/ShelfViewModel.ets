/**
 * ShelfViewModel.ets —— 收藏页视图模型（纯账号收藏，Phase 14-J2 + Phase 16A）
 *
 * 书架已收敛为纯「账号收藏」（离线阅读由 OfflineBooksPage / DownloadManager 承载）：
 *   - 支持分类筛选、分类 CRUD、批量移动/删除、追更检测；
 *   - 未登录时进入清晰的登录引导态，不读取或写入本地收藏表。
 * 本 VM 实例由 Index 持有并注入 ShelfComponent。
 */
import { Comic } from '../model/Comic';
import { FavoriteClass } from '../model/FavoriteClass';
import { BasicDataSource } from '../utils/BasicDataSource';
import { AccountFavoriteRepository } from '../api/AccountFavoriteRepository';
import {
  ChapterUpdateItem,
  FAVORITE_CLASS_ALL,
  FAVORITE_CLASS_DEFAULT,
  FAVORITE_DELETE_TYPE_BOOK
} from '../source/NoyAcgProtocol';
import { AuthRequiredError } from '../api/ApiErrors';
import { HttpError } from '../api/HttpManager';
import { AuthManager } from '../utils/AuthManager';
import { PageInfo } from '../model/PageInfo';
import { Logger } from '../utils/Logger';
import { comicDisplayFingerprint } from '../utils/StableLayout';
import { RatingSyncState } from '../utils/RatingSync';

const TAG: string = 'ShelfViewModel';

@ObservedV2
export class ShelfViewModel {
  // ==================== 账号收藏 ====================
  /** 账号收藏列表（按 Bid 去重，保留服务端顺序） */
  @Trace accountList: Comic[] = [];
  /** 账号收藏加载中 */
  @Trace accountLoading: boolean = false;
  /** 账号收藏错误信息 */
  @Trace accountError: string = '';
  /** 未登录/会话失效 */
  @Trace accountNeedsLogin: boolean = false;
  /** 已加载页码（0 = 未加载） */
  @Trace accountPage: number = 0;
  /** 是否还有下一页 */
  @Trace accountHasMore: boolean = false;
  /** 服务端账号收藏总条数（-1 = 未知，R1 数量校准） */
  @Trace accountTotalCount: number = -1;
  /** 是否已成功加载过（用于避免重复首屏请求） */
  @Trace accountLoaded: boolean = false;
  /** 账号收藏懒加载数据源 */
  readonly accountDataSource: BasicDataSource<Comic> = new BasicDataSource<Comic>();

  // ==================== 分类管理（Phase 16A） ====================
  /** 用户自定义收藏分类列表（不含内置「全部」「未分类」） */
  @Trace favoriteClasses: FavoriteClass[] = [];
  /** 当前选中的分类 ID：'all' | 'default' | 自定义分类 UUID */
  @Trace activeClassId: string = FAVORITE_CLASS_ALL;
  /** 分类列表加载中 */
  @Trace classLoading: boolean = false;
  /** 分类增删改在途（防抖） */
  @Trace classOperating: boolean = false;
  /** 分类操作反馈（错误或提示） */
  @Trace classNotice: string = '';

  // ==================== 批量管理（Phase 16A） ====================
  /** 是否处于批量多选模式 */
  @Trace isBatchMode: boolean = false;
  /** 当前已选中的漫画 Bid 列表 */
  @Trace selectedBids: string[] = [];
  /** 批量操作在途（防抖） */
  @Trace batchOperating: boolean = false;
  /** 批量操作反馈 */
  @Trace batchNotice: string = '';

  // ==================== 章节更新检测（Phase 16A） ====================
  /** 检测到有新章节更新的漫画 Bid 列表 */
  @Trace updatedBids: string[] = [];
  /** 是否正在检测章节更新 */
  @Trace checkingUpdates: boolean = false;
  /** 手动检查更新后的结果计数（-1 = 尚未手动触发或失败） */
  @Trace lastUpdateCount: number = -1;

  private accountRepo: AccountFavoriteRepository;
  private accountRequesting: boolean = false;
  /** 代际：刷新/切换账号/切换分类时作废旧请求 */
  private accountGeneration: number = 0;
  /** 内容分级变更判据（Phase 14-S）：只刷新当前数据源，不动本地收藏/下载 */
  private ratingSync: RatingSyncState = new RatingSyncState();

  /** 可注入账号收藏仓储（单元测试用；默认走生产接口） */
  constructor(repo?: AccountFavoriteRepository) {
    this.accountRepo = repo ?? new AccountFavoriteRepository();
  }

  /** 切回收藏 Tab 时刷新（强制重拉账号收藏） */
  onTabSelected(): void {
    this.refreshActive(true);
  }

  /** 按当前登录态刷新账号收藏；未登录时清理列表并展示登录引导态 */
  refreshActive(force: boolean = false): void {
    if (AuthManager.getInstance().isAuthenticated) {
      if (force || !this.accountLoaded) {
        this.loadFavoriteClasses();
        this.loadAccount(true);
      }
    } else {
      this.resetToLoginRequired();
    }
  }

  private resetToLoginRequired(): void {
    this.accountGeneration++;
    this.accountRequesting = false;
    this.accountLoading = false;
    this.accountNeedsLogin = true;
    this.accountError = '';
    this.accountList = [];
    this.accountDataSource.setDataStable([], (comic: Comic): string => comic.id, comicDisplayFingerprint);
    this.accountPage = 0;
    this.accountHasMore = false;
    this.accountTotalCount = -1;
    this.accountLoaded = false;
    this.favoriteClasses = [];
    this.updatedBids = [];
    this.lastUpdateCount = -1;
    if (this.isBatchMode) {
      this.exitBatchMode();
    }
  }

  // ==================== 账号收藏加载 ====================

  /**
   * 加载账号收藏。
   * @param refresh true = 从第 1 页重载（替换）；false = 追加下一页
   */
  async loadAccount(refresh: boolean): Promise<void> {
    if (this.accountRequesting && !refresh) {
      return;
    }
    if (!refresh && (!this.accountHasMore || !this.accountLoaded)) {
      return;
    }
    const nextPage: number = refresh ? 1 : this.accountPage + 1;
    const gen: number = refresh ? ++this.accountGeneration : this.accountGeneration;
    const targetClass: string = this.activeClassId;
    this.accountRequesting = true;
    this.accountLoading = true;
    this.accountError = '';
    this.accountNeedsLogin = false;
    try {
      const result: PageInfo<Comic> = await this.accountRepo.fetchPage(nextPage, targetClass);
      if (gen !== this.accountGeneration) {
        return; // 代际已变，丢弃旧响应
      }
      const base: Comic[] = refresh ? [] : this.accountList;
      const merged: Comic[] = ShelfViewModel.appendDeduped(base, result.list);
      this.accountList = merged;
      this.accountDataSource.setDataStable(merged, (comic: Comic): string => comic.id, comicDisplayFingerprint);
      this.accountPage = result.page;
      if (result.totalCount >= 0) {
        this.accountTotalCount = Math.max(result.totalCount, merged.length);
      } else if (refresh) {
        this.accountTotalCount = -1;
      }
      this.accountHasMore = result.hasMore &&
        (this.accountTotalCount < 0 || merged.length < this.accountTotalCount);
      this.accountLoaded = true;
      Logger.info(TAG, `账号收藏(class=${targetClass})第${result.page}页完成, 累计${merged.length}/${this.accountTotalCount}部, hasMore=${this.accountHasMore}`);
    } catch (e) {
      if (gen !== this.accountGeneration) {
        return;
      }
      if (e instanceof AuthRequiredError) {
        this.accountNeedsLogin = true;
        this.accountError = '登录后可查看账号收藏';
        this.accountList = [];
        this.accountDataSource.setDataStable([], (comic: Comic): string => comic.id, comicDisplayFingerprint);
        this.accountLoaded = false;
      } else {
        this.accountError = e instanceof HttpError ? e.message : '账号收藏加载失败，请稍后重试';
        Logger.warn(TAG, `账号收藏加载失败: ${(e as Error).message}`);
      }
    } finally {
      if (gen === this.accountGeneration) {
        this.accountRequesting = false;
        this.accountLoading = false;
      }
    }
  }

  /** 触底加载下一页账号收藏 */
  async loadMoreAccount(): Promise<void> {
    await this.loadAccount(false);
  }

  // ==================== 分类管理 ====================

  /** 加载用户自定义收藏分类 */
  async loadFavoriteClasses(): Promise<void> {
    if (this.classLoading) {
      return;
    }
    this.classLoading = true;
    try {
      const classes: FavoriteClass[] = await this.accountRepo.fetchClasses();
      this.favoriteClasses = classes;
      Logger.info(TAG, `收藏分类加载完成: ${classes.length} 个`);
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.accountNeedsLogin = true;
      } else {
        Logger.warn(TAG, `收藏分类加载失败: ${(e as Error).message}`);
      }
    } finally {
      this.classLoading = false;
    }
  }

  /** 切换当前展示的收藏分类 */
  async selectFavoriteClass(classId: string): Promise<void> {
    const normalized: string = classId.trim() === '' ? FAVORITE_CLASS_ALL : classId.trim();
    if (this.activeClassId === normalized && this.accountLoaded) {
      return;
    }
    this.activeClassId = normalized;
    if (this.isBatchMode) {
      this.exitBatchMode();
    }
    await this.loadAccount(true);
  }

  /** 新建收藏分类（成功后自动刷新分类列表） */
  async addFavoriteClass(name: string): Promise<boolean> {
    const trimmed: string = name.trim();
    if (trimmed === '' || this.classOperating) {
      return false;
    }
    this.classOperating = true;
    this.classNotice = '';
    try {
      await this.accountRepo.addClass(trimmed);
      await this.loadFavoriteClasses();
      return true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.accountNeedsLogin = true;
      }
      this.classNotice = (e as Error).message;
      Logger.warn(TAG, `新建收藏分类失败: ${this.classNotice}`);
      return false;
    } finally {
      this.classOperating = false;
    }
  }

  /** 重命名收藏分类（成功后自动刷新分类列表） */
  async renameFavoriteClass(classId: string, name: string): Promise<boolean> {
    const trimmedId: string = classId.trim();
    const trimmedName: string = name.trim();
    if (trimmedId === '' || trimmedName === '' || this.classOperating) {
      return false;
    }
    this.classOperating = true;
    this.classNotice = '';
    try {
      await this.accountRepo.editClass(trimmedId, trimmedName);
      await this.loadFavoriteClasses();
      return true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.accountNeedsLogin = true;
      }
      this.classNotice = (e as Error).message;
      Logger.warn(TAG, `重命名收藏分类失败: ${this.classNotice}`);
      return false;
    } finally {
      this.classOperating = false;
    }
  }

  /**
   * 删除收藏分类。
   * 成功后刷新分类列表；若当前选中的正是被删除的分类，自动切回「全部」并刷新列表。
   */
  async deleteFavoriteClass(classId: string): Promise<boolean> {
    const trimmedId: string = classId.trim();
    if (trimmedId === '' || this.classOperating) {
      return false;
    }
    this.classOperating = true;
    this.classNotice = '';
    try {
      await this.accountRepo.deleteClass(trimmedId);
      await this.loadFavoriteClasses();
      if (this.activeClassId === trimmedId) {
        this.activeClassId = FAVORITE_CLASS_ALL;
        await this.loadAccount(true);
      }
      return true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.accountNeedsLogin = true;
      }
      this.classNotice = (e as Error).message;
      Logger.warn(TAG, `删除收藏分类失败: ${this.classNotice}`);
      return false;
    } finally {
      this.classOperating = false;
    }
  }

  // ==================== 批量管理 ====================

  /** 进入批量选择模式 */
  enterBatchMode(): void {
    if (this.isBatchMode) {
      return;
    }
    this.isBatchMode = true;
    this.selectedBids = [];
    this.batchNotice = '';
  }

  /** 退出批量选择模式（清空选中态） */
  exitBatchMode(): void {
    this.isBatchMode = false;
    this.selectedBids = [];
    this.batchNotice = '';
  }

  /** 切换某本书的选中状态 */
  toggleSelectBid(bid: string): void {
    const trimmed: string = bid.trim();
    if (trimmed === '') {
      return;
    }
    const idx: number = this.selectedBids.indexOf(trimmed);
    if (idx >= 0) {
      this.selectedBids = this.selectedBids.filter((id: string): boolean => id !== trimmed);
    } else {
      this.selectedBids = this.selectedBids.concat([trimmed]);
    }
  }

  /** 判断某本书是否已被选中 */
  isBidSelected(bid: string): boolean {
    return this.selectedBids.indexOf(bid) >= 0;
  }

  /** 全选当前已加载的账号收藏 */
  selectAllCurrent(): void {
    const next: string[] = [];
    for (let i = 0; i < this.accountList.length; i++) {
      const id: string = this.accountList[i].id;
      if (id !== '' && next.indexOf(id) < 0) {
        next.push(id);
      }
    }
    this.selectedBids = next;
  }

  /** 清空当前选中 */
  clearSelection(): void {
    this.selectedBids = [];
  }

  /** 批量移动选中漫画到目标分类（防抖 + 失败回滚保持原列表与选中态） */
  async batchMoveToClass(targetClassId: string): Promise<boolean> {
    if (this.batchOperating || this.selectedBids.length === 0) {
      return false;
    }
    const normalizedTarget: string = targetClassId.trim() === ''
      ? FAVORITE_CLASS_DEFAULT : targetClassId.trim();
    const bids: string[] = this.selectedBids.slice();
    const previousList: Comic[] = this.accountList.slice();
    const previousTotal: number = this.accountTotalCount;
    const shouldRemoveFromView: boolean = this.activeClassId !== FAVORITE_CLASS_ALL &&
      normalizedTarget !== this.activeClassId;

    this.batchOperating = true;
    this.batchNotice = '';
    if (shouldRemoveFromView) {
      const next: Comic[] = this.accountList.filter((c: Comic): boolean => bids.indexOf(c.id) < 0);
      this.accountList = next;
      this.accountDataSource.setDataStable(next, (c: Comic): string => c.id, comicDisplayFingerprint);
      if (this.accountTotalCount >= 0) {
        this.accountTotalCount = Math.max(next.length, this.accountTotalCount - bids.length);
      }
    }
    try {
      await this.accountRepo.changeFavoriteClassBatch(bids, normalizedTarget);
      this.exitBatchMode();
      return true;
    } catch (e) {
      // 失败回滚
      if (shouldRemoveFromView) {
        this.accountList = previousList;
        this.accountDataSource.setDataStable(previousList, (c: Comic): string => c.id, comicDisplayFingerprint);
        this.accountTotalCount = previousTotal;
      }
      if (e instanceof AuthRequiredError) {
        this.accountNeedsLogin = true;
      }
      this.batchNotice = (e as Error).message;
      Logger.warn(TAG, `批量移动分类失败: ${this.batchNotice}`);
      return false;
    } finally {
      this.batchOperating = false;
    }
  }

  /** 批量删除选中收藏（防抖 + 乐观移除 + 失败回滚） */
  async batchDeleteSelected(): Promise<boolean> {
    if (this.batchOperating || this.selectedBids.length === 0) {
      return false;
    }
    const bids: string[] = this.selectedBids.slice();
    const previousList: Comic[] = this.accountList.slice();
    const previousTotal: number = this.accountTotalCount;

    this.batchOperating = true;
    this.batchNotice = '';
    const next: Comic[] = this.accountList.filter((c: Comic): boolean => bids.indexOf(c.id) < 0);
    this.accountList = next;
    this.accountDataSource.setDataStable(next, (c: Comic): string => c.id, comicDisplayFingerprint);
    if (this.accountTotalCount >= 0) {
      this.accountTotalCount = Math.max(next.length, this.accountTotalCount - bids.length);
    }
    try {
      await this.accountRepo.deleteFavoriteBatch(bids, FAVORITE_DELETE_TYPE_BOOK);
      this.updatedBids = this.updatedBids.filter((id: string): boolean => bids.indexOf(id) < 0);
      this.exitBatchMode();
      return true;
    } catch (e) {
      // 失败回滚到操作前列表与总数，保留选中态便于重试
      this.accountList = previousList;
      this.accountDataSource.setDataStable(previousList, (c: Comic): string => c.id, comicDisplayFingerprint);
      this.accountTotalCount = previousTotal;
      if (e instanceof AuthRequiredError) {
        this.accountNeedsLogin = true;
      }
      this.batchNotice = (e as Error).message;
      Logger.warn(TAG, `批量删除收藏失败: ${this.batchNotice}`);
      return false;
    } finally {
      this.batchOperating = false;
    }
  }

  // ==================== 追更检测 ====================

  /** 判断某部作品是否检测到新章节更新 */
  hasChapterUpdate(bid: string): boolean {
    return this.updatedBids.indexOf(bid) >= 0;
  }

  /**
   * 检测当前已加载账号收藏的章节更新。
   * 未登录或接口失败时静默降级，不影响正常浏览；返回有更新的作品数（失败返回 -1）。
   */
  async checkChapterUpdates(): Promise<number> {
    if (this.checkingUpdates || this.accountNeedsLogin || this.accountList.length === 0) {
      return -1;
    }
    const bids: string[] = this.accountList.map((c: Comic): string => c.id);
    this.checkingUpdates = true;
    try {
      const items: ChapterUpdateItem[] = await this.accountRepo.checkChapterUpdates(bids);
      const updated: string[] = [];
      for (let i = 0; i < items.length; i++) {
        if (items[i].hasUpdate && updated.indexOf(items[i].bid) < 0) {
          updated.push(items[i].bid);
        }
      }
      this.updatedBids = updated;
      this.lastUpdateCount = updated.length;
      Logger.info(TAG, `追更检测完成: ${updated.length} 部有新章节`);
      return updated.length;
    } catch (e) {
      // 未登录或接口异常均静默降级
      if (e instanceof AuthRequiredError) {
        Logger.debug(TAG, '追更检测跳过: 未登录或会话失效');
      } else {
        Logger.warn(TAG, `追更检测失败（已静默降级）: ${(e as Error).message}`);
      }
      this.lastUpdateCount = -1;
      return -1;
    } finally {
      this.checkingUpdates = false;
    }
  }

  // ==================== 分级与刷新 ====================

  /**
   * 分级变化广播的即时入口（Phase 14-T）：
   * 只刷新「当前数据源」，不触碰本地收藏、下载与阅读历史。
   */
  refreshForRating(): void {
    this.ratingSync.markCurrent();
    this.refreshActiveSource();
  }

  reloadIfRatingChanged(): boolean {
    if (!this.ratingSync.takeChange()) {
      return false;
    }
    this.refreshActiveSource();
    return true;
  }

  async refreshActiveSource(): Promise<void> {
    if (!AuthManager.getInstance().isAuthenticated) {
      this.resetToLoginRequired();
      return;
    }
    await Promise.all([this.loadFavoriteClasses(), this.loadAccount(true)]);
  }

  /** 当前展示列表（已收敛为账号收藏） */
  currentList(): Comic[] {
    return this.accountList;
  }

  /** R1 校准后的账号收藏展示总数（优先服务端 totalCount，未知时退回已加载去重数） */
  accountDisplayCount(): number {
    if (this.accountTotalCount >= 0) {
      return Math.max(this.accountTotalCount, this.accountList.length);
    }
    return this.accountList.length;
  }

  /** R1：详情页切换收藏后同步校准本地缓存的账号收藏列表与总数 */
  reconcileFavoriteChange(comic: Comic, isFavorited: boolean): void {
    if (comic.id === '') {
      return;
    }
    const existingIdx: number = this.accountList.findIndex((c: Comic): boolean => c.id === comic.id);
    if (isFavorited) {
      if (existingIdx < 0) {
        const next: Comic[] = [comic].concat(this.accountList);
        this.accountList = next;
        this.accountDataSource.setDataStable(next, (c: Comic): string => c.id, comicDisplayFingerprint);
        if (this.accountTotalCount >= 0) {
          this.accountTotalCount = Math.max(this.accountTotalCount + 1, next.length);
        }
      }
    } else if (existingIdx >= 0) {
      const next: Comic[] = this.accountList.filter((c: Comic): boolean => c.id !== comic.id);
      this.accountList = next;
      this.accountDataSource.setDataStable(next, (c: Comic): string => c.id, comicDisplayFingerprint);
      if (this.accountTotalCount > 0) {
        this.accountTotalCount = Math.max(next.length, this.accountTotalCount - 1);
      }
    }
  }

  /** 当前是否加载中（已收敛为账号收藏） */
  currentLoading(): boolean {
    return this.accountLoading;
  }

  /** 按 Bid 去重追加（保留 base 顺序 + 新条目按服务端顺序；空 id 跳过） */
  private static appendDeduped(base: Comic[], incoming: Comic[]): Comic[] {
    const result: Comic[] = base.slice();
    const seen: string[] = [];
    for (let i = 0; i < result.length; i++) {
      seen.push(result[i].id);
    }
    for (let i = 0; i < incoming.length; i++) {
      const comic: Comic = incoming[i];
      if (comic.id === '' || seen.indexOf(comic.id) >= 0) {
        continue;
      }
      seen.push(comic.id);
      result.push(comic);
    }
    return result;
  }
}
