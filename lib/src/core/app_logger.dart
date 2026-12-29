import 'dart:io';

import 'package:path/path.dart' as p;

import 'paths.dart';

enum AppLogLevel { trace, debug, info, warn, error }

/// Lightweight file logger with crash recording and runtime-adjustable levels.
///
/// Logs are written under `<working directory>/logs` when writable, otherwise
/// under `<data directory>/logs`. Set `HYPERCONNECT_LOG_DIR` to override the
/// directory and `HYPERCONNECT_LOG_LEVEL` for the initial level.
class AppLogger {
  static final AppLogger instance = AppLogger._();

  AppLogger._();

  static const int _maxAppLogBytes = 4 * 1024 * 1024;
  static const int _maxCrashLogBytes = 8 * 1024 * 1024;

  String? _logDir;
  RandomAccessFile? _raf;
  AppLogLevel _level = AppLogLevel.info;
  bool _mirrorToStderr = true;
  bool _inCrash = false;

  String? get logDir => _logDir;

  bool get isInitialized => _raf != null;

  AppLogLevel get level => _level;

  String get levelName => _level.name.toUpperCase();

  static AppLogLevel? parseLevel(String? raw) {
    if (raw == null) return null;
    switch (raw.trim().toLowerCase()) {
      case 'trace':
        return AppLogLevel.trace;
      case 'debug':
        return AppLogLevel.debug;
      case 'info':
        return AppLogLevel.info;
      case 'warn':
      case 'warning':
        return AppLogLevel.warn;
      case 'error':
        return AppLogLevel.error;
      default:
        return null;
    }
  }

  void setLevel(AppLogLevel level) {
    if (_level == level) return;
    _level = level;
    info('log level set to ${level.name.toUpperCase()}');
  }

  Future<void> init({
    String? logDir,
    String? fallbackDir,
    bool mirrorToStderr = true,
    AppLogLevel? level,
  }) async {
    await close();
    final dir = _resolveLogDir(logDir, fallbackDir);
    if (dir == null) return;
    _level =
        level ??
        parseLevel(Platform.environment['HYPERCONNECT_LOG_LEVEL']) ??
        AppLogLevel.info;
    try {
      await Directory(dir).create(recursive: true);
      _rotateIfNeeded(p.join(dir, 'hyperconnect.log'), _maxAppLogBytes);
      _rotateIfNeeded(p.join(dir, 'crash.log'), _maxCrashLogBytes);
      _logDir = dir;
      _mirrorToStderr = mirrorToStderr;
      _raf = await File(p.join(dir, 'hyperconnect.log'))
          .open(mode: FileMode.append);
      info(
        '===== logger started (${Platform.operatingSystem} '
        '${Platform.version.split(' ').first}, level=$levelName) =====',
      );
    } catch (_) {
      _raf = null;
      _logDir = null;
    }
  }

  static String? _resolveLogDir(String? override, String? fallbackDir) {
    if (override != null && override.trim().isNotEmpty) return override;
    final env = Platform.environment['HYPERCONNECT_LOG_DIR'];
    if (env != null && env.trim().isNotEmpty) return env;
    final cwdLogs = p.join(Directory.current.path, 'logs');
    try {
      Directory(cwdLogs).createSync(recursive: true);
      final probe = File(p.join(cwdLogs, '.write-test'));
      probe.writeAsStringSync('');
      probe.deleteSync();
      return cwdLogs;
    } catch (_) {}
    if (fallbackDir != null && fallbackDir.trim().isNotEmpty) {
      return fallbackDir;
    }
    return p.join(defaultDataDir(), 'logs');
  }

  static void _rotateIfNeeded(String path, int maxBytes) {
    try {
      final file = File(path);
      if (!file.existsSync() || file.lengthSync() <= maxBytes) return;
      final old = File('$path.1');
      if (old.existsSync()) old.deleteSync();
      file.renameSync(old.path);
    } catch (_) {}
  }

  void trace(String message) => _write(AppLogLevel.trace, message);

  void debug(String message) => _write(AppLogLevel.debug, message);

  void info(String message) => _write(AppLogLevel.info, message);

  void warn(String message) => _write(AppLogLevel.warn, message);

  void error(String message) => _write(AppLogLevel.error, message);

  void _write(AppLogLevel level, String message) {
    if (level.index < _level.index) return;
    final timestamp = DateTime.now().toIso8601String();
    if (_mirrorToStderr) {
      try {
        stderr.writeln(message);
      } catch (_) {}
    }
    final raf = _raf;
    if (raf == null) return;
    try {
      raf.writeStringSync(
        '$timestamp [${level.name.toUpperCase()}] $message\n',
      );
      raf.flushSync();
    } catch (_) {}
  }

  /// Records an uncaught exception / crash with its stack trace.
  void crash(String context, Object error, [StackTrace? stack]) {
    final timestamp = DateTime.now().toIso8601String();
    final buffer = StringBuffer()
      ..writeln('===== CRASH $timestamp =====')
      ..writeln('context: $context')
      ..writeln('platform: ${Platform.operatingSystem} ${Platform.version}')
      ..writeln('error: $error');
    if (stack != null) {
      buffer
        ..writeln('stack:')
        ..writeln(stack.toString().trimRight());
    }
    buffer.writeln();
    final entry = buffer.toString();
    if (_mirrorToStderr) {
      try {
        stderr.write(entry);
      } catch (_) {}
    }
    final dir = _logDir;
    if (dir == null) return;
    if (_inCrash) return;
    _inCrash = true;
    try {
      File(p.join(dir, 'crash.log'))
          .writeAsStringSync(entry, mode: FileMode.append, flush: true);
    } catch (_) {}
    try {
      final raf = _raf;
      if (raf != null) {
        raf.writeStringSync('$timestamp [CRASH] $context: $error\n');
        raf.flushSync();
      }
    } catch (_) {}
    _inCrash = false;
  }

  Future<void> close() async {
    final raf = _raf;
    _raf = null;
    if (raf != null) {
      try {
        raf.flushSync();
      } catch (_) {}
      try {
        raf.closeSync();
      } catch (_) {}
    }
  }
}

/// Mirrors a log line to stderr (when available) and the log file.
void logLine(String message) => AppLogger.instance.info(message);

void logDebug(String message) => AppLogger.instance.debug(message);

void logWarn(String message) => AppLogger.instance.warn(message);

void logError(String message) => AppLogger.instance.error(message);
