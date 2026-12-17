import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../core/bytes.dart';

const int maxFileSize = 8 * 1024 * 1024 * 1024;

bool validName(String name) {
  if (name.isEmpty) return false;
  if (utf8.encode(name).length > 240) return false;
  if (name == '.' || name == '..') return false;
  for (final rune in name.runes) {
    if (rune < 0x20 || (rune >= 0x7f && rune <= 0x9f)) return false;
    if (rune == 0x2f || rune == 0x5c || rune == 0x3a) return false; // / \ :
  }
  return true;
}

class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest data) {
    value = data;
  }

  @override
  void close() {}
}

class FileFingerprint {
  final int size;
  final DateTime modified;
  final DateTime changed;
  final int mode;

  const FileFingerprint(this.size, this.modified, this.changed, this.mode);

  @override
  bool operator ==(Object other) =>
      other is FileFingerprint &&
      other.size == size &&
      other.modified == modified &&
      other.changed == changed &&
      other.mode == mode;

  @override
  int get hashCode => Object.hash(size, modified, changed, mode);
}

Future<({RandomAccessFile raf, FileFingerprint stamp})> openRegularNoFollow(
  String path,
) async {
  if (await FileSystemEntity.isLink(path)) {
    throw FileSystemException('refusing symlink source', path);
  }
  final file = File(path);
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file) {
    throw FileSystemException('source must be a regular file', path);
  }
  final raf = await file.open(mode: FileMode.read);
  return (
    raf: raf,
    stamp: FileFingerprint(stat.size, stat.modified, stat.changed, stat.mode),
  );
}

Future<FileFingerprint> statRegular(String path) async {
  if (await FileSystemEntity.isLink(path)) {
    throw FileSystemException('refusing symlink source', path);
  }
  final stat = await File(path).stat();
  if (stat.type != FileSystemEntityType.file) {
    throw FileSystemException('source must be a regular file', path);
  }
  return FileFingerprint(stat.size, stat.modified, stat.changed, stat.mode);
}

Future<Uint8List> readAt(RandomAccessFile raf, int offset, int length) async {
  await raf.setPosition(offset);
  final chunks = BytesBuilder(copy: false);
  while (chunks.length < length) {
    final part = await raf.read(length - chunks.length);
    if (part.isEmpty) break;
    chunks.add(part);
  }
  return chunks.toBytes();
}

typedef _LinkNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _LinkDart = int Function(Pointer<Utf8>, Pointer<Utf8>);

typedef _CreateHardLinkNative = Int32 Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  Pointer<Void>,
);
typedef _CreateHardLinkDart = int Function(
  Pointer<Utf16>,
  Pointer<Utf16>,
  Pointer<Void>,
);

