import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'bytes.dart';
import 'device_types.dart';
import 'crypto.dart';

const String oidEcdsaWithSha256 = '1.2.840.10045.4.3.2';
const List<int> oidEcdsaWithSha256Der = [
  0x30,
  0x0a,
  0x06,
  0x08,
  0x2a,
  0x86,
  0x48,
  0xce,
  0x3d,
  0x04,
  0x03,
  0x02,
];

class DerObject {
  final int tag;
  final Uint8List content;
  final Uint8List raw;
  final int end;
  const DerObject(this.tag, this.content, this.raw, this.end);
}

DerObject derParse(Uint8List data, int offset, [int? limit]) {
  final bound = limit ?? data.length;
  if (offset < 0 || offset >= bound) {
    throw const FormatException('truncated DER');
  }
  var pos = offset;
  final tag = data[pos++];
  if ((tag & 0x1f) == 0x1f) {
    throw const FormatException('unsupported high-tag-number DER');
  }
  if (pos >= bound) throw const FormatException('truncated DER length');
  var first = data[pos++];
  int length;
  if (first < 0x80) {
    length = first;
  } else {
    final count = first & 0x7f;
    if (count == 0 || count > 4 || pos + count > bound) {
      throw const FormatException('unsupported DER length');
    }
    length = 0;
    for (var i = 0; i < count; i++) {
      length = (length << 8) | data[pos++];
    }
    if (length < 0x80) throw const FormatException('non-minimal DER length');
  }
  final contentStart = pos;
  final end = contentStart + length;
  if (end > bound) throw const FormatException('truncated DER value');
  return DerObject(
    tag,
    Uint8List.sublistView(data, contentStart, end),
    Uint8List.sublistView(data, offset, end),
    end,
  );
}

List<DerObject> derChildren(Uint8List content) {
  final out = <DerObject>[];
  var offset = 0;
  while (offset < content.length) {
    final obj = derParse(content, offset);
    out.add(obj);
    offset = obj.end;
  }
  return out;
}

Uint8List derEncode(int tag, List<int> content) {
  final out = BytesBuilder(copy: false);
  out.addByte(tag);
  final len = content.length;
  if (len < 128) {
    out.addByte(len);
  } else {
    final bytes = <int>[];
    var v = len;
    while (v > 0) {
      bytes.insert(0, v & 0xff);
      v >>= 8;
    }
    out.addByte(0x80 | bytes.length);
    out.add(bytes);
  }
  out.add(content);
  return out.toBytes();
}

Uint8List derInteger(BigInt value) {
  if (value < BigInt.zero) throw const FormatException('negative DER integer');
  var bytes = <int>[];
  var v = value;
  if (v == BigInt.zero) {
    bytes = [0];
  } else {
    while (v > BigInt.zero) {
      bytes.insert(0, (v & BigInt.from(0xff)).toInt());
      v = v >> 8;
    }
    if (bytes[0] & 0x80 != 0) bytes.insert(0, 0);
  }
  return derEncode(0x02, bytes);
}

Uint8List derSequence(List<int> content) => derEncode(0x30, content);
Uint8List derSet(List<int> content) => derEncode(0x31, content);
Uint8List derUtf8String(String value) => derEncode(0x0c, utf8.encode(value));
Uint8List derBitString(List<int> bytes) => derEncode(0x03, [0, ...bytes]);

String derOidToString(DerObject oid) {
  if (oid.tag != 0x06 || oid.content.isEmpty) {
    throw const FormatException('invalid OID');
  }
  final parts = <int>[];
  var value = 0;
  for (final b in oid.content) {
    value = (value << 7) | (b & 0x7f);
    if (b & 0x80 == 0) {
      parts.add(value);
      value = 0;
    }
  }
  if (parts.isEmpty) throw const FormatException('invalid OID');
  final first = parts.removeAt(0);
  final x = first < 80 ? first ~/ 40 : 2;
  final y = first - x * 40;
  return [x, y, ...parts].join('.');
}

