import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// 弹幕来源。两个源可以同时开启，搜索结果会合并展示。
enum DanmakuBackend {
  /// 弹弹play 官方 API，签名直连，动漫数据全、响应快。
  dandanplay,

  /// 自建 / 第三方兼容服务（LogVar、御坂等），补充国产剧与平台源。
  custom,

  /// B 站番剧/国创直连：按标题搜剧集，再拉对应 cid 的官方弹幕。
  /// 适合弹弹play 尚未收录的长篇连载动画。
  bilibili,
}

class DanmakuEpisode {
  const DanmakuEpisode({
    required this.animeTitle,
    required this.episodeTitle,
    required this.episodeId,
    this.backend = DanmakuBackend.dandanplay,
  });

  final String animeTitle;
  final String episodeTitle;
  final int episodeId;
  final DanmakuBackend backend;

  /// 不同服务的 episodeId 可能撞号，缓存和菜单选择都要带上来源。
  String get key => '${backend.name}:$episodeId';

  String get backendLabel => switch (backend) {
    DanmakuBackend.dandanplay => '弹弹',
    DanmakuBackend.custom => '自建',
    DanmakuBackend.bilibili => 'B站',
  };

  @override
  String toString() => '$animeTitle · $episodeTitle';
}

class DanmakuComment {
  const DanmakuComment({
    required this.timeSec,
    required this.mode,
    required this.color,
    required this.text,
  });

  final double timeSec;
  final int mode;
  final int color;
  final String text;
}

/// 一次弹幕搜索的候选：标题 + 集号。
///
/// 同一部剧在不同弹幕库里可能按篇章拆分（标题带篇章名、集号从 1 重新计），
/// 因此除了主查询，还要允许调用方按优先级补充候选；命中一个就停止。
class DanmakuQuery {
  const DanmakuQuery(this.anime, this.episode);

  final String anime;
  final int episode;

  String get key => '$anime|$episode';
}

class DanmakuException implements Exception {
  const DanmakuException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 兼容 DanDanPlay v2 协议的弹幕客户端。
///
/// 同时支持：
/// - 弹弹play 官方 API（内置开放平台凭据，签名直连）
/// - 自建 / 第三方服务（默认内置地址，可在设置里替换）
///
/// 注意：这类服务只提供弹幕，不提供 .srt/.ass 字幕文件。
class DanmakuService {
  DanmakuService._();

  static const officialBaseUrl = 'https://api.dandanplay.net';

  /// 内置弹弹play 开放 API 凭据：开箱即用。
  static const builtinAppId = 'j6fj7hpqhg';
  static const builtinAppSecret = 'bEjx9A6uMQqLveCmyyih9PKcCFeJzycw';

  /// 三个源默认都开启：官方直连负责速度与动漫覆盖，
  /// 自建源补充国产剧和平台源，B 站直连补长篇连载动画。
  static bool dandanplayEnabled = true;
  static bool customEnabled = true;
  static bool bilibiliEnabled = true;

  /// 自建服务的根地址（不含 `/api/v2`）。
  static String baseUrl = builtinBaseUrl;
  static String? proxyAddress;

  /// 内置自建服务地址。
  ///
  /// 明文地址不直接出现在源码与配置里，而是按字节 XOR 后再分片 Base64 存放。
  /// 这只是防止被随手 grep / 改配置时泄露的混淆手段；客户端内置的密钥
  /// 无法做到真正的保密（有心的用户可以逆向出来）。
  static const _builtinChunks = <String>[
    'T20X+ABioQhPWPOqKB',
    'JZPA7EXqKREsPxfVpF',
    'fey5mncTKkzsEjbjUg',
    'FL9aRuCEc4DsBWuA==',
  ];

  static const _builtinKeyParts = <String>[
    'framelet|',
    'danmaku|',
    'builtin|v1|',
    'A9f3c7e1',
  ];

  static String? _builtinBaseUrlCache;

  static String get builtinBaseUrl =>
      _builtinBaseUrlCache ??= _decodeBuiltinBaseUrl();

