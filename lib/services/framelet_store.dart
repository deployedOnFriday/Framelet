import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import '../models/history_entry.dart';
import '../models/media_source.dart';
import 'startup_trace.dart';

/// 视频文件版本指纹：用于刮削结果的「仅更新仍存在且文件未变」条件写入。
class VideoFingerprint {
  const VideoFingerprint({
    required this.path,
    required this.sizeBytes,
    this.modifiedMs,
  });

  factory VideoFingerprint.of(ScannedVideo video) => VideoFingerprint(
    path: video.path,
    sizeBytes: video.sizeBytes,
    modifiedMs: video.modified?.millisecondsSinceEpoch,
  );

  final String path;
  final int sizeBytes;
  final int? modifiedMs;

  bool matches(ScannedVideo video) =>
      video.path == path &&
      video.sizeBytes == sizeBytes &&
      video.modified?.millisecondsSinceEpoch == modifiedMs;
}

/// 一次按源提交的扫描差集。
///
/// 视频新增/更新、确认删除的路径、媒体源同步状态和附加元数据在同一事务内
/// 提交，任一步失败都会整体回滚。
class ScanDelta {
  const ScanDelta({
    required this.sourceId,
    this.upserts = const [],
    this.deletePaths = const [],
    this.sourceState,
    this.meta = const {},
  });

  final String sourceId;
  final List<ScannedVideo> upserts;
  final List<String> deletePaths;

  /// 同步后的媒体源状态（连接状态、最近同步时间等）。
  final MediaSource? sourceState;

  /// 与本次扫描同事务写入的 app_meta 键值（例如扫描结果摘要）。
  final Map<String, String> meta;
}

class ScanCommitStats {
  const ScanCommitStats({required this.upserted, required this.deleted});

  final int upserted;
  final int deleted;

  int get total => upserted + deleted;
}

const String _legacySourceMarkerPrefix = 'legacy_migrated_source.';

void _validateScanDelta(ScanDelta delta) {
  final upsertPaths = <String>{};
  for (final video in delta.upserts) {
    if (video.sourceId != delta.sourceId) {
      throw ArgumentError(
        '视频 ${video.path} 属于 ${video.sourceId}，不能提交到 ${delta.sourceId}',
      );
    }
    if (!upsertPaths.add(video.path)) {
      throw ArgumentError('同一批次出现重复的视频路径：${video.path}');
    }
  }
  final deletePaths = <String>{};
  for (final path in delta.deletePaths) {
    if (!deletePaths.add(path)) {
      throw ArgumentError('同一批次出现重复的删除路径：$path');
    }
    if (upsertPaths.contains(path)) {
      throw ArgumentError('同一路径不能同时更新和删除：$path');
    }
  }
  final state = delta.sourceState;
  if (state != null && state.id != delta.sourceId) {
    throw ArgumentError('媒体源状态 ${state.id} 与提交目标 ${delta.sourceId} 不一致');
  }
}

void _validateScrapeUpdate(
  String sourceId,
  List<ScannedVideo> videos,
  Map<String, VideoFingerprint> expected,
) {
  final seen = <String>{};
  for (final video in videos) {
    if (video.sourceId != sourceId) {
      throw ArgumentError(
        '视频 ${video.path} 属于 ${video.sourceId}，不能更新到 $sourceId',
      );
    }
    if (!seen.add(video.path)) {
      throw ArgumentError('同一批次出现重复的视频路径：${video.path}');
    }
    final fingerprint = expected[video.path];
    if (fingerprint == null) {
      throw ArgumentError('缺少视频版本指纹：${video.path}');
    }
    if (fingerprint.path != video.path) {
      throw ArgumentError('视频版本指纹与路径不匹配：${video.path}');
    }
  }
}

const _videoColumns =
    'source_id, path, title, kind, episode_count, size_bytes, modified, '
    'poster_path, summary, rating, backdrop_path, genres_json, cast_json, '
    'release_date, runtime_sec, still_path, episode_title, tmdb_id, '
    'tmdb_title, metadata_origin';

const _videoColumnCount = 20;

