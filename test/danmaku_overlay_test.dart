import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/services/danmaku_service.dart';
import 'package:framelet/widgets/danmaku_overlay.dart';

void main() {
  testWidgets('密集短弹幕在播放、窗口缩放和回退后仍从右侧入场', (tester) async {
    final clock = ValueNotifier<double>(14);
    addTearDown(clock.dispose);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1920, 720);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(
          key: boundary,
          child: DanmakuOverlay(
            comments: List.generate(
              800,
              (i) => DanmakuComment(
                timeSec: i / 20,
                mode: 1,
                color: 0xFFFFFF,
                text: 'A',
              ),
            ),
            clock: clock,
            fontSize: 22,
            lifetimeSeconds: 14,
            laneCount: 6,
          ),
        ),
      ),
    );

    Future<void> checkCoverage(double time, double width) async {
      tester.view.physicalSize = Size(width, 720);
      clock.value = time;
      await tester.pump();
      final layer =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final quarters = List.filled(4, false);
      await tester.runAsync(() async {
        final image = await layer.toImage();
        try {
          final pixels = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          for (var y = 0; y < image.height; y++) {
            for (var x = 0; x < image.width; x++) {
              if (pixels.getUint8((y * image.width + x) * 4 + 3) != 0) {
                quarters[x * 4 ~/ image.width] = true;
              }
            }
          }
        } finally {
          image.dispose();
        }
      });
      expect(
        quarters,
        everyElement(isTrue),
        reason: '第 $time 秒，宽 $width，四个区域 $quarters',
      );
    }

    await checkCoverage(14, 1920);
    await checkCoverage(20.5, 1920);
    await checkCoverage(23, 960);
    tester.view.physicalSize = const Size(960, 80);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await checkCoverage(16.25, 1920);
  });

  testWidgets('弹幕层会按 B 站样式绘制当前时间窗口内的彩色弹幕', (tester) async {
    final clock = ValueNotifier<double>(10);
    addTearDown(clock.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: DanmakuOverlay(
            comments: const [
              DanmakuComment(
                timeSec: 9,
                mode: 1,
                color: 0xFFFFFF,
                text: '这是一条测试弹幕',
              ),
              DanmakuComment(
                timeSec: 9,
                mode: 1,
                color: 0xFF0000,
                text: '彩色弹幕',
              ),
              DanmakuComment(
                timeSec: 9,
                mode: 1,
                color: 0x000000,
                text: '黑色弹幕',
              ),
            ],
            clock: clock,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await expectLater(
      find.byType(DanmakuOverlay),
      matchesGoldenFile('goldens/danmaku_overlay.png'),
    );
  });
}
