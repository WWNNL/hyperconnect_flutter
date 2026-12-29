import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

class LanInterface {
  final String name;
  final InternetAddress address;
  final NetworkInterface? networkInterface;

  const LanInterface(this.name, this.address, this.networkInterface);

  @override
  String toString() => '$name(${address.address})';
}

bool isUsableLanIpv4(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final o = address.rawAddress;
  if (o.length != 4) return false;
  if (o[0] == 127) return false; // loopback
  if (o[0] == 0 && o[1] == 0 && o[2] == 0 && o[3] == 0)
    return false; // unspecified
  if (o[0] == 169 && o[1] == 254) return false; // link-local
  if (o[0] == 198 && (o[1] & 0xfe) == 18)
    return false; // benchmark/proxy TUN range
  return true;
}

final class _IfAddrs extends Struct {
  external Pointer<_IfAddrs> ifa_next;
  external Pointer<Utf8> ifa_name;
  @Uint32()
  external int ifa_flags;
  external Pointer<_Sockaddr> ifa_addr;
  external Pointer<_Sockaddr> ifa_netmask;
  external Pointer<Void> ifa_ifu;
  external Pointer<Void> ifa_data;
}

final class _Sockaddr extends Struct {
  @Uint16()
  external int sa_family;
}

final class _SockaddrIn extends Struct {
  @Uint16()
  external int sin_family;
  @Uint16()
  external int sin_port;
  @Uint32()
  external int sin_addr;
}

typedef _GetIfAddrsNative = Int32 Function(Pointer<Pointer<_IfAddrs>>);
typedef _GetIfAddrsDart = int Function(Pointer<Pointer<_IfAddrs>>);
typedef _FreeIfAddrsNative = Void Function(Pointer<_IfAddrs>);
typedef _FreeIfAddrsDart = void Function(Pointer<_IfAddrs>);

const int _iffUp = 0x1;
const int _iffLoopback = 0x8;
const int _iffPointToPoint = 0x10;
const int _iffMulticast = 0x1000;
const int _afInet = 2;

bool _looksVirtual(String name) {
  final lower = name.toLowerCase();
  return lower == 'lo' ||
      lower.startsWith('tun') ||
      lower.startsWith('tap') ||
      lower.startsWith('wg') ||
      lower.startsWith('utun') ||
      lower.startsWith('zt') ||
      lower.startsWith('tailscale') ||
      lower.startsWith('docker') ||
      lower.startsWith('br-') ||
      lower.startsWith('veth');
}

/// Enumerates usable IPv4 LAN interfaces (up, non-loopback, non-p2p, multicast).
Future<List<LanInterface>> listUsableIpv4Interfaces() async {
  final netIfs = <String, NetworkInterface>{};
  try {
    for (final nif in await NetworkInterface.list(
      includeLoopback: true,
      type: InternetAddressType.IPv4,
    )) {
      netIfs[nif.name] = nif;
    }
  } catch (_) {}

  final viaFfi = Platform.isLinux ? _interfacesViaFfi() : null;
  if (viaFfi != null) {
    final out = <LanInterface>[];
    for (final entry in viaFfi) {
      out.add(LanInterface(entry.name, entry.address, netIfs[entry.name]));
    }
    return out;
  }

  final out = <LanInterface>[];
  for (final nif in netIfs.values) {
    if (_looksVirtual(nif.name)) continue;
    for (final addr in nif.addresses) {
      if (isUsableLanIpv4(addr)) {
        out.add(LanInterface(nif.name, addr, nif));
      }
    }
  }
  return out;
}

List<({String name, InternetAddress address})>? _interfacesViaFfi() {
  try {
    final lib = DynamicLibrary.process();
    final getifaddrs = lib.lookupFunction<_GetIfAddrsNative, _GetIfAddrsDart>(
      'getifaddrs',
    );
    final freeifaddrs = lib
        .lookupFunction<_FreeIfAddrsNative, _FreeIfAddrsDart>('freeifaddrs');
    final head = calloc<Pointer<_IfAddrs>>();
    try {
      if (getifaddrs(head) != 0) return null;
      final out = <({String name, InternetAddress address})>[];
      var cur = head.value;
      while (cur != nullptr) {
        final ifa = cur.ref;
        final flags = ifa.ifa_flags;
        final up = flags & _iffUp != 0;
        final loopback = flags & _iffLoopback != 0;
        final p2p = flags & _iffPointToPoint != 0;
        final multicast = flags & _iffMulticast != 0;
        if (up && !loopback && !p2p && multicast && ifa.ifa_addr != nullptr) {
          final family = ifa.ifa_addr.cast<_Sockaddr>().ref.sa_family;
          if (family == _afInet) {
            final sin = ifa.ifa_addr.cast<_SockaddrIn>().ref;
            final addrInt = sin.sin_addr;
            final bytes = Uint8List.fromList([
              addrInt & 0xff,
              (addrInt >> 8) & 0xff,
              (addrInt >> 16) & 0xff,
              (addrInt >> 24) & 0xff,
            ]);
            final addr = InternetAddress.fromRawAddress(bytes);
            if (isUsableLanIpv4(addr)) {
              final name = ifa.ifa_name.toDartString();
              if (!out.any((e) => e.address.address == addr.address)) {
                out.add((name: name, address: addr));
              }
            }
          }
        }
        cur = ifa.ifa_next;
      }
      return out;
    } finally {
      freeifaddrs(head.value);
      calloc.free(head);
    }
  } catch (_) {
    return null;
  }
}

