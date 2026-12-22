# 拾帧 Framelet 修复与优化实施报告

- 基线版本：`0.2.11+61`
- 执行环境：Windows 11（10.0.26300），Flutter `3.47.8`（项目自带 `.toolchain/flutter`），Dart `3.13.7`
- 基线结果：`flutter analyze` 通过；`flutter test --reporter expanded` 208 个测试全部通过（约 9 秒）
- 本批结果：`flutter analyze` 通过；`flutter test --reporter expanded` **246 个测试全部通过**（约 9 秒）
- 基线快照：`D:\VibeCoding\Framelet-baseline-snapshot`（项目外，仅用于对照，未复制任何真实用户数据库或媒体目录）

## 一、修改文件清单

### 新增文件

| 文件 | 用途 |
| --- | --- |
| `lib/services/playback_session.dart` | 播放会话序号、字幕手动优先守卫、自动连播单次推进守卫 |
| `lib/services/recent_playback.dart` | 普通首页与电视首页共享的最近播放筛选/分组规则 |
| `lib/services/startup_trace.dart` | 启动阶段计时点与报告输出 |
| `lib/widgets/framelet_bootstrap.dart` | 启动载入/失败重试外壳，加载完成后再进入应用 |
| `.github/workflows/check.yml` | PR 与版本标签的独立检查工作流（pub get / analyze / test） |
| `test/sqlite_framelet_store_test.dart` | 旧库升级、SQLite 迁移兼容、事务校验测试 |
| `test/migration_recovery_test.dart` | 旧版迁移中断、损坏、清理失败、重试测试 |
| `test/scan_reconciliation_test.dart` | 部分扫描、根目录失败、截断、事务回滚、过期结果测试 |
| `test/incremental_scrape_test.dart` | 万条库单行更新/零写入、刮削并发覆盖保护、进度通知测试 |
| `test/playback_session_test.dart` | A→B→A 乱序、手动字幕优先、退出/连播测试 |
| `test/recent_playback_test.dart` | 跨端继续观看规则、隐藏源/跨源同名测试 |
| `test/sync_scheduler_test.dart` | 多源同步失败/慢源/同时触发与刮削队列测试 |
| `test/jellyfin_sync_test.dart` | 远端简介/评分刷新、手动匹配保留、分页失败测试 |
| `test/startup_bootstrap_test.dart` | 启动载入/失败/重试与计时报告测试 |
| `test/workflow_contract_test.dart` | 发布检查、签名、空产物约束的静态契约测试 |
| `test/support/memory_credential_store.dart` | 支持读取/清理故障注入的测试凭据存储 |
| `tool/benchmark_test.dart` | T17 可离线运行的 SQLite 存储层性能对照脚本 |
| `docs/optimization-report.md` | 本报告 |

### 修改文件

