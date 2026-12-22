import 'package:framelet/services/credential_store.dart';

/// 测试专用内存凭据存储，支持按 key 注入一次读取/清理故障。
class MemoryCredentialStore extends CredentialStore {
  final Map<String, String> values = {};

  /// 下一次读取该 key 时抛错（模拟安全存储读取异常）。
  final Set<String> failReadOnce = {};

  /// 下一次删除该 key 时抛错（模拟旧副本清理失败）。
  final Set<String> failDeleteOnce = {};

  String? _read(String key) {
    if (failReadOnce.remove(key)) {
      throw StateError('模拟读取失败：$key');
    }
    return values[key];
  }

  Future<void> _delete(String key) async {
    if (failDeleteOnce.remove(key)) {
      throw StateError('模拟删除失败：$key');
    }
    values.remove(key);
  }

  @override
  Future<String?> read(String key) async => _read(key);

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) => _delete(key);

  @override
  Future<String?> readSources() async => _read('framelet.sources');

  @override
  Future<void> writeSources(String json) async =>
      values['framelet.sources'] = json;

  @override
  Future<String?> readPassword(String sourceId) async =>
      _read('framelet.pwd.$sourceId');

  @override
  Future<void> writePassword(String sourceId, String password) async =>
      values['framelet.pwd.$sourceId'] = password;

  @override
  Future<void> deletePassword(String sourceId) => _delete('framelet.pwd.$sourceId');
}
