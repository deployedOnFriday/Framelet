import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/theme/app_theme.dart';
import '../models/media_source.dart';
import '../services/jellyfin_service.dart';
import '../services/media_library.dart';
import '../services/playback_preferences.dart';
import '../services/scraper_service.dart';
import '../services/smb_service.dart';
import '../services/theme_controller.dart';
import '../services/update_service.dart';
import '../widgets/match_dialog.dart';
import 'webdav_browser_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage>
    with AutomaticKeepAliveClientMixin {
  static const tabs = ['常规', '媒体源', '播放', '刮削', '弹幕', '关于'];
  int _selectedTab = 1;

  final _tmdbKeyController = TextEditingController();
  final _proxyController = TextEditingController();
  final _danmakuBaseUrlController = TextEditingController();
  final _cacheMaxController = TextEditingController();
  final _cacheBackController = TextEditingController();
  final _cacheReadaheadController = TextEditingController();
  bool _scrapeFieldsFilled = false;
  bool _danmakuFieldsFilled = false;
  bool _diagnosing = false;
  bool _clearingCache = false;

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(30, 28, 30, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('设置', style: Theme.of(context).textTheme.headlineLarge),
          const SizedBox(height: 6),
          Text('管理拾帧的媒体来源与播放偏好', style: TextStyle(color: context.colors.muted)),
          const SizedBox(height: 22),
          Wrap(
            spacing: 8,
            children: [
              for (var i = 0; i < tabs.length; i++)
                ChoiceChip(
                  key: ValueKey('settings-tab-$i'),
                  label: Text(tabs[i]),
                  selected: _selectedTab == i,
                  onSelected: (_) => setState(() => _selectedTab = i),
                  selectedColor: context.colors.primarySoft,
                  backgroundColor: context.colors.surface,
                  side: BorderSide(
                    color: _selectedTab == i
                        ? context.colors.primary.withValues(alpha: 0.25)
                        : context.colors.border,
                  ),
                  labelStyle: TextStyle(
                    color: _selectedTab == i
                        ? context.colors.primary
                        : context.colors.muted,
                    fontWeight: _selectedTab == i
                        ? FontWeight.w600
                        : FontWeight.w400,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 24),
          Expanded(child: _buildContent()),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _tmdbKeyController.dispose();
    _proxyController.dispose();
    _danmakuBaseUrlController.dispose();
    _cacheMaxController.dispose();
    _cacheBackController.dispose();
    _cacheReadaheadController.dispose();
    super.dispose();
  }

  Widget _buildContent() {
    if (_selectedTab == 0) return _buildGeneral();
    if (_selectedTab == 1) return _buildMediaSources();
    if (_selectedTab == 2) return _buildPlayback();
    if (_selectedTab == 3) return _buildScraper();
    if (_selectedTab == 4) return _buildDanmaku();
    if (_selectedTab == 5) return _buildAbout();
    return const SizedBox.shrink();
  }

  /// 播放：行为开关 + 默认播放参数，改动立即保存，下次播放生效。
  Widget _buildPlayback() {
    final prefs = PlaybackPreferences.instance;
    return AnimatedBuilder(
      animation: prefs,
      builder: (context, _) => ListView(
        children: [
          Text('播放行为', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            '连播、音量记忆与弹幕的默认行为。',
            style: TextStyle(color: context.colors.muted, fontSize: 13),
          ),
          const SizedBox(height: 18),
          _playbackCard(
            children: [
              _playbackSwitch(
                key: 'playback-auto-next',
                title: '自动连播',
                subtitle: '剧集播完自动播放下一集，关闭后停留在结尾画面',
                value: prefs.autoPlayNext,
                onChanged: prefs.setAutoPlayNext,
              ),
              _divider(),
              _playbackSwitch(
                key: 'playback-auto-skip-intro',
                title: '自动跳过片头',
                subtitle: '片头一出现就跳到片头结束点（时间来自在线片头库，可手动覆写）',
                value: prefs.autoSkipIntro,
                onChanged: prefs.setAutoSkipIntro,
              ),
              _divider(),
              _playbackSwitch(
                key: 'playback-auto-skip-outro',
                title: '自动跳过片尾',
                subtitle: '到片尾起点等 5 秒，倒计时结束自动播放下一集',
                value: prefs.autoSkipOutro,
                onChanged: prefs.setAutoSkipOutro,
              ),
              _divider(),
              _playbackSwitch(
                key: 'playback-skip-from-db',
                title: '在线识别片头片尾',
                subtitle: '按 TMDB 集号从 TheIntroDB 查询片头片尾时间，结果会缓存在本地',
                value: prefs.autoSkipFromDatabase,
                onChanged: prefs.setAutoSkipFromDatabase,
              ),
              _divider(),
              _playbackSwitch(
                key: 'playback-remember-volume',
                title: '记住音量',
                subtitle: '下次播放沿用上次的音量与静音状态',
                value: prefs.rememberVolume,
                onChanged: prefs.setRememberVolume,
              ),
              _divider(),
              _playbackSwitch(
                key: 'playback-auto-danmaku',
                title: '自动加载弹幕',
                subtitle: '播放时自动匹配并加载弹幕（内置弹幕服务开箱即用）',
                value: prefs.autoLoadDanmaku,
                onChanged: prefs.setAutoLoadDanmaku,
              ),
            ],
          ),
          const SizedBox(height: 24),
          Text('默认播放参数', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            '每次打开播放器时使用的初始值。',
            style: TextStyle(color: context.colors.muted, fontSize: 13),
          ),
          const SizedBox(height: 18),
          _playbackCard(
            children: [
              _chipRow<double>(
                keyPrefix: 'playback-speed',
                title: '默认倍速',
                subtitle: '打开播放器时的初始播放速度',
                options: [
                  for (final speed in PlaybackPreferences.speedOptions)
                    (value: speed, label: speed == 1.0 ? '正常' : '$speed×'),
                ],
                current: prefs.defaultSpeed,
                onChanged: prefs.setDefaultSpeed,
              ),
              _divider(),
              _chipRow<int>(
                keyPrefix: 'playback-seek',
                title: '快进快退步长',
                subtitle: '按 ← / → 方向键跳转的秒数（J / L 固定 ±10 秒）',
                options: [
                  for (final step in PlaybackPreferences.seekStepOptions)
                    (value: step, label: '$step 秒'),
                ],
                current: prefs.seekStep,
                onChanged: prefs.setSeekStep,
              ),
              _divider(),
              _chipRow<int>(
                keyPrefix: 'playback-rewind',
                title: '续播回退',
                subtitle: '从上次进度继续时向前回退，帮助衔接剧情',
                options: [
                  for (final sec in PlaybackPreferences.rewindOptions)
                    (value: sec, label: sec == 0 ? '不回退' : '$sec 秒'),
                ],
                current: prefs.rewindSeconds,
                onChanged: prefs.setRewindSeconds,
              ),
              _divider(),
              _chipRow<NetworkCacheMode>(
                keyPrefix: 'playback-cache',
                title: '网络缓存',
                subtitle: switch (prefs.networkCacheMode) {
                  NetworkCacheMode.standard =>
                    '标准：前向 512MB / 后向 128MB，预读 180 秒',
                  NetworkCacheMode.weak =>
                    '弱网：前向 1GB / 后向 256MB，预读 600 秒，优先保证缓冲余量',
                  NetworkCacheMode.custom =>
                    '自定义：前向 ${prefs.customCacheMb}MB / '
                        '后向 ${prefs.customBackCacheMb}MB，'
                        '预读 ${prefs.customReadaheadSecs} 秒',
                },
                options: const [
                  (value: NetworkCacheMode.standard, label: '标准'),
                  (value: NetworkCacheMode.weak, label: '弱网'),
                  (value: NetworkCacheMode.custom, label: '自定义'),
                ],
                current: prefs.networkCacheMode,
                onChanged: (mode) {
                  if (mode == NetworkCacheMode.custom) {
                    _editNetworkCache();
                  } else {
                    prefs.setNetworkCacheMode(mode);
                  }
                },
              ),
              _divider(),
              _chipRow<int>(
                keyPrefix: 'playback-disk',
                title: 'WebDAV 磁盘缓存',
                subtitle: '边播边下载，按需占用空间。切集或退出时清理，不支持分段读取时自动直连',
                options: [
                  for (final gb in PlaybackPreferences.diskOptions)
                    (value: gb, label: gb == 0 ? '关闭' : '$gb GB'),
                ],
                current: prefs.webDavDiskGb,
                onChanged: prefs.setWebDavDiskGb,
              ),
              _divider(),
              _playbackSwitch(
                key: 'playback-adaptive',
                title: 'WebDAV 动态预缓冲',
                subtitle: '根据下载速度和波动调整开播及恢复播放前的缓冲量，弱网时可能多等几秒',
                value: prefs.adaptiveBuffer,
                onChanged: prefs.setAdaptiveBuffer,
              ),
              _divider(),
              _playbackSwitch(
                key: 'playback-network-stats',
                title: 'WebDAV 播放统计',
                subtitle: '播放时显示下载速度、视频码率和预计还能播放多久',
                value: prefs.showNetworkStats,
                onChanged: prefs.setShowNetworkStats,
              ),
              if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) ...[
                _divider(),
                _playbackSwitch(
                  key: 'playback-webdav-previews',
                  title: 'WebDAV 后台生成进度条预览图',
                  subtitle: '开启后会额外读取视频，可能影响播放流畅度。关闭后仍可查看已有预览图',
                  value: prefs.webDavBackgroundPreviews,
                  onChanged: prefs.setWebDavBackgroundPreviews,
                ),
              ],
              _divider(),
              _playbackSwitch(
                key: 'playback-hwdec',
                title: '硬件解码',
                subtitle: '用显卡硬解视频，CPU 占用低；遇到花屏或黑屏时可关闭改用软解',
                value: prefs.hardwareDecode,
                onChanged: prefs.setHardwareDecode,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _editNetworkCache() async {
    final prefs = PlaybackPreferences.instance;
    _cacheMaxController.text = '${prefs.customCacheMb}';
    _cacheBackController.text = '${prefs.customBackCacheMb}';
    _cacheReadaheadController.text = '${prefs.customReadaheadSecs}';
    final formKey = GlobalKey<FormState>();

    String? validate(String? raw, int min, int max) {
      final value = int.tryParse((raw ?? '').trim());
      if (value == null) return '请输入整数';
      if (value < min || value > max) return '范围 $min–$max';
      return null;
    }

    final result =
        await showDialog<({int cacheMb, int backMb, int readaheadSecs})>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('自定义网络缓存'),
            content: SizedBox(
              width: 380,
              child: Form(
                key: formKey,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '前向缓存决定能提前存多少内容，后向缓存决定能往回看多少；'
                      '预读时长限制低码率视频实际能填多久。',
                      style: TextStyle(
                        color: context.colors.muted,
                        fontSize: 12.5,
                        height: 1.6,
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      key: const ValueKey('cache-custom-forward'),
                      controller: _cacheMaxController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '前向缓存（MB）',
                        helperText: '128–2048',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      validator: (value) => validate(value, 128, 2048),
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      key: const ValueKey('cache-custom-back'),
                      controller: _cacheBackController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '后向缓存（MB）',
                        helperText: '32–1024',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      validator: (value) => validate(value, 32, 1024),
                    ),
                    const SizedBox(height: 12),
                    TextFormField(
                      key: const ValueKey('cache-custom-readahead'),
                      controller: _cacheReadaheadController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '预读时长（秒）',
                        helperText: '30–1800',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      validator: (value) => validate(value, 30, 1800),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '建议 8GB 内存前向不超过 512MB，16GB 不超过 1–2GB。',
                      style: TextStyle(
                        color: context.colors.muted,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                key: const ValueKey('cache-custom-cancel'),
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey('cache-custom-save'),
                onPressed: () {
                  if (!(formKey.currentState?.validate() ?? false)) return;
                  Navigator.of(context).pop((
                    cacheMb: int.parse(_cacheMaxController.text.trim()),
                    backMb: int.parse(_cacheBackController.text.trim()),
                    readaheadSecs: int.parse(
                      _cacheReadaheadController.text.trim(),
                    ),
                  ));
                },
                child: const Text('保存'),
              ),
            ],
          ),
        );
    if (result == null) return;
    await prefs.setCustomNetworkCache(
      cacheMb: result.cacheMb,
      backCacheMb: result.backMb,
      readaheadSecs: result.readaheadSecs,
    );
    if (!mounted) return;
    _showMessage('已应用自定义网络缓存');
  }

  Widget _playbackCard({required List<Widget> children}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
      decoration: BoxDecoration(
        color: context.colors.surface,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: context.colors.border),
      ),
      // stretch：行内容统一撑满卡宽，标题与选项严格左对齐
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _divider() => Divider(height: 1, color: context.colors.border);

  Widget _playbackSwitch({
    required String key,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(fontSize: 13.5, color: context.colors.text),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(fontSize: 11.5, color: context.colors.muted),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Switch(
            key: ValueKey(key),
            value: value,
            activeThumbColor: context.colors.primary,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Widget _chipRow<T>({
    required String keyPrefix,
    required String title,
    required String subtitle,
    required List<({T value, String label})> options,
    required T current,
    required ValueChanged<T> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(fontSize: 13.5, color: context.colors.text),
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            style: TextStyle(fontSize: 11.5, color: context.colors.muted),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final option in options)
                ChoiceChip(
                  key: ValueKey('$keyPrefix-${option.value}'),
                  label: Text(option.label),
                  selected: option.value == current,
                  showCheckmark: false,
                  selectedColor: context.colors.primarySoft,
                  backgroundColor: context.colors.surface,
                  side: BorderSide(
                    color: option.value == current
                        ? context.colors.primary.withValues(alpha: 0.25)
                        : context.colors.border,
                  ),
                  labelStyle: TextStyle(
                    fontSize: 12.5,
                    color: option.value == current
                        ? context.colors.primary
                        : context.colors.muted,
                    fontWeight: option.value == current
                        ? FontWeight.w600
                        : FontWeight.w400,
                  ),
                  onSelected: (_) => onChanged(option.value),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 常规：目前只有外观（浅色/深色/跟随系统）。
  Widget _buildGeneral() {
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('外观', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(
            '选择界面明暗。「跟随系统」会随 Windows 的浅色/深色设置自动切换。',
            style: TextStyle(color: context.colors.muted, fontSize: 12.5),
          ),
          const SizedBox(height: 16),
          ValueListenableBuilder<ThemeMode>(
            valueListenable: ThemeController.instance,
            builder: (context, mode, _) => Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final option in const [
                  (ThemeMode.light, '浅色', Icons.light_mode_outlined),
                  (ThemeMode.dark, '深色', Icons.dark_mode_outlined),
                  (ThemeMode.system, '跟随系统', Icons.brightness_auto_outlined),
                ])
                  _ThemeOptionTile(
                    key: ValueKey('theme-${option.$1.name}'),
                    mode: option.$1,
                    label: option.$2,
                    icon: option.$3,
                    selected: mode == option.$1,
                  ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: context.colors.primarySoft,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  size: 19,
                  color: context.colors.primary,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '外观选择会立即生效并记住，下次启动沿用上次的设置。'
                    '深色模式下海报墙、详情页和播放器界面统一压暗，减少夜间观影的眩光。',
                    style: TextStyle(
                      color: context.colors.primary,
                      fontSize: 12.5,
                      height: 1.6,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildScraper() {
    return AnimatedBuilder(
      animation: Listenable.merge([
        MediaLibrary.instance,
        MediaLibrary.instance.scrapeProgressNotifier,
      ]),
      builder: (context, _) {
        final library = MediaLibrary.instance;
        final missing = library.unscrapedItems().length;
        final total = library.matchedCount + missing;

        return ListView(
          children: [
            Text('海报刮削', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              '根据片名自动匹配海报、简介与评分。数据源为 TVmaze（免费、无需配置）。',
              style: TextStyle(color: context.colors.muted, fontSize: 13),
            ),
            const SizedBox(height: 20),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: context.colors.surface,
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: context.colors.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _scrapeStat('${library.matchedCount + missing}', '媒体库条目'),
                      const SizedBox(width: 26),
                      _scrapeStat('${library.matchedCount}', '已匹配海报'),
                      const SizedBox(width: 26),
                      _scrapeStat('$missing', '待匹配'),
                    ],
                  ),
                  if (library.scraping) ...[
                    const SizedBox(height: 18),
                    LinearProgressIndicator(
                      value: library.scrapeTotal == 0
                          ? null
                          : library.scrapeDone / library.scrapeTotal,
                      minHeight: 6,
                      color: context.colors.primary,
                      backgroundColor: context.colors.border,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      library.scrapeProgress,
                      style: TextStyle(
                        color: context.colors.primary,
                        fontSize: 13,
                      ),
                    ),
                  ] else if (library.scrapeProgress.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Icon(
                          Icons.check_circle_outline_rounded,
                          size: 17,
                          color: context.colors.primary,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          library.scrapeProgress,
                          style: TextStyle(
                            color: context.colors.primary,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      FilledButton.icon(
                        key: const ValueKey('start-scrape'),
                        onPressed: library.scraping || total == 0
                            ? null
                            : () => library.scrapeAll(force: missing == 0),
                        icon: library.scraping
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.auto_awesome_rounded),
                        label: Text(
                          library.scraping
                              ? '刮削中…'
                              : missing == 0 && total > 0
                              ? '重新刮削（覆盖已有）'
                              : '开始刮削',
                        ),
                      ),
                      const SizedBox(width: 12),
                      if (!library.scraping)
                        TextButton(
                          key: const ValueKey('rescrape-all'),
                          onPressed: () => library.backfillMissingMedia(),
                          child: const Text('补齐剧照'),
                        ),
                      const SizedBox(width: 8),
                      if (missing > 0 && !library.scraping)
                        Expanded(
                          child: Text(
                            '还有 $missing 个条目需要匹配',
                            style: TextStyle(
                              color: context.colors.muted,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.fromLTRB(16, 4, 10, 4),
              decoration: BoxDecoration(
                color: context.colors.surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: context.colors.border),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '同步后自动刮削',
                          style: TextStyle(
                            fontSize: 13.5,
                            color: context.colors.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '扫描完成自动补齐未匹配的条目，已有海报的会跳过',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: context.colors.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: library.autoScrapeAfterScan,
                    activeThumbColor: context.colors.primary,
                    onChanged: (value) => library.setAutoScrapeAfterScan(value),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            Builder(
              builder: (context) {
                final interval = library.autoScanInterval;
                final minutes = interval?.inMinutes ?? 0;
                final dropdownValue =
                    MediaLibrary.autoScanOptions.contains(minutes)
                    ? minutes
                    : 30;
                final last = library.lastAutoScanAt;
                return Container(
                  padding: const EdgeInsets.fromLTRB(16, 8, 10, 8),
                  decoration: BoxDecoration(
                    color: context.colors.surface,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: context.colors.border),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '定时增量扫描',
                              style: TextStyle(
                                fontSize: 13.5,
                                color: context.colors.text,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              last == null
                                  ? '上一轮扫描结束后开始计时，只更新新增或有变化的文件'
                                  : '上次自动扫描 '
                                        '${last.hour.toString().padLeft(2, '0')}:'
                                        '${last.minute.toString().padLeft(2, '0')}，'
                                        '只更新变化的文件',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: context.colors.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      DropdownButton<int>(
                        key: const ValueKey('auto-scan-interval'),
                        value: dropdownValue,
                        underline: const SizedBox.shrink(),
                        borderRadius: BorderRadius.circular(10),
                        items: const [
                          DropdownMenuItem(value: 0, child: Text('关闭')),
                          DropdownMenuItem(value: 15, child: Text('每 15 分钟')),
                          DropdownMenuItem(value: 30, child: Text('每 30 分钟')),
                          DropdownMenuItem(value: 60, child: Text('每 1 小时')),
                          DropdownMenuItem(value: 180, child: Text('每 3 小时')),
                          DropdownMenuItem(value: 360, child: Text('每 6 小时')),
                          DropdownMenuItem(value: 720, child: Text('每 12 小时')),
                        ],
                        onChanged: (value) => library.setAutoScanInterval(
                          value == null || value <= 0
                              ? null
                              : Duration(minutes: value),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 18),
            // 常驻入口：即使当前没有未匹配条目，也要留着去手动修正
            // 已匹配错的条目（旧实现会在数量为 0 时整块消失）。
            _UnmatchedEntry(items: library.unscrapedItems()),
            const SizedBox(height: 18),
            _buildScrapeSourceSettings(context, library),
          ],
        );
      },
    );
  }

  /// 刮削数据源配置：TMDB 密钥（可选）与 HTTP 代理（可选）。
  Widget _buildScrapeSourceSettings(
    BuildContext context,
    MediaLibrary library,
  ) {
    if (!_scrapeFieldsFilled) {
      _tmdbKeyController.text = library.tmdbKey ?? '';
      _proxyController.text = library.scrapeProxy ?? '';
      _scrapeFieldsFilled = true;
    }
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: context.colors.surface,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: context.colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('数据源', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: library.hasTmdb
                      ? context.colors.primarySoft
                      : context.colors.background,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '当前：${library.scraperSourceLabel}',
                  style: TextStyle(
                    fontSize: 11,
                    color: library.hasTmdb
                        ? context.colors.primary
                        : context.colors.muted,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'TVmaze 免费开箱即用，但只能按英文片名检索，且几乎不收录电影。'
            '想要中文片名和电影海报，填一个免费的 TMDB 密钥即可——'
            '已内置国内直连线路，无需任何代理。',
            style: TextStyle(
              color: context.colors.muted,
              fontSize: 12.5,
              height: 1.6,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
            key: const ValueKey('tmdb-key'),
            controller: _tmdbKeyController,
            decoration: const InputDecoration(
              labelText: 'TMDB API Key（可选，免费申请）',
              hintText: 'themoviedb.org → 设置 → API → 申请 v3 Key',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
            key: const ValueKey('scrape-proxy'),
            controller: _proxyController,
            decoration: const InputDecoration(
              labelText: '备用代理（一般不需要）',
              hintText: '仅当直连线路失效时填写，例如 127.0.0.1:7890',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              FilledButton.tonal(
                key: const ValueKey('save-scrape-settings'),
                onPressed: () async {
                  await library.saveScrapeSettings(
                    proxy: _proxyController.text,
                    tmdbKey: _tmdbKeyController.text,
                  );
                  if (context.mounted) {
                    ScaffoldMessenger.of(context)
                      ..hideCurrentSnackBar()
                      ..showSnackBar(
                        SnackBar(
                          content: Text(
                            library.hasTmdb
                                ? '已启用 TMDB，下次刮削生效'
                                : '已保存，当前使用 TVmaze',
                          ),
                        ),
                      );
                  }
                },
                child: const Text('保存数据源设置'),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                key: const ValueKey('test-scrape-connection'),
                onPressed: _diagnosing ? null : _runScrapeDiagnostics,
                icon: _diagnosing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.wifi_tethering_rounded, size: 18),
                label: Text(_diagnosing ? '检测中…' : '检测刮削线路'),
              ),
              const SizedBox(width: 4),
              TextButton(onPressed: _showScrapeLog, child: const Text('查看日志')),
              const SizedBox(width: 4),
              TextButton.icon(
                key: const ValueKey('clear-image-cache'),
                onPressed: _clearingCache || library.scraping
                    ? null
                    : _clearImageCache,
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: Text(_clearingCache ? '清理中…' : '清除缓存'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '密钥保存在系统安全存储中。默认自动选择可用直连节点；'
            '若检测失败，请填写本机代理（如 Clash 的 127.0.0.1:7890）。',
            style: TextStyle(
              color: context.colors.muted,
              fontSize: 11.5,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _runScrapeDiagnostics() async {
    setState(() => _diagnosing = true);
    final result = await ScraperService.diagnose();
    if (!mounted) return;
    setState(() => _diagnosing = false);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('刮削线路检测'),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _diagnosticRow(
                dialogContext,
                ok: result.apiOk,
                title: 'TMDB 接口',
                detail: result.apiDetail,
              ),
              const SizedBox(height: 14),
              _diagnosticRow(
                dialogContext,
                ok: result.imageOk,
                title: '图片 CDN',
                detail: result.imageDetail,
              ),
              const SizedBox(height: 16),
              Text(
                '当前线路：${result.mode}',
                style: TextStyle(
                  color: dialogContext.colors.muted,
                  fontSize: 12,
                ),
              ),
              if (!result.apiOk || !result.imageOk) ...[
                const SizedBox(height: 8),
                Text(
                  '提示：换网络后重新检测；仍失败时，在本页填写可用的 HTTP 代理，'
                  '保存后再点「开始刮削」。',
                  style: TextStyle(
                    color: dialogContext.colors.muted,
                    fontSize: 12,
                    height: 1.6,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _diagnosticRow(
    BuildContext context, {
    required bool ok,
    required String title,
    required String detail,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
          size: 20,
          color: ok ? context.colors.primary : const Color(0xFFE08A3C),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: context.colors.text,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                detail,
                style: TextStyle(
                  color: context.colors.muted,
                  fontSize: 12,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _showScrapeLog() async {
    var text = '日志为空。';
    try {
      final file = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'framelet_scrape.log',
      );
      if (file.existsSync()) {
        final lines = await file.readAsLines();
        final tail = lines.length > 240
            ? lines.sublist(lines.length - 240)
            : lines;
        if (tail.isNotEmpty) text = tail.join('\n');
      }
    } catch (error) {
      text = '读取日志失败：$error';
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('刮削日志（最近 240 行）'),
        content: SizedBox(
          width: 640,
          height: 460,
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: const TextStyle(fontSize: 11.5, height: 1.5),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _clearImageCache() async {
    if (MediaLibrary.instance.scraping) {
      _showMessage('刮削进行中，完成后再清除缓存');
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清除缓存'),
        content: const Text(
          '将删除已下载的海报、背景图、剧照和演员头像，并清空直连 IP 缓存。\n\n'
          '媒体库条目、TMDB 匹配结果、简介与评分会保留；之后点「开始刮削」会重新下载图片。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _clearingCache = true);
    final stats = await MediaLibrary.instance.clearImageCache();
    if (!mounted) return;
    setState(() => _clearingCache = false);
    _showMessage(
      '已清除 ${stats.files} 个图片文件，释放 ${_formatCacheSize(stats.bytes)}；'
      '重新刮削会再次下载',
    );
  }

  String _formatCacheSize(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '$bytes B';
  }

  Widget _scrapeStat(String value, String label) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          style: TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: context.colors.primary,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(fontSize: 11.5, color: context.colors.muted),
        ),
      ],
    );
  }

  Widget _buildMediaSources() {
    return AnimatedBuilder(
      animation: MediaLibrary.instance,
      builder: (context, _) {
        final library = MediaLibrary.instance;
        final sources = library.sources;
        return ListView(
          children: [
            Row(
              children: [
                Text('媒体源', style: Theme.of(context).textTheme.titleLarge),
                const Spacer(),
                FilledButton.icon(
                  key: const ValueKey('add-source'),
                  onPressed: () => _editSource(),
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('添加媒体源'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '本地目录与 WebDAV 统一在这里管理，不会出现在首页。',
              style: TextStyle(color: context.colors.muted, fontSize: 13),
            ),
            const SizedBox(height: 18),
            if (library.legacyMigrationWarning != null) ...[
              Container(
                key: const ValueKey('legacy-migration-warning'),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: context.colors.danger.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: context.colors.danger.withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: context.colors.danger,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        library.legacyMigrationWarning!,
                        style: TextStyle(
                          color: context.colors.danger,
                          fontSize: 12.5,
                          height: 1.5,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('retry-legacy-migration'),
                      onPressed: () async {
                        await library.retryLegacyMigration();
                        if (!context.mounted) return;
                        _showMessage(
                          library.legacyMigrationWarning == null
                              ? '旧版数据迁移已完成'
                              : '重试仍未完成，请查看提示',
                        );
                      },
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
            ],
            if (library.scanStatus == ScanStatus.scanning)
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: context.colors.primarySoft,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2.4),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ValueListenableBuilder<String>(
                        valueListenable: library.scanProgressNotifier,
                        builder: (context, message, _) => Text(
                          message,
                          style: TextStyle(
                            color: context.colors.primary,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (library.scanStatus == ScanStatus.scanning)
              const SizedBox(height: 18),
            for (final source in sources) ...[
              _MediaSourceCard(
                source: source,
                busy: library.scanStatus == ScanStatus.scanning,
                error: library.errorOf(source.id),
                outcome: library.outcomeOf(source.id),
                videoCount: _countVideos(source.id),
                onEdit: () => _editSource(existing: source),
                onSync: () => _scanSource(source),
                onManage: source.isWebDav
                    ? () => _openWebDavBrowser(source)
                    : null,
                onDelete: () => _deleteSource(source),
                onToggleEnabled: (enabled) =>
                    MediaLibrary.instance.setSourceEnabled(source.id, enabled),
              ),
              const SizedBox(height: 12),
            ],
            if (sources.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 48),
                child: Center(child: Text('还没有媒体源，点击右上角添加')),
              ),
            _HiddenEntry(count: library.hiddenItems.length),
          ],
        );
      },
    );
  }

  int _countVideos(String sourceId) {
    final library = MediaLibrary.instance;
    var count = 0;
    for (final kind in MediaKind.values) {
      count += library
          .byKind(kind)
          .where((video) => video.sourceId == sourceId)
          .length;
    }
    return count;
  }

  Widget _buildDanmaku() {
    return AnimatedBuilder(
      animation: MediaLibrary.instance,
      builder: (context, _) {
        final library = MediaLibrary.instance;
        if (!_danmakuFieldsFilled) {
          _danmakuBaseUrlController.text = library.usingBuiltinDanmaku
              ? ''
              : library.danmakuBaseUrl;
          _danmakuFieldsFilled = true;
        }
        return ListView(
          children: [
            Text('弹幕设置', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: context.colors.surface,
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: context.colors.border),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '弹弹play 直连',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '内置开放平台凭据，动漫弹幕优先走官方接口，通常 1–3 秒返回。',
                          style: TextStyle(
                            color: context.colors.muted,
                            fontSize: 12.5,
                            height: 1.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Switch(
                    key: const ValueKey('danmaku-dandanplay-switch'),
                    value: library.danmakuDandanplayEnabled,
                    onChanged: library.setDanmakuDandanplayEnabled,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: context.colors.surface,
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: context.colors.border),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'B 站直连',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '按剧名搜索 B 站番剧 / 国创，再拉取对应集数的官方弹幕。'
                          '适合弹弹play 还没收录的长篇连载动画，需要能访问 bilibili.com。',
                          style: TextStyle(
                            color: context.colors.muted,
                            fontSize: 12.5,
                            height: 1.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Switch(
                    key: const ValueKey('danmaku-bilibili-switch'),
                    value: library.danmakuBilibiliEnabled,
                    onChanged: library.setDanmakuBilibiliEnabled,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: context.colors.surface,
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: context.colors.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '自定义弹幕源',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(width: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: context.colors.primarySoft,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          library.usingBuiltinDanmaku ? '内置' : '自定义',
                          style: TextStyle(
                            fontSize: 11,
                            color: context.colors.primary,
                          ),
                        ),
                      ),
                      const Spacer(),
                      Switch(
                        key: const ValueKey('danmaku-custom-switch'),
                        value: library.danmakuCustomEnabled,
                        onChanged: library.setDanmakuCustomEnabled,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '三个源可以同时开启：弹弹直连负责速度和动漫覆盖，'
                    'B 站直连补长篇连载，自建源（LogVar / 御坂）补充国产剧和平台源，'
                    '结果会合并展示。地址留空使用内置服务。',
                    style: TextStyle(
                      color: context.colors.muted,
                      fontSize: 12.5,
                      height: 1.6,
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    key: const ValueKey('danmaku-base-url'),
                    controller: _danmakuBaseUrlController,
                    enabled: library.danmakuCustomEnabled,
                    spellCheckConfiguration:
                        const SpellCheckConfiguration.disabled(),
                    decoration: const InputDecoration(
                      labelText: '自定义接口地址（留空使用内置）',
                      hintText: 'https://danmu.example.com/<Token>',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      FilledButton.tonal(
                        key: const ValueKey('save-danmaku-settings'),
                        onPressed: () async {
                          final customUrl = _danmakuBaseUrlController.text
                              .trim();
                          if (customUrl.isNotEmpty) {
                            final uri = Uri.tryParse(customUrl);
                            if (uri == null ||
                                !uri.hasScheme ||
                                uri.host.isEmpty ||
                                !const ['http', 'https'].contains(uri.scheme)) {
                              _showMessage('请填写有效的弹幕接口地址');
                              return;
                            }
                          }
                          await library.saveDanmakuSettings(baseUrl: customUrl);
                          if (!context.mounted) return;
                          _danmakuBaseUrlController.text =
                              library.usingBuiltinDanmaku
                              ? ''
                              : library.danmakuBaseUrl;
                          _showMessage(
                            customUrl.isEmpty ? '已恢复内置弹幕服务' : '弹幕设置已保存',
                          );
                        },
                        child: const Text('保存弹幕设置'),
                      ),
                      const SizedBox(width: 10),
                      TextButton(
                        key: const ValueKey('reset-danmaku-settings'),
                        onPressed: () async {
                          await library.saveDanmakuSettings(baseUrl: '');
                          if (!context.mounted) return;
                          setState(_danmakuBaseUrlController.clear);
                          _showMessage('已恢复内置弹幕服务');
                        },
                        child: const Text('恢复内置'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildAbout() {
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 520),
        padding: const EdgeInsets.all(32),
        decoration: BoxDecoration(
          color: context.colors.surface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: context.colors.border),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.movie_filter_rounded,
              size: 56,
              color: context.colors.primary,
            ),
            const SizedBox(height: 14),
            Text(
              '拾帧',
              style: TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.w700,
                color: context.colors.primary,
              ),
            ),
            // 版本运行时读取构建注入值（CI 按 tag 注入 build-name），
            // 不再硬编码——否则发新版这里永远是旧数字。
            FutureBuilder<PackageInfo>(
              future: PackageInfo.fromPlatform(),
              builder: (context, snapshot) {
                final info = snapshot.data;
                final platform = switch (Platform.operatingSystem) {
                  'windows' => 'Windows',
                  'macos' => 'macOS',
                  'android' => 'Android',
                  'ios' => 'iOS',
                  'linux' => 'Linux',
                  _ => Platform.operatingSystem,
                };
                return Text(
                  'Framelet ${info?.version ?? ''} · $platform',
                  style: TextStyle(color: context.colors.muted),
                );
              },
            ),
            const SizedBox(height: 18),
            const Text('拾起每一帧，让媒体库重新清晰。', textAlign: TextAlign.center),
            const SizedBox(height: 20),
            const _UpdateCard(),
          ],
        ),
      ),
    );
  }

  Future<void> _editSource({MediaSource? existing}) async {
    final result = await showDialog<(MediaSource, String?)>(
      context: context,
      builder: (_) => MediaSourceDialog(existing: existing),
    );
    if (result == null || !mounted) return;
    final (source, password) = result;
    await MediaLibrary.instance.addOrUpdateSource(source, password: password);
    final needsScan =
        existing == null ||
        existing.kind != source.kind ||
        existing.address != source.address;
    if (!mounted) return;
    if (needsScan) {
      _showMessage(existing == null ? '媒体源已保存，开始扫描…' : '媒体源已更新，开始重新扫描…');
      await _scanSource(source);
    } else {
      _showMessage('媒体源已更新');
    }
  }

  Future<void> _scanSource(MediaSource source) async {
    await MediaLibrary.instance.scan(source.id);
    if (!mounted) return;
    final library = MediaLibrary.instance;
    if (library.scanStatus == ScanStatus.failed) {
      _showMessage('扫描失败：${library.errorOf(source.id) ?? '未知错误'}');
    } else {
      _showMessage(library.scanProgress);
    }
  }

  Future<void> _deleteSource(MediaSource source) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除媒体源'),
        content: Text('确定删除「${source.name}」吗？已扫描的内容将从媒体库移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await MediaLibrary.instance.deleteSource(source.id);
      _showMessage('已删除「${source.name}」');
    }
  }

  Future<void> _openWebDavBrowser(MediaSource source) async {
    if (!source.isWebDav) return;
    final password = MediaLibrary.instance.passwordOf(source.id);
    if (password == null) {
      _showMessage('没有读取到密码，请编辑媒体源并重新保存密码');
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WebDavBrowserPage(source: source, password: password),
      ),
    );
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}

/// 已隐藏影片入口：与未匹配内容同样的摘要卡片，点进去逐条恢复。
class _HiddenEntry extends StatelessWidget {
  const _HiddenEntry({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: context.colors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.colors.border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => Navigator.of(context)
            .push(MaterialPageRoute<void>(builder: (_) => const _HiddenPage())),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '已隐藏影片（$count）',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: context.colors.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      count == 0
                          ? '当前没有隐藏条目；在海报上右键可隐藏影片'
                          : '这些条目不显示在海报墙、最近播放与未匹配列表，点进去可恢复显示',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: context.colors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Icon(
                Icons.chevron_right_rounded,
                size: 22,
                color: context.colors.muted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 已隐藏影片二级页：逐条「恢复显示」，恢复后实时从列表消失。
class _HiddenPage extends StatelessWidget {
  const _HiddenPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('已隐藏影片')),
      body: AnimatedBuilder(
        animation: MediaLibrary.instance,
        builder: (context, _) {
          final hidden = MediaLibrary.instance.hiddenItems;
          if (hidden.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.visibility_rounded,
                    size: 44,
                    color: context.colors.muted,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '没有隐藏的影片',
                    style: TextStyle(
                      fontSize: 13.5,
                      color: context.colors.muted,
                    ),
                  ),
                ],
              ),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            itemCount: hidden.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final entry = hidden.entries.elementAt(index);
              return Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: context.colors.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: context.colors.border),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        entry.value,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: context.colors.text,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      height: 34,
                      child: OutlinedButton.icon(
                        onPressed: () =>
                            MediaLibrary.instance.unhideItem(entry.key),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: context.colors.primary,
                          side: BorderSide(color: context.colors.primary),
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          textStyle: const TextStyle(fontSize: 12.5),
                        ),
                        icon: const Icon(Icons.visibility_rounded, size: 16),
                        label: const Text('恢复'),
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// 未匹配内容入口：只显示一条摘要卡片，点进去才是逐条匹配的二级页面，
/// 避免几十个未匹配条目把刮削设置页铺满。
class _UnmatchedEntry extends StatelessWidget {
  const _UnmatchedEntry({required this.items});

  final List<ScannedVideo> items;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: context.colors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.colors.border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => Navigator.of(
          context,
        ).push(MaterialPageRoute<void>(builder: (_) => const _UnmatchedPage())),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '未匹配内容（${items.length}）',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: context.colors.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      items.isEmpty
                          ? '当前没有未匹配内容；匹配错的条目可在影片详情页点「修正匹配」'
                          : '没能自动匹配到 TMDB，点进去逐条手动搜索匹配',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: context.colors.muted,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Icon(
                Icons.chevron_right_rounded,
                size: 22,
                color: context.colors.muted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 手动匹配单个条目：弹出搜索对话框，选定候选后应用并提示。
Future<void> _matchUnmatchedItem(
  BuildContext context,
  ScannedVideo item,
) async {
  final library = MediaLibrary.instance;
  final episodes = library.episodesOf(item);
  final parsed = ScraperService.parseTitle(item.title);
  final initialQuery = parsed.queries.isEmpty
      ? item.title
      : parsed.queries.first;
  final candidate = await showDialog<ScrapeCandidate>(
    context: context,
    builder: (_) => MatchSearchDialog(
      initialQuery: initialQuery,
      preferTv: episodes.length > 1,
    ),
  );
  if (candidate == null || !context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  await library.applyCandidate(item, episodes, candidate);
  messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text('「${candidate.name}」已匹配，已在前端展示')));
}

/// 未匹配内容二级页：逐条列出并手动匹配。监听媒体库变化，匹配成功
/// 的条目实时从列表消失。
class _UnmatchedPage extends StatelessWidget {
  const _UnmatchedPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('未匹配内容')),
      body: AnimatedBuilder(
        animation: MediaLibrary.instance,
        builder: (context, _) {
          final items = MediaLibrary.instance.unscrapedItems();
          if (items.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.task_alt_rounded,
                    size: 44,
                    color: context.colors.muted,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '全部匹配完成',
                    style: TextStyle(
                      fontSize: 13.5,
                      color: context.colors.muted,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '如果发现海报/片名匹配错了，可在影片详情页点右上角「修正匹配」',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: context.colors.muted,
                    ),
                  ),
                ],
              ),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = items[index];
              return Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: context.colors.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: context.colors.border),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color: context.colors.text,
                            ),
                          ),
                          Text(
                            item.path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: context.colors.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      height: 34,
                      child: OutlinedButton.icon(
                        onPressed: () => _matchUnmatchedItem(context, item),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: context.colors.primary,
                          side: BorderSide(color: context.colors.primary),
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          textStyle: const TextStyle(fontSize: 12.5),
                        ),
                        icon: const Icon(Icons.manage_search_rounded, size: 16),
                        label: const Text('匹配'),
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

IconData _sourceKindIcon(MediaSourceKind kind) => switch (kind) {
  MediaSourceKind.local => Icons.folder_outlined,
  MediaSourceKind.webdav => Icons.cloud_outlined,
  MediaSourceKind.smb => Icons.lan_outlined,
  MediaSourceKind.jellyfin => Icons.video_library_outlined,
};

String _sourceKindName(MediaSourceKind kind) => switch (kind) {
  MediaSourceKind.local => '本地目录',
  MediaSourceKind.webdav => 'WebDAV',
  MediaSourceKind.smb => 'SMB 共享',
  MediaSourceKind.jellyfin => 'Jellyfin / Emby',
};

class _MediaSourceCard extends StatelessWidget {
  const _MediaSourceCard({
    required this.source,
    required this.busy,
    required this.error,
    this.outcome,
    required this.videoCount,
    required this.onEdit,
    required this.onSync,
    this.onManage,
    required this.onDelete,
    required this.onToggleEnabled,
  });

  final MediaSource source;
  final bool busy;
  final String? error;
  final ScanOutcome? outcome;
  final int videoCount;
  final VoidCallback onEdit;
  final VoidCallback onSync;
  final VoidCallback? onManage;
  final VoidCallback onDelete;
  final ValueChanged<bool> onToggleEnabled;

  @override
  Widget build(BuildContext context) {
    final connected = source.connected && error == null;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: context.colors.surface,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(
          color: error != null
              ? context.colors.danger.withValues(alpha: 0.5)
              : context.colors.border,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: context.colors.primarySoft,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              _sourceKindIcon(source.kind),
              color: context.colors.primary,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        source.name,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: context.colors.primarySoft,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        source.kindLabel,
                        style: TextStyle(
                          fontSize: 10,
                          color: context.colors.primary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 7),
                Text(
                  source.location,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 5),
                if (error != null)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          error!,
                          style: TextStyle(
                            fontSize: 12,
                            color: context.colors.danger,
                          ),
                        ),
                      ),
                      TextButton(
                        key: const ValueKey('retry-source-sync'),
                        onPressed: busy ? null : onSync,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(44, 28),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text('重试', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  )
                else ...[
                  Row(
                    children: [
                      Icon(
                        Icons.circle,
                        size: 8,
                        color: connected
                            ? context.colors.success
                            : Colors.orange.shade600,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          connected
                              ? '已连接 · $videoCount 个条目 · 最近同步 ${source.lastSync}'
                              : '未同步 · 最近同步 ${source.lastSync}',
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                  if (outcome?.status == ScanOutcomeStatus.partial) ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            outcome!.message.isEmpty
                                ? '部分完成：失败目录 ${outcome!.failedDirectories.length} 个，保留 ${outcome!.preserved} 个条目'
                                : outcome!.message,
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.orange.shade700,
                            ),
                          ),
                        ),
                        TextButton(
                          key: const ValueKey('retry-partial-sync'),
                          onPressed: busy ? null : onSync,
                          style: TextButton.styleFrom(
                            minimumSize: const Size(44, 28),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          child: const Text(
                            '重试',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          // 「显示并刮削」开关：关闭后该源不参与海报墙展示与自动刮削
          IconButton(
            key: const ValueKey('toggle-source-enabled'),
            onPressed: busy ? null : () => onToggleEnabled(!source.enabled),
            tooltip: source.enabled ? '显示中，点击隐藏' : '已隐藏，点击显示',
            icon: Icon(
              source.enabled
                  ? Icons.visibility_rounded
                  : Icons.visibility_off_outlined,
              color: source.enabled
                  ? context.colors.primary
                  : context.colors.muted,
            ),
          ),
          const SizedBox(width: 4),
          if (onManage != null)
            IconButton(
              key: const ValueKey('manage-source-files'),
              onPressed: busy ? null : onManage,
              tooltip: '管理文件',
              icon: const Icon(Icons.folder_open_rounded),
            ),
          IconButton(
            onPressed: busy ? null : onSync,
            tooltip: '同步扫描',
            icon: const Icon(Icons.refresh_rounded),
          ),
          IconButton(
            key: const ValueKey('edit-source'),
            onPressed: busy ? null : onEdit,
            tooltip: '编辑',
            icon: const Icon(Icons.edit_outlined),
          ),
          IconButton(
            onPressed: busy ? null : onDelete,
            tooltip: '删除',
            icon: const Icon(Icons.delete_outline_rounded),
          ),
        ],
      ),
    );
  }
}

class MediaSourceDialog extends StatefulWidget {
  const MediaSourceDialog({this.existing, super.key});

  final MediaSource? existing;

  @override
  State<MediaSourceDialog> createState() => _MediaSourceDialogState();
}

class _MediaSourceDialogState extends State<MediaSourceDialog> {
  final _formKey = GlobalKey<FormState>();
  late MediaSourceKind _kind = widget.existing?.kind ?? MediaSourceKind.webdav;
  late final _nameController = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final _addressController = TextEditingController(
    text: widget.existing?.address ?? '',
  );
  late final _usernameController = TextEditingController(
    text: widget.existing?.username ?? '',
  );
  late final _directoryController = TextEditingController(
    text: widget.existing?.directory ?? '/',
  );
  final _passwordController = TextEditingController();
  bool _obscurePassword = true;
  bool _testing = false;
  String? _testResult; // null=未测或成功，否则错误文本
  bool _testOk = false;

  @override
  void dispose() {
    _nameController.dispose();
    _addressController.dispose();
    _usernameController.dispose();
    _directoryController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLocal = _kind == MediaSourceKind.local;
    final isSmb = _kind == MediaSourceKind.smb;
    final isJellyfin = _kind == MediaSourceKind.jellyfin;
    return AlertDialog(
      title: Text(widget.existing == null ? '添加媒体源' : '编辑媒体源'),
      content: SizedBox(
        width: 500,
        child: Form(
          key: _formKey,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final kind in const [
                        MediaSourceKind.local,
                        MediaSourceKind.webdav,
                        MediaSourceKind.smb,
                        MediaSourceKind.jellyfin,
                      ])
                        ChoiceChip(
                          key: ValueKey('source-kind-${kind.name}'),
                          avatar: Icon(_sourceKindIcon(kind), size: 18),
                          label: Text(_sourceKindName(kind)),
                          selected: _kind == kind,
                          onSelected: (_) {
                            setState(() {
                              _kind = kind;
                              _testResult = null;
                              _testOk = false;
                            });
                          },
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                _field(
                  _nameController,
                  '显示名称',
                  '例如：家里的影音库',
                  key: const ValueKey('source-name'),
                ),
                const SizedBox(height: 14),
                if (isLocal)
                  TextFormField(
                    key: const ValueKey('source-local-path'),
                    controller: _addressController,
                    spellCheckConfiguration:
                        const SpellCheckConfiguration.disabled(),
                    validator: _validateLocalPath,
                    decoration: InputDecoration(
                      labelText: '目录路径',
                      hintText: r'例如：D:\Movies',
                      border: const OutlineInputBorder(),
                      suffixIcon: TextButton.icon(
                        onPressed: _pickDirectory,
                        icon: const Icon(Icons.folder_open_outlined, size: 18),
                        label: const Text('浏览'),
                      ),
                    ),
                  )
                else if (isSmb) ...[
                  _field(
                    _addressController,
                    '共享地址',
                    r'例如：\\192.168.1.10\media',
                    key: const ValueKey('source-address'),
                    validator: _validateSmbAddress,
                  ),
                  const SizedBox(height: 14),
                  _field(
                    _directoryController,
                    '子目录（可选）',
                    '例如：Movies，留空表示共享根目录',
                    validator: (_) => null,
                  ),
                  const SizedBox(height: 14),
                  _field(
                    _usernameController,
                    '用户名（可选）',
                    '匿名共享或已映射时可留空',
                    validator: (_) => null,
                  ),
                  const SizedBox(height: 14),
                  _buildPasswordField(),
                ] else if (isJellyfin) ...[
                  _field(
                    _addressController,
                    '服务器地址',
                    'http://192.168.1.10:8096',
                    key: const ValueKey('source-address'),
                    validator: _validateServerAddress,
                  ),
                  const SizedBox(height: 14),
                  _field(_usernameController, '用户名', 'Jellyfin / Emby 账号'),
                  const SizedBox(height: 14),
                  _buildPasswordField(),
                ] else ...[
                  _field(
                    _addressController,
                    '服务器地址',
                    'http://192.168.1.10:5244',
                    key: const ValueKey('source-address'),
                    validator: _validateAddress,
                  ),
                  const SizedBox(height: 14),
                  _field(
                    _directoryController,
                    '媒体目录',
                    'openlist / alist 网盘填 /dav',
                  ),
                  const SizedBox(height: 14),
                  _field(_usernameController, '用户名', 'WebDAV 用户名'),
                  const SizedBox(height: 14),
                  _buildPasswordField(required: true),
                ],
                const SizedBox(height: 18),
                Row(
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('test-connection'),
                      onPressed: _testing ? null : _testConnection,
                      icon: _testing
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.wifi_tethering_rounded, size: 18),
                      label: const Text('测试连接'),
                    ),
                    const SizedBox(width: 12),
                    Expanded(child: _buildTestFeedback()),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('save-source'),
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }

  Widget _buildTestFeedback() {
    if (_testing) {
      return Text(
        '正在连接…',
        style: TextStyle(color: context.colors.muted, fontSize: 13),
      );
    }
    if (_testResult == null) {
      return Text(
        _testOk ? '连接成功' : '',
        style: TextStyle(color: context.colors.success, fontSize: 13),
      );
    }
    return Text(
      _testResult!,
      style: TextStyle(color: context.colors.danger, fontSize: 13),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _buildPasswordField({bool required = false}) {
    return TextFormField(
      controller: _passwordController,
      obscureText: _obscurePassword,
      spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
      validator: (value) {
        if (widget.existing != null || !required) return null;
        if (value == null || value.isEmpty) return '请填写密码';
        return null;
      },
      decoration: InputDecoration(
        labelText: '密码',
        hintText: widget.existing == null
            ? (required ? '将保存在系统安全存储中' : '没有密码可留空')
            : '留空表示不修改',
        border: const OutlineInputBorder(),
        suffixIcon: IconButton(
          onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
          icon: Icon(
            _obscurePassword
                ? Icons.visibility_outlined
                : Icons.visibility_off_outlined,
          ),
        ),
      ),
    );
  }

  MediaSource _buildSource() {
    final existing = widget.existing;
    final isLocal = _kind == MediaSourceKind.local;
    final rawAddress = _addressController.text.trim();
    final address = switch (_kind) {
      MediaSourceKind.local => rawAddress,
      MediaSourceKind.smb => SmbService.normalizeAddress(rawAddress),
      MediaSourceKind.jellyfin => JellyfinService.normalizeBaseUrl(rawAddress),
      MediaSourceKind.webdav => rawAddress.replaceFirst(RegExp(r'/+$'), ''),
    };
    final directory = _directoryController.text.trim();
    return MediaSource(
      id: existing?.id ?? MediaSource.newId(),
      name: _nameController.text.trim(),
      kind: _kind,
      address: address,
      username: isLocal ? '' : _usernameController.text.trim(),
      directory: isLocal || directory.isEmpty ? '/' : directory,
      connected: existing?.connected ?? false,
      lastSync: existing?.lastSync ?? '尚未同步',
      enabled: existing?.enabled ?? true,
    );
  }

  Future<void> _testConnection() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final source = _buildSource();
    final library = MediaLibrary.instance;
    final typed = _passwordController.text;
    final effective = _kind == MediaSourceKind.local
        ? ''
        : typed.isNotEmpty
        ? typed
        : library.passwordOf(source.id) ?? '';
    setState(() {
      _testing = true;
      _testResult = null;
      _testOk = false;
    });
    final error = await library.testConnection(source, effective);
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testOk = error == null;
      _testResult = error;
    });
  }

  void _save() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    if (_kind == MediaSourceKind.local &&
        !Directory(_addressController.text.trim()).existsSync()) {
      setState(() {
        _testOk = false;
        _testResult = '目录不存在，请重新选择';
      });
      return;
    }
    final password = _passwordController.text;
    Navigator.pop(context, (
      _buildSource(),
      password.isEmpty ? null : password,
    ));
  }

  Widget _field(
    TextEditingController controller,
    String label,
    String hint, {
    Key? key,
    String? Function(String?)? validator,
  }) {
    return TextFormField(
      key: key,
      controller: controller,
      spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
      validator:
          validator ??
          (value) => value == null || value.trim().isEmpty ? '请填写$label' : null,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
      ),
    );
  }

  String? _validateAddress(String? value) {
    if (value == null || value.trim().isEmpty) return '请填写服务器地址';
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !uri.hasScheme ||
        uri.host.isEmpty ||
        !['http', 'https'].contains(uri.scheme)) {
      return '请输入有效的 http 或 https 地址';
    }
    return null;
  }

  String? _validateServerAddress(String? value) {
    final normalized = JellyfinService.normalizeBaseUrl(value ?? '');
    if (normalized.isEmpty) return '请填写服务器地址';
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.isEmpty) return '请输入有效的服务器地址';
    return null;
  }

  String? _validateSmbAddress(String? value) {
    final normalized = SmbService.normalizeAddress(value ?? '');
    final parts = normalized
        .replaceFirst(RegExp(r'^\\+'), '')
        .split(r'\')
        .where((part) => part.isNotEmpty);
    if (parts.length < 2) return r'请填写 \\服务器\共享 形式的地址';
    return null;
  }

  String? _validateLocalPath(String? value) {
    final path = value?.trim() ?? '';
    if (path.isEmpty) return '请选择本地目录';
    if (!Directory(path).isAbsolute) return '请填写完整的绝对路径';
    return null;
  }

  Future<void> _pickDirectory() async {
    final selected = await getDirectoryPath(confirmButtonText: '选择目录');
    if (selected == null || !mounted) return;
    setState(() {
      _addressController.text = selected;
      if (_nameController.text.trim().isEmpty) {
        _nameController.text = _basename(selected);
      }
      _testResult = null;
      _testOk = false;
    });
  }

  String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final parts = normalized
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList();
    return parts.isEmpty ? '本地媒体库' : parts.last;
  }
}

/// 外观选项卡片：图标 + 界面缩略预览 + 名称，选中态用主色描边。
class _ThemeOptionTile extends StatelessWidget {
  const _ThemeOptionTile({
    required this.mode,
    required this.label,
    required this.icon,
    required this.selected,
    super.key,
  });

  final ThemeMode mode;
  final String label;
  final IconData icon;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => ThemeController.instance.setMode(mode),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          width: 172,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: selected ? colors.primarySoft : colors.surface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected
                  ? colors.primary.withValues(alpha: 0.45)
                  : colors.border,
              width: selected ? 1.4 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    icon,
                    size: 18,
                    color: selected ? colors.primary : colors.iconMuted,
                  ),
                  const Spacer(),
                  if (selected)
                    Icon(
                      Icons.check_circle_rounded,
                      size: 16,
                      color: colors.primary,
                    ),
                ],
              ),
              const SizedBox(height: 10),
              _ThemePreview(mode: mode),
              const SizedBox(height: 9),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? colors.primary : colors.text,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 缩略预览：一块侧栏 + 两行内容条，按模式给出对应明暗。
class _ThemePreview extends StatelessWidget {
  const _ThemePreview({required this.mode});

  final ThemeMode mode;

  static const _lightPage = Color(0xFFFFFFFF);
  static const _lightBar = Color(0xFFE3E3DA);
  static const _lightSide = Color(0xFFF5F6F8);
  static const _darkPage = Color(0xFF15171A);
  static const _darkBar = Color(0xFF4A5158);
  static const _darkSide = Color(0xFF1B1E22);

  @override
  Widget build(BuildContext context) {
    if (mode == ThemeMode.system) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          height: 54,
          child: Row(
            children: [
              Expanded(child: _panel(_lightSide, _lightPage, _lightBar)),
              Expanded(child: _panel(_darkSide, _darkPage, _darkBar)),
            ],
          ),
        ),
      );
    }
    final dark = mode == ThemeMode.dark;
    return _panel(
      dark ? _darkSide : _lightSide,
      dark ? _darkPage : _lightPage,
      dark ? _darkBar : _lightBar,
    );
  }

  Widget _panel(Color side, Color page, Color bar) {
    return Container(
      height: 54,
      decoration: BoxDecoration(
        color: page,
        border: Border.all(color: bar, width: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Container(width: 14, height: double.infinity, color: side),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _bar(bar, 0.62),
                const SizedBox(height: 5),
                _bar(bar, 0.42),
              ],
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }

  Widget _bar(Color color, double widthFactor) {
    return FractionallySizedBox(
      widthFactor: widthFactor,
      child: Container(
        height: 5,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(3),
        ),
      ),
    );
  }
}

/// 「软件更新」卡片：GitHub Releases 比对版本 → 下载安装包 → 启动安装。
///
/// Windows 走 Inno Setup 向导（自动处理正在运行的应用）；macOS 挂载
/// dmg；Android 授权后唤起系统安装器；iOS 未签名不提供应用内更新。
class _UpdateCard extends StatefulWidget {
  const _UpdateCard();

  @override
  State<_UpdateCard> createState() => _UpdateCardState();
}

class _UpdateCardState extends State<_UpdateCard> {
  bool _busy = false;
  String? _status;
  String? _error;
  double? _progress;
  ReleaseInfo? _latest;
  String? _downloadedPath;
  String _current = '';

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform().then((info) {
      if (mounted) setState(() => _current = info.version);
    });
  }

  Future<void> _check() async {
    setState(() {
      _busy = true;
      _error = null;
      _latest = null;
      _downloadedPath = null;
      _status = '正在检查更新…';
    });
    final latest = await UpdateService.checkLatest();
    if (!mounted) return;
    if (latest == null) {
      setState(() {
        _busy = false;
        _error = '检查失败，请确认网络后重试';
      });
      return;
    }
    if (!UpdateService.isNewer(latest.version, _current)) {
      setState(() {
        _busy = false;
        _status = '已是最新版本 ${_current.isEmpty ? latest.version : _current}';
      });
      return;
    }
    if (UpdateService.assetForPlatform(latest) == null) {
      setState(() {
        _busy = false;
        _status = '新版本 ${latest.version} 已发布，请到发布页手动下载';
      });
      return;
    }
    setState(() {
      _busy = false;
      _latest = latest;
      _status = '发现新版本 ${latest.version}';
    });
  }

  Future<void> _download() async {
    final latest = _latest;
    final asset = latest == null
        ? null
        : UpdateService.assetForPlatform(latest);
    if (asset == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _status = '正在下载 ${asset.name}…';
      _progress = 0.0;
    });
    final path = await UpdateService.download(
      asset,
      onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      },
      onStatus: (status) {
        if (mounted) setState(() => _status = status);
      },
    );
    if (!mounted) return;
    if (path == null) {
      setState(() {
        _busy = false;
        _error = '下载失败，请检查网络后重试';
      });
      return;
    }
    setState(() {
      _busy = false;
      _downloadedPath = path;
      _status = '下载完成';
    });
  }

  Future<void> _runInstaller() async {
    final path = _downloadedPath;
    if (path == null) return;
    bool started;
    try {
      started = await UpdateService.launch(path);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = '启动安装失败：$error');
      return;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(started ? '安装程序已启动，按向导完成升级即可' : '请在系统设置中允许安装后重试'),
        ),
      );
  }

  void _openReleasePage() {
    final url = _latest?.htmlUrl;
    if (url == null || url.isEmpty) return;
    UpdateService.openUrl(url);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final canDownload = _latest != null && _downloadedPath == null;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '软件更新',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: colors.text,
            ),
          ),
          const SizedBox(height: 8),
          if (_error != null)
            Text(_error!, style: TextStyle(fontSize: 12, color: colors.danger)),
          if (_status != null)
            Text(
              _status!,
              style: TextStyle(fontSize: 12.5, color: colors.muted),
            ),
          if (_busy && _progress != null) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: _progress,
                minHeight: 4,
                backgroundColor: colors.border,
                valueColor: AlwaysStoppedAnimation(colors.primary),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            children: [
              if (_downloadedPath != null)
                FilledButton.icon(
                  onPressed: _busy ? null : _runInstaller,
                  icon: const Icon(Icons.install_desktop_rounded, size: 17),
                  label: const Text('运行安装程序'),
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.primary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                  ),
                )
              else if (canDownload)
                FilledButton.icon(
                  onPressed: _busy ? null : _download,
                  icon: const Icon(Icons.download_rounded, size: 17),
                  label: const Text('下载并安装'),
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.primary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                  ),
                )
              else
                OutlinedButton.icon(
                  onPressed: _busy ? null : _check,
                  icon: _busy
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colors.primary,
                          ),
                        )
                      : const Icon(Icons.refresh_rounded, size: 17),
                  label: const Text('检查更新'),
                ),
              if (_latest != null)
                TextButton(
                  onPressed: _openReleasePage,
                  child: const Text('前往发布页'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
