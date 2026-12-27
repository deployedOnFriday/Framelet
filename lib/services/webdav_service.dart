import 'dart:convert';
import 'dart:io';

import 'package:webdav_client/webdav_client.dart' as webdav;

import '../models/media_source.dart';

/// WebDAV 连接与扫描服务。密码只在内存中传递，绝不落日志。
class WebDavService {
  WebDavService._();

  /// 管理页根目录：媒体源配置的「目录」。
  static String rootPathOf(MediaSource source) =>
      _normalizeDirectory(source.address, source.directory);

  /// 管理页路径规范化：保证以 / 开头、去掉结尾多余的 /。
  static String normalizePath(String path) {
    var value = path.trim();
    if (value.isEmpty) return '/';
    if (!value.startsWith('/')) value = '/$value';
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  static String joinPath(String parent, String name) {
    final base = normalizePath(parent);
    final child = name.trim();
    return base == '/' ? '/$child' : '$base/$child';
  }

  static String parentPath(String path) {
    final value = normalizePath(path);
    if (value == '/') return '/';
    final index = value.lastIndexOf('/');
    return index <= 0 ? '/' : value.substring(0, index);
  }

  static final videoExtensions = {
    '.mp4',
    '.mkv',
    '.avi',
    '.mov',
    '.wmv',
    '.flv',
    '.ts',
    '.m2ts',
    '.webm',
    '.rmvb',
    '.rm',
    '.m4v',
    '.mpg',
    '.mpeg',
    '.vob',
  };

  static const _kindKeywords = <MediaKind, List<String>>{
    MediaKind.movie: ['电影', 'movie', 'film'],
    MediaKind.series: ['电视剧', '剧集', '连续剧', 'tv', 'series', 'drama'],
    MediaKind.anime: ['动漫', '动画', '番剧', 'anime', 'animation'],
    MediaKind.variety: ['综艺', 'variety', 'show'],
  };

  /// 视频数量上限，只用于防止误选到超大目录时把内存撑爆；
  /// 目录层级不设上限，整棵树递归（主流媒体库软件的做法）。
  static const maxVideoCount = 20000;

  static const subtitleExtensions = {
    '.srt',
    '.ass',
    '.ssa',
    '.vtt',
    '.sub',
    '.sup',
  };

  /// 本会话内按原始地址记忆的「可用 IPv4 主机」。家宽 IPv6 常见配置
  /// 问题：DNS 同时给 AAAA+A，AAAA 路由不通（浏览器 Happy Eyeballs 自动
  /// 回落所以「网页打得开」），而 Dart HttpClient 顺序尝试会被 IPv6 卡死。
  /// 探测出 IPv6 不通后把主机替换成 IPv4 记在这里，后续所有客户端受益。
  static final Map<String, String> _preferredHost = {};

  /// 建立客户端。uri 规范化：去掉结尾斜杠；命中 IPv4 回落时替换主机。
  static webdav.Client _client(MediaSource source, String password) {
    final raw = source.address.trim().replaceFirst(RegExp(r'/+$'), '');
    final address = _preferredHost[raw] ?? raw;
    final client = webdav.newClient(
      address,
      user: source.username,
      password: password,
      debug: false,
    );
    client.setConnectTimeout(15000);
    client.setSendTimeout(30000);
    client.setReceiveTimeout(30000);
    return client;
  }

  /// 规范化「目录」字段：地址尾段（如 /dav）在目录里被重复填写时
  /// 自动剥掉，避免拼出 /dav/dav 读 404。
  ///
  /// 标准填法：地址 = WebDAV 服务根（AList 为 http://host:5244/dav），
  /// 目录 = 服务根以下的相对路径（/ 或 /夸克网盘/movie）。
  /// （若用户真有一个名为 dav 的挂载目录且地址已含 /dav，此处会
  /// 误纠——比 404 静默 0 条好。）
  static String _normalizeDirectory(String address, String directory) {
    final dir = directory.trim();
    if (dir.isEmpty) return '/';
    final segments = Uri.parse(address.trim()).path
        .split('/')
        .where((s) => s.isNotEmpty);
    final lastSegment = segments.isEmpty ? '' : segments.last.toLowerCase();
    if (lastSegment.isEmpty) return dir;
    final dirSegments = dir.split('/').where((s) => s.isNotEmpty).toList();
    if (dirSegments.isEmpty) return '/';
    if (dirSegments.first.toLowerCase() == lastSegment) {
      dirSegments.removeAt(0);
    }
    final normalized = '/${dirSegments.join('/')}';
    return normalized == '//' ? '/' : normalized;
  }

  /// 列出目录中的文件与文件夹（管理页用，不递归、不过滤扩展名）。
  static Future<List<WebDavEntry>> listDirectory(
    MediaSource source,
    String password,
    String path,
  ) async {
    final target = normalizePath(path);
    try {
      final entries = await _client(source, password).readDir(target);
      final result = <WebDavEntry>[];
      for (final entry in entries) {
        final name = (entry.name ?? '').trim();
        final entryPath = (entry.path ?? '').trim();
        if (name.isEmpty || entryPath.isEmpty) continue;
        result.add(
          WebDavEntry(
            name: name,
            path: normalizePath(entryPath),
            isDir: entry.isDir ?? false,
            sizeBytes: entry.size ?? 0,
            modified: entry.mTime,
          ),
        );
      }
      result.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return result;
    } catch (error) {
      throw StateError(describeManagementError(error, '读取目录'));
    }
  }

  /// 重命名文件/文件夹。newName 只允许名称，不允许带路径分隔符。
  static Future<String> renameEntry(
    MediaSource source,
    String password, {
    required String path,
    required String newName,
    required bool isDir,
  }) async {
    final name = validateEntryName(newName);
    final oldPath = isDir ? _directoryPath(path) : normalizePath(path);
    final parent = parentPath(oldPath);
    final newPath = joinPath(parent, name);
    final target = isDir ? _directoryPath(newPath) : newPath;
    try {
      await _client(source, password).rename(oldPath, target, false);
    } catch (error) {
      throw StateError(describeManagementError(error, '重命名'));
    }
    return newPath;
  }

  /// 删除文件/文件夹（文件夹递归删除）。
  static Future<void> removeEntry(
    MediaSource source,
    String password, {
    required String path,
    required bool isDir,
  }) async {
    final target = isDir ? _directoryPath(path) : normalizePath(path);
    try {
      await _client(source, password).remove(target);
    } catch (error) {
      throw StateError(describeManagementError(error, '删除'));
    }
  }

  /// 在当前目录下新建文件夹。
  static Future<String> createDirectory(
    MediaSource source,
    String password, {
    required String parent,
    required String name,
  }) async {
    final folder = validateEntryName(name);
    final target = joinPath(parent, folder);
    try {
      await _client(source, password).mkdir(target);
    } catch (error) {
      throw StateError(describeManagementError(error, '新建文件夹'));
    }
    return target;
  }

  /// 校验用户输入的文件/文件夹名。
  static String validateEntryName(String raw) {
    final name = raw.trim();
    if (name.isEmpty) throw StateError('名称不能为空');
    if (name == '.' || name == '..') throw StateError('名称不能是 . 或 ..');
    if (RegExp(r'[\\/]').hasMatch(name)) {
      throw StateError('名称不能包含 / 或 \\');
    }
    return name;
  }

  static String _directoryPath(String path) {
    final value = normalizePath(path);
    return value == '/' ? '/' : '$value/';
  }

  /// 管理操作的错误文案：把 HTTP 状态翻译成能看懂的原因。
  static String describeManagementError(Object error, String action) {
    final text = error.toString().toLowerCase();
    if (text.contains('401') || text.contains('unauthorized')) {
      return '$action失败：认证未通过，请重新检查用户名和密码';
    }
    if (text.contains('403') || text.contains('forbidden')) {
      return '$action失败：没有权限（网盘可能只读，或账号没有写入权限）';
    }
    if (text.contains('404')) {
      return '$action失败：目标已不存在，请刷新目录后重试';
    }
    if (text.contains('409')) {
      return '$action失败：同名文件/文件夹已存在，或上级目录不存在';
    }
    if (text.contains('423') || text.contains('locked')) {
      return '$action失败：文件被占用或锁定';
    }
    if (text.contains('507')) {
      return '$action失败：网盘空间不足';
    }
    if (text.contains('timeout') || text.contains('timed out')) {
      return '$action超时，请检查网络后重试';
    }
    return '$action失败：$error';
  }

  /// 测试连接；失败抛 StateError（文案已是人话，调用方原样透传）。
  static Future<void> testConnection(
    MediaSource source,
    String password,
  ) async {
    final directory = _normalizeDirectory(source.address, source.directory);
    // 直接对媒体目录做 PROPFIND：同时验证连通性与认证，
    // 兼容「地址填主机、媒体目录填 /dav」的网盘填法。
    try {
      await _client(source, password).readDir(directory);
      return;
    } catch (error) {
      final text = error.toString().toLowerCase();
      if (text.contains('401') ||
          text.contains('unauthorized') ||
          text.contains('auth')) {
        throw StateError(
          '认证未通过（服务器返回 401）：请确认用户名与密码。'
          'AList 需在「用户管理」给账号勾选 WebDAV 读取权限，'
          'WebDAV 地址为 http://主机:5244/dav（浏览器打开的 :5244 是'
          '网页界面，与 WebDAV 认证无关）。',
        );
      }
      if (text.contains('404')) {
        throw StateError(
          '目录不存在（服务器返回 404）：请检查地址尾段与「目录」'
          '是否重复填写（例如地址已含 /dav，目录里又填了 /dav）。',
        );
      }

      // 网络/超时类错误：做 TCP 层探测，区分 IPv6 失联与整机不可达
      final probe = await _probeHost(source.address.trim());
      switch (probe) {
        case 'ipv6-broken':
          final ipv4 = await _firstIpv4(source.address.trim());
          if (ipv4 != null) {
            // 记住 IPv4 回落并重试一次（仅 http 可安全替换主机）
            final uri = Uri.parse(source.address.trim());
            if (uri.scheme != 'https') {
              _preferredHost[source.address.trim()] = ipv4;
              try {
                await _client(source, password).readDir(directory);
                return;
              } catch (retryError) {
                final retryText = retryError.toString().toLowerCase();
                if (retryText.contains('401') ||
                    retryText.contains('unauthorized') ||
                    retryText.contains('auth')) {
                  throw StateError(
                    '已连接成功但认证未通过（401）：请确认用户名与密码。'
                    'AList 需在「用户管理」给账号勾选 WebDAV 读取权限。',
                  );
                }
                throw StateError(
                  '服务器 IPv6 不可达，已自动改用 IPv4（$ipv4）仍失败：'
                  '$retryError',
                );
              }
            }
          }
          throw StateError(
            '服务器 IPv6 地址不通、IPv4 可达，但当前线路无法直接改用。'
            '可在 hosts 里把域名指向 IPv4，或换用 http 地址重试。',
          );
        case 'tcp-dead':
          final uri = Uri.tryParse(source.address.trim());
          final host = uri?.host ?? source.address.trim();
          final port = (uri?.port == 0 || uri?.port == null)
              ? (uri?.scheme == 'https' ? 443 : 80)
              : uri!.port;
          throw StateError(
            '无法建立 TCP 连接（$host:$port）：服务器未开机、端口未放行'
            '或被当前网络拦截。浏览器能打开网页界面，不代表 WebDAV '
            '端口对当前网络可达。',
          );
      }
      rethrow;
    }
  }

  /// TCP 探测：分别尝试 IPv6/IPv4 各一条，返回
  /// 'ipv6-broken'（v6 不通 v4 通）/ 'tcp-dead'（都不通）/ 'tcp-ok'。
  static Future<String> _probeHost(String address) async {
    final uri = Uri.tryParse(address);
    final host = uri?.host ?? '';
    if (host.isEmpty) return 'tcp-ok';
    final port = (uri!.port == 0)
        ? (uri.scheme == 'https' ? 443 : 80)
        : uri.port;
    List<InternetAddress> addrs;
    try {
      addrs = await InternetAddress.lookup(host)
          .timeout(const Duration(seconds: 6));
    } catch (_) {
      return 'tcp-dead';
    }
    Future<bool> probeIp(InternetAddress a) =>
        Socket.connect(a, port, timeout: const Duration(seconds: 4))
            .then((s) {
              s.destroy();
              return true;
            })
            .catchError((_) => false);
    final v6 = addrs.where((a) => a.type == InternetAddressType.IPv6).toList();
    final v4 = addrs.where((a) => a.type == InternetAddressType.IPv4).toList();
    final v6ok = v6.isEmpty ? null : await probeIp(v6.first);
    final v4ok = v4.isEmpty ? null : await probeIp(v4.first);
    if (v4ok == true && v6ok == false) return 'ipv6-broken';
    if (v4ok == false && v6ok != true) return 'tcp-dead';
    return 'tcp-ok';
  }

  static Future<String?> _firstIpv4(String address) async {
    final uri = Uri.tryParse(address);
    final host = uri?.host ?? '';
    if (host.isEmpty) return null;
    try {
      final addrs = await InternetAddress.lookup(host)
          .timeout(const Duration(seconds: 6));
      for (final a in addrs) {
        if (a.type == InternetAddressType.IPv4) return a.address;
      }
    } catch (_) {}
    return null;
  }

  /// 递归扫描视频文件，返回扁平列表。
  ///
  /// 分类规则：路径上第一段命中关键词的目录决定分类；未命中的默认按电影处理。
  static Future<ScanResult> scan(
    MediaSource source,
    String password, {
    void Function(String message)? onProgress,
    int maxVideos = maxVideoCount,
  }) async {
    final client = _client(source, password);
    final videos = <ScannedVideo>[];
    final failedDirectories = <String>[];
    var truncated = false;
    String? truncationReason;
    final root = _normalizeDirectory(source.address, source.directory);
    final visited = <String>{};

    String rootFailure(String cause) =>
        '无法读取 WebDAV 目录 $root：$cause。'
        '常见原因：① 地址已含 /dav 时「目录」里不要再填 /dav；'
        '② 账号或密码不对；③ 服务端未开启 WebDAV。';

    // 队列元素：目录路径、已确定分类（null=待定）
    final queue = <(String, MediaKind?)>[(root, null)];

    while (queue.isNotEmpty) {
      final (dirPath, kind) = queue.removeAt(0);
      final key = dirPath.toLowerCase();
      if (visited.contains(key)) continue;
      visited.add(key);

      onProgress?.call('正在读取 $dirPath');
      final List<webdav.File> entries;
      try {
        entries = await client.readDir(dirPath);
      } catch (error) {
        if (dirPath == root) {
          // 根目录读失败：整次扫描失败，上层保留上次成功快照。
          throw StateError(rootFailure('$error'));
        }
        // 子目录失败：记录失败目录，进入部分完成路径，暂缓推断删除。
        failedDirectories.add(dirPath);
        onProgress?.call('跳过无法读取的目录 $dirPath：$error');
        continue;
      }

      for (final entry in entries) {
        final name = entry.name;
        final path = entry.path;
        if (name == null || path == null || name.isEmpty || path.isEmpty) {
          // 返回体缺字段时不能当作空目录，按失败处理以保护现有索引。
          throw StateError(
            'WebDAV 返回的目录条目缺少名称或路径，已中止本次扫描以保护现有媒体库',
          );
        }

        if (entry.isDir ?? false) {
          if (isSystemFolder(name)) continue;
          final childKind = kind ?? matchKind(name);
          queue.add((path, childKind));
          continue;
        }
        if (!isVideoFile(name)) continue;
        // 花絮/预告不在此处丢弃：聚合与详情页会把它们单独分区展示
        // （集数只统计正片，海报墙不会混入花絮）
        if (videos.length >= maxVideos) {
          truncated = true;
          truncationReason =
              '已达到扫描上限 $maxVideos 个文件，停止深入（建议拆分媒体源）';
          onProgress?.call(truncationReason);
          break;
        }
        videos.add(
          ScannedVideo(
            sourceId: source.id,
            path: path,
            title: cleanTitle(name),
            kind: resolveKind(name, kind),
            sizeBytes: entry.size ?? 0,
            modified: entry.mTime,
          ),
        );
      }
      if (truncated) break;
    }

    return ScanResult(
      videos: videos,
      truncated: truncated,
      failedDirectories: failedDirectories,
      truncationReason: truncationReason,
    );
  }

  static bool isVideoFile(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return false;
    return videoExtensions.contains(name.substring(dot).toLowerCase());
  }

  static bool isSubtitleFile(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return false;
    return subtitleExtensions.contains(name.substring(dot).toLowerCase());
  }

  /// 查找同一目录下与视频同名的外挂字幕。
  static Future<List<String>> discoverSubtitles(
    MediaSource source,
    String password,
    String videoPath,
  ) async {
    final client = _client(source, password);
    final parent = videoPath.contains('/')
        ? videoPath.substring(0, videoPath.lastIndexOf('/'))
        : '/';
    final List<webdav.File> entries;
    try {
      entries = await client.readDir(parent.isEmpty ? '/' : parent);
    } catch (_) {
      return const [];
    }
    final videoStem = _stemOf(videoPath);
    final result = <String>[];
    for (final entry in entries) {
      if (entry.isDir ?? false) continue;
      final name = entry.name ?? '';
      final path = entry.path ?? '';
      if (path.isEmpty || !isSubtitleFile(name)) continue;
      if (!_subtitleMatches(videoStem, _stemOf(name))) continue;
      result.add(path);
    }
    result.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return result;
  }

  static String _stemOf(String path) {
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    return (dot > 0 ? name.substring(0, dot) : name).toLowerCase();
  }

  static bool _subtitleMatches(String videoStem, String subtitleStem) {
    if (subtitleStem == videoStem) return true;
    return subtitleStem.startsWith('$videoStem.') ||
        subtitleStem.startsWith('${videoStem}_') ||
        subtitleStem.startsWith('$videoStem-');
  }

  /// 文件名/标题是否含集数标记（S01E13、E13、EP13、第13集、1x13）。
  ///
  /// 这是判断「剧集 vs 电影」最可靠的信号，优先于目录名。
  static bool looksLikeEpisode(String name) {
    final lower = name.toLowerCase();
    return RegExp(r'[sS]\d{1,2}[eE]\d{1,3}').hasMatch(lower) ||
        RegExp(r'\b[eE][pP]?\d{1,3}\b').hasMatch(lower) ||
        RegExp(r'\b\d{1,2}[xX]\d{1,3}\b').hasMatch(lower) ||
        RegExp(r'第\s*\d{1,4}\s*[集期话]').hasMatch(name) ||
        RegExp(r'\bepisode\s*\d{1,3}\b', caseSensitive: false).hasMatch(lower);
  }

  /// 标题本身就是一个纯集数（如 "14"、"03"），常见于 `14 4K.mp4`、`1.mkv`。
  static bool looksLikeBareEpisode(String title) =>
      RegExp(r'^\d{1,3}\s*[~\-_.]*\s*$').hasMatch(title.trim());

  /// 花絮类文件：片头片尾、预告、特辑等，不应作为正片条目。
  static bool isExtraFile(String name) {
    final lower = name.toLowerCase();
    const extras = [
      '片头',
      '片尾',
      '预告',
      '花絮',
      '特辑',
      '彩蛋',
      '幕后',
      '制作特辑',
      '精编',
      '集结篇',
      '回顾',
      'trailer',
      'teaser',
      'sample',
      'nced',
      'ncop',
      'featurette',
      'extra',
      'preview',
      'interview',
      'making',
      'opening',
      'ending',
      'creditless',
      'clean opening',
      'clean ending',
      '主题曲',
      '片头曲',
      '片尾曲',
    ];
    final base = cleanTitle(name).toLowerCase();
    for (final extra in extras) {
      if (base.contains(extra) || lower.contains(extra)) return true;
    }
    // OP / ED / PV / CM 只认「[OP]」「OP01」「ED 2」这类写法，
    // 不能把 Ed Wood、Red 之类的正常片名误判成花絮。
    final abbreviated =
        RegExp(
          r'[\[\(（](op|ed|pv|cm)[\]\)）]',
          caseSensitive: false,
        ).hasMatch(base) ||
        RegExp(
          r'(^|[^a-z])(op|ed|pv|cm)[\s._-]*\d{1,3}([^a-z]|$)',
          caseSensitive: false,
        ).hasMatch(base) ||
        const {'op', 'ed', 'pv', 'cm'}.contains(base);
    if (abbreviated) {
      return true;
    }
    return false;
  }

  /// 强花絮标记：即使孤立成组也能确定不是正片（片头/片尾/NCOP 等）。
  ///
  /// 与 [isExtraFile] 分开是为了避免把《Interview》《Extras》这类
  /// 正常片名单文件误删——这些弱关键词只在同目录还有正片时才当花絮。
  static bool isDefiniteExtraFile(String name) {
    final lower = name.toLowerCase();
    const strong = [
      '片头',
      '片尾',
      '预告',
      '花絮',
      '特辑',
      '彩蛋',
      '幕后',
      '制作特辑',
      '主题曲',
      '片头曲',
      '片尾曲',
      'ncop',
      'nced',
      'creditless',
    ];
    final base = cleanTitle(name).toLowerCase();
    for (final extra in strong) {
      if (base.contains(extra) || lower.contains(extra)) return true;
    }
    return false;
  }

  /// NAS / 系统自动生成的目录，里面只有缩略图或回收站内容，扫描时直接跳过。
  static bool isSystemFolder(String name) {
    final text = name.toLowerCase().trim();
    if (text.isEmpty) return false;
    const folders = {
      '@eadir',
      '@recently-snapshot',
      '@recycle',
      '#recycle',
      '#snapshot',
      r'$recycle.bin',
      'system volume information',
      'lost+found',
    };
    return folders.contains(text);
  }

  /// 花絮目录：整目录只放片头片尾、预告、特辑等，不应被聚合成影片。
  static bool isExtraFolder(String name) {
    final text = name.toLowerCase().trim();
    if (text.isEmpty) return false;
    final normalized = text
        .replaceAll(RegExp(r'[\[\]()（）._\-\s]+'), ' ')
        .trim();
    const folders = [
      '片头片尾',
      '片头',
      '片尾',
      '花絮',
      '特典',
      '特辑',
      '预告',
      '彩蛋',
      '幕后',
      '制作特辑',
      '主题曲',
      'extras',
      'extra',
      'featurettes',
      'featurette',
      'trailers',
      'trailer',
      'samples',
      'ncop',
      'nced',
      'opening',
      'ending',
      'creditless',
    ];
    for (final folder in folders) {
      // 中文目录直接包含判断；英文目录按完整单词匹配，避免
      // 「Extraordinary」这类正常片名被 "extra" 误伤。
      final ascii = RegExp(r'^[a-z&]+$').hasMatch(folder);
      if (ascii) {
        if (normalized == folder ||
            RegExp('^${RegExp.escape(folder)}\\s*\\d{1,3}\$')
                .hasMatch(normalized)) {
          return true;
        }
      } else if (text.contains(folder)) {
        return true;
      }
    }
    return false;
  }

  /// 综合目录名与文件名判定分类。
  ///
  /// 规则：
  /// 1. 目录名已明确为动漫/综艺/电视剧 → 沿用（这些分类不会有歧义）
  /// 2. 文件名含集数标记（S01E13）或本身就是集数（14）→ 电视剧
  /// 3. 其余按目录名，最后兜底电影
  static MediaKind resolveKind(String fileName, MediaKind? dirKind) {
    if (dirKind != null &&
        dirKind != MediaKind.movie &&
        dirKind != MediaKind.series) {
      return dirKind;
    }
    // 注意用原始文件名判断：cleanTitle 会把 ".S01E13" 当作扩展名截掉
    if (looksLikeEpisode(fileName)) return MediaKind.series;
    if (looksLikeBareEpisode(cleanTitle(fileName))) return MediaKind.series;
    return dirKind ?? MediaKind.movie;
  }

  /// 目录名 -> 分类；不匹配返回 null。
  static MediaKind? matchKind(String name) {
    final lower = name.toLowerCase();
    for (final entry in _kindKeywords.entries) {
      for (final keyword in entry.value) {
        if (lower.contains(keyword)) return entry.key;
      }
    }
    return null;
  }

  /// 构造可直接播放的文件 URL。
  ///
  /// 注意：webdav_client 返回的 path 已是解码后的明文（中文、空格、方括号原样），
  /// 只在这里统一编码；再手动 decode 会在文件名含 % 时抛 Illegal percent encoding。
  static Uri playUrl(MediaSource source, String filePath) {
    final base = Uri.parse(source.address.trim());
    final baseSegments = base.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList();
    final fileSegments = filePath
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .toList();
    // 扫描得到的路径是相对地址根目录的；重建 URL 时必须保留地址里的
    // 路径前缀（如 AList 的 /dav），否则会请求到网页界面而不是文件。
    // 同时兼容旧数据里路径已重复带上该前缀的情况。
    if (baseSegments.isNotEmpty && fileSegments.isNotEmpty) {
      final leading = fileSegments.take(baseSegments.length).toList();
      final repeatsBase =
          leading.length == baseSegments.length &&
          List.generate(
            baseSegments.length,
            (i) => leading[i].toLowerCase() == baseSegments[i].toLowerCase(),
          ).every((same) => same);
      if (repeatsBase) {
        fileSegments.removeRange(0, baseSegments.length);
      } else if (fileSegments.first.toLowerCase() ==
          baseSegments.last.toLowerCase()) {
        fileSegments.removeAt(0);
      }
    }
    return Uri(
      scheme: base.scheme.isEmpty ? 'http' : base.scheme,
      host: base.host,
      port: base.port,
      pathSegments: [...baseSegments, ...fileSegments],
      query: base.hasQuery ? base.query : null,
    );
  }

  /// Basic 认证头，供播放器以 HTTP 头方式访问 WebDAV 文件。
  static String authHeader(String username, String password) {
    final raw = utf8.encode('$username:$password');
    return 'Basic ${base64Encode(raw)}';
  }

  static final _ipv4Pattern = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');

  /// 把域名解析成 IPv4 再播放。
  ///
  /// 很多家庭宽带/域名会同时解析出 IPv6，但 IPv6 实际不通；
  /// Dart 与 libmpv 都会优先尝试 IPv6 并长时间等待超时，表现为黑屏卡住。
  /// 这里只取 IPv4 地址，同时返回原 Host，以便服务器正常识别虚拟主机。
  static Future<({Uri url, String? hostHeader})> resolvePlayUrl(
    MediaSource source,
    String filePath,
  ) async {
    final base = playUrl(source, filePath);
    // HTTPS 需要保留原域名用于 TLS 握手及证书验证。
    if (base.scheme == 'https' || _ipv4Pattern.hasMatch(base.host)) {
      return (url: base, hostHeader: null);
    }
    try {
      final addresses = await InternetAddress.lookup(
        base.host,
        type: InternetAddressType.IPv4,
      ).timeout(const Duration(seconds: 5));
      if (addresses.isNotEmpty) {
        final hostHeader = base.port == 80
            ? base.host
            : '${base.host}:${base.port}';
        return (
          url: base.replace(host: addresses.first.address),
          hostHeader: hostHeader,
        );
      }
    } catch (_) {
      // 解析失败时退回域名直连。
    }
    return (url: base, hostHeader: null);
  }

  /// 文件名 -> 展示标题：去扩展名、去常见压制标签。
  static String cleanTitle(String fileName) {
    fileName = fileName.replaceAll(
      RegExp(r'\s*\{tmdbid-\d+\}\s*', caseSensitive: false),
      ' ',
    );
    // 记录第一个方括号段（[消失的爱人][2014]… 整名都在括号里的兜底）
    final bracket = RegExp(r'[\[【]([^\]】]{2,30})[\]】]')
        .firstMatch(fileName)
        ?.group(1);
    // 书名号与残缺括号当分隔符
    fileName = fileName
        .replaceAll('《', ' ')
        .replaceAll('》', ' ')
        .replaceAll('】', ' ')
        .replaceAll('【', ' ');
    // 「No.14｜」类编号前缀与防屏蔽竖线
    fileName = fileName
        .replaceAll(RegExp(r'^\s*No\.?\d*\s*[｜|]?\s*'), '')
        .replaceAll('丨', '');
    final dot = fileName.lastIndexOf('.');
    var title = dot > 0 ? fileName.substring(0, dot) : fileName;
    // 去双重扩展名（Movie.mkv.torrent → Movie）。
    // 但末尾 token 像集数标记（E01/EP01/纯数字）时必须保留：
    // 旧版会把 Whirlwind.Girl.E01 的 ".E01" 当扩展名剥掉，
    // 同目录所有文件的标题都退化成 "Whirlwind.Girl"，集号解析随之失效
    final trailing = RegExp(r'\.([0-9A-Za-z]{2,4})$').firstMatch(title);
    if (trailing != null && !_isEpisodeToken(trailing.group(1)!)) {
      title = title.substring(0, trailing.start);
    }
    // 网盘目录名常把年份、语言、杜比和「全30集」直接粘在片名后。
    // 先去掉明确是年份的括号，再清掉这些发布标签；不要整段删除括号，
    // 否则「玩具总动员（上）」这类真正的片名会被误伤。
    title = title
        .replaceAll(
          RegExp(r'[（(]\s*(19|20)\d{2}\s*[）)]', caseSensitive: false),
          ' ',
        )
        .replaceAll(RegExp(r'[\[\]【】]'), ' ')
        .trim();
    title = title
        .replaceAll(
          RegExp(
            r'[-.\s]*(1080p|720p|2160p|4k|8k|x264|x265|h\.?264|h\.?265|hevc|aac|flac|bluray|web-?dl|webrip|hdtv|remux|hdr10?\+?|hdr|dv|dolby|atmos|ddp?\d{1,2}(\.1)?|dd\+|imax|10bits?|8bits?|50fps|60fps|120fps|60帧|120帧|高码|高码率|hq|sdr)[-.\s]*',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(
          RegExp(
            r'(全集|完整版|全\d{1,4}集|共\d{1,4}集|完结|已完结|杜比视界|杜比全景声|杜比音效|国粤双语|国粤|国语|粤语|双语|中字|中英字幕|简繁|简体|繁体|内封|内嵌|外挂|无损|原盘|蓝光)',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'^[\s._\-~～]+|[\s._\-~～]+$'), '')
        .trim();
    if (title.isEmpty && bracket != null && bracket.trim().isNotEmpty) {
      title = bracket.trim();
    }
    return title.isEmpty ? fileName : title;
  }

  /// 末尾 token 是否像集数标记：E01、EP01、01、001、S01E01。
  static bool _isEpisodeToken(String token) =>
      RegExp(r'^([eE][pP]?\d{1,3}|[sS]\d{1,2}[eE]\d{1,3}|\d{1,4})$')
          .hasMatch(token);
}

/// WebDAV 目录中的一项（管理页展示与操作使用）。
class WebDavEntry {
  const WebDavEntry({
    required this.name,
    required this.path,
    required this.isDir,
    this.sizeBytes = 0,
    this.modified,
  });

  final String name;
  final String path;
  final bool isDir;
  final int sizeBytes;
  final DateTime? modified;
}
