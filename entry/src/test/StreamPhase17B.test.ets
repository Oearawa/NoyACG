/**
 * StreamPhase17B.test.ets —— Phase 17B 流媒体浏览、收藏、详情选集与无权限引导单元测试
 *
 * 覆盖：
 * - normalizeStreamSid（正数 / 负号搜索结果 / 带空格 / 0 / 非法字符）
 * - StreamListViewModel：'list' 与 'favorites' 加载、分页、去重、noAccess 与 login 分流
 * - StreamDetailViewModel：加载（含负号 sid 归一化）、noAccess/login、toggleFavorite 乐观更新成功与失败回滚
 */
import { describe, it, expect } from '@ohos/hypium';
import { AuthRequiredError, StreamNoAccessError } from '../main/ets/api/ApiErrors';
import { StreamRepository } from '../main/ets/api/StreamRepository';
import { StreamDetail, StreamListResult } from '../main/ets/model/StreamDetail';
import { StreamItem } from '../main/ets/model/HomeFeed';
import { normalizeStreamSid } from '../main/ets/model/NavParams';
import { StreamListViewModel } from '../main/ets/viewmodel/StreamListViewModel';
import { StreamDetailViewModel } from '../main/ets/viewmodel/StreamDetailViewModel';

function makeStreamItem(id: string, title: string, version: number = 1): StreamItem {
  const item: StreamItem = new StreamItem();
  item.id = id;
  item.title = title;
  item.version = version;
  return item;
}

type StubErrorMode = 'none' | 'noAccess' | 'login' | 'network';

function throwStubError(mode: StubErrorMode, message: string): void {
  if (mode === 'noAccess') {
    throw new StreamNoAccessError();
  }
  if (mode === 'login') {
    throw new AuthRequiredError();
  }
  if (mode === 'network') {
    throw new Error(message);
  }
}

class StubStreamRepository extends StreamRepository {
  listPages: Record<string, StreamListResult> = {};
  favPages: Record<string, StreamListResult> = {};
  detailResult: StreamDetail | null = null;
  lastRequestedSid: string = '';
  lastRequestedVersion: number | undefined = undefined;
  listErrorMode: StubErrorMode = 'none';
  favErrorMode: StubErrorMode = 'none';
  infoErrorMode: StubErrorMode = 'none';
  toggleErrorMode: StubErrorMode = 'none';
  toggleErrorMessage: string = 'network failed';
  toggleReturn: boolean = true;
  toggleCalls: number = 0;

  override async fetchStreamList(page: number): Promise<StreamListResult> {
    throwStubError(this.listErrorMode, 'list failed');
    const found: StreamListResult | undefined = this.listPages[String(page)];
    return found !== undefined ? found : new StreamListResult([], 0, page, false);
  }

  override async fetchStreamFavorites(page: number): Promise<StreamListResult> {
    throwStubError(this.favErrorMode, 'fav failed');
    const found: StreamListResult | undefined = this.favPages[String(page)];
    return found !== undefined ? found : new StreamListResult([], 0, page, false);
  }

  override async fetchStreamInfo(sid: string, version?: number): Promise<StreamDetail> {
    this.lastRequestedSid = sid;
    this.lastRequestedVersion = version;
    throwStubError(this.infoErrorMode, 'info failed');
    if (this.detailResult !== null) {
      return this.detailResult;
    }
    const d: StreamDetail = new StreamDetail();
    d.id = sid;
    d.title = '测试动画';
    d.favorites = 10;
    d.favorited = false;
    return d;
  }

  override async toggleStreamFavorite(_sid: string): Promise<boolean> {
    this.toggleCalls++;
    throwStubError(this.toggleErrorMode, this.toggleErrorMessage);
    return this.toggleReturn;
  }
}

