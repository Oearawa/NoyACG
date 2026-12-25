/**
 * NoyAcgProtocol.ets —— NoyAcg 数据协议层（纯函数：字段映射 / 分页判定 / 鉴权识别）
 *
 * 分层目的：
 *   NoyAcgSource（传输编排） → 本文件（协议映射） → model（UI 模型）
 * 本文件不发起任何网络请求，也不依赖 UI，因此可以用真实/派生 Fixture 做纯解析测试，
 * 不必为了测试去 mock HttpManager。
 *
 * 协议证据（详见 API_PROTOCOL_AUDIT.md）：
 * - 搜索：POST /api/v4/search/fetch，表单 value/mode/sort/type/page/finished，
 *   响应 { data: [...], count: N }，条目字段为**小写下划线**（id/name/rating_sum/...）；
 * - 书单：POST /api/b1/booklist，表单 page/sort/finished，
 *   响应 { info: [...], len: N }，条目字段为**帕斯卡命名**（Bid/Bookname/RatingSUM/...）；
 * - 未登录：HTTP 200 + { "status": "login" }（已用真实请求复现）。
 *
 * 两个列表接口的字段命名不同是实测结论，不能合并成同一套字段猜测。
 */
import { Comic, COMIC_MODE_CHAPTERS, COMIC_MODE_SINGLE, COMIC_MODE_UNKNOWN } from '../model/Comic';
import {
  ComicDetail,
  DETAIL_VALUE_UNKNOWN
} from '../model/ComicDetail';
import { Chapter } from '../model/Chapter';
import { ChapterGroup } from '../model/ChapterGroup';
import { PageInfo } from '../model/PageInfo';
import { Bulletin, HomeFeed, StreamItem } from '../model/HomeFeed';
import { StreamDetail, StreamEpisode, StreamListResult } from '../model/StreamDetail';
import { AdItem } from '../model/AdItem';
import { BookRecommend } from '../model/BookRecommend';
import { BookComment, CommentPage } from '../model/BookComment';
import { UserBadge, UserInfo } from '../model/UserInfo';
import { LocalizationManager } from '../utils/LocalizationManager';
import { FavoriteClass } from '../model/FavoriteClass';
import {
  MSG_TYPE_COMMUNITY_REPLY,
  MSG_TYPE_REPLY,
  MSG_TYPE_SYSMSG,
  MessageCount,
  MessageItem
} from '../model/Message';
import { AuthRequiredError, ProtocolError, StreamNoAccessError } from '../api/ApiErrors';
import { Logger } from '../utils/Logger';
import {
  BigTagItem,
  SERVER_LEN_UNKNOWN,
  bigTagKey,
  buildBigTagQuery,
  normalizeServerLen,
  serverTotalPages
} from '../model/LeaderboardModels';

const TAG: string = 'NoyAcgProtocol';

/** 图片 CDN（封面 / 内页同源，实测匿名可访问） */
export const NOY_IMG_ORIGIN: string = 'https://img.noymanga.com';
/** 动画（stream）封面 CDN */
export const NOY_STREAM_ORIGIN: string = 'https://stream.noyteam.online';
/** 列表接口固定分页大小（Web 端常量 X=20） */
export const NOY_PAGE_SIZE: number = 20;

/**
 * allow-adult 内容分级取值（首方请求头，Phase 14-I 起首页/广告/搜索/详情统一显式传递）。
 * 首方实测（2026-10-26）：false/true 是**两套互斥内容池**（榜单零交集），both 是并集；
 * `/api/home` **不传头等同 true（默认返回 R18）**，因此本 App 必须显式传，默认 false（全年龄）。
 */
export const ALLOW_ADULT_FALSE: string = 'false';
export const ALLOW_ADULT_TRUE: string = 'true';
export const ALLOW_ADULT_BOTH: string = 'both';
/** 应用默认内容分级：全年龄（安全默认，可由 PreferenceManager.contentRating 覆盖） */
export const ALLOW_ADULT_DEFAULT: string = ALLOW_ADULT_FALSE;

/**
 * 书单排序值（审计文档「API 协议」booklist 表：sort 参数）。
 * 只暴露审计已记录的值，不新增未验证的排序维度（如「最近上传」无对应值 → 缺失）。
 */
export const BOOKLIST_SORT_NEW: string = 'new';
export const BOOKLIST_SORT_VIEWS: string = 'views';
export const BOOKLIST_SORT_FAVORITES: string = 'favorites';
export const BOOKLIST_SORT_RATING: string = 'rating';

/** 书单完结筛选（finished 参数）：空=全部 / true=已完结 / false=连载中 */
export const BOOKLIST_FINISHED_ALL: string = '';
export const BOOKLIST_FINISHED_COMPLETED: string = 'true';
export const BOOKLIST_FINISHED_ONGOING: string = 'false';

/**
 * 构造书单请求表单（page/sort/finished）。
 * 独立纯函数便于对「排序 / 筛选 → 表单字段」映射做无网络单测。
 * 非法 sort/finished 一律回退到安全默认值（new / ''），不把未验证值发给服务端。
 */
export function buildBookListForm(page: number, sort?: string, finished?: string): Record<string, string> {
  const validSort: string[] =
    [BOOKLIST_SORT_NEW, BOOKLIST_SORT_VIEWS, BOOKLIST_SORT_FAVORITES, BOOKLIST_SORT_RATING];
  const s: string = sort !== undefined && validSort.indexOf(sort) >= 0 ? sort : BOOKLIST_SORT_NEW;
  const validFinished: string[] =
    [BOOKLIST_FINISHED_ALL, BOOKLIST_FINISHED_COMPLETED, BOOKLIST_FINISHED_ONGOING];
  const f: string = finished !== undefined && validFinished.indexOf(finished) >= 0
    ? finished : BOOKLIST_FINISHED_ALL;
  return {
    'page': String(page),
    'sort': s,
    'finished': f
  };
}

/** 未登录标记：服务端用 HTTP 200 + 该字段表达，而不是 401 */
const STATUS_LOGIN: string = 'login';

// ==================== 原始响应结构 ====================

/** 搜索条目：字段来源 search-*.js 中 Y(e) 映射函数 */
export interface RawSearchItem {
  id?: number | string;
  name?: string;
  author?: string;
  description?: string;
  tags?: string[];
  pname?: string[];
  otag?: string[];
  views?: number;
  favorites?: number;
  rating_sum?: number;
  adult?: boolean;
  /** 搜索条目的形态字段是小写（首方 search-*.js：`mode: e.mode`），类型可能为数字或字符串 */
  mode?: number | string;
  status?: number | string;
  publish_year?: number | string;
  source?: string;
}

/** 搜索响应：{ status?, data: [], count } */
export interface RawSearchEnvelope {
  status?: string;
  data?: RawSearchItem[];
  count?: number;
}

/** 书单条目：字段来源 book-list-*.js 中 m(e) 映射函数（帕斯卡命名）。Ptag/Pname/Otag 兼容空格分隔字符串与数组两种形态。 */
export interface RawBookListItem {
  Bid?: number | string;
  Bookname?: string;
  Author?: string;
  Description?: string;
  Ptag?: string | string[];
  Pname?: string | string[];
  Otag?: string | string[];
  Views?: number;
  Favorites?: number;
  RatingSUM?: number;
  Adult?: boolean | number | string;
  /** 作品形态：0 = 单本、1 = 多章节；服务端可能以数字或数字字符串返回 */
  Mode?: number | string;
  Status?: boolean | number | string;
  publish_year?: number | string;
  Len?: number;
}

/** 书单响应：{ status?, info: [], len } */
export interface RawBookListEnvelope {
  status?: string;
  info?: RawBookListItem[];
  len?: number;
}

// ==================== 鉴权与校验 ====================

/**
 * 识别「需要登录」：NoyAcg 用 200 + status=login 表达未登录/登录失效。
 * 命中即抛出 AuthRequiredError，让 UI 能给出明确提示而非「解析失败」。
 */
export function ensureAuthorized(status: string | undefined): void {
  if (status === STATUS_LOGIN) {
    throw new AuthRequiredError(LocalizationManager.getInstance().getString(
      $r('app.string.auth_session_required'),
      '登录已失效或未登录：NoyAcg 需要账号会话才能读取数据'
    ));
  }
}

/** 数值字段兼容 number / 数字字符串（服务端不同接口返回类型不一致） */
function toNumber(value: number | string | undefined): number {
  if (typeof value === 'number') {
    return value;
  }
  if (typeof value === 'string') {
    const parsed: number = Number(value);
    return Number.isFinite(parsed) ? parsed : 0;
  }
  return 0;
}

/** id 类字段兼容 number / string，统一为字符串；空值返回 ''（由调用方决定是否跳过） */
function toId(value: number | string | undefined): string {
  if (value === undefined || value === null) {
    return '';
  }
  return String(value);
}

/**
 * 严格数值解析：只接受有限数值或纯数字字符串，缺失/脏值返回 undefined。
 * 与 `toNumber`（脏值→0）区分：详情元数据必须能表达「未提供」，不能伪装成 0 分 / 0 人。
 */
function toFiniteNumber(value: number | string | undefined): number | undefined {
  if (typeof value === 'number') {
    return Number.isFinite(value) ? value : undefined;
  }
  if (typeof value === 'string' && value.trim() !== '') {
    const parsed: number = Number(value);
    return Number.isFinite(parsed) ? parsed : undefined;
  }
  return undefined;
}

/** 严格文本：非字符串一律视为「未提供」，避免把对象/数组渲染成 [object Object] */
function toText(value: string | number | boolean | undefined): string {
  return typeof value === 'string' ? value : '';
}

/**
 * 时间戳归一化（首方 `kt(e)`：`e < 0xe8d4a51000 ? e*1000 : e`），再转 `YYYY-MM-DD`。
 * 这是**客户端展示格式**，不是服务端字段；无法解析时返回空串（不编造日期）。
 */
function formatTimestamp(value: number | string | undefined): string {
  const raw: number | undefined = toFiniteNumber(value);
  if (raw === undefined || raw <= 0) {
    return '';
  }
  const ms: number = raw < 1e11 ? raw * 1000 : raw;
  let date: Date;
  try {
    date = new Date(ms);
  } catch (e) {
    return '';
  }
  const year: number = date.getFullYear();
  const month: number = date.getMonth() + 1;
  const day: number = date.getDate();
  if (!Number.isFinite(year) || year <= 1970) {
    return '';
  }
  const mm: string = month < 10 ? `0${month}` : String(month);
  const dd: string = day < 10 ? `0${day}` : String(day);
  return `${year}-${mm}-${dd}`;
}

/** 标签数组归一化：兼容 string（空格分隔）与 string[] 两种形态，非预期类型返回空数组 */
function toStringArray(value: string | string[] | undefined): string[] {
  let parts: string[] = [];
  if (typeof value === 'string') {
    parts = value.split(/\s+/);
  } else if (Array.isArray(value)) {
    parts = value;
  } else {
    return [];
  }
  const result: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    const tag: string = typeof parts[i] === 'string' ? parts[i].trim() : '';
    if (tag !== '') {
      result.push(tag);
    }
  }
  return result;
}

/**
 * 封面地址规则（与 Web 端一致）：
 * 1. source === 'stream' → 动画封面走 stream CDN，且路径使用 id 的相反数；
 * 2. source 本身是 http(s) 地址 → 直接用；
 * 3. 其余 → `${IMG}/${id}/m1.webp`（实测可匿名访问，返回 image/webp）。
 */
export function buildCoverUrl(id: string, source?: string): string {
  const trimmed: string = typeof id === 'string' ? id.trim() : '';
  if (trimmed === '') {
    return '';
  }
  if (source === 'stream') {
    const numeric: number = toNumber(trimmed);
    if (numeric === 0) {
      return '';
    }
    const streamId: number = numeric > 0 ? -numeric : numeric;
    return `${NOY_STREAM_ORIGIN}/${streamId}/cover.webp`;
  }
  if (source !== undefined && (source.startsWith('http://') || source.startsWith('https://'))) {
    return source;
  }
  if (trimmed === '0' || trimmed.startsWith('-')) {
    return '';
  }
  return `${NOY_IMG_ORIGIN}/${trimmed}/m1.webp`;
}

/** 标签摘要：tags + otag 去重后最多 6 个，空格分隔（与 Web 端展示密度一致） */
function buildCategories(tags?: string | string[], otag?: string | string[]): string {
  const merged: string[] = [];
  const append = (value?: string | string[]): void => {
    if (value === undefined || value === null) {
      return;
    }
    // 首方实测：榜单/详情响应里的 Ptag/Otag 是**空格分隔字符串**（不是数组）；
    // 历史派生 fixture 曾按数组建模，因此这里同时兼容 string 与 string[] 两种形态。
    let parts: string[] = [];
    if (typeof value === 'string') {
      parts = value.split(/\s+/);
    } else if (Array.isArray(value)) {
      parts = value;
    } else {
      return; // 其它类型（对象/数字）一律忽略，不伪造标签
    }
    for (let i = 0; i < parts.length; i++) {
      const tag: string = typeof parts[i] === 'string' ? parts[i].trim() : '';
      if (tag !== '' && merged.indexOf(tag) < 0) {
        merged.push(tag);
      }
    }
  };
  append(tags);
  append(otag);
  return merged.slice(0, 6).join(' ');
}

// ==================== 映射与分页 ====================

/**
 * 作品形态映射（Phase 14-T）：`Mode === 1` 才视为「多章节」。
 *
 * 证据（首方生产 bundle，2026-11 实取）：
 * - `stream-card-*.js`：`topRight: e.Mode===1 ? (e.Status===0 ? '連載中' : '已完結') : undefined`
 * - `content-card-*.js`：`e.mode===1 && <StatusBadge status={e.status} />`
 * - `manga-detail-*.js`：`W.Mode===1 && '連載狀態: ' + (W.Status ? '已完結' : '連載中')`
 *
 * 也就是说「连载状态」只在多章节作品上有业务含义；单本（0）与缺失/脏值一律不参与判定。
 * 数字与数字字符串等价（服务端不同接口类型不一致，历史审计已记录）。
 */
export function parseComicMode(value: number | string | undefined): number {
  if (typeof value === 'number') {
    if (value === 0) {
      return COMIC_MODE_SINGLE;
    }
    if (value === 1) {
      return COMIC_MODE_CHAPTERS;
    }
    return COMIC_MODE_UNKNOWN;
  }
  if (typeof value === 'string') {
    const normalized: string = value.trim();
    if (normalized === '0') {
      return COMIC_MODE_SINGLE;
    }
    if (normalized === '1') {
      return COMIC_MODE_CHAPTERS;
    }
  }
  return COMIC_MODE_UNKNOWN;
}

/**
 * 统一的「连载状态」写入入口（Phase 14-T，全工程唯一）。
 *
 * 规则：**先看 Mode，再看 Status**。
 * - Mode 不是 1（单本 / 未提供 / 无法识别）→ `null`，任何 Status 都不采信；
 * - Mode 是 1 且 Status 为明确 0/1 → `false`（连载中）/ `true`（已完结）；
 * - 其余（缺失 / 空串 / 2 / 'ongoing' / 布尔以外的脏值）→ `null`。
 *
 * 这样 `isCompleted` 一旦非 null，就必然同时满足「多章节 + 明确状态」两个服务端前提，
 * UI 层不需要、也不允许再自行推导。
 */
export function resolveCompletion(mode: number, status: boolean | number | string | undefined): boolean | null {
  if (mode !== COMIC_MODE_CHAPTERS) {
    return null;
  }
  return mapCompletionStatus(status);
}

