import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/media_source.dart';
import 'credential_store.dart';
import 'danmaku_service.dart';
import 'framelet_store.dart';
import 'jellyfin_service.dart';
import 'local_media_service.dart';
import 'scraper_service.dart';
import 'skip_marks_service.dart';
import 'smb_service.dart';
import 'update_service.dart';
import 'webdav_service.dart';

enum ScanStatus { idle, scanning, done, failed }

/// 媒体库全局状态：媒体源配置、扫描结果与分类视图。
class MediaLibrary extends ChangeNotifier {
  MediaLibrary({CredentialStore? store, FrameletStore? db})
    : _store = store ?? CredentialStore(),
      _db = db ?? FrameletStore.instance;

  static MediaLibrary? _instance;

  static MediaLibrary get instance => _instance ??= MediaLibrary();

  /// 测试用：替换全局实例，避免触达真实系统存储。
  @visibleForTesting
  static set instanceForTesting(MediaLibrary library) => _instance = library;

  final CredentialStore _store;
  final FrameletStore _db;

  final List<MediaSource> _sources = [];
  final Map<String, String> _passwords = {};
  final Map<String, List<ScannedVideo>> _videosBySource = {};
  final Map<String, String> _sourceErrors = {};

  ScanStatus scanStatus = ScanStatus.idle;
  String scanProgress = '';

  /// 是否有扫描正在进行（手动同步与定时扫描互斥）。
  bool get isScanning => _scanInFlight;

  bool scraping = false;
  String scrapeProgress = '';
  int scrapeDone = 0;
  int scrapeMatched = 0;
  int scrapeTotal = 0;

  /// 刮削设置（TMDB 密钥与可选代理），保存于安全存储。
  String? scrapeProxy;
  String? tmdbKey;

  /// 当前生效的弹幕服务地址（默认内置服务，用户填写后覆盖）。
  String danmakuBaseUrl = DanmakuService.builtinBaseUrl;
  bool danmakuDandanplayEnabled = true;
  bool danmakuCustomEnabled = true;
  bool danmakuBilibiliEnabled = true;

  /// TMDB 是否可用：用户配置了 key，或存在内置 key（开箱即用）。
  bool get hasTmdb =>
      (tmdbKey ?? '').trim().isNotEmpty ||
      ScraperService.builtinTmdbApiKey.isNotEmpty;

  /// 是否仍在使用内置弹幕服务（用户没有填写自定义地址）。
  bool get usingBuiltinDanmaku => DanmakuService.usingBuiltin;

  String get scraperSourceLabel => hasTmdb ? 'TMDB + TVmaze' : 'TVmaze（免费）';

  List<MediaSource> get sources => List.unmodifiable(_sources);

  /// 聚合结果缓存：byKind / aggregate 都是 O(n) 的正则+排序，
  /// 首页每次重建要调十几次，必须缓存。失效统一走 notifyListeners。
  final Map<MediaKind, List<ScannedVideo>> _byKindCache = {};
  final Map<String, List<ScannedVideo>> _aggregateCache = {};

  @override
  void notifyListeners() {
    _byKindCache.clear();
    _aggregateCache.clear();
    super.notifyListeners();
  }

  /// 缓存版 aggregate()：按媒体源缓存，notifyListeners 时统一失效。
  List<ScannedVideo> _aggregated(String sourceId) {
    final cached = _aggregateCache[sourceId];
    if (cached != null) return cached;
    final videos = _videosBySource[sourceId];
    if (videos == null || videos.isEmpty) return const [];
    return _aggregateCache[sourceId] = aggregate(videos);
  }

  MediaSource? sourceById(String id) {
    for (final source in _sources) {
      if (source.id == id) return source;
    }
    return null;
  }

  String? errorOf(String sourceId) => _sourceErrors[sourceId];

  bool hasPassword(String sourceId) => _passwords.containsKey(sourceId);

  String? passwordOf(String sourceId) => _passwords[sourceId];

  /// 媒体源是否参与展示与刮削（「显示并刮削」开关）。
  bool sourceEnabled(String id) => sourceById(id)?.enabled ?? true;

  /// 切换媒体源「显示并刮削」开关：关闭后该源不参与海报墙展示与
  /// 自动刮削，已同步数据保留，重新打开即恢复。
  Future<void> setSourceEnabled(String id, bool enabled) async {
    final index = _sources.indexWhere((source) => source.id == id);
    if (index < 0 || _sources[index].enabled == enabled) return;
    _sources[index] = _sources[index].copyWith(enabled: enabled);
    await _persistSources();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 影片隐藏：按「海报卡」粒度隐藏，与源级开关互补。
  //
  // 隐藏键必须与 byKind 的展示合并键（_seriesMergeKey）一致：同一张海报
  // 可能由同目录多个文件 / 多条聚合条目合并而来（例如片头片尾被刮成同一个
  // TMDB 条目）。只按某条聚合条目的 path 隐藏，重扫或重新聚类后其余条目
  // 仍会把同一张卡刷回首页。
  // ---------------------------------------------------------------------------

  /// 隐藏键 -> 显示名（新格式，键为 _seriesMergeKey）。
  final Map<String, String> _hiddenCards = {};

  /// 旧版按 'sourceId|path' 隐藏的记录，启动迁移后合并进 _hiddenCards。
  final Map<String, String> _legacyHiddenPaths = {};

  bool _isHidden(ScannedVideo video) {
    if (_hiddenCards.containsKey(_seriesMergeKey(video))) return true;
    return _legacyHiddenPaths.containsKey('${video.sourceId}|${video.path}');
  }

  /// 某条原始视频是否属于已隐藏的海报卡（首页最近播放等入口使用）。
  bool isHiddenVideo(ScannedVideo video) =>
      _isHidden(video) || _isHidden(aggregateOf(video));

  /// 已隐藏影片（key -> 显示名），供设置页管理列表。
  Map<String, String> get hiddenItems =>
      Map.unmodifiable({..._legacyHiddenPaths, ..._hiddenCards});

  Future<void> hideItem(ScannedVideo video, {String? displayName}) async {
    final key = _seriesMergeKey(video);
    if (_hiddenCards.containsKey(key)) return;
    final name = (displayName ?? '').trim().isEmpty
        ? video.title
        : displayName!.trim();
    _hiddenCards[key] = name;
    await _db.saveMeta('hidden_cards', jsonEncode(_hiddenCards));
    notifyListeners();
  }

  Future<void> unhideItem(String key) async {
    final removed = _hiddenCards.remove(key) ?? _legacyHiddenPaths.remove(key);
    if (removed == null) return;
    await _db.saveMeta('hidden_cards', jsonEncode(_hiddenCards));
    await _db.saveMeta('hidden_items', jsonEncode(_legacyHiddenPaths));
    notifyListeners();
  }

  Future<void> _loadHiddenItems() async {
    try {
      final raw = await _db.loadMeta('hidden_cards');
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map<String, Object?>;
        _hiddenCards
          ..clear()
          ..addAll(map.map((k, v) => MapEntry(k, v as String)));
      }
      final legacy = await _db.loadMeta('hidden_items');
      if (legacy != null && legacy.isNotEmpty) {
        final map = jsonDecode(legacy) as Map<String, Object?>;
        _legacyHiddenPaths
          ..clear()
          ..addAll(map.map((k, v) => MapEntry(k, v as String)));
      }
    } catch (_) {
      // 配置损坏时从空开始，不影响其余功能。
    }
  }

  /// 把旧版「按文件路径隐藏」迁移成「按海报卡隐藏」。
  ///
  /// 必须等 videos 读入后才能知道每条路径对应哪个合并键；找不到对应
  /// 条目的旧记录原样保留，宁可继续生效也不丢用户的隐藏操作。
  Future<void> _migrateLegacyHiddenPaths() async {
    if (_legacyHiddenPaths.isEmpty) return;
    var changed = false;
    for (final entry in Map<String, String>.of(_legacyHiddenPaths).entries) {
      final separator = entry.key.indexOf('|');
      if (separator <= 0) continue;
      final sourceId = entry.key.substring(0, separator);
      final path = entry.key.substring(separator + 1);
      final videos = _videosBySource[sourceId] ?? const <ScannedVideo>[];
      if (videos.isEmpty) continue;
      final raw = videos.where((video) => video.path == path).firstOrNull;
      // 旧版可能把片头片尾当成影片隐藏了。现在这类文件已不再进入
      // 媒体库，保留隐藏记录只会在设置里留下一个并不存在的条目。
      if (raw != null && _isExtraGroup(parentPathOf(raw.path), [raw])) {
        _legacyHiddenPaths.remove(entry.key);
        changed = true;
        continue;
      }
      final aggregated = aggregate(videos);
      final targetParent = parentPathOf(path);
      final candidates = aggregated.where((item) {
        if (item.path == path) return true;
        if (parentPathOf(item.path) != targetParent) return false;
        if (raw == null) return false;
        // 同一张卡可能由多个聚合条目合并：优先按 TMDB 身份找齐，
        // 没有 TMDB 时再退回合并键 / 标题匹配。
        if (raw.tmdbId != null && item.tmdbId == raw.tmdbId) return true;
        return _seriesMergeKey(item) == _seriesMergeKey(raw) ||
            item.title == raw.title;
      }).toList();
      if (candidates.isEmpty) {
        final sameFolder = aggregated
            .where((item) => parentPathOf(item.path) == targetParent)
            .toList();
        if (sameFolder.length == 1) candidates.add(sameFolder.single);
      }
      for (final item in candidates) {
        _hiddenCards.putIfAbsent(
          _seriesMergeKey(item),
          () => entry.value.trim().isEmpty ? item.title : entry.value,
        );
      }
      if (candidates.isNotEmpty) {
        _legacyHiddenPaths.remove(entry.key);
        changed = true;
      }
    }
    if (!changed) return;
    await _db.saveMeta('hidden_cards', jsonEncode(_hiddenCards));
    await _db.saveMeta('hidden_items', jsonEncode(_legacyHiddenPaths));
    notifyListeners();
  }

  /// 按 sourceId + 路径精确查找原始扫描条目（用于从播放历史续播）。
  ScannedVideo? findVideo(String sourceId, String path) {
    for (final videos in _videosBySource.values) {
      for (final video in videos) {
        if (video.sourceId == sourceId && video.path == path) return video;
      }
    }
    return null;
  }

  /// 某分类的聚合条目（跨所有媒体源）。
  ///
  /// 刮削后同一部剧的多季带有相同 TMDB ID，此时合并为一条展示，
  /// 集数取各季之和；详情页通过 seasonsOf 取回每一季。
  List<ScannedVideo> byKind(MediaKind kind) {
    final cached = _byKindCache[kind];
    if (cached != null) return cached;
    // 先按文件夹聚合，再按聚合后的分类筛选：
    // 这样「想见你」这类 14 集的剧集不会留在电影分类里。
    final merged = <String, ScannedVideo>{};
    for (final entry in _videosBySource.entries) {
      if (!sourceEnabled(entry.key)) continue;
      final aggregated = _aggregated(entry.key);
      for (final video in aggregated) {
        if (video.kind != kind) continue;
        if (_isHidden(video)) continue;
        final key = _seriesMergeKey(video);
        final existing = merged[key];
        if (existing == null) {
          merged[key] = video;
        } else {
          // 同一部剧的多季 / 同一部电影的多版本：集数无条件相加
          // （两季集数相同也要累加）。展示字段取信息更完整的一条，
          // 而不是无脑取后一条——否则修正匹配后，另一条旧条目的
          // 旧海报会把新海报盖掉，表现为「改了匹配但海报不切换」。
          final base = _mergeAggregatedEntries(existing, video);
          merged[key] = base.copyWith(
            // 电影多版本仍是同一部电影，不能把 4K/1080p 算成“集”。
            episodeCount: base.kind == MediaKind.movie
                ? 1
                : existing.episodeCount + video.episodeCount,
            // 剧名统一用规范化基名（魔幻手机2：傻妞归来 → 魔幻手机）；
            // 电影名不能剥尾部数字（流浪地球2 → 流浪地球）。
            title: base.kind == MediaKind.movie
                ? base.title
                : normalizeSeriesTitle(base.tmdbTitle ?? base.title),
          );
        }
      }
    }
    final list = merged.values.toList()
      ..sort(
        (a, b) =>
            (b.modified ?? DateTime(0)).compareTo(a.modified ?? DateTime(0)),
      );
    return _byKindCache[kind] = list;
  }

  /// 合并同一展示键下的多条聚合条目：以信息最完整的一条为底，
  /// 其余条目只补空缺字段。
  ///
  /// 手动修正匹配只会写其中一条时，旧条目往往也持有 posterPath；
  /// 若直接取最后一条，旧海报会覆盖刚下载的新海报。
  static ScannedVideo _mergeAggregatedEntries(
    ScannedVideo first,
    ScannedVideo second,
  ) {
    final base = _metadataScore(second) > _metadataScore(first)
        ? second
        : first;
    final other = identical(base, first) ? second : first;
    return base.copyWith(
      posterPath: base.posterPath ?? other.posterPath,
      backdropPath: base.backdropPath ?? other.backdropPath,
      summary: base.summary ?? other.summary,
      rating: base.rating ?? other.rating,
      genres: base.genres.isEmpty ? other.genres : null,
      cast: base.cast.isEmpty ? other.cast : null,
      releaseDate: base.releaseDate ?? other.releaseDate,
      runtimeSec: base.runtimeSec ?? other.runtimeSec,
      stillPath: base.stillPath ?? other.stillPath,
      episodeTitle: base.episodeTitle ?? other.episodeTitle,
      tmdbId: base.tmdbId ?? other.tmdbId,
      tmdbTitle: base.tmdbTitle ?? other.tmdbTitle,
    );
  }

  /// 条目信息完整度：海报权重最高，其次是 TMDB 官方名与简介。
  static int _metadataScore(ScannedVideo video) {
    var score = 0;
    if (video.posterPath != null) score += 8;
    if ((video.tmdbTitle ?? '').trim().isNotEmpty) score += 4;
    if ((video.summary ?? '').trim().isNotEmpty) score += 2;
    if ((video.backdropPath ?? '').trim().isNotEmpty) score += 1;
    if ((video.rating ?? '').trim().isNotEmpty) score += 1;
    if (video.genres.isNotEmpty) score += 1;
    if (video.cast.isNotEmpty) score += 1;
    return score;
  }

  /// 一部剧的每一季（跨文件夹、跨 TMDB ID）。单季剧集返回它自己。
  ///
  /// 判据与 byKind 合并一致：规范化剧名相同即同一部剧的不同季，
  /// 因此《旋风少女》《旋风少女2》即使 TMDB 是两个条目也能归到一起。
  List<ScannedVideo> seasonsOf(ScannedVideo video) {
    if (video.kind == MediaKind.movie) return [video];
    final key = _seriesMergeKey(video);
    final seasons = <ScannedVideo>[];
    for (final entry in _videosBySource.entries) {
      if (!sourceEnabled(entry.key)) continue;
      for (final item in _aggregated(entry.key)) {
        if (_isHidden(item)) continue;
        if (_seriesMergeKey(item) == key) seasons.add(item);
      }
    }
    seasons.sort((a, b) => seasonOf(a).compareTo(seasonOf(b)));
    return seasons.isEmpty ? [video] : seasons;
  }

