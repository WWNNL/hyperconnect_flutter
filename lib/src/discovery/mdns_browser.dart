import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/address.dart';
import '../core/bytes.dart';
import 'advertisement.dart';
import 'dns_codec.dart';
import 'endpoint_cache.dart';
import 'interfaces.dart';

const String mdnsGroupAddress = '224.0.0.251';
const int mdnsPort = 5353;

const List<String> mdnsQueryServices = [
  '_lyra-mdns._udp.local',
  '_adb-tls-connect._tcp.local',
  '_adb-tls-pairing._tcp.local',
];

class MdnsDatagram {
  final Uint8List data;
  final String srcIp;
  const MdnsDatagram(this.data, this.srcIp);
}

abstract class MdnsTransport {
  Future<void> joinMulticast(InternetAddress group, NetworkInterface? iface);
  void send(Uint8List data, InternetAddress dest, int port, {NetworkInterface? iface});
  Stream<MdnsDatagram> get inbound;
  Future<void> close();
}

class RawMdnsTransport implements MdnsTransport {
  final RawDatagramSocket socket;
  final _controller = StreamController<MdnsDatagram>.broadcast();
  StreamSubscription<RawSocketEvent>? _subscription;

  RawMdnsTransport._(this.socket) {
    _subscription = socket.listen((event) {
      if (event == RawSocketEvent.read) {
        while (true) {
          final datagram = socket.receive();
          if (datagram == null) break;
          if (!_controller.isClosed) {
            _controller.add(MdnsDatagram(datagram.data, datagram.address.address));
          }
        }
      }
    });
  }

  static Future<RawMdnsTransport> create() async {
    RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        mdnsPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows,
      );
    } catch (_) {
      socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
    }
    return RawMdnsTransport._(socket);
  }

  @override
  Future<void> joinMulticast(InternetAddress group, NetworkInterface? iface) async {
    try {
      if (iface != null) {
        socket.joinMulticast(group, iface);
      } else {
        socket.joinMulticast(group);
      }
    } catch (_) {}
  }

  @override
  void send(Uint8List data, InternetAddress dest, int port, {NetworkInterface? iface}) {
    try {
      if (iface != null) {
        socket.multicastInterface = iface;
      }
      socket.send(data, dest, port);
    } catch (_) {}
  }

  @override
  Stream<MdnsDatagram> get inbound => _controller.stream;

  @override
  Future<void> close() async {
    await _subscription?.cancel();
    socket.close();
    await _controller.close();
  }
}

class AdbServiceEndpoints {
  final List<HostPort> connect;
  final List<HostPort> pairing;
  const AdbServiceEndpoints({this.connect = const [], this.pairing = const []});

  @override
  String toString() => 'AdbServiceEndpoints(connect=$connect, pairing=$pairing)';
}

class MdnsBrowser {
  MdnsTransport? _transport;
  StreamSubscription<MdnsDatagram>? _subscription;
  Timer? _timer;
  final Future<List<LanInterface>> Function() _interfaceProvider;
  final DateTime Function() _now;

  final Duration queryInterval;
  final Duration endpointTtl;
  final Duration adbTtl;

  final Map<String, DiscoveredEndpoint> _endpoints = {};
  final Map<String, ({HostPort addr, DateTime seen})> _adbConnect = {};
  final Map<String, ({HostPort addr, DateTime seen})> _adbPairing = {};
  final List<String> _unicastPeers = [];
  final List<String> _localAddresses = [];

  MdnsBrowser({
    MdnsTransport? transport,
    Future<List<LanInterface>> Function()? interfaceProvider,
    DateTime Function()? now,
    this.queryInterval = const Duration(seconds: 4),
    this.endpointTtl = const Duration(seconds: 20),
    this.adbTtl = const Duration(seconds: 30),
  })  : _transport = transport,
        _interfaceProvider = interfaceProvider ?? listUsableIpv4Interfaces,
        _now = now ?? DateTime.now;

  void setUnicastPeers(List<String> peers) {
    _unicastPeers
      ..clear()
      ..addAll(peers);
  }

  Future<void> start({bool autoTick = true}) async {
    _transport ??= await RawMdnsTransport.create();
    final transport = _transport!;
    _subscription ??= transport.inbound.listen((d) {
      if (!isLocalAddress(d.srcIp)) {
        ingestPacket(d.data, d.srcIp);
      }
    });
    try {
      await sendQuery();
    } catch (_) {}
    if (autoTick) {
      _timer ??= Timer.periodic(queryInterval, (_) async {
        try {
          await sendQuery();
        } catch (_) {}
        endpoints();
        adbEndpoints();
      });
    }
  }

  bool isLocalAddress(String ip) {
    final addr = InternetAddress.tryParse(ip);
    if (addr == null) return false;
    if (addr.isLoopback || addr.rawAddress.every((b) => b == 0)) return true;
    if (addr.type == InternetAddressType.IPv6) return false;
    return _localAddresses.contains(addr.address);
  }

