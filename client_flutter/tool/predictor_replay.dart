/// Offline replay/tuning for prediction telemetry.
///
/// Usage:
///   dart run tool/predictor_replay.dart --file `ink_telemetry.jsonl`
///
/// The JSONL is produced by the app's opt-in "记录预测遥测" switch. This tool
/// sweeps horizon/lead parameters, groups results by device and reports
/// worst-device p95 (not just global average). It never uploads data.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:inklayer_flutter/src/core/gestures/ink_predictor.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

class StrokeRecord {
  StrokeRecord({
    required this.device,
    required this.scale,
    required this.frameBudgetMs,
    required this.samples,
  });

  final String device;
  final double scale;
  final double frameBudgetMs;
  final List<({int us, double x, double y, double p})> samples;
}

class ReplayRow {
  ReplayRow({
    required this.horizon,
    required this.lead,
    required this.n,
    required this.p50,
    required this.p95,
    required this.worstDeviceP95,
    required this.perDevice,
  });

  final double horizon;
  final double lead;
  final int n;
  final double p50;
  final double p95;
  final double worstDeviceP95;
  final Map<String, double> perDevice;
}

Future<void> main(List<String> args) async {
  final fileIndex = args.indexOf('--file');
  if (fileIndex < 0 || fileIndex + 1 >= args.length) {
    stderr.writeln(
      'usage: dart run tool/predictor_replay.dart --file <telemetry.jsonl>',
    );
    exitCode = 2;
    return;
  }
  final path = args[fileIndex + 1];
  final file = File(path);
  if (!await file.exists()) {
    stderr.writeln('file not found: $path');
    exitCode = 2;
    return;
  }

  final strokes = <StrokeRecord>[];
  await for (final line
      in file
          .openRead()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    final decoded = jsonDecode(line);
    if (decoded is! Map) continue;
    final rawSamples = decoded['samples'];
    final scale = _number(decoded['scale']);
    final budget = _number(decoded['frame_budget_ms'], fallback: 8.3);
    final device = [
      decoded['platform'] ?? 'unknown',
      decoded['os'] ?? 'unknown',
      decoded['os_version'] ?? '',
    ].where((value) => value.toString().isNotEmpty).join('/');
    if (rawSamples is! List || scale <= 0) continue;
    final samples = <({int us, double x, double y, double p})>[];
    for (final item in rawSamples) {
      if (item is! Map) continue;
      samples.add((
        us: _number(item['t_us']).round(),
        x: _number(item['x']),
        y: _number(item['y']),
        p: _number(item['p'], fallback: 1),
      ));
    }
    if (samples.length >= 3) {
      strokes.add(
        StrokeRecord(
          device: device,
          scale: scale,
          frameBudgetMs: budget,
          samples: samples,
        ),
      );
    }
  }

  if (strokes.isEmpty) {
    stderr.writeln('no usable strokes found');
    exitCode = 1;
    return;
  }

  const horizonScales = <double>[0.6, 0.8, 1.0, 1.2, 1.5];
  const leadPx = <double>[6, 8, 10, 12, 16, 20];
  final rows = _sweep(strokes, horizonScales, leadPx);
  final devices = strokes.map((stroke) => stroke.device).toSet();
  stdout.writeln(
    'strokes=${strokes.length} devices=${devices.length} '
    'device_keys=${devices.join(',')}',
  );
  stdout.writeln('horizon_scale lead_px n p50_px p95_px worst_device_p95_px');
  for (final row in rows.take(20)) {
    stdout.writeln(
      '${row.horizon.toStringAsFixed(2)} ${row.lead.toStringAsFixed(0)} '
      '${row.n} ${row.p50.toStringAsFixed(2)} '
      '${row.p95.toStringAsFixed(2)} '
      '${row.worstDeviceP95.toStringAsFixed(2)}',
    );
  }
  if (rows.isNotEmpty && devices.length > 1) {
    stdout.writeln('\nbest per-device p95:');
    final best = rows.first.perDevice;
    for (final entry in best.entries) {
      stdout.writeln('${entry.key}: ${entry.value.toStringAsFixed(2)}px');
    }
    stdout.writeln('\nleave-one-device-out validation:');
    for (final heldOut in devices) {
      final training = strokes
          .where((stroke) => stroke.device != heldOut)
          .toList(growable: false);
      if (training.isEmpty) continue;
      final trainingRows = _sweep(training, horizonScales, leadPx);
      if (trainingRows.isEmpty) continue;
      final best = trainingRows.first;
      final errors = <double>[];
      for (final stroke in strokes.where((s) => s.device == heldOut)) {
        _evaluate(stroke, best.horizon, best.lead, errors, <double>[]);
      }
      if (errors.isEmpty) continue;
      errors.sort();
      stdout.writeln(
        'holdout=$heldOut selected='
        'h${best.horizon.toStringAsFixed(2)}/l${best.lead.toStringAsFixed(0)} '
        'p50=${_percentile(errors, 0.5).toStringAsFixed(2)}px '
        'p95=${_percentile(errors, 0.95).toStringAsFixed(2)}px',
      );
    }
  }
}

