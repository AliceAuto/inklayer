import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 服务端连接配置。
///
/// [serverUrl] 为非敏感信息，保存在 SharedPreferences；[token] 属于凭据，
/// 单独保存在系统安全存储中。
class Config {
  const Config({required this.serverUrl, required this.token});

  final String serverUrl;
  final String token;

  bool get hasToken => token.trim().isNotEmpty;

  Config copyWith({String? serverUrl, String? token}) {
    return Config(
      serverUrl: serverUrl ?? this.serverUrl,
      token: token ?? this.token,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is Config &&
        other.serverUrl == serverUrl &&
        other.token == token;
  }

  @override
  int get hashCode => Object.hash(serverUrl, token);

  @override
  String toString() {
    return 'Config(serverUrl: $serverUrl, token: '
        '${token.isEmpty ? '<empty>' : '<redacted>'})';
  }
}

/// 读写 [Config]：地址进 SharedPreferences，令牌进系统安全存储。
class ConfigStore {
  ConfigStore({this.preferences, FlutterSecureStorage? secureStorage})
    : _secureStorage = secureStorage ?? const FlutterSecureStorage();

  static const String serverUrlKey = 'inklayer:config:url';
  static const String tokenKey = 'inklayer:config:token';
  static const String defaultServerUrl = 'http://127.0.0.1:7801';

  /// Compile-time development overrides (`--dart-define`). Empty in release
  /// builds unless explicitly provided.
  static const String _devServerUrl = String.fromEnvironment(
    'INKLAYER_DEV_SERVER',
  );
  static const String _devToken = String.fromEnvironment('INKLAYER_DEV_TOKEN');

  /// 可注入的偏好存储（测试用）；为空时使用全局实例。
  final SharedPreferences? preferences;
  final FlutterSecureStorage _secureStorage;

  SharedPreferences? _cachedPreferences;

  Future<SharedPreferences> _prefs() async {
    final injected = preferences;
    if (injected != null) {
      return injected;
    }
    return _cachedPreferences ??= await SharedPreferences.getInstance();
  }

  /// 读取配置；读取失败时回退到默认值，保证应用仍能启动。
  Future<Config> load() async {
    var serverUrl = defaultServerUrl;
    try {
      final prefs = await _prefs();
      final stored = prefs.getString(serverUrlKey)?.trim() ?? '';
      if (stored.isNotEmpty) {
        serverUrl = stored;
      } else if (_devServerUrl.isNotEmpty) {
        serverUrl = _devServerUrl;
      }
    } catch (_) {
      // 配置读取失败不应阻止用户手动连接。
    }

    var token = '';
    try {
      token = (await _secureStorage.read(key: tokenKey))?.trim() ?? '';
      if (token.isEmpty && _devToken.isNotEmpty) {
        token = _devToken;
      }
    } catch (_) {
      // 安全存储不可用时按未登录处理。
    }

    return Config(serverUrl: serverUrl, token: token);
  }

  /// 保存配置。令牌为空时会从安全存储中删除。
  Future<void> save(Config config) async {
    final prefs = await _prefs();
    final url = config.serverUrl.trim();
    await prefs.setString(serverUrlKey, url.isEmpty ? defaultServerUrl : url);

    final token = config.token.trim();
    if (token.isEmpty) {
      await _secureStorage.delete(key: tokenKey);
    } else {
      await _secureStorage.write(key: tokenKey, value: token);
    }
  }

  /// 只更新服务端地址，保留现有令牌。
  Future<void> saveServerUrl(String serverUrl) async {
    final prefs = await _prefs();
    final url = serverUrl.trim();
    await prefs.setString(serverUrlKey, url.isEmpty ? defaultServerUrl : url);
  }

  /// 清除令牌但保留服务端地址（用于“断开连接”）。
  Future<void> clearToken() => _secureStorage.delete(key: tokenKey);

  /// 清除全部本地配置。
  Future<void> clear() async {
    try {
      final prefs = await _prefs();
      await prefs.remove(serverUrlKey);
    } finally {
      await _secureStorage.delete(key: tokenKey);
    }
  }
}
