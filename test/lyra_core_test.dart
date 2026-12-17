import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/lyra/kcp.dart';
import 'package:hyperconnect_flutter/src/lyra/negotiation_transport.dart';

void main() {
  group('negotiation transport', () {
    test('reorders fragments and ignores duplicates', () {
      final sent = <Uint8List>[];
      var clock = DateTime(2026);
      final t = NegotiationTransport((d) => sent.add(d), now: () => clock);
      final tail = wirePacket(81, 0, 1, 0, 'world'.codeUnits);
      t.ingest(tail);
      t.ingest(tail);
      expect(t.takeMessage(), isNull);
      final head = wirePacket(81, 0, 0, 0, 'hello '.codeUnits);
      head[5] = 1;
      t.ingest(head);
      expect(String.fromCharCodes(t.takeMessage()!), 'hello world');
      expect(t.takeMessage(), isNull);
      clock = clock.add(const Duration(seconds: 1));
    });

    test('roundtrip large message and retransmission until ack', () {
      var clock = DateTime(2026);
      late NegotiationTransport a;
      late NegotiationTransport b;
      var dropNext = false;
      a = NegotiationTransport((d) {
        if (dropNext) {
          dropNext = false;
          return;
        }
        b.ingest(d);
      }, now: () => clock);
      b = NegotiationTransport((d) => a.ingest(d), now: () => clock);
      final body = Uint8List.fromList(List.generate(3000, (i) => i % 251));
      a.sendBody(body);
      expect(b.takeMessage(), body);
      expect(a.unackedElapsed(), isNull);
      // Drop the next send, then force a retransmission after 350ms.
      dropNext = true;
      a.sendBody('again'.codeUnits);
      expect(b.takeMessage(), isNull);
      expect(a.unackedElapsed(), isNotNull);
      clock = clock.add(const Duration(milliseconds: 400));
      a.flush();
      expect(String.fromCharCodes(b.takeMessage()!), 'again');
      expect(a.unackedElapsed(), isNull);
    });

    test('ping and pong keep peer activity fresh', () {
      var clock = DateTime(2026);
      final sentA = <Uint8List>[];
      final sentB = <Uint8List>[];
      final a = NegotiationTransport(sentA.add, now: () => clock);
      final b = NegotiationTransport(sentB.add, now: () => clock);
      a.ping();
      final ping = wireSegments(sentA.single)!.single;
      expect(ping.command, 83);
      clock = clock.add(const Duration(seconds: 1));
      b.ingest(sentA.single);
      final pong = wireSegments(sentB.single)!.single;
      expect(pong.command, 84);
      final before = a.lastPeerActivity;
      clock = clock.add(const Duration(seconds: 1));
      a.ingest(sentB.single);
      expect(a.lastPeerActivity.isAfter(before), isTrue);
    });

    test('segments reject truncation and mismatched fragments', () {
      final packet = wirePacket(81, 123, 0, 0, 'test'.codeUnits);
      expect(wireSegments(packet)!.single.timestamp, 123);
      for (var n = 0; n < packet.length; n++) {
        expect(wireSegments(packet.sublist(0, n)), isNull);
      }
      final t = NegotiationTransport((_) {});
      final first = wirePacket(81, 0, 0, 0, [1]);
      first[5] = 2;
      t.ingest(first);
      expect(
        () => t.ingest(wirePacket(81, 0, 1, 0, [2])),
        throwsFormatException,
      );
    });
  });

  group('kcp', () {
    test('fragmented message roundtrip with ack and window release', () {
      var clock = 0;
      final aToB = <Uint8List>[];
      final bToA = <Uint8List>[];
      late Kcp a;
      late Kcp b;
      a = Kcp(0x12345678, aToB.add)..setNodelay(true, 20, 2, true);
      a
        ..setWndSize(32, 128)
        ..setMtu(1400);
      b = Kcp(0x12345678, bToA.add)..setNodelay(true, 20, 2, true);
      b
        ..setWndSize(32, 128)
        ..setMtu(1400);

      void pump() {
        for (var round = 0; round < 200; round++) {
          clock += 20;
          a.update(clock);
          b.update(clock);
          a.flush();
          b.flush();
          while (aToB.isNotEmpty) {
            b.input(aToB.removeAt(0));
          }
          while (bToA.isNotEmpty) {
            a.input(bToA.removeAt(0));
          }
          if (a.waitSnd == 0 && aToB.isEmpty && bToA.isEmpty) break;
        }
      }

      final message = Uint8List.fromList(List.generate(5000, (i) => i % 251));
      a.send(message);
      pump();
      expect(a.waitSnd, 0);
      expect(b.peekSize(), 5000);
      expect(b.recv(), message);
      expect(aToB, isEmpty);
      expect(bToA, isEmpty);
    });

    test('retransmits dropped datagrams after rto', () {
      var clock = 0;
      final aToB = <Uint8List>[];
      final bToA = <Uint8List>[];
      late Kcp a;
      late Kcp b;
      a = Kcp(0x12345678, aToB.add)..setNodelay(true, 20, 2, true);
      a
        ..setWndSize(32, 128)
        ..setMtu(1400);
      b = Kcp(0x12345678, bToA.add)..setNodelay(true, 20, 2, true);
      b
        ..setWndSize(32, 128)
        ..setMtu(1400);
      a.send('hello kcp'.codeUnits);
      a.update(clock);
      a.flush();
      expect(aToB.length, 1);
      // Drop the first datagram.
      aToB.clear();
      for (var i = 0; i < 30 && a.waitSnd != 0; i++) {
        clock += 20;
        a.update(clock);
        a.flush();
        while (aToB.isNotEmpty) {
          b.input(aToB.removeAt(0));
        }
        b.update(clock);
        b.flush();
        while (bToA.isNotEmpty) {
          a.input(bToA.removeAt(0));
        }
      }
      expect(a.waitSnd, 0);
      expect(String.fromCharCodes(b.recv()!), 'hello kcp');
    });

    test('multiple messages queue and arrive in order', () {
      var clock = 0;
      final aToB = <Uint8List>[];
      final bToA = <Uint8List>[];
      final a = Kcp(0x12345678, aToB.add)..setNodelay(true, 20, 2, true);
      a
        ..setWndSize(32, 128)
        ..setMtu(1400);
      final b = Kcp(0x12345678, bToA.add)..setNodelay(true, 20, 2, true);
      b
        ..setWndSize(32, 128)
        ..setMtu(1400);
      for (var i = 0; i < 10; i++) {
        a.send('message-$i'.codeUnits);
      }
      final received = <String>[];
      for (var round = 0; round < 100 && received.length < 10; round++) {
        clock += 20;
        a.update(clock);
        b.update(clock);
        a.flush();
        b.flush();
        while (aToB.isNotEmpty) {
          b.input(aToB.removeAt(0));
        }
        b.update(clock);
        b.flush();
        while (bToA.isNotEmpty) {
          a.input(bToA.removeAt(0));
        }
        while (b.peekSize() != null) {
          received.add(String.fromCharCodes(b.recv()!));
        }
      }
      expect(received, List.generate(10, (i) => 'message-$i'));
    });
  });
}
