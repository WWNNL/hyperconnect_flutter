import 'dart:typed_data';

/// Protobuf-like field encoding used by Lyra handshake / response messages.
sealed class WireField {
  final int id;
  const WireField(this.id);
}

class WireInteger extends WireField {
  final int value;
  const WireInteger(super.id, this.value);
  @override
  bool operator ==(Object other) =>
      other is WireInteger && other.id == id && other.value == value;
  @override
  int get hashCode => Object.hash(id, value);
}

class WireBytes extends WireField {
  final Uint8List value;
  const WireBytes(super.id, this.value);
  @override
  bool operator ==(Object other) {
    if (other is! WireBytes ||
        other.id != id ||
        other.value.length != value.length)
      return false;
    for (var i = 0; i < value.length; i++) {
      if (other.value[i] != value[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(id, Object.hashAll(value));
}

void _writeVarint(List<int> out, int value) {
  var v = value;
  while (v > 127) {
    out.add((v & 0x7f) | 0x80);
    v = v >>> 7;
  }
  out.add(v);
}

Uint8List wireInteger(int id, int value) {
  final out = <int>[];
  _writeVarint(out, id << 3);
  _writeVarint(out, value);
  return Uint8List.fromList(out);
}

Uint8List wireMessage(int id, List<int> value) {
  final out = <int>[];
  _writeVarint(out, (id << 3) | 2);
  _writeVarint(out, value.length);
  out.addAll(value);
  return Uint8List.fromList(out);
}

int? _readVarint(Uint8List input, List<int> pos) {
  var result = 0;
  for (var i = 0; i < 10; i++) {
    if (pos[0] >= input.length) return null;
    final byte = input[pos[0]++];
    if (i == 9 && byte > 1) return null;
    result |= (byte & 0x7f) << (i * 7);
    if (byte & 0x80 == 0) return result;
  }
  return null;
}

List<WireField>? wireFieldsWithLimit(List<int> raw, int maximum) {
  final input = raw is Uint8List ? raw : Uint8List.fromList(raw);
  if (input.length > maximum) return null;
  final out = <WireField>[];
  final pos = [0];
  while (pos[0] < input.length) {
    if (out.length == 1024) return null;
    final key = _readVarint(input, pos);
    if (key == null) return null;
    final wireType = key & 7;
    final id = key >>> 3;
    if (id == 0 || id > 536870911) return null;
    switch (wireType) {
      case 0:
        final value = _readVarint(input, pos);
        if (value == null) return null;
        out.add(WireInteger(id, value));
      case 1:
      case 2:
      case 5:
        final length = switch (wireType) {
          1 => 8,
          5 => 4,
          _ => _readVarint(input, pos),
        };
        if (length == null) return null;
        if (length < 0) return null;
        final end = pos[0] + length;
        if (end > input.length) return null;
        out.add(WireBytes(id, Uint8List.sublistView(input, pos[0], end)));
        pos[0] = end;
      default:
        return null;
    }
  }
  return out;
}

List<WireField>? wireFields(List<int> input) =>
    wireFieldsWithLimit(input, 131072);

Uint8List? wireBytesField(List<int> input, int id) {
  final fields = wireFields(input);
  if (fields == null) return null;
  for (var i = fields.length - 1; i >= 0; i--) {
    final f = fields[i];
    if (f is WireBytes && f.id == id) return f.value;
  }
  return null;
}

int? wireIntegerField(List<int> input, int id) {
  final fields = wireFields(input);
  if (fields == null) return null;
  for (final f in fields) {
    if (f is WireInteger && f.id == id) return f.value;
  }
  return null;
}
