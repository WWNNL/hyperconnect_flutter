import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/app_logger.dart';

void main() {
  test('writes app logs and crash stack traces to the log directory', () async {
    final dir = await Directory.systemTemp.createTemp('hc-logs-');
    try {
      await AppLogger.instance.init(logDir: dir.path, mirrorToStderr: false);
      logLine('[hyperconnect] hello log');
      AppLogger.instance.crash(
        'test-context',
        StateError('boom'),
        StackTrace.current,
      );
      await AppLogger.instance.close();

      final appLog = await File('${dir.path}/hyperconnect.log').readAsString();
      expect(appLog, contains('[hyperconnect] hello log'));
      expect(appLog, contains('[CRASH] test-context: Bad state: boom'));

      final crashLog = await File('${dir.path}/crash.log').readAsString();
      expect(crashLog, contains('context: test-context'));
      expect(crashLog, contains('Bad state: boom'));
      expect(crashLog, contains('stack:'));
    } finally {
      await AppLogger.instance.close();
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  test('filters log output by runtime log level', () async {
    final dir = await Directory.systemTemp.createTemp('hc-logs-level-');
    try {
      await AppLogger.instance.init(
        logDir: dir.path,
        mirrorToStderr: false,
        level: AppLogLevel.info,
      );
      AppLogger.instance.setLevel(AppLogLevel.warn);
      logLine('[hyperconnect] info hidden');
      logDebug('[hyperconnect] debug hidden');
      logWarn('[hyperconnect] warn visible');
      await AppLogger.instance.close();
      final appLog = await File('${dir.path}/hyperconnect.log').readAsString();
      expect(appLog, contains('[hyperconnect] warn visible'));
      expect(appLog, isNot(contains('info hidden')));
      expect(appLog, isNot(contains('debug hidden')));
      expect(AppLogger.parseLevel('debug'), AppLogLevel.debug);
      expect(AppLogger.parseLevel('Warning'), AppLogLevel.warn);
      expect(AppLogger.parseLevel('bogus'), isNull);
    } finally {
      await AppLogger.instance.close();
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  test('rotates oversized logs before opening a new session', () async {
    final dir = await Directory.systemTemp.createTemp('hc-logs-rot-');
    try {
      final log = File('${dir.path}/hyperconnect.log');
      await log.writeAsBytes(List<int>.filled(4 * 1024 * 1024 + 10, 65));
      await AppLogger.instance.init(logDir: dir.path, mirrorToStderr: false);
      await AppLogger.instance.close();
      expect(await File('${dir.path}/hyperconnect.log.1').exists(), isTrue);
      final fresh = await log.readAsString();
      expect(fresh, contains('logger started'));
    } finally {
      await AppLogger.instance.close();
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });
}
