/**
 * StreamCards.ets —— 统一动画（流媒体）卡片组件（ArkUI V2 + SpringMotion 按压弹簧回弹）
 *
 * 与漫画卡片（ComicCardView / ComicListItem / ComicPosterCard）复用同一套物理参数：
 * - cardPressScale / cardPressOpacity / cardSpringCurve
 * - 每张卡片独立持有 @Local private isPressed，避免父列表重绘
 * - 内部 MangaImage 设 hitTestBehavior(HitTestMode.None)，避免干扰按压与点击命中测试
 * - onTouch 同时处理 TouchType.Up 与 TouchType.Cancel，防止滑动后卡在缩放态
 */
import { StreamItem } from '../model/HomeFeed';
import { StreamDetailRouteParam } from '../model/NavParams';
import { ROUTE_STREAM_DETAIL } from '../model/ProfileMenu';
import { MangaImage } from './MangaImage';
import { ThemeColors, ThemeDims, ThemeFonts } from '../utils/Theme';
import { formatCount } from '../utils/Format';
import { LocalizationManager } from '../utils/LocalizationManager';
import { cardPressOpacity, cardPressScale, cardSpringCurve } from '../utils/SpringMotion';

/** 动画横向列表卡片（用于 StreamTabComponent / StreamListPage / LatestComponent） */
@ComponentV2
export struct StreamListRowCard {
  @Require @Param item: StreamItem;
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  @Local private isPressed: boolean = false;
  @Local private lm: LocalizationManager = LocalizationManager.getInstance();

  build() {
    Row({ space: 12 }) {
      MangaImage({ imageUrl: this.item.cover, coverFill: true })
        .width(84)
        .height(112)
        .borderRadius(10)
        .clip(true)
        .backgroundColor(ThemeColors.CARD)
        .hitTestBehavior(HitTestMode.None)

      Column({ space: 6 }) {
        Text(this.item.title)
          .fontSize(ThemeFonts.TITLE_CARD)
          .fontWeight(FontWeight.Bold)
          .fontColor(ThemeColors.TEXT_STRONG)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        Row({ space: 10 }) {
          if (this.item.views > 0) {
            Row({ space: 2 }) {
              SymbolGlyph($r('sys.symbol.eye'))
                .fontSize(11)
                .fontColor([ThemeColors.TEXT_SECONDARY])
              Text(formatCount(this.item.views))
                .fontSize(ThemeFonts.CAPTION)
                .fontColor(ThemeColors.TEXT_SECONDARY)
            }
          }
          if (this.item.favorites > 0) {
            Row({ space: 2 }) {
              SymbolGlyph($r('sys.symbol.heart_fill'))
                .fontSize(11)
                .fontColor([ThemeColors.TEXT_SECONDARY])
              Text(formatCount(this.item.favorites))
                .fontSize(ThemeFonts.CAPTION)
                .fontColor(ThemeColors.TEXT_SECONDARY)
            }
          }
          if (this.item.count > 0) {
            Text(this.lm.getString($r('app.string.stream_episodes_count_fmt'), '%d 集', this.item.count))
              .fontSize(ThemeFonts.CAPTION)
              .fontColor(ThemeColors.TEXT_SECONDARY)
          }
        }
        .width('100%')

        if (this.item.description !== '') {
          Text(this.item.description)
            .fontSize(ThemeFonts.BODY_SMALL)
            .fontColor(ThemeColors.TEXT_SECONDARY)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .padding(12)
    .borderRadius(16)
    .backgroundColor(ThemeColors.SURFACE)
    .alignItems(VerticalAlign.Top)
    .scale({ x: cardPressScale(this.isPressed), y: cardPressScale(this.isPressed) })
    .opacity(cardPressOpacity(this.isPressed))
    .animation({ curve: cardSpringCurve() })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.isPressed = true;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.isPressed = false;
      }
    })
    .onClick(() => {
      this.pageStack.pushPathByName(
        ROUTE_STREAM_DETAIL,
        new StreamDetailRouteParam(this.item.id, this.item.version, this.item.title, this.item.cover)
      );
    })
  }
}

/** 动画竖版海报卡片（用于 HomeComponent 横向推荐行 / ShelfComponent 动画收藏网格） */
@ComponentV2
export struct StreamPosterCard {
  @Require @Param item: StreamItem;
  /** > 0 时固定宽度（横向海报行），<= 0 时占满容器宽（网格） */
  @Param cardWidth: number = 0;
  @Param coverHeight: number = 168;
  @Param titleMaxLines: number = 1;
  @Param coverBgColor: ResourceColor = ThemeColors.SURFACE;
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  @Local private isPressed: boolean = false;

  build() {
    Column({ space: 6 }) {
      MangaImage({ imageUrl: this.item.cover, coverFill: true })
        .width(this.cardWidth > 0 ? this.cardWidth : '100%')
        .height(this.coverHeight)
        .borderRadius(ThemeDims.RADIUS_CARD)
        .clip(true)
        .backgroundColor(this.coverBgColor)
        .hitTestBehavior(HitTestMode.None)
      Text(this.item.title)
        .fontSize(ThemeFonts.BODY_SMALL)
        .fontColor(ThemeColors.TEXT_STRONG)
        .maxLines(this.titleMaxLines)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width(this.cardWidth > 0 ? this.cardWidth : '100%')
        .hitTestBehavior(HitTestMode.None)
    }
    .width(this.cardWidth > 0 ? this.cardWidth : '100%')
    .alignItems(HorizontalAlign.Start)
    .scale({ x: cardPressScale(this.isPressed), y: cardPressScale(this.isPressed) })
    .opacity(cardPressOpacity(this.isPressed))
    .animation({ curve: cardSpringCurve() })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.isPressed = true;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.isPressed = false;
      }
    })
    .onClick(() => {
      this.pageStack.pushPathByName(
        ROUTE_STREAM_DETAIL,
        new StreamDetailRouteParam(this.item.id, this.item.version, this.item.title, this.item.cover)
      );
    })
  }
}
