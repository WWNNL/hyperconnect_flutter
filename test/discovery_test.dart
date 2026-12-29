import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/address.dart';
import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/discovery/advertisement.dart';
import 'package:hyperconnect_flutter/src/discovery/dns_codec.dart';
import 'package:hyperconnect_flutter/src/discovery/endpoint_cache.dart';
import 'package:hyperconnect_flutter/src/discovery/interfaces.dart';
import 'package:hyperconnect_flutter/src/discovery/mdns_browser.dart';

class FakeTransport implements MdnsTransport {
  final _controller = StreamController<MdnsDatagram>.broadcast();
  final sent = <({Uint8List data, String dest, int port})>[];
  final joined = <String>[];

  @override
  Future<void> joinMulticast(
    InternetAddress group,
    NetworkInterface? iface,
  ) async {
    joined.add(group.address);
  }

  @override
  void send(
    Uint8List data,
    InternetAddress dest,
    int port, {
    NetworkInterface? iface,
  }) {
    sent.add((data: data, dest: dest.address, port: port));
  }

  @override
  Stream<MdnsDatagram> get inbound => _controller.stream;

  @override
  Future<void> close() async {}
}

List<int> srvAndAPacket(String instance, String host, List<int> ip, int port) {
  final pkt = <int>[0, 0, 0x84, 0, 0, 0, 0, 2, 0, 0, 0, 0];
  pkt.addAll(encodeDnsName(instance));
  pkt.addAll([0x00, 0x21, 0x00, 0x01]);
  pkt.addAll([0, 0, 0, 120]);
  final target = encodeDnsName(host);
  final rdlen = 6 + target.length;
  pkt.addAll([rdlen >> 8, rdlen & 0xff]);
  pkt.addAll([0, 0, 0, 0]);
  pkt.addAll([port >> 8, port & 0xff]);
  pkt.addAll(target);
  pkt.addAll(encodeDnsName(host));
  pkt.addAll([0x00, 0x01, 0x00, 0x01]);
  pkt.addAll([0, 0, 0, 120]);
  pkt.addAll([0, 4, ...ip]);
  return pkt;
}

Uint8List txtRecordPacket(
  String owner,
  List<String> txt,
  String host,
  List<int> ip,
) {
  final b = BytesBuilder();
  b.add([0, 0, 0x84, 0, 0, 0, 0, 3, 0, 0, 0, 0]);
  // SRV for owner -> host
  b.add(encodeDnsName(owner));
  b.add([0x00, 0x21, 0x00, 0x01, 0, 0, 0, 120]);
  final target = encodeDnsName(host);
  final srvLen = 6 + target.length;
  b.add([srvLen >> 8, srvLen & 0xff, 0, 0, 0, 0, 0x12, 0x34]);
  b.add(target);
  // TXT
  b.add(encodeDnsName(owner));
  b.add([0x00, 0x10, 0x00, 0x01, 0, 0, 0, 120]);
  final txtData = <int>[];
  for (final s in txt) {
    final bytes = utf8.encode(s);
    txtData.add(bytes.length);
    txtData.addAll(bytes);
  }
  b.add([txtData.length >> 8, txtData.length & 0xff]);
  b.add(txtData);
  // A for host
  b.add(encodeDnsName(host));
  b.add([0x00, 0x01, 0x00, 0x01, 0, 0, 0, 120, 0, 4, ...ip]);
  return b.toBytes();
}

