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

const List<String> mdnsQueryServices = ['_lyra-mdns._udp.local'];

class MdnsDatagram {
  final Uint8List data;
  final String srcIp;
  const MdnsDatagram(this.data, this.srcIp);
}

abstract class MdnsTransport {
  Future<void> joinMulticast(InternetAddress group, NetworkInterface? iface);
  void send(
    Uint8List data,
    InternetAddress dest,
    int port, {
    NetworkInterface? iface,
  });
  Stream<MdnsDatagram> get inbound;
  Future<void> close();
}

class RawMdnsTransport implements MdnsTransport {
  final _controller = StreamController<MdnsDatagram>.broadcast();
  final Map<String, RawDatagramSocket> _ifaceSockets = {};
  final Map<String, StreamSubscription<RawSocketEvent>> _ifaceSubs = {};
  RawDatagramSocket? _receiveSocket;
  StreamSubscription<RawSocketEvent>? _receiveSub;
  RawDatagramSocket? _fallbackSocket;
  StreamSubscription<RawSocketEvent>? _fallbackSub;
  bool _closed = false;

  RawMdnsTransport._();

  static Future<RawDatagramSocket?> _bind(InternetAddress address) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(
        address,
        mdnsPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows,
      );
    } catch (_) {}
    if (socket == null) {
      try {
        socket = await RawDatagramSocket.bind(
          address,
          mdnsPort,
          reuseAddress: true,
          reusePort: false,
        );
      } catch (_) {}
    }
    return socket;
  }

  StreamSubscription<RawSocketEvent> _listenSocket(RawDatagramSocket socket) {
    return socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      while (true) {
        final datagram = socket.receive();
        if (datagram == null) break;
        if (!_controller.isClosed) {
          _controller.add(
            MdnsDatagram(datagram.data, datagram.address.address),
          );
        }
      }
    }, onError: (_) {});
  }

  static Future<RawMdnsTransport> create() async {
    final transport = RawMdnsTransport._();
    // Ephemeral fallback socket for unicast traffic when no usable LAN
    // interfaces are available. Per-interface sockets are created lazily on
    // joinMulticast so multicast queries actually leave through the right NIC.
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      transport._fallbackSocket = socket;
      transport._fallbackSub = transport._listenSocket(socket);
    } catch (_) {}
    return transport;
  }

  @override
  Future<void> joinMulticast(
    InternetAddress group,
    NetworkInterface? iface,
  ) async {
    if (_closed) return;
    if (iface == null) {
      final fallback = _fallbackSocket;
      if (fallback != null) {
        try {
          fallback.joinMulticast(group);
        } catch (_) {}
      }
      return;
    }
    // Multicast packets only reach sockets bound to the wildcard address;
    // a socket pinned to one interface's unicast IP silently misses them on
    // macOS. Keep a wildcard receiver joined per interface, and keep the
    // per-interface socket for sending and unicast QU responses.
    if (_receiveSocket == null) {
      final receiver = await _bind(InternetAddress.anyIPv4);
      if (receiver != null) {
        _receiveSocket = receiver;
        _receiveSub = _listenSocket(receiver);
      }
    }
    final receiver = _receiveSocket;
    if (receiver != null) {
      try {
        receiver.joinMulticast(group, iface);
      } catch (_) {}
    }
    var socket = _ifaceSockets[iface.name];
    if (socket == null) {
      InternetAddress? local;
      for (final addr in iface.addresses) {
        if (isUsableLanIpv4(addr)) {
          local = addr;
          break;
        }
      }
      if (local == null) {
        for (final addr in iface.addresses) {
          if (addr.type == InternetAddressType.IPv4) {
            local = addr;
            break;
          }
        }
      }
      if (local == null) return;
      socket = await _bind(local);
      if (socket == null) return;
      try {
        socket.multicastLoopback = true;
      } catch (_) {}
      _ifaceSockets[iface.name] = socket;
      _ifaceSubs[iface.name] = _listenSocket(socket);
    }
    if (receiver == null) {
      try {
        socket.joinMulticast(group, iface);
      } catch (_) {}
    }
  }

  @override
  void send(
    Uint8List data,
    InternetAddress dest,
    int port, {
    NetworkInterface? iface,
  }) {
    if (_closed) return;
    final targets = <RawDatagramSocket>[];
    if (iface != null) {
      final socket = _ifaceSockets[iface.name];
      if (socket != null) targets.add(socket);
    }
    if (targets.isEmpty) targets.addAll(_ifaceSockets.values);
    if (targets.isEmpty) {
      final fallback = _fallbackSocket;
      if (fallback != null) targets.add(fallback);
    }
    for (final socket in targets.toSet()) {
      try {
        socket.send(data, dest, port);
      } catch (_) {}
    }
  }

  @override
  Stream<MdnsDatagram> get inbound => _controller.stream;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final sub in _ifaceSubs.values) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    _ifaceSubs.clear();
    for (final socket in _ifaceSockets.values) {
      try {
        socket.close();
      } catch (_) {}
    }
    _ifaceSockets.clear();
    try {
      await _receiveSub?.cancel();
    } catch (_) {}
    _receiveSub = null;
    try {
      _receiveSocket?.close();
    } catch (_) {}
    _receiveSocket = null;
    try {
      await _fallbackSub?.cancel();
    } catch (_) {}
    _fallbackSub = null;
    try {
      _fallbackSocket?.close();
    } catch (_) {}
    _fallbackSocket = null;
    await _controller.close();
  }
}