Uint8List derEcdsaSignature(ECSignature sig) {
  final body = <int>[...derInteger(sig.r), ...derInteger(sig.s)];
  return derSequence(body);
}

ECSignature derEcdsaSignatureDecode(List<int> bytes) {
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final seq = derParse(data, 0);
  if (seq.tag != 0x30 || seq.end != data.length) {
    throw const FormatException('invalid ECDSA signature');
  }
  final children = derChildren(seq.content);
  if (children.length != 2 ||
      children[0].tag != 0x02 ||
      children[1].tag != 0x02) {
    throw const FormatException('invalid ECDSA signature');
  }
  BigInt parsePositive(DerObject o) {
    if (o.content.isEmpty || o.content[0] & 0x80 != 0) {
      throw const FormatException('invalid ECDSA integer');
    }
    return bytesToBigInt(o.content);
  }

  return ECSignature(parsePositive(children[0]), parsePositive(children[1]));
}

String pemEncode(String label, List<int> der) {
  final encoded = base64.encode(der);
  final lines = <String>[];
  for (var i = 0; i < encoded.length; i += 64) {
    lines.add(
      encoded.substring(i, i + 64 > encoded.length ? encoded.length : i + 64),
    );
  }
  return '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n';
}

Uint8List pemDecode(String pem, String label) {
  final lines = pem
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  final begin = '-----BEGIN $label-----';
  final end = '-----END $label-----';
  if (lines.isEmpty || lines.first != begin || lines.last != end) {
    throw FormatException('invalid PEM $label');
  }
  return base64.decode(lines.sublist(1, lines.length - 1).join());
}

/// Builds the P-256 subjectPublicKeyInfo DER, matching standard uncompressed encoding.
Uint8List p256SpkiDer(Uint8List publicPoint65) {
  if (publicPoint65.length != 65 || publicPoint65[0] != 4) {
    throw const FormatException('expected uncompressed P-256 point');
  }
  final algorithm = <int>[
    0x30,
    0x13,
    0x06,
    0x07,
    0x2a,
    0x86,
    0x48,
    0xce,
    0x3d,
    0x02,
    0x01,
    0x06,
    0x08,
    0x2a,
    0x86,
    0x48,
    0xce,
    0x3d,
    0x03,
    0x01,
    0x07,
  ];
  final bitString = derBitString(publicPoint65);
  return derSequence([...algorithm, ...bitString]);
}

/// Builds the X.509 CSR produced during Lyra device enrollment.
String deviceCsrPem(
  Uint8List privateKeyBytes,
  String did,
  String userId, {
  int deviceType = xiaomiDeviceTypePc,
}) {
  final d = bytesToBigInt(privateKeyBytes);
  if (d <= BigInt.zero || d >= p256.n) {
    throw const FormatException('invalid private signing key');
  }
  final point = p256.G * d;
  if (point == null || point.isInfinity) {
    throw StateError('invalid private signing key');
  }
  final pub = encodePublicPoint(point);
  final accountHash = b64UrlNoPad(sha256Bytes(utf8.encode('$did$userId')));
  final cn = 'lyra.$accountHash.$did.$deviceType';
  final oidCn = [0x06, 0x03, 0x55, 0x04, 0x03];
  final attribute = derSequence([...oidCn, ...derUtf8String(cn)]);
  final rdn = derSet(attribute);
  final subject = derSequence(rdn);

  final infoContent = <int>[
    ...derInteger(BigInt.zero),
    ...subject,
    ...p256SpkiDer(pub),
    0xa0,
    0x00,
  ];
  final info = derSequence(infoContent);
  final signature = ecdsaSign(d, info);
  final signatureDer = derEcdsaSignature(signature);
  final request = derSequence([
    ...info,
    ...oidEcdsaWithSha256Der,
    ...derBitString(signatureDer),
  ]);
  return pemEncode('CERTIFICATE REQUEST', request);
}

