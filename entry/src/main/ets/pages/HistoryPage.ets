/**
 * HistoryPage.ets —— 阅读历史页面（Phase 16B：本地记录 + 云端历史）
 */
import { HdsNavDestination } from '@kit.UIDesignKit';
import { Comic } from '../model/Comic';
import { HistoryRecord } from '../utils/DatabaseManager';
import { PreferenceManager } from '../utils/PreferenceManager';
import { formatHistoryTime } from '../utils/TimeFormat';
import { formatCount } from '../utils/Format';
import { LocalizationManager } from '../utils/LocalizationManager';
import { ViewportState } from '../utils/ViewportState';
import { COVER_ASPECT_RATIO, ResponsiveLayoutMetrics, resolveLayoutPolicy } from '../responsive/LayoutPolicy';
import { contentEndInset } from '../utils/BottomInset';
import { ThemeColors, ThemeDims, ThemeFonts } from '../utils/Theme';
import { StandardPageScaffold } from '../components/StandardPageScaffold';
import { SegmentSelector } from '../components/SegmentSelector';
import { LoadingState, EmptyState } from '../components/StatusViews';
import { MangaImage } from '../components/MangaImage';
import { ComicBadgeOverlay } from '../components/ComicBadgeOverlay';
import {
  HISTORY_TAB_CLOUD,
  HISTORY_TAB_LOCAL,
  HistoryViewModel
} from '../viewmodel/HistoryViewModel';
import { Logger } from '../utils/Logger';
import { cardPressOpacity, cardPressScale, cardSpringCurve } from '../utils/SpringMotion';

const TAG: string = 'HistoryPage';

@ComponentV2
export struct HistoryPage {
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  @Local vm: HistoryViewModel = new HistoryViewModel();
  @Local containerWidth: number = 0;
  @Local layout: ResponsiveLayoutMetrics = ViewportState.getInstance().getLayoutPolicy();
  @Local columns: number = ViewportState.getInstance().getLayoutPolicy().listLanes;
  @Local private pressedComicId: string = '';
  @Local private cloudRefreshing: boolean = false;
  @Local private lm: LocalizationManager = LocalizationManager.getInstance();
  private prefs: PreferenceManager = PreferenceManager.getInstance();
  private readonly syncViewport = (): void => {
    const vp: ViewportState = ViewportState.getInstance();
    const targetW: number = this.containerWidth > 0 ? this.containerWidth : vp.widthVp;
    const metrics: ResponsiveLayoutMetrics = resolveLayoutPolicy(targetW, vp.isLandscape());
    this.layout = metrics;
    if (metrics.listLanes !== this.columns) {
      this.columns = metrics.listLanes;
    }
  };

  aboutToAppear(): void {
    this.syncViewport();
    ViewportState.getInstance().addListener(this.syncViewport);
    void this.vm.load();
  }

  aboutToDisappear(): void {
    ViewportState.getInstance().removeListener(this.syncViewport);
  }

  private isCloud(): boolean {
    return this.vm.activeTab === HISTORY_TAB_CLOUD;
  }

  private bottomListInset(): number {
    const vp: ViewportState = ViewportState.getInstance();
    return contentEndInset(0, vp.isBottomNav(), vp.bottomVp) + ThemeDims.SPACE_M;
  }

