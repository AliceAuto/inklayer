/// Stable per-install identity shared by the document WS and the control WS.
library;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

const String _deviceNameKey = 'inklayer:device-name';

/// Returns the persisted device name, creating a short stable id on first run.
Future<String> ensureDeviceName() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_deviceNameKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final name = 'device-${const Uuid().v4().substring(24)}';
    await prefs.setString(_deviceNameKey, name);
    return name;
  } catch (_) {
    return 'device';
  }
}

/// Family used by the server control channel (`pc` / `android` / `ios`).
String deviceKindName() {
  if (kIsWeb) return 'pc';
  return switch (defaultTargetPlatform) {
    TargetPlatform.windows => 'pc',
    TargetPlatform.macOS => 'pc',
    TargetPlatform.linux => 'pc',
    TargetPlatform.iOS => 'ios',
    TargetPlatform.android => 'android',
    TargetPlatform.fuchsia => 'pc',
  };
}

/// Numeric device kind used by the `inklayer.v1` document sync handshake.
int wireDeviceKind() {
  if (kIsWeb) return 0;
  return switch (defaultTargetPlatform) {
    TargetPlatform.windows => 1,
    TargetPlatform.macOS => 2,
    TargetPlatform.linux => 3,
    TargetPlatform.iOS => 4,
    TargetPlatform.android => 5,
    TargetPlatform.fuchsia => 3,
  };
}
