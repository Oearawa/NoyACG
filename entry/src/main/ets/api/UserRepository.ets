/**
 * UserRepository.ets —— 用户资料 / 徽章 / 消息的数据访问层（Phase 14-J1）
 *
 * 遵循既有分层：本层只负责「发请求 + 交给协议层解析」，
 * 不直接操作 Cookie（由 HttpManager 的会话统一管理），不持有 UI 状态。
 *
 * 接口（NoyAcg 首方）：
 *   POST /api/v3/userinfo   （无 body）      → { status, userinfo }
 *   POST /api/badge         （无 body）      → { status, data[], show[] }
 *   POST /api/v4/msg/count  （无 body）      → { status, count{...} }
 *   POST /api/v3/get_msg    page&type&v=3    → { status, reply|community_reply|sysmsg }
 *
 * allow-adult 内容分级由 HttpManager 按全局策略自动注入，本层不重复传参。
 */
import { rcp } from '@kit.RemoteCommunicationKit';
import { HttpError, HttpManager } from './HttpManager';
import { ProtocolError, notifyIfSessionExpired } from './ApiErrors';
import { AuthManager } from '../utils/AuthManager';
import { UserInfo } from '../model/UserInfo';
import { MessageCount } from '../model/Message';
import { PageInfo } from '../model/PageInfo';
import {
  BadgeResult,
  MessagePageResult,
  NOY_BUCKET_ORIGIN,
  PointRecordItem,
  PushNoticeItem,
  RawBadgeEnvelope,
  RawBadgeToggleEnvelope,
  RawBucketTokenEnvelope,
  RawBucketUploadEnvelope,
  RawMessageCountEnvelope,
  RawMessageEnvelope,
  RawPointRecordEnvelope,
  RawPushEnvelope,
  RawPushReadEnvelope,
  RawSignInEnvelope,
  RawSignInRecordEnvelope,
  RawStoreBuyEnvelope,
  RawStoreListEnvelope,
  RawUserProfileEnvelope,
  SignInRecordResult,
  SignInResult,
  StoreBuyStatus,
  StoreListResult,
  buildBadgeToggleForm,
  buildBucketUploadHeaders,
  buildPointRecordForm,
  buildPushReadForm,
  buildStoreBuyForm,
  buildStoreListForm,
  parseBadgeToggle,
  parseBadges,
  parseBucketToken,
  parseBucketUpload,
  parseMessageCount,
  parseMessageList,
  parsePointRecords,
  parsePushList,
  parsePushRead,
  parseSignInRecord,
  parseSignInResult,
  parseStoreBuy,
  parseStoreList,
  parseUserInfo
} from '../source/NoyAcgProtocol';

const PATH_USER_INFO: string = '/api/v3/userinfo';
const PATH_BADGE: string = '/api/badge';
const PATH_SET_BADGE_SHOW: string = '/api/v3/set_badge_show';
const PATH_MSG_COUNT: string = '/api/v4/msg/count';
const PATH_GET_MSG: string = '/api/v3/get_msg';
const PATH_SIGNIN_RECORD: string = '/api/v4/signin/record';
const PATH_SIGNIN: string = '/api/v4/signin/sign';
const PATH_PUSH_LIST: string = '/api/v4/push';
const PATH_PUSH_UNREAD: string = '/api/v4/push/unread';
const PATH_PUSH_READ: string = '/api/v4/push/set/read';
const PATH_POINT_RECORD: string = '/api/v3/point_record';
const PATH_STORE_LIST: string = '/api/v3/store_list';
const PATH_BUY_STORE: string = '/api/v3/buy_store';
const PATH_BUCKET_TOKEN: string = '/api/get_image_bucket_token';
const PATH_UPLOAD_AVATAR: string = '/api/upload_avatar';
const PATH_UPLOAD_BG: string = '/api/upload_bg';

export class UserRepository {
  private http: HttpManager = HttpManager.getInstance();

  private reportAuthFailure(e: Object): void {
    notifyIfSessionExpired(e, () => {
      AuthManager.getInstance().notifySessionExpired();
    });
  }

  /** 拉取用户资料（未登录 → 协议层抛 AuthRequiredError） */
  async fetchUserInfo(): Promise<UserInfo> {
    const resp: RawUserProfileEnvelope =
      await this.http.postForm<RawUserProfileEnvelope>(PATH_USER_INFO, {});
    return parseUserInfo(resp);
  }

  /** 拉取徽章（全部 + 已佩戴） */
  async fetchBadges(): Promise<BadgeResult> {
    const resp: RawBadgeEnvelope =
      await this.http.postForm<RawBadgeEnvelope>(PATH_BADGE, {});
    return parseBadges(resp);
  }

  /** 拉取未读消息计数 */
  async fetchMessageCount(): Promise<MessageCount> {
    const resp: RawMessageCountEnvelope =
      await this.http.postForm<RawMessageCountEnvelope>(PATH_MSG_COUNT, {});
    return parseMessageCount(resp);
  }

  /** 拉取某类消息分页（kind: reply / community_reply / sysmsg） */
  async fetchMessages(kind: string, page: number): Promise<MessagePageResult> {
    const form: Record<string, string> = { 'page': String(page), 'type': kind, 'v': '3' };
    const resp: RawMessageEnvelope =
      await this.http.postForm<RawMessageEnvelope>(PATH_GET_MSG, form);
    return parseMessageList(resp, kind);
  }

  /** 查询今日签到记录（POST /api/v4/signin/record，空表单） */
  async fetchSignInRecord(): Promise<SignInRecordResult> {
    const resp: RawSignInRecordEnvelope =
      await this.http.postForm<RawSignInRecordEnvelope>(PATH_SIGNIN_RECORD, {});
    return parseSignInRecord(resp);
  }

