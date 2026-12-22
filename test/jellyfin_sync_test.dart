import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/jellyfin_service.dart';
import 'package:framelet/services/media_library.dart';
import 'package:framelet/services/scraper_service.dart';

import 'support/memory_credential_store.dart';

const _session = JellyfinSession(
  baseUrl: 'http://192.168.1.10:8096',
  token: 'token',
  userId: 'user',
  serverName: '家里 NAS',
  product: 'Jellyfin Server',
);

MediaSource _source() => MediaSource(
  id: 'jf1',
  name: 'Jellyfin',
  kind: MediaSourceKind.jellyfin,
  address: 'http://192.168.1.10:8096',
  username: 'demo',
  enabled: true,
);

ScannedVideo _jfVideo({
  String summary = '旧简介',
  String rating = '7.0',
  int sizeBytes = 100,
  DateTime? modified,
}) => ScannedVideo(
  sourceId: 'jf1',
  path: 'jf://movie/m1/影片/影片.mkv',
  title: '影片',
  kind: MediaKind.movie,
  sizeBytes: sizeBytes,
  modified: modified ?? DateTime(2024, 1, 1),
  summary: summary,
  rating: rating,
  tmdbId: 100,
  tmdbTitle: '影片',
  metadataOrigin: ScannedVideo.metadataRemote,
);

