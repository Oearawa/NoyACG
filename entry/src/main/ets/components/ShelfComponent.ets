/**
 * ShelfComponent.ets —— 收藏页（纯账号收藏，Phase 14-J2 + Phase 16A）
 *
 * 结构：
 *   标题栏（收藏 + 计数）
 *   分类栏 + 工具栏（检查更新 / 管理分类 / 批量管理）+ 网格列表 + 批量底部操作栏
 */
import { Comic } from '../model/Comic';
import { StreamItem } from '../model/HomeFeed';
import { FavoriteClass } from '../model/FavoriteClass';
import { ROUTE_LOGIN, ROUTE_POINTS_STORE } from '../model/ProfileMenu';
import { ShelfViewModel } from '../viewmodel/ShelfViewModel';
import { StreamListViewModel } from '../viewmodel/StreamListViewModel';
import { FAVORITE_CLASS_ALL, FAVORITE_CLASS_DEFAULT } from '../source/NoyAcgProtocol';
import { ComicCardView } from './ComicCardView';
import { StreamPosterCard } from './StreamCards';
import { LoadingState, EmptyState } from './StatusViews';
import { SafeAreaManager } from '../utils/SafeAreaManager';
import { ViewportState } from '../utils/ViewportState';
import { ResponsiveLayoutMetrics, resolveLayoutPolicy } from '../responsive/LayoutPolicy';
import { mainTabBottomClearanceVp, normalizeAvoid } from '../utils/BottomInset';
import { ThemeColors, ThemeDims, ThemeFonts } from '../utils/Theme';
import { Logger } from '../utils/Logger';
import { prefetchComicsAround, cancelPrefetch } from '../utils/ImagePrefetch';
import { RatingBridge } from '../utils/RatingBridge';
import { LocalizationManager } from '../utils/LocalizationManager';

const TAG: string = 'ShelfComponent';
/** 虚拟分类 ID：动画收藏（Phase 17B） */
export const FAVORITE_CLASS_STREAM: number = -99;

@ComponentV2
export struct ShelfComponent {
  /** 视图模型（Index 注入，跨组件共享同一实例） */
  @Require @Param vm: ShelfViewModel;
  @Local private lm: LocalizationManager = LocalizationManager.getInstance();
  /** 全局路由栈（账号收藏未登录时跳登录） */
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  /** 状态栏高度（安全区避让） */
  @Local statusBarHeight: number = 36;
  /** 统一响应式布局策略 */
  @Local layout: ResponsiveLayoutMetrics = ViewportState.getInstance().getLayoutPolicy();
  /** 容器实测宽度（vp；0 = 尚未测出） */
  @Local containerWidth: number = 0;
  /** 当前列数 */
  @Local columns: number = ViewportState.getInstance().getLayoutPolicy().gridColumns;
  /** 卡片封面高度（vp） */
  @Local coverHeight: number = ViewportState.getInstance().getLayoutPolicy().coverHeightVp;
  /** 下拉刷新状态 */
  @Local refreshing: boolean = false;
  /** 分类管理 Sheet 显隐 */
  @Local showClassManagerSheet: boolean = false;
  /** 批量移动目标分类 Sheet 显隐 */
  @Local showMoveClassSheet: boolean = false;
  /** 新建分类输入文本 */
  @Local newClassName: string = '';
  /** 正在重命名的分类 ID */
  @Local editingClassId: string = '';
  /** 重命名输入文本 */
  @Local editingClassName: string = '';
  /** 是否处于「动画」收藏虚拟分类 */
  @Local private isStreamTab: boolean = false;
  /** 动画收藏列表视图模型（Phase 17B） */
  @Local private streamFavVm: StreamListViewModel = new StreamListViewModel('favorites');
  private readonly syncViewport = (): void => {
    const vp: ViewportState = ViewportState.getInstance();
    const targetW: number = this.containerWidth > 0 ? this.containerWidth : vp.widthVp;
    const metrics: ResponsiveLayoutMetrics = resolveLayoutPolicy(targetW, vp.isLandscape());
    this.layout = metrics;
    if (metrics.gridColumns !== this.columns) {
      this.columns = metrics.gridColumns;
    }
    if (Math.abs(metrics.coverHeightVp - this.coverHeight) >= 0.01) {
      this.coverHeight = metrics.coverHeightVp;
    }
  };
  /** 本 Tab 是否为当前活动 Tab */
  @Param active: boolean = true;
  /** 是否作为独立二级路由页面（ShelfPage）挂载；为 true 时隐藏冗余顶栏并只保留系统底部避让 */
  @Param inSubPage: boolean = false;

