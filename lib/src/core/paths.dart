import 'dart:io';

import 'package:path/path.dart' as p;

String? envOrNull(String name) {
  final value = Platform.environment[name];
  if (value == null || value.isEmpty) return null;
  return value;
}

String homeDir() {
  if (Platform.isWindows) {
    return Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        'C:\\Users\\Default';
  }
  return Platform.environment['HOME'] ?? '/tmp';
}

String defaultDataDir() {
  final override = envOrNull('HYPERCONNECT_DATA_DIR');
  if (override != null) return override;
  if (Platform.isWindows) {
    final base =
        envOrNull('LOCALAPPDATA') ??
        envOrNull('APPDATA') ??
        p.join(homeDir(), 'AppData', 'Local');
    return p.join(base, 'hyperconnect-continuity');
  }
  if (Platform.isMacOS) {
    return p.join(
      homeDir(),
      'Library',
      'Application Support',
      'hyperconnect-continuity',
    );
  }
  final xdg = envOrNull('XDG_DATA_HOME');
  final base = xdg ?? p.join(homeDir(), '.local', 'share');
  return p.join(base, 'hyperconnect-continuity');
}

String defaultDownloadDir() {
  if (Platform.isWindows || Platform.isMacOS) {
    final base =
        envOrNull('XDG_DOWNLOAD_DIR') ?? p.join(homeDir(), 'Downloads');
    if (p.basename(base) == 'HyperConnect') return base;
    return p.join(base, 'HyperConnect');
  }
  var base = envOrNull('XDG_DOWNLOAD_DIR');
  if (base == null || !p.isAbsolute(base)) {
    base = null;
    final userDirs = File(p.join(homeDir(), '.config', 'user-dirs.dirs'));
    try {
      if (userDirs.existsSync()) {
        for (final line in userDirs.readAsLinesSync()) {
          final trimmed = line.trim();
          if (trimmed.startsWith('XDG_DOWNLOAD_DIR=')) {
            var value = trimmed.substring('XDG_DOWNLOAD_DIR='.length);
            value = value.replaceAll('"', '').replaceAll('\$HOME', homeDir());
            if (p.isAbsolute(value)) {
              base = value;
              break;
            }
          }
        }
      }
    } catch (_) {}
    base ??= p.join(homeDir(), 'Downloads');
  }
  if (p.basename(base) == 'HyperConnect') return base;
  return p.join(base, 'HyperConnect');
}

int currentUid() {
  final result = Process.runSync('id', ['-u']);
  if (result.exitCode == 0) {
    final parsed = int.tryParse((result.stdout as String).trim());
    if (parsed != null) return parsed;
  }
  return 0;
}

String defaultSocketPath() {
  final override = envOrNull('HYPERCONNECT_SOCKET');
  if (override != null) return override;
  if (Platform.isWindows) return '127.0.0.1:0';
  final runtime = envOrNull('XDG_RUNTIME_DIR');
  if (runtime != null) return p.join(runtime, 'hyperconnect-flutter.sock');
  return '/tmp/hyperconnect-flutter-${currentUid()}.sock';
}