  /// 合并键：电影按 TMDB ID；剧集按「规范化剧名」——
  /// 剥掉季号后同名视为同一部剧，跨 TMDB ID 也能合并展示。
  static String _seriesMergeKey(ScannedVideo video) {
    if (video.kind != MediaKind.movie) {
      final normalized = normalizeSeriesTitle(video.title);
      if (normalized.isNotEmpty) {
        return 'series|${normalized.toLowerCase()}';
      }
    }
    return video.tmdbId != null
        ? 'tmdb|${video.tmdbId}'
        : '${video.sourceId}|${video.title.toLowerCase()}';
  }

  /// 规范化剧名：剥掉季号/年份等后缀，用于判断是否同一部剧。
  ///
  /// 支持「魔幻手机2：傻妞归来」这类「基名+季号+副标题」——
  /// 数字后必须紧跟副标题分隔符才剥离，避免把《秘密森林》并进《秘密》。
  static String normalizeSeriesTitle(String title) {
    var text = title.trim();
    final withSubtitle = RegExp(r'^(.*?)\s*\d{1,2}\s*[：:·\-（(].+$')
        .firstMatch(text);
    if (withSubtitle != null) {
      final base = withSubtitle.group(1)!.trim();
      if (base.isNotEmpty) text = base;
    }
    text = text.replaceAll(RegExp(r'\s*第\s*[0-9一二三四五六七八九十]+\s*季\s*$'), '');
    text = text.replaceAll(
      RegExp(r'\s*season\s*\d+\s*$', caseSensitive: false),
      '',
    );
    text = text.replaceAll(RegExp(r'\s*[sS]\d{1,2}\s*$'), '');
    // 尾部季号数字（旋风少女2 → 旋风少女），数字前不限字符
    text = text.replaceAll(RegExp(r'\d{1,2}\s*$'), '');
    text = text.replaceAll(RegExp(r'[\s:：·\-]+$'), '');
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text;
  }

  int countByKind(MediaKind kind) => byKind(kind).length;

  /// 已匹配海报的展示条目数，与「待匹配」同一口径。
  int get matchedCount {
    var count = 0;
    for (final kind in MediaKind.values) {
      count += byKind(kind).where((video) => video.posterPath != null).length;
    }
    return count;
  }

  /// 同步所有媒体源（扫描完成后会自动触发刮削）。
  Future<int> syncAll() async {
    final targets = List<MediaSource>.of(_sources);
    var done = 0;
    for (final source in targets) {
      try {
        await scan(source.id);
        if (scanStatus != ScanStatus.failed) done++;
      } catch (_) {
        // 单个源失败不影响其他源
      }
    }
    return done;
  }

  /// 未刮削的聚合条目（不进前端，等设置页手动处理）。
  List<ScannedVideo> unscrapedItems() {
    final result = <ScannedVideo>[];
    final seen = <String>{};
    for (final sourceId in _videosBySource.keys) {
      if (!sourceEnabled(sourceId)) continue;
      for (final video in _aggregated(sourceId)) {
        if (video.posterPath != null) continue;
        if (_isHidden(video)) continue;
        if (!seen.add(video.path)) continue;
        result.add(video);
      }
    }
    return result;
  }

  /// 已有 TMDB ID 但被判为脏数据的任务（如语言标签当片名导致的错配）。
  ///
  /// 这类条目有海报，`unscrapedItems` 不会返回它们；单独判断一次，
  /// 让启动扫描后也能自动纠正，不必等用户手动点「重新刮削」。
  bool _hasDirtyScrapeJobs() => _scrapeJobsOf(
    _videosBySource,
  ).any((job) => job.representative.tmdbId != null && !_scrapeJobComplete(job));

  /// 某聚合条目对应的单集文件列表（电影返回自身）。
  ///
  /// 只按「同一媒体源 + 同一文件夹」收集，不再比较 kind——
  /// 旧缓存里组内文件的分类可能与聚合条目不一致，按 kind 过滤会漏掉整部剧。
  List<ScannedVideo> episodesOf(ScannedVideo video) {
    final parent = parentPathOf(video.path);
    final result = <ScannedVideo>[];
    for (final videos in _videosBySource.values) {
      for (final candidate in videos) {
        if (candidate.sourceId != video.sourceId) continue;
        // 花絮不过滤：详情页需要它们单独分区展示
        if (parentPathOf(candidate.path) != parent) continue;
        result.add(candidate);
      }
    }
    if (result.length <= 1) return [video];
    // 调用方可能拿的是任意一集原始文件，episodeCount 仍是 1；
    // 只要同目录文件看起来是剧集，就返回整组，播放器的上一集/
    // 下一集与详情页选集才不会因为入口不同而消失。
    if (video.episodeCount <= 1 && !_isSeriesGroup(result)) return [video];
    // 正片排前、花絮排后；同类按自然顺序
    result.sort((a, b) {
      final aExtra = WebDavService.isExtraFile(a.title) ? 1 : 0;
      final bExtra = WebDavService.isExtraFile(b.title) ? 1 : 0;
      if (aExtra != bExtra) return aExtra - bExtra;
      return _naturalCompare(a.path, b.path);
    });
    return result.isEmpty ? [video] : result;
  }

  /// 一部电影的全部文件版本（4K / 1080p / REMUX 等）。
  ///
  /// 海报墙只展示一张卡；详情页通过这里提供版本切换。版本按分辨率与
  /// 文件大小排序，默认优先选最高画质。进度仍按 sourceId + path 分开，
  /// 不把一个版本的播放位置套到另一个版本上。
  List<ScannedVideo> versionsOf(ScannedVideo video) {
    final aggregate = resolveAggregated(video);
    if (aggregate.kind != MediaKind.movie) return [aggregate];
    final key = _seriesMergeKey(aggregate);
    final result = <ScannedVideo>[];
    final seen = <String>{};
    for (final entry in _videosBySource.entries) {
      if (!sourceEnabled(entry.key)) continue;
      for (final item in _aggregated(entry.key)) {
        if (item.kind != MediaKind.movie) continue;
        if (_seriesMergeKey(item) != key) continue;
        final parent = parentPathOf(item.path);
        final folderFiles = entry.value
            .where((candidate) => parentPathOf(candidate.path) == parent)
            .toList();
        if (folderFiles.isEmpty) continue;
        final clusters = _clusterMovieFiles(folderFiles);
        final cluster =
            clusters
                .where((files) => files.any((file) => file.path == item.path))
                .firstOrNull ??
            <ScannedVideo>[item];
        for (final file in cluster) {
          if (WebDavService.isExtraFile(file.title)) continue;
          if (!seen.add('${file.sourceId}|${file.path}')) continue;
          result.add(_movieVersionView(file, aggregate));
        }
      }
    }
    if (result.isEmpty) return [aggregate];
    result.sort((a, b) {
      final rank = _versionRank(b).compareTo(_versionRank(a));
      if (rank != 0) return rank;
      final size = b.sizeBytes.compareTo(a.sizeBytes);
      if (size != 0) return size;
      return _naturalCompare(a.path, b.path);
    });
    return result;
  }

  /// 版本切换按钮上的短标签：4K · HDR · 60fps / 1080p · HEVC。
  static String versionLabelOf(ScannedVideo video) {
    final text = '${video.title} ${video.path}'.toLowerCase();
    final tags = <String>[];
    if (text.contains('8k') || text.contains('4320p')) {
      tags.add('8K');
    } else if (text.contains('4k') || text.contains('2160p')) {
      tags.add('4K');
    } else if (text.contains('1440p')) {
      tags.add('1440p');
    } else if (text.contains('1080p')) {
      tags.add('1080p');
    } else if (text.contains('720p')) {
      tags.add('720p');
    } else if (text.contains('480p')) {
      tags.add('480p');
    }
    if (text.contains("director's cut") ||
        text.contains('directors.cut') ||
        text.contains('导演剪辑') ||
        text.contains('导演版')) {
      tags.add('导演剪辑');
    } else if (text.contains('extended') || text.contains('加长')) {
      tags.add('加长版');
    } else if (text.contains('unrated') || text.contains('未删减')) {
      tags.add('未删减');
    } else if (text.contains('imax')) {
      tags.add('IMAX');
    }
    if (text.contains('国粤双语')) {
      tags.add('国粤双语');
    } else if (text.contains('粤语')) {
      tags.add('粤语');
    } else if (text.contains('国语')) {
      tags.add('国语');
    }
    if (text.contains('dolby vision') ||
        text.contains('dovi') ||
        text.contains('杜比视界')) {
      tags.add('杜比视界');
    } else if (text.contains('hdr10+')) {
      tags.add('HDR10+');
    } else if (text.contains('hdr10') || text.contains('hdr')) {
      tags.add('HDR');
    }
    if (text.contains('remux')) tags.add('REMUX');
    if (text.contains('120fps') || text.contains('120帧')) {
      tags.add('120fps');
    } else if (text.contains('60fps') || text.contains('60帧')) {
      tags.add('60fps');
    }
    if (text.contains('x265') ||
        text.contains('h265') ||
        text.contains('hevc')) {
      tags.add('HEVC');
    }
    return tags.isEmpty ? _lastSegment(video.path) : tags.join(' · ');
  }

  /// 多版本卡片展示用的原始文件名（含扩展名）。
  /// 最近播放卡片上的紧凑版本徽标，只保留分辨率标签。
  static String versionBadgeOf(ScannedVideo video) {
    final label = versionLabelOf(video);
    final separator = label.indexOf(' · ');
    return separator < 0 ? label : label.substring(0, separator);
  }

  static ScannedVideo _movieVersionView(ScannedVideo file, ScannedVideo movie) {
    final officialTitle = officialTitleOf(movie) ?? '';
    return file.copyWith(
      title: officialTitle.isNotEmpty ? officialTitle : movie.title,
      kind: MediaKind.movie,
      episodeCount: 1,
      posterPath: movie.posterPath ?? file.posterPath,
      summary: movie.summary ?? file.summary,
      rating: movie.rating ?? file.rating,
      backdropPath: movie.backdropPath ?? file.backdropPath,
      genres: movie.genres.isEmpty ? file.genres : movie.genres,
      cast: movie.cast.isEmpty ? file.cast : movie.cast,
      releaseDate: movie.releaseDate ?? file.releaseDate,
      runtimeSec: movie.runtimeSec ?? file.runtimeSec,
      tmdbId: movie.tmdbId ?? file.tmdbId,
      tmdbTitle: movie.tmdbTitle ?? file.tmdbTitle,
    );
  }

  static int _versionRank(ScannedVideo video) {
    final text = '${video.title} ${video.path}'.toLowerCase();
    if (text.contains('8k') || text.contains('4320p')) return 4320;
    if (text.contains('4k') || text.contains('2160p')) return 2160;
    if (text.contains('1440p')) return 1440;
    if (text.contains('1080p')) return 1080;
    if (text.contains('720p')) return 720;
    if (text.contains('480p')) return 480;
    return 0;
  }

  /// 单集文件所属的聚合条目（按同一媒体源 + 同一文件夹查找）。
  ///
  /// [resolveAggregated] 只匹配聚合条目的代表文件；播放历史可能来自任意一集，
  /// 因此这里按文件夹反查，才能拿到正确的剧名、季号和集数。
  ScannedVideo aggregateOf(ScannedVideo video) {
    final videos = _videosBySource[video.sourceId];
    if (videos == null || videos.isEmpty) return video;
    final parent = parentPathOf(video.path);
    final sameFolder = _aggregated(video.sourceId)
        .where((item) => parentPathOf(item.path) == parent)
        .toList();
    if (sameFolder.length == 1) return sameFolder.single;
    final series = sameFolder
        .where((item) => item.kind != MediaKind.movie)
        .toList();
    if (series.length == 1) return series.single;
    return video;
  }

  /// 剧集卡片的集数徽标；电影或无法解析集数时返回 null。
  static String? episodeLabelOf(ScannedVideo video) {
    if (video.kind == MediaKind.movie) return null;
    final episode = episodeNumberOfVideo(video);
    if (episode == null) return null;
    final season = seasonOf(video);
    if (season > 1) return 'S${season}E$episode';
    final unit = video.kind == MediaKind.variety ? '期' : '集';
    return '第 $episode $unit';
  }

  /// 集名是否只是占位（第N话/第N集/Episode N/E{N}），这类不展示。
  static bool isPlaceholderEpisodeTitle(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return true;
    final pattern = RegExp(
      r'^(第\s*[0-9一二三四五六七八九十百]+\s*[话話集期回]'
      r'|episode\s*\d+'
      r'|e\d{1,3}'
      r'|第\s*\d+\s*[话話集])$',
      caseSensitive: false,
    );
    return pattern.hasMatch(text);
  }

  /// 单集展示名：优先「第 N 集 · 单集标题」，没有标题时只显示集号。
  static String episodeDisplayTitle(ScannedVideo video, {int? fallbackNumber}) {
    final number = episodeNumberOfVideo(video) ?? fallbackNumber ?? 1;
    final title = video.episodeTitle?.trim() ?? '';
    if (title.isNotEmpty && !isPlaceholderEpisodeTitle(title)) {
      return '第 $number 集 · $title';
    }
    return '第 $number 集';
  }

  /// 从单集标题中剥离集数标记，得到可展示的剧名。
  static String seriesTitleForDisplay(String title) {
    var text = title.trim();
    final patterns = [
      RegExp(r'\s*[sS]\d{1,2}[eE]\d{1,3}.*$'),
      RegExp(r'\s*第\s*\d{1,4}\s*[集话期].*$'),
      RegExp(
        r'(?:^|[.\s_-])[eE][pP]?\d{1,3}(?:$|[.\s_-]).*$',
        caseSensitive: false,
      ),
    ];
    for (final pattern in patterns) {
      final match = pattern.firstMatch(text);
      if (match != null && match.start > 0) {
        text = text.substring(0, match.start).trim();
      }
    }
    return text.replaceAll(RegExp(r'[.\s_-]+$'), '');
  }

  /// 自然排序：让 第2集 排在 第10集 前面。
  static int _naturalCompare(String a, String b) {
    final numbers = RegExp(r'\d+');
    final aParts = a.split(numbers);
    final bParts = b.split(numbers);
    final aNums = numbers.allMatches(a).map((m) => int.parse(m.group(0)!));
    final bNums = numbers.allMatches(b).map((m) => int.parse(m.group(0)!));
    final aIter = aNums.iterator;
    final bIter = bNums.iterator;
    final length = aParts.length.clamp(0, bParts.length);
    for (var i = 0; i < length; i++) {
      final compare = aParts[i].compareTo(bParts[i]);
      if (compare != 0) return compare;
      final aHas = aIter.moveNext();
      final bHas = bIter.moveNext();
      if (aHas && bHas) {
        final numCompare = aIter.current.compareTo(bIter.current);
        if (numCompare != 0) return numCompare;
      }
    }
    return a.compareTo(b);
  }

