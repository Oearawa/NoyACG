/**
 * FavoritesPhase16A.test.ets —— Phase 16A 收藏分类 CRUD、批量管理与章节更新检测测试
 *
 * 覆盖：
 * - 协议层：
 *   - class/add、class/edit、class/delete 表单构造与 status 解析（ok / login / error / empty）
 *   - favorites/add（含 added: true/false、class_id_err、login）、favorites/delete、favorites/change
 *   - change/batch、delete/batch 重复同名字段编码（book_ids=a&book_ids=b&...）与去重保序
 *   - chapter_updates JSON body 构造、20 项分批切片、parseChapterUpdates（ok / bid_err / login / 防御式解析）
 *   - parseAccountFavoriteClassMap 防御式解析
 * - ViewModel 层：
 *   - ShelfViewModel 分类新建/重命名/删除（删除当前选中分类自动切回 all）
 *   - ShelfViewModel 批量移动/删除（选择态、退出清空、防抖、失败回滚）
 *   - ShelfViewModel 追更检测（命中计数、未登录与异常静默降级）
 *   - ComicDetailViewModel 分类选择器（未收藏走 addFavorite、已收藏走 changeFavoriteClass、防抖、失败回滚）
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  FAVORITE_CLASS_ALL,
  FAVORITE_CLASS_DEFAULT,
  buildChapterUpdatesBody,
  buildFavoriteAddForm,
  buildFavoriteChangeBatchFormEncoded,
  buildFavoriteChangeForm,
  buildFavoriteClassAddForm,
  buildFavoriteClassDeleteForm,
  buildFavoriteClassEditForm,
  buildFavoriteDeleteBatchFormEncoded,
  buildFavoriteDeleteForm,
  chunkChapterUpdateBids,
  normalizeChapterUpdateBids,
  parseAccountFavoriteClassMap,
  parseBookDetailJson,
  parseChapterUpdates,
  parseFavoriteAdd,
  parseFavoriteStatus
} from '../main/ets/source/NoyAcgProtocol';
import { AccountFavoriteRepository } from '../main/ets/api/AccountFavoriteRepository';
import { ShelfViewModel } from '../main/ets/viewmodel/ShelfViewModel';
import { ComicDetailViewModel } from '../main/ets/viewmodel/ComicDetailViewModel';
import { Comic } from '../main/ets/model/Comic';
import { FavoriteClass } from '../main/ets/model/FavoriteClass';
import { AuthRequiredError, ProtocolError } from '../main/ets/api/ApiErrors';
import { HttpError } from '../main/ets/api/HttpManager';
import { noyAcgSource } from '../main/ets/source/NoyAcgSource';
import { InMemoryReadingStore, StubAccountFavPort, StubDetailSource } from './DetailStubs';
import { BOOK_DETAIL_FULL_DERIVED } from './fixtures/FixtureData';

function catchSync(fn: () => void): Error | null {
  try {
    fn();
    return null;
  } catch (e) {
    return e as Error;
  }
}

function makeClass(id: string, name: string): FavoriteClass {
  const c: FavoriteClass = new FavoriteClass();
  c.id = id;
  c.name = name;
  return c;
}

export default function favoritesPhase16ATest() {
  describe('FavoritesPhase16A', () => {
    // ==================== 协议层：分类 CRUD ====================
    it('classCrudFormsTrimValues', 0, () => {
      const addForm: Record<string, string> = buildFavoriteClassAddForm('  待看  ');
      expect(addForm['name']).assertEqual('待看');
      expect(Object.keys(addForm).length).assertEqual(1);

      const editForm: Record<string, string> = buildFavoriteClassEditForm(' cid-1 ', ' 已看完 ');
      expect(editForm['class_id']).assertEqual('cid-1');
      expect(editForm['name']).assertEqual('已看完');
      expect(Object.keys(editForm).length).assertEqual(2);

      const delForm: Record<string, string> = buildFavoriteClassDeleteForm(' cid-2 ');
      expect(delForm['class_id']).assertEqual('cid-2');
      expect(Object.keys(delForm).length).assertEqual(1);
    });

    it('favoriteStatusHandlesOkLoginErrorEmpty', 0, () => {
      parseFavoriteStatus({ status: 'ok' }, '新增分类');
      expect(catchSync(() => parseFavoriteStatus({ status: 'login' }, '新增分类'))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseFavoriteStatus({ status: 'error' }, '新增分类'))
        instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parseFavoriteStatus(undefined, '新增分类'))
        instanceof ProtocolError).assertTrue();
    });

    // ==================== 协议层：单条收藏 add / delete / change ====================
    it('favoriteAddDeleteChangeForms', 0, () => {
      const addForm: Record<string, string> = buildFavoriteAddForm(' 66377 ', ' cid-1 ');
      expect(addForm['bid']).assertEqual('66377');
      expect(addForm['class_id']).assertEqual('cid-1');

      const addDefault: Record<string, string> = buildFavoriteAddForm('66377');
      expect(addDefault['class_id']).assertEqual(FAVORITE_CLASS_DEFAULT);

      const delForm: Record<string, string> = buildFavoriteDeleteForm(' 66377 ');
      expect(delForm['bid']).assertEqual('66377');

      const changeForm: Record<string, string> = buildFavoriteChangeForm(' 66377 ', ' cid-2 ');
      expect(changeForm['bid']).assertEqual('66377');
      expect(changeForm['class']).assertEqual('cid-2');

      const changeFallback: Record<string, string> = buildFavoriteChangeForm('66377', '');
      expect(changeFallback['class']).assertEqual(FAVORITE_CLASS_DEFAULT);
    });

    it('favoriteAddParseHandlesAddedClassIdErrAndLogin', 0, () => {
      expect(parseFavoriteAdd({ status: 'ok', added: true }).added).assertTrue();
      expect(parseFavoriteAdd({ status: 'ok', added: false }).added).assertFalse();
      expect(parseFavoriteAdd({ status: 'ok' }).added).assertFalse();
      expect(catchSync(() => parseFavoriteAdd({ status: 'class_id_err' }))
        instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parseFavoriteAdd({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
    });

    // ==================== 协议层：批量重复字段表单编码 ====================
    it('batchFormsUseRepeatedBookIdsField', 0, () => {
      const changeEncoded: string = buildFavoriteChangeBatchFormEncoded(
        ['66377', ' 66378 ', '66377', ''], 'cid-abc');
      expect(changeEncoded).assertEqual('book_ids=66377&book_ids=66378&class=cid-abc');

      const deleteEncoded: string = buildFavoriteDeleteBatchFormEncoded(
        ['66377', '66378', '66377']);
      expect(deleteEncoded).assertEqual('book_ids=66377&book_ids=66378&type=book');
    });

    // ==================== 协议层：chapter_updates & class_map ====================
    it('chapterUpdatesNormalizationChunkingAndParsing', 0, () => {
      const ids: string[] = [];
      for (let i = 1; i <= 25; i++) {
        ids.push(String(i));
      }
      ids.push('abc');
      ids.push('0');
      ids.push('5'); // 重复

      const normalized: number[] = normalizeChapterUpdateBids(ids);
      expect(normalized.length).assertEqual(25);
      const chunks: number[][] = chunkChapterUpdateBids(normalized);
      expect(chunks.length).assertEqual(2);
      expect(chunks[0].length).assertEqual(20);
      expect(chunks[1].length).assertEqual(5);

      const body: Record<string, Object> = buildChapterUpdatesBody(chunks[0]);
      expect(Array.isArray(body['bids'])).assertTrue();

      const parsed = parseChapterUpdates({
        status: 'ok',
        data: [
          { bid: 66377, has_update: true },
          { bid: '66378', has_update: false },
          { has_update: true }
        ]
      });
      expect(parsed.length).assertEqual(2);
      expect(parsed[0].bid).assertEqual('66377');
      expect(parsed[0].hasUpdate).assertTrue();
      expect(parsed[1].bid).assertEqual('66378');
      expect(parsed[1].hasUpdate).assertFalse();

      expect(catchSync(() => parseChapterUpdates({
        status: 'bid_err',
        msg: 'bids must contain 1 to 20 items'
      })) instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parseChapterUpdates({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
    });

    it('parseAccountFavoriteClassMapDefensive', 0, () => {
      const map: Record<string, string> = parseAccountFavoriteClassMap({
        status: 'ok',
        class_map: {
          '66377': 'cid-1',
          '66378': ''
        }
      });
      expect(map['66377']).assertEqual('cid-1');
      expect(map['66378']).assertEqual('');
      expect(Object.keys(parseAccountFavoriteClassMap(undefined)).length).assertEqual(0);
    });

    // ==================== ShelfViewModel：分类 CRUD ====================
    it('shelfClassCrudAndFallbackToAllWhenActiveDeleted', 0, async () => {
      const port: StubAccountFavPort = new StubAccountFavPort();
      port.classes = [makeClass('c1', '待看'), makeClass('c2', '收藏')];
      port.favoriteIds = ['101', '102'];
      const vm: ShelfViewModel = new ShelfViewModel(new AccountFavoriteRepository(port));

      await vm.loadFavoriteClasses();
      expect(vm.favoriteClasses.length).assertEqual(2);

      // 新建
      expect(await vm.addFavoriteClass('新分类')).assertTrue();
      expect(port.addClassCalls.length).assertEqual(1);
      expect(port.addClassCalls[0]).assertEqual('新分类');

      // 重命名
      expect(await vm.renameFavoriteClass('c1', '必看')).assertTrue();
      expect(port.editClassCalls[0]).assertEqual('c1:必看');

      // 选中 c1 后删除 c1 → 自动切回 all 并刷新列表
      await vm.selectFavoriteClass('c1');
      expect(vm.activeClassId).assertEqual('c1');
      const getCallsBeforeDelete: number = port.getCalls;
      expect(await vm.deleteFavoriteClass('c1')).assertTrue();
      expect(port.deleteClassCalls[0]).assertEqual('c1');
      expect(vm.activeClassId).assertEqual(FAVORITE_CLASS_ALL);
      expect(port.getCalls > getCallsBeforeDelete).assertTrue();
    });

    // ==================== ShelfViewModel：批量管理防抖与回滚 ====================
    it('shelfBatchModeMoveDeleteRollbackAndDebounce', 0, async () => {
      const port: StubAccountFavPort = new StubAccountFavPort();
      port.favoriteIds = ['101', '102', '103'];
      const vm: ShelfViewModel = new ShelfViewModel(new AccountFavoriteRepository(port));
      await vm.loadAccount(true);
      expect(vm.accountList.length).assertEqual(3);

      vm.enterBatchMode();
      vm.toggleSelectBid('101');
      vm.toggleSelectBid('102');
      expect(vm.selectedBids.length).assertEqual(2);

      // 退出批量模式清空选中态
      vm.exitBatchMode();
      expect(vm.isBatchMode).assertFalse();
      expect(vm.selectedBids.length).assertEqual(0);

      // 批量删除失败 → 回滚列表且保留选中态
      vm.enterBatchMode();
      vm.toggleSelectBid('101');
      port.writeError = new HttpError(500, 'server error');
      expect(await vm.batchDeleteSelected()).assertFalse();
      expect(vm.accountList.length).assertEqual(3);
      expect(vm.selectedBids.length).assertEqual(1);

      // 防抖：在途并发调用仅触发一次
      port.writeError = null;
      port.writeDelayMs = 40;
      const p1: Promise<boolean> = vm.batchMoveToClass('c1');
      const p2: Promise<boolean> = vm.batchMoveToClass('c1');
      await Promise.all([p1, p2]);
      expect(port.changeBatchCalls.length).assertEqual(1);
      expect(vm.isBatchMode).assertFalse();

      // 批量删除成功
      port.writeDelayMs = 0;
      vm.enterBatchMode();
      vm.toggleSelectBid('101');
      vm.toggleSelectBid('102');
      expect(await vm.batchDeleteSelected()).assertTrue();
      expect(vm.accountList.length).assertEqual(1);
      expect(vm.accountList[0].id).assertEqual('103');
      expect(port.deleteBatchCalls.length).assertEqual(2);
    });

    // ==================== ShelfViewModel：追更检测 ====================
    it('shelfChapterUpdatesDetectsAndDegradesSilently', 0, async () => {
      const port: StubAccountFavPort = new StubAccountFavPort();
      port.favoriteIds = ['101', '102'];
      port.updateItems = [
        { bid: '101', hasUpdate: true },
        { bid: '102', hasUpdate: false }
      ];
      const vm: ShelfViewModel = new ShelfViewModel(new AccountFavoriteRepository(port));
      await vm.loadAccount(true);

      const count: number = await vm.checkChapterUpdates();
      expect(count).assertEqual(1);
      expect(vm.hasChapterUpdate('101')).assertTrue();
      expect(vm.hasChapterUpdate('102')).assertFalse();

      // 接口失败时静默降级返回 -1
      port.updateError = new HttpError(500, 'timeout');
      expect(await vm.checkChapterUpdates()).assertEqual(-1);

      // 未登录时静默降级返回 -1
      port.updateError = new AuthRequiredError('login');
      expect(await vm.checkChapterUpdates()).assertEqual(-1);
    });

    // ==================== ComicDetailViewModel：分类选择器 ====================
    it('detailClassPickerAddsWhenUnfavAndChangesWhenFav', 0, async () => {
      const src: StubDetailSource = new StubDetailSource();
      src.detail = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900201');
      const store: InMemoryReadingStore = new InMemoryReadingStore();
      const fav: StubAccountFavPort = new StubAccountFavPort();
      fav.classes = [makeClass('c1', '必看')];
      const vm: ComicDetailViewModel = new ComicDetailViewModel(
        src, store, undefined, fav, undefined, (): boolean => true);

      await vm.loadDetail('900201');
      await vm.loadFavoriteClasses();
      expect(vm.favoriteClasses.length).assertEqual(1);
      expect(vm.isFavorite).assertFalse();

      // 未收藏 → 调用 addFavorite
      expect(await vm.saveFavoriteToClass('c1')).assertTrue();
      expect(fav.addFavoriteCalls.length).assertEqual(1);
      expect(fav.addFavoriteCalls[0]).assertEqual('900201:c1');
      expect(vm.isFavorite).assertTrue();
      expect(vm.currentFavoriteClassId).assertEqual('c1');

      // 已收藏 → 调用 changeFavoriteClass
      expect(await vm.saveFavoriteToClass(FAVORITE_CLASS_DEFAULT)).assertTrue();
      expect(fav.changeClassCalls.length).assertEqual(1);
      expect(fav.changeClassCalls[0]).assertEqual('900201:default');
      expect(vm.currentFavoriteClassId).assertEqual(FAVORITE_CLASS_DEFAULT);

      // 失败回滚保持之前分类
      fav.writeError = new HttpError(500, 'failed');
      expect(await vm.saveFavoriteToClass('c1')).assertFalse();
      expect(vm.currentFavoriteClassId).assertEqual(FAVORITE_CLASS_DEFAULT);
      expect(vm.isFavorite).assertTrue();
    });

    it('detailResetsAndHydratesCurrentFavoriteClassFromCache', 0, async () => {
      const src: StubDetailSource = new StubDetailSource();
      const d1 = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900201');
      d1.id = '900201';
      d1.favorited = true;
      src.detailById['900201'] = d1;

      const d2 = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900202');
      d2.id = '900202';
      d2.favorited = true;
      src.detailById['900202'] = d2;

      const d3 = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900203');
      d3.id = '900203';
      d3.favorited = false;
      src.detailById['900203'] = d3;

      const store: InMemoryReadingStore = new InMemoryReadingStore();
      const fav: StubAccountFavPort = new StubAccountFavPort();
      fav.cachedClassMap['900201'] = 'cid-fav-1';
      fav.cachedClassMap['900202'] = ''; // 未分类空串应映射为 'default'

      const vm: ComicDetailViewModel = new ComicDetailViewModel(
        src, store, undefined, fav, undefined, (): boolean => true);
      await vm.loadDetail('900201');
      expect(vm.currentFavoriteClassId).assertEqual('cid-fav-1');

      await vm.loadDetail('900202', true);
      expect(vm.currentFavoriteClassId).assertEqual(FAVORITE_CLASS_DEFAULT);

      // 切换至未收藏漫画时应重置为空串
      await vm.loadDetail('900203', true);
      expect(vm.currentFavoriteClassId).assertEqual('');

      // clearFavoriteClassCache 调用安全无异常
      noyAcgSource.clearFavoriteClassCache();
      expect(noyAcgSource.getCachedFavoriteClass('900201') === undefined).assertTrue();
    });

    // ==================== 回归：超过 20 本收藏防误判 ====================
    it('detailOver20FavoritesNotMisclassifiedOnPage1Miss', 0, async () => {
      const src: StubDetailSource = new StubDetailSource();
      const d = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900999');
      d.id = '900999';
      d.favorited = false;
      src.detail = d;
      const store: InMemoryReadingStore = new InMemoryReadingStore();
      const fav: StubAccountFavPort = new StubAccountFavPort();
      // /get 第 1 页只包含其它 20 本书，不包含 900999
      const page1Ids: string[] = [];
      for (let i = 1; i <= 20; i++) {
        page1Ids.push(String(i));
      }
      fav.favoriteIds = page1Ids;

      const vm: ComicDetailViewModel = new ComicDetailViewModel(
        src, store, undefined, fav, undefined, (): boolean => true);
      await vm.loadDetail('900999');
      expect(vm.isFavorite).assertFalse();

      // toggle 返回 ok 后保持 true，不被第 1 页未命中误覆盖为 false
      await vm.toggleFavorite();
      expect(vm.isFavorite).assertTrue();
      expect(fav.getCalls).assertEqual(0);

      // 重入详情页时，若详情 favorited 为 null（回退 /get 第 1 页未命中），也不得误置为 false
      const unknownDetail = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900999');
      unknownDetail.id = '900999';
      unknownDetail.favorited = null;
      src.detail = unknownDetail;
      await vm.resyncFavoriteOnReentry();
      expect(vm.isFavorite).assertTrue();

      // 重入详情页时，若权威详情 favorited 为 true，继续保持 true
      const authTrueDetail = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900999');
      authTrueDetail.id = '900999';
      authTrueDetail.favorited = true;
      src.detail = authTrueDetail;
      await vm.resyncFavoriteOnReentry();
      expect(vm.isFavorite).assertTrue();
    });

    // ==================== 回归：未登录点击收藏不改状态不写本地 ====================
    it('detailUnauthenticatedFavoritePromptsLoginWithoutLocalWrite', 0, async () => {
      class SpyReadingStore extends InMemoryReadingStore {
        favoriteToggleCalls: number = 0;
        override async toggleFavorite(comicId: string, title: string, coverUrl: string): Promise<boolean> {
          this.favoriteToggleCalls++;
          return await super.toggleFavorite(comicId, title, coverUrl);
        }
      }
      const src: StubDetailSource = new StubDetailSource();
      const d = parseBookDetailJson(BOOK_DETAIL_FULL_DERIVED, '900201');
      d.favorited = true;
      src.detail = d;
      const store: SpyReadingStore = new SpyReadingStore();
      store.favorite = true; // 模拟旧本地收藏脏数据
      store.failOnFavorite = true;
      const fav: StubAccountFavPort = new StubAccountFavPort();
      const vm: ComicDetailViewModel = new ComicDetailViewModel(
        src, store, undefined, fav, undefined, (): boolean => false);

      await vm.loadDetail('900201');
      expect(vm.isFavorite).assertFalse(); // 未登录忽略详情 F 和本地脏值

      await vm.toggleFavorite();
      expect(vm.isFavorite).assertFalse();
      expect(fav.toggleCalls.length).assertEqual(0);
      expect(vm.favoriteNotice.indexOf('登录') >= 0).assertTrue();
      expect(store.favoriteToggleCalls).assertEqual(0);

      // 分类保存同样拦截未登录
      expect(await vm.saveFavoriteToClass('c1')).assertFalse();
      expect(fav.addFavoriteCalls.length).assertEqual(0);
      expect(store.favoriteToggleCalls).assertEqual(0);
      expect(vm.isFavorite).assertFalse();
    });
  });
}
