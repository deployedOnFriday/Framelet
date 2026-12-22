import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/media_library.dart';

/// T17 性能对照脚本（不参与默认 flutter test，需要显式运行）：
/// `flutter test tool/benchmark_test.dart --reporter expanded`
///
/// 覆盖可离线复现的存储/合并路径：冷打开与全量解码、扫描无变化合并、
/// 旧版整源重写 vs 新版单行条件更新、100 条批量刮削提交。
void main() {
  test('T17 性能基准（SQLite 存储层）', () async {
    final dir = await Directory.systemTemp.createTemp('framelet_bench_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    double median(List<double> values) {
      final sorted = List<double>.of(values)..sort();
      final mid = sorted.length ~/ 2;
      return sorted.length.isOdd
          ? sorted[mid]
          : (sorted[mid - 1] + sorted[mid]) / 2;
    }

    String fmt(List<double> values) {
      final worst = values.reduce((a, b) => a > b ? a : b);
      return 'raw=${values.map((v) => v.toStringAsFixed(2)).join(',')} '
          'median=${median(values).toStringAsFixed(2)} '
          'worst=${worst.toStringAsFixed(2)}';
    }

    for (final count in [1000, 10000]) {
      final path = '${dir.path}${Platform.pathSeparator}bench_$count.db';
      var store = SqliteFrameletStore(databasePath: path);
      await store.saveSources([
        MediaSource(
          id: 's1',
          name: 'bench',
          kind: MediaSourceKind.local,
          address: 'D:/bench',
          username: '',
          directory: '/',
          enabled: true,
        ),
        MediaSource(
          id: 's2',
          name: 'other',
          kind: MediaSourceKind.local,
          address: 'D:/other',
          username: '',
          directory: '/',
          enabled: true,
        ),
      ]);
      final videos = [
        for (var i = 0; i < count; i++)
          ScannedVideo(
            sourceId: 's1',
            path: '/v/$i.mkv',
            title: 'v$i',
            kind: MediaKind.movie,
            sizeBytes: 100 + i,
            modified: DateTime(2024, 1, 1),
            summary: '旧简介 $i',
          ),
      ];
      await store.commitScan(ScanDelta(sourceId: 's1', upserts: videos));
      await store.commitScan(
        ScanDelta(
          sourceId: 's2',
          upserts: [
            const ScannedVideo(
              sourceId: 's2',
              path: '/other.mkv',
              title: 'other',
              kind: MediaKind.movie,
              sizeBytes: 1,
              summary: 'other',
            ),
          ],
        ),
      );

      // 1) 冷打开 + 全量解码。
      final reopenSamples = <double>[];
      for (var round = 0; round < 5; round++) {
        await store.close();
        store = SqliteFrameletStore(databasePath: path);
        final watch = Stopwatch()..start();
        await store.open();
        final loaded = await store.loadVideos();
        watch.stop();
        expect(loaded['s1'], hasLength(count));
        reopenSamples.add(watch.elapsedMicroseconds / 1000);
      }
      // 保留一个打开状态的 store 做后续写入。
      if (reopenSamples.isNotEmpty) {
        // store 已打开。
      }

      // 2) 旧版整源重写（DELETE + 逐条 INSERT 全源）单条简介修改。
      final oldRewriteSamples = <double>[];
      final raw = store.rawDatabaseForTesting;
      final allRows = await store.loadVideos();
      for (var round = 0; round < 5; round++) {
        final watch = Stopwatch()..start();
        raw.execute('BEGIN IMMEDIATE');
        raw.execute('DELETE FROM videos WHERE source_id = ?', ['s1']);
        final stmt = raw.prepare('''
          INSERT INTO videos (
            source_id, path, title, kind, episode_count, size_bytes, modified,
            poster_path, summary, rating, backdrop_path, genres_json, cast_json,
            release_date, runtime_sec, still_path, episode_title, tmdb_id,
            tmdb_title, metadata_origin
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ''');
        for (var i = 0; i < count; i++) {
          final v = allRows['s1']![i];
          stmt.execute([
            v.sourceId,
            v.path,
            v.title,
            v.kind.index,
            v.episodeCount,
            v.sizeBytes,
            v.modified?.millisecondsSinceEpoch,
            v.posterPath,
            i == count ~/ 2 ? '新简介' : v.summary,
            v.rating,
            v.backdropPath,
            '[]',
            '[]',
            v.releaseDate,
            v.runtimeSec,
            v.stillPath,
            v.episodeTitle,
            v.tmdbId,
            v.tmdbTitle,
            v.metadataOrigin,
          ]);
        }
        stmt.dispose();
        raw.execute('COMMIT');
        watch.stop();
        oldRewriteSamples.add(watch.elapsedMicroseconds / 1000);
      }

      // 3) 新版条件更新：单条简介更新只影响 1 行。
      final singleUpdateSamples = <double>[];
      final target = allRows['s1']![count ~/ 2];
      for (var round = 0; round < 5; round++) {
        final watch = Stopwatch()..start();
        final written = await store.updateScrapeVideos(
          's1',
          [target.copyWith(summary: '新版简介 $round')],
          {target.path: VideoFingerprint.of(target)},
        );
        watch.stop();
        expect(written, 1);
        singleUpdateSamples.add(watch.elapsedMicroseconds / 1000);
      }

      // 4) 扫描无变化合并（10k 条纯内存合并 + 零视频写入）。
      final mergeSamples = <double>[];
      final source = MediaSource(
        id: 's1',
        name: 'bench',
        kind: MediaSourceKind.local,
        address: 'D:/bench',
        username: '',
        directory: '/',
        enabled: true,
      );
      final previous = allRows['s1']!;
      final scanned = [
        for (final v in previous)
          ScannedVideo(
            sourceId: v.sourceId,
            path: v.path,
            title: v.title,
            kind: v.kind,
            sizeBytes: v.sizeBytes,
            modified: v.modified,
          ),
      ];
      for (var round = 0; round < 5; round++) {
        final watch = Stopwatch()..start();
        final plan = MediaLibrary.mergeScannedForTest(
          source: source,
          result: ScanResult(videos: scanned),
          previous: previous,
        );
        watch.stop();
        expect(plan.hasChanges, isFalse);
        mergeSamples.add(watch.elapsedMicroseconds / 1000);
      }

      // 5) 批量刮削提交 100 条（条件更新）。
      final batchSamples = <double>[];
      for (var round = 0; round < 5; round++) {
        final subset = previous.take(100).toList();
        final updates = [
          for (final v in subset)
            v.copyWith(
              summary: '批量 $round',
              posterPath: '/posters/${v.path.hashCode}.jpg',
            ),
        ];
        final expected = {
          for (final v in subset) v.path: VideoFingerprint.of(v),
        };
        final watch = Stopwatch()..start();
        final written = await store.updateScrapeVideos(
          's1',
          updates,
          expected,
        );
        watch.stop();
        expect(written, 100);
        batchSamples.add(watch.elapsedMicroseconds / 1000);
      }

      // ignore: avoid_print
      print('BENCH count=$count');
      // ignore: avoid_print
      print('  cold_open_decode_ms ${fmt(reopenSamples)}');
      // ignore: avoid_print
      print('  legacy_rewrite_ms ${fmt(oldRewriteSamples)}');
      // ignore: avoid_print
      print('  single_update_ms ${fmt(singleUpdateSamples)}');
      // ignore: avoid_print
      print('  nochange_scan_merge_ms ${fmt(mergeSamples)}');
      // ignore: avoid_print
      print('  batch_100_update_ms ${fmt(batchSamples)}');
      await store.close();
    }

    // 旧版保存一次影响的视频表行数：DELETE N + INSERT N = 2N；
    // 新版单条更新 1 行，无变化扫描 0 行（见 T09 回归测试）。
    final legacyAffected = {1000: 2000, 10000: 20000, 20000: 40000};
    // ignore: avoid_print
    print('ROWS legacy_save_one_summary=$legacyAffected '
        'new_single_update=1 nochange_scan=0');
  });
}