const _videoUpdateAssignments =
    'title = excluded.title, kind = excluded.kind, '
    'episode_count = excluded.episode_count, size_bytes = excluded.size_bytes, '
    'modified = excluded.modified, poster_path = excluded.poster_path, '
    'summary = excluded.summary, rating = excluded.rating, '
    'backdrop_path = excluded.backdrop_path, genres_json = excluded.genres_json, '
    'cast_json = excluded.cast_json, release_date = excluded.release_date, '
    'runtime_sec = excluded.runtime_sec, still_path = excluded.still_path, '
    'episode_title = excluded.episode_title, tmdb_id = excluded.tmdb_id, '
    'tmdb_title = excluded.tmdb_title, metadata_origin = excluded.metadata_origin';

List<Object?> _videoValues(ScannedVideo video) => [
  video.sourceId,
  video.path,
  video.title,
  video.kind.index,
  video.episodeCount,
  video.sizeBytes,
  video.modified?.millisecondsSinceEpoch,
  video.posterPath,
  video.summary,
  video.rating,
  video.backdropPath,
  jsonEncode(video.genres),
  jsonEncode(video.cast.map((member) => member.toJson()).toList()),
  video.releaseDate,
  video.runtimeSec,
  video.stillPath,
  video.episodeTitle,
  video.tmdbId,
  video.tmdbTitle,
  video.metadataOrigin,
];

/// 媒体库与播放历史的本地持久化入口。
///
/// 只有密码、TMDB Key 等敏感信息留在安全存储；
/// 媒体库、播放历史和普通设置进入 SQLite。
abstract class FrameletStore {
  static FrameletStore instance = SqliteFrameletStore();

  Future<void> open();

  Future<void> close();

  Future<List<MediaSource>> loadSources();

  Future<void> saveSources(List<MediaSource> sources);

  Future<Map<String, List<ScannedVideo>>> loadVideos();

  /// 整源替换（保留给旧版迁移与需要显式替换的调用方）。
  Future<void> saveVideos(String sourceId, List<ScannedVideo> videos);

  /// 按源提交扫描差集：新增/更新视频、确认删除路径、同步状态同一事务提交。
  Future<ScanCommitStats> commitScan(ScanDelta delta);

  /// 条件更新刮削结果：只更新仍存在且文件指纹未变的行，绝不插入新行。
  Future<int> updateScrapeVideos(
    String sourceId,
    List<ScannedVideo> videos,
    Map<String, VideoFingerprint> expected,
  );

  Future<void> deleteSourceData(String sourceId);

  /// 已确认迁入 SQLite 的旧版媒体源 ID 集合。
  Future<Set<String>> loadMigratedLegacySourceIds();

  /// 原子导入旧版单个媒体源：SQLite 已有记录优先，旧视频只补缺失路径，
  /// 并在同一事务写入该源的迁移完成标记。
  Future<void> importLegacySource(
    MediaSource source,
    List<ScannedVideo> legacyVideos,
  );

  Future<List<HistoryEntry>> loadHistory();

  Future<void> saveHistory(List<HistoryEntry> entries);

  Future<bool> hasCompletedLegacyMigration();

  Future<void> markLegacyMigrationCompleted();

  /// 读取普通设置项（键值对表 app_meta）。
  Future<String?> loadMeta(String key);

  /// 写入普通设置项。
  Future<void> saveMeta(String key, String value);
}

class SqliteFrameletStore implements FrameletStore {
  /// [databasePath] 仅用于测试或诊断：默认使用应用支持目录下的 framelet.db。
  SqliteFrameletStore({this.databasePath});

  final String? databasePath;

  Database? _db;
  Future<void>? _opening;

  Database get _database {
    final db = _db;
    if (db == null) {
      throw StateError('FrameletStore 尚未打开');
    }
    return db;
  }

  /// 测试用：直接访问当前数据库连接。
  Database get rawDatabaseForTesting => _database;

  /// 测试用：当前连接累计影响的行数（SQLite total_changes）。
  int get totalChangesForTesting =>
      _database.select('SELECT total_changes() AS c').first['c'] as int;

  @override
  Future<void> open() {
    final existing = _db;
    if (existing != null) return Future.value();
    final pending = _opening;
    if (pending != null) return pending;
    final future = _openInternal();
    _opening = future;
    return future.whenComplete(() {
      if (identical(_opening, future)) _opening = null;
    });
  }