/** 搜索条目 → Comic（缺 id 视为脏数据，由调用方过滤） */
export function mapSearchItem(raw: RawSearchItem): Comic {
  const id: string = toId(raw.id);
  const comic: Comic = new Comic();
  comic.id = id;
  comic.title = raw.name ?? '';
  comic.author = raw.author ?? '';
  comic.cover = buildCoverUrl(id, raw.source);
  comic.categories = buildCategories(raw.tags, raw.otag);
  // Phase 14-T：搜索条目的形态/状态字段是**小写**（mode/status），
  // 与书单的 Status 一样只承认「Mode === 1 且 Status 明确 0/1」。
  comic.mode = parseComicMode(raw.mode);
  comic.isCompleted = resolveCompletion(comic.mode, raw.status);
  // 关键词角标只读完整 Ptag（搜索接口里叫 tags），不读 Otag / 标题 / 简介
  comic.ptag = toStringArray(raw.tags);
  comic.source = typeof raw.source === 'string' ? raw.source : '';
  // latestChapter / updatedAt：搜索响应未提供可信字段，保持空串，不做猜测
  return comic;
}

/** 书单条目 → Comic */
export function mapBookListItem(raw: RawBookListItem): Comic {
  const id: string = toId(raw.Bid);
  const comic: Comic = new Comic();
  comic.id = id;
  comic.title = raw.Bookname ?? '';
  comic.author = raw.Author ?? '';
  comic.cover = buildCoverUrl(id);
  comic.categories = buildCategories(raw.Ptag, raw.Otag);
  comic.ratingSum = toNumber(raw.RatingSUM);
  comic.views = toNumber(raw.Views);
  comic.favorites = toNumber(raw.Favorites);
  comic.publishYear = raw.publish_year === undefined || raw.publish_year === null
    ? '' : String(raw.publish_year);
  comic.pageCount = toNumber(raw.Len);
  // Phase 14-H：映射简介（列表项 2 行省略展示；字段来自书单响应 Description，审计已记录）
  comic.description = typeof raw.Description === 'string' ? raw.Description : '';
  // Phase 14-T：形态 + 状态必须成对解析（首方封面卡 `e.Mode===1` 才渲染状态角标）。
  // 旧实现直接映射 Status，导致单本（Mode=0）与未提供 Mode 的条目也显示「连载中/已完结」。
  comic.mode = parseComicMode(raw.Mode);
  comic.isCompleted = resolveCompletion(comic.mode, raw.Status);
  // 关键词角标只读完整 Ptag（不截断、不混入 Otag）
  comic.ptag = toStringArray(raw.Ptag);
  return comic;
}

/** 计算总页数：count 未知时返回 -1（由调用方按本页条数判定是否还有下一页） */
export function totalPagesOf(total: number): number {
  if (total < 0) {
    return -1;
  }
  return Math.ceil(total / NOY_PAGE_SIZE);
}

/** 由「总数 + 页码 + 本页条数」推导 hasMore，避免服务端不给总页数时死循环 */
function resolveHasMore(page: number, totalPages: number, itemCount: number): boolean {
  if (totalPages > 0) {
    return page < totalPages;
  }
  // 总数未知：以「本页是否满 20 条」作为乐观判断，下一页为空则由 ViewModel 终止
  return itemCount >= NOY_PAGE_SIZE;
}

/**
 * 解析搜索结果。
 * @param envelope 已 JSON.parse 的响应体
 * @param page 本次请求页码（从 1 开始）
 * @throws AuthRequiredError 未登录
 * @throws ProtocolError 结构不符（data 不是数组 / 条目全部缺少 id）
 */
export function parseSearchPage(envelope: RawSearchEnvelope | undefined, page: number): PageInfo<Comic> {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('搜索响应为空');
  }
  ensureAuthorized(envelope.status);
  const list: RawSearchItem[] | undefined = envelope.data;
  if (list === undefined) {
    throw new ProtocolError('搜索响应缺少 data 字段');
  }
  if (!Array.isArray(list)) {
    throw new ProtocolError('搜索响应 data 不是数组');
  }
  const comics: Comic[] = [];
  for (let i = 0; i < list.length; i++) {
    const item: RawSearchItem = list[i];
    if (item === undefined || item === null) {
      continue;
    }
    const comic: Comic = mapSearchItem(item);
    if (comic.id === '') {
      continue; // 无 id 无法作为列表 key，直接丢弃
    }
    comics.push(comic);
  }
  if (list.length > 0 && comics.length === 0) {
    throw new ProtocolError('搜索响应条目全部缺少 id，无法渲染列表');
  }
  const total: number = toNumber(envelope.count);
  const totalPages: number = envelope.count === undefined ? -1 : totalPagesOf(total);
  return new PageInfo<Comic>(page, totalPages, comics,
    resolveHasMore(page, totalPages, comics.length));
}

/**
 * 解析书单（最新/分类）结果。
 * 注意响应包装是 { info, len }，与搜索的 { data, count } 不同。
 */
export function parseBookListPage(envelope: RawBookListEnvelope | undefined, page: number): PageInfo<Comic> {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('书单响应为空');
  }
  ensureAuthorized(envelope.status);
  const list: RawBookListItem[] | undefined = envelope.info;
  if (list === undefined) {
    throw new ProtocolError('书单响应缺少 info 字段');
  }
  if (!Array.isArray(list)) {
    throw new ProtocolError('书单响应 info 不是数组');
  }
  const comics: Comic[] = [];
  for (let i = 0; i < list.length; i++) {
    const item: RawBookListItem = list[i];
    if (item === undefined || item === null) {
      continue;
    }
    const comic: Comic = mapBookListItem(item);
    if (comic.id === '') {
      continue;
    }
    comics.push(comic);
  }
  if (list.length > 0 && comics.length === 0) {
    throw new ProtocolError('书单响应条目全部缺少 Bid，无法渲染列表');
  }
  const total: number = toNumber(envelope.len);
  const totalPages: number = envelope.len === undefined ? -1 : totalPagesOf(total);
  return new PageInfo<Comic>(page, totalPages, comics,
    resolveHasMore(page, totalPages, comics.length));
}


// ==================== 榜单 / 推荐 / 分类（Phase 14-Q） ====================

/**
 * 榜单 / 个性化推荐响应：`{ status, info: Book[], len }`。
 * 证据：首方 rankings-CYXAJkYb.js / proportion-*.js / recommend-*.js 均消费 `.info` 与 `.len`。
 * `len` 可能是 number 或数字字符串（未取得登录态响应，故两种都兼容并按严格规则校验）。
 */
export interface RawLeaderboardEnvelope {
  status?: string;
  info?: RawBookListItem[];
  len?: number | string | null;
}

/** 分类目录条目：`{ tag, search, cover }`；cover 是漫画 Bid（不是分类 ID）。 */
export interface RawBigTagItem {
  tag?: string;
  search?: string[] | string | null;
  cover?: number | string | null;
}

/** 分类目录响应：`{ status, data: [...] }`。 */
export interface RawBigTagEnvelope {
  status?: string;
  data?: RawBigTagItem[];
}

/** 分类 search 字段兼容 string[] 与空格分隔字符串；其余类型忽略。 */
function normalizeTagSearch(value: string[] | string | null | undefined): string[] {
  if (value === undefined || value === null) {
    return [];
  }
  const parts: string[] = [];
  const push = (raw: string): void => {
    const text: string = raw.trim();
    if (text !== '' && parts.indexOf(text) < 0) {
      parts.push(text);
    }
  };
  if (typeof value === 'string') {
    const split: string[] = value.split(/\s+/);
    for (let i = 0; i < split.length; i++) {
      push(split[i]);
    }
    return parts;
  }
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i++) {
      const item: string = typeof value[i] === 'string' ? value[i] : '';
      push(item);
    }
  }
  return parts;
}

/** cover → 漫画 Bid；非正整数（含 0）一律视为缺失（返回 -1），不伪造封面。 */
function normalizeCoverBid(value: number | string | null | undefined): number {
  const parsed: number = normalizeServerLen(value);
  return parsed <= 0 ? SERVER_LEN_UNKNOWN : parsed;
}

/**
 * 解析榜单 / 个性化推荐分页。
 *
 * 与 `parseBookListPage` 的区别：
 * - `len` 走严格解析（`normalizeServerLen`），无法解析时置为「未知」，**不静默当 0 条**；
 * - 总页数按首方规则 `Math.max(1, ceil(len / 20))`；
 * - `PageInfo.totalCount` 承载服务端总量，供 PaginationBar 以 serverTotal 口径展示。
 *
 * @throws AuthRequiredError status=login
 * @throws ProtocolError 响应为空 / info 结构不符 / 条目全部缺少 Bid
 */
export function parseLeaderboardPage(envelope: RawLeaderboardEnvelope | undefined,
  page: number): PageInfo<Comic> {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('榜单响应为空');
  }
  ensureAuthorized(envelope.status);
  const list: RawBookListItem[] | undefined = envelope.info;
  if (list === undefined) {
    throw new ProtocolError('榜单响应缺少 info 字段');
  }
  if (!Array.isArray(list)) {
    throw new ProtocolError('榜单响应 info 不是数组');
  }
  const comics: Comic[] = [];
  for (let i = 0; i < list.length; i++) {
    const item: RawBookListItem = list[i];
    if (item === undefined || item === null) {
      continue;
    }
    const comic: Comic = mapBookListItem(item);
    if (comic.id === '') {
      continue;
    }
    comics.push(comic);
  }
  if (list.length > 0 && comics.length === 0) {
    throw new ProtocolError('榜单响应条目全部缺少 Bid，无法渲染列表');
  }
  const totalCount: number = normalizeServerLen(envelope.len);
  const totalPages: number = totalCount === SERVER_LEN_UNKNOWN
    ? -1 : serverTotalPages(totalCount, NOY_PAGE_SIZE);
  const hasMore: boolean = totalPages > 0 ? page < totalPages : comics.length >= NOY_PAGE_SIZE;
  return new PageInfo<Comic>(page, totalPages, comics, hasMore, totalCount);
}

/**
 * 解析分类目录。
 * - tag 缺失/为空 → 跳过该条目（不伪造分类名）；
 * - search 缺失/为空 → 点击时退回 tag；
 * - cover 缺失/非法 → 无封面（UI 显示占位），不拼虚构 URL；
 * - 重复条目（同 tag 且同 Bid）跳过，保留服务端原始顺序。
 *
 * @throws AuthRequiredError status=login
 * @throws ProtocolError data 不是数组
 */
export function parseBigTagList(envelope: RawBigTagEnvelope | undefined): BigTagItem[] {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('分类响应为空');
  }
  ensureAuthorized(envelope.status);
  const data: RawBigTagItem[] | undefined = envelope.data;
  if (data === undefined) {
    throw new ProtocolError('分类响应缺少 data 字段');
  }
  if (!Array.isArray(data)) {
    throw new ProtocolError('分类响应 data 不是数组');
  }
  const result: BigTagItem[] = [];
  const seen: string[] = [];
  for (let i = 0; i < data.length; i++) {
    const raw: RawBigTagItem = data[i];
    if (raw === undefined || raw === null) {
      continue;
    }
    const tag: string = typeof raw.tag === 'string' ? raw.tag.trim() : '';
    if (tag === '') {
      Logger.debug(TAG, `分类目录第${i}条缺少 tag，已跳过`);
      continue;
    }
    const search: string[] = normalizeTagSearch(raw.search);
    const coverBid: number = normalizeCoverBid(raw.cover);
    const key: string = bigTagKey(tag, coverBid);
    if (seen.indexOf(key) >= 0) {
      continue;
    }
    seen.push(key);
    const query: string = buildBigTagQuery(search, tag);
    const cover: string = coverBid > 0 ? buildCoverUrl(String(coverBid)) : '';
    const item: BigTagItem = new BigTagItem(tag, search, coverBid, cover);
    // query 由 search/tag 决定，这里只校验非空，避免产出「点了没反应」的卡片
    if (query === '') {
      continue;
    }
    result.push(item);
  }
  return result;
}


// ==================== 章节图片（/v4/book/detail/{bid}/{cid}） ====================

/**
 * 章节摘要：实际页数在 chapter.this.count，兜底为 data.count。
 * `name` 是首方 `De=U?.name??S?.data.author??''` 中的章节名（⛔ 字段完整结构未验证）。
 */
export interface RawChapterSummary {
  count?: number | string;
  name?: string;
}

export interface RawChapterDetailBody {
  this?: RawChapterSummary;
  next?: RawChapterSummary;
  last?: RawChapterSummary;
}

/** 读图响应的 data：除 count 外首方还读 name（书名）、author（作者） */
export interface RawChapterDataBody {
  count?: number | string;
  name?: string;
  author?: string;
}

export interface RawChapterEnvelope {
  status?: string;
  chapter?: RawChapterDetailBody;
  data?: RawChapterDataBody;
}

/**
 * 读图接口的图片基址（首方 `ct(bid,cid)`，见 API_PROTOCOL_AUDIT.md 附录 A.4）：
 *   `cid !== '0'` → `${img}/{bid}/{cid}/{n}.webp`
 *   `cid === '0'` → `${img}/{bid}/{n}.webp`（**少一级目录**，对应 Mode=0 单本）
 *
 * 单独的导出纯函数，便于对「特殊章节」路径规则做回归测试。
 */
export function buildChapterImageUrl(bid: string, cid: string, page: number): string {
  const base: string = cid === '0'
    ? `${NOY_IMG_ORIGIN}/${bid}`
    : `${NOY_IMG_ORIGIN}/${bid}/${cid}`;
  return `${base}/${page}.webp`;
}

/**
 * 解析章节图片地址列表。
 *
 * 协议依据（首方 `reader-DNCR68yN.js`）：
 * - 页数：`chapter.this.count ?? data.count ?? 0`；
 * - 单页模式图片编号从 **1** 连续递增到页数（首方 `rt()` 的 `o+1<=r` 分支）；
 * - 双页模式（本 App 不实现）才使用 `2k-1 / 2k`；
 * - 路径无签名、无 query 参数。
 *
 * ⚠ 不根据任何 URL 示例推断「完整图片数量」：页数**只**来自响应的 count 字段。
 * ⛔ 成功响应的 count 与真实可访问图片数是否一致，未经真机/账号验证。
 *
 * @throws AuthRequiredError 未登录
 * @throws ProtocolError 参数缺失 / 结构不符
 */
export function parseChapterImages(envelope: RawChapterEnvelope | undefined,
  bookId: string, chapterId: string): string[] {
  const bid: string = bookId.trim();
  const cid: string = chapterId.trim();
  if (bid === '' || cid === '') {
    throw new ProtocolError('读取章节图片需要「书籍 id + 章节 id」两个参数');
  }
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('章节响应为空');
  }
  ensureAuthorized(envelope.status);
  const chapterCount: number | string | undefined = envelope.chapter === undefined
    ? undefined : (envelope.chapter.this === undefined ? undefined : envelope.chapter.this.count);
  const dataCount: number | string | undefined = envelope.data === undefined
    ? undefined : envelope.data.count;
  const raw: number | string | undefined = chapterCount ?? dataCount;
  const parsed: number | undefined = toFiniteNumber(raw);
  // 页数缺失/非有限值 → 0 张（明确空结果），绝不凭 URL 猜页数
  const count: number = parsed === undefined ? 0 : Math.max(0, Math.floor(parsed));
  const images: string[] = [];
  for (let n = 1; n <= count; n++) {
    images.push(buildChapterImageUrl(bid, cid, n));
  }
  return images;
}

// ==================== JSON 入口（供测试与调试直接喂原始响应） ====================

/**
 * 从原始 JSON 文本解析搜索结果。
 * 非 JSON（例如网关返回 HTML 错误页）统一转 ProtocolError，保留前 120 字符便于定位。
 */
