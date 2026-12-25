/**
 * StreamTabComponent.ets —— 独立动画列表组件（可挂载为主导航「动画」Tab 或 StreamListPage 子页）
 *
 * 复用 StreamListViewModel('list')，支持下拉刷新、触底分页、响应式多列布局、
 * 无权限引导跳转积分商店与未登录引导登录。
 */
import { StreamItem } from '../model/HomeFeed';
import { ROUTE_LOGIN, ROUTE_POINTS_STORE } from '../model/ProfileMenu';
import { StreamListViewModel } from '../viewmodel/StreamListViewModel';
import { StreamListRowCard } from './StreamCards';
import { EmptyState, ErrorState, LoadingState } from './StatusViews';
import { SafeAreaManager } from '../utils/SafeAreaManager';
import { ViewportState } from '../utils/ViewportState';
import { ResponsiveLayoutMetrics, resolveLayoutPolicy } from '../responsive/LayoutPolicy';
import { mainTabBottomClearanceVp, normalizeAvoid } from '../utils/BottomInset';
import { ThemeColors, ThemeDims, ThemeFonts } from '../utils/Theme';
import { LocalizationManager } from '../utils/LocalizationManager';

@ComponentV2
export struct StreamTabComponent {
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  @Param active: boolean = true;
  @Param inSubPage: boolean = false;

  @Local private vm: StreamListViewModel = new StreamListViewModel('list');
  @Local private lm: LocalizationManager = LocalizationManager.getInstance();
  @Local private statusBarHeight: number = 36;
  @Local private containerWidth: number = 0;
  @Local private layout: ResponsiveLayoutMetrics = ViewportState.getInstance().getLayoutPolicy();

  private readonly syncViewport = (): void => {
    const vp: ViewportState = ViewportState.getInstance();
    const targetW: number = this.containerWidth > 0 ? this.containerWidth : vp.widthVp;
    this.layout = resolveLayoutPolicy(targetW, vp.isLandscape());
  };

  private navEndInset(): number {
    const vp: ViewportState = ViewportState.getInstance();
    if (this.inSubPage) {
      return normalizeAvoid(vp.bottomVp);
    }
    return mainTabBottomClearanceVp(ThemeDims.BOTTOM_BAR_HEIGHT, vp.isBottomNav(), vp.bottomVp);
  }

  aboutToAppear(): void {
    this.syncViewport();
    ViewportState.getInstance().addListener(this.syncViewport);
    if (!this.inSubPage) {
      SafeAreaManager.getStatusBarHeight().then((height: number) => {
        this.statusBarHeight = height;
      });
    }
    if (this.active) {
      void this.vm.ensureLoaded();
    }
  }

  aboutToDisappear(): void {
    ViewportState.getInstance().removeListener(this.syncViewport);
  }

  @Monitor('active')
  onActiveChanged(): void {
    if (this.active) {
      void this.vm.ensureLoaded();
    }
  }

  build() {
    Column() {
      if (!this.inSubPage) {
        Row({ space: ThemeDims.SPACE_M }) {
          Text($r('app.string.stream_tab_anime'))
            .fontSize(22)
            .fontWeight(FontWeight.Bold)
            .fontColor(ThemeColors.TEXT_STRONG)
          Blank()
        }
        .width('100%')
        .height(this.statusBarHeight + 52)
        .alignItems(VerticalAlign.Center)
        .padding({
          left: 16,
          right: 16,
          top: this.statusBarHeight
        })
      }

      Refresh({ refreshing: this.vm.isManualRefreshing!! }) {
        Stack() {
          if (this.vm.isLoading && this.vm.items.length === 0) {
            LoadingState()
          } else if (this.vm.needsStreamAccess) {
            Column({ space: 12 }) {
              SymbolGlyph($r('sys.symbol.lock'))
                .fontSize(38)
                .fontColor([ThemeColors.PRIMARY])
              Text($r('app.string.stream_no_access_title'))
                .fontSize(ThemeFonts.TITLE_SECTION)
                .fontWeight(FontWeight.Bold)
                .fontColor(ThemeColors.TEXT_STRONG)
              Text($r('app.string.stream_no_access_desc'))
                .fontSize(ThemeFonts.BODY_SMALL)
                .fontColor(ThemeColors.TEXT_SECONDARY)
                .textAlign(TextAlign.Center)
                .constraintSize({ maxWidth: 300 })
              Row({ space: 10 }) {
                Button($r('app.string.stream_go_points_store'))
                  .height(36)
                  .backgroundColor(ThemeColors.PRIMARY)
                  .fontColor(ThemeColors.ON_PRIMARY)
                  .onClick(() => {
                    this.pageStack.pushPathByName(ROUTE_POINTS_STORE, null);
                  })
                Button($r('app.string.stream_recheck_access'))
                  .height(36)
                  .backgroundColor(ThemeColors.SURFACE)
                  .fontColor(ThemeColors.TEXT_STRONG)
                  .onClick(() => {
                    void this.vm.refresh(false);
                  })
              }
            }
            .width('100%')
            .height('100%')
            .padding(24)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          } else if (this.vm.needsLogin) {
            ErrorState({
              message: this.lm.getString($r('app.string.stream_login_prompt'), '请先登录 NoyAcg 账号'),
              retry: (): void => {
                void this.vm.refresh(false);
              },
              showSecondary: true,
              secondaryText: this.lm.getString($r('app.string.common_go_login'), '去登录'),
              secondary: (): void => {
                this.pageStack.pushPathByName(ROUTE_LOGIN, null);
              }
            })
          } else if (this.vm.errorMessage !== '' && this.vm.items.length === 0) {
            ErrorState({
              message: this.vm.errorMessage,
              retry: (): void => {
                void this.vm.refresh(false);
              }
            })
          } else if (this.vm.items.length === 0) {
            EmptyState({
              icon: $r('sys.symbol.play_circle'),
              title: this.lm.getString($r('app.string.stream_list_empty'), '暂无动画内容'),
              message: ''
            })
          } else {
            Column() {
              List({ space: 10 }) {
                ForEach(this.vm.items, (item: StreamItem) => {
                  ListItem() {
                    StreamListRowCard({ item: item })
                  }
                }, (item: StreamItem) => `${item.id}_${item.version}`)
              }
              .lanes(this.layout.listLanes, this.layout.listGutterVp)
              .width('100%')
              .layoutWeight(1)
              .scrollBar(BarState.Off)
              .edgeEffect(EdgeEffect.Spring)
              .padding({ left: 16, right: 16, top: this.inSubPage ? 8 : 0 })
              .contentEndOffset(this.navEndInset())
              .onReachEnd(() => {
                void this.vm.loadMore();
              })

              if (this.vm.isLoadingMore) {
                Row({ space: ThemeDims.SPACE_M }) {
                  LoadingProgress()
                    .width(20)
                    .height(20)
                    .color(ThemeColors.PRIMARY)
                  Text('加载中...')
                    .fontSize(ThemeFonts.BODY_SMALL)
                    .fontColor(ThemeColors.TEXT_SECONDARY)
                }
                .width('100%')
                .height(44)
                .justifyContent(FlexAlign.Center)
              }
            }
            .width('100%')
            .height('100%')
          }
        }
        .width('100%')
        .height('100%')
      }
      .onRefreshing(() => {
        void this.vm.refresh(true);
      })
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ThemeColors.BG)
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      const w: number = Number(newValue.width);
      if (!Number.isFinite(w) || w <= 0 || Math.abs(w - this.containerWidth) < 1) {
        return;
      }
      this.containerWidth = w;
      this.syncViewport();
    })
  }
}
