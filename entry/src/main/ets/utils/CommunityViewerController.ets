/**
 * CommunityViewerController.ets —— 社区全屏大图查看器状态控制器
 *
 * 提升至 Index.ets 最顶层 Stack 渲染，确保查看大图时完全覆盖底部 5 Tab / 侧边栏与状态栏，
 * 支持单张与多图画廊浏览、当前下标追踪、剧透图按张解锁，并统一响应系统侧滑返回关闭。
 */
@ObservedV2
export class CommunityViewerController {
  private static instance?: CommunityViewerController;

  @Trace imageUrls: string[] = [];
  @Trace spoilerLockedFlags: boolean[] = [];
  @Trace currentIndex: number = 0;
  @Trace imageUrl: string = '';

  static getInstance(): CommunityViewerController {
    if (CommunityViewerController.instance === undefined) {
      CommunityViewerController.instance = new CommunityViewerController();
    }
    return CommunityViewerController.instance;
  }

  isOpen(): boolean {
    return this.imageUrls.length > 0;
  }

  open(url: string): void {
    this.openGallery([url], 0);
  }

  openGallery(urls: string[], initialIndex: number = 0, spoilerLocked?: boolean[]): void {
    const cleaned: string[] = [];
    const flags: boolean[] = [];
    let mappedIndex: number = 0;
    let foundInitial: boolean = false;

    for (let i = 0; i < urls.length; i++) {
      const trimmed: string = urls[i].trim();
      if (trimmed === '') {
        continue;
      }
      if (i === initialIndex) {
        mappedIndex = cleaned.length;
        foundInitial = true;
      }
      cleaned.push(trimmed);
      const locked: boolean = spoilerLocked !== undefined &&
        i < spoilerLocked.length &&
        spoilerLocked[i] === true;
      flags.push(locked);
    }

    if (cleaned.length === 0) {
      return;
    }

    if (!foundInitial) {
      mappedIndex = Math.max(0, Math.min(Math.floor(initialIndex), cleaned.length - 1));
    }

    this.imageUrls = cleaned;
    this.spoilerLockedFlags = flags;
    this.currentIndex = mappedIndex;
    this.imageUrl = cleaned[mappedIndex];
  }

  setCurrentIndex(index: number): void {
    if (this.imageUrls.length === 0) {
      return;
    }
    const safeIdx: number = Math.max(0, Math.min(Math.floor(index), this.imageUrls.length - 1));
    this.currentIndex = safeIdx;
    this.imageUrl = this.imageUrls[safeIdx];
  }

  unlockSpoilerAt(index: number): void {
    if (index < 0 || index >= this.spoilerLockedFlags.length) {
      return;
    }
    if (!this.spoilerLockedFlags[index]) {
      return;
    }
    const next: boolean[] = this.spoilerLockedFlags.slice();
    next[index] = false;
    this.spoilerLockedFlags = next;
  }

  close(): void {
    this.imageUrls = [];
    this.spoilerLockedFlags = [];
    this.currentIndex = 0;
    this.imageUrl = '';
  }

  closeIfOpen(): boolean {
    if (this.isOpen()) {
      this.close();
      return true;
    }
    return false;
  }
}
