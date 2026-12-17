import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/clipboard/win_dib.dart';

Uint8List makeDib({
  required int width,
  required int height,
  required int bitCount,
  required bool topDown,
  required List<int> pixels, // row-major from top
}) {
  final bpp = bitCount ~/ 8;
  final stride = ((width * bitCount + 31) ~/ 32) * 4;
  final out = Uint8List(40 + stride * height);
  final bd = ByteData.sublistView(out);
  bd.setUint32(0, 40, Endian.little);
  bd.setInt32(4, width, Endian.little);
  bd.setInt32(8, topDown ? -height : height, Endian.little);
  bd.setUint16(12, 1, Endian.little);
  bd.setUint16(14, bitCount, Endian.little);
  bd.setUint32(16, 0, Endian.little);
  for (var y = 0; y < height; y++) {
    final srcRow = topDown ? y : height - 1 - y;
    var off = 40 + srcRow * stride;
    for (var x = 0; x < width; x++) {
      final i = (y * width + x) * bpp;
      out[off++] = pixels[i];
      out[off++] = pixels[i + 1];
      out[off++] = pixels[i + 2];
      if (bpp == 4) out[off++] = pixels[i + 3];
    }
  }
  return out;
}

void main() {
  test('decodes 24-bit bottom-up DIB to RGBA', () {
    final dib = makeDib(
      width: 2,
      height: 1,
      bitCount: 24,
      topDown: false,
      pixels: [0, 0, 255, 0, 255, 0], // BGR on wire: red, green
    );
    final decoded = decodeWindowsDib(dib)!;
    expect(decoded.width, 2);
    expect(decoded.height, 1);
    expect(decoded.rgba, [255, 0, 0, 255, 0, 255, 0, 255]);
  });

  test('decodes 32-bit top-down DIB with alpha and row padding', () {
    final dib = makeDib(
      width: 1,
      height: 2,
      bitCount: 32,
      topDown: true,
      pixels: [10, 20, 30, 40, 50, 60, 70, 80],
    );
    final decoded = decodeWindowsDib(dib)!;
    expect(decoded.width, 1);
    expect(decoded.height, 2);
    // Wire order B,G,R,A -> RGBA output [R,G,B,A].
    expect(decoded.rgba, [30, 20, 10, 40, 70, 60, 50, 80]);
  });

  test('rejects truncated or unsupported headers', () {
    expect(decodeWindowsDib(Uint8List(10)), isNull);
    final bad = makeDib(
      width: 2,
      height: 2,
      bitCount: 24,
      topDown: false,
      pixels: List.filled(12, 0),
    );
    expect(decodeWindowsDib(bad.sublist(0, bad.length - 1)), isNull);
  });
}
