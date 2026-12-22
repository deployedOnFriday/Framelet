import '../models/history_entry.dart';
import '../models/media_source.dart';
import 'media_library.dart';

/// 普通首页与电视首页共享的「最近播放 / 继续观看」筛选规则。
///
/// 规则顺序：
/// 1. 确认媒体源未关闭显示、影片未被隐藏；
/// 2. 按作品（电影按 TMDB/标题、剧集按规范化剧名 + 源）去重，只保留最新记录；
/// 3. 最新记录已完播时整部作品不再推荐，不让更早未看完的一集顶上来。
///
/// 两端仅展示条数不同（普通首页 3 条、电视首页 8 条）。
class RecentPlaybackResolver {
  RecentPlaybackResolver._();

  static List<HistoryEntry> entries({
    required MediaLibrary library,
    required List<HistoryEntry> history,
    required int limit,
  }) {
    final result = <HistoryEntry>[];
    final seen = <String>{};
    for (final entry in history) {
      final source = library.sourceById(entry.sourceId);
      if (source != null && !source.enabled) continue;
      final video = library.findVideo(entry.sourceId, entry.path);
      if (video != null && library.isHiddenVideo(video)) continue;
      final key = groupKey(entry, video, library);
      if (!seen.add(key)) continue;
      if (entry.finished) continue;
      result.add(entry);
      if (result.length >= limit) break;
    }
    return result;
  }

  /// 最近播放的去重键：同一部剧 / 同一部电影（含多版本）只留最新一条。
  ///
  /// 键中携带媒体源 ID，同名影片来自不同源时互不串用；移除最近播放时
  /// 也复用同一分组键清理同组各集。
  static String groupKey(
    HistoryEntry entry,
    ScannedVideo? video,
    MediaLibrary library,
  ) {
    if (video == null) return '${entry.sourceId}|${entry.path}';
    final aggregate = library.resolveAggregated(video);
    if (video.kind == MediaKind.movie) {
      final tmdbId = video.tmdbId ?? aggregate.tmdbId;
      if (tmdbId != null) {
        return 'movie|${video.sourceId}|tmdb|$tmdbId';
      }
      final rawTitle =
          (MediaLibrary.officialTitleOf(video) ??
                  MediaLibrary.officialTitleOf(aggregate) ??
                  '')
              .trim();
      if (rawTitle.isNotEmpty) {
        return 'movie|${video.sourceId}|title|${rawTitle.toLowerCase()}';
      }
      return '${video.sourceId}|${video.path}';
    }
    final rawTitle = (MediaLibrary.officialTitleOf(aggregate) ?? aggregate.title)
        .trim();
    final title = MediaLibrary.normalizeSeriesTitle(
      MediaLibrary.seriesTitleForDisplay(rawTitle),
    );
    final key = title.isEmpty ? rawTitle : title;
    return 'series|${aggregate.sourceId}|${key.toLowerCase()}';
  }
}
