/**
 * PointsStorePage.ets —— 积分商店与积分流水页面（Phase 16D）
 *
 * 采用 HdsNavDestination + SegmentSelector 切换「积分商店」与「积分流水」两个分段：
 * - 积分商店：商品图片、名称、说明、剩余数量、所需积分与「兑换」按钮（二次确认后不可逆兑换并刷新积分）
 * - 积分流水：分页加载（40 条/页），正负带符号展示（1/100 积分换算）
 */
import { HdsNavDestination } from '@kit.UIDesignKit';
import { hdsTitleBarStyle } from '../utils/HdsMaterialPolicy';
import { UserRepository } from '../api/UserRepository';
import { AuthRequiredError } from '../api/ApiErrors';
import { AuthManager } from '../utils/AuthManager';
import {
  PointRecordItem,
  STORE_OWNED_TIMESTAMP_THRESHOLD,
  StoreBuyStatus,
  StoreItemBuyState,
  StoreListResult,
  StoreProductItem,
  resolveStoreItemBuyState
} from '../source/NoyAcgProtocol';
import { PageInfo } from '../model/PageInfo';
import { UserInfo } from '../model/UserInfo';
import { SegmentSelector } from '../components/SegmentSelector';
import { MangaImage } from '../components/MangaImage';
import { LoadingState, EmptyState } from '../components/StatusViews';
import { ThemeColors, ThemeDims, ThemeFonts } from '../utils/Theme';
import { LocalizationManager } from '../utils/LocalizationManager';
import { Logger } from '../utils/Logger';

const TAG: string = 'PointsStorePage';

@ComponentV2
export struct PointsStorePage {
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  @Local private lm: LocalizationManager = LocalizationManager.getInstance();
  @Local private selectedTab: number = 0;
  @Local private integralText: string = '--';
  @Local private needsLogin: boolean = false;

  // 商店状态
  @Local private storeItems: StoreProductItem[] = [];
  @Local private storeLoading: boolean = false;
  @Local private storeError: string = '';
  @Local private buyingId: string = '';

  // 流水状态
  @Local private records: PointRecordItem[] = [];
  @Local private recordPage: number = 0;
  @Local private recordHasMore: boolean = false;
  @Local private recordLoading: boolean = false;
  @Local private recordError: string = '';
  @Local private recordLoaded: boolean = false;

  private readonly repo: UserRepository = new UserRepository();

