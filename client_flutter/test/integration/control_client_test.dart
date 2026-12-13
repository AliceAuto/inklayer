import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:inklayer_flutter/src/api/api_client.dart';
import 'package:inklayer_flutter/src/sync/control_client.dart';

const bool _enabled = bool.fromEnvironment('INKLAYER_INTEGRATION');
const String _server = String.fromEnvironment(
  'INKLAYER_DEV_SERVER',
  defaultValue: 'http://127.0.0.1:7801',
);
const String _token = String.fromEnvironment(
  'INKLAYER_DEV_TOKEN',
  defaultValue: 'dev',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    HttpOverrides.global = null;
  });

  test(
    'control channel receives an exact page for its device',
    skip: !_enabled,
    () async {
      final api = ApiClient(baseUrl: _server, token: _token);
      final docs = await api.listDocs();
      final doc = docs
          .where((candidate) => candidate.pageCount > 1)
          .firstOrNull;
      if (doc == null) return;

      final connected = Completer<void>();
      final opened = Completer<OpenDocumentRequest>();
      final clientId = 'device-test-${DateTime.now().microsecondsSinceEpoch}';
      final control = ControlClient(
        serverUrl: _server,
        token: _token,
        clientId: clientId,
        kind: 'pc',
        onOpen: opened.complete,
        onConnected: (value) {
          if (value && !connected.isCompleted) connected.complete();
        },
      );
      addTearDown(control.dispose);
      await control.connect();
      await connected.future.timeout(const Duration(seconds: 5));

      final response = await http.post(
        Uri.parse('$_server/api/v1/control/open'),
        headers: <String, String>{
          'Authorization': 'Bearer $_token',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'doc_id': doc.docId,
          'page': 2,
          'target': clientId,
          'source': 'flutter-control-test',
        }),
      );
      expect(response.statusCode, 200);
      final request = await opened.future.timeout(const Duration(seconds: 5));
      expect(request.docId, doc.docId);
      expect(request.page, 2);
      expect(request.source, 'flutter-control-test');
    },
  );
}