List<ReplayRow> _sweep(
  List<StrokeRecord> strokes,
  List<double> horizonScales,
  List<double> leadPx,
) {
  final rows = <ReplayRow>[];
  for (final horizonScale in horizonScales) {
    for (final lead in leadPx) {
      final errors = <double>[];
      final byDevice = <String, List<double>>{};
      for (final stroke in strokes) {
        final bucket = byDevice.putIfAbsent(stroke.device, () => <double>[]);
        _evaluate(stroke, horizonScale, lead, errors, bucket);
      }
      if (errors.isEmpty) continue;
      errors.sort();
      final perDevice = <String, double>{};
      var worst = 0.0;
      for (final entry in byDevice.entries) {
        if (entry.value.isEmpty) continue;
        entry.value.sort();
        final value = _percentile(entry.value, 0.95);
        perDevice[entry.key] = value;
        worst = math.max(worst, value);
      }
      rows.add(
        ReplayRow(
          horizon: horizonScale,
          lead: lead,
          n: errors.length,
          p50: _percentile(errors, 0.5),
          p95: _percentile(errors, 0.95),
          worstDeviceP95: worst,
          perDevice: perDevice,
        ),
      );
    }
  }
  rows.sort((a, b) {
    final worst = a.worstDeviceP95.compareTo(b.worstDeviceP95);
    return worst != 0 ? worst : a.p95.compareTo(b.p95);
  });
  return rows;
}

void _evaluate(
  StrokeRecord stroke,
  double horizonScale,
  double leadPx,
  List<double> errors,
  List<double> deviceErrors,
) {
  final predictor = InkPredictor();
  for (var index = 0; index < stroke.samples.length; index += 1) {
    final sample = stroke.samples[index];
    predictor.add(
      InkPoint(
        x: sample.x,
        y: sample.y,
        pressure: sample.p,
        t: sample.us ~/ 1000,
      ),
      sample.us,
    );
    if (index < 2) continue;
    final horizonMs = stroke.frameBudgetMs * horizonScale;
    final tail = predictor.predict(
      scale: stroke.scale,
      horizonMs: horizonMs,
      maxLeadPx: leadPx,
      allowLongLead: leadPx > 10,
    );
    if (tail == null || tail.length < 2) continue;
    final targetUs = sample.us + (horizonMs * 1000).round();
    final actual = _positionAt(stroke.samples, targetUs);
    if (actual == null) continue;
    final predicted = tail.last;
    final dx = (predicted.x - actual.x) * stroke.scale;
    final dy = (predicted.y - actual.y) * stroke.scale;
    final error = math.sqrt(dx * dx + dy * dy);
    errors.add(error);
    deviceErrors.add(error);
  }
}

({double x, double y})? _positionAt(
  List<({int us, double x, double y, double p})> samples,
  int targetUs,
) {
  if (targetUs <= samples.first.us) return null;
  for (var index = 1; index < samples.length; index += 1) {
    final right = samples[index];
    if (right.us < targetUs) continue;
    final left = samples[index - 1];
    final span = right.us - left.us;
    if (span <= 0) return (x: right.x, y: right.y);
    final t = ((targetUs - left.us) / span).clamp(0.0, 1.0);
    return (
      x: left.x + (right.x - left.x) * t,
      y: left.y + (right.y - left.y) * t,
    );
  }
  return null;
}

double _percentile(List<double> sorted, double p) {
  if (sorted.isEmpty) return 0;
  final index = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
  return sorted[index];
}

double _number(Object? value, {double fallback = 0}) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value) ?? fallback;
  return fallback;
}
