import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:hyperconnect_flutter/src/core/der.dart';
import 'package:hyperconnect_flutter/src/core/tlv.dart';
import 'package:hyperconnect_flutter/src/core/wire.dart';
import 'package:hyperconnect_flutter/src/lyra/kcp.dart';
import 'package:hyperconnect_flutter/src/lyra/udp.dart';
import 'package:hyperconnect_flutter/src/transfer/file_channel.dart';
import 'package:hyperconnect_flutter/src/transfer/file_offer.dart';
import 'package:hyperconnect_flutter/src/transfer/file_protocol.dart';
import 'package:hyperconnect_flutter/src/transfer/file_stream.dart';
import 'package:hyperconnect_flutter/src/transfer/file_transport.dart';

import 'test_support_shim.dart' show TestSupport;

void main() {
  test('channel control packets parse and roundtrip', () {
    final packet = controlPacket(2, 0, wireInteger(1, 7));
    final parsed = channelControl(packet)!;
    expect(parsed.kind, 2);
    expect(parsed.messageId, 0);
    expect(wireIntegerField(parsed.body, 1), 7);
    final withMsg = controlPacket(3, 5, const [1, 2]);
    expect(channelControl(withMsg)!.messageId, 5);
    final bad = Uint8List.fromList(packet)..[3] = 15;
    expect(() => channelControl(bad), throwsFormatException);
  });

  test('port request/response and binding verification', () {
    final transferKey = List.filled(32, 0x11);
    final userKey = List.filled(32, 0x22);
    final body = Uint8List.fromList([
      ...wireInteger(1, 1),
      ...wireInteger(2, 1),
      ...wireInteger(3, 12345),
      ...wireMessage(4, transferKey),
      ...wireMessage(5, userKey),
    ]);
    final req = portRequestFromControl(
      channelControl(controlPacket(2, 0, body))!,
    );
    expect(req.channelType, 1);
    expect(req.clientId, 1);
    expect(req.token, 12345);
    expect(req.transferKey, transferKey);

    final user = Uint8List.fromList([
      ...wireInteger(1, 5),
      ...wireMessage(
        10,
        Uint8List.fromList([
          ...wireInteger(1, 1),
          ...wireMessage(4, transferKey),
          ...wireMessage(5, userKey),
        ]),
      ),
    ]);
    final binding = PortBinding.fromUserInfo(user);
    binding.verify(req);
    final badKey = Uint8List.fromList(List.filled(32, 0x33));
    final badReq = PortRequest(
      channelType: 1,
      clientId: 1,
      token: 1,
      transferKey: badKey,
      userKey: Uint8List.fromList(userKey),
    );
    expect(() => binding.verify(badReq), throwsFormatException);

    final resp = portResponse(req, 1, 41234);
    final parsed = channelControl(resp)!;
    expect(parsed.kind, 3);
    expect(wireIntegerField(parsed.body, 1), 1);
    expect(wireIntegerField(parsed.body, 2), 1);
    expect(wireIntegerField(parsed.body, 3), 41234);
    expect(wireIntegerField(parsed.body, 5), 1);
  });

  test('incoming channel proof and service negotiation', () {
    final sessionKey = randomBytes(32);
    const uid = '10086';
    final phoneDevice = TestSupport.newKey();
    final challenge = randomBytes(32);
    final proof = Uint8List.fromList([
      ...wireMessage(1, challenge),
      ...wireMessage(
        2,
        derEcdsaSignature(ecdsaSign(phoneDevice.scalar, challenge)),
      ),
    ]);
    final credential = Uint8List.fromList([
      ...wireInteger(1, 2),
      ...wireMessage(3, proof),
    ]);
    final group = Uint8List.fromList([
      ...wireInteger(1, 1),
      ...wireMessage(3, credential),
    ]);
    final iv = randomBytes(12);
    final encrypted = Uint8List.fromList([
      ...iv,
      ...aesGcmEncrypt(sessionKey, iv, group),
    ]);
    final salt = randomBytes(8);
    final feature = Uint8List.fromList([
      ...wireMessage(1, salt),
      ...wireMessage(
        2,
        sha256Bytes([...salt, ...sha256Bytes(utf8.encode(uid))]),
      ),
    ]);
    final sync = Uint8List.fromList([
      ...wireInteger(1, 15000),
      ...wireInteger(2, 48),
      ...wireInteger(3, 1),
      ...wireMessage(4, utf8.encode('com.milink.service:universalClipboard')),
      ...wireMessage(5, feature),
      ...wireMessage(6, encrypted),
    ]);
    final inner = Uint8List.fromList([
      ...wireInteger(1, 5),
      ...wireMessage(6, sync),
    ]);
    final logical = Uint8List.fromList([
      ...wireInteger(1, 3),
      ...wireInteger(2, 0),
      ...wireInteger(3, 777),
      ...wireMessage(5, inner),
    ]);
    final incoming = incomingChannel(
      logical,
      sessionKey,
      phoneDevice.point,
      0,
    )!;
    expect(incoming.peerId, 3);
    expect(incoming.nonce, 777);
    expect(incoming.service, 'com.milink.service:universalClipboard');
    expect(
      () => incomingChannel(logical, sessionKey, TestSupport.newKey().point, 0),
      throwsFormatException,
    );

    // Phone-initiated file share uses its phoneShareService name with dst 0.
    final phoneSync = Uint8List.fromList([
      ...wireInteger(1, 15000),
      ...wireInteger(2, 48),
      ...wireInteger(3, 1),
      ...wireMessage(4, utf8.encode(phoneShareService)),
      ...wireMessage(5, feature),
      ...wireMessage(6, encrypted),
    ]);
    final phoneInner = Uint8List.fromList([
      ...wireInteger(1, 5),
      ...wireMessage(6, phoneSync),
    ]);
    final phoneLogical = Uint8List.fromList([
      ...wireInteger(1, 4),
      ...wireInteger(2, 0),
      ...wireInteger(3, 888),
      ...wireMessage(5, phoneInner),
    ]);
    final phoneIncoming = incomingChannel(
      phoneLogical,
      sessionKey,
      phoneDevice.point,
      0,
    );
    expect(phoneIncoming, isNotNull);
    expect(phoneIncoming!.peerId, 4);
    expect(phoneIncoming.nonce, 888);
    expect(phoneIncoming.service, phoneShareService);

    // Verify reply proof produced by our side.
    final reply = syncReplyForService(
      key32: sessionKey,
      signingScalar: phoneDevice.scalar,
      uid: uid,
      service: phoneShareService,
    );
    final replyFields = wireFields(reply)!;
    expect((replyFields[0] as WireInteger).value, 5);
    final replySync = wireFields((replyFields[1] as WireBytes).value)!;
    expect(
      String.fromCharCodes((replySync[3] as WireBytes).value),
      phoneShareService,
    );
    final replyFeature = wireFields((replySync[4] as WireBytes).value)!;
    final replySalt = (replyFeature[0] as WireBytes).value;
    expect(
      (replyFeature[1] as WireBytes).value,
      sha256Bytes([...replySalt, ...sha256Bytes(utf8.encode(uid))]),
    );
    final enc = (replySync[5] as WireBytes).value;
    final clear = aesGcmDecrypt(
      sessionKey,
      enc.sublist(0, 12),
      enc.sublist(12),
    );
    final clearFields = wireFields(clear)!;
    final cred = wireFields((clearFields[1] as WireBytes).value)!;
    final replyProof = wireFields((cred[1] as WireBytes).value)!;
    final replyChallenge = (replyProof[0] as WireBytes).value;
    final replySig = derEcdsaSignatureDecode(
      (replyProof[1] as WireBytes).value,
    );
    expect(ecdsaVerify(phoneDevice.point, replyChallenge, replySig), isTrue);
  });

  test('FileReceiver accepts manifest and saves streamed file', () async {
    final dir = await Directory.systemTemp.createTemp('hc-recv-');
    final transferKey = randomBytes(32);
    final receiver = await FileReceiver.open(
      local: InternetAddress.loopbackIPv4,
      peer: InternetAddress.loopbackIPv4,
      transferKey: transferKey,
      receiveDirectory: dir.path,
    );
    final phoneUdp = await IoUdpSocket.bind(InternetAddress.loopbackIPv4, 0);
    final started = DateTime.now();
    final phoneKcp = Kcp(0x12345678, (out) {
      phoneUdp.send(out, InternetAddress.loopbackIPv4, receiver.port);
    });
    phoneKcp.setNodelay(true, 20, 2, true);
    phoneKcp.setWndSize(32, 128);
    phoneKcp.setMtu(1400);
    final fromReceiver = <Uint8List>[];
    final sub = phoneUdp.incoming.listen((p) {
      if (p.src.address != InternetAddress.loopbackIPv4.address) return;
      if (p.port != receiver.port) return;
      phoneKcp.input(p.data);
    });
    void pumpPhone() {
      final ms = DateTime.now().difference(started).inMilliseconds;
      phoneKcp.update(ms);
      phoneKcp.flush();
      while (phoneKcp.peekSize() != null) {
        fromReceiver.add(phoneKcp.recv()!);
      }
    }

    Future<void> pumpUntil(String label, bool Function() condition) async {
      var ok = condition();
      for (var i = 0; i < 400 && !ok; i++) {
        pumpPhone();
        await receiver.poll();
        pumpPhone();
        await Future<void>.delayed(const Duration(milliseconds: 2));
        ok = condition();
      }
      expect(ok, isTrue, reason: label);
    }

    try {
      // Client info negotiation.
      final info = Uint8List.fromList([
        ...tlv(3, 0, u32be(1)),
        ...tlv(3, 1, u32be(1)),
        ...tlv(3, 2, u32be(0xff00)),
      ]);
      phoneKcp.send(tlvUnion(0, 0x100, info));
      pumpPhone();
      await pumpUntil('first', () => fromReceiver.isNotEmpty);
      // First message is the negotiation reply, next is the sealed data socket offer.
      await pumpUntil('two', () => fromReceiver.length >= 2);
      expect(tlvFrame(fromReceiver[0]).kind, 0x100);
      expect(tlvFrame(fromReceiver[0]).tag, 4);
      final offerPlain = openBulk(transferKey, fromReceiver[1]);
      final offerFrame = tlvFrame(offerPlain);
      expect((offerFrame.kind, offerFrame.tag), (0x100, 1));
      final offerInner = tlvFrame(tlvNodes(offerFrame.value)!.first.value);
      final offerFields = tlvNodes(offerInner.value)!;
      final port = readU32be(offerFields[3].value, 0);
      final dataKey = offerFields[4].value;
      expect(dataKey.length, 16);

      final tcp = await Socket.connect(InternetAddress.loopbackIPv4, port);
      tcp.listen((_) {});
      // Manifest.
      final manifest = buildShareRequest(
        deviceName: 'phone',
        task: 'synthetic-task',
        files: [
          (name: 'demo.mp4', size: 5, id: 'file_id_0', mime: 'video/mp4'),
        ],
      );
      phoneKcp.send(sealBulk(transferKey, byteMessage(0, manifest)));
      pumpPhone();
      ReceiveManifestInfo? meta;
      await pumpUntil('manifest', () {
        meta ??= receiver.takeManifest();
        return meta != null;
      });
      expect(meta!.firstName, 'demo.mp4');
      expect(meta!.fileCount, 1);
      expect(meta!.totalSize, 5);
      // Stream offer.
      final streamFields = Uint8List.fromList([
        ...tlv(3, 0, u32be(0)),
        ...tlv(3, 1, u32be(1)),
        ...tlv(4, 2, i64be(5)),
        ...tlv(5, 3, utf8.encode('video/mp4')),
        ...tlv(5, 4, utf8.encode('demo.mp4')),
        ...tlv(5, 5, utf8.encode('file_id_0')),
      ]);
      phoneKcp.send(
        sealBulk(transferKey, sdkBytes(tlvUnion(3, 0x100, streamFields))),
      );
      pumpPhone();
      await pumpUntil('progress', () => receiver.takeProgress() != null);
      // Data + end record, then close TCP immediately to verify buffered
      // records are drained before EOF is treated as a completed transfer.
      tcp.add(sealFileRecord(dataKey, 1, 0, utf8.encode('video')));
      tcp.add(sealFileRecord(dataKey, 1, 5, const []));
      await tcp.flush();
      tcp.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      int? saved;
      await pumpUntil('saved', () {
        saved ??= receiver.takeSaved();
        return saved != null;
      });
      expect(saved, 1);
      expect(await File('${dir.path}/demo.mp4').readAsString(), 'video');
      // Completion message delivered to phone (kind 8).
      pumpPhone();
      var sawCompletion = false;
      for (final msg in fromReceiver) {
        try {
          final plain = openBulk(transferKey, msg);
          final frame = tlvFrame(plain);
          if (frame.kind == 0x100 && frame.tag == 1) {
            final inner = tlvFrame(tlvNodes(frame.value)!.first.value);
            if (inner.kind == 0x100 && inner.tag == 2) {
              final assembled = BytesAssembler().push(
                tlvNodes(frame.value)!.first.value,
              );
              if (assembled != null && wireIntegerField(assembled, 1) == 8) {
                sawCompletion = true;
              }
            }
          }
        } catch (_) {}
      }
      expect(sawCompletion, isTrue);
    } finally {
      await sub.cancel();
      await phoneUdp.close();
      await receiver.dispose();
      await dir.delete(recursive: true);
    }
  });

  test('video file MIME types are recognized', () {
    expect(shareMimeForName('clip.mp4'), 'video/mp4');
    expect(shareMimeForName('clip.mov'), 'video/quicktime');
    expect(shareMimeForName('clip.mkv'), 'video/x-matroska');
    expect(shareMimeForName('clip.webm'), 'video/webm');
    expect(shareMimeForName('clip.avi'), 'video/x-msvideo');
  });

  test('share stream result frame marks saved stream', () {
    final packet = streamResult(9);
    final outer = tlvFrame(packet);
    expect((outer.kind, outer.tag), (0x100, 1));
    final outerFields = tlvNodes(outer.value)!;
    expect(outerFields.length, 1);
    expect((outerFields[0].kind, outerFields[0].tag), (5, 0));
    final inner = tlvFrame(outerFields[0].value);
    expect((inner.kind, inner.tag), (0x100, 5));
    final fields = tlvNodes(inner.value)!;
    expect(fields.length, 2);
    expect(fields[0].kind, 3);
    expect(fields[0].tag, 1);
    expect(fields[0].value, u32be(9));
    expect(fields[1].kind, 3);
    expect(fields[1].tag, 2);
    expect(fields[1].value, u32be(1));
  });
}