export function parseSearchJson(text: string, page: number): PageInfo<Comic> {
  let envelope: RawSearchEnvelope;
  try {
    envelope = JSON.parse(text) as RawSearchEnvelope;
  } catch (e) {
    throw new ProtocolError(`搜索响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  try {
    return parseSearchPage(envelope, page);
  } catch (e) {
    Logger.debug(TAG, `搜索响应解析异常: ${(e as Error).message}`);
    throw e as Error; // 保持 AuthRequiredError / ProtocolError 类型语义
  }
}

/** 从原始 JSON 文本解析书单结果 */
export function parseBookListJson(text: string, page: number): PageInfo<Comic> {
  let envelope: RawBookListEnvelope;
  try {
    envelope = JSON.parse(text) as RawBookListEnvelope;
  } catch (e) {
    throw new ProtocolError(`书单响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  try {
    return parseBookListPage(envelope, page);
  } catch (e) {
    Logger.debug(TAG, `书单响应解析异常: ${(e as Error).message}`);
    throw e as Error;
  }
}

/** 从原始 JSON 文本解析书籍详情 */
export function parseBookDetailJson(text: string, fallbackId: string): ComicDetail {
  let envelope: RawBookDetailEnvelope;
  try {
    envelope = JSON.parse(text) as RawBookDetailEnvelope;
  } catch (e) {
    throw new ProtocolError(`详情响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  try {
    return parseBookDetail(envelope, fallbackId);
  } catch (e) {
    Logger.debug(TAG, `详情响应解析异常: ${(e as Error).message}`);
    throw e as Error;
  }
}

// ==================== 书籍详情（/v4/book/{id}） ====================

/**
 * 章节信息：详情页按 categories 分组，组内 data 是「分类 id → 章节数组」。
 * 字段来源 manga-detail-CEvtaj1F.js：
 * `categories[].{id,name}`、`data[id][].{id,name,sort,count,created_at}`。
 * 字段类型放宽为「可能的脏值」，由解析器严格判定，避免非预期类型直接流到 UI。
 */
export interface RawChapterInfo {
  id?: number | string;
  name?: string | number;
  sort?: number | string;
  count?: number | string;
  created_at?: string | number;
}

/** 章节分组：{ categories: [{id,name}], data: { [categoryId]: RawChapterInfo[] } } */
export interface RawChapterGroup {
  categories?: RawChapterInfo[];
  data?: Record<string, RawChapterInfo[]>;
}

/**
 * 书籍基础信息（**帕斯卡命名**，与书单条目同实体；搜索条目是小写，三套解析器不可混用）。
 * 字段清单逐项对应首方 `W=f.book.info` 的实际读取（附录 A.2）。
 */
export interface RawBookInfo {
  Bid?: number | string;
  Bookname?: string | number;
  Author?: string | number;
  Description?: string | number;
  alias?: string | number;
  Ptag?: string | string[];
  Pname?: string | string[];
  Otag?: string | string[];
  F?: boolean | number | string;
  Favorites?: number | string;
  RatingSUM?: number | string;
  RatingCount?: number | string;
  RatingBayes?: number | string;
  Mode?: number | string;
  Status?: boolean | number | string;
  publish_year?: number | string;
  Time?: number | string;
  Len?: number | string;
}

/** 相关推荐条目（详情 `book.recommend[]`，小写下划线命名，mode/status 是布尔） */
export interface RawBookRecommend {
  bid?: number | string;
  bookname?: string;
  author?: string;
  tags?: string;
  views?: number | string;
  favorites?: number | string;
  mode?: boolean | number | string;
  status?: boolean | number | string;
}

/**
 * 书籍评论原始结构。字段取「首屏评论」与「评论分页」两种响应的并集：
 * - 主键 `cid`（int/string），`uid` 可能为 int 或 string（官方置顶为 `0`）；
 * - `replies` 是楼中楼（可能只内联前几条），`reply_more` 表示是否还有更多；
 * - `reply`/`reply_text`/`su` 在两种响应里类型不一致，一律按脏值宽容处理。
 */
export interface RawBookComment {
  cid?: number | string;
  uid?: number | string;
  bid?: number | string;
  username?: string;
  avatar?: string;
  avatarUrl?: string;
  su?: number | string;
  content?: string;
  reply_id?: number | string;
  root_id?: number | string;
  reply_uid?: number | string;
  reply_username?: string;
  reply?: number | string;
  reply_text?: string;
  area?: string;
  time?: number | string;
  updated_at?: number | string;
  platform?: string;
  show_badge?: string;
  replies?: RawBookComment[];
  reply_more?: boolean | number | string;
  reply_num?: number | string;
}

/** 评论分页响应 body：{ comments, page, over, top_count } */
export interface RawCommentPageBody {
  comments?: RawBookComment[];
  page?: number | string;
  over?: boolean | number | string;
  top_count?: number | string;
}

/** 评论分页响应包装：{ data: RawCommentPageBody, status } */
export interface RawCommentEnvelope {
  status?: string;
  data?: RawCommentPageBody;
}

/** 首屏评论块：{ count, data }（count 不含官方置顶评论） */
export interface RawCommentBlock {
  count?: number | string;
  data?: RawBookComment[];
}

/** 阅读积分（points）：book_price / user_balance 均为字符串（user_balance 为明文余额，展示前打码） */
export interface RawPoints {
  book_price?: string | number;
  user_balance?: string | number;
}

/** 详情响应：{ status?, uid?, book: { info, recommend, translate }, chapters, comment, points } */
export interface RawBookDetailEnvelope {
  status?: string;
  uid?: number | string;
  book?: RawBookDetailResponseBody;
  chapters?: RawChapterGroup;
  comment?: RawCommentBlock;
  points?: RawPoints;
}

export interface RawBookDetailResponseBody {
  info?: RawBookInfo;
  /** 相关推荐列表（首方 `f.book.recommend.map`） */
  recommend?: RawBookRecommend[];
  /** 用途未知（首方实测恒为空串），本阶段不消费 */
  translate?: string;
}

/**
 * 连载状态映射（Phase 14-I 语义修正，2026-10 首方实测确认；Phase 14-S 收紧）：
 * `Status` 是**整数**：`0` = 连载中、`1` = 已完结；布尔 `false`/`true` 同义。
 *
 * Phase 14-S 修正的缺陷：旧实现把**空字符串**也映射成 `false`（= 连载中），
 * 于是「服务端没给状态」被显示成「连载中」。现在：
 * - 空串 / 纯空白 / 未识别字符串 → `null`（未知，UI 不显示状态角标）；
 * - 只接受数字形态的字符串 `'0'` / `'1'`（与整数协议同源）；
 * - 其它任何取值（2、'ongoing'、'finished'、脏值）→ `null`。
 *
 * 约束：绝不用 `value !== completed` 之类的判断推导「连载中」。
 */
export function mapCompletionStatus(value: boolean | number | string | undefined): boolean | null {
  if (value === undefined || value === null) {
    return null;
  }
  if (typeof value === 'boolean') {
    return value;
  }
  if (typeof value === 'number') {
    return value === 0 ? false : (value === 1 ? true : null);
  }
  if (typeof value === 'string') {
    const normalized: string = value.trim();
    if (normalized === '0') {
      return false;
    }
    if (normalized === '1') {
      return true;
    }
  }
  return null;
}

/** 作品形态：与列表/搜索共用同一解析入口（Phase 14-T 收敛为 `parseComicMode`） */
function mapBookMode(value: number | string | undefined): number {
  return parseComicMode(value);
}

/** 装饰项：保存服务端原始下标，用于 sort 相同时的稳定排序 */
interface IndexedRawChapter {
  raw: RawChapterInfo;
  index: number;
  sort: number | undefined;
}

/**
 * 组内稳定排序：**只按服务端 `sort` 数值升序**。
 * - 绝不使用章节标题字符串排序（避免「第 10 话」排到「第 2 话」前）；
 * - sort 缺失/非数值/相同时，按服务端原始下标保留顺序；
 * - 不假设 sort 连续、不重编号。
 */
function stableSortByServerSort(list: RawChapterInfo[]): RawChapterInfo[] {
  const indexed: IndexedRawChapter[] = [];
  for (let i = 0; i < list.length; i++) {
    const raw: RawChapterInfo = list[i];
    indexed.push({
      raw: raw,
      index: i,
      sort: raw === undefined || raw === null ? undefined : toFiniteNumber(raw.sort)
    });
  }
  indexed.sort((a: IndexedRawChapter, b: IndexedRawChapter): number => {
    const sa: number | undefined = a.sort;
    const sb: number | undefined = b.sort;
    if (sa !== undefined && sb !== undefined && sa !== sb) {
      return sa - sb;
    }
    return a.index - b.index;
  });
  const result: RawChapterInfo[] = [];
  for (let i = 0; i < indexed.length; i++) {
    result.push(indexed[i].raw);
  }
  return result;
}

/**
 * 解析章节分组（导出纯函数，便于只喂 `chapters` 片段做分组/排序回归测试）。
 *
 * 严格性：
 * - categories 非数组 / data 非对象 / 组内非数组 → 该部分为空，**不伪造分组或章节**；
 * - 分组缺 id → 无法定位 data，跳过该分组；
 * - 分组缺 name → 用「分組 #id」客户端兜底文案（明确不是服务端字段）；
 * - 章节缺 id → 跳过（无 id 不能作为阅读器参数与 LazyForEach key）；
 * - 章节缺 name → 用首方 `At()` 的「章節 #id」兜底；
 * - 跨分组同章节 id 允许存在（key 由 groupId+cid 组成，见 ChapterRow）。
 */
export function parseChapterGroups(group: RawChapterGroup | undefined): ChapterGroup[] {
  const result: ChapterGroup[] = [];
  if (group === undefined || group === null) {
    return result;
  }
  const categories: RawChapterInfo[] = Array.isArray(group.categories) ? group.categories : [];
  let data: Record<string, RawChapterInfo[]> = {};
  if (group.data !== undefined && group.data !== null && typeof group.data === 'object') {
    data = group.data;
  }
  for (let i = 0; i < categories.length; i++) {
    const category: RawChapterInfo = categories[i];
    if (category === undefined || category === null) {
      continue;
    }
    const groupId: string = toId(category.id);
    if (groupId === '') {
      continue;
    }
    const groupName: string = toText(category.name) !== ''
      ? toText(category.name) : `分組 #${groupId}`;
    const rawList: RawChapterInfo[] = Array.isArray(data[groupId]) ? data[groupId] : [];
    const sorted: RawChapterInfo[] = stableSortByServerSort(rawList);
    const chapters: Chapter[] = [];
    for (let j = 0; j < sorted.length; j++) {
      const raw: RawChapterInfo = sorted[j];
      if (raw === undefined || raw === null) {
        continue;
      }
      const chapterId: string = toId(raw.id);
      if (chapterId === '') {
        continue;
      }
      const chapterTitle: string = toText(raw.name) !== ''
        ? toText(raw.name) : `章節 #${chapterId}`;
      const count: number | undefined = toFiniteNumber(raw.count);
      // Phase 14-I 语义修正：created_at 是章节创建时间（unix 秒整数，首方 `je()` 本地格式化）。
      // 与 `Time` 一样用 formatTimestamp 转成 YYYY-MM-DD，无法解析时返回空串（不编造日期）。
      const createdAt: string = formatTimestamp(raw.created_at);
      chapters.push(new Chapter(chapterId, chapterTitle, 0, createdAt, false,
        groupId, groupName, toFiniteNumber(raw.sort) ?? 0,
        count === undefined ? 0 : Math.max(0, Math.floor(count))));
    }
    result.push(new ChapterGroup(groupId, groupName, chapters));
  }
  return result;
}

/** 按「分组顺序 + 组内已排好的顺序」拍平为兼容视图，并写入客户端展示序号 */
export function flattenChapters(groups: ChapterGroup[]): Chapter[] {
  const result: Chapter[] = [];
  for (let i = 0; i < groups.length; i++) {
    const chapters: Chapter[] = groups[i].chapters;
    for (let j = 0; j < chapters.length; j++) {
      chapters[j].order = result.length + 1;
      result.push(chapters[j]);
    }
  }
  return result;
}

/**
 * 解析书籍详情。
 *
 * 说明：本接口的成功响应**尚未取得真实抓包**（需登录），结构依据为首方前端
 * `manga-detail-CEvtaj1F.js` 的字段使用（附录 A.2/A.3）。
 * - 缺 `book.info` → `ProtocolError`，不返回空壳详情；
 * - `status=login` → `AuthRequiredError`，不降级成解析错误；
 * - 缺 `chapters` → 空分组 + 空章节（由 ViewModel 进入 EMPTY / 单本模式），不伪造章节；
 * - 所有可选元数据缺失时用明确的未知值（-1 / null / ''），不编造评分、状态或日期。
 */
export function parseBookDetail(envelope: RawBookDetailEnvelope | undefined,
  fallbackId: string): ComicDetail {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('详情响应为空');
  }
  ensureAuthorized(envelope.status);
  const body: RawBookDetailResponseBody | undefined = envelope.book;
  const info: RawBookInfo | undefined = body === undefined ? undefined : body.info;
  if (info === undefined || info === null || typeof info !== 'object' || Array.isArray(info)) {
    throw new ProtocolError('详情响应缺少 book.info 字段');
  }

  const detail: ComicDetail = new ComicDetail();
  const id: string = toId(info.Bid);
  detail.id = id === '' ? fallbackId : id;
  detail.title = toText(info.Bookname);
  detail.author = toText(info.Author);
  detail.description = toText(info.Description);
  detail.alias = toText(info.alias);
  detail.cover = buildCoverUrl(detail.id);

  detail.tags = toStringArray(info.Ptag);
  detail.characters = toStringArray(info.Pname);
  detail.originals = toStringArray(info.Otag);
  detail.categories = buildCategories(info.Ptag, info.Otag);

  detail.rating = toFiniteNumber(info.RatingSUM) ?? DETAIL_VALUE_UNKNOWN;
  detail.ratingCount = toFiniteNumber(info.RatingCount) ?? DETAIL_VALUE_UNKNOWN;
  detail.favorites = toFiniteNumber(info.Favorites) ?? DETAIL_VALUE_UNKNOWN;
  // Phase 14-T：先解析 Mode，再按「Mode===1 且 Status 明确」写入状态（与列表/搜索同一入口）
  detail.mode = mapBookMode(info.Mode);
  detail.isCompleted = resolveCompletion(detail.mode, info.Status);
  detail.ptag = toStringArray(info.Ptag);
  detail.updatedAtRaw = toFiniteNumber(info.Time) ?? 0;
  detail.updatedAt = formatTimestamp(info.Time);
  const publishYear: number | undefined = toFiniteNumber(
    typeof info.publish_year === 'number' || typeof info.publish_year === 'string'
      ? info.publish_year : undefined);
  detail.publishYear = publishYear === undefined ? toText(info.publish_year) : String(publishYear);

  // Phase 14-I：服务端收藏状态（F = 当前用户是否已收藏），独立于本地收藏 isFavorite
  detail.favorited = mapFlag(info.F);

  // Phase 14-I：相关推荐（book.recommend，小写下划线字段）
  detail.recommend = mapRecommendList(body === undefined ? undefined : body.recommend);

  // Phase 14-I：首屏评论（comment.count / comment.data；count 不含官方置顶）
  detail.commentCount = envelope.comment === undefined ? 0 : toNumber(envelope.comment.count);
  detail.comments = envelope.comment === undefined
    ? [] : mapCommentList(envelope.comment.data);

  // Phase 14-I：阅读积分（points.book_price / user_balance，均为字符串；user_balance 为明文余额）
  detail.bookPrice = envelope.points === undefined
    ? '' : toText(envelope.points.book_price);
  detail.userBalance = envelope.points === undefined
    ? '' : toText(envelope.points.user_balance);

  detail.groups = parseChapterGroups(envelope.chapters);
  detail.chapters = flattenChapters(detail.groups);
  return detail;
}

// ==================== Phase 14-I：首页聚合 / 广告 / 推荐 / 评论 ====================

/**
 * 布尔/标志位归一化（用于 `F` 等「是否」字段）：boolean、0/1、'true'/'false'/'0'/'1'，
 * 其余返回 null（未知），绝不把未知值编造成已收藏/未收藏。
 */
function mapFlag(value: boolean | number | string | undefined): boolean | null {
  if (value === undefined || value === null) {
    return null;
  }
  if (typeof value === 'boolean') {
    return value;
  }
  if (typeof value === 'number') {
    return value === 0 ? false : (value === 1 ? true : null);
  }
  const normalized: string = value.toLowerCase();
  if (normalized === '' || normalized === '0' || normalized === 'false') {
    return false;
  }
  if (normalized === '1' || normalized === 'true') {
    return true;
  }
  return null;
}

/** 严格 http/https 校验（不依赖 utils，避免协议层引入系统 Kit 依赖，保持纯函数可测） */
function sanitizeHttpUrl(value: string | undefined): string {
  if (typeof value !== 'string') {
    return '';
  }
  const target: string = value.trim();
  const lower: string = target.toLowerCase();
  if (!(lower.startsWith('https://') || lower.startsWith('http://'))) {
    return '';
  }
  if (target.indexOf('@') >= 0) {
    return ''; // 拒绝含用户凭据的 URL
  }
  return target;
}

// ---------------- 首页聚合（POST /api/home） ----------------

/** 顶部公告（首方 `bulletin`） */
export interface RawBulletin {
  text?: string;
  show?: boolean | number | string;
}

/** 动画条目（首方 `stream[]`，小写字段，仅 `v=3` 时存在） */
export interface RawStreamItem {
  sid?: number | string;
  version?: number | string;
  name?: string;
  des?: string;
  tags?: string;
  pages?: string;
  type?: number | string;
  count?: number | string;
  time?: number | string;
  up_time?: number | string;
  f?: boolean | number | string;
  views?: number | string;
  favorites?: number | string;
}

/** 首页聚合响应：{ status, bulletin, favDay, readDay, fs, proportion, stream, tags } */
export interface RawHomeEnvelope {
  status?: string;
  bulletin?: RawBulletin;
  favDay?: RawBookListItem[];
  readDay?: RawBookListItem[];
  fs?: RawBookListItem[];
  proportion?: RawBookListItem[];
  stream?: RawStreamItem[];
  tags?: string | string[];
}

/** 榜单数组 → Comic[]：缺 id 跳过，非数组/缺失按空处理（不假设长度、不 Mock） */
function mapBookArray(list: RawBookListItem[] | undefined): Comic[] {
  const result: Comic[] = [];
  if (list === undefined || !Array.isArray(list)) {
    return result;
  }
  for (let i = 0; i < list.length; i++) {
    const item: RawBookListItem = list[i];
    if (item === undefined || item === null) {
      continue;
    }
    const comic: Comic = mapBookListItem(item);
    if (comic.id !== '') {
      result.push(comic);
    }
  }
  return result;
}

/** 公告映射：非 string 文本、非明确布尔 show 一律安全降级 */
function mapBulletin(raw: RawBulletin | undefined): Bulletin {
  if (raw === undefined || raw === null) {
    return new Bulletin();
  }
  const show: boolean = raw.show === true || raw.show === 1
    || raw.show === '1' || raw.show === 'true';
  return new Bulletin(typeof raw.text === 'string' ? raw.text : '', show);
}

/**
 * 动画条目映射：封面走 stream CDN `{sid}/cover.webp`。
 * 注意：首页 `stream[]` 的 `sid` 直接作为路径（首方 home.md 约定），与
 * `buildCoverUrl` 里「搜索 `source=stream` 用 `-id`」是两套不同实体，不可混用。
 */
function mapStreamItem(raw: RawStreamItem | undefined | null): StreamItem | null {
  if (raw === undefined || raw === null) {
    return null;
  }
  const id: string = toId(raw.sid);
  if (id === '') {
    return null;
  }
  const item: StreamItem = new StreamItem();
  item.id = id;
  item.version = toNumber(raw.version);
  item.title = typeof raw.name === 'string' ? raw.name : '';
  item.description = typeof raw.des === 'string' ? raw.des : '';
  item.tags = typeof raw.tags === 'string' ? raw.tags : '';
  item.cover = `${NOY_STREAM_ORIGIN}/${id}/cover.webp`;
  item.views = toNumber(raw.views);
  item.favorites = toNumber(raw.favorites);
  item.count = toNumber(raw.count);
  item.favorited = raw.f === true || raw.f === 1 || raw.f === '1' || raw.f === 'true';
  item.updatedAt = formatTimestamp(raw.up_time);
  return item;
}

function mapStreamList(list: RawStreamItem[] | undefined): StreamItem[] {
  const result: StreamItem[] = [];
  if (list === undefined || !Array.isArray(list)) {
    return result;
  }
  for (let i = 0; i < list.length; i++) {
    const item: StreamItem | null = mapStreamItem(list[i]);
    if (item !== null) {
      result.push(item);
    }
  }
  return result;
}

/**
 * 解析首页聚合响应。
 * - `status=login` → AuthRequiredError；`status=error` → ProtocolError（业务失败）；
 * - 各榜单/stream/tags 全部允许缺失（→ 空），不假设长度、不生成 Mock。
 */
export function parseHomeFeed(envelope: RawHomeEnvelope | undefined): HomeFeed {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('首页聚合响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status === 'error') {
    throw new ProtocolError('首页聚合返回业务错误');
  }
  const feed: HomeFeed = new HomeFeed();
  feed.bulletin = mapBulletin(envelope.bulletin);
  feed.favDay = mapBookArray(envelope.favDay);
  feed.readDay = mapBookArray(envelope.readDay);
  feed.fs = mapBookArray(envelope.fs);
  feed.proportion = mapBookArray(envelope.proportion);
  feed.stream = mapStreamList(envelope.stream);
  feed.tags = toStringArray(envelope.tags);
  return feed;
}

/** 从原始 JSON 文本解析首页聚合（非 JSON 统一转 ProtocolError） */
export function parseHomeFeedJson(text: string): HomeFeed {
  let envelope: RawHomeEnvelope;
  try {
    envelope = JSON.parse(text) as RawHomeEnvelope;
  } catch (e) {
    throw new ProtocolError(`首页聚合响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  try {
    return parseHomeFeed(envelope);
  } catch (e) {
    Logger.debug(TAG, `首页聚合响应解析异常: ${(e as Error).message}`);
    throw e as Error;
  }
}

// ---------------- 首页广告（POST /api/v3/ads） ----------------

/** 广告条目：{ img, url } */
export interface RawAdItem {
  img?: string;
  url?: string;
}

/** 广告响应：{ data: [{img,url}], status } */
export interface RawAdsEnvelope {
  status?: string;
  data?: RawAdItem[];
}

/**
 * 解析广告列表。
 * - `status=login` → AuthRequiredError；`status=error` → ProtocolError；
 * - `data` 缺失/空数组 → 空列表（**支持空数据**，不生成 Mock）；
 * - img/url 只保留 http/https（非可信跳转指令，见 utils/ExternalLink.ets）。
 */
export function parseAds(envelope: RawAdsEnvelope | undefined): AdItem[] {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('广告响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status === 'error') {
    throw new ProtocolError('广告接口返回业务错误');
  }
  const list: RawAdItem[] | undefined = envelope.data;
  if (list === undefined) {
    return [];
  }
  if (!Array.isArray(list)) {
    throw new ProtocolError('广告响应 data 不是数组');
  }
  const result: AdItem[] = [];
  for (let i = 0; i < list.length; i++) {
    const item: RawAdItem = list[i];
    if (item === undefined || item === null) {
      continue;
    }
    const img: string = sanitizeHttpUrl(item.img);
    const url: string = sanitizeHttpUrl(item.url);
    if (img === '' && url === '') {
      continue; // 完全无效条目丢弃
    }
    result.push(new AdItem(img, url));
  }
  return result;
}

/** 从原始 JSON 文本解析广告 */
export function parseAdsJson(text: string): AdItem[] {
  let envelope: RawAdsEnvelope;
  try {
    envelope = JSON.parse(text) as RawAdsEnvelope;
  } catch (e) {
    throw new ProtocolError(`广告响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  try {
    return parseAds(envelope);
  } catch (e) {
    Logger.debug(TAG, `广告响应解析异常: ${(e as Error).message}`);
    throw e as Error;
  }
}

// ---------------- 相关推荐（book.recommend[]） ----------------

/** 推荐条目 → BookRecommend（缺 bid 丢弃） */
function mapRecommend(raw: RawBookRecommend | undefined | null): BookRecommend | null {
  if (raw === undefined || raw === null) {
    return null;
  }
  const id: string = toId(raw.bid);
  if (id === '') {
    return null;
  }
  const r: BookRecommend = new BookRecommend();
  r.bid = id;
  r.title = typeof raw.bookname === 'string' ? raw.bookname : '';
  r.author = typeof raw.author === 'string' ? raw.author : '';
  r.tags = typeof raw.tags === 'string' ? raw.tags : '';
  r.cover = buildCoverUrl(id);
  r.views = toNumber(raw.views);
  r.favorites = toNumber(raw.favorites);
  return r;
}

function mapRecommendList(list: RawBookRecommend[] | undefined): BookRecommend[] {
  const result: BookRecommend[] = [];
  if (list === undefined || !Array.isArray(list)) {
    return result;
  }
  for (let i = 0; i < list.length; i++) {
    const item: BookRecommend | null = mapRecommend(list[i]);
    if (item !== null) {
      result.push(item);
    }
  }
  return result;
}

// ---------------- 书籍评论（首屏 + 分页） ----------------

/** 评论 → BookComment（cid 为主键，缺失丢弃）；官方置顶 = uid 归一并等于 '0' */
function mapBookComment(raw: RawBookComment | undefined | null): BookComment | null {
  if (raw === undefined || raw === null) {
    return null;
  }
  const cid: string = toId(raw.cid);
  if (cid === '') {
    return null;
  }
  const c: BookComment = new BookComment();
  c.cid = cid;
  c.uid = toId(raw.uid);
  c.username = typeof raw.username === 'string' ? raw.username : '';
  c.content = typeof raw.content === 'string' ? raw.content : '';
  c.area = typeof raw.area === 'string' ? raw.area : '';
  c.time = formatTimestamp(raw.time);
  c.isOfficial = c.uid === '0';
  c.replyCount = toNumber(raw.reply_num);
  c.hasMoreReplies = raw.reply_more === true || raw.reply_more === 1
    || raw.reply_more === '1' || raw.reply_more === 'true';
  // 楼中楼只内联一层（每条回复不再展开自己的 replies），避免深层递归与数据膨胀
  c.replies = mapCommentList(raw.replies);
  return c;
}

function mapCommentList(list: RawBookComment[] | undefined): BookComment[] {
  const result: BookComment[] = [];
  if (list === undefined || !Array.isArray(list)) {
    return result;
  }
  for (let i = 0; i < list.length; i++) {
    const item: BookComment | null = mapBookComment(list[i]);
    if (item !== null) {
      result.push(item);
    }
  }
  return result;
}

/** `over` 归一化：true / 1 / 'true' / '1' 视为已到底 */
function parseOver(value: boolean | number | string | undefined): boolean {
  return value === true || value === 1 || value === '1' || value === 'true';
}

/**
 * 解析评论分页响应。
 * - `status=login` → AuthRequiredError；`status=error` → ProtocolError；
 * - 缺 `data`/`comments` → ProtocolError（分页接口必须返回评论数组，与「空数据可空」的广告不同）；
 * - `over` 是唯一「是否到底」判据，不自行按条数推断。
 */
export function parseCommentPage(envelope: RawCommentEnvelope | undefined, page: number): CommentPage {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('评论响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status === 'error') {
    throw new ProtocolError('评论接口返回业务错误');
  }
  const body: RawCommentPageBody | undefined = envelope.data;
  if (body === undefined || body === null) {
    throw new ProtocolError('评论响应缺少 data 字段');
  }
  const list: RawBookComment[] | undefined = body.comments;
  if (list === undefined) {
    throw new ProtocolError('评论响应缺少 comments 字段');
  }
  if (!Array.isArray(list)) {
    throw new ProtocolError('评论响应 comments 不是数组');
  }
  return new CommentPage(mapCommentList(list), page, parseOver(body.over));
}

/** 从原始 JSON 文本解析评论分页 */
export function parseCommentPageJson(text: string, page: number): CommentPage {
  let envelope: RawCommentEnvelope;
  try {
    envelope = JSON.parse(text) as RawCommentEnvelope;
  } catch (e) {
    throw new ProtocolError(`评论响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  try {
    return parseCommentPage(envelope, page);
  } catch (e) {
    Logger.debug(TAG, `评论响应解析异常: ${(e as Error).message}`);
    throw e as Error;
  }
}

// ==================== 用户资料 / 徽章 / 消息（Phase 14-J1） ====================

/** userinfo 原始结构：只读取有展示需求的字段；Integral/Email/Su/Badge 不参与展示 */
export interface RawUserProfile {
  Uid?: number | string;
  UID?: number | string;
  uid?: number | string;
  Username?: string;
  Name?: string;
  Avatar?: string;
  Bg?: string;
  Time?: number | string;
  CommentLen?: number | string;
  Integral?: number | string;
}

export interface RawUserProfileEnvelope {
  status?: string;
  userinfo?: RawUserProfile;
}

/** /api/badge 原始条目 */
export interface RawBadgeItem {
  Id?: number | string;
  Name?: string;
  Img?: string;
  Minimg?: string;
  Des?: string;
}

export interface RawBadgeEnvelope {
  status?: string;
  data?: RawBadgeItem[];
  show?: (string | number)[];
}

/** 消息列表原始条目（字段按首方常见命名防御式读取；真实样本未取得 → NOT VERIFIED） */
export interface RawMessageItem {
  id?: number | string;
  cid?: number | string;
  rid?: number | string;
  mid?: number | string;
  title?: string;
  content?: string;
  message?: string;
  text?: string;
  time?: number | string;
  created_at?: number | string;
  cover?: string;
  img?: string;
  bid?: number | string;
  book_id?: number | string;
}

export interface RawReplyGroup {
  comment?: RawMessageItem[];
}

export interface RawCommunityReplyGroup {
  community_reply?: RawMessageItem[];
}

export interface RawSysMsgGroup {
  msg?: RawMessageItem[];
}

export interface RawMessageEnvelope {
  status?: string;
  reply?: RawReplyGroup;
  community_reply?: RawCommunityReplyGroup;
  sysmsg?: RawSysMsgGroup;
  page?: number | string;
  over?: boolean | number | string;
}

export interface RawMessageCountFields {
  all?: number | string;
  sys_msg?: number | string;
  community_reply?: number | string;
  comment_reply?: number | string;
}

export interface RawMessageCountEnvelope {
  status?: string;
  count?: RawMessageCountFields;
}

/** 图床 / 图片域名白名单（拒绝废弃域名 bucket.239847.xyz 及任意第三方） */
const ASSET_HOST_ALLOWLIST: string[] = [
  'bucket.noymanga.com',
  'img.noymanga.com',
  'noymanga.com',
  'stream.noyteam.online'
];

/** 提取 host（小写，无端口处理）；非 http(s) 返回 '' */
function hostOf(url: string): string {
  const lower: string = url.toLowerCase();
  let rest: string = '';
  if (lower.startsWith('https://')) {
    rest = lower.substring(8);
  } else if (lower.startsWith('http://')) {
    rest = lower.substring(7);
  } else {
    return '';
  }
  const slash: number = rest.indexOf('/');
  return slash >= 0 ? rest.substring(0, slash) : rest;
}

/** host 是否在白名单内 */
function isAllowedAssetHost(host: string): boolean {
  return ASSET_HOST_ALLOWLIST.indexOf(host) >= 0;
}

/**
 * 把用户资料相对路径解析为绝对 URL。
 * 1. 已是 http(s) → 直接校验 scheme/host；
 * 2. 相对路径 → 用 originHint（图床 origin）拼接，非法/缺失回退 https://bucket.noymanga.com；
 * 3. scheme 非 http(s) 或 host 不在白名单 → 返回 ''（不渲染，避免加载破图/第三方资源）。
 */
export function resolveUserAssetUrl(relative: string | undefined, originHint?: string): string {
  const raw: string = (relative ?? '').trim();
  if (raw === '') {
    return '';
  }
  const lower: string = raw.toLowerCase();
  const isHttp: boolean = lower.startsWith('https://') || lower.startsWith('http://');
  let absolute: string = raw;
  if (!isHttp) {
    // 含 scheme（':' 位于首个 '/' 之前）但不是 http(s) → 拒绝（javascript:/data:/file: 等）
    const colon: number = lower.indexOf(':');
    const slash: number = lower.indexOf('/');
    if (colon >= 0 && (slash < 0 || colon < slash)) {
      return '';
    }
    let origin: string = (originHint ?? '').trim();
    if (origin === '' || !isAllowedAssetHost(hostOf(origin))) {
      origin = 'https://bucket.noymanga.com';
    }
    absolute = origin.replace(/[\/]+$/, '') + '/' + raw.replace(/^[\/]+/, '');
  }
  const schemeOk: boolean = absolute.toLowerCase().startsWith('https://')
    || absolute.toLowerCase().startsWith('http://');
  if (!schemeOk || !isAllowedAssetHost(hostOf(absolute))) {
    return '';
  }
  return absolute;
}

/** 从徽章列表中取第一个合法绝对图片的 origin（供用户头像/背景拼接；无则返回 ''） */
export function badgeImageOrigin(badges: UserBadge[]): string {
  for (let i = 0; i < badges.length; i++) {
    const url: string = badges[i].img !== '' ? badges[i].img : badges[i].minImg;
    if (url === '') {
      continue;
    }
    const host: string = hostOf(url);
    if (host !== '' && isAllowedAssetHost(host)) {
      const scheme: string = url.toLowerCase().startsWith('https://') ? 'https://' : 'http://';
      return `${scheme}${host}`;
    }
  }
  return '';
}

/**
 * 解析用户资料。
 * - status=login → AuthRequiredError；其它非 ok → ProtocolError；
 * - `Integral` / `Email` / `Su` 一律不读取、不展示；
 * - Avatar/Bg 用 originHint（徽章图床 origin）解析，缺省回退 bucket.noymanga.com。
 */
export function parseUserInfo(envelope: RawUserProfileEnvelope | undefined,
  originHint?: string): UserInfo {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('用户资料响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`用户资料返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const raw: RawUserProfile | undefined = envelope.userinfo;
  if (raw === undefined || raw === null) {
    throw new ProtocolError('用户资料响应缺少 userinfo');
  }
  const info: UserInfo = new UserInfo();
  info.uid = toId(raw.Uid ?? raw.UID ?? raw.uid);
  const username: string = toText(raw.Username);
  info.username = username !== '' ? username : toText(raw.Name);
  info.avatarPath = typeof raw.Avatar === 'string' ? raw.Avatar : '';
  info.bgPath = typeof raw.Bg === 'string' ? raw.Bg : '';
  info.avatarUrl = resolveUserAssetUrl(info.avatarPath, originHint);
  info.bgUrl = resolveUserAssetUrl(info.bgPath, originHint);
  info.createdAt = formatTimestamp(raw.Time);
  info.commentCount = toNumber(raw.CommentLen);
  info.integral = toNumber(raw.Integral);
  return info;
}

/** 从 JSON 文本解析用户资料 */
export function parseUserInfoJson(text: string, originHint?: string): UserInfo {
  let envelope: RawUserProfileEnvelope;
  try {
    envelope = JSON.parse(text) as RawUserProfileEnvelope;
  } catch (e) {
    throw new ProtocolError(`用户资料响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  return parseUserInfo(envelope, originHint);
}

/** 用户资料资产在拿到徽章 origin 后重解析（不改其它字段） */
export function rebaseUserAssets(info: UserInfo, originHint: string): void {
  if (originHint === '') {
    return;
  }
  const avatar: string = resolveUserAssetUrl(info.avatarPath, originHint);
  const bg: string = resolveUserAssetUrl(info.bgPath, originHint);
  if (avatar !== '') {
    info.avatarUrl = avatar;
  }
  if (bg !== '') {
    info.bgUrl = bg;
  }
}

/** 徽章结果：全部可用徽章 + 按 show 顺序的已佩戴徽章 */
export class BadgeResult {
  readonly all: UserBadge[];
  readonly shown: UserBadge[];

  constructor(all: UserBadge[], shown: UserBadge[]) {
    this.all = all;
    this.shown = shown;
  }
}

/** 按 show 顺序匹配已佩戴徽章：只保留真实存在的 id，去重，保持服务端顺序 */
export function matchShownBadges(all: UserBadge[], show: string[]): UserBadge[] {
  const result: UserBadge[] = [];
  const used: string[] = [];
  for (let i = 0; i < show.length; i++) {
    const id: string = show[i];
    if (id === '' || used.indexOf(id) >= 0) {
      continue;
    }
    used.push(id);
    for (let j = 0; j < all.length; j++) {
      if (all[j].id === id) {
        result.push(all[j]);
        break;
      }
    }
  }
  return result;
}

/**
 * 解析徽章：
 * - `data` 全部徽章（Id 数字 → 字符串）；
 * - `show` 佩戴中的 id（字符串数组，数字也归一化）；
 * - 按 show 顺序输出已佩戴；`userinfo.Badge` 不参与。
 */
export function parseBadges(envelope: RawBadgeEnvelope | undefined): BadgeResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('徽章响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`徽章接口返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const rawList: RawBadgeItem[] = Array.isArray(envelope.data) ? envelope.data : [];
  const all: UserBadge[] = [];
  for (let i = 0; i < rawList.length; i++) {
    const raw: RawBadgeItem = rawList[i];
    const id: string = toId(raw.Id);
    if (id === '') {
      continue;
    }
    const badge: UserBadge = new UserBadge();
    badge.id = id;
    badge.name = toText(raw.Name);
    badge.img = resolveUserAssetUrl(typeof raw.Img === 'string' ? raw.Img : '', '');
    badge.minImg = resolveUserAssetUrl(typeof raw.Minimg === 'string' ? raw.Minimg : '', '');
    badge.des = toText(raw.Des);
    all.push(badge);
  }
  const showRaw: (string | number)[] = Array.isArray(envelope.show) ? envelope.show : [];
  const show: string[] = [];
  for (let i = 0; i < showRaw.length; i++) {
    const v: string = toId(showRaw[i]);
    if (v !== '') {
      show.push(v);
    }
  }
  return new BadgeResult(all, matchShownBadges(all, show));
}

/** 从 JSON 文本解析徽章 */
export function parseBadgesJson(text: string): BadgeResult {
  let envelope: RawBadgeEnvelope;
  try {
    envelope = JSON.parse(text) as RawBadgeEnvelope;
  } catch (e) {
    throw new ProtocolError(`徽章响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  return parseBadges(envelope);
}

/** 解析未读消息计数（缺字段按 0；status=login → AuthRequiredError） */
export function parseMessageCount(envelope: RawMessageCountEnvelope | undefined): MessageCount {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('消息计数响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`消息计数返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const raw = envelope.count;
  const result: MessageCount = new MessageCount();
  if (raw !== undefined && raw !== null) {
    result.all = toNumber(raw.all);
    result.sysMsg = toNumber(raw.sys_msg);
    result.communityReply = toNumber(raw.community_reply);
    result.commentReply = toNumber(raw.comment_reply);
  }
  return result;
}

/** 从 JSON 文本解析未读计数 */
export function parseMessageCountJson(text: string): MessageCount {
  let envelope: RawMessageCountEnvelope;
  try {
    envelope = JSON.parse(text) as RawMessageCountEnvelope;
  } catch (e) {
    throw new ProtocolError(`消息计数响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  return parseMessageCount(envelope);
}

/** 消息分页结果 */
export class MessagePageResult {
  readonly items: MessageItem[];
  readonly over: boolean;

  constructor(items: MessageItem[], over: boolean) {
    this.items = items;
    this.over = over;
  }
}

/** 单条消息防御式映射（字段名不统一，缺失留空；不编造内容） */
function mapMessageItem(raw: RawMessageItem | undefined | null, kind: string): MessageItem | null {
  if (raw === undefined || raw === null) {
    return null;
  }
  const item: MessageItem = new MessageItem();
  item.kind = kind;
  item.id = toId(raw.id ?? raw.cid ?? raw.rid ?? raw.mid);
  item.title = toText(raw.title);
  const content: string = toText(raw.content);
  item.content = content !== '' ? content : (toText(raw.message) !== '' ? toText(raw.message) : toText(raw.text));
  item.time = formatTimestamp(raw.time ?? raw.created_at);
  item.cover = resolveUserAssetUrl(typeof raw.cover === 'string' ? raw.cover : (typeof raw.img === 'string' ? raw.img : ''), '');
  item.bookId = toId(raw.bid ?? raw.book_id);
  return item;
}

/** 按 type 取三类消息数组（结构不同：reply.comment / community_reply.community_reply / sysmsg.msg） */
function messageArrayOf(envelope: RawMessageEnvelope, kind: string): RawMessageItem[] {
  let list: RawMessageItem[] | undefined;
  if (kind === MSG_TYPE_REPLY) {
    list = envelope.reply?.comment;
  } else if (kind === MSG_TYPE_COMMUNITY_REPLY) {
    list = envelope.community_reply?.community_reply;
  } else if (kind === MSG_TYPE_SYSMSG) {
    list = envelope.sysmsg?.msg;
  }
  return Array.isArray(list) ? list : [];
}

/**
 * 解析消息列表（三类结构独立取值）。
 * - status=login → AuthRequiredError；
 * - `over` 若服务端提供则采用；否则以「本页为空」保守判定到底（不做条数推断伪造分页）。
 */
export function parseMessageList(envelope: RawMessageEnvelope | undefined,
  kind: string): MessagePageResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('消息列表响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`消息列表返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const list: RawMessageItem[] = messageArrayOf(envelope, kind);
  const items: MessageItem[] = [];
  for (let i = 0; i < list.length; i++) {
    const item: MessageItem | null = mapMessageItem(list[i], kind);
    if (item !== null) {
      items.push(item);
    }
  }
  const over: boolean = envelope.over !== undefined
    ? parseOver(envelope.over) : items.length === 0;
  return new MessagePageResult(items, over);
}

/** 从 JSON 文本解析消息列表 */
export function parseMessageListJson(text: string, kind: string): MessagePageResult {
  let envelope: RawMessageEnvelope;
  try {
    envelope = JSON.parse(text) as RawMessageEnvelope;
  } catch (e) {
    throw new ProtocolError(`消息列表响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  return parseMessageList(envelope, kind);
}

// ==================== 账号收藏（Phase 14-J2，静态契约证据） ====================

/**
 * 账号收藏读取接口的真实契约（证据：首方生产 bundle，2026-11-08 抓取）：
 *   assets/favorites-CzyYHNIA.js:
 *     e('/v4/favorites/get',      { page, class })  → 书籍收藏列表
 *     e('/v4/favorites/class/get',{})               → 收藏分类
 *     e('/v4/favorites/stream/get',{ page })        → 收藏的动画
 *   assets/form-BwbhdKB8.js: `t` = client.post(path, form-urlencoded) → 方法为 **POST 表单**
 *   assets/favorite-B6HMajD8.js:
 *     class='all' 时**省略** class 参数（`r!==E && (e.class=r)`）
 *     分页大小 Te=20，总页数 = ceil(total / 20)
 *     响应：{ status:'ok', data: Book[], count } / 分类 { status:'ok', data:[{id,name}] }
 *
 * 安全：本阶段只调用只读的 /favorites/get 与 /favorites/class/get；
 * **绝不调用** /favorites/toggle、class/add|edit|delete、migrate 等写操作。
 */
export const FAVORITE_PAGE_SIZE: number = 20;
/** 收藏分类特殊值：全部 */
export const FAVORITE_CLASS_ALL: string = 'all';
/** 收藏分类特殊值：未分类（favorites/get 的 class 参数与 favorites/add 的 class_id 参数均使用 'default'） */
export const FAVORITE_CLASS_DEFAULT: string = 'default';
/** 收藏分类特殊值：收藏的动画（首页已移除番剧，但接口能力保留） */
export const FAVORITE_CLASS_STREAM: string = 'stream';
/** 批量删除收藏默认类型（上游 openapi.yaml 默认值 'book'） */
export const FAVORITE_DELETE_TYPE_BOOK: string = 'book';
/** 章节更新检测单批最大书籍数（上游 openapi.yaml: minItems 1, maxItems 20） */
export const FAVORITE_CHAPTER_UPDATES_BATCH_LIMIT: number = 20;

export interface RawFavoriteClass {
  id?: number | string;
  name?: string;
}

export interface RawFavoriteClassEnvelope {
  status?: string;
  data?: RawFavoriteClass[];
}

export interface RawAccountFavoriteEnvelope {
  status?: string;
  data?: RawBookListItem[];
  count?: number;
  /** Bid 字符串 → 自定义分类 id；未分类为空串 ""（上游 docs/user/favorites.md） */
  class_map?: Record<string, string>;
}

/** 通用收藏写操作响应（toggle / delete / change / batch / class CRUD 均同构） */
export interface RawFavoriteToggleEnvelope {
  status?: string;
}

/** 加入收藏响应（POST /api/v4/favorites/add）：status=ok | class_id_err | login */
export interface RawFavoriteAddEnvelope {
  status?: string;
  added?: boolean;
}

/** 加入收藏解析结果 */
export interface FavoriteAddResult {
  /** 本次是否新加了收藏；已收藏时服务端返回 false（幂等） */
  added: boolean;
}

/** 章节更新检测条目（POST /api/v4/favorites/chapter_updates 响应 data[]） */
export interface RawChapterUpdateItem {
  bid?: number | string;
  has_update?: boolean;
}

/** 章节更新检测响应（POST /api/v4/favorites/chapter_updates） */
export interface RawChapterUpdatesEnvelope {
  status?: string;
  data?: RawChapterUpdateItem[];
  msg?: string;
}

/** 章节更新检测解析后条目 */
export interface ChapterUpdateItem {
  bid: string;
  hasUpdate: boolean;
}

/**
 * 构造账号收藏 toggle 请求表单。
 * 契约证据（首方生产 bundle，PHASE14J2_REPORT.md §3）：
 *   assets/favorites-CzyYHNIA.js: e('/v4/favorites/toggle', { bid })；
 *   assets/form-BwbhdKB8.js: client.post + application/x-www-form-urlencoded。
 * 即 POST /api/v4/favorites/toggle，表单参数名为 **bid**（书籍 id），与只读接口的 Bid 同源。
 */
export function buildFavoriteToggleForm(bid: string): Record<string, string> {
  return { 'bid': bid.trim() };
}

/**
 * 解析账号收藏 toggle 响应。
 * - status=login → AuthRequiredError；status!=ok → ProtocolError（不臆造业务字段）；
 * - 成功仅表示「已切换」，新状态由调用方以乐观取反 + /get 重取校准。
 */
export function parseFavoriteToggle(envelope: RawFavoriteToggleEnvelope | undefined): void {
  parseFavoriteStatus(envelope, '收藏切换');
}

/**
 * 解析通用收藏写操作响应（{ status: 'ok' | 'login' | ... }）。
 * - status=login → AuthRequiredError；
 * - status!='ok' → ProtocolError。
 */
export function parseFavoriteStatus(envelope: RawFavoriteToggleEnvelope | undefined,
  actionLabel: string): void {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError(`${actionLabel}响应为空`);
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`${actionLabel}返回未知状态: ${envelope.status ?? '(空)'}`);
  }
}

/** 构造新增收藏分类表单：POST /api/v4/favorites/class/add（form: name） */
export function buildFavoriteClassAddForm(name: string): Record<string, string> {
  return { 'name': name.trim() };
}

/** 构造编辑收藏分类表单：POST /api/v4/favorites/class/edit（form: class_id, name） */
export function buildFavoriteClassEditForm(classId: string, name: string): Record<string, string> {
  return {
    'class_id': classId.trim(),
    'name': name.trim()
  };
}

/** 构造删除收藏分类表单：POST /api/v4/favorites/class/delete（form: class_id） */
export function buildFavoriteClassDeleteForm(classId: string): Record<string, string> {
  return { 'class_id': classId.trim() };
}

/** 构造加入收藏表单：POST /api/v4/favorites/add（form: bid, class_id） */
export function buildFavoriteAddForm(bid: string,
  classId: string = FAVORITE_CLASS_DEFAULT): Record<string, string> {
  return {
    'bid': bid.trim(),
    'class_id': classId.trim()
  };
}

/** 解析加入收藏响应：POST /api/v4/favorites/add */
export function parseFavoriteAdd(envelope: RawFavoriteAddEnvelope | undefined): FavoriteAddResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('加入收藏响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status === 'class_id_err') {
    throw new ProtocolError('收藏分类无效（class_id_err）');
  }
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`加入收藏返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  return { added: envelope.added === true };
}

/** 构造删除收藏表单：POST /api/v4/favorites/delete（form: bid） */
export function buildFavoriteDeleteForm(bid: string): Record<string, string> {
  return { 'bid': bid.trim() };
}

/** 构造移动收藏分类表单：POST /api/v4/favorites/change（form: bid, class） */
export function buildFavoriteChangeForm(bid: string,
  classId: string = FAVORITE_CLASS_DEFAULT): Record<string, string> {
  return {
    'bid': bid.trim(),
    'class': classId.trim() === '' ? FAVORITE_CLASS_DEFAULT : classId.trim()
  };
}

/** 归一化批量书籍 ID 列表（trim、过滤空串、去重、保序） */
export function normalizeFavoriteBookIds(bookIds: string[]): string[] {
  const result: string[] = [];
  for (let i = 0; i < bookIds.length; i++) {
    const id: string = bookIds[i].trim();
    if (id !== '' && result.indexOf(id) < 0) {
      result.push(id);
    }
  }
  return result;
}

/**
 * 构造批量移动分类表单体（重复同名表单字段）：
 *   book_ids=66377&book_ids=66378&class=<目标分类 id 或 default>
 */
export function buildFavoriteChangeBatchFormEncoded(bookIds: string[],
  classId: string = FAVORITE_CLASS_DEFAULT): string {
  const normalizedIds: string[] = normalizeFavoriteBookIds(bookIds);
  const parts: string[] = [];
  for (let i = 0; i < normalizedIds.length; i++) {
    parts.push(`book_ids=${encodeURIComponent(normalizedIds[i])}`);
  }
  const targetClass: string = classId.trim() === '' ? FAVORITE_CLASS_DEFAULT : classId.trim();
  parts.push(`class=${encodeURIComponent(targetClass)}`);
  return parts.join('&');
}

/**
 * 构造批量删除收藏表单体（重复同名表单字段）：
 *   book_ids=66377&book_ids=66378&type=book
 */
export function buildFavoriteDeleteBatchFormEncoded(bookIds: string[],
  type: string = FAVORITE_DELETE_TYPE_BOOK): string {
  const normalizedIds: string[] = normalizeFavoriteBookIds(bookIds);
  const parts: string[] = [];
  for (let i = 0; i < normalizedIds.length; i++) {
    parts.push(`book_ids=${encodeURIComponent(normalizedIds[i])}`);
  }
  const finalType: string = type.trim() === '' ? FAVORITE_DELETE_TYPE_BOOK : type.trim();
  parts.push(`type=${encodeURIComponent(finalType)}`);
  return parts.join('&');
}

/**
 * 将书籍 ID 字符串数组归一化为正整数 Bid 列表（去重、保序），
 * 供 POST /api/v4/favorites/chapter_updates 的 JSON 请求体使用。
 */
export function normalizeChapterUpdateBids(bids: string[]): number[] {
  const result: number[] = [];
  for (let i = 0; i < bids.length; i++) {
    const raw: string = bids[i].trim();
    if (raw === '' || !/^\d+$/.test(raw)) {
      continue;
    }
    const parsed: number = Number(raw);
    if (Number.isSafeInteger(parsed) && parsed > 0 && result.indexOf(parsed) < 0) {
      result.push(parsed);
    }
  }
  return result;
}

/** 按上游上限（默认 20 项）切分章节更新检测 Bid 批次 */
export function chunkChapterUpdateBids(bids: number[],
  batchSize: number = FAVORITE_CHAPTER_UPDATES_BATCH_LIMIT): number[][] {
  const limit: number = batchSize > 0 ? Math.min(batchSize, FAVORITE_CHAPTER_UPDATES_BATCH_LIMIT)
    : FAVORITE_CHAPTER_UPDATES_BATCH_LIMIT;
  const chunks: number[][] = [];
  for (let i = 0; i < bids.length; i += limit) {
    chunks.push(bids.slice(i, i + limit));
  }
  return chunks;
}

/** 构造章节更新检测 JSON 请求体：POST /api/v4/favorites/chapter_updates */
export function buildChapterUpdatesBody(bids: number[]): Record<string, Object> {
  return { 'bids': bids };
}

/** 解析章节更新检测响应（防御式：缺 bid / 非布尔 has_update 安全忽略或归一化） */
export function parseChapterUpdates(
  envelope: RawChapterUpdatesEnvelope | undefined
): ChapterUpdateItem[] {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('章节更新检测响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status === 'bid_err') {
    const msg: string = toText(envelope.msg);
    throw new ProtocolError(msg !== '' ? msg : '章节更新检测参数错误（bid_err）');
  }
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`章节更新检测返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const raw: RawChapterUpdateItem[] = Array.isArray(envelope.data) ? envelope.data : [];
  const items: ChapterUpdateItem[] = [];
  for (let i = 0; i < raw.length; i++) {
    const entry: RawChapterUpdateItem = raw[i];
    if (entry === undefined || entry === null) {
      continue;
    }
    const bid: string = toId(entry.bid);
    if (bid === '') {
      continue;
    }
    items.push({
      bid: bid,
      hasUpdate: entry.has_update === true
    });
  }
  return items;
}

/** 防御式提取收藏列表响应中的 class_map（Bid → 自定义分类 id；未分类为空串 ""） */
export function parseAccountFavoriteClassMap(
  envelope: RawAccountFavoriteEnvelope | undefined
): Record<string, string> {
  const result: Record<string, string> = {};
  if (envelope === undefined || envelope === null) {
    return result;
  }
  const rawMap: Record<string, string> | undefined = envelope.class_map;
  if (rawMap === undefined || rawMap === null || typeof rawMap !== 'object' || Array.isArray(rawMap)) {
    return result;
  }
  const keys: string[] = Object.keys(rawMap);
  for (let i = 0; i < keys.length; i++) {
    const key: string = keys[i];
    const value: string | undefined = rawMap[key];
    if (typeof value === 'string') {
      result[key] = value;
    }
  }
  return result;
}

/** 构造账号收藏请求表单：page 必带；class 非空且非 'all' 时追加 */
export function buildFavoriteForm(page: number, classId?: string): Record<string, string> {
  const p: number = page > 0 ? page : 1;
  const form: Record<string, string> = { 'page': String(p) };
  const cls: string = (classId ?? '').trim();
  if (cls !== '' && cls !== FAVORITE_CLASS_ALL) {
    form['class'] = cls;
  }
  return form;
}

/**
 * 解析账号收藏列表。
 * - status=login → AuthRequiredError；status=error → ProtocolError；
 * - data 必须是数组（缺字段视为协议错误，绝不伪造空列表冒充「没有收藏」）；
 * - 保留服务端顺序；按 Bid 去重在 ViewModel 层做（同页可能有重复需避免 key 冲突）。
 */
export function parseAccountFavorites(envelope: RawAccountFavoriteEnvelope | undefined,
  page: number): PageInfo<Comic> {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('账号收藏响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status === 'error') {
    throw new ProtocolError('账号收藏接口返回业务错误');
  }
  const list: RawBookListItem[] | undefined = envelope.data;
  if (list === undefined) {
    throw new ProtocolError('账号收藏响应缺少 data 字段');
  }
  if (!Array.isArray(list)) {
    throw new ProtocolError('账号收藏响应 data 不是数组');
  }
  const comics: Comic[] = mapBookArray(list);
  const total: number = toFiniteNumber(envelope.count) ?? -1;
  const totalPages: number = totalPagesOf(total);
  const hasMore: boolean = resolveHasMore(page, totalPages, comics.length);
  return new PageInfo<Comic>(page, totalPages, comics, hasMore, total);
}

/** 从 JSON 文本解析账号收藏列表 */
export function parseAccountFavoritesJson(text: string, page: number): PageInfo<Comic> {
  let envelope: RawAccountFavoriteEnvelope;
  try {
    envelope = JSON.parse(text) as RawAccountFavoriteEnvelope;
  } catch (e) {
    throw new ProtocolError(`账号收藏响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  return parseAccountFavorites(envelope, page);
}

/** 解析收藏分类列表（缺 id 的条目丢弃） */
export function parseFavoriteClasses(envelope: RawFavoriteClassEnvelope | undefined): FavoriteClass[] {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('收藏分类响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`收藏分类返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const raw: RawFavoriteClass[] = Array.isArray(envelope.data) ? envelope.data : [];
  const result: FavoriteClass[] = [];
  for (let i = 0; i < raw.length; i++) {
    const id: string = toId(raw[i].id);
    if (id === '') {
      continue;
    }
    const item: FavoriteClass = new FavoriteClass();
    item.id = id;
    item.name = toText(raw[i].name);
    result.push(item);
  }
  return result;
}

/** 从 JSON 文本解析收藏分类 */
export function parseFavoriteClassesJson(text: string): FavoriteClass[] {
  let envelope: RawFavoriteClassEnvelope;
  try {
    envelope = JSON.parse(text) as RawFavoriteClassEnvelope;
  } catch (e) {
    throw new ProtocolError(`收藏分类响应不是合法 JSON: ${text.substring(0, 120)}`);
  }
  return parseFavoriteClasses(envelope);
}

// ---------------- 每日签到（POST /api/v4/signin/record & /api/v4/signin/sign） ----------------

/** 签到记录条目（仅提取连续天数，绝不读取/留存 ip 字段） */
export interface RawSignInRecordItem {
  continuous?: number;
}

/** 查询今日签到状态响应信封（注意：成功时 status 为数字 200，未登录时为字符串 'login'） */
export interface RawSignInRecordEnvelope {
  status?: number | string;
  today?: boolean;
  continuous?: number;
  data?: RawSignInRecordItem[];
}

/** 执行签到响应信封（成功 status=200，今日已签 status=500，未登录 status='login'） */
export interface RawSignInEnvelope {
  status?: number | string;
  msg?: string;
  continuous?: number;
}

/** 签到记录解析结果 */
export interface SignInRecordResult {
  today: boolean;
  continuous: number;
}

/** 签到状态 */
export type SignInStatus = 'SIGNED' | 'ALREADY_SIGNED';

/** 执行签到解析结果 */
export interface SignInResult {
  status: SignInStatus;
  continuous: number;
  message: string;
}

/** 安全解析整数（仅接受有限数字，其余返回 fallback） */
function safeInt(val: number | undefined, fallback: number): number {
  return typeof val === 'number' && Number.isFinite(val) ? Math.trunc(val) : fallback;
}

/** 解析签到记录响应（POST /api/v4/signin/record） */
export function parseSignInRecord(envelope: RawSignInRecordEnvelope | undefined): SignInRecordResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('签到记录响应为空');
  }
  if (envelope.status === 'login') {
    throw new AuthRequiredError();
  }
  if (envelope.status !== 200) {
    throw new ProtocolError(`签到记录状态异常: ${String(envelope.status ?? '')}`);
  }
  const signedToday: boolean = envelope.today === true;
  let continuous: number = safeInt(envelope.continuous, -1);
  // 未签到时服务端 continuous 返回 -1，若有历史记录则取 data[0].continuous 作为历史连续天数
  if (continuous < 0 && Array.isArray(envelope.data) && envelope.data.length > 0) {
    continuous = safeInt(envelope.data[0].continuous, 0);
  }
  return {
    today: signedToday,
    continuous: continuous > 0 ? continuous : 0
  };
}

/** 解析执行签到响应（POST /api/v4/signin/sign） */
export function parseSignInResult(envelope: RawSignInEnvelope | undefined): SignInResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('签到响应为空');
  }
  if (envelope.status === 'login') {
    throw new AuthRequiredError();
  }
  if (envelope.status === 200) {
    const continuous: number = safeInt(envelope.continuous, 0);
    return {
      status: 'SIGNED',
      continuous: continuous > 0 ? continuous : 0,
      message: continuous > 0
        ? LocalizationManager.getInstance().getString(
            $r('app.string.checkin_success_streak_fmt'),
            `签到成功，连续 ${continuous} 天`,
            continuous
          )
        : LocalizationManager.getInstance().getString(
            $r('app.string.checkin_success_today'),
            '今日签到完成'
          )
    };
  }
  if (envelope.status === 500) {
    const continuous: number = safeInt(envelope.continuous, 0);
    return {
      status: 'ALREADY_SIGNED',
      continuous: continuous > 0 ? continuous : 0,
      message: '今天已经签过到了'
    };
  }
  throw new ProtocolError(toText(envelope.msg) !== '' ? toText(envelope.msg) : '签到失败');
}

// ==================== 云端阅读进度同步与浏览历史（Phase 16B） ====================

/** 云端浏览历史固定分页大小（上游 docs/user/reading.md：每页 20 条，无 len/over） */
export const HISTORY_PAGE_SIZE: number = 20;

/** 云端阅读进度 data 字段（snake_case，上游 openapi.yaml ReadingProgress） */
export interface RawCloudReadingData {
  bid?: number | string;
  chapter_id?: number | string;
  uid?: number | string;
  updated_at?: number | string;
}

/** 读取云端阅读进度响应：GET /api/v4/sync/reading/{bid} */
export interface RawCloudReadingGetEnvelope {
  status?: string;
  has_data?: boolean;
  data?: RawCloudReadingData | null;
  msg?: string;
  sync_time?: number | string;
}

/** 上报云端阅读进度响应：POST /api/v4/sync/reading */
export interface RawCloudReadingPostEnvelope {
  status?: string;
  accepted?: boolean;
  has_data?: boolean;
  data?: RawCloudReadingData | null;
  msg?: string;
  sync_time?: number | string;
}

/** 云端浏览历史响应：POST /api/v3/history */
export interface RawCloudHistoryEnvelope {
  status?: string;
  data?: RawBookListItem[];
}

/** 清空云端浏览历史响应：POST /api/v3/history/clear */
export interface RawCloudHistoryClearEnvelope {
  status?: string;
}

/** 归一化后的云端阅读进度 */
export interface CloudReadingProgress {
  bid: string;
  chapterId: string;
  uid: string;
  /** 秒级 Unix 时间戳（0 = 缺失） */
  updatedAt: number;
}

/** 读取云端阅读进度解析结果 */
export interface CloudReadingGetResult {
  hasData: boolean;
  data: CloudReadingProgress | null;
  /** 秒级 Unix 时间戳（0 = 缺失） */
  syncTime: number;
  msg: string;
}

/** 上报云端阅读进度解析结果 */
export interface CloudReadingPostResult {
  accepted: boolean;
  hasData: boolean;
  data: CloudReadingProgress | null;
  syncTime: number;
  msg: string;
}

function parseCloudReadingData(raw: RawCloudReadingData | null | undefined): CloudReadingProgress | null {
  if (raw === undefined || raw === null || typeof raw !== 'object') {
    return null;
  }
  const chapterId: string = toId(raw.chapter_id);
  if (chapterId === '') {
    return null;
  }
  const updatedRaw: number | undefined = toFiniteNumber(raw.updated_at);
  return {
    bid: toId(raw.bid),
    chapterId: chapterId,
    uid: toId(raw.uid),
    updatedAt: updatedRaw !== undefined && updatedRaw > 0 ? Math.floor(updatedRaw) : 0
  };
}

/** 构造上报阅读进度表单：POST /api/v4/sync/reading（form: bid, chapter_id） */
export function buildReadingSyncPostForm(bid: string, chapterId: string): Record<string, string> {
  return {
    'bid': bid.trim(),
    'chapter_id': chapterId.trim()
  };
}

/** 解析 GET /api/v4/sync/reading/{bid} 响应 */
export function parseCloudReadingGet(
  envelope: RawCloudReadingGetEnvelope | undefined
): CloudReadingGetResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('云端阅读进度响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`云端阅读进度返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const syncRaw: number | undefined = toFiniteNumber(envelope.sync_time);
  const parsedData: CloudReadingProgress | null = parseCloudReadingData(envelope.data);
  const hasData: boolean = envelope.has_data === true && parsedData !== null;
  return {
    hasData: hasData,
    data: hasData ? parsedData : null,
    syncTime: syncRaw !== undefined && syncRaw > 0 ? Math.floor(syncRaw) : 0,
    msg: toText(envelope.msg)
  };
}

/** 解析 POST /api/v4/sync/reading 响应 */
export function parseCloudReadingPost(
  envelope: RawCloudReadingPostEnvelope | undefined
): CloudReadingPostResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('上报阅读进度响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`上报阅读进度返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const syncRaw: number | undefined = toFiniteNumber(envelope.sync_time);
  const parsedData: CloudReadingProgress | null = parseCloudReadingData(envelope.data);
  const hasData: boolean = envelope.has_data === true && parsedData !== null;
  return {
    accepted: envelope.accepted !== false,
    hasData: hasData,
    data: parsedData,
    syncTime: syncRaw !== undefined && syncRaw > 0 ? Math.floor(syncRaw) : 0,
    msg: toText(envelope.msg)
  };
}

/** 构造拉取云端浏览历史表单：POST /api/v3/history（form: start） */
export function buildCloudHistoryForm(start: number): Record<string, string> {
  const safeStart: number = Number.isFinite(start) && start > 0 ? Math.floor(start) : 0;
  return { 'start': String(safeStart) };
}

/**
 * 解析云端浏览历史响应：POST /api/v3/history。
 * 响应无 len / over / count 字段，以本页原始条数 >= 20 判断是否还有下一页。
 */
export function parseCloudHistory(envelope: RawCloudHistoryEnvelope | undefined,
  start: number = 0): PageInfo<Comic> {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('云端历史响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`云端历史返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const rawList: RawBookListItem[] | undefined = envelope.data;
  if (rawList === undefined) {
    throw new ProtocolError('云端历史响应缺少 data 字段');
  }
  if (!Array.isArray(rawList)) {
    throw new ProtocolError('云端历史响应 data 不是数组');
  }
  const comics: Comic[] = mapBookArray(rawList);
  const page: number = Math.floor(Math.max(0, start) / HISTORY_PAGE_SIZE) + 1;
  const hasMore: boolean = rawList.length >= HISTORY_PAGE_SIZE;
  return new PageInfo<Comic>(page, -1, comics, hasMore, -1);
}

/** 解析清空云端浏览历史响应：POST /api/v3/history/clear */
export function parseCloudHistoryClear(
  envelope: RawCloudHistoryClearEnvelope | undefined
): void {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('清空云端历史响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`清空云端历史返回未知状态: ${envelope.status ?? '(空)'}`);
  }
}

// ==================== 追更推送通知与首页随机推荐（Phase 16C） ====================

/** 推送条目原始结构（上游 openapi.yaml PushItem） */
export interface RawPushItem {
  bid?: number | string;
  create_time?: number | string;
  name?: string;
  update_id?: number | string;
}

/** 推送列表/未读推送响应（GET /api/v4/push、GET /api/v4/push/unread） */
export interface RawPushEnvelope {
  status?: string;
  data?: RawPushItem[];
  message?: string;
}

/** 标记推送已读响应（POST /api/v4/push/set/read） */
export interface RawPushReadEnvelope {
  status?: string;
}

/** 归一化后的追更推送条目 */
export interface PushNoticeItem {
  /** 作品 Bid */
  bid: string;
  /** 作品名称 */
  name: string;
  /** 封面地址（由 bid 派生） */
  cover: string;
  /** 更新 ID（字符串） */
  updateId: string;
  /** 推送创建时间（Unix 秒；0 = 缺失） */
  createTime: number;
  /** 展示日期（YYYY-MM-DD；'' = 缺失） */
  timeText: string;
  /** 是否未读（UI 与未读集合合并） */
  unread: boolean;
}

/** 随机推荐书籍响应（POST /api/v4/book/random） */
export interface RawRandomBooksEnvelope {
  status?: string;
  data?: RawBookListItem[];
}

/** 构造标记某部作品推送已读表单：POST /api/v4/push/set/read（form: comic_id） */
export function buildPushReadForm(comicId: string): Record<string, string> {
  return { 'comic_id': comicId.trim() };
}

/** 防御式解析追更推送列表（GET /api/v4/push、/api/v4/push/unread） */
export function parsePushList(envelope: RawPushEnvelope | undefined,
  defaultUnread: boolean = false): PushNoticeItem[] {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('推送列表响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`推送列表返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const raw: RawPushItem[] = Array.isArray(envelope.data) ? envelope.data : [];
  const items: PushNoticeItem[] = [];
  for (let i = 0; i < raw.length; i++) {
    const entry: RawPushItem = raw[i];
    if (entry === undefined || entry === null) {
      continue;
    }
    const bid: string = toId(entry.bid);
    if (bid === '') {
      continue;
    }
    const tsRaw: number | undefined = toFiniteNumber(entry.create_time);
    const createTime: number = tsRaw !== undefined && tsRaw > 0 ? Math.floor(tsRaw) : 0;
    items.push({
      bid: bid,
      name: toText(entry.name),
      cover: buildCoverUrl(bid),
      updateId: toId(entry.update_id),
      createTime: createTime,
      timeText: createTime > 0 ? formatTimestamp(createTime) : '',
      unread: defaultUnread
    });
  }
  return items;
}

/** 解析标记推送已读响应（POST /api/v4/push/set/read） */
export function parsePushRead(envelope: RawPushReadEnvelope | undefined): void {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('标记推送已读响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`标记推送已读返回未知状态: ${envelope.status ?? '(空)'}`);
  }
}

/** 防御式解析随机推荐书籍响应（POST /api/v4/book/random） */
export function parseRandomBooks(envelope: RawRandomBooksEnvelope | undefined): Comic[] {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('随机推荐响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`随机推荐返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const rawList: RawBookListItem[] | undefined = envelope.data;
  if (rawList === undefined) {
    throw new ProtocolError('随机推荐响应缺少 data 字段');
  }
  if (!Array.isArray(rawList)) {
    throw new ProtocolError('随机推荐响应 data 不是数组');
  }
  return mapBookArray(rawList);
}

// ==================== 徽章佩戴 / 积分流水 / 积分商店 / 装扮上传（Phase 16D） ====================

/** 积分流水固定分页大小（上游 docs/user/points.md：40 条/页） */
export const POINT_RECORD_PAGE_SIZE: number = 40;
/** 积分商店固定分页大小（上游 docs/user/store.md：40 条/页） */
export const STORE_PAGE_SIZE: number = 40;
/** 图床源站（与社区上传一致，禁止发送 NOY_SESSION） */
export const NOY_BUCKET_ORIGIN: string = 'https://bucket.noymanga.com';

/** 徽章切换响应（POST /api/v3/set_badge_show） */
export interface RawBadgeToggleEnvelope {
  status?: string;
}

/** 积分流水原始条目（value 单位为 1/100 积分） */
export interface RawPointRecordItem {
  id?: number | string;
  value?: number | string;
  time?: number | string;
  comment?: string;
}

/** 积分流水响应（POST /api/v3/point_record） */
export interface RawPointRecordEnvelope {
  status?: string;
  data?: RawPointRecordItem[];
}

/** 归一化积分流水条目 */
export interface PointRecordItem {
  id: string;
  /** 原始整数值（1/100 积分，100 = +1.00） */
  valueRaw: number;
  /** 格式化带符号积分文本（如 +1.00 / -15.00） */
  valueText: string;
  /** 秒级 Unix 时间戳 */
  time: number;
  /** 格式化日期（YYYY-MM-DD HH:mm 或 YYYY-MM-DD） */
  timeText: string;
  /** 变动说明 */
  comment: string;
}

/** 积分商店原始条目 */
export interface RawStoreItem {
  id?: number | string;
  name?: string;
  des?: string;
  image?: string;
  price?: number | string;
  amount?: number | string;
  sort?: number | string;
}

/** 积分商店列表响应（POST /api/v3/store_list） */
export interface RawStoreListEnvelope {
  status?: string;
  data?: RawStoreItem[];
  len?: number | string;
  buy?: Array<number | string>;
  time?: Record<string, number | string>;
}

/** 积分商店商品可兑换状态 */
export type StoreItemBuyState = 'available' | 'purchased' | 'active' | 'sold_out';

/** 区分 Unix 秒时间戳（2001-09-09 起）与次数型小整数持有量的阈值 */
export const STORE_OWNED_TIMESTAMP_THRESHOLD: number = 1000000000;

/** 归一化积分商店商品 */
export interface StoreProductItem {
  id: string;
  name: string;
  des: string;
  imageUrl: string;
  /** 原始价格（1/100 积分） */
  priceRaw: number;
  /** 展示价格文本（如 15.00） */
  priceText: string;
  /** 剩余库存（-1 = 不限量） */
  amount: number;
  sort: number;
  /** 账号已拥有状态值（来自 time[id]；0 = 未拥有） */
  ownedValue: number;
  /** 是否命中一次性已购列表 buy */
  isPurchased: boolean;
  /** 时效权益到期日期文本（YYYY-MM-DD）；非时间戳持有量为空串 */
  ownedUntilText: string;
}

/** 积分商店分页结果 */
export interface StoreListResult {
  items: StoreProductItem[];
  totalLen: number;
  hasMore: boolean;
  ownedMap: Record<string, number>;
  boughtIds: string[];
}

/** 判定积分商店商品当前的可兑换状态 */
export function resolveStoreItemBuyState(
  item: StoreProductItem,
  nowSec: number = Math.floor(Date.now() / 1000)
): StoreItemBuyState {
  if (item.isPurchased) {
    return 'purchased';
  }
  if (item.ownedValue >= STORE_OWNED_TIMESTAMP_THRESHOLD && item.ownedValue > nowSec) {
    return 'active';
  }
  if (item.amount === 0) {
    return 'sold_out';
  }
  return 'available';
}

/** 积分商店兑换响应（POST /api/v3/buy_store） */
export interface RawStoreBuyEnvelope {
  status?: string;
}

/** 积分商店兑换结果枚举（上游特有枚举：ok / not_found / amount / login） */
export type StoreBuyStatus = 'ok' | 'not_found' | 'amount';

/** 图床 Token 响应（POST /api/get_image_bucket_token） */
export interface RawBucketTokenEnvelope {
  status?: string;
  token?: string;
}

/** 图床头像/背景上传响应（POST /bucket/api/upload_avatar | /upload_bg） */
export interface RawBucketUploadEnvelope {
  status?: string;
}

/** 将 1/100 积分单位格式化为保留 2 位小数的文本 */
export function formatPointsFromCents(raw: number, withSign: boolean = false): string {
  const safe: number = Number.isFinite(raw) ? raw : 0;
  const display: string = (safe / 100).toFixed(2);
  if (withSign && safe > 0) {
    return `+${display}`;
  }
  return display;
}

/** 构造徽章佩戴切换表单：POST /api/v3/set_badge_show（form: id） */
export function buildBadgeToggleForm(badgeId: string): Record<string, string> {
  return { 'id': badgeId.trim() };
}

/** 解析徽章佩戴切换响应 */
export function parseBadgeToggle(envelope: RawBadgeToggleEnvelope | undefined): void {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('徽章切换响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`徽章切换返回未知状态: ${envelope.status ?? '(空)'}`);
  }
}

/** 构造积分流水请求表单：POST /api/v3/point_record（form: page） */
export function buildPointRecordForm(page: number): Record<string, string> {
  const p: number = Number.isFinite(page) && page > 0 ? Math.floor(page) : 1;
  return { 'page': String(p) };
}

/** 防御式解析积分流水响应（40 条/页，无 len/over） */
export function parsePointRecords(envelope: RawPointRecordEnvelope | undefined): PageInfo<PointRecordItem> {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('积分流水响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`积分流水返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const raw: RawPointRecordItem[] = Array.isArray(envelope.data) ? envelope.data : [];
  const items: PointRecordItem[] = [];
  for (let i = 0; i < raw.length; i++) {
    const entry: RawPointRecordItem = raw[i];
    if (entry === undefined || entry === null) {
      continue;
    }
    const id: string = toId(entry.id);
    if (id === '') {
      continue;
    }
    const valRaw: number = toFiniteNumber(entry.value) ?? 0;
    const tRaw: number = toFiniteNumber(entry.time) ?? 0;
    const timeSec: number = tRaw > 0 ? Math.floor(tRaw) : 0;
    items.push({
      id: id,
      valueRaw: valRaw,
      valueText: formatPointsFromCents(valRaw, true),
      time: timeSec,
      timeText: timeSec > 0 ? formatTimestamp(timeSec) : '',
      comment: toText(entry.comment)
    });
  }
  return new PageInfo<PointRecordItem>(1, -1, items, raw.length >= POINT_RECORD_PAGE_SIZE, -1);
}

/** 解析商品图片 URL（相对路径拼图床根地址） */
function resolveStoreImageUrl(raw: string): string {
  const clean: string = raw.trim();
  if (clean === '') {
    return '';
  }
  if (clean.startsWith('http://') || clean.startsWith('https://')) {
    return clean;
  }
  return `${NOY_BUCKET_ORIGIN}${clean.startsWith('/') ? clean : '/' + clean}`;
}

/** 构造积分商店请求表单：POST /api/v3/store_list（form: page） */
export function buildStoreListForm(page: number): Record<string, string> {
  const p: number = Number.isFinite(page) && page > 0 ? Math.floor(page) : 1;
  return { 'page': String(p) };
}

/** 防御式解析积分商店列表响应（跳过 time 中的非数字键如 uid） */
export function parseStoreList(envelope: RawStoreListEnvelope | undefined,
  page: number = 1): StoreListResult {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('积分商店响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status !== 'ok') {
    throw new ProtocolError(`积分商店返回未知状态: ${envelope.status ?? '(空)'}`);
  }
  const ownedMap: Record<string, number> = {};
  if (envelope.time !== undefined && envelope.time !== null &&
    typeof envelope.time === 'object' && !Array.isArray(envelope.time)) {
    const keys: string[] = Object.keys(envelope.time);
    for (let i = 0; i < keys.length; i++) {
      const k: string = keys[i];
      if (!/^\d+$/.test(k)) {
        continue; // 跳过 uid 等非商品 ID 键
      }
      const v: number | undefined = toFiniteNumber(envelope.time[k]);
      ownedMap[k] = v !== undefined && v > 0 ? Math.floor(v) : 0;
    }
  }
  const boughtIds: string[] = [];
  const boughtMap: Record<string, boolean> = {};
  if (Array.isArray(envelope.buy)) {
    for (let i = 0; i < envelope.buy.length; i++) {
      const bid: string = toId(envelope.buy[i]).trim();
      if (bid !== '' && boughtMap[bid] !== true) {
        boughtMap[bid] = true;
        boughtIds.push(bid);
      }
    }
  }
  const raw: RawStoreItem[] = Array.isArray(envelope.data) ? envelope.data : [];
  const items: StoreProductItem[] = [];
  for (let i = 0; i < raw.length; i++) {
    const entry: RawStoreItem = raw[i];
    if (entry === undefined || entry === null) {
      continue;
    }
    const id: string = toId(entry.id);
    if (id === '') {
      continue;
    }
    const priceRaw: number = toFiniteNumber(entry.price) ?? 0;
    const amountRaw: number | undefined = toFiniteNumber(entry.amount);
    const sortRaw: number = toFiniteNumber(entry.sort) ?? 0;
    const ownedValue: number = ownedMap[id] ?? 0;
    const isPurchased: boolean = boughtMap[id] === true;
    const ownedUntilText: string =
      ownedValue >= STORE_OWNED_TIMESTAMP_THRESHOLD ? formatTimestamp(ownedValue) : '';
    items.push({
      id: id,
      name: toText(entry.name),
      des: toText(entry.des),
      imageUrl: resolveStoreImageUrl(toText(entry.image)),
      priceRaw: priceRaw,
      priceText: formatPointsFromCents(priceRaw, false),
      amount: amountRaw !== undefined ? Math.floor(amountRaw) : -1,
      sort: Math.floor(sortRaw),
      ownedValue: ownedValue,
      isPurchased: isPurchased,
      ownedUntilText: ownedUntilText
    });
  }
  items.sort((a: StoreProductItem, b: StoreProductItem): number => a.sort - b.sort);
  const totalLen: number = toFiniteNumber(envelope.len) ?? items.length;
  const hasMore: boolean = totalLen > page * STORE_PAGE_SIZE || raw.length >= STORE_PAGE_SIZE;
  return {
    items: items,
    totalLen: Math.max(0, Math.floor(totalLen)),
    hasMore: hasMore,
    ownedMap: ownedMap,
    boughtIds: boughtIds
  };
}

/** 构造兑换商品表单：POST /api/v3/buy_store（form: id） */
export function buildStoreBuyForm(productId: string): Record<string, string> {
  return { 'id': productId.trim() };
}

/** 解析积分商店兑换响应（特有枚举：ok / not_found / amount / login） */
export function parseStoreBuy(envelope: RawStoreBuyEnvelope | undefined): StoreBuyStatus {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('兑换商品响应为空');
  }
  ensureAuthorized(envelope.status);
  if (envelope.status === 'ok') {
    return 'ok';
  }
  if (envelope.status === 'not_found') {
    return 'not_found';
  }
  if (envelope.status === 'amount') {
    return 'amount';
  }
  throw new ProtocolError(`兑换商品返回未知状态: ${envelope.status ?? '(空)'}`);
}

/** 解析图床 Token 响应（POST /api/get_image_bucket_token） */
export function parseBucketToken(envelope: RawBucketTokenEnvelope | undefined): string {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('图床 token 响应为空');
  }
  ensureAuthorized(envelope.status);
  const token: string = toText(envelope.token).trim();
  if (token === '') {
    throw new ProtocolError('未能获取有效的图床 token');
  }
  return token;
}

/** 解析图床头像/背景上传响应（错误码含 size / ext / token_error / token_format_error） */
export function parseBucketUpload(envelope: RawBucketUploadEnvelope | undefined): void {
  if (envelope === undefined || envelope === null) {
    throw new ProtocolError('图床上传响应为空');
  }
  if (envelope.status === 'ok') {
    return;
  }
  throw new ProtocolError(`上传失败: ${envelope.status ?? 'unknown'}`);
}

/** 构造图床上传专用请求头（严禁携带 Cookie / NOY_SESSION） */
export function buildBucketUploadHeaders(): Record<string, string> {
  return {
    'origin': 'https://noymanga.com',
    'referer': 'https://noymanga.com/'
  };
}

// ==================== Phase 17A：流媒体协议层 ====================

/** 服务端返回的流媒体无权限状态值（严禁按会话失效/登出处理） */
const STATUS_NO_ACCESS: string = 'noAccess';

/**
 * 统一校验流媒体接口 status：
 * - `noAccess` → StreamNoAccessError（账号未开通「Noy 流媒體」，不得触发登出）；
 * - `login` → AuthRequiredError（经 ensureAuthorized 抛出，供上层触发会话过期广播）。
 */
function ensureStreamAccessible(status: string | undefined): void {
  if (status === STATUS_NO_ACCESS) {
    throw new StreamNoAccessError();
  }
  ensureAuthorized(status);
}

/** POST /api/v3/stream_list 响应结构 */
export interface RawStreamListEnvelope {
  status?: string;
  data?: RawStreamItem[];
  len?: number | string;
}

/** stream_info.data.series[] 单集原始结构 */
export interface RawStreamEpisode {
  id?: number | string;
  sid?: number | string;
  path?: string;
  sort?: number | string;
  created_at?: string | number;
}

/** stream_info.data 原始详情结构 */
export interface RawStreamDetail {
  sid?: number | string;
  version?: number | string;
  name?: string;
  des?: string;
  tags?: string;
  count?: number | string;
  up_time?: number | string;
  f?: boolean | number | string;
  views?: number | string;
  favorites?: number | string;
  domain?: string;
  series?: RawStreamEpisode[];
}

/** POST /api/v3/stream_info 响应结构 */
export interface RawStreamInfoEnvelope {
  status?: string;
  data?: RawStreamDetail;
}

/** POST /api/v3/get_stream_hash 响应结构 */
export interface RawStreamHashEnvelope {
  status?: string;
  hash?: string;
}

/** POST /api/v3/stream_toggle_fav 响应结构 */
export interface RawStreamStatusEnvelope {
  status?: string;
}

/** POST /api/v4/favorites/stream/get 响应结构 */
export interface RawStreamFavoritesEnvelope {
  status?: string;
  count?: number | string;
  data?: RawStreamItem[];
}

function normalizePositivePage(page: number): number {
  return Number.isFinite(page) && page > 0 ? Math.floor(page) : 1;
}

function normalizeStreamAll(streamAll?: string): string {
  const trimmed: string = streamAll !== undefined ? streamAll.trim() : '';
  return trimmed !== '' ? trimmed : '1';
}

/** 构造流媒体列表表单：page=${p}&stream_all=1 */
export function buildStreamListForm(page: number, streamAll?: string): string {
  const p: number = normalizePositivePage(page);
  const allFlag: string = normalizeStreamAll(streamAll);
  return `page=${p}&stream_all=${encodeURIComponent(allFlag)}`;
}

/** 构造流媒体详情表单：sid=...&stream_all=1（仅当 version > 0 时附带 &version=...） */
export function buildStreamInfoForm(sid: string, version?: number, streamAll?: string): string {
  const cleanSid: string = sid.trim();
  const allFlag: string = normalizeStreamAll(streamAll);
  let form: string = `sid=${encodeURIComponent(cleanSid)}&stream_all=${encodeURIComponent(allFlag)}`;
  if (version !== undefined && Number.isFinite(version) && version > 0) {
    form += `&version=${encodeURIComponent(String(Math.floor(version)))}`;
  }
  return form;
}

/** 构造流媒体 hash 表单：sid=...&page=... */
export function buildStreamHashForm(sid: string, page: number): string {
  const cleanSid: string = sid.trim();
  const p: number = normalizePositivePage(page);
  return `sid=${encodeURIComponent(cleanSid)}&page=${p}`;
}

/** 构造流媒体收藏切换表单：sid=... */
export function buildStreamToggleFavForm(sid: string): string {
  return `sid=${encodeURIComponent(sid.trim())}`;
}

/** 构造流媒体收藏列表表单：page=...&stream_all=1 */
export function buildStreamFavoritesForm(page: number, streamAll?: string): string {
  const p: number = normalizePositivePage(page);
  const allFlag: string = normalizeStreamAll(streamAll);
  return `page=${p}&stream_all=${encodeURIComponent(allFlag)}`;
}

/**
 * 拼装流媒体播放直链（Phase 17-0 实测确认）：
 * - 校验 domain 以 http:// 或 https:// 开头且 path 非空；
 * - 去除 domain 尾部 `/`，确保 path 以 `/` 开头；
 * - 若 path 尚未包含 `%XX` 百分号编码则执行 encodeURI 并保留 `/`、`[`、`]`；
 *   若已编码则避免双重编码；
 * - **严禁**拼接 `?hash=` 或任何 Cookie 参数。
 */
export function buildStreamPlayUrl(domain: string, path: string): string {
  const trimmedDomain: string = typeof domain === 'string' ? domain.trim() : '';
  const trimmedPath: string = typeof path === 'string' ? path.trim() : '';
  if (!/^https?:\/\/[^/\s]+/i.test(trimmedDomain) || trimmedPath === '') {
    return '';
  }
  const cleanDomain: string = trimmedDomain.replace(/\/+$/, '');
  const normalizedPath: string = trimmedPath.startsWith('/') ? trimmedPath : `/${trimmedPath}`;
  const encodedPath: string = /%[0-9A-Fa-f]{2}/.test(normalizedPath)
    ? normalizedPath
    : encodeURI(normalizedPath).replace(/%5B/gi, '[').replace(/%5D/gi, ']');
  return `${cleanDomain}${encodedPath}`;
}

/**
 * 从剧集文件路径提取简洁可读标题：
 * - 优先识别 `第01集`/`第 13.5 話`、`EP01`/`EP 13.5`、`- 01`/`- 13.5` 等集号，
 *   统一格式化为 `第 XX 集`；
 * - 无法识别时回退为 `sort > 0 ? '第 ' + sort + ' 集' : 去掉扩展名后的文件名`。
 */
export function formatStreamEpisodeTitle(path: string, sort: number): string {
  const trimmed: string = typeof path === 'string' ? path.trim() : '';
  const slashIdx: number = trimmed.lastIndexOf('/');
  const fileName: string = slashIdx >= 0 ? trimmed.substring(slashIdx + 1) : trimmed;
  const stem: string = fileName.replace(/\.[a-zA-Z0-9]{2,5}$/, '').trim();

  const cnMatch: RegExpMatchArray | null = stem.match(/第\s*(\d+(?:\.\d+)?)\s*[集話话]/);
  if (cnMatch !== null && cnMatch[1] !== undefined) {
    return `第 ${cnMatch[1]} 集`;
  }
  const epMatch: RegExpMatchArray | null =
    stem.match(/(?:^|[\s\[\(._-])EP\.?\s*(\d+(?:\.\d+)?)(?=$|[\s\]\)._-])/i);
  if (epMatch !== null && epMatch[1] !== undefined) {
    return `第 ${epMatch[1]} 集`;
  }
  const dashMatch: RegExpMatchArray | null =
    stem.match(/-\s*(\d+(?:\.\d+)?)(?=$|[\s\[\(._])/);
  if (dashMatch !== null && dashMatch[1] !== undefined) {
    return `第 ${dashMatch[1]} 集`;
  }

  if (Number.isFinite(sort) && sort > 0) {
    return `第 ${sort} 集`;
  }
  return stem;
}

/** 解析流媒体列表响应（POST /api/v3/stream_list） */
export function parseStreamList(raw: RawStreamListEnvelope | null | undefined,
  page: number): StreamListResult {
  if (raw === undefined || raw === null) {
    throw new ProtocolError('流媒体列表响应为空');
  }
  ensureStreamAccessible(raw.status);
  if (raw.status !== 'ok') {
    throw new ProtocolError(`流媒体列表返回未知状态: ${raw.status ?? '(空)'}`);
  }
  const p: number = normalizePositivePage(page);
  const items: StreamItem[] = mapStreamList(raw.data);
  const totalRaw: number | undefined = toFiniteNumber(raw.len);
  const total: number = totalRaw !== undefined && totalRaw >= 0 ? Math.floor(totalRaw) : items.length;
  const hasMore: boolean = totalRaw !== undefined && totalRaw > 0
    ? (items.length > 0 && p * NOY_PAGE_SIZE < total)
    : items.length >= NOY_PAGE_SIZE;
  return new StreamListResult(items, total, p, hasMore);
}

/** 解析流媒体详情响应（POST /api/v3/stream_info），剧集按 sort 升序排列 */
export function parseStreamInfo(raw: RawStreamInfoEnvelope | null | undefined): StreamDetail {
  if (raw === undefined || raw === null) {
    throw new ProtocolError('流媒体详情响应为空');
  }
  ensureStreamAccessible(raw.status);
  if (raw.status !== 'ok') {
    throw new ProtocolError(`流媒体详情返回未知状态: ${raw.status ?? '(空)'}`);
  }
  const d: RawStreamDetail | undefined = raw.data;
  if (d === undefined || d === null) {
    throw new ProtocolError('流媒体详情缺少 data 字段');
  }
  const sid: string = toId(d.sid);
  if (sid === '') {
    throw new ProtocolError('流媒体详情缺少有效的 sid');
  }
  const detail: StreamDetail = new StreamDetail();
  detail.id = sid;
  detail.version = toNumber(d.version);
  detail.title = toText(d.name);
  detail.description = toText(d.des);
  detail.tags = toText(d.tags);
  detail.cover = `${NOY_STREAM_ORIGIN}/${sid}/cover.webp`;
  detail.views = toNumber(d.views);
  detail.favorites = toNumber(d.favorites);
  detail.count = toNumber(d.count);
  detail.favorited = d.f === true || d.f === 1 || d.f === '1' || d.f === 'true';
  detail.updatedAt = formatTimestamp(d.up_time);
  detail.domain = toText(d.domain);

  const episodes: StreamEpisode[] = [];
  if (Array.isArray(d.series)) {
    for (let i = 0; i < d.series.length; i++) {
      const entry: RawStreamEpisode = d.series[i];
      if (entry === undefined || entry === null) {
        continue;
      }
      const epPath: string = toText(entry.path);
      if (epPath.trim() === '') {
        continue;
      }
      const ep: StreamEpisode = new StreamEpisode();
      ep.id = toNumber(entry.id);
      const epSid: string = toId(entry.sid);
      ep.sid = epSid !== '' ? epSid : sid;
      ep.path = epPath;
      ep.sort = toNumber(entry.sort);
      ep.createdAt = typeof entry.created_at === 'string'
        ? entry.created_at
        : formatTimestamp(entry.created_at);
      ep.displayTitle = formatStreamEpisodeTitle(ep.path, ep.sort);
      episodes.push(ep);
    }
  }
  episodes.sort((a: StreamEpisode, b: StreamEpisode): number => {
    if (a.sort !== b.sort) {
      return a.sort - b.sort;
    }
    return a.id - b.id;
  });
  detail.series = episodes;
  return detail;
}

/** 解析流媒体 hash 响应（POST /api/v3/get_stream_hash） */
export function parseStreamHash(raw: RawStreamHashEnvelope | null | undefined): string {
  if (raw === undefined || raw === null) {
    throw new ProtocolError('流媒体 hash 响应为空');
  }
  ensureStreamAccessible(raw.status);
  if (raw.status !== 'ok') {
    throw new ProtocolError(`流媒体 hash 返回未知状态: ${raw.status ?? '(空)'}`);
  }
  const hash: string = toText(raw.hash).trim();
  if (hash === '') {
    throw new ProtocolError('流媒体 hash 为空');
  }
  return hash;
}

/** 解析流媒体收藏切换响应（POST /api/v3/stream_toggle_fav） */
export function parseStreamToggleFav(raw: RawStreamStatusEnvelope | null | undefined): boolean {
  if (raw === undefined || raw === null) {
    throw new ProtocolError('流媒体收藏操作响应为空');
  }
  ensureStreamAccessible(raw.status);
  if (raw.status === 'ok') {
    return true;
  }
  throw new ProtocolError(`流媒体收藏操作返回未知状态: ${raw.status ?? '(空)'}`);
}

/** 解析流媒体收藏列表响应（POST /api/v4/favorites/stream/get） */
export function parseStreamFavorites(raw: RawStreamFavoritesEnvelope | null | undefined,
  page: number): StreamListResult {
  if (raw === undefined || raw === null) {
    throw new ProtocolError('流媒体收藏列表响应为空');
  }
  ensureStreamAccessible(raw.status);
  if (raw.status !== 'ok') {
    throw new ProtocolError(`流媒体收藏列表返回未知状态: ${raw.status ?? '(空)'}`);
  }
  const p: number = normalizePositivePage(page);
  const items: StreamItem[] = mapStreamList(raw.data);
  const totalRaw: number | undefined = toFiniteNumber(raw.count);
  const total: number = totalRaw !== undefined && totalRaw >= 0 ? Math.floor(totalRaw) : items.length;
  const hasMore: boolean = totalRaw !== undefined && totalRaw > 0
    ? (items.length > 0 && p * NOY_PAGE_SIZE < total)
    : items.length >= NOY_PAGE_SIZE;
  return new StreamListResult(items, total, p, hasMore);
}
