import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:hyperconnect_flutter/src/core/der.dart';
import 'package:hyperconnect_flutter/src/core/wire.dart';
import 'package:hyperconnect_flutter/src/lyra/handshake.dart';
import 'package:hyperconnect_flutter/src/lyra/networking.dart';

import 'test_support_shim.dart' show TestSupport;
import 'support/cert_factory.dart' show lyraCn, wrapFields;

void main() {
  test('sync request encodes expected frame structure', () {
    final auth = Uint8List.fromList([1, 2, 3]);
    final frame = syncRequestWithAuth(
      deviceId: 0x01020304,
      connectionId: 0x11223344,
      nowMs: 1700000000000,
      auth: auth,
    );
    expect(frame[0], 9);
    expect(frame[1], 4);
    final body = lyraFrameBody(frame);
    final physical = nestedField(body, [2, 2]);
    expect(handshakeNumber(physical, 1), 0x11223344);
    expect(handshakeNumber(physical, 2), 1);
    final request = nestedField(physical, [3]);
    final info = nestedField(request, [2]);
    expect(handshakeNumber(request, 1), 1700000000000);
    expect(handshakeNumber(request, 3), 256);
    expect(nestedField(request, [4]), auth);
    expect(String.fromCharCodes(nestedField(info, [2])), '01020304');
    expect(String.fromCharCodes(nestedField(info, [6])), 'HyperConnect Linux');
    expect(String.fromCharCodes(nestedField(info, [11])), 'Linux standalone');
    expect(handshakeNumber(info, 5), 14);
    final named = syncRequestWithAuth(
      deviceId: 0x01020304,
      connectionId: 1,
      nowMs: 1,
      deviceName: 'bazzite',
    );
    final namedInfo = nestedField(nestedField(lyraFrameBody(named), [2, 2]), [
      3,
      2,
    ]);
    expect(String.fromCharCodes(nestedField(namedInfo, [6])), 'bazzite');
  });

  test(
    'networking probe advertises services and parses back as local peer',
    () {
      final ca = TestSupport.ca;
      final did = b64UrlNoPadDecode('AQIDBA');
      final deviceKey = TestSupport.newKey();
      final certDer = ca.issueLeaf(
        subjectKeyScalar: deviceKey.scalar,
        subjectCn: lyraCn('AQIDBA', '10086', 14),
      );
      final sessionKey = randomBytes(32);
      final probe = networkingProbe(
        deviceName: 'test-host',
        mitalkId: 'v1:4:pc_abc',
        did4: did,
        uid: '10086',
        devicePrivateScalar: deviceKey.scalar,
        deviceCertDer: certDer,
        sessionKey: sessionKey,
      );
      expect(probe[0], 0x29);
      final body = probe.sublist(4);
      expect(body[0], 1);
      expect(body[1], 1);
      final plaintext = aesGcmDecrypt(
        sessionKey,
        body.sublist(2, 14),
        body.sublist(14),
      );
      final peer = parsePeer(plaintext);
      expect(peer, isNotNull);
      expect(peer!.id, '01020304');
      expect(peer.name, 'test-host');
      expect(peer.deviceType, 14);
      expect(peer.canShareFiles, isTrue);
      final names = peer.services.map((s) => s.name).toList();
      expect(
        names,
        containsAll([
          'universalClipboard',
          'miLyraShare',
          'miLyraShareTransfer',
          'assistantFile',
          'assistantA2a',
        ]),
      );
      final a2a = peer.services.firstWhere((s) => s.name == 'assistantA2a');
      expect(a2a.package, assistantPackage);
      expect(a2a.data.sublist(0, 2), [1, 11]);
      expect(utf8.decode(a2a.data.sublist(2)), 'v1:4:pc_abc');
      expect(parsePeer([1, ...plaintext.sublist(1)]), isNull);
    },
  );

  test('full handshake credential verification and session key derivation', () {
    final ca = TestSupport.ca;
    const uid = '10086';
    const clientDid = 'AQIDBA';
    const serverDid = 'BAUGBw';
    final clientEphemeral = TestSupport.newKey();
    final serverEphemeral = TestSupport.newKey();
    final clientDevice = TestSupport.newKey();
    final serverDevice = TestSupport.newKey();
    final clientRandom = randomBytes(32);
    final serverRandom = randomBytes(32);

    final clientCertDer = ca.issueLeaf(
      subjectKeyScalar: clientDevice.scalar,
      subjectCn: lyraCn(clientDid, uid, 14),
    );
    final serverCertDer = ca.issueLeaf(
      subjectKeyScalar: serverDevice.scalar,
      subjectCn: lyraCn(serverDid, uid, 14),
    );

    final clientPub = encodePublicPoint(clientEphemeral.point);
    final serverPub = encodePublicPoint(serverEphemeral.point);
    final shared = ecdhSharedSecret(
      clientEphemeral.scalar,
      serverEphemeral.point,
    );
    expect(
      shared,
      ecdhSharedSecret(serverEphemeral.scalar, clientEphemeral.point),
    );

    final suites = Uint8List.fromList([
      ...wireInteger(1, 1),
      ...wireMessage(2, serverRandom),
      ...wireInteger(3, 16),
      ...wireInteger(4, 8),
      ...wireMessage(
        5,
        Uint8List.fromList([
          ...wireInteger(1, 1),
          ...wireMessage(2, serverPub),
        ]),
      ),
    ]);
    final serverCredSig = derEcdsaSignature(
      ecdsaSign(serverDevice.scalar, [...serverPub, ...clientPub]),
    );
    final credential = Uint8List.fromList([
      ...wireMessage(1, serverCertDer),
      ...wireMessage(2, serverCredSig),
    ]);
    final iv = randomBytes(12);
    final encryptedCred = Uint8List.fromList([
      ...iv,
      ...aesGcmEncrypt(shared, iv, credential),
    ]);
    final notify = Uint8List.fromList([
      ...wireMessage(1, suites),
      ...wireMessage(2, encryptedCred),
    ]);
    Uint8List logicalReply(List<int> innerPath, List<int> leaf) {
      final inner = wrapFields(innerPath, leaf);
      final logical = <int>[
        ...wireInteger(1, 7),
        ...wireInteger(2, 2),
        ...wireInteger(3, 99),
        ...wireMessage(5, inner),
      ];
      return Uint8List.fromList(wrapFields([2, 1], logical));
    }

    final replyBody = logicalReply([7, 2, 6, 3], notify);
    final info = wireInteger(5, 14);

    final result = clientFinished(
      clientPrivateScalar: clientEphemeral.scalar,
      clientPublic65: clientPub,
      devicePrivateScalar: clientDevice.scalar,
      deviceCertDer: clientCertDer,
      lv2CertPemBytes: Uint8List.fromList(utf8.encode(ca.certPem)),
      uid: uid,
      replyBody: replyBody,
      info: info,
    );
    expect(
      encodePublicPoint(result.peerKey),
      encodePublicPoint(serverDevice.point),
    );
    expect(result.frame[0], 17);

    final expectedSessionKey = hkdfSha256(
      ikm: shared,
      salt: sessionHkdfSalt,
      info: [...clientRandom, ...serverRandom],
      length: 32,
    );
    final finishedIv = randomBytes(12);
    final encryptedFinished = Uint8List.fromList([
      ...finishedIv,
      ...aesGcmEncrypt(expectedSessionKey, finishedIv, [
        ...shared,
        ...serverPub,
      ]),
    ]);
    final finishedReply = logicalReply([7, 2, 6, 5, 1], encryptedFinished);
    final derived = verifyFinished(
      clientPrivateScalar: clientEphemeral.scalar,
      clientRandom: clientRandom,
      notifyReply: replyBody,
      finishedReply: finishedReply,
    );
    expect(derived, expectedSessionKey);

    // Wrong account rejects certificate.
    expect(
      () => verifyCredential(
        credential: credential,
        anchorPem: ca.certPem,
        uid: 'other-user',
        peerType: 14,
        serverPublic: serverPub,
        clientPublic: clientPub,
      ),
      throwsFormatException,
    );
    // Wrong device type rejects certificate.
    expect(
      () => verifyCredential(
        credential: credential,
        anchorPem: ca.certPem,
        uid: uid,
        peerType: 1,
        serverPublic: serverPub,
        clientPublic: clientPub,
      ),
      throwsFormatException,
    );
    // Tampered credential rejects.
    final badCredential = Uint8List.fromList(credential)
      ..[credential.length - 1] ^= 1;
    expect(
      () => verifyCredential(
        credential: badCredential,
        anchorPem: ca.certPem,
        uid: uid,
        peerType: 14,
        serverPublic: serverPub,
        clientPublic: clientPub,
      ),
      throwsA(anything),
    );
  });
}
