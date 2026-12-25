/**
 * StreamListViewModel.ets —— 流媒体列表 / 收藏列表视图模型（Phase 17B）
 *
 * 供「最新-动画」('list') 与「收藏-动画」('favorites') 复用。
 * 严格区分异常类型：
 * - StreamNoAccessError → needsStreamAccess = true，且绝不置 needsLogin；
 * - AuthRequiredError → needsLogin = true；
 * - 其它错误 → errorMessage。
 */
import { StreamItem } from '../model/HomeFeed';
import { StreamListResult } from '../model/StreamDetail';
import { StreamRepository } from '../api/StreamRepository';
import { AuthRequiredError, StreamNoAccessError } from '../api/ApiErrors';

export type StreamListMode = 'list' | 'favorites';

@ObservedV2
export class StreamListViewModel {
  @Trace items: StreamItem[] = [];
  @Trace total: number = 0;
  @Trace isLoading: boolean = false;
  @Trace isLoadingMore: boolean = false;
  @Trace isManualRefreshing: boolean = false;
  @Trace hasMore: boolean = false;
  @Trace errorMessage: string = '';
  @Trace needsLogin: boolean = false;
  @Trace needsStreamAccess: boolean = false;

  readonly mode: StreamListMode;
  private readonly repo: StreamRepository;
  private currentPage: number = 0;
  private loadedOnce: boolean = false;
  private requestGeneration: number = 0;

  constructor(mode: StreamListMode = 'list', repo?: StreamRepository) {
    this.mode = mode;
    this.repo = repo !== undefined ? repo : new StreamRepository();
  }

  /** 首次进入时按需加载第 1 页 */
  async ensureLoaded(): Promise<void> {
    if (this.loadedOnce || this.isLoading) {
      return;
    }
    await this.load(true);
  }

  /** 加载或刷新列表（reset = true 重置为第 1 页，false 追加下一页） */
  async load(reset: boolean): Promise<void> {
    if (reset) {
      if (this.isLoading) {
        return;
      }
    } else {
      if (this.isLoading || this.isLoadingMore || !this.hasMore ||
        this.needsLogin || this.needsStreamAccess) {
        return;
      }
    }

    const nextPage: number = reset ? 1 : this.currentPage + 1;
    const gen: number = ++this.requestGeneration;
    if (reset) {
      this.isLoading = true;
      this.errorMessage = '';
    } else {
      this.isLoadingMore = true;
    }

    try {
      const res: StreamListResult = this.mode === 'favorites'
        ? await this.repo.fetchStreamFavorites(nextPage)
        : await this.repo.fetchStreamList(nextPage);
      if (gen !== this.requestGeneration) {
        return;
      }
      this.needsLogin = false;
      this.needsStreamAccess = false;
      this.errorMessage = '';
      this.total = res.total;
      this.currentPage = res.page;
      this.hasMore = res.hasMore;
      this.loadedOnce = true;

      if (reset) {
        this.items = res.items.slice();
      } else {
        const merged: StreamItem[] = this.items.slice();
        const existingIds: Set<string> = new Set<string>();
        for (let i = 0; i < merged.length; i++) {
          existingIds.add(merged[i].id);
        }
        for (let i = 0; i < res.items.length; i++) {
          const item: StreamItem = res.items[i];
          if (!existingIds.has(item.id)) {
            existingIds.add(item.id);
            merged.push(item);
          }
        }
        this.items = merged;
      }
    } catch (e) {
      if (gen !== this.requestGeneration) {
        return;
      }
      if (e instanceof StreamNoAccessError) {
        this.needsStreamAccess = true;
        this.needsLogin = false;
        this.errorMessage = '';
        if (reset) {
          this.items = [];
          this.total = 0;
          this.hasMore = false;
        }
        this.loadedOnce = true;
      } else if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
        this.needsStreamAccess = false;
        this.errorMessage = '';
        if (reset) {
          this.items = [];
          this.total = 0;
          this.hasMore = false;
        }
        this.loadedOnce = true;
      } else {
        const msg: string = (e as Error).message;
        this.errorMessage = msg !== '' ? msg : '加载失败，请稍后重试';
      }
    } finally {
      if (gen === this.requestGeneration) {
        this.isLoading = false;
        this.isLoadingMore = false;
      }
    }
  }

  /** 触底加载更多 */
  async loadMore(): Promise<void> {
    await this.load(false);
  }

  /** 刷新（manual = true 时联动 Refresh 下拉指示器） */
  async refresh(manual: boolean = false): Promise<void> {
    if (manual) {
      this.isManualRefreshing = true;
    }
    try {
      await this.load(true);
    } finally {
      if (manual) {
        this.isManualRefreshing = false;
      }
    }
  }
}
