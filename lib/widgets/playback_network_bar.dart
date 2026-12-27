import 'package:flutter/material.dart';

import '../services/playback_network.dart';

/// 仅刷新这一小块区域，避免采样触发视频和弹幕层重建。
class PlaybackNetworkBar extends StatelessWidget {
  const PlaybackNetworkBar({super.key, required this.stats});
  final ValueNotifier<PlaybackNetworkStats?> stats;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PlaybackNetworkStats?>(
      valueListenable: stats,
      builder: (context, value, _) {
        if (value == null) return const SizedBox.shrink();
        final width = MediaQuery.sizeOf(context).width;
        final compact = width < 700;
        final accent = value.buffering
            ? const Color(0xFFFFCA76)
            : const Color(0xFF82E2C1);
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: width * (compact ? 0.64 : 0.57),
          ),
          child: Tooltip(
            message: '${value.diskLabel}\n剩余时间按当前倍速估算，含内存和磁盘中未播放的数据',
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xB31A1E25),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: Colors.white12),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: DefaultTextStyle(
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.white,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.south_rounded, size: 15, color: accent),
                        const SizedBox(width: 4),
                        Text(value.speedLabel),
                        const Text(
                          '   ·   ',
                          style: TextStyle(color: Colors.white54),
                        ),
                        Text(value.bitrateLabel),
                        const Text(
                          '   ·   ',
                          style: TextStyle(color: Colors.white54),
                        ),
                        Text(
                          '缓冲约 ${value.remaining}',
                          style: TextStyle(color: accent),
                        ),
                        if (width >= 1000) ...[
                          const Text(
                            '   ·   ',
                            style: TextStyle(color: Colors.white54),
                          ),
                          Text(
                            value.diskLabel,
                            style: const TextStyle(color: Colors.white70),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