  /// 从文件名中解析单集编号，仅支持 S01E02 / E02 / 第02集 / 纯数字。
  static int? episodeNumberOf(String title) {
    final patterns = [
      RegExp(r'[sS]\d{1,2}[eE](\d{1,3})'),
      RegExp(
        r'(?:^|[.\s_-])e(?:p)?(\d{1,3})(?:$|[.\s_-])',
        caseSensitive: false,
      ),
      RegExp(r'第\s*(\d{1,4})\s*[集话期]'),
    ];
    // 综艺「第N期上/中/下」：每期按 上=1、中=2、下=3 顺延，与 TMDB 分集一致
    final part = RegExp(r'第\s*(\d{1,3})\s*期\s*([上中下])').firstMatch(title);
    if (part != null) {
      final base = int.tryParse(part.group(1)!);
      final sub = const {'上': 1, '中': 2, '下': 3}[part.group(2)];
      if (base != null && sub != null) return (base - 1) * 3 + sub;
    }
    for (final pattern in patterns) {
      final match = pattern.firstMatch(title);
      if (match?.group(1) case final number?) return int.tryParse(number);
    }
    // 结尾数字后允许带画质标记：01~4K、14_1080p。
    // 数字前必须紧跟分隔符或行首，避免把 H265 的 265 当集数。
    final plain = RegExp(
      r'(?:^|[.\s_~-])(\d{1,4})\s*[~\-_.]?\s*(4k|8k|1080p|720p|2160p|hdr10?)?\s*$',
      caseSensitive: false,
    ).firstMatch(title);
    return int.tryParse(plain?.group(1) ?? '');
  }

  /// 解析单集编号：优先清洗后的标题，失败回退原始文件名。
  ///
  /// 旧缓存的标题可能被旧版 cleanTitle 洗掉集数标记
  /// （Whirlwind.Girl.E01.mp4 → Whirlwind.Girl），原始文件名保底，
  /// 这样不重扫媒体源也能把集标题/剧照对回文件。
  static int? episodeNumberOfVideo(ScannedVideo video) =>
      episodeNumberOf(video.title) ?? episodeNumberOf(_lastSegment(video.path));

  bool get hasAnyContent =>
      _videosBySource.values.any((videos) => videos.isNotEmpty);

  /// 启动时恢复配置与凭据。
  Future<void> load() async {
    await _db.open();
    await _loadScrapeSettings();
    await _loadScanSettings();
    await _loadHiddenItems();
    await _migrateLegacyStorage();
    final sources = await _db.loadSources();
    if (sources.isEmpty) return;
    try {
      _sources
        ..clear()
        ..addAll(sources);
      for (final source in _sources) {
        if (!source.isLocal) {
          final password = await _store.readPassword(source.id);
          if (password != null) _passwords[source.id] = password;
        }
      }
      _videosBySource.addAll(await _db.loadVideos());
      notifyListeners();
      await _migrateKinds();
      await _migrateLegacyHiddenPaths();
    } catch (_) {
      // 配置损坏时宁可重新添加，也不让应用崩溃。
    }
  }

  /// 一次性把旧版安全存储的媒体源、扫描缓存迁移到 SQLite。
  Future<void> _migrateLegacyStorage() async {
    if (await _db.hasCompletedLegacyMigration()) return;
    try {
      final raw = await _store.readSources();
      final existing = await _db.loadSources();
      var allSaved = true;
      if (existing.isEmpty && raw != null && raw.isNotEmpty) {
        final sources = (jsonDecode(raw) as List<Object?>)
            .map((item) => MediaSource.fromJson(item! as Map<String, Object?>))
            .toList();
        await _db.saveSources(sources);
        for (final source in sources) {
          final videosRaw = await _store.read('framelet.videos.${source.id}');
          if (videosRaw == null || videosRaw.isEmpty) continue;
          try {
            final videos = (jsonDecode(videosRaw) as List<Object?>)
                .map(
                  (item) =>
                      ScannedVideo.fromJson(item! as Map<String, Object?>),
                )
                .toList();
            await _db.saveVideos(source.id, videos);
          } catch (_) {
            // 单源缓存损坏时跳过，保留可恢复的源配置。
            allSaved = false;
          }
        }
      }
      if (!allSaved) return;
      await _db.markLegacyMigrationCompleted();
      // 仅在成功落库后清理旧副本；密码与其它敏感设置仍留在安全存储。
      for (final source in await _db.loadSources()) {
        await _store.delete('framelet.videos.${source.id}');
      }
      await _store.delete('framelet.sources');
    } catch (_) {
      // 迁移失败不阻塞启动，下次启动继续尝试。
    }
  }

  /// 旧版本扫描把带集数标记的剧集误判为电影，这里按文件名自动修正并回写。
  Future<void> _migrateKinds() async {
    var anyChanged = false;
    for (final entry in _videosBySource.entries) {
      final videos = entry.value;
      var changed = false;
      for (var i = 0; i < videos.length; i++) {
        final video = videos[i];
        var kind = video.kind;
        if (video.kind == MediaKind.movie &&
            WebDavService.looksLikeEpisode(video.title)) {
          kind = MediaKind.series;
        }
        kind = kindForGenres(kind, video.genres);
        if (kind != video.kind) {
          videos[i] = video.copyWith(kind: kind);
          changed = true;
        }
      }
      if (changed) {
        anyChanged = true;
        await _persistVideos(entry.key);
      }
    }
    if (anyChanged) notifyListeners();
  }

  /// 读取刮削设置并注入到刮削服务。
  /// 扫描完成后自动刮削新内容（默认开启）。
  bool autoScrapeAfterScan = true;

  /// 定时增量扫描间隔；null 表示关闭。
  Duration? autoScanInterval = const Duration(minutes: 30);

  /// 最近一次定时扫描的开始时间，设置页用来显示状态。
  DateTime? lastAutoScanAt;

  Timer? _autoScanTimer;
  bool _autoScanInFlight = false;
  bool _scanInFlight = false;

  static const autoScanOptions = <int>[0, 15, 30, 60, 180, 360, 720];

  Future<void> _loadScanSettings() async {
    try {
      final raw = await _store.read('framelet.scan.intervalMinutes');
      if (raw == null) return;
      final minutes = int.tryParse(raw) ?? 0;
      autoScanInterval = minutes <= 0 ? null : Duration(minutes: minutes);
    } catch (_) {
      // 读取失败沿用默认值
    }
  }

  /// 启动定时增量扫描。由 main 在启动时调用，测试不会自动启动。
  void startAutoScan() {
    _autoScanTimer?.cancel();
    _autoScanTimer = null;
    _scheduleNextAutoScan();
  }

  /// 固定延迟调度：上一轮（扫描 + 刮削）结束后再开始计时，
  /// 因此不会出现「半小时没刮完又叠一轮」的情况。
  void _scheduleNextAutoScan() {
    _autoScanTimer?.cancel();
    _autoScanTimer = null;
    final interval = autoScanInterval;
    if (interval == null || interval <= Duration.zero) return;
    _autoScanTimer = Timer(interval, () async {
      await _runScheduledScan();
      _scheduleNextAutoScan();
    });
  }

  /// 关闭定时扫描（退出或测试清理时使用）。
  void stopAutoScan() {
    _autoScanTimer?.cancel();
    _autoScanTimer = null;
  }

  Future<void> setAutoScanInterval(Duration? interval) async {
    autoScanInterval = interval;
    await _store.write(
      'framelet.scan.intervalMinutes',
      '${interval?.inMinutes ?? 0}',
    );
    startAutoScan();
    notifyListeners();
  }

  /// 定时触发的增量扫描：已在扫描或刮削时跳过，避免任务叠加。
  Future<void> _runScheduledScan() async {
    if (_autoScanInFlight) return;
    if (_scanInFlight || scanStatus == ScanStatus.scanning || scraping) return;
    if (_sources.isEmpty) return;
    _autoScanInFlight = true;
    lastAutoScanAt = DateTime.now();
    notifyListeners();
    try {
      await syncAll();
    } finally {
      _autoScanInFlight = false;
    }
  }

  Future<void> _loadScrapeSettings() async {
    // 内置 Key 不依赖安全存储：先把默认值放好。macOS 未配置
    // Keychain Sharing、Android Keystore 异常都会让 _store.read 抛错，
    // 旧逻辑会因此跳过赋值，刮削便误报「未配置 TMDB API Key」。
    ScraperService.tmdbApiKey = ScraperService.builtinTmdbApiKey;

    String? proxy;
    String? tmdb;
    try {
      proxy = await _store.read('framelet.scrape.proxy');
    } catch (error) {
      debugPrint('读取刮削代理设置失败，按未配置处理：$error');
    }
    try {
      tmdb = await _store.read('framelet.scrape.tmdbkey');
    } catch (error) {
      debugPrint('读取 TMDB Key 失败，使用内置 Key：$error');
    }
    scrapeProxy = proxy;
    tmdbKey = tmdb;
    ScraperService.proxyAddress = (proxy ?? '').trim().isEmpty
        ? null
        : proxy!.trim();
    ScraperService.tmdbApiKey = (tmdb ?? '').trim().isEmpty
        ? ScraperService.builtinTmdbApiKey
        : tmdb!.trim();

    try {
      danmakuBaseUrl = await _readDanmakuBaseUrl();
      danmakuDandanplayEnabled =
          (await _store.read('framelet.danmaku.dandanplay.enabled')) != '0';
      danmakuCustomEnabled =
          (await _store.read('framelet.danmaku.custom.enabled')) != '0';
      danmakuBilibiliEnabled =
          (await _store.read('framelet.danmaku.bilibili.enabled')) != '0';
      await _cleanupLegacyDanmakuSettings();
      final auto = await _store.read('framelet.scrape.auto');
      // 未设置过时默认开启
      autoScrapeAfterScan = auto == null ? true : auto == '1';
      UpdateService.proxyAddress = scrapeProxy;
      DanmakuService.dandanplayEnabled = danmakuDandanplayEnabled;
      DanmakuService.customEnabled = danmakuCustomEnabled;
      DanmakuService.bilibiliEnabled = danmakuBilibiliEnabled;
      DanmakuService.baseUrl = danmakuBaseUrl;
      DanmakuService.proxyAddress = ScraperService.proxyAddress;
      SkipMarksService.proxyAddress = ScraperService.proxyAddress;
    } catch (error) {
      debugPrint('读取弹幕/刮削开关失败，沿用默认值：$error');
    }
  }

  /// 保存刮削设置。留空表示清除该项。
  Future<void> setAutoScrapeAfterScan(bool value) async {
    autoScrapeAfterScan = value;
    await _store.write('framelet.scrape.auto', value ? '1' : '0');
    notifyListeners();
  }

  Future<void> saveScrapeSettings({String? proxy, String? tmdbKey}) async {
    if (proxy != null) {
      scrapeProxy = proxy.trim();
      try {
        await _store.write('framelet.scrape.proxy', scrapeProxy!);
      } catch (error) {
        // 写入失败不应影响本次运行，否则设置页看起来保存成功但实际未生效。
        debugPrint('保存代理设置失败，仅本次运行生效：$error');
      }
    }
    if (tmdbKey != null) {
      this.tmdbKey = tmdbKey.trim();
      try {
        await _store.write('framelet.scrape.tmdbkey', this.tmdbKey!);
      } catch (error) {
        debugPrint('保存 TMDB Key 失败，仅本次运行生效：$error');
      }
    }
    ScraperService.proxyAddress = (scrapeProxy ?? '').trim().isEmpty
        ? null
        : scrapeProxy!.trim();
    ScraperService.tmdbApiKey = (this.tmdbKey ?? '').trim().isEmpty
        ? ScraperService.builtinTmdbApiKey
        : this.tmdbKey!.trim();
    ScraperService.resetNetworkSettings();
    UpdateService.proxyAddress = scrapeProxy;
    DanmakuService.proxyAddress = ScraperService.proxyAddress;
    SkipMarksService.proxyAddress = ScraperService.proxyAddress;
    notifyListeners();
  }

  /// 读取弹幕服务地址。空值或旧版 DanDanPlay 配置都回退到内置服务。
  Future<String> _readDanmakuBaseUrl() async {
    final provider = (await _store.read('framelet.danmaku.provider'))?.trim();
    final saved = (await _store.read('framelet.danmaku.baseUrl'))?.trim() ?? '';
    if (saved.isEmpty) return DanmakuService.builtinBaseUrl;
    if (provider == 'dandanplay') return DanmakuService.builtinBaseUrl;
    // 0.1.34 及更早版本会在 DanDanPlay 模式下把官方地址写进 baseUrl。
    if (saved == 'https://api.dandanplay.net') {
      return DanmakuService.builtinBaseUrl;
    }
    // 内置地址换过端口（443 → 8843）：同主机同路径的旧地址视为内置，
    // 直接改用当前内置地址，避免老配置把请求打到打不通的端口。
    final builtin = Uri.tryParse(DanmakuService.builtinBaseUrl);
    final parsed = Uri.tryParse(saved);
    if (builtin != null &&
        parsed != null &&
        parsed.host == builtin.host &&
        parsed.path == builtin.path) {
      return DanmakuService.builtinBaseUrl;
    }
    return saved;
  }

  /// 清掉 0.1.34 及以前的 DanDanPlay 直连配置，避免旧的官方地址继续生效。
  Future<void> _cleanupLegacyDanmakuSettings() async {
    for (final key in const [
      'framelet.danmaku.provider',
      'framelet.danmaku.appId',
      'framelet.danmaku.appSecret',
      'framelet.dandanplay.appId',
      'framelet.dandanplay.appSecret',
    ]) {
      await _store.delete(key);
    }
  }

  /// 保存弹幕设置。留空表示恢复内置服务。
  Future<void> saveDanmakuSettings({required String baseUrl}) async {
    final custom = baseUrl.trim();
    danmakuBaseUrl = custom.isEmpty ? DanmakuService.builtinBaseUrl : custom;
    await _store.write('framelet.danmaku.baseUrl', custom);
    await _cleanupLegacyDanmakuSettings();
    DanmakuService.dandanplayEnabled = danmakuDandanplayEnabled;
    DanmakuService.customEnabled = danmakuCustomEnabled;
    DanmakuService.bilibiliEnabled = danmakuBilibiliEnabled;
    DanmakuService.baseUrl = danmakuBaseUrl;
    DanmakuService.proxyAddress = ScraperService.proxyAddress;
    DanmakuService.clearCache();
    SkipMarksService.proxyAddress = ScraperService.proxyAddress;
    notifyListeners();
  }

