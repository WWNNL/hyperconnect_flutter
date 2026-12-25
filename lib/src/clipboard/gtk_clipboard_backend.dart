import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import 'clipboard_backend.dart';

/// Flutter Linux backend talking to the GTK runner via a MethodChannel.
class GtkClipboardBackend implements ClipboardBackend {
  static const MethodChannel _channel = MethodChannel(
    'hyperconnect_flutter/clipboard',
  );

  @override
  String get name => 'gtk';

  @override
  Future<ClipboardReadResult> read() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>('read');
      if (raw == null) return const ClipboardReadResult();
      final type = raw['type'];
      if (type == 'files') {
        final uris = raw['uris'];
        if (uris is List && uris.isNotEmpty) {
          final files = parseFileUriList(
            uris.map((e) => e.toString()).join('\n'),
          );
          if (files.isNotEmpty) return ClipboardReadResult(files: files);
        }
        return const ClipboardReadResult();
      }
      if (type == 'text') {
        final text = raw['text'];
        if (text is String && text.isNotEmpty) {
          return ClipboardReadResult(text: text);
        }
        return const ClipboardReadResult();
      }
      if (type == 'image') {
        final rgba = raw['rgba'];
        final width = raw['width'];
        final height = raw['height'];
        if (rgba is Uint8List && width is int && height is int) {
          return ClipboardReadResult(
            imageRgba: rgba,
            imageWidth: width,
            imageHeight: height,
          );
        }
        return const ClipboardReadResult();
      }
      return const ClipboardReadResult();
    } catch (_) {
      return const ClipboardReadResult();
    }
  }

  @override
  Future<void> writeText(String text) async {
    await _channel.invokeMethod<void>('writeText', {'text': text});
  }

  static Uint8List? _decodeToRgba(
    Uint8List bytes,
    int width,
    int height,
    img.Image decoded,
  ) {
    final out = Uint8List(width * height * 4);
    var off = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final px = decoded.getPixel(x, y);
        out[off++] = px.r.toInt();
        out[off++] = px.g.toInt();
        out[off++] = px.b.toInt();
        out[off++] = px.a.toInt();
      }
    }
    return out;
  }

  Future<void> _writeSvgWithWlCopy(Uint8List bytes) async {
    try {
      final proc = await Process.start('wl-copy', ['--type', 'image/svg+xml']);
      proc.stdin.add(bytes);
      await proc.stdin.close();
      final code = await proc.exitCode;
      if (code == 0) return;
    } catch (_) {}
    throw UnsupportedError('SVG clipboard write unavailable');
  }

  @override
  Future<void> writeImage(String fileName, String mime, Uint8List bytes) async {
    final decoded = img.decodeImage(bytes);
    if (decoded != null) {
      final rgba = _decodeToRgba(bytes, decoded.width, decoded.height, decoded);
      final ok = await _channel.invokeMethod<bool>('writeImage', {
        'width': decoded.width,
        'height': decoded.height,
        'rgba': rgba,
      });
      if (ok == true) return;
      // Fallback for platforms/sessions where the GTK channel cannot write.
      try {
        final proc = await Process.start('wl-copy', ['--type', 'image/png']);
        final png = Uint8List.fromList(img.encodePng(decoded));
        proc.stdin.add(png);
        await proc.stdin.close();
        if (await proc.exitCode == 0) return;
      } catch (_) {}
      throw StateError('GTK clipboard image write failed');
    }
    if (mime == 'image/svg+xml' || fileName.toLowerCase().endsWith('.svg')) {
      await _writeSvgWithWlCopy(bytes);
      return;
    }
    throw UnsupportedError('unsupported image format');
  }

  @override
  Future<void> writeFiles(List<String> paths) async {
    if (paths.isEmpty) throw ArgumentError('No files to write');
    try {
      final ok = await _channel.invokeMethod<bool>('writeFiles', {
        'paths': paths,
      });
      if (ok == true) return;
    } catch (_) {}
    // Fallback for sessions where the GTK channel cannot own the clipboard.
    try {
      final uris = paths.map((path) => Uri.file(path).toString()).join('\r\n');
      final proc = await Process.start('wl-copy', ['--type', 'text/uri-list']);
      proc.stdin.add(utf8.encode('$uris\r\n'));
      await proc.stdin.close();
      if (await proc.exitCode == 0) return;
    } catch (_) {}
    throw StateError('GTK clipboard file write failed');
  }
}
