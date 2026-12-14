/// Saves exported page images to a user-accessible folder.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

Future<File> saveExportedPng({
  required String docName,
  required int page,
  required Uint8List bytes,
}) async {
  final root = await _exportRoot();
  final folder = Directory(
    '${root.path}${Platform.pathSeparator}Vessel PDF',
  );
  await folder.create(recursive: true);
  final file = await _uniqueFile(folder, docName, page, 'png');
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

Future<File> saveExportedSvg({
  required String docName,
  required int page,
  required String svg,
}) async {
  final root = await _exportRoot();
  final folder = Directory(
    '${root.path}${Platform.pathSeparator}Vessel PDF',
  );
  await folder.create(recursive: true);
  final file = await _uniqueFile(folder, docName, page, 'svg');
  await file.writeAsString(svg, flush: true);
  return file;
}

Future<File> _uniqueFile(
  Directory folder,
  String docName,
  int page,
  String extension,
) async {
  final base = _sanitize(docName);
  var file = File(
    '${folder.path}${Platform.pathSeparator}$base-p$page.$extension',
  );
  var suffix = 2;
  while (await file.exists()) {
    file = File(
      '${folder.path}${Platform.pathSeparator}$base-p$page-$suffix.$extension',
    );
    suffix += 1;
  }
  return file;
}

Future<Directory> _exportRoot() async {
  if (Platform.isAndroid) {
    final external = await getExternalStorageDirectory();
    if (external != null) return external;
  }
  try {
    final downloads = await getDownloadsDirectory();
    if (downloads != null) return downloads;
  } catch (_) {
    // Platform without a downloads directory.
  }
  return getApplicationDocumentsDirectory();
}

String _sanitize(String name) {
  final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_').trim();
  return cleaned.isEmpty ? 'vessel-page' : cleaned;
}
