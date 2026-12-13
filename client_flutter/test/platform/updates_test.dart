import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/platform/updates.dart';

const _releaseJson = <String, dynamic>{
  'version': '0.3.1',
  'notes': 'fix',
  'files': <dynamic>[
    {
      'platform': 'windows-x64',
      'kind': 'installer',
      'name': 'InkLayer_0.3.1_x64-setup.exe',
      'url': '/api/v1/releases/flutter/download/InkLayer_0.3.1_x64-setup.exe',
    },
    {
      'platform': 'android-arm64',
      'kind': 'apk',
      'name': 'inklayer-flutter-0.3.1-arm64.apk',
      'url':
          '/api/v1/releases/flutter/download/inklayer-flutter-0.3.1-arm64.apk',
    },
  ],
};

void main() {
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  test('compares versions', () {
    expect(compareVersions('0.3.1', '0.3.0'), greaterThan(0));
    expect(compareVersions('v0.3.0-beta', '0.3.0'), 0);
    expect(isNewerVersion('0.3.1', '0.3.0'), isTrue);
    expect(isNewerVersion('0.3.0', '0.3.0'), isFalse);
  });

  test('parses release files', () {
    final info = ReleaseInfo.fromJson(_releaseJson);
    expect(info.version, '0.3.1');
    expect(info.files, hasLength(2));
    expect(info.files.first.name, contains('setup.exe'));
  });

  test('selects android apk and windows installer', () {
    final info = ReleaseInfo.fromJson(_releaseJson);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(pickPlatformFile(info)?.kind, 'apk');
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(pickPlatformFile(info)?.kind, 'installer');
  });

  test('adds token to download URL', () {
    final info = ReleaseInfo.fromJson(_releaseJson);
    final url = releaseDownloadUrl(
      'http://127.0.0.1:7801/',
      'dev token',
      info.files.first,
    );
    expect(
      url,
      startsWith('http://127.0.0.1:7801/api/v1/releases/flutter/download/'),
    );
    expect(url, contains('token=dev+token'));
  });
}
