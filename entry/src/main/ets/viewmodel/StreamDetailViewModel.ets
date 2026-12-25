/**
 * StreamDetailViewModel.ets —— 动画详情与选集视图模型（Phase 17B）
 *
 * 职责：
 * - 加载流媒体详情（自动通过 normalizeStreamSid 归一化负号搜索 ID）；
 * - 严格分流 StreamNoAccessError / AuthRequiredError / 普通错误；
 * - 乐观切换收藏状态并在失败时完整回滚。
 */
import { StreamDetail } from '../model/StreamDetail';
import { normalizeStreamSid } from '../model/NavParams';
import { StreamRepository } from '../api/StreamRepository';
import { AuthRequiredError, StreamNoAccessError } from '../api/ApiErrors';

@ObservedV2
export class StreamDetailViewModel {
  @Trace detail: StreamDetail | null = null;
  @Trace isLoading: boolean = false;
  @Trace isTogglingFavorite: boolean = false;
  @Trace needsLogin: boolean = false;
  @Trace needsStreamAccess: boolean = false;
  @Trace errorMessage: string = '';

  private readonly repo: StreamRepository;
  private requestGeneration: number = 0;

  constructor(repo?: StreamRepository) {
    this.repo = repo !== undefined ? repo : new StreamRepository();
  }

  /** 加载动画详情与剧集列表 */
  async load(sid: string, version?: number): Promise<void> {
    const cleanSid: string = normalizeStreamSid(sid);
    if (cleanSid === '') {
      this.detail = null;
      this.isLoading = false;
      this.needsLogin = false;
      this.needsStreamAccess = false;
      this.errorMessage = '无效的动画 ID';
      return;
    }

    const gen: number = ++this.requestGeneration;
    this.isLoading = true;
    this.errorMessage = '';
    this.needsLogin = false;
    this.needsStreamAccess = false;

    try {
      const info: StreamDetail = await this.repo.fetchStreamInfo(cleanSid, version);
      if (gen !== this.requestGeneration) {
        return;
      }
      this.detail = info;
      this.needsLogin = false;
      this.needsStreamAccess = false;
      this.errorMessage = '';
    } catch (e) {
      if (gen !== this.requestGeneration) {
        return;
      }
      if (e instanceof StreamNoAccessError) {
        this.needsStreamAccess = true;
        this.needsLogin = false;
        this.errorMessage = '';
      } else if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
        this.needsStreamAccess = false;
        this.errorMessage = '';
      } else {
        const msg: string = (e as Error).message;
        this.errorMessage = msg !== '' ? msg : '加载动画详情失败';
      }
    } finally {
      if (gen === this.requestGeneration) {
        this.isLoading = false;
      }
    }
  }

  /** 乐观切换动画收藏状态，失败时完整回滚 */
  async toggleFavorite(): Promise<boolean> {
    const current: StreamDetail | null = this.detail;
    if (current === null || this.isTogglingFavorite) {
      return false;
    }

    const prevFavorited: boolean = current.favorited;
    const prevFavorites: number = current.favorites;
    const nextFavorited: boolean = !prevFavorited;
    const delta: number = nextFavorited ? 1 : -1;

    current.favorited = nextFavorited;
    current.favorites = Math.max(0, prevFavorites + delta);
    this.isTogglingFavorite = true;

    try {
      const ok: boolean = await this.repo.toggleStreamFavorite(current.id);
      if (!ok) {
        current.favorited = prevFavorited;
        current.favorites = prevFavorites;
        return false;
      }
      return true;
    } catch (e) {
      current.favorited = prevFavorited;
      current.favorites = prevFavorites;
      if (e instanceof StreamNoAccessError) {
        this.needsStreamAccess = true;
        this.needsLogin = false;
      } else if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
        this.needsStreamAccess = false;
      } else {
        const msg: string = (e as Error).message;
        this.errorMessage = msg !== '' ? msg : '收藏操作失败';
      }
      return false;
    } finally {
      this.isTogglingFavorite = false;
    }
  }
}
