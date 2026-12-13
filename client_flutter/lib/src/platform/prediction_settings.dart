/// Persisted prediction-strength setting.
library;

import 'package:shared_preferences/shared_preferences.dart';

class PredictionSettings {
  static const String gainKey = 'inklayer:prediction-gain';
  static const String telemetryKey = 'inklayer:prediction-telemetry';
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
}
