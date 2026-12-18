import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../core/bytes.dart';
import '../core/device_types.dart';
import '../core/crypto.dart';
import '../core/der.dart';
import '../core/wire.dart';
import 'networking.dart';

const List<int> sessionHkdfSalt = [
  0x32,
  0x9b,
  0xfc,
  0x53,
  0x39,
  0x36,
  0x55,
  0xd7,
  0x5a,
  0xb0,
  0x83,
  0x98,
  0xca,
  0x91,
  0x91,
  0xef,
  0xfa,
  0xa3,
  0x37,
  0xf2,
  0xe0,
  0xbe,
  0xb5,
  0x73,
  0xb1,
  0xf9,
  0xa3,
  0xd0,
  0x15,
  0x57,
  0x64,
  0x80,
];

Uint8List lyraFrame(int kind, List<int> body) {
  if (body.length + 4 > 65535) {
    throw const FormatException('frame too large');
  }
  final out = Uint8List(4 + body.length);
  out[0] = kind;
  out[1] = 4;
  out.setAll(2, u16be(body.length + 4));
  out.setAll(4, body);
  return out;
}

Uint8List lyraFrameBody(Uint8List message) => message.sublist(4);

Uint8List nestedField(List<int> input, List<int> path) {
  var bytes = input;
  for (final id in path) {
    final next = wireBytesField(bytes, id);
    if (next == null) throw const FormatException('Missing handshake field');
    bytes = next;
  }
  return Uint8List.fromList(bytes);
}

bool hasNestedField(List<int> input, List<int> path) {
  try {
    nestedField(input, path);
    return true;
  } catch (_) {
    return false;
  }
}

int handshakeNumber(List<int> input, int id) {
  final fields = wireFields(input);
  if (fields != null) {
    for (final f in fields) {
      if (f is WireInteger && f.id == id) return f.value;
    }
  }
  throw const FormatException('Missing handshake integer');
}

({Uint8List suites, Uint8List serverRandom, Uint8List serverPublic})
parseServerSuites(List<int> notify) {
  final suites = nestedField(notify, [1]);
  if (handshakeNumber(suites, 1) != 1 ||
      handshakeNumber(suites, 3) != 16 ||
      handshakeNumber(suites, 4) != 8) {
    throw const FormatException('Unsupported server cipher suite');
  }
  final random = nestedField(suites, [2]);
  if (random.length != 32) {
    throw const FormatException('Invalid server random');
  }
  final public = nestedField(suites, [5]);
  final bytes = nestedField(public, [2]);
  if (handshakeNumber(public, 1) != 1 || bytes.length != 65 || bytes[0] != 4) {
    throw const FormatException('Invalid server ephemeral key format');
  }
  return (suites: suites, serverRandom: random, serverPublic: bytes);
}

Uint8List logicalPacket({
  required int source,
  required int destination,
  required int nonce,
  required List<int> sessionKey,
  required List<int> inner,
}) {
  final iv = randomBytes(12);
  final encrypted = Uint8List.fromList([
    ...iv,
    ...aesGcmEncrypt(sessionKey, iv, inner),
  ]);
  final logical = Uint8List.fromList([
    ...wireInteger(1, source),
    ...wireInteger(2, destination),
    ...wireInteger(3, nonce),
    ...wireInteger(4, 1),
    ...wireMessage(5, encrypted),
  ]);
  return lyraFrame(17, wireMessage(2, wireMessage(1, logical)));
}

Uint8List logicalPlainPacket({
  required int source,
  int? destination,
  required int nonce,
  required List<int> inner,
}) {
  final logical = <int>[...wireInteger(1, source)];
  if (destination != null) {
    logical.addAll(wireInteger(2, destination));
  }
  logical.addAll([...wireInteger(3, nonce), ...wireMessage(5, inner)]);
  return lyraFrame(17, wireMessage(2, wireMessage(1, logical)));
}

Uint8List logicalEncrypted(
  List<int> replyBody,
  List<int> sessionKey,
  List<int> inner,
) {
  final incoming = nestedField(replyBody, [2, 1]);
  final source = handshakeNumber(incoming, 2);
  final destination = handshakeNumber(incoming, 1);
  final nonce = handshakeNumber(incoming, 3);
  return logicalPacket(
    source: source,
    destination: destination,
    nonce: nonce,
    sessionKey: sessionKey,
    inner: inner,
  );
}

