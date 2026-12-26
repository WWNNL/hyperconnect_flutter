import 'dart:async';
import 'dart:io';

import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/clipboard/macos_clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/clipboard/windows_clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/core/paths.dart';
import 'package:hyperconnect_flutter/src/core/app_logger.dart';
import 'package:hyperconnect_flutter/src/runtime.dart';

Future<void> main(List<String> args) async {
  String? socketPath;
  String? dataDir;
  String? receiveDir;
  String? userId;
  String? passToken;
  String? cUserId;
  String? nickName;
  String? mitalkId;
  var clipboardEnabled = true;

  for (var i = 0; i < args.length; i++) {
    String? next() => i + 1 < args.length ? args[++i] : null;
    String? valueFor(String prefix) => args[i].startsWith('$prefix=')
        ? args[i].substring(prefix.length + 1)
        : null;
    switch (args[i]) {
      case '--socket':
        socketPath = next();
      case '--data-dir':
        dataDir = next();
      case '--receive-dir':
        receiveDir = next();
      case '--userId':
        userId = next();
      case '--passToken':
        passToken = next();
      case '--cUserId':
        cUserId = next();
      case '--nickName':
        nickName = next();
      case '--mitalkId':
        mitalkId = next();
      case '--no-clipboard':
        clipboardEnabled = false;
      default:
        socketPath = valueFor('--socket') ?? socketPath;
        dataDir = valueFor('--data-dir') ?? dataDir;
        receiveDir = valueFor('--receive-dir') ?? receiveDir;
        userId = valueFor('--userId') ?? userId;
        passToken = valueFor('--passToken') ?? passToken;
        cUserId = valueFor('--cUserId') ?? cUserId;
        nickName = valueFor('--nickName') ?? nickName;
        mitalkId = valueFor('--mitalkId') ?? mitalkId;
    }
  }

  userId ??= envOrNull('HYPERCONNECT_USER_ID');
  passToken ??= envOrNull('HYPERCONNECT_PASS_TOKEN');
  cUserId ??= envOrNull('HYPERCONNECT_CUSER_ID');
  final runtime = AppRuntime(
    dataDir: dataDir,
    receiveDir: receiveDir,
    socketPath: socketPath,
    clipboardBackend: Platform.isMacOS
        ? MacClipboardBackend()
        : Platform.isWindows
        ? WindowsClipboardBackend()
        : ProcessClipboardBackend(),
    clipboardEnabled: clipboardEnabled,
    initialMitalkId: mitalkId,
  );
  await AppLogger.instance.init(
    fallbackDir: '${runtime.dataDir}${Platform.pathSeparator}logs',
  );
  try {
    await runtime.start();
  } catch (e, stack) {
    AppLogger.instance.crash('daemon', e, stack);
    rethrow;
  }
  stdout.writeln('[hyperconnect] RPC socket: ${runtime.socketPath}');
  stdout.writeln('[hyperconnect] data dir: ${runtime.dataDir}');
  stdout.writeln('[hyperconnect] receive dir: ${runtime.receiveDir}');
  logLine(
    '[hyperconnect] daemon started, log dir: ${AppLogger.instance.logDir}',
  );
  if (userId != null && passToken != null) {
    await runtime.account.syncAccount(
      loggedIn: true,
      userId: userId,
      cUserId: cUserId,
      passToken: passToken,
      nickName: nickName,
    );
    stdout.writeln(
      '[hyperconnect] account: certsReady=${runtime.account.certsReady} '
      'error=${runtime.account.certsError}',
    );
  } else {
    stdout.writeln(
      '[hyperconnect] no credentials supplied; call account.sync over RPC',
    );
  }

  final done = Completer<void>();
  ProcessSignal.sigint.watch().listen((_) {
    if (!done.isCompleted) done.complete();
  });
  if (!Platform.isWindows) {
    ProcessSignal.sigterm.watch().listen((_) {
      if (!done.isCompleted) done.complete();
    });
  }
  await done.future;
  await runtime.stop();
  exit(0);
}
