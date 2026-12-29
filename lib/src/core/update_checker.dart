import 'dart:async';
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

/// Checks GitHub releases for a newer version using the `update.json` asset,
/// falling back to the GitHub releases API when the asset endpoint fails.
class UpdateChecker {
  static const String defaultManifestUrl =
      'https://github.com/WWNNL/hyperconnect_flutter/releases/latest/download/update.json';
  static const String defaultApiUrl =
      'https://api.github.com/repos/WWNNL/hyperconnect_flutter/releases/latest';
  static const String repoUrl = 'https://github.com/WWNNL/hyperconnect_flutter';
  static const int _maxAttempts = 4;

  final Uri manifestUrl;
  final Uri? apiUrl;
  final Duration timeout;
  final Duration retryDelay;
  final UpdateManifestFetcher _fetch;

  UpdateChecker({
    String? manifestUrl,
    String? apiUrl,
    UpdateManifestFetcher? fetcher,
    this.timeout = const Duration(seconds: 10),
    this.retryDelay = const Duration(milliseconds: 400),
  }) : manifestUrl = Uri.parse(manifestUrl ?? defaultManifestUrl),
       apiUrl = apiUrl == null
           ? Uri.parse(defaultApiUrl)
           : apiUrl.trim().isEmpty
           ? null
           : Uri.parse(apiUrl),
       _fetch = fetcher ?? _defaultFetch;

  Future<UpdateCheckResult> check(String currentVersion) async {
    UpdateInfo? latest;
    Object? firstError;
    StackTrace? firstStack;
    try {
      final raw = await _fetchWithRetry(manifestUrl);
      latest = parseManifest(raw);
    } catch (e, stack) {
      firstError = e;
      firstStack = stack;
    }
    if (latest == null) {
      final fallback = apiUrl;
      if (fallback != null) {
        try {
          final raw = await _fetchWithRetry(fallback);
          latest = parseApiRelease(raw);
        } catch (_) {
          if (firstError != null && firstStack != null) {
            Error.throwWithStackTrace(firstError, firstStack);
          }
          rethrow;
        }
      } else if (firstError != null && firstStack != null) {
        Error.throwWithStackTrace(firstError, firstStack);
      }
    }
    final current = normalizeVersion(currentVersion);
    return UpdateCheckResult(
      latest: latest!,
      currentVersion: current,
      hasUpdate:
          current.isNotEmpty && compareVersions(latest.version, current) > 0,
    );
  }

  Future<String> _fetchWithRetry(Uri url) async {
    Object? lastError;
    StackTrace? lastStack;
    for (var attempt = 1; attempt <= _maxAttempts; attempt++) {
      try {
        return await _fetch(url, timeout);
      } catch (e, stack) {
        lastError = e;
        lastStack = stack;
        if (attempt == _maxAttempts) break;
        await Future<void>.delayed(retryDelay * attempt);
      }
    }
    Error.throwWithStackTrace(lastError!, lastStack!);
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

  /// Parses a `GET /repos/{owner}/{repo}/releases/latest` response.
  static UpdateInfo parseApiRelease(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('GitHub API 响应格式错误');
    }
    final tag = (decoded['tag_name'] ?? decoded['name'] ?? '')
        .toString()
        .trim();
    final version = normalizeVersion(tag);
    if (version.isEmpty) {
      throw const FormatException('GitHub API 响应缺少版本号');
    }
    final htmlUrl = (decoded['html_url'] ?? '').toString().trim();
    return UpdateInfo(
      version: version,
      tag: tag.isEmpty ? version : tag,
      releaseUrl: htmlUrl.isEmpty
          ? '$repoUrl/releases/tag/${tag.isEmpty ? version : tag}'
          : htmlUrl,
      publishedAt: decoded['published_at']?.toString(),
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
      request.headers.set(
        HttpHeaders.acceptHeader,
        url.host == 'api.github.com'
            ? 'application/vnd.github+json'
            : 'application/json',
      );
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}', uri: url);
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
