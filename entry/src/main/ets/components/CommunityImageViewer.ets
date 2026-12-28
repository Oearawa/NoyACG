/**
 * CommunityImageViewer.ets —— 社区全屏图片画廊预览器
 *
 * 支持：
 * - 左右滑动切换同一帖子内的多张图片（Swiper + 顶部页码指示）；
 * - 双指捏合缩放（1.0x–3.5x，< 1.05x 松手回弹归位）与双击 1.0x <-> 2.0x 缩放；
 * - 放大态单指拖拽浏览（严格钳制在视口边界内）及贴边过冲切换上/下一张；
 * - 单击空白关闭（与双击缩放防冲突）；
 * - 剧透图逐张模糊遮罩与轻点解锁（解锁前禁止缩放/误关）；
 * - 经 MangaImage 统一走防盗链 Referer。
 */
import { curves, display } from '@kit.ArkUI';
import { MangaImage } from './MangaImage';
import { COMMUNITY_SPOILER_BLUR_RADIUS } from '../utils/CommunityFeedHelper';
import {
  DOUBLE_TAP_INTERVAL_MS,
  PanEdgeTurnDirection,
  TAP_MAX_MOVE_VP,
  ZoomOffset,
  ZoomTransformState,
  clampPanOffset,
  clampZoomScale,
  computePinchDistanceVp,
  isDoubleTapMatch,
  isPanEnabledForScale,
  isSingleFingerTapCandidate,
  isWithinPinchCooldown,
  resetZoomTransform,
  resolvePinchEndTransform,
  resolveZoomedPanEdgeTurn,
  shouldLockReaderScroll,
  toggleDoubleTapZoom
} from '../reader/ReaderGestureMath';
import { ReaderMode } from '../reader/ReaderTypes';

@ComponentV2
export struct CommunityImageViewer {
  @Param imageUrls: string[] = [];
  @Param initialIndex: number = 0;
  @Param spoilerLockedFlags: boolean[] = [];
  @Param imageUrl: string = '';
  @Event onIndexChange: (index: number) => void = (_idx: number): void => {};
  @Event onUnlockSpoiler: (index: number) => void = (_idx: number): void => {};
  @Event onClose: () => void = (): void => {};

  @Local private activeIndex: number = 0;
  @Local private zoomScale: number = 1.0;
  @Local private zoomOffsetX: number = 0;
  @Local private zoomOffsetY: number = 0;
  @Local private activeTouchCount: number = 0;
  @Local private isPinching: boolean = false;
  @Local private viewportWidthVp: number = 0;
  @Local private viewportHeightVp: number = 0;

  private readonly swiperController: SwiperController = new SwiperController();
  private pinchBaseScale: number = 1.0;
  private panBaseX: number = 0;
  private panBaseY: number = 0;
  private downTouchX: number = 0;
  private downTouchY: number = 0;
  private downTouchTimeMs: number = 0;
  private hasValidDownTouch: boolean = false;
  private tapMovedTooFar: boolean = false;
  private hadMultiTouchInSequence: boolean = false;
  private touchPinchStartDist: number = 0;
  private touchPanStartX: number = 0;
  private touchPanStartY: number = 0;
  private touchPanDragging: boolean = false;
  private lastPinchEndTimeMs: number = 0;
  private lastTapTimeMs: number = 0;
  private lastTapX: number = 0;
  private lastTapY: number = 0;
  private pendingSingleTapTimer: number = -1;

  aboutToAppear(): void {
    this.initViewportFallback();
    const urls: string[] = this.resolvedUrls();
    if (urls.length > 0) {
      this.activeIndex = Math.max(0, Math.min(Math.floor(this.initialIndex), urls.length - 1));
    } else {
      this.activeIndex = 0;
    }
  }

  aboutToDisappear(): void {
    this.clearPendingSingleTapTimer();
  }

  private resolvedUrls(): string[] {
    if (this.imageUrls.length > 0) {
      return this.imageUrls;
    }
    return this.imageUrl !== '' ? [this.imageUrl] : [];
  }

  private isIndexSpoilerLocked(index: number): boolean {
    return index >= 0 &&
      index < this.spoilerLockedFlags.length &&
      this.spoilerLockedFlags[index] === true;
  }

