import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// 单会话环形文件，只绑定回环地址。mpv 在 [base, tail) 内跳转无需回源。
/// 播放器读到 cursor，后台继续预取到容量上限，按需淘汰已读区间。
class WebDavCache {
  WebDavCache._(
    this._source,
    this._headers,
    this.capacity,
    this._dir,
    this._server,
    this._writer,
    this.length,
    this._validator,
  ) {
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(24, (_) => random.nextInt(256)),
    );
    final ext =
        RegExp(r'\.[a-zA-Z0-9]{1,8}$').firstMatch(_source.path)?[0] ?? '';
    url = Uri.http('127.0.0.1:${_server.port}', '/$token$ext');
    _server.listen(_handle, onError: (Object _) => _fail());
  }

  final Uri _source;
  final Map<String, String> _headers;
  final Directory _dir;
  final HttpServer _server;
  final RandomAccessFile _writer;
  final String? _validator;
  final int capacity;
  final int length;
  late final Uri url;
  int _base = 0, _tail = 0, _cursor = 0, _origin = 0;
  int _generation = 0, _requestId = 0;
  int _downloaded = 0;
  bool _closed = false;
  bool _failed = false;
  HttpClient? _client;
  Future<void> _pump = Future.value();
  Completer<void>? _signal;
  Future<void> get _changed => (_signal ??= Completer<void>()).future;
  final _readers = <Future<void>>{};

  int get downloaded => _downloaded;
  int get bufferedBytes => max(0, _tail - _cursor);
  int get storedBytes => _tail - _base;
  bool get complete => _tail == length;
  bool get failed => _failed;
  bool get filling => !complete && !_closed && !_failed && !_full;

  static const _timeout = Duration(seconds: 10);
  static final _range = RegExp(r'^bytes=(\d*)-(\d*)$');
  static final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  static HttpClient _newClient() => HttpClient()
    ..autoUncompress = false
    ..connectionTimeout = const Duration(seconds: 6)
    ..findProxy = (_) => 'DIRECT';

  // 不向其他主机转发认证信息。重定向或不支持 Range 时走原播放路径。
  static Future<HttpClientResponse> _request(
    HttpClient client,
    Uri uri,
    Map<String, String> headers,
    int start,
    int end,
    String? validator,
  ) async {
    final req = await client.getUrl(uri);
    req.followRedirects = false;
    headers.forEach(req.headers.set);
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    if (validator != null) req.headers.set('If-Range', validator);
    return req.close();
  }

  static RegExpMatch? _rangeOf(HttpClientResponse response) {
    if (response.statusCode != 206) return null;
    return _contentRange.firstMatch(
      response.headers.value('content-range') ?? '',
    );
  }

  static Future<WebDavCache?> open(
    Uri source,
    Map<String, String> headers, {
    required int capacity,
    required Directory root,
  }) async {
    if (capacity < 1) return null;
    final client = _newClient();
    Directory? dir;
    RandomAccessFile? file;
    HttpServer? server;
    try {
      final response = await _request(
        client,
        source,
        headers,
        0,
        0,
        null,
      ).timeout(const Duration(seconds: 7));
      final range = _rangeOf(response);
      if (range == null || range[1] != '0' || range[2] != '0') return null;
      final size = int.parse(range[3]!);
      if (size <= 0) return null;
      final etag = response.headers.value('etag');
      final validator = etag != null && etag.startsWith('"') ? etag : null;
      client.close(force: true);
      await root.create(recursive: true);
      // 意外退出后只回收专用目录中的旧会话文件。
      await for (final item in root.list(followLinks: false)) {
        if (item is! Directory ||
            !item.path
                .split(Platform.pathSeparator)
                .last
                .startsWith('stream-')) {
          continue;
        }
        try {
          final old = File('${item.path}/video.tmp');
          if (DateTime.now().difference(await old.lastModified()).inHours >=
              24) {
            await old.delete();
            await item.delete();
          }
        } on FileSystemException {
          // 文件仍被使用或已清理。
        }
      }
      dir = await root.createTemp('stream-');
      file = await File('${dir.path}/video.tmp').open(mode: FileMode.write);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      return WebDavCache._(
        source,
        Map.of(headers),
        capacity,
        dir,
        server,
        file,
        size,
        validator,
      );
    } catch (_) {
      await server?.close(force: true);
      await file?.close();
      if (dir != null) await _remove(dir);
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _remove(Directory dir) async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows 可能短暂锁定文件，下次启动回收。
    }
  }

  void _notify() {
    _signal?.complete();
    _signal = null;
  }

  void _fail() {
    _failed = true;
    _notify();
  }

  // 等一小段旧数据可淘汰再续传，避免每读几 KB 就重新请求。
  int get _batch => min(16 << 20, max(1, capacity ~/ 8));
  bool get _full => capacity - bufferedBytes < min(_batch, length - _tail);

  void _seek(int offset) {
    _cursor = offset;
    if (_generation == 0 || offset < _base || offset > _tail) {
      final generation = ++_generation;
      _client?.close(force: true);
      // 从文件头复用空间，避免跳到片尾时创建数 GB 的空洞。
      _origin = _base = _tail = offset;
      _pump = _pump.then((_) => _fill(generation));
    }
    _notify();
  }

  Future<void> _fill(int generation) async {
    bool current() => !_closed && !_failed && generation == _generation;
    if (!current()) return;
    var failures = 0;
    final client = _newClient();
    _client = client;
    try {
      while (current()) {
        if (complete || _full) {
          await _changed;
          continue;
        }
        final start = _tail;
        final end = min<int>(
          length,
          start + min<int>(128 << 20, capacity - bufferedBytes),
        );
        try {
          final response = await _request(
            client,
            _source,
            _headers,
            start,
            end - 1,
            _validator,
          ).timeout(_timeout);
          if (!current()) break;
          final range = _rangeOf(response);
          if (range == null ||
              int.parse(range[1]!) != start ||
              int.parse(range[2]!) >= end ||
              int.parse(range[3]!) != length) {
            _fail();
            break;
          }
          final limit = int.parse(range[2]!) + 1;
          await _writer.setPosition((start - _origin) % capacity);
          await for (final bytes in response.timeout(_timeout)) {
            if (!current()) break;
            if (_tail + bytes.length > limit) {
              throw const HttpException('Range overflow');
            }
            _downloaded += bytes.length;
            var offset = 0;
            while (offset < bytes.length && current()) {
              // 读者可能已经回退到原本准备淘汰的区间。
              while (current() && bufferedBytes == capacity) {
                await _changed;
              }
              if (!current()) break;
              final physical = (_tail - _origin) % capacity;
              final count = min(
                bytes.length - offset,
                min(capacity - physical, capacity - bufferedBytes),
              );
              _base = max(_base, _tail + count - capacity);
              if (physical == 0) await _writer.setPosition(0);
              await _writer.writeFrom(bytes, offset, offset + count);
              if (!current()) break;
              _tail += count;
              offset += count;
              _notify();
            }
          }
          if (_tail != limit) throw const HttpException('Incomplete range');
          failures = 0;
        } on FileSystemException {
          if (current()) _fail();
        } catch (_) {
          if (!current()) break;
          // 只重试尚未落盘的部分。
          if (++failures > 2) {
            _fail();
            break;
          }
          await Future<void>.delayed(Duration(milliseconds: 250 * failures));
        }
      }
    } finally {
      client.close(force: true);
    }
  }

  (int, int)? _parseRange(String? header) {
    if (header == null) return (0, length);
    final m = _range.firstMatch(header.trim());
    if (m == null) return null;
    final first = int.tryParse(m[1]!);
    final last = int.tryParse(m[2]!);
    if (first == null) {
      if (m[1]!.isNotEmpty || last == null || last == 0) return null;
      return (max(0, length - last), length);
    }
    final end = last == null || last >= length - 1 ? length : last + 1;
    return first >= end ? null : (first, end);
  }

  void _handle(HttpRequest request) {
    final read = _serve(request);
    _readers.add(read);
    unawaited(read.whenComplete(() => _readers.remove(read)));
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    RandomAccessFile? reader;
    try {
      if (_closed ||
          request.uri.path != url.path ||
          !['GET', 'HEAD'].contains(request.method)) {
        response.statusCode = 404;
        return;
      }
      final header = request.headers.value('range');
      final range = _parseRange(header);
      if (range == null) {
        response.statusCode = 416;
        response.headers.set('Content-Range', 'bytes */$length');
        return;
      }
      final (start, end) = range;
      response.headers.set('Accept-Ranges', 'bytes');
      response.headers.set('Cache-Control', 'no-store');
      response.headers.contentType = ContentType.binary;
      response.contentLength = end - start;
      if (header != null) {
        response.statusCode = 206;
        response.headers.set(
          'Content-Range',
          'bytes $start-${end - 1}/$length',
        );
      }
      if (request.method == 'HEAD') return;
      // 单路播放器跳转后旧请求立即让路。
      final id = ++_requestId;
      bool active() => !_closed && id == _requestId;
      _seek(start);
      reader = await File('${_dir.path}/video.tmp').open();
      final bytes = Uint8List(min(end - start, 128 << 10));
      while (active() && _cursor < end) {
        if (_cursor == _tail) {
          if (_failed) break;
          await _changed;
          continue;
        }
        final pos = (_cursor - _origin) % capacity;
        final count = min(
          min(end - _cursor, bufferedBytes),
          min(bytes.length, capacity - pos),
        );
        await reader.setPosition(pos);
        final n = await reader.readInto(bytes, 0, count);
        if (!active()) break;
        if (n <= 0) throw const FileSystemException('Cache read failed');
        response.add(Uint8List.sublistView(bytes, 0, n));
        await response.flush();
        if (!active()) break;
        _cursor += n;
        _notify();
      }
    } on FileSystemException {
      if (!_closed) _fail();
    } catch (_) {
      // seek、切集时 mpv 会主动断开尚未结束的 Range。
    } finally {
      await reader?.close();
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _client?.close(force: true);
    _notify();
    await _server.close(force: true);
    await _pump;
    await Future.wait(_readers.toList());
    await _writer.close();
    await _remove(_dir);
  }
}