  static String _decodeBuiltinBaseUrl() {
    final key = sha256.convert(utf8.encode(_builtinKeyParts.join())).bytes;
    final payload = base64Decode(_builtinChunks.join());
    final plain = List<int>.generate(
      payload.length,
      (index) => payload[index] ^ key[index % key.length],
      growable: false,
    );
    return utf8.decode(plain);
  }

  static bool get configured =>
      dandanplayEnabled ||
      bilibiliEnabled ||
      (customEnabled && baseUrl.trim().isNotEmpty);

  /// 是否仍在使用内置自建服务（用户没有填写自定义地址）。
  static bool get usingBuiltin {
    String normalize(String value) =>
        value.trim().replaceFirst(RegExp(r'/+$'), '');
    return normalize(baseUrl) == normalize(builtinBaseUrl);
  }

  /// 调试 / 设置页展示用：只保留协议和主机，避免把 token 打进日志。
  static String get displayHost {
    final uri = Uri.tryParse(baseUrl.trim());
    if (uri == null || uri.host.isEmpty) return '未配置';
    return uri.host;
  }

  static List<DanmakuBackend> get enabledBackends => [
    if (dandanplayEnabled) DanmakuBackend.dandanplay,
    if (bilibiliEnabled) DanmakuBackend.bilibili,
    if (customEnabled && baseUrl.trim().isNotEmpty) DanmakuBackend.custom,
  ];

  /// 自建源在双源模式下最多再等多久，超时就用已拿到的官方结果。
  static const _secondarySearchBudget = Duration(seconds: 30);

  /// 官方已经搜到结果时，自建源只再等这么久：动漫场景没必要为它卡住。
  static const _secondarySearchBudgetWithHits = Duration(seconds: 3);

  /// B 站直连最多占用多源搜索的前段等待时间。超过就先返回其它源的结果，
  /// 避免 B 站被墙 / 抽风时把弹弹play 的结果也一起拖住。
  static const _bilibiliSearchBudget = Duration(seconds: 8);

  static final Map<String, List<DanmakuComment>> _cache = {};

  /// B 站按 season_id 缓存剧集列表，避免同一部剧每次换集都重新拉 300+ 条。
  static final Map<int, List<_BilibiliEpisode>> _bilibiliSeasonCache = {};
  static final Map<String, List<Map<String, Object?>>> _bilibiliSearchCache =
      {};

  /// 切换弹幕服务后清空缓存，避免不同服务使用相同 episodeId 时串弹幕。
  static void clearCache() {
    _cache.clear();
    _bilibiliSeasonCache.clear();
    _bilibiliSearchCache.clear();
  }

  static String _baseFor(DanmakuBackend backend) =>
      backend == DanmakuBackend.dandanplay ? officialBaseUrl : baseUrl;

  static Future<List<DanmakuEpisode>> searchEpisodes({
    required String anime,
    required int episode,
    List<DanmakuQuery> alternates = const [],
  }) async {
    final queries = _queriesFor(anime, episode, alternates);
    final backends = enabledBackends;
    if (backends.isEmpty) {
      throw const DanmakuException('尚未启用弹幕源，请到 设置 → 弹幕 开启');
    }
    if (backends.length == 1) {
      final outcome = await _searchBackendSafe(backends.single, queries);
      if (outcome.episodes.isEmpty && outcome.error != null) {
        throw outcome.error!;
      }
      return outcome.episodes;
    }

    final stopwatch = Stopwatch()..start();
    final customBackend = backends.contains(DanmakuBackend.custom);
    // 自建源先发出去，避免它慢的时候把官方源也拖住。
    final customFuture = customBackend
        ? _searchBackendSafe(DanmakuBackend.custom, queries)
        : Future<_SearchOutcome>.value(
            const _SearchOutcome(<DanmakuEpisode>[], null),
          );
    final fast = await Future.wait([
      for (final backend in backends)
        if (backend != DanmakuBackend.custom)
          _searchFastBackend(backend, queries),
    ]);

    var custom = const _SearchOutcome(<DanmakuEpisode>[], null);
    // 官方/B 站有结果就快速返回；都没有时才等自建源（国产剧主要靠它）。
    final hasHits = fast.any((outcome) => outcome.episodes.isNotEmpty);
    final budget = hasHits
        ? _secondarySearchBudgetWithHits
        : _secondarySearchBudget;
    final remaining = budget - stopwatch.elapsed;
    if (customBackend && remaining > Duration.zero) {
      try {
        custom = await customFuture.timeout(remaining);
      } on TimeoutException {
        // 自建源太慢就先用已有结果，不让用户干等。
      }
    }

    final outcomes = [...fast, custom];
    final merged = _mergeOutcomes(outcomes);
    if (merged.isEmpty) {
      for (final outcome in outcomes) {
        final error = outcome.error;
        if (error != null) throw error;
      }
    }
    return merged;
  }