  private progressText(record: HistoryRecord): string {
    const chapter: string = record.chapterTitle !== ''
      ? record.chapterTitle
      : this.lm.getString($r('app.string.download_chapter_num_fmt'), '章节 #%s', record.chapterId);
    const total: number = record.totalPages !== undefined ? record.totalPages : 0;
    const pageStr: string = total > 0
      ? this.lm.getString($r('app.string.history_page_progress_fmt'), '%1$d/%2$d页', record.pageIndex, total)
      : this.lm.getString($r('app.string.history_page_single_fmt'), '第%d页', record.pageIndex);
    const timeStr: string = formatHistoryTime(record.updateTime, this.prefs.timeFormat, this.lm.timeTexts());
    return `${chapter} · ${pageStr}  ·  ${timeStr}`;
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
    } catch (e) {
      Logger.warn(TAG, `Toast 展示失败: ${(e as Error).message}`);
    }
  }

  private confirmClearAll(): void {
    if (this.isCloud()) {
      if (this.vm.cloudItems.length === 0) {
        return;
      }
      this.getUIContext().showAlertDialog({
        title: this.lm.getString($r('app.string.history_cloud_clear_title'), '清空云端历史'),
        message: this.lm.getString(
          $r('app.string.history_cloud_clear_msg'),
          '此操作不可恢复，将删除账号下的全部云端浏览记录。'
        ),
        autoCancel: true,
        primaryButton: {
          value: this.lm.getString($r('app.string.common_cancel'), '取消'),
          action: () => {}
        },
        secondaryButton: {
          value: this.lm.getString($r('app.string.common_clear'), '清空'),
          fontColor: ThemeColors.ERROR,
          action: () => {
            void this.doClearCloud();
          }
        }
      });
      return;
    }

    if (this.vm.records.length === 0) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: this.lm.getString($r('app.string.history_clear_title'), '清空历史记录'),
      message: this.lm.getString($r('app.string.history_clear_msg'), '确定清空全部阅读记录吗？'),
      autoCancel: true,
      primaryButton: {
        value: this.lm.getString($r('app.string.common_cancel'), '取消'),
        action: () => {}
      },
      secondaryButton: {
        value: this.lm.getString($r('app.string.common_clear'), '清空'),
        fontColor: ThemeColors.ERROR,
        action: () => {
          void this.doClearAll();
        }
      }
    });
  }

  private async doClearAll(): Promise<void> {
    const ok: boolean = await this.vm.clearAll();
    if (ok) {
      this.toast(this.lm.getString($r('app.string.history_cleared'), '已清空历史记录'));
    } else {
      this.toast(this.lm.getString($r('app.string.history_clear_failed'), '清空失败，请稍后重试'));
    }
  }

  private async doClearCloud(): Promise<void> {
    const ok: boolean = await this.vm.clearCloudHistory();
    if (ok) {
      this.toast(this.lm.getString($r('app.string.history_cloud_cleared'), '已清空云端历史'));
    } else {
      this.toast(this.lm.getString($r('app.string.history_clear_failed'), '清空失败，请稍后重试'));
    }
  }

  private doCloudRefresh(): void {
    this.cloudRefreshing = true;
    this.vm.loadCloudHistory(true).then(() => {
      this.cloudRefreshing = false;
    }).catch(() => {
      this.cloudRefreshing = false;
    });
  }

  @Builder
  RightTrashAction() {
    if ((this.isCloud() && this.vm.cloudItems.length > 0 && !this.vm.cloudNeedsLogin) ||
      (!this.isCloud() && this.vm.records.length > 0)) {
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.trash'))
          .fontSize(22)
          .fontColor([ThemeColors.TEXT_STRONG])
      }
      .width(44)
      .height(44)
      .accessibilityText(this.isCloud()
        ? this.lm.getString($r('app.string.history_cloud_clear_title'), '清空云端历史')
        : this.lm.getString($r('app.string.history_clear_title'), '清空历史记录'))
      .onClick(() => {
        this.confirmClearAll();
      })
    }
  }

  @Builder
  DeleteSwipeAction(comicId: string) {
    Row() {
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.trash'))
          .fontSize(18)
          .fontColor([ThemeColors.ON_PRIMARY])
      }
      .width(64)
      .height('100%')
      .backgroundColor(ThemeColors.ERROR)
      .onClick(() => {
        void this.vm.remove(comicId);
      })
    }
    .height('100%')
  }

  private parseTagList(comic: Comic): string[] {
    if (comic.categories === '') {
      return [];
    }
    const raw: string[] = comic.categories.split(/\s+/);
    const out: string[] = [];
    for (let i = 0; i < raw.length && out.length < 2; i++) {
      const t: string = raw[i].trim();
      if (t !== '' && out.indexOf(t) < 0) {
        out.push(t);
      }
    }
    return out;
  }

  @Builder
  HistoryItemCard(record: HistoryRecord) {
    this.ComicRowCard(HistoryViewModel.toComic(record), this.progressText(record), record.comicId)
  }

  @Builder
  ComicRowCard(comic: Comic, subtitle: string, keyId: string) {
    Row({ space: 10 }) {
      Stack({ alignContent: Alignment.TopStart }) {
        MangaImage({ imageUrl: comic.cover, coverFill: true })
          .width('100%')
          .height('100%')
        ComicBadgeOverlay({
          isCompleted: comic.isCompleted,
          tags: comic.ptag
        })
      }
      .width(78)
      .aspectRatio(COVER_ASPECT_RATIO)
      .borderRadius(8)
      .clip(true)
      .backgroundColor(ThemeColors.SURFACE)

      Column({ space: 4 }) {
        Text(comic.title)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(ThemeColors.TEXT)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        if (comic.author !== '' || comic.views > 0 || comic.favorites > 0) {
          Row({ space: 8 }) {
            if (comic.author !== '') {
              Text(comic.author)
                .fontSize(12)
                .fontColor(ThemeColors.TEXT_SECONDARY)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            } else {
              Blank().layoutWeight(1)
            }
            if (comic.views > 0) {
              Row({ space: 3 }) {
                SymbolGlyph($r('sys.symbol.eye'))
                  .fontSize(12)
                  .fontColor([ThemeColors.TEXT_MUTED])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text(formatCount(comic.views))
                  .fontSize(12)
                  .fontColor(ThemeColors.TEXT_MUTED)
              }
              .alignItems(VerticalAlign.Center)
              .flexShrink(0)
            }
            if (comic.favorites > 0) {
              Row({ space: 3 }) {
                SymbolGlyph($r('sys.symbol.heart_fill'))
                  .fontSize(12)
                  .fontColor([ThemeColors.TEXT_MUTED])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text(formatCount(comic.favorites))
                  .fontSize(12)
                  .fontColor(ThemeColors.TEXT_MUTED)
              }
              .alignItems(VerticalAlign.Center)
              .flexShrink(0)
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }

        if (this.parseTagList(comic).length > 0) {
          Row({ space: 4 }) {
            ForEach(this.parseTagList(comic), (tag: string) => {
              Text(tag)
                .fontSize(11)
                .fontColor(ThemeColors.TEXT_SECONDARY)
                .height(20)
                .padding({ left: 7, right: 7 })
                .borderRadius(10)
                .backgroundColor(ThemeColors.SURFACE)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }, (tag: string) => tag)
          }
          .width('100%')
        }

        if (subtitle !== '') {
          Text(subtitle)
            .fontSize(12)
            .fontColor(ThemeColors.TEXT_MUTED)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ top: 2 })
        }
      }
      .justifyContent(FlexAlign.Start)
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .padding(10)
    .borderRadius(ThemeDims.RADIUS_CARD)
    .backgroundColor(ThemeColors.CARD)
    .alignItems(VerticalAlign.Top)
    .scale({
      x: cardPressScale(this.pressedComicId === keyId),
      y: cardPressScale(this.pressedComicId === keyId)
    })
    .opacity(cardPressOpacity(this.pressedComicId === keyId))
    .animation({ curve: cardSpringCurve() })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.pressedComicId = keyId;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        if (this.pressedComicId === keyId) {
          this.pressedComicId = '';
        }
      }
    })
    .onClick(() => {
      this.pageStack.pushPathByName('ComicDetail', comic.id);
    })
  }

  @Builder
  LocalHistoryContent() {
    if (this.vm.isLoading && this.vm.records.length === 0) {
      LoadingState()
    } else if (this.vm.errorMessage !== '' && this.vm.records.length === 0) {
      Column({ space: 10 }) {
        Text(this.vm.errorMessage)
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.ERROR)
          .textAlign(TextAlign.Center)
        Text($r('app.string.common_retry'))
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.PRIMARY)
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
          .borderWidth(1)
          .borderColor(ThemeColors.PRIMARY)
          .borderRadius(14)
          .onClick(() => {
            void this.vm.load();
          })
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .padding(24)
    } else if (this.vm.records.length === 0) {
      EmptyState({
        icon: $r('sys.symbol.clock'),
        title: this.lm.getString($r('app.string.history_empty'), '暂无阅读历史'),
        message: ''
      })
    } else {
      List({ space: 8 }) {
        ForEach(this.vm.records, (record: HistoryRecord) => {
          ListItem() {
            this.HistoryItemCard(record)
          }
          .swipeAction({ end: { builder: (): void => { this.DeleteSwipeAction(record.comicId); } } })
        }, (record: HistoryRecord) => `${record.comicId}_${record.title ?? ''}_${record.updateTime}`)
      }
      .lanes(this.layout.listLanes, this.layout.listGutterVp)
      .width('100%')
      .layoutWeight(1)
      .padding({
        left: this.layout.pagePaddingVp,
        right: this.layout.pagePaddingVp,
        top: 8
      })
      .contentEndOffset(this.bottomListInset())
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
  }

  @Builder
  CloudHistoryContent() {
    if (this.vm.cloudLoading && this.vm.cloudItems.length === 0) {
      LoadingState()
    } else if (this.vm.cloudNeedsLogin) {
      Column({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.lock'))
          .fontSize(34)
          .fontColor([ThemeColors.TEXT_MUTED])
        Text($r('app.string.history_cloud_login_prompt'))
          .fontSize(ThemeFonts.BODY)
          .fontColor(ThemeColors.TEXT_SECONDARY)
        Text($r('app.string.common_go_login'))
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.PRIMARY)
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
          .borderWidth(1)
          .borderColor(ThemeColors.PRIMARY)
          .borderRadius(14)
          .onClick(() => {
            this.pageStack.pushPathByName('LoginPage', null);
          })
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
    } else if (this.vm.cloudError !== '' && this.vm.cloudItems.length === 0) {
      Column({ space: 10 }) {
        Text(this.vm.cloudError)
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.ERROR)
          .textAlign(TextAlign.Center)
        Text($r('app.string.common_retry'))
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.PRIMARY)
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
          .borderWidth(1)
          .borderColor(ThemeColors.PRIMARY)
          .borderRadius(14)
          .onClick(() => {
            void this.vm.loadCloudHistory(true);
          })
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .padding(24)
    } else if (this.vm.cloudItems.length === 0) {
      EmptyState({
        icon: $r('sys.symbol.clock'),
        title: this.lm.getString($r('app.string.history_cloud_empty'), '暂无云端浏览历史'),
        message: ''
      })
    } else {
      Refresh({ refreshing: this.cloudRefreshing!! }) {
        List({ space: 8 }) {
          ForEach(this.vm.cloudItems, (item: Comic) => {
            ListItem() {
              this.ComicRowCard(item, '', `cloud_${item.id}`)
            }
          }, (item: Comic) => item.id)
        }
        .lanes(this.layout.listLanes, this.layout.listGutterVp)
        .width('100%')
        .height('100%')
        .padding({
          left: this.layout.pagePaddingVp,
          right: this.layout.pagePaddingVp,
          top: 8
        })
        .contentEndOffset(this.bottomListInset())
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .onReachEnd(() => {
          void this.vm.loadMoreCloudHistory();
        })
      }
      .onRefreshing(() => {
        this.doCloudRefresh();
      })
      .layoutWeight(1)
      .width('100%')
    }
  }

  @Builder
  HistoryContent() {
    Column({ space: 0 }) {
      Column() {
        SegmentSelector({
          labels: [
            this.lm.getString($r('app.string.history_tab_local'), '本地记录'),
            this.lm.getString($r('app.string.history_tab_cloud'), '云端历史')
          ],
          selectedIndex: this.isCloud() ? 1 : 0,
          onSelect: (index: number) => {
            this.vm.setActiveTab(index === 1 ? HISTORY_TAB_CLOUD : HISTORY_TAB_LOCAL);
          }
        })
      }
      .width('100%')
      .padding({ left: this.layout.pagePaddingVp, right: this.layout.pagePaddingVp, top: 6, bottom: 4 })

      if (this.isCloud()) {
        this.CloudHistoryContent()
      } else {
        this.LocalHistoryContent()
      }
    }
    .width('100%')
    .height('100%')
  }

  build() {
    HdsNavDestination() {
      StandardPageScaffold({
        title: $r('app.string.history_title'),
        isLoading: false,
        hasContent: true,
        isEmpty: false,
        onWidthMeasured: (widthVp: number): void => {
          this.containerWidth = widthVp;
          this.syncViewport();
        },
        rightAction: (): void => {
          this.RightTrashAction();
        },
        content: (): void => {
          this.HistoryContent();
        }
      })
    }
    .hideTitleBar(true)
    .withTheme({ enableThemeColorMode: true })
    .backgroundColor(ThemeColors.BG)
    .onShown(() => {
      void this.vm.load();
      if (this.isCloud()) {
        void this.vm.loadCloudHistory(true);
      }
    })
  }
}

/** 系统路由表构建函数：与 route_map.json 的 "HistoryPageBuilder" 对应 */
@Builder
export function HistoryPageBuilder(name: string, param?: object) {
  HistoryPage()
}
