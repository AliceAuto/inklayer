/// Persisted prediction-strength setting.
library;

import 'package:shared_preferences/shared_preferences.dart';

import '../core/model/pressure_curve.dart';

class PredictionSettings {
  static const String gainKey = 'inklayer:prediction-gain';
  static const String telemetryKey = 'inklayer:prediction-telemetry';
  static const String pressureCurveKey = 'inklayer:pressure-curve';
  static const String nativeInkKey = 'inklayer:native-ink-overlay';
  static const String pressureGainKey = 'inklayer:pressure-gain-v2';
  static const String fingerDrawKey = 'inklayer:finger-draw';
  static const double defaultGain = 1.0;

  static Future<double> loadGain() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getDouble(gainKey) ?? defaultGain).clamp(0.5, 2.0);
    } catch (_) {
      return defaultGain;
    }
  }

  static Future<bool> loadTelemetryEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(telemetryKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> saveTelemetryEnabled(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(telemetryKey, value);
    } catch (_) {}
  }

  static Future<void> saveGain(double value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(gainKey, value.clamp(0.5, 2.0));
    } catch (_) {
      // A settings write must never break drawing.
    }
  }

  static Future<PressureCurve> loadPressureCurve() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return PressureCurve.fromId(prefs.getString(pressureCurveKey));
    } catch (_) {
      return PressureCurve.linear;
    }
  }

  static Future<void> savePressureCurve(PressureCurve curve) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(pressureCurveKey, curve.id);
    } catch (_) {
      // A settings write must never break drawing.
    }
  }

  static Future<bool> loadNativeInkEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(nativeInkKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> saveNativeInkEnabled(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(nativeInkKey, value);
    } catch (_) {
      // A settings write must never break drawing.
    }
  }

  /// Whether a finger may ink on a tablet. Off keeps one-finger panning.
  static Future<bool> loadFingerDraw() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(fingerDrawKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> saveFingerDraw(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(fingerDrawKey, value);
    } catch (_) {
      // A settings write must never break drawing.
    }
  }

  static Future<double> loadPressureGain() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getDouble(pressureGainKey) ?? 1.35).clamp(
        pressureGainMin,
        pressureGainMax,
      );
    } catch (_) {
      return 1.35;
    }
  }

  static Future<void> savePressureGain(double value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(
        pressureGainKey,
        value.clamp(pressureGainMin, pressureGainMax),
      );
    } catch (_) {
      // A settings write must never break drawing.
    }
  }
}
