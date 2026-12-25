import 'dart:convert';
import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/crypto.dart';
import '../core/png.dart';
import 'clipboard_backend.dart';
import 'clipboard_types.dart';

class ClipboardUpdate {
  final int seq;
  final ClipboardContent content;
  const ClipboardUpdate(this.seq, this.content);
}

class ClipboardManager {
  ClipboardBackend backend;
  bool enabled;
  int changeSeq = 0;
  List<int>? _lastDigest;
  bool _writing = false;
  int? lastAppliedRemoteSeq;

  ClipboardManager({required this.backend, this.enabled = true});

  static List<int> _hash(int kind, List<int> bytes) =>
      sha256Bytes([kind, ...bytes]);

  Future<ClipboardUpdate?> readUpdate({
    required int lastCount,
    required bool initial,
  }) async {
    if (!enabled || _writing) return null;
    final result = await backend.read();
    if (_writing) return null;
    final files = result.files;
    if (files != null && files.isNotEmpty) {
      final digest = _hash(3, utf8.encode(files.join('\n')));
      if (_lastDigest != null && constantTimeEquals(_lastDigest!, digest))
        return null;
      _lastDigest = digest;
      if (initial) return null;
      changeSeq++;
      return ClipboardUpdate(changeSeq, ClipboardFiles(List.of(files)));
    }
    final text = result.text;
    if (text != null && text.isNotEmpty) {
      final digest = _hash(1, utf8.encode(text));
      if (_lastDigest != null && constantTimeEquals(_lastDigest!, digest)) {
        if (changeSeq != lastCount && !initial) {
          return ClipboardUpdate(changeSeq, ClipboardText(text));
        }
        return null;
      }
      _lastDigest = digest;
      if (initial) return null;
      changeSeq++;
      return ClipboardUpdate(changeSeq, ClipboardText(text));
    }
    final imagePng = result.imagePng;
    final imageRgba = result.imageRgba;
    if (imagePng != null || imageRgba != null) {
      final List<int> digest;
      final Uint8List? pngBytes;
      if (imageRgba != null) {
        final width = result.imageWidth ?? 0;
        final height = result.imageHeight ?? 0;
        final key = BytesBuilder(copy: false);
        final wd = Uint8List(8)
          ..buffer.asByteData().setUint64(0, width, Endian.little);
        final hd = Uint8List(8)
          ..buffer.asByteData().setUint64(0, height, Endian.little);
        key.add(wd);
        key.add(hd);
        key.add(
          imageRgba.length > 65536 ? imageRgba.sublist(0, 65536) : imageRgba,
        );
        digest = _hash(2, key.toBytes());
        try {
          pngBytes = pngEncodeRgba(width, height, imageRgba);
        } catch (_) {
          return ClipboardUpdate(changeSeq, const ClipboardUnsupported());
        }
      } else {
        digest = _hash(2, imagePng!);
        pngBytes = imagePng;
      }
      if (_lastDigest != null && constantTimeEquals(_lastDigest!, digest)) {
        return null;
      }
      _lastDigest = digest;
      if (initial) return null;
      if (pngBytes.isNotEmpty && pngBytes.length <= maxClipboardImageBytes) {
        changeSeq++;
        return ClipboardUpdate(
          changeSeq,
          ClipboardImage('Clipboard.png', pngBytes),
        );
      }
      return ClipboardUpdate(changeSeq, const ClipboardUnsupported());
    }
    return null;
  }

  Future<int> writeText(String text) async {
    _writing = true;
    try {
      await backend.writeText(text);
      _lastDigest = _hash(1, utf8.encode(text));
      changeSeq++;
      return changeSeq;
    } finally {
      _writing = false;
    }
  }

  Future<int> writeRemoteImage(
    String fileName,
    String mime,
    Uint8List bytes,
  ) async {
    _writing = true;
    try {
      await backend.writeImage(fileName, mime, bytes);
      final result = await backend.read();
      final imageRgba = result.imageRgba;
      final imagePng = result.imagePng;
      if (imageRgba != null) {
        final width = result.imageWidth ?? 0;
        final height = result.imageHeight ?? 0;
        final key = BytesBuilder(copy: false);
        final wd = Uint8List(8)
          ..buffer.asByteData().setUint64(0, width, Endian.little);
        final hd = Uint8List(8)
          ..buffer.asByteData().setUint64(0, height, Endian.little);
        key.add(wd);
        key.add(hd);
        key.add(
          imageRgba.length > 65536 ? imageRgba.sublist(0, 65536) : imageRgba,
        );
        _lastDigest = _hash(2, key.toBytes());
      } else if (imagePng != null) {
        _lastDigest = _hash(2, imagePng);
      } else if (result.text != null && result.text!.isNotEmpty) {
        _lastDigest = _hash(1, utf8.encode(result.text!));
      }
      changeSeq++;
      return changeSeq;
    } finally {
      _writing = false;
    }
  }

  Future<int> writeRemoteFiles(List<String> paths) async {
    _writing = true;
    try {
      await backend.writeFiles(paths);
      final result = await backend.read();
      final effective = result.files != null && result.files!.isNotEmpty
          ? result.files!
          : paths;
      _lastDigest = _hash(3, utf8.encode(effective.join('\n')));
      changeSeq++;
      return changeSeq;
    } finally {
      _writing = false;
    }
  }
}
