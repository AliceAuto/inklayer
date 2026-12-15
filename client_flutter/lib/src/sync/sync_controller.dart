/// `inklayer.v1` WebSocket session backed by the Rust yrs store.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../core/model/ink.dart';
import '../core/sync/wire.dart';
import '../rust/api/store.dart';

enum SyncStatus { offline, connecting, syncing, live }

class WelcomeInfo {
  const WelcomeInfo({
    required this.epoch,
    required this.pageCount,
    required this.inkRev,
  });

  final int epoch;
  final int pageCount;
  final int inkRev;
}

class SyncCallbacks {
  const SyncCallbacks({
    this.onStatus,
    this.onWelcome,
    this.onDocEvent,
    this.onLiveStroke,
    this.onRemoteInkChanged,
    this.onError,
  });

  final void Function(SyncStatus status)? onStatus;
  final void Function(WelcomeInfo info)? onWelcome;
  final void Function(DocEventPayload event)? onDocEvent;
  final void Function(InkLivePayload live)? onLiveStroke;
  final void Function(bool changed)? onRemoteInkChanged;
  final void Function(String message)? onError;
}

/// Owns the socket, the handshake and the local/remote Yjs diff exchange.
class SyncController {
  SyncController({
    required this.serverUrl,
    required this.docIdHex,
    required this.token,
    required this.store,
    required this.deviceName,
    required this.deviceKind,
    required this.callbacks,
  }) : _docId = _hexBytes(docIdHex, 32) {
    _clientId = Uint8List.fromList(
      List<int>.generate(16, (_) => _random.nextInt(256)),
    );
  }

  final String serverUrl;
  final String docIdHex;
  final String token;
  final InkStore store;
  final String deviceName;
  final int deviceKind;
  final SyncCallbacks callbacks;

  static final math.Random _random = math.Random.secure();

  final Uint8List _docId;
  late final Uint8List _clientId;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _reconnectTimer;
  bool _handshakeComplete = false;
  bool _destroyed = false;
  int _seq = 0;
  int _reconnectAttempts = 0;
  int _lastLiveSentMs = 0;
  SyncStatus _status = SyncStatus.offline;

  SyncStatus get status => _status;

  String get clientIdHex =>
      _clientId.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  Future<void> connect() async {
    if (_destroyed || _channel != null) return;
    _setStatus(SyncStatus.connecting);
    try {
      final channel = IOWebSocketChannel.connect(
        _wsUri(),
        protocols: const <String>['inklayer.v1'],
        connectTimeout: const Duration(seconds: 8),
      );
      _channel = channel;
      await channel.ready;
      if (_destroyed || _channel != channel) return;
      _seq = 0;
      _handshakeComplete = false;
      _send(
        FrameType.HELLO,
        encodeHello(
          HelloPayload(
            docId: _docId,
            clientId: _clientId,
            stateVector: store.stateVector(),
            name: deviceName,
            deviceKind: deviceKind,
            // Do not advertise zstd: this client has no zstd decoder.
            caps: Caps.liveInk | Caps.cropLink,
          ),
        ),
      );
      _subscription = channel.stream.listen(
        _onData,
        onError: (Object error) => _onSocketClosed('WebSocket error: $error'),
        onDone: () => _onSocketClosed('WebSocket closed'),
        cancelOnError: false,
      );
    } catch (error) {
      _onSocketClosed('无法连接同步服务：$error');
    }
  }

  Uri _wsUri() {
    final base = serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final httpBase = base.isEmpty ? 'http://127.0.0.1:7801' : base;
    final wsBase = httpBase.replaceFirst(RegExp(r'^http'), 'ws');
    final uri = Uri.parse('$wsBase/api/v1/docs/$docIdHex/ws');
    return uri.replace(queryParameters: <String, String>{'token': token});
  }

  void _onData(dynamic data) {
    final Uint8List bytes;
    if (data is Uint8List) {
      bytes = data;
    } else if (data is List<int>) {
      bytes = Uint8List.fromList(data);
    } else {
      return;
    }
    final DecodedFrame frame;
    try {
      frame = decodeFrame(bytes);
    } catch (error) {
      callbacks.onError?.call('同步帧解析失败：$error');
      return;
    }
    if (frame.flags & FrameFlags.ZSTD != 0) {
      callbacks.onError?.call('服务端启用了不支持的 zstd 帧');
      return;
    }
    try {
      _handleFrame(frame);
    } catch (error) {
      callbacks.onError?.call('同步处理失败：$error');
    }
  }