  /// 多源结果合并：自建源里同 episodeId 的条目通常是同一批 dandan 数据，
  /// 跳过避免重复；同来源内部也按 key 去重。
  static List<DanmakuEpisode> _mergeOutcomes(List<_SearchOutcome> outcomes) {
    final result = <DanmakuEpisode>[];
    final keys = <String>{};
    final nonCustomIds = <int>{};
    for (final outcome in outcomes) {
      for (final episode in outcome.episodes) {
        if (episode.backend == DanmakuBackend.custom &&
            nonCustomIds.contains(episode.episodeId)) {
          continue;
        }
        if (!keys.add(episode.key)) continue;
        if (episode.backend != DanmakuBackend.custom) {
          nonCustomIds.add(episode.episodeId);
        }
        result.add(episode);
      }
    }
    return result;
  }

  /// 并行阶段的单源搜索：B 站单独限时，避免拖住其它源。
  static Future<_SearchOutcome> _searchFastBackend(
    DanmakuBackend backend,
    List<DanmakuQuery> queries,
  ) async {
    final future = _searchBackendSafe(backend, queries);
    if (backend != DanmakuBackend.bilibili) return future;
    try {
      return await future.timeout(_bilibiliSearchBudget);
    } on TimeoutException {
      return const _SearchOutcome(
        <DanmakuEpisode>[],
        DanmakuException('B 站弹幕搜索超时'),
      );
    }
  }

  /// 按顺序尝试候选：命中一个就停。
  ///
  /// 某个候选能正常返回但结果为空时继续试下一个；网络/配额错误则直接
  /// 放弃——换标题或集号也绕不过。至少成功返回过一次空结果时，不再把
  /// 后续候选的错误抛给用户，避免把「没有收录」误报成「网络失败」。
  static Future<_SearchOutcome> _searchBackendSafe(
    DanmakuBackend backend,
    List<DanmakuQuery> queries,
  ) async {
    // B 站协议和 DanDanPlay 不同：要一次看完整组候选（主集号 + 篇章名），
    // 才能把「第203集」和「慕兰之战27」对应到同一个 cid。
    if (backend == DanmakuBackend.bilibili) {
      try {
        final episodes = await _searchBilibili(queries);
        return _SearchOutcome(episodes, null);
      } on DanmakuException catch (error) {
        return _SearchOutcome(const [], error);
      } catch (error) {
        return _SearchOutcome(
          const [],
          DanmakuException('B 站弹幕搜索失败：$error'),
        );
      }
    }
    DanmakuException? lastError;
    var gotResponse = false;
    for (final query in queries) {
      try {
        final episodes = await _searchBackend(
          backend,
          query.anime,
          query.episode,
        );
        gotResponse = true;
        if (episodes.isNotEmpty) return _SearchOutcome(episodes, null);
      } on DanmakuException catch (error) {
        lastError ??= error;
        break;
      } catch (error) {
        lastError ??= DanmakuException('弹幕搜索失败：$error');
        break;
      }
    }
    return _SearchOutcome(const [], gotResponse ? null : lastError);
  }

  /// 主查询在前，候选按顺序去重；过滤空标题与非法集号。
  static List<DanmakuQuery> _queriesFor(
    String anime,
    int episode,
    List<DanmakuQuery> alternates,
  ) {
    final result = <DanmakuQuery>[];
    final seen = <String>{};
    for (final query in [DanmakuQuery(anime, episode), ...alternates]) {
      final title = query.anime.trim();
      if (title.isEmpty || query.episode <= 0) continue;
      if (!seen.add('$title|${query.episode}')) continue;
      result.add(DanmakuQuery(title, query.episode));
    }
    return result;
  }

