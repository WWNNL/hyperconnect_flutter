import 'dart:convert';
import 'dart:typed_data';

import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:hyperconnect_flutter/src/core/der.dart';
import 'package:pointycastle/export.dart';

String _utcTime(DateTime time, {bool generalized = false}) {
  final t = time.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  if (generalized) {
    return '${t.year.toString().padLeft(4, '0')}${two(t.month)}${two(t.day)}${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
  }
  return '${two(t.year % 100)}${two(t.month)}${two(t.day)}${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
}

Uint8List _name(String cn) {
  final attr = derSequence([
    0x06, 0x03, 0x55, 0x04, 0x03,
    ...derUtf8String(cn),
  ]);
  return derSequence(derSet(attr));
}

Uint8List buildCertificateDer({
  required BigInt issuerKey,
  required ECPoint subjectKey,
  required String issuerCn,
  required String subjectCn,
  required DateTime notBefore,
  required DateTime notAfter,
  int serial = 1,
}) {
  final tbs = derSequence([
    0xa0, 0x03, 0x02, 0x01, 0x02, // version v3
    ...derInteger(BigInt.from(serial)),
    ...oidEcdsaWithSha256Der,
    ..._name(issuerCn),
    ...derSequence([
      ...derEncode(0x17, utf8.encode(_utcTime(notBefore))),
      ...derEncode(0x17, utf8.encode(_utcTime(notAfter))),
    ]),
    ..._name(subjectCn),
    ...p256SpkiDer(encodePublicPoint(subjectKey)),
  ]);
  final sig = derEcdsaSignature(ecdsaSign(issuerKey, tbs));
  return derSequence([
    ...tbs,
    ...oidEcdsaWithSha256Der,
    ...derBitString(sig),
  ]);
}

class TestCa {
  final BigInt keyScalar;
  final ECPoint point;
  final Uint8List certDer;
  final String certPem;

  TestCa(this.keyScalar, this.point, this.certDer, this.certPem);

  static TestCa create() {
    final kp = generateP256KeyPair();
    final scalar = bytesToBigInt(kp.privateKey);
    final now = DateTime.now().toUtc();
    final der = buildCertificateDer(
      issuerKey: scalar,
      subjectKey: kp.publicPoint,
      issuerCn: 'Test CA',
      subjectCn: 'Test CA',
      notBefore: now.subtract(const Duration(days: 1)),
      notAfter: now.add(const Duration(days: 1)),
    );
    return TestCa(scalar, kp.publicPoint, der, pemEncode('CERTIFICATE', der));
  }

  Uint8List issueLeaf({
    required BigInt subjectKeyScalar,
    required String subjectCn,
    DateTime? notBefore,
    DateTime? notAfter,
  }) {
    final point = p256.G * subjectKeyScalar;
    final now = DateTime.now().toUtc();
    return buildCertificateDer(
      issuerKey: keyScalar,
      subjectKey: point!,
      issuerCn: 'Test CA',
      subjectCn: subjectCn,
      notBefore: notBefore ?? now.subtract(const Duration(days: 1)),
      notAfter: notAfter ?? now.add(const Duration(days: 1)),
    );
  }
}

String lyraCn(String did, String uid, int deviceType) {
  final hash = b64UrlNoPad(sha256Bytes(utf8.encode('$did$uid')));
  return 'lyra.$hash.$did.$deviceType';
}

Uint8List wrapFields(List<int> path, List<int> leaf) {
  var value = leaf;
  for (final id in path.reversed) {
    final out = <int>[];
    // local wire encoder to avoid importing private varint helper
    void varint(int v) {
      var x = v;
      while (x > 127) {
        out.add((x & 0x7f) | 0x80);
        x >>>= 7;
      }
      out.add(x);
    }

    varint((id << 3) | 2);
    varint(value.length);
    out.addAll(value);
    value = out;
  }
  return Uint8List.fromList(value);
}
