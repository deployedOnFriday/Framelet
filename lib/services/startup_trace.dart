import 'dart:io';

import 'package:flutter/foundation.dart';

/// 启动阶段计时点：数据库打开、迁移、视频解码、首帧与首个可操作页面。
///
/// 使用单调时钟（Stopwatch），只记录相对启动的毫秒数，不包含账户或媒体路径。
class StartupTrace {
  StartupTrace._();

  static final StartupTrace instance = StartupTrace._();

  final Stopwatch _stopwatch = Stopwatch();
  final Map<String, int> _marks = {};

  bool get started => _stopwatch.isRunning;

  Map<String, int> get marks => Map.unmodifiable(_marks);

  void start() {
    _marks.clear();
    _stopwatch
      ..reset()
      ..start();
  }

  void reset() {
    _stopwatch
      ..stop()
      ..reset();
    _marks.clear();
  }

  /// 记录一个计时点（微秒），同名计时点保留第一次出现的时间。
  void mark(String name) {
    if (!_stopwatch.isRunning) {
      _stopwatch.start();
    }
    _marks.putIfAbsent(name, () => _stopwatch.elapsedMicroseconds);
  }

  int? microsOf(String name) => _marks[name];

  double? millisOf(String name) {
    final micros = _marks[name];
    return micros == null ? null : micros / 1000;
  }

  String report() {
    if (_marks.isEmpty) return '启动计时：无数据';
    final buffer = StringBuffer('启动计时（ms，相对启动）：\n');
    for (final entry in _marks.entries) {
      buffer.writeln(
        '  ${entry.key.padRight(22)} ${(entry.value / 1000).toStringAsFixed(1)}',
      );
    }
    final visible = millisOf('first_visible');
    final interactive = millisOf('first_interactive');
    if (visible != null && interactive != null) {
      buffer.writeln(
        '  首次可见→首屏可操作     '
        '${(interactive - visible).toStringAsFixed(1)}',
      );
    }
    return buffer.toString().trimRight();
  }

  /// 把报告追加到临时目录，便于真机对比（失败不影响启动）。
  void dumpToFile() {
    try {
      File(
        '${Directory.systemTemp.path}/framelet_startup.log',
      ).writeAsStringSync(
        '${DateTime.now().toIso8601String()}\n${report()}\n\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
      // 写日志失败不影响应用。
    }
  }

  /// 诊断用：输出到调试日志。
  void log() {
    debugPrint(report());
  }
}
