import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inklayer_flutter/src/api/api_client.dart';
import 'package:inklayer_flutter/src/platform/config_store.dart';
import 'package:inklayer_flutter/src/ui/connect_page.dart';
import 'package:inklayer_flutter/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

http.Response _json(Object body, {int status = 200}) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('连接成功后保存并回调配置', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);
    Config? connected;
    final requests = <http.Request>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: ConnectPage(
          store: store,
          initialConfig: const Config(
            serverUrl: 'http://127.0.0.1:7801',
            token: '',
          ),
          onConnected: (config) => connected = config,
          clientFactory: (config) => ApiClient(
            baseUrl: config.serverUrl,
            token: config.token,
            httpClient: MockClient((request) async {
              requests.add(request);
              return _json({'docs': <Object>[], 'limit': 1, 'offset': 0});
            }),
          ),
        ),
      ),
    );

    expect(find.text('PDF 手写客户端'), findsOneWidget);

    await tester.enterText(find.byType(TextField).at(1), 'my-token');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(requests, hasLength(1));
    expect(requests.single.headers['Authorization'], 'Bearer my-token');
    expect(connected, isNotNull);
    expect(connected!.serverUrl, 'http://127.0.0.1:7801');
    expect(connected!.token, 'my-token');
    expect(prefs.getString(ConfigStore.serverUrlKey), 'http://127.0.0.1:7801');
    expect(
      await const FlutterSecureStorage().read(key: ConfigStore.tokenKey),
      'my-token',
    );
  });

  testWidgets('令牌无效时显示中文错误且不回调', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);
    Config? connected;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: ConnectPage(
          store: store,
          initialConfig: const Config(
            serverUrl: 'http://127.0.0.1:7801',
            token: '',
          ),
          onConnected: (config) => connected = config,
          clientFactory: (config) => ApiClient(
            baseUrl: config.serverUrl,
            token: config.token,
            httpClient: MockClient(
              (_) async => _json({
                'error': {
                  'code': 'E_UNAUTHORIZED',
                  'message': 'missing or invalid bearer token',
                },
              }, status: 401),
            ),
          ),
        ),
      ),
    );

    await tester.enterText(find.byType(TextField).at(1), 'bad');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(connected, isNull);
    expect(find.textContaining('访问令牌无效'), findsOneWidget);
  });

  testWidgets('地址为空或令牌为空时本地校验', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);
    var factoryCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: ConnectPage(
          store: store,
          initialConfig: const Config(serverUrl: '', token: ''),
          onConnected: (_) {},
          clientFactory: (config) {
            factoryCalls += 1;
            return ApiClient(
              baseUrl: config.serverUrl,
              token: config.token,
              httpClient: MockClient((_) async => _json({})),
            );
          },
        ),
      ),
    );

    await tester.tap(find.byType(FilledButton));
    await tester.pump();

    expect(find.textContaining('请输入访问令牌'), findsOneWidget);
    expect(factoryCalls, 0);
  });

  testWidgets('令牌显示与隐藏切换', (tester) async {
    final prefs = await SharedPreferences.getInstance();
    final store = ConfigStore(preferences: prefs);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: ConnectPage(
          store: store,
          initialConfig: const Config(
            serverUrl: 'http://127.0.0.1:7801',
            token: 'hidden',
          ),
          onConnected: (_) {},
          clientFactory: (config) => ApiClient(
            baseUrl: config.serverUrl,
            token: config.token,
            httpClient: MockClient((_) async => _json({})),
          ),
        ),
      ),
    );

    final tokenField = find.byType(TextField).at(1);
    expect(tester.widget<TextField>(tokenField).obscureText, isTrue);

    await tester.tap(find.byTooltip('显示令牌'));
    await tester.pump();

    expect(tester.widget<TextField>(tokenField).obscureText, isFalse);
    expect(find.byTooltip('隐藏令牌'), findsOneWidget);
  });
}
