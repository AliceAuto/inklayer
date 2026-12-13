/// Conservative, on-device leading-edge prediction for the active stroke.
///
/// The velocity estimate and the lead length are both closed-loop controllers:
/// every real sample compares the previous prediction with what actually
/// happened, then a bounded PID-style correction nudges the next lead. The
/// correction is deliberately slow and limited because this controller lives
/// for only one display frame at a time; it must settle in a few samples, not
/// integrate across an entire stroke.
///
/// Predicted samples are *render-only*. They must never be added to
/// `ActiveInk`, sent over the live-stroke channel, stored in the CRDT, baked
/// into the PDF, or pushed onto the undo stack.
library;

import 'dart:math' as math;

import '../geometry/coord_transformer.dart';
import '../model/ink.dart';
import 'pen_kalman.dart';

/// One real pointer sample paired with the monotonic Flutter event clock.
class TimedInkSample {
  const TimedInkSample({required this.point, required this.micros});

  final InkPoint point;

  /// `PointerEvent.timeStamp.inMicroseconds` (monotonic engine clock).
  final int micros;
}

/// A short extrapolated tail that starts at the last real sample.
class InkPredictor {
  InkPredictor({this.maxSamples = 6});

  /// Bounded lead. At high zoom this is converted back to canonical points so
  /// the visual tail remains the same size on screen.
  static const double defaultMaxLeadPx = 10.0;

  final int maxSamples;
  final List<TimedInkSample> _samples = <TimedInkSample>[];

  // Per-axis constant-acceleration Kalman filters. They estimate position,
  // velocity and acceleration from noisy, variable-dt samples; the lead PID
  // below only corrects the remaining systematic prediction error.
  final PenKalmanAxis _kx = PenKalmanAxis();
  final PenKalmanAxis _ky = PenKalmanAxis();

  // Lead-error controller. `error` is normalized by the actual sample
  // distance, so the dimensionless scale stays comparable at any zoom/speed.
  double _leadScale = 1.0;
  double _leadIntegral = 0.0;
  double _confidence = 1.0;
  double _leadPreviousError = 0.0;
  bool _leadInitialized = false;

  // Previous prediction, retained only until the next real sample arrives.
  int? _predictionMicros;
  double _predictionFromX = 0;
  double _predictionFromY = 0;
  double _predictionLeadX = 0;
  double _predictionLeadY = 0;
  double _predictionHorizonMs = 0;
  int? _evaluatedMicros;

  List<TimedInkSample> get samples =>
      List<TimedInkSample>.unmodifiable(_samples);

  /// Diagnostic values for controller tuning; not persisted.
  double get leadScale => _leadScale;
  double get confidence => _confidence;
  double get velocityX => _kx.velocity;
  double get velocityY => _ky.velocity;

  void clear() {
    _samples.clear();
    _kx.reset();
    _ky.reset();
    _leadScale = 1.0;
    _leadIntegral = 0;
    _confidence = 1.0;
    _leadPreviousError = 0;
    _leadInitialized = false;
    _predictionMicros = null;
    _evaluatedMicros = null;
  }

  /// Adds a real sample. Duplicate timestamps keep the newest position but do
  /// not create a zero-dt velocity spike.
  void add(InkPoint point, int micros) {
    if (_samples.isNotEmpty && micros <= _samples.last.micros) {
      if (micros == _samples.last.micros) {
        _samples[_samples.length - 1] = TimedInkSample(
          point: point,
          micros: micros,
        );
      }
      return;
    }
    _samples.add(TimedInkSample(point: point, micros: micros));
    _kx.add(point.x, micros);
    _ky.add(point.y, micros);
    while (_samples.length > maxSamples) {
      _samples.removeAt(0);
    }
  }

