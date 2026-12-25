import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Parsed GitHub release manifest (`update.json`).
class UpdateInfo {
  final String version;
  final String tag;
  final String releaseUrl;
  final String? publishedAt;
  final Map<String, dynamic> platforms;

  const UpdateInfo({
    required this.version,
    required this.tag,
    required this.releaseUrl,
    this.publishedAt,
    this.platforms = const {},
  });
}

class UpdateCheckResult {
  final UpdateInfo latest;
  final String currentVersion;
  final bool hasUpdate;

  const UpdateCheckResult({
    required this.latest,
    required this.currentVersion,
    required this.hasUpdate,
  });
}

typedef UpdateManifestFetcher = Future<String> Function(
  Uri url,
  Duration timeout,
);

/// Checks GitHub releases for a newer version using the `update.json` asset.
class UpdateChecker {
  static const String defaultManifestUrl =
      'https://github.com/WWNNL/hyperconnect_flutter/releases/latest/download/update.json';
  static const String repoUrl = 'https://github.com/WWNNL/hyperconnect_flutter';

  final Uri manifestUrl;
  final Duration timeout;
  final UpdateManifestFetcher _fetch;

  UpdateChecker({
    String? manifestUrl,
    UpdateManifestFetcher? fetcher,
    this.timeout = const Duration(seconds: 10),
  }) : manifestUrl = Uri.parse(manifestUrl ?? defaultManifestUrl),
       _fetch = fetcher ?? _defaultFetch;

  Future<UpdateCheckResult> check(String currentVersion) async {
    final raw = await _fetch(manifestUrl, timeout);
    final latest = parseManifest(raw);
    final current = normalizeVersion(currentVersion);
    return UpdateCheckResult(
      latest: latest,
      currentVersion: current,
      hasUpdate:
          current.isNotEmpty && compareVersions(latest.version, current) > 0,
    );
  }

  static UpdateInfo parseManifest(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('更新清单格式错误');
    }
    final version = normalizeVersion((decoded['version'] ?? '').toString());
    if (version.isEmpty) {
      throw const FormatException('更新清单缺少版本号');
    }
    final tag = (decoded['tag'] ?? '').toString().trim();
    final releaseUrl = (decoded['releaseUrl'] ?? '').toString().trim();
    final platformsRaw = decoded['platforms'];
    final platforms = platformsRaw is Map
        ? Map<String, dynamic>.from(platformsRaw)
        : <String, dynamic>{};
    return UpdateInfo(
      version: version,
      tag: tag.isEmpty ? version : tag,
      releaseUrl: releaseUrl.isEmpty
          ? '$repoUrl/releases/tag/${tag.isEmpty ? version : tag}'
          : releaseUrl,
      publishedAt: decoded['publishedAt']?.toString(),
      platforms: platforms,
    );
  }

  /// Strips a leading `v` and any non-version suffix such as `-flutter`.
  static String normalizeVersion(String version) {
    var value = version.trim();
    while (value.startsWith('v') || value.startsWith('V')) {
      value = value.substring(1);
    }
    final match = RegExp(r'^\d+(?:\.\d+)*').firstMatch(value);
    return match?.group(0) ?? value;
  }

  /// Compares dotted numeric versions; returns -1, 0 or 1.
  static int compareVersions(String a, String b) {
    final left = _versionParts(normalizeVersion(a));
    final right = _versionParts(normalizeVersion(b));
    final length = left.length > right.length ? left.length : right.length;
    for (var i = 0; i < length; i++) {
      final l = i < left.length ? left[i] : 0;
      final r = i < right.length ? right[i] : 0;
      if (l != r) return l < r ? -1 : 1;
    }
    return 0;
  }

  static List<int> _versionParts(String version) {
    if (version.isEmpty) return const [];
    return version.split('.').map((part) {
      final match = RegExp(r'^\d+').firstMatch(part);
      return match == null ? 0 : int.parse(match.group(0)!);
    }).toList();
  }

  static Future<String> _defaultFetch(Uri url, Duration timeout) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..findProxy = ((_) => 'DIRECT');
    try {
      final request = await client.getUrl(url).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(timeout)) {
        if (builder.length + chunk.length > 1024 * 1024) {
          throw const FormatException('更新清单过大');
        }
        builder.add(chunk);
      }
      return utf8.decode(builder.takeBytes());
    } finally {
      client.close(force: true);
    }
  }
}
