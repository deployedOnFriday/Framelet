import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/playback_network.dart';
import 'package:framelet/services/playback_preferences.dart';
import 'package:framelet/widgets/playback_network_bar.dart';

void main() {
  final prefs = PlaybackPreferences.instance;
  const webDav = MediaSourceKind.webdav;
  final otherSources = MediaSourceKind.values.where((kind) => kind != webDav);

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await prefs.load();
  });

  testWidgets('播放统计在桌面和手机显示，退出会话后清空', (tester) async {
    final stats = ValueNotifier<PlaybackNetworkStats?>(null);
    addTearDown(stats.dispose);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 720);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              const Expanded(child: Text('影片')),
              PlaybackNetworkBar(stats: stats),
            ],
          ),
        ),
      ),
    );
    stats.value = const PlaybackNetworkStats(
      speed: 2500000,
      videoBps: 16000000,
      averageBps: 20000000,
      seconds: 83.5,
      buffering: false,
      target: 8,
      ready: 17,
      diskBytes: 1 << 30,
      capacity: 5 << 30,
    );
    await tester.pump();
    expect(find.text('2.50 MB/s'), findsOneWidget);
    expect(find.text('视频 16.0 Mbps'), findsOneWidget);
    expect(find.text('磁盘 1.00 / 5 GB'), findsOneWidget);
    tester.view.physicalSize = const Size(320, 640);
    await tester.pump();
    expect(find.text('缓冲约 1 分 23 秒'), findsOneWidget);
    expect(tester.takeException(), isNull);
    stats.value = null;
    await tester.pump();
    expect(find.text('2.50 MB/s'), findsNothing);
  });

  test('WebDAV 默认不启动后台预览，其他源仍可抽帧', () {
    expect(prefs.canGeneratePreviews(webDav), isFalse);
    for (final source in otherSources) {
      expect(prefs.canGeneratePreviews(source), isTrue);
    }
  });

  test('手动启用或关闭 WebDAV 后台预览后重新加载仍生效', () async {
    for (final enabled in [true, false]) {
      await prefs.setWebDavBackgroundPreviews(enabled);
      prefs.webDavBackgroundPreviews = !enabled;
      await prefs.load();
      expect(prefs.canGeneratePreviews(webDav), enabled);
    }
  });

  test('磁盘限额和统计设置可保存，非法档位不生效', () async {
    expect(prefs.webDavDiskGb, 5);
    expect(prefs.adaptiveBuffer, isTrue);
    for (final size in PlaybackPreferences.diskOptions) {
      await prefs.setWebDavDiskGb(size);
      await prefs.setWebDavDiskGb(50);
      await prefs.setAdaptiveBuffer(false);
      await prefs.setShowNetworkStats(false);
      await prefs.load();
      expect(prefs.webDavDiskGb, size);
      expect(prefs.adaptiveBuffer, isFalse);
      expect(prefs.showNetworkStats, isFalse);
    }
  });

  test('动态预缓冲随网速波动、倍速和等待时长调整', () {
    final b = AdaptiveBuffer(weak: false);
    int sample(double? speed, {double rate = 1, double wait = 0}) => b.sample(
      bytesPerSecond: speed,
      requiredRate: 1000 * rate,
      waitingSeconds: wait,
      rate: rate,
    );
    expect(sample(3000), 8);
    expect(sample(3000), 3);
    expect(sample(null), 3);
    expect(sample(200), 16);
    expect(sample(200, rate: 2), 32);
    expect(sample(200, wait: 11), 2);
    for (var i = 0; i < 8; i++) {
      sample(3000);
    }
    expect(sample(3000), 3);
  });

  test('缓冲时间按倍速折算，不超出剩余片长', () {
    double seconds(double left) => AdaptiveBuffer.remainingSeconds(
      ready: 10,
      unread: 60000,
      averageBytesPerSecond: 1000,
      remaining: left,
      rate: 2,
    );
    expect(seconds(300), 35);
    expect(seconds(12), 6);
  });

  test('关闭动态预缓冲后保留标准和自定义档的原有行为', () async {
    await prefs.setAdaptiveBuffer(false);
    for (final mode in [NetworkCacheMode.standard, NetworkCacheMode.custom]) {
      await prefs.setNetworkCacheMode(mode);
      expect(prefs.bufferingProperties(webDav), {
        'cache-pause-wait': '3',
        'cache-pause-initial': 'no',
      });
    }
  });

  test('WebDAV 弱网档提前缓冲，切回其他源时复位共享播放器', () async {
    await prefs.setNetworkCacheMode(NetworkCacheMode.weak);
    final properties = prefs.bufferingProperties(webDav);
    expect(properties['cache-pause-initial'], 'yes');
    expect(properties['cache-pause-wait'], '12');
    for (final source in otherSources) {
      expect(prefs.bufferingProperties(source), {
        'cache-pause-wait': '1',
        'cache-pause-initial': 'no',
      });
    }
  });
}
