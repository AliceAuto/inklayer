/// Per-axis constant-acceleration Kalman filter for pen prediction.
///
/// A single axis has state `[position, velocity, acceleration]` in canonical
/// PDF points and milliseconds. The two axes are independent filters because
/// the measurement covariance is axis-aligned; curvature is handled later by
/// the predictor's vector-space turn limiter.
library;

import 'dart:math' as math;

/// One axis of the pen state.
class PenKalmanAxis {
  PenKalmanAxis({
    this.measurementVariance = 0.02,
    this.baseProcessNoise = 1.0e-5,
  });

  /// Measurement noise variance. 0.02 pt² ≈ 0.14 pt RMS, which covers normal
  /// digitizer quantization without over-smoothing deliberate detail.
  final double measurementVariance;

  /// White-acceleration spectral density. Adaptive updates stay in
  /// [base/8, base*8].
  final double baseProcessNoise;

  final List<double> _state = <double>[0, 0, 0];
  final List<List<double>> _covariance = <List<double>>[
    <double>[0, 0, 0],
    <double>[0, 0, 0],
    <double>[0, 0, 0],
  ];

  bool _initialized = false;
  bool _velocityInitialized = false;
  double _lastMeasurement = 0;
  int _lastMicros = 0;
  double _processNoise = 1.0e-5;
  double _lastInnovation = 0;

  /// Position, velocity and acceleration after the last real sample.
  double get position => _state[0];
  double get velocity => _state[1];
  double get acceleration => _state[2];

  /// Position variance at the current sample; used as a confidence proxy.
  double get positionVariance => _covariance[0][0];

  double get innovation => _lastInnovation;

  void reset() {
    _initialized = false;
    _velocityInitialized = false;
    _lastMeasurement = 0;
    _lastMicros = 0;
    _processNoise = baseProcessNoise;
    _lastInnovation = 0;
    for (var row = 0; row < 3; row += 1) {
      for (var col = 0; col < 3; col += 1) {
        _covariance[row][col] = 0;
      }
    }
    _state[0] = 0;
    _state[1] = 0;
    _state[2] = 0;
  }

  /// Adds a real measurement. Long gaps are treated as a new segment so the
  /// filter does not integrate acceleration across a pen pause.
  void add(double measurement, int micros) {
    if (!_initialized) {
      _initialize(measurement, micros);
      return;
    }
    final dt = (micros - _lastMicros) / 1000.0;
    if (dt <= 0.1 || dt > 64) {
      reset();
      _initialize(measurement, micros);
      return;
    }
    if (!_velocityInitialized) {
      _state[0] = measurement;
      _state[1] = (measurement - _lastMeasurement) / dt;
      _state[2] = 0;
      _setCovariance(<double>[0.025, 0.45, 0.2]);
      _velocityInitialized = true;
      _lastMeasurement = measurement;
      _lastMicros = micros;
      return;
    }

    _predict(dt);
    final innovation = measurement - _state[0];
    final innovationVariance = _covariance[0][0] + measurementVariance;
    if (innovationVariance <= 1e-9) {
      _initialize(measurement, micros);
      return;
    }
    _lastInnovation = innovation / math.sqrt(innovationVariance);
    _adaptProcessNoise(_lastInnovation);

    final gain0 = _covariance[0][0] / innovationVariance;
    final gain1 = _covariance[1][0] / innovationVariance;
    final gain2 = _covariance[2][0] / innovationVariance;
    _state[0] += gain0 * innovation;
    _state[1] += gain1 * innovation;
    _state[2] += gain2 * innovation;

    final row0 = <double>[
      _covariance[0][0],
      _covariance[0][1],
      _covariance[0][2],
    ];
    for (var row = 0; row < 3; row += 1) {
      final gain = <double>[gain0, gain1, gain2][row];
      for (var col = 0; col < 3; col += 1) {
        _covariance[row][col] -= gain * row0[col];
      }
    }
    _lastMeasurement = measurement;
    _lastMicros = micros;
  }

  /// Extrapolates position by [horizonMs].
  double project(double horizonMs, {double accelerationDamping = 0.35}) {
    if (!_initialized) return 0;
    final h = math.max(0.0, horizonMs);
    return _state[0] +
        _state[1] * h +
        0.5 * _state[2] * h * h * accelerationDamping;
  }

  void _initialize(double measurement, int micros) {
    _state[0] = measurement;
    _state[1] = 0;
    _state[2] = 0;
    _setCovariance(<double>[0.25, 1.0, 0.25]);
    _initialized = true;
    _velocityInitialized = false;
    _lastMeasurement = measurement;
    _lastMicros = micros;
    _processNoise = baseProcessNoise;
    _lastInnovation = 0;
  }

  void _setCovariance(List<double> diagonal) {
    for (var row = 0; row < 3; row += 1) {
      for (var col = 0; col < 3; col += 1) {
        _covariance[row][col] = row == col ? diagonal[row] : 0;
      }
    }
  }

  void _predict(double dt) {
    final p = _state[0];
    final v = _state[1];
    final a = _state[2];
    _state[0] = p + v * dt + 0.5 * a * dt * dt;
    _state[1] = v + a * dt;
    // acceleration is a random-walk state.

    // FP = F * P where F is the constant-acceleration transition.
    final fp = List<List<double>>.generate(3, (_) => List<double>.filled(3, 0));
    for (var col = 0; col < 3; col += 1) {
      fp[0][col] =
          _covariance[0][col] +
          dt * _covariance[1][col] +
          0.5 * dt * dt * _covariance[2][col];
      fp[1][col] = _covariance[1][col] + dt * _covariance[2][col];
      fp[2][col] = _covariance[2][col];
    }
    // P = FP * F^T + Q.
    for (var row = 0; row < 3; row += 1) {
      _covariance[row][0] =
          fp[row][0] + dt * fp[row][1] + 0.5 * dt * dt * fp[row][2];
      _covariance[row][1] = fp[row][1] + dt * fp[row][2];
      _covariance[row][2] = fp[row][2];
    }

    final dt2 = dt * dt;
    final dt3 = dt2 * dt;
    final dt4 = dt3 * dt;
    final dt5 = dt4 * dt;
    _covariance[0][0] += _processNoise * dt5 / 20.0;
    _covariance[0][1] += _processNoise * dt4 / 8.0;
    _covariance[0][2] += _processNoise * dt3 / 6.0;
    _covariance[1][0] = _covariance[0][1];
    _covariance[1][1] += _processNoise * dt3 / 3.0;
    _covariance[1][2] += _processNoise * dt2 / 2.0;
    _covariance[2][0] = _covariance[0][2];
    _covariance[2][1] = _covariance[1][2];
    _covariance[2][2] += _processNoise * dt;
  }

  void _adaptProcessNoise(double normalizedInnovation) {
    final factor = 1.0 + 0.25 * math.min(4.0, normalizedInnovation.abs());
    _processNoise = (baseProcessNoise * factor).clamp(
      baseProcessNoise / 8.0,
      baseProcessNoise * 8.0,
    );
  }
}
