/// Adaptive smoothing for stylus pressure before it is turned into width.
///
/// Pointer pressure arrives un-filtered from the digitizer and is noticeably
/// noisy, especially at 240 Hz. The previous implementation used a fixed
/// per-sample EMA (`0.6 * previous + 0.4 * raw`), which has two problems:
///
///  * its time constant depends on the event rate, so the same code smooths
///    about twice as long on a 60 Hz tablet as on a 240 Hz pen, and
///  * it lags intentional pressure changes by several samples, which shows up
///    as width lag and as "bulges" when direction changes coincide with a
///    pressure ramp.
///
/// This is a one-euro style filter: a low-pass whose cutoff rises with the
/// observed rate of change of pressure. Steady pressure is smoothed hard;
/// fast ramps (press, release) pass through almost un-delayed. The time
/// constant is expressed in seconds and converted per sample, so a 60 Hz and
/// a 240 Hz device see the same physical response.
library;

import 'dart:math' as math;

class PressureShaper {
  PressureShaper({
    this.minCutoffHz = defaultMinCutoffHz,
    this.speedGain = defaultSpeedGain,
    this.speedCutoffHz = defaultSpeedCutoffHz,
  });

  /// Cutoff used while pressure is steady. Lower = smoother, more lag.
  static const double defaultMinCutoffHz = 2.0;

  /// Cutoff added per unit of |d pressure / dt| (pressure per second).
  static const double defaultSpeedGain = 2.0;

  /// Cutoff of the derivative estimate itself; must stay above [minCutoffHz]
  /// or the speed term cannot react to a ramp.
  static const double defaultSpeedCutoffHz = 8.0;

  final double minCutoffHz;
  final double speedGain;
  final double speedCutoffHz;

  double _filtered = 0.5;
  double _speed = 0;
  int? _lastMicros;
  bool _primed = false;

  /// Filtered pressure of the most recent sample (0.5 before the first one).
  double get value => _filtered;

  /// Drops the state. Call once per stroke so a new stroke never inherits the
  /// tail of the previous one.
  void beginStroke() {
    _primed = false;
    _lastMicros = null;
    _filtered = 0.5;
    _speed = 0;
  }

  /// Filters one raw sample taken at [micros].
  ///
  /// [micros] is expected to be monotonic within a stroke (a pointer event
  /// timestamp). Non-finite or out-of-range pressure is treated as 0.5, the
  /// same fallback the pointer path uses when a device reports no pressure.
  double filter(double raw, int micros) {
    final value = raw.isFinite ? raw.clamp(0.0, 1.0).toDouble() : 0.5;
    if (!_primed) {
      _primed = true;
      _filtered = value;
      _speed = 0;
      _lastMicros = micros;
      return value;
    }
    final previousMicros = _lastMicros ?? micros;
    _lastMicros = micros;
    // Clamp instead of rejecting: coalesced events can share a timestamp, and
    // a stalled pointer can produce a long gap. 1 ms keeps duplicate-time
    // samples responsive; 64 ms keeps a resume from jumping in one step.
    final dt = ((micros - previousMicros) / Duration.microsecondsPerSecond)
        .clamp(0.001, 0.064)
        .toDouble();

    // Rate of change, itself low-passed, then used to widen the cutoff.
    final derivative = (value - _filtered) / dt;
    final speedAlpha = _alphaFor(speedCutoffHz, dt);
    _speed += speedAlpha * (derivative - _speed);
    final cutoff = minCutoffHz + speedGain * _speed.abs();
    final alpha = _alphaFor(cutoff, dt);
    _filtered += alpha * (value - _filtered);
    return _filtered;
  }

  static double _alphaFor(double cutoffHz, double dtSeconds) {
    if (!cutoffHz.isFinite || cutoffHz <= 0) return 1;
    return 1 - math.exp(-2 * math.pi * cutoffHz * dtSeconds);
  }
}
