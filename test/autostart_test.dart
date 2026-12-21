import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/autostart.dart';
import 'package:hyperconnect_flutter/src/core/macos_dock.dart';

void main() {
  test('linux autostart creates and removes XDG desktop entry', () async {
    final dir = await Directory.systemTemp.createTemp('hc-autostart-');
    try {
      final service = AutostartService(
        executablePath: '/opt/My App/hyperconnect_flutter',
        homeDir: dir.path,
        configHome: '${dir.path}/config',
        dataDir: dir.path,
      );
      expect(service.isSupported, isTrue);
      expect(await service.isEnabled(), isFalse);

      await service.setEnabled(true);
      expect(await service.isEnabled(), isTrue);
      final file = File(
        '${dir.path}/config/autostart/hyperconnect-flutter.desktop',
      );
      expect(await file.exists(), isTrue);
      final contents = await file.readAsString();
      expect(contents, contains('[Desktop Entry]'));
      expect(contents, contains('Exec="/opt/My App/hyperconnect_flutter"'));
      expect(contents, contains('X-GNOME-Autostart-enabled=true'));

      await file.writeAsString('${contents}Hidden=true\n');
      expect(await service.isEnabled(), isFalse);

      await service.setEnabled(true);
      expect(await service.isEnabled(), isTrue);

      expect(await service.isStartHidden(), isFalse);
      await service.setStartHidden(true);
      expect(await service.isStartHidden(), isTrue);
      final hiddenContents = await file.readAsString();
      expect(hiddenContents, contains('HYPERCONNECT_START_HIDDEN=1'));
      expect(
        hiddenContents,
        contains(
          'Exec=/usr/bin/env HYPERCONNECT_START_HIDDEN=1 '
          '"/opt/My App/hyperconnect_flutter" --hidden',
        ),
      );
      await service.setStartHidden(false);
      expect(await service.isStartHidden(), isFalse);
      expect(await file.readAsString(), isNot(contains('--hidden')));

      await service.setEnabled(false);
      expect(await service.isEnabled(), isFalse);
      expect(await file.exists(), isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  }, skip: !Platform.isLinux);

  test('mac dock preference persists visibility', () async {
    final dir = await Directory.systemTemp.createTemp('hc-dock-');
    try {
      final pref = MacDockPreference(dir.path);
      expect(await pref.load(), isTrue);
      await pref.setVisible(false);
      expect(await pref.load(), isFalse);
      expect(await File('${dir.path}/dock-visible.txt').readAsString(), '0');
      await pref.setVisible(true);
      expect(await pref.load(), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
