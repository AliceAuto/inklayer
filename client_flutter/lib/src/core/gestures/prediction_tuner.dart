/// Local-only, bounded self-tuning for the prediction lead budget.
///
/// The tuner keeps a short window of real strokes. Every few strokes it runs a
/// small line search in an isolate, using older strokes for fitting and the
/// newest three as a validation set. An update is accepted only when it clearly
/// improves the training set without degrading validation. Nothing leaves the
/// device.
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import '../model/ink.dart';
import 'ink_predictor.dart';

class PredictionTuner {
  PredictionTuner({required this.fingerprint});

  static const int _window = 12;
  static const int _maxSamplesPerStroke = 160;
  static const int _validationCount = 3;
  static const int _minStrokes = 6;
  static const int _evaluateEvery = 3;

  final String fingerprint;
  final List<_TunedStroke> _strokes = <_TunedStroke>[];

  /// Multiplies both the prediction horizon and the lead cap at runtime.
  /// One well-conditioned knob avoids the redundant two-parameter search that
  /// could drift in the same direction and over-extend the tail.
  double leadScale = 1.0;
  int acceptedUpdates = 0;
  int _sinceEvaluation = 0;
  bool _loaded = false;
  bool _evaluating = false;
  int _epoch = 0;

  String get _key => 'inklayer:prediction-tuner:$fingerprint';

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final epoch = _epoch;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || epoch != _epoch) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || epoch != _epoch) return;
      leadScale = _clamp(_number(decoded['scale'], 1.0));
      acceptedUpdates = _number(decoded['updates'], 0).round();
    } catch (_) {
      // A corrupt profile must never change drawing behavior.
    }
  }

  Future<void> reset() async {
    _epoch += 1;
    _loaded = true;
    leadScale = 1.0;
    acceptedUpdates = 0;
    _sinceEvaluation = 0;
    _strokes.clear();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (_) {}
  }

  Future<void> observe(
    List<TimedInkSample> samples, {
    required double scale,
    required double frameBudgetMs,
  }) async {
    if (samples.length < 6 || scale <= 0) return;
    _strokes.add(_TunedStroke(_downsample(samples), scale, frameBudgetMs));
    while (_strokes.length > _window) {
      _strokes.removeAt(0);
    }
    if (_strokes.length < _minStrokes) return;
    if (_evaluating) return;
    _sinceEvaluation += 1;
    if (_sinceEvaluation < _evaluateEvery) return;
    _sinceEvaluation = 0;

    final validation = _strokes.sublist(_strokes.length - _validationCount);
    final training = _strokes.sublist(0, _strokes.length - _validationCount);
    if (training.isEmpty) return;

    final request = <String, Object?>{
      'lead': leadScale,
      'training': training.map(_encodeStroke).toList(growable: false),
      'validation': validation.map(_encodeStroke).toList(growable: false),
    };
    _evaluating = true;
    final epoch = _epoch;
    try {
      final result = await Isolate.run(() => _tuneTask(request));
      if (epoch != _epoch) return;
      if (result == null || !result.isFinite) return;
      final next = _clamp(result);
      if (next == leadScale) return;
      leadScale = next;
      acceptedUpdates += 1;
      await _save();
    } catch (_) {
      // Tuning is best-effort; never affect drawing.
    } finally {
      _evaluating = false;
    }
  }

  Future<void> _save() async {
    final epoch = _epoch;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (epoch != _epoch) return;
      await prefs.setString(
        _key,
        jsonEncode(<String, Object?>{
          'scale': leadScale,
          'updates': acceptedUpdates,
        }),
      );
      if (epoch != _epoch) await prefs.remove(_key);
    } catch (_) {}
  }

  /// Keep the isolate payload bounded. Uniform decimation preserves the
  /// velocity/curvature profile while a multi-second stroke can otherwise
  /// copy thousands of samples at every pen-up.
  static List<TimedInkSample> _downsample(List<TimedInkSample> samples) {
    if (samples.length <= _maxSamplesPerStroke) return samples;
    final stride = (samples.length / _maxSamplesPerStroke).ceil();
    final out = <TimedInkSample>[];
    for (var index = 0; index < samples.length; index += stride) {
      out.add(samples[index]);
    }
    if (!identical(out.last, samples.last)) out.add(samples.last);
    return out;
  }

  static Map<String, Object?> _encodeStroke(_TunedStroke stroke) {
    return <String, Object?>{
      'scale': stroke.scale,
      'budget': stroke.frameBudgetMs,
      'samples': <List<double>>[
        for (final sample in stroke.samples)
          <double>[
            sample.micros.toDouble(),
            sample.point.x,
            sample.point.y,
            sample.point.pressure,
          ],
      ],
    };
  }

  static double _clamp(double value) => value.clamp(0.75, 1.25).toDouble();

  static double _number(Object? value, double fallback) {
    if (value is num && value.isFinite) return value.toDouble();
    return fallback;
  }
}