void main() {
  tearDown(() {
    JellyfinService.requestOverrideForTesting = null;
    JellyfinService.clearSession();
  });

  test('T15：远端只改简介和评分时下一轮可看到变化，手动匹配保留', () async {
    final rounds = <ScannedVideo>[
      _jfVideo(summary: '旧简介', rating: '7.0'),
      _jfVideo(summary: '新简介', rating: '8.5'),
      _jfVideo(summary: '远端后来', rating: '6.0'),
    ];
    var index = 0;
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: MemoryFrameletStore(),
      scanRunner: (source, password, onProgress) async =>
          ScanResult(videos: [rounds[index++]]),
    )..autoScrapeAfterScan = false;
    await library.addOrUpdateSource(_source());

    await library.scan('jf1');
    var current = library.findVideo('jf1', 'jf://movie/m1/影片/影片.mkv')!;
    expect(current.summary, '旧简介');
    expect(current.rating, '7.0');

    // 文件字段（标题/大小/首播日期）没变，仅服务器元数据变化。
    await library.scan('jf1');
    expect(library.outcomeOf('jf1')?.updated, 1);
    current = library.findVideo('jf1', 'jf://movie/m1/影片/影片.mkv')!;
    expect(current.summary, '新简介');
    expect(current.rating, '8.5');

    // 手动匹配后，远端刷新不能覆盖人工修正。
    await library.applyCandidate(
      current,
      [current],
      const ScrapeCandidate(
        name: '手动匹配名',
        mediaType: 'movie',
        overview: '手动简介',
        rating: '9.9',
      ),
    );
    current = library.findVideo('jf1', 'jf://movie/m1/影片/影片.mkv')!;
    expect(current.metadataOrigin, ScannedVideo.metadataManual);
    expect(current.summary, '手动简介');
    expect(current.tmdbTitle, '手动匹配名');

    await library.scan('jf1');
    current = library.findVideo('jf1', 'jf://movie/m1/影片/影片.mkv')!;
    expect(current.summary, '手动简介');
    expect(current.rating, '9.9');
    expect(current.tmdbTitle, '手动匹配名');
    expect(current.metadataOrigin, ScannedVideo.metadataManual);
  });

  test('T15：旧版本未标记来源的远端匹配保守保留', () {
    final old = ScannedVideo(
      sourceId: 'jf1',
      path: 'jf://movie/m1/影片/影片.mkv',
      title: '影片',
      kind: MediaKind.movie,
      sizeBytes: 100,
      modified: DateTime(2024, 1, 1),
      summary: '旧版保存的简介',
      rating: '7.0',
      tmdbId: 100,
      tmdbTitle: '影片',
      metadataOrigin: null,
    );
    final fresh = _jfVideo(summary: '服务器新简介', rating: '8.5');
    // 无法辨别来源的旧条目保守当手动匹配保留。
    final plan = MediaLibrary.mergeScannedForTest(
      source: _source(),
      result: ScanResult(videos: [fresh]),
      previous: [old],
    );
    expect(plan.updated, 0);
    expect(plan.upserts, isEmpty);
    expect(plan.videos.single.summary, '旧版保存的简介');
    expect(plan.videos.single.metadataOrigin, isNull);
    expect(fresh.summary, '服务器新简介');
    // 未变更时继续复用原记录，不产生更新。
    final same = MediaLibrary.mergeScannedForTest(
      source: _source(),
      result: ScanResult(videos: [old]),
      previous: [old],
    );
    expect(same.updated, 0);
  });

  test('T15：第二页失败抛出错误且不截断，旧媒体库条目保留', () async {
    var itemsCalls = 0;
    JellyfinService.requestOverrideForTesting = (
      uri, {
      String? token,
      String method = 'GET',
      String? body,
    }) async {
      final path = uri.path;
      if (path.endsWith('/Users/AuthenticateByName')) {
        return {
          'AccessToken': 'tok',
          'User': {'Id': 'uid'},
        };
      }
      if (path.endsWith('/System/Info')) {
        return {'ServerName': '测试服', 'ProductName': 'Jellyfin Server'};
      }
      if (path.endsWith('/Items') && path.startsWith('/Users/')) {
        itemsCalls++;
        final start = int.parse(uri.queryParameters['StartIndex'] ?? '0');
        if (start == 0) {
          return {
            'Items': [
              {
                'Id': 'm1',
                'Type': 'Movie',
                'Name': '影片一',
                'Overview': '第一页',
                'MediaSources': [
                  {'Container': 'mkv', 'Size': 10},
                ],
              },
              {
                'Id': 'm2',
                'Type': 'Movie',
                'Name': '影片二',
                'Overview': '第一页',
                'MediaSources': [
                  {'Container': 'mkv', 'Size': 20},
                ],
              },
            ],
          };
        }
        throw const JellyfinException('服务器返回 HTTP 500');
      }
      return {};
    };

    // 第一页刚好满页，拉取第二页失败必须抛错，不能把第一页当作完整结果。
    await expectLater(
      JellyfinService.fetchItemsForTesting(_session, pageSize: 2),
      throwsA(isA<JellyfinException>()),
    );
    expect(itemsCalls, 2);

    // 返回体缺字段同样按失败处理。
    JellyfinService.requestOverrideForTesting = (
      uri, {
      String? token,
      String method = 'GET',
      String? body,
    }) async => {'MissingItems': []};
    await expectLater(
      JellyfinService.fetchItemsForTesting(_session, pageSize: 2),
      throwsA(isA<JellyfinException>()),
    );

    // 重新构造第二页失败场景，验证媒体库保留旧快照。
    itemsCalls = 0;
    JellyfinService.requestOverrideForTesting = (
      uri, {
      String? token,
      String method = 'GET',
      String? body,
    }) async {
      final path = uri.path;
      if (path.endsWith('/Users/AuthenticateByName')) {
        return {
          'AccessToken': 'tok',
          'User': {'Id': 'uid'},
        };
      }
      if (path.endsWith('/System/Info')) {
        return {'ServerName': '测试服', 'ProductName': 'Jellyfin Server'};
      }
      if (path.endsWith('/Items') && path.startsWith('/Users/')) {
        final start = int.parse(uri.queryParameters['StartIndex'] ?? '0');
        if (start == 0) {
          return {
            'Items': [
              for (var i = 0; i < 500; i++)
                {
                  'Id': 'new$i',
                  'Type': 'Movie',
                  'Name': '新影片$i',
                  'Overview': '第一页',
                  'MediaSources': [
                    {'Container': 'mkv', 'Size': i + 1},
                  ],
                },
            ],
          };
        }
        throw const JellyfinException('服务器返回 HTTP 500');
      }
      return {};
    };
    final store = MemoryFrameletStore();
    await store.saveSources([_source()]);
    final oldVideo = ScannedVideo(
      sourceId: 'jf1',
      path: 'jf://movie/old/旧片/旧片.mkv',
      title: '旧片',
      kind: MediaKind.movie,
      sizeBytes: 1,
      modified: DateTime(2023, 1, 1),
      summary: '旧记录',
      metadataOrigin: ScannedVideo.metadataRemote,
    );
    await store.saveVideos('jf1', [oldVideo]);
    // 默认扫描器走 JellyfinService.scan。
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: store,
    )..autoScrapeAfterScan = false;
    await library.load();
    await library.scan('jf1');
    expect(library.scanStatus, ScanStatus.failed);
    expect(library.outcomeOf('jf1')?.error, contains('500'));
    expect(
      library.findVideo('jf1', 'jf://movie/old/旧片/旧片.mkv')?.summary,
      '旧记录',
    );
    expect(
      library.findVideo('jf1', 'jf://movie/new0/新影片0/新影片0.mkv'),
      isNull,
    );
    expect((await store.loadVideos())['jf1']!.map((v) => v.path), [
      'jf://movie/old/旧片/旧片.mkv',
    ]);
  });

  test('Jellyfin 映射使用首播日期作为 modified 并标记远端来源', () async {
    final video = await JellyfinService.videoFromItem(
      _source(),
      _session,
      {
        'Id': 'movie1',
        'Type': 'Movie',
        'Name': '挽救计划',
        'Overview': '简介',
        'CommunityRating': 8.2,
        'PremiereDate': '2024-05-01T00:00:00Z',
        'ImageTags': {},
      },
      downloadImages: false,
    );
    expect(video, isNotNull);
    expect(video!.modified?.year, 2024);
    expect(video.modified?.month, 5);
    expect(video.metadataOrigin, ScannedVideo.metadataRemote);
  });
}
