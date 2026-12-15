import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inklayer_flutter/src/api/api_client.dart';
import 'package:inklayer_flutter/src/app/app_shell.dart';
import 'package:inklayer_flutter/src/platform/config_store.dart';
import 'package:inklayer_flutter/src/ui/theme.dart';
import 'package:inklayer_flutter/src/viewer/viewer_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object body, {int status = 200}) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

const _alphaJson = {
  'doc_id': 'doc-alpha',
  'path': r'D:\Library\alpha.pdf',
  'byte_size': 1048576,
  'page_count': 5,
  'epoch': 0,
  'ink_rev': 2,
  'status': 'live',
  'last_seen_at': 1700000000000,
};

class _Harness {
  _Harness(this.prefs, this.requests);

  final SharedPreferences prefs;
  final List<http.Request> requests;

  ApiClient clientFactory(Config config) {
    return ApiClient(
      baseUrl: config.serverUrl,
      token: config.token,
      httpClient: MockClient((request) async {
        requests.add(request);
        if (request.url.path == '/api/v1/vaults') {
          return _json({'vaults': <Object>[]});
        }
        return _json({
          'docs': [_alphaJson],
        });
      }),
    );
  }

  Widget build({ValueChanged<String>? onOpenDoc}) {
    return AppShell(
      configStore: ConfigStore(preferences: prefs),
      themeModeStore: ThemeModeStore(preferences: prefs),
      clientFactory: clientFactory,
      onOpenDoc: onOpenDoc,
      enableControlChannel: false,
    );
  }
}

Future<_Harness> _connectedHarness() async {
  SharedPreferences.setMockInitialValues({
    ConfigStore.serverUrlKey: 'http://127.0.0.1:7801',
    ThemeModeStore.storageKey: 'light',
  });
  FlutterSecureStorage.setMockInitialValues({ConfigStore.tokenKey: 'tok'});
  final prefs = await SharedPreferences.getInstance();
  return _Harness(prefs, <http.Request>[]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('没有令牌时启动显示连接页', (tester) async {
    SharedPreferences.setMockInitialValues({
      ConfigStore.serverUrlKey: 'http://localhost:9000',
    });
    FlutterSecureStorage.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final harness = _Harness(prefs, <http.Request>[]);

    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();

    expect(find.text('PDF 手写客户端'), findsOneWidget);
    expect(find.text('http://localhost:9000'), findsOneWidget);
    expect(harness.requests, isEmpty);
  });

  testWidgets('已有令牌时进入文档库并打开文档占位', (tester) async {
    final harness = await _connectedHarness();
    String? opened;

    await tester.pumpWidget(harness.build(onOpenDoc: (id) => opened = id));
    await tester.pumpAndSettle();

    expect(find.text('文档库'), findsOneWidget);
    expect(find.text('alpha.pdf'), findsOneWidget);
    expect(find.text('选择 PDF 开始书写'), findsOneWidget);
    expect(find.text('127.0.0.1:7801'), findsOneWidget);
    expect(
      harness.requests.every(
        (request) => request.headers['Authorization'] == 'Bearer tok',
      ),
      isTrue,
    );

    await tester.tap(find.text('alpha.pdf'));
    await tester.pump();

    expect(find.byType(ViewerPage), findsOneWidget);
    expect(opened, 'doc-alpha');
  });

  testWidgets('主题菜单切换为深色并持久化', (tester) async {
    final harness = await _connectedHarness();

    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();

    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.light,
    );

    await tester.tap(find.byTooltip('切换主题'));
    await tester.pumpAndSettle();
    expect(find.text('深色'), findsOneWidget);

    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<ThemeMode>, '深色'),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.dark,
    );
    expect(harness.prefs.getString(ThemeModeStore.storageKey), 'dark');
  });

  testWidgets('断开连接清除令牌但保留地址', (tester) async {
    final harness = await _connectedHarness();

    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('断开连接'));
    await tester.pumpAndSettle();
    expect(find.text('断开连接？'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '断开连接'));
    await tester.pumpAndSettle();

    expect(find.text('PDF 手写客户端'), findsOneWidget);
    expect(
      await const FlutterSecureStorage().read(key: ConfigStore.tokenKey),
      isNull,
    );
    expect(
      harness.prefs.getString(ConfigStore.serverUrlKey),
      'http://127.0.0.1:7801',
    );
  });

  testWidgets('窄屏通过抽屉打开文档库', (tester) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.physicalSize = const Size(500, 820);
    tester.view.devicePixelRatio = 1.0;

    final harness = await _connectedHarness();

    await tester.pumpWidget(harness.build());
    await tester.pumpAndSettle();

    expect(find.text('选择 PDF 开始书写'), findsOneWidget);
    expect(find.byTooltip('打开文档库'), findsOneWidget);
    expect(find.text('alpha.pdf'), findsNothing);

    await tester.tap(find.byTooltip('打开文档库'));
    await tester.pumpAndSettle();
    expect(find.text('alpha.pdf'), findsOneWidget);

    await tester.tap(find.text('alpha.pdf'));
    await tester.pump();
    expect(find.byType(ViewerPage), findsOneWidget);
    // The viewer document bar now shows the same file name.
    expect(find.text('alpha.pdf'), findsOneWidget);
  });
}
