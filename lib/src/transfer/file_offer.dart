import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/bytes.dart';
import 'file_protocol.dart';
import 'file_store.dart';

String shareMimeForName(String name) {
  final ext = p.extension(name).toLowerCase().replaceFirst('.', '');
  return switch (ext) {
    'heic' => 'image/heic',
    'heif' => 'image/heif',
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'bmp' => 'image/bmp',
    'tif' || 'tiff' => 'image/tiff',
    'svg' => 'image/svg+xml',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'zip' => 'application/zip',
    'doc' => 'application/msword',
    'docx' =>
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xlsx' =>
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'txt' || 'md' || 'log' => 'text/plain',
    'mp4' || 'm4v' => 'video/mp4',
    'mov' => 'video/quicktime',
    'mkv' => 'video/x-matroska',
    'webm' => 'video/webm',
    'avi' => 'video/x-msvideo',
    'wmv' => 'video/x-ms-wmv',
    'flv' => 'video/x-flv',
    '3gp' => 'video/3gpp',
    'ts' || 'm2ts' => 'video/mp2t',
    'mpg' || 'mpeg' => 'video/mpeg',
    'ogv' => 'video/ogg',
    'mp3' => 'audio/mpeg',
    _ => 'application/octet-stream',
  };
}

const int shareChunkSize = 128 * 1024;
const int _shareCheckInterval = 4 * 1024 * 1024;

class ShareSource {
  final String path;
  final RandomAccessFile raf;
  final FileFingerprint stamp;
  final String name;
  final int size;
  final String mime;
  int _position = 0;
  int _nextCheck = 0;

  ShareSource({
    required this.path,
    required this.raf,
    required this.stamp,
    required this.name,
    required this.size,
    required this.mime,
  });

  Future<void> check() async {
    final current = await statRegular(path);
    if (current != stamp) {
      throw const FormatException('Source file changed during transfer');
    }
  }

  Future<Uint8List> read(int offset) async {
    if (offset < 0 || offset > size) {
      throw const FormatException('Invalid read offset');
    }
    if (offset >= _nextCheck) {
      await check();
      _nextCheck = offset + _shareCheckInterval;
    }
    final remaining = size - offset;
    if (remaining == 0) {
      await check();
      return Uint8List(0);
    }
    final want = remaining > shareChunkSize ? shareChunkSize : remaining;
    if (_position != offset) {
      await raf.setPosition(offset);
      _position = offset;
    }
    final chunks = BytesBuilder(copy: false);
    while (chunks.length < want) {
      final part = await raf.read(want - chunks.length);
      if (part.isEmpty) break;
      chunks.add(part);
    }
    final bytes = chunks.toBytes();
    if (bytes.length != want) {
      throw const FormatException('Source file truncated');
    }
    _position = offset + bytes.length;
    return bytes;
  }
}

class ShareOffer {
  final List<ShareSource> files;

  ShareOffer._(this.files);

  static Future<ShareOffer> openForShare(List<String> paths) async {
    if (paths.isEmpty || paths.length > 128) {
      throw const FormatException('Unsupported share file count');
    }
    final files = <ShareSource>[];
    var total = 0;
    try {
      for (final path in paths) {
        final name = p.basename(path);
        if (!validName(name)) {
          throw const FormatException('Unsupported filename');
        }
        final opened = await openRegularNoFollow(path);
        final size = opened.stamp.size;
        total += size;
        if (total > maxOutgoingShareSize || total < 0) {
          await opened.raf.close();
          throw const FormatException('Offered files exceed size limit');
        }
        files.add(
          ShareSource(
            path: path,
            raf: opened.raf,
            stamp: opened.stamp,
            name: name,
            size: size,
            mime: shareMimeForName(name),
          ),
        );
      }
    } catch (_) {
      for (final f in files) {
        try {
          await f.raf.close();
        } catch (_) {}
      }
      rethrow;
    }
    return ShareOffer._(files);
  }

  int get totalSize => files.fold(0, (sum, f) => sum + f.size);

  Future<Uint8List> read(int index, int offset) async {
    if (index < 0 || index >= files.length) {
      throw const FormatException('Unknown share item');
    }
    return files[index].read(offset);
  }

  Future<void> close() async {
    for (final f in files) {
      try {
        await f.raf.close();
      } catch (_) {}
    }
  }
}

Uint8List buildManifestForOffer({
  required String deviceName,
  required String task,
  required ShareOffer offer,
}) {
  return buildShareRequest(
    deviceName: deviceName,
    task: task,
    files: [
      for (var i = 0; i < offer.files.length; i++)
        (
          name: offer.files[i].name,
          size: offer.files[i].size,
          id: 'file_id_$i',
          mime: offer.files[i].mime,
        ),
    ],
  );
}

String randomTaskId() => hexLower(randomBytes(8));
