import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'bytes.dart';

/// Atomically writes a file with owner-only permissions (0600).
Future<File> privateSave(String path, List<int> bytes) async {
  final file = File(path);
  final parent = file.parent;
  if (!await parent.exists()) {
    await parent.create(recursive: true);
  }
  final tempName =
      '.miclip-${hexLower(randomBytes(8))}';
  final temp = File('${parent.path}/$tempName');
  try {
    final raf = await temp.open(mode: FileMode.writeOnly);
    try {
      await raf.writeFrom(bytes);
      await raf.flush();
    } finally {
      await raf.close();
    }
    if (!Platform.isWindows) await _chmod600(temp.path);
    await temp.rename(file.path);
    return file;
  } catch (_) {
    try {
      if (await temp.exists()) await temp.delete();
    } catch (_) {}
    rethrow;
  }
}

Future<void> _chmod600(String path) async {
  final result = await Process.run('chmod', ['600', path]);
  if (result.exitCode != 0) {
    throw FileSystemException('chmod 600 failed: ${result.stderr}', path);
  }
}

Future<void> privateSaveString(String path, String content) =>
    privateSave(path, Uint8List.fromList(utf8.encode(content)));

Future<Uint8List?> readFileBytesIfExists(String path) async {
  final file = File(path);
  if (!await file.exists()) return null;
  return file.readAsBytes();
}

Future<String?> readFileStringIfExists(String path) async {
  final file = File(path);
  if (!await file.exists()) return null;
  return file.readAsString();
}