export default function streamPhase17BTest(): void {
  describe('StreamPhase17B', () => {
    it('normalizeStreamSidHandlesPositiveNegativeAndInvalid', 0, () => {
      expect(normalizeStreamSid('147')).assertEqual('147');
      expect(normalizeStreamSid('-147')).assertEqual('147');
      expect(normalizeStreamSid(' -205 ')).assertEqual('205');
      expect(normalizeStreamSid('00147')).assertEqual('147');
      expect(normalizeStreamSid('0')).assertEqual('');
      expect(normalizeStreamSid('-0')).assertEqual('');
      expect(normalizeStreamSid('abc')).assertEqual('');
      expect(normalizeStreamSid('147a')).assertEqual('');
      expect(normalizeStreamSid('')).assertEqual('');
    });

    it('streamListViewModelSupportsPaginationAndAccessBranch', 0, async () => {
      const repo: StubStreamRepository = new StubStreamRepository();
      repo.listPages['1'] = new StreamListResult([
        makeStreamItem('101', '动画 A', 2),
        makeStreamItem('102', '动画 B', 1)
      ], 3, 1, true);
      repo.listPages['2'] = new StreamListResult([
        makeStreamItem('102', '动画 B 重复', 1),
        makeStreamItem('103', '动画 C', 3)
      ], 3, 2, false);

      const listVm: StreamListViewModel = new StreamListViewModel('list', repo);
      await listVm.ensureLoaded();
      expect(listVm.items.length).assertEqual(2);
      expect(listVm.total).assertEqual(3);
      expect(listVm.hasMore).assertTrue();
      expect(listVm.needsStreamAccess).assertFalse();
      expect(listVm.needsLogin).assertFalse();

      await listVm.loadMore();
      expect(listVm.items.length).assertEqual(3);
      expect(listVm.items[2].id).assertEqual('103');
      expect(listVm.hasMore).assertFalse();

      // noAccess 分流：needsStreamAccess=true 且 needsLogin=false
      repo.listErrorMode = 'noAccess';
      await listVm.refresh(false);
      expect(listVm.needsStreamAccess).assertTrue();
      expect(listVm.needsLogin).assertFalse();
      expect(listVm.items.length).assertEqual(0);

      // login 分流
      repo.listErrorMode = 'login';
      await listVm.refresh(false);
      expect(listVm.needsLogin).assertTrue();
      expect(listVm.needsStreamAccess).assertFalse();
    });

    it('streamListViewModelFavoritesModeAndNoAccess', 0, async () => {
      const repo: StubStreamRepository = new StubStreamRepository();
      repo.favPages['1'] = new StreamListResult([
        makeStreamItem('201', '收藏动画', 1)
      ], 1, 1, false);

      const favVm: StreamListViewModel = new StreamListViewModel('favorites', repo);
      await favVm.ensureLoaded();
      expect(favVm.items.length).assertEqual(1);
      expect(favVm.items[0].id).assertEqual('201');
      expect(favVm.needsStreamAccess).assertFalse();

      repo.favErrorMode = 'noAccess';
      await favVm.refresh(false);
      expect(favVm.needsStreamAccess).assertTrue();
      expect(favVm.needsLogin).assertFalse();
    });

    it('streamDetailViewModelLoadsNormalizesAndRollsBackFavorite', 0, async () => {
      const repo: StubStreamRepository = new StubStreamRepository();
      const d: StreamDetail = new StreamDetail();
      d.id = '147';
      d.title = '千岁同学';
      d.favorited = false;
      d.favorites = 10;
      repo.detailResult = d;

      const vm: StreamDetailViewModel = new StreamDetailViewModel(repo);
      await vm.load('-147', 2);
      expect(repo.lastRequestedSid).assertEqual('147');
      expect(repo.lastRequestedVersion).assertEqual(2);
      expect(vm.detail !== null).assertTrue();
      expect(vm.needsStreamAccess).assertFalse();

      // 乐观收藏成功
      const ok: boolean = await vm.toggleFavorite();
      expect(ok).assertTrue();
      expect(vm.detail?.favorited).assertTrue();
      expect(vm.detail?.favorites).assertEqual(11);

      // 失败回滚（普通错误）
      repo.toggleErrorMode = 'network';
      repo.toggleErrorMessage = 'network failed';
      const fail1: boolean = await vm.toggleFavorite();
      expect(fail1).assertFalse();
      expect(vm.detail?.favorited).assertTrue();
      expect(vm.detail?.favorites).assertEqual(11);
      expect(vm.errorMessage).assertEqual('network failed');

      // 失败回滚（noAccess）
      repo.toggleErrorMode = 'noAccess';
      const fail2: boolean = await vm.toggleFavorite();
      expect(fail2).assertFalse();
      expect(vm.detail?.favorited).assertTrue();
      expect(vm.detail?.favorites).assertEqual(11);
      expect(vm.needsStreamAccess).assertTrue();
      expect(vm.needsLogin).assertFalse();

      // load 遇到 noAccess / login
      repo.infoErrorMode = 'noAccess';
      await vm.load('147');
      expect(vm.needsStreamAccess).assertTrue();
      expect(vm.needsLogin).assertFalse();

      repo.infoErrorMode = 'login';
      await vm.load('147');
      expect(vm.needsLogin).assertTrue();
      expect(vm.needsStreamAccess).assertFalse();
    });
  });
}
