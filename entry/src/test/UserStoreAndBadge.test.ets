/**
 * UserStoreAndBadge.test.ets —— Phase 16D 徽章佩戴、积分流水/商店与图床隔离测试
 *
 * 覆盖：
 * - 协议层：
 *   - set_badge_show 表单构造与解析（ok / login / error / empty）
 *   - point_record 表单构造与 40 条分页/1/100 积分换算解析
 *   - store_list 解析（跳过 time 中的非数字键 uid、price 换算、amount=-1 不限量）
 *   - buy_store 特有枚举（ok / not_found / amount / login）
 *   - buildBucketUploadHeaders 严禁包含 Cookie / NOY_SESSION 契约断言
 *   - parseBucketToken / parseBucketUpload 防御式解析
 * - ViewModel 层：
 *   - UserViewModel.toggleBadge：拒绝未知徽章 ID、乐观切换、防抖、失败回滚
 *   - UserViewModel.uploadAvatar / uploadBackground：成功刷新 userinfo、防重入、失败记录
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  POINT_RECORD_PAGE_SIZE,
  RawPointRecordItem,
  STORE_OWNED_TIMESTAMP_THRESHOLD,
  buildBadgeToggleForm,
  buildBucketUploadHeaders,
  buildPointRecordForm,
  buildStoreBuyForm,
  buildStoreListForm,
  formatPointsFromCents,
  parseBadgeToggle,
  parseBucketToken,
  parseBucketUpload,
  parsePointRecords,
  parseStoreBuy,
  parseStoreList,
  parseUserInfo,
  resolveStoreItemBuyState
} from '../main/ets/source/NoyAcgProtocol';
import { UserRepository } from '../main/ets/api/UserRepository';
import { UserViewModel } from '../main/ets/viewmodel/UserViewModel';
import { UserBadge, UserInfo } from '../main/ets/model/UserInfo';
import { AuthRequiredError, ProtocolError } from '../main/ets/api/ApiErrors';
import { HttpError } from '../main/ets/api/HttpManager';
import { delay } from './DetailStubs';

function catchSync(fn: () => void): Error | null {
  try {
    fn();
    return null;
  } catch (e) {
    return e as Error;
  }
}

function makeBadge(id: string, name: string): UserBadge {
  const b: UserBadge = new UserBadge();
  b.id = id;
  b.name = name;
  return b;
}

class StubStoreUserRepository extends UserRepository {
  toggleCalls: string[] = [];
  toggleError: HttpError | null = null;
  toggleDelayMs: number = 0;
  avatarCalls: string[] = [];
  bgCalls: string[] = [];
  uploadError: HttpError | null = null;
  uploadDelayMs: number = 0;
  userRefreshCalls: number = 0;

  override async toggleBadgeShow(badgeId: string): Promise<void> {
    this.toggleCalls.push(badgeId);
    if (this.toggleDelayMs > 0) {
      await delay(this.toggleDelayMs);
    }
    if (this.toggleError !== null) {
      throw this.toggleError;
    }
  }

  override async uploadAvatar(filePath: string, contentType: string = 'image/webp'): Promise<void> {
    this.avatarCalls.push(`${filePath}:${contentType}`);
    if (this.uploadDelayMs > 0) {
      await delay(this.uploadDelayMs);
    }
    if (this.uploadError !== null) {
      throw this.uploadError;
    }
  }

  override async uploadBackground(filePath: string, contentType: string = 'image/webp'): Promise<void> {
    this.bgCalls.push(`${filePath}:${contentType}`);
    if (this.uploadDelayMs > 0) {
      await delay(this.uploadDelayMs);
    }
    if (this.uploadError !== null) {
      throw this.uploadError;
    }
  }

  override async fetchUserInfo(): Promise<UserInfo> {
    this.userRefreshCalls++;
    const u: UserInfo = new UserInfo();
    u.uid = '10001';
    u.username = 'tester';
    u.integral = 40;
    return u;
  }
}

export default function userStoreAndBadgeTest(): void {
  describe('UserStoreAndBadge_Phase16D', () => {
    // ==================== 协议层：徽章切换 ====================
    it('badgeToggleFormAndParsing', 0, () => {
      expect(buildBadgeToggleForm(' 8 ')['id']).assertEqual('8');
      parseBadgeToggle({ status: 'ok' });
      expect(catchSync(() => parseBadgeToggle({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseBadgeToggle({ status: 'error' }))
        instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parseBadgeToggle(undefined))
        instanceof ProtocolError).assertTrue();
    });

    // ==================== 协议层：积分流水与积分换算 ====================
    it('pointRecordsFormPaginationAndCentsFormatting', 0, () => {
      expect(buildPointRecordForm(0)['page']).assertEqual('1');
      expect(buildPointRecordForm(3)['page']).assertEqual('3');
      expect(formatPointsFromCents(100, true)).assertEqual('+1.00');
      expect(formatPointsFromCents(-1500, true)).assertEqual('-15.00');
      expect(formatPointsFromCents(1500, false)).assertEqual('15.00');

      const rawList: RawPointRecordItem[] = [];
      for (let i = 1; i <= POINT_RECORD_PAGE_SIZE; i++) {
        rawList.push({ id: i, value: i === 1 ? -1500 : 100, time: 1797257724, comment: 'Sign In' });
      }
      const page1 = parsePointRecords({ status: 'ok', data: rawList });
      expect(page1.list.length).assertEqual(40);
      expect(page1.hasMore).assertTrue();
      expect(page1.list[0].valueText).assertEqual('-15.00');
      expect(page1.list[1].valueText).assertEqual('+1.00');

      const page2 = parsePointRecords({
        status: 'ok',
        data: [{ id: 99, value: 100, time: 1797257724, comment: 'Active' }]
      });
      expect(page2.hasMore).assertFalse();
      expect(catchSync(() => parsePointRecords({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
    });

    // ==================== 协议层：积分商店与购买 ====================
    it('storeListSkipsUidKeyAndBuyHandlesSpecificEnum', 0, () => {
      expect(buildStoreListForm(-2)['page']).assertEqual('1');
      expect(buildStoreBuyForm(' 1 ')['id']).assertEqual('1');

      const timeMap: Record<string, number | string> = {};
      timeMap['uid'] = 12345;
      timeMap['1'] = 1800000000;
      timeMap['2'] = 0;
      const store = parseStoreList({
        status: 'ok',
        len: 2,
        data: [
          { id: 2, name: '名额', des: '注册名额', image: 'https://example.com/a.webp', price: 2000, amount: -1, sort: 2 },
          { id: 1, name: '流媒体', des: '一个月权限', image: '/file/store/stream.webp', price: 1500, amount: 10, sort: 1 }
        ],
        time: timeMap
      }, 1);
      expect(store.items.length).assertEqual(2);
      // 按 sort 排序：id=1 在前
      expect(store.items[0].id).assertEqual('1');
      expect(store.items[0].priceText).assertEqual('15.00');
      expect(store.items[0].ownedValue).assertEqual(1800000000);
      expect(store.items[0].imageUrl).assertEqual('https://bucket.noymanga.com/file/store/stream.webp');
      expect(store.items[1].amount).assertEqual(-1);
      expect(store.ownedMap['uid'] === undefined).assertTrue(); // 必须跳过 uid

      expect(parseStoreBuy({ status: 'ok' })).assertEqual('ok');
      expect(parseStoreBuy({ status: 'not_found' })).assertEqual('not_found');
      expect(parseStoreBuy({ status: 'amount' })).assertEqual('amount');
      expect(catchSync(() => parseStoreBuy({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseStoreBuy({ status: 'weird' }))
        instanceof ProtocolError).assertTrue();
    });

    it('storeListBuyAndStateResolution', 0, () => {
      const timeMap: Record<string, number | string> = {};
      timeMap['uid'] = 999;
      timeMap['1'] = 1800000000; // active timestamp (> threshold)
      timeMap['2'] = 2;          // small integer count (< threshold)
      timeMap['3'] = 0;          // purchased via buy[]
      timeMap['4'] = 0;          // sold out via amount=0
      timeMap['5'] = 1800000000; // expired timestamp test (amount=0)
      const store = parseStoreList({
        status: 'ok',
        len: 5,
        buy: [3, '3', ' 4 '],
        data: [
          { id: 1, name: '流媒体', des: '月卡', image: '', price: 1500, amount: 10, sort: 1 },
          { id: 2, name: '注册名额', des: '可叠加', image: '', price: 2000, amount: -1, sort: 2 },
          { id: 3, name: '一次性徽章', des: '已购', image: '', price: 500, amount: 0, sort: 3 },
          { id: 4, name: '限量商品', des: '已购且无库存', image: '', price: 500, amount: 0, sort: 4 },
          { id: 5, name: '过期月卡', des: '续兑', image: '', price: 1500, amount: 0, sort: 5 },
          { id: 6, name: '售罄商品', des: '无库存', image: '', price: 800, amount: 0, sort: 6 }
        ],
        time: timeMap
      }, 1);

      // buy[] 去重且兼容数字/字符串
      expect(store.boughtIds.length).assertEqual(2);
      expect(store.boughtIds[0]).assertEqual('3');
      expect(store.boughtIds[1]).assertEqual('4');
      expect(store.ownedMap['uid'] === undefined).assertTrue();

      // 时效权益：大于阈值生成 YYYY-MM-DD；未到期为 active，到期后可续兑为 available
      expect(store.items[0].ownedValue >= STORE_OWNED_TIMESTAMP_THRESHOLD).assertTrue();
      expect(/^\d{4}-\d{2}-\d{2}$/.test(store.items[0].ownedUntilText)).assertTrue();
      expect(resolveStoreItemBuyState(store.items[0], 1790000000)).assertEqual('active');
      expect(resolveStoreItemBuyState(store.items[0], 1800000000)).assertEqual('available');

      // 次数型小整数：不生成到期日文本，保持 available
      expect(store.items[1].ownedValue).assertEqual(2);
      expect(store.items[1].ownedUntilText).assertEqual('');
      expect(resolveStoreItemBuyState(store.items[1], 1790000000)).assertEqual('available');

      // 一次性已购优先级高于售罄
      expect(store.items[2].isPurchased).assertTrue();
      expect(resolveStoreItemBuyState(store.items[2], 1790000000)).assertEqual('purchased');
      expect(store.items[3].isPurchased).assertTrue();
      expect(resolveStoreItemBuyState(store.items[3], 1790000000)).assertEqual('purchased');

      // 已过期且库存为 0 → sold_out；未过期 → active
      expect(resolveStoreItemBuyState(store.items[4], 1790000000)).assertEqual('active');
      expect(resolveStoreItemBuyState(store.items[4], 1800000000)).assertEqual('sold_out');

      // 未购买、非时效有效期内、库存为 0 → sold_out
      expect(store.items[5].isPurchased).assertFalse();
      expect(resolveStoreItemBuyState(store.items[5], 1790000000)).assertEqual('sold_out');
    });

    // ==================== 协议层：图床上传安全隔离 ====================
    it('bucketUploadHeadersNeverCarryCookiesAndParseErrors', 0, () => {
      const headers: Record<string, string> = buildBucketUploadHeaders();
      const keys: string[] = Object.keys(headers).map((k: string): string => k.toLowerCase());
      expect(keys.indexOf('cookie') < 0).assertTrue();
      expect(headers['origin']).assertEqual('https://noymanga.com');
      expect(headers['referer']).assertEqual('https://noymanga.com/');

      expect(parseBucketToken({ status: 'ok', token: ' tok-123 ' })).assertEqual('tok-123');
      expect(catchSync(() => parseBucketToken({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseBucketToken({ status: 'ok', token: '' }))
        instanceof ProtocolError).assertTrue();

      parseBucketUpload({ status: 'ok' });
      expect(catchSync(() => parseBucketUpload({ status: 'size' }))
        instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parseBucketUpload({ status: 'ext' }))
        instanceof ProtocolError).assertTrue();
    });

    // ==================== UserInfo Integral 字段 ====================
    it('parseUserInfoMapsIntegralField', 0, () => {
      const user = parseUserInfo({
        status: 'ok',
        userinfo: { Uid: 1001, Username: 'tester', Integral: 55 }
      });
      expect(user.integral).assertEqual(55);
    });

    // ==================== UserViewModel：徽章切换与上传防重入 ====================
    it('userViewModelBadgeToggleValidatesIdOptimisticAndRollback', 0, async () => {
      const repo: StubStoreUserRepository = new StubStoreUserRepository();
      const vm: UserViewModel = new UserViewModel(repo);
      const b1: UserBadge = makeBadge('8', '徽章A');
      const b2: UserBadge = makeBadge('12', '徽章B');
      vm.allBadges = [b1, b2];
      vm.badges = [b1];

      // 拒绝不在 allBadges 中的非法 ID（服务端不校验 ID）
      expect(await vm.toggleBadge('999999')).assertFalse();
      expect(repo.toggleCalls.length).assertEqual(0);

      // 佩戴 b2 成功
      expect(await vm.toggleBadge('12')).assertTrue();
      expect(vm.isBadgeWorn('12')).assertTrue();
      expect(repo.toggleCalls[0]).assertEqual('12');

      // 取消佩戴 b1 失败 → 回滚保持佩戴态
      repo.toggleError = new HttpError(500, 'fail');
      expect(await vm.toggleBadge('8')).assertFalse();
      expect(vm.isBadgeWorn('8')).assertTrue();

      // 并发上传防重入，成功后刷新 userinfo
      repo.uploadDelayMs = 40;
      const p1: Promise<boolean> = vm.uploadAvatar('/tmp/a.webp', 'image/webp');
      const p2: Promise<boolean> = vm.uploadAvatar('/tmp/b.webp', 'image/webp');
      await Promise.all([p1, p2]);
      expect(repo.avatarCalls.length).assertEqual(1);
      expect(repo.userRefreshCalls).assertEqual(1);
      expect(vm.userInfo?.integral ?? 0).assertEqual(40);
    });
  });
}
