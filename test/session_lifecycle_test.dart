import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/account/account_client.dart';
import 'package:hyperconnect_flutter/src/core/address.dart';
import 'package:hyperconnect_flutter/src/lyra/negotiation_transport.dart';
import 'package:hyperconnect_flutter/src/lyra/session.dart';
import 'package:hyperconnect_flutter/src/lyra/udp.dart';
import 'package:hyperconnect_flutter/src/transfer/share_queue.dart';

import 'test_support_shim.dart' show TestSupport;

class FakeUdpSocket implements UdpSocketLike {
  @override
  final InternetAddress localAddress = InternetAddress.loopbackIPv4;
  @override
  int localPort = 40000;
  final _controller = StreamController<UdpPacket>.broadcast();
  final List<Uint8List> sent = [];
  bool closed = false;

  @override
  void send(Uint8List data, InternetAddress host, int port) => sent.add(data);

  @override
  Stream<UdpPacket> get incoming => _controller.stream;

  @override
  Future<void> close() async {
    closed = true;
    await _controller.close();
  }
}

SessionConfig dummyConfig() {
  final key = TestSupport.newKey();
  return SessionConfig(
    dataDir: '/tmp/unused',
    receiveDir: '/tmp/unused',
    session: const AccountSession(
      userId: '10086',
      cUserId: 'c',
      ssecurity: 'c2VjcmV0',
      serviceToken: 'token',
    ),
    deviceName: 'test',
    devicePrivateScalar: key.scalar,
    deviceCertDer: Uint8List(0),
    lv2CertPemBytes: Uint8List(0),
    didBytes: Uint8List.fromList([1, 2, 3, 4]),
  );
}

void main() {
  test('session authenticates within timeout and aborts cleanly', () async {
    final socket = FakeUdpSocket();
    final session = LyraSession(
      config: dummyConfig(),
      target: HostPort(InternetAddress('192.168.1.8'), 45537),
      shareQueue: ShareQueue(),
      timings: const SessionTimings(
        authTimeout: Duration(milliseconds: 80),
        tick: Duration(milliseconds: 10),
        clipboardScan: Duration(seconds: 10),
        shareScan: Duration(seconds: 10),
      ),
      onEvent: (_) {},
      socketFactory: (addr, port) async => socket,
    );
    final sw = Stopwatch()..start();
    await expectLater(
      session.run(),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'Phone authentication timed out',
        ),
      ),
    );
    sw.stop();
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(60));
    expect(socket.closed, isTrue);
    // Request frame was actually sent through the socket.
    expect(socket.sent, isNotEmpty);
    final firstSegment = wireSegments(socket.sent.first)!.first;
    expect(firstSegment.command, 81);
    expect(firstSegment.body[0], 9);
  });

  test('stop() ends a running session loop', () async {
    final socket = FakeUdpSocket();
    final session = LyraSession(
      config: dummyConfig(),
      target: HostPort(InternetAddress('192.168.1.8'), 45537),
      shareQueue: ShareQueue(),
      timings: const SessionTimings(
        authTimeout: Duration(seconds: 30),
        tick: Duration(milliseconds: 10),
      ),
      onEvent: (_) {},
      socketFactory: (addr, port) async => socket,
    );
    final future = session.run();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    session.stop();
    await future.timeout(const Duration(seconds: 2));
    expect(socket.closed, isTrue);
  });
}
