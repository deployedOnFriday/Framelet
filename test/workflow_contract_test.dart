import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String relative) => File(relative).readAsStringSync();

void main() {
  test('T08：独立检查工作流覆盖 PR 与版本标签，执行指定 Flutter 版本的 analyze/test', () {
    final yaml = _read('.github/workflows/check.yml');
    expect(yaml, contains('pull_request'));
    expect(yaml, contains("tags: ['v*']"));
    expect(yaml, contains("FLUTTER_VERSION: '3.47.8'"));
    expect(yaml, contains('flutter pub get'));
    expect(yaml, contains('flutter analyze'));
    expect(yaml, contains('flutter test'));
    expect(yaml, contains('windows-latest'));
  });

  test('T08：发布工作流依赖检查成功，测试失败或无产物阻止发布', () {
    final yaml = _read('.github/workflows/release.yml');
    // 独立的 check 作业运行静态分析与测试。
    expect(
      RegExp(r'^\s{2}check:\s*$', multiLine: true).hasMatch(yaml),
      isTrue,
    );
    expect(yaml, contains('flutter analyze'));
    expect(yaml, contains('flutter test --reporter expanded'));
    expect(yaml, contains('FLUTTER_VERSION: \'3.47.8\''));
    // 三个平台都依赖 check；发布作业同样依赖 check 且检查成功才执行。
    expect(yaml, contains('needs: [resolve, check]'));
    expect(
      yaml,
      contains("needs.check.result == 'success'"),
    );
    expect(yaml, contains('needs: [resolve, check, windows, android, macos]'));
    expect(yaml, contains('refusing to publish an empty release'));
    expect(yaml, contains('Verify release artifacts'));
    // 允许单平台失败继续发布其他成功平台，并列明缺失平台。
    expect(yaml, contains('append_body: true'));
    expect(yaml, contains('本次发布未包含以下平台'));
  });

  test('T08：缺少正式签名配置不发布 Android 调试包，校验拒绝 debug 证书', () {
    final yaml = _read('.github/workflows/release.yml');
    expect(yaml, contains('Android release signing secrets are missing'));
    expect(yaml, contains('exit 1'));
    expect(
      yaml,
      contains('refusing to publish Android release artifacts'),
    );
    // 不再存在缺签名时回落 debug 签名的警告/继续逻辑。
    expect(yaml, isNot(contains('falling back to debug signing')));
    expect(yaml, isNot(contains('APK is debug-signed; configure')));

    final gradle = _read('android/app/build.gradle.kts');
    // release 构建不再回退到 debug signingConfig。
    expect(gradle, isNot(contains('signingConfigs.getByName("debug")')));
    expect(gradle, contains('signingConfigs.getByName("release")'));
  });

  test('README 说明 SDK 版本、已出包平台与各媒体源支持范围', () {
    final readme = _read('README.md');
    expect(readme, contains('3.47.8'));
    expect(readme, contains('flutter analyze'));
    expect(readme, contains('flutter test'));
    expect(readme, contains('Windows'));
    expect(readme, contains('Android'));
    expect(readme, contains('macOS'));
    for (final feature in ['本地目录', 'WebDAV', 'SMB', 'Jellyfin / Emby']) {
      expect(readme, contains(feature));
    }
    expect(readme, contains('release keystore'));
  });
}
