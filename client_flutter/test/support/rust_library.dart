import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:inklayer_flutter/src/rust/frb_generated.dart';

/// Loads the native asset built by `hook/build.dart` by absolute path.
///
/// `flutter test` prepends the native-assets directory to `PATH` on Windows,
/// but not to `LD_LIBRARY_PATH` on Linux, so `DynamicLibrary.open` by stem
/// fails there. Searching the standard output directory keeps CI and local
/// Linux runs working without environment-specific setup.
Future<void> initRustForTests() async {
  final fileName = Platform.isWindows
      ? 'inklayer_ffi.dll'
      : Platform.isMacOS
      ? 'libinklayer_ffi.dylib'
      : 'libinklayer_ffi.so';
  final roots = <Directory>[
    Directory('build/native_assets'),
    Directory('.dart_tool/hooks_runner/shared'),
  ];
  for (final root in roots) {
    if (!root.existsSync()) continue;
    try {
      for (final entity in root.listSync(recursive: true, followLinks: false)) {
        if (entity is File && entity.uri.pathSegments.last == fileName) {
          await RustLib.init(
            externalLibrary: ExternalLibrary.open(entity.absolute.path),
          );
          return;
        }
      }
    } on FileSystemException {
      // Fall back to the platform loader.
    }
  }
  await RustLib.init();
}
