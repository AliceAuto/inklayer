import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inklayer_flutter/src/api/api_client.dart';
import 'package:inklayer_flutter/src/ui/library_panel.dart';
import 'package:inklayer_flutter/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

http.Response _json(Object body, {int status = 200}) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

Map<String, Object> _doc(String id, String path, {String? vaultPath}) {
  return {
    'doc_id': id,
    'path': path,
    'vault_path': ?vaultPath,
    'byte_size': 1024 * 512,
    'page_count': 8,
    'epoch': 0,
    'ink_rev': 1,
    'status': 'live',
    'last_seen_at': 1700000000000,
  };
}

Widget _host(ApiClient api, ValueChanged<String> onOpen) {
  return MaterialApp(
    theme: AppTheme.light,
    home: Scaffold(
      body: SizedBox(
        width: 380,
        child: LibraryPanel(api: api, onOpenDoc: onOpen),
      ),
    ),
  );
}

void main() {
  testWidgets('加载文档列表并支持搜索与选择', (tester) async {
    final api = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.url.path == '/api/v1/vaults') {
          return _json({'vaults': <Object>[]});
        }
        return _json({
          'docs': [
            _doc('d1', r'D:\Docs\alpha.pdf'),
            _doc('d2', r'D:\Papers\beta.pdf'),
          ],
        });
      }),
    );
    final opened = <String>[];

    await tester.pumpWidget(_host(api, opened.add));
    await tester.pumpAndSettle();

    expect(find.text('文档库'), findsOneWidget);
    expect(find.text('alpha.pdf'), findsOneWidget);
    expect(find.text('beta.pdf'), findsOneWidget);
    expect(find.textContaining('8 页'), findsNWidgets(2));

    await tester.tap(find.text('alpha.pdf'));
    await tester.pump();
    expect(opened, ['d1']);

    await tester.enterText(find.byType(TextField), 'beta');
    await tester.pumpAndSettle();
    expect(find.text('alpha.pdf'), findsNothing);
    expect(find.text('beta.pdf'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'not-found');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的文档'), findsOneWidget);

    api.close();
  });

  testWidgets('重新扫描后刷新列表并显示结果提示', (tester) async {
    var docs = <Map<String, Object>>[_doc('d1', r'D:\Docs\alpha.pdf')];
    var listCalls = 0;
    final api = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.url.path == '/api/v1/vaults') {
          return _json({'vaults': <Object>[]});
        }
        if (request.method == 'POST' &&
            request.url.path == '/api/v1/docs/scan') {
          docs = [
            _doc('d1', r'D:\Docs\alpha.pdf'),
            _doc('d2', r'D:\Docs\beta.pdf'),
          ];
          return _json({
            'added': 1,
            'updated': 0,
            'skipped': 0,
            'errors': <String>[],
          });
        }
        listCalls += 1;
        return _json({'docs': docs});
      }),
    );

    await tester.pumpWidget(_host(api, (_) {}));
    await tester.pumpAndSettle();
    expect(find.text('beta.pdf'), findsNothing);

    await tester.tap(find.byTooltip('重新扫描'));
    await tester.pumpAndSettle();

    expect(listCalls, 2);
    expect(find.text('beta.pdf'), findsOneWidget);
    expect(find.textContaining('新增 1'), findsOneWidget);

    api.close();
  });

  testWidgets('空文档库显示空状态与扫描入口', (tester) async {
    final api = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.url.path == '/api/v1/vaults') {
          return _json({'vaults': <Object>[]});
        }
        return _json({'docs': <Object>[]});
      }),
    );

    await tester.pumpWidget(_host(api, (_) {}));
    await tester.pumpAndSettle();

    expect(find.text('文档库还是空的'), findsOneWidget);
    expect(find.text('重新扫描'), findsOneWidget);

    api.close();
  });

  testWidgets('加载失败显示错误状态并可重试', (tester) async {
    var failedOnce = false;
    final api = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.url.path == '/api/v1/vaults') {
          return _json({'vaults': <Object>[]});
        }
        if (!failedOnce) {
          failedOnce = true;
          return _json({
            'error': {'code': 'E_INTERNAL', 'message': 'boom'},
          }, status: 500);
        }
        return _json({
          'docs': [_doc('d1', r'D:\Docs\alpha.pdf')],
        });
      }),
    );

    await tester.pumpWidget(_host(api, (_) {}));
    await tester.pumpAndSettle();

    expect(find.text('无法加载文档库'), findsOneWidget);
    expect(find.textContaining('服务端内部错误'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('alpha.pdf'), findsOneWidget);
    api.close();
  });

  testWidgets('默认按 vault 文件结构显示文件夹树', (tester) async {
    final api = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.url.path == '/api/v1/vaults') {
          return _json({
            'vaults': [
              {'vault_id': 'vault-a', 'name': 'Vault A', 'doc_count': 3},
            ],
          });
        }
        return _json({
          'docs': [
            _doc(
              'd1',
              '/host/vault/papers/alpha.pdf',
              vaultPath: 'papers/alpha.pdf',
            ),
            _doc(
              'd2',
              '/host/vault/papers/2024/beta.pdf',
              vaultPath: 'papers/2024/beta.pdf',
            ),
            _doc(
              'd3',
              '/host/vault/notes/gamma.pdf',
              vaultPath: 'notes/gamma.pdf',
            ),
          ],
        });
      }),
    );

    await tester.pumpWidget(_host(api, (_) {}));
    await tester.pumpAndSettle();

    // 默认文件夹视图，三个目录和文件都可见。
    expect(find.text('papers'), findsOneWidget);
    expect(find.text('2024'), findsOneWidget);
    expect(find.text('notes'), findsOneWidget);
    expect(find.text('alpha.pdf'), findsOneWidget);
    expect(find.text('beta.pdf'), findsOneWidget);
    expect(find.text('gamma.pdf'), findsOneWidget);

    // 折叠 papers 后，papers 下的文件隐藏，其他目录仍在。
    await tester.tap(find.text('papers'));
    await tester.pumpAndSettle();
    expect(find.text('alpha.pdf'), findsNothing);
    expect(find.text('beta.pdf'), findsNothing);
    expect(find.text('gamma.pdf'), findsOneWidget);

    // 切回平铺视图，目录节点消失。
    await tester.tap(find.byTooltip('切换为平铺视图'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.folder_open_outlined), findsNothing);
    expect(find.text('alpha.pdf'), findsOneWidget);

    api.close();
  });

  testWidgets('切换 vault 后按 vault 过滤文档', (tester) async {
    final seenVaults = <String?>[];
    final api = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.url.path == '/api/v1/vaults') {
          return _json({
            'vaults': [
              {'vault_id': 'vault-a', 'name': 'Vault A', 'doc_count': 1},
              {'vault_id': 'vault-b', 'name': 'Vault B', 'doc_count': 1},
            ],
          });
        }
        final vault = request.headers['X-InkLayer-Vault'];
        seenVaults.add(vault);
        final docs = switch (vault) {
          'vault-a' => [_doc('d1', 'alpha.pdf')],
          'vault-b' => [_doc('d2', 'beta.pdf')],
          _ => [_doc('d1', 'alpha.pdf'), _doc('d2', 'beta.pdf')],
        };
        return _json({'docs': docs});
      }),
    );

    await tester.pumpWidget(_host(api, (_) {}));
    await tester.pumpAndSettle();

    // 首次加载默认选中最近活跃的 vault，而不是“全部仓库”。
    expect(find.text('alpha.pdf'), findsOneWidget);
    expect(find.text('beta.pdf'), findsNothing);
    expect(seenVaults.last, 'vault-a');

    await tester.tap(find.text('Vault A · 1').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部仓库').last);
    await tester.pumpAndSettle();

    expect(find.text('alpha.pdf'), findsOneWidget);
    expect(find.text('beta.pdf'), findsOneWidget);
    expect(seenVaults.last, isNull);

    await tester.tap(find.text('全部仓库').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Vault B · 1').last);
    await tester.pumpAndSettle();

    expect(find.text('alpha.pdf'), findsNothing);
    expect(find.text('beta.pdf'), findsOneWidget);
    expect(seenVaults.last, 'vault-b');
    api.close();
  });
}
