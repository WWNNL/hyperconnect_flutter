import 'dart:convert';
import 'dart:io';

import '../core/address.dart';
import '../core/private_store.dart';

class CachedEndpoint {
  final HostPort addr;
  final String deviceIdHex;
  final int deviceType;
  final String? model;

  const CachedEndpoint({
    required this.addr,
    required this.deviceIdHex,
    required this.deviceType,
    this.model,
  });

  Map<String, dynamic> toJson() => {
    'addr': addr.toString(),
    'device_id_hex': deviceIdHex,
    'device_type': deviceType,
    'model': model,
  };

  static CachedEndpoint? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final addrStr = value['addr'];
    final id = value['device_id_hex'];
    final type = value['device_type'];
    if (addrStr is! String || id is! String || type is! int) return null;
    final addr = HostPort.tryParse(addrStr);
    if (addr == null) return null;
    final model = value['model'];
    return CachedEndpoint(
      addr: addr,
      deviceIdHex: id,
      deviceType: type,
      model: model is String ? model : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CachedEndpoint &&
      other.addr == addr &&
      other.deviceIdHex == deviceIdHex &&
      other.deviceType == deviceType &&
      other.model == model;

  @override
  int get hashCode => Object.hash(addr, deviceIdHex, deviceType, model);
}

class DiscoveredEndpoint {
  final HostPort addr;
  final String deviceIdHex;
  final int deviceType;
  final String? model;
  DateTime lastSeen;

  DiscoveredEndpoint({
    required this.addr,
    required this.deviceIdHex,
    required this.deviceType,
    this.model,
    required this.lastSeen,
  });
}

Future<List<CachedEndpoint>> loadCachedEndpoints(String path) async {
  final raw = await readFileStringIfExists(path);
  if (raw == null) return [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return [
      for (final item in decoded)
        if (CachedEndpoint.fromJson(item) case final ep?) ep,
    ];
  } catch (_) {
    return [];
  }
}

Future<void> saveCachedEndpoints(
  String path,
  List<CachedEndpoint> items,
) async {
  final json = const JsonEncoder.withIndent('  ')
      .convert(items.map((e) => e.toJson()).toList());
  await privateSaveString(path, json);
}

/// Builds reconnect targets from cached KCP ports and currently known live peer IPs.
List<DiscoveredEndpoint> fallbackEndpointsFromCache(
  List<CachedEndpoint> cached,
  List<String> peerIps,
  DateTime now,
) {
  final out = <DiscoveredEndpoint>[];
  final seen = <String>{};
  final ports = <int>[];
  for (final c in cached) {
    if (!ports.contains(c.addr.port)) ports.add(c.addr.port);
  }
  final parsedIps = <String>[];
  for (final raw in peerIps) {
    final addr = InternetAddress.tryParse(raw.trim());
    if (addr != null &&
        addr.type == InternetAddressType.IPv4 &&
        !parsedIps.contains(addr.address)) {
      parsedIps.add(addr.address);
    }
  }
  for (final ip in parsedIps) {
    for (final port in ports) {
      final addr = HostPort(InternetAddress(ip), port);
      if (seen.add(addr.toString())) {
        final tmpl = _templateForPort(cached, port);
        out.add(
          DiscoveredEndpoint(
            addr: addr,
            deviceIdHex: tmpl?.deviceIdHex ?? 'peer-$ip',
            deviceType: tmpl?.deviceType ?? 1,
            model: tmpl?.model,
            lastSeen: now,
          ),
        );
      }
    }
  }
  for (final c in cached) {
    if (seen.add(c.addr.toString())) {
      out.add(
        DiscoveredEndpoint(
          addr: c.addr,
          deviceIdHex: c.deviceIdHex,
          deviceType: c.deviceType,
          model: c.model,
          lastSeen: now,
        ),
      );
    }
  }
  return out;
}

CachedEndpoint? _templateForPort(List<CachedEndpoint> cached, int port) {
  for (final c in cached) {
    if (c.addr.port == port) return c;
  }
  return null;
}
