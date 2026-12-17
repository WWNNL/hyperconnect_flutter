import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_files.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_manager.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_types.dart';
import 'package:hyperconnect_flutter/src/clipboard/message_center.dart';
import 'package:hyperconnect_flutter/src/core/wire.dart';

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

    test('file announcement never becomes text', () {
      final p = clipboardFilePayload('clip.png', 3, [157])!;
      final ev = parseClipboardEvent(p)!;
      expect(ev, isA<ClipboardUnsupportedEvent>());
      expect(clipboardFilePayload('', 3, [157]), isNull);
      expect(clipboardFilePayload('a' * 241, 3, [157]), isNull);
      expect(clipboardFilePayload('ok', 3, []), isNull);
    });

    test('decode rejects malformed topics', () {
      expect(decodeClipboardTopics(Uint8List(0)), isNull);
      expect(decodeClipboardTopics([0, 254, 0, 0]), isNull);
      expect(decodeClipboardTopics([0, 2, 0x10]), isNull);
      expect(decodeClipboardTopics([0, 2, 0x20, 0, 236, 0x80, 0x80]), isNull);
    });
  });

  group('clipboard_files', () {
    test('image snapshot serves exact bytes in chunks', () async {
      final bytes = Uint8List.fromList(List.generate(40000, (i) => i % 251));
      final offer = await ClipboardOffer.fromContent(
        ClipboardImage('Clipboard.png', bytes),
        9,
      );
      expect(offer.sequence, 9);
      expect(offer.files[0].mime, 'image/png');
      expect(offer.files[0].code, 157);
      expect(offer.files[0].name, startsWith('Clipboard-'));
      final received = <int>[];
      while (received.length < bytes.length) {
        final part = await offer.files[0].read(received.length);
        expect(part.length, lessThanOrEqualTo(16384));
        received.addAll(part);
      }
      expect(received, bytes);
      await offer.close();
    });

    test('metadata and file request replies match protocol shape', () async {
      final bytes = Uint8List.fromList(List.generate(100, (i) => i));
      final offer = await ClipboardOffer.fromContent(
        ClipboardImage('Clipboard.png', bytes),
        5,
      );
      // Metadata request: kind 1, body field 3 {1: seq}
      final metaReq = Uint8List.fromList([
        ...wireInteger(1, 1),
        ...wireMessage(3, wireInteger(1, 5)),
      ]);
      final metaReply = await offer.reply(metaReq);
      expect(metaReply.fileIndex, isNull);
      final root = wireFields(metaReply.message)!;
      expect((root[0] as WireInteger).value, 3);
      final inner = wireFields((root[1] as WireBytes).value)!;
      expect((inner[0] as WireInteger).value, 5);
      final entry = wireFields((inner[1] as WireBytes).value)!;
      final info = wireFields((entry[1] as WireBytes).value)!;
      expect(
        String.fromCharCodes((info[0] as WireBytes).value),
        offer.files[0].name,
      );
      expect((info[1] as WireInteger).value, 100);

      // File request: kind 4, body field 6 {1: seq, 2: index}
      final fileReq = Uint8List.fromList([
        ...wireInteger(1, 4),
        ...wireMessage(
          6,
          Uint8List.fromList([...wireInteger(1, 5), ...wireInteger(2, 0)]),
        ),
      ]);
      final fileReply = await offer.reply(fileReq);
      expect(fileReply.fileIndex, 0);
      final froot = wireFields(fileReply.message)!;
      expect((froot[0] as WireInteger).value, 5);
      final finner = wireFields((froot[1] as WireBytes).value)!;
      expect((finner[0] as WireInteger).value, 5);
      expect((finner[1] as WireInteger).value, 0);

      // Wrong sequence rejected.
      final stale = Uint8List.fromList([
        ...wireInteger(1, 1),
        ...wireMessage(3, wireInteger(1, 4)),
      ]);
      await expectLater(offer.reply(stale), throwsFormatException);
      await offer.close();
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
