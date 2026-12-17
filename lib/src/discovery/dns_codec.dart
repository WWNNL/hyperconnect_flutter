import 'dart:convert';
import 'dart:typed_data';

import '../core/bytes.dart';

const int dnsTypePtr = 12;
const int dnsTypeA = 1;
const int dnsTypeTxt = 16;
const int dnsTypeSrv = 33;

Uint8List encodeDnsName(String name) {
  final out = <int>[];
  for (final part in name.split('.')) {
    if (part.isEmpty) continue;
    final bytes = utf8.encode(part);
    if (bytes.length > 63) {
      throw const FormatException('DNS label too long');
    }
    out.add(bytes.length);
    out.addAll(bytes);
  }
  out.add(0);
  return Uint8List.fromList(out);
}

({String name, int next})? readDnsName(Uint8List data, int offset) {
  final labels = <String>[];
  var off = offset;
  var jumped = false;
  var returnOff = offset;
  var hops = 0;
  while (off < data.length) {
    hops++;
    if (hops > 64) return null;
    final len = data[off];
    if (len == 0) {
      off++;
      break;
    }
    if ((len & 0xc0) == 0xc0) {
      if (off + 1 >= data.length) return null;
      final ptr = ((len & 0x3f) << 8) | data[off + 1];
      if (!jumped) returnOff = off + 2;
      off = ptr;
      jumped = true;
    } else if ((len & 0xc0) != 0) {
      return null;
    } else {
      off++;
      if (off + len > data.length) return null;
      labels.add(
        utf8.decode(data.sublist(off, off + len), allowMalformed: true),
      );
      off += len;
    }
  }
  return (name: labels.join('.'), next: jumped ? returnOff : off);
}

/// Single-question PTR query, QDCOUNT=1 (Xiaomi responders ignore multi-question mDNS).
Uint8List buildPtrQuery(String service, {bool unicastResponse = false}) {
  final out = BytesBuilder(copy: false);
  out.add(const [0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
  out.add(encodeDnsName(service));
  out.add(const [0x00, 0x0c]); // PTR
  out.add(u16be(unicastResponse ? 0x8001 : 0x0001));
  return out.toBytes();
}

class DnsResponse {
  final Map<String, String> aRecords; // lowercase name -> ipv4
  final Map<String, ({String target, int port})> srvRecords; // lowercase owner
  final List<({String owner, List<String> strings})> txtRecords;

  DnsResponse({
    required this.aRecords,
    required this.srvRecords,
    required this.txtRecords,
  });
}

DnsResponse? parseDnsResponse(List<int> raw) {
  final data = raw is Uint8List ? raw : Uint8List.fromList(raw);
  if (data.length < 12) return null;
  final qd = readU16be(data, 4);
  final an = readU16be(data, 6);
  final ns = readU16be(data, 8);
  final ar = readU16be(data, 10);
  var off = 12;
  for (var i = 0; i < qd; i++) {
    final name = readDnsName(data, off);
    if (name == null) return null;
    off = name.next + 4;
    if (off > data.length) return null;
  }
  final aRecords = <String, String>{};
  final srvRecords = <String, ({String target, int port})>{};
  final txtRecords = <({String owner, List<String> strings})>[];
  final total = an + ns + ar;
  for (var i = 0; i < total; i++) {
    final parsed = readDnsName(data, off);
    if (parsed == null) break;
    var next = parsed.next;
    if (next + 10 > data.length) break;
    final rtype = readU16be(data, next);
    final rdlen = readU16be(data, next + 8);
    next += 10;
    if (next + rdlen > data.length) break;
    final rdataStart = next;
    final name = parsed.name.toLowerCase();
    if (rtype == dnsTypeA && rdlen == 4) {
      aRecords[name] =
          '${data[rdataStart]}.${data[rdataStart + 1]}.${data[rdataStart + 2]}.${data[rdataStart + 3]}';
    } else if (rtype == dnsTypeSrv && rdlen > 6) {
      final port = readU16be(data, rdataStart + 4);
      final target = readDnsName(data, rdataStart + 6);
      if (target != null) {
        srvRecords[name] = (target: target.name.toLowerCase(), port: port);
      }
    } else if (rtype == dnsTypeTxt) {
      final list = <String>[];
      var p = rdataStart;
      final end = rdataStart + rdlen;
      while (p < end) {
        final tl = data[p++];
        if (p + tl > end) break;
        list.add(utf8.decode(data.sublist(p, p + tl), allowMalformed: true));
        p += tl;
      }
      txtRecords.add((owner: name, strings: list));
    }
    off = rdataStart + rdlen;
  }
  return DnsResponse(
    aRecords: aRecords,
    srvRecords: srvRecords,
    txtRecords: txtRecords,
  );
}
