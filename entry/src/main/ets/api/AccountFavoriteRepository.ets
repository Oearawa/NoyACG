/**
 * AccountFavoriteRepository.ets —— 账号收藏数据访问层（Phase 14-J2 + I-000002 + Phase 16A）
 *
 * 职责：封装账号收藏端口（列表读取 / 分类 CRUD / 单条与批量管理 / 章节更新检测），
 * 不拼 HTTP、不碰 Cookie。端口默认实现为 NoyAcgSource。
 */
import { Comic } from '../model/Comic';
import { PageInfo } from '../model/PageInfo';
import { FavoriteClass } from '../model/FavoriteClass';
import { AccountFavoritePort } from '../source/AccountFavoritePort';
import { noyAcgSource } from '../source/NoyAcgSource';
import {
  ChapterUpdateItem,
  FAVORITE_CLASS_ALL,
  FAVORITE_DELETE_TYPE_BOOK,
  FavoriteAddResult
} from '../source/NoyAcgProtocol';

export class AccountFavoriteRepository {
  private port: AccountFavoritePort;

  constructor(port?: AccountFavoritePort) {
    this.port = port ?? noyAcgSource;
  }

  /** 拉取账号收藏分页（classId 默认 all，'default' 表示未分类） */
  async fetchPage(page: number, classId: string = FAVORITE_CLASS_ALL): Promise<PageInfo<Comic>> {
    return this.port.fetchAccountFavorites(page, classId);
  }

  /** 拉取收藏分类 */
  async fetchClasses(): Promise<FavoriteClass[]> {
    return this.port.fetchFavoriteClasses();
  }

  /**
   * 账号收藏 toggle（I-000002 写路径）。透传端口实现：
   * POST /api/v4/favorites/toggle，表单 { bid }（契约见 AccountFavoritePort）。
   */
  async toggleFavorite(bid: string): Promise<void> {
    return this.port.toggleFavorite(bid);
  }

  /** 新增收藏分类 */
  async addClass(name: string): Promise<void> {
    return this.port.addFavoriteClass(name);
  }

  /** 重命名收藏分类 */
  async editClass(classId: string, name: string): Promise<void> {
    return this.port.editFavoriteClass(classId, name);
  }

  /** 删除收藏分类 */
  async deleteClass(classId: string): Promise<void> {
    return this.port.deleteFavoriteClass(classId);
  }

  /** 加入收藏到指定分类（classId 为分类 id 或 'default'） */
  async addFavorite(bid: string, classId: string): Promise<FavoriteAddResult> {
    return this.port.addFavorite(bid, classId);
  }

  /** 删除单条收藏 */
  async deleteFavorite(bid: string): Promise<void> {
    return this.port.deleteFavorite(bid);
  }

  /** 移动单条收藏分类 */
  async changeFavoriteClass(bid: string, classId: string): Promise<void> {
    return this.port.changeFavoriteClass(bid, classId);
  }

  /** 批量移动收藏分类 */
  async changeFavoriteClassBatch(bookIds: string[], classId: string): Promise<void> {
    return this.port.changeFavoriteClassBatch(bookIds, classId);
  }

  /** 批量删除收藏 */
  async deleteFavoriteBatch(bookIds: string[],
    type: string = FAVORITE_DELETE_TYPE_BOOK): Promise<void> {
    return this.port.deleteFavoriteBatch(bookIds, type);
  }

  /** 批量检查收藏章节更新 */
  async checkChapterUpdates(bids: string[]): Promise<ChapterUpdateItem[]> {
    return this.port.checkChapterUpdates(bids);
  }
}