  static Future<List<DanmakuEpisode>> _searchBackend(
    DanmakuBackend backend,
    String anime,
    int episode,
  ) async {
    final uri = Uri.parse(
      endpoint('/search/episodes', base: _baseFor(backend)),
    ).replace(queryParameters: {'anime': anime, 'episode': episode.toString()});
    final data = await _getJson(uri, backend);
    final animes = data['animes'] as List<Object?>? ?? const [];
    final result = <DanmakuEpisode>[];
    for (final item in animes) {
      if (item is! Map<String, Object?>) continue;
      final animeTitle = item['animeTitle'] as String? ?? anime;
      final episodes = item['episodes'] as List<Object?>? ?? const [];
      for (final raw in episodes) {
        if (raw is! Map<String, Object?>) continue;
        final id = (raw['episodeId'] as num?)?.toInt();
        if (id == null) continue;
        result.add(
          DanmakuEpisode(
            animeTitle: animeTitle,
            episodeTitle: raw['episodeTitle'] as String? ?? '第 $episode 集',
            episodeId: id,
            backend: backend,
          ),
        );
      }
    }
    return result;
  }

  static Future<List<DanmakuComment>> comments(DanmakuEpisode episode) async {
    final cacheKey = episode.key;
    final cached = _cache[cacheKey];
    if (cached != null) return cached;
    final result = episode.backend == DanmakuBackend.bilibili
        ? await _bilibiliComments(episode.episodeId)
        : await _dandanPlayComments(episode);
    result.sort((a, b) => a.timeSec.compareTo(b.timeSec));
    _cache[cacheKey] = result;
    return result;
  }

  static Future<List<DanmakuComment>> _dandanPlayComments(
    DanmakuEpisode episode,
  ) async {
    // 不带 withRelated：自建服务合并关联集弹幕会显著变慢，
    // 单集弹幕足够，且能避免弱网 / 低配服务器上长时间等待。
    final uri = Uri.parse(
      endpoint('/comment/${episode.episodeId}', base: _baseFor(episode.backend)),
    );
    final data = await _getJson(uri, episode.backend);
    final raw = data['comments'] as List<Object?>? ?? const [];
    final result = <DanmakuComment>[];
    for (final item in raw) {
      if (item is! Map<String, Object?>) continue;
      final text = (item['m'] as String? ?? '').trim();
      if (text.isEmpty) continue;
      final p = (item['p'] as String? ?? '').split(',');
      if (p.length < 3) continue;
      final time = double.tryParse(p[0]);
      final mode = int.tryParse(p[1]) ?? 1;
      final color = int.tryParse(p[2]) ?? 0xFFFFFF;
      if (time == null) continue;
      result.add(
        DanmakuComment(timeSec: time, mode: mode, color: color, text: text),
      );
    }
    return result;
  }

  // ---------------------------------------------------------------------
  // B 站直连
  //
  // 搜索接口需要 buvid3 Cookie，剧集详情与弹幕 XML 不需要（但带上更稳）。
  // 弹幕 XML 固定返回 raw deflate，必须自己解压；p 字段为
  // time,mode,fontsize,color,timestamp,pool,uid,rowid。
  // ---------------------------------------------------------------------

  static const _bilibiliUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';

  static String? _bilibiliCookieCache;

