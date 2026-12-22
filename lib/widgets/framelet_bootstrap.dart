import 'package:flutter/material.dart';

import '../app.dart';
import '../core/theme/app_theme.dart';
import '../core/utils/device_profile.dart';
import '../services/media_library.dart';
import '../services/playback_history.dart';
import '../services/playback_preferences.dart';
import '../services/startup_trace.dart';
import '../services/theme_controller.dart';

/// 启动外壳：先显示载入界面，初始化完成后再进入应用主界面。
///
/// 明确区分「正在载入」「载入失败（可重试）」与加载完成后的「空媒体库」，
/// 初始化完成前不会启动定时同步或写入默认数据。
class FrameletBootstrap extends StatefulWidget {
  const FrameletBootstrap({this.initialize, this.onReady, super.key});

  /// 测试可注入自定义初始化流程。
  final Future<void> Function()? initialize;

  /// 首屏就绪后的回调（例如启动诊断任务）。
  final VoidCallback? onReady;

  @override
  State<FrameletBootstrap> createState() => _FrameletBootstrapState();
}

class _FrameletBootstrapState extends State<FrameletBootstrap> {
  bool _loading = true;
  Object? _error;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      StartupTrace.instance.mark('first_visible');
    });
    _start();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  Future<void> _start() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final initialize = widget.initialize ?? _defaultInitialize;
      await initialize();
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = null;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        StartupTrace.instance.mark('first_frame');
        StartupTrace.instance.mark('first_interactive');
        StartupTrace.instance.log();
        if (const bool.fromEnvironment('FRAMELET_STARTUP_LOG')) {
          StartupTrace.instance.dumpToFile();
        }
        widget.onReady?.call();
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error;
      });
    }
  }

  static Future<void> _defaultInitialize() async {
    StartupTrace.instance.mark('initialize_start');
    await DeviceProfile.instance.detect();
    StartupTrace.instance.mark('device_profile');
    await MediaLibrary.instance.load();
    StartupTrace.instance.mark('library_loaded');
    // 初始化成功后才开始定时扫描，避免加载中触发自动同步。
    MediaLibrary.instance.startAutoScan();
    await PlaybackHistory.instance.load();
    StartupTrace.instance.mark('history_loaded');
    await PlaybackPreferences.instance.load();
    await ThemeController.instance.load();
    StartupTrace.instance.mark('preferences_loaded');
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return _BootstrapMaterial(
        child: Scaffold(
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.error_outline_rounded,
                      size: 52,
                      color: Colors.redAccent,
                    ),
                    const SizedBox(height: 18),
                    const Text(
                      '媒体库载入失败',
                      key: ValueKey('bootstrap-error'),
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '$_error',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 13, height: 1.6),
                    ),
                    const SizedBox(height: 22),
                    FilledButton.icon(
                      key: const ValueKey('bootstrap-retry'),
                      onPressed: _start,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('重试'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    if (_loading) {
      return const _BootstrapMaterial(
        child: Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 36,
                  height: 36,
                  child: CircularProgressIndicator(strokeWidth: 3),
                ),
                SizedBox(height: 18),
                Text(
                  '正在载入媒体库…',
                  key: ValueKey('bootstrap-loading'),
                  style: TextStyle(fontSize: 14),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return const FrameletApp();
  }
}

/// 启动阶段的主题外壳：沿用应用浅色/深色主题，避免闪白。
class _BootstrapMaterial extends StatelessWidget {
  const _BootstrapMaterial({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '拾帧 - Framelet',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: ThemeController.instance.value,
      home: child,
    );
  }
}
