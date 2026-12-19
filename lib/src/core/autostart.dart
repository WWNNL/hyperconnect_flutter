import 'dart:io';

import 'package:path/path.dart' as p;

/// Manage launching HyperConnect automatically when the user logs in.
class AutostartService {
  final String executablePath;
  final String? _homeOverride;
  final String? _configHomeOverride;

  AutostartService({
    String? executablePath,
    String? homeDir,
    String? configHome,
  }) : executablePath = executablePath ?? Platform.resolvedExecutable,
       _homeOverride = homeDir,
       _configHomeOverride = configHome;

  static const String _windowsRunKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String _windowsValueName = 'HyperConnect';
  static const String _macLabel = 'com.hyperconnect.flutter.autostart';

  String get _home => _homeOverride ?? Platform.environment['HOME'] ?? '';

  bool get isSupported =>
      Platform.isLinux || Platform.isMacOS || Platform.isWindows;

  String get _linuxDesktopPath {
    final xdg = _configHomeOverride ?? Platform.environment['XDG_CONFIG_HOME'];
    final base = (xdg != null && xdg.isNotEmpty)
        ? xdg
        : p.join(_home, '.config');
    return p.join(base, 'autostart', 'hyperconnect-flutter.desktop');
  }

  String get _macPlistPath =>
      p.join(_home, 'Library', 'LaunchAgents', '$_macLabel.plist');

  static String _escapeDesktopExec(String value) {
    return value
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll('`', r'\`')
        .replaceAll(r'$', r'\$');
  }

  static String _xmlEscape(String value) {
    return value
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  String _linuxDesktopContents() {
    final exec = _escapeDesktopExec(executablePath);
    return '[Desktop Entry]\n'
        'Type=Application\n'
        'Name=HyperConnect\n'
        'Comment=HyperConnect desktop client\n'
        'Exec="$exec"\n'
        'Icon=hyperconnect-flutter\n'
        'Terminal=false\n'
        'X-GNOME-Autostart-enabled=true\n';
  }

  String _macPlistContents() {
    final exe = _xmlEscape(executablePath);
    return '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0">\n'
        '<dict>\n'
        '  <key>Label</key>\n'
        '  <string>$_macLabel</string>\n'
        '  <key>ProgramArguments</key>\n'
        '  <array>\n'
        '    <string>$exe</string>\n'
        '  </array>\n'
        '  <key>RunAtLoad</key>\n'
        '  <true/>\n'
        '  <key>KeepAlive</key>\n'
        '  <false/>\n'
        '  <key>ProcessType</key>\n'
        '  <string>Interactive</string>\n'
        '  <key>LimitLoadToSessionType</key>\n'
        '  <string>Aqua</string>\n'
        '</dict>\n'
        '</plist>\n';
  }

  Future<bool> isEnabled() async {
    if (!isSupported) return false;
    try {
      if (Platform.isLinux) {
        final file = File(_linuxDesktopPath);
        if (!await file.exists()) return false;
        final contents = await file.readAsString();
        return !RegExp(
          r'^\s*Hidden\s*=\s*true',
          multiLine: true,
          caseSensitive: false,
        ).hasMatch(contents);
      }
      if (Platform.isMacOS) {
        return File(_macPlistPath).exists();
      }
      if (Platform.isWindows) {
        final result = await Process.run('reg', [
          'query',
          _windowsRunKey,
          '/v',
          _windowsValueName,
        ]);
        return result.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  Future<void> setEnabled(bool enabled) async {
    if (!isSupported) {
      throw UnsupportedError('autostart is not supported on this platform');
    }
    if (Platform.isLinux) {
      final file = File(_linuxDesktopPath);
      if (enabled) {
        await file.parent.create(recursive: true);
        await file.writeAsString(_linuxDesktopContents());
      } else if (await file.exists()) {
        await file.delete();
      }
      return;
    }
    if (Platform.isMacOS) {
      final file = File(_macPlistPath);
      if (enabled) {
        await file.parent.create(recursive: true);
        await file.writeAsString(_macPlistContents());
      } else if (await file.exists()) {
        await file.delete();
      }
      return;
    }
    if (Platform.isWindows) {
      final result = enabled
          ? await Process.run('reg', [
              'add',
              _windowsRunKey,
              '/v',
              _windowsValueName,
              '/t',
              'REG_SZ',
              '/d',
              '"$executablePath"',
              '/f',
            ])
          : await Process.run('reg', [
              'delete',
              _windowsRunKey,
              '/v',
              _windowsValueName,
              '/f',
            ]);
      // Deleting a missing value is fine (already disabled).
      if (result.exitCode != 0 && enabled) {
        throw StateError('Failed to update startup registry: ${result.stderr}');
      }
    }
  }
}
