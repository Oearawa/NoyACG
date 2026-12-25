/**
 * StreamRepository.ets —— 流媒体业务数据访问层（Phase 17A）
 *
 * 分层与依赖注入风格与 UserRepository / ReadingSyncRepository 一致：
 * - 允许单测注入 mock HTTP 执行器与会话失效通知回调；
 * - 业务 API 统一走 HttpManager（自动携带 NOY_SESSION 与 allow-adult）；
 * - 媒体 CDN 播放直链严禁携带 Cookie（由 NoyAcgProtocol.buildStreamPlayUrl 保证）；
 * - 权限闭环：StreamNoAccessError 原样向上抛出，绝不触发会话失效或登出广播。
 */
import { HttpManager } from './HttpManager';
import {
  ProtocolError,
  SessionExpiredNotifier,
  StreamNoAccessError,
  notifyIfSessionExpired
} from './ApiErrors';
import { AuthManager } from '../utils/AuthManager';
import { StreamDetail, StreamListResult } from '../model/StreamDetail';
import {
  RawStreamFavoritesEnvelope,
  RawStreamHashEnvelope,
  RawStreamInfoEnvelope,
  RawStreamListEnvelope,
  RawStreamStatusEnvelope,
  buildStreamFavoritesForm,
  buildStreamHashForm,
  buildStreamInfoForm,
  buildStreamListForm,
  buildStreamToggleFavForm,
  parseStreamFavorites,
  parseStreamHash,
  parseStreamInfo,
  parseStreamList,
  parseStreamToggleFav
} from '../source/NoyAcgProtocol';

export const PATH_STREAM_LIST: string = '/api/v3/stream_list';
export const PATH_STREAM_INFO: string = '/api/v3/stream_info';
export const PATH_STREAM_HASH: string = '/api/v3/get_stream_hash';
export const PATH_STREAM_TOGGLE_FAV: string = '/api/v3/stream_toggle_fav';
export const PATH_STREAM_FAVORITES: string = '/api/v4/favorites/stream/get';

/** 可注入的表单 POST 执行器，便于单测脱离网络验证 5 个端点与异常分支 */
export interface StreamHttpExecutor {
  postFormEncoded(path: string, encodedForm: string): Promise<Object>;
}

class DefaultStreamHttpExecutor implements StreamHttpExecutor {
  private readonly http: HttpManager = HttpManager.getInstance();

  async postFormEncoded(path: string, encodedForm: string): Promise<Object> {
    return await this.http.postFormEncoded<Object>(path, encodedForm);
  }
}

export class StreamRepository {
  private readonly executor: StreamHttpExecutor;
  private readonly sessionNotifier: SessionExpiredNotifier;

  constructor(executor?: StreamHttpExecutor, sessionNotifier?: SessionExpiredNotifier) {
    this.executor = executor !== undefined ? executor : new DefaultStreamHttpExecutor();
    this.sessionNotifier = sessionNotifier !== undefined
      ? sessionNotifier
      : () => {
        AuthManager.getInstance().notifySessionExpired();
      };
  }

  /**
   * 统一错误处理：
   * - StreamNoAccessError 原样抛出，严禁触发会话失效回调；
   * - 仅当为 AuthRequiredError（HTTP 200 + status=login）时广播会话失效。
   */
  private handleError(e: Object): Error {
    if (e instanceof StreamNoAccessError) {
      return e;
    }
    notifyIfSessionExpired(e, this.sessionNotifier);
    return e as Error;
  }

  /** 拉取流媒体列表（POST /api/v3/stream_list） */
  async fetchStreamList(page: number): Promise<StreamListResult> {
    const form: string = buildStreamListForm(page);
    try {
      const resp: Object = await this.executor.postFormEncoded(PATH_STREAM_LIST, form);
      return parseStreamList(resp as RawStreamListEnvelope, page);
    } catch (e) {
      throw this.handleError(e as Object);
    }
  }

  /** 拉取流媒体详情与剧集列表（POST /api/v3/stream_info） */
  async fetchStreamInfo(sid: string, version?: number): Promise<StreamDetail> {
    const trimmedSid: string = sid.trim();
    if (trimmedSid === '') {
      throw new ProtocolError('流媒体详情缺少 sid');
    }
    const form: string = buildStreamInfoForm(trimmedSid, version);
    try {
      const resp: Object = await this.executor.postFormEncoded(PATH_STREAM_INFO, form);
      return parseStreamInfo(resp as RawStreamInfoEnvelope);
    } catch (e) {
      throw this.handleError(e as Object);
    }
  }

  /** 获取流媒体 hash（POST /api/v3/get_stream_hash，兼容旧版能力） */
  async fetchStreamHash(sid: string, page: number): Promise<string> {
    const trimmedSid: string = sid.trim();
    if (trimmedSid === '') {
      throw new ProtocolError('获取流媒体 hash 缺少 sid');
    }
    const form: string = buildStreamHashForm(trimmedSid, page);
    try {
      const resp: Object = await this.executor.postFormEncoded(PATH_STREAM_HASH, form);
      return parseStreamHash(resp as RawStreamHashEnvelope);
    } catch (e) {
      throw this.handleError(e as Object);
    }
  }

  /** 切换流媒体收藏状态（POST /api/v3/stream_toggle_fav） */
  async toggleStreamFavorite(sid: string): Promise<boolean> {
    const trimmedSid: string = sid.trim();
    if (trimmedSid === '') {
      throw new ProtocolError('切换流媒体收藏缺少 sid');
    }
    const form: string = buildStreamToggleFavForm(trimmedSid);
    try {
      const resp: Object = await this.executor.postFormEncoded(PATH_STREAM_TOGGLE_FAV, form);
      return parseStreamToggleFav(resp as RawStreamStatusEnvelope);
    } catch (e) {
      throw this.handleError(e as Object);
    }
  }

  /** 拉取流媒体收藏列表（POST /api/v4/favorites/stream/get） */
  async fetchStreamFavorites(page: number): Promise<StreamListResult> {
    const form: string = buildStreamFavoritesForm(page);
    try {
      const resp: Object = await this.executor.postFormEncoded(PATH_STREAM_FAVORITES, form);
      return parseStreamFavorites(resp as RawStreamFavoritesEnvelope, page);
    } catch (e) {
      throw this.handleError(e as Object);
    }
  }
}
