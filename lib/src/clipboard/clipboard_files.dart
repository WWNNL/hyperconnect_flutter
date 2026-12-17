import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/bytes.dart';
import '../core/wire.dart';
import '../transfer/file_store.dart';
import 'clipboard_types.dart';
import 'message_center.dart';

({int code, String mime}) clipboardFileType(String name) {
  final ext = p.extension(name).toLowerCase().replaceFirst('.', '');
  return switch (ext) {
    'heic' => (code: 241, mime: 'image/heic'),
    'heif' => (code: 242, mime: 'image/heif'),
    'jpg' || 'jpeg' => (code: 155, mime: 'image/jpeg'),
    'png' => (code: 157, mime: 'image/png'),
    'gif' => (code: 152, mime: 'image/gif'),
    'bmp' => (code: 151, mime: 'image/bmp'),
    'tif' || 'tiff' => (code: 159, mime: 'image/tiff'),
    'svg' => (code: 158, mime: 'image/svg+xml'),
    'pdf' => (code: 11, mime: 'application/pdf'),
    'zip' => (code: 18, mime: 'application/zip'),
    'doc' => (code: 35, mime: 'application/msword'),
    'docx' => (
      code: 36,
      mime: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    ),
    'xlsx' => (
      code: 39,
      mime: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    ),
    'pptx' => (
      code: 42,
      mime: 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    ),
    'txt' => (code: 189, mime: 'text/plain'),
    'mp4' => (code: 222, mime: 'video/mp4'),
    'mp3' => (code: 138, mime: 'audio/mpeg'),
    _ => (code: 0, mime: 'application/octet-stream'),
  };
}

class ClipboardSource {
  final String name;
  final int size;
  final String mime;
  final int code;
  final Uint8List? imageBytes;
  final RandomAccessFile? _file;
  final FileFingerprint? _stamp;
  final String? _path;

  ClipboardSource({
    required this.name,
    required this.size,
    required this.mime,
    required this.code,
    this.imageBytes,
    RandomAccessFile? file,
    FileFingerprint? stamp,
    String? path,
  }) : _file = file,
       _stamp = stamp,
       _path = path;

  Future<void> check() async {
    final path = _path;
    final stamp = _stamp;
    if (path == null || stamp == null) return;
    final current = await statRegular(path);
    if (current != stamp) {
      throw const FormatException('Copied file changed; copy it again');
    }
  }

  Future<Uint8List> read(int offset) async {
    if (offset < 0 || offset > size) {
      throw const FormatException('Invalid clipboard offset');
    }
    final image = imageBytes;
    if (image != null) {
      final start = offset;
      final end = start + 16384 > image.length ? image.length : start + 16384;
      if (start > image.length) return Uint8List(0);
      return Uint8List.sublistView(image, start, end);
    }
    await check();
    final raf = _file!;
    final want = (size - offset) > 16384 ? 16384 : (size - offset);
    final bytes = await readAt(raf, offset, want);
    if (bytes.length != want) {
      throw const FormatException('Copied file truncated');
    }
    await check();
    return bytes;
  }

  Future<void> close() async {
    try {
      await _file?.close();
    } catch (_) {}
  }
}

class ClipboardReply {
  final Uint8List message;
  final int? fileIndex;
  const ClipboardReply(this.message, this.fileIndex);
}

class ClipboardOffer {
  final int sequence;
  final List<ClipboardSource> files;

  ClipboardOffer({required this.sequence, required this.files});

  static Future<ClipboardOffer> fromContent(
    ClipboardContent content,
    int sequence,
  ) async {
    switch (content) {
      case ClipboardFiles(:final paths):
        return open(paths, sequence);
      case ClipboardImage(:final name, :final bytes):
        if (bytes.isEmpty || bytes.length > maxClipboardImageBytes) {
          throw const FormatException('Clipboard image exceeds size limit');
        }
        final type = clipboardFileType(name);
        final nonce = hexLower(randomBytes(8));
        final extension = name.contains('.') ? name.split('.').last : 'png';
        final newName = 'Clipboard-$nonce.$extension';
        return ClipboardOffer(
          sequence: sequence & 127,
          files: [
            ClipboardSource(
              name: newName,
              size: bytes.length,
              mime: type.mime,
              code: type.code,
              imageBytes: bytes,
            ),
          ],
        );
      default:
        throw const FormatException('Clipboard is not a file or image');
    }
  }