class X509Certificate {
  final Uint8List tbsDer;
  final Uint8List signatureAlgorithmDer;
  final String signatureAlgorithmOid;
  final Uint8List tbsSignatureAlgorithmDer;
  final String tbsSignatureAlgorithmOid;
  final Uint8List issuerDer;
  final Uint8List subjectDer;
  final DateTime notBefore;
  final DateTime notAfter;
  final List<String> commonNames;
  final Uint8List spkiDer;
  final ECPoint publicKeyPoint;
  final ECSignature signature;

  X509Certificate({
    required this.tbsDer,
    required this.signatureAlgorithmDer,
    required this.signatureAlgorithmOid,
    required this.tbsSignatureAlgorithmDer,
    required this.tbsSignatureAlgorithmOid,
    required this.issuerDer,
    required this.subjectDer,
    required this.notBefore,
    required this.notAfter,
    required this.commonNames,
    required this.spkiDer,
    required this.publicKeyPoint,
    required this.signature,
  });

  bool get signatureAlgorithmMatches =>
      signatureAlgorithmOid == tbsSignatureAlgorithmOid &&
      _bytesEqual(signatureAlgorithmDer, tbsSignatureAlgorithmDer);

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

String _algorithmOid(Uint8List algDer) {
  final seq = derParse(algDer, 0);
  if (seq.tag != 0x30 || seq.end != algDer.length) {
    throw const FormatException('invalid algorithm identifier');
  }
  final children = derChildren(seq.content);
  if (children.isEmpty)
    throw const FormatException('empty algorithm identifier');
  return derOidToString(children[0]);
}

DateTime _parseValidityTime(DerObject obj) {
  final text = ascii.decode(obj.content);
  int? yy;
  if (obj.tag == 0x17) {
    final m = RegExp(r'^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$')
        .firstMatch(text);
    if (m == null) throw const FormatException('invalid UTCTime');
    final shortYear = int.parse(m.group(1)!);
    yy = shortYear >= 50 ? 1900 + shortYear : 2000 + shortYear;
  } else if (obj.tag == 0x18) {
    final m = RegExp(r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$')
        .firstMatch(text);
    if (m == null) throw const FormatException('invalid GeneralizedTime');
    yy = int.parse(m.group(1)!);
  } else {
    throw const FormatException('unsupported time type');
  }
  final m = RegExp(r'^(\d{2,4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$')
      .firstMatch(text)!;
  final offset = m.group(1)!.length;
  final groups = [
    m.group(1),
    m.group(2),
    m.group(3),
    m.group(4),
    m.group(5),
    m.group(6),
  ];
  final values = [yy!, ...groups.sublist(1).map((g) => int.parse(g!))];
  // offset variable only used to make analyzer happy about year length
  assert(offset == 2 || offset == 4);
  return DateTime.utc(
    values[0],
    values[1],
    values[2],
    values[3],
    values[4],
    values[5],
  );
}

List<String> _extractCommonNames(Uint8List subjectContent) {
  final out = <String>[];
  for (final rdnSet in derChildren(subjectContent)) {
    if (rdnSet.tag != 0x31) continue;
    for (final attrSeq in derChildren(rdnSet.content)) {
      if (attrSeq.tag != 0x30) continue;
      final parts = derChildren(attrSeq.content);
      if (parts.length < 2 || parts[0].tag != 0x06) continue;
      if (derOidToString(parts[0]) != '2.5.4.3') continue;
      final value = parts[1];
      if (value.tag == 0x0c) {
        out.add(utf8.decode(value.content));
      } else if (value.tag == 0x13 || value.tag == 0x16 || value.tag == 0x14) {
        out.add(ascii.decode(value.content));
      } else {
        out.add(utf8.decode(value.content, allowMalformed: true));
      }
    }
  }
  return out;
}

X509Certificate parseX509Der(List<int> rawDer) {
  final data = rawDer is Uint8List ? rawDer : Uint8List.fromList(rawDer);
  final root = derParse(data, 0);
  if (root.tag != 0x30 || root.end != data.length) {
    throw const FormatException('invalid certificate');
  }
  final certFields = derChildren(root.content);
  if (certFields.length < 3) throw const FormatException('invalid certificate');
  final tbs = certFields[0];
  final sigAlg = certFields[1];
  final sigVal = certFields[2];
  if (tbs.tag != 0x30 || sigAlg.tag != 0x30 || sigVal.tag != 0x03) {
    throw const FormatException('invalid certificate');
  }
  if (sigVal.content.isEmpty || sigVal.content[0] != 0) {
    throw const FormatException('invalid certificate signature bits');
  }
  final sigAlgOid = _algorithmOid(sigAlg.raw);
  final sig = derEcdsaSignatureDecode(sigVal.content.sublist(1));

  final tbsChildren = derChildren(tbs.content);
  var idx = 0;
  if (tbsChildren.isNotEmpty && tbsChildren[0].tag == 0xa0) idx = 1;
  if (tbsChildren.length < idx + 6) {
    throw const FormatException('incomplete TBSCertificate');
  }
  final serial = tbsChildren[idx];
  final tbsSig = tbsChildren[idx + 1];
  final issuer = tbsChildren[idx + 2];
  final validity = tbsChildren[idx + 3];
  final subject = tbsChildren[idx + 4];
  final spki = tbsChildren[idx + 5];
  if (serial.tag != 0x02 ||
      tbsSig.tag != 0x30 ||
      issuer.tag != 0x30 ||
      validity.tag != 0x30 ||
      subject.tag != 0x30 ||
      spki.tag != 0x30) {
    throw const FormatException('invalid TBSCertificate fields');
  }
  final tbsSigOid = _algorithmOid(tbsSig.raw);
  final validityFields = derChildren(validity.content);
  if (validityFields.length != 2)
    throw const FormatException('invalid validity');
  final notBefore = _parseValidityTime(validityFields[0]);
  final notAfter = _parseValidityTime(validityFields[1]);

  final spkiFields = derChildren(spki.content);
  if (spkiFields.length < 2 ||
      spkiFields[0].tag != 0x30 ||
      spkiFields[1].tag != 0x03) {
    throw const FormatException('invalid subjectPublicKeyInfo');
  }
  final spkiAlg = derChildren(spkiFields[0].content);
  if (spkiAlg.isEmpty || derOidToString(spkiAlg[0]) != '1.2.840.10045.2.1') {
    throw const FormatException('unsupported certificate key algorithm');
  }
  final pointBits = spkiFields[1];
  if (pointBits.content.isEmpty || pointBits.content[0] != 0) {
    throw const FormatException('invalid public key bits');
  }
  final point = decodeP256Point(pointBits.content.sublist(1));

  final commonNames = _extractCommonNames(subject.content);

  return X509Certificate(
    tbsDer: Uint8List.fromList(tbs.raw),
    signatureAlgorithmDer: Uint8List.fromList(sigAlg.raw),
    signatureAlgorithmOid: sigAlgOid,
    tbsSignatureAlgorithmDer: Uint8List.fromList(tbsSig.raw),
    tbsSignatureAlgorithmOid: tbsSigOid,
    issuerDer: Uint8List.fromList(issuer.raw),
    subjectDer: Uint8List.fromList(subject.raw),
    notBefore: notBefore,
    notAfter: notAfter,
    commonNames: commonNames,
    spkiDer: Uint8List.fromList(spki.raw),
    publicKeyPoint: point,
    signature: sig,
  );
}

X509Certificate parseX509Pem(String pem) =>
    parseX509Der(pemDecode(pem, 'CERTIFICATE'));

bool verifyCertificateSignature(
  X509Certificate cert,
  ECPoint issuerPublicKey,
) => ecdsaVerify(issuerPublicKey, cert.tbsDer, cert.signature);
