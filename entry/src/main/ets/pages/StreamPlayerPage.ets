/**
 * StreamPlayerPage.ets —— 鸿蒙原生流媒体播放器页面（Phase 17C + Phase 17D 沉浸体验与断点续播）
 *
 * 功能：
 * - NavDestination（hideTitleBar + 纯黑全沉浸）+ XComponent + AVPlayer（StreamPlayerController）；
 * - 本地断点续播：首次进入自动续播、每 5 秒节流落盘、暂停/切集/后台/退出立即落盘、播完自动连播；
 * - 手势控制（非锁屏态）：双击播放/暂停、长按临时 2.0x 倍速、横滑进度预览、左滑亮度、右滑音量；
 * - 防误触锁屏按钮：锁屏隐藏顶/底控条并屏蔽滑动/双击/长按手势；
 * - 系统沉浸：隐藏状态栏与导航条、播放中保持屏幕常亮、横竖屏切换，退出时完整还原。
 * - 根 Stack 挂载唯一一个 .bindSheet()。
 */
import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { StreamEpisode } from '../model/StreamDetail';
import { StreamPlayerRouteParam } from '../model/NavParams';
import {
  StreamPlayerController,
  VideoViewportSize,
  formatPlayerTime,
  resolveAspectFitSize
} from '../utils/StreamPlayerController';
import {
  StreamGestureAxis,
  computeSeekPreviewMs,
  computeVerticalStepValue,
  resolveGestureAxis
} from '../utils/StreamGestureHelper';
import { StreamHistoryStore, StreamProgressRecord } from '../utils/StreamHistoryStore';
import { openExternalUrlWithAbilityContext } from '../utils/ExternalLink';
import { ThemeColors, ThemeFonts } from '../utils/Theme';
import { LocalizationManager } from '../utils/LocalizationManager';
import { Logger } from '../utils/Logger';

const TAG: string = 'StreamPlayerPage';
const AUTO_HIDE_DELAY_MS: number = 3000;
const SAVE_THROTTLE_MS: number = 5000;

@ComponentV2
export struct StreamPlayerPage {
  @Consumer('pageStack') pageStack: NavPathStack = new NavPathStack();
  @Param sid: string = '';
  @Param showTitle: string = '';
  @Param domain: string = '';
  @Param episodes: StreamEpisode[] = [];
  @Param initialIndex: number = 0;
  @Param initialPositionMs: number = 0;

  @Local private controller: StreamPlayerController = new StreamPlayerController();
  @Local private lm: LocalizationManager = LocalizationManager.getInstance();
  @Local private showControls: boolean = true;
  @Local private showEpisodeSheet: boolean = false;
  @Local private containerW: number = 0;
  @Local private containerH: number = 0;
  @Local private isDraggingSeek: boolean = false;
  @Local private dragPositionMs: number = 0;

  // Phase 17D：锁屏 / 手势 / 全屏 / 亮度 / 音量状态
  @Local private isLocked: boolean = false;
  @Local private showLockButton: boolean = true;
  @Local private isFullscreenLandscape: boolean = false;
  @Local private isLongPressSpeed: boolean = false;
  @Local private brightnessValue: number = 0.6;
  @Local private hudText: string = '';
  @Local private hudVisible: boolean = false;

  private readonly xComponentController: XComponentController = new XComponentController();
  private hideTimerId: number = -1;
  private lastSavedAtMs: number = 0;
  private preLongPressSpeed: number = 1.0;
  private activeGestureAxis: StreamGestureAxis = 'none';
  private gestureStartX: number = 0;
  private gestureStartTimeMs: number = 0;
  private gestureStartBrightness: number = 0.6;
  private gestureStartVolume: number = 1.0;
  private pendingGestureSeekMs: number = 0;
  private autoNextHandledForIndex: number = -1;

  aboutToAppear(): void {
    this.controller.configure(this.domain, this.episodes, this.showTitle);
    const startIdx: number = this.episodes.length > 0
      ? Math.max(0, Math.min(this.episodes.length - 1, this.initialIndex))
      : 0;
    if (this.episodes.length > 0) {
      void this.controller.switchEpisode(startIdx, this.initialPositionMs);
    }
    void this.setSystemBarsVisible(false);
    this.scheduleAutoHide();
  }

