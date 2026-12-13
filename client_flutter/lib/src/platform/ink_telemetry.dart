/// Opt-in, local-only prediction telemetry.
///
/// One JSONL line per stroke: device/display metadata, raw pointer samples,
/// prediction state and frame timings. Nothing is uploaded; the file can be
/// exported by the user for offline replay/parameter fitting.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:path_provider/path_provider.dart';

class InkTelemetry {
  InkTelemetry._();

  static final InkTelemetry instance = InkTelemetry._();

  bool _enabled = false;

  bool get enabled => _enabled;
  bool _timingAttached = false;
  Map<String, Object?>? _stroke;
  List<Map<String, Object?>> _samples = <Map<String, Object?>>[];
  List<Map<String, Object?>> _frames = <Map<String, Object?>>[];

  Future<void> configure(bool enabled) async {
    _enabled = enabled;
    if (enabled && !_timingAttached) {
      _timingAttached = true;
      SchedulerBinding.instance.addTimingsCallback(_onTimings);
    }
    if (!enabled) {
      _stroke = null;
      _samples = <Map<String, Object?>>[];
      _frames = <Map<String, Object?>>[];
    }
  }

  void startStroke({
    required String tool,
    required double width,
    required int page,
    required double scale,
    required double devicePixelRatio,
    required double frameBudgetMs,
  }) {
    if (!_enabled) return;
    _stroke = <String, Object?>{
      'ts': DateTime.now().toUtc().toIso8601String(),
      'platform': defaultTargetPlatform.name,
      'os': Platform.operatingSystem,
      'os_version': Platform.operatingSystemVersion,
      'tool': tool,
      'width': width,
      'page': page,
      'scale': scale,
      'dpr': devicePixelRatio,
      'frame_budget_ms': frameBudgetMs,
    };
    _samples = <Map<String, Object?>>[];
    _frames = <Map<String, Object?>>[];
  }

  void addSample({
    required int eventMicros,
    required double x,
    required double y,
    required double pressure,
    required bool predicted,
    required double leadPx,
    required double confidence,
  }) {
    if (!_enabled || _stroke == null) return;
    _samples.add(<String, Object?>{
      't_us': eventMicros,
      'x': x,
      'y': y,
      'p': pressure,
      'pred': predicted,
      'lead_px': leadPx,
      'confidence': confidence,
    });
  }

  void endStroke() {
    final stroke = _stroke;
    if (!_enabled || stroke == null) return;
    final record = <String, Object?>{
      ...stroke,
      'samples': _samples,
      'frames': _frames,
    };
    _stroke = null;
    _samples = <Map<String, Object?>>[];
    _frames = <Map<String, Object?>>[];
    unawaited(_append(record));
  }

  Future<String> filePath() async {
    final directory = await _directory();
    return File('${directory.path}${Platform.pathSeparator}ink_telemetry.jsonl')
        .path;
  }

  Future<void> _append(Map<String, Object?> record) async {
    try {
      final directory = await _directory();
      final file = File(
        '${directory.path}${Platform.pathSeparator}ink_telemetry.jsonl',
      );
      await file.writeAsString(
        '${jsonEncode(record)}\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (error) {
      debugPrint('telemetry write failed: $error');
    }
  }

  Future<Directory> _directory() async {
    final support = await getApplicationSupportDirectory();
    final directory = Directory(
      '${support.path}${Platform.pathSeparator}telemetry',
    );
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!_enabled || _stroke == null) return;
    for (final timing in timings) {
      _frames.add(<String, Object?>{
        'build_us': timing.buildDuration.inMicroseconds,
        'raster_us': timing.rasterDuration.inMicroseconds,
        'vsync_us': timing.vsyncOverhead.inMicroseconds,
      });
    }
  }
}
