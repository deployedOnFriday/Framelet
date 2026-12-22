import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/media_library.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

import 'support/memory_credential_store.dart';

Future<({Directory dir, String path})> _tempDb() async {
  final dir = await Directory.systemTemp.createTemp('framelet_sqlite_');
  return (dir: dir, path: '${dir.path}${Platform.pathSeparator}framelet.db');
}

ScannedVideo _video(
  String sourceId,
  String path, {
  String title = '影片',
  int sizeBytes = 100,
  DateTime? modified,
  String? summary,
  String? posterPath,
  int? tmdbId,
  String? metadataOrigin,
}) => ScannedVideo(
  sourceId: sourceId,
  path: path,
  title: title,
  kind: MediaKind.movie,
  sizeBytes: sizeBytes,
  modified: modified ?? DateTime(2024, 1, 1),
  summary: summary,
  posterPath: posterPath,
  tmdbId: tmdbId,
  metadataOrigin: metadataOrigin,
);

void main() {
  test('T01：无 enabled 列的旧库升级后默认开启，关源/改名/重启后状态保留', () async {
    final temp = await _tempDb();
    addTearDown(() async {
      if (await temp.dir.exists()) await temp.dir.delete(recursive: true);
    });

    // 构造 0.2.11 旧表结构：sources 没有 enabled，videos 没有 metadata_origin。
    final old = sql.sqlite3.open(temp.path);
    old.execute('''
      CREATE TABLE sources (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        kind TEXT NOT NULL,
        address TEXT NOT NULL,
        username TEXT NOT NULL,
        directory TEXT NOT NULL,
        connected INTEGER NOT NULL,
        last_sync TEXT NOT NULL
      )
    ''');
    old.execute('''
      CREATE TABLE videos (
        source_id TEXT NOT NULL,
        path TEXT NOT NULL,
        title TEXT NOT NULL,
        kind INTEGER NOT NULL,
        episode_count INTEGER NOT NULL,
        size_bytes INTEGER NOT NULL,
        modified INTEGER,
        poster_path TEXT,
        summary TEXT,
        rating TEXT,
        backdrop_path TEXT,
        genres_json TEXT NOT NULL,
        cast_json TEXT NOT NULL,
        release_date TEXT,
        runtime_sec REAL,
        still_path TEXT,
        episode_title TEXT,
        tmdb_id INTEGER,
        tmdb_title TEXT,
        PRIMARY KEY (source_id, path)
      )
    ''');
    old.execute(
      "INSERT INTO sources VALUES ('old', '旧媒体库', 'local', 'D:/Media', '', '/', 1, '10:00')",
    );
    old.execute(
      "INSERT INTO videos VALUES ('old', 'D:/Media/旧电影.mkv', '旧电影', 0, 1, 1024, 1704067200000, NULL, NULL, NULL, NULL, '[]', '[]', NULL, NULL, NULL, NULL, NULL, NULL)",
    );
    old.dispose();

    final credentials = MemoryCredentialStore();
    var store = SqliteFrameletStore(databasePath: temp.path);
    var library = MediaLibrary(store: credentials, db: store);
    await library.load();

    expect(library.sources.single.enabled, isTrue);
    expect(library.byKind(MediaKind.movie), hasLength(1));
    // 旧库补列后可以正常读取与写入。
    final sourceColumns = store.rawDatabaseForTesting
        .select('PRAGMA table_info(sources)')
        .map((row) => row['name'] as String)
        .toSet();
    expect(sourceColumns, contains('enabled'));
    final videoColumns = store.rawDatabaseForTesting
        .select('PRAGMA table_info(videos)')
        .map((row) => row['name'] as String)
        .toSet();
    expect(videoColumns, contains('metadata_origin'));

    await library.setSourceEnabled('old', false);
    expect(library.sourceEnabled('old'), isFalse);
    expect(library.byKind(MediaKind.movie), isEmpty);
    // 关闭显示不删除已扫描数据。
    expect(library.findVideo('old', 'D:/Media/旧电影.mkv'), isNotNull);

    await library.addOrUpdateSource(
      library.sources.single.copyWith(name: '改名后的媒体库'),
    );
    await store.close();

    // 第一次重启：关闭状态与改名后的配置都保留。
    store = SqliteFrameletStore(databasePath: temp.path);
    library = MediaLibrary(store: credentials, db: store);
    await library.load();
    expect(library.sources.single.name, '改名后的媒体库');
    expect(library.sources.single.enabled, isFalse);
    expect(library.byKind(MediaKind.movie), isEmpty);
    expect(library.findVideo('old', 'D:/Media/旧电影.mkv'), isNotNull);
    await store.close();

    // 第二次重启：再次确认持久化结果；重新开启后无需扫描即可恢复展示。
    store = SqliteFrameletStore(databasePath: temp.path);
    library = MediaLibrary(store: credentials, db: store);
    await library.load();
    expect(library.sources.single.enabled, isFalse);
    await library.setSourceEnabled('old', true);
    expect(library.byKind(MediaKind.movie), hasLength(1));
    await store.close();
  });

  test('旧库迁移保留已有 SQLite 手动匹配，只补缺失视频', () async {
    final temp = await _tempDb();
    addTearDown(() async {
      if (await temp.dir.exists()) await temp.dir.delete(recursive: true);
    });
    final credentials = MemoryCredentialStore();
    final legacySource = MediaSource(
      id: 's1',
      name: '旧版名称',
      address: 'https://legacy.example/dav',
      username: 'old',
    );
    // SQLite 已有升级后的配置和一条手动匹配记录。
    final seedStore = SqliteFrameletStore(databasePath: temp.path);
    await seedStore.saveSources([
      legacySource.copyWith(name: '升级后的名称', enabled: false),
    ]);
    await seedStore.saveVideos('s1', [
      _video(
        's1',
        '/media/a.mkv',
        summary: '手动匹配简介',
        posterPath: '/cache/manual.jpg',
        tmdbId: 42,
        metadataOrigin: ScannedVideo.metadataManual,
      ),
    ]);
    await seedStore.close();

    credentials.values['framelet.sources'] = jsonEncode([legacySource.toJson()]);
    credentials.values['framelet.videos.s1'] = jsonEncode([
      _video('s1', '/media/a.mkv', title: '旧记录').toJson(),
      _video('s1', '/media/b.mkv', title: '旧新增').toJson(),
    ]);

    final store = SqliteFrameletStore(databasePath: temp.path);
    final library = MediaLibrary(store: credentials, db: store);
    await library.load();

    expect(library.sources.single.name, '升级后的名称');
    expect(library.sources.single.enabled, isFalse);
    final a = library.findVideo('s1', '/media/a.mkv')!;
    expect(a.summary, '手动匹配简介');
    expect(a.posterPath, '/cache/manual.jpg');
    expect(a.tmdbId, 42);
    expect(library.findVideo('s1', '/media/b.mkv'), isNotNull);
    expect(credentials.values.containsKey('framelet.sources'), isFalse);
    expect(credentials.values.containsKey('framelet.videos.s1'), isFalse);
    await store.close();
  });

  test('commitScan 校验源归属与更新/删除冲突，失败事务整体回滚', () async {
    final temp = await _tempDb();
    addTearDown(() async {
      if (await temp.dir.exists()) await temp.dir.delete(recursive: true);
    });
    final store = SqliteFrameletStore(databasePath: temp.path);
    await store.saveSources([
      MediaSource(
        id: 's1',
        name: 's1',
        address: 'D:/media',
        username: '',
        directory: '/',
        connected: true,
        lastSync: '',
        enabled: true,
      ),
    ]);
    await store.saveVideos('s1', [
      _video('s1', '/a.mkv', summary: 'old'),
      _video('s1', '/b.mkv'),
    ]);
    await expectLater(
      store.commitScan(
        ScanDelta(
          sourceId: 's1',
          upserts: [_video('other', '/x.mkv')],
        ),
      ),
      throwsArgumentError,
    );
    await expectLater(
      store.commitScan(
        ScanDelta(
          sourceId: 's1',
          upserts: [_video('s1', '/a.mkv', summary: 'changed')],
          deletePaths: ['/a.mkv'],
        ),
      ),
      throwsArgumentError,
    );
    // 校验失败不产生部分写入。
    final videos = (await store.loadVideos())['s1']!;
    expect(videos.firstWhere((v) => v.path == '/a.mkv').summary, 'old');

    // 条件刮削更新：指纹不符（文件已替换）时不更新。
    final staleFingerprint = VideoFingerprint(
      path: '/a.mkv',
      sizeBytes: 999,
      modifiedMs: DateTime(2024, 1, 1).millisecondsSinceEpoch,
    );
    final written = await store.updateScrapeVideos(
      's1',
      [_video('s1', '/a.mkv', summary: 'stale')],
      {'/a.mkv': staleFingerprint},
    );
    expect(written, 0);
    expect(
      (await store.loadVideos())['s1']!.firstWhere((v) => v.path == '/a.mkv').summary,
      'old',
    );
    await store.close();
  });
}