Uint8List encryptedPayload(List<int> sessionKey, List<int> plaintext) {
  final iv = randomBytes(12);
  final body = <int>[1, 1, ...iv, ...aesGcmEncrypt(sessionKey, iv, plaintext)];
  return lyraFrame(0x29, body);
}

Uint8List clientHello(List<int> publicKey65, List<int> random32) {
  final key = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(2, publicKey65),
  ]);
  final suites = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(2, random32),
    ...wireInteger(3, 16),
    ...wireInteger(4, 8),
    ...wireMessage(5, key),
  ]);
  final notify = Uint8List.fromList([
    ...wireMessage(1, suites),
    ...wireMessage(2, wireInteger(1, 1)),
    ...wireMessage(3, wireInteger(1, 1)),
  ]);
  final pair = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(2, notify),
  ]);
  return Uint8List.fromList([
    ...wireInteger(1, 2),
    ...wireInteger(2, 4),
    ...wireMessage(6, pair),
  ]);
}

Uint8List syncAuth(
  String uid,
  List<int> salt8,
  int connectionNonce,
  List<int> hello,
) {
  final hash = sha256Bytes([...salt8, ...sha256Bytes(utf8.encode(uid))]);
  final feature = Uint8List.fromList([
    ...wireMessage(1, salt8),
    ...wireMessage(2, hash),
  ]);
  final handshake = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(2, hello),
  ]);
  final authInner = Uint8List.fromList([
    ...wireInteger(1, 6),
    ...wireMessage(7, handshake),
  ]);
  final sync = Uint8List.fromList([
    ...wireInteger(1, 10000),
    ...wireInteger(2, 16),
    ...wireMessage(4, utf8.encode('00150323')),
    ...wireMessage(5, feature),
    ...wireMessage(8, authInner),
  ]);
  final inner = Uint8List.fromList([
    ...wireInteger(1, 5),
    ...wireMessage(6, sync),
  ]);
  final logical = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireInteger(3, connectionNonce),
    ...wireMessage(5, inner),
  ]);
  return wireMessage(2, wireMessage(1, logical));
}

Uint8List syncRequestWithAuth({
  required int deviceId,
  required int connectionId,
  required int nowMs,
  List<int>? auth,
  String deviceName = defaultDeviceName,
  int deviceType = xiaomiDeviceTypePc,
}) {
  final deviceIdHex = deviceId.toRadixString(16).padLeft(8, '0').toUpperCase();
  final info = Uint8List.fromList([
    ...wireMessage(2, utf8.encode(deviceIdHex)),
    ...wireInteger(3, 1),
    ...wireMessage(4, u32be(deviceId)),
    ...wireInteger(5, deviceType),
    ...wireMessage(6, utf8.encode(deviceName)),
    ...wireMessage(11, utf8.encode('Linux standalone')),
    ...wireMessage(12, wireInteger(1, 1)),
  ]);
  final request = <int>[
    ...wireInteger(1, nowMs),
    ...wireMessage(2, info),
    ...wireInteger(3, 256),
  ];
  if (auth != null) request.addAll(wireMessage(4, auth));
  final physical = Uint8List.fromList([
    ...wireInteger(1, connectionId),
    ...wireInteger(2, 1),
    ...wireMessage(3, request),
  ]);
  final body = wireMessage(2, wireMessage(2, physical));
  return lyraFrame(9, body);
}

