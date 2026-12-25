/**
 * StreamPhase17A.test.ets —— Phase 17A 流媒体协议层、数据模型、权限闭环与仓储层单元测试
 *
 * 覆盖：
 * - stream_list / favorites/stream/get 正常分页解析（version / cover / hasMore 边界）
 * - stream_info 完整样本解析（domain / series[] 按 sort 升序 / favorited / displayTitle）
 * - get_stream_hash / stream_toggle_fav 解析与 5 个表单构造函数
 * - noAccess 权限分支：5 个仓储方法均抛出 StreamNoAccessError，且绝不触发会话失效回调
 * - login 会话失效分支：抛出 AuthRequiredError 并触发会话失效回调
 * - buildStreamPlayUrl 实测样例、尾部 `/`、缺前导 `/`、非法 scheme、已编码防双重编码
 * - formatStreamEpisodeTitle：- 01 / - 13.5 / EP01 / 第01集 / OVA 回退 sort 与文件名
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  AuthRequiredError,
  ProtocolError,
  StreamNoAccessError,
  notifyIfSessionExpired
} from '../main/ets/api/ApiErrors';
import {
  PATH_STREAM_FAVORITES,
  PATH_STREAM_HASH,
  PATH_STREAM_INFO,
  PATH_STREAM_LIST,
  PATH_STREAM_TOGGLE_FAV,
  StreamHttpExecutor,
  StreamRepository
} from '../main/ets/api/StreamRepository';
import {
  NOY_STREAM_ORIGIN,
  RawStreamFavoritesEnvelope,
  RawStreamHashEnvelope,
  RawStreamInfoEnvelope,
  RawStreamListEnvelope,
  RawStreamStatusEnvelope,
  buildStreamFavoritesForm,
  buildStreamHashForm,
  buildStreamInfoForm,
  buildStreamListForm,
  buildStreamPlayUrl,
  buildStreamToggleFavForm,
  formatStreamEpisodeTitle,
  parseStreamFavorites,
  parseStreamHash,
  parseStreamInfo,
  parseStreamList,
  parseStreamToggleFav
} from '../main/ets/source/NoyAcgProtocol';
import { StreamDetail, StreamListResult } from '../main/ets/model/StreamDetail';

interface RecordedCall {
  path: string;
  encodedForm: string;
}

const DEFAULT_STATUS_RESPONSE: RawStreamStatusEnvelope = { status: 'ok' };

class MockStreamExecutor implements StreamHttpExecutor {
  calls: RecordedCall[] = [];
  nextResponse: Object = DEFAULT_STATUS_RESPONSE;

  async postFormEncoded(path: string, encodedForm: string): Promise<Object> {
    const call: RecordedCall = { path: path, encodedForm: encodedForm };
    this.calls.push(call);
    return this.nextResponse;
  }
}

function catchSync(fn: () => void): Error | null {
  try {
    fn();
    return null;
  } catch (e) {
    return e as Error;
  }
}

async function catchAsync(fn: () => Promise<void>): Promise<Error | null> {
  try {
    await fn();
    return null;
  } catch (e) {
    return e as Error;
  }
}

export default function streamPhase17ATest(): void {
  describe('StreamPhase17A', () => {
    it('formBuildersEncodeParametersProperly', 0, () => {
      expect(buildStreamListForm(2)).assertEqual('page=2&stream_all=1');
      expect(buildStreamListForm(0, '0')).assertEqual('page=1&stream_all=0');

      expect(buildStreamInfoForm('147')).assertEqual('sid=147&stream_all=1');
      expect(buildStreamInfoForm('147', 0)).assertEqual('sid=147&stream_all=1');
      expect(buildStreamInfoForm('147', 3)).assertEqual('sid=147&stream_all=1&version=3');
      expect(buildStreamInfoForm(' 147 ', 5, '0')).assertEqual('sid=147&stream_all=0&version=5');

      expect(buildStreamHashForm('147', 2)).assertEqual('sid=147&page=2');
      expect(buildStreamToggleFavForm(' 147 ')).assertEqual('sid=147');
      expect(buildStreamFavoritesForm(3)).assertEqual('page=3&stream_all=1');
    });

    it('parseStreamListAndFavoritesPaginationAndVersion', 0, () => {
      const listRaw: RawStreamListEnvelope = {
        status: 'ok',
        len: 45,
        data: [
          {
            sid: 147,
            version: 2,
            name: '弹珠汽水瓶里的千岁同学',
            des: '简介',
            tags: '校园,恋爱',
            count: 14,
            views: 1200,
            favorites: 340,
            f: true,
            up_time: 1700000000
          },
          {
            sid: '148',
            version: '4',
            name: '第二部作品',
            f: 0
          }
        ]
      };
      const page1: StreamListResult = parseStreamList(listRaw, 1);
      expect(page1.items.length).assertEqual(2);
      expect(page1.total).assertEqual(45);
      expect(page1.page).assertEqual(1);
      expect(page1.hasMore).assertTrue();
      expect(page1.items[0].id).assertEqual('147');
      expect(page1.items[0].version).assertEqual(2);
      expect(page1.items[0].cover).assertEqual(`${NOY_STREAM_ORIGIN}/147/cover.webp`);
      expect(page1.items[0].favorited).assertTrue();
      expect(page1.items[1].id).assertEqual('148');
      expect(page1.items[1].version).assertEqual(4);
      expect(page1.items[1].favorited).assertFalse();

      // 边界：page * 20 >= len 时 hasMore 为 false
      const page3: StreamListResult = parseStreamList(listRaw, 3);
      expect(page3.hasMore).assertFalse();

      // favorites/stream/get 使用 count 作为总数
      const favRaw: RawStreamFavoritesEnvelope = {
        status: 'ok',
        count: 20,
        data: [
          { sid: 201, version: 1, name: '收藏动画', f: 1 }
        ]
      };
      const favPage1: StreamListResult = parseStreamFavorites(favRaw, 1);
      expect(favPage1.total).assertEqual(20);
      expect(favPage1.items.length).assertEqual(1);
      expect(favPage1.items[0].version).assertEqual(1);
      expect(favPage1.items[0].cover).assertEqual(`${NOY_STREAM_ORIGIN}/201/cover.webp`);
      expect(favPage1.hasMore).assertFalse();

      const favMoreRaw: RawStreamFavoritesEnvelope = {
        status: 'ok',
        count: 21,
        data: [
          { sid: 201, version: 1, name: '收藏动画' }
        ]
      };
      expect(parseStreamFavorites(favMoreRaw, 1).hasMore).assertTrue();

      // 缺 len 时回退 items.length >= 20
      const noLenRaw: RawStreamListEnvelope = {
        status: 'ok',
        data: [{ sid: 1, name: '仅一条' }]
      };
      const noLenRes: StreamListResult = parseStreamList(noLenRaw, 1);
      expect(noLenRes.total).assertEqual(1);
      expect(noLenRes.hasMore).assertFalse();
    });

    it('parseStreamInfoSortsSeriesAndMapsFields', 0, () => {
      const infoRaw: RawStreamInfoEnvelope = {
        status: 'ok',
        data: {
          sid: 147,
          version: 3,
          name: '弹珠汽水瓶里的千岁同学',
          des: '青春群像剧',
          tags: '校园,青春',
          count: 2,
          views: 9999,
          favorites: 500,
          f: '1',
          up_time: 1730000000,
          domain: 'https://stream-box.noyteam.online',
          series: [
            {
              id: 102,
              sid: 147,
              path: '/d/147/[ANi]  弹珠汽水瓶里的千岁同学 - 13.5 [1080P][Baha][WEB-DL][AAC AVC][CHT][MP4].mp4',
              sort: 13.5,
              created_at: '2026-01-02'
            },
            {
              id: 101,
              sid: 147,
              path: '/d/147/[ANi] 弹珠汽水瓶里的千岁同学 - 01 [1080P][MP4].mp4',
              sort: 1,
              created_at: '2026-01-01'
            }
          ]
        }
      };
      const detail: StreamDetail = parseStreamInfo(infoRaw);
      expect(detail.id).assertEqual('147');
      expect(detail.version).assertEqual(3);
      expect(detail.title).assertEqual('弹珠汽水瓶里的千岁同学');
      expect(detail.cover).assertEqual(`${NOY_STREAM_ORIGIN}/147/cover.webp`);
      expect(detail.favorited).assertTrue();
      expect(detail.domain).assertEqual('https://stream-box.noyteam.online');
      expect(detail.series.length).assertEqual(2);
      expect(detail.series[0].sort).assertEqual(1);
      expect(detail.series[0].displayTitle).assertEqual('第 01 集');
      expect(detail.series[1].sort).assertEqual(13.5);
      expect(detail.series[1].displayTitle).assertEqual('第 13.5 集');

      expect(catchSync(() => parseStreamInfo({ status: 'ok' })) instanceof ProtocolError).assertTrue();
      expect(catchSync(() => parseStreamInfo({ status: 'ok', data: { name: '缺 sid' } }))
        instanceof ProtocolError).assertTrue();
    });

    it('parseStreamHashAndToggleFav', 0, () => {
      const hashRaw: RawStreamHashEnvelope = { status: 'ok', hash: ' abc123hash ' };
      expect(parseStreamHash(hashRaw)).assertEqual('abc123hash');
      expect(catchSync(() => parseStreamHash({ status: 'ok', hash: '' }))
        instanceof ProtocolError).assertTrue();

      const favOk: RawStreamStatusEnvelope = { status: 'ok' };
      expect(parseStreamToggleFav(favOk)).assertTrue();
      expect(catchSync(() => parseStreamToggleFav({ status: 'error' }))
        instanceof ProtocolError).assertTrue();
    });

    it('noAccessBranchThrowsStreamNoAccessErrorWithoutLogoutAcrossAllEndpoints', 0, async () => {
      const executor: MockStreamExecutor = new MockStreamExecutor();
      let sessionExpiredCount: number = 0;
      const repo: StreamRepository = new StreamRepository(executor, () => {
        sessionExpiredCount++;
      });

      const noAccessBody: RawStreamStatusEnvelope = { status: 'noAccess' };
      executor.nextResponse = noAccessBody;

      // 同时确认 notifyIfSessionExpired 严格忽略 StreamNoAccessError
      expect(notifyIfSessionExpired(new StreamNoAccessError(), () => {
        sessionExpiredCount++;
      })).assertFalse();

      const e1: Error | null = await catchAsync(async () => {
        await repo.fetchStreamList(1);
      });
      const e2: Error | null = await catchAsync(async () => {
        await repo.fetchStreamInfo('147', 2);
      });
      const e3: Error | null = await catchAsync(async () => {
        await repo.fetchStreamHash('147', 1);
      });
      const e4: Error | null = await catchAsync(async () => {
        await repo.toggleStreamFavorite('147');
      });
      const e5: Error | null = await catchAsync(async () => {
        await repo.fetchStreamFavorites(1);
      });

      expect(e1 instanceof StreamNoAccessError).assertTrue();
      expect(e2 instanceof StreamNoAccessError).assertTrue();
      expect(e3 instanceof StreamNoAccessError).assertTrue();
      expect(e4 instanceof StreamNoAccessError).assertTrue();
      expect(e5 instanceof StreamNoAccessError).assertTrue();
      expect(sessionExpiredCount).assertEqual(0);

      expect(executor.calls.length).assertEqual(5);
      expect(executor.calls[0].path).assertEqual(PATH_STREAM_LIST);
      expect(executor.calls[0].encodedForm).assertEqual('page=1&stream_all=1');
      expect(executor.calls[1].path).assertEqual(PATH_STREAM_INFO);
      expect(executor.calls[1].encodedForm).assertEqual('sid=147&stream_all=1&version=2');
      expect(executor.calls[2].path).assertEqual(PATH_STREAM_HASH);
      expect(executor.calls[2].encodedForm).assertEqual('sid=147&page=1');
      expect(executor.calls[3].path).assertEqual(PATH_STREAM_TOGGLE_FAV);
      expect(executor.calls[3].encodedForm).assertEqual('sid=147');
      expect(executor.calls[4].path).assertEqual(PATH_STREAM_FAVORITES);
      expect(executor.calls[4].encodedForm).assertEqual('page=1&stream_all=1');

      // 对比验证：status='login' 仍须抛出 AuthRequiredError 并触发会话过期回调
      const loginBody: RawStreamStatusEnvelope = { status: 'login' };
      executor.nextResponse = loginBody;
      const loginErr: Error | null = await catchAsync(async () => {
        await repo.fetchStreamList(1);
      });
      expect(loginErr instanceof AuthRequiredError).assertTrue();
      expect(sessionExpiredCount).assertEqual(1);
    });

    it('buildStreamPlayUrlMatchesVerifiedSampleAndHandlesEdgeCases', 0, () => {
      const domain: string = 'https://stream-box.noyteam.online';
      const path: string =
        '/d/147/[ANi]  弹珠汽水瓶里的千岁同学 - 13.5 [1080P][Baha][WEB-DL][AAC AVC][CHT][MP4].mp4';
      const expected: string =
        'https://stream-box.noyteam.online/d/147/[ANi]%20%20%E5%BC%B9%E7%8F%A0%E6%B1%BD%E6%B0%B4%E7%93%B6%E9%87%8C%E7%9A%84%E5%8D%83%E5%B2%81%E5%90%8C%E5%AD%A6%20-%2013.5%20[1080P][Baha][WEB-DL][AAC%20AVC][CHT][MP4].mp4';

      const actual: string = buildStreamPlayUrl(domain, path);
      expect(actual).assertEqual(expected);
      expect(actual.indexOf('hash=')).assertEqual(-1);

      // 末尾带 `/` 的 domain + 缺少前导 `/` 的 path
      expect(buildStreamPlayUrl(`${domain}/`, path.substring(1))).assertEqual(expected);

      // 已编码路径避免双重编码
      const encodedOnlyPath: string = '/d/147/[ANi]%20%E6%B5%8B%E8%AF%95%20-%2001.mp4';
      expect(buildStreamPlayUrl(domain, encodedOnlyPath)).assertEqual(`${domain}${encodedOnlyPath}`);

      // 非法 scheme / 空值返回 ''
      expect(buildStreamPlayUrl('ftp://stream-box.noyteam.online', path)).assertEqual('');
      expect(buildStreamPlayUrl('', path)).assertEqual('');
      expect(buildStreamPlayUrl(domain, '')).assertEqual('');
      expect(buildStreamPlayUrl('javascript:alert(1)', path)).assertEqual('');
    });

    it('formatStreamEpisodeTitleExtractsNumbersAndFallbacks', 0, () => {
      expect(formatStreamEpisodeTitle('/d/1/[ANi] 番剧名 - 01 [1080P].mp4', 1)).assertEqual('第 01 集');
      expect(formatStreamEpisodeTitle(
        '/d/147/[ANi]  弹珠汽水瓶里的千岁同学 - 13.5 [1080P][Baha][WEB-DL][AAC AVC][CHT][MP4].mp4',
        14
      )).assertEqual('第 13.5 集');
      expect(formatStreamEpisodeTitle('/d/2/Show.EP05.1080p.mp4', 5)).assertEqual('第 05 集');
      expect(formatStreamEpisodeTitle('/d/3/作品 第12集 完结.mp4', 12)).assertEqual('第 12 集');
      expect(formatStreamEpisodeTitle('/d/4/Special_OVA.mp4', 2)).assertEqual('第 2 集');
      expect(formatStreamEpisodeTitle('/d/4/Special_OVA.mp4', 0)).assertEqual('Special_OVA');
    });
  });
}
