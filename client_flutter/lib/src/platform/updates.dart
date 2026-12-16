/// Flutter release channel client helpers.
///
/// The native client uses the `/releases/flutter/latest` channel.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../api/api_client.dart';

const String appVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '0.4.59',
);

class ReleaseFile {
  const ReleaseFile({
    required this.platform,
    required this.kind,
    required this.name,
    required this.url,
    this.size = 0,
    this.sha256 = '',
  });

  factory ReleaseFile.fromJson(Map<String, dynamic> json) {
    return ReleaseFile(
      platform: _string(json['platform']),
      kind: _string(json['kind']),
      name: _string(json['name']),
      url: _string(json['url']),
      size: _int(json['size']),
      sha256: _string(json['sha256']),
    );
  }

  final String platform;
  final String kind;
  final String name;
  final String url;
  final int size;
  final String sha256;
}

class ReleaseInfo {
  const ReleaseInfo({
    required this.version,
    required this.notes,
    required this.published,
    required this.files,
  });

  factory ReleaseInfo.fromJson(Map<String, dynamic> json) {
    final rawFiles = json['files'];
    final files = <ReleaseFile>[];
    if (rawFiles is List) {
      for (final item in rawFiles) {
        if (item is Map) {
          final file = ReleaseFile.fromJson(Map<String, dynamic>.from(item));
          if (file.name.isNotEmpty && file.url.isNotEmpty) files.add(file);
        }
      }
    }
    return ReleaseInfo(
      version: _string(json['version']),
      notes: _string(json['notes']),
      published: _string(json['published']),
      files: List.unmodifiable(files),
    );
  }

  final String version;
  final String notes;
  final String published;
  final List<ReleaseFile> files;
}

int compareVersions(String left, String right) {
  List<int> parse(String value) {
    final clean = value.trim().replaceFirst(
      RegExp(r'^v', caseSensitive: false),
      '',
    );
    return clean
        .split('-')
        .first
        .split('.')
        .map((part) => int.tryParse(part) ?? 0)
        .toList(growable: false);
  }

  final a = parse(left);
  final b = parse(right);
  final length = a.length > b.length ? a.length : b.length;
  for (var index = 0; index < length; index += 1) {
    final diff =
        (index < a.length ? a[index] : 0) - (index < b.length ? b[index] : 0);
    if (diff != 0) return diff;
  }
  return 0;
}

bool isNewerVersion(String candidate, [String current = appVersion]) =>
    compareVersions(candidate, current) > 0;

Future<ReleaseInfo?> fetchFlutterRelease(
  String serverUrl,
  String token, {
  http.Client? client,
}) async {
  final httpClient = client ?? http.Client();
  final base = ApiClient.normalizeBaseUrl(serverUrl);
  try {
    final response = await httpClient
        .get(
          Uri.parse('$base/api/v1/releases/flutter/latest'),
          headers: <String, String>{'Authorization': 'Bearer $token'},
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      debugPrint(
        '[updates] GET /api/v1/releases/flutter/latest -> HTTP '
        '${response.statusCode}',
      );
      return null;
    }
    final parsed = jsonDecode(response.body);
    if (parsed is! Map) {
      debugPrint('[updates] release manifest is not a JSON object');
      return null;
    }
    final info = ReleaseInfo.fromJson(Map<String, dynamic>.from(parsed));
    return info.version.isEmpty ? null : info;
  } catch (error) {
    debugPrint('[updates] update check failed: $error');
    return null;
  } finally {
    if (client == null) httpClient.close();
  }
}

ReleaseFile? pickPlatformFile(ReleaseInfo info) {
  if (defaultTargetPlatform == TargetPlatform.android) {
    for (final file in info.files) {
      if (file.kind == 'apk') return file;
    }
    return null;
  }
  if (defaultTargetPlatform == TargetPlatform.windows) {
    for (final file in info.files) {
      if (file.platform == 'windows-x64' && file.kind == 'installer') {
        return file;
      }
    }
    for (final file in info.files) {
      if (file.platform == 'windows-x64' && file.kind == 'portable') {
        return file;
      }
    }
  }
  return null;
}

String releaseDownloadUrl(String serverUrl, String token, ReleaseFile file) {
  final base = ApiClient.normalizeBaseUrl(serverUrl);
  final separator = file.url.contains('?') ? '&' : '?';
  return '$base${file.url}$separator'
      'token=${Uri.encodeQueryComponent(token)}';
}

String _string(Object? value) => value is String ? value : '';

int _int(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}
