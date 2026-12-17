import 'dart:io';
import 'dart:typed_data';

/// Minimal RGBA8 -> PNG encoder. Returns signature-prefixed PNG bytes.
Uint8List pngEncodeRgba(int width, int height, Uint8List rgba) {
  if (width <= 0 || height <= 0) {
    throw const FormatException('empty clipboard image');
  }
  if (rgba.length != width * height * 4) {
    throw const FormatException('unexpected RGBA buffer size');
  }
  final raw = BytesBuilder(copy: false);
  for (var y = 0; y < height; y++) {
    raw.addByte(0);
    raw.add(Uint8List.sublistView(rgba, y * width * 4, (y + 1) * width * 4));
  }
  final compressed = ZLibCodec(level: 6).encode(raw.toBytes());
  final out = BytesBuilder(copy: false);
  out.add(const [137, 80, 78, 71, 13, 10, 26, 10]);
  void chunk(String type, List<int> data) {
    final typeBytes = type.codeUnits;
    final len = Uint8List(4)..buffer.asByteData().setUint32(0, data.length);
    final payload = <int>[...typeBytes, ...data];
    final crc = _crc32(payload);
    final crcBytes = Uint8List(4)..buffer.asByteData().setUint32(0, crc);
    out.add(len);
    out.add(payload);
    out.add(crcBytes);
  }

  final ihdr = Uint8List(13);
  final ihdrData = ByteData.sublistView(ihdr);
  ihdrData.setUint32(0, width);
  ihdrData.setUint32(4, height);
  ihdr[8] = 8;
  ihdr[9] = 6;
  chunk('IHDR', ihdr);
  chunk('IDAT', compressed);
  chunk('IEND', const []);
  return out.toBytes();
}

int _crc32(List<int> data) {
  var crc = 0xffffffff;
  for (final b in data) {
    crc ^= b & 0xff;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xedb88320 : crc >>> 1;
    }
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}
