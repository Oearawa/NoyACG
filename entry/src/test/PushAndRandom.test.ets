/**
 * PushAndRandom.test.ets —— Phase 16C 追更推送通知与首页随机推荐测试
 *
 * 覆盖：
 * - 推送协议层：buildPushReadForm / parsePushList / parsePushRead（ok / login / error / empty / 缺字段防御）
 * - 消息中心纯函数：mergePushUnreadState、markPushItemsReadByBid
 * - UserViewModel：合并 fetchMessageCount 与 fetchUnreadPush 未读总数、未读推送失败静默降级、clearData 重置
 * - 随机推荐协议层：parseRandomBooks（ok / login / 缺 data / 非数组）
 * - HomeViewModel：loadRandomBooks 成功、防抖、BlockedTagManager 屏蔽标签过滤、失败局部降级
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  PushNoticeItem,
  buildPushReadForm,
  parsePushList,
  parsePushRead,
  parseRandomBooks
} from '../main/ets/source/NoyAcgProtocol';
import { RandomBooksPort } from '../main/ets/source/DiscoverySourcePort';
import { UserRepository } from '../main/ets/api/UserRepository';
import { UserViewModel } from '../main/ets/viewmodel/UserViewModel';
import { HomeViewModel } from '../main/ets/viewmodel/HomeViewModel';
import { mergePushUnreadState, markPushItemsReadByBid } from '../main/ets/pages/MessagePage';
import { MessageCount } from '../main/ets/model/Message';
import { UserInfo } from '../main/ets/model/UserInfo';
import { Comic } from '../main/ets/model/Comic';
import { AuthRequiredError, ProtocolError } from '../main/ets/api/ApiErrors';
import { HttpError } from '../main/ets/api/HttpManager';
import { PreferenceManager } from '../main/ets/utils/PreferenceManager';
import { BlockedTagSet } from '../main/ets/utils/BlockedTags';
import { StubDetailSource, delay } from './DetailStubs';

function catchSync(fn: () => void): Error | null {
  try {
    fn();
    return null;
  } catch (e) {
    return e as Error;
  }
}

class StubPushUserRepository extends UserRepository {
  msgCount: MessageCount = new MessageCount();
  unreadPush: PushNoticeItem[] = [];
  unreadPushError: HttpError | null = null;

  override async fetchUserInfo(): Promise<UserInfo> {
    const u: UserInfo = new UserInfo();
    u.uid = '10001';
    u.username = 'tester';
    return u;
  }

  override async fetchMessageCount(): Promise<MessageCount> {
    return this.msgCount;
  }

  override async fetchUnreadPush(): Promise<PushNoticeItem[]> {
    if (this.unreadPushError !== null) {
      throw this.unreadPushError;
    }
    return this.unreadPush.slice();
  }
}

class StubRandomBooksPort implements RandomBooksPort {
  books: Comic[] = [];
  error: HttpError | null = null;
  calls: number = 0;
  delayMs: number = 0;

  async fetchRandomBooks(): Promise<Comic[]> {
    this.calls++;
    if (this.delayMs > 0) {
      await delay(this.delayMs);
    }
    if (this.error !== null) {
      throw this.error;
    }
    return this.books.slice();
  }
}

export default function pushAndRandomTest(): void {
  describe('PushAndRandom_Phase16C', () => {
    // ==================== 推送协议层 ====================
    it('pushProtocolFormsAndDefensiveParsing', 0, () => {
      const form: Record<string, string> = buildPushReadForm(' 66377 ');
      expect(form['comic_id']).assertEqual('66377');
      expect(Object.keys(form).length).assertEqual(1);

      const list: PushNoticeItem[] = parsePushList({
        status: 'ok',
        data: [
          { bid: 66377, name: '作品 A', create_time: 1700000000, update_id: 901 },
          { name: '缺少 bid 应跳过' }
        ]
      }, false);
      expect(list.length).assertEqual(1);
      expect(list[0].bid).assertEqual('66377');
      expect(list[0].name).assertEqual('作品 A');
      expect(list[0].updateId).assertEqual('901');
      expect(list[0].cover.indexOf('/66377/m1.webp') >= 0).assertTrue();
      expect(list[0].unread).assertFalse();

      parsePushRead({ status: 'ok' });
      expect(catchSync(() => parsePushList({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parsePushRead({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parsePushRead({ status: 'error' }))
        instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parsePushList(undefined))
        instanceof ProtocolError).assertTrue();
    });

    // ==================== 推送未读合并与乐观已读 ====================
    it('mergePushUnreadAndOptimisticMarkRead', 0, () => {
      const all: PushNoticeItem[] = [
        { bid: '101', name: 'A', cover: '', updateId: '1', createTime: 100, timeText: '2026-01-01', unread: false },
        { bid: '102', name: 'B', cover: '', updateId: '2', createTime: 100, timeText: '2026-01-01', unread: false }
      ];
      const unread: PushNoticeItem[] = [
        { bid: '101', name: 'A', cover: '', updateId: '1', createTime: 100, timeText: '2026-01-01', unread: true }
      ];

      const merged: PushNoticeItem[] = mergePushUnreadState(all, unread);
      expect(merged[0].unread).assertTrue();
      expect(merged[1].unread).assertFalse();

      const afterRead: PushNoticeItem[] = markPushItemsReadByBid(merged, '101');
      expect(afterRead[0].unread).assertFalse();
      expect(afterRead[1].unread).assertFalse();
    });

    // ==================== UserViewModel 未读总数合并与降级 ====================
    it('userViewModelMergesUnreadPushAndDegradesOnError', 0, async () => {
      const repo: StubPushUserRepository = new StubPushUserRepository();
      const count: MessageCount = new MessageCount();
      count.all = 3;
      repo.msgCount = count;
      repo.unreadPush = [
        { bid: '1', name: 'X', cover: '', updateId: '1', createTime: 0, timeText: '', unread: true },
        { bid: '2', name: 'Y', cover: '', updateId: '2', createTime: 0, timeText: '', unread: true }
      ];
      const vm: UserViewModel = new UserViewModel(repo);
      await vm.refreshUnread();
      expect(vm.unread.all).assertEqual(3);
      expect(vm.unreadPushCount).assertEqual(2);
      expect(vm.unreadTotal).assertEqual(5);

      // 未读推送失败 → 静默降级，不影响原有消息计数
      repo.unreadPushError = new HttpError(500, 'timeout');
      count.all = 4;
      await vm.refreshUnread();
      expect(vm.unread.all).assertEqual(4);
      expect(vm.unreadPushCount).assertEqual(2);

      vm.clearData();
      expect(vm.unreadPushCount).assertEqual(0);
      expect(vm.unreadTotal).assertEqual(0);
    });

    // ==================== 随机推荐协议层 ====================
    it('randomBooksProtocolParsing', 0, () => {
      const books: Comic[] = parseRandomBooks({
        status: 'ok',
        data: [
          { Bid: 501, Bookname: '随机书 1', Author: '作者 A', Ptag: '纯爱 校园' },
          { Bid: 502, Bookname: '随机书 2', Author: '作者 B' }
        ]
      });
      expect(books.length).assertEqual(2);
      expect(books[0].id).assertEqual('501');
      expect(books[0].title).assertEqual('随机书 1');

      expect(catchSync(() => parseRandomBooks({ status: 'login' }))
        instanceof AuthRequiredError).assertTrue();
      expect(catchSync(() => parseRandomBooks({ status: 'ok' }))
        instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parseRandomBooks(undefined))
        instanceof ProtocolError).assertTrue();
    });

    // ==================== HomeViewModel 随机推荐防抖、过滤与局部降级 ====================
    it('homeViewModelRandomBooksFilterDebounceAndPartialError', 0, async () => {
      const prefs: PreferenceManager = PreferenceManager.getInstance();
      prefs.reset();
      await prefs.setBlockedTags(new BlockedTagSet(['屏蔽标签']));

      const randomPort: StubRandomBooksPort = new StubRandomBooksPort();
      const b1: Comic = new Comic('1', '正常作品', '', '作者', '校园');
      b1.ptag = ['校园'];
      const b2: Comic = new Comic('2', '被屏蔽作品', '', '作者', '屏蔽标签');
      b2.ptag = ['屏蔽标签'];
      randomPort.books = [b1, b2];

      const vm: HomeViewModel = new HomeViewModel(new StubDetailSource(), randomPort);
      expect(await vm.loadRandomBooks()).assertTrue();
      expect(vm.randomCount).assertEqual(1);
      expect(vm.randomSource.totalCount()).assertEqual(1);
      expect(vm.randomSource.get(0)?.id ?? '').assertEqual('1');

      // 防抖：在途并发调用仅触发一次请求
      randomPort.delayMs = 40;
      const beforeCalls: number = randomPort.calls;
      const p1: Promise<boolean> = vm.loadRandomBooks();
      const p2: Promise<boolean> = vm.loadRandomBooks();
      await Promise.all([p1, p2]);
      expect(randomPort.calls).assertEqual(beforeCalls + 1);

      // 失败仅置 randomError，不影响其他区块状态
      randomPort.delayMs = 0;
      randomPort.error = new HttpError(500, 'random failed');
      expect(await vm.loadRandomBooks()).assertFalse();
      expect(vm.randomError !== '').assertTrue();
      expect(vm.homeError).assertEqual('');
      expect(vm.errorMessage).assertEqual('');

      prefs.reset();
      vm.dispose();
    });
  });
}