ECPoint verifyCredential({
  required List<int> credential,
  required String anchorPem,
  required String uid,
  required int peerType,
  required List<int> serverPublic,
  required List<int> clientPublic,
}) {
  final cert = parseX509Der(nestedField(credential, [1]));
  final anchor = parseX509Pem(anchorPem);
  if (!_bytesEqual(cert.issuerDer, anchor.subjectDer)) {
    throw const FormatException('Peer certificate issuer mismatch');
  }
  if (!cert.signatureAlgorithmMatches ||
      cert.signatureAlgorithmOid != oidEcdsaWithSha256) {
    throw const FormatException(
      'Unsupported peer certificate signature algorithm',
    );
  }
  final now = DateTime.now().toUtc();
  for (final item in [cert, anchor]) {
    if (now.isBefore(item.notBefore) || now.isAfter(item.notAfter)) {
      throw const FormatException('Certificate is outside its validity period');
    }
  }
  if (!ecdsaVerify(anchor.publicKeyPoint, cert.tbsDer, cert.signature)) {
    throw const FormatException(
      'Peer certificate signature verification failed',
    );
  }
  if (cert.commonNames.length != 1) {
    throw const FormatException('Ambiguous peer CN');
  }
  final parts = cert.commonNames.single.split('.');
  if (parts.length != 4 ||
      parts[0] != 'lyra' ||
      parts[3] != peerType.toString()) {
    throw const FormatException('Peer certificate device type mismatch');
  }
  final Uint8List did;
  try {
    did = b64UrlNoPadDecode(parts[2]);
  } catch (_) {
    throw const FormatException('Invalid certificate DID');
  }
  if (did.length < 4 || did.length > 128) {
    throw const FormatException('Invalid certificate DID');
  }
  final expectedHash = b64UrlNoPad(sha256Bytes(utf8.encode('${parts[2]}$uid')));
  if (parts[1] != expectedHash) {
    throw const FormatException(
      'Peer certificate belongs to a different account',
    );
  }
  final signed = <int>[...serverPublic, ...clientPublic];
  final signature = derEcdsaSignatureDecode(nestedField(credential, [2]));
  if (!ecdsaVerify(cert.publicKeyPoint, signed, signature)) {
    throw const FormatException(
      'Peer ephemeral-key signature verification failed',
    );
  }
  return cert.publicKeyPoint;
}

Uint8List deriveSessionKey({
  required BigInt clientPrivateScalar,
  required List<int> clientRandom,
  required List<int> notifyReply,
}) {
  final notify = nestedField(notifyReply, [2, 1, 5, 7, 2, 6, 3]);
  final parsed = parseServerSuites(notify);
  final peerPoint = decodeP256Point(parsed.serverPublic);
  final shared = ecdhSharedSecret(clientPrivateScalar, peerPoint);
  final context = <int>[...clientRandom, ...parsed.serverRandom];
  return hkdfSha256(
    ikm: shared,
    salt: sessionHkdfSalt,
    info: context,
    length: 32,
  );
}

Uint8List verifyFinished({
  required BigInt clientPrivateScalar,
  required List<int> clientRandom,
  required List<int> notifyReply,
  required List<int> finishedReply,
}) {
  final notify = nestedField(notifyReply, [2, 1, 5, 7, 2, 6, 3]);
  final parsed = parseServerSuites(notify);
  final peerPoint = decodeP256Point(parsed.serverPublic);
  final shared = ecdhSharedSecret(clientPrivateScalar, peerPoint);
  if (clientRandom.length != 32) {
    throw const FormatException('Invalid client random');
  }
  final context = <int>[...clientRandom, ...parsed.serverRandom];
  final sessionKey = hkdfSha256(
    ikm: shared,
    salt: sessionHkdfSalt,
    info: context,
    length: 32,
  );
  final encrypted = nestedField(finishedReply, [2, 1, 5, 7, 2, 6, 5, 1]);
  if (encrypted.length < 28) {
    throw const FormatException('Truncated server Finished');
  }
  final plaintext = aesGcmDecrypt(
    sessionKey,
    encrypted.sublist(0, 12),
    encrypted.sublist(12),
  );
  final expected = <int>[...shared, ...parsed.serverPublic];
  if (!constantTimeEquals(plaintext, expected)) {
    throw const FormatException('Server Finished key confirmation mismatch');
  }
  return sessionKey;
}

