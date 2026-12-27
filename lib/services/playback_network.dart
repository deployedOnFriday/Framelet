import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import 'webdav_cache.dart';

/// 速率为字节/秒，码率为比特/秒。剩余时长以当前倍速折算。
class PlaybackNetworkStats {
  const PlaybackNetworkStats({
    required this.speed,
    required this.videoBps,
    required this.averageBps,
    required this.seconds,
    required this.buffering,
    required this.target,
    required this.ready,
    this.diskBytes,
    this.capacity,
  });

  final double? speed;
  final double videoBps, averageBps, seconds, ready;
  final bool buffering;
  final int target;
  final int? diskBytes, capacity;

  String get speedLabel =>
      speed == null ? '—' : '${(speed! / 1000000).toStringAsFixed(2)} MB/s';
  String get bitrateLabel {
    final bps = videoBps > 0 ? videoBps : averageBps;
    if (bps <= 0) return '码率 —';
    return '${videoBps > 0 ? '视频' : '平均'} ${(bps / 1000000).toStringAsFixed(1)} Mbps';
  }

  String get remaining {
    final n = seconds.floor();
    if (n < 60) return '$n 秒';
    return '${n ~/ 60} 分 ${(n % 60).toString().padLeft(2, '0')} 秒';
  }

  String get diskLabel {
    if (diskBytes == null) return '直连';
    return '磁盘 ${(diskBytes! / (1 << 30)).toStringAsFixed(2)} / ${capacity! >> 30} GB';
  }
}

/// 以最近 4 秒实际吞吐和播放消耗的比值选目标。没有下载任务时不把零速当作弱网。
class AdaptiveBuffer {
  AdaptiveBuffer({required this.weak});
  final bool weak;
  final _ratios = <double>[];

  int sample({
    required double? bytesPerSecond,
    required double requiredRate,
    required double waitingSeconds,
    required double rate,
  }) {
    if (bytesPerSecond != null && requiredRate > 0) {
      _ratios.add((bytesPerSecond / requiredRate).clamp(0.0, 5.0));
      if (_ratios.length > 8) _ratios.removeAt(0);
    }
    var seconds = weak ? 12 : 8;
    if (_ratios.length >= 2) {
      final mean = _ratios.reduce((a, b) => a + b) / _ratios.length;
      final low = _ratios.reduce(min);
      if (mean >= 2 && low >= 1.25) {
        seconds = weak ? 6 : 3;
      } else if (mean < 1.15 || low < mean * 0.4) {
        seconds = weak ? 24 : 16;
      }
    }
    // 限制等待，避免带宽持续低于码率时首帧迟迟不出。
    if (waitingSeconds >= (weak ? 15 : 10)) return 2;
    return (seconds * rate).round().clamp(2, 36);
  }

  static double remainingSeconds({
    required double ready,
    required int unread,
    required double averageBytesPerSecond,
    required double remaining,
    required double rate,
  }) {
    final disk = averageBytesPerSecond > 0
        ? unread / averageBytesPerSecond
        : 0.0;
    return (ready + disk).clamp(0.0, max(0.0, remaining)) / rate;
  }
}

/// 每次打开文件单独采样，取消后不再写入复用的 mpv 实例。
class PlaybackNetwork {
  PlaybackNetwork(
    this.player,
    this.stats, {
    required this.cache,
    required this.fileSize,
    required this.adaptive,
    required this.target,
    required this.onFailure,
  }) {
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) => _tick());
  }

  final NativePlayer player;
  final ValueNotifier<PlaybackNetworkStats?> stats;
  final WebDavCache? cache;
  final int fileSize;
  final AdaptiveBuffer? adaptive;
  final VoidCallback onFailure;
  int target;
  late final Timer _timer;
  final _watch = Stopwatch()..start();
  int _lastBytes = 0, _lastMs = 0;
  int? _waitingSince;
  bool _busy = false;

  Future<double?> _read(String property) async {
    if (!_timer.isActive) return null;
    try {
      final v = double.tryParse(await player.getProperty(property));
      return v != null && v.isFinite && v >= 0 ? v : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _tick() async {
    if (_busy || !_timer.isActive) return;
    _busy = true;
    try {
      final disk = cache;
      if (disk != null && disk.failed) {
        _timer.cancel();
        onFailure();
        return;
      }
      final now = _watch.elapsedMilliseconds;
      final total = disk?.downloaded ?? 0;
      final speed = disk == null
          ? await _read('cache-speed')
          : (total - _lastBytes) * 1000 / max(1, now - _lastMs);
      _lastMs = now;
      _lastBytes = total;
      final ready = await _read('demuxer-cache-duration') ?? 0;
      final video = await _read('video-bitrate') ?? 0;
      final duration = player.state.duration.inMilliseconds / 1000;
      final position = player.state.position.inMilliseconds / 1000;
      final size = disk?.length ?? fileSize;
      final average = duration > 0 ? size / duration : 0.0;
      final rate = player.state.rate.clamp(0.5, 3.0);
      final buffering = player.state.buffering;
      if (!_timer.isActive) return;
      if (buffering) {
        _waitingSince ??= now;
      } else {
        _waitingSince = null;
      }
      final next = adaptive?.sample(
        bytesPerSecond:
            disk?.filling == false || (disk == null && speed == 0 && !buffering)
            ? null
            : speed,
        requiredRate: (average > 0 ? average : video / 8) * rate,
        waitingSeconds: (now - (_waitingSince ?? now)) / 1000,
        rate: rate,
      );
      if (next != null && next != target) {
        await player.setProperty('cache-pause-wait', '$next');
        target = next;
      }
      if (!_timer.isActive) return;
      stats.value = PlaybackNetworkStats(
        speed: speed,
        videoBps: video,
        averageBps: average * 8,
        seconds: AdaptiveBuffer.remainingSeconds(
          ready: ready,
          unread: disk?.bufferedBytes ?? 0,
          averageBytesPerSecond: average,
          remaining: duration - position,
          rate: rate,
        ),
        diskBytes: disk?.storedBytes,
        capacity: disk?.capacity,
        ready: ready,
        target: target,
        buffering: buffering,
      );
    } catch (_) {
      // 不支持个别 mpv 属性时不打断播放。
    } finally {
      _busy = false;
    }
  }

  void dispose() => _timer.cancel();
}
