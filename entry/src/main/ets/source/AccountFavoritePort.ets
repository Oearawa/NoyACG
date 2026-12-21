/**
 * AccountFavoritePort.ets —— 账号收藏端口（Phase 14-J2 + I-000002 + Phase 16A）
 *
 * 读取能力：
 *   - fetchAccountFavorites(page, classId)      → 账号收藏书籍分页
 *   - fetchFavoriteClasses()                      → 收藏分类列表
 *   - checkChapterUpdates(bids)                   → POST /api/v4/favorites/chapter_updates (JSON)
 * 写能力：
 *   - toggleFavorite(bid)                         → POST /api/v4/favorites/toggle 表单 { bid }
 *   - addFavorite(bid, classId)                   → POST /api/v4/favorites/add 表单 { bid, class_id }
 *   - deleteFavorite(bid)                         → POST /api/v4/favorites/delete 表单 { bid }
 *   - changeFavoriteClass(bid, classId)           → POST /api/v4/favorites/change 表单 { bid, class }
 *   - changeFavoriteClassBatch(bookIds, classId)  → POST /api/v4/favorites/change/batch 重复 book_ids + class
 *   - deleteFavoriteBatch(bookIds, type?)         → POST /api/v4/favorites/delete/batch 重复 book_ids + type
 *   - addFavoriteClass(name)                      → POST /api/v4/favorites/class/add 表单 { name }
 *   - editFavoriteClass(classId, name)            → POST /api/v4/favorites/class/edit 表单 { class_id, name }
 *   - deleteFavoriteClass(classId)                → POST /api/v4/favorites/class/delete 表单 { class_id }
 *
 * 生产实现：NoyAcgSource。
 */
import { Comic } from '../model/Comic';
import { PageInfo } from '../model/PageInfo';
import { FavoriteClass } from '../model/FavoriteClass';
import { ChapterUpdateItem, FavoriteAddResult } from './NoyAcgProtocol';

export interface AccountFavoritePort {
  /** 拉取账号收藏（classId='all' 表示全部，'default' 表示未分类） */
  fetchAccountFavorites(page: number, classId: string): Promise<PageInfo<Comic>>;
  /** 拉取收藏分类（未登录抛 AuthRequiredError） */
  fetchFavoriteClasses(): Promise<FavoriteClass[]>;
  /**
   * 账号收藏 toggle（写）。POST /api/v4/favorites/toggle，表单 { bid }。
   * 成功（status=ok）返回；未登录抛 AuthRequiredError，业务拒绝抛 ProtocolError。
   * 不返回新状态（契约无该字段证据），新状态由调用方乐观取反 + /get 校准。
   */
  toggleFavorite(bid: string): Promise<void>;
  /** 新增收藏分类（POST /api/v4/favorites/class/add） */
  addFavoriteClass(name: string): Promise<void>;
  /** 重命名收藏分类（POST /api/v4/favorites/class/edit） */
  editFavoriteClass(classId: string, name: string): Promise<void>;
  /** 删除收藏分类（POST /api/v4/favorites/class/delete） */
  deleteFavoriteClass(classId: string): Promise<void>;
  /** 加入指定分类收藏（POST /api/v4/favorites/add；classId 为 UUID 或 'default'） */
  addFavorite(bid: string, classId: string): Promise<FavoriteAddResult>;
  /** 删除单条收藏（POST /api/v4/favorites/delete） */
  deleteFavorite(bid: string): Promise<void>;
  /** 移动单条收藏分类（POST /api/v4/favorites/change） */
  changeFavoriteClass(bid: string, classId: string): Promise<void>;
  /** 批量移动收藏分类（POST /api/v4/favorites/change/batch） */
  changeFavoriteClassBatch(bookIds: string[], classId: string): Promise<void>;
  /** 批量删除收藏（POST /api/v4/favorites/delete/batch，type 默认 'book'） */
  deleteFavoriteBatch(bookIds: string[], type?: string): Promise<void>;
  /** 批量检测收藏章节更新（POST /api/v4/favorites/chapter_updates，application/json） */
  checkChapterUpdates(bids: string[]): Promise<ChapterUpdateItem[]>;
  /** 可选：读取内存中最近一次拉取到的收藏分类映射（'' 表示未分类，undefined 表示未知） */
  getCachedFavoriteClass?(bid: string): string | undefined;
}
