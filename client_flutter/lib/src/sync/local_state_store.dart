/// Durable local Yjs state, one file per document.
///
/// Closing a document must not discard offline edits (the old Web client's
/// IndexedDB teardown did). State is written atomically and only removed by an
/// explicit user action.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

class LocalStateStore {
  LocalStateStore({this.directoryName = 'inklayer/state'});

  final String directoryName;

  Future<Directory> _directory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory(
      '${support.path}${Platform.pathSeparator}$directoryName',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _file(String docId) async {
    final dir = await _directory();
    return File('${dir.path}${Platform.pathSeparator}${_safeName(docId)}.yjs');
  }

  Future<Uint8List?> load(String docId) async {
    try {
      final file = await _file(docId);
      if (!await file.exists()) return null;
      return await file.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  Future<void> save(String docId, Uint8List bytes) async {
    if (bytes.isEmpty) return;
    try {
      final file = await _file(docId);
      final temp = File('${file.path}.tmp');
      await temp.writeAsBytes(bytes, flush: true);
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
    } catch (_) {
      // Losing the disk cache must never lose the in-memory CRDT.
    }
  }

  Future<void> clear(String docId) async {
    try {
      final file = await _file(docId);
      if (await file.exists()) await file.delete();
      final temp = File('${file.path}.tmp');
      if (await temp.exists()) await temp.delete();
    } catch (_) {
      // Best effort.
    }
  }

  String _safeName(String value) {
    final sanitized = value.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return sanitized.isEmpty ? 'document' : sanitized;
  }
}
