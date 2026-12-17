import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:hyperconnect_flutter/src/core/der.dart';
import 'package:hyperconnect_flutter/src/core/private_store.dart';
import 'package:hyperconnect_flutter/src/core/tlv.dart';
import 'package:hyperconnect_flutter/src/core/wire.dart';

void main() {
  group('wire codec', () {
    test('roundtrip integer and message fields', () {
      final encoded = Uint8List.fromList([
        ...wireInteger(1, 4),
        ...wireMessage(8, wireMessage(1, [1, 2, 3])),
      ]);
      final fields = wireFields(encoded)!;
      expect(fields.length, 2);
      expect(fields[0], const WireInteger(1, 4));
      expect(
        wireBytesField(encoded, 8),
        Uint8List.fromList(wireMessage(1, [1, 2, 3])),
      );
      expect(wireIntegerField(encoded, 1), 4);
    });

    test('rejects overflow and truncation', () {
      expect(
        wireFields([8, 255, 255, 255, 255, 255, 255, 255, 255, 255, 2]),
        isNull,
      );
      expect(wireFields([0]), isNull);
      expect(
        wireFields([10, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1]),
        isNull,
      );
      expect(wireFields([10, 3, 1]), isNull);
    });
  });

  group('tlv codec', () {
    test('frame and union roundtrip', () {
      final inner = Uint8List.fromList([
        ...tlv(3, 0, u32be(7)),
        ...tlv(5, 1, [1, 2, 3]),
      ]);
      final encoded = tlvUnion(0, 0x100, inner);
      final branch = tlvFrame(encoded);
      expect(branch.kind, 0x100);
      expect(branch.tag, 0);
      expect(tlvNodes(branch.value)!.length, 2);
    });

    test('truncated or ambiguous frames are rejected', () {
      final bytes = tlvUnion(
        0,
        0x100,
        Uint8List.fromList([
          ...tlv(3, 0, u32be(1)),
          ...tlv(5, 1, [0x41]),
        ]),
      );
      final branch = tlvFrame(bytes);
      expect(branch.kind, 0x100);
      expect(branch.tag, 0);
      expect(tlvNodes(branch.value)![0].value, u32be(1));
      expect(
        () => tlvFrame(bytes.sublist(0, bytes.length - 1)),
        throwsFormatException,
      );
    });

    test('kind widths enforced', () {
      expect(tlvNodes([0, 3, 0, 0, 0, 0, 0, 1, 0]), isNull);
      expect(tlvNodes([0, 5, 0, 0, 255, 255, 255, 255]), isNull);
      expect(tlvNodes(Uint8List(65536)), isNull);
    });
  });

  group('crypto and DER', () {
    test('aes-256-gcm roundtrip and tamper rejection', () {
      final key = Uint8List.fromList(List.filled(32, 0x42));
      final iv = Uint8List.fromList(List.filled(12, 0x24));
      final sealed = aesGcmEncrypt(key, iv, [1, 2, 3, 4]);
      expect(sealed.length, 4 + 16);
      expect(aesGcmDecrypt(key, iv, sealed), [1, 2, 3, 4]);
      final bad = Uint8List.fromList(sealed)..[0] ^= 1;
      expect(() => aesGcmDecrypt(key, iv, bad), throwsA(anything));
    });

    test('aes-128-gcm matches NIST vectors', () {
      final key = Uint8List(16);
      final iv = Uint8List(12);
      expect(
        hexLower(aesGcmEncrypt(key, iv, const [])),
        '58e2fccefa7e3061367f1d57a4e7455a',
      );
      final plain = Uint8List(16);
      final sealed = aesGcmEncrypt(key, iv, plain);
      expect(
        hexLower(sealed),
        '0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf',
      );
      expect(aesGcmDecrypt(key, iv, sealed), plain);
      final badTag = Uint8List.fromList(sealed)..[sealed.length - 1] ^= 1;
      expect(() => aesGcmDecrypt(key, iv, badTag), throwsA(anything));
    });

    test('ecdh shared secret is symmetric and 32 bytes', () {
      final a = generateP256KeyPair();
      final b = generateP256KeyPair();
      final sa = ecdhSharedSecret(bytesToBigInt(a.privateKey), b.publicPoint);
      final sb = ecdhSharedSecret(bytesToBigInt(b.privateKey), a.publicPoint);
      expect(sa.length, 32);
      expect(sa, sb);
    });

    test('ecdsa sign verify and DER signature', () {
      final kp = generateP256KeyPair();
      final d = bytesToBigInt(kp.privateKey);
      final message = Uint8List.fromList('hello'.codeUnits);
      final sig = ecdsaSign(d, message);
      expect(ecdsaVerify(kp.publicPoint, message, sig), isTrue);
      final der = derEcdsaSignature(sig);
      final decoded = derEcdsaSignatureDecode(der);
      expect(ecdsaVerify(kp.publicPoint, message, decoded), isTrue);
    });

    test('device CSR has expected CN and verifies', () {
      final kp = generateP256KeyPair();
      final csrPem = deviceCsrPem(kp.privateKey, 'AQIDBA', '12345');
      final der = pemDecode(csrPem, 'CERTIFICATE REQUEST');
      final root = derParse(der, 0);
      expect(root.tag, 0x30);
      final children = derChildren(root.content);
      expect(children.length, 3);
      final info = children[0];
      final subject = derChildren(info.content)[1];
      final cnValue = derChildren(
        derChildren(derChildren(subject.content).first.content).first.content,
      )[1];
      final expectedHash = b64UrlNoPad(sha256Bytes('AQIDBA12345'.codeUnits));
      expect(
        derUtf8String('lyra.$expectedHash.AQIDBA.14').length,
        greaterThan(0),
      );
      expect(
        String.fromCharCodes(cnValue.content),
        'lyra.$expectedHash.AQIDBA.14',
      );
      // Verify CSR signature with the key contained in the SPKI.
      final infoFields = derChildren(info.content);
      final spki = infoFields[2];
      final spkiFields = derChildren(spki.content);
      final point = publicKeyFromBytes(spkiFields[1].content.sublist(1)).Q!;
      final sig = derEcdsaSignatureDecode(children[2].content.sublist(1));
      expect(ecdsaVerify(point, info.raw, sig), isTrue);
    });

    test('private save uses 0600 and atomic replacement', () async {
      final dir = await Directory.systemTemp.createTemp('hc-private-');
      try {
        final file = File('${dir.path}/state.json');
        await file.writeAsString('old');
        await Process.run('chmod', ['644', file.path]);
        await privateSaveString(file.path, 'new');
        expect(await file.readAsString(), 'new');
        final mode = (await file.stat()).mode & 0x1ff;
        expect(mode, 0x180);
        expect(dir.listSync().length, 1);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}
