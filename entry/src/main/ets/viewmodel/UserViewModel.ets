/**
 * UserViewModel.ets —— 用户资料 / 徽章 / 未读 的视图模型（Phase 14-J1）
 *
 * 职责：协调 UserRepository 拉取资料 → 获得徽章图床 origin 后重解析头像/背景 →
 * 拉取未读计数；统一把「未登录」翻译为 needsLogin，把其它失败翻译为 errorMessage。
 *
 * 约束：
 * - 不展示 Integral（积分）—— 本阶段未确认真实积分能力；
 * - 徽章只取 data + show（不读 userinfo.Badge）；
 * - 单次 load 内串行请求，失败可降级（徽章/未读失败不阻断资料展示）。
 */
import { UserInfo, UserBadge } from '../model/UserInfo';
import { MessageCount } from '../model/Message';
import { UserRepository } from '../api/UserRepository';
import { AuthRequiredError } from '../api/ApiErrors';
import { HttpError } from '../api/HttpManager';
import { LocalizationManager } from '../utils/LocalizationManager';
import {
  PushNoticeItem,
  SignInRecordResult,
  SignInResult,
  badgeImageOrigin,
  rebaseUserAssets
} from '../source/NoyAcgProtocol';
import { Logger } from '../utils/Logger';
import { PreferenceManager, localDateKey } from '../utils/PreferenceManager';

const TAG: string = 'UserViewModel';

@ObservedV2
export class UserViewModel {
  /** 用户资料（null = 未加载/未登录） */
  @Trace userInfo: UserInfo | null = null;
  /** 已佩戴徽章（按 show 顺序） */
  @Trace badges: UserBadge[] = [];
  /** 全部可用徽章（暂存，便于后续扩展；本阶段 UI 只用 badges） */
  @Trace allBadges: UserBadge[] = [];
  /** 未读消息计数 */
  @Trace unread: MessageCount = new MessageCount();
  /** 未读追更推送计数（Phase 16C） */
  @Trace unreadPushCount: number = 0;
  /** 加载中 */
  @Trace loading: boolean = false;
  /** 错误信息（空 = 无） */
  @Trace errorMessage: string = '';
  /** 未登录/会话失效 */
  @Trace needsLogin: boolean = false;
  /** 今日是否已签到 */
  @Trace signedInToday: boolean = false;
  /** 正在执行签到请求（防连点） */
  @Trace signingIn: boolean = false;
  /** 连续签到天数 */
  @Trace signInContinuous: number = 0;
  /** 最近一次签到反馈提示文案 */
  @Trace signInToast: string = '';
  /** 正在切换徽章佩戴状态（防抖） */
  @Trace badgeToggling: boolean = false;
  /** 正在上传头像或背景图（防抖） */
  @Trace uploadingAsset: boolean = false;
  /** 装扮/徽章操作反馈 */
  @Trace assetNotice: string = '';

  private repo: UserRepository;
  private disposed: boolean = false;

  constructor(repo?: UserRepository) {
    this.repo = repo ?? new UserRepository();
  }

  /** 未读总数（驱动消息中心角标：合并消息计数与未读推送数） */
  get unreadTotal(): number {
    return this.unread.all + this.unreadPushCount;
  }