  void _handleFrame(DecodedFrame frame) {
    switch (frame.type) {
      case FrameType.WELCOME:
        final welcome = decodeWelcome(frame.payload);
        _handshakeComplete = true;
        _reconnectAttempts = 0;
        _setStatus(SyncStatus.syncing);
        callbacks.onWelcome?.call(
          WelcomeInfo(
            epoch: welcome.epoch,
            pageCount: welcome.pageCount,
            inkRev: welcome.inkRev,
          ),
        );
        final localDiff = store.diffSince(stateVector: welcome.stateVector);
        if (localDiff.isNotEmpty) {
          _send(FrameType.SYNC_STEP2, blobPayload(localDiff));
        }
        _setStatus(SyncStatus.live);
      case FrameType.SYNC_STEP2:
        _applyRemote(parseBlobPayload(frame.payload));
      case FrameType.UPDATE:
        _applyRemote(frame.payload);
      case FrameType.ACK:
        final ack = decodeAck(frame.payload);
        if (ack.status == 2) {
          callbacks.onError?.call(ack.message.isEmpty ? '更新被拒绝' : ack.message);
        }
      case FrameType.DOC_EVENT:
        callbacks.onDocEvent?.call(decodeDocEvent(frame.payload));
      case FrameType.INK_LIVE:
        callbacks.onLiveStroke?.call(decodeInkLive(frame.payload));
      case FrameType.PING:
        _send(FrameType.PONG, frame.payload);
      case FrameType.ERROR:
        final error = decodeError(frame.payload);
        callbacks.onError?.call('${error.code}: ${error.message}');
        if (error.code == ErrorCode.E_EPOCH_STALE ||
            error.code == ErrorCode.E_DOC_NOT_FOUND) {
          _channel?.sink.close();
        }
      default:
        break;
    }
  }

  void _applyRemote(Uint8List update) {
    if (update.isEmpty) return;
    final result = store.applyUpdate(update: update);
    if (result.changed) {
      callbacks.onRemoteInkChanged?.call(true);
    }
  }

  /// Sends a local Yjs update. If the socket is down the update is already in
  /// the local store and the next HELLO state-vector diff will carry it.
  void sendLocalUpdate(Uint8List update) {
    if (update.isEmpty || !_handshakeComplete) return;
    _send(FrameType.UPDATE, update);
  }

  void sendLiveStroke({
    required String strokeIdHex,
    required int page,
    required Tool tool,
    required double width,
    required int color,
    required List<InkPoint> points,
    required bool isFinal,
    bool cancelled = false,
  }) {
    if (!_handshakeComplete || points.isEmpty || points.length > 16384) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    // Live preview is best-effort: 20 Hz / 384 points keeps serialization
    // off the local ink critical path while remote devices still see progress.
    if (!isFinal && now - _lastLiveSentMs < 50) return;
    _lastLiveSentMs = now;
    final sampled = _downsample(points, 384);
    try {
      _send(
        FrameType.INK_LIVE,
        encodeInkLive(
          InkLivePayload(
            strokeId: _hexBytes(strokeIdHex.replaceAll('-', ''), 16),
            page: page,
            tool: tool.code,
            width: width,
            color: color,
            points: sampled,
            isFinal: isFinal,
            cancelled: cancelled,
          ),
        ),
      );
    } catch (_) {
      // Malformed id or payload: never let live-ink take down the session.
    }
  }

  List<InkPoint> _downsample(List<InkPoint> points, int limit) {
    if (points.length <= limit) return points;
    final out = <InkPoint>[];
    final stride = points.length / (limit - 1);
    for (var index = 0; index < limit - 1; index += 1) {
      out.add(points[(index * stride).floor()]);
    }
    out.add(points.last);
    return out;
  }

  void _send(int type, List<int> payload) {
    final channel = _channel;
    if (channel == null) return;
    try {
      channel.sink.add(encodeFrame(type, payload, seq: _seq));
      _seq = (_seq + 1) & 0xffffffff;
    } catch (_) {
      // The close handler schedules the reconnect.
    }
  }

  void _onSocketClosed(String message) {
    _subscription?.cancel();
    _subscription = null;
    _channel = null;
    _handshakeComplete = false;
    if (_destroyed) return;
    _setStatus(SyncStatus.offline);
    if (message.isNotEmpty) callbacks.onError?.call(message);
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_destroyed || _reconnectTimer != null) return;
    final attempt = _reconnectAttempts;
    _reconnectAttempts = math.min(attempt + 1, 6);
    final base = math.min(8000, 250 * math.pow(2, attempt).toInt());
    final jitter = (base * (0.8 + _random.nextDouble() * 0.4)).round();
    _reconnectTimer = Timer(Duration(milliseconds: jitter), () {
      _reconnectTimer = null;
      unawaited(connect());
    });
  }

  void _setStatus(SyncStatus status) {
    if (_status == status) return;
    _status = status;
    callbacks.onStatus?.call(status);
  }

  Future<void> dispose() async {
    _destroyed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _subscription?.cancel();
    _subscription = null;
    await _channel?.sink.close();
    _channel = null;
  }
}

Uint8List _hexBytes(String hex, int expectedLength) {
  final clean = hex.trim().toLowerCase();
  if (clean.length != expectedLength * 2) {
    throw FormatException('expected $expectedLength hex bytes');
  }
  final out = Uint8List(expectedLength);
  for (var index = 0; index < expectedLength; index += 1) {
    out[index] = int.parse(
      clean.substring(index * 2, index * 2 + 2),
      radix: 16,
    );
  }
  return out;
}
