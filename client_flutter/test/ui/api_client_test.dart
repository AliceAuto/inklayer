import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inklayer_flutter/src/api/api_client.dart';

http.Response _json(Object body, {int status = 200}) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

void main() {
  test('baseUrl 规范化：去尾斜杠并在空值时回退默认地址', () {
    expect(ApiClient.normalizeBaseUrl(''), ApiClient.defaultBaseUrl);
    expect(ApiClient.normalizeBaseUrl('   '), ApiClient.defaultBaseUrl);
    expect(
      ApiClient.normalizeBaseUrl('http://127.0.0.1:7801///'),
      'http://127.0.0.1:7801',
    );
    expect(
      ApiClient.normalizeBaseUrl('  https://example.com/  '),
      'https://example.com',
    );
  });

  test('validate 发送 Bearer 令牌并限制 limit=1', () async {
    late http.Request captured;
    final client = ApiClient(
      baseUrl: 'http://example.com/',
      token: 'secret',
      httpClient: MockClient((request) async {
        captured = request;
        return _json({'docs': [], 'limit': 1, 'offset': 0});
      }),
    );

    await client.validate();

    expect(captured.method, 'GET');
    expect(captured.url.path, '/api/v1/docs');
    expect(captured.url.queryParameters['limit'], '1');
    expect(captured.headers['Authorization'], 'Bearer secret');
    client.close();
  });

  test(
    'signed edit link follows the link origin without a bearer token',
    () async {
      late http.Request captured;
      final client = ApiClient(
        baseUrl: 'http://configured.example',
        token: 'secret',
        httpClient: MockClient((request) async {
          captured = request;
          return http.Response('<html>ok</html>', 200);
        }),
      );

      await client.followSignedEditLink(
        server: 'http://link.example:7801/',
        docId: 'a' * 64,
        page: 3,
        target: 'android',
        intent: 'edit',
        expiresAt: 123,
        signature: 'sig',
      );

      expect(captured.url.host, 'link.example');
      expect(captured.url.path, '/edit');
      expect(captured.url.queryParameters['target'], 'android');
      expect(captured.headers.containsKey('Authorization'), isFalse);
      client.close();
    },
  );

  test('listDocs 解析文档摘要', () async {
    final client = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        expect(request.url.queryParameters['limit'], '200');
        return _json({
          'docs': [
            {
              'doc_id': 'd1',
              'path': '/library/a.pdf',
              'byte_size': 1234,
              'page_count': 3,
              'epoch': 0,
              'ink_rev': 2,
              'status': 'live',
              'last_seen_at': 123,
            },
          ],
          'limit': 200,
          'offset': 0,
        });
      }),
    );

    final docs = await client.listDocs();

    expect(docs, hasLength(1));
    expect(docs.single.docId, 'd1');
    expect(docs.single.fileName, 'a.pdf');
    expect(docs.single.pageCount, 3);
    client.close();
  });

  test('scan 与 manifest 解析服务端 JSON', () async {
    final client = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.method == 'POST' &&
            request.url.path == '/api/v1/docs/scan') {
          return _json({
            'added': 1,
            'updated': 2,
            'skipped': 0,
            'errors': <String>[],
          });
        }
        if (request.url.path == '/api/v1/docs/doc-1/manifest') {
          return _json({
            'doc_id': 'doc-1',
            'path': '/library/a.pdf',
            'page_count': 1,
            'pages': [
              {
                'index': 1,
                'width': 100,
                'height': 200,
                'display_width': 100,
                'display_height': 200,
                'cropbox': [0, 0, 100, 200],
                'rotation': 0,
                'object_id': '1,0',
              },
            ],
            'page_box_sig': 'sig',
            'content_hash': 'hash',
            'epoch': 0,
            'ink_rev': 0,
            'pdf_size': 10,
            'status': 'live',
          });
        }
        fail('unexpected request: ${request.method} ${request.url}');
      }),
    );

    final report = await client.scan();
    expect(report.added, 1);
    expect(report.updated, 2);

    final manifest = await client.manifest('doc-1');
    expect(manifest.docId, 'doc-1');
    expect(manifest.pageCount, 1);
    expect(manifest.pages.single.cropbox, [0.0, 0.0, 100.0, 200.0]);
    client.close();
  });

  test('importPdf 走分块上传并解析导入结果', () async {
    final chunkOffsets = <String>[];
    final chunkLengths = <int>[];
    final client = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        if (request.method == 'POST' && request.url.path == '/api/v1/uploads') {
          expect(request.headers['X-InkLayer-Vault'], 'v1');
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['name'], 'a.pdf');
          expect(body['total_bytes'], 5);
          return _json({
            'upload_id': 'u1',
            'chunk_size': 2,
            'received': 0,
            'total_bytes': 5,
          });
        }
        if (request.method == 'PUT' &&
            request.url.path == '/api/v1/uploads/u1/chunk') {
          chunkOffsets.add(request.url.queryParameters['offset']!);
          chunkLengths.add(request.bodyBytes.length);
          return _json({'upload_id': 'u1', 'received': 0, 'total_bytes': 5});
        }
        if (request.method == 'POST' &&
            request.url.path == '/api/v1/uploads/u1/complete') {
          return _json({
            'doc_id': 'doc-1',
            'path': '/managed/doc-1.pdf',
            'page_count': 1,
          });
        }
        fail('unexpected request: ${request.method} ${request.url}');
      }),
    );

    final doc = await client.importPdf(
      name: 'a.pdf',
      bytes: Uint8List.fromList(utf8.encode('%PDF-')),
      vaultId: 'v1',
    );

    expect(doc.docId, 'doc-1');
    expect(doc.path, '/managed/doc-1.pdf');
    expect(doc.pageCount, 1);
    expect(chunkOffsets, ['0', '2', '4']);
    expect(chunkLengths, [2, 2, 1]);
    client.close();
  });

  test('401 与 403 转换为中文错误', () async {
    final unauthorized = ApiClient(
      baseUrl: 'http://example.com',
      token: 'bad',
      httpClient: MockClient(
        (_) async => _json({
          'error': {'code': 'E_UNAUTHORIZED', 'message': 'bad token'},
        }, status: 401),
      ),
    );

    await expectLater(
      unauthorized.validate(),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 401)
            .having((e) => e.message, 'message', contains('访问令牌无效')),
      ),
    );
    unauthorized.close();

    final forbidden = ApiClient(
      baseUrl: 'http://example.com',
      token: 'nope',
      httpClient: MockClient((_) async => _json({}, status: 403)),
    );
    await expectLater(
      forbidden.validate(),
      throwsA(
        isA<ApiException>().having(
          (e) => e.message,
          'message',
          contains('没有访问权限'),
        ),
      ),
    );
    forbidden.close();
  });

  test('超时与连接异常使用中文提示', () async {
    final slow = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      timeout: const Duration(milliseconds: 20),
      httpClient: MockClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        return _json({});
      }),
    );

    await expectLater(
      slow.validate(),
      throwsA(
        isA<ApiException>().having((e) => e.message, 'message', contains('超时')),
      ),
    );
    slow.close();

    final failing = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((_) async {
        throw http.ClientException('connection refused');
      }),
    );
    await expectLater(
      failing.validate(),
      throwsA(
        isA<ApiException>().having(
          (e) => e.message,
          'message',
          contains('无法连接到服务端'),
        ),
      ),
    );
    failing.close();
  });

  test('服务端 500 错误保留状态码并给出中文提示', () async {
    final client = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient(
        (_) async => _json({
          'error': {'code': 'E_INTERNAL', 'message': 'boom'},
        }, status: 500),
      ),
    );

    await expectLater(
      client.listDocs(),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 500)
            .having((e) => e.code, 'code', 'E_INTERNAL')
            .having((e) => e.message, 'message', contains('服务端内部错误')),
      ),
    );
    client.close();
  });

  test('pagePng 请求整页 crop 并返回原始 PNG 字节', () async {
    late http.Request captured;
    final client = ApiClient(
      baseUrl: 'http://example.com',
      token: 't',
      httpClient: MockClient((request) async {
        captured = request;
        return http.Response.bytes(<int>[137, 80, 78, 71], 200);
      }),
    );

    final bytes = await client.pagePng(
      docId: 'd1',
      page: 2,
      crop: const <double>[10, 20, 300, 400],
      scale: 2,
    );

    expect(bytes, <int>[137, 80, 78, 71]);
    expect(captured.method, 'GET');
    expect(captured.url.path, '/api/v1/docs/d1/crop');
    expect(captured.url.queryParameters['page'], '2');
    expect(
      captured.url.queryParameters['rect'],
      '10.000,20.000,300.000,400.000',
    );
    expect(captured.url.queryParameters['format'], 'png');
    expect(captured.url.queryParameters['ink'], '1');
    expect(captured.url.queryParameters['annotations'], '1');
    expect(captured.url.queryParameters['bg'], 'transparent');
    expect(captured.headers['Authorization'], 'Bearer t');
    client.close();
  });
}
