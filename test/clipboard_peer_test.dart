import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/core/http_client.dart';
import 'package:hyperconnect_flutter/src/runtime.dart';

import 'support/fakes.dart';

Future<AppRuntime> makeRuntime(
  String dir,
  MemoryClipboardBackend backend,
) async {
  await Directory(dir).create(recursive: true);
  await File('$dir/lv2-cert.pem').writeAsString('shared-account-cert-for-test');
  final rt = AppRuntime(
    dataDir: dir,
    receiveDir: '$dir/recv',
    socketPath: '$dir/rpc.sock',
    http: MockHttpTransport([]),
    clipboardBackend: backend,
    mdnsBrowser: fakeMdnsBrowser(),
  );
  await rt.start(enableRpc: false);
  return rt;
}

Future<void> waitFor(
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 4),
}) async {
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
      expect(a.lanPeerList, isNotEmpty);
      expect(a.lanPeerList.first['address'], isNotEmpty);
      expect(a.lanPeerList.first['platform'], 'linux');

      const markerB = 'from-pc-b-67890';
      backendB.setText(markerB);
      await waitFor(() => backendA.text == markerB);
      expect(backendA.text, markerB);

      // Image file formats: jpg / svg / gif copied as files on A.
      final samples = <String, Uint8List>{
        'photo.jpg': Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]),
        'vector.svg': Uint8List.fromList(
          '<svg xmlns="http://www.w3.org/2000/svg"/>'.codeUnits,
        ),
        'anim.gif': Uint8List.fromList('GIF89a-test'.codeUnits),
      };
      for (final entry in samples.entries) {
        final file = File('${root.path}/${entry.key}');
        await file.writeAsBytes(entry.value);
        backendA.setFiles([file.path]);
        await waitFor(
          () => backendB.writtenImages.any((w) => w.fileName == entry.key),
        );
        final got = backendB.writtenImages.firstWhere(
          (w) => w.fileName == entry.key,
        );
        expect(got.bytes, entry.value);
        expect(
          got.mime,
          entry.key.endsWith('.jpg')
              ? 'image/jpeg'
              : entry.key.endsWith('.svg')
              ? 'image/svg+xml'
              : 'image/gif',
        );
      }
    } finally {
      await a?.stop();
      await b?.stop();
      await root.delete(recursive: true);
    }
  });
}