  aboutToAppear(): void {
    if (!AuthManager.getInstance().isAuthenticated) {
      this.needsLogin = true;
      return;
    }
    void this.loadHeaderPoints();
    void this.loadStore();
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
    } catch (e) {
      Logger.warn(TAG, `Toast 展示失败: ${(e as Error).message}`);
    }
  }

  private async loadHeaderPoints(): Promise<void> {
    try {
      const info: UserInfo = await this.repo.fetchUserInfo();
      this.integralText = String(info.integral);
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
      }
    }
  }

  private async loadStore(): Promise<void> {
    if (this.storeLoading) {
      return;
    }
    this.storeLoading = true;
    this.storeError = '';
    try {
      const res: StoreListResult = await this.repo.fetchStoreList(1);
      this.storeItems = res.items;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
      } else {
        this.storeError = (e as Error).message;
      }
    } finally {
      this.storeLoading = false;
    }
  }

  private async loadRecords(refresh: boolean): Promise<void> {
    if (this.recordLoading) {
      return;
    }
    if (!refresh && !this.recordHasMore && this.recordLoaded) {
      return;
    }
    const nextPage: number = refresh ? 1 : this.recordPage + 1;
    this.recordLoading = true;
    this.recordError = '';
    try {
      const page: PageInfo<PointRecordItem> = await this.repo.fetchPointRecords(nextPage);
      if (refresh) {
        this.records = page.list;
      } else {
        this.records = this.records.concat(page.list);
      }
      this.recordPage = nextPage;
      this.recordHasMore = page.hasMore;
      this.recordLoaded = true;
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
      } else {
        this.recordError = (e as Error).message;
      }
    } finally {
      this.recordLoading = false;
    }
  }

  private storeActionLabel(state: StoreItemBuyState): Resource {
    if (state === 'purchased' || state === 'active') {
      return $r('app.string.store_action_redeemed');
    }
    if (state === 'sold_out') {
      return $r('app.string.store_action_sold_out');
    }
    return $r('app.string.store_action_buy');
  }

  private confirmBuy(item: StoreProductItem): void {
    if (this.buyingId !== '' || resolveStoreItemBuyState(item) !== 'available') {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: this.lm.getString($r('app.string.store_buy_confirm_title'), '确认兑换'),
      message: this.lm.getString(
        $r('app.string.store_buy_confirm_msg_fmt'),
        '确认消耗 %1$s 积分兑换「%2$s」吗？兑换后不可撤销。',
        item.priceText,
        item.name
      ),
      primaryButton: {
        value: this.lm.getString($r('app.string.common_cancel'), '取消'),
        action: () => {}
      },
      secondaryButton: {
        value: this.lm.getString($r('app.string.store_action_buy'), '兑换'),
        fontColor: ThemeColors.PRIMARY,
        action: () => {
          void this.executeBuy(item);
        }
      }
    });
  }

  private async executeBuy(item: StoreProductItem): Promise<void> {
    if (this.buyingId !== '' || resolveStoreItemBuyState(item) !== 'available') {
      return;
    }
    this.buyingId = item.id;
    try {
      const status: StoreBuyStatus = await this.repo.buyStoreItem(item.id);
      if (status === 'ok') {
        this.showToast(this.lm.getString($r('app.string.store_buy_success'), '兑换成功'));
        await Promise.all([this.loadHeaderPoints(), this.loadStore(), this.loadRecords(true)]);
      } else if (status === 'amount') {
        this.showToast(this.lm.getString($r('app.string.store_buy_insufficient'), '积分不足'));
      } else {
        this.showToast(this.lm.getString($r('app.string.store_buy_not_found'), '商品不存在或已下架'));
      }
    } catch (e) {
      if (e instanceof AuthRequiredError) {
        this.needsLogin = true;
      } else {
        this.showToast(this.lm.getString($r('app.string.store_buy_failed'), '兑换失败，请稍后重试'));
      }
    } finally {
      this.buyingId = '';
    }
  }

  build() {
    HdsNavDestination() {
      Column({ space: 10 }) {
        if (this.needsLogin) {
          Column({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.lock'))
              .fontSize(34)
              .fontColor([ThemeColors.TEXT_MUTED])
            Text($r('app.string.store_login_required'))
              .fontSize(ThemeFonts.BODY)
              .fontColor(ThemeColors.TEXT_SECONDARY)
            Button($r('app.string.common_go_login'))
              .onClick(() => {
                this.pageStack.pushPathByName('LoginPage', null);
              })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          // 积分余额卡片
          Row() {
            Text($r('app.string.store_current_points'))
              .fontSize(ThemeFonts.BODY_SMALL)
              .fontColor(ThemeColors.TEXT_SECONDARY)
            Blank()
            Text(this.integralText)
              .fontSize(22)
              .fontWeight(FontWeight.Bold)
              .fontColor(ThemeColors.PRIMARY)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .borderRadius(ThemeDims.RADIUS_CARD)
          .backgroundColor(ThemeColors.CARD)
          .margin({ left: ThemeDims.PAGE_PADDING, right: ThemeDims.PAGE_PADDING })

          Column() {
            SegmentSelector({
              labels: [
                this.lm.getString($r('app.string.store_tab_shop'), '积分商店'),
                this.lm.getString($r('app.string.store_tab_records'), '积分流水')
              ],
              selectedIndex: this.selectedTab,
              onSelect: (index: number) => {
                this.selectedTab = index;
                if (index === 1 && !this.recordLoaded && !this.recordLoading) {
                  void this.loadRecords(true);
                }
              }
            })
          }
          .width('100%')
          .padding({ left: ThemeDims.PAGE_PADDING, right: ThemeDims.PAGE_PADDING })

          if (this.selectedTab === 0) {
            this.StoreTabContent()
          } else {
            this.RecordsTabContent()
          }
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
      content: { title: { mainTitle: $r('app.string.store_title') } },
      style: hdsTitleBarStyle()
    })
    .backgroundColor(ThemeColors.BG)
  }

  @Builder
  StoreTabContent() {
    if (this.storeLoading && this.storeItems.length === 0) {
      LoadingState()
    } else if (this.storeError !== '' && this.storeItems.length === 0) {
      Column({ space: 10 }) {
        Text(this.storeError)
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.ERROR)
        Text($r('app.string.common_retry'))
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.PRIMARY)
          .onClick(() => {
            void this.loadStore();
          })
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
    } else if (this.storeItems.length === 0) {
      EmptyState({
        icon: $r('sys.symbol.bag'),
        title: this.lm.getString($r('app.string.store_empty'), '暂无可兑换商品'),
        message: ''
      })
    } else {
      List({ space: 10 }) {
        ForEach(this.storeItems, (item: StoreProductItem) => {
          ListItem() {
            this.StoreItemRow(item, resolveStoreItemBuyState(item))
          }
        }, (item: StoreProductItem) =>
          `${item.id}_${item.amount}_${item.ownedValue}_${item.isPurchased ? 1 : 0}`)
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: ThemeDims.PAGE_PADDING, right: ThemeDims.PAGE_PADDING, bottom: 20 })
      .scrollBar(BarState.Off)
    }
  }

  @Builder
  StoreItemRow(item: StoreProductItem, buyState: StoreItemBuyState) {
    Row({ space: 12 }) {
      if (item.imageUrl !== '') {
        MangaImage({ imageUrl: item.imageUrl, coverFill: true })
          .width(64)
          .height(64)
          .borderRadius(8)
          .clip(true)
      }
      Column({ space: 4 }) {
        Text(item.name)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(ThemeColors.TEXT_STRONG)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (item.des !== '') {
          Text(item.des)
            .fontSize(12)
            .fontColor(ThemeColors.TEXT_SECONDARY)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        Row({ space: 10 }) {
          Text(this.lm.getString(
            $r('app.string.store_price_fmt'),
            '%s 积分',
            item.priceText
          ))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(ThemeColors.PRIMARY)
          if (item.amount >= 0) {
            Text(this.lm.getString(
              $r('app.string.store_stock_fmt'),
              '剩余 %d',
              item.amount
            ))
              .fontSize(11)
              .fontColor(ThemeColors.TEXT_MUTED)
          }
        }
        if (buyState === 'active' && item.ownedUntilText !== '') {
          Text(this.lm.getString(
            $r('app.string.store_owned_until_fmt'),
            '有效期至 %s',
            item.ownedUntilText
          ))
            .fontSize(11)
            .fontColor(ThemeColors.PRIMARY)
        } else if (item.ownedValue > 0 && item.ownedValue < STORE_OWNED_TIMESTAMP_THRESHOLD) {
          Text(this.lm.getString(
            $r('app.string.store_owned_count_fmt'),
            '已拥有 %d',
            item.ownedValue
          ))
            .fontSize(11)
            .fontColor(ThemeColors.TEXT_SECONDARY)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button(this.storeActionLabel(buyState))
        .height(34)
        .fontSize(12)
        .backgroundColor(buyState === 'available' ? ThemeColors.PRIMARY : ThemeColors.SURFACE)
        .fontColor(buyState === 'available' ? ThemeColors.ON_PRIMARY : ThemeColors.TEXT_MUTED)
        .enabled(buyState === 'available' && this.buyingId === '')
        .onClick(() => {
          this.confirmBuy(item);
        })
    }
    .width('100%')
    .padding(12)
    .borderRadius(ThemeDims.RADIUS_CARD)
    .backgroundColor(ThemeColors.CARD)
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  RecordsTabContent() {
    if (this.recordLoading && this.records.length === 0) {
      LoadingState()
    } else if (this.recordError !== '' && this.records.length === 0) {
      Column({ space: 10 }) {
        Text(this.recordError)
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.ERROR)
        Text($r('app.string.common_retry'))
          .fontSize(ThemeFonts.BODY_SMALL)
          .fontColor(ThemeColors.PRIMARY)
          .onClick(() => {
            void this.loadRecords(true);
          })
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
    } else if (this.records.length === 0) {
      EmptyState({
        icon: $r('sys.symbol.clock'),
        title: this.lm.getString($r('app.string.store_records_empty'), '暂无积分流水'),
        message: ''
      })
    } else {
      List({ space: 8 }) {
        ForEach(this.records, (rec: PointRecordItem) => {
          ListItem() {
            Row({ space: 12 }) {
              Column({ space: 3 }) {
                Text(rec.comment !== ''
                  ? rec.comment
                  : this.lm.getString($r('app.string.store_record_default_comment'), '积分变动'))
                  .fontSize(14)
                  .fontColor(ThemeColors.TEXT_STRONG)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (rec.timeText !== '') {
                  Text(rec.timeText)
                    .fontSize(11)
                    .fontColor(ThemeColors.TEXT_MUTED)
                }
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Text(rec.valueText)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor(rec.valueRaw >= 0 ? ThemeColors.PRIMARY : ThemeColors.ERROR)
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 12, bottom: 12 })
            .borderRadius(ThemeDims.RADIUS_CARD)
            .backgroundColor(ThemeColors.CARD)
            .alignItems(VerticalAlign.Center)
          }
        }, (rec: PointRecordItem) => rec.id)
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: ThemeDims.PAGE_PADDING, right: ThemeDims.PAGE_PADDING, bottom: 20 })
      .scrollBar(BarState.Off)
      .onReachEnd(() => {
        void this.loadRecords(false);
      })
    }
  }
}

/** 系统路由表构建函数：与 route_map.json 中 "PointsStorePageBuilder" 一一对应 */
@Builder
export function PointsStorePageBuilder(name: string, param?: object) {
  PointsStorePage()
}
