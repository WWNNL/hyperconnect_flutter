import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

final Random _secureRandom = Random.secure();

Uint8List randomBytes(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = _secureRandom.nextInt(256);
  }
  return out;
}

String b64Std(List<int> bytes) => base64.encode(bytes);

String b64UrlNoPad(List<int> bytes) {
  final encoded = base64Url.encode(bytes);
  final eq = encoded.indexOf('=');
  return eq < 0 ? encoded : encoded.substring(0, eq);
}

Uint8List b64StdDecode(String input) => base64.decode(input);

Uint8List b64UrlNoPadDecode(String input) {
  final pad = (4 - input.length % 4) % 4;
  return base64Url.decode('$input${'=' * pad}');
}

String hexLower(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

String hexUpper(List<int> bytes) => hexLower(bytes).toUpperCase();

Uint8List hexDecode(String input) {
  if (input.length.isOdd) {
    throw const FormatException('odd hex length');
  }
  final out = Uint8List(input.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(input.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

Uint8List concatBytes(List<List<int>> parts) {
  var total = 0;
  for (final p in parts) {
    total += p.length;
  }
  final out = Uint8List(total);
  var offset = 0;
  for (final p in parts) {
    out.setAll(offset, p);
    offset += p.length;
  }
  return out;
}

Uint8List u16be(int value) =>
    Uint8List.fromList([(value >> 8) & 0xff, value & 0xff]);

Uint8List u32be(int value) => Uint8List.fromList([
  (value >> 24) & 0xff,
  (value >> 16) & 0xff,
  (value >> 8) & 0xff,
  value & 0xff,
]);

Uint8List u32le(int value) => Uint8List.fromList([
  value & 0xff,
  (value >> 8) & 0xff,
  (value >> 16) & 0xff,
  (value >> 24) & 0xff,
]);

Uint8List u64be(int value) {
  final out = Uint8List(8);
  final data = ByteData.sublistView(out);
  data.setUint64(0, value, Endian.big);
  return out;
}

Uint8List i64be(int value) {
  final out = Uint8List(8);
  final data = ByteData.sublistView(out);
  data.setInt64(0, value, Endian.big);
  return out;
}

int readU16be(List<int> data, int offset) =>
    (data[offset] << 8) | data[offset + 1];

int readU32be(List<int> data, int offset) =>
    (data[offset] << 24) |
    (data[offset + 1] << 16) |
    (data[offset + 2] << 8) |
    data[offset + 3];

int readU32le(List<int> data, int offset) =>
    data[offset] |
    (data[offset + 1] << 8) |
    (data[offset + 2] << 16) |
    (data[offset + 3] << 24);

BigInt bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b & 0xff);
  }
  return result;
}

Uint8List bigIntToBytes(BigInt value, [int? length]) {
  var hex = value.toRadixString(16);
  if (hex.length.isOdd) hex = '0$hex';
  var bytes = hexDecode(hex);
  if (length == null) return bytes;
  if (bytes.length > length) {
    bytes = bytes.sublist(bytes.length - length);
  }
  if (bytes.length == length) return bytes;
  final out = Uint8List(length);
  out.setAll(length - bytes.length, bytes);
  return out;
}
