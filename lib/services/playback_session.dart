import '../models/media_source.dart';

/// 一次播放会话的身份：序号 + 媒体源 ID + 路径。
///
/// 每次发起新的播放操作（打开、切集、重试）都会立即生成新的序号，
/// 异步的字幕、弹幕、地址探测与错误提示只有会话仍为当前时才允许回写。
class PlaybackSession {
  const PlaybackSession({
    required this.sequence,
    required this.sourceId,
    required this.path,
  });

  final int sequence;
  final String sourceId;
  final String path;

  @override
  String toString() => 'PlaybackSession#$sequence($sourceId:$path)';
}

/// 播放会话序号管理器，纯逻辑便于单测。
class PlaybackSessionTracker {
  int _sequence = 0;
  PlaybackSession? _active;

  int get sequence => _sequence;

  PlaybackSession? get active => _active;

  /// 开始新会话：立即递增序号并替换当前会话。
  PlaybackSession begin(ScannedVideo video) {
    final session = PlaybackSession(
      sequence: ++_sequence,
      sourceId: video.sourceId,
      path: video.path,
    );
    _active = session;
    return session;
  }

  bool isCurrent(PlaybackSession? session) =>
      session != null && _active != null && session.sequence == _active!.sequence;

  bool matchesVideo(PlaybackSession session, ScannedVideo video) =>
      session.sourceId == video.sourceId && session.path == video.path;

  /// 结束会话：旧会话的清理逻辑只能结束自己，不能清掉后来者。
  void end(PlaybackSession session) {
    if (isCurrent(session)) _active = null;
  }

  /// 页面销毁时取消全部在途会话。
  void cancelAll() {
    _active = null;
  }
}

/// 字幕自动恢复守卫：同一集内一旦用户手动选择字幕，尚未返回的自动恢复
/// 结果不得再覆盖播放器与偏好。
class SubtitleRestoreGuard {
  int _manualGeneration = 0;

  int get manualGeneration => _manualGeneration;

  int snapshot() => _manualGeneration;

  void markManual() {
    _manualGeneration++;
  }

  bool canApply({
    required int snapshot,
    required bool restored,
    required bool sessionCurrent,
  }) =>
      !restored && sessionCurrent && snapshot == _manualGeneration;
}

/// 自动连播守卫：防止 completed 事件重复触发导致一次连播多集。
class AdvanceOnceGuard {
  bool _busy = false;

  bool get busy => _busy;

  bool tryBegin() {
    if (_busy) return false;
    _busy = true;
    return true;
  }

  void end() {
    _busy = false;
  }
}
