import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Persist and apply the macOS Dock visibility preference.
class MacDockPreference {
  static const MethodChannel _channel = MethodChannel(
    'hyperconnect_flutter/macos',
  );

  final String dataDir;
  MacDockPreference(this.dataDir);

  String get _path => p.join(dataDir, 'dock-visible.txt');

  Future<bool> load() async {
    try {
      final file = File(_path);
      if (!await file.exists()) return true;
      return (await file.readAsString()).trim() != '0';
    } catch (_) {
      return true;
    }
  }

  Future<void> save(bool visible) async {
    final file = File(_path);
    await file.parent.create(recursive: true);
    await file.writeAsString(visible ? '1' : '0');
  }

  Future<void> apply(bool visible) async {
    if (!Platform.isMacOS) return;
    try {
      await _channel.invokeMethod('setDockVisible', {'visible': visible});
    } catch (_) {}
  }

  Future<void> setVisible(bool visible) async {
    await save(visible);
    await apply(visible);
  }
}