  /** 执行每日签到（POST /api/v4/signin/sign，空表单） */
  async signIn(): Promise<SignInResult> {
    const resp: RawSignInEnvelope =
      await this.http.postForm<RawSignInEnvelope>(PATH_SIGNIN, {});
    return parseSignInResult(resp);
  }

  /** 拉取追更推送列表（GET /api/v4/push） */
  async fetchPushList(): Promise<PushNoticeItem[]> {
    const resp: RawPushEnvelope =
      await this.http.get<RawPushEnvelope>(PATH_PUSH_LIST);
    try {
      return parsePushList(resp, false);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }
  }

  /** 拉取未读追更推送（GET /api/v4/push/unread） */
  async fetchUnreadPush(): Promise<PushNoticeItem[]> {
    const resp: RawPushEnvelope =
      await this.http.get<RawPushEnvelope>(PATH_PUSH_UNREAD);
    try {
      return parsePushList(resp, true);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }
  }

  /** 标记某部作品的推送已读（POST /api/v4/push/set/read，form: comic_id） */
  async markPushRead(comicId: string): Promise<void> {
    const form: Record<string, string> = buildPushReadForm(comicId);
    const resp: RawPushReadEnvelope =
      await this.http.postForm<RawPushReadEnvelope>(PATH_PUSH_READ, form);
    try {
      parsePushRead(resp);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }
  }

  /** 切换徽章佩戴状态（POST /api/v3/set_badge_show，form: id） */
  async toggleBadgeShow(badgeId: string): Promise<void> {
    const trimmed: string = badgeId.trim();
    if (trimmed === '') {
      throw new ProtocolError('徽章 ID 不能为空');
    }
    const form: Record<string, string> = buildBadgeToggleForm(trimmed);
    const resp: RawBadgeToggleEnvelope =
      await this.http.postForm<RawBadgeToggleEnvelope>(PATH_SET_BADGE_SHOW, form);
    try {
      parseBadgeToggle(resp);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }
  }

  /** 拉取积分流水（POST /api/v3/point_record，form: page，40 条/页） */
  async fetchPointRecords(page: number): Promise<PageInfo<PointRecordItem>> {
    const form: Record<string, string> = buildPointRecordForm(page);
    const resp: RawPointRecordEnvelope =
      await this.http.postForm<RawPointRecordEnvelope>(PATH_POINT_RECORD, form);
    try {
      return parsePointRecords(resp);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }
  }

  /** 拉取积分商店商品列表（POST /api/v3/store_list，form: page） */
  async fetchStoreList(page: number = 1): Promise<StoreListResult> {
    const form: Record<string, string> = buildStoreListForm(page);
    const resp: RawStoreListEnvelope =
      await this.http.postForm<RawStoreListEnvelope>(PATH_STORE_LIST, form);
    try {
      return parseStoreList(resp, page);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }
  }

  /** 兑换积分商店商品（POST /api/v3/buy_store，form: id；不可逆写操作，不重试） */
  async buyStoreItem(productId: string): Promise<StoreBuyStatus> {
    const trimmed: string = productId.trim();
    if (trimmed === '') {
      throw new ProtocolError('商品 ID 不能为空');
    }
    const form: Record<string, string> = buildStoreBuyForm(trimmed);
    const resp: RawStoreBuyEnvelope =
      await this.http.postForm<RawStoreBuyEnvelope>(PATH_BUY_STORE, form);
    try {
      return parseStoreBuy(resp);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }
  }

  /**
   * 上传并设置用户头像（独立 rcp.Session，不绑定 CookieRepository，严禁发送 NOY_SESSION）。
   */
  async uploadAvatar(filePath: string, contentType: string = 'image/webp'): Promise<void> {
    await this.uploadBucketAsset(PATH_UPLOAD_AVATAR, filePath, contentType);
  }

  /**
   * 上传并设置主页背景图（独立 rcp.Session，不绑定 CookieRepository，严禁发送 NOY_SESSION）。
   */
  async uploadBackground(filePath: string, contentType: string = 'image/webp'): Promise<void> {
    await this.uploadBucketAsset(PATH_UPLOAD_BG, filePath, contentType);
  }

  /** 通用图床装扮上传：先经主站换取一次性 token，再使用独立无 Cookie 会话提交 multipart */
  private async uploadBucketAsset(path: string, filePath: string, contentType: string): Promise<void> {
    const tokenResp: RawBucketTokenEnvelope =
      await this.http.postForm<RawBucketTokenEnvelope>(PATH_BUCKET_TOKEN, {});
    let token: string;
    try {
      token = parseBucketToken(tokenResp);
    } catch (e) {
      this.reportAuthFailure(e);
      throw e as Error;
    }

    const uploadUrl: string = `${NOY_BUCKET_ORIGIN}${path}`;
    const session: rcp.Session = rcp.createSession();
    try {
      const multipart: rcp.MultipartForm = new rcp.MultipartForm({
        'token': token,
        'file': {
          contentOrPath: filePath,
          contentType: contentType
        }
      });
      // 严禁携带 cookie / NOY_SESSION
      const req: rcp.Request = new rcp.Request(
        uploadUrl, 'POST', buildBucketUploadHeaders(), multipart);
      const resp: rcp.Response = await session.fetch(req);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw new HttpError(resp.statusCode, `图床上传 HTTP ${resp.statusCode}`, 'http');
      }
      const bodyText: string = resp.toString() ?? '';
      let parsed: RawBucketUploadEnvelope;
      try {
        parsed = JSON.parse(bodyText) as RawBucketUploadEnvelope;
      } catch (_e) {
        throw new ProtocolError('图床上传响应不是合法 JSON');
      }
      parseBucketUpload(parsed);
    } finally {
      session.close();
    }
  }
}