  Future<void> setDanmakuDandanplayEnabled(bool value) async {
    danmakuDandanplayEnabled = value;
    await _store.write(
      'framelet.danmaku.dandanplay.enabled',
      value ? '1' : '0',
    );
    DanmakuService.dandanplayEnabled = value;
    DanmakuService.clearCache();
    notifyListeners();
  }

  Future<void> setDanmakuCustomEnabled(bool value) async {
    danmakuCustomEnabled = value;
    await _store.write('framelet.danmaku.custom.enabled', value ? '1' : '0');
    DanmakuService.customEnabled = value;
    DanmakuService.clearCache();
    notifyListeners();
  }

  Future<void> setDanmakuBilibiliEnabled(bool value) async {
    danmakuBilibiliEnabled = value;
    await _store.write(
      'framelet.danmaku.bilibili.enabled',
      value ? '1' : '0',
    );
    DanmakuService.bilibiliEnabled = value;
    DanmakuService.clearCache();
    notifyListeners();
  }

  /// 清除所有已下载的刮削图片，并清空数据库里的图片路径。
  /// TMDB 匹配结果、简介、评分等元数据保留，下次刮削会重新下载图片。
  Future<({int files, int bytes})> clearImageCache() async {
    final stats = ScraperService.clearImageCache();
    for (final entry in _videosBySource.entries) {
      final videos = entry.value;
      var changed = false;
      for (var i = 0; i < videos.length; i++) {
        final video = videos[i];
        if (video.posterPath == null &&
            video.backdropPath == null &&
            video.stillPath == null) {
          continue;
        }
        videos[i] = video.withoutImages();
        changed = true;
      }
      if (changed) await _persistVideos(entry.key);
    }
    notifyListeners();
    return stats;
  }

  Future<void> _persistSources() async {
    await _db.saveSources(_sources);
  }

  Future<void> _persistVideos(String sourceId) async {
    final videos = _videosBySource[sourceId];
    if (videos == null || videos.isEmpty) {
      await _db.saveVideos(sourceId, const []);
      return;
    }
    await _db.saveVideos(sourceId, videos);
  }

  /// 新增或更新媒体源。password 为空表示沿用已保存的密码。
  Future<void> addOrUpdateSource(MediaSource source, {String? password}) async {
    final index = _sources.indexWhere((item) => item.id == source.id);
    if (index >= 0) {
      _sources[index] = source;
    } else {
      _sources.add(source);
    }
    JellyfinService.clearSession(source.id);
    if (password != null && password.isNotEmpty) {
      _passwords[source.id] = password;
      await _store.writePassword(source.id, password);
    }
    if (source.isLocal) {
      _passwords.remove(source.id);
      await _store.deletePassword(source.id);
    }
    await _persistSources();
    notifyListeners();
  }

  Future<void> deleteSource(String id) async {
    JellyfinService.clearSession(id);
    _sources.removeWhere((source) => source.id == id);
    _videosBySource.remove(id);
    _sourceErrors.remove(id);
    _passwords.remove(id);
    _resetScrapeProgress();
    await _store.deletePassword(id);
    await _db.deleteSourceData(id);
    notifyListeners();
  }

  /// 同步或删除媒体源后清掉上一轮刮削统计，避免「未匹配 N」残留。
  void _resetScrapeProgress() {
    if (scraping) return;
    scrapeDone = 0;
    scrapeMatched = 0;
    scrapeTotal = 0;
    scrapeProgress = '';
  }

  /// 连接测试。返回 null 表示成功，否则为可读错误信息。
  Future<String?> testConnection(MediaSource source, String password) async {
    try {
      if (source.isLocal) {
        await LocalMediaService.testConnection(source);
      } else if (source.isSmb) {
        await SmbService.testConnection(source, password);
      } else if (source.isJellyfin) {
        await JellyfinService.testConnection(source, password);
      } else {
        await WebDavService.testConnection(source, password);
      }
      return null;
    } on JellyfinException catch (error) {
      return error.message;
    } on StateError catch (error) {
      // WebDavService 抛出的是已经写好人话的诊断文案，原样透传
      return error.message;
    } catch (error) {
      return describeError(error);
    }
  }

  /// WebDAV 上重命名文件/文件夹后，同步本地媒体库里的路径。
  ///
  /// 不重新扫描：文件内容没变，只改路径能保留海报、简介与刮削结果；
  /// 文件夹改名时同时更新其下所有视频（按路径前缀）。
  Future<int> applyRemoteRename({
    required String sourceId,
    required String oldPath,
    required String newPath,
    required bool isDir,
  }) async {
    final videos = _videosBySource[sourceId];
    if (videos == null) return 0;
    final oldClean = _cleanRemotePath(oldPath);
    final newClean = _cleanRemotePath(newPath);
    var changed = 0;
    for (var i = 0; i < videos.length; i++) {
      final current = _cleanRemotePath(videos[i].path);
      String? next;
      if (isDir) {
        if (current == oldClean) {
          next = newClean;
        } else if (current.startsWith('$oldClean/')) {
          next = '$newClean${current.substring(oldClean.length)}';
        }
      } else if (current == oldClean) {
        next = newClean;
      }
      if (next == null || next == videos[i].path) continue;
      videos[i] = videos[i].copyWith(path: next);
      changed++;
    }
    if (changed == 0) return 0;
    await _persistVideos(sourceId);
    notifyListeners();
    return changed;
  }

  /// WebDAV 上删除文件/文件夹后，同步移除本地媒体库里的条目。
  Future<int> applyRemoteDelete({
    required String sourceId,
    required String path,
    required bool isDir,
  }) async {
    final videos = _videosBySource[sourceId];
    if (videos == null) return 0;
    final clean = _cleanRemotePath(path);
    final before = videos.length;
    videos.removeWhere((video) {
      final current = _cleanRemotePath(video.path);
      return isDir
          ? current == clean || current.startsWith('$clean/')
          : current == clean;
    });
    final removed = before - videos.length;
    if (removed == 0) return 0;
    await _persistVideos(sourceId);
    notifyListeners();
    return removed;
  }

  static String _cleanRemotePath(String path) {
    var value = path.trim();
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  /// 全量扫描一个媒体源。完成后视频按分类就位。
  ///
  /// 全局互斥：手动同步、定时扫描、单源扫描同一时间只允许一个，
  /// 避免两轮扫描同时改写媒体库。
  Future<void> scan(String sourceId) async {
    if (_scanInFlight) return;
    _scanInFlight = true;
    try {
      await _scanSource(sourceId);
    } finally {
      _scanInFlight = false;
    }
  }

  Future<void> _scanSource(String sourceId) async {
    final source = sourceById(sourceId);
    final password = _passwords[sourceId];
    if (source == null) return;
    if (source.requiresPassword && password == null) {
      _sourceErrors[sourceId] = '未保存密码，请编辑媒体源后重新输入';
      scanStatus = ScanStatus.failed;
      notifyListeners();
      return;
    }
    if (source.isSmb) {
      try {
        await SmbService.ensureAccessible(source, password ?? '');
      } catch (error) {
        _sourceErrors[sourceId] = describeError(error);
        scanStatus = ScanStatus.failed;
        scanProgress = '';
        notifyListeners();
        return;
      }
    }

    scanStatus = ScanStatus.scanning;
    scanProgress = '正在连接 ${source.name}…';
    _sourceErrors.remove(sourceId);
    notifyListeners();

    try {
      final startedAt = DateTime.now();
      void progress(String message) {
        scanProgress = message;
        notifyListeners();
      }

      final result = source.isFileSystem
          ? await LocalMediaService.scan(source, onProgress: progress)
          : source.isJellyfin
          ? await JellyfinService.scan(
              source,
              password ?? '',
              onProgress: progress,
            )
          : await WebDavService.scan(source, password!, onProgress: progress);
      final videos = _collapseDiscStructures(source, result.videos);
      // 增量扫描：大小和修改时间都没变的文件直接复用上次的条目，
      // 海报、简介、剧照、集数等刮削结果原封不动；只有新增/变化的文件
      // 才需要重新计算和写库。
      final previous = _videosBySource[sourceId] ?? const <ScannedVideo>[];
      final previousByPath = {for (final video in previous) video.path: video};
      var added = 0;
      var updated = 0;
      for (var i = 0; i < videos.length; i++) {
        final fresh = videos[i];
        final old = previousByPath[fresh.path];
        if (old == null) {
          added++;
          continue;
        }
        if (_sameEntry(old, fresh)) {
          videos[i] = old;
          continue;
        }
        updated++;
        if (old.tmdbId == null && old.posterPath == null) continue;
        videos[i] = fresh.copyWith(
          kind: kindForGenres(fresh.kind, old.genres),
          posterPath: old.posterPath,
          backdropPath: old.backdropPath,
          summary: old.summary,
          rating: old.rating,
          tmdbId: old.tmdbId,
          tmdbTitle: old.tmdbTitle,
          genres: old.genres,
          cast: old.cast,
          releaseDate: old.releaseDate,
          runtimeSec: old.runtimeSec,
          stillPath: old.stillPath,
          episodeTitle: old.episodeTitle,
        );
      }
      final currentPaths = {for (final video in videos) video.path};
      var removed = 0;
      for (final video in previous) {
        if (!currentPaths.contains(video.path)) removed++;
      }
      final fileStructureUnchanged = added == 0 && updated == 0 && removed == 0;
      _videosBySource[sourceId] = videos;
      final now = DateTime.now();
      final index = _sources.indexWhere((item) => item.id == sourceId);
      if (index >= 0) {
        _sources[index] = _sources[index].copyWith(
          connected: true,
          lastSync:
              '${now.hour.toString().padLeft(2, '0')}:'
              '${now.minute.toString().padLeft(2, '0')}',
        );
      }
      scanStatus = ScanStatus.done;
      final notes = <String>[if (result.truncated) '已达文件数量上限'];
      final elapsed = DateTime.now().difference(startedAt);
      final elapsedText = elapsed.inMilliseconds < 1000
          ? '${elapsed.inMilliseconds} 毫秒'
          : '${(elapsed.inMilliseconds / 1000).toStringAsFixed(1)} 秒';
      final changeText = fileStructureUnchanged
          ? '，无文件变化'
          : '，新增 $added / 更新 $updated / 移除 $removed';
      scanProgress =
          '扫描完成，共发现 ${videos.length} 个视频'
          '$changeText，耗时 $elapsedText'
          '${notes.isEmpty ? '' : '（${notes.join('，')}）'}';
      await _persistSources();
      if (!fileStructureUnchanged) await _persistVideos(sourceId);
      _resetScrapeProgress();
      // 扫描完成后自动刮削：只补没刮过的条目（已有海报的自动跳过）
      if (autoScrapeAfterScan &&
          !scraping &&
          (unscrapedItems().isNotEmpty || _hasDirtyScrapeJobs())) {
        unawaited(scrapeAll());
      }
    } catch (error) {
      _sourceErrors[sourceId] = describeError(error);
      final index = _sources.indexWhere((item) => item.id == sourceId);
      if (index >= 0) {
        _sources[index] = _sources[index].copyWith(connected: false);
      }
      scanStatus = ScanStatus.failed;
      scanProgress = '';
      await _persistSources();
    }
    notifyListeners();
  }

  /// 同一路径的两次扫描结果是否完全等价：文件没变，派生信息也没变。
  static bool _sameEntry(ScannedVideo a, ScannedVideo b) {
    if (a.title != b.title || a.kind != b.kind) return false;
    if (a.sizeBytes != b.sizeBytes) return false;
    final aModified = a.modified;
    final bModified = b.modified;
    if (aModified == null || bModified == null) {
      return aModified == bModified;
    }
    return aModified.millisecondsSinceEpoch == bModified.millisecondsSinceEpoch;
  }

  /// 蓝光原盘：`片名/BDMV/STREAM/*.m2ts`。
  ///
  /// 同一个 BDMV 只保留体积最大的主片，并改用片名目录命名：
  /// 否则 STREAM 里几十个片段会被当成几十集，刮削还会拿「STREAM」
  /// 当剧名去搜，永远匹配不到。菜单、花絮、重复片段不进入媒体库。
  static List<ScannedVideo> _collapseDiscStructures(
    MediaSource source,
    List<ScannedVideo> videos,
  ) {
    final groups = <String, List<ScannedVideo>>{};
    for (final video in videos) {
      final root = _discRootOf(video.path);
      if (root == null) continue;
      groups.putIfAbsent(root, () => []).add(video);
    }
    if (groups.isEmpty) return videos;

    final sourceFolder = _lastSegment(
      source.address.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), ''),
    );
    final replacement = <String, ScannedVideo>{};
    final discOfPath = <String, String>{};
    for (final entry in groups.entries) {
      final main = entry.value.reduce(
        (a, b) => b.sizeBytes > a.sizeBytes ? b : a,
      );
      final folder = _lastSegment(entry.key);
      final cleaned = WebDavService.cleanTitle(
        folder.isEmpty ? sourceFolder : folder,
      );
      replacement[entry.key] = ScannedVideo(
        sourceId: main.sourceId,
        path: main.path,
        title: cleaned.isEmpty ? main.title : cleaned,
        kind: main.kind,
        sizeBytes: main.sizeBytes,
        modified: main.modified,
      );
      for (final video in entry.value) {
        discOfPath[video.path] = entry.key;
      }
    }