class MdnsBrowser {
  MdnsTransport? _transport;
  StreamSubscription<MdnsDatagram>? _subscription;
  Timer? _timer;
  final Future<List<LanInterface>> Function() _interfaceProvider;
  final DateTime Function() _now;

  final Duration queryInterval;
  final Duration endpointTtl;
  final Duration subnetScanInterval;

  final Map<String, DiscoveredEndpoint> _endpoints = {};
  final List<String> _unicastPeers = [];
  final List<String> _localAddresses = [];
  DateTime? _lastSubnetScan;

  MdnsBrowser({
    MdnsTransport? transport,
    Future<List<LanInterface>> Function()? interfaceProvider,
    DateTime Function()? now,
    this.queryInterval = const Duration(seconds: 4),
    this.endpointTtl = const Duration(seconds: 20),
    this.subnetScanInterval = const Duration(seconds: 10),
  }) : _transport = transport,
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
      await sendQuery(scanSubnets: true);
    } catch (_) {}
    if (autoTick) {
      _timer ??= Timer.periodic(queryInterval, (_) async {
        try {
          await sendQuery(scanSubnets: true);
        } catch (_) {}
        endpoints();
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

  NetworkInterface? _interfaceForIpv4(
    List<LanInterface> interfaces,
    String ip,
  ) {
    for (final iface in interfaces) {
      final o = iface.address.rawAddress;
      if (o.length != 4) continue;
      final prefix = '${o[0]}.${o[1]}.${o[2]}.';
      if (ip.startsWith(prefix)) return iface.networkInterface;
    }
    return null;
  }

  Future<void> sendQuery({
    bool scanSubnets = false,
    bool forceScan = false,
  }) async {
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
    final mcastPackets = [for (final s in mdnsQueryServices) buildPtrQuery(s)];
    final ucastPackets = [
      for (final s in mdnsQueryServices)
        buildPtrQuery(s, unicastResponse: true),
    ];
    for (final iface in interfaces) {
      for (final packet in mcastPackets) {
        transport.send(packet, group, mdnsPort, iface: iface.networkInterface);
      }
    }
    if (scanSubnets && interfaces.isNotEmpty) {
      final now = _now();
      final due =
          forceScan ||
          _lastSubnetScan == null ||
          now.difference(_lastSubnetScan!) >= subnetScanInterval;
      if (due) {
        _lastSubnetScan = now;
        // Actively probe every host (/24) of every usable NIC. Unicast QU
        // queries work even when multicast is blocked or binds fail.
        for (final iface in interfaces) {
          final o = iface.address.rawAddress;
          if (o.length != 4) continue;
          final prefix = '${o[0]}.${o[1]}.${o[2]}';
          for (var host = 1; host <= 254; host++) {
            final ip = '$prefix.$host';
            if (isLocalAddress(ip)) continue;
            final addr = InternetAddress.tryParse(ip);
            if (addr == null) continue;
            for (final packet in ucastPackets) {
              transport.send(
                packet,
                addr,
                mdnsPort,
                iface: iface.networkInterface,
              );
            }
          }
        }
      }
    }
    final probed = <String>{};
    for (final rawIp in _unicastPeers) {
      final addr = InternetAddress.tryParse(rawIp.trim());
      if (addr == null || addr.type != InternetAddressType.IPv4) continue;
      if (isLocalAddress(addr.address) || !probed.add(addr.address)) continue;
      final iface = _interfaceForIpv4(interfaces, addr.address);
      for (final packet in ucastPackets) {
        transport.send(packet, addr, mdnsPort, iface: iface);
      }
    }
  }

  void ingestPacket(Uint8List data, String srcIp) {
    final response = parseDnsResponse(data);
    if (response == null) return;
    final now = _now();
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
      if (parsedIp == null || parsedIp.type != InternetAddressType.IPv4)
        continue;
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

  static bool _isControl(int c) =>
      c < 0x20 || c == 0x7f || (c >= 0x80 && c <= 0x9f);

  List<DiscoveredEndpoint> endpoints() {
    final now = _now();
    _endpoints.removeWhere(
      (_, ep) => now.difference(ep.lastSeen) >= endpointTtl,
    );
    final list = _endpoints.values.toList()
      ..sort((a, b) => a.addr.toString().compareTo(b.addr.toString()));
    return list;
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
