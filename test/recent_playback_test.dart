import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/history_entry.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/media_library.dart';
import 'package:framelet/services/recent_playback.dart';

import 'support/memory_credential_store.dart';

MediaSource _source(String id, {bool enabled = true}) => MediaSource(
  id: id,
  name: '源$id',
  kind: MediaSourceKind.local,
  address: 'D:/Media/$id',
  username: '',
  directory: '/',
  enabled: enabled,
);

ScannedVideo _video(
  String sourceId,
  String path, {
  required String title,
  MediaKind kind = MediaKind.movie,
  int? tmdbId,
}) => ScannedVideo(
  sourceId: sourceId,
  path: path,
  title: title,
  kind: kind,
  sizeBytes: 100,
  modified: DateTime(2024, 1, 1),
  tmdbId: tmdbId,
);

HistoryEntry _entry(
  String sourceId,
  String path, {
  required String title,
  MediaKind kind = MediaKind.series,
  required double position,
  required double duration,
  required int updatedAtMs,
}) => HistoryEntry(
  sourceId: sourceId,
  path: path,
  title: title,
  kind: kind,
  positionSec: position,
  durationSec: duration,
  updatedAtMs: updatedAtMs,
);

Future<MediaLibrary> _library(
  List<MediaSource> sources,
  Map<String, List<ScannedVideo>> videos,
) async {
  final store = MemoryFrameletStore();
  await store.saveSources(sources);
  for (final entry in videos.entries) {
    await store.saveVideos(entry.key, entry.value);
  }
  final library = MediaLibrary(store: MemoryCredentialStore(), db: store)
    ..autoScrapeAfterScan = false;
  await library.load();
  return library;
}

void main() {
  test('T16：最新一集已完播时，普通首页与电视首页都不再推荐更早未看完的集', () async {
    final library = await _library(
      [_source('s1')],
      {
        's1': [
          _video(
            's1',
            '/TV/Show/Show.S01E01.mkv',
            title: 'Show S01E01',
            kind: MediaKind.series,
          ),
          _video(
            's1',
            '/TV/Show/Show.S01E02.mkv',
            title: 'Show S01E02',
            kind: MediaKind.series,
          ),
        ],
      },
    );
    // 历史按最新在前：E02 已完播，E01 看到一半。
    final history = [
      _entry(
        's1',
        '/TV/Show/Show.S01E02.mkv',
        title: 'Show S01E02',
        position: 2400,
        duration: 2400,
        updatedAtMs: 2,
      ),
      _entry(
        's1',
        '/TV/Show/Show.S01E01.mkv',
        title: 'Show S01E01',
        position: 1200,
        duration: 2400,
        updatedAtMs: 1,
      ),
    ];
    final home = RecentPlaybackResolver.entries(
      library: library,
      history: history,
      limit: 3,
    );
    final tv = RecentPlaybackResolver.entries(
      library: library,
      history: history,
      limit: 8,
    );
    expect(home, isEmpty);
    expect(tv, isEmpty);

    // 最新一集未看完时，两端都只展示最新一集。
    final unfinishedLatest = [
      _entry(
        's1',
        '/TV/Show/Show.S01E02.mkv',
        title: 'Show S01E02',
        position: 600,
        duration: 2400,
        updatedAtMs: 2,
      ),
      ...history,
    ];
    expect(
      RecentPlaybackResolver.entries(
        library: library,
        history: unfinishedLatest,
        limit: 3,
      ).map((e) => e.path),
      ['/TV/Show/Show.S01E02.mkv'],
    );
    expect(
      RecentPlaybackResolver.entries(
        library: library,
        history: unfinishedLatest,
        limit: 8,
      ).map((e) => e.path),
      ['/TV/Show/Show.S01E02.mkv'],
    );
  });

  test('T16：隐藏源不在最近播放展示，重新开启后无需扫描恢复，历史记录保留', () async {
    final library = await _library(
      [_source('s1'), _source('s2', enabled: false)],
      {
        's1': [_video('s1', '/s1/Movie1/Movie1.mkv', title: 'Movie1')],
        's2': [_video('s2', '/s2/Movie2/Movie2.mkv', title: 'Movie2')],
      },
    );
    final history = [
      _entry(
        's2',
        '/s2/Movie2/Movie2.mkv',
        title: 'Movie2',
        kind: MediaKind.movie,
        position: 100,
        duration: 1000,
        updatedAtMs: 3,
      ),
      _entry(
        's1',
        '/s1/Movie1/Movie1.mkv',
        title: 'Movie1',
        kind: MediaKind.movie,
        position: 100,
        duration: 1000,
        updatedAtMs: 2,
      ),
    ];
    var visible = RecentPlaybackResolver.entries(
      library: library,
      history: history,
      limit: 8,
    );
    expect(visible.map((e) => e.sourceId), ['s1']);
    // 源数据仍在，只是不展示。
    expect(library.findVideo('s2', '/s2/Movie2/Movie2.mkv'), isNotNull);

    await library.setSourceEnabled('s2', true);
    visible = RecentPlaybackResolver.entries(
      library: library,
      history: history,
      limit: 8,
    );
    expect(visible.map((e) => e.sourceId), ['s2', 's1']);

    // 隐藏影片同样从最近播放移除；重新显示后恢复。
    final movie1 = library.findVideo('s1', '/s1/Movie1/Movie1.mkv')!;
    await library.hideItem(movie1, displayName: 'Movie1');
    visible = RecentPlaybackResolver.entries(
      library: library,
      history: history,
      limit: 8,
    );
    expect(visible.map((e) => e.sourceId), ['s2']);
  });

  test('T16：同名影片来自不同源时历史分组键互不串用，两端展示上限不同', () async {
    final library = await _library(
      [_source('s1'), _source('s2')],
      {
        's1': [
          for (var i = 0; i < 5; i++)
            _video('s1', '/s1/Movie/M$i.mkv', title: '同名电影$i'),
        ],
        's2': [_video('s2', '/s2/Movie/M0.mkv', title: '同名电影0')],
      },
    );
    final entry1 = _entry(
      's1',
      '/s1/Movie/M0.mkv',
      title: '同名电影0',
      kind: MediaKind.movie,
      position: 100,
      duration: 1000,
      updatedAtMs: 10,
    );
    final entry2 = _entry(
      's2',
      '/s2/Movie/M0.mkv',
      title: '同名电影0',
      kind: MediaKind.movie,
      position: 100,
      duration: 1000,
      updatedAtMs: 9,
    );
    final video1 = library.findVideo('s1', '/s1/Movie/M0.mkv')!;
    final video2 = library.findVideo('s2', '/s2/Movie/M0.mkv')!;
    final key1 = RecentPlaybackResolver.groupKey(entry1, video1, library);
    final key2 = RecentPlaybackResolver.groupKey(entry2, video2, library);
    expect(key1, isNot(key2));

    final history = [
      entry1,
      entry2,
      for (var i = 1; i < 5; i++)
        _entry(
          's1',
          '/s1/Movie/M$i.mkv',
          title: '同名电影$i',
          kind: MediaKind.movie,
          position: 100,
          duration: 1000,
          updatedAtMs: 10 - i,
        ),
    ];
    final home = RecentPlaybackResolver.entries(
      library: library,
      history: history,
      limit: 3,
    );
    final tv = RecentPlaybackResolver.entries(
      library: library,
      history: history,
      limit: 8,
    );
    // 跨源同名电影都保留，不互相去重。
    expect(home.map((e) => e.sourceId), containsAll(['s1', 's2']));
    expect(home, hasLength(3));
    expect(tv, hasLength(6));
  });
}