/// Runs in a separate isolate: fit on older strokes, validate on newest three.
double? _tuneTask(Map<String, Object?> request) {
  final lead = (request['lead'] as num?)?.toDouble() ?? 1.0;
  final training = _decodeStrokes(request['training']);
  final validation = _decodeStrokes(request['validation']);
  if (training.isEmpty || validation.isEmpty) return null;

  final baseTrain = _score(training, lead);
  final baseValid = _score(validation, lead);
  if (!baseTrain.isFinite || !baseValid.isFinite) return null;

  var bestL = lead;
  var bestTrain = baseTrain;
  const step = 0.05;
  for (final dl in <double>[-step, step]) {
    final l = (lead + dl).clamp(0.75, 1.25).toDouble();
    final trainScore = _score(training, l);
    if (trainScore.isFinite && trainScore < bestTrain) {
      bestTrain = trainScore;
      bestL = l;
    }
  }
  if (bestTrain >= baseTrain * 0.98) return null;

  final validScore = _score(validation, bestL);
  if (!validScore.isFinite || validScore > baseValid * 1.02) return null;
  return bestL;
}

List<_TunedStroke> _decodeStrokes(Object? raw) {
  if (raw is! List) return const <_TunedStroke>[];
  final out = <_TunedStroke>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final scale = (item['scale'] as num?)?.toDouble() ?? 0;
    final budget = (item['budget'] as num?)?.toDouble() ?? 8.3;
    final rawSamples = item['samples'];
    if (scale <= 0 || rawSamples is! List) continue;
    final samples = <TimedInkSample>[];
    for (final sample in rawSamples) {
      if (sample is! List || sample.length < 4) continue;
      final micros = (sample[0] as num).toInt();
      samples.add(
        TimedInkSample(
          point: InkPoint(
            x: (sample[1] as num).toDouble(),
            y: (sample[2] as num).toDouble(),
            pressure: (sample[3] as num).toDouble(),
            t: micros ~/ 1000,
          ),
          micros: micros,
        ),
      );
    }
    if (samples.length >= 6) {
      out.add(_TunedStroke(samples, scale, budget));
    }
  }
  return out;
}

double _score(List<_TunedStroke> strokes, double leadScale) {
  final errors = <double>[];
  for (final stroke in strokes) {
    final predictor = InkPredictor();
    for (var index = 0; index < stroke.samples.length; index += 1) {
      final sample = stroke.samples[index];
      predictor.add(sample.point, sample.micros);
      if (index < 2) continue;
      final horizonMs = stroke.frameBudgetMs * leadScale;
      final tail = predictor.predict(
        scale: stroke.scale,
        horizonMs: horizonMs,
        maxLeadPx: 10 * leadScale,
        allowLongLead: true,
        learn: true,
      );
      if (tail == null) continue;
      final target = _positionAt(
        stroke.samples,
        sample.micros + (horizonMs * 1000).round(),
      );
      if (target == null) continue;
      final dx = (tail.last.x - target.x) * stroke.scale;
      final dy = (tail.last.y - target.y) * stroke.scale;
      errors.add(math.sqrt(dx * dx + dy * dy));
    }
  }
  if (errors.length < 8) return double.infinity;
  errors.sort();
  final p95 = _percentile(errors, 0.95);
  final maxError = errors.last;
  return p95 + maxError * 0.15;
}

({double x, double y})? _positionAt(
  List<TimedInkSample> samples,
  int targetMicros,
) {
  if (targetMicros <= samples.first.micros) return null;
  for (var index = 1; index < samples.length; index += 1) {
    final right = samples[index];
    if (right.micros < targetMicros) continue;
    final left = samples[index - 1];
    final span = right.micros - left.micros;
    if (span <= 0) return (x: right.point.x, y: right.point.y);
    final t = ((targetMicros - left.micros) / span).clamp(0.0, 1.0);
    return (
      x: left.point.x + (right.point.x - left.point.x) * t,
      y: left.point.y + (right.point.y - left.point.y) * t,
    );
  }
  return null;
}

double _percentile(List<double> sorted, double p) {
  if (sorted.isEmpty) return 0;
  final index = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
  return sorted[index];
}

class _TunedStroke {
  _TunedStroke(this.samples, this.scale, this.frameBudgetMs);

  final List<TimedInkSample> samples;
  final double scale;
  final double frameBudgetMs;
}
