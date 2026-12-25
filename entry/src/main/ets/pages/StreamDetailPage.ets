/**
 * StreamDetailPage.ets —— 动画详情与选集页面（Phase 17B）
 *
 * 使用 HdsNavDestination + 宽屏 ThemeDims.CONTENT_MAX_WIDTH 居中布局：
 * - 正常态：封面、剧名、播放/收藏/集数统计、标签胶囊、可展开简介、收藏按钮、分集网格
 * - 分集点击通过 buildStreamPlayUrl 校验地址，Phase 17B 先拉起外部播放器试播（Phase 17C 替换为 StreamPlayerPage）
 * - 无权限态（StreamNoAccessError）：引导前往积分商店开通「Noy 流媒體」或重新检查
 * - 未登录态（AuthRequiredError）：引导跳转登录页
 */
import { HdsNavDestination } from '@kit.UIDesignKit';
import { hdsTitleBarStyle } from '../utils/HdsMaterialPolicy';
import { StreamDetail, StreamEpisode } from '../model/StreamDetail';
import { StreamDetailRouteParam, StreamPlayerRouteParam, normalizeStreamSid } from '../model/NavParams';
import { ROUTE_LOGIN, ROUTE_POINTS_STORE, ROUTE_STREAM_PLAYER } from '../model/ProfileMenu';
import { StreamDetailViewModel } from '../viewmodel/StreamDetailViewModel';
import { buildStreamPlayUrl } from '../source/NoyAcgProtocol';
import {
  StreamHistoryStore,
  StreamProgressRecord,
  normalizeResumePosition
} from '../utils/StreamHistoryStore';
import { formatPlayerTime } from '../utils/StreamPlayerController';
import { MangaImage } from '../components/MangaImage';
import { EmptyState, ErrorState, LoadingState } from '../components/StatusViews';
import { ThemeColors, ThemeDims, ThemeFonts } from '../utils/Theme';
import { formatCount } from '../utils/Format';
import { LocalizationManager } from '../utils/LocalizationManager';
import { Logger } from '../utils/Logger';

const TAG: string = 'StreamDetailPage';

@ComponentV2
export struct StreamDetailPage {
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  @Param sid: string = '';
  @Param version: number = 0;
  @Param initialTitle: string = '';
  @Param initialCover: string = '';

  @Local private vm: StreamDetailViewModel = new StreamDetailViewModel();
  @Local private lm: LocalizationManager = LocalizationManager.getInstance();
  @Local private descExpanded: boolean = false;
  @Local private savedProgress: StreamProgressRecord | null = null;

  aboutToAppear(): void {
    void this.vm.load(this.sid, this.version > 0 ? this.version : undefined);
    void this.loadSavedProgress();
  }

  private async loadSavedProgress(): Promise<void> {
    const cleanSid: string = normalizeStreamSid(this.sid);
    if (cleanSid === '') {
      this.savedProgress = null;
      return;
    }
    this.savedProgress = await StreamHistoryStore.get(cleanSid);
  }

  private pageTitle(): string {
    if (this.vm.detail !== null && this.vm.detail.title !== '') {
      return this.vm.detail.title;
    }
    if (this.initialTitle.trim() !== '') {
      return this.initialTitle.trim();
    }
    return this.lm.getString($r('app.string.stream_detail_title'), '动画详情');
  }

