/// Long-lived control channel for cross-device "open at page" requests.
///
/// This socket is independent from the per-document `inklayer.v1` sync socket:
/// it stays connected while the user is in the library, so an external tool
/// (Obsidian, a script, another device) can ask this client to open a specific
/// PDF page. The page is a 1-based PDF page index, identical to `#page=N`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class OpenDocumentRequest {
  const OpenDocumentRequest({
    required this.docId,
    required this.page,
    required this.requestId,
    this.rect,
    this.source,
    this.target,
    this.intent,
    this.server,
    this.expiresAt,
    this.signature,
  });

  final String docId;

  /// 1-based PDF page index.
  final int page;
  final String requestId;

  /// Optional canonical PDF rectangle `[x0, y0, x1, y1]` for a future
  /// page-relative focus highlight.
  final List<double>? rect;
  final String? source;

  /// `null`/empty/local means this device; otherwise pc/android/ios/device-*.
  final String? target;

  /// `edit` or `view`.
  final String? intent;

  /// Absolute server origin carried by a remote `vesselpdf://` link.
  final String? server;
  final int? expiresAt;
  final String? signature;

  static OpenDocumentRequest? tryParseUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final action = uri.host.toLowerCase();
    if ((scheme != 'vesselpdf' && scheme != 'inklayer') ||
        (action != 'open' && action != 'edit')) {
      return null;
    }
    final query = uri.queryParameters;
    final page = int.tryParse(query['page'] ?? '') ?? 1;
    final requestId =
        query['id'] ?? 'deeplink-${DateTime.now().microsecondsSinceEpoch}';
    return tryParse(<String, Object?>{
      'type': 'open',
      'doc_id': query['doc'],
      'page': page,
      'request_id': requestId,
      'source': query['source'] ?? 'deeplink',
      'target': query['target'],
      'intent': query['intent'] ?? (action == 'edit' ? 'edit' : 'view'),
      'server': query['server'],
      'exp': query['exp'],
      'sig': query['sig'],
    });
  }

  static OpenDocumentRequest? tryParseLink(String raw) {
    final uri = Uri.tryParse(raw.trim());
    return uri == null ? null : tryParseUri(uri);
  }

  static OpenDocumentRequest? tryParse(Object? value) {
    if (value is! Map) return null;
    final map = Map<String, dynamic>.from(value);
    if (map['type'] != 'open') return null;
    final docId = map['doc_id'];
    final page = map['page'];
    final requestId = map['request_id'];
    if (docId is! String || !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(docId)) {
      return null;
    }
    final pageIndex = page is int ? page : int.tryParse('$page');
    if (pageIndex == null || pageIndex < 1) return null;
    final rawTarget = map['target'];
    final rawIntent = map['intent'];
    final rawServer = map['server'];
    final rawExp = map['exp'];
    final rawSig = map['sig'];
    final rawRect = map['rect'];
    List<double>? rect;
    if (rawRect is List && rawRect.length == 4) {
      final parsed = <double>[];
      for (final item in rawRect) {
        final number = item is num ? item.toDouble() : double.tryParse('$item');
        if (number == null || !number.isFinite) {
          return null;
        }
        parsed.add(number);
      }
      rect = List<double>.unmodifiable(parsed);
    }
    return OpenDocumentRequest(
      docId: docId.toLowerCase(),
      page: pageIndex,
      requestId: requestId is String ? requestId : '',
      rect: rect,
      source: map['source'] is String ? map['source'] as String : null,
      target: rawTarget is String ? rawTarget : null,
      intent: rawIntent is String ? rawIntent : null,
      server: rawServer is String ? rawServer : null,
      expiresAt: rawExp is num ? rawExp.toInt() : int.tryParse('$rawExp'),
      signature: rawSig is String ? rawSig : null,
    );
  }
}

class ControlClient {
  ControlClient({
    required this.serverUrl,
    required this.token,
    required this.clientId,
    required this.kind,
    required this.onOpen,
    this.onConnected,
  });

  final String serverUrl;
  final String token;

  /// Stable installation name (`device-xxxx`).
  final String clientId;

  /// `pc`, `android` or `ios`.
  final String kind;

  final ValueChanged<OpenDocumentRequest> onOpen;
  final ValueChanged<bool>? onConnected;

  static final math.Random _random = math.Random.secure();

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _reconnectTimer;
  bool _destroyed = false;
  bool _connecting = false;
  int _attempt = 0;
  final List<String> _seenRequests = <String>[];

  bool get connected => _channel != null;

  Future<void> connect() async {
    if (_destroyed || _channel != null || _connecting) return;
    _connecting = true;
    _reconnectTimer?.cancel();
    try {
      final channel = IOWebSocketChannel.connect(
        _wsUri(),
        connectTimeout: const Duration(seconds: 8),
      );
      _channel = channel;
      await channel.ready;
      if (_destroyed || _channel != channel) {
        await channel.sink.close();
        return;
      }
      _attempt = 0;
      _subscription = channel.stream.listen(
        _onData,
        onError: (Object error) => _onClosed('control socket error: $error'),
        onDone: () => _onClosed('control socket closed'),
        cancelOnError: false,
      );
      onConnected?.call(true);
    } catch (error) {
      debugPrint('control connect failed: $error');
      _onClosed('control connect failed');
    } finally {
      _connecting = false;
    }
  }

  /// Called after app resume; no-op when the socket is already alive.
  Future<void> ensureConnected() => connect();

  Uri _wsUri() {
    final base = serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final httpBase = base.isEmpty ? 'http://127.0.0.1:7801' : base;
    final parsed = Uri.parse(httpBase);
    final scheme = parsed.scheme == 'https' ? 'wss' : 'ws';
    return parsed.replace(
      scheme: scheme,
      path: '/api/v1/control/ws',
      queryParameters: <String, String>{
        'client': clientId,
        'kind': kind,
        'token': token,
      },
    );
  }

  void _onData(dynamic data) {
    final String text;
    if (data is String) {
      text = data;
    } else if (data is List<int>) {
      text = utf8.decode(data, allowMalformed: true);
    } else {
      return;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final type = decoded['type'];
    if (type == 'hello') {
      _attempt = 0;
      onConnected?.call(true);
      return;
    }
    if (type != 'open') return;
    final request = OpenDocumentRequest.tryParse(decoded);
    if (request == null) return;
    if (request.requestId.isNotEmpty) {
      if (_seenRequests.contains(request.requestId)) return;
      _seenRequests.add(request.requestId);
      if (_seenRequests.length > 32) _seenRequests.removeAt(0);
    }
    onOpen(request);
  }

  void _onClosed(String reason) {
    if (_destroyed) return;
    _channel = null;
    _subscription?.cancel();
    _subscription = null;
    onConnected?.call(false);
    _scheduleReconnect();
    debugPrint(reason);
  }

  void _scheduleReconnect() {
    if (_destroyed || _reconnectTimer != null) return;
    final delayMs = math.min(15000, 800 * (1 << math.min(_attempt, 4)));
    _attempt += 1;
    // Small jitter prevents many devices reconnecting in lockstep after a
    // server restart.
    final jitter = _random.nextInt(350);
    _reconnectTimer = Timer(Duration(milliseconds: delayMs + jitter), () {
      _reconnectTimer = null;
      unawaited(connect());
    });
  }

  void dispose() {
    _destroyed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _subscription?.cancel();
    _subscription = null;
    final channel = _channel;
    _channel = null;
    unawaited(channel?.sink.close());
  }
}