  private initViewportFallback(): void {
    try {
      const defDisplay: display.Display = display.getDefaultDisplaySync();
      const uiCtx = this.getUIContext();
      const wVp: number = uiCtx.px2vp(defDisplay.width);
      const hVp: number = uiCtx.px2vp(defDisplay.height);
      if (this.viewportWidthVp <= 0 && Number.isFinite(wVp) && wVp > 0) {
        this.viewportWidthVp = wVp;
      }
      if (this.viewportHeightVp <= 0 && Number.isFinite(hVp) && hVp > 0) {
        this.viewportHeightVp = hVp;
      }
    } catch (_e) {
      // 回退至默认视口尺寸
    }
    if (this.viewportWidthVp <= 0) {
      this.viewportWidthVp = 360;
    }
    if (this.viewportHeightVp <= 0) {
      this.viewportHeightVp = 780;
    }
  }

  private clearPendingSingleTapTimer(): void {
    if (this.pendingSingleTapTimer >= 0) {
      clearTimeout(this.pendingSingleTapTimer);
      this.pendingSingleTapTimer = -1;
    }
  }

  private resetZoom(): void {
    const reset: ZoomTransformState = resetZoomTransform();
    this.zoomScale = reset.scale;
    this.zoomOffsetX = reset.offsetX;
    this.zoomOffsetY = reset.offsetY;
    this.isPinching = false;
    this.touchPanDragging = false;
    this.touchPinchStartDist = 0;
  }

  private handleTouchEvent(event: TouchEvent): void {
    const w: number = this.viewportWidthVp > 0 ? this.viewportWidthVp : 360;
    const h: number = this.viewportHeightVp > 0 ? this.viewportHeightVp : 780;
    const touches: TouchObject[] = event.touches;
    const currentLocked: boolean = this.isIndexSpoilerLocked(this.activeIndex);

    if (event.type === TouchType.Cancel) {
      this.activeTouchCount = 0;
      this.clearPendingSingleTapTimer();
    } else if (event.type === TouchType.Up) {
      this.activeTouchCount = Math.max(0, touches.length - event.changedTouches.length);
    } else {
      this.activeTouchCount = touches.length;
    }

    if (event.type === TouchType.Down && touches.length === 1) {
      if (Number.isFinite(touches[0].x) && Number.isFinite(touches[0].y)) {
        this.downTouchX = touches[0].x;
        this.downTouchY = touches[0].y;
        this.hasValidDownTouch = true;
      }
      this.downTouchTimeMs = Date.now();
      this.tapMovedTooFar = false;
      this.hadMultiTouchInSequence = false;
      this.touchPinchStartDist = 0;
      if (!currentLocked && isPanEnabledForScale(this.zoomScale)) {
        this.touchPanStartX = touches[0].x;
        this.touchPanStartY = touches[0].y;
        this.panBaseX = this.zoomOffsetX;
        this.panBaseY = this.zoomOffsetY;
        this.touchPanDragging = false;
      }
    }

    if (!currentLocked && touches.length >= 2) {
      this.hadMultiTouchInSequence = true;
      this.clearPendingSingleTapTimer();
      this.lastTapTimeMs = 0;
      this.touchPanDragging = false;
      const dist: number = computePinchDistanceVp(
        touches[0].x, touches[0].y, touches[1].x, touches[1].y
      );
      if (!this.isPinching || this.touchPinchStartDist < 8) {
        if (dist >= 8) {
          this.isPinching = true;
          this.touchPinchStartDist = dist;
          this.pinchBaseScale = this.zoomScale;
        }
      } else if (event.type === TouchType.Move && dist > 0 && this.touchPinchStartDist >= 8) {
        this.zoomScale = clampZoomScale(this.pinchBaseScale * (dist / this.touchPinchStartDist));
        const clamped: ZoomOffset = clampPanOffset(
          this.zoomOffsetX, this.zoomOffsetY, this.zoomScale, w, h
        );
        this.zoomOffsetX = clamped.x;
        this.zoomOffsetY = clamped.y;
      }
    } else if (touches.length === 1 && event.type === TouchType.Move && !this.hadMultiTouchInSequence) {
      const moveDist: number = computePinchDistanceVp(
        this.downTouchX, this.downTouchY, touches[0].x, touches[0].y
      );
      if (moveDist > TAP_MAX_MOVE_VP) {
        this.tapMovedTooFar = true;
        this.clearPendingSingleTapTimer();
      }
      if (!currentLocked && isPanEnabledForScale(this.zoomScale)) {
        const dx: number = touches[0].x - this.touchPanStartX;
        const dy: number = touches[0].y - this.touchPanStartY;
        if (this.touchPanDragging || Math.hypot(dx, dy) >= 8) {
          this.touchPanDragging = true;
          const clamped: ZoomOffset = clampPanOffset(
            this.panBaseX + dx,
            this.panBaseY + dy,
            this.zoomScale,
            w,
            h
          );
          this.zoomOffsetX = clamped.x;
          this.zoomOffsetY = clamped.y;
        }
      }
    }

    if (this.activeTouchCount < 2 && this.isPinching) {
      this.touchPinchStartDist = 0;
      this.onPinchFinish();
    }

    if (this.activeTouchCount === 0 && event.type === TouchType.Up) {
      if (this.touchPanDragging) {
        this.touchPanDragging = false;
        const released: TouchObject | undefined =
          event.changedTouches.length > 0 ? event.changedTouches[0] : undefined;
        if (released !== undefined) {
          this.triggerZoomedEdgeTurn(
            released.x - this.touchPanStartX,
            released.y - this.touchPanStartY
          );
        }
        return;
      }
      const durationMs: number = Date.now() - this.downTouchTimeMs;
      if (this.hasValidDownTouch && isSingleFingerTapCandidate(
        this.hadMultiTouchInSequence,
        this.isPinching,
        this.touchPanDragging,
        this.tapMovedTooFar,
        durationMs
      )) {
        if (currentLocked) {
          this.clearPendingSingleTapTimer();
          this.lastTapTimeMs = 0;
          this.onUnlockSpoiler(this.activeIndex);
          return;
        }
        const tapX: number = this.downTouchX;
        const tapY: number = this.downTouchY;
        const nowMs: number = Date.now();
        if (isDoubleTapMatch(this.lastTapTimeMs, this.lastTapX, this.lastTapY, nowMs, tapX, tapY)) {
          this.clearPendingSingleTapTimer();
          this.lastTapTimeMs = 0;
          this.handleDoubleTapZoom(tapX, tapY);
        } else {
          this.lastTapTimeMs = nowMs;
          this.lastTapX = tapX;
          this.lastTapY = tapY;
          this.clearPendingSingleTapTimer();
          this.pendingSingleTapTimer = setTimeout((): void => {
            this.pendingSingleTapTimer = -1;
            this.lastTapTimeMs = 0;
            this.onClose();
          }, DOUBLE_TAP_INTERVAL_MS);
        }
      }
    }
  }

