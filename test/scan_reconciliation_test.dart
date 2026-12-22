import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/local_media_service.dart';
import 'package:framelet/services/media_library.dart';
import 'package:framelet/services/webdav_service.dart';

import 'support/memory_credential_store.dart';

MediaSource _source({
  String id = 's1',
  String address = 'D:/Media',
  String directory = '/',
  MediaSourceKind kind = MediaSourceKind.local,
}) => MediaSource(
  id: id,
  name: '测试源$id',
  kind: kind,
  address: address,
  username: '',
  directory: directory,
  enabled: true,
);

ScannedVideo _video(
  String path, {
  String? title,
  String sourceId = 's1',
  int sizeBytes = 100,
  DateTime? modified,
  String? posterPath,
  String? summary,
  int? tmdbId,
  MediaKind kind = MediaKind.movie,
}) => ScannedVideo(
  sourceId: sourceId,
  path: path,
  title: title ?? path.split('/').last,
  kind: kind,
  sizeBytes: sizeBytes,
  modified: modified ?? DateTime(2024, 1, 1),
  posterPath: posterPath,
  summary: summary,
  tmdbId: tmdbId,
);

class _FailingCommitStore extends MemoryFrameletStore {
  bool failNextCommit = false;

  @override
  Future<ScanCommitStats> commitScan(ScanDelta delta) async {
    if (failNextCommit) {
      failNextCommit = false;
      throw StateError('模拟磁盘写入失败');
    }
    return super.commitScan(delta);
  }
}

Future<({Directory dir, SqliteFrameletStore store})> _realStore() async {
  final dir = await Directory.systemTemp.createTemp('framelet_scan_');
  final store = SqliteFrameletStore(
    databasePath: '${dir.path}${Platform.pathSeparator}framelet.db',
  );
  return (dir: dir, store: store);
}