void main() {
  test('advertisement parses synthetic phone and rejects truncation', () {
    final value = [
      0,
      0,
      1,
      1,
      2,
      3,
      4,
      10,
      3,
      1,
      0x12,
      0x34,
      2,
      4,
      84,
      101,
      115,
      116,
    ];
    final parsed = Advertisement.parse(value);
    expect(parsed.kcpPort, 0x1234);
    expect(parsed.model, 'Test');
    expect(parsed.deviceId, [1, 2, 3, 4]);
    for (var end = 0; end < 7; end++) {
      expect(
        () => Advertisement.parse(value.sublist(0, end)),
        throwsFormatException,
      );
    }
    final encrypted = List<int>.from(value)..[1] = 8;
    expect(Advertisement.parse(encrypted).model, isNull);
    expect(
      () => Advertisement.parse([0, 7, 1, 1, 2, 3, 4]),
      throwsFormatException,
    );
    expect(
      () => Advertisement.parse([0, 0, 1, 1, 2, 3, 4, 10, 2, 1, 3]),
      throwsFormatException,
    );
    expect(
      () => Advertisement.parse([0, 0, 1, 1, 2, 3, 4, 2, 1, 0xff]),
      throwsFormatException,
    );
    expect(
      () => Advertisement.parse([0, 0, 1, 1, 2, 3, 4, 2, 1, 0]),
      throwsFormatException,
    );
  });

  test('filters TUN and builds single-question PTR queries with QU bit', () {
    expect(isUsableLanIpv4(InternetAddress('198.18.0.1')), isFalse);
    expect(isUsableLanIpv4(InternetAddress('198.19.255.254')), isFalse);
    expect(isUsableLanIpv4(InternetAddress('169.254.1.5')), isFalse);
    expect(isUsableLanIpv4(InternetAddress('127.0.0.1')), isFalse);
    expect(isUsableLanIpv4(InternetAddress('192.168.1.12')), isTrue);
    expect(isUsableLanIpv4(InternetAddress('10.0.0.2')), isTrue);
    expect(
      sameSubnet24(
        InternetAddress('192.168.1.10'),
        InternetAddress('192.168.1.200'),
      ),
      isTrue,
    );
    expect(
      sameSubnet24(
        InternetAddress('192.168.1.10'),
        InternetAddress('192.168.2.20'),
      ),
      isFalse,
    );
    final pkt = buildPtrQuery('_lyra-mdns._udp.local');
    expect(readU16be(pkt, 4), 1);
    expect(pkt.sublist(pkt.length - 2), [0x00, 0x01]);
    final qu = buildPtrQuery('_lyra-mdns._udp.local', unicastResponse: true);
    expect(qu.sublist(qu.length - 2), [0x80, 0x01]);
  });

  test('discovers Lyra device from TXT AppData and expires after 20s', () {
    var clock = DateTime(2026, 1, 1, 12);
    final browser = MdnsBrowser(
      transport: FakeTransport(),
      interfaceProvider: () async => const [],
      now: () => clock,
    );
    final adv = [
      0,
      0,
      1,
      1,
      2,
      3,
      4,
      10,
      3,
      1,
      0x12,
      0x34,
      2,
      4,
      84,
      101,
      115,
      116,
    ];
    final packet = txtRecordPacket(
      'myphone._lyra-mdns._udp.local',
      ['AppData=${base64.encode(adv)}'],
      'redmi.local',
      [192, 168, 1, 2],
    );
    browser.ingestPacket(packet, '192.168.1.2');
    final eps = browser.endpoints();
    expect(eps.length, 1);
    expect(eps.first.addr.toString(), '192.168.1.2:4660');
    expect(eps.first.deviceIdHex, '01020304');
    expect(eps.first.model, 'Test');
    clock = clock.add(const Duration(seconds: 21));
    expect(browser.endpoints(), isEmpty);
    browser.stop();
  });

  test('sendQuery emits multicast and QU unicast probes', () async {
    final transport = FakeTransport();
    final browser = MdnsBrowser(
      transport: transport,
      interfaceProvider: () async => [
        LanInterface('eth0', InternetAddress('192.168.1.10'), null),
      ],
    );
    browser.setUnicastPeers(['192.168.1.8', '192.168.1.10']);
    await browser.sendQuery();
    final mcast = transport.sent.where((s) => s.dest == '224.0.0.251').toList();
    final ucast = transport.sent.where((s) => s.dest == '192.168.1.8').toList();
    expect(mcast.length, 1);
    expect(ucast.length, 1);
    expect(transport.sent.any((s) => s.dest == '192.168.1.10'), isFalse);
    expect(ucast.every((s) => s.port == 5353), isTrue);
    expect(
      ucast.every(
        (s) => s.data.sublist(s.data.length - 2).join(',') == '128,1',
      ),
      isTrue,
    );
    await browser.stop();
  });

  test('subnet scan probes every /24 host on all interfaces', () async {
    final transport = FakeTransport();
    var clock = DateTime(2026, 1, 1, 12);
    final browser = MdnsBrowser(
      transport: transport,
      interfaceProvider: () async => [
        LanInterface('eth0', InternetAddress('192.168.1.10'), null),
        LanInterface('wlan0', InternetAddress('192.168.2.20'), null),
      ],
      now: () => clock,
      subnetScanInterval: const Duration(seconds: 10),
    );
    await browser.sendQuery(scanSubnets: true);
    final dests = transport.sent.map((s) => s.dest).toSet();
    expect(dests, contains('192.168.1.1'));
    expect(dests, contains('192.168.1.254'));
    expect(dests, contains('192.168.2.1'));
    expect(dests, contains('192.168.2.254'));
    expect(dests, isNot(contains('192.168.1.10')));
    expect(dests, isNot(contains('192.168.2.20')));
    final probes = transport.sent.where(
      (s) => s.dest.startsWith('192.168.1.') || s.dest.startsWith('192.168.2.'),
    );
    expect(
      probes.every(
        (s) =>
            s.port == 5353 &&
            s.data.sublist(s.data.length - 2).join(',') == '128,1',
      ),
      isTrue,
    );

    // Rate-limited within subnetScanInterval.
    transport.sent.clear();
    await browser.sendQuery(scanSubnets: true);
    expect(
      transport.sent.where((s) => s.dest.startsWith('192.168.1.')),
      isEmpty,
    );
    expect(
      transport.sent.where((s) => s.dest.startsWith('192.168.2.')),
      isEmpty,
    );

    // Re-scans after the interval elapses.
    clock = clock.add(const Duration(seconds: 11));
    await browser.sendQuery(scanSubnets: true);
    expect(transport.sent.any((s) => s.dest == '192.168.1.1'), isTrue);
    expect(transport.sent.any((s) => s.dest == '192.168.2.254'), isTrue);
    await browser.stop();
  });

  test('endpoint cache persists and builds fallback targets', () async {
    final dir = await Directory.systemTemp.createTemp('hc-cache-');
    try {
      final path = '${dir.path}/last-endpoints.json';
      final cached = [
        CachedEndpoint(
          addr: HostPort(InternetAddress('192.168.1.2'), 45537),
          deviceIdHex: '501b74b8',
          deviceType: 1,
          model: 'Noah的REDMI K90 Ultra',
        ),
      ];
      await saveCachedEndpoints(path, cached);
      final loaded = await loadCachedEndpoints(path);
      expect(loaded.length, 1);
      expect(loaded.first.addr.toString(), '192.168.1.2:45537');
      final eps = fallbackEndpointsFromCache(loaded, [
        '192.168.1.8',
      ], DateTime(2026, 1, 1));
      expect(eps.length, 2);
      expect(eps[0].addr.toString(), '192.168.1.8:45537');
      expect(eps[1].addr.toString(), '192.168.1.2:45537');
      expect(eps[0].model, 'Noah的REDMI K90 Ultra');
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