  private handleDoubleTapZoom(tapX: number, tapY: number): void {
    const w: number = this.viewportWidthVp > 0 ? this.viewportWidthVp : 360;
    const h: number = this.viewportHeightVp > 0 ? this.viewportHeightVp : 780;
    const next: ZoomTransformState = toggleDoubleTapZoom(
      this.zoomScale, tapX, tapY, w, h
    );
    try {
      this.getUIContext().animateTo({ curve: curves.springMotion(0.32, 0.85) }, (): void => {
        this.zoomScale = next.scale;
        this.zoomOffsetX = next.offsetX;
        this.zoomOffsetY = next.offsetY;
      });
    } catch (_e) {
      this.zoomScale = next.scale;
      this.zoomOffsetX = next.offsetX;
      this.zoomOffsetY = next.offsetY;
    }
  }

  private onPinchFinish(): void {
    this.isPinching = false;
    this.touchPanDragging = false;
    this.lastPinchEndTimeMs = Date.now();
    const w: number = this.viewportWidthVp > 0 ? this.viewportWidthVp : 360;
    const h: number = this.viewportHeightVp > 0 ? this.viewportHeightVp : 780;
    const settled: ZoomTransformState = resolvePinchEndTransform(
      this.zoomScale, this.zoomOffsetX, this.zoomOffsetY, w, h
    );
    try {
      this.getUIContext().animateTo({ curve: curves.springMotion(0.32, 0.85) }, (): void => {
        this.zoomScale = settled.scale;
        this.zoomOffsetX = settled.offsetX;
        this.zoomOffsetY = settled.offsetY;
      });
    } catch (_e) {
      this.zoomScale = settled.scale;
      this.zoomOffsetX = settled.offsetX;
      this.zoomOffsetY = settled.offsetY;
    }
  }

