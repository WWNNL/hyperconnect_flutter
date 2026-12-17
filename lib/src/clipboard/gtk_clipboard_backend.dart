import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'clipboard_backend.dart';

/// Flutter Linux backend talking to the GTK runner via a MethodChannel.
class GtkClipboardBackend implements ClipboardBackend {
  static const MethodChannel _channel = MethodChannel('hyperconnect_flutter/clipboard');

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
          final files = parseFileUriList(uris.map((e) => e.toString()).join('\n'));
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
}
