import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/services/framelet_store.dart';
import 'package:framelet/services/media_library.dart';
import 'package:framelet/services/playback_history.dart';
import 'package:framelet/services/startup_trace.dart';
import 'package:framelet/widgets/app_shell.dart';
import 'package:framelet/widgets/framelet_bootstrap.dart';

import 'support/memory_credential_store.dart';

void main() {
  test('启动计时记录各阶段并可输出报告', () {
    final trace = StartupTrace.instance;
    trace.reset();
    expect(trace.report(), contains('无数据'));
    trace.start();
    trace.mark('db_open_start');
    trace.mark('db_open_end');
    trace.mark('videos_decode_start');
    trace.mark('videos_decode_end');
    trace.mark('first_visible');
    trace.mark('first_interactive');
    expect(trace.microsOf('db_open_start'), isNotNull);
    expect(trace.microsOf('videos_decode_end'), greaterThanOrEqualTo(0));
    final report = trace.report();
    expect(report, contains('db_open_start'));
    expect(report, contains('videos_decode_end'));
    expect(report, contains('首次可见'));
    trace.reset();
  });

  testWidgets('M10：启动界面区分正在载入、载入失败与可重试，不误报空库', (tester) async {
    final library = MediaLibrary(
      store: MemoryCredentialStore(),
      db: MemoryFrameletStore(),
    )..autoScrapeAfterScan = false;
    await library.load();
    MediaLibrary.instanceForTesting = library;
    final history = PlaybackHistory.withStore(
      MemoryFrameletStore(),
      store: MemoryCredentialStore(),
    );
    await history.load();
    PlaybackHistory.instanceForTesting = history;

    final first = Completer<void>();
    final second = Completer<void>();
    var attempts = 0;
    Future<void> initialize() {
      attempts++;
      return attempts == 1 ? first.future : second.future;
    }

    await tester.pumpWidget(FrameletBootstrap(initialize: initialize));
    await tester.pump();

    // 正在载入：不显示空媒体库文案。
    expect(find.byKey(const ValueKey('bootstrap-loading')), findsOneWidget);
    expect(find.text('媒体库还是空的'), findsNothing);

    first.completeError(StateError('数据库损坏'));
    await tester.pump();
    await tester.pump();

    // 载入失败：显示错误和重试入口，而不是空库。
    expect(find.byKey(const ValueKey('bootstrap-error')), findsOneWidget);
    expect(find.textContaining('数据库损坏'), findsOneWidget);
    expect(find.byKey(const ValueKey('bootstrap-retry')), findsOneWidget);
    expect(find.text('媒体库还是空的'), findsNothing);
    expect(find.byType(AppShell), findsNothing);

    await tester.tap(find.byKey(const ValueKey('bootstrap-retry')));
    await tester.pump();
    expect(find.byKey(const ValueKey('bootstrap-loading')), findsOneWidget);
    expect(attempts, 2);

    second.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(AppShell), findsOneWidget);
    expect(find.text('媒体库还是空的'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
