import 'dart:typed_data';

/// Decodes a Windows CF_DIB / CF_DIBV5 clipboard payload into RGBA8 pixels.
({Uint8List rgba, int width, int height})? decodeWindowsDib(Uint8List dib) {
  if (dib.length < 40) return null;
  final bd = ByteData.sublistView(dib);
  final headerSize = bd.getUint32(0, Endian.little);
  if (headerSize < 40 || headerSize > dib.length) return null;
  final width = bd.getInt32(4, Endian.little);
  final rawHeight = bd.getInt32(8, Endian.little);
  final planes = bd.getUint16(12, Endian.little);
  final bitCount = bd.getUint16(14, Endian.little);
  final compression = bd.getUint32(16, Endian.little);
  if (width <= 0 || rawHeight == 0 || planes != 1) return null;
  final height = rawHeight.abs();
  if (width > 16384 || height > 16384) return null;
  final topDown = rawHeight < 0;
  if (bitCount != 24 && bitCount != 32) return null;
  if (compression != 0 && compression != 3) return null;

  var rMask = 0x00ff0000;
  var gMask = 0x0000ff00;
  var bMask = 0x000000ff;
  var aMask = bitCount == 32 ? 0xff000000 : 0;
  var pixelOffset = headerSize;
  if (compression == 3) {
    var maskOffset = headerSize;
    if (headerSize == 40) {
      if (dib.length < 40 + 12) return null;
      maskOffset = 40;
      pixelOffset = 52;
    }
    rMask = bd.getUint32(maskOffset, Endian.little);
    gMask = bd.getUint32(maskOffset + 4, Endian.little);
    bMask = bd.getUint32(maskOffset + 8, Endian.little);
    if (headerSize >= 108 && maskOffset + 16 <= dib.length) {
      aMask = bd.getUint32(maskOffset + 12, Endian.little);
    }
  } else if (headerSize >= 108) {
    final maskOffset = 40;
    if (maskOffset + 40 <= dib.length) {
      final r = bd.getUint32(maskOffset, Endian.little);
      final g = bd.getUint32(maskOffset + 4, Endian.little);
      final b = bd.getUint32(maskOffset + 8, Endian.little);
      final a = bd.getUint32(maskOffset + 12, Endian.little);
      if (r != 0 && g != 0 && b != 0) {
        rMask = r;
        gMask = g;
        bMask = b;
        if (a != 0) aMask = a;
      }
    }
  }
  final bytesPerPixel = bitCount ~/ 8;
  final rowStride = ((width * bitCount + 31) ~/ 32) * 4;
  final needed = pixelOffset + rowStride * height;
  if (needed > dib.length || needed < 0) return null;
  final out = Uint8List(width * height * 4);
  int shiftFor(int mask) {
    if (mask == 0) return 0;
    var shift = 0;
    while ((mask & 1) == 0) {
      mask >>= 1;
      shift++;
    }
    return shift;
  }

  final rShift = shiftFor(rMask);
  final gShift = shiftFor(gMask);
  final bShift = shiftFor(bMask);
  final aShift = shiftFor(aMask);
  int channel(int pixel, int mask, int shift) {
    if (mask == 0) return 255;
    final v = (pixel & mask) >>> shift;
    final maxV = mask >>> shift;
    if (maxV == 0) return 0;
    if (maxV >= 255) return (v * 255 ~/ maxV).clamp(0, 255);
    return v.clamp(0, 255);
  }

  for (var y = 0; y < height; y++) {
    final srcRow = topDown ? y : (height - 1 - y);
    var srcOffset = pixelOffset + srcRow * rowStride;
    var dstOffset = y * width * 4;
    for (var x = 0; x < width; x++) {
      var pixel = 0;
      if (bitCount == 24) {
        pixel =
            dib[srcOffset] |
            (dib[srcOffset + 1] << 8) |
            (dib[srcOffset + 2] << 16);
      } else {
        pixel =
            (dib[srcOffset] |
                (dib[srcOffset + 1] << 8) |
                (dib[srcOffset + 2] << 16) |
                (dib[srcOffset + 3] << 24)) &
            0xffffffff;
      }
      out[dstOffset] = channel(pixel, rMask, rShift);
      out[dstOffset + 1] = channel(pixel, gMask, gShift);
      out[dstOffset + 2] = channel(pixel, bMask, bShift);
      final a = aMask == 0 ? 255 : channel(pixel, aMask, aShift);
      out[dstOffset + 3] = a;
      srcOffset += bytesPerPixel;
      dstOffset += 4;
    }
  }
  return (rgba: out, width: width, height: height);
}

/// Parses a Windows CF_HDROP (DROPFILES) clipboard payload into file paths.
List<String>? decodeWindowsDropFiles(Uint8List data) {
  if (data.length < 20) return null;
  final bd = ByteData.sublistView(data);
  final offset = bd.getUint32(0, Endian.little);
  final wide = bd.getUint32(16, Endian.little) != 0;
  if (offset < 20 || offset >= data.length) return null;
  if (!wide) {
    final out = <String>[];
    var start = offset;
    for (var i = offset; i < data.length; i++) {
      if (data[i] == 0) {
        if (i > start) out.add(String.fromCharCodes(data.sublist(start, i)));
        start = i + 1;
      }
    }
    return out.isEmpty ? null : out;
  }
  // Split UTF-16 units on NUL separators.
  final out = <String>[];
  var current = <int>[];
  for (var i = offset; i + 1 < data.length; i += 2) {
    final c = data[i] | (data[i + 1] << 8);
    if (c == 0) {
      if (current.isNotEmpty) {
        out.add(String.fromCharCodes(current));
        current = <int>[];
      } else {
        break;
      }
    } else {
      current.add(c);
    }
  }
  return out.isEmpty ? null : out;
}