  /** 内容末尾留白（公式唯一来源 utils/BottomInset.mainTabBottomClearanceVp） */
  private navEndInset(): number {
    const vp: ViewportState = ViewportState.getInstance();
    if (this.inSubPage) {
      return normalizeAvoid(vp.bottomVp);
    }
    return mainTabBottomClearanceVp(ThemeDims.BOTTOM_BAR_HEIGHT, vp.isBottomNav(), vp.bottomVp);
  }

  /** 内容分级变化订阅（Phase 14-T）：只刷新当前数据源，不动本地收藏/下载/历史 */
  private ratingBridge: RatingBridge = new RatingBridge((): void => {
    this.vm.refreshForRating();
  });

  @Monitor('active')
  onActiveChanged(): void {
    if (this.active) {
      this.ratingBridge.start();
      this.vm.reloadIfRatingChanged();
    } else {
      this.ratingBridge.stop();
      this.closeMoveSheetIfOpen();
    }
  }

  aboutToAppear(): void {
    this.syncViewport();
    ViewportState.getInstance().addListener(this.syncViewport);
    if (this.active) {
      this.ratingBridge.start();
    }
    SafeAreaManager.getStatusBarHeight().then((height: number) => {
      this.statusBarHeight = height;
    });
    this.vm.reloadIfRatingChanged();
    this.vm.refreshActive(false);
  }

  aboutToDisappear(): void {
    ViewportState.getInstance().removeListener(this.syncViewport);
    this.ratingBridge.stop();
    this.closeBatchMode();
    cancelPrefetch('shelf_account');
  }

  private closeMoveSheetIfOpen(): void {
    if (this.showMoveClassSheet) {
      this.showMoveClassSheet = false;
    }
  }

