import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/media_library.dart';

import 'support/memory_credential_store.dart';

class _FlakyImportStore extends MemoryFrameletStore {
  final Set<String> failOnce = {};

  @override
  Future<void> importLegacySource(
    MediaSource source,
    List<ScannedVideo> legacyVideos,
  ) async {
    if (failOnce.remove(source.id)) {
      throw StateError('模拟写入失败：${source.id}');
    }
    return super.importLegacySource(source, legacyVideos);
  }
}

MediaSource _source(String id) => MediaSource(
  id: id,
  name: '源$id',
  address: 'https://dav.example/$id',
  username: 'user',
);

ScannedVideo _video(String sourceId, String path) => ScannedVideo(
  sourceId: sourceId,
  path: path,
  title: path.split('/').last,
  kind: MediaKind.movie,
  sizeBytes: 10,
);

void main() {
  test('T02：两源迁移第二个源首次写库失败，重启补齐且不重复，失败期间保留旧副本', () async {
    final credentials = MemoryCredentialStore();
    credentials.values['framelet.sources'] = jsonEncode([
      _source('s1').toJson(),
      _source('s2').toJson(),
    ]);
    credentials.values['framelet.videos.s1'] = jsonEncode([
      _video('s1', '/media/one.mkv').toJson(),
    ]);
    credentials.values['framelet.videos.s2'] = jsonEncode([
      _video('s2', '/media/two.mkv').toJson(),
    ]);

    final db = _FlakyImportStore()..failOnce.add('s2');
    final first = MediaLibrary(store: credentials, db: db);
    await first.load();

    expect(first.sources.map((s) => s.id), ['s1']);
    expect(first.findVideo('s1', '/media/one.mkv'), isNotNull);
    expect(first.findVideo('s2', '/media/two.mkv'), isNull);
    expect(first.legacyMigrationWarning, isNotNull);
    expect(credentials.values.containsKey('framelet.sources'), isTrue);
    expect(credentials.values.containsKey('framelet.videos.s1'), isTrue);
    expect(credentials.values.containsKey('framelet.videos.s2'), isTrue);
    expect(await db.hasCompletedLegacyMigration(), isFalse);

    // 第一次重启：只补缺失的第二个源，不重复导入第一个源。
    final second = MediaLibrary(store: credentials, db: db);
    await second.load();
    expect(second.sources.map((s) => s.id), containsAll(['s1', 's2']));
    expect(second.findVideo('s1', '/media/one.mkv'), isNotNull);
    expect(second.findVideo('s2', '/media/two.mkv'), isNotNull);
    expect(second.legacyMigrationWarning, isNull);
    expect(credentials.values.containsKey('framelet.sources'), isFalse);
    expect(credentials.values.containsKey('framelet.videos.s1'), isFalse);
    expect(credentials.values.containsKey('framelet.videos.s2'), isFalse);
    expect(await db.hasCompletedLegacyMigration(), isTrue);
    expect((await db.loadVideos())['s1'], hasLength(1));
    expect((await db.loadVideos())['s2'], hasLength(1));

    // 第三次启动：无重复数据。
    final third = MediaLibrary(store: credentials, db: db);
    await third.load();
    expect(third.sources, hasLength(2));
    expect((await db.loadVideos())['s1'], hasLength(1));
    expect((await db.loadVideos())['s2'], hasLength(1));
    expect(third.findVideo('s1', '/media/one.mkv'), isNotNull);
    expect(third.findVideo('s2', '/media/two.mkv'), isNotNull);
  });

  test('T03：旧 JSON 损坏时有可见提示，不覆盖 SQLite 已有数据，其他源仍可用', () async {
    final credentials = MemoryCredentialStore();
    credentials.values['framelet.sources'] = '{broken json';
    final db = MemoryFrameletStore();
    await db.saveSources([_source('existing')]);
    await db.saveVideos('existing', [_video('existing', '/media/ok.mkv')]);

    final library = MediaLibrary(store: credentials, db: db);
    await library.load();
    expect(library.legacyMigrationWarning, contains('损坏'));
    expect(library.sources.single.id, 'existing');
    expect(library.findVideo('existing', '/media/ok.mkv'), isNotNull);
    expect(credentials.values.containsKey('framelet.sources'), isTrue);
    expect(await db.hasCompletedLegacyMigration(), isFalse);

    // 单个源缓存损坏：保留原文，其他源仍正常迁入。
    final mixed = MemoryCredentialStore();
    mixed.values['framelet.sources'] = jsonEncode([
      _source('bad').toJson(),
      _source('good').toJson(),
    ]);
    mixed.values['framelet.videos.bad'] = 'not-json';
    mixed.values['framelet.videos.good'] = jsonEncode([
      _video('good', '/media/good.mkv').toJson(),
    ]);
    final mixedDb = MemoryFrameletStore();
    final mixedLibrary = MediaLibrary(store: mixed, db: mixedDb);
    await mixedLibrary.load();
    expect(mixedLibrary.legacyMigrationWarning, contains('bad'));
    expect(mixedLibrary.findVideo('good', '/media/good.mkv'), isNotNull);
    expect(mixed.values.containsKey('framelet.videos.bad'), isTrue);
    expect(mixed.values.containsKey('framelet.videos.good'), isTrue);
  });

  test('T03：读取异常与确实不存在区分处理', () async {
    final credentials = MemoryCredentialStore();
    credentials.values['framelet.sources'] = jsonEncode([
      _source('s1').toJson(),
    ]);
    credentials.values['framelet.videos.s1'] = jsonEncode([
      _video('s1', '/media/a.mkv').toJson(),
    ]);
    credentials.failReadOnce.add('framelet.sources');
    final db = MemoryFrameletStore();
    final library = MediaLibrary(store: credentials, db: db);
    await library.load();
    expect(library.legacyMigrationWarning, contains('读取'));
    expect(credentials.values.containsKey('framelet.sources'), isTrue);
    expect(await db.hasCompletedLegacyMigration(), isFalse);

    // 重试后读取恢复，正常完成迁移。
    await library.retryLegacyMigration();
    expect(library.legacyMigrationWarning, isNull);
    expect(library.findVideo('s1', '/media/a.mkv'), isNotNull);
    expect(credentials.values.containsKey('framelet.sources'), isFalse);
    expect(await db.hasCompletedLegacyMigration(), isTrue);

    // 确实不存在旧版数据：直接标记完成，不产生警告。
    final clean = MemoryCredentialStore();
    final cleanDb = MemoryFrameletStore();
    final cleanLibrary = MediaLibrary(store: clean, db: cleanDb);
    await cleanLibrary.load();
    expect(cleanLibrary.legacyMigrationWarning, isNull);
    expect(await cleanDb.hasCompletedLegacyMigration(), isTrue);
  });

  test('T03：清理旧副本失败可重试，旧键在确认迁入后才删除', () async {
    final credentials = MemoryCredentialStore();
    credentials.values['framelet.sources'] = jsonEncode([
      _source('s1').toJson(),
    ]);
    credentials.values['framelet.videos.s1'] = jsonEncode([
      _video('s1', '/media/a.mkv').toJson(),
    ]);
    credentials.failDeleteOnce.add('framelet.videos.s1');
    final db = MemoryFrameletStore();
    final library = MediaLibrary(store: credentials, db: db);
    await library.load();

    expect(library.findVideo('s1', '/media/a.mkv'), isNotNull);
    expect(library.legacyMigrationWarning, contains('清理'));
    expect(credentials.values.containsKey('framelet.videos.s1'), isTrue);
    expect(credentials.values.containsKey('framelet.sources'), isTrue);
    expect(await db.hasCompletedLegacyMigration(), isFalse);

    await library.retryLegacyMigration();
    expect(library.legacyMigrationWarning, isNull);
    expect(credentials.values.containsKey('framelet.videos.s1'), isFalse);
    expect(credentials.values.containsKey('framelet.sources'), isFalse);
    expect(await db.hasCompletedLegacyMigration(), isTrue);
  });

  test('临时 SQLite 文件迁移可重开且保留手动匹配（T02/T03 数据兼容）', () async {
    final dir = await Directory.systemTemp.createTemp('framelet_migration_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final dbPath = '${dir.path}${Platform.pathSeparator}framelet.db';
    final credentials = MemoryCredentialStore();
    credentials.values['framelet.sources'] = jsonEncode([
      _source('s1').toJson(),
      _source('s2').toJson(),
    ]);
    credentials.values['framelet.videos.s1'] = jsonEncode([
      _video('s1', '/media/one.mkv').toJson(),
    ]);
    credentials.values['framelet.videos.s2'] = jsonEncode([
      _video('s2', '/media/two.mkv').toJson(),
    ]);

    var store = SqliteFrameletStore(databasePath: dbPath);
    var library = MediaLibrary(store: credentials, db: store);
    await library.load();
    await library.addOrUpdateSource(
      library.sources.first.copyWith(name: '手动改名'),
    );
    await store.close();

    store = SqliteFrameletStore(databasePath: dbPath);
    library = MediaLibrary(store: credentials, db: store);
    await library.load();
    expect(library.sources.map((s) => s.id), containsAll(['s1', 's2']));
    expect(library.sources.firstWhere((s) => s.id == 's1').name, '手动改名');
    expect(library.findVideo('s1', '/media/one.mkv'), isNotNull);
    expect(library.findVideo('s2', '/media/two.mkv'), isNotNull);
    expect(credentials.values.containsKey('framelet.videos.s1'), isFalse);
    expect(credentials.values.containsKey('framelet.videos.s2'), isFalse);
    expect(await store.hasCompletedLegacyMigration(), isTrue);
    await store.close();
  });
}
