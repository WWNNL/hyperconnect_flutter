import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:hyperconnect_flutter/src/core/tlv.dart';
import 'package:hyperconnect_flutter/src/core/wire.dart';
import 'package:hyperconnect_flutter/src/transfer/file_protocol.dart';
import 'package:hyperconnect_flutter/src/transfer/file_store.dart';
import 'package:hyperconnect_flutter/src/transfer/file_stream.dart';
import 'package:hyperconnect_flutter/src/transfer/file_transport.dart';

void main() {
  group('file_transport', () {
    test('clipboard SDK frames match native synthetic encoder', () {
      expect(
        hexLower(sdkStream(7, 12, 'sample.heic', 'image/heic')),
        '0101ffff000000710002010000020000006700030000000000040000000700030001000000040000000101010002000000470000010000000000003d0004000000000008000000000000000c000500010000000a696d6167652f68656963000500020000000b73616d706c652e686569630005000300000000',
      );
      expect(
        hexLower(sdkEvent(7, 2)),
        '0101ffff0000002c000201000002000000220003000000000004000000070003000100000004000000020101000200000002ffff',
      );
      expect(
        hexLower(sdkData(7, 9, 'abc'.codeUnits)),
        '0101ffff0000003d00030100000300000033000300000000000400000007000400010000000800000000000000090003000200000004000000030005000300000003616263',
      );
      expect(
        hexLower(sdkData(7, 12, const [])),
        '0101ffff0000003a000301000003000000300003000000000004000000070004000100000008000000000000000c0003000200000004000000000005000300000000',
      );
      expect(sdkEventValue(tlvFrame(sdkEvent(7, 2))), (id: 7, event: 2));
      expect(() => sdkData(7, -1, []), throwsFormatException);
      expect(() => sdkData(7, 0, List.filled(16385, 0)), throwsFormatException);
      final bad = sdkEvent(7, 2)..[sdkEvent(7, 2).length - 1] = 0;
      expect(() => sdkEventValue(tlvFrame(bad)), throwsFormatException);
    });

    test('data offer requests one connection matching listener', () {
      final encoded = dataSocketOffer(12345, List.filled(16, 0x42));
      final sdk = tlvFrame(encoded);
      final fields = tlvNodes(sdk.value)!;
      final handshake = tlvFrame(fields[0].value);
      expect((handshake.kind, handshake.tag), (0x100, 1));
      final h = tlvNodes(handshake.value)!;
      expect((h[5].kind, h[5].tag), (1, 5));
      expect(h[5].value.toList(), [1]);
      expect(h[3].value, u32be(12345));
      expect(h[4].value, List.filled(16, 0x42));
    });

    test('stream offer and begin validation', () {
      Uint8List packet(List<int> name, int length) {
        var fields = tlv(3, 0, u32be(32));
        fields = Uint8List.fromList([
          ...fields,
          ...tlv(3, 1, u32be(7)),
          ...tlv(4, 2, i64be(length)),
          ...tlv(5, 3, 'application/octet-stream'.codeUnits),
          ...tlv(5, 4, name),
          ...tlv(5, 5, 'synthetic-file'.codeUnits),
        ]);
        return tlvUnion(3, 0x100, fields);
      }

      final input = packet('example.bin'.codeUnits, 100);
      final offer = streamOffer(input)!;
      expect((offer.id, offer.length, offer.name), (7, 100, 'example.bin'));
      final beginWrapped = tlvFrame(streamBegin(7));
      expect((beginWrapped.kind, beginWrapped.tag), (0x100, 1));
      final begin = tlvFrame(tlvNodes(beginWrapped.value)![0].value);
      final f = tlvNodes(begin.value)!;
      expect((begin.kind, begin.tag), (0x100, 4));
      expect(f[0].value.toList(), u32be(0));
      expect(f[1].value.toList(), u32be(7));
      expect(f[2].value.toList(), u32be(2));
      expect(
        () => streamOffer(packet('../unsafe'.codeUnits, 1)),
        throwsFormatException,
      );
      final unknown = streamOffer(packet('unknown'.codeUnits, -1))!;
      expect(unknown.length, isNull);
      expect(
        () => streamOffer(packet('large'.codeUnits, maxFileSize + 1)),
        throwsFormatException,
      );
    });

    test('express bytes assembler enforces chunk limits and interleaving', () {
      Uint8List pack(int id, List<int> data, int more) {
        final fields = <int>[
          ...tlv(3, 0, u32be(id)),
          ...tlv(5, 1, data),
          ...tlv(1, 2, [more]),
        ];
        return tlvUnion(2, 0x100, fields);
      }

      final a = BytesAssembler();
      expect(a.push(pack(7, 'first'.codeUnits, 1)), isNull);
      expect(
        () => a.push(pack(8, 'other'.codeUnits, 0)),
        throwsFormatException,
      );
      expect(
        String.fromCharCodes(a.push(pack(7, 'last'.codeUnits, 0))!),
        'firstlast',
      );
      expect(String.fromCharCodes(a.push(pack(8, 'new'.codeUnits, 0))!), 'new');
      expect(() => a.push(pack(9, 'bad'.codeUnits, 2)), throwsFormatException);
      expect(
        () => a.push(pack(9, List.filled(61441, 0), 1)),
        throwsFormatException,
      );
      final big = pack(9, List.filled(61440, 0), 1);
      for (var i = 0; i < 68; i++) {
        expect(a.push(big), isNull);
      }
      expect(() => a.push(big), throwsFormatException);
    });

    test('negotiation checks identity version and duplicate fields', () {
      final fields = <int>[
        ...tlv(3, 0, u32be(7)),
        ...tlv(3, 1, u32be(1)),
        ...tlv(3, 2, u32be(0xff00)),
      ];
      final client = tlvUnion(0, 0x100, fields);
      final response = tlvFrame(negotiationReply(client, 7)!);
      expect((response.kind, response.tag), (0x100, 4));
      final sf = tlvNodes(response.value)!;
      expect(sf[0].value, u32be(7));
      expect(sf[1].value, u32be(0xff00));
      expect(() => negotiationReply(client, 8), throwsFormatException);
      final badVer = List<int>.from(client);
      badVer[23] = 2;
      expect(() => negotiationReply(badVer, 7), throwsFormatException);
    });

    test('bulk seal/open authenticate and reject downgrades', () {
      final key = List.filled(32, 0x42);
      final packet = sealBulk(key, 'synthetic control'.codeUnits);
      expect(packet.sublist(0, 4), [0x81, 0x04, 0, 49]);
      expect(openBulk(key, packet), 'synthetic control'.codeUnits);
      expect(() => openBulk(List.filled(32, 0x43), packet), throwsA(anything));
      for (final index in [0, 1, 2, 3, 4, 16, packet.length - 1]) {
        final bad = Uint8List.fromList(packet)..[index] ^= 1;
        expect(() => openBulk(key, bad), throwsA(anything));
      }
      for (var end = 0; end < packet.length; end++) {
        expect(() => openBulk(key, packet.sublist(0, end)), throwsA(anything));
      }
      final v2 = <int>[
        0x82,
        0x58,
        (packet.length + 4) >> 8,
        (packet.length + 4) & 0xff,
        0,
        0,
        0,
        1,
        ...packet.sublist(4),
      ];
      expect(openBulk(key, v2), 'synthetic control'.codeUnits);
      v2[7] = 2;
      expect(() => openBulk(key, v2), throwsA(anything));
      final largest = List.filled(bulkMaxPacket - bulkOverhead, 0x5a);
      expect(openBulk(key, sealBulk(key, largest)), largest);
    });

    test('bulk datagram validation', () {
      final packet = <int>[
        0x78,
        0x56,
        0x34,
        0x12,
        81,
        0,
        32,
        0,
        ...List.filled(12, 0),
        3,
        0,
        0,
        0,
        ...'abc'.codeUnits,
      ];
      validateBulkDatagram(packet);
      for (var end = 0; end < packet.length; end++) {
        expect(
          () => validateBulkDatagram(packet.sublist(0, end)),
          throwsFormatException,
        );
      }
      final ack = packet.sublist(0, 24)..[4] = 82;
      ack.fillRange(20, 24, 0);
      validateBulkDatagram(ack);
      final bad = Uint8List.fromList(packet)..[4] = 85;
      expect(() => validateBulkDatagram(bad), throwsFormatException);
    });
  });

  group('file_protocol', () {
    Uint8List packet(String name, int size) {
      final file = <int>[
        ...wireMessage(1, name.codeUnits),
        ...wireInteger(2, size),
        ...wireMessage(3, 'synthetic-file'.codeUnits),
      ];
      final body = <int>[
        ...wireInteger(1, 7),
        ...wireMessage(3, 'synthetic-task'.codeUnits),
        ...wireMessage(5, file),
      ];
      return Uint8List.fromList([
        ...wireInteger(1, 1),
        ...wireMessage(2, body),
      ]);
    }

    test('manifest accept and completion roundtrip', () {
      final manifest = parseShareRequest(packet('example.txt', 7));
      expect(manifest.files.length, 1);
      expect(manifest.files[0].name, 'example.txt');
      expect(manifest.files[0].size, 7);
      final accepted = wireFields(shareAcceptResponse(manifest))!;
      expect((accepted[0] as WireInteger).value, 2);
      final body = wireFields((accepted[1] as WireBytes).value)!;
      expect((body[0] as WireInteger).value, 7);
      expect((body[1] as WireBytes).value, 'synthetic-task'.codeUnits);
      expect((body[2] as WireInteger).value, 0);
      final completed = wireFields(shareCompletion(manifest))!;
      expect((completed[0] as WireInteger).value, 8);
      final cbody = wireFields((completed[1] as WireBytes).value)!;
      expect(cbody.length, 1);
      expect((cbody[0] as WireInteger).value, 7);
    });

    test('rejects unsafe names and malformed requests', () {
      for (final name in ['../escape', '.', 'a\\b', 'a:b', 'a\u0000b']) {
        expect(() => parseShareRequest(packet(name, 1)), throwsFormatException);
      }
      expect(
        () => parseShareRequest(packet('large', 0x7fffffffffffffff)),
        throwsFormatException,
      );
      final input = packet('example.txt', 7);
      expect(
        () => parseShareRequest(
          Uint8List.fromList([...input, ...wireInteger(1, 1)]),
        ),
        throwsFormatException,
      );
      for (var end = 0; end < input.length; end++) {
        expect(
          () => parseShareRequest(input.sublist(0, end)),
          throwsFormatException,
        );
      }
    });
  });

  group('file_store', () {
    test('valid name rules', () {
      expect(validName('sample.txt'), isTrue);
      expect(validName('中文 文件.txt'), isTrue);
      for (final bad in [
        '',
        '.',
        '..',
        '../escape',
        '/absolute',
        'a/b',
        'a\\b',
        'C:drive',
        'nul\u0000name',
        'a' * 241,
      ]) {
        expect(validName(bad), isFalse, reason: bad);
      }
    });

    test('interrupted or corrupt files stay unpublished and existing files survive', () async {
      final root = await Directory.systemTemp.createTemp('hc-store-');
      try {
        final incomplete = await IncomingFile.create(
          root.path,
          'sample.txt',
          6,
        );
        await incomplete.write('abc'.codeUnits);
        expect(incomplete.received, 3);
        await expectLater(incomplete.commit(), throwsFormatException);
        await incomplete.abort();
        expect(root.listSync().length, 0);

        final corrupt = await IncomingFile.create(root.path, 'sample.txt', 3);
        await expectLater(
          corrupt.write('abcd'.codeUnits),
          throwsFormatException,
        );
        await corrupt.write('abc'.codeUnits);
        await expectLater(
          corrupt.commit(expectedSha256: List.filled(32, 0)),
          throwsFormatException,
        );
        await corrupt.abort();
        expect(root.listSync().length, 0);

        await File('${root.path}/sample.txt').writeAsString('existing');
        final ok = await IncomingFile.create(root.path, 'sample.txt', 3);
        await ok.write('a'.codeUnits);
        await ok.write('bc'.codeUnits);
        final saved = await ok.commit(
          expectedSha256: sha256Bytes('abc'.codeUnits),
        );
        expect(saved, '${root.path}/sample (1).txt');
        expect(await File(saved).readAsString(), 'abc');
        expect(
          await File('${root.path}/sample.txt').readAsString(),
          'existing',
        );
        expect(root.listSync().length, 2);
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('file_stream', () {
    test('seal/open roundtrip and tamper rejection', () {
      final key = List.filled(16, 0x42);
      final record = sealFileRecord(key, 7, 0, 'synthetic file'.codeUnits);
      final chunk = openFileRecord(key, record);
      expect(chunk.stream, 7);
      expect(chunk.offset, 0);
      expect(String.fromCharCodes(chunk.data), 'synthetic file');
      final end = openFileRecord(key, sealFileRecord(key, 7, 14, const []));
      expect(end.data, isEmpty);
      expect(end.offset, 14);
      expect(
        () => openFileRecord(List.filled(16, 0x43), record),
        throwsA(anything),
      );
      for (final index in [0, 6, 9, 10, 22, record.length - 1]) {
        final bad = Uint8List.fromList(record)..[index] ^= 1;
        expect(() => openFileRecord(key, bad), throwsA(anything));
      }
      for (var endIdx = 0; endIdx < record.length; endIdx++) {
        expect(
          () => openFileRecord(key, record.sublist(0, endIdx)),
          throwsA(anything),
        );
      }
    });

    test('receiver requires identity order and authenticated end before publication', () async {
      final dir = await Directory.systemTemp.createTemp('hc-fstream-');
      try {
        final receiver = await FileStreamReceiver.create(
          7,
          dir.path,
          'sample.bin',
          4,
        );
        await expectLater(
          receiver.push(FileStreamChunk(8, 0, Uint8List(0))),
          throwsA(anything),
        );
        await expectLater(
          receiver.push(
            FileStreamChunk(7, 1, Uint8List.fromList('data'.codeUnits)),
          ),
          throwsA(anything),
        );
        expect(
          await receiver.push(
            FileStreamChunk(7, 0, Uint8List.fromList('data'.codeUnits)),
          ),
          isFalse,
        );
        expect(File('${dir.path}/sample.bin').existsSync(), isFalse);
        expect(
          await receiver.push(FileStreamChunk(7, 4, Uint8List(0))),
          isTrue,
        );
        expect(await File('${dir.path}/sample.bin').readAsString(), 'data');
        await expectLater(
          receiver.push(FileStreamChunk(7, 4, Uint8List(0))),
          throwsA(anything),
        );

        final partial = await FileStreamReceiver.create(
          9,
          dir.path,
          'partial.bin',
          5,
        );
        await partial.push(
          FileStreamChunk(9, 0, Uint8List.fromList('x'.codeUnits)),
        );
        await expectLater(
          partial.push(FileStreamChunk(9, 1, Uint8List(0))),
          throwsA(anything),
        );
        expect(File('${dir.path}/partial.bin').existsSync(), isFalse);
        await partial.abort();
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}
