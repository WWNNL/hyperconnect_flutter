import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_manager.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_types.dart';
import 'package:hyperconnect_flutter/src/clipboard/message_center.dart';

void main() {
  group('message_center', () {
    test('text roundtrip and limits', () {
      for (final text in ['你好小米', 'x' * 127, 'y' * maxInlineClipboardText]) {
        final p = clipboardTextPayload(text, 7)!;
        final ev = parseClipboardEvent(p)!;
        expect(ev, isA<ClipboardTextEvent>());
        expect((ev as ClipboardTextEvent).text, text);
      }
      expect(clipboardTextPayload('', 1), isNull);
      expect(
        clipboardTextPayload('a' * (maxInlineClipboardText + 1), 1),
        isNull,
      );
    });

    test('decode rejects malformed topics', () {
      expect(decodeClipboardTopics(Uint8List(0)), isNull);
      expect(decodeClipboardTopics([0, 254, 0, 0]), isNull);
      expect(decodeClipboardTopics([0, 2, 0x10]), isNull);
      expect(decodeClipboardTopics([0, 2, 0x20, 0, 236, 0x80, 0x80]), isNull);
    });
  });

  group('clipboard_manager', () {
    test(
      'dedup, initial suppression, echo suppression and image encode',
      () async {
        final backend = MemoryClipboardBackend(text: 'initial');
        final manager = ClipboardManager(backend: backend);
        expect(await manager.readUpdate(lastCount: 0, initial: true), isNull);
        backend.setText('hello');
        final upd = await manager.readUpdate(lastCount: 0, initial: false);
        expect(upd!.content, isA<ClipboardText>());
        expect((upd.content as ClipboardText).text, 'hello');
        expect(
          await manager.readUpdate(lastCount: upd.seq, initial: false),
          isNull,
        );
        // Write from phone suppresses echo.
        await manager.writeText('from phone');
        expect(backend.writtenTexts, ['from phone']);
        expect(
          await manager.readUpdate(
            lastCount: manager.changeSeq,
            initial: false,
          ),
          isNull,
        );
        // 2x1 image RGBA -> PNG.
        backend.setImageRgba(
          2,
          1,
          Uint8List.fromList([255, 0, 0, 255, 0, 255, 0, 255]),
        );
        final img = await manager.readUpdate(
          lastCount: manager.changeSeq,
          initial: false,
        );
        expect(img!.content, isA<ClipboardImage>());
        final bytes = (img.content as ClipboardImage).bytes;
        expect(bytes.sublist(0, 8), [137, 80, 78, 71, 13, 10, 26, 10]);
        // Files take priority.
        final dir = await Directory.systemTemp.createTemp('hc-clip-');
        try {
          final f = File('${dir.path}/a.txt')..writeAsStringSync('x');
          backend.setFiles([f.path]);
          final files = await manager.readUpdate(
            lastCount: manager.changeSeq,
            initial: false,
          );
          expect(files!.content, isA<ClipboardFiles>());
          expect((files.content as ClipboardFiles).paths, [f.path]);
        } finally {
          await dir.delete(recursive: true);
        }
      },
    );

    test('remote file write sets clipboard and suppresses echo', () async {
      final backend = MemoryClipboardBackend();
      final manager = ClipboardManager(backend: backend);
      expect(await manager.readUpdate(lastCount: 0, initial: true), isNull);
      final seq = await manager.writeRemoteFiles(['/tmp/a.txt', '/tmp/b.txt']);
      expect(backend.files, ['/tmp/a.txt', '/tmp/b.txt']);
      expect(backend.writtenFileLists, [
        ['/tmp/a.txt', '/tmp/b.txt'],
      ]);
      expect(await manager.readUpdate(lastCount: seq, initial: false), isNull);
    });

    test('parse file uri list skips junk and percent-decodes', () async {
      final dir = await Directory.systemTemp.createTemp('hc-uri-');
      try {
        final tmp = File('${dir.path}/hello 中文.txt')..writeAsStringSync('ok');
        final uri = 'copy\nfile://${tmp.path}\n# comment\nhttp://ignore.me/a\n';
        expect(parseFileUriList(uri), [tmp.path]);
        expect(
          percentDecodeStrict('/tmp/hello%20%E4%B8%AD%E6%96%87'),
          '/tmp/hello 中文',
        );
        expect(percentDecodeStrict('/tmp/%zz'), isNull);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}
