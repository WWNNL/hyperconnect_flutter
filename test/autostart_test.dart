import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/autostart.dart';

void main() {
  test('linux autostart creates and removes XDG desktop entry', () async {
    final dir = await Directory.systemTemp.createTemp('hc-autostart-');
    try {
      final service = AutostartService(
        executablePath: '/opt/My App/hyperconnect_flutter',
        homeDir: dir.path,
        configHome: '${dir.path}/config',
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

      await service.setEnabled(false);
      expect(await service.isEnabled(), isFalse);
      expect(await file.exists(), isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  }, skip: !Platform.isLinux);
}