  private triggerZoomedEdgeTurn(deltaX: number, deltaY: number): void {
    const total: number = this.resolvedUrls().length;
    if (total <= 1 || isWithinPinchCooldown(this.lastPinchEndTimeMs, Date.now())) {
      return;
    }
    const w: number = this.viewportWidthVp > 0 ? this.viewportWidthVp : 360;
    const h: number = this.viewportHeightVp > 0 ? this.viewportHeightVp : 780;
    const turnDir: PanEdgeTurnDirection = resolveZoomedPanEdgeTurn(
      this.panBaseX,
      this.panBaseY,
      deltaX,
      deltaY,
      this.zoomScale,
      w,
      h,
      ReaderMode.PAGE_LTR
    );
    if (turnDir === 'next' && this.activeIndex < total - 1) {
      this.swiperController.showNext();
    } else if (turnDir === 'prev' && this.activeIndex > 0) {
      this.swiperController.showPrevious();
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      // 主画廊区域：Swiper 左右切换 + 外层统一触摸手势（双指缩放 / 放大拖拽 / 双击缩放 / 单击关闭）
      Stack({ alignContent: Alignment.Center }) {
        Swiper(this.swiperController) {
          ForEach(this.resolvedUrls(), (url: string, idx: number) => {
            Stack({ alignContent: Alignment.Center }) {
              Column() {
                MangaImage({
                  imageUrl: url,
                  fillPage: true,
                  allowTapRetry: true,
                  blurRadius: this.isIndexSpoilerLocked(idx) ? COMMUNITY_SPOILER_BLUR_RADIUS : 0,
                  diagLabel: `community-preview-${idx}`
                })
                  .width('100%')
                  .height('100%')
              }
              .width('100%')
              .height('100%')
              .scale({
                x: idx === this.activeIndex ? this.zoomScale : 1.0,
                y: idx === this.activeIndex ? this.zoomScale : 1.0
              })
              .translate({
                x: idx === this.activeIndex ? this.zoomOffsetX : 0,
                y: idx === this.activeIndex ? this.zoomOffsetY : 0
              })

              if (this.isIndexSpoilerLocked(idx)) {
                Column({ space: 8 }) {
                  SymbolGlyph($r('sys.symbol.eye_slash'))
                    .fontSize(30)
                    .fontColor(['#FFFFFF'])
                  Text($r('app.string.community_spoiler_hint'))
                    .fontSize(13)
                    .fontColor('#FFFFFF')
                }
                .padding({ left: 20, right: 20, top: 16, bottom: 16 })
                .borderRadius(14)
                .backgroundColor('#800F1218')
                .hitTestBehavior(HitTestMode.None)
              }
            }
            .width('100%')
            .height('100%')
            .clip(true)
          }, (url: string, idx: number): string => `${idx}_${url}`)
        }
        .index(this.activeIndex)
        .width('100%')
        .height('100%')
        .loop(false)
        .indicator(false)
        .cachedCount(1)
        .disableSwipe(shouldLockReaderScroll(this.activeTouchCount, this.isPinching, this.zoomScale))
        .onChange((index: number): void => {
          this.activeIndex = index;
          this.resetZoom();
          this.onIndexChange(index);
        })
      }
      .width('100%')
      .height('100%')
      .clip(true)
      .onAreaChange((_oldVal: Area, newVal: Area): void => {
        const w: number = Number(newVal.width);
        const h: number = Number(newVal.height);
        if (Number.isFinite(w) && w > 0) {
          this.viewportWidthVp = w;
        }
        if (Number.isFinite(h) && h > 0) {
          this.viewportHeightVp = h;
        }
      })
      .onTouch((event: TouchEvent): void => {
        this.handleTouchEvent(event);
      })

      // 顶部居中页码指示（多图时显示）
      if (this.resolvedUrls().length > 1) {
        Row() {
          Row() {
            Text(`${this.activeIndex + 1} / ${this.resolvedUrls().length}`)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
          }
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .borderRadius(14)
          .backgroundColor('#80000000')
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .margin({ top: 50 })
        .hitTestBehavior(HitTestMode.None)
      }

      // 右上角关闭按钮
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(20)
          .fontColor(['#FFFFFF'])
      }
      .width(40)
      .height(40)
      .borderRadius(20)
      .backgroundColor('#80000000')
      .margin({ top: 44, right: 16 })
      .onClick((): void => {
        this.clearPendingSingleTapTimer();
        this.onClose();
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#E6000000')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