  aboutToDisappear(): void {
    this.clearAutoHideTimer();
    this.persistProgress(true);
    void this.restoreWindowDefaults();
    void this.controller.release();
  }

  private getAbilityContext(): common.UIAbilityContext | undefined {
    try {
      return this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    } catch (e) {
      Logger.warn(TAG, `获取 UIAbilityContext 失败: ${(e as Error).message}`);
      return undefined;
    }
  }

  private async setSystemBarsVisible(visible: boolean): Promise<void> {
    try {
      const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
      if (ctx === undefined) {
        return;
      }
      const win: window.Window = await window.getLastWindow(ctx);
      await win.setWindowSystemBarEnable(visible ? ['status', 'navigation'] : []);
    } catch (e) {
      Logger.warn(TAG, `切换系统栏显隐失败: ${(e as Error).message}`);
    }
  }

  private async setKeepScreenOn(keepOn: boolean): Promise<void> {
    try {
      const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
      if (ctx === undefined) {
        return;
      }
      const win: window.Window = await window.getLastWindow(ctx);
      await win.setWindowKeepScreenOn(keepOn);
    } catch (e) {
      Logger.warn(TAG, `设置屏幕常亮失败: ${(e as Error).message}`);
    }
  }

  private async applyWindowBrightness(brightness: number): Promise<void> {
    try {
      const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
      if (ctx === undefined) {
        return;
      }
      const win: window.Window = await window.getLastWindow(ctx);
      await win.setWindowBrightness(brightness);
    } catch (e) {
      Logger.warn(TAG, `设置窗口亮度失败: ${(e as Error).message}`);
    }
  }

  private async toggleOrientation(): Promise<void> {
    const nextLandscape: boolean = !this.isFullscreenLandscape;
    this.isFullscreenLandscape = nextLandscape;
    try {
      const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
      if (ctx === undefined) {
        return;
      }
      const win: window.Window = await window.getLastWindow(ctx);
      await win.setPreferredOrientation(
        nextLandscape
          ? window.Orientation.AUTO_ROTATION_LANDSCAPE
          : window.Orientation.PORTRAIT
      );
    } catch (e) {
      Logger.warn(TAG, `切换横竖屏失败: ${(e as Error).message}`);
    }
  }

  private async restoreWindowDefaults(): Promise<void> {
    try {
      const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
      if (ctx === undefined) {
        return;
      }
      const win: window.Window = await window.getLastWindow(ctx);
      try {
        await win.setWindowSystemBarEnable(['status', 'navigation']);
      } catch (_e1) {
        // 忽略不支持设备
      }
      try {
        await win.setWindowBrightness(-1);
      } catch (_e2) {
        // 忽略不支持设备
      }
      try {
        await win.setWindowKeepScreenOn(false);
      } catch (_e3) {
        // 忽略不支持设备
      }
      try {
        await win.setPreferredOrientation(window.Orientation.UNSPECIFIED);
      } catch (_e4) {
        // 忽略不支持设备
      }
    } catch (e) {
      Logger.warn(TAG, `恢复窗口默认状态失败: ${(e as Error).message}`);
    }
  }