| 文件 | 主要变化 |
| --- | --- |
| `lib/models/media_source.dart` | `ScannedVideo.metadataOrigin`（manual/auto/remote）、`ScanResult.complete/failedDirectories/truncationReason`、`copyWith(clearMetadataOrigin)` |
| `lib/services/framelet_store.dart` | `sources.enabled` 新库建表与旧库补列；`videos.metadata_origin` 补列；`commitScan(ScanDelta)` 原子差集提交；`updateScrapeVideos` 条件更新（不插入、指纹匹配）；`importLegacySource` 源级原子导入与迁移标记；`SqliteFrameletStore(databasePath:)`、`close()`；旧数据 JSON 空数组快速跳过解码 |
| `lib/services/media_library.dart` | 源级迁移恢复与可见告警/重试；扫描结果合并（完整/部分/截断/去重）；提交成功后才更新内存；`ScanOutcome`/`SyncRoundResult`；配置版本使过期结果失效；`updateScrapeVideos` 条件写入与条目版本守卫；进度独立 `ValueNotifier`；自动刮削队列合并与每轮同步只调度一次；首页轮播内容版本；最近播放规则抽取；Jellyfin 元数据比较与手动覆盖保留；启动计时点 |
| `lib/services/local_media_service.dart` | 根目录读取失败显式抛错；记录失败子目录、截断原因与上限参数；空目录标记为完整扫描 |
| `lib/services/webdav_service.dart` | 根目录失败直接失败；记录子目录失败；条目缺字段按失败处理；截断原因与上限参数 |
| `lib/services/jellyfin_service.dart` | 按页转换、首屏图片并发下载、非首屏图片延迟下载；缺 `Items` 字段失败；`metadataOrigin=remote`；异常隔离不阻塞入库；测试请求注入钩子 |
| `lib/pages/player_page.dart` | 播放会话序号贯穿打开/切集/重试；字幕/弹幕/探测/错误提示校验会话；旧请求不清理新加载状态；远端地址解析纳入打开异常并支持重试；字幕手动选择守卫；完播事件校验会话与单次推进 |
| `lib/pages/settings_page.dart` | 编辑表单保留 `enabled`；扫描/刮削进度局部订阅；部分完成/失败信息与重试入口；旧版迁移告警横幅与重试 |
| `lib/pages/home_page.dart` | 轮播按内容版本缓存；分类卡片惰性转换取够即停；最近播放使用共享规则 |
| `lib/pages/tv_home_page.dart` | 同普通首页：轮播缓存、惰性转换、共享最近播放规则（保留 8 条上限） |
| `lib/widgets/app_shell.dart` | 同步使用逐源报告；显示成功/失败源与重试；忙碌提示 |
| `lib/main.dart` | 启动改为 `FrameletBootstrap`；诊断任务延迟到首屏就绪后；启动计时点 |
| `.github/workflows/release.yml` | 新增独立 `check` 作业前置校验；三平台依赖 check；发布依赖 check 且至少一个有效产物、列明缺失平台；Android 缺签名停止该平台并拒绝 debug 证书 |
| `android/app/build.gradle.kts` | release 构建不再回退 debug 签名配置 |
| `README.md` | 工具链版本、自动检查/发布、平台与媒体源支持范围、数据迁移与备份说明 |
| `test/widget_test.dart` | 新增 T11 修改海报后首页立即刷新用例 |

## 二、数据兼容性与回退方法

- 数据库升级只做增量补列（`sources.enabled`、`videos.metadata_origin`），不删表、不清空旧记录；旧记录 `enabled` 默认 `1`（保持原先开启行为）。
- 旧版安全存储迁移以源 ID 记录完成标记，导入与标记同一事务提交；SQLite 已有记录优先，旧视频只补缺失路径，不覆盖手动匹配；全部源核验通过后才清理旧键，清理失败可重试。
- 扫描使用显式事务：视频增删改与同步状态同一事务提交；部分扫描/截断不推断删除；失败回滚后保留上次成功内存与数据库快照。
- 回退到旧版时，旧版不会读取 `enabled` 字段，因此会忽略用户的「隐藏源」状态；`metadata_origin` 为新增可空列，旧版可忽略。不要通过删除数据库或清空配置解决升级失败。
- 依赖与技术栈未变：Flutter、media_kit、SQLite、现有界面风格和业务交互均保留。

## 三、测试与验收结果

执行命令（PowerShell，项目根目录）：

```powershell
.\.toolchain\flutter\bin\flutter.bat --version
.\.toolchain\flutter\bin\flutter.bat pub get
.\.toolchain\flutter\bin\flutter.bat analyze
.\.toolchain\flutter\bin\flutter.bat test --reporter expanded
```

结果：

- `flutter analyze`：No issues found
- `flutter test --reporter expanded`：**+246: All tests passed!**
- 既有 208 个测试全部保留并通过；新增 38 个（含 T01–T16 自动化与 T17 基准脚本）。

