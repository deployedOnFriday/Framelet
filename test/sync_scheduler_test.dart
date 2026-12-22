import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/media_library.dart';

import 'support/memory_credential_store.dart';

MediaSource _source(String id, String name) => MediaSource(
  id: id,
  name: name,
  kind: MediaSourceKind.local,
  address: 'D:/Media/$id',
  username: '',
  directory: '/',
  enabled: true,
);

ScannedVideo _video(String sourceId, String path) => ScannedVideo(
  sourceId: sourceId,
  path: path,
  title: path.split('/').last,
  kind: MediaKind.movie,
  sizeBytes: 10,
  modified: DateTime(2024, 1, 1),
);

void main() {
  test('T14：三源中一源失败、一源很慢，同时触发定时与手动同步：结果明确、不重复计数、新增入刮削队列', () async {
    final calls = <String, int>{};
    final slowStarted = Completer<void>();
    final slowRelease = Completer<ScanResult>();
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: MemoryFrameletStore(),
      scanRunner: (source, password, onProgress) async {
        calls[source.id] = (calls[source.id] ?? 0) + 1;
        switch (source.id) {
          case 'fail':
            throw StateError('服务器不可用');
          case 'slow':
            if (!slowStarted.isCompleted) slowStarted.complete();
            return slowRelease.future;
          case 'fast':
            return ScanResult(videos: [_video('fast', '/fast/new.mkv')]);
          default:
            return const ScanResult(videos: []);
        }
      },
    );
    await library.addOrUpdateSource(_source('fail', '失败源'));
    await library.addOrUpdateSource(_source('slow', '慢源'));
    await library.addOrUpdateSource(_source('fast', '快源'));
    // 模拟已有旧刮削任务正在执行：本轮新增应合并进待处理队列。
    library.scraping = true;

    final manualFuture = library.syncAllWithReport();
    await slowStarted.future;
    final scheduledFuture = library.runScheduledScanForTest();
    slowRelease.complete(
      ScanResult(videos: [_video('slow', '/slow/new.mkv')]),
    );
    final report = await manualFuture;
    await scheduledFuture;

    // 每个源只扫描一次（定时与手动复用同一轮，不重复计数）。
    expect(calls, {'fail': 1, 'slow': 1, 'fast': 1});
    expect(report.results, hasLength(3));
    final failed = report.results.firstWhere((r) => r.sourceId == 'fail');
    final slow = report.results.firstWhere((r) => r.sourceId == 'slow');
    final fast = report.results.firstWhere((r) => r.sourceId == 'fast');
    expect(failed.status, ScanOutcomeStatus.failed);
    expect(failed.error, isNotEmpty);
    expect(slow.status, ScanOutcomeStatus.completed);
    expect(fast.status, ScanOutcomeStatus.completed);
    expect(slow.outcome?.added, 1);
    expect(fast.outcome?.added, 1);
    expect(report.syncedCount, 2);
    expect(report.failedCount, 1);
    expect(report.failedSourceNames, contains('失败源'));

    // 本轮新增的源进入自动刮削待处理队列，失败源不进入队列。
    expect(library.pendingScrapeSources, containsAll(['slow', 'fast']));
    expect(library.pendingScrapeSources, isNot(contains('fail')));
    library.scraping = false;
  });
}
