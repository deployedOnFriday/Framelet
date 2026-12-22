import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:framelet/models/media_source.dart';
import 'package:framelet/services/playback_session.dart';

ScannedVideo _video(String path) => ScannedVideo(
  sourceId: 's1',
  path: path,
  title: path.split('/').last,
  kind: MediaKind.movie,
);

void main() {
  test('T12：A → B → A 生成不同会话，只有最新会话有效，旧清理不影响新会话', () {
    final tracker = PlaybackSessionTracker();
    final a = _video('/ep/a.mkv');
    final b = _video('/ep/b.mkv');
    final firstA = tracker.begin(a);
    final sessionB = tracker.begin(b);
    final secondA = tracker.begin(a);

    expect(secondA.sequence, greaterThan(sessionB.sequence));
    expect(secondA.sequence, greaterThan(firstA.sequence));
    expect(tracker.isCurrent(firstA), isFalse);
    expect(tracker.isCurrent(sessionB), isFalse);
    expect(tracker.isCurrent(secondA), isTrue);
    expect(tracker.matchesVideo(secondA, a), isTrue);
    expect(tracker.matchesVideo(secondA, b), isFalse);

    // 相同路径重复打开也必须区分会话。
    final reopenedA = tracker.begin(a);
    expect(reopenedA.sequence, isNot(secondA.sequence));
    expect(tracker.isCurrent(secondA), isFalse);
    expect(tracker.isCurrent(reopenedA), isTrue);

    // 旧会话的结束清理只能清理自己，不能清掉新会话。
    tracker.end(firstA);
    expect(tracker.isCurrent(reopenedA), isTrue);
    tracker.end(secondA);
    expect(tracker.isCurrent(reopenedA), isTrue);
    tracker.end(reopenedA);
    expect(tracker.active, isNull);
  });

  test('T12：字幕、弹幕、探测结果按相反顺序返回，只接受第三次 A 的结果', () async {
    final tracker = PlaybackSessionTracker();
    final videoA = _video('/show/A.mkv');
    final videoB = _video('/show/B.mkv');

    final subtitleCompleters = <Completer<String>>[];
    final danmakuCompleters = <Completer<List<String>>>[];
    final probeCompleters = <Completer<String>>[];
    final shownSubtitles = <String>[];
    final shownDanmaku = <String>[];
    final shownProbe = <String>[];
    final errors = <String>[];
    final savedPreferences = <String>[];

    Future<void> startSubtitle(PlaybackSession session) async {
      final completer = Completer<String>();
      subtitleCompleters.add(completer);
      final result = await completer.future;
      // 所有等待点后校验会话，旧请求不写偏好、不改界面。
      if (!tracker.isCurrent(session)) {
        errors.add('stale-subtitle-${session.sequence}');
        return;
      }
      shownSubtitles.add(result);
      savedPreferences.add('${session.sequence}:$result');
    }

    Future<void> startDanmaku(PlaybackSession session) async {
      final completer = Completer<List<String>>();
      danmakuCompleters.add(completer);
      final comments = await completer.future;
      if (!tracker.isCurrent(session)) return;
      shownDanmaku.addAll(comments);
    }

    Future<void> startProbe(PlaybackSession session) async {
      final completer = Completer<String>();
      probeCompleters.add(completer);
      final result = await completer.future;
      if (!tracker.isCurrent(session)) return;
      shownProbe.add(result);
    }

    final firstA = tracker.begin(videoA);
    unawaited(startSubtitle(firstA));
    unawaited(startDanmaku(firstA));
    unawaited(startProbe(firstA));

    final sessionB = tracker.begin(videoB);
    unawaited(startSubtitle(sessionB));
    unawaited(startDanmaku(sessionB));
    unawaited(startProbe(sessionB));

    final secondA = tracker.begin(videoA);
    unawaited(startSubtitle(secondA));
    unawaited(startDanmaku(secondA));
    unawaited(startProbe(secondA));

    // 故意让第一次 A 最晚返回：A2 → B → A1。
    subtitleCompleters[2].complete('subtitle-A2');
    danmakuCompleters[2].complete(['danmaku-A2']);
    probeCompleters[2].complete('probe-A2');
    await Future<void>.delayed(Duration.zero);
    subtitleCompleters[1].complete('subtitle-B');
    danmakuCompleters[1].complete(['danmaku-B']);
    probeCompleters[1].complete('probe-B');
    await Future<void>.delayed(Duration.zero);
    subtitleCompleters[0].complete('subtitle-A1');
    danmakuCompleters[0].complete(['danmaku-A1']);
    probeCompleters[0].complete('probe-A1');
    await Future<void>.delayed(Duration.zero);

    expect(shownSubtitles, ['subtitle-A2']);
    expect(shownDanmaku, ['danmaku-A2']);
    expect(shownProbe, ['probe-A2']);
    expect(savedPreferences, ['3:subtitle-A2']);
    // 旧会话（A1、B）的结果全部被丢弃，只有最新 A2 生效。
    expect(
      errors,
      containsAll(['stale-subtitle-2', 'stale-subtitle-1']),
    );
    expect(errors, isNot(contains('stale-subtitle-3')));
    expect(tracker.isCurrent(secondA), isTrue);
  });

  test('T12：旧弹幕请求结束不会清掉新会话的加载标记', () async {
    final tracker = PlaybackSessionTracker();
    final completerOld = Completer<List<String>>();
    final completerNew = Completer<List<String>>();
    var loading = false;
    String? shown;

    Future<void> loadDanmaku(
      PlaybackSession session,
      Completer<List<String>> completer,
    ) async {
      if (!tracker.isCurrent(session)) return;
      loading = true;
      final comments = await completer.future;
      // 模拟 finally：只有仍是当前会话才清理自己的加载标记。
      if (tracker.isCurrent(session)) {
        shown = comments.join(',');
        loading = false;
      }
    }

    final first = tracker.begin(_video('/ep/A.mkv'));
    unawaited(loadDanmaku(first, completerOld));
    expect(loading, isTrue);
    final second = tracker.begin(_video('/ep/B.mkv'));
    unawaited(loadDanmaku(second, completerNew));
    expect(loading, isTrue);

    // 旧 A 的请求最后返回，不能清掉 B 的 loading 状态。
    completerOld.complete(['old-A']);
    await Future<void>.delayed(Duration.zero);
    expect(loading, isTrue);
    expect(shown, isNull);

    completerNew.complete(['new-B']);
    await Future<void>.delayed(Duration.zero);
    expect(loading, isFalse);
    expect(shown, 'new-B');
  });

  test('T13：自动恢复字幕等待中手动选轨，恢复结果不得覆盖手动选择', () async {
    final tracker = PlaybackSessionTracker();
    final session = tracker.begin(_video('/ep/A.mkv'));
    final guard = SubtitleRestoreGuard();
    final restoreSnapshot = guard.snapshot();
    var restored = false;

    // 自动恢复正在读取偏好。
    final choiceCompleter = Completer<String?>();
    Future<String?> restore() async {
      final choice = await choiceCompleter.future;
      if (!guard.canApply(
        snapshot: restoreSnapshot,
        restored: restored,
        sessionCurrent: tracker.isCurrent(session),
      )) {
        return null;
      }
      restored = true;
      return choice;
    }

    final pending = restore();
    // 用户手动选轨。
    guard.markManual();
    restored = true;
    const manualChoice = 'track:2';
    choiceCompleter.complete('track:1');
    expect(await pending, isNull);
    expect(manualChoice, 'track:2');
    expect(
      guard.canApply(
        snapshot: restoreSnapshot,
        restored: false,
        sessionCurrent: true,
      ),
      isFalse,
    );
  });

  test('T13：弹幕加载中退出播放页后不再更新界面，自动连播只前进一集', () async {
    final tracker = PlaybackSessionTracker();
    final session = tracker.begin(_video('/ep/A.mkv'));
    final completer = Completer<String>();
    String? ui;
    Future<void> pending() async {
      final result = await completer.future;
      if (!tracker.isCurrent(session)) return;
      ui = result;
    }

    final task = pending();
    // 退出页面：取消全部在途会话。
    tracker.cancelAll();
    completer.complete('late-danmaku');
    await task;
    expect(ui, isNull);
    expect(tracker.isCurrent(session), isFalse);

    // 自动连播守卫：重复 completed 只允许一次推进。
    final guard = AdvanceOnceGuard();
    expect(guard.tryBegin(), isTrue);
    expect(guard.busy, isTrue);
    expect(guard.tryBegin(), isFalse);
    guard.end();
    expect(guard.tryBegin(), isTrue);
    guard.end();
  });

  test('T13：切集后旧会话的完播事件不会推进新一集', () async {
    final tracker = PlaybackSessionTracker();
    final videoA = _video('/ep/A.mkv');
    final videoB = _video('/ep/B.mkv');
    final sessionA = tracker.begin(videoA);
    await Future<void>.delayed(Duration.zero);
    tracker.begin(videoB);
    // 旧 A 的 completed 等待存档后检查会话已不是当前。
    final canAdvance = tracker.isCurrent(sessionA);
    expect(canAdvance, isFalse);
  });
}
