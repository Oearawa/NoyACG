/**
 * StreamDetail.ets —— 流媒体详情、剧集与分页列表数据模型（Phase 17A）
 *
 * 严格遵循 ArkUI V2（@ObservedV2 / @Trace）与 ArkTS 静态类型约束；
 * 仅描述服务端业务数据与前端展示辅助字段，不携带任何 Cookie / 会话信息。
 */
import { StreamItem } from './HomeFeed';

/** 单个剧集条目（对应 stream_info.data.series[]） */
@ObservedV2
export class StreamEpisode {
  /** 剧集主键 ID */
  @Trace id: number = 0;
  /** 所属番剧 ID（sid） */
  @Trace sid: string = '';
  /** 媒体相对路径（如 /d/147/[ANi] ... - 13.5 [1080P]...[MP4].mp4） */
  @Trace path: string = '';
  /** 集号排序字段（升序） */
  @Trace sort: number = 0;
  /** 创建时间（服务端原始文本或格式化文本） */
  @Trace createdAt: string = '';
  /** 经清洗生成的简洁展示名（如「第 13.5 集」或文件名去标签标题） */
  @Trace displayTitle: string = '';

  constructor() {
  }
}

/** 番剧 / 流媒体详情（对应 POST /api/v3/stream_info） */
@ObservedV2
export class StreamDetail {
  /** 剧集 ID（sid） */
  @Trace id: string = '';
  /** 剧集版本号 */
  @Trace version: number = 0;
  /** 剧名（name） */
  @Trace title: string = '';
  /** 简介（des） */
  @Trace description: string = '';
  /** 标签（tags，逗号分隔） */
  @Trace tags: string = '';
  /** 封面地址（${NOY_STREAM_ORIGIN}/${sid}/cover.webp） */
  @Trace cover: string = '';
  /** 播放量（views） */
  @Trace views: number = 0;
  /** 收藏数（favorites） */
  @Trace favorites: number = 0;
  /** 总集数（count） */
  @Trace count: number = 0;
  /** 当前用户是否收藏（f） */
  @Trace favorited: boolean = false;
  /** 最后更新时间（up_time 格式化结果） */
  @Trace updatedAt: string = '';
  /** 媒体 CDN 域名（如 https://stream-box.noyteam.online） */
  @Trace domain: string = '';
  /** 剧集列表（已按 sort 升序排列） */
  @Trace series: StreamEpisode[] = [];

  constructor() {
  }
}

/** 流媒体分页列表结果（对应 stream_list / favorites/stream/get） */
export class StreamListResult {
  items: StreamItem[] = [];
  total: number = 0;
  page: number = 1;
  hasMore: boolean = false;

  constructor(items: StreamItem[] = [], total: number = 0, page: number = 1, hasMore: boolean = false) {
    this.items = items;
    this.total = total;
    this.page = page;
    this.hasMore = hasMore;
  }
}
