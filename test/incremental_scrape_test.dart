import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/media_library.dart';
import 'package:framelet/services/scraper_service.dart';

import 'support/memory_credential_store.dart';

MediaSource _source(String id) => MediaSource(
  id: id,
  name: '源$id',
  kind: MediaSourceKind.local,
  address: 'D:/Media/$id',
  username: '',
  directory: '/',
  enabled: true,
);

ScannedVideo _video(
  String sourceId,
  String path, {
  String title = '影片',
  String? posterPath,
  String? summary,
  String? rating,
  String? backdropPath,
  String? stillPath,
  int? tmdbId,
  String? tmdbTitle,
  String? episodeTitle,
  DateTime? modified,
}) => ScannedVideo(
  sourceId: sourceId,
  path: path,
  title: title,
  kind: MediaKind.movie,
  sizeBytes: 100,
  modified: modified ?? DateTime(2024, 1, 1),
  posterPath: posterPath,
  summary: summary,
  rating: rating,
  backdropPath: backdropPath,
  stillPath: stillPath,
  tmdbId: tmdbId,
  tmdbTitle: tmdbTitle,
  episodeTitle: episodeTitle,
);

void main() {
  test('T09：万条库只改一条简介视频表影响 1 行，无变化扫描影响 0 行，另一源不变', () async {
    final dir = await Directory.systemTemp.createTemp('framelet_t09_');
    final store = SqliteFrameletStore(
      databasePath: '${dir.path}${Platform.pathSeparator}framelet.db',
    );
    addTearDown(() async {
      await store.close();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    await store.saveSources([_source('s1'), _source('s2')]);
    final videos = [
      for (var i = 0; i < 10000; i++)
        _video('s1', '/v/$i.mkv', title: 'v$i', summary: '旧简介 $i'),
    ];
    final seeded = await store.commitScan(
      ScanDelta(sourceId: 's1', upserts: videos),
    );
    expect(seeded.upserted, 10000);
    await store.commitScan(
      ScanDelta(
        sourceId: 's2',
        upserts: [_video('s2', '/other.mkv', title: '其他源', summary: '另一源简介')],
      ),
    );
    final otherBeforeRaw = await store.loadVideos();
    final otherBefore = otherBeforeRaw['s2']!.single;

    var scanVideos = <ScannedVideo>[];
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: store,
      scanRunner: (source, password, onProgress) async =>
          ScanResult(videos: scanVideos),
    );
    await library.load();
    library.autoScrapeAfterScan = false;

    // 统计视频表受影响行数的触发器。
    final raw = store.rawDatabaseForTesting;
    raw.execute('CREATE TEMP TABLE video_write_counter (n INTEGER)');
    raw.execute('INSERT INTO video_write_counter VALUES (0)');
    raw.execute(
      'CREATE TEMP TRIGGER ct_video_update AFTER UPDATE ON videos '
      'BEGIN UPDATE video_write_counter SET n = n + 1; END',
    );
    raw.execute(
      'CREATE TEMP TRIGGER ct_video_insert AFTER INSERT ON videos '
      'BEGIN UPDATE video_write_counter SET n = n + 1; END',
    );
    raw.execute(
      'CREATE TEMP TRIGGER ct_video_delete AFTER DELETE ON videos '
      'BEGIN UPDATE video_write_counter SET n = n + 1; END',
    );
    int videoWrites() =>
        raw.select('SELECT n FROM video_write_counter').first['n'] as int;
    void resetWrites() => raw.execute('UPDATE video_write_counter SET n = 0');

    final target = library.findVideo('s1', '/v/5000.mkv')!;
    final snapshot = library.snapshotOf(target);
    final totalBefore = store.totalChangesForTesting;
    final updated = await library.commitScrapeUpdatesForTest('s1', {
      target.path: (video) => video.copyWith(
        summary: '新简介',
        metadataOrigin: ScannedVideo.metadataAuto,
      ),
    }, {target.path: snapshot});
    expect(updated, 1);
    expect(videoWrites(), 1);
    // 单条更新只执行一条 UPDATE（触发器自身的计数写入不计入视频表行数）。
    expect(store.totalChangesForTesting - totalBefore, greaterThanOrEqualTo(1));

    final afterUpdate = await store.loadVideos();
    expect(
      afterUpdate['s1']!.firstWhere((v) => v.path == '/v/5000.mkv').summary,
      '新简介',
    );
    expect(afterUpdate['s1'], hasLength(10000));
    final otherAfter = afterUpdate['s2']!.single;
    expect(otherAfter.title, otherBefore.title);
    expect(otherAfter.summary, otherBefore.summary);
    expect(otherAfter.sizeBytes, otherBefore.sizeBytes);

    // 无变化扫描：扫描器返回同样的文件字段，视频表零写入。
    resetWrites();
    scanVideos = [
      for (final video in afterUpdate['s1']!)
        ScannedVideo(
          sourceId: 's1',
          path: video.path,
          title: video.title,
          kind: video.kind,
          sizeBytes: video.sizeBytes,
          modified: video.modified,
        ),
    ];
    await library.scan('s1');
    final outcome = library.outcomeOf('s1')!;
    expect(outcome.added, 0);
    expect(outcome.updated, 0);
    expect(outcome.removed, 0);
    expect(videoWrites(), 0);
    expect(library.scanProgress, contains('无文件变化'));
    final afterScan = await store.loadVideos();
    expect(afterScan['s1']!.firstWhere((v) => v.path == '/v/5000.mkv').summary, '新简介');
    expect(afterScan['s2']!.single.summary, '另一源简介');
  });

  test('T10：刮削期间远端重命名/删除/手动重匹配，旧路径不复活、旧结果不覆盖新匹配', () async {
    final store = MemoryFrameletStore();
    final source = _source('s1');
    await store.saveSources([source]);
    await store.saveVideos('s1', [
      _video('s1', '/showA/S01E01.mkv', title: 'showA'),
      _video('s1', '/showB/S01E01.mkv', title: 'showB'),
      _video('s1', '/showC/S01E01.mkv', title: 'showC'),
    ]);
    final library = MediaLibrary(store: MemoryCredentialStore(), db: store)
      ..autoScrapeAfterScan = false;
    await library.load();

    // 1) 远端重命名：旧路径快照提交被丢弃，旧路径不复活。
    final a = library.findVideo('s1', '/showA/S01E01.mkv')!;
    final snapA = library.snapshotOf(a);
    await library.applyRemoteRename(
      sourceId: 's1',
      oldPath: '/showA',
      newPath: '/renamedShowA',
      isDir: true,
    );
    final renamedWrites = await library.commitScrapeUpdatesForTest('s1', {
      '/showA/S01E01.mkv': (video) => video.copyWith(
        posterPath: '/old-a.jpg',
        summary: '旧刮削结果',
      ),
    }, {'/showA/S01E01.mkv': snapA});
    expect(renamedWrites, 0);
    expect(library.findVideo('s1', '/showA/S01E01.mkv'), isNull);
    expect(library.findVideo('s1', '/renamedShowA/S01E01.mkv'), isNotNull);
    expect(library.findVideo('s1', '/renamedShowA/S01E01.mkv')?.posterPath, isNull);
    final storedAfterRename = (await store.loadVideos())['s1']!;
    expect(
      storedAfterRename.any((v) => v.path == '/showA/S01E01.mkv'),
      isFalse,
    );

    // 2) 远端删除：旧快照提交不会把已删除条目插回来。
    final b = library.findVideo('s1', '/showB/S01E01.mkv')!;
    final snapB = library.snapshotOf(b);
    await library.applyRemoteDelete(
      sourceId: 's1',
      path: '/showB/S01E01.mkv',
      isDir: false,
    );
    final deletedWrites = await library.commitScrapeUpdatesForTest('s1', {
      '/showB/S01E01.mkv': (video) => video.copyWith(posterPath: '/old-b.jpg'),
    }, {'/showB/S01E01.mkv': snapB});
    expect(deletedWrites, 0);
    expect(library.findVideo('s1', '/showB/S01E01.mkv'), isNull);
    expect(
      (await store.loadVideos())['s1']!.any((v) => v.path == '/showB/S01E01.mkv'),
      isFalse,
    );

    // 3) 刮削期间手动重匹配：旧海报/旧简介被丢弃。
    final c = library.findVideo('s1', '/showC/S01E01.mkv')!;
    final snapC = library.snapshotOf(c);
    await library.applyCandidate(
      c,
      [c],
      const ScrapeCandidate(
        name: '手动匹配名',
        mediaType: 'movie',
        overview: '手动简介',
        rating: '9.9',
      ),
    );
    final manualWrites = await library.commitScrapeUpdatesForTest('s1', {
      '/showC/S01E01.mkv': (video) => video.copyWith(
        posterPath: '/old-c.jpg',
        summary: '旧刮削简介',
        rating: '1.0',
      ),
    }, {'/showC/S01E01.mkv': snapC});
    expect(manualWrites, 0);
    final afterManual = library.findVideo('s1', '/showC/S01E01.mkv')!;
    expect(afterManual.summary, '手动简介');
    expect(afterManual.rating, '9.9');
    expect(afterManual.tmdbTitle, '手动匹配名');
    expect(afterManual.posterPath, isNull);
    expect(afterManual.metadataOrigin, ScannedVideo.metadataManual);

    // 新会话的刮削仍可正常写入（快照为手动匹配之后捕获）。
    final snapC2 = library.snapshotOf(afterManual);
    final freshWrites = await library.commitScrapeUpdatesForTest('s1', {
      '/showC/S01E01.mkv': (video) => video.copyWith(stillPath: '/fresh.jpg'),
    }, {'/showC/S01E01.mkv': snapC2});
    expect(freshWrites, 1);
    expect(library.findVideo('s1', '/showC/S01E01.mkv')?.stillPath, '/fresh.jpg');
  });

  test('T10：刮削进度在结束（含跳过已完成条目）后正确收尾', () async {
    MediaLibrary.debugSkipScrapeWarmUp = true;
    addTearDown(() => MediaLibrary.debugSkipScrapeWarmUp = false);
    final store = MemoryFrameletStore();
    await store.saveSources([_source('s1')]);
    await store.saveVideos('s1', [
      _video(
        's1',
        '/done/movie.mkv',
        title: 'done',
        posterPath: '/p.jpg',
        tmdbId: 10,
        tmdbTitle: '已完成影片',
      ),
    ]);
    final library = MediaLibrary(store: MemoryCredentialStore(), db: store)
      ..autoScrapeAfterScan = false;
    await library.load();
    await library.scrapeAll();
    expect(library.scraping, isFalse);
    expect(library.scrapeProgressNotifier.value.scraping, isFalse);
    expect(library.scrapeProgress, contains('刮削完成'));
    expect(library.scrapeDone, library.scrapeTotal);
  });

  test('T11：预热后 100 次纯进度更新零次重新聚合，修改海报后内容通知并更新缓存', () async {
    final store = MemoryFrameletStore();
    await store.saveSources([_source('s1')]);
    final video = _video(
      's1',
      '/movies/a.mkv',
      title: '影片A',
      posterPath: '/poster/a.jpg',
      summary: '旧简介',
    );
    await store.saveVideos('s1', [video]);
    late List<ScannedVideo> scanVideos;
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: store,
      scanRunner: (source, password, onProgress) async {
        for (var i = 0; i < 100; i++) {
          onProgress?.call('正在扫描第 $i 个目录');
        }
        return ScanResult(videos: scanVideos);
      },
    );
    await library.load();
    library.autoScrapeAfterScan = false;
    // 预热分类与聚合缓存。
    expect(library.byKind(MediaKind.movie), hasLength(1));
    MediaLibrary.aggregateComputeCount = 0;

    var progressNotifications = 0;
    library.scanProgressNotifier.addListener(() {
      progressNotifications++;
    });
    scanVideos = [
      _video(
        's1',
        '/movies/a.mkv',
        title: '影片A',
        posterPath: '/poster/a.jpg',
        summary: '旧简介',
      ),
    ];
    await library.scan('s1');

    expect(progressNotifications, greaterThanOrEqualTo(100));
    expect(library.scanProgressNotifier.value, contains('扫描完成'));
    // 纯进度通知与无变化扫描都不触发重新聚合。
    expect(MediaLibrary.aggregateComputeCount, 0);

    // 修改海报（模拟刮削结果落库）：内容变化使缓存失效并通知界面。
    final current = library.findVideo('s1', '/movies/a.mkv')!;
    final snapshot = library.snapshotOf(current);
    var contentNotifications = 0;
    library.addListener(() => contentNotifications++);
    final versionBefore = library.contentVersion;
    final written = await library.commitScrapeUpdatesForTest('s1', {
      current.path: (v) => v.copyWith(posterPath: '/poster/new.jpg'),
    }, {current.path: snapshot});
    expect(written, 1);
    expect(library.contentVersion, greaterThan(versionBefore));
    expect(contentNotifications, greaterThan(0));
    final movies = library.byKind(MediaKind.movie);
    expect(movies.single.posterPath, '/poster/new.jpg');
    expect(MediaLibrary.aggregateComputeCount, greaterThan(0));
  });
}