  private closeBatchMode(): void {
    this.closeMoveSheetIfOpen();
    if (this.vm.isBatchMode) {
      this.vm.exitBatchMode();
    }
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 1800 });
    } catch (e) {
      Logger.warn(TAG, `Toast 展示失败: ${(e as Error).message}`);
    }
  }

  private doRefresh(): void {
    this.refreshing = true;
    this.vm.refreshActiveSource().then(() => {
      this.refreshing = false;
    }).catch(() => {
      this.refreshing = false;
    });
  }

  private handleCheckUpdates(): void {
    if (this.vm.checkingUpdates) {
      return;
    }
    this.vm.checkChapterUpdates().then((count: number) => {
      if (count < 0) {
        return; // 未登录或失败静默降级
      }
      if (count > 0) {
        this.showToast(this.lm.getString(
          $r('app.string.shelf_updates_found_fmt'),
          '发现 %d 部作品有新章节',
          count
        ));
      } else {
        this.showToast(this.lm.getString(
          $r('app.string.shelf_updates_none'),
          '暂无新章节更新'
        ));
      }
    });
  }

  private confirmDeleteClass(item: FavoriteClass): void {
    this.getUIContext().showAlertDialog({
      title: this.lm.getString($r('app.string.shelf_class_delete_title'), '删除分类'),
      message: this.lm.getString(
        $r('app.string.shelf_class_delete_confirm_fmt'),
        '确定删除分类「%s」吗？',
        item.name
      ),
      primaryButton: {
        value: this.lm.getString($r('app.string.common_cancel'), '取消'),
        action: () => {}
      },
      secondaryButton: {
        value: this.lm.getString($r('app.string.shelf_action_delete'), '删除'),
        fontColor: ThemeColors.ERROR,
        action: () => {
          this.vm.deleteFavoriteClass(item.id).then((ok: boolean) => {
            if (ok) {
              if (this.editingClassId === item.id) {
                this.editingClassId = '';
                this.editingClassName = '';
              }
              this.showToast(this.lm.getString($r('app.string.shelf_class_deleted'), '分类已删除'));
            } else {
              this.showToast(this.lm.getString($r('app.string.shelf_op_failed'), '操作失败，请稍后重试'));
            }
          });
        }
      }
    });
  }

  private confirmBatchDelete(): void {
    const count: number = this.vm.selectedBids.length;
    if (count === 0) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: this.lm.getString($r('app.string.shelf_batch_delete_title'), '批量删除收藏'),
      message: this.lm.getString(
        $r('app.string.shelf_batch_delete_confirm_fmt'),
        '确定删除选中的 %d 部收藏吗？',
        count
      ),
      primaryButton: {
        value: this.lm.getString($r('app.string.common_cancel'), '取消'),
        action: () => {}
      },
      secondaryButton: {
        value: this.lm.getString($r('app.string.shelf_action_delete'), '删除'),
        fontColor: ThemeColors.ERROR,
        action: () => {
          this.vm.batchDeleteSelected().then((ok: boolean) => {
            if (ok) {
              this.closeMoveSheetIfOpen();
              this.showToast(this.lm.getString($r('app.string.shelf_batch_delete_done'), '已删除选中收藏'));
            } else {
              this.showToast(this.lm.getString($r('app.string.shelf_op_failed'), '操作失败，请稍后重试'));
            }
          });
        }
      }
    });
  }

  private handleBatchMove(targetClassId: string): void {
    this.showMoveClassSheet = false;
    this.vm.batchMoveToClass(targetClassId).then((ok: boolean) => {
      if (ok) {
        this.showToast(this.lm.getString($r('app.string.shelf_batch_move_done'), '已移动到目标分类'));
      } else {
        this.showToast(this.lm.getString($r('app.string.shelf_op_failed'), '操作失败，请稍后重试'));
      }
    });
  }

  build() {
    Column() {
      Column() {
        this.AccountContent()
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ThemeColors.BG)
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      const w: number = Number(newValue.width);
      if (!Number.isFinite(w) || w <= 0) {
        return;
      }
      if (Math.abs(w - this.containerWidth) < 1) {
        return;
      }
      this.containerWidth = w;
      this.syncViewport();
      Logger.info(TAG,
        `grid W=${w.toFixed(1)} bp=${this.layout.breakpoint} cols=${this.columns} cardW=${this.layout.cardWidthVp.toFixed(1)} coverH=${this.coverHeight.toFixed(1)}`);
    })
  }

  // ==================== 账号收藏 ====================

  @Builder
  AccountToolbar() {
    Column({ space: 6 }) {
      // 第 1 行：主标题 + 紧跟紧凑数量徽章 + 右侧统一聚合操作按钮组
      Row({ space: 8 }) {
        Row({ space: 8 }) {
          if (!this.inSubPage) {
            Text($r('app.string.shelf_title'))
              .fontSize(22)
              .fontWeight(FontWeight.Bold)
              .fontColor(ThemeColors.TEXT_STRONG)
              .maxLines(1)
          }
          Text(this.lm.getString(
            $r('app.string.shelf_count_account'),
            '%d 部',
            this.isStreamTab
              ? (this.streamFavVm.total > 0 ? this.streamFavVm.total : this.streamFavVm.items.length)
              : this.vm.accountDisplayCount()
          ))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(ThemeColors.TEXT_SECONDARY)
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .backgroundColor(ThemeColors.SURFACE)
            .borderRadius(12)
            .maxLines(1)
        }
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)

        Blank()

        if (!this.vm.accountNeedsLogin && !this.isStreamTab) {
          Row({ space: 6 }) {
            if (this.vm.accountList.length > 0) {
              Row({ space: 4 }) {
                SymbolGlyph($r('sys.symbol.arrow_clockwise'))
                  .fontSize(12)
                  .fontColor([ThemeColors.TEXT_SECONDARY])
                Text(this.vm.checkingUpdates
                  ? $r('app.string.shelf_checking_updates')
                  : $r('app.string.shelf_check_updates'))
                  .fontSize(12)
                  .fontColor(ThemeColors.TEXT_SECONDARY)
                  .maxLines(1)
                if (this.vm.updatedBids.length > 0) {
                  Text(`${this.vm.updatedBids.length}`)
                    .fontSize(10)
                    .fontWeight(FontWeight.Bold)
                    .fontColor('#FFFFFF')
                    .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                    .backgroundColor('#EF4444')
                    .borderRadius(8)
                    .maxLines(1)
                }
              }
              .alignItems(VerticalAlign.Center)
              .padding({ left: 8, right: 8, top: 5, bottom: 5 })
              .backgroundColor(ThemeColors.SURFACE)
              .borderRadius(12)
              .onClick(() => {
                this.handleCheckUpdates();
              })
            }

            Text($r('app.string.shelf_class_manage'))
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(ThemeColors.PRIMARY)
              .padding({ left: 8, right: 8, top: 5, bottom: 5 })
              .backgroundColor(ThemeColors.SURFACE)
              .borderRadius(12)
              .maxLines(1)
              .onClick(() => {
                this.vm.loadFavoriteClasses();
                this.editingClassId = '';
                this.editingClassName = '';
                this.newClassName = '';
                this.showClassManagerSheet = true;
              })

            if (this.vm.accountList.length > 0) {
              Text(this.vm.isBatchMode
                ? $r('app.string.shelf_batch_done')
                : $r('app.string.shelf_batch_manage'))
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.vm.isBatchMode ? ThemeColors.BG : ThemeColors.TEXT_STRONG)
                .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                .backgroundColor(this.vm.isBatchMode ? ThemeColors.PRIMARY : ThemeColors.SURFACE)
                .borderRadius(12)
                .maxLines(1)
                .onClick(() => {
                  if (this.vm.isBatchMode) {
                    this.closeBatchMode();
                  } else {
                    this.vm.enterBatchMode();
                  }
                })
            }
          }
          .alignItems(VerticalAlign.Center)
          .flexShrink(0)
        }
      }
      .width('100%')
      .height(this.inSubPage ? 44 : this.statusBarHeight + 52)
      .alignItems(VerticalAlign.Center)
      .padding({
        left: 16,
        right: 16,
        top: this.inSubPage ? 0 : this.statusBarHeight
      })

      // 第 2 行：纯分类筛选胶囊行（严格左对齐，默认仅保留「全部」及自定义分类）
      if (!this.vm.accountNeedsLogin) {
        Scroll() {
          Row({ space: 6 }) {
            this.ClassChip(
              FAVORITE_CLASS_ALL,
              this.lm.getString($r('app.string.shelf_class_all'), '全部')
            )
            ForEach(this.vm.favoriteClasses, (cls: FavoriteClass) => {
              this.ClassChip(cls.id, cls.name)
            }, (cls: FavoriteClass) => `${cls.id}:${cls.name}`)
            Text($r('app.string.stream_tab_anime'))
              .fontSize(12)
              .fontWeight(this.isStreamTab ? FontWeight.Bold : FontWeight.Normal)
              .fontColor(this.isStreamTab ? ThemeColors.BG : ThemeColors.TEXT_SECONDARY)
              .padding({ left: 12, right: 12, top: 5, bottom: 5 })
              .backgroundColor(this.isStreamTab ? ThemeColors.PRIMARY : ThemeColors.SURFACE)
              .borderRadius(14)
              .maxLines(1)
              .onClick(() => {
                this.closeBatchMode();
                this.isStreamTab = true;
                void this.streamFavVm.ensureLoaded();
              })
          }
          .padding({ left: 16, right: 16 })
        }
        .width('100%')
        .align(Alignment.Start)
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .padding({ bottom: 8 })
    .bindSheet(this.showClassManagerSheet!!, this.ClassManagerSheet(), {
      height: SheetSize.MEDIUM,
      showClose: true,
      title: { title: this.lm.getString($r('app.string.shelf_class_manage'), '管理分类') }
    })
  }

  @Builder
  ClassChip(id: string, label: string) {
    Text(label)
      .fontSize(12)
      .fontWeight(!this.isStreamTab && this.vm.activeClassId === id ? FontWeight.Bold : FontWeight.Normal)
      .fontColor(!this.isStreamTab && this.vm.activeClassId === id ? ThemeColors.BG : ThemeColors.TEXT_SECONDARY)
      .padding({ left: 12, right: 12, top: 5, bottom: 5 })
      .backgroundColor(!this.isStreamTab && this.vm.activeClassId === id ? ThemeColors.PRIMARY : ThemeColors.SURFACE)
      .borderRadius(14)
      .maxLines(1)
      .onClick(() => {
        this.isStreamTab = false;
        this.closeMoveSheetIfOpen();
        this.vm.selectFavoriteClass(id);
      })
  }

  @Builder
  ClassManagerSheet() {
    Column({ space: 12 }) {
      // 新建分类输入行
      Row({ space: 8 }) {
        TextInput({
          text: this.newClassName,
          placeholder: this.lm.getString($r('app.string.shelf_class_new_placeholder'), '输入新分类名称')
        })
          .layoutWeight(1)
          .height(40)
          .onChange((val: string) => {
            this.newClassName = val;
          })
        Button($r('app.string.shelf_class_create'))
          .height(40)
          .enabled(!this.vm.classOperating && this.newClassName.trim() !== '')
          .onClick(() => {
            const name: string = this.newClassName.trim();
            if (name === '') {
              return;
            }
            this.vm.addFavoriteClass(name).then((ok: boolean) => {
              if (ok) {
                this.newClassName = '';
                this.showToast(this.lm.getString($r('app.string.shelf_class_created'), '分类已创建'));
              } else {
                this.showToast(this.lm.getString($r('app.string.shelf_op_failed'), '操作失败，请稍后重试'));
              }
            });
          })
      }
      .width('100%')

      if (this.vm.favoriteClasses.length === 0) {
        Text($r('app.string.shelf_class_empty'))
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.TEXT_SECONDARY)
          .padding({ top: 24 })
      } else {
        List({ space: 8 }) {
          ForEach(this.vm.favoriteClasses, (cls: FavoriteClass) => {
            ListItem() {
              if (this.editingClassId === cls.id) {
                Row({ space: 8 }) {
                  TextInput({ text: this.editingClassName })
                    .layoutWeight(1)
                    .height(36)
                    .onChange((val: string) => {
                      this.editingClassName = val;
                    })
                  Button($r('app.string.common_save'))
                    .height(34)
                    .fontSize(12)
                    .enabled(!this.vm.classOperating && this.editingClassName.trim() !== '')
                    .onClick(() => {
                      const nextName: string = this.editingClassName.trim();
                      this.vm.renameFavoriteClass(cls.id, nextName).then((ok: boolean) => {
                        if (ok) {
                          this.editingClassId = '';
                          this.editingClassName = '';
                          this.showToast(this.lm.getString($r('app.string.shelf_class_renamed'), '分类已重命名'));
                        } else {
                          this.showToast(this.lm.getString($r('app.string.shelf_op_failed'), '操作失败，请稍后重试'));
                        }
                      });
                    })
                  Button($r('app.string.common_cancel'))
                    .height(34)
                    .fontSize(12)
                    .backgroundColor(ThemeColors.SURFACE)
                    .fontColor(ThemeColors.TEXT_STRONG)
                    .onClick(() => {
                      this.editingClassId = '';
                      this.editingClassName = '';
                    })
                }
                .width('100%')
                .padding(8)
                .borderRadius(12)
                .backgroundColor(ThemeColors.CARD)
              } else {
                Row({ space: 8 }) {
                  Text(cls.name)
                    .fontSize(14)
                    .fontColor(ThemeColors.TEXT_STRONG)
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text($r('app.string.shelf_class_rename'))
                    .fontSize(12)
                    .fontColor(ThemeColors.PRIMARY)
                    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                    .onClick(() => {
                      this.editingClassId = cls.id;
                      this.editingClassName = cls.name;
                    })
                  Text($r('app.string.shelf_action_delete'))
                    .fontSize(12)
                    .fontColor(ThemeColors.ERROR)
                    .padding({ left: 8, right: 8, top: 4, bottom: 4 })
                    .onClick(() => {
                      this.confirmDeleteClass(cls);
                    })
                }
                .width('100%')
                .padding({ left: 12, right: 8, top: 10, bottom: 10 })
                .borderRadius(12)
                .backgroundColor(ThemeColors.CARD)
              }
            }
          }, (cls: FavoriteClass) => `${cls.id}:${cls.name}`)
        }
        .width('100%')
        .layoutWeight(1)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 20 })
  }

  @Builder
  MoveClassSheet() {
    Column({ space: 8 }) {
      List({ space: 8 }) {
        ListItem() {
          Row() {
            Text($r('app.string.shelf_class_default'))
              .fontSize(15)
              .fontColor(ThemeColors.TEXT_STRONG)
              .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(14)
              .fontColor([ThemeColors.TEXT_MUTED])
          }
          .width('100%')
          .padding({ left: 14, right: 14, top: 12, bottom: 12 })
          .borderRadius(12)
          .backgroundColor(ThemeColors.CARD)
          .onClick(() => {
            this.handleBatchMove(FAVORITE_CLASS_DEFAULT);
          })
        }

        ForEach(this.vm.favoriteClasses, (cls: FavoriteClass) => {
          ListItem() {
            Row() {
              Text(cls.name)
                .fontSize(15)
                .fontColor(ThemeColors.TEXT_STRONG)
                .layoutWeight(1)
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(14)
                .fontColor([ThemeColors.TEXT_MUTED])
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 12, bottom: 12 })
            .borderRadius(12)
            .backgroundColor(ThemeColors.CARD)
            .onClick(() => {
              this.handleBatchMove(cls.id);
            })
          }
        }, (cls: FavoriteClass) => cls.id)
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 20 })
  }

  @Builder
  BatchActionBar() {
    Row({ space: 8 }) {
      Text(this.vm.selectedBids.length === this.vm.accountList.length && this.vm.accountList.length > 0
        ? $r('app.string.shelf_batch_deselect_all')
        : $r('app.string.shelf_batch_select_all'))
        .fontSize(13)
        .fontColor(ThemeColors.PRIMARY)
        .padding({ left: 8, right: 8, top: 6, bottom: 6 })
        .onClick(() => {
          if (this.vm.selectedBids.length === this.vm.accountList.length) {
            this.vm.clearSelection();
          } else {
            this.vm.selectAllCurrent();
          }
        })

      Text(this.lm.getString(
        $r('app.string.shelf_batch_selected_fmt'),
        '已选 %d',
        this.vm.selectedBids.length
      ))
        .fontSize(12)
        .fontColor(ThemeColors.TEXT_SECONDARY)

      Blank()

      Button($r('app.string.shelf_batch_move'))
        .height(34)
        .fontSize(12)
        .enabled(!this.vm.batchOperating && this.vm.selectedBids.length > 0)
        .backgroundColor(ThemeColors.SURFACE)
        .fontColor(ThemeColors.TEXT_STRONG)
        .onClick(() => {
          this.vm.loadFavoriteClasses();
          this.showMoveClassSheet = true;
        })

      Button($r('app.string.shelf_action_delete'))
        .height(34)
        .fontSize(12)
        .enabled(!this.vm.batchOperating && this.vm.selectedBids.length > 0)
        .backgroundColor(ThemeColors.ERROR)
        .fontColor('#FFFFFF')
        .onClick(() => {
          this.confirmBatchDelete();
        })
    }
    .width('100%')
    .padding({
      left: 12,
      right: 12,
      top: 10,
      bottom: 10 + this.navEndInset()
    })
    .backgroundColor(ThemeColors.CARD)
    .border({ width: { top: 1 }, color: ThemeColors.SURFACE })
    .bindSheet(this.showMoveClassSheet!!, this.MoveClassSheet(), {
      height: SheetSize.MEDIUM,
      showClose: true,
      title: { title: this.lm.getString($r('app.string.shelf_batch_move_title'), '移动到分类') }
    })
  }

  @Builder
  AccountContent() {
    Column({ space: 0 }) {
      this.AccountToolbar()

      if (this.isStreamTab) {
        this.StreamFavoritesContent()
      } else if (this.vm.accountLoading && this.vm.accountList.length === 0) {
        LoadingState()
      } else if (this.vm.accountNeedsLogin) {
        this.LoginPrompt()
      } else if (this.vm.accountError !== '' && this.vm.accountList.length === 0) {
        this.ErrorPrompt(this.vm.accountError)
      } else if (this.vm.accountList.length === 0) {
        EmptyState({
          icon: $r('sys.symbol.bookmark'),
          title: this.lm.getString($r('app.string.shelf_account_empty_title'), '账号暂无收藏'),
          message: this.lm.getString($r('app.string.shelf_account_empty_msg'), '在 NoyAcg 网站收藏的漫画会显示在这里')
        })
      } else {
        Refresh({ refreshing: this.refreshing!! }) {
          Grid() {
            LazyForEach(this.vm.accountDataSource, (item: Comic, index: number) => {
              GridItem() {
                ComicCardView({
                  comic: item,
                  coverHeight: this.coverHeight,
                  hasUpdate: this.vm.hasChapterUpdate(item.id),
                  selectable: this.vm.isBatchMode,
                  selected: this.vm.isBidSelected(item.id),
                  onCardClick: (): void => {
                    if (this.vm.isBatchMode) {
                      this.vm.toggleSelectBid(item.id);
                    } else {
                      this.pageStack.pushPathByName('ComicDetail', item.id);
                    }
                  }
                })
              }
              .onAppear(() => {
                prefetchComicsAround(this.vm.accountList, index, 'shelf_account');
              })
            }, (item: Comic) => `${item.id}_${this.vm.isBatchMode ? 1 : 0}_${this.vm.isBidSelected(item.id) ? 1 : 0}_${this.vm.hasChapterUpdate(item.id) ? 1 : 0}`)
          }
          .columnsTemplate(this.layout.gridColumnsTemplate)
          .columnsGap(this.layout.gridGapVp)
          .rowsGap(this.layout.gridGapVp)
          .cachedCount(ThemeDims.LIST_CACHED_COUNT)
          .padding({ left: this.layout.pagePaddingVp, right: this.layout.pagePaddingVp, top: 4, bottom: 12 })
          .contentEndOffset(this.vm.isBatchMode ? 12 : this.navEndInset())
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .onReachEnd(() => {
            this.vm.loadMoreAccount();
          })
        }
        .onRefreshing(() => {
          this.doRefresh();
        })
        .layoutWeight(1)
        .width('100%')
      }

      if (!this.isStreamTab && this.vm.isBatchMode && !this.vm.accountNeedsLogin) {
        this.BatchActionBar()
      }
    }
    .width('100%')
    .height('100%')
  }

  /** 动画收藏网格内容（Phase 17B） */
  @Builder
  StreamFavoritesContent() {
    if (this.streamFavVm.isLoading && this.streamFavVm.items.length === 0) {
      LoadingState()
    } else if (this.streamFavVm.needsStreamAccess) {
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
              void this.streamFavVm.refresh(false);
            })
        }
      }
      .width('100%')
      .layoutWeight(1)
      .padding(24)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
    } else if (this.streamFavVm.needsLogin) {
      Column({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.lock'))
          .fontSize(34)
          .fontColor([ThemeColors.TEXT_MUTED])
        Text($r('app.string.stream_login_prompt'))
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
            this.pageStack.pushPathByName(ROUTE_LOGIN, null);
          })
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
    } else if (this.streamFavVm.errorMessage !== '' && this.streamFavVm.items.length === 0) {
      Column({ space: 10 }) {
        Text(this.streamFavVm.errorMessage)
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.ERROR)
          .textAlign(TextAlign.Center)
          .maxLines(3)
        Text($r('app.string.common_retry'))
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.PRIMARY)
          .padding({ left: 16, right: 16, top: 6, bottom: 6 })
          .borderWidth(1)
          .borderColor(ThemeColors.PRIMARY)
          .borderRadius(14)
          .onClick(() => {
            void this.streamFavVm.refresh(false);
          })
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .padding(24)
    } else if (this.streamFavVm.items.length === 0) {
      EmptyState({
        icon: $r('sys.symbol.play_circle'),
        title: this.lm.getString($r('app.string.stream_favorites_empty_title'), '暂无收藏的动画'),
        message: this.lm.getString($r('app.string.stream_favorites_empty_msg'), '在动画详情页点击收藏后会显示在这里')
      })
    } else {
      Refresh({ refreshing: this.streamFavVm.isManualRefreshing!! }) {
        Grid() {
          ForEach(this.streamFavVm.items, (item: StreamItem) => {
            GridItem() {
              StreamPosterCard({
                item: item,
                cardWidth: 0,
                coverHeight: this.coverHeight > 0 ? this.coverHeight : 168,
                titleMaxLines: 2,
                coverBgColor: ThemeColors.CARD
              })
            }
          }, (item: StreamItem) => `fav_stream_${item.id}_${item.version}`)
        }
        .columnsTemplate(this.layout.gridColumnsTemplate)
        .columnsGap(this.layout.gridGapVp)
        .rowsGap(this.layout.gridGapVp)
        .padding({ left: this.layout.pagePaddingVp, right: this.layout.pagePaddingVp, top: 4, bottom: 12 })
        .contentEndOffset(this.navEndInset())
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .onReachEnd(() => {
          void this.streamFavVm.loadMore();
        })
      }
      .onRefreshing(() => {
        void this.streamFavVm.refresh(true);
      })
      .layoutWeight(1)
      .width('100%')
    }
  }

  @Builder
  LoginPrompt() {
    Column({ space: 12 }) {
      SymbolGlyph($r('sys.symbol.lock'))
        .fontSize(34)
        .fontColor([ThemeColors.TEXT_MUTED])
      Text($r('app.string.shelf_account_login_prompt'))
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
  }

  @Builder
  ErrorPrompt(message: string) {
    Column({ space: 10 }) {
      Text(message)
        .fontSize(ThemeFonts.BODY_SMALL)
        .fontColor(ThemeColors.ERROR)
        .textAlign(TextAlign.Center)
        .maxLines(3)
      Text($r('app.string.common_retry'))
        .fontSize(ThemeFonts.BODY_SMALL)
        .fontColor(ThemeColors.PRIMARY)
        .padding({ left: 16, right: 16, top: 6, bottom: 6 })
        .borderWidth(1)
        .borderColor(ThemeColors.PRIMARY)
        .borderRadius(14)
        .onClick(() => {
          this.vm.loadAccount(true);
        })
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .padding(24)
  }
}