({Uint8List frame, ECPoint peerKey}) clientFinished({
  required BigInt clientPrivateScalar,
  required Uint8List clientPublic65,
  required BigInt devicePrivateScalar,
  required Uint8List deviceCertDer,
  required Uint8List lv2CertPemBytes,
  required String uid,
  required List<int> replyBody,
  required List<int> info,
}) {
  final notify = nestedField(replyBody, [2, 1, 5, 7, 2, 6, 3]);
  final parsed = parseServerSuites(notify);
  final serverPublic = parsed.serverPublic;
  final peerPoint = decodeP256Point(serverPublic);
  final shared = ecdhSharedSecret(clientPrivateScalar, peerPoint);
  final encrypted = nestedField(notify, [2]);
  if (encrypted.length < 28) {
    throw const FormatException('Truncated peer credential');
  }
  final List<int> credential;
  try {
    credential = aesGcmDecrypt(
      shared,
      encrypted.sublist(0, 12),
      encrypted.sublist(12),
    );
  } catch (_) {
    throw const FormatException('Peer credential GCM verification failed');
  }
  final peerKey = verifyCredential(
    credential: credential,
    anchorPem: utf8.decode(lv2CertPemBytes),
    uid: uid,
    peerType: handshakeNumber(info, 5),
    serverPublic: serverPublic,
    clientPublic: clientPublic65,
  );
  final ownCert = parseX509Der(deviceCertDer);
  final derived = p256.G * devicePrivateScalar;
  if (derived == null ||
      !constantTimeEquals(
        encodePublicPoint(derived),
        encodePublicPoint(ownCert.publicKeyPoint),
      )) {
    throw const FormatException('Local certificate/key mismatch');
  }
  final signed = <int>[...clientPublic65, ...serverPublic];
  final signatureDer = derEcdsaSignature(
    ecdsaSign(devicePrivateScalar, signed),
  );
  final ownCredential = Uint8List.fromList([
    ...wireMessage(1, deviceCertDer),
    ...wireMessage(2, signatureDer),
  ]);
  final iv = randomBytes(12);
  final encryptedOwn = Uint8List.fromList([
    ...iv,
    ...aesGcmEncrypt(shared, iv, ownCredential),
  ]);
  final pair = Uint8List.fromList([
    ...wireInteger(1, 3),
    ...wireMessage(4, wireMessage(1, encryptedOwn)),
  ]);
  final handshake = Uint8List.fromList([
    ...wireInteger(1, 2),
    ...wireInteger(2, 4),
    ...wireMessage(6, pair),
  ]);
  final auth = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(2, handshake),
  ]);
  final inner = Uint8List.fromList([
    ...wireInteger(1, 6),
    ...wireMessage(7, auth),
  ]);
  final incoming = nestedField(replyBody, [2, 1]);
  final logical = Uint8List.fromList([
    ...wireInteger(1, handshakeNumber(incoming, 2)),
    ...wireInteger(2, handshakeNumber(incoming, 1)),
    ...wireInteger(3, handshakeNumber(incoming, 3)),
    ...wireMessage(5, inner),
  ]);
  return (
    frame: lyraFrame(17, wireMessage(2, wireMessage(1, logical))),
    peerKey: peerKey,
  );
}

Uint8List networkingProbe({
  required String deviceName,
  required String? mitalkId,
  required Uint8List did4,
  required String uid,
  required BigInt devicePrivateScalar,
  required Uint8List deviceCertDer,
  required List<int> sessionKey,
  int deviceType = xiaomiDeviceTypePc,
}) {
  final deviceHex = hexUpper(did4);
  final accountId = hexUpper(sha256Bytes(utf8.encode(uid)));
  final device = <int>[
    ...wireMessage(1, utf8.encode(deviceName)),
    ...wireMessage(37, utf8.encode(deviceName)),
    ...wireInteger(2, deviceType),
    ...wireMessage(3, utf8.encode(deviceHex)),
    ...wireMessage(4, utf8.encode(accountId)),
    ...wireInteger(16, 2),
    ...wireInteger(18, 131072),
    ...wireInteger(21, 128),
    ...wireMessage(23, utf8.encode(deviceHex)),
    ...wireInteger(10, 5),
    ...wireMessage(20, utf8.encode(deviceName)),
  ];
  for (final service in NetService.localServicesWithMitalk(mitalkId)) {
    device.addAll(wireMessage(14, service.encode()));
  }
  final challenge = randomBytes(32);
  final signature = derEcdsaSignature(
    ecdsaSign(devicePrivateScalar, challenge),
  );
  final certCred = Uint8List.fromList([
    ...wireMessage(1, challenge),
    ...wireMessage(2, deviceCertDer),
    ...wireMessage(3, signature),
  ]);
  final credential = Uint8List.fromList([
    ...wireInteger(1, 3),
    ...wireMessage(4, certCred),
  ]);
  final group = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(3, credential),
  ]);
  device.addAll(wireMessage(15, group));
  final sync = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(2, device),
  ]);
  final networking = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireInteger(3, 1),
    ...wireMessage(5, sync),
  ]);
  final plaintext = <int>[0, ...networking];
  return encryptedPayload(sessionKey, plaintext);
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