void main() {
  test('T04：B 子目录失败时部分完成，A 新增入库，B 旧条目与海报保留且重启后仍在', () async {
    final real = await _realStore();
    addTearDown(() async {
      await real.store.close();
      if (await real.dir.exists()) await real.dir.delete(recursive: true);
    });
    final a1 = _video('/root/A/a1.mkv');
    final b1 = _video(
      '/root/B/b1.mkv',
      posterPath: '/poster/b1.jpg',
      summary: 'B 的简介',
    );
    final rounds = <Future<ScanResult> Function()>[
      () async => ScanResult(videos: [a1, b1]),
      () async => ScanResult(
        videos: [a1, _video('/root/A/a2.mkv')],
        failedDirectories: const ['/root/B'],
      ),
    ];
    var round = 0;
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: real.store,
      scanRunner: (source, password, onProgress) => rounds[round++](),
    )..autoScrapeAfterScan = false;
    await library.addOrUpdateSource(_source());
    await library.scan('s1');
    expect(library.scanStatus, ScanStatus.done);
    expect(library.findVideo('s1', '/root/B/b1.mkv'), isNotNull);

    await library.scan('s1');
    expect(library.scanStatus, ScanStatus.partial);
    final outcome = library.outcomeOf('s1')!;
    expect(outcome.status, ScanOutcomeStatus.partial);
    expect(outcome.added, 1);
    expect(outcome.preserved, 1);
    expect(outcome.failedDirectories, ['/root/B']);
    expect(outcome.message, contains('部分完成'));
    expect(outcome.message, contains('失败目录 1'));
    expect(outcome.message, contains('保留 1'));
    expect(library.findVideo('s1', '/root/A/a2.mkv'), isNotNull);
    final preserved = library.findVideo('s1', '/root/B/b1.mkv')!;
    expect(preserved.posterPath, '/poster/b1.jpg');
    expect(preserved.summary, 'B 的简介');
    // 海报墙聚合结果里同样可见。
    expect(
      library.byKind(MediaKind.movie).any((v) => v.posterPath == '/poster/b1.jpg'),
      isTrue,
    );

    // 重启后 A 的新增与 B 的保留条目都在。
    await real.store.close();
    final reopened = SqliteFrameletStore(
      databasePath: '${real.dir.path}${Platform.pathSeparator}framelet.db',
    );
    addTearDown(reopened.close);
    final restarted = MediaLibrary(
      store: MemoryCredentialStore(),
      db: reopened,
    );
    await restarted.load();
    expect(restarted.findVideo('s1', '/root/A/a2.mkv'), isNotNull);
    expect(restarted.findVideo('s1', '/root/B/b1.mkv')?.posterPath, '/poster/b1.jpg');
    // 重新打开后部分完成摘要也可读取。
    expect(restarted.outcomeOf('s1')?.status, ScanOutcomeStatus.partial);
  });

  test('T05：根目录读取失败完整保留旧快照；可读空目录完整清空索引', () async {
    final db = MemoryFrameletStore();
    final old = _video('/root/movie.mkv', posterPath: '/poster/movie.jpg');
    var mode = 'ok';
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: db,
      scanRunner: (source, password, onProgress) async {
        if (mode == 'ok') return ScanResult(videos: [old]);
        if (mode == 'root-fail') throw StateError('根目录无权限');
        return const ScanResult(videos: []);
      },
    )..autoScrapeAfterScan = false;
    await library.addOrUpdateSource(_source());
    await library.scan('s1');
    expect(library.findVideo('s1', '/root/movie.mkv'), isNotNull);

    mode = 'root-fail';
    await library.scan('s1');
    expect(library.scanStatus, ScanStatus.failed);
    expect(library.outcomeOf('s1')?.error, contains('根目录无权限'));
    // 内存与数据库都保留上次成功快照，包括海报。
    expect(library.findVideo('s1', '/root/movie.mkv')?.posterPath, '/poster/movie.jpg');
    expect((await db.loadVideos())['s1'], hasLength(1));
    expect((await db.loadVideos())['s1']!.single.posterPath, '/poster/movie.jpg');

    // 根目录可读且完整返回 0 条：允许清空旧索引。
    mode = 'empty';
    await library.scan('s1');
    expect(library.scanStatus, ScanStatus.done);
    expect(library.outcomeOf('s1')?.removed, 1);
    expect(library.findVideo('s1', '/root/movie.mkv'), isNull);
    expect((await db.loadVideos())['s1'], isEmpty);

    // 本地扫描器：空目录是完整扫描，根目录不存在直接抛错。
    final emptyDir = await Directory.systemTemp.createTemp('framelet_empty_');
    addTearDown(() => emptyDir.delete(recursive: true));
    final localSource = _source(address: emptyDir.path);
    final result = await LocalMediaService.scan(localSource);
    expect(result.videos, isEmpty);
    expect(result.complete, isTrue);
    await expectLater(
      LocalMediaService.scan(_source(address: '${emptyDir.path}/missing')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('T06：达到数量上限触发截断且不推断删除，完整扫描后只移除确认缺失路径', () async {
    expect(LocalMediaService.maxVideoCount, 20000);
    expect(WebDavService.maxVideoCount, 20000);

    // 本地扫描器使用小上限验证第 N+1 条触发截断。
    final dir = await Directory.systemTemp.createTemp('framelet_limit_');
    addTearDown(() => dir.delete(recursive: true));
    for (var i = 0; i < 3; i++) {
      await File('${dir.path}${Platform.pathSeparator}m$i.mkv').writeAsString('x');
    }
    final truncated = await LocalMediaService.scan(
      _source(address: dir.path),
      maxVideos: 2,
    );
    expect(truncated.truncated, isTrue);
    expect(truncated.complete, isFalse);
    expect(truncated.videos, hasLength(2));
    expect(truncated.truncationReason, contains('2'));

    // 20,000 条与第 20,001 条：截断轮保留第 20,001 条，不删除。
    final previous = [
      for (var i = 0; i < 20001; i++)
        _video('/root/movie_$i.mkv', title: 'movie_$i'),
    ];
    final truncatedPlan = MediaLibrary.mergeScannedForTest(
      source: _source(),
      result: ScanResult(
        videos: previous.take(20000).toList(),
        truncated: true,
        truncationReason: '已达到扫描上限 20000 个文件，停止深入',
      ),
      previous: previous,
    );
    expect(truncatedPlan.complete, isFalse);
    expect(truncatedPlan.deletePaths, isEmpty);
    expect(truncatedPlan.removed, 0);
    expect(truncatedPlan.preserved, 1);
    expect(truncatedPlan.upserts, isEmpty);
    expect(truncatedPlan.videos, hasLength(20001));

    // 恢复正常完整扫描：只移除确认缺失的最后两条。
    final completePlan = MediaLibrary.mergeScannedForTest(
      source: _source(),
      result: ScanResult(videos: previous.take(19999).toList()),
      previous: previous,
    );
    expect(completePlan.complete, isTrue);
    expect(completePlan.removed, 2);
    expect(
      completePlan.deletePaths.toSet(),
      {'/root/movie_19999.mkv', '/root/movie_20000.mkv'},
    );
    expect(completePlan.videos, hasLength(19999));
  });

  test('T07：提交写入失败回滚并保留成功快照，可重试恢复', () async {
    final store = _FailingCommitStore();
    final a1 = _video('/root/a1.mkv');
    final a2 = _video('/root/a2.mkv');
    var includeA2 = false;
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: store,
      scanRunner: (source, password, onProgress) async =>
          ScanResult(videos: [a1, if (includeA2) a2]),
    )..autoScrapeAfterScan = false;
    await library.addOrUpdateSource(_source());
    await library.scan('s1');

    includeA2 = true;
    store.failNextCommit = true;
    await library.scan('s1');
    expect(library.scanStatus, ScanStatus.failed);
    expect(library.outcomeOf('s1')?.error, contains('写入媒体库失败'));
    // 内存与数据库都停留在上次成功快照。
    expect(library.findVideo('s1', '/root/a2.mkv'), isNull);
    expect(library.findVideo('s1', '/root/a1.mkv'), isNotNull);
    expect((await store.loadVideos())['s1']!.map((v) => v.path), ['/root/a1.mkv']);

    // 重试成功：事务提交后再更新内存。
    await library.scan('s1');
    expect(library.scanStatus, ScanStatus.done);
    expect(library.findVideo('s1', '/root/a2.mkv'), isNotNull);
    expect(
      (await store.loadVideos())['s1']!.map((v) => v.path).toSet(),
      {'/root/a1.mkv', '/root/a2.mkv'},
    );
  });

  test('T07：扫描中修改源目录会使旧结果过期，不回写', () async {
    final db = MemoryFrameletStore();
    final old = _video('/root/old.mkv');
    final started = Completer<void>();
    final finish = Completer<ScanResult>();
    var calls = 0;
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: db,
      scanRunner: (source, password, onProgress) {
        calls++;
        if (calls == 1) return Future.value(ScanResult(videos: [old]));
        started.complete();
        return finish.future;
      },
    )..autoScrapeAfterScan = false;
    await library.addOrUpdateSource(_source());
    await library.scan('s1');

    final pending = library.scan('s1');
    await started.future;
    // 扫描等待期间用户修改了媒体源地址。
    await library.addOrUpdateSource(
      library.sources.single.copyWith(address: 'D:/Media2'),
    );
    finish.complete(ScanResult(videos: [_video('/media2/new.mkv')]));
    await pending;

    final outcome = library.outcomeOf('s1');
    expect(outcome?.status, ScanOutcomeStatus.stale);
    expect(library.findVideo('s1', '/media2/new.mkv'), isNull);
    expect(library.findVideo('s1', '/root/old.mkv'), isNotNull);
    expect((await db.loadVideos())['s1']!.map((v) => v.path), ['/root/old.mkv']);
    expect(library.sources.single.address, 'D:/Media2');
  });
}