/// Atomic no-overwrite publication via hard link. Returns false if destination exists.
bool hardLinkFile(String existingPath, String newPath) {
  if (Platform.isWindows) {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final create = kernel32
        .lookupFunction<_CreateHardLinkNative, _CreateHardLinkDart>(
          'CreateHardLinkW',
        );
    final to = newPath.toNativeUtf16();
    final from = existingPath.toNativeUtf16();
    try {
      final rc = create(to, from, nullptr);
      if (rc != 0) return true;
      if (FileSystemEntity.typeSync(newPath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return false;
      }
      throw FileSystemException('hard link failed', newPath);
    } finally {
      calloc.free(to);
      calloc.free(from);
    }
  }
  final lib = DynamicLibrary.process();
  final link = lib.lookupFunction<_LinkNative, _LinkDart>('link');
  final from = existingPath.toNativeUtf8();
  final to = newPath.toNativeUtf8();
  try {
    final rc = link(from, to);
    if (rc == 0) return true;
    if (FileSystemEntity.typeSync(newPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return false;
    }
    throw FileSystemException('hard link failed', newPath);
  } finally {
    calloc.free(from);
    calloc.free(to);
  }
}

class IncomingFile {
  final String directory;
  final String name;
  final String temporary;
  RandomAccessFile? _file;
  final int expected;
  int _received = 0;
  final _DigestSink _digestSink = _DigestSink();
  ByteConversionSink? _hashInput;
  final BytesBuilder _writeBuffer = BytesBuilder(copy: false);
  static const int _flushThreshold = 512 * 1024;
  bool _committed = false;

  IncomingFile._({
    required this.directory,
    required this.name,
    required this.temporary,
    required RandomAccessFile file,
    required this.expected,
    required bool hashBytes,
  }) : _file = file {
    _hashInput = hashBytes
        ? crypto.sha256.startChunkedConversion(_digestSink)
        : null;
  }

  static Future<IncomingFile> create(
    String directory,
    String name,
    int expected, {
    bool hashBytes = true,
  }) async {
    if (!validName(name)) {
      throw const FormatException('Unsafe incoming filename');
    }
    if (expected < 0 || expected > maxFileSize) {
      throw const FormatException('Incoming file exceeds size limit');
    }
    final dir = Directory(directory);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final type = await FileSystemEntity.type(directory, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Receive location must be a real directory',
        directory,
      );
    }
    final temporary = p.join(
      directory,
      '.clip-incoming-${hexLower(randomBytes(8))}',
    );
    final tempFile = File(temporary);
    await tempFile.create(exclusive: true);
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', temporary]);
      } catch (_) {}
    }
    final raf = await tempFile.open(mode: FileMode.writeOnly);
    return IncomingFile._(
      directory: directory,
      name: name,
      temporary: temporary,
      file: raf,
      expected: expected,
      hashBytes: hashBytes,
    );
  }

  int get received => _received;

  Future<void> _flushBuffer() async {
    if (_writeBuffer.isEmpty) return;
    final file = _file;
    if (file == null) throw StateError('incoming file closed');
    final bytes = _writeBuffer.takeBytes();
    await file.writeFrom(bytes);
  }

  Future<void> write(List<int> bytes) async {
    final file = _file;
    if (file == null) throw StateError('incoming file closed');
    final next = _received + bytes.length;
    if (next > expected) {
      throw const FormatException('Incoming file exceeds advertised length');
    }
    _received = next;
    if (bytes.isEmpty) return;
    _hashInput?.add(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
    _writeBuffer.add(bytes);
    if (_writeBuffer.length >= _flushThreshold) {
      await _flushBuffer();
    }
  }

  Future<String> commit({List<int>? expectedSha256}) async {
    if (_received != expected) {
      throw const FormatException('Incoming file is incomplete');
    }
    final file = _file;
    if (file == null) throw StateError('incoming file closed');
    await _flushBuffer();
    final hashInput = _hashInput;
    if (hashInput != null) {
      hashInput.close();
      _hashInput = null;
      if (expectedSha256 != null) {
        final digest = _digestSink.value!.bytes;
        if (!constantTimeEquals(digest, expectedSha256)) {
          throw const FormatException('Incoming file checksum mismatch');
        }
      }
    } else if (expectedSha256 != null) {
      throw const FormatException('Incoming file checksum unavailable');
    }
    await file.flush();
    await file.close();
    _file = null;
    _committed = true;
    final ext = p.extension(name);
    final stem = p.basenameWithoutExtension(name);
    for (var collision = 0; collision < 1000; collision++) {
      final candidate = collision == 0 ? name : '$stem ($collision)$ext';
      final destination = p.join(directory, candidate);
      if (hardLinkFile(temporary, destination)) {
        try {
          await File(temporary).delete();
        } catch (_) {}
        return destination;
      }
    }
    throw const FormatException('Too many incoming filename collisions');
  }

  Future<void> abort() async {
    if (_committed) return;
    _committed = true;
    _writeBuffer.clear();
    try {
      await _file?.close();
    } catch (_) {}
    _file = null;
    try {
      final temp = File(temporary);
      if (await temp.exists()) await temp.delete();
    } catch (_) {}
  }
}
