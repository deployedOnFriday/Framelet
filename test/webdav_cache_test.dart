import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/services/webdav_cache.dart';

void main() {
  const capacity = 256 * 1024;
  final bytes = Uint8List.fromList(
    List.generate(capacity * 5 + 837, (i) => (i * 19 + i ~/ 251) % 256),
  );
  late HttpServer server;
  late Directory root;
  late HttpClient player;
  late Uri source;
  WebDavCache? cache;
  final offsets = <int>[];
  bool ignoreRange = false;
  bool truncate = false;
  bool stall = false;
  late Completer<void> resume;

  setUp(() async {
    resume = Completer();
    offsets.clear();
    ignoreRange = truncate = stall = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = await Directory.systemTemp.createTemp('framelet-test-');
    player = HttpClient()..findProxy = (_) => 'DIRECT';
    source = Uri.http('127.0.0.1:${server.port}', '/dav/夸克加速/movie.mkv');
    server.listen((request) async {
      final response = request.response;
      try {
        if (request.headers.value('authorization') != 'Basic test') {
          response.statusCode = 401;
          return;
        }
        if (ignoreRange) return;
        final range = request.headers.value('range')!.substring(6).split('-');
        final start = int.parse(range.first);
        final end = min(int.parse(range.last) + 1, bytes.length);
        response.statusCode = 206;
        response.headers.set(
          'Content-Range',
          'bytes $start-${end - 1}/${bytes.length}',
        );
        if (end > 1) {
          offsets.add(start);
          if (stall && start == 0) await resume.future;
        }
        final cut = truncate && end > 1 && start == 0 ? 34567 : end;
        response.add(bytes.sublist(start, cut));
      } catch (_) {
        // 请求被 seek 中断。
      } finally {
        try {
          await response.close();
        } catch (_) {}
      }
    });
  });
  tearDown(() async {
    if (!resume.isCompleted) resume.complete();
    player.close(force: true);
    await cache?.close();
    cache = null;
    await server.close(force: true);
    expect(await root.list().isEmpty, isTrue);
    await root.delete();
  });

  Future<WebDavCache?> open() async => cache = await WebDavCache.open(
    source,
    {'Authorization': 'Basic test'},
    capacity: capacity,
    root: root,
  );

  Future<List<int>> read(String? range, {int status = 206, Uri? url}) async {
    final req = await player.getUrl(url ?? cache!.url);
    if (range != null) req.headers.set('range', range);
    final res = await req.close().timeout(const Duration(seconds: 4));
    expect(res.statusCode, status);
    return res
        .fold<List<int>>([], (a, b) => a..addAll(b))
        .timeout(const Duration(seconds: 5));
  }

  test('循环覆盖多轮后数据仍逐字节一致，磁盘不超过上限', () async {
    final c = (await open())!;
    expect(c.url.toString(), isNot(contains('夸克')));
    expect(await read(null, status: 200), bytes);
    expect(c.downloaded, bytes.length);
    expect(c.storedBytes, capacity);
    final dir = await root.list().single;
    expect(await File('${dir.path}/video.tmp').length(), capacity);
    expect(await read('bytes=-1234'), bytes.sublist(bytes.length - 1234));
    expect(c.downloaded, bytes.length);
  });

  test('读完一小段后继续预取，命中缓存不回源，跨区间从目标位置开始', () async {
    final c = (await open())!;
    expect(await read('bytes=0-511'), bytes.sublist(0, 512));
    for (var i = 0; i < 100 && c.storedBytes < capacity; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(c.storedBytes, capacity);
    expect(await read('bytes=65536-69999'), bytes.sublist(65536, 70000));
    expect(offsets.where((n) => n == 65536), isEmpty);
    expect(await read('bytes=900000-900200'), bytes.sublist(900000, 900201));
    expect(offsets, contains(900000));
    expect(await read('bytes=15-55'), bytes.sublist(15, 56));
  });

  test('上游返回部分数据后断流，从缺口续传', () async {
    truncate = true;
    await open();
    expect(await read('bytes=0-90000'), bytes.sublist(0, 90001));
    expect(offsets, contains(34567));
  });

  test('拖动到未缓存区间时无需等待旧下载恢复', () async {
    stall = true;
    await open();
    final first = read('bytes=0-65535').catchError((_) => <int>[]);
    while (offsets.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await read('bytes=900000-900099'), bytes.sublist(900000, 900100));
    resume.complete();
    await first;
  });

  test('拒绝未知地址、非法区间，HEAD 只返回文件信息', () async {
    final c = (await open())!;
    await read(null, status: 404, url: c.url.replace(path: '/other'));
    await read('bytes=999999999-', status: 416);
    final res = await (await player.headUrl(c.url)).close();
    expect(res.contentLength, bytes.length);
    await res.drain<void>();
    expect(offsets, isEmpty);
  });

  test('服务器不支持分段读取时交还给原播放器', () async {
    ignoreRange = true;
    expect(await open(), isNull);
  });
}