    final emitted = <String>{};
    final result = <ScannedVideo>[];
    for (final video in videos) {
      final disc = discOfPath[video.path];
      if (disc == null) {
        result.add(video);
        continue;
      }
      if (!emitted.add(disc)) continue;
      result.add(replacement[disc]!);
    }
    return result;
  }

  /// 返回蓝光原盘根目录（`.../片名`）；普通文件返回 null。
  static String? _discRootOf(String path) {
    final segments = path.split('/');
    for (var i = segments.length - 2; i >= 0; i--) {
      if (segments[i].toLowerCase() != 'bdmv') continue;
      return segments.sublist(0, i).join('/');
    }
    return null;
  }

  /// 刮削过程文件日志：进程崩溃时也能看到死前最后一步。
  static void _scrapeLog(String message) {
    try {
      File('${Directory.systemTemp.path}/framelet_scrape.log')
          .writeAsStringSync(
            '${DateTime.now().toIso8601String().substring(11, 19)} $message\n',
            mode: FileMode.append,
            flush: true,
          );
    } catch (_) {}
  }

  /// 批量刮削：为所有条目匹配海报、简介与评分。
  ///
  /// 默认跳过已有海报的条目；force 为 true 时重新匹配并覆盖。
  Future<void> scrapeAll({bool force = false}) async {
    if (scraping) return;
    // 注入刮削日志回调：图片下载等失败必须显性化，否则无从排查
    ScraperService.onLog = _scrapeLog;
    // 后台预热直连 IP 与取图线路，避免第一张图卡在测速上
    unawaited(ScraperService.warmUp());
    scraping = true;
    scrapeDone = 0;
    scrapeMatched = 0;
    scrapeTotal = 0;
    scrapeProgress = '准备刮削…';
    notifyListeners();

    try {
      final jobs = _scrapeJobsOf(_videosBySource);
      if (!force) {
        // 未完成的条目优先。旧实现严格按媒体源顺序排队：前面有 500+
        // 条已刮削的条目时，应用中途退出会让后面的新内容一直轮不到。
        // 已完成条目只用于补 tmdbTitle，放到队列末尾即可。
        jobs.sort((a, b) {
          final aComplete = _scrapeJobComplete(a);
          final bComplete = _scrapeJobComplete(b);
          if (aComplete != bComplete) return aComplete ? 1 : -1;
          final aTime = a.representative.modified?.millisecondsSinceEpoch ?? 0;
          final bTime = b.representative.modified?.millisecondsSinceEpoch ?? 0;
          return bTime.compareTo(aTime);
        });
      }

      // 进度按「条目数」统计而非任务数：一个 40 集的剧是 1 个任务
      // 却是 40 个条目，任务进度会与「待匹配」统计严重对不上
      scrapeTotal = jobs.fold(0, (sum, job) => sum + job.group.length);
      if (scrapeTotal == 0) {
        scrapeProgress = '媒体库还是空的，先同步媒体源';
        return;
      }

      _scrapeLog('共 $scrapeTotal 个任务开始');
      final networkFailedJobs =
          <({ScannedVideo representative, List<ScannedVideo> group})>[];
      // 任务并发：每个任务的大部分时间在等网络（搜索/详情/图片），
      // 串行时 API 间隔和图片往返会互相空等；3 路并发既能把空等叠起来，
      // 又不会把 TMDB 打到限流（API 仍有全局间隔）。
      await _forEachLimited(jobs, _scrapeJobConcurrency, (job) async {
        final complete = _scrapeJobComplete(job);
        if (!force && complete) {
          final episodes = job.group.length;
          scrapeDone += episodes;
          scrapeMatched += episodes;
          scrapeProgress = '已刮削 $scrapeDone / $scrapeTotal 个条目（跳过已有海报）';
          // 早期版本刮削没落 tmdbTitle（海报下显示的是目录名）：
          // 对这类条目按既有 tmdbId 补拉一次详情，把官方名写回库。
          // 只在缺名时触发，补齐后不再产生请求。
          await _backfillTmdbTitle(job);
          // 不逐条 notify：几百个已刮条目会在一帧内触发几百次全界面重建
          return;
        }

        final matched = await _processScrapeJob(job);
        if (!matched && ScraperService.tmdbCoolingDown) {
          // 接口处于离线冷却（网络原因）才进重试队列；
          // 真正「搜不到结果」的留给手动匹配。
          networkFailedJobs.add(job);
        }
      });

      // 网络原因失败的任务：等离线冷却结束自动重试一轮（仅一轮，
      // 避免死循环）。
      if (networkFailedJobs.isNotEmpty) {
        scrapeProgress =
            '${networkFailedJobs.length} 个任务因网络失败，'
            '等线路恢复或限流解除后自动重试…';
        notifyListeners();
        var waited = 0;
        while (ScraperService.tmdbCoolingDown && waited < 120) {
          await Future.delayed(const Duration(seconds: 2));
          waited += 2;
        }
        if (!ScraperService.tmdbCoolingDown) {
          scrapeProgress = '线路恢复，自动重试 ${networkFailedJobs.length} 个任务…';
          notifyListeners();
          await _forEachLimited(networkFailedJobs, _scrapeJobConcurrency, (
            job,
          ) async {
            // 首轮已计入进度，重试前先扣回，避免重复计数
            scrapeDone -= job.group.length;
            await _processScrapeJob(job);
          });
        }
      }

      final unmatched = scrapeTotal - scrapeMatched;
      scrapeProgress = unmatched <= 0
          ? '刮削完成，共匹配 $scrapeMatched 个条目'
          : '刮削完成：已匹配 $scrapeMatched / $scrapeTotal，'
                '$unmatched 个未匹配（可在下方手动匹配，或先检测刮削线路）';
    } finally {
      scraping = false;
      notifyListeners();
    }
  }

  /// 早期版本刮削只落海报没落 tmdbTitle：对已刮但缺官方名的条目，
  /// 按既有 tmdbId 补拉一次详情把名字写回库。每条至多一次轻量请求，
  /// 补齐后不再触发。
  Future<void> _backfillTmdbTitle(
    ({ScannedVideo representative, List<ScannedVideo> group}) job,
  ) async {
    final id = job.representative.tmdbId;
    if (id == null) return;
    if ((job.representative.tmdbTitle ?? '').trim().isNotEmpty) return;
    final details = await ScraperService.fetchTmdbDetails(
      mediaType: job.representative.kind == MediaKind.movie ? 'movie' : 'tv',
      id: id,
    );
    final name = details?.name.trim() ?? '';
    if (name.isEmpty) return;
    for (final member in job.group) {
      _updateVideo(
        member.sourceId,
        member.path,
        (video) => video.copyWith(tmdbTitle: name),
      );
    }
    await _persistVideos(job.representative.sourceId);
    notifyListeners();
  }

  /// 已匹配海报的任务是否可以直接跳过。
  ///
  /// 与 scrapeAll 的跳过条件保持一致，排序和主循环各调用一次，
  /// 避免「排序认为完成、实际处理又重刮」的分叉。
  bool _scrapeJobComplete(
    ({ScannedVideo representative, List<ScannedVideo> group}) job,
  ) {
    final target = job.group.firstWhere(
      (video) => video.posterPath != null,
      orElse: () => job.representative,
    );
    // 官方名是「第 N 集」说明上次匹配到的是某一集而不是整部剧：
    // 判为未完成，重新走一遍匹配把脏数据纠正回来。
    if (isEpisodeLikeTitle(job.representative.tmdbTitle)) return false;
    // 文件名只剩语言/字幕标签（「4K.英语中字.mkv」→「英语」）时，
    // 历史版本会拿标签当片名搜索，把整部片匹配到《萌之英语单词》这类
    // 无关长片。若现有 TMDB 名与目录名对不上，判为脏数据重刮一次；
    // 匹配纠正后官方名与目录名相符，不再重复触发。
    final junkNamed = job.group.any(
      (video) => ScraperService.isSubtitleOrAudioLabel(video.title),
    );
    if (junkNamed &&
        !isPlausibleTmdbMatch(
          name: job.representative.tmdbTitle ?? '',
          sourceNames: _sourceNamesOf(job),
        )) {
      return false;
    }
    // 有海报且已有 TMDB ID 就跳过，避免每轮全量重拉。
    // 缺剧照的场景由「补齐剧照」显式处理，不阻塞常规同步。
    return target.posterPath != null && target.tmdbId != null;
  }

  /// 显式补齐已匹配条目缺失的背景图与单集剧照。
  ///
  /// 只处理「有海报 + 有 TMDB ID」的条目，不重新搜索、不覆盖已有图片；
  /// 适合常规同步已跳过、但用户希望把详情图补全的场景。
  Future<void> backfillMissingMedia() async {
    if (scraping) return;
    ScraperService.onLog = _scrapeLog;
    unawaited(ScraperService.warmUp());
    scraping = true;
    scrapeDone = 0;
    scrapeMatched = 0;
    scrapeTotal = 0;
    scrapeProgress = '准备补齐剧照…';
    notifyListeners();

    try {
      final jobs = _scrapeJobsOf(_videosBySource)
          .where((job) {
            final target = job.group.firstWhere(
              (video) => video.posterPath != null,
              orElse: () => job.representative,
            );
            return target.posterPath != null && target.tmdbId != null;
          })
          // 只给剧集补剧照：多版本电影的任务组也可能有多个文件
          .where((job) => job.representative.kind != MediaKind.movie)
          .toList();
      scrapeTotal = jobs.fold(0, (sum, job) => sum + job.group.length);
      if (scrapeTotal == 0) {
        scrapeProgress = '没有需要补齐的剧照';
        return;
      }

      for (final job in jobs) {
        final tvId = job.representative.tmdbId;
        if (tvId == null) continue;
        final seasonNumber = seasonOf(job.representative);
        _scrapeLog('补齐剧照：${job.representative.title} S$seasonNumber');
        final episodes = await ScraperService.fetchEpisodeStills(
          tvId: tvId,
          seasonNumber: seasonNumber,
        );
        var downloaded = 0;
        final stillEntries = episodes.entries
            .where((entry) => entry.value.stillUrl != null)
            .toList();
        await _forEachLimited(stillEntries, 4, (entry) async {
          final target = job.group
              .where((video) => episodeNumberOfVideo(video) == entry.key)
              .where((video) => video.stillPath == null)
              .toList();
          if (target.isEmpty) return;
          final path = await ScraperService.downloadPoster(
            entry.value.stillUrl!,
            cacheKey: 'still_${tvId}_s${seasonNumber}e${entry.key}',
          );
          if (path == null) return;
          for (final member in target) {
            _updateVideo(
              member.sourceId,
              member.path,
              (video) => video.copyWith(
                stillPath: path,
                episodeTitle: entry.value.title,
              ),
            );
          }
          downloaded++;
        });
        if (downloaded > 0) await _persistVideos(job.representative.sourceId);
        scrapeDone += job.group.length;
        scrapeProgress =
            '已补齐 $scrapeDone / $scrapeTotal 个条目（本次 $downloaded 张剧照）';
        notifyListeners();
      }
      scrapeProgress = '剧照补齐完成，共 $scrapeDone 个条目';
    } finally {
      scraping = false;
      notifyListeners();
    }
  }

  /// 从目录名与文件名收集可用于校验 TMDB 条目的原始片名。
  ///
  /// 刻意不使用 `representative.title`：它可能已经是上次刮削落库的
  /// tmdbTitle，而这次校验要查的正是「那个官方名到底对不对」。
  static List<String> _sourceNamesOf(
    ({ScannedVideo representative, List<ScannedVideo> group}) job,
  ) {
    final names = <String>[];
    final seen = <String>{};

    void add(String? raw) {
      final text = (raw ?? '').trim();
      if (text.length < 2 || seen.contains(text)) return;
      if (_isSeasonFolder(text) || _isGenericFolder(text)) return;
      // 「英语」「国语中字」这类语言/字幕标签不是片名，不能当匹配依据：
      // 否则「英语」会被判成《萌之英语单词》的合理匹配。
      if (ScraperService.isSubtitleOrAudioLabel(text)) return;
      if (RegExp(r'^[\d\s._-]+$').hasMatch(text)) return;
      seen.add(text);
      names.add(text);
    }

    // 剧名目录优先：「一人之下/第 4 季 - 1080p…/The OutCast S04E01…」
    // 里的「一人之下」比季目录和文件名都可靠。
    final parent = parentPathOf(job.representative.path);
    add(_seriesTitle(parent, job.group));
    for (final member in job.group) {
      final parsed = ScraperService.parseTitle(member.title);
      for (final query in parsed.queries) {
        add(query);
      }
    }
    for (final segment
        in job.representative.path.split(RegExp(r'[\\/]')).reversed) {
      final parsed = ScraperService.parseTitle(segment);
      for (final query in parsed.queries) {
        add(query);
      }
    }
    return names;
  }

  /// TMDB 官方名（含原名）是否与目录/文件名有任何可信关联。
  ///
  /// 允许跨语言：条目名与原名任一命中即可。两者都与目录名无关时，
  /// 基本可以判定是上一轮留下的错配或 TMDB 上的同名垃圾条目。
  static bool isPlausibleTmdbMatch({
    required String name,
    String? originalName,
    required Iterable<String> sourceNames,
  }) {
    final official = <String>[
      if (name.trim().isNotEmpty) name.trim(),
      if ((originalName ?? '').trim().isNotEmpty) originalName!.trim(),
    ];
    final sources = sourceNames
        .map((source) => source.trim())
        .where((source) => source.length >= 2)
        .toList();
    if (official.isEmpty || sources.isEmpty) return true;
    for (final source in sources) {
      for (final candidate in official) {
        if (ScraperService.nameSimilarity(source, candidate) >= 0.5) {
          return true;
        }
      }
    }
    return false;
  }

  /// 单个刮削任务：解析查询词 → 复用/搜索 TMDB → TVmaze 兜底 → 落库
  /// → 下载剧照。返回是否成功匹配。首轮与网络失败重试共用。
  Future<bool> _processScrapeJob(
    ({ScannedVideo representative, List<ScannedVideo> group}) job,
  ) async {
    scrapeProgress = '正在匹配「${job.representative.title}」…';
    final unit = job.representative.kind == MediaKind.movie ? ' 个文件' : ' 集';
    _scrapeLog(
      '任务 $scrapeDone+: ${job.representative.title}（${job.group.length}$unit）',
    );
    notifyListeners();

    final parsed = ScraperService.parseTitle(job.representative.title);
    // 按聚合条目的类型判断，而不是「任务组里有几个文件」：多版本电影
    // （同目录 1080p/4K 各一份）会被聚成一个 movie 条目、组内却有多个
    // 文件，旧判据会把它当剧集去搜，必然匹配不上。
    final isSeriesJob = job.representative.kind != MediaKind.movie;
    final preferTv = isSeriesJob;
    final seasonNumber = seasonOf(job.representative);
    // 目录名/文件名才是可信的原始线索；representative.title 可能已经是
    // 上一次错误匹配落库的 tmdbTitle，不能拿它做「是否匹配」的唯一依据。
    final sourceNames = _sourceNamesOf(job);
    var matched = false;

    // 候选评估：拉详情 + 目标季集数据，满足要求才算命中。
    // TMDB 上存在残缺的重复条目（如「旋风少女2」只登记了 1 季 1 集，
    // 而主条目「旋风少女」自带两季）——精确同名反而先命中它们，
    // 表现为多季拆成多个条目、整季集标题与剧照拉空。
    // 剧集因此要求目标季能拉到集数据；拉不到只记为保底候选，
    // 由外层换下一个查询词（通常是剥掉季号的主名）重试。
    ScrapeResult? best;
    ScrapeResult? firstUsable;
    var episodeInfos = const <int, ({String? title, String? stillUrl})>{};
    String? seasonOverview;
    String? seasonAirDate;
    double? seasonRuntimeSec;

    Future<void> consider(
      int tmdbId,
      String mediaType, {
      ScrapeResult? fallback,
      bool cached = false,
    }) async {
      _scrapeLog('  拉取详情 tmdbId=$tmdbId');
      var details = await ScraperService.fetchTmdbDetails(
        mediaType: mediaType,
        id: tmdbId,
      );
      // 搜索接口已经拿到了片名/海报/简介，详情接口单独抽风时不能把它
      // 判成「未匹配」——手动匹配只走搜索接口，所以同样情况下手动能用。
      if (details == null &&
          fallback != null &&
          (fallback.tmdbId == null || fallback.tmdbId == tmdbId)) {
        details = fallback;
        _scrapeLog('  详情接口失败，改用搜索结果兜底「${fallback.name}」');
      }
      if (details == null) return;
      // 剧集任务只接受 TV 条目。TMDB 上有不少近名的电影（例如搜
      // 「第 1 季」会命中电影《第16集》），一旦接受电影，整部剧的
      // 标题、海报都会被这一条电影覆盖。
      if (isSeriesJob && details.mediaType != 'tv') {
        _scrapeLog('  跳过：剧集任务忽略 ${details.mediaType} 条目「${details.name}」');
        return;
      }
      // 名字是「第 N 集」这类单集标题：匹配到的是某一集，不是整部剧
      if (isEpisodeLikeTitle(details.name)) {
        _scrapeLog('  跳过：返回的是单集标题「${details.name}」');
        return;
      }
      final related = isPlausibleTmdbMatch(
        name: details.name,
        originalName: details.originalName,
        sourceNames: sourceNames,
      );
      if (!related) {
        // 只留作最后的保底，不直接采用：外层还会用目录名/文件名继续搜，
        // 搜到真正对应的条目就覆盖它。典型场景是 TMDB 上的恶意重复条目
        // （例如把别的剧改名成「诛仙第一百季」劫持「一人之下 第 4 季」）。
        _scrapeLog('  跳过：条目名与目录/文件名不符「${details.name}」');
        // 既有 tmdbId 对不上目录名时直接丢弃，不能留作保底：
        // 它是上一轮错配的产物，继续兜底会让脏数据永远纠正不回来
        // （挽救计划被「英语」搜成《萌之英语单词》）。
        if (cached) {
          _scrapeLog('  既有 tmdbId=$tmdbId 与目录名不符，重新搜索');
        } else {
          firstUsable ??= details;
        }
        return;
      }
      // 与目录名相符的候选优先作为保底，避免前面命中的垃圾条目
      // 在后面只拉到部分数据时反客为主。
      firstUsable = details;
      if (best != null) return;
      if (details.mediaType == 'tv') {
        _scrapeLog('  拉取季剧照 season=$seasonNumber');
        final episodes = await ScraperService.fetchEpisodeStills(
          tvId: details.tmdbId ?? tmdbId,
          seasonNumber: seasonNumber,
        );
        if (isSeriesJob && episodes.isEmpty) return;
        // 每季简介不同，优先写季简介；拉不到再退回整剧简介。
        final seasonDetails = await ScraperService.fetchSeasonDetails(
          tvId: details.tmdbId ?? tmdbId,
          seasonNumber: seasonNumber,
        );
        episodeInfos = episodes;
        seasonOverview = seasonDetails?.overview;
        seasonAirDate = seasonDetails?.airDate;
        seasonRuntimeSec = seasonDetails?.runtimeSec;
      }
      best = details;
    }

    // 1) 既有匹配优先复用（路径 {tmdbid-NNN} 或上次刮削的 tmdbId），
    //    重扫时海报与条目保持稳定
    final cachedId = job.representative.tmdbId;
    if (cachedId != null) {
      _scrapeLog('  复用既有 tmdbId=$cachedId');
      await consider(cachedId, isSeriesJob ? 'tv' : 'movie', cached: true);
    }
    // 2) TMDB 搜索（中文片名与电影覆盖最好），逐个查询词尝试。
    //    三个来源按置信度排序：条目标题 → 文件名 → 祖先目录名，
    //    已试过的查询词不重复请求。
    final triedQueries = <String>{};
    Future<bool> searchQuery(String query, int? year) async {
      final q = query.trim();
      if (q.isEmpty || !triedQueries.add(q)) return false;
      if (ScraperService.isSeasonLabelQuery(q)) return false;
      final hit = await ScraperService.searchTmdb(
        q,
        year: year,
        preferTv: preferTv,
      );
      if (hit?.tmdbId == null) return false;
      await consider(hit!.tmdbId!, hit.mediaType ?? 'movie', fallback: hit);
      return best != null;
    }

    if (best == null) {
      for (final query in <String>[...parsed.queries, ...sourceNames]) {
        if (await searchQuery(query, parsed.year)) break;
      }
    }
    // 2.5) 文件名兜底：目录名常带序号/标签噪音（「24 黑寡妇 Black
    // Widow MA」），正式发布的文件名（Black.Widow.2021.2160p…）反而
    // 是 guessit 式的干净来源。仅在前面的查询词全部落空时才试。
    if (best == null) {
      final segments = job.representative.path.split(RegExp(r'[\\/]'));
      final baseName = segments.last;
      final fromFile = ScraperService.parseTitle(baseName);
      for (final query in fromFile.queries) {
        if (await searchQuery(query, fromFile.year ?? parsed.year)) break;
      }
      // 2.6) 祖先目录兜底：网盘常见「/网盘/片名/标签子目录/文件.mkv」
      //      结构（挽救计划/英语中字/…、变相怪杰(1994) 4K/…），真正的
      //      片名往往在上级目录名里。从最深一层往上逐个试。
      if (best == null && segments.length > 1) {
        for (final dir in segments.reversed.skip(1)) {
          if (best != null) break;
          if (dir.isEmpty) continue;
          final fromDir = ScraperService.parseTitle(dir);
          for (final query in fromDir.queries) {
            if (await searchQuery(query, fromDir.year ?? parsed.year)) {
              break;
            }
          }
        }
      }
    }
    // 3) TVmaze 兜底（无 TMDB Key 或 TMDB 不可达）
    var result = best ?? firstUsable;
    if (result == null) {
      for (final query in <String>[...parsed.queries, ...sourceNames]) {
        if (ScraperService.isSeasonLabelQuery(query)) continue;
        result = await ScraperService.search(query, year: parsed.year);
        if (result != null) break;
      }
    }

    if (result != null) {
      final scraped = result;
      final identity = scraped.tmdbId != null
          ? 'tmdb_${scraped.tmdbId}'
          : 'name_${scraped.name}_${scraped.year ?? ''}';
      // 海报 / 背景 / 剧照并发下载：全是图片 CDN 请求，串行时每张都要
      // 等一个完整往返，一季 20 集能差出十几秒。并发上限 4，避免瞬间
      // 打出几十个连接。
      final posterTask = scraped.posterUrl == null
          ? Future<String?>.value()
          : ScraperService.downloadPoster(
              scraped.posterUrl!,
              cacheKey:
                  '${job.representative.kind.name}_'
                  '${scraped.mediaType ?? 'item'}_$identity',
            );
      final backdropTask = _downloadBackdrop(scraped);
      final stillEntries = episodeInfos.entries
          .where((entry) => entry.value.stillUrl != null)
          .toList();
      final stillPaths = <int, String>{};
      final stillTask = _forEachLimited(stillEntries, 4, (entry) async {
        final path = await ScraperService.downloadPoster(
          entry.value.stillUrl!,
          cacheKey: 'still_${scraped.tmdbId}_s${seasonNumber}e${entry.key}',
        );
        if (path != null) stillPaths[entry.key] = path;
      });

      // 先落海报与详情，让条目立即可见（isScraped 依赖 posterPath
      // 或 tmdbId）。剧照下载在后台继续，最后统一落库。
      final posterPath = await posterTask;
      final scrapedBackdrop = await backdropTask;
      if (posterPath != null ||
          scraped.summary != null ||
          scraped.rating != null ||
          scraped.tmdbId != null) {
        if (posterPath != null || scraped.tmdbId != null) {
          scrapeMatched += job.group.length;
          matched = true;
        }
        for (final member in job.group) {
          final episodeNumber = episodeNumberOfVideo(member);
          _updateVideo(
            member.sourceId,
            member.path,
            (video) => video.copyWith(
              posterPath: posterPath,
              summary: seasonOverview ?? scraped.summary,
              rating: scraped.rating,
              backdropPath: scrapedBackdrop,
              genres: scraped.genres,
              cast: scraped.cast,
              releaseDate: seasonAirDate ?? scraped.releaseDate,
              runtimeSec: seasonRuntimeSec ?? scraped.runtimeSec,
              episodeTitle: episodeInfos[episodeNumber]?.title,
              tmdbId: scraped.tmdbId,
              // TMDB 官方名落库：聚合层与海报墙的展示名都取它
              tmdbTitle: scraped.name.trim().isEmpty
                  ? null
                  : scraped.name.trim(),
              kind: kindForGenres(video.kind, scraped.genres),
            ),
          );
        }
        await _persistVideos(job.representative.sourceId);
      }

      // 剧照落库。图片已缓存到本地：中断后重刮时 downloadPoster 会命中
      // 已下载的文件，只补缺失的，所以这里统一落一次库即可。
      await stillTask;
      var stillsChanged = false;
      for (final entry in stillPaths.entries) {
        for (final member in job.group) {
          if (episodeNumberOfVideo(member) != entry.key) continue;
          _updateVideo(
            member.sourceId,
            member.path,
            (video) => video.copyWith(stillPath: entry.value),
          );
          stillsChanged = true;
        }
      }
      if (stillsChanged) {
        await _persistVideos(job.representative.sourceId);
      }
    }

    if (result == null) {
      _scrapeLog(
        '  未匹配：${job.representative.title}'
        '${ScraperService.lastError.isEmpty ? '' : '（${ScraperService.lastError}）'}',
      );
    }

    scrapeDone += job.group.length;
    _scrapeLog('  完成 $scrapeDone/$scrapeTotal');
    scrapeProgress = '已刮削 $scrapeDone / $scrapeTotal 个条目';
    notifyListeners();
    return matched;
  }

  /// 同时进行的刮削任务数。
  static const _scrapeJobConcurrency = 3;

  /// 有界并发执行：同一时刻最多 [limit] 个任务在跑，其余排队。
  /// 用于图片下载与刮削任务——网络请求彼此独立，串行只会白等往返。
  static Future<void> _forEachLimited<T>(
    List<T> items,
    int limit,
    Future<void> Function(T item) action,
  ) async {
    if (items.isEmpty) return;
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= items.length) return;
        await action(items[index]);
      }
    }

    final count = limit < items.length ? limit : items.length;
    await Future.wait([for (var i = 0; i < count; i++) worker()]);
  }

  /// 刮削任务列表：与展示聚合同规则分组，组内文件一起刮削。
  ///
  /// representative 必须用聚合条目——它的 title 是从目录名推导出的剧名
  /// （如「成何体统」）；group.first 的 title 是原始文件名（如「01~4K」），
  /// 拿它去搜索永远搜不到。
  List<({ScannedVideo representative, List<ScannedVideo> group})> _scrapeJobsOf(
    Map<String, List<ScannedVideo>> videosBySource,
  ) {
    final jobs = <({ScannedVideo representative, List<ScannedVideo> group})>[];
    for (final entry in videosBySource.entries) {
      // 「显示并刮削」关闭的源不参与刮削
      if (!sourceEnabled(entry.key)) continue;
      final videos = entry.value;
      final aggregated = aggregate(videos);
      final grouped = <String, List<ScannedVideo>>{};
      for (final video in videos) {
        // 统一按父目录分组，与展示聚合同规则；
        // 若按「聚合条目 path」特殊处理首文件，剧集会被拆成 1+N 个组，
        // 第 2 集起的组拿原始文件名（02~）搜索必然失败。
        grouped.putIfAbsent(parentPathOf(video.path), () => []).add(video);
      }
      for (final entry in grouped.entries) {
        final group = entry.value;
        // 花絮目录 / 纯花絮组不刮削，也不占海报墙条目。
        if (_isExtraGroup(entry.key, group)) continue;
        // 同一目录可能装多部不同的电影（分类容器）：聚合层按「片名+年份」
        // 把它们拆成多个条目，刮削任务也必须一一对应，否则一部片的结果
        // 会套到同目录其他片上，多版本电影还会被当成剧集去搜。
        final folderItems = aggregated
            .where((item) => parentPathOf(item.path) == entry.key)
            .toList();
        for (final jobGroup in _scrapeGroupsOfFolder(entry.key, group)) {
          final paths = {for (final video in jobGroup) video.path};
          // 聚合条目的 path 必落在其所属任务组内，据此找回聚合标题。
          final representative = folderItems.firstWhere(
            (item) => paths.contains(item.path),
            orElse: () => jobGroup.first,
          );
          // 已隐藏的影片不参与刮削
          if (_isHidden(representative)) continue;
          jobs.add((representative: representative, group: jobGroup));
        }
      }
    }
    return jobs;
  }

  /// 把一个目录内的文件按聚合条目拆分成刮削任务：
  /// - 剧集目录：整组一个任务（跨季按目录天然分开）；
  /// - 电影容器（里面是多部不同的片）：按「片名+年份」聚类，每部一个任务；
  /// - 无有效目录名（文件直接放在电影/网盘根目录）：每个文件一个任务。
  ///
  /// 与 [aggregate] 的拆分规则保持一致，任务与海报墙条目才能一一对应。
  static List<List<ScannedVideo>> _scrapeGroupsOfFolder(
    String parentPath,
    List<ScannedVideo> group,
  ) {
    if (_isSeriesGroup(group)) return [group];
    final rawTitle = _seriesTitle(parentPath, group);
    final folderTitle = rawTitle == null ? null : _cleanFolderTitle(rawTitle);
    if (folderTitle == null || folderTitle.isEmpty) {
      return [
        for (final video in group) [video],
      ];
    }
    // 与 aggregate 相同：先按路径自然序排列，聚类首文件才会与聚合条目
    // 的 path 一致（代表条目靠 path 找回）。
    final sorted = List<ScannedVideo>.of(group)
      ..sort((a, b) => _naturalCompare(a.path, b.path));
    final clusters = _clusterMovieFiles(sorted);
    final mains = clusters
        .where((cluster) => !WebDavService.isExtraFile(cluster.first.title))
        .toList();
    return mains.isNotEmpty ? mains : clusters;
  }

  /// 测试入口：目录内的文件如何拆成刮削任务组。
  @visibleForTesting
  static List<List<ScannedVideo>> scrapeGroupsOfFolderForTest(
    String parentPath,
    List<ScannedVideo> group,
  ) => _scrapeGroupsOfFolder(parentPath, group);

  /// 把任意条目解析为它所属的聚合条目（剧名/集数/海报都在聚合层）。
  ///
  /// 详情页必须用它而不是 findVideo——后者返回的是原始单集文件。
  ScannedVideo resolveAggregated(ScannedVideo video) {
    final videos = _videosBySource[video.sourceId];
    if (videos == null || videos.isEmpty) return video;
    final aggregated = _aggregated(video.sourceId);
    for (final item in aggregated) {
      if (item.path == video.path) return item;
    }
    // 播放历史记录的是用户实际点开的那一集，可能不是聚合代表文件
    // （例如从第 29 集续播）。同一文件夹只有一个聚合条目时，它必然
    // 就是这部剧；多部电影同目录时聚合条目会多于一个，不能硬套。
    final parent = parentPathOf(video.path);
    final sameFolder = aggregated
        .where((item) => parentPathOf(item.path) == parent)
        .toList();
    if (sameFolder.length == 1) return sameFolder.single;
    final series = sameFolder
        .where((item) => item.kind != MediaKind.movie)
        .toList();
    if (series.length == 1) return series.single;
    return video;
  }

  /// 导入 CLI 后台补刮的结果（path → 各字段），并持久化。
  Future<int> importScrapeResults(
    Map<String, Map<String, Object?>> results,
  ) async {
    var updated = 0;
    for (final entry in _videosBySource.entries) {
      final videos = entry.value;
      var changed = false;
      for (var i = 0; i < videos.length; i++) {
        final data = results[videos[i].path];
        if (data == null) continue;
        videos[i] = videos[i].copyWith(
          posterPath: data['posterPath'] as String?,
          backdropPath: data['backdropPath'] as String?,
          summary: data['summary'] as String?,
          rating: data['rating'] as String?,
          tmdbId: (data['tmdbId'] as num?)?.toInt(),
          stillPath: data['stillPath'] as String?,
          episodeTitle: data['episodeTitle'] as String?,
          tmdbTitle: data['tmdbTitle'] as String?,
        );
        changed = true;
        updated++;
      }
      if (changed) await _persistVideos(entry.key);
    }
    notifyListeners();
    return updated;
  }

  /// 手动匹配：把用户选中的候选应用到这一组（剧集整组共享同一张海报）。
  ///
  /// 有 TMDB ID 时拉取完整详情（背景图/类型/演员），剧集还会下载单集剧照。
  Future<String?> applyCandidate(
    ScannedVideo target,
    List<ScannedVideo> group,
    ScrapeCandidate candidate,
  ) async {
    // 缓存键必须带条目身份：同名同年的电影/剧集是两个不同条目，
    // 只按「片名+年份」会把上一部片的海报当成新片海报直接复用。
    final identity = candidate.tmdbId != null
        ? 'tmdb_${candidate.tmdbId}'
        : candidate.tvmazeId != null
        ? 'tvmaze_${candidate.tvmazeId}'
        : 'name_${candidate.name}_${candidate.year ?? ''}';
    final previousTmdbId = target.tmdbId;
    final identityChanged = previousTmdbId != candidate.tmdbId;
    String? poster;
    String? backdrop;
    String? summary = candidate.overview;
    String? rating = candidate.rating;
    List<String> genres = const [];
    List<CastMember> cast = const [];
    String? releaseDate;
    double? runtimeSec;
    Map<int, String> episodeStillPaths = const {};
    Map<int, String> episodeTitles = const {};
    // 海报不依赖详情接口，先放后台下载，与详情/剧照并发
    final posterTask = candidate.posterUrl == null
        ? Future<String?>.value()
        : ScraperService.downloadPoster(
            candidate.posterUrl!,
            cacheKey: 'manual_${candidate.mediaType}_$identity',
          );
    Future<String?>? backdropTask;
    if (candidate.tmdbId != null) {
      final details = await ScraperService.fetchTmdbDetails(
        mediaType: candidate.mediaType,
        id: candidate.tmdbId!,
      );
      if (details != null) {
        if (details.backdropUrl != null) {
          backdropTask = ScraperService.downloadPoster(
            details.backdropUrl!,
            cacheKey: 'manual_backdrop_${candidate.mediaType}_$identity',
          );
        }
        summary = details.summary ?? summary;
        rating = details.rating ?? rating;
        genres = details.genres;
        cast = details.cast;
        releaseDate = details.releaseDate;
        runtimeSec = details.runtimeSec;
      }
      if (candidate.mediaType == 'tv') {
        final seasonNumber = group.length > 1 ? seasonOf(group.first) : 1;
        final stillUrls = await ScraperService.fetchEpisodeStills(
          tvId: candidate.tmdbId!,
          seasonNumber: seasonNumber,
        );
        episodeStillPaths = <int, String>{};
        episodeTitles = <int, String>{};
        final stillEntries = stillUrls.entries
            .where((entry) => entry.value.stillUrl != null)
            .toList();
        for (final entry in stillUrls.entries) {
          if (entry.value.title != null) {
            episodeTitles[entry.key] = entry.value.title!;
          }
        }
        await _forEachLimited(stillEntries, 4, (entry) async {
          final path = await ScraperService.downloadPoster(
            entry.value.stillUrl!,
            cacheKey: 'still_${candidate.tmdbId}_s${seasonNumber}e${entry.key}',
          );
          if (path != null) episodeStillPaths[entry.key] = path;
        });
        final seasonDetails = await ScraperService.fetchSeasonDetails(
          tvId: candidate.tmdbId!,
          seasonNumber: seasonNumber,
        );
        summary = seasonDetails?.overview ?? summary;
        releaseDate = seasonDetails?.airDate ?? releaseDate;
        runtimeSec = seasonDetails?.runtimeSec ?? runtimeSec;
      }
    } else if (candidate.tvmazeId != null) {
      final details = await ScraperService.fetchTvmazeDetails(
        candidate.tvmazeId!,
      );
      if (details != null) {
        summary = details.summary ?? summary;
        rating = details.rating ?? rating;
        genres = details.genres;
        cast = details.cast;
        releaseDate = details.releaseDate;
        runtimeSec = details.runtimeSec;
      }
    }
    poster = await posterTask;
    if (backdropTask != null) backdrop = await backdropTask;

    // 同一目录里已被匹配到同一个（旧）TMDB 条目的文件是同一部片的
    // 多版本/重复扫描产物：修正匹配时要一起改，否则海报墙按 tmdbId
    // 合并展示时会继续命中另一条旧记录的海报。
    final members = <ScannedVideo>[...group];
    if (previousTmdbId != null) {
      final parent = parentPathOf(target.path);
      for (final video
          in _videosBySource[target.sourceId] ?? const <ScannedVideo>[]) {
        if (video.tmdbId != previousTmdbId) continue;
        if (parentPathOf(video.path) != parent) continue;
        if (members.any((member) => member.path == video.path)) continue;
        members.add(video);
      }
    }

    for (final member in members) {
      final episodeNumber = episodeNumberOfVideo(member);
      final hasStill = episodeStillPaths.containsKey(episodeNumber);
      final hasEpisodeTitle = episodeTitles.containsKey(episodeNumber);
      _updateVideo(
        member.sourceId,
        member.path,
        (video) => video.copyWith(
          posterPath: poster,
          // 换了条目但新图没取到：宁可回占位图，也不要继续显示
          // 上一部片的旧海报/剧照。
          clearPoster: poster == null && identityChanged,
          clearBackdrop: backdrop == null && identityChanged,
          clearStill: !hasStill && identityChanged,
          clearEpisodeTitle: !hasEpisodeTitle && identityChanged,
          summary: summary,
          rating: rating,
          backdropPath: backdrop,
          genres: genres,
          cast: cast,
          releaseDate: releaseDate,
          runtimeSec: runtimeSec,
          stillPath: episodeStillPaths[episodeNumber],
          episodeTitle: episodeTitles[episodeNumber],
          tmdbId: candidate.tmdbId,
          // TVmaze 兜底候选没有 TMDB ID：必须清掉旧值，否则下次
          // 自动刮削会「复用既有 tmdbId」再次匹配回错误条目。
          clearTmdbId: candidate.tmdbId == null,
          // 手动匹配同样要落 TMDB 官方名，海报墙才不显示原始文件名
          tmdbTitle: candidate.name.trim().isEmpty
              ? null
              : candidate.name.trim(),
          kind: kindForGenres(video.kind, genres),
        ),
      );
    }
    await _persistVideos(target.sourceId);
    notifyListeners();
    return poster;
  }

  void _updateVideo(
    String sourceId,
    String path,
    ScannedVideo Function(ScannedVideo video) update,
  ) {
    final list = _videosBySource[sourceId];
    if (list == null) return;
    final index = list.indexWhere((video) => video.path == path);
    if (index >= 0) list[index] = update(list[index]);
  }

  Future<String?> _downloadBackdrop(ScrapeResult result) async {
    if (result.backdropUrl == null) return null;
    final identity = result.tmdbId != null
        ? 'tmdb_${result.tmdbId}'
        : 'name_${result.name}_${result.year ?? ''}';
    return ScraperService.downloadPoster(
      result.backdropUrl!,
      cacheKey: 'backdrop_${result.mediaType ?? 'item'}_$identity',
    );
  }

  /// 把底层错误翻译成人话。分支顺序注意：dio 的连接超时 toString 是
  /// 「DioError [connection timeout]」，含 "connection" 字样，必须先判
  /// 超时再判 connection，否则超时会被误报成「无法连接」。
  static String describeError(Object error) {
    final text = error.toString();
    final lower = text.toLowerCase();
    if (lower.contains('401') ||
        lower.contains('unauthorized') ||
        lower.contains('auth')) {
      return '用户名或密码不正确（服务器返回 401）';
    }
    if (lower.contains('404')) {
      return '目录不存在（服务器返回 404），请检查媒体目录';
    }
    if (lower.contains('timed out') ||
        lower.contains('timeout') ||
        lower.contains('连接超时')) {
      return '连接超时，服务器无响应。若域名有 IPv6 地址，常见原因是 '
          'IPv6 路由不通（浏览器会自动回落 IPv4 所以网页打得开），'
          '可尝试重新测试连接（会自动改用 IPv4）';
    }
    if (text.contains('Connection refused') || lower.contains('connection')) {
      return '无法连接服务器，请检查地址与网络';
    }
    return '连接失败：$text';
  }

  /// TMDB 类型 → 应用分类：动画归动漫，真人秀/脱口秀归综艺。
  /// 电影不参与归类，避免动画电影从「电影」里消失。
  static MediaKind kindForGenres(MediaKind current, List<String> genres) {
    if (current == MediaKind.movie || genres.isEmpty) return current;
    final text = genres.join(' ');
    if (text.contains('动画')) return MediaKind.anime;
    if (text.contains('真人秀') || text.contains('脱口秀')) {
      return MediaKind.variety;
    }
    return current;
  }

  static List<ScannedVideo> aggregate(List<ScannedVideo> videos) {
    final byFolder = <String, List<ScannedVideo>>{};
    for (final video in videos) {
      // 花絮不再丢弃：保留在同一部剧的组里，详情页单独分区展示
      byFolder.putIfAbsent(parentPathOf(video.path), () => []).add(video);
    }

    final result = <ScannedVideo>[];
    for (final entry in byFolder.entries) {
      final group = entry.value
        ..sort((a, b) => _naturalCompare(a.path, b.path));
      // 整组都是片头片尾/预告/花絮时，直接不进入媒体库展示与刮削。
      // 旧实现「没有正片就保留花絮」会把 [片头片尾] 目录当成一部影片，
      // 甚至拿去匹配 TMDB，导致海报墙出现莫名其妙的条目。
      if (_isExtraGroup(entry.key, group)) continue;
      // 展示名优先用 TMDB 官方名，缺失时用清洗后的文件夹名
      final tmdbTitle = group
          .map((video) => video.tmdbTitle)
          .firstWhere(
            // 脏数据（「第16集」这类单集标题）不能拿来当剧名，
            // 回退到文件夹名，至少界面不会显示成某一集
            (name) =>
                (name ?? '').trim().isNotEmpty && !isEpisodeLikeTitle(name),
            orElse: () => null,
          );
      final rawFolderTitle = _seriesTitle(entry.key, group);
      final folderTitle = rawFolderTitle == null
          ? null
          : _cleanFolderTitle(rawFolderTitle);

      // 无有效目录名（文件直接放在电影/网盘等通用或根目录下）：
      // 各文件独立，标题用文件名解析出的片名（比原始文件名干净），
      // 解析不出再回退清洗后的文件名
      if (folderTitle == null || folderTitle.isEmpty) {
        for (final video in group) {
          final parsedName = _parsedName(video);
          result.add(
            video.copyWith(
              title: parsedName.isNotEmpty ? parsedName : video.title,
            ),
          );
        }
        continue;
      }

      // 目录名有效：标题一律取目录名（文件名常是压制信息，不可读）
      final tmdbId = _tmdbIdFromPaths(group.map((video) => video.path));
      final posterSource = group.firstWhere(
        (video) => video.posterPath != null,
        orElse: () => group.first,
      );

      // 剧集模式：同目录多文件带集数标记
      if (_isSeriesGroup(group)) {
        // 集数只统计正片，花絮单列
        final mainCount = group
            .where((video) => !WebDavService.isExtraFile(video.title))
            .length;
        var kind = group.first.kind == MediaKind.movie
            ? MediaKind.series
            : group.first.kind;
        // 按 TMDB 类型修正分类：动画→动漫、真人秀/脱口秀→综艺
        // （genres 在刮削时写入，byKind 每次实时聚合，刮完即自动归位）
        final genreSource = group.firstWhere(
          (video) => video.genres.isNotEmpty,
          orElse: () => group.first,
        );
        kind = kindForGenres(kind, genreSource.genres);
        result.add(
          group.first.copyWith(
            title: (tmdbTitle != null && tmdbTitle.isNotEmpty)
                ? tmdbTitle
                : folderTitle,
            kind: kind,
            episodeCount: mainCount > 0 ? mainCount : group.length,
            posterPath: posterSource.posterPath,
            summary: posterSource.summary,
            rating: posterSource.rating,
            tmdbId: tmdbId,
          ),
        );
        continue;
      }

      // 电影：按「文件名解析出的片名+年份」聚类（Jellyfin 规则——
      // 同目录多文件只有解析出同一部片才是多版本，不同的各自独立）。
      // 目录是容器还是片名文件夹由此自然判定，不再依赖通用名单枚举。
      final clusters = _clusterMovieFiles(group);
      // 花絮不单独成片：正片存在时挂到其详情页「花絮与相关」分区
      final mains = clusters
          .where((c) => !WebDavService.isExtraFile(c.first.title))
          .toList();
      final effective = mains.isNotEmpty ? mains : clusters;
      final folderIsTitle =
          effective.length == 1 &&
          _sameTitleLoose(_parsedName(effective.first.first), folderTitle);
      for (final cluster in effective) {
        final first = cluster.first;
        final ownTitle = officialTitleOf(first) ?? '';
        final parsedName = _parsedName(first);
        final groupTitle = (tmdbTitle != null && tmdbTitle.isNotEmpty)
            ? tmdbTitle
            : folderTitle;
        final String title;
        if (ownTitle.isNotEmpty) {
          title = ownTitle;
        } else if (folderIsTitle || parsedName.isEmpty) {
          // 目录名与文件名解析一致（片名文件夹）或文件名无法解析：
          // 用 TMDB 名 / 目录名
          title = groupTitle;
        } else {
          // 目录是容器（里面是多部不同的片）：用文件名解析出的片名
          title = parsedName;
        }
        result.add(
          first.copyWith(
            title: title,
            episodeCount: 1,
            posterPath: folderIsTitle
                ? posterSource.posterPath
                : first.posterPath,
            summary: folderIsTitle ? posterSource.summary : first.summary,
            rating: folderIsTitle ? posterSource.rating : first.rating,
            tmdbId: folderIsTitle ? tmdbId : first.tmdbId,
          ),
        );
      }
    }
    return result;
  }

  /// 把同目录的电影文件按「解析出的片名 + 年份」聚类。
  ///
  /// 年份缺失视为通配：同名即同一部（多版本常只有部分文件带年份）；
  /// 同名但年份不同是不同的片（续集/重拍版），按年份拆开。
  /// 返回 ≥1 个聚类，每个聚类是同一部影片的版本集合。
  static List<List<ScannedVideo>> _clusterMovieFiles(List<ScannedVideo> group) {
    final parsedCache = <ScannedVideo, ({String name, int? year})>{};
    for (final video in group) {
      final parsed = ScraperService.parseTitle(video.title);
      parsedCache[video] = (
        name: parsed.queries.isEmpty ? '' : parsed.queries.first,
        year: parsed.year,
      );
    }
    final byName = <String, List<ScannedVideo>>{};
    for (final video in group) {
      final name = parsedCache[video]!.name.trim().toLowerCase();
      byName
          .putIfAbsent(
            name.isEmpty ? 'file:${video.title.toLowerCase()}' : name,
            () => [],
          )
          .add(video);
    }
    final clusters = <List<ScannedVideo>>[];
    for (final sameName in byName.values) {
      final years = sameName
          .map((v) => parsedCache[v]!.year)
          .whereType<int>()
          .toSet();
      if (years.length <= 1) {
        clusters.add(sameName);
        continue;
      }
      // 同名不同年份是不同的片，按年份拆开（无年份的归入最早年份组）
      final byYear = <int, List<ScannedVideo>>{};
      for (final video in sameName) {
        final year = parsedCache[video]!.year ?? -1;
        byYear.putIfAbsent(year, () => []).add(video);
      }
      final ordered = byYear.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      for (final entry in ordered) {
        clusters.add(entry.value);
      }
    }
    return clusters;
  }

  /// 文件名解析出的主片名（parseTitle 的首个查询词），解析失败返回空串。
  static String _parsedName(ScannedVideo video) {
    final parsed = ScraperService.parseTitle(video.title);
    return parsed.queries.isEmpty ? '' : parsed.queries.first.trim();
  }

  /// 宽松比较两个片名：去空白/点/下划线/括号内容与大小写后相等，
  /// 或一方为另一方的前缀（目录名常带年份尾巴，如「一代宗师 (2013)」）。
  static bool _sameTitleLoose(String a, String b) {
    String norm(String text) => text
        .toLowerCase()
        .replaceAll(RegExp(r'[（(][^）)]*[）)]'), '')
        .replaceAll(RegExp(r'[\s._（）()\-]+'), '');
    final left = norm(a);
    final right = norm(b);
    if (left.isEmpty || right.isEmpty) return false;
    return left == right || left.startsWith(right) || right.startsWith(left);
  }

  /// 官方名是否其实是「第 N 集」这类单集标题。
  ///
  /// TMDB 上确有片名叫《第16集》的电影，用「第 1 季」这样的季目录名去
  /// 搜会误命中它，结果整部剧被命名成某一集。正常剧名几乎不会长这样，
  /// 命中即判为脏数据。
  static bool isEpisodeLikeTitle(String? title) {
    final text = (title ?? '').trim();
    if (text.isEmpty) return false;
    return RegExp(r'^第\s*\d{1,4}\s*[集话話]$').hasMatch(text) ||
        RegExp(r'^\d{1,4}\s*[集话話]$').hasMatch(text) ||
        RegExp(
          r'^(episode|ep)\s*\.?\s*\d{1,4}$',
          caseSensitive: false,
        ).hasMatch(text) ||
        RegExp(r'^e\d{1,3}$', caseSensitive: false).hasMatch(text) ||
        RegExp(r'^s\d{1,2}\s*e\d{1,3}$', caseSensitive: false).hasMatch(text);
  }

  /// 取条目的官方名，顺手过滤「第 N 集」这类脏数据（返回 null）。
  /// 展示名、弹幕搜索词都应走这里，避免脏数据扩散。
  static String? officialTitleOf(ScannedVideo video) {
    final name = video.tmdbTitle?.trim() ?? '';
    if (name.isEmpty || isEpisodeLikeTitle(name)) return null;
    return name;
  }

  /// 清洗文件夹名作为展示标题：剥掉尾部的年份/画质/码率等杂质。
  /// 清洗后为空（全是杂质）时返回 null。
  static String? _cleanFolderTitle(String raw) {
    // 展示标题保留季号（唐朝诡事录3），不要套用搜索用的「剥尾号」变体。
    // cleanTitle 已负责年份/画质/杜比/全N集等发布标签。
    final cleaned = WebDavService.cleanTitle(raw).trim();
    if (cleaned.isNotEmpty) return cleaned;
    var title = raw.trim();
    title = title
        .replaceAll(RegExp(r'[（(]\s*(19|20)\d{2}\s*[）)]\s*$'), '')
        .replaceAll(RegExp(r'[（(][^）)]*[）)]\s*$'), '')
        .replaceAll(
          RegExp(
            r'\s*(60fps|120fps|60帧|120帧|高码|高码率|hq|4k|8k|1080p|2160p|hdr10?)\s*$',
            caseSensitive: false,
          ),
          '',
        )
        .trim();
    return title.isEmpty ? null : title;
  }

  /// 从一组路径中提取 {tmdbid-NNN} 标记（媒体管理器命名习惯，取第一个命中的）。
  static int? _tmdbIdFromPaths(Iterable<String> paths) {
    final pattern = RegExp(r'\{tmdbid-(\d+)\}', caseSensitive: false);
    for (final path in paths) {
      final match = pattern.firstMatch(path);
      if (match != null) return int.tryParse(match.group(1)!);
    }
    return null;
  }

  /// 一组同目录文件是否属于同一部剧集。
  static bool _isSeriesGroup(List<ScannedVideo> group) {
    if (group.any((video) => WebDavService.looksLikeEpisode(video.title))) {
      return true;
    }
    // 纯数字文件名（1.mkv、14~4K.mp4、28 HDR.mkv）在 ≥3 个文件时
    // 视为剧集。用 cleanTitle 再判断一次，兼容旧缓存里带画质尾巴的标题。
    if (group.length >= 3 &&
        group.every(
          (video) => WebDavService.looksLikeBareEpisode(
            WebDavService.cleanTitle(video.title),
          ),
        )) {
      return true;
    }
    // 没有标准集数标记时，按「标题去掉末尾数字后是否一致」判断；
    // 至少 3 个文件才认定，避免把《流浪地球2》之类的续集误合并。
    if (group.length < 3) return false;
    final bases = group
        .map((video) => _stripTrailingNumber(video.title))
        .where((base) => base.isNotEmpty)
        .toSet();
    return bases.length == 1;
  }

  /// 整组文件是否都属于花絮：位于花絮目录，或每个文件名都是花絮类型。
  static bool _isExtraGroup(String parentPath, List<ScannedVideo> group) {
    if (WebDavService.isExtraFolder(_lastSegment(parentPath))) return true;
    if (group.length >= 2 &&
        group.every((video) => WebDavService.isExtraFile(video.title))) {
      return true;
    }
    // 单文件目录只有强花絮标记才丢弃，避免《Interview》这类正常片名
    // 因为弱关键词被整个吞掉。
    return group.length == 1 &&
        WebDavService.isDefiniteExtraFile(group.single.title);
  }

  static String _stripTrailingNumber(String title) {
    // 先去掉末尾画质标记（三体_01_4K → 三体_01），再去掉集数数字
    var cleaned = title.replaceAll(
      RegExp(
        r'[\s._-]*(4k|8k|1080p|720p|2160p|hdr10?|10bit|8bit)$',
        caseSensitive: false,
      ),
      '',
    );
    cleaned = cleaned.replaceAll(RegExp(r'[\s._-]*\d{1,4}$'), '').trim();
    return cleaned;
  }

  /// 由所在目录推导剧名：跳过「1」（季号）这类无效目录，向上找真正的剧名。
  /// 返回 null 表示没有有效目录名，回退用清洗后的文件名。
  ///
  /// 关键规则：直接父目录是分类容器（movie/电影/夸克网盘这类）时
  /// 返回 null——容器的祖先只可能是组织性目录（挂载名/根目录），
  /// 继续向上只会拿到「首页」这类垃圾片名；此时正确标题就是文件名。
  /// 季目录（1、Season 2）除外：它们的上层才是剧名。
  static String? _seriesTitle(String parentPath, List<ScannedVideo> group) {
    var path = parentPath;
    var segment = _lastSegment(path);
    if (!_isSeasonFolder(segment) && _isGenericFolder(segment)) return null;
    var guard = 0;
    while (guard < 4) {
      if (!_isGenericFolder(segment) &&
          !_isSeasonFolder(segment) &&
          segment.isNotEmpty) {
        return WebDavService.cleanTitle(segment);
      }
      final nextPath = parentPathOf(path);
      final nextSegment = _lastSegment(nextPath);
      if (nextSegment == segment || nextSegment.isEmpty) break;
      path = nextPath;
      segment = nextSegment;
      guard++;
    }
    return null;
  }

  /// 目录名是否是季目录：纯数字（1、2）或 Season 2 / Season.2 / Season-2。
  ///
  /// 网盘目录常带发布标签（「第 1 季 - 2160p WEB-DL HQ H265 AAC」），
  /// 这类目录也是季目录——上层才是真正的剧名，不能拿「第 1 季」当片名
  /// 去搜 TMDB。
  static bool _isSeasonFolder(String segment) =>
      RegExp(r'^\d{1,2}$').hasMatch(segment) ||
      RegExp(r'^season[\s._-]*\d+', caseSensitive: false).hasMatch(segment) ||
      RegExp(r'^第\s*[0-9一二三四五六七八九十百]{1,3}\s*[季部]').hasMatch(segment) ||
      RegExp(r'^[0-9一二三四五六七八九十百]{1,3}\s*季').hasMatch(segment);

  /// 文件夹名是否只是"电影/电视剧/动漫/综艺"这类通用名。
  static bool _isGenericFolder(String name) {
    final lower = name.toLowerCase().trim();
    const generic = {
      '电影',
      '电视剧',
      '剧集',
      '动漫',
      '动画',
      '综艺',
      '影片',
      '影视',
      '首页',
      '根目录',
      'movies',
      'movie',
      'tv',
      'tv shows',
      'series',
      'anime',
      'film',
      '夸克网盘',
      '阿里云盘',
      '百度网盘',
      '蓝奏云',
      '天翼云盘',
      '123云盘',
      'dav',
      'webdav',
      'media',
      'videos',
      'downloads',
      // 蓝光原盘 / DVD 目录结构：真正的片名在它们上一级。
      'bdmv',
      'stream',
      'video_ts',
      'audio_ts',
      'playlist',
      'clipinf',
      'auxdata',
      'certificate',
      'backup',
    };
    return generic.contains(lower) || lower.length <= 1;
  }

  static String parentPathOf(String path) {
    final index = path.lastIndexOf('/');
    return index > 0 ? path.substring(0, index) : path;
  }

  /// 从文件路径推导手动匹配的初始搜索词。
  ///
  /// 优先取剧名目录（跳过「第四季」「Season 4」这类季目录），没有有效
  /// 目录名时退回文件名。已落库的 tmdbTitle 可能是上次错配的结果，
  /// 「修正匹配」不能再拿它当搜索词，否则只会搜回同一个垃圾条目。
  static String? suggestedQueryForPath(String path) {
    final folder = _seriesTitle(parentPathOf(path), const []);
    if (folder != null) {
      final parsed = ScraperService.parseTitle(folder);
      final query = parsed.queries.isNotEmpty ? parsed.queries.first : folder;
      if (query.trim().isNotEmpty) return query.trim();
    }
    final name = path.split(RegExp(r'[\\/]')).last;
    final parsed = ScraperService.parseTitle(name);
    return parsed.queries.isEmpty ? null : parsed.queries.first;
  }

  /// 从路径或文件名推断季号，识别失败按第 1 季处理。
  ///
  /// 支持 S02、第2季、Season 2 与「剧名/2/」这类季号目录；
  /// 只有「剧名/3」纯数字目录且文件名本身带集数时才算季号，
  /// 避免把「01~4K.mp4」这种纯集数文件名所在目录误判成季号。
  static int seasonOf(ScannedVideo video) {
    int extract(String text) {
      final patterns = [
        RegExp(r'[sS](\d{1,2})[eE]\d{1,3}'), // S02E13
        RegExp(r'第\s*([0-9一二三四五六七八九十]+)\s*季'),
        RegExp(r'season\s*(\d{1,2})', caseSensitive: false),
      ];
      for (final pattern in patterns) {
        final match = pattern.firstMatch(text);
        if (match != null) {
          final parsed =
              int.tryParse(match.group(1)!) ?? _chineseNumber(match.group(1)!);
          if (parsed != null) return parsed;
        }
      }
      return 0;
    }

    var season = extract(video.title);
    if (season > 0) return season;
    season = extract(video.path);
    if (season > 0) return season;

    // 所在目录名的尾部数字视为季号：唐朝诡事录2 → 第2季
    final parentSegment = _lastSegment(parentPathOf(video.path));
    final tailMatch = RegExp(r'(\d{1,2})\s*$').firstMatch(parentSegment);
    if (tailMatch != null) {
      final parsed = int.tryParse(tailMatch.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }

    // 纯数字目录视为季号：仅当目录上一级不是纯数字（排除顶级目录编号）
    var parent = parentPathOf(video.path);
    for (var guard = 0; guard < 3; guard++) {
      final index = parent.lastIndexOf('/');
      if (index < 0) break;
      final segment = parent.substring(index + 1);
      final parsed = int.tryParse(segment);
      if (parsed != null && parsed > 0) return parsed;
      parent = parent.substring(0, index);
    }
    return 1;
  }

  static int? _chineseNumber(String raw) {
    const digits = {
      '一': 1,
      '二': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
      '十': 10,
    };
    if (raw.length == 1) return digits[raw];
    if (raw.length == 2 && raw.startsWith('十')) {
      final one = digits[raw[1]];
      return one == null ? null : 10 + one;
    }
    if (raw.length == 2 && raw.endsWith('十')) {
      final one = digits[raw[0]];
      return one == null ? null : one * 10;
    }
    return null;
  }

  static String _lastSegment(String path) {
    final clean = path.endsWith('/')
        ? path.substring(0, path.length - 1)
        : path;
    final index = clean.lastIndexOf('/');
    var segment = index >= 0 ? clean.substring(index + 1) : clean;
    try {
      segment = Uri.decodeComponent(segment);
    } catch (_) {
      // 已是明文则直接使用
    }
    return segment;
  }
}