  Future<void> _openInternal() async {
    StartupTrace.instance.mark('db_open_start');
    final String path;
    final customPath = databasePath;
    if (customPath != null) {
      final parent = File(customPath).parent;
      await parent.create(recursive: true);
      path = customPath;
    } else {
      final support = await getApplicationSupportDirectory();
      await support.create(recursive: true);
      path = '${support.path}${Platform.pathSeparator}framelet.db';
    }
    final db = sqlite3.open(path);
    try {
      db.execute('PRAGMA journal_mode = WAL');
      db.execute('PRAGMA foreign_keys = ON');
      db.execute('''
        CREATE TABLE IF NOT EXISTS sources (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          kind TEXT NOT NULL,
          address TEXT NOT NULL,
          username TEXT NOT NULL,
          directory TEXT NOT NULL,
          connected INTEGER NOT NULL,
          last_sync TEXT NOT NULL,
          enabled INTEGER NOT NULL DEFAULT 1
        )
      ''');
      // 旧库升级：sources 表缺少 enabled 时补列，旧记录默认开启。
      final sourceColumns = db
          .select('PRAGMA table_info(sources)')
          .map((row) => row['name'] as String)
          .toSet();
      if (!sourceColumns.contains('enabled')) {
        db.execute(
          'ALTER TABLE sources ADD COLUMN enabled INTEGER NOT NULL DEFAULT 1',
        );
      }
      db.execute('''
        CREATE TABLE IF NOT EXISTS videos (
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
          metadata_origin TEXT,
          PRIMARY KEY (source_id, path),
          FOREIGN KEY (source_id) REFERENCES sources(id) ON DELETE CASCADE
        )
      ''');
      final videoColumns = db
          .select('PRAGMA table_info(videos)')
          .map((row) => row['name'] as String)
          .toSet();
      if (!videoColumns.contains('metadata_origin')) {
        db.execute('ALTER TABLE videos ADD COLUMN metadata_origin TEXT');
      }
      db.execute('''
        CREATE TABLE IF NOT EXISTS history (
          source_id TEXT NOT NULL,
          path TEXT NOT NULL,
          title TEXT NOT NULL,
          kind INTEGER NOT NULL,
          position_sec REAL NOT NULL,
          duration_sec REAL NOT NULL,
          thumbnail_path TEXT,
          updated_at_ms INTEGER NOT NULL,
          PRIMARY KEY (source_id, path)
        )
      ''');
      final historyColumns = db
          .select('PRAGMA table_info(history)')
          .map((row) => row['name'] as String)
          .toSet();
      if (!historyColumns.contains('thumbnail_path')) {
        db.execute('ALTER TABLE history ADD COLUMN thumbnail_path TEXT');
      }
      db.execute('''
        CREATE TABLE IF NOT EXISTS app_meta (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_videos_source ON videos(source_id)',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS idx_history_updated '
        'ON history(updated_at_ms DESC)',
      );
      StartupTrace.instance.mark('db_schema_ready');
      _db = db;
      StartupTrace.instance.mark('db_open_end');
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  @override
  Future<void> close() async {
    final db = _db;
    _db = null;
    _opening = null;
    db?.dispose();
  }

  @override
  Future<List<MediaSource>> loadSources() async {
    await open();
    return _database
        .select('SELECT * FROM sources ORDER BY rowid')
        .map(_sourceFromRow)
        .toList();
  }

  @override
  Future<void> saveSources(List<MediaSource> sources) async {
    await open();
    final db = _database;
    db.execute('BEGIN IMMEDIATE');
    try {
      final stmt = db.prepare('''
        INSERT INTO sources
          (id, name, kind, address, username, directory, connected,
           last_sync, enabled)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          name = excluded.name,
          kind = excluded.kind,
          address = excluded.address,
          username = excluded.username,
          directory = excluded.directory,
          connected = excluded.connected,
          last_sync = excluded.last_sync,
          enabled = excluded.enabled
      ''');
      try {
        for (final source in sources) {
          stmt.execute([
            source.id,
            source.name,
            source.kind.name,
            source.address,
            source.username,
            source.directory,
            source.connected ? 1 : 0,
            source.lastSync,
            source.enabled ? 1 : 0,
          ]);
        }
      } finally {
        stmt.dispose();
      }
      final ids = sources.map((source) => source.id).toSet();
      final stale = db
          .select('SELECT id FROM sources')
          .map((row) => row['id'] as String)
          .where((id) => !ids.contains(id))
          .toList();
      for (final id in stale) {
        db.execute('DELETE FROM sources WHERE id = ?', [id]);
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  @override
  Future<Map<String, List<ScannedVideo>>> loadVideos() async {
    await open();
    final result = <String, List<ScannedVideo>>{};
    for (final row in _database.select('SELECT * FROM videos ORDER BY rowid')) {
      final sourceId = row['source_id'] as String;
      result.putIfAbsent(sourceId, () => []).add(_videoFromRow(row));
    }
    return result;
  }

  @override
  Future<void> saveVideos(String sourceId, List<ScannedVideo> videos) async {
    await open();
    for (final video in videos) {
      if (video.sourceId != sourceId) {
        throw ArgumentError(
          '视频 ${video.path} 属于 ${video.sourceId}，不能保存到 $sourceId',
        );
      }
    }
    final db = _database;
    db.execute('BEGIN IMMEDIATE');
    try {
      db.execute('DELETE FROM videos WHERE source_id = ?', [sourceId]);
      final stmt = db.prepare('''
        INSERT INTO videos ($_videoColumns)
        VALUES (${List.filled(_videoColumnCount, '?').join(', ')})
      ''');
      try {
        for (final video in videos) {
          stmt.execute(_videoValues(video));
        }
      } finally {
        stmt.dispose();
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  @override
  Future<ScanCommitStats> commitScan(ScanDelta delta) async {
    await open();
    _validateScanDelta(delta);
    final db = _database;
    db.execute('BEGIN IMMEDIATE');
    var upserted = 0;
    var deleted = 0;
    try {
      final state = delta.sourceState;
      if (state != null) {
        db.execute(
          '''
          UPDATE sources SET
            name = ?, kind = ?, address = ?, username = ?, directory = ?,
            connected = ?, last_sync = ?, enabled = ?
          WHERE id = ?
          ''',
          [
            state.name,
            state.kind.name,
            state.address,
            state.username,
            state.directory,
            state.connected ? 1 : 0,
            state.lastSync,
            state.enabled ? 1 : 0,
            state.id,
          ],
        );
        if (db.updatedRows == 0) {
          throw StateError('媒体源不存在：${delta.sourceId}');
        }
      }
      if (delta.upserts.isNotEmpty) {
        final upsert = db.prepare('''
          INSERT INTO videos ($_videoColumns)
          VALUES (${List.filled(_videoColumnCount, '?').join(', ')})
          ON CONFLICT(source_id, path) DO UPDATE SET $_videoUpdateAssignments
        ''');
        try {
          for (final video in delta.upserts) {
            upsert.execute(_videoValues(video));
            upserted += db.updatedRows;
          }
        } finally {
          upsert.dispose();
        }
      }
      if (delta.deletePaths.isNotEmpty) {
        final delete = db.prepare(
          'DELETE FROM videos WHERE source_id = ? AND path = ?',
        );
        try {
          for (final path in delta.deletePaths) {
            delete.execute([delta.sourceId, path]);
            deleted += db.updatedRows;
          }
        } finally {
          delete.dispose();
        }
      }
      for (final entry in delta.meta.entries) {
        db.execute(
          'INSERT OR REPLACE INTO app_meta (key, value) VALUES (?, ?)',
          [entry.key, entry.value],
        );
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    return ScanCommitStats(upserted: upserted, deleted: deleted);
  }

  @override
  Future<int> updateScrapeVideos(
    String sourceId,
    List<ScannedVideo> videos,
    Map<String, VideoFingerprint> expected,
  ) async {
    await open();
    _validateScrapeUpdate(sourceId, videos, expected);
    if (videos.isEmpty) return 0;
    final db = _database;
    db.execute('BEGIN IMMEDIATE');
    var updated = 0;
    try {
      final stmt = db.prepare('''
        UPDATE videos SET
          title = ?, kind = ?, episode_count = ?, size_bytes = ?, modified = ?,
          poster_path = ?, summary = ?, rating = ?, backdrop_path = ?,
          genres_json = ?, cast_json = ?, release_date = ?, runtime_sec = ?,
          still_path = ?, episode_title = ?, tmdb_id = ?, tmdb_title = ?,
          metadata_origin = ?
        WHERE source_id = ? AND path = ? AND size_bytes = ?
          AND ((modified IS NULL AND ? IS NULL) OR modified = ?)
      ''');
      try {
        for (final video in videos) {
          final fingerprint = expected[video.path]!;
          stmt.execute([
            video.title,
            video.kind.index,
            video.episodeCount,
            video.sizeBytes,
            video.modified?.millisecondsSinceEpoch,
            video.posterPath,
            video.summary,
            video.rating,
            video.backdropPath,
            jsonEncode(video.genres),
            jsonEncode(video.cast.map((member) => member.toJson()).toList()),
            video.releaseDate,
            video.runtimeSec,
            video.stillPath,
            video.episodeTitle,
            video.tmdbId,
            video.tmdbTitle,
            video.metadataOrigin,
            sourceId,
            video.path,
            fingerprint.sizeBytes,
            fingerprint.modifiedMs,
            fingerprint.modifiedMs,
          ]);
          updated += db.updatedRows;
        }
      } finally {
        stmt.dispose();
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    return updated;
  }

  @override
  Future<void> deleteSourceData(String sourceId) async {
    await open();
    _database.execute('DELETE FROM sources WHERE id = ?', [sourceId]);
  }

  @override
  Future<Set<String>> loadMigratedLegacySourceIds() async {
    await open();
    final rows = _database.select(
      'SELECT key FROM app_meta WHERE key LIKE ?',
      ['$_legacySourceMarkerPrefix%'],
    );
    return {
      for (final row in rows)
        (row['key'] as String).substring(_legacySourceMarkerPrefix.length),
    };
  }

  @override
  Future<void> importLegacySource(
    MediaSource source,
    List<ScannedVideo> legacyVideos,
  ) async {
    await open();
    for (final video in legacyVideos) {
      if (video.sourceId != source.id) {
        throw ArgumentError(
          '旧版视频 ${video.path} 属于 ${video.sourceId}，与媒体源 ${source.id} 不一致',
        );
      }
    }
    final db = _database;
    db.execute('BEGIN IMMEDIATE');
    try {
      // SQLite 中已有该源时保留升级后的配置（名称、地址、开关等）。
      db.execute(
        '''
        INSERT INTO sources
          (id, name, kind, address, username, directory, connected,
           last_sync, enabled)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO NOTHING
        ''',
        [
          source.id,
          source.name,
          source.kind.name,
          source.address,
          source.username,
          source.directory,
          source.connected ? 1 : 0,
          source.lastSync,
          source.enabled ? 1 : 0,
        ],
      );
      if (legacyVideos.isNotEmpty) {
        final stmt = db.prepare('''
          INSERT INTO videos ($_videoColumns)
          VALUES (${List.filled(_videoColumnCount, '?').join(', ')})
          ON CONFLICT(source_id, path) DO NOTHING
        ''');
        try {
          for (final video in legacyVideos) {
            stmt.execute(_videoValues(video));
          }
        } finally {
          stmt.dispose();
        }
      }
      db.execute(
        'INSERT OR REPLACE INTO app_meta (key, value) VALUES (?, ?)',
        ['$_legacySourceMarkerPrefix${source.id}', '1'],
      );
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  @override
  Future<List<HistoryEntry>> loadHistory() async {
    await open();
    return _database
        .select('SELECT * FROM history ORDER BY updated_at_ms DESC LIMIT 50')
        .map(
          (row) => HistoryEntry(
            sourceId: row['source_id'] as String,
            path: row['path'] as String,
            title: row['title'] as String,
            kind: MediaKind.values[row['kind'] as int],
            positionSec: (row['position_sec'] as num).toDouble(),
            durationSec: (row['duration_sec'] as num).toDouble(),
            thumbnailPath: row['thumbnail_path'] as String?,
            updatedAtMs: row['updated_at_ms'] as int,
          ),
        )
        .toList();
  }

  @override
  Future<void> saveHistory(List<HistoryEntry> entries) async {
    await open();
    final db = _database;
    db.execute('BEGIN IMMEDIATE');
    try {
      db.execute('DELETE FROM history');
      final stmt = db.prepare('''
        INSERT INTO history (
          source_id, path, title, kind, position_sec, duration_sec,
          thumbnail_path, updated_at_ms
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ''');
      try {
        for (final entry in entries) {
          stmt.execute([
            entry.sourceId,
            entry.path,
            entry.title,
            entry.kind.index,
            entry.positionSec,
            entry.durationSec,
            entry.thumbnailPath,
            entry.updatedAtMs,
          ]);
        }
      } finally {
        stmt.dispose();
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  @override
  Future<bool> hasCompletedLegacyMigration() async {
    await open();
    final rows = _database.select(
      "SELECT value FROM app_meta WHERE key = 'legacy_secure_storage_v1'",
    );
    return rows.isNotEmpty && rows.first['value'] == '1';
  }

  @override
  Future<void> markLegacyMigrationCompleted() async {
    await open();
    _database.execute(
      "INSERT OR REPLACE INTO app_meta (key, value) VALUES ('legacy_secure_storage_v1', '1')",
    );
  }

  @override
  Future<String?> loadMeta(String key) async {
    await open();
    final rows = _database.select(
      'SELECT value FROM app_meta WHERE key = ?',
      [key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  @override
  Future<void> saveMeta(String key, String value) async {
    await open();
    _database.execute(
      'INSERT OR REPLACE INTO app_meta (key, value) VALUES (?, ?)',
      [key, value],
    );
  }

  MediaSource _sourceFromRow(Row row) {
    final kindName = row['kind'] as String? ?? MediaSourceKind.webdav.name;
    final kind = MediaSourceKind.values
        .where((item) => item.name == kindName)
        .firstOrNull;
    final enabledValue = row['enabled'];
    return MediaSource(
      id: row['id'] as String,
      name: row['name'] as String,
      kind: kind ?? MediaSourceKind.webdav,
      address: row['address'] as String,
      username: row['username'] as String? ?? '',
      directory: row['directory'] as String? ?? '/',
      connected: (row['connected'] as int? ?? 0) == 1,
      lastSync: row['last_sync'] as String? ?? '尚未同步',
      enabled: enabledValue == null ? true : (enabledValue as int) == 1,
    );
  }

  ScannedVideo _videoFromRow(Row row) {
    final genresRaw = row['genres_json'] as String? ?? '[]';
    final genres = genresRaw == '[]' || genresRaw.isEmpty
        ? const <String>[]
        : (jsonDecode(genresRaw) as List).whereType<String>().toList();
    final castRaw = row['cast_json'] as String? ?? '[]';
    final cast = castRaw == '[]' || castRaw.isEmpty
        ? const <CastMember>[]
        : (jsonDecode(castRaw) as List)
              .whereType<Map>()
              .map((item) => CastMember.fromJson(item.cast<String, Object?>()))
              .toList();
    final modified = row['modified'] as int?;
    return ScannedVideo(
      sourceId: row['source_id'] as String,
      path: row['path'] as String,
      title: row['title'] as String,
      kind: MediaKind.values[row['kind'] as int],
      episodeCount: row['episode_count'] as int,
      sizeBytes: row['size_bytes'] as int,
      modified: modified == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(modified),
      posterPath: row['poster_path'] as String?,
      summary: row['summary'] as String?,
      rating: row['rating'] as String?,
      backdropPath: row['backdrop_path'] as String?,
      genres: genres,
      cast: cast,
      releaseDate: row['release_date'] as String?,
      runtimeSec: (row['runtime_sec'] as num?)?.toDouble(),
      stillPath: row['still_path'] as String?,
      episodeTitle: row['episode_title'] as String?,
      tmdbId: row['tmdb_id'] as int?,
      tmdbTitle: row['tmdb_title'] as String?,
      metadataOrigin: row['metadata_origin'] as String?,
    );
  }
}

class MemoryFrameletStore implements FrameletStore {
  final List<MediaSource> _sources = [];
  final Map<String, List<ScannedVideo>> _videos = {};
  final List<HistoryEntry> _history = [];
  final Map<String, String> _meta = {};
  bool _migrated = false;

  @override
  Future<void> open() async {}

  @override
  Future<void> close() async {}

  @override
  Future<List<MediaSource>> loadSources() async => List.of(_sources);

  @override
  Future<void> saveSources(List<MediaSource> sources) async {
    _sources
      ..clear()
      ..addAll(sources);
  }

  @override
  Future<Map<String, List<ScannedVideo>>> loadVideos() async => {
    for (final entry in _videos.entries) entry.key: List.of(entry.value),
  };

  @override
  Future<void> saveVideos(String sourceId, List<ScannedVideo> videos) async {
    for (final video in videos) {
      if (video.sourceId != sourceId) {
        throw ArgumentError(
          '视频 ${video.path} 属于 ${video.sourceId}，不能保存到 $sourceId',
        );
      }
    }
    _videos[sourceId] = List.of(videos);
  }

  @override
  Future<ScanCommitStats> commitScan(ScanDelta delta) async {
    _validateScanDelta(delta);
    final state = delta.sourceState;
    if (state != null && !_sources.any((source) => source.id == state.id)) {
      throw StateError('媒体源不存在：${delta.sourceId}');
    }
    if (state != null) {
      final index = _sources.indexWhere((source) => source.id == state.id);
      _sources[index] = state;
    }
    final list = _videos.putIfAbsent(delta.sourceId, () => []);
    final byPath = {for (var i = 0; i < list.length; i++) list[i].path: i};
    var upserted = 0;
    for (final video in delta.upserts) {
      final index = byPath[video.path];
      if (index == null) {
        byPath[video.path] = list.length;
        list.add(video);
      } else {
        list[index] = video;
      }
      upserted++;
    }
    var deleted = 0;
    final deleteSet = delta.deletePaths.toSet();
    if (deleteSet.isNotEmpty) {
      final before = list.length;
      list.removeWhere((video) => deleteSet.contains(video.path));
      deleted = before - list.length;
      _videos[delta.sourceId] = list;
    }
    for (final entry in delta.meta.entries) {
      _meta[entry.key] = entry.value;
    }
    return ScanCommitStats(upserted: upserted, deleted: deleted);
  }

  @override
  Future<int> updateScrapeVideos(
    String sourceId,
    List<ScannedVideo> videos,
    Map<String, VideoFingerprint> expected,
  ) async {
    _validateScrapeUpdate(sourceId, videos, expected);
    final list = _videos[sourceId];
    if (list == null) return 0;
    var updated = 0;
    for (final video in videos) {
      final index = list.indexWhere((item) => item.path == video.path);
      if (index < 0) continue;
      final fingerprint = expected[video.path]!;
      if (!fingerprint.matches(list[index])) continue;
      list[index] = video;
      updated++;
    }
    return updated;
  }

  @override
  Future<void> deleteSourceData(String sourceId) async {
    _sources.removeWhere((source) => source.id == sourceId);
    _videos.remove(sourceId);
  }

  @override
  Future<Set<String>> loadMigratedLegacySourceIds() async => {
    for (final key in _meta.keys)
      if (key.startsWith(_legacySourceMarkerPrefix))
        key.substring(_legacySourceMarkerPrefix.length),
  };

  @override
  Future<void> importLegacySource(
    MediaSource source,
    List<ScannedVideo> legacyVideos,
  ) async {
    for (final video in legacyVideos) {
      if (video.sourceId != source.id) {
        throw ArgumentError(
          '旧版视频 ${video.path} 属于 ${video.sourceId}，与媒体源 ${source.id} 不一致',
        );
      }
    }
    if (!_sources.any((item) => item.id == source.id)) {
      _sources.add(source);
    }
    final list = _videos.putIfAbsent(source.id, () => []);
    final existingPaths = {for (final video in list) video.path};
    for (final video in legacyVideos) {
      if (existingPaths.add(video.path)) list.add(video);
    }
    _meta['$_legacySourceMarkerPrefix${source.id}'] = '1';
  }

  @override
  Future<List<HistoryEntry>> loadHistory() async => List.of(_history);

  @override
  Future<void> saveHistory(List<HistoryEntry> entries) async {
    _history
      ..clear()
      ..addAll(entries);
  }

  @override
  Future<bool> hasCompletedLegacyMigration() async => _migrated;

  @override
  Future<void> markLegacyMigrationCompleted() async => _migrated = true;

  @override
  Future<String?> loadMeta(String key) async => _meta[key];

  @override
  Future<void> saveMeta(String key, String value) async => _meta[key] = value;
}