  private tagList(detail: StreamDetail): string[] {
    if (detail.tags.trim() === '') {
      return [];
    }
    const raw: string[] = detail.tags.split(',');
    const result: string[] = [];
    for (let i = 0; i < raw.length; i++) {
      const t: string = raw[i].trim();
      if (t !== '' && result.indexOf(t) < 0) {
        result.push(t);
      }
    }
    return result;
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2200 });
    } catch (e) {
      Logger.warn(TAG, `Toast 展示失败: ${(e as Error).message}`);
    }
  }

  /**
   * 统一分集播放入口（Phase 17C）：
   * - 校验并拼装 CDN 直链（严禁携带 NOY_SESSION Cookie）；
   * - 空直链提示暂不支持旧版流媒体格式；
   * - 有效直链跳转原生播放器 StreamPlayerPage。
   */
  private openEpisode(ep: StreamEpisode): void {
    const detail: StreamDetail | null = this.vm.detail;
    if (detail === null) {
      return;
    }
    const url: string = buildStreamPlayUrl(detail.domain, ep.path);
    if (url === '') {
      this.showToast(this.lm.getString(
        $r('app.string.stream_legacy_unsupported'),
        '暂不支持旧版流媒体格式'
      ));
      return;
    }
    let epIndex: number = 0;
    for (let i = 0; i < detail.series.length; i++) {
      if (detail.series[i].id === ep.id && detail.series[i].path === ep.path) {
        epIndex = i;
        break;
      }
    }
    const displayTitle: string = detail.title !== '' ? detail.title : this.initialTitle;
    this.pageStack.pushPathByName(
      ROUTE_STREAM_PLAYER,
      new StreamPlayerRouteParam(detail.id, displayTitle, detail.domain, detail.series.slice(), epIndex, 0)
    );
  }

  private episodeDisplayLabel(ep: StreamEpisode, fallbackIndex: number): string {
    if (ep.displayTitle !== '') {
      return ep.displayTitle;
    }
    if (ep.sort > 0) {
      return `第 ${ep.sort} 集`;
    }
    return `第 ${fallbackIndex + 1} 集`;
  }

  private resumeButtonLabel(detail: StreamDetail): string {
    const rec: StreamProgressRecord | null = this.savedProgress;
    if (rec !== null && rec.episodeIndex >= 0 && rec.episodeIndex < detail.series.length) {
      const ep: StreamEpisode = detail.series[rec.episodeIndex];
      const epLabel: string = this.episodeDisplayLabel(ep, rec.episodeIndex);
      const resumeMs: number = normalizeResumePosition(rec.positionMs, rec.durationMs);
      if (resumeMs > 0) {
        return this.lm.getString(
          $r('app.string.stream_resume_play_fmt'),
          '继续播放 · %1$s %2$s',
          epLabel,
          formatPlayerTime(resumeMs)
        );
      }
      return this.lm.getString(
        $r('app.string.stream_restart_episode_fmt'),
        '从头播放 · %s',
        epLabel
      );
    }
    const firstLabel: string = detail.series.length > 0
      ? this.episodeDisplayLabel(detail.series[0], 0)
      : '第 1 集';
    return this.lm.getString(
      $r('app.string.stream_start_first_episode'),
      '开始播放 · %s',
      firstLabel
    );
  }

  private handleResumePlay(detail: StreamDetail): void {
    if (detail.series.length === 0) {
      return;
    }
    const rec: StreamProgressRecord | null = this.savedProgress;
    let targetIndex: number = 0;
    let targetPositionMs: number = 0;
    if (rec !== null && rec.episodeIndex >= 0 && rec.episodeIndex < detail.series.length) {
      targetIndex = rec.episodeIndex;
      targetPositionMs = normalizeResumePosition(rec.positionMs, rec.durationMs);
    }
    const targetEp: StreamEpisode = detail.series[targetIndex];
    const url: string = buildStreamPlayUrl(detail.domain, targetEp.path);
    if (url === '') {
      this.showToast(this.lm.getString(
        $r('app.string.stream_legacy_unsupported'),
        '暂不支持旧版流媒体格式'
      ));
      return;
    }
    const displayTitle: string = detail.title !== '' ? detail.title : this.initialTitle;
    this.pageStack.pushPathByName(
      ROUTE_STREAM_PLAYER,
      new StreamPlayerRouteParam(
        detail.id,
        displayTitle,
        detail.domain,
        detail.series.slice(),
        targetIndex,
        targetPositionMs
      )
    );
  }

  private handleToggleFavorite(): void {
    void this.vm.toggleFavorite().then((ok: boolean) => {
      if (!ok && this.vm.needsStreamAccess) {
        this.showToast(this.lm.getString($r('app.string.stream_no_access_title'), '需要流媒体权限'));
      } else if (!ok && this.vm.errorMessage !== '') {
        this.showToast(this.vm.errorMessage);
      }
    });
  }

  build() {
    HdsNavDestination() {
      Column() {
        if (this.vm.isLoading && this.vm.detail === null) {
          LoadingState()
        } else if (this.vm.needsStreamAccess) {
          this.NoAccessState()
        } else if (this.vm.needsLogin) {
          this.LoginState()
        } else if (this.vm.errorMessage !== '' && this.vm.detail === null) {
          ErrorState({
            message: this.vm.errorMessage,
            retry: (): void => {
              void this.vm.load(this.sid, this.version > 0 ? this.version : undefined);
            }
          })
        } else if (this.vm.detail !== null) {
          this.DetailContent(this.vm.detail)
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(ThemeColors.BG)
    }
    .withTheme({ enableThemeColorMode: true })
    .titleBar({
      avoidLayoutSafeArea: true,
      enableComponentSafeArea: true,
      content: { title: { mainTitle: this.pageTitle() } },
      style: hdsTitleBarStyle()
    })
    .onShown(() => {
      void this.loadSavedProgress();
    })
    .backgroundColor(ThemeColors.BG)
  }

  @Builder
  NoAccessState() {
    Column({ space: 14 }) {
      SymbolGlyph($r('sys.symbol.lock'))
        .fontSize(42)
        .fontColor([ThemeColors.PRIMARY])
      Text($r('app.string.stream_no_access_title'))
        .fontSize(ThemeFonts.TITLE_SECTION)
        .fontWeight(FontWeight.Bold)
        .fontColor(ThemeColors.TEXT_STRONG)
        .textAlign(TextAlign.Center)
      Text($r('app.string.stream_no_access_desc'))
        .fontSize(ThemeFonts.BODY_SMALL)
        .fontColor(ThemeColors.TEXT_SECONDARY)
        .textAlign(TextAlign.Center)
        .lineHeight(20)
        .constraintSize({ maxWidth: 320 })
      Row({ space: 12 }) {
        Button($r('app.string.stream_go_points_store'))
          .backgroundColor(ThemeColors.PRIMARY)
          .fontColor(ThemeColors.ON_PRIMARY)
          .height(40)
          .onClick(() => {
            this.pageStack.pushPathByName(ROUTE_POINTS_STORE, null);
          })
        Button($r('app.string.stream_recheck_access'))
          .backgroundColor(ThemeColors.SURFACE)
          .fontColor(ThemeColors.TEXT_STRONG)
          .height(40)
          .onClick(() => {
            void this.vm.load(this.sid, this.version > 0 ? this.version : undefined);
          })
      }
      .margin({ top: 6 })
    }
    .width('100%')
    .layoutWeight(1)
    .padding(24)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  LoginState() {
    Column({ space: 14 }) {
      SymbolGlyph($r('sys.symbol.person'))
        .fontSize(42)
        .fontColor([ThemeColors.TEXT_MUTED])
      Text($r('app.string.stream_login_prompt'))
        .fontSize(ThemeFonts.BODY)
        .fontColor(ThemeColors.TEXT_SECONDARY)
        .textAlign(TextAlign.Center)
      Button($r('app.string.common_go_login'))
        .backgroundColor(ThemeColors.PRIMARY)
        .fontColor(ThemeColors.ON_PRIMARY)
        .height(40)
        .onClick(() => {
          this.pageStack.pushPathByName(ROUTE_LOGIN, null);
        })
    }
    .width('100%')
    .layoutWeight(1)
    .padding(24)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  DetailContent(detail: StreamDetail) {
    Scroll() {
      Column({ space: 16 }) {
        // 头部信息卡
        Column({ space: 14 }) {
          Row({ space: 14 }) {
            MangaImage({
              imageUrl: detail.cover !== '' ? detail.cover : this.initialCover,
              coverFill: true
            })
              .width(108)
              .height(144)
              .borderRadius(12)
              .clip(true)
              .backgroundColor(ThemeColors.SURFACE)

            Column({ space: 8 }) {
              Text(detail.title !== '' ? detail.title : this.initialTitle)
                .fontSize(18)
                .fontWeight(FontWeight.Bold)
                .fontColor(ThemeColors.TEXT_STRONG)
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')

              Row({ space: 12 }) {
                if (detail.views > 0) {
                  Row({ space: 3 }) {
                    SymbolGlyph($r('sys.symbol.eye'))
                      .fontSize(12)
                      .fontColor([ThemeColors.TEXT_SECONDARY])
                    Text(formatCount(detail.views))
                      .fontSize(12)
                      .fontColor(ThemeColors.TEXT_SECONDARY)
                  }
                }
                Row({ space: 3 }) {
                  SymbolGlyph($r('sys.symbol.heart_fill'))
                    .fontSize(12)
                    .fontColor([detail.favorited ? ThemeColors.PRIMARY : ThemeColors.TEXT_SECONDARY])
                  Text(formatCount(detail.favorites))
                    .fontSize(12)
                    .fontColor(ThemeColors.TEXT_SECONDARY)
                }
                if (detail.count > 0 || detail.series.length > 0) {
                  Text(this.lm.getString(
                    $r('app.string.stream_episodes_count_fmt'),
                    '%d 集',
                    detail.count > 0 ? detail.count : detail.series.length
                  ))
                    .fontSize(12)
                    .fontColor(ThemeColors.TEXT_SECONDARY)
                }
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              if (detail.updatedAt !== '') {
                Text(detail.updatedAt)
                  .fontSize(11)
                  .fontColor(ThemeColors.TEXT_MUTED)
              }

              Blank()

              Row({ space: 8 }) {
                if (detail.series.length > 0) {
                  Button(this.resumeButtonLabel(detail))
                    .height(34)
                    .fontSize(12)
                    .backgroundColor(ThemeColors.PRIMARY)
                    .fontColor(ThemeColors.ON_PRIMARY)
                    .constraintSize({ maxWidth: 168 })
                    .onClick(() => {
                      this.handleResumePlay(detail);
                    })
                }
                Button(detail.favorited
                  ? $r('app.string.stream_action_favorited')
                  : $r('app.string.stream_action_favorite'))
                  .height(34)
                  .fontSize(13)
                  .enabled(!this.vm.isTogglingFavorite)
                  .backgroundColor(detail.favorited ? ThemeColors.SURFACE : ThemeColors.PRIMARY)
                  .fontColor(detail.favorited ? ThemeColors.TEXT_STRONG : ThemeColors.ON_PRIMARY)
                  .onClick(() => {
                    this.handleToggleFavorite();
                  })
              }
              .width('100%')
            }
            .layoutWeight(1)
            .height(144)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)

          // 标签胶囊
          if (this.tagList(detail).length > 0) {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.tagList(detail), (tag: string) => {
                Text(tag)
                  .fontSize(12)
                  .fontColor(ThemeColors.TEXT_SECONDARY)
                  .padding({ left: 10, right: 10, top: 4, bottom: 4 })
                  .backgroundColor(ThemeColors.SURFACE)
                  .borderRadius(12)
                  .margin({ right: 6, bottom: 6 })
              }, (tag: string) => tag)
            }
            .width('100%')
          }

          // 可展开/收起剧情简介
          if (detail.description.trim() !== '') {
            Column({ space: 6 }) {
              Text(detail.description.trim())
                .fontSize(ThemeFonts.BODY_SMALL)
                .fontColor(ThemeColors.TEXT_SECONDARY)
                .lineHeight(20)
                .maxLines(this.descExpanded ? 50 : 3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')

              Text(this.descExpanded
                ? $r('app.string.stream_desc_collapse')
                : $r('app.string.stream_desc_expand'))
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(ThemeColors.PRIMARY)
                .onClick(() => {
                  this.descExpanded = !this.descExpanded;
                })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
        }
        .width('100%')
        .padding(16)
        .borderRadius(ThemeDims.RADIUS_CARD)
        .backgroundColor(ThemeColors.CARD)

        // 分集列表区
        Column({ space: 12 }) {
          Row() {
            Text($r('app.string.stream_episodes_title'))
              .fontSize(ThemeFonts.TITLE_SECTION)
              .fontWeight(FontWeight.Bold)
              .fontColor(ThemeColors.TEXT_STRONG)
            Blank()
            Text(this.lm.getString(
              $r('app.string.stream_episodes_count_fmt'),
              '%d 集',
              detail.series.length
            ))
              .fontSize(12)
              .fontColor(ThemeColors.TEXT_SECONDARY)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          if (detail.series.length === 0) {
            EmptyState({
              icon: $r('sys.symbol.play_circle'),
              title: this.lm.getString($r('app.string.stream_episodes_empty'), '暂无可播放剧集'),
              message: ''
            })
          } else {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(detail.series, (ep: StreamEpisode) => {
                Row({ space: 4 }) {
                  SymbolGlyph($r('sys.symbol.play_fill'))
                    .fontSize(12)
                    .fontColor([ThemeColors.PRIMARY])
                  Text(ep.displayTitle)
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(ThemeColors.TEXT_STRONG)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .padding({ left: 12, right: 14, top: 9, bottom: 9 })
                .backgroundColor(ThemeColors.SURFACE)
                .borderRadius(12)
                .margin({ right: 8, bottom: 8 })
                .onClick(() => {
                  this.openEpisode(ep);
                })
              }, (ep: StreamEpisode) => `${ep.id}_${ep.sort}_${ep.path}`)
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding(16)
        .borderRadius(ThemeDims.RADIUS_CARD)
        .backgroundColor(ThemeColors.CARD)
      }
      .width('100%')
      .constraintSize({ maxWidth: ThemeDims.CONTENT_MAX_WIDTH })
      .alignSelf(ItemAlign.Center)
      .padding({ left: ThemeDims.PAGE_PADDING, right: ThemeDims.PAGE_PADDING, top: 12, bottom: 32 })
    }
    .width('100%')
    .layoutWeight(1)
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }
}

@Builder
export function StreamDetailPageBuilder(name: string, param?: object) {
  StreamDetailPage({
    sid: streamParamSid(param),
    version: streamParamVersion(param),
    initialTitle: streamParamTitle(param),
    initialCover: streamParamCover(param)
  })
}

function streamParamSid(param?: object): string {
  if (param !== undefined && param !== null && param instanceof StreamDetailRouteParam) {
    return param.sid;
  }
  if (typeof param === 'string') {
    return param;
  }
  return '';
}

function streamParamVersion(param?: object): number {
  if (param !== undefined && param !== null && param instanceof StreamDetailRouteParam) {
    return param.version;
  }
  return 0;
}

function streamParamTitle(param?: object): string {
  if (param !== undefined && param !== null && param instanceof StreamDetailRouteParam) {
    return param.title;
  }
  return '';
}

function streamParamCover(param?: object): string {
  if (param !== undefined && param !== null && param instanceof StreamDetailRouteParam) {
    return param.cover;
  }
  return '';
}