class _IfAddrNet {
  final String name;
  final InternetAddress address;
  final List<int> mask;
  _IfAddrNet(this.name, this.address, this.mask);
}

List<_IfAddrNet>? _interfacesWithMasks() {
  try {
    final lib = DynamicLibrary.process();
    final getifaddrs = lib.lookupFunction<_GetIfAddrsNative, _GetIfAddrsDart>(
      'getifaddrs',
    );
    final freeifaddrs = lib
        .lookupFunction<_FreeIfAddrsNative, _FreeIfAddrsDart>('freeifaddrs');
    final head = calloc<Pointer<_IfAddrs>>();
    try {
      if (getifaddrs(head) != 0) return null;
      final out = <_IfAddrNet>[];
      var cur = head.value;
      while (cur != nullptr) {
        final ifa = cur.ref;
        final flags = ifa.ifa_flags;
        final up = flags & _iffUp != 0;
        final loopback = flags & _iffLoopback != 0;
        if (up &&
            !loopback &&
            ifa.ifa_addr != nullptr &&
            ifa.ifa_netmask != nullptr) {
          final family = ifa.ifa_addr.cast<_Sockaddr>().ref.sa_family;
          if (family == _afInet) {
            final sin = ifa.ifa_addr.cast<_SockaddrIn>().ref;
            final maskSin = ifa.ifa_netmask.cast<_SockaddrIn>().ref;
            List<int> bytesOf(int v) => [
              v & 0xff,
              (v >> 8) & 0xff,
              (v >> 16) & 0xff,
              (v >> 24) & 0xff,
            ];
            final addr = InternetAddress.fromRawAddress(
              Uint8List.fromList(bytesOf(sin.sin_addr)),
            );
            final mask = bytesOf(maskSin.sin_addr);
            if (isUsableLanIpv4(addr)) {
              out.add(_IfAddrNet(ifa.ifa_name.toDartString(), addr, mask));
            }
          }
        }
        cur = ifa.ifa_next;
      }
      return out;
    } finally {
      freeifaddrs(head.value);
      calloc.free(head);
    }
  } catch (_) {
    return null;
  }
}

bool sameSubnet24(InternetAddress a, InternetAddress b) {
  if (a.type != InternetAddressType.IPv4 ||
      b.type != InternetAddressType.IPv4) {
    return false;
  }
  final x = a.rawAddress;
  final y = b.rawAddress;
  return x[0] == y[0] && x[1] == y[1] && x[2] == y[2];
}

/// Selects the preferred LAN interface: explicit name first, then a /24 subnet
/// match for [target], then the first usable interface.
Future<LanInterface?> selectLanInterface({
  String? preferredName,
  InternetAddress? target,
}) async {
  final ifaces = await listUsableIpv4Interfaces();
  if (ifaces.isEmpty) return null;
  if (preferredName != null && preferredName.isNotEmpty) {
    for (final iface in ifaces) {
      if (iface.name == preferredName) return iface;
    }
  }
  if (target != null) {
    for (final iface in ifaces) {
      if (sameSubnet24(iface.address, target)) return iface;
    }
  }
  return ifaces.first;
}

/// Finds the local IPv4 address whose subnet includes [target] (best effort).
Future<InternetAddress> resolveLocalIpForTarget(
  InternetAddress target, {
  String? preferredName,
}) async {
  if (target.isLoopback) return target;
  if (target.type != InternetAddressType.IPv4) {
    return InternetAddress.anyIPv6;
  }
  if (preferredName != null && preferredName.isNotEmpty) {
    final ifaces = await listUsableIpv4Interfaces();
    for (final iface in ifaces) {
      if (iface.name == preferredName) return iface.address;
    }
  }
  if (Platform.isLinux) {
    // With multiple interfaces on the same subnet (e.g. Ethernet + Wi-Fi),
    // pick the source address selected by the actual route to the peer.
    for (final ipBin in const ['/usr/sbin/ip', '/sbin/ip', 'ip']) {
      try {
        final r = await Process.run(ipBin, [
          '-4',
          'route',
          'get',
          target.address,
        ]);
        if (r.exitCode == 0) {
          final m = RegExp(r'\bsrc\s+(\d+\.\d+\.\d+\.\d+)')
              .firstMatch(r.stdout.toString());
          if (m != null) {
            final parsed = InternetAddress.tryParse(m.group(1)!);
            if (parsed != null) return parsed;
          }
        }
      } catch (_) {}
    }
    final list = _interfacesWithMasks();
    if (list != null) {
      final t = target.rawAddress;
      for (final entry in list) {
        final a = entry.address.rawAddress;
        var match = true;
        for (var i = 0; i < 4; i++) {
          if ((a[i] & entry.mask[i]) != (t[i] & entry.mask[i])) {
            match = false;
            break;
          }
        }
        if (match) return entry.address;
      }
    }
  }
  final matched = await selectLanInterface(target: target);
  if (matched != null) return matched.address;
  return InternetAddress.anyIPv4;
}
