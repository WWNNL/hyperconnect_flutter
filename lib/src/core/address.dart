import 'dart:io';

/// IP address + UDP/TCP port pair with canonical string form.
class HostPort {
  final InternetAddress address;
  final int port;

  const HostPort(this.address, this.port);

  String get ip => address.address;

  bool get isIpv4 => address.type == InternetAddressType.IPv4;

  static HostPort? tryParse(String input) {
    var text = input.trim();
    if (text.isEmpty) return null;
    if (text.startsWith('[')) {
      final end = text.indexOf(']');
      if (end < 0) return null;
      final host = text.substring(1, end);
      if (end + 1 >= text.length || text[end + 1] != ':') return null;
      final port = int.tryParse(text.substring(end + 2));
      if (port == null) return null;
      final addr = InternetAddress.tryParse(host);
      if (addr == null) return null;
      return HostPort(addr, port);
    }
    final colon = text.lastIndexOf(':');
    if (colon < 0) return null;
    final host = text.substring(0, colon);
    final port = int.tryParse(text.substring(colon + 1));
    if (port == null) return null;
    final addr = InternetAddress.tryParse(host);
    if (addr == null) return null;
    return HostPort(addr, port);
  }

  static HostPort? tryParseIpv4WithPort(String input) {
    final parsed = tryParse(input);
    if (parsed == null || !parsed.isIpv4) return null;
    return parsed;
  }

  @override
  String toString() =>
      isIpv4 ? '${address.address}:$port' : '[${address.address}]:$port';

  @override
  bool operator ==(Object other) =>
      other is HostPort &&
      other.address.address == address.address &&
      other.port == port;

  @override
  int get hashCode => Object.hash(address.address, port);
}
