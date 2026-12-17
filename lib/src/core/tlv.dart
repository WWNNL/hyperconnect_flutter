import 'dart:typed_data';

import 'bytes.dart';

const int tlvMaxPacket = 65535;

/// Big-endian TLV node used by the bulk file/clipboard transport.
class TlvNode {
  final int kind;
  final int tag;
  final Uint8List value;
  const TlvNode(this.kind, this.tag, this.value);

  @override
  bool operator ==(Object other) =>
      other is TlvNode &&
      other.kind == kind &&
      other.tag == tag &&
      other.value.length == value.length &&
      _bytesEqual(other.value, value);

  @override
  int get hashCode => Object.hash(kind, tag, Object.hashAll(value));

  static bool _bytesEqual(List<int> a, List<int> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

List<TlvNode>? tlvNodes(List<int> raw) {
  final input = raw is Uint8List ? raw : Uint8List.fromList(raw);
  if (input.length > tlvMaxPacket) return null;
  var offset = 0;
  final result = <TlvNode>[];
  while (offset < input.length) {
    if (result.length >= 64 || input.length - offset < 8) return null;
    final kind = readU16be(input, offset);
    final tag = readU16be(input, offset + 2);
    final length = readU32be(input, offset + 4);
    final valueStart = offset + 8;
    if (length < 0 || valueStart + length > input.length) return null;
    final valid = switch (kind) {
      1 || 6 => length == 1,
      2 || 7 => length == 2,
      3 || 8 => length == 4,
      4 || 9 => length == 8,
      5 || 0x100 || 0x101 => true,
      _ => false,
    };
    if (!valid) return null;
    result.add(
      TlvNode(
        kind,
        tag,
        Uint8List.sublistView(input, valueStart, valueStart + length),
      ),
    );
    offset = valueStart + length;
  }
  return result;
}

Uint8List tlv(int kind, int tag, List<int> value) {
  if (value.length > tlvMaxPacket - 8) {
    throw const FormatException('oversized bulk TLV value');
  }
  final out = Uint8List(8 + value.length);
  final data = ByteData.sublistView(out);
  data.setUint16(0, kind, Endian.big);
  data.setUint16(2, tag, Endian.big);
  data.setUint32(4, value.length, Endian.big);
  out.setAll(8, value);
  if (tlvNodes(out) == null) {
    throw const FormatException('invalid bulk TLV');
  }
  return out;
}

Uint8List tlvUnion(int tag, int kind, List<int> value) {
  final body = <int>[];
  body.addAll(u16be(tag));
  body.addAll(tlv(kind, tag, value));
  return tlv(0x101, 0xffff, body);
}

TlvNode tlvFrame(List<int> raw) {
  final root = tlvNodes(raw);
  if (root == null || root.length != 1) {
    throw const FormatException('invalid bulk TLV root');
  }
  final node = root[0];
  if (node.kind != 0x101 || node.tag != 0xffff) {
    throw const FormatException('invalid bulk TLV root');
  }
  if (node.value.length < 2) {
    throw const FormatException('missing bulk union selector');
  }
  final selected = readU16be(node.value, 0);
  final branches = tlvNodes(Uint8List.sublistView(node.value, 2));
  if (branches == null || branches.length != 1 || branches[0].tag != selected) {
    throw const FormatException('invalid bulk TLV union');
  }
  return branches[0];
}