| 用例 | 结果 | 覆盖测试/方式 |
| --- | --- | --- |
| T01 无 enabled 旧库升级、关源、改名、重启两次 | 通过 | `test/sqlite_framelet_store_test.dart`（真实临时 SQLite、旧表结构） |
| T02 两源迁移第二源首次写入抛错、重启恢复 | 通过 | `test/migration_recovery_test.dart`（内存+临时 SQLite） |
| T03 旧 JSON 损坏、清理失败、SQLite 已有手动匹配 | 通过 | `test/migration_recovery_test.dart`、`sqlite_framelet_store_test.dart` |
| T04 A 新增、B 子目录失败、保留海报与部分完成 | 通过 | `test/scan_reconciliation_test.dart` |
| T05 根目录不可读保留；可读空目录清空索引 | 通过 | `test/scan_reconciliation_test.dart`（注入扫描失败 + 本地空目录） |
| T06 20,000/第 20,001 条截断与恢复 | 通过 | `test/scan_reconciliation_test.dart`（20,001 条内存合成 + 小上限本地扫描） |
| T07 提交写入失败回滚；扫描中切换源目录过期不回写 | 通过 | `test/scan_reconciliation_test.dart` |
| T08 测试失败/单平台失败/缺签名/无产物发布约束 | 通过（静态契约） | `test/workflow_contract_test.dart`（未在 GitHub Actions 实际触发） |
| T09 万条库单条简介更新 1 行；无变化扫描 0 行；另一源不变 | 通过 | `test/incremental_scrape_test.dart`（临时 SQLite 触发器计数） |
| T10 刮削期间重命名/删除/手动重匹配；进度收尾 | 通过 | `test/incremental_scrape_test.dart` |
| T11 100 次纯进度零聚合；改海报首页可见 | 通过 | `test/incremental_scrape_test.dart`、`test/widget_test.dart` |
| T12 A→B→A 乱序返回只接受最新会话 | 通过 | `test/playback_session_test.dart`（可控 Completer） |
| T13 手动选轨优先、加载中退出、自动连播单次推进 | 通过 | `test/playback_session_test.dart` |
| T14 三源失败/慢源/定时+手动同时触发 | 通过 | `test/sync_scheduler_test.dart` |
| T15 远端简介评分更新、手动匹配保留、第二页失败 | 通过 | `test/jellyfin_sync_test.dart`（请求注入分页失败） |
| T16 两端续播规则一致、隐藏源、跨源同名 | 通过 | `test/recent_playback_test.dart` |
| T17 冷启动/扫描滚动/后台刮削同机对照 | **部分完成** | `tool/benchmark_test.dart` 已测存储层前后对照；真实设备 UI 冷启动与滚动帧率未测 |

### T17 基准原始数据

运行：`.\.toolchain\flutter\bin\flutter.bat test tool\benchmark_test.dart --reporter expanded`

环境：Windows 11，Dart 3.13.7，SQLite（sqlite3 2.9.4），同一台设备，顺序执行 5 轮。单位 ms。

| 数据集 | 项目 | 原始 5 轮 | 中位数 | 最慢 |
| ---: | --- | --- | ---: | ---: |
| 1,000 | 冷打开并全量解码 | 18.39, 8.15, 7.69, 8.34, 9.90 | 8.34 | 18.39 |
| 1,000 | 旧版整源重写（改 1 条简介） | 12.56, 6.06, 5.93, 6.04, 5.91 | 6.04 | 12.56 |
| 1,000 | 新版单条条件更新 | 3.08, 1.86, 2.05, 1.91, 2.07 | 2.05 | 3.08 |
| 1,000 | 无变化扫描合并 | 2.54, 0.99, 0.80, 0.72, 0.58 | 0.80 | 2.54 |
| 1,000 | 批量 100 条条件更新 | 3.55, 2.78, 2.97, 2.81, 2.99 | 2.97 | 3.55 |
| 10,000 | 冷打开并全量解码 | 55.60, 47.80, 51.23, 55.35, 49.20 | 51.23 | 55.60 |
| 10,000 | 旧版整源重写（改 1 条简介） | 42.58, 36.04, 35.02, 45.94, 40.07 | 40.07 | 45.94 |
| 10,000 | 新版单条条件更新 | 2.88, 2.03, 1.88, 2.06, 1.90 | 2.03 | 2.88 |
| 10,000 | 无变化扫描合并 | 4.77, 2.54, 3.14, 2.83, 3.34 | 3.14 | 4.77 |
| 10,000 | 批量 100 条条件更新 | 3.16, 2.84, 3.01, 3.02, 2.85 | 3.01 | 3.16 |

