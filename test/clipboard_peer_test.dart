import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/core/http_client.dart';
import 'package:hyperconnect_flutter/src/pairing/adb.dart';
import 'package:hyperconnect_flutter/src/runtime.dart';
import 'support/fakes.dart';

Future<AppRuntime> makeRuntime(String dir, MemoryClipboardBackend backend) async {
  await Directory(dir).create(recursive: true);
  await File('$dir/lv2-cert.pem').writeAsString('shared-account-cert-for-test');
  final rt = AppRuntime(
    dataDir: dir,
    receiveDir: '$dir/recv',
    socketPath: '$dir/rpc.sock',
    http: MockHttpTransport([]),
    adbService: AdbService(runner: FakeAdbRunner()),
    clipboardBackend: backend,
    mdnsBrowser: fakeMdnsBrowser(),
  );
  await rt.start(enableRpc: false);
  return rt;
}

Future<void> waitFor(bool Function() cond, {Duration timeout = const Duration(seconds: 4)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  test('two runtimes synchronize clipboard text over LAN peers', () async {
    final root = await Directory.systemTemp.createTemp('hc-peer-');
    final backendA = MemoryClipboardBackend();
    final backendB = MemoryClipboardBackend();
    AppRuntime? a;
    AppRuntime? b;
    try {
      a = await makeRuntime('${root.path}/a', backendA);
      b = await makeRuntime('${root.path}/b', backendB);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      const markerA = 'from-pc-a-12345';
      backendA.setText(markerA);
      await waitFor(() => backendB.text == markerA);
      expect(backendB.text, markerA);

      const markerB = 'from-pc-b-67890';
      backendB.setText(markerB);
      await waitFor(() => backendA.text == markerB);
      expect(backendA.text, markerB);
    } finally {
      await a?.stop();
      await b?.stop();
      await root.delete(recursive: true);
    }
  });
}
