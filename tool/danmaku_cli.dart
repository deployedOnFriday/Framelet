// 弹幕源排查工具：
//   dart run tool/danmaku_cli.dart "凡人修仙传" 203
//   dart run tool/danmaku_cli.dart "凡人修仙传" 27 "凡人修仙传 慕兰之战" 27
//
// 会按播放页的顺序查询已启用的源，并打印候选与弹幕条数。
// 第三、四个参数是可选的篇章候选（标题 + 篇章内集号）。
// 仅用于开发排查，不影响应用运行。
import 'dart:io';

import 'package:framelet/services/danmaku_service.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln(
      '用法: dart run tool/danmaku_cli.dart <剧名> <集号> [篇章名] [篇章集号]',
    );
    exitCode = 64;
    return;
  }
  final title = args[0];
  final episode = int.tryParse(args[1]);
  if (episode == null) {
    stderr.writeln('集号必须是数字');
    exitCode = 64;
    return;
  }
  final alternates = <DanmakuQuery>[];
  if (args.length >= 3 && args[2].trim().isNotEmpty) {
    final altEpisode = args.length >= 4
        ? int.tryParse(args[3]) ?? episode
        : episode;
    alternates.add(DanmakuQuery(args[2].trim(), altEpisode));
  }

  stdout.writeln(
    '源: ${DanmakuService.enabledBackends.map((e) => e.name).join(', ')}',
  );
  stdout.writeln('搜索: $title #$episode');
  if (alternates.isNotEmpty) {
    stdout.writeln(
      '候选: ${alternates.map((e) => '${e.anime} #${e.episode}').join(' / ')}',
    );
  }
  try {
    final candidates = await DanmakuService.searchEpisodes(
      anime: title,
      episode: episode,
      alternates: alternates,
    );
    stdout.writeln('候选 ${candidates.length} 个：');
    for (final candidate in candidates) {
      stdout.writeln('  [${candidate.backendLabel}] ${candidate.animeTitle} · '
          '${candidate.episodeTitle} (${candidate.episodeId})');
    }
    if (candidates.isEmpty) return;
    final comments = await DanmakuService.comments(candidates.first);
    stdout.writeln('首个候选弹幕 ${comments.length} 条');
    if (comments.isNotEmpty) {
      stdout.writeln('时间范围 ${comments.first.timeSec} - ${comments.last.timeSec}');
      stdout.writeln('示例: ${comments.take(3).map((e) => e.text).join(' | ')}');
    }
  } on DanmakuException catch (error) {
    stderr.writeln('失败: $error');
    exitCode = 1;
  }
}