  /**
   * 加载用户资料（串行：资料 → 徽章 → 未读）。
   * @param force true = 强制重拉（打开抽屉时可按需调用）
   */
  async load(force: boolean = false): Promise<void> {
    if (this.loading) {
      return;
    }
    if (!force && this.userInfo !== null && !this.needsLogin) {
      return; // 已有数据且非强制，不重复请求
    }
    this.loading = true;
    this.errorMessage = '';
    this.needsLogin = false;
    try {
      const user: UserInfo = await this.repo.fetchUserInfo();

      // 徽章：拿到图床 origin 后重解析头像/背景；失败不阻断资料展示
      try {
        const badgeResult = await this.repo.fetchBadges();
        this.allBadges = badgeResult.all;
        this.badges = badgeResult.shown;
        const origin: string = badgeImageOrigin(badgeResult.all);
        if (origin !== '') {
          rebaseUserAssets(user, origin);
        }
      } catch (e) {
        if (e instanceof AuthRequiredError) {
          throw e;
        }
        Logger.warn(TAG, `徽章加载失败(忽略): ${(e as Error).message}`);
      }

      // 未读计数与未读推送：失败各自静默降级不阻断资料展示
      try {
        this.unread = await this.repo.fetchMessageCount();
      } catch (e) {
        if (e instanceof AuthRequiredError) {
          throw e;
        }
        Logger.warn(TAG, `未读计数加载失败(忽略): ${(e as Error).message}`);
      }
      try {
        const unreadPush: PushNoticeItem[] = await this.repo.fetchUnreadPush();
        this.unreadPushCount = unreadPush.length;
      } catch (e) {
        if (e instanceof AuthRequiredError) {
          throw e;
        }
        Logger.debug(TAG, `未读推送加载失败(静默降级): ${(e as Error).message}`);
      }

      // 同步本地与服务端今日签到状态（失败不阻断资料展示）
      const prefs: PreferenceManager = PreferenceManager.getInstance();
      this.signedInToday = prefs.isSignedInTodaySync(user.uid);
      try {
        const record: SignInRecordResult = await this.repo.fetchSignInRecord();
        if (record.continuous > 0) {
          this.signInContinuous = record.continuous;
        }
        if (record.today) {
          this.signedInToday = true;
          await prefs.markSignedInToday(user.uid);
        }
      } catch (e) {
        if (e instanceof AuthRequiredError) {
          throw e;
        }
        Logger.warn(TAG, `签到记录查询失败(忽略): ${(e as Error).message}`);
      }

      if (this.disposed) {
        return;
      }
      this.userInfo = user;
    } catch (e) {
      if (this.disposed) {
        return;
      }
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
        this.clearData();
      } else {
        this.errorMessage = e instanceof HttpError ? e.message : '用户资料加载失败';
      }
    } finally {
      this.loading = false;
    }
  }

  /** 仅刷新未读计数（打开抽屉/进入消息页时调用，不高频轮询） */
  async refreshUnread(): Promise<void> {
    try {
      const count: MessageCount = await this.repo.fetchMessageCount();
      if (!this.disposed) {
        this.unread = count;
      }
    } catch (e) {
      // 未读刷新失败静默：不打断抽屉其它内容
      Logger.debug(TAG, `未读计数刷新失败: ${(e as Error).message}`);
    }
    try {
      const unreadPush: PushNoticeItem[] = await this.repo.fetchUnreadPush();
      if (!this.disposed) {
        this.unreadPushCount = unreadPush.length;
      }
    } catch (e) {
      // 未读推送刷新失败静默降级，不影响原有消息计数
      Logger.debug(TAG, `未读推送刷新失败(忽略): ${(e as Error).message}`);
    }
  }

  /**
   * 执行每日签到：幂等防连点，成功后按 UID + YYYY-MM-DD 持久化并刷新用户资料。
   */
  async performSignIn(uidOverride?: string, dateOverride?: string): Promise<boolean> {
    const uid: string = (uidOverride ?? this.userInfo?.uid ?? '').trim();
    const dateKey: string = dateOverride ?? localDateKey();
    const prefs: PreferenceManager = PreferenceManager.getInstance();
    if (this.signingIn || this.signedInToday || (uid !== '' && prefs.isSignedInTodaySync(uid, dateKey))) {
      this.signedInToday = true;
      return false;
    }
    this.signingIn = true;
    this.signInToast = '';
    try {
      const res: SignInResult = await this.repo.signIn();
      this.signedInToday = true;
      if (res.continuous > 0) {
        this.signInContinuous = res.continuous;
      }
      if (uid !== '') {
        await prefs.markSignedInToday(uid, dateKey);
      }
      this.signInToast = res.message;
      if (res.status === 'SIGNED') {
        try {
          const updated: UserInfo = await this.repo.fetchUserInfo();
          const origin: string = badgeImageOrigin(this.allBadges);
          if (origin !== '') {
            rebaseUserAssets(updated, origin);
          }
          if (!this.disposed) {
            this.userInfo = updated;
          }
        } catch (_e) {
          // 资料刷新失败不影响已完成的签到结果
        }
      }
      return true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
        this.signInToast = LocalizationManager.getInstance().getString(
          $r('app.string.checkin_session_expired'),
          '登录已过期，请重新登录'
        );
      } else {
        this.signInToast = LocalizationManager.getInstance().getString(
          $r('app.string.checkin_failed_retry'),
          '签到失败，请稍后重试'
        );
      }
      Logger.warn(TAG, `每日签到失败: ${(e as Error).message}`);
      return false;
    } finally {
      this.signingIn = false;
    }
  }

  /**
   * 切换徽章佩戴/取消佩戴（Phase 16D）。
   * 注意：服务端不校验 ID，客户端严格校验 badgeId ∈ allBadges，防止写入脏数据。
   * 乐观更新 UI，失败回滚。
   */
  async toggleBadge(badgeId: string): Promise<boolean> {
    const trimmed: string = badgeId.trim();
    if (trimmed === '' || this.badgeToggling) {
      return false;
    }
    const target: UserBadge | undefined = this.allBadges.find(
      (b: UserBadge): boolean => b.id === trimmed
    );
    if (target === undefined) {
      Logger.warn(TAG, `拒绝切换未知徽章 ID: ${trimmed}`);
      return false;
    }

    const previous: UserBadge[] = this.badges.slice();
    const wornIdx: number = this.badges.findIndex((b: UserBadge): boolean => b.id === trimmed);
    if (wornIdx >= 0) {
      this.badges = this.badges.filter((b: UserBadge): boolean => b.id !== trimmed);
    } else {
      this.badges = this.badges.concat([target]);
    }

    this.badgeToggling = true;
    this.assetNotice = '';
    try {
      await this.repo.toggleBadgeShow(trimmed);
      return true;
    } catch (e) {
      this.badges = previous; // 失败回滚
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
      }
      this.assetNotice = (e as Error).message;
      Logger.warn(TAG, `切换徽章佩戴失败（已回滚）: ${this.assetNotice}`);
      return false;
    } finally {
      this.badgeToggling = false;
    }
  }

  /** 判断某个徽章当前是否处于佩戴状态 */
  isBadgeWorn(badgeId: string): boolean {
    return this.badges.some((b: UserBadge): boolean => b.id === badgeId);
  }

  /** 上传并设置用户头像，成功后刷新 userinfo */
  async uploadAvatar(filePath: string, contentType: string = 'image/webp'): Promise<boolean> {
    if (this.uploadingAsset || filePath.trim() === '') {
      return false;
    }
    this.uploadingAsset = true;
    this.assetNotice = '';
    try {
      await this.repo.uploadAvatar(filePath, contentType);
      await this.refreshUserProfileOnly();
      return true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
      }
      this.assetNotice = (e as Error).message;
      Logger.warn(TAG, `上传头像失败: ${this.assetNotice}`);
      return false;
    } finally {
      this.uploadingAsset = false;
    }
  }

  /** 上传并设置主页背景图，成功后刷新 userinfo */
  async uploadBackground(filePath: string, contentType: string = 'image/webp'): Promise<boolean> {
    if (this.uploadingAsset || filePath.trim() === '') {
      return false;
    }
    this.uploadingAsset = true;
    this.assetNotice = '';
    try {
      await this.repo.uploadBackground(filePath, contentType);
      await this.refreshUserProfileOnly();
      return true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
      }
      this.assetNotice = (e as Error).message;
      Logger.warn(TAG, `上传背景图失败: ${this.assetNotice}`);
      return false;
    } finally {
      this.uploadingAsset = false;
    }
  }

  private async refreshUserProfileOnly(): Promise<void> {
    const updated: UserInfo = await this.repo.fetchUserInfo();
    const origin: string = badgeImageOrigin(this.allBadges);
    if (origin !== '') {
      rebaseUserAssets(updated, origin);
    }
    if (!this.disposed) {
      this.userInfo = updated;
    }
  }

  /** 清空用户相关状态（登出 / 会话失效时调用） */
  clearData(): void {
    this.userInfo = null;
    this.badges = [];
    this.allBadges = [];
    this.unread = new MessageCount();
    this.unreadPushCount = 0;
    this.signedInToday = false;
    this.signInContinuous = 0;
    this.signInToast = '';
  }

  /** 登出后彻底复位（含错误态） */
  clear(): void {
    this.clearData();
    this.errorMessage = '';
    this.needsLogin = false;
  }

  /** 组件销毁守卫 */
  dispose(): void {
    this.disposed = true;
  }
}