  static Future<ClipboardOffer> open(List<String> paths, int sequence) async {
    if (paths.isEmpty || paths.length > 128) {
      throw const FormatException('Unsupported clipboard file count');
    }
    final files = <ClipboardSource>[];
    var total = 0;
    try {
      for (final path in paths) {
        final name = p.basename(path);
        if (!validName(name)) {
          throw const FormatException('Unsupported clipboard filename');
        }
        final opened = await openRegularNoFollow(path);
        final size = opened.stamp.size;
        total += size;
        if (total > maxFileSize) {
          await opened.raf.close();
          throw const FormatException('Offered files exceed size limit');
        }
        final type = clipboardFileType(name);
        files.add(
          ClipboardSource(
            name: name,
            size: size,
            mime: type.mime,
            code: type.code,
            file: opened.raf,
            stamp: opened.stamp,
            path: path,
          ),
        );
      }
    } catch (_) {
      for (final f in files) {
        await f.close();
      }
      rethrow;
    }
    return ClipboardOffer(sequence: sequence & 127, files: files);
  }

  Uint8List announcement() {
    final payload = clipboardFilePayload(
      files.first.name,
      sequence,
      files.map((f) => f.code).toList(),
    );
    if (payload == null) throw StateError('invalid clipboard announcement');
    return payload;
  }

  Future<ClipboardReply> reply(List<int> rawBytes) async {
    if (rawBytes.length > 16384) {
      throw const FormatException('Oversized clipboard request');
    }
    final root = wireFields(rawBytes);
    if (root == null)
      throw const FormatException('Malformed clipboard request');
    int number(List<WireField> fields, int id) {
      final matching = fields.where((f) => f.id == id).toList();
      if (matching.isEmpty) return 0;
      if (matching.length > 1 || matching.first is! WireInteger) {
        throw const FormatException('Invalid clipboard integer');
      }
      return (matching.first as WireInteger).value;
    }

    Uint8List data(List<WireField> fields, int id) {
      final matching = fields.where((f) => f.id == id).toList();
      if (matching.length != 1 || matching.first is! WireBytes) {
        throw const FormatException('Missing or duplicate clipboard body');
      }
      return (matching.first as WireBytes).value;
    }

    final kind = number(root, 1);
    if (root.length != 2)
      throw const FormatException('Ambiguous clipboard envelope');
    final bodyField = switch (kind) {
      1 => 3,
      4 => 6,
      _ => throw const FormatException('Unsupported clipboard request'),
    };
    final body = wireFields(data(root, bodyField));
    if (body == null)
      throw const FormatException('Malformed clipboard request');
    final seq = number(body, 1);
    if (seq != sequence) throw const FormatException('Expired clipboard offer');
    switch (kind) {
      case 1:
        if (body.length > 1 ||
            body.any((f) => f is! WireInteger || f.id != 1)) {
          throw const FormatException('Invalid clipboard metadata request');
        }
        final response = <int>[...wireInteger(1, sequence)];
        for (var index = 0; index < files.length; index++) {
          final file = files[index];
          final info = <int>[
            ...wireMessage(1, utf8.encode(file.name)),
            ...wireInteger(2, file.size),
          ];
          final entry = <int>[
            ...wireInteger(1, index),
            ...wireMessage(2, info),
          ];
          response.addAll(wireMessage(3, entry));
        }
        return ClipboardReply(_envelope(3, 5, response), null);
      case 4:
        if (body.length > 2 ||
            body.any((f) => f is! WireInteger || (f.id != 1 && f.id != 2))) {
          throw const FormatException('Invalid clipboard file request');
        }
        final index = number(body, 2);
        if (index < 0 || index >= files.length) {
          throw const FormatException('Unknown clipboard item');
        }
        await files[index].check();
        final response = <int>[
          ...wireInteger(1, sequence),
          ...wireInteger(2, index),
        ];
        return ClipboardReply(_envelope(5, 7, response), index);
      default:
        throw const FormatException('Unsupported clipboard request');
    }
  }

  Future<void> close() async {
    for (final f in files) {
      await f.close();
    }
  }
}

Uint8List _envelope(int kind, int field, List<int> body) {
  return Uint8List.fromList([
    ...wireInteger(1, kind),
    ...wireMessage(field, body),
  ]);
}
