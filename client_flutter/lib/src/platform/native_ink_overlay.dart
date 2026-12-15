/// Bridge to the Android native wet-ink overlay.
///
/// The overlay consumes stylus events inside the PDF canvas, draws the wet
/// stroke with the platform Canvas, and sends the finalized stroke back in
/// canonical PDF coordinates. Non-stylus events and stylus input outside the
/// canvas stay with Flutter.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/geometry/coord_transformer.dart';
import '../core/model/ink.dart';

class NativeInkOverlay {
  NativeInkOverlay({required this.onCommit}) {
    if (_supported) {
      _channel.setMethodCallHandler(_handle);
    }
  }

  static const MethodChannel _channel = MethodChannel(
    'app.inklayer.flutter/ink_overlay',
  );

  static bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  final void Function(List<InkPoint> points) onCommit;
  bool _failed = false;

  bool get available => _supported && !_failed;

  Future<void> configure({
    required bool enabled,
    required List<double> matrix,
    required List<double> rect,
    required int color,
    required double width,
  }) async {
    if (!available) return;
    try {
      await _channel.invokeMethod<void>('configure', <String, Object>{
        'enabled': enabled,
        'matrix': matrix,
        'rect': rect,
        'color': color,
        'width': width,
      });
    } catch (_) {
      _failed = true;
    }
  }

  Future<void> disable() async {
    if (!available) return;
    try {
      await _channel.invokeMethod<void>('configure', <String, Object>{
        'enabled': false,
      });
    } catch (_) {
      _failed = true;
    }
  }

  Future<void> _handle(MethodCall call) async {
    if (call.method != 'commitStroke') return;
    final args = call.arguments;
    final raw = args is Map ? args['points'] : null;
    if (raw is! List) return;
    final points = <InkPoint>[];
    for (var index = 0; index + 3 < raw.length; index += 4) {
      final x = (raw[index] as num?)?.toDouble();
      final y = (raw[index + 1] as num?)?.toDouble();
      final pressure = (raw[index + 2] as num?)?.toDouble();
      final t = (raw[index + 3] as num?)?.toInt();
      if (x == null || y == null || !x.isFinite || !y.isFinite) continue;
      points.add(
        InkPoint(
          x: quantize(x),
          y: quantize(y),
          pressure: (pressure ?? 0.7).clamp(0.0, 1.0).toDouble(),
          t: (t ?? 0).clamp(0, 65535),
        ),
      );
    }
    if (points.isNotEmpty) onCommit(points);
  }

  void dispose() {
    if (_supported) {
      _channel.setMethodCallHandler(null);
    }
  }
}