  /// 按剧名搜 B 站番剧/国创，再在完整剧集列表里匹配集号。
  static Future<List<DanmakuEpisode>> _searchBilibili(
    List<DanmakuQuery> queries,
  ) async {
    if (queries.isEmpty) return const [];
    final primary = queries.first;
    final baseTitle = primary.anime.trim();
    if (baseTitle.isEmpty) return const [];

    final seasons = await _bilibiliSearch(baseTitle);
    if (seasons.isEmpty) return const [];

    final arcs = <String>{};
    for (final query in queries.skip(1)) {
      final arc = _bilibiliArc(query.anime, baseTitle);
      if (arc != null) arcs.add(arc);
    }

    final result = <DanmakuEpisode>[];
    final seen = <int>{};
    var checked = 0;
    for (final season in seasons) {
      if (checked >= 6) break;
      final seasonId = (season['season_id'] as num?)?.toInt();
      if (seasonId == null) continue;
      final seasonTitle = _stripHtml(season['title'] as String? ?? baseTitle);
      final originalTitle = _stripHtml(
        season['org_title'] as String? ?? '',
      );
      if (!_bilibiliTitleRelated(baseTitle, seasonTitle) &&
          !_bilibiliTitleRelated(baseTitle, originalTitle)) {
        continue;
      }
      checked++;
      final episodes = await _bilibiliEpisodes(seasonId);
      if (episodes.isEmpty) continue;

      var matched = false;
      void add(_BilibiliEpisode episode) {
        matched = true;
        if (!seen.add(episode.cid)) return;
        result.add(
          DanmakuEpisode(
            animeTitle: seasonTitle.isEmpty ? baseTitle : seasonTitle,
            episodeTitle: episode.displayTitle,
            episodeId: episode.cid,
            backend: DanmakuBackend.bilibili,
          ),
        );
      }

      void matchPool(List<_BilibiliEpisode> pool) {
        if (pool.isEmpty) return;
        // 篇章名确实出现在本季的 long_title 里时，用它过滤绝对集号：
        // 避免文件按篇章编号（第27集）时误命中另一篇章的绝对第 27 集。
        final usesArc = arcs.any(
          (arc) => pool.any((episode) => episode.longTitle.contains(arc)),
        );
        // 1) 篇章内集号：long_title 形如「慕兰之战27」。
        for (final query in queries.skip(1)) {
          final arc = _bilibiliArc(query.anime, baseTitle);
          if (arc == null) continue;
          for (final episode in pool) {
            if (!episode.longTitle.contains(arc)) continue;
            if (episode.lastNumber != query.episode &&
                episode.number != query.episode) {
              continue;
            }
            add(episode);
          }
        }
        // 2) 绝对集号：title == 203。
        for (final episode in pool) {
          if (episode.number != primary.episode) continue;
          if (usesArc &&
              episode.longTitle.isNotEmpty &&
              !arcs.any(episode.longTitle.contains)) {
            continue;
          }
          add(episode);
        }
      }

      // B 站同一集常有「预告」和正片两条记录（预告弹幕很少）。
      // 先只在正片里找；实在找不到再用预告兜底。
      final real = episodes.where((episode) => !episode.isPreview).toList();
      matchPool(real.isEmpty ? episodes : real);
      if (!matched && real.isNotEmpty) matchPool(episodes);
    }
    return result;
  }

