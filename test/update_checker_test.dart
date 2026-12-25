import 'dart:convert';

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