  private persistProgress(force: boolean): void {
    const cleanSid: string = this.sid.trim();
    const ep: StreamEpisode | null = this.controller.currentEpisode();
    if (cleanSid === '' || ep === null) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.lastSavedAtMs < SAVE_THROTTLE_MS) {
      return;
    }
    this.lastSavedAtMs = now;
    const record: StreamProgressRecord = {
      sid: cleanSid,
      episodeIndex: this.controller.currentIndex,
      episodeSort: ep.sort,
      episodeTitle: ep.displayTitle !== '' ? ep.displayTitle : `第 ${this.controller.currentIndex + 1} 集`,
      positionMs: this.controller.currentTimeMs,
      durationMs: this.controller.durationMs,
      updateTime: now
    };
    void StreamHistoryStore.save(record);
  }

  private clearAutoHideTimer(): void {
    if (this.hideTimerId !== -1) {
      clearTimeout(this.hideTimerId);
      this.hideTimerId = -1;
    }
  }

  private scheduleAutoHide(): void {
    this.clearAutoHideTimer();
    const hasVisibleChrome: boolean = this.isLocked ? this.showLockButton : this.showControls;
    if (!hasVisibleChrome || this.controller.state !== 'playing' ||
      this.isDraggingSeek || this.showEpisodeSheet) {
      return;
    }
    this.hideTimerId = setTimeout((): void => {
      this.hideTimerId = -1;
      if (this.controller.state === 'playing' && !this.isDraggingSeek && !this.showEpisodeSheet) {
        if (this.isLocked) {
          this.showLockButton = false;
        } else {
          this.showControls = false;
          this.showLockButton = false;
        }
      }
    }, AUTO_HIDE_DELAY_MS);
  }

  private handleSingleTap(): void {
    if (this.isLocked) {
      this.showLockButton = !this.showLockButton;
      if (this.showLockButton) {
        this.scheduleAutoHide();
      } else {
        this.clearAutoHideTimer();
      }
      return;
    }
    this.showControls = !this.showControls;
    this.showLockButton = this.showControls;
    if (this.showControls) {
      this.scheduleAutoHide();
    } else {
      this.clearAutoHideTimer();
    }
  }

  private handleDoubleTap(): void {
    if (this.isLocked) {
      return;
    }
    void this.controller.togglePlayPause();
    this.revealAndResetTimer();
  }

  private handleLongPressStart(): void {
    if (this.isLocked || this.controller.state !== 'playing') {
      return;
    }
    this.preLongPressSpeed = this.controller.playbackSpeed;
    this.isLongPressSpeed = true;
    this.controller.setSpeed(2.0);
  }

  private handleLongPressEnd(): void {
    if (!this.isLongPressSpeed) {
      return;
    }
    this.isLongPressSpeed = false;
    this.controller.setSpeed(this.preLongPressSpeed);
  }

  private handlePanStart(event: GestureEvent): void {
    if (this.isLocked) {
      return;
    }
    this.activeGestureAxis = 'none';
    const finger: FingerInfo | undefined = event.fingerList.length > 0 ? event.fingerList[0] : undefined;
    this.gestureStartX = finger !== undefined ? finger.localX : this.containerW / 2;
    this.gestureStartTimeMs = this.controller.currentTimeMs;
    this.gestureStartBrightness = this.brightnessValue;
    this.gestureStartVolume = this.controller.volume;
    this.pendingGestureSeekMs = this.controller.currentTimeMs;
  }

  private handlePanUpdate(event: GestureEvent): void {
    if (this.isLocked) {
      return;
    }
    if (this.activeGestureAxis === 'none') {
      this.activeGestureAxis = resolveGestureAxis(
        this.gestureStartX,
        this.containerW,
        event.offsetX,
        event.offsetY
      );
    }
    if (this.activeGestureAxis === 'seek') {
      if (this.controller.durationMs <= 0) {
        return;
      }
      const preview: number = computeSeekPreviewMs(
        this.gestureStartTimeMs,
        event.offsetX,
        this.containerW,
        this.controller.durationMs
      );
      this.pendingGestureSeekMs = preview;
      this.isDraggingSeek = true;
      this.dragPositionMs = preview;
      this.hudText = `${formatPlayerTime(preview)} / ${formatPlayerTime(this.controller.durationMs)}`;
      this.hudVisible = true;
    } else if (this.activeGestureAxis === 'brightness') {
      const next: number = computeVerticalStepValue(
        this.gestureStartBrightness,
        event.offsetY,
        this.containerH
      );
      this.brightnessValue = next;
      void this.applyWindowBrightness(Math.max(0.05, next));
      this.hudText = `${this.lm.getString($r('app.string.player_hud_brightness'), '亮度')} ${Math.round(next * 100)}%`;
      this.hudVisible = true;
    } else if (this.activeGestureAxis === 'volume') {
      const nextVol: number = computeVerticalStepValue(
        this.gestureStartVolume,
        event.offsetY,
        this.containerH
      );
      this.controller.setVolume(nextVol);
      this.hudText = `${this.lm.getString($r('app.string.player_hud_volume'), '音量')} ${Math.round(nextVol * 100)}%`;
      this.hudVisible = true;
    }
  }

  private handlePanEnd(): void {
    const axis: StreamGestureAxis = this.activeGestureAxis;
    this.activeGestureAxis = 'none';
    this.hudVisible = false;
    if (axis === 'seek' && this.controller.durationMs > 0) {
      this.isDraggingSeek = false;
      this.controller.seekTo(this.pendingGestureSeekMs);
      this.scheduleAutoHide();
    }
  }

  private toggleLock(): void {
    const nextLocked: boolean = !this.isLocked;
    this.isLocked = nextLocked;
    this.showLockButton = true;
    if (nextLocked) {
      this.showControls = false;
      this.showToast(this.lm.getString($r('app.string.player_locked_toast'), '已锁定屏幕'));
    } else {
      this.showControls = true;
      this.showToast(this.lm.getString($r('app.string.player_unlocked_toast'), '已解锁屏幕'));
    }
    this.scheduleAutoHide();
  }

  private revealAndResetTimer(): void {
    this.showControls = true;
    this.showLockButton = true;
    this.scheduleAutoHide();
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2000 });
    } catch (e) {
      Logger.warn(TAG, `Toast 展示失败: ${(e as Error).message}`);
    }
  }

  private currentEpisodeTitle(): string {
    const ep: StreamEpisode | null = this.controller.currentEpisode();
    if (ep === null) {
      return '';
    }
    return ep.displayTitle !== '' ? ep.displayTitle : `第 ${this.controller.currentIndex + 1} 集`;
  }

  private viewportSize(): VideoViewportSize {
    return resolveAspectFitSize(
      this.containerW,
      this.containerH,
      this.controller.videoWidth,
      this.controller.videoHeight
    );
  }

  private displayedTimeMs(): number {
    return this.isDraggingSeek ? this.dragPositionMs : this.controller.currentTimeMs;
  }

  private speedLabel(): string {
    const s: number = this.controller.playbackSpeed;
    return Number.isInteger(s) ? `${s.toFixed(1)}x` : `${s}x`;
  }

  private openExternal(): void {
    const url: string = this.controller.currentPlayUrl;
    if (url === '') {
      this.showToast(this.lm.getString($r('app.string.stream_legacy_unsupported'), '暂不支持旧版流媒体格式'));
      return;
    }
    const abilityCtx: common.UIAbilityContext | undefined = this.getAbilityContext();
    void openExternalUrlWithAbilityContext(url, abilityCtx).then((ok: boolean) => {
      if (!ok) {
        this.showToast(this.lm.getString($r('app.string.stream_open_external_failed'), '无法拉起外部播放器'));
      }
    });
  }

  private handleSelectEpisode(index: number): void {
    this.persistProgress(true);
    this.autoNextHandledForIndex = -1;
    this.showEpisodeSheet = false;
    void this.controller.switchEpisode(index, 0);
    this.revealAndResetTimer();
  }

  @Monitor('controller.currentTimeMs')
  onPlaybackTimeUpdated(): void {
    if (this.controller.state === 'playing' && this.controller.currentTimeMs > 0) {
      this.persistProgress(false);
    }
  }

  @Monitor('controller.state')
  onPlayerStateChanged(): void {
    const s: string = this.controller.state;
    if (s === 'playing') {
      void this.setKeepScreenOn(true);
      this.scheduleAutoHide();
    } else {
      void this.setKeepScreenOn(false);
      this.clearAutoHideTimer();
      if (s === 'paused') {
        this.persistProgress(true);
      } else if (s === 'completed') {
        this.persistProgress(true);
        if (this.controller.hasNext() && this.autoNextHandledForIndex !== this.controller.currentIndex) {
          this.autoNextHandledForIndex = this.controller.currentIndex;
          this.showToast(this.lm.getString($r('app.string.player_auto_next_toast'), '即将自动播放下一集'));
          void this.controller.playNext();
        } else {
          this.showControls = true;
          this.showLockButton = true;
        }
      } else if (s === 'error') {
        this.showControls = true;
        this.showLockButton = true;
      }
    }
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Center }) {
        // 1. 视频画布层
        XComponent({
          id: 'stream_video_surface',
          type: XComponentType.SURFACE,
          controller: this.xComponentController
        })
          .width(this.viewportSize().width > 0 ? this.viewportSize().width : '100%')
          .height(this.viewportSize().height > 0 ? this.viewportSize().height : '100%')
          .onLoad(() => {
            const surfaceId: string = this.xComponentController.getXComponentSurfaceId();
            this.controller.attachSurface(surfaceId);
          })

        // 2. 全屏手势热区（单击 / 双击 / 长按 2x / 滑动调节）
        Column()
          .width('100%')
          .height('100%')
          .gesture(
            GestureGroup(
              GestureMode.Exclusive,
              TapGesture({ count: 2 }).onAction(() => {
                this.handleDoubleTap();
              }),
              TapGesture({ count: 1 }).onAction(() => {
                this.handleSingleTap();
              }),
              LongPressGesture({ repeat: false, duration: 400 })
                .onAction(() => {
                  this.handleLongPressStart();
                })
                .onActionEnd(() => {
                  this.handleLongPressEnd();
                })
                .onActionCancel(() => {
                  this.handleLongPressEnd();
                }),
              PanGesture({ direction: PanDirection.All, distance: 8 })
                .onActionStart((event: GestureEvent) => {
                  this.handlePanStart(event);
                })
                .onActionUpdate((event: GestureEvent) => {
                  this.handlePanUpdate(event);
                })
                .onActionEnd(() => {
                  this.handlePanEnd();
                })
                .onActionCancel(() => {
                  this.handlePanEnd();
                })
            )
          )

        // 3. 长按 2.0x 微标
        if (this.isLongPressSpeed) {
          Column() {
            Text($r('app.string.player_long_press_2x'))
              .fontSize(12)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFF')
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .borderRadius(14)
              .backgroundColor('rgba(0,0,0,0.68)')
              .margin({ top: 68 })
            Blank()
          }
          .width('100%')
          .height('100%')
          .alignItems(HorizontalAlign.Center)
          .hitTestBehavior(HitTestMode.None)
        }

        // 4. 手势调节居中 HUD 浮层
        if (this.hudVisible) {
          Text(this.hudText)
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
            .padding({ left: 18, right: 18, top: 10, bottom: 10 })
            .borderRadius(12)
            .backgroundColor('rgba(0,0,0,0.72)')
            .hitTestBehavior(HitTestMode.None)
        }

        // 5. 中部状态层（缓冲/初始化/错误）
        if (this.controller.state === 'error') {
          this.ErrorOverlay()
        } else if (this.controller.isBuffering || this.controller.state === 'initializing') {
          LoadingProgress()
            .width(42)
            .height(42)
            .color('#FFFFFF')
            .hitTestBehavior(HitTestMode.None)
        }

        // 6. 顶栏与底栏控条（锁屏时隐藏）
        if (this.showControls && !this.isLocked) {
          Column() {
            this.TopBar()
            Blank()
              .hitTestBehavior(HitTestMode.None)
            this.BottomBar()
          }
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.Transparent)
        }

        // 7. 左侧防误触锁屏按钮
        if (this.showLockButton || this.isLocked) {
          Row() {
            Stack({ alignContent: Alignment.Center }) {
              SymbolGlyph(this.isLocked ? $r('sys.symbol.lock_fill') : $r('sys.symbol.lock_open'))
                .fontSize(20)
                .fontColor([this.isLocked ? ThemeColors.PRIMARY : '#FFFFFF'])
            }
            .width(42)
            .height(42)
            .borderRadius(21)
            .backgroundColor('rgba(0,0,0,0.52)')
            .margin({ left: 16 })
            .onClick(() => {
              this.toggleLock();
            })
            Blank()
              .hitTestBehavior(HitTestMode.None)
          }
          .width('100%')
          .height('100%')
          .alignItems(VerticalAlign.Center)
          .hitTestBehavior(HitTestMode.Transparent)
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#000000')
      .onAreaChange((_oldValue: Area, newValue: Area) => {
        const w: number = Number(newValue.width);
        const h: number = Number(newValue.height);
        if (Number.isFinite(w) && w > 0) {
          this.containerW = w;
        }
        if (Number.isFinite(h) && h > 0) {
          this.containerH = h;
        }
      })
      .bindSheet(this.showEpisodeSheet!!, this.EpisodeSheet(), {
        height: SheetSize.MEDIUM,
        showClose: true,
        title: { title: this.lm.getString($r('app.string.player_episodes'), '选集') },
        onDisappear: () => {
          this.scheduleAutoHide();
        }
      })
    }
    .hideTitleBar(true)
    .backgroundColor('#000000')
    .onHidden(() => {
      this.clearAutoHideTimer();
      this.persistProgress(true);
      void this.setKeepScreenOn(false);
      this.controller.onBackground();
    })
  }

  @Builder
  TopBar() {
    Row({ space: 10 }) {
      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontSize(22)
          .fontColor(['#FFFFFF'])
      }
      .width(40)
      .height(40)
      .borderRadius(20)
      .backgroundColor('rgba(0,0,0,0.35)')
      .onClick(() => {
        this.pageStack.pop();
      })

      Column({ space: 2 }) {
        Text(this.showTitle)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.currentEpisodeTitle() !== '') {
          Text(this.currentEpisodeTitle())
            .fontSize(12)
            .fontColor('rgba(255,255,255,0.75)')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.arrow_up_right'))
          .fontSize(20)
          .fontColor(['#FFFFFF'])
      }
      .width(40)
      .height(40)
      .borderRadius(20)
      .backgroundColor('rgba(0,0,0,0.35)')
      .onClick(() => {
        this.revealAndResetTimer();
        this.openExternal();
      })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 28, bottom: 12 })
    .linearGradient({
      direction: GradientDirection.Bottom,
      colors: [['rgba(0,0,0,0.75)', 0.0], ['rgba(0,0,0,0.0)', 1.0]]
    })
  }

  @Builder
  ErrorOverlay() {
    Column({ space: 12 }) {
      SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
        .fontSize(36)
        .fontColor(['#F87171'])
      Text(this.controller.errorMessage !== ''
        ? this.controller.errorMessage
        : this.lm.getString($r('app.string.player_play_failed'), '播放失败'))
        .fontSize(ThemeFonts.BODY_SMALL)
        .fontColor('#FFFFFF')
        .textAlign(TextAlign.Center)
        .constraintSize({ maxWidth: 320 })
      Row({ space: 12 }) {
        Button($r('app.string.player_retry_episode'))
          .height(36)
          .backgroundColor(ThemeColors.PRIMARY)
          .fontColor(ThemeColors.ON_PRIMARY)
          .onClick(() => {
            void this.controller.retryCurrent();
          })
        Button($r('app.string.player_open_in_browser'))
          .height(36)
          .backgroundColor('rgba(255,255,255,0.2)')
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.openExternal();
          })
      }
    }
    .padding(20)
    .borderRadius(16)
    .backgroundColor('rgba(0,0,0,0.72)')
  }

  @Builder
  BottomBar() {
    Column({ space: 8 }) {
      // 进度条行
      Row({ space: 10 }) {
        Text(formatPlayerTime(this.displayedTimeMs()))
          .fontSize(12)
          .fontColor('#FFFFFF')
          .width(48)
          .textAlign(TextAlign.Center)

        Slider({
          value: this.controller.durationMs > 0
            ? Math.min(this.controller.durationMs, this.displayedTimeMs())
            : 0,
          min: 0,
          max: this.controller.durationMs > 0 ? this.controller.durationMs : 100,
          step: 1000
        })
          .layoutWeight(1)
          .trackColor('rgba(255,255,255,0.3)')
          .selectedColor(ThemeColors.PRIMARY)
          .blockColor('#FFFFFF')
          .enabled(this.controller.durationMs > 0)
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.Begin || mode === SliderChangeMode.Moving) {
              this.isDraggingSeek = true;
              this.dragPositionMs = value;
              this.clearAutoHideTimer();
            } else if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.dragPositionMs = value;
              this.isDraggingSeek = false;
              this.controller.seekTo(value);
              this.persistProgress(true);
              this.scheduleAutoHide();
            }
          })

        Text(formatPlayerTime(this.controller.durationMs))
          .fontSize(12)
          .fontColor('rgba(255,255,255,0.8)')
          .width(48)
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 播放控制行
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.backward_end_fill'))
            .fontSize(20)
            .fontColor([this.controller.hasPrevious() ? '#FFFFFF' : 'rgba(255,255,255,0.35)'])
        }
        .width(36)
        .height(36)
        .onClick(() => {
          this.revealAndResetTimer();
          if (this.controller.hasPrevious()) {
            this.persistProgress(true);
            this.autoNextHandledForIndex = -1;
            void this.controller.playPrevious();
          } else {
            this.showToast(this.lm.getString($r('app.string.player_no_prev_episode'), '已经是第一集'));
          }
        })

        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph(this.controller.state === 'playing'
            ? $r('sys.symbol.pause_fill')
            : $r('sys.symbol.play_fill'))
            .fontSize(24)
            .fontColor(['#FFFFFF'])
        }
        .width(42)
        .height(42)
        .borderRadius(21)
        .backgroundColor('rgba(255,255,255,0.18)')
        .onClick(() => {
          void this.controller.togglePlayPause();
          this.revealAndResetTimer();
        })

        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.forward_end_fill'))
            .fontSize(20)
            .fontColor([this.controller.hasNext() ? '#FFFFFF' : 'rgba(255,255,255,0.35)'])
        }
        .width(36)
        .height(36)
        .onClick(() => {
          this.revealAndResetTimer();
          if (this.controller.hasNext()) {
            this.persistProgress(true);
            this.autoNextHandledForIndex = -1;
            void this.controller.playNext();
          } else {
            this.showToast(this.lm.getString($r('app.string.player_no_next_episode'), '已经是最后一集'));
          }
        })

        Blank()

        Text(this.speedLabel())
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .padding({ left: 9, right: 9, top: 6, bottom: 6 })
          .borderRadius(14)
          .backgroundColor('rgba(255,255,255,0.18)')
          .onClick(() => {
            this.controller.cycleSpeed();
            this.revealAndResetTimer();
          })

        Text($r('app.string.player_episodes'))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .borderRadius(14)
          .backgroundColor('rgba(255,255,255,0.18)')
          .onClick(() => {
            this.clearAutoHideTimer();
            this.showEpisodeSheet = true;
          })

        // 全屏 / 旋转按钮
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph(this.isFullscreenLandscape
            ? $r('sys.symbol.arrow_down_right_and_arrow_up_left')
            : $r('sys.symbol.arrow_up_left_and_arrow_down_right'))
            .fontSize(18)
            .fontColor(['#FFFFFF'])
        }
        .width(36)
        .height(36)
        .borderRadius(18)
        .backgroundColor('rgba(255,255,255,0.18)')
        .onClick(() => {
          void this.toggleOrientation();
          this.revealAndResetTimer();
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 26 })
    .linearGradient({
      direction: GradientDirection.Top,
      colors: [['rgba(0,0,0,0.8)', 0.0], ['rgba(0,0,0,0.0)', 1.0]]
    })
  }

  @Builder
  EpisodeSheet() {
    Column() {
      List({ space: 8 }) {
        ForEach(this.controller.episodes, (ep: StreamEpisode, index: number) => {
          ListItem() {
            Row() {
              Text(ep.displayTitle !== '' ? ep.displayTitle : `第 ${index + 1} 集`)
                .fontSize(14)
                .fontWeight(index === this.controller.currentIndex ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(index === this.controller.currentIndex ? ThemeColors.PRIMARY : ThemeColors.TEXT_STRONG)
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (index === this.controller.currentIndex) {
                SymbolGlyph($r('sys.symbol.play_fill'))
                  .fontSize(14)
                  .fontColor([ThemeColors.PRIMARY])
              }
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 12, bottom: 12 })
            .borderRadius(12)
            .backgroundColor(index === this.controller.currentIndex
              ? ThemeColors.SURFACE
              : ThemeColors.CARD)
            .onClick(() => {
              this.handleSelectEpisode(index);
            })
          }
        }, (ep: StreamEpisode, index: number) => `${ep.id}_${index}_${ep.path}`)
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 20 })
  }
}

@Builder
export function StreamPlayerPageBuilder(name: string, param?: object) {
  StreamPlayerPage({
    sid: playerParamSid(param),
    showTitle: playerParamTitle(param),
    domain: playerParamDomain(param),
    episodes: playerParamEpisodes(param),
    initialIndex: playerParamIndex(param),
    initialPositionMs: playerParamPositionMs(param)
  })
}

function playerParamSid(param?: object): string {
  return param instanceof StreamPlayerRouteParam ? param.sid : '';
}

function playerParamTitle(param?: object): string {
  return param instanceof StreamPlayerRouteParam ? param.title : '';
}

function playerParamDomain(param?: object): string {
  return param instanceof StreamPlayerRouteParam ? param.domain : '';
}

function playerParamEpisodes(param?: object): StreamEpisode[] {
  return param instanceof StreamPlayerRouteParam ? param.episodes : [];
}

function playerParamIndex(param?: object): number {
  return param instanceof StreamPlayerRouteParam ? param.initialIndex : 0;
}

function playerParamPositionMs(param?: object): number {
  return param instanceof StreamPlayerRouteParam ? param.initialPositionMs : 0;
}
