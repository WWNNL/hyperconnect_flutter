import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/update_checker.dart';

void main() {
  test('normalizes and compares dotted versions', () {
    expect(UpdateChecker.normalizeVersion('0.1.2.12-flutter'), '0.1.2.12');
    expect(UpdateChecker.normalizeVersion('v0.1.2.13'), '0.1.2.13');
    expect(
      UpdateChecker.compareVersions('0.1.2.13', '0.1.2.12'),
      greaterThan(0),
    );
    expect(UpdateChecker.compareVersions('0.1.2.12', '0.1.2.12'), 0);
    expect(UpdateChecker.compareVersions('0.1.2', '0.1.2.12'), lessThan(0));
    expect(UpdateChecker.compareVersions('0.2.0', '0.1.9.9'), greaterThan(0));
  });

  test('parses release manifest and detects newer version', () async {
    final checker = UpdateChecker(
      fetcher: (url, timeout) async {
        expect(url.toString(), UpdateChecker.defaultManifestUrl);
        return jsonEncode({
          'version': '0.1.2.13',
          'tag': '0.1.2.13',
          'releaseUrl': 'https://github.com/WWNNL/hyperconnect_flutter/releases/tag/0.1.2.13',
          'publishedAt': '2026-12-25T00:00:00Z',
          'platforms': {
            'linux': {
              'portable': {'name': 'pkg.tar.gz'},
            },
          },
        });
      },
    );
    final result = await checker.check('0.1.2.12-flutter');
    expect(result.hasUpdate, isTrue);
    expect(result.currentVersion, '0.1.2.12');
    expect(result.latest.version, '0.1.2.13');
    expect(result.latest.tag, '0.1.2.13');
    expect(result.latest.releaseUrl, contains('/releases/tag/0.1.2.13'));
    expect(result.latest.platforms['linux'], isA<Map>());
  });

  test('reports up to date and tolerates unknown current version', () async {
    UpdateChecker checkerFor(String version) => UpdateChecker(
      fetcher: (url, timeout) async => jsonEncode({
        'version': version,
        'tag': version,
        'releaseUrl':
            'https://github.com/WWNNL/hyperconnect_flutter/releases/tag/$version',
      }),
    );

    final same = await checkerFor('0.1.2.12').check('0.1.2.12-flutter');
    expect(same.hasUpdate, isFalse);

    final older = await checkerFor('0.1.2.11').check('0.1.2.12-flutter');
    expect(older.hasUpdate, isFalse);

    final unknown = await checkerFor('0.1.2.12').check('');
    expect(unknown.hasUpdate, isFalse);
  });

  test('retries transient 502 errors and then succeeds', () async {
    var attempts = 0;
    final checker = UpdateChecker(
      retryDelay: Duration.zero,
      fetcher: (url, timeout) async {
        attempts++;
        if (attempts < 3) {
          throw const HttpException('HTTP 502');
        }
        return jsonEncode({
          'version': '0.1.3.08',
          'tag': '0.1.3.08',
          'releaseUrl': 'https://github.com/WWNNL/hyperconnect_flutter/releases/tag/0.1.3.08',
        });
      },
    );
    final result = await checker.check('0.1.3.05-flutter');
    expect(attempts, 3);
    expect(result.hasUpdate, isTrue);
    expect(result.latest.version, '0.1.3.08');
  });

  test(
    'falls back to GitHub API when manifest endpoint keeps failing',
    () async {
      final urls = <String>[];
      final checker = UpdateChecker(
        retryDelay: Duration.zero,
        fetcher: (url, timeout) async {
          urls.add(url.toString());
          if (url.toString() == UpdateChecker.defaultManifestUrl) {
            throw const HttpException('HTTP 502');
          }
          expect(url.toString(), UpdateChecker.defaultApiUrl);
          return jsonEncode({
            'tag_name': '0.1.3.08',
            'html_url': 'https://github.com/WWNNL/hyperconnect_flutter/releases/tag/0.1.3.08',
            'published_at': '2026-12-29T00:00:00Z',
          });
        },
      );
      final result = await checker.check('0.1.3.05-flutter');
      expect(result.hasUpdate, isTrue);
      expect(result.latest.version, '0.1.3.08');
      expect(result.latest.tag, '0.1.3.08');
      expect(result.latest.releaseUrl, contains('/releases/tag/0.1.3.08'));
      expect(
        urls.where((u) => u == UpdateChecker.defaultManifestUrl).length,
        4,
      );
      expect(urls.last, UpdateChecker.defaultApiUrl);
    },
  );

  test('rejects malformed manifests', () {
    expect(
      () => UpdateChecker.parseManifest('[]'),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => UpdateChecker.parseManifest('{"tag":"0.1.2.12"}'),
      throwsA(isA<FormatException>()),
    );
  });
}