视频表受影响行数对照（SQL 行数，非帧率/磁盘写入字节）：

| 单源视频数 | 旧版保存一次（删除+插入全源） | 新版单条简介更新 | 新版无变化扫描 |
| ---: | ---: | ---: | ---: |
| 1,000 | 2,000 | 1 | 0 |
| 10,000 | 20,000 | 1 | 0 |
| 20,000 | 40,000 | 1 | 0 |

未改善项/注意：冷打开全量解码仍随库规模线性增长（10,000 条约 51ms 的存储层耗时，不含 UI/演员解析以外页面构建）；尚未拆分数据库 isolate 或做分页/延迟加载，因为当前实测未把主线程阻塞作为主要瓶颈。真实冷启动到可见/可操作、首页滚动 UI/Raster p50/p90/p99 需要设备实测。

## 四、未验证项、剩余风险与后续建议

1. **真实构建与设备冒烟未验证**：本机缺少 Android SDK，未构建 Windows/Android/macOS 产物，也未进行真机播放、手机手势、电视遥控焦点与真实 WebDAV/SMB/Jellyfin 网络测试。Android Gradle 签名改动仅经过静态契约检查，未实际编译 APK。
2. **T17 设备侧未完成**：已给出存储层前后对照和行数统计，但未在同一设备构建模式下记录真实应用冷启动、扫描中滚动首页、后台 100 条网络刮削的 UI/Raster 帧时间与中位数/最慢值；需要在具备完整工具链和测试媒体的设备上补齐。
3. **T08 未在 GitHub Actions 实际运行**：已通过静态测试校验 `check.yml`/`release.yml` 条件、Android 签名失败分支、空产物阻止发布和缺失平台说明；发布页实际效果需在仓库 push 标签后验证。
4. **真实网络刮削队列**：T14 验证了同步轮次、失败/慢源报告、去重计数与待处理源入队；真正“旧刮削仍在运行时完成后自动处理合并队列”的完整网络链路未做端到端测试（测试以 `scraping=true` 模拟执行中并断言队列合并）。
5. **旧版迁移边角**：旧版 `enabled` 从未持久化，升级后无法推断历史关闭状态，首次默认开启；这是文档已说明的预期限制。清理失败提示可在设置页重试，但若用户直接回退旧版本，旧版不会尊重新增的关闭状态。
6. **启动优化**：已记录 `db_open`、迁移、视频解码、首次可见、首帧与首屏可操作计时点，并在启动外壳区分载入/失败/空库；未实现独立数据库 isolate 或按需分页解码。启动计时日志默认仅 `debugPrint`，可用 `--dart-define=FRAMELET_STARTUP_LOG=true` 落盘到临时目录。
7. **测试环境说明**：本机 `%LOCALAPPDATA%\Pub` 缓存不可写，运行测试时使用了项目外的本地 `PUB_CACHE` 与临时目录；`pubspec.yaml` 及依赖版本未改动。

## 五、后续功能池（未纳入本批）

按路线图：媒体库备份恢复、NFO/本地海报优先、可取消/重试的刮削任务列表；本地目录监听、重复影片/多版本管理；跨设备同步、在线字幕和多用户记录需另立产品方案。
