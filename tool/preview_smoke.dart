// 隐藏播放器截图能力自检：
//   $env:PREVIEW_TEST_VIDEO="C:\path\test.mp4"
//   .\.toolchain\flutter\bin\flutter.bat run -d windows -t tool/preview_smoke.dart --release
//
// 用第二个 Player + 隐藏的 2x2 VideoController 打开视频并 seek，
// 打印每个位置的截图字节数。仅用于开发验证。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const _SmokeApp());
}

class _SmokeApp extends StatefulWidget {
  const _SmokeApp();

  @override
  State<_SmokeApp> createState() => _SmokeAppState();
}

class _SmokeAppState extends State<_SmokeApp> {
  late final Player _player = Player();
  late final VideoController _controller = VideoController(_player);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    final path = Platform.environment['PREVIEW_TEST_VIDEO'];
    if (path == null || path.isEmpty) {
      stdout.writeln('NO_VIDEO');
      exit(2);
    }
    try {
      await _player.setVolume(0);
      final platform = _player.platform;
      if (platform is NativePlayer) {
        await platform.setProperty('http-proxy', '');
        await platform.setProperty('hwdec', 'no');
      }
      await _player.open(Media(Uri.file(path).toString()), play: false);
      await _player.pause();
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(deadline) &&
          _player.state.duration <= Duration.zero) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      stdout.writeln('DURATION ${_player.state.duration}');
      for (final seconds in [1, 10, 20]) {
        await _player.seek(Duration(seconds: seconds));
        await Future<void>.delayed(const Duration(milliseconds: 600));
        final bytes = await _player.screenshot(format: 'image/jpeg');
        stdout.writeln(
          'SHOT $seconds ${bytes?.length ?? 0} bytes '
          'at ${_player.state.position}',
        );
      }
      exit(0);
    } catch (error, stack) {
      stdout.writeln('ERR $error\n$stack');
      exit(1);
    }
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 2,
            height: 2,
            child: Video(
              controller: _controller,
              controls: (state) => const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
  }
}