  Future<void> sendQuery() async {
    final transport = _transport;
    if (transport == null) return;
    final interfaces = await _interfaceProvider();
    _localAddresses
      ..clear()
      ..addAll(interfaces.map((i) => i.address.address));
    final group = InternetAddress(mdnsGroupAddress);
    for (final iface in interfaces) {
      await transport.joinMulticast(group, iface.networkInterface);
    }
    final mcastPackets = [
      for (final s in mdnsQueryServices) buildPtrQuery(s),
    ];
    final ucastPackets = [
      for (final s in mdnsQueryServices) buildPtrQuery(s, unicastResponse: true),
    ];
    for (final iface in interfaces) {
      for (final packet in mcastPackets) {
        transport.send(packet, group, mdnsPort, iface: iface.networkInterface);
      }
    }
    final probed = <String>[];
    for (final rawIp in _unicastPeers) {
      final addr = InternetAddress.tryParse(rawIp.trim());
      if (addr == null || addr.type != InternetAddressType.IPv4) continue;
      if (isLocalAddress(addr.address) || probed.contains(addr.address)) continue;
      probed.add(addr.address);
      for (final packet in ucastPackets) {
        transport.send(packet, addr, mdnsPort);
      }
    }
  }

  void ingestPacket(Uint8List data, String srcIp) {
    final response = parseDnsResponse(data);
    if (response == null) return;
    final now = _now();
    for (final entry in response.srvRecords.entries) {
      final instance = entry.key;
      final srv = entry.value;
      if (srv.port == 0) continue;
      final ip = response.aRecords[srv.target] ?? srcIp;
      final parsedIp = InternetAddress.tryParse(ip);
      if (parsedIp == null || parsedIp.type != InternetAddressType.IPv4) continue;
      final addr = HostPort(parsedIp, srv.port);
      if (isLocalAddress(ip)) continue;
      if (instance.contains('._adb-tls-connect._tcp')) {
        _adbConnect[instance] = (addr: addr, seen: now);
      } else if (instance.contains('._adb-tls-pairing._tcp')) {
        _adbPairing[instance] = (addr: addr, seen: now);
      }
    }
    for (final txt in response.txtRecords) {
      if (!txt.owner.contains('_lyra-mdns._udp')) continue;
      String? appData;
      for (final s in txt.strings) {
        if (s.startsWith('AppData=')) {
          appData = s.substring('AppData='.length);
          break;
        }
      }
      if (appData == null) continue;
      final Advertisement ad;
      try {
        ad = Advertisement.parse(base64.decode(appData));
      } catch (_) {
        continue;
      }
      final kcpPort = ad.kcpPort;
      if (kcpPort == null || kcpPort == 0) continue;
      final srv = response.srvRecords[txt.owner];
      String? ip;
      if (srv != null) {
        ip = response.aRecords[srv.target];
      }
      ip ??= srcIp;
      final parsedIp = InternetAddress.tryParse(ip);
      if (parsedIp == null || parsedIp.type != InternetAddressType.IPv4) continue;
      if (isLocalAddress(ip)) continue;
      final deviceIdHex = hexLower(ad.deviceId);
      final model = ad.model != null && !ad.model!.codeUnits.any(_isControl)
          ? ad.model
          : null;
      _endpoints[deviceIdHex] = DiscoveredEndpoint(
        addr: HostPort(parsedIp, kcpPort),
        deviceIdHex: deviceIdHex,
        deviceType: ad.deviceType,
        model: model,
        lastSeen: now,
      );
    }
  }

  static bool _isControl(int c) => c < 0x20 || c == 0x7f || (c >= 0x80 && c <= 0x9f);

  List<DiscoveredEndpoint> endpoints() {
    final now = _now();
    _endpoints.removeWhere((_, ep) => now.difference(ep.lastSeen) >= endpointTtl);
    final list = _endpoints.values.toList()
      ..sort((a, b) => a.addr.toString().compareTo(b.addr.toString()));
    return list;
  }

  AdbServiceEndpoints adbEndpoints() {
    final now = _now();
    _adbConnect.removeWhere((_, v) => now.difference(v.seen) >= adbTtl);
    _adbPairing.removeWhere((_, v) => now.difference(v.seen) >= adbTtl);
    final connect = <HostPort>[];
    for (final v in _adbConnect.values) {
      if (!connect.contains(v.addr)) connect.add(v.addr);
    }
    final pairing = <HostPort>[];
    for (final v in _adbPairing.values) {
      if (!pairing.contains(v.addr)) pairing.add(v.addr);
    }
    return AdbServiceEndpoints(connect: connect, pairing: pairing);
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _subscription?.cancel();
    _subscription = null;
    await _transport?.close();
    _transport = null;
  }
}