  static Future<List<Map<String, Object?>>> _bilibiliSearch(
    String keyword,
  ) async {
    final cached = _bilibiliSearchCache[keyword];
    if (cached != null) return cached;
    final uri = Uri.parse(
      'https://api.bilibili.com/x/web-interface/search/type',
    ).replace(
      queryParameters: {
        'search_type': 'media_bangumi',
        'keyword': keyword,
        'page': '1',
      },
    );
    final data = await _bilibiliJson(uri);
    final code = (data['code'] as num?)?.toInt() ?? -1;
    if (code != 0) {
      throw DanmakuException(
        'B 站搜索失败（${data['message'] ?? code}）',
      );
    }
    final payload = data['data'];
    final raw = payload is Map ? payload['result'] : null;
    final result = <Map<String, Object?>>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map<String, Object?>) result.add(item);
      }
    }
    _bilibiliSearchCache[keyword] = result;
    return result;
  }

  static Future<List<_BilibiliEpisode>> _bilibiliEpisodes(int seasonId) async {
    final cached = _bilibiliSeasonCache[seasonId];
    if (cached != null) return cached;
    final uri = Uri.parse(
      'https://api.bilibili.com/pgc/view/web/season',
    ).replace(queryParameters: {'season_id': '$seasonId'});
    final data = await _bilibiliJson(uri);
    final code = (data['code'] as num?)?.toInt() ?? -1;
    if (code != 0) {
      throw DanmakuException(
        'B 站剧集获取失败（${data['message'] ?? code}）',
      );
    }
    final payload = data['result'];
    final episodes = <_BilibiliEpisode>[];
    if (payload is Map) {
      final raw = payload['episodes'];
      if (raw is List) {
        for (final item in raw) {
          if (item is! Map) continue;
          final cid = (item['cid'] as num?)?.toInt();
          if (cid == null || cid <= 0) continue;
          final title = (item['title'] ?? '').toString().trim();
          final longTitle = (item['long_title'] ?? '').toString().trim();
          final badge = (item['badge'] ?? '').toString().trim();
          episodes.add(
            _BilibiliEpisode(
              cid: cid,
              number: int.tryParse(title) ?? _firstNumber(title),
              title: title,
              longTitle: longTitle,
              badge: badge,
            ),
          );
        }
      }
    }
    _bilibiliSeasonCache[seasonId] = episodes;
    return episodes;
  }

  static Future<List<DanmakuComment>> _bilibiliComments(int cid) async {
    final uri = Uri.parse('https://comment.bilibili.com/$cid.xml');
    final bytes = await _bilibiliGet(uri, includeCookie: false);
    final xml = utf8.decode(bytes, allowMalformed: true);
    final result = <DanmakuComment>[];
    final pattern = RegExp(r'<d p="([^"]*)"[^>]*>(.*?)</d>', dotAll: true);
    for (final match in pattern.allMatches(xml)) {
      final text = _xmlUnescape(match.group(2) ?? '').trim();
      if (text.isEmpty) continue;
      final p = (match.group(1) ?? '').split(',');
      if (p.length < 4) continue;
      final time = double.tryParse(p[0]);
      if (time == null) continue;
      final rawMode = int.tryParse(p[1]) ?? 1;
      final int mode;
      if (rawMode == 4 || rawMode == 5) {
        mode = rawMode;
      } else if ((rawMode >= 1 && rawMode <= 3) || rawMode == 6) {
        // 6 是逆向滚动，当前渲染只会从左往右，按普通滚动处理。
        mode = 1;
      } else {
        // 7 高级 / 8 代码 / 9 BAS：普通文本渲染不了，直接跳过。
        continue;
      }
      final color = int.tryParse(p[3]) ?? 0xFFFFFF;
      result.add(
        DanmakuComment(timeSec: time, mode: mode, color: color, text: text),
      );
    }
    return result;
  }

  static Future<String?> _bilibiliCookie() async {
    if (_bilibiliCookieCache != null) {
      return _bilibiliCookieCache!.isEmpty ? null : _bilibiliCookieCache;
    }
    try {
      final data = await _bilibiliJson(
        Uri.parse('https://api.bilibili.com/x/frontend/finger/spi'),
        includeCookie: false,
      );
      final payload = data['data'];
      final b3 = payload is Map ? payload['b_3'] : null;
      final b4 = payload is Map ? payload['b_4'] : null;
      if (b3 is String && b3.isNotEmpty) {
        _bilibiliCookieCache =
            'buvid3=$b3'
            '${b4 is String && b4.isNotEmpty ? '; buvid4=$b4' : ''}';
      } else {
        _bilibiliCookieCache = '';
      }
    } catch (_) {
      _bilibiliCookieCache = '';
    }
    return _bilibiliCookieCache!.isEmpty ? null : _bilibiliCookieCache;
  }

  static Future<Map<String, Object?>> _bilibiliJson(
    Uri uri, {
    bool includeCookie = true,
  }) async {
    final bytes = await _bilibiliGet(uri, includeCookie: includeCookie);
    final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    if (decoded is! Map<String, Object?>) {
      throw const DanmakuException('B 站接口返回格式异常');
    }
    return decoded;
  }

  static Future<List<int>> _bilibiliGet(
    Uri uri, {
    bool includeCookie = true,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..autoUncompress = false
      ..userAgent = _bilibiliUserAgent;
    final proxy = (proxyAddress ?? '').trim();
    if (proxy.isNotEmpty) {
      client.findProxy = (_) => 'PROXY $proxy';
    }
    try {
      final request = await client.getUrl(uri);
      request.followRedirects = true;
      request.maxRedirects = 5;
      request.headers
        ..set(HttpHeaders.acceptHeader, '*/*')
        ..set(HttpHeaders.refererHeader, 'https://www.bilibili.com/');
      if (includeCookie) {
        final cookie = await _bilibiliCookie();
        if (cookie != null) {
          request.headers.set(HttpHeaders.cookieHeader, cookie);
        }
      }
      final response = await request.close().timeout(
        const Duration(seconds: 25),
      );
      final bytes = await response
          .fold<List<int>>(<int>[], (buffer, chunk) {
            buffer.addAll(chunk);
            return buffer;
          })
          .timeout(const Duration(seconds: 45));
      if (response.statusCode == 412) {
        throw const DanmakuException('B 站接口拒绝了请求（412），请稍后重试');
      }
      if (response.statusCode != 200) {
        throw DanmakuException('B 站请求失败（HTTP ${response.statusCode}）');
      }
      final encoding = response.headers
          .value(HttpHeaders.contentEncodingHeader)
          ?.toLowerCase();
      // 弹幕 XML 固定是 raw deflate；JSON 可能是 gzip / deflate / 明文。
      if (encoding == 'deflate') {
        return ZLibDecoder(raw: true).convert(bytes);
      }
      if (encoding == 'gzip') {
        return GZipCodec().decode(bytes);
      }
      return bytes;
    } on DanmakuException {
      rethrow;
    } on TimeoutException {
      throw const DanmakuException('B 站请求超时');
    } on HandshakeException {
      throw const DanmakuException('B 站 HTTPS 握手失败，请检查证书或代理');
    } on SocketException {
      throw const DanmakuException('无法连接 B 站（网络不通或代理异常）');
    } on HttpException {
      throw const DanmakuException('B 站连接被中断');
    } catch (error) {
      throw DanmakuException('B 站请求失败：$error');
    } finally {
      client.close(force: true);
    }
  }

  /// 从「凡人修仙传 慕兰之战」里剥出「慕兰之战」；不是篇章名时返回 null。
  static String? _bilibiliArc(String queryTitle, String baseTitle) {
    var text = queryTitle.trim();
    final base = baseTitle.trim();
    if (text.isEmpty || text == base) return null;
    if (base.isNotEmpty && text.startsWith(base)) {
      text = text.substring(base.length);
    } else if (base.isNotEmpty && text.contains(base)) {
      // 基名在中间时不硬切，宁可退回绝对集号匹配。
      return null;
    }
    text = text.replaceFirst(RegExp(r'^[\s:：·\-—_之]+'), '').trim();
    if (text.length < 2) return null;
    if (RegExp(
      r'^(第\s*[0-9一二三四五六七八九十]+\s*季|season\s*\d+|s\d{1,2}|'
      r'19\d{2}|20\d{2})$',
      caseSensitive: false,
    ).hasMatch(text)) {
      return null;
    }
    return text;
  }

  /// 搜索结果标题里的 `<em class="keyword">` 等标签会干扰匹配。
  static String _stripHtml(String text) =>
      _xmlUnescape(text.replaceAll(RegExp(r'<[^>]*>'), '').trim());

  static bool _bilibiliTitleRelated(String base, String season) {
    String normalize(String value) => value.toLowerCase().replaceAll(
      RegExp(r'[\s:：·\-—_（）()\[\]【】!！?？.。,，]'),
      '',
    );
    final a = normalize(base);
    final b = normalize(season);
    if (a.isEmpty || b.isEmpty) return false;
    return a.contains(b) || b.contains(a);
  }

  static int? _firstNumber(String text) {
    final match = RegExp(r'\d{1,4}').firstMatch(text);
    return match == null ? null : int.tryParse(match.group(0)!);
  }

  static String _xmlUnescape(String text) {
    if (!text.contains('&')) return text;
    var result = text
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&#39;', "'");
    result = result.replaceAllMapped(
      RegExp(r'&#x([0-9a-fA-F]+);'),
      (match) => String.fromCharCode(int.parse(match.group(1)!, radix: 16)),
    );
    result = result.replaceAllMapped(
      RegExp(r'&#(\d+);'),
      (match) => String.fromCharCode(int.parse(match.group(1)!)),
    );
    // &amp; 必须最后处理，避免把 &amp;lt; 二次解码成 <。
    return result.replaceAll('&amp;', '&');
  }

  static Future<Map<String, Object?>> _getJson(
    Uri uri,
    DanmakuBackend backend,
  ) async {
    if (!configured) {
      throw const DanmakuException('尚未配置弹幕服务，请到 设置 → 弹幕 开启');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..userAgent = 'Framelet/0.1';
    final proxy = (proxyAddress ?? '').trim();
    if (proxy.isNotEmpty) {
      client.findProxy = (_) => 'PROXY $proxy';
    }
    try {
      final request = await client.getUrl(uri);
      // 弹弹play 的 /comment 会 302 到 cas2.dandanplay.net，必须跟随。
      request.followRedirects = true;
      request.maxRedirects = 5;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (backend == DanmakuBackend.dandanplay) {
        final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final signature = base64Encode(
          sha256
              .convert(
                utf8.encode(
                  '$builtinAppId$timestamp${uri.path}$builtinAppSecret',
                ),
              )
              .bytes,
        );
        request.headers
          ..set('X-AppId', builtinAppId)
          ..set('X-Timestamp', timestamp.toString())
          ..set('X-Signature', signature);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 25),
      );
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 45));
      if (response.statusCode != 200) {
        final detail = response.headers.value('X-Error-Message');
        throw DanmakuException(
          '弹幕请求失败（HTTP ${response.statusCode}）'
          '${detail == null ? '' : '：$detail'}',
        );
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, Object?>) {
        throw const DanmakuException('弹幕服务返回格式异常');
      }
      if (decoded['success'] == false) {
        throw DanmakuException(decoded['errorMessage'] as String? ?? '弹幕请求失败');
      }
      return decoded;
    } on DanmakuException {
      rethrow;
    } on TimeoutException {
      throw const DanmakuException('弹幕请求超时');
    } on HandshakeException {
      throw const DanmakuException('弹幕服务 HTTPS 握手失败，请检查证书或代理');
    } on SocketException catch (error) {
      final timedOut = error.message.contains('timed out');
      throw DanmakuException(
        timedOut
            ? '连接弹幕服务超时（网络慢或服务繁忙）'
            : '无法连接弹幕服务（网络不通或服务未启动）',
      );
    } on HttpException {
      // Cloudflare / nginx 在源站超时或重启时会直接断开连接，
      // 表现出来就是 “Connection closed before full header was received”。
      throw const DanmakuException('弹幕服务连接被中断（源站超时或正在重启）');
    } catch (error) {
      throw DanmakuException('弹幕请求失败：$error');
    } finally {
      client.close(force: true);
    }
  }

  /// 兼容多种填法：
  /// - `https://danmu.example.com/<token>`
  /// - `https://danmu.example.com/<token>/api/v2`
  /// - `https://danmu.example.com/<token>/`（末尾斜杠）
  /// - `http://host:7768/api/v1/<token>`（御坂旧写法）
  static String endpoint(String path, {String? base}) {
    var root = (base ?? baseUrl).trim().replaceFirst(RegExp(r'/+$'), '');
    if (root.isEmpty) root = builtinBaseUrl;
    final normalized = root.endsWith('/api/v2') ? root : '$root/api/v2';
    return '$normalized$path';
  }
}

class _SearchOutcome {
  const _SearchOutcome(this.episodes, this.error);

  final List<DanmakuEpisode> episodes;
  final DanmakuException? error;
}

/// B 站剧集：cid 是弹幕接口的 oid，title 通常是绝对集号，
/// long_title 是篇章内标题（例如「慕兰之战27」）。
class _BilibiliEpisode {
  const _BilibiliEpisode({
    required this.cid,
    required this.number,
    required this.title,
    required this.longTitle,
    required this.badge,
  });

  final int cid;
  final int? number;
  final String title;
  final String longTitle;

  /// B 站角标：「预告」「会员」「限免」等。预告条目弹幕很少，优先正片。
  final String badge;

  bool get isPreview => badge.contains('预告');

  /// long_title 里最后一个数字：用来匹配「慕兰之战27」这类篇章内集号。
  int? get lastNumber {
    final source = longTitle.isNotEmpty ? longTitle : title;
    final matches = RegExp(r'\d{1,4}').allMatches(source);
    if (matches.isEmpty) return null;
    return int.tryParse(matches.last.group(0)!);
  }

  String get displayTitle {
    final n = number;
    final head = n == null ? title : '第 $n 话';
    return longTitle.isEmpty ? head : '$head · $longTitle';
  }
}
