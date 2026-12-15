/// Persisted prediction-strength setting.
library;

import 'package:shared_preferences/shared_preferences.dart';

import '../core/model/pressure_curve.dart';

class PredictionSettings {
  static const String gainKey = 'inklayer:prediction-gain';
  static const String telemetryKey = 'inklayer:prediction-telemetry';
  static const String pressureCurveKey = 'inklayer:pressure-curve';
  static const String nativeInkKey = 'inklayer:native-ink-overlay';
  static const String pressureGainKey = 'inklayer:pressure-gain';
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

  static Future<double> loadPressureGain() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getDouble(pressureGainKey) ?? 1.0).clamp(0.5, 2.0);
    } catch (_) {
      return 1.0;
    }
  }

  static Future<void> savePressureGain(double value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(pressureGainKey, value.clamp(0.5, 2.0));
    } catch (_) {
      // A settings write must never break drawing.
    }
  }
}