  /// Returns `[lastReal, predicted1, predicted2]`, or null when the motion is
  /// too slow, too young, too sharply turning, or otherwise unsafe to extend.
  ///
  /// [scale] is screen pixels per canonical PDF point at the current viewport.
  /// All distance gates are expressed in screen pixels so zooming does not
  /// suddenly produce a much longer predicted stroke.
  List<InkPoint>? predict({
    required double scale,
    required double horizonMs,
    double minSpeedPxPerSec = 80,
    double maxLeadPx = defaultMaxLeadPx,
    double maxTurnDegrees = 50,
    bool allowLongLead = true,
    bool learn = true,
  }) {
    if (_samples.length < 3 || !scale.isFinite || scale <= 0) return null;

    final last = _samples[_samples.length - 1];
    final prev = _samples[_samples.length - 2];
    final before = _samples[_samples.length - 3];

    final dt = (last.micros - prev.micros) / 1000.0;
    final dt0 = (prev.micros - before.micros) / 1000.0;
    if (dt < 0.5 || dt > 64 || dt0 < 0.5 || dt0 > 64) return null;

    // A single pointer event may be inspected more than once by tests or by a
    // future frame-time predictor. The controller must only learn from a new
    // real sample.
    final isNewEvaluation = learn && _evaluatedMicros != last.micros;
    if (isNewEvaluation) {
      _evaluatedMicros = last.micros;
      _applyLeadFeedback(last);
    }

    final rawVx = (last.point.x - prev.point.x) / dt;
    final rawVy = (last.point.y - prev.point.y) / dt;
    final v0x = (prev.point.x - before.point.x) / dt0;
    final v0y = (prev.point.y - before.point.y) / dt0;
    final measuredSpeed = math.sqrt(rawVx * rawVx + rawVy * rawVy);
    final prevSpeed = math.sqrt(v0x * v0x + v0y * v0y);
    final screenSpeedPxPerSec = measuredSpeed * scale * 1000.0;
    if (measuredSpeed <= 1e-9 ||
        screenSpeedPxPerSec < minSpeedPxPerSec ||
        prevSpeed <= 1e-9) {
      _predictionMicros = null;
      return null;
    }

    final dot = (rawVx * v0x + rawVy * v0y) / (measuredSpeed * prevSpeed);
    final turn = math.acos(dot.clamp(-1.0, 1.0)) * 180.0 / math.pi;
    if (!turn.isFinite || turn > maxTurnDegrees) {
      _predictionMicros = null;
      return null;
    }

    // Curves tighten quickly at corners. Reducing both horizon and
    // acceleration weight there is cheaper and safer than a hard cut-off.
    final turnFactor = turn > 25 ? 0.55 : 1.0;
    final sigma = math.sqrt(
      math.max(0.0, _kx.positionVariance + _ky.positionVariance),
    );
    final confidence = (1.0 / (1.0 + sigma / 0.6)).clamp(0.35, 1.0);
    _confidence = confidence;

    // Long, straight, confident strokes carry much more perceived latency
    // than a corner. Let those use a longer horizon and a larger lead budget;
    // short/curved strokes keep the conservative one-frame tail.
    final speedFactor = ((screenSpeedPxPerSec - 300.0) / 1700.0).clamp(
      0.0,
      1.0,
    );
    final longBoost = allowLongLead && turn < 12 && confidence > 0.5
        ? speedFactor
        : 0.0;
    final horizon = (horizonMs * turnFactor * (1.0 + 0.9 * longBoost)).clamp(
      4.0,
      28.0,
    );
    final accelDamping = turn > 25 ? 0.15 : 0.35;
    final vx = _kx.velocity;
    final vy = _ky.velocity;

    var leadX =
        _kx.project(horizon, accelerationDamping: accelDamping) - last.point.x;
    var leadY =
        _ky.project(horizon, accelerationDamping: accelDamping) - last.point.y;

    // Do not let acceleration reverse the pen direction. In that case fall
    // back to the constant-velocity estimate.
    if (leadX * vx + leadY * vy <= 0) {
      leadX = vx * horizon;
      leadY = vy * horizon;
    }

    leadX *= _leadScale;
    leadY *= _leadScale;

    // Curvature limiter: a constant-acceleration model can predict a turn
    // faster than a human pen can physically achieve. Cap the angle between
    // the lead and the current velocity so a corner cannot throw the tail out.
    final speed = math.sqrt(vx * vx + vy * vy);
    if (speed > 1e-6) {
      final cross = vx * leadY - vy * leadX;
      final dot = vx * leadX + vy * leadY;
      if (dot > 0) {
        final angle = math.atan2(cross, dot);
        final maxAngle = (18.0 * math.pi / 180.0) * (turn > 25 ? 0.55 : 1.0);
        if (angle.abs() > maxAngle) {
          final length = math.sqrt(leadX * leadX + leadY * leadY);
          final direction = math.atan2(vy, vx) + angle.sign * maxAngle;
          leadX = math.cos(direction) * length;
          leadY = math.sin(direction) * length;
        }
      }
    }

    final maxLeadCanonical = maxLeadPx * (1.0 + 1.2 * longBoost) / scale;
    final leadLength = math.sqrt(leadX * leadX + leadY * leadY);
    if (leadLength <= 1e-6) {
      _predictionMicros = null;
      return null;
    }
    if (leadLength > maxLeadCanonical) {
      final factor = maxLeadCanonical / leadLength;
      leadX *= factor;
      leadY *= factor;
    }

    InkPoint at(double fraction) {
      final t = horizon * fraction;
      return InkPoint(
        x: quantize(last.point.x + leadX * fraction),
        y: quantize(last.point.y + leadY * fraction),
        pressure: (last.point.pressure * (1.0 - 0.12 * fraction))
            .clamp(0.05, 1.0)
            .toDouble(),
        t: (last.point.t + (t * 1000).round()).clamp(0, 65535),
      );
    }

    final fractions = longBoost > 0.12
        ? const <double>[0.35, 0.60, 0.80, 1.0]
        : const <double>[0.55, 1.0];
    final points = <InkPoint>[last.point];
    for (final fraction in fractions) {
      points.add(at(fraction));
    }
    final first = points[1];
    final second = points[2];
    if (first.x == last.point.x && first.y == last.point.y) {
      _predictionMicros = null;
      return null;
    }
    if (second.x == first.x && second.y == first.y) {
      _predictionMicros = null;
      return null;
    }

    // Store the exact output and when it was made. The next real sample will
    // compare itself against this point, which is the feedback signal for the
    // lead controller.
    if (learn) {
      _predictionMicros = last.micros;
      _predictionFromX = last.point.x;
      _predictionFromY = last.point.y;
      _predictionLeadX = leadX;
      _predictionLeadY = leadY;
      _predictionHorizonMs = horizon;
    }
    return points;
  }

