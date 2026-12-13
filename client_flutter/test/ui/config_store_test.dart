import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/platform/config_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('默认配置使用本机地址且无令牌', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);

    final config = await store.load();

    expect(config.serverUrl, ConfigStore.defaultServerUrl);
    expect(config.token, isEmpty);
    expect(config.hasToken, isFalse);
  });

  test('保存后可从偏好与安全存储重新读取', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);

    await store.save(
      const Config(serverUrl: 'http://192.168.1.8:7801', token: 'secret'),
    );

    expect(
      prefs.getString(ConfigStore.serverUrlKey),
      'http://192.168.1.8:7801',
    );
    expect(
      await const FlutterSecureStorage().read(key: ConfigStore.tokenKey),
      'secret',
    );

    final loaded = await store.load();
    expect(loaded.serverUrl, 'http://192.168.1.8:7801');
    expect(loaded.token, 'secret');
    expect(loaded.hasToken, isTrue);
  });

  test('保存空令牌会删除安全存储中的令牌', () async {
    FlutterSecureStorage.setMockInitialValues({ConfigStore.tokenKey: 'old'});
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);

    await store.save(
      const Config(serverUrl: 'http://127.0.0.1:7801', token: ''),
    );

    expect(
      await const FlutterSecureStorage().read(key: ConfigStore.tokenKey),
      isNull,
    );
  });

  test('clearToken 保留地址，clear 清除全部', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);
    await store.save(const Config(serverUrl: 'http://host:9000', token: 'tok'));

    await store.clearToken();
    var loaded = await store.load();
    expect(loaded.serverUrl, 'http://host:9000');
    expect(loaded.token, isEmpty);

    await store.save(loaded.copyWith(token: 'tok2'));
    await store.clear();
    loaded = await store.load();
    expect(loaded.serverUrl, ConfigStore.defaultServerUrl);
    expect(loaded.token, isEmpty);
  });
}
