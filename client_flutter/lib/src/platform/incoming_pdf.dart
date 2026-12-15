/// Inbound PDF handoff from the Android share sheet / file manager.
library;

import 'package:flutter/services.dart';

class IncomingPdf {
  const IncomingPdf({required this.path, required this.name});

  /// Absolute path of the app-cache copy.
  final String path;

  /// Display name shown to the user and used as the imported document name.
  final String name;
}

/// Small wrapper around the native `app.inklayer.flutter/pdf` channel.
///
/// Android copies the content URI into the app cache before returning the
/// path, so Dart can read and upload it without holding a URI permission.
class IncomingPdfSource {
  static const MethodChannel _channel = MethodChannel(
    'app.inklayer.flutter/pdf',
  );

  static Future<IncomingPdf?> takeInitial() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('getInitialPdf');
      return _parse(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static Future<void> listen(ValueChanged<IncomingPdf> onPdf) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'pdf') {
        final pdf = _parse(call.arguments);
        if (pdf != null) onPdf(pdf);
      }
      return null;
    });
  }

  static void stop() {
    _channel.setMethodCallHandler(null);
  }

  static IncomingPdf? _parse(Object? raw) {
    if (raw is! Map) return null;
    final path = raw['path'];
    final name = raw['name'];
    if (path is! String || path.isEmpty) return null;
    return IncomingPdf(
      path: path,
      name: name is String && name.trim().isNotEmpty
          ? name.trim()
          : 'import.pdf',
    );
  }
}