  /// Closes the loop on the previous prediction.
  ///
  /// If the previous predicted tail was too long, the actual next sample lands
  /// "behind" it and the normalized error is negative; the lead scale shrinks.
  /// If it was too short, the scale grows. The correction is capped at roughly
  /// ±25% so one noisy sample cannot cause a visible jump.
  void _applyLeadFeedback(TimedInkSample last) {
    final predictedAt = _predictionMicros;
    if (predictedAt == null) return;
    final gapMs = (last.micros - predictedAt) / 1000.0;
    if (gapMs < 0.5 || gapMs > 64 || _predictionHorizonMs <= 0) {
      _predictionMicros = null;
      return;
    }

    final actualX = last.point.x - _predictionFromX;
    final actualY = last.point.y - _predictionFromY;
    final actualDistance = math.sqrt(actualX * actualX + actualY * actualY);
    final leadDistance = math.sqrt(
      _predictionLeadX * _predictionLeadX + _predictionLeadY * _predictionLeadY,
    );
    if (actualDistance <= 1e-6 || leadDistance <= 1e-6) {
      _predictionMicros = null;
      return;
    }

    // The stored point targets the full horizon, but the next real sample can
    // arrive before or after it. Scale the expected offset to the real gap.
    final fraction = (gapMs / _predictionHorizonMs).clamp(0.25, 1.5);
    final expectedX = _predictionLeadX * fraction;
    final expectedY = _predictionLeadY * fraction;
    final residualX = actualX - expectedX;
    final residualY = actualY - expectedY;

    final directionX = _predictionLeadX / leadDistance;
    final directionY = _predictionLeadY / leadDistance;
    final signedError = residualX * directionX + residualY * directionY;
    final normalized = (signedError / math.max(actualDistance, 0.5)).clamp(
      -1.0,
      1.0,
    );

    if (!_leadInitialized) {
      _leadInitialized = true;
      _leadPreviousError = normalized;
    }

    final dtNorm = math.max(0.5, gapMs / 8.0);
    _leadIntegral = (_leadIntegral + normalized * dtNorm).clamp(-1.0, 1.0);
    final derivative = (normalized - _leadPreviousError) / dtNorm;
    _leadScale =
        (_leadScale +
                0.12 * normalized +
                0.012 * _leadIntegral +
                0.010 * derivative)
            .clamp(0.72, 1.25);
    _leadPreviousError = normalized;
    _predictionMicros = null;
  }
}
